//! Worker UIA browser-chrome layer: per-request `RequestObservation` cache,
//! address-bar URL / video resolution, foreground focus sampling, and active-document checks.
const std = @import("std");
const builtin = @import("builtin");
const domain = @import("domain");
const youtube = domain.youtube;
const protocol = @import("protocol.zig");
const uia_core = @import("uia_core.zig");
const win = @import("windows.zig");
const sdk = win.sdk;
const object = win.object;
const objectOrNull = win.objectOrNull;
const flag = win.flag;
const string = win.string;

const UiaCore = uia_core.UiaCore;
const Window = uia_core.Window;
const AncestorWalker = uia_core.AncestorWalker;
const ElementArrayIter = uia_core.ElementArrayIter;
const document_control_type = uia_core.document_control_type;
const Video = uia_core.Video;
const transient_focus_wait_ms: u64 = 200;
const transient_focus_poll_ms: u64 = 20;

// ============================================================================
// Per-Request UIA Observation Cache
// ============================================================================

pub const VideoObservation = union(enum) {
    unknown,
    none,
    known: Video,
};

/// Encodes focus, dependent document ownership, video observation, and generation-tagged
/// address-bar verification so upgrading or resetting observations cannot leave stale
/// pointers or inconsistent boolean pairs.
pub const RequestObservation = struct {
    pub const FocusedDoc = union(enum) {
        unknown,
        in_document: win.ComPtr(win.Element),
        no_document,
        outside_window,

        fn deinit(self: *FocusedDoc) void {
            if (self.* == .in_document) self.in_document.deinit();
            self.* = .unknown;
        }
    };

    pub const FocusedDocState = std.meta.Tag(FocusedDoc);

    pub const SampledFocus = struct {
        elem: win.ComPtr(win.Element),
        full: bool,
        doc: FocusedDoc = .unknown,
        fresh_for_commit: bool = true,

        fn deinit(self: *SampledFocus) void {
            self.doc.deinit();
            self.elem.deinit();
        }
    };

    pub const FocusedState = union(enum) {
        unqueried,
        none,
        sampled: SampledFocus,

        fn deinit(self: *FocusedState) void {
            if (self.* == .sampled) self.sampled.deinit();
            self.* = .unqueried;
        }
    };

    focused_state: FocusedState = .unqueried,
    prefer_full_focused: bool = false,
    matched_expected_doc: win.ComPtr(win.Element) = .{},
    active_document: win.ComPtr(win.Element) = .{},
    video_obs: VideoObservation = .unknown,
    verified_address_gen: ?u64 = null,

    pub fn reset(self: *RequestObservation) void {
        self.focused_state.deinit();
        self.matched_expected_doc.deinit();
        self.active_document.deinit();
        self.video_obs = .unknown;
        self.verified_address_gen = null;
    }

    pub fn deinit(self: *RequestObservation) void {
        self.reset();
    }

    pub fn isFocusQueried(self: *const RequestObservation) bool {
        return self.focused_state != .unqueried;
    }

    pub fn resetFocusSample(self: *RequestObservation) void {
        self.focused_state.deinit();
    }

    pub fn isFocusFreshForCommit(self: *const RequestObservation) bool {
        return switch (self.focused_state) {
            .sampled => |s| s.fresh_for_commit,
            .unqueried, .none => false,
        };
    }

    pub fn markFocusStaleForCommit(self: *RequestObservation) void {
        if (self.focused_state == .sampled) {
            self.focused_state.sampled.fresh_for_commit = false;
        }
    }

    pub fn setSampledFocus(self: *RequestObservation, owned_elem: ?*win.Element, full: bool) void {
        self.focused_state.deinit();
        self.matched_expected_doc.deinit();
        self.active_document.deinit();
        if (owned_elem) |el| {
            self.focused_state = .{ .sampled = .{
                .elem = win.ComPtr(win.Element).fromOwned(el),
                .full = full,
                .doc = .unknown,
                .fresh_for_commit = true,
            } };
        } else {
            self.focused_state = .none;
        }
    }

    pub fn cloneFocused(self: *const RequestObservation) win.ComPtr(win.Element) {
        return switch (self.focused_state) {
            .sampled => |s| s.elem.clone(),
            .unqueried, .none => .{},
        };
    }

    pub fn focusedDocState(self: *const RequestObservation) FocusedDocState {
        return switch (self.focused_state) {
            .sampled => |s| std.meta.activeTag(s.doc),
            .unqueried, .none => .unknown,
        };
    }

    pub fn focusedDocument(self: *const RequestObservation) ?*win.Element {
        return switch (self.focused_state) {
            .sampled => |s| switch (s.doc) {
                .in_document => |ptr| ptr.get(),
                else => null,
            },
            .unqueried, .none => null,
        };
    }

    pub fn hasActiveDocument(self: *const RequestObservation) bool {
        return self.active_document.get() != null;
    }

    pub fn recordActiveDocument(self: *RequestObservation, doc: *win.Element) void {
        self.active_document.resetRetained(doc);
    }

    pub fn recordVideo(self: *RequestObservation, value: ?Video) void {
        self.video_obs = if (value) |vid| .{ .known = vid } else .none;
    }

    /// Clears only the cached video observation while keeping `verified_address_gen` intact so
    /// fresh address-bar re-reads skip redundant `NormalizeElement` ownership checks.
    pub fn clearVideo(self: *RequestObservation) void {
        self.video_obs = .unknown;
    }

    pub fn matchesKnownVideo(self: *const RequestObservation, expected: Video) bool {
        return switch (self.video_obs) {
            .known => |vid| std.mem.eql(u8, &vid, &expected),
            .unknown, .none => false,
        };
    }

    pub fn recordAddressVerified(self: *RequestObservation, address_gen: u64) void {
        self.verified_address_gen = if (address_gen != 0) address_gen else null;
    }

    pub fn isAddressVerified(self: *const RequestObservation, address_gen: u64) bool {
        return address_gen != 0 and self.verified_address_gen == address_gen;
    }

    pub fn clearAddressVerified(self: *RequestObservation, address_gen: u64) void {
        if (self.verified_address_gen == address_gen) self.verified_address_gen = null;
    }

    pub fn setFocusedDoc(self: *RequestObservation, next: FocusedDoc) void {
        if (self.focused_state == .sampled) {
            self.focused_state.sampled.doc.deinit();
            self.focused_state.sampled.doc = next;
        } else {
            var owned = next;
            owned.deinit();
        }
    }

    pub fn recordExpectedMatch(self: *RequestObservation, expected: *win.Element, doc: *const win.Element) void {
        if ((self.focusedDocument() == doc) or (self.active_document.get() == doc)) {
            self.matched_expected_doc.resetRetained(expected);
        }
    }

    pub fn matchesExpectedCached(self: *const RequestObservation, expected: *const win.Element, doc: ?*const win.Element) bool {
        if (self.matched_expected_doc.get() != expected) return false;
        if (self.focusedDocument()) |fdoc| {
            if (if (doc) |d| fdoc == d else true) return true;
        }
        if (self.active_document.get()) |adoc| {
            if (if (doc) |d| adoc == d else true) return true;
        }
        return false;
    }
};

