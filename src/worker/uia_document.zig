//! Level-1 Worker UIA document primitives: Window, cached AncestorWalker, RequestObservation, and document resolution.
const std = @import("std");
const builtin = @import("builtin");
const wait_budget = @import("wait_budget.zig");
const win = @import("windows.zig");
const sdk = win.sdk;
const objectOrNull = win.objectOrNull;
const objectPtr = win.objectPtr;
const objectOrNullPtr = win.objectOrNullPtr;
const flag = win.flag;
const string = win.string;

pub const document_control_type = sdk.UIA_DocumentControlTypeId;
pub const max_dom_ancestor_depth: usize = 45;
pub const Video = [11]u8;
pub const DocumentLookup = enum { foreground, focused_only, browser_context };

pub const Address = struct {
    element: win.ComPtr(win.Element),
    check_descendant_focus: bool,

    pub fn deinit(self: *Address) void {
        self.element.deinit();
    }
};

pub const Window = struct {
    hwnd: usize,
    walker: win.ComPtr(win.Walker),
    document_walker: win.ComPtr(win.Walker) = .{},
    address: ?Address = null,
    browser_pid: u32 = 0,
    browser_len: u8 = 0,
    browser_buf: [64]u8 = undefined,
    test_foreground: if (builtin.is_test) ?bool else void = if (builtin.is_test) null else {},

    pub fn deinit(self: *Window) void {
        if (self.address) |*address| {
            address.deinit();
            self.address = null;
        }
        self.document_walker.deinit();
        self.walker.deinit();
    }

    pub fn isForeground(self: Window) bool {
        if (builtin.is_test) if (self.test_foreground) |forced| return forced;
        return self.hwnd != 0 and @intFromPtr(sdk.GetForegroundWindow()) == self.hwnd;
    }

    pub fn belongs(self: Window, element: *win.Element) !bool {
        var normalized = try objectOrNullPtr(win.Element, "NormalizeElement", self.walker.get().?, .{element});
        defer normalized.deinit();
        return normalized.get() != null;
    }

    pub fn cachedBrowser(self: *const Window, pid: u32) ?[]const u8 {
        if (self.browser_len == 0 or self.browser_pid != pid) return null;
        return self.browser_buf[0..self.browser_len];
    }

    pub fn storeBrowser(self: *Window, pid: u32, name: []const u8) []const u8 {
        const len = @min(name.len, self.browser_buf.len);
        @memcpy(self.browser_buf[0..len], name[0..len]);
        self.browser_pid = pid;
        self.browser_len = @intCast(len);
        return self.browser_buf[0..len];
    }
};

/// Cached-only ancestor walker over UIA trees. Callers supply an already-cached starting element.
pub const AncestorWalker = struct {
    walker: *win.Walker,
    cache: *win.CacheRequest,
    current: win.ComPtr(win.Element),
    depth: usize = 0,
    max_depth: usize,

    pub fn init(walker: *win.Walker, cache: *win.CacheRequest, start: *win.Element, max_depth: usize) AncestorWalker {
        return .{
            .walker = walker,
            .cache = cache,
            .current = win.ComPtr(win.Element).initRetained(start),
            .max_depth = max_depth,
        };
    }

    pub fn deinit(self: *AncestorWalker) void {
        self.current.deinit();
    }

    pub fn node(self: *const AncestorWalker) ?*win.Element {
        if (self.depth >= self.max_depth) return null;
        return self.current.get();
    }

    pub fn controlType(self: *const AncestorWalker) !i32 {
        return win.get(i32, "get_CachedControlType", self.current.get().?, .{});
    }

    pub fn nativeHandle(self: *const AncestorWalker) !sdk.UIA_HWND {
        return win.get(sdk.UIA_HWND, "get_CachedNativeWindowHandle", self.current.get().?, .{});
    }

    pub fn automationId(self: *const AncestorWalker, allocator: std.mem.Allocator) ![]const u8 {
        return string(allocator, "get_CachedAutomationId", self.current.get().?);
    }

    pub fn className(self: *const AncestorWalker, allocator: std.mem.Allocator) ![]const u8 {
        return string(allocator, "get_CachedClassName", self.current.get().?);
    }

    pub fn advance(self: *AncestorWalker) !void {
        const el = self.current.get() orelse return;
        const next = try objectOrNull(win.Element, "GetParentElementBuildCache", self.walker, .{ el, self.cache });
        self.current.reset(next);
        self.depth += 1;
    }
};

