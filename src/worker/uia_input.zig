//! Level-4 Worker UIA input inspection and focused-input verification.
const std = @import("std");
const domain = @import("domain");
const youtube = domain.youtube;
const uia_core = @import("uia_core.zig");
const uia_chrome = @import("uia_chrome.zig");
const win = @import("windows.zig");
const sdk = win.sdk;
const flag = win.flag;
const string = win.string;

const UiaCore = uia_core.UiaCore;
const Window = uia_core.Window;
const AncestorWalker = uia_core.AncestorWalker;
const RequestObservation = uia_chrome.RequestObservation;

pub const InspectedInput = struct {
    kind: ?youtube.InputKind = null,
    host: win.ComPtr(win.Element) = .{},
    document: win.ComPtr(win.Element) = .{},

    pub fn deinit(self: *InspectedInput) void {
        self.host.deinit();
        self.document.deinit();
    }
};

pub const FocusedInput = struct {
    kind: youtube.InputKind,
    element: win.ComPtr(win.Element),
    document: win.ComPtr(win.Element) = .{},

    pub fn deinit(self: *FocusedInput) void {
        self.element.deinit();
        self.document.deinit();
    }
};

pub const CachedInput = struct {
    element: *win.Element,
    kind: youtube.InputKind,
};

pub const FocusedInputResult = union(enum) {
    wrong_input,
    document_changed,
    matched: FocusedInput,
};

/// Resolves input classification for an element whose `hints`, `id`, and editability
/// have already been checked, avoiding duplicate BSTR and ValuePattern COM round-trips.
pub fn resolveInputAncestry(
    core: *UiaCore,
    field: *win.Element,
    window: *Window,
    allocator: std.mem.Allocator,
    hints: youtube.CandidateHints,
    id: []const u8,
    want_document: bool,
    in_bound_page: bool,
) !InspectedInput {
    const target_hwnd: sdk.UIA_HWND = @ptrFromInt(window.hwnd);
    if (!hints.chat and !hints.comment) {
        const kind = hints.resolve(false, false) orelse return .{};
        if (want_document) {
            return switch (try uia_chrome.documentOfDetailed(core, window, field)) {
                .document => |doc| .{ .kind = kind, .document = doc },
                .outside_window, .in_window_no_document => .{},
            };
        }
        if (in_bound_page) return .{ .kind = kind };
        if (!try window.belongs(field)) return .{};
        const cache = try core.cacheFor(.nav);
        const walker = window.document_walker.get() orelse core.raw.get().?;
        const max_depth: usize = if (window.document_walker.get() != null) 24 else uia_core.max_dom_ancestor_depth;
        var walk = AncestorWalker.init(walker, cache, field, max_depth);
        defer walk.deinit();
        while (walk.node() != null) {
            if (try walk.controlType() == uia_core.document_control_type) return .{ .kind = kind };
            if (try walk.nativeHandle() == target_hwnd) break;
            try walk.advance();
        }
        return .{};
    }

    const cache = try core.cacheFor(.ancestor);
    var walk = AncestorWalker.init(core.raw.get().?, cache, field, uia_core.max_dom_ancestor_depth);
    defer walk.deinit();
    var chat = false;
    var comment = false;
    var resolved_kind: ?youtube.InputKind = null;
    var kind_rejected = false;
    var outer_doc: win.ComPtr(win.Element) = .{};
    defer outer_doc.deinit();
    while (walk.node()) |node| {
        if (resolved_kind == null and !kind_rejected and ((hints.chat and !chat) or (hints.comment and !comment))) {
            const node_id = if (walk.depth == 0) id else walk.automationId(allocator) catch |err| switch (err) {
                error.InvalidElementText => "",
                else => return err,
            };
            if (hints.chat and !chat) chat = youtube.chatAncestor(node_id);
            if (hints.comment and !comment) comment = youtube.commentAncestor(node_id);
            if ((hints.chat and !chat) or (hints.comment and !comment)) {
                const class = walk.className(allocator) catch |err| switch (err) {
                    error.InvalidElementText => "",
                    else => return err,
                };
                if (hints.chat and !chat) chat = youtube.chatAncestor(class);
                if (hints.comment and !comment) comment = youtube.commentAncestor(class);
            }
        }
        if (try walk.controlType() == uia_core.document_control_type) {
            if (resolved_kind == null and !kind_rejected) {
                if (hints.resolve(chat, comment)) |found_kind| {
                    resolved_kind = found_kind;
                    if (!want_document) {
                        if (!in_bound_page and !try window.belongs(field)) return .{};
                        return .{ .kind = resolved_kind };
                    }
                } else {
                    if (!want_document) return .{};
                    kind_rejected = true;
                }
                try walk.switchToDocumentWalker(core, window, true);
            }
            outer_doc.resetRetained(node);
        }
        if (try walk.nativeHandle() == target_hwnd) {
            if (outer_doc.get() == null) return .{};
            return .{ .kind = resolved_kind, .document = outer_doc.move() };
        }
        if (resolved_kind == null and !kind_rejected and (!hints.chat or chat) and (!hints.comment or comment)) {
            if (!want_document and in_bound_page) {
                return .{ .kind = hints.resolve(chat, comment) };
            }
            try walk.switchToDocumentWalker(core, window, false);
        }
        try walk.advance();
    }
    return .{};
}