// ============================================================================
// Window Tracking & Address-Bar URL Resolution
// ============================================================================

pub fn windowForTracked(core: *UiaCore, hwnd: usize, evicted_stale: ?*bool) !*Window {
    const windows = &core.windows;
    const alive = core.isWindowAlive(hwnd);
    const live_pid: u32 = if (alive) win.windowProcessId(hwnd) else 0;
    const valid_live = alive and (builtin.is_test or live_pid != 0);
    var hit_idx: ?usize = null;
    for (windows.slotsSlice(), 0..) |slot, i| {
        if (slot) |window| {
            if (window.hwnd == hwnd) {
                const pid_mismatch = if (builtin.is_test)
                    (window.window_pid != 0 and live_pid != 0 and window.window_pid != live_pid)
                else
                    (window.window_pid == 0 or live_pid == 0 or window.window_pid != live_pid);
                if (!valid_live or pid_mismatch) {
                    if (evicted_stale) |flag_ptr| flag_ptr.* = true;
                    windows.evictSlot(i);
                } else {
                    windows.touch(i);
                    hit_idx = i;
                }
            } else if (!core.isWindowAlive(window.hwnd)) {
                windows.evictSlot(i);
            }
        }
    }
    if (hit_idx) |i| return &windows.slotsSlice()[i].?;
    if (!valid_live) return error.WindowUnavailable;
    const automation = core.automation.get().?;
    var condition = try win.integerCondition(automation, sdk.UIA_NativeWindowHandlePropertyId, @bitCast(@as(u32, @truncate(hwnd))));
    defer condition.deinit();
    var walker = try object(win.Walker, "CreateTreeWalker", automation, .{condition.get().?});
    errdefer walker.deinit();
    var doc_or_hwnd = try object(win.Condition, "CreateOrCondition", automation, .{ condition.get().?, try core.conditionFor(.document) });
    defer doc_or_hwnd.deinit();
    var document_walker = try object(win.Walker, "CreateTreeWalker", automation, .{doc_or_hwnd.get().?});
    errdefer document_walker.deinit();
    return windows.push(.{
        .hwnd = hwnd,
        .window_pid = live_pid,
        .walker = walker.move(),
        .document_walker = document_walker.move(),
    });
}