/// Reusable RAII iterator over `FindAllBuildCache` results that automatically skips
/// transient per-element UIA errors (`ElementNotAvailable`, etc.) while propagating fatal COM errors.
pub const ElementArrayIter = struct {
    list: win.ComPtr(win.Elements) = .{},
    index: i32 = 0,
    len: i32 = 0,

    pub fn init(root: *win.Element, scope: sdk.TreeScope, condition: *win.Condition, cache: *win.CacheRequest) !ElementArrayIter {
        var list = try objectPtr(win.Elements, "FindAllBuildCache", root, .{ scope, condition, cache });
        errdefer list.deinit();
        const len = try win.get(i32, "get_Length", list.get().?, .{});
        return .{ .list = list.move(), .index = 0, .len = len };
    }

    pub fn deinit(self: *ElementArrayIter) void {
        self.list.deinit();
        self.index = 0;
        self.len = 0;
    }

    pub fn next(self: *ElementArrayIter) !?win.ComPtr(win.Element) {
        const list = self.list.get() orelse return null;
        while (self.index < self.len) {
            const idx = self.index;
            self.index += 1;
            return objectPtr(win.Element, "GetElement", list, .{idx}) catch |err| {
                if (win.isTransientElementError(err)) continue;
                return err;
            };
        }
        return null;
    }
};

/// Per-request UIA observation cache shared across document binding, active-page checks,
/// and focused-input inspection to avoid redundant cross-process COM round-trips.
/// Keeps focused-element document ownership strictly separate from fallback active-document discovery.
pub const RequestObservation = struct {
    pub const FocusedDocState = enum { unknown, in_document, no_document, outside_window };

    focused: win.ComPtr(win.Element) = .{},
    focused_queried: bool = false,
    focused_doc_state: FocusedDocState = .unknown,
    focused_document: win.ComPtr(win.Element) = .{},
    matched_expected_doc: ?*const win.Element = null,
    active_document: win.ComPtr(win.Element) = .{},
    active_document_known: bool = false,

    pub fn reset(self: *RequestObservation) void {
        self.focused.deinit();
        self.focused_queried = false;
        self.focused_doc_state = .unknown;
        self.focused_document.deinit();
        self.matched_expected_doc = null;
        self.active_document.deinit();
        self.active_document_known = false;
    }

    /// Invalidates cached focus/document observations after a UIA or input side effect.
    pub fn invalidate(self: *RequestObservation) void {
        self.reset();
    }

    pub fn deinit(self: *RequestObservation) void {
        self.reset();
    }

    pub fn recordFocusedDocument(self: *RequestObservation, doc: *win.Element) void {
        self.focused_document.resetRetained(doc);
        self.focused_doc_state = .in_document;
    }

    pub fn recordExpectedMatch(self: *RequestObservation, expected: *const win.Element, doc: *const win.Element) void {
        if (self.focused_doc_state == .in_document and self.focused_document.get() == doc) {
            self.matched_expected_doc = expected;
        }
    }

    pub fn matchesExpectedCached(self: *const RequestObservation, expected: *const win.Element, doc: ?*const win.Element) bool {
        if (self.focused_doc_state != .in_document or self.matched_expected_doc != expected) return false;
        return if (doc) |d| self.focused_document.get() == d else self.focused_document.get() != null;
    }
};

pub const DocumentLookupResult = union(enum) {
    outside_window,
    in_window_no_document,
    document: win.ComPtr(win.Element),
};

pub const ForegroundDocument = union(enum) {
    wrong_window,
    changed,
    cancelled,
    no_focused_document,
    document: win.ComPtr(win.Element),
};

const ForegroundResolve = union(enum) {
    wrong_window,
    changed,
    not_ready,
    no_focused_document,
    document: win.ComPtr(win.Element),
};

const UniqueDocumentResult = union(enum) {
    none_yet,
    ambiguous,
    document: win.ComPtr(win.Element),
};

pub const DocumentActiveState = enum { active, wrong_window, changed };

pub fn observeFocused(client: anytype, obs: ?*RequestObservation) !win.ComPtr(win.Element) {
    if (obs) |cache| {
        if (!cache.focused_queried) {
            var focused = try client.focusedBuildCache();
            cache.focused.reset(focused.take());
            cache.focused_queried = true;
        }
        return cache.focused.clone();
    }
    return client.focusedBuildCache();
}

/// Use the outer browser document so an embedded chat keeps the same page identity.
pub fn documentOfWithCache(client: anytype, window: *Window, element: *win.Element) !win.ComPtr(win.Element) {
    return switch (try documentOfDetailed(client, window, element)) {
        .document => |doc| doc,
        .outside_window, .in_window_no_document => .{},
    };
}