pub const max_editable_host_ascent: usize = 4;

fn inspectMatchedElement(
    core: *UiaCore,
    element: *win.Element,
    window: *Window,
    allocator: std.mem.Allocator,
    hints: youtube.CandidateHints,
    id: []const u8,
    want_document: bool,
    in_bound_page: bool,
) !InspectedInput {
    if (!hints.possible) return .{};
    if (!hints.chat and !hints.comment and hints.resolve(false, false) == null) return .{};
    if (!try win.editableCached(element)) return .{};
    var inspected = try resolveInputAncestry(core, element, window, allocator, hints, id, want_document, in_bound_page);
    if (inspected.kind != null) inspected.host = win.ComPtr(win.Element).initRetained(element);
    return inspected;
}

const HostAscent = struct {
    core: *UiaCore,
    target_hwnd: sdk.UIA_HWND,
    cache_kind: uia_core.CacheKind,
    cache: ?*win.CacheRequest = null,
    current: win.ComPtr(win.Element),
    depth: usize = 0,

    fn init(core: *UiaCore, window: *const Window, start: *win.Element, cache_kind: uia_core.CacheKind) HostAscent {
        return .{
            .core = core,
            .target_hwnd = @ptrFromInt(window.hwnd),
            .cache_kind = cache_kind,
            .current = win.ComPtr(win.Element).initRetained(start),
        };
    }

    fn deinit(self: *HostAscent) void {
        self.current.deinit();
    }

    fn next(self: *HostAscent) !?*win.Element {
        if (self.depth > max_editable_host_ascent) return null;
        if (self.depth == 0) {
            self.depth = 1;
            return self.current.get().?;
        }
        const cache = self.cache orelse blk: {
            const c = try self.core.cacheFor(self.cache_kind);
            self.cache = c;
            break :blk c;
        };
        var parent_ptr = try win.objectOrNull(win.Element, "GetParentElementBuildCache", self.core.raw.get().?, .{ self.current.get().?, cache });
        defer parent_ptr.deinit();
        const parent = parent_ptr.get() orelse return null;
        if (try win.get(i32, "get_CachedControlType", parent, .{}) == uia_core.document_control_type or
            try win.get(sdk.UIA_HWND, "get_CachedNativeWindowHandle", parent, .{}) == self.target_hwnd)
        {
            return null;
        }
        self.current.reset(parent_ptr.take());
        self.depth += 1;
        return self.current.get().?;
    }
};