// A page can contain an Edit named "Address". Require the target's native
// window in the ancestry before crossing any Document boundary.
fn addressInWindow(core: *UiaCore, window: *Window, element: *win.Element, scratch: std.mem.Allocator) !?struct { check_descendant_focus: bool } {
    const id = try string(scratch, "get_CachedAutomationId", element);
    const name = try string(scratch, "get_CachedName", element);
    if (!youtube.addressLabel(id, name)) return null;

    const cache = try core.cacheFor(.nav);
    const walker = window.document_walker.get() orelse core.control.get().?;
    const max_depth: usize = if (window.document_walker.get() != null) 8 else 30;
    var walk = AncestorWalker.init(walker, cache, element, max_depth);
    defer walk.deinit();
    var check_descendant_focus = false;
    while (walk.node() != null) {
        const role = try walk.controlType();
        if (role == document_control_type) return null;
        if (walk.depth == 0) check_descendant_focus = role == sdk.UIA_ComboBoxControlTypeId;
        if (try walk.nativeHandle() == @as(sdk.UIA_HWND, @ptrFromInt(window.hwnd)))
            return .{ .check_descendant_focus = check_descendant_focus };
        try walk.advance();
    }
    return null;
}

fn currentVideoContext(core: *UiaCore, element: *win.Element, check_descendant_focus: bool, use_existing_cache: bool, scratch: std.mem.Allocator) !?youtube.VideoContext {
    var updated: win.ComPtr(win.Element) = .{};
    defer updated.deinit();
    const cached_el = if (use_existing_cache) element else blk: {
        const cache = try core.cacheFor(.address_value);
        updated = try object(win.Element, "BuildUpdatedCache", element, .{cache});
        break :blk updated.get().?;
    };
    if (try flag("get_CachedIsOffscreen", cached_el)) return error.StaleAddress;
    if (try flag("get_CachedHasKeyboardFocus", cached_el)) return null;
    if (check_descendant_focus) {
        // An editable combo can give keyboard focus to an inner field.
        const condition = try core.conditionFor(.focused_descendant);
        var child = try objectOrNull(win.Element, "FindFirst", element, .{ sdk.TreeScope_Descendants, condition });
        defer child.deinit();
        if (child.get() != null) return null;
    }
    const url = win.addressCached(scratch, cached_el) catch |err| switch (err) {
        error.InvalidElementText => return null,
        else => return err,
    };
    return youtube.videoContext(url);
}

pub const ChromeLookup = union(enum) {
    found: ?youtube.VideoContext,
    exhausted_not_found,
    truncated_or_unsupported,
};