pub fn documentOfDetailed(client: anytype, window: *Window, element: *win.Element) !DocumentLookupResult {
    const cache = try client.documentCache();
    const walker = window.document_walker.get() orelse client.raw.get().?;
    const max_depth: usize = if (window.document_walker.get() != null) 24 else 60;
    var walk = AncestorWalker.init(walker, cache, element, max_depth);
    defer walk.deinit();
    var outer: win.ComPtr(win.Element) = .{};
    defer outer.deinit();
    while (walk.node()) |node| {
        if (try walk.controlType() == document_control_type) {
            outer.resetRetained(node);
        }
        if (try walk.nativeHandle() == @as(sdk.UIA_HWND, @ptrFromInt(window.hwnd))) {
            if (outer.get() != null) return .{ .document = outer.move() };
            return .in_window_no_document;
        }
        try walk.advance();
    }
    return .outside_window;
}

fn resolveForegroundDocumentDetailed(client: anytype, window: *Window, obs: ?*RequestObservation, allow_visible_fallback: bool) !ForegroundResolve {
    if (!window.isForeground()) return .wrong_window;
    if (obs) |cache| {
        if (cache.active_document_known and (allow_visible_fallback or cache.focused_doc_state == .in_document)) {
            if (cache.active_document.get() != null) {
                return .{ .document = cache.active_document.clone() };
            }
        }
        switch (cache.focused_doc_state) {
            .outside_window => return .wrong_window,
            .in_document => if (cache.focused_document.get()) |doc_el| {
                if (!try flag("get_CachedIsOffscreen", doc_el)) {
                    if (!window.isForeground()) return .wrong_window;
                    cache.active_document.resetRetained(doc_el);
                    cache.active_document_known = true;
                    return .{ .document = win.ComPtr(win.Element).initRetained(doc_el) };
                }
                return if (window.isForeground()) .changed else .wrong_window;
            },
            .no_document => if (!allow_visible_fallback) return .no_focused_document,
            .unknown => {},
        }
    }
    const skip_focused_probe = obs != null and obs.?.focused_doc_state == .no_document;
    if (!skip_focused_probe) {
        var focused_ptr = try observeFocused(client, obs);
        defer focused_ptr.deinit();
        if (focused_ptr.get()) |focused_element| {
            switch (try documentOfDetailed(client, window, focused_element)) {
                .outside_window => {
                    if (obs) |cache| cache.focused_doc_state = .outside_window;
                    return .wrong_window;
                },
                .document => |owned_doc| {
                    var doc = owned_doc;
                    defer doc.deinit();
                    const doc_el = doc.get().?;
                    if (!try flag("get_CachedIsOffscreen", doc_el)) {
                        if (!window.isForeground()) return .wrong_window;
                        if (obs) |cache| {
                            cache.focused_document.resetRetained(doc_el);
                            cache.focused_doc_state = .in_document;
                            cache.active_document.resetRetained(doc_el);
                            cache.active_document_known = true;
                        }
                        return .{ .document = doc.move() };
                    }
                    return if (window.isForeground()) .changed else .wrong_window;
                },
                .in_window_no_document => {
                    if (obs) |cache| cache.focused_doc_state = .no_document;
                },
            }
        } else {
            if (obs) |cache| cache.focused_doc_state = .no_document;
        }
    }
    if (!allow_visible_fallback) {
        return if (window.isForeground()) .no_focused_document else .wrong_window;
    }
    // A focused browser toolbar or transient null focus cannot identify a
    // page by global focus. Require one visible outer document in this HWND.
    // Record it ONLY in `active_document`, never in `focused_document`.
    return switch (try uniqueVisibleDocumentDetailed(client, window)) {
        .document => |owned_doc| blk: {
            var doc = owned_doc;
            defer doc.deinit();
            if (!window.isForeground()) break :blk .wrong_window;
            const doc_el = doc.get().?;
            if (obs) |cache| {
                cache.active_document.resetRetained(doc_el);
                cache.active_document_known = true;
            }
            break :blk .{ .document = doc.move() };
        },
        .none_yet => if (window.isForeground()) .not_ready else .wrong_window,
        .ambiguous => if (window.isForeground()) .changed else .wrong_window,
    };
}

pub fn resolveForegroundDocument(client: anytype, window: *Window, obs: ?*RequestObservation) !ForegroundDocument {
    return switch (try resolveForegroundDocumentDetailed(client, window, obs, true)) {
        .wrong_window => .wrong_window,
        .changed, .not_ready => .changed,
        .no_focused_document => .no_focused_document,
        .document => |doc| .{ .document = doc },
    };
}