pub fn inspectInput(
    core: *UiaCore,
    field: *win.Element,
    window: *Window,
    want_document: bool,
    in_bound_page: bool,
    backing_allocator: std.mem.Allocator,
) !InspectedInput {
    var stack = std.heap.stackFallback(4096, backing_allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();
    const allocator = arena.allocator();
    if (!try win.isEnabledOnscreenCached(field)) return .{};

    // Depth 0 inspects `field`; depths 1..max_editable_host_ascent ascend for Chromium `contenteditable`
    // child text/span/emoji focus inside `#input` or `#contenteditable-root`, failing closed on `rejectField`
    // and at Document / target-window boundaries.
    var ascent = HostAscent.init(core, window, field, .input);
    defer ascent.deinit();
    while (try ascent.next()) |el| {
        const depth = ascent.depth - 1;
        const id = string(allocator, "get_CachedAutomationId", el) catch |err| switch (err) {
            error.InvalidElementText => return .{},
            else => return err,
        };
        const name = string(allocator, "get_CachedName", el) catch |err| switch (err) {
            error.InvalidElementText => return .{},
            else => return err,
        };
        if (youtube.rejectField(id, name)) return .{};
        const hints = youtube.inspectCandidate(id, name);
        if (hints.possible and (hints.chat or hints.comment or hints.resolve(false, false) != null)) {
            if (depth > 0 and !try win.isEnabledOnscreenCached(el)) return .{};
            return inspectMatchedElement(core, el, window, allocator, hints, id, want_document, in_bound_page);
        }
    }
    return .{};
}

pub fn stillFocused(core: *UiaCore, window: *const Window, original: *win.Element) !bool {
    var latest_ptr = try core.focusedBuildCache(.focus_edit);
    defer latest_ptr.deinit();
    const latest = latest_ptr.get() orelse return false;
    if (!try flag("get_CachedHasKeyboardFocus", latest) or !try win.isEnabledOnscreenCached(latest)) {
        return false;
    }
    var ascent = HostAscent.init(core, window, latest, .focus_edit);
    defer ascent.deinit();
    while (try ascent.next()) |el| {
        const depth = ascent.depth - 1;
        switch (try core.sameOrStale(original, el)) {
            .equal => return (depth == 0 or try win.isEnabledOnscreenCached(el)) and try win.editableCached(el),
            .stale => return false,
            .not_equal => {},
        }
    }
    return false;
}

fn isExpectedDocChanged(
    core: *UiaCore,
    window: *Window,
    element: *win.Element,
    known_doc: ?*win.Element,
    expected_doc: *win.Element,
    obs: ?*RequestObservation,
) !bool {
    if (obs) |cache| if (cache.matchesExpectedCached(expected_doc, known_doc)) return false;
    if (known_doc) |current_doc| {
        return try core.sameOrStale(expected_doc, current_doc) != .equal;
    }
    var current_doc = try uia_chrome.documentOfWithCache(core, window, element);
    defer current_doc.deinit();
    const doc = current_doc.get() orelse return false;
    return try core.sameOrStale(expected_doc, doc) != .equal;
}

fn resolveElementDocumentCached(
    core: *UiaCore,
    window: *Window,
    element: *win.Element,
    known_doc: ?*win.Element,
    obs: ?*RequestObservation,
) !win.ComPtr(win.Element) {
    if (known_doc) |kd| return win.ComPtr(win.Element).initRetained(kd);
    switch (try uia_chrome.documentOfDetailed(core, window, element)) {
        .document => |owned_doc| {
            if (obs) |cache| {
                if (owned_doc.get()) |doc_el| cache.setFocusedDoc(.{ .in_document = win.ComPtr(win.Element).initRetained(doc_el) });
            }
            return owned_doc;
        },
        .in_window_no_document => {
            if (obs) |cache| cache.setFocusedDoc(.no_document);
            return .{};
        },
        .outside_window => {
            if (obs) |cache| cache.setFocusedDoc(.outside_window);
            return .{};
        },
    }
}

fn completeCachedMatch(
    core: *UiaCore,
    window: *Window,
    host_el: *win.Element,
    kind: youtube.InputKind,
    expected_document: ?*win.Element,
    known_doc: ?*win.Element,
    obs: ?*RequestObservation,
) !FocusedInputResult {
    if (expected_document) |expected_doc| {
        var resolved = try resolveElementDocumentCached(core, window, host_el, known_doc, obs);
        defer resolved.deinit();
        const doc = resolved.get() orelse return .wrong_input;
        const already_matched = obs != null and obs.?.matchesExpectedCached(expected_doc, doc);
        if (!already_matched and try core.sameOrStale(expected_doc, doc) != .equal) return .document_changed;
        if (obs) |cache| cache.recordExpectedMatch(expected_doc, doc);
        return .{ .matched = .{
            .kind = kind,
            .element = win.ComPtr(win.Element).initRetained(host_el),
            .document = resolved.move(),
        } };
    }
    if (known_doc == null and !try window.belongs(host_el)) return .wrong_input;
    const resolved_doc = if (known_doc) |kd| win.ComPtr(win.Element).initRetained(kd) else win.ComPtr(win.Element){};
    return .{ .matched = .{
        .kind = kind,
        .element = win.ComPtr(win.Element).initRetained(host_el),
        .document = resolved_doc,
    } };
}

pub fn focusedInputObserved(
    core: *UiaCore,
    window: *Window,
    expected: ?*win.Element,
    cached_input: ?CachedInput,
    expected_document: ?*win.Element,
    obs: ?*RequestObservation,
    backing_allocator: std.mem.Allocator,
    stale_cache_evicted: ?*bool,
) !FocusedInputResult {
    var element = try uia_chrome.observeFocusedInput(core, obs);
    defer element.deinit();
    const el = element.get() orelse return .wrong_input;
    if (!try flag("get_CachedHasKeyboardFocus", el)) return .wrong_input;
    var known_doc: ?*win.Element = null;
    if (obs) |cache| {
        switch (cache.focusedDocState()) {
            .in_document => known_doc = cache.focusedDocument(),
            .no_document, .outside_window => return .wrong_input,
            .unknown => {},
        }
    }
    if (expected != null and !window.isForeground()) return .wrong_input;

    var matched_expected_el: win.ComPtr(win.Element) = .{};
    defer matched_expected_el.deinit();
    var expected_stale = false;
    if (expected != null or cached_input != null) {
        var ascent = HostAscent.init(core, window, el, .focus_edit);
        defer ascent.deinit();
        while (try ascent.next()) |node| {
            const depth = ascent.depth - 1;
            if (expected) |exp| {
                switch (try core.sameOrStale(exp, node)) {
                    .equal => matched_expected_el.resetRetained(node),
                    .stale => {
                        expected_stale = true;
                        break;
                    },
                    .not_equal => {},
                }
            }
            if (cached_input) |cached| {
                if (expected == null or matched_expected_el.get() == node) {
                    const cached_res: uia_core.SameResult = if (matched_expected_el.get() != null and expected.? == cached.element)
                        .equal
                    else
                        try core.sameOrStale(cached.element, node);
                    if (cached_res == .stale) {
                        if (stale_cache_evicted) |evicted| evicted.* = true;
                        break;
                    }
                    if (cached_res == .equal and
                        try win.isEnabledOnscreenCached(node) and
                        try win.editableCached(node))
                    {
                        return completeCachedMatch(core, window, node, cached.kind, expected_document, known_doc, obs);
                    }
                }
            }
            if (cached_input == null or matched_expected_el.get() != null) break;
            if (depth == 0 and !try win.isEnabledOnscreenCached(el)) break;
        }
    }

    // Falling through to DOM ancestry inspection incurs cross-process COM round-trips,
    // so mark the cached focus sample stale for side-effect commit reconfirmation.
    if (obs) |cache| cache.markFocusStaleForCommit();
    const need_doc = expected_document != null and known_doc == null;
    var inspected = try inspectInput(core, el, window, need_doc, known_doc != null, backing_allocator);
    defer inspected.deinit();
    if (known_doc == null) {
        if (inspected.document.get()) |doc_el| {
            known_doc = doc_el;
            if (obs) |cache| cache.setFocusedDoc(.{ .in_document = win.ComPtr(win.Element).initRetained(doc_el) });
        }
    }
    const kind = inspected.kind orelse {
        if (expected_document) |expected_doc| {
            if (try isExpectedDocChanged(core, window, el, known_doc, expected_doc, obs)) return .document_changed;
        }
        return .wrong_input;
    };
    const host_el = inspected.host.get() orelse el;
    if (expected) |exp| {
        const exp_ok = if (matched_expected_el.get()) |matched|
            (matched == host_el or try core.sameOrStale(matched, host_el) == .equal)
        else
            (!expected_stale and try core.sameOrStale(exp, host_el) == .equal);
        if (!exp_ok) {
            if (expected_document) |expected_doc| {
                const doc_probe = inspected.document.get() orelse known_doc;
                if (try isExpectedDocChanged(core, window, el, doc_probe, expected_doc, null)) return .document_changed;
            }
            return .wrong_input;
        }
    }
    var resolved_doc: win.ComPtr(win.Element) = if (inspected.document.get() != null)
        inspected.document.move()
    else if (known_doc) |kd|
        win.ComPtr(win.Element).initRetained(kd)
    else
        .{};
    defer resolved_doc.deinit();
    if (expected_document) |expected_doc| {
        const doc = resolved_doc.get() orelse return .wrong_input;
        const already_matched = obs != null and obs.?.matchesExpectedCached(expected_doc, doc);
        if (!already_matched and try core.sameOrStale(expected_doc, doc) != .equal) return .document_changed;
        if (obs) |cache| cache.recordExpectedMatch(expected_doc, doc);
    }
    var normalized_host = if (inspected.host.get() != null) inspected.host.move() else element.move();
    return .{ .matched = .{ .kind = kind, .element = normalized_host.move(), .document = resolved_doc.move() } };
}