fn findAddressInChrome(
    core: *UiaCore,
    window: *Window,
    root_element: *win.Element,
    address_cache: *win.CacheRequest,
    obs: ?*RequestObservation,
    arena: *std.heap.ArenaAllocator,
) !ChromeLookup {
    const light_cache = try core.cacheFor(.nav);
    const Visitor = struct {
        core: *UiaCore,
        window: *Window,
        address_cache: *win.CacheRequest,
        obs: ?*RequestObservation,
        arena: *std.heap.ArenaAllocator,
        result: ?(?youtube.VideoContext) = null,

        pub fn visit(self: *@This(), child: *win.Element, role: i32) !uia_core.ChromeBfsAction {
            if (role == sdk.UIA_EditControlTypeId or role == sdk.UIA_ComboBoxControlTypeId) blk: {
                const enabled = flag("get_CachedIsEnabled", child) catch |err| if (win.isTransientElementError(err)) false else return err;
                if (!enabled) break :blk;

                _ = self.arena.reset(.retain_capacity);
                const scratch = self.arena.allocator();
                var full = object(win.Element, "BuildUpdatedCache", child, .{self.address_cache}) catch |err|
                    if (win.isTransientElementError(err)) break :blk else return err;
                defer full.deinit();
                const full_el = full.get().?;

                const id = string(scratch, "get_CachedAutomationId", full_el) catch |err| if (win.isTransientElementError(err)) break :blk else return err;
                if (role == sdk.UIA_ComboBoxControlTypeId and !std.mem.eql(u8, id, "urlbar-input")) break :blk;
                const name = string(scratch, "get_CachedName", full_el) catch |err| if (win.isTransientElementError(err)) break :blk else return err;
                if (!youtube.addressLabel(id, name)) break :blk;
                const in_window = self.window.belongs(full_el) catch |err| if (win.isTransientElementError(err)) false else return err;
                if (!in_window) break :blk;
                const is_combo = role == sdk.UIA_ComboBoxControlTypeId;
                const context = currentVideoContext(self.core, full_el, is_combo, true, scratch) catch |err|
                    if (err == error.StaleAddress or win.isTransientElementError(err)) break :blk else return err;
                const gen = self.window.setAddress(full_el, is_combo);
                if (self.obs) |cache| cache.recordAddressVerified(gen);
                self.result = context;
                return .stop;
            }
            return if (role == sdk.UIA_EditControlTypeId) .skip_children else .descend;
        }
    };
    var visitor: Visitor = .{
        .core = core,
        .window = window,
        .address_cache = address_cache,
        .obs = obs,
        .arena = arena,
    };
    return switch (try uia_core.walkChromeBfs(64, true, 256, 14, core, root_element, light_cache, &visitor)) {
        .stopped => .{ .found = visitor.result.? },
        .exhausted => .exhausted_not_found,
        .truncated_or_unsupported => .truncated_or_unsupported,
    };
}

pub fn readVideoObserved(core: *UiaCore, window: *Window, obs: ?*RequestObservation, allocator: std.mem.Allocator) !?Video {
    if (obs) |cache| {
        switch (cache.video_obs) {
            .known => |vid| return vid,
            .none => return null,
            .unknown => {},
        }
    }
    const context = (try readVideoContext(core, window, obs, allocator)) orelse return null;
    return context.id;
}

pub fn readVideoContext(core: *UiaCore, window: *Window, obs: ?*RequestObservation, allocator: std.mem.Allocator) !?youtube.VideoContext {
    var stack = std.heap.stackFallback(4096, allocator);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();

    if (window.address) |*address| {
        if (!core.isWindowAlive(window.hwnd)) {
            window.clearAddress();
            return error.WindowUnavailable;
        }
        const addr_el = address.element.get().?;
        const addr_gen = window.address_gen;
        const already_verified = obs != null and obs.?.isAddressVerified(addr_gen);
        const still_in_window = if (already_verified)
            true
        else
            window.belongs(addr_el) catch |err| if (win.isTransientElementError(err)) false else return err;
        if (still_in_window) {
            if (obs) |cache| cache.recordAddressVerified(addr_gen);
            if (currentVideoContext(core, addr_el, address.check_descendant_focus, false, arena.allocator())) |context| {
                if (obs) |cache| cache.recordVideo(if (context) |c| c.id else null);
                return context;
            } else |err| {
                if (err != error.StaleAddress and !win.isTransientElementError(err)) return err;
            }
        }
        if (obs) |cache| cache.clearAddressVerified(addr_gen);
        window.clearAddress();
    }
    if (!core.isWindowAlive(window.hwnd)) return error.WindowUnavailable;
    var root_element = try core.root(window.hwnd);
    defer root_element.deinit();
    const cache = try core.cacheFor(.address);
    switch (try findAddressInChrome(core, window, root_element.get().?, cache, obs, &arena)) {
        .found => |context| {
            if (obs) |cache_obs| cache_obs.recordVideo(if (context) |c| c.id else null);
            return context;
        },
        .exhausted_not_found => {
            if (obs) |cache_obs| cache_obs.recordVideo(null);
            return null;
        },
        .truncated_or_unsupported => {},
    }
    const address_cond = try core.conditionFor(.address_controls);
    var iter = try ElementArrayIter.init(root_element.get().?, sdk.TreeScope_Descendants, address_cond, cache);
    defer iter.deinit();
    while (try iter.next()) |owned_el| {
        _ = arena.reset(.retain_capacity);
        const scratch = arena.allocator();
        var element_ptr = owned_el;
        defer element_ptr.deinit();
        const element = element_ptr.get().?;
        const matched = (addressInWindow(core, window, element, scratch) catch |err| if (win.isTransientElementError(err)) null else return err) orelse continue;
        const context = currentVideoContext(core, element, matched.check_descendant_focus, true, scratch) catch |err| if (err == error.StaleAddress or win.isTransientElementError(err)) continue else return err;
        const gen = window.setAddress(element, matched.check_descendant_focus);
        if (obs) |cache_obs| {
            cache_obs.recordAddressVerified(gen);
            cache_obs.recordVideo(if (context) |c| c.id else null);
        }
        return context;
    }
    if (obs) |cache_obs| cache_obs.recordVideo(null);
    return null;
}