pub fn findDocumentObservedBudgeted(
    client: anytype,
    window: *Window,
    lookup: DocumentLookup,
    obs: *RequestObservation,
    initial_budget: wait_budget.WaitBudget,
) !ForegroundDocument {
    const hwnd: sdk.HWND = @ptrFromInt(window.hwnd);
    var budget = initial_budget;
    switch (budget.checkBeforeStep()) {
        .continued => {},
        .timed_out => return .changed,
        .cancelled => return .cancelled,
    }
    try budget.start();
    if (window.isForeground()) {
        const allow_visible_fallback = lookup != .focused_only;
        const first = try resolveForegroundDocumentDetailed(client, window, obs, allow_visible_fallback);
        if (first != .not_ready) {
            return switch (first) {
                .wrong_window => .wrong_window,
                .changed, .not_ready => .changed,
                .no_focused_document => .no_focused_document,
                .document => |doc| .{ .document = doc },
            };
        }
        // Cold browser accessibility trees publish renderer Documents asynchronously after the first UIA query.
        while (true) {
            if (!window.isForeground()) return .wrong_window;
            switch (budget.sleepNext()) {
                .continued => {},
                .timed_out => break,
                .cancelled => return .cancelled,
            }
            if (!window.isForeground()) return .wrong_window;
            obs.reset();
            switch (try resolveForegroundDocumentDetailed(client, window, obs, allow_visible_fallback)) {
                .wrong_window => return .wrong_window,
                .changed => return .changed,
                .no_focused_document => return .no_focused_document,
                .document => |doc| return .{ .document = doc },
                .not_ready => {},
            }
        }
        return if (window.isForeground()) .changed else .wrong_window;
    }
    if (lookup != .browser_context or sdk.IsWindowVisible(hwnd) == 0 or sdk.IsIconic(hwnd) != 0) {
        return .wrong_window;
    }
    while (true) {
        switch (try uniqueVisibleDocumentDetailed(client, window)) {
            .document => |doc| return .{ .document = doc },
            .ambiguous => return .changed,
            .none_yet => {},
        }
        if (sdk.IsWindowVisible(hwnd) == 0 or sdk.IsIconic(hwnd) != 0) return .wrong_window;
        switch (budget.sleepNext()) {
            .continued => {},
            .timed_out => return .changed,
            .cancelled => return .cancelled,
        }
        if (sdk.IsWindowVisible(hwnd) == 0 or sdk.IsIconic(hwnd) != 0) return .wrong_window;
    }
}

fn uniqueVisibleDocumentDetailed(client: anytype, window: *Window) !UniqueDocumentResult {
    var root_element = try client.root(window.hwnd);
    defer root_element.deinit();
    const condition = try client.visibleDocumentCondition();
    const cache = try client.documentCache();
    var iter = try ElementArrayIter.init(root_element.get().?, sdk.TreeScope_Descendants, condition, cache);
    defer iter.deinit();
    var found: win.ComPtr(win.Element) = .{};
    defer found.deinit();
    while (try iter.next()) |cand_owned| {
        var candidate_ptr = cand_owned;
        defer candidate_ptr.deinit();
        const candidate = candidate_ptr.get().?;
        const candidate_offscreen = flag("get_CachedIsOffscreen", candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
        if (candidate_offscreen) continue;
        var outer = documentOfWithCache(client, window, candidate) catch |err| if (win.isTransientElementError(err)) continue else return err;
        defer outer.deinit();
        const outer_el = outer.get() orelse continue;
        if (outer_el != candidate) {
            const outer_offscreen = flag("get_CachedIsOffscreen", outer_el) catch |err| if (win.isTransientElementError(err)) continue else return err;
            if (outer_offscreen) continue;
        }
        if (found.get()) |previous| {
            const same_doc = client.same(previous, outer_el) catch |err| if (win.isTransientElementError(err)) continue else return err;
            if (!same_doc) return .ambiguous;
        } else {
            found = outer.move();
        }
    }
    return if (found.get() != null) .{ .document = found.move() } else .none_yet;
}

pub fn documentActiveStateObserved(client: anytype, window: *Window, expected: *win.Element, obs: ?*RequestObservation) !DocumentActiveState {
    if (obs) |cache| {
        if (cache.matchesExpectedCached(expected, null)) {
            return if (window.isForeground()) .active else .wrong_window;
        }
    }
    return switch (try resolveForegroundDocument(client, window, obs)) {
        .wrong_window => .wrong_window,
        .changed, .cancelled, .no_focused_document => .changed,
        .document => |owned_doc| {
            var doc = owned_doc;
            defer doc.deinit();
            const doc_el = doc.get().?;
            const matched = expected == doc_el or try client.same(expected, doc_el);
            if (!window.isForeground()) return .wrong_window;
            if (matched) {
                if (obs) |cache| cache.recordExpectedMatch(expected, doc_el);
                return .active;
            }
            return .changed;
        },
    };
}

pub fn inDocumentCached(client: anytype, window: *Window, element: *win.Element, expected: *win.Element) !bool {
    var current = try documentOfWithCache(client, window, element);
    defer current.deinit();
    const doc = current.get() orelse return false;
    return client.same(expected, doc);
}