pub fn foregroundObserved(core: *UiaCore, window: *Window, obs: ?*RequestObservation) !bool {
    if (!window.isForeground()) return false;
    if (obs) |cache| {
        switch (cache.focusedDocState()) {
            .in_document, .no_document => return window.isForeground(),
            .outside_window => return false,
            .unknown => {},
        }
    }
    var element = try observeFocused(core, obs);
    defer element.deinit();
    const el = element.get() orelse return false;
    return (try window.belongs(el)) and window.isForeground();
}

// ============================================================================
// Document Resolution & Active-Page Checks
// ============================================================================

pub const DocumentLookup = enum { foreground, focused_only, browser_context };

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

pub const BudgetedDocument = struct {
    result: ForegroundDocument,
    polled: bool = false,
};

const ForegroundResolve = union(enum) {
    wrong_window,
    changed,
    not_ready,
    transient_focus,
    no_focused_document,
    document: win.ComPtr(win.Element),

    fn toForegroundDocument(self: ForegroundResolve) ForegroundDocument {
        return switch (self) {
            .wrong_window => .wrong_window,
            .changed, .not_ready => .changed,
            .transient_focus, .no_focused_document => .no_focused_document,
            .document => |doc| .{ .document = doc },
        };
    }
};

fn isTransientFocusHost(element: *win.Element) bool {
    const ctrl = win.get(i32, "get_CachedControlType", element, .{}) catch return false;
    return ctrl == sdk.UIA_WindowControlTypeId or ctrl == sdk.UIA_PaneControlTypeId;
}

const UniqueDocumentResult = union(enum) {
    none_yet,
    ambiguous,
    document: win.ComPtr(win.Element),
};

pub const DocumentActiveState = enum { active, wrong_window, changed };

pub fn observeFocused(core: *UiaCore, obs: ?*RequestObservation) !win.ComPtr(win.Element) {
    if (obs) |cache| {
        if (cache.prefer_full_focused) return observeFocusedInput(core, obs);
        if (cache.focused_state == .unqueried) {
            var focused = try core.focusedBuildCache(.nav);
            cache.setSampledFocus(focused.take(), false);
        }
        return cache.cloneFocused();
    }
    return core.focusedBuildCache(.nav);
}

pub fn observeFocusedInput(core: *UiaCore, obs: ?*RequestObservation) !win.ComPtr(win.Element) {
    if (obs) |cache| {
        const need_fetch = switch (cache.focused_state) {
            .unqueried => true,
            .none => false,
            .sampled => |s| !s.full,
        };
        if (need_fetch) {
            var focused = try core.focusedBuildCache(.input);
            cache.setSampledFocus(focused.take(), true);
        }
        return cache.cloneFocused();
    }
    return core.focusedBuildCache(.input);
}

/// Use the outer browser document so an embedded chat keeps the same page identity.
pub fn documentOfWithCache(core: *UiaCore, window: *Window, element: *win.Element) !win.ComPtr(win.Element) {
    return switch (try documentOfDetailed(core, window, element)) {
        .document => |doc| doc,
        .outside_window, .in_window_no_document => .{},
    };
}

pub fn documentOfDetailed(core: *UiaCore, window: *Window, element: *win.Element) !DocumentLookupResult {
    const cache = try core.cacheFor(.nav);
    const walker = window.document_walker.get() orelse core.raw.get().?;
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

fn transientResolveState(window: *const Window, obs: ?*RequestObservation, allow_visible_fallback: bool) ForegroundResolve {
    if (obs) |cache| cache.resetFocusSample();
    if (!window.isForeground()) return .wrong_window;
    return if (!allow_visible_fallback) .transient_focus else .not_ready;
}

fn confirmVisibleDocument(
    window: *const Window,
    obs: ?*RequestObservation,
    doc_el: *win.Element,
    allow_visible_fallback: bool,
    record_focused: bool,
) !ForegroundResolve {
    const offscreen = flag("get_CachedIsOffscreen", doc_el) catch |err| {
        if (win.isTransientElementError(err)) return transientResolveState(window, obs, allow_visible_fallback);
        return err;
    };
    if (offscreen) return if (window.isForeground()) .changed else .wrong_window;
    if (!window.isForeground()) return .wrong_window;
    if (obs) |cache| {
        if (record_focused) cache.setFocusedDoc(.{ .in_document = win.ComPtr(win.Element).initRetained(doc_el) });
        cache.recordActiveDocument(doc_el);
    }
    return .{ .document = win.ComPtr(win.Element).initRetained(doc_el) };
}

fn resolveForegroundDocumentDetailed(core: *UiaCore, window: *Window, obs: ?*RequestObservation, allow_visible_fallback: bool, need_input_props: bool) !ForegroundResolve {
    if (!window.isForeground()) return .wrong_window;
    if (obs) |cache| {
        const doc_state = cache.focusedDocState();
        if (cache.hasActiveDocument() and (allow_visible_fallback or doc_state == .in_document)) {
            return .{ .document = cache.active_document.clone() };
        }
        switch (doc_state) {
            .outside_window => return .wrong_window,
            .in_document => if (cache.focusedDocument()) |doc_el| {
                return confirmVisibleDocument(window, obs, doc_el, allow_visible_fallback, false);
            },
            .no_document => if (!allow_visible_fallback) return .no_focused_document,
            .unknown => {},
        }
    }
    const skip_focused_probe = obs != null and obs.?.focusedDocState() == .no_document;
    if (!skip_focused_probe) {
        var focused_ptr = (if (need_input_props) observeFocusedInput(core, obs) else observeFocused(core, obs)) catch |err| {
            if (win.isTransientElementError(err)) return transientResolveState(window, obs, allow_visible_fallback);
            return err;
        };
        defer focused_ptr.deinit();
        if (focused_ptr.get()) |focused_element| {
            const lookup_res = documentOfDetailed(core, window, focused_element) catch |err| {
                if (win.isTransientElementError(err)) return transientResolveState(window, obs, allow_visible_fallback);
                return err;
            };
            switch (lookup_res) {
                .outside_window => {
                    if (obs) |cache| cache.setFocusedDoc(.outside_window);
                    return .wrong_window;
                },
                .document => |owned_doc| {
                    var doc = owned_doc;
                    defer doc.deinit();
                    return confirmVisibleDocument(window, obs, doc.get().?, allow_visible_fallback, true);
                },
                .in_window_no_document => {
                    if (isTransientFocusHost(focused_element)) {
                        if (!allow_visible_fallback) {
                            return if (window.isForeground()) .transient_focus else .wrong_window;
                        }
                        if (obs) |cache| cache.resetFocusSample();
                    } else {
                        if (obs) |cache| cache.setFocusedDoc(.no_document);
                    }
                },
            }
        } else {
            if (!allow_visible_fallback) {
                return if (window.isForeground()) .transient_focus else .wrong_window;
            }
            if (obs) |cache| cache.resetFocusSample();
        }
    }
    if (!allow_visible_fallback) {
        return if (window.isForeground()) .no_focused_document else .wrong_window;
    }
    const visible_res = uniqueVisibleDocumentDetailed(core, window) catch |err| {
        if (win.isTransientElementError(err)) return transientResolveState(window, obs, allow_visible_fallback);
        return err;
    };
    return switch (visible_res) {
        .document => |owned_doc| blk: {
            var doc = owned_doc;
            defer doc.deinit();
            if (!window.isForeground()) break :blk .wrong_window;
            const doc_el = doc.get().?;
            if (obs) |cache| cache.recordActiveDocument(doc_el);
            break :blk .{ .document = doc.move() };
        },
        .none_yet => if (window.isForeground()) .not_ready else .wrong_window,
        .ambiguous => if (window.isForeground()) .changed else .wrong_window,
    };
}

pub fn resolveForegroundDocument(core: *UiaCore, window: *Window, obs: ?*RequestObservation) !ForegroundDocument {
    const need_input_props = obs != null and obs.?.prefer_full_focused;
    return (try resolveForegroundDocumentDetailed(core, window, obs, true, need_input_props)).toForegroundDocument();
}

fn pollForegroundDocument(
    core: *UiaCore,
    window: *Window,
    obs: *RequestObservation,
    budget: *protocol.WaitBudget,
    polled: *bool,
    allow_visible_fallback: bool,
    need_input_props: bool,
    retry_transient: bool,
    timeout_result: ForegroundDocument,
) !BudgetedDocument {
    while (true) {
        if (!window.isForeground()) return .{ .result = .wrong_window, .polled = polled.* };
        switch (budget.sleepNext()) {
            .continued => polled.* = true,
            .timed_out => break,
            .cancelled => return .{ .result = .cancelled, .polled = polled.* },
        }
        if (!window.isForeground()) return .{ .result = .wrong_window, .polled = polled.* };
        obs.reset();
        switch (try resolveForegroundDocumentDetailed(core, window, obs, allow_visible_fallback, need_input_props)) {
            .wrong_window => return .{ .result = .wrong_window, .polled = polled.* },
            .changed => return .{ .result = .changed, .polled = polled.* },
            .no_focused_document => return .{ .result = .no_focused_document, .polled = polled.* },
            .document => |doc| return .{ .result = .{ .document = doc }, .polled = polled.* },
            .transient_focus => if (!retry_transient) return .{ .result = .no_focused_document, .polled = polled.* },
            .not_ready => {},
        }
    }
    return .{ .result = if (window.isForeground()) timeout_result else .wrong_window, .polled = polled.* };
}

pub fn findDocumentObservedBudgeted(
    core: *UiaCore,
    window: *Window,
    lookup: DocumentLookup,
    obs: *RequestObservation,
    initial_budget: protocol.WaitBudget,
) !BudgetedDocument {
    const hwnd: sdk.HWND = @ptrFromInt(window.hwnd);
    var budget = initial_budget;
    var polled = false;
    switch (budget.checkBeforeStep()) {
        .continued => {},
        .timed_out => return .{ .result = .changed, .polled = polled },
        .cancelled => return .{ .result = .cancelled, .polled = polled },
    }
    try budget.start();
    if (window.isForeground()) {
        const allow_visible_fallback = lookup != .focused_only;
        const need_input_props = lookup == .focused_only or obs.prefer_full_focused;
        const first = try resolveForegroundDocumentDetailed(core, window, obs, allow_visible_fallback, need_input_props);
        if (first == .transient_focus) {
            var transient_budget = protocol.WaitBudget.fromToken(
                initial_budget.exec,
                @min(initial_budget.max_wait_ms, transient_focus_wait_ms),
                @min(initial_budget.poll_ms, transient_focus_poll_ms),
            );
            try transient_budget.start();
            return pollForegroundDocument(core, window, obs, &transient_budget, &polled, false, need_input_props, true, .no_focused_document);
        }
        if (first != .not_ready) {
            return .{ .result = first.toForegroundDocument(), .polled = polled };
        }
        return pollForegroundDocument(core, window, obs, &budget, &polled, allow_visible_fallback, need_input_props, false, .changed);
    }
    if (lookup != .browser_context or win.core.IsWindowVisible(hwnd) == 0 or win.core.IsIconic(hwnd) != 0) {
        return .{ .result = .wrong_window, .polled = polled };
    }
    while (true) {
        const visible: UniqueDocumentResult = uniqueVisibleDocumentDetailed(core, window) catch |err|
            if (win.isTransientElementError(err)) .none_yet else return err;
        switch (visible) {
            .document => |doc| return .{ .result = .{ .document = doc }, .polled = polled },
            .ambiguous => return .{ .result = .changed, .polled = polled },
            .none_yet => {},
        }
        if (win.core.IsWindowVisible(hwnd) == 0 or win.core.IsIconic(hwnd) != 0) return .{ .result = .wrong_window, .polled = polled };
        switch (budget.sleepNext()) {
            .continued => {
                polled = true;
                obs.reset();
            },
            .timed_out => return .{ .result = .changed, .polled = polled },
            .cancelled => return .{ .result = .cancelled, .polled = polled },
        }
        if (win.core.IsWindowVisible(hwnd) == 0 or win.core.IsIconic(hwnd) != 0) return .{ .result = .wrong_window, .polled = polled };
    }
}

fn considerVisibleDocumentCandidate(
    core: *UiaCore,
    window: *Window,
    candidate: *win.Element,
    found: *win.ComPtr(win.Element),
) !enum { ok, ambiguous } {
    const candidate_offscreen = flag("get_CachedIsOffscreen", candidate) catch |err| if (win.isTransientElementError(err)) return .ok else return err;
    if (candidate_offscreen) return .ok;
    var outer = documentOfWithCache(core, window, candidate) catch |err| if (win.isTransientElementError(err)) return .ok else return err;
    defer outer.deinit();
    const outer_el = outer.get() orelse return .ok;
    if (outer_el != candidate) {
        const outer_offscreen = flag("get_CachedIsOffscreen", outer_el) catch |err| if (win.isTransientElementError(err)) return .ok else return err;
        if (outer_offscreen) return .ok;
    }
    if (found.get()) |previous| {
        switch (try core.sameOrStale(previous, outer_el)) {
            .equal => {},
            .stale => found.reset(outer.take()),
            .not_equal => return .ambiguous,
        }
    } else {
        found.* = outer.move();
    }
    return .ok;
}

fn uniqueVisibleDocumentDetailed(core: *UiaCore, window: *Window) !UniqueDocumentResult {
    var root_element = try core.root(window.hwnd);
    defer root_element.deinit();
    const cache = try core.cacheFor(.nav);

    const Visitor = struct {
        core: *UiaCore,
        window: *Window,
        found: win.ComPtr(win.Element) = .{},
        ambiguous: bool = false,

        pub fn visit(self: *@This(), child: *win.Element, role: i32) !uia_core.ChromeBfsAction {
            if (role == document_control_type) {
                if (try considerVisibleDocumentCandidate(self.core, self.window, child, &self.found) == .ambiguous) {
                    self.ambiguous = true;
                    return .stop;
                }
                return .skip_children;
            }
            if (role == sdk.UIA_EditControlTypeId or role == sdk.UIA_ComboBoxControlTypeId) return .skip_children;
            return .descend;
        }
    };
    var visitor: Visitor = .{ .core = core, .window = window };
    defer visitor.found.deinit();

    switch (try uia_core.walkChromeBfs(64, false, 256, 14, core, root_element.get().?, cache, &visitor)) {
        .stopped => if (visitor.ambiguous) return .ambiguous,
        .exhausted => return if (visitor.found.get() != null) .{ .document = visitor.found.move() } else .none_yet,
        .truncated_or_unsupported => {},
    }

    const condition = try core.conditionFor(.visible_document);
    var iter = try ElementArrayIter.init(root_element.get().?, sdk.TreeScope_Descendants, condition, cache);
    defer iter.deinit();
    var found: win.ComPtr(win.Element) = .{};
    defer found.deinit();
    while (try iter.next()) |cand_owned| {
        var candidate_ptr = cand_owned;
        defer candidate_ptr.deinit();
        if (try considerVisibleDocumentCandidate(core, window, candidate_ptr.get().?, &found) == .ambiguous) return .ambiguous;
    }
    return if (found.get() != null) .{ .document = found.move() } else .none_yet;
}

pub fn documentActiveStateObserved(core: *UiaCore, window: *Window, expected: *win.Element, obs: ?*RequestObservation) !DocumentActiveState {
    if (obs) |cache| {
        if (cache.matchesExpectedCached(expected, null)) {
            return if (window.isForeground()) .active else .wrong_window;
        }
    }
    return switch (try resolveForegroundDocument(core, window, obs)) {
        .wrong_window => .wrong_window,
        .changed, .cancelled, .no_focused_document => .changed,
        .document => |owned_doc| {
            var doc = owned_doc;
            defer doc.deinit();
            const doc_el = doc.get().?;
            const same_res = try core.sameOrStale(expected, doc_el);
            if (!window.isForeground()) return .wrong_window;
            if (same_res == .equal) {
                if (obs) |cache| cache.recordExpectedMatch(expected, doc_el);
                return .active;
            }
            return .changed;
        },
    };
}

pub fn inDocumentCached(core: *UiaCore, window: *Window, element: *win.Element, expected: *win.Element) !bool {
    var current = try documentOfWithCache(core, window, element);
    defer current.deinit();
    const doc = current.get() orelse return false;
    return try core.sameOrStale(expected, doc) == .equal;
}
