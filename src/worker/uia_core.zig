//! Worker UIA core: unified `UiaCore` (automation session handles, compressed 8-kind CacheRequest
//! table, lazy UIA Conditions, Window LRU), Window/Address state, AncestorWalker, ElementArrayIter, and Chrome BFS.
const std = @import("std");
const builtin = @import("builtin");
const spec_constants = @import("spec_constants");
const domain = @import("domain");
const protocol = @import("protocol.zig");
const win = @import("windows.zig");
const sdk = win.sdk;
const objectOrNull = win.objectOrNull;
const object = win.object;
const string = win.string;

pub const document_control_type = sdk.UIA_DocumentControlTypeId;
pub const Video = domain.youtube.VideoId;
pub const max_dom_ancestor_depth: usize = 45;

pub const SameResult = enum {
    equal,
    not_equal,
    stale,
};

pub const CacheKind = enum {
    /// Zero-BSTR navigation / document / chrome-BFS / light focus probe.
    nav,
    /// Zero-BSTR editable focus confirmation (`stillFocused` / editable host parent).
    focus_edit,
    /// Full input identification (`focusedInput` / `findChat`).
    input,
    /// Cold browser address-bar discovery.
    address,
    /// Hot address-bar URL re-read (3 properties + ValuePattern).
    address_value,
    /// Lean DOM ancestor classification walk (no Name / RuntimeId).
    ancestor,
    /// Wide-scan reaction/launcher inspection without `RuntimeId` SAFEARRAY marshaling.
    reaction_scan,
    /// Matched reaction group lookup/validation (requires `RuntimeId` deduplication).
    reaction,
    /// Reaction invocation (`reaction_send` + cached button refresh with Invoke/LegacyIAccessible).
    reaction_send,
};

const CacheSpec = struct {
    properties: []const i32,
    patterns: []const i32 = &.{},
};

const cache_specs = std.EnumArray(CacheKind, CacheSpec).init(.{
    .nav = .{
        .properties = &.{
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
        },
    },
    .focus_edit = .{
        .properties = &.{
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_HasKeyboardFocusPropertyId,
            sdk.UIA_ValueIsReadOnlyPropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
        },
        .patterns = &.{ sdk.UIA_ValuePatternId, sdk.UIA_TextPatternId },
    },
    .input = .{
        .properties = &.{
            sdk.UIA_HasKeyboardFocusPropertyId,
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_NamePropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
            sdk.UIA_ValueIsReadOnlyPropertyId,
        },
        .patterns = &.{ sdk.UIA_ValuePatternId, sdk.UIA_TextPatternId },
    },
    .address = .{
        .properties = &.{
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_NamePropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_HasKeyboardFocusPropertyId,
            sdk.UIA_ValueValuePropertyId,
        },
        .patterns = &.{sdk.UIA_ValuePatternId},
    },
    .address_value = .{
        .properties = &.{
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_HasKeyboardFocusPropertyId,
            sdk.UIA_ValueValuePropertyId,
        },
        .patterns = &.{sdk.UIA_ValuePatternId},
    },
    .ancestor = .{
        .properties = &.{
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_IsOffscreenPropertyId,
        },
    },
    .reaction_scan = .{
        .properties = &.{
            sdk.UIA_NamePropertyId,
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_IsEnabledPropertyId,
        },
    },
    .reaction = .{
        .properties = &.{
            sdk.UIA_NamePropertyId,
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_NativeWindowHandlePropertyId,
            sdk.UIA_RuntimeIdPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_IsEnabledPropertyId,
        },
    },
    .reaction_send = .{
        .properties = &.{
            sdk.UIA_NamePropertyId,
            sdk.UIA_AutomationIdPropertyId,
            sdk.UIA_ClassNamePropertyId,
            sdk.UIA_ControlTypePropertyId,
            sdk.UIA_RuntimeIdPropertyId,
            sdk.UIA_IsOffscreenPropertyId,
            sdk.UIA_IsEnabledPropertyId,
            sdk.UIA_LegacyIAccessibleRolePropertyId,
        },
        .patterns = &.{ sdk.UIA_InvokePatternId, sdk.UIA_LegacyIAccessiblePatternId },
    },
});

pub const ConditionKind = enum {
    control_view,
    focused_descendant,
    document,
    visible_document,
    address_controls,
    chat,
    launcher,
    reaction_capture,
};

pub const RootScope = struct {
    element: *win.Element,
    owned: win.ComPtr(win.Element) = .{},

    pub fn deinit(self: *RootScope) void {
        self.owned.deinit();
    }
};

pub const UiaCore = struct {
    automation: win.ComPtr(win.Automation),
    raw: win.ComPtr(win.Walker),
    control: win.ComPtr(win.Walker),
    windows: WindowLru = .{},
    cold_document_wait_ms: u64 = protocol.cold_document_wait_ms,
    cold_document_poll_ms: u64 = protocol.cold_document_poll_ms,
    caches: std.EnumArray(CacheKind, win.ComPtr(win.CacheRequest)) = std.EnumArray(CacheKind, win.ComPtr(win.CacheRequest)).initFill(.{}),
    conditions: std.EnumArray(ConditionKind, win.ComPtr(win.Condition)) = std.EnumArray(ConditionKind, win.ComPtr(win.Condition)).initFill(.{}),
    window_alive_fn: if (builtin.is_test) *const fn (usize) bool else void = if (builtin.is_test) win.isWindowAlive else {},
    com_initialized: bool = false,

    pub fn init() !UiaCore {
        const raw_automation = try win.acquire();
        var automation = win.ComPtr(win.Automation).fromOwned(raw_automation);
        errdefer {
            automation.deinit();
            win.core.CoUninitialize();
        }
        var raw = try object(win.Walker, "get_RawViewWalker", automation.get().?, .{});
        errdefer raw.deinit();
        var control = try object(win.Walker, "get_ControlViewWalker", automation.get().?, .{});
        errdefer control.deinit();
        return .{
            .automation = automation.move(),
            .raw = raw.move(),
            .control = control.move(),
            .com_initialized = true,
        };
    }

    /// Re-initializes COM/UIA objects and invalidates cached window/condition/cache handles
    /// after fatal COM disconnection (`AutomationDisconnected`).
    pub fn reinit(self: *UiaCore) !void {
        const cold_wait = self.cold_document_wait_ms;
        const cold_poll = self.cold_document_poll_ms;
        const alive_fn = self.window_alive_fn;
        self.deinit();
        var next = try UiaCore.init();
        next.cold_document_wait_ms = cold_wait;
        next.cold_document_poll_ms = cold_poll;
        next.window_alive_fn = alive_fn;
        self.* = next;
    }

    pub fn isReady(self: *const UiaCore) bool {
        return self.automation.get() != null;
    }

    pub fn deinit(self: *UiaCore) void {
        self.windows.clear();
        for (&self.conditions.values) |*slot| slot.deinit();
        for (&self.caches.values) |*slot| slot.deinit();
        self.control.deinit();
        self.raw.deinit();
        self.automation.deinit();
        if (self.com_initialized) {
            self.com_initialized = false;
            win.core.CoUninitialize();
        }
    }

    pub fn cacheFor(self: *UiaCore, kind: CacheKind) !*win.CacheRequest {
        const slot = self.caches.getPtr(kind);
        if (slot.get()) |cached| return cached;
        const spec = cache_specs.get(kind);
        slot.* = try win.cacheRequestWithPatterns(self.automation.get().?, spec.properties, spec.patterns);
        return slot.get().?;
    }

    pub fn conditionFor(self: *UiaCore, kind: ConditionKind) !*win.Condition {
        const slot = self.conditions.getPtr(kind);
        if (slot.get()) |cached| return cached;
        const automation = self.automation.get().?;
        slot.* = switch (kind) {
            .control_view => try object(win.Condition, "get_ControlViewCondition", automation, .{}),
            .focused_descendant => try win.booleanCondition(automation, sdk.UIA_HasKeyboardFocusPropertyId),
            .document => try win.integerCondition(automation, sdk.UIA_ControlTypePropertyId, document_control_type),
            .visible_document => blk: {
                const doc = try self.conditionFor(.document);
                var onscreen = try win.booleanConditionValue(automation, sdk.UIA_IsOffscreenPropertyId, false);
                defer onscreen.deinit();
                break :blk try object(win.Condition, "CreateAndCondition", automation, .{ doc, onscreen.get().? });
            },
            .address_controls => blk: {
                var edit = try win.integerCondition(automation, sdk.UIA_ControlTypePropertyId, sdk.UIA_EditControlTypeId);
                defer edit.deinit();
                // Some browser chrome exposes the address input as a ComboBox with a known ID.
                var combo = try win.integerCondition(automation, sdk.UIA_ControlTypePropertyId, sdk.UIA_ComboBoxControlTypeId);
                defer combo.deinit();
                var urlbar = try win.textCondition(automation, sdk.UIA_AutomationIdPropertyId, "urlbar-input");
                defer urlbar.deinit();
                var address_combo = try object(win.Condition, "CreateAndCondition", automation, .{ combo.get().?, urlbar.get().? });
                defer address_combo.deinit();
                var controls = try object(win.Condition, "CreateOrCondition", automation, .{ edit.get().?, address_combo.get().? });
                defer controls.deinit();
                break :blk try win.enabledVisibleCondition(automation, controls.get().?);
            },
            .chat => blk: {
                var focusable = try win.booleanCondition(automation, sdk.UIA_IsKeyboardFocusablePropertyId);
                defer focusable.deinit();
                var value = try win.booleanCondition(automation, sdk.UIA_IsValuePatternAvailablePropertyId);
                defer value.deinit();
                var text = try win.booleanCondition(automation, sdk.UIA_IsTextPatternAvailablePropertyId);
                defer text.deinit();
                var editable = try object(win.Condition, "CreateOrCondition", automation, .{ value.get().?, text.get().? });
                defer editable.deinit();
                var base = try object(win.Condition, "CreateAndCondition", automation, .{ focusable.get().?, editable.get().? });
                defer base.deinit();
                break :blk try win.enabledVisibleCondition(automation, base.get().?);
            },
            .launcher => blk: {
                var button = try win.integerCondition(automation, sdk.UIA_ControlTypePropertyId, sdk.UIA_ButtonControlTypeId);
                defer button.deinit();
                var panel = try win.textCondition(automation, sdk.UIA_AutomationIdPropertyId, "reaction-control-panel");
                defer panel.deinit();
                var base = try object(win.Condition, "CreateOrCondition", automation, .{ button.get().?, panel.get().? });
                defer base.deinit();
                break :blk try win.enabledVisibleCondition(automation, base.get().?);
            },
            .reaction_capture => blk: {
                var invoke = try win.booleanCondition(automation, sdk.UIA_IsInvokePatternAvailablePropertyId);
                defer invoke.deinit();
                var button = try win.integerCondition(automation, sdk.UIA_ControlTypePropertyId, sdk.UIA_ButtonControlTypeId);
                defer button.deinit();
                var base = try object(win.Condition, "CreateOrCondition", automation, .{ invoke.get().?, button.get().? });
                defer base.deinit();
                break :blk try win.enabledVisibleCondition(automation, base.get().?);
            },
        };
        return slot.get().?;
    }

    pub fn evictWindow(self: *UiaCore, hwnd: usize) void {
        for (self.windows.slots, 0..) |slot, i| {
            if (slot) |w| {
                if (w.hwnd == hwnd) {
                    self.windows.evictSlot(i);
                    return;
                }
            }
        }
    }

    pub fn isWindowAlive(self: *const UiaCore, hwnd: usize) bool {
        if (builtin.is_test) return self.window_alive_fn(hwnd);
        return win.isWindowAlive(hwnd);
    }

    pub fn root(self: *UiaCore, hwnd: usize) !win.ComPtr(win.Element) {
        return object(win.Element, "ElementFromHandle", self.automation.get().?, .{@as(sdk.UIA_HWND, @ptrFromInt(hwnd))});
    }

    pub fn resolveRoot(self: *UiaCore, page: ?*win.Element, hwnd: usize) !RootScope {
        if (page) |p| return .{ .element = p };
        var owned = try self.root(hwnd);
        return .{ .element = owned.get().?, .owned = owned.move() };
    }

    pub fn focusedBuildCache(self: *UiaCore, kind: CacheKind) !win.ComPtr(win.Element) {
        const cache = try self.cacheFor(kind);
        return objectOrNull(win.Element, "GetFocusedElementBuildCache", self.automation.get().?, .{cache});
    }

    pub fn same(self: *UiaCore, a: *win.Element, b: *win.Element) !bool {
        if (a == b) return true;
        return try win.get(sdk.BOOL, "CompareElements", self.automation.get().?, .{ a, b }) != sdk.FALSE;
    }

    /// 3-way element comparison that classifies `error.ElementNotAvailable` as `.stale`
    /// while propagating fatal COM errors (`AutomationDisconnected`, `AutomationTimeout`, etc.).
    pub fn sameOrStale(self: *UiaCore, a: *win.Element, b: *win.Element) !SameResult {
        if (a == b) return .equal;
        const matched = win.get(sdk.BOOL, "CompareElements", self.automation.get().?, .{ a, b }) catch |err| switch (err) {
            error.ElementNotAvailable => return .stale,
            else => return err,
        };
        return if (matched != sdk.FALSE) .equal else .not_equal;
    }
};

// ============================================================================
// Window State, Tree Walkers, and Chrome BFS
// ============================================================================

/// Shared set of browser-chrome leaf control types that never host an address bar or a nested Document.
pub fn isChromeBaseLeafRole(role: i32) bool {
    return role == sdk.UIA_TabControlTypeId or
        role == sdk.UIA_TabItemControlTypeId or
        role == sdk.UIA_ButtonControlTypeId or
        role == sdk.UIA_TextControlTypeId or
        role == sdk.UIA_ImageControlTypeId or
        role == sdk.UIA_CheckBoxControlTypeId or
        role == sdk.UIA_HyperlinkControlTypeId or
        role == sdk.UIA_ListItemControlTypeId or
        role == sdk.UIA_MenuControlTypeId or
        role == sdk.UIA_MenuBarControlTypeId or
        role == sdk.UIA_MenuItemControlTypeId or
        role == sdk.UIA_RadioButtonControlTypeId or
        role == sdk.UIA_ScrollBarControlTypeId or
        role == sdk.UIA_StatusBarControlTypeId or
        role == sdk.UIA_ToolTipControlTypeId or
        role == sdk.UIA_ThumbControlTypeId or
        role == sdk.UIA_TitleBarControlTypeId or
        role == sdk.UIA_SeparatorControlTypeId;
}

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
    /// Monotonically incremented whenever `address` is replaced or cleared so `RequestObservation`
    /// can validate address ownership without ABA pointer aliasing.
    address_gen: u64 = 0,
    window_pid: u32 = 0,
    browser_pid: u32 = 0,
    browser_len: u8 = 0,
    browser_buf: [spec_constants.max_browser_name_bytes]u8 = undefined,
    test_foreground: if (builtin.is_test) ?bool else void = if (builtin.is_test) null else {},

    pub fn deinit(self: *Window) void {
        self.clearAddress();
        self.document_walker.deinit();
        self.walker.deinit();
    }

    pub fn nextAddressGen(self: *Window) u64 {
        self.address_gen +%= 1;
        if (self.address_gen == 0) self.address_gen = 1;
        return self.address_gen;
    }

    pub fn setAddress(self: *Window, element: *win.Element, check_descendant_focus: bool) u64 {
        if (self.address) |*existing| existing.deinit();
        self.address = .{
            .element = win.ComPtr(win.Element).initRetained(element),
            .check_descendant_focus = check_descendant_focus,
        };
        return self.nextAddressGen();
    }

    pub fn clearAddress(self: *Window) void {
        if (self.address) |*existing| {
            existing.deinit();
            self.address = null;
            _ = self.nextAddressGen();
        }
    }

    pub fn isForeground(self: Window) bool {
        if (builtin.is_test) if (self.test_foreground) |forced| return forced;
        return self.hwnd != 0 and @intFromPtr(win.core.GetForegroundWindow()) == self.hwnd;
    }

    pub fn belongs(self: Window, element: *win.Element) !bool {
        var normalized = try objectOrNull(win.Element, "NormalizeElement", self.walker.get().?, .{element});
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

/// Generic address-stable fixed-capacity LRU cache shared by `WindowLru` and `PageSessionCache`.
pub fn FixedLru(comptime T: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        pub const slot_count = capacity;

        slots: [capacity]?T = @splat(null),
        ticks: [capacity]u64 = @splat(0),
        len: usize = 0,
        clock: u64 = 0,

        pub fn touch(self: *Self, idx: usize) void {
            self.clock +|= 1;
            self.ticks[idx] = self.clock;
        }

        pub fn selectSlot(self: *const Self) struct { idx: usize, occupied: bool } {
            var idx: usize = 0;
            var oldest_tick: u64 = std.math.maxInt(u64);
            for (self.slots, 0..) |slot, i| {
                if (slot == null) return .{ .idx = i, .occupied = false };
                if (self.ticks[i] < oldest_tick) {
                    oldest_tick = self.ticks[i];
                    idx = i;
                }
            }
            return .{ .idx = idx, .occupied = true };
        }

        pub fn evictSlot(self: *Self, idx: usize) void {
            if (self.slots[idx]) |*item| {
                item.deinit();
                self.slots[idx] = null;
                self.ticks[idx] = 0;
                self.len -= 1;
            }
        }

        pub fn clear(self: *Self) void {
            for (0..capacity) |i| self.evictSlot(i);
        }

        pub fn push(self: *Self, item: T) *T {
            const picked = self.selectSlot();
            if (picked.occupied) self.evictSlot(picked.idx);
            self.len += 1;
            self.slots[picked.idx] = item;
            self.touch(picked.idx);
            return &self.slots[picked.idx].?;
        }
    };
}

pub const WindowLru = FixedLru(Window, spec_constants.address_cache_max);

/// Cached-only ancestor walker over UIA trees. Callers supply an already-cached starting element.
pub const AncestorWalker = struct {
    walker: *win.Walker,
    cache: *win.CacheRequest,
    current: win.ComPtr(win.Element),
    depth: usize = 0,
    max_depth: usize,
    switched: bool = false,
    exec: protocol.ExecutionToken = .{},
    stop_hwnd: ?sdk.UIA_HWND = null,
    stop_at_document: bool = false,

    pub fn init(walker: *win.Walker, cache: *win.CacheRequest, start: *win.Element, max_depth: usize, exec: protocol.ExecutionToken) AncestorWalker {
        return .{
            .walker = walker,
            .cache = cache,
            .current = win.ComPtr(win.Element).initRetained(start),
            .max_depth = max_depth,
            .exec = exec,
        };
    }

    /// Starts walking from the first parent of `start` (skipping `start` itself).
    pub fn initParent(walker: *win.Walker, cache: *win.CacheRequest, start: *win.Element, max_depth: usize, exec: protocol.ExecutionToken) !AncestorWalker {
        try exec.checkAbort();
        var parent = try objectOrNull(win.Element, "GetParentElementBuildCache", walker, .{ start, cache });
        return .{
            .walker = walker,
            .cache = cache,
            .current = parent.move(),
            .max_depth = max_depth,
            .exec = exec,
        };
    }

    /// Walks from `start` up to `max_ascent` parents (inclusive of `start` at depth 0),
    /// stopping before crossing a Document or `window.hwnd` boundary.
    pub fn initHostBounded(
        core: *UiaCore,
        window: *const Window,
        cache_kind: CacheKind,
        start: *win.Element,
        max_ascent: usize,
        exec: protocol.ExecutionToken,
    ) !AncestorWalker {
        return .{
            .walker = core.raw.get().?,
            .cache = try core.cacheFor(cache_kind),
            .current = win.ComPtr(win.Element).initRetained(start),
            .max_depth = max_ascent + 1,
            .exec = exec,
            .stop_hwnd = @as(sdk.UIA_HWND, @ptrFromInt(window.hwnd)),
            .stop_at_document = true,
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
        try self.exec.checkAbort();
        const el = self.current.get() orelse return;
        if (self.depth + 1 >= self.max_depth) {
            self.current.deinit();
            self.depth += 1;
            return;
        }
        // Check stop boundaries on the initial node before ascending so a focused Document
        // or top-level window HWND never crosses out into browser chrome at depth 0.
        // Nodes at depth >= 1 were already checked as `parent` before advancing.
        if (self.depth == 0) {
            if (self.stop_at_document and try win.get(i32, "get_CachedControlType", el, .{}) == document_control_type) {
                self.current.deinit();
                self.depth += 1;
                return;
            }
            if (self.stop_hwnd) |hwnd| {
                if (try win.get(sdk.UIA_HWND, "get_CachedNativeWindowHandle", el, .{}) == hwnd) {
                    self.current.deinit();
                    self.depth += 1;
                    return;
                }
            }
        }
        var next = try objectOrNull(win.Element, "GetParentElementBuildCache", self.walker, .{ el, self.cache });
        defer next.deinit();
        if (next.get()) |parent| {
            if (self.stop_at_document and try win.get(i32, "get_CachedControlType", parent, .{}) == document_control_type) {
                self.current.deinit();
                self.depth += 1;
                return;
            }
            if (self.stop_hwnd) |hwnd| {
                if (try win.get(sdk.UIA_HWND, "get_CachedNativeWindowHandle", parent, .{}) == hwnd) {
                    self.current.deinit();
                    self.depth += 1;
                    return;
                }
            }
        }
        self.current.reset(next.take());
        self.depth += 1;
    }

    /// Switches to a sparser walker (e.g. `document_walker`) and cache at most once per walk,
    /// resetting `depth` so deep DOM trees cannot exhaust the ancestor step budget right after
    /// switching while guaranteeing termination even on pathological UIA trees.
    pub fn switchWalkerOnce(self: *AncestorWalker, walker: *win.Walker, cache: *win.CacheRequest) bool {
        if (self.switched) return false;
        self.walker = walker;
        self.cache = cache;
        self.depth = 0;
        self.switched = true;
        return true;
    }

    pub fn switchToDocumentWalker(self: *AncestorWalker, core: *UiaCore, window: *const Window, fallback_nav_cache: bool) !void {
        if (self.switched) return;
        if (window.document_walker.get()) |doc_walker| {
            _ = self.switchWalkerOnce(doc_walker, try core.cacheFor(.nav));
        } else if (fallback_nav_cache) {
            self.cache = try core.cacheFor(.nav);
        }
    }
};

/// Reusable RAII iterator over `FindAllBuildCache` results that automatically skips
/// transient per-element UIA errors (`ElementNotAvailable`, etc.) while propagating fatal COM errors.
pub const ElementArrayIter = struct {
    list: win.ComPtr(win.Elements) = .{},
    index: i32 = 0,
    len: i32 = 0,

    pub fn init(root: *win.Element, scope: sdk.TreeScope, condition: *win.Condition, cache: *win.CacheRequest) !ElementArrayIter {
        var list = try object(win.Elements, "FindAllBuildCache", root, .{ scope, condition, cache });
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
            return object(win.Element, "GetElement", list, .{idx}) catch |err| {
                if (win.isTransientElementError(err)) continue;
                return err;
            };
        }
        return null;
    }
};

/// Shared bounded ring-buffer BFS queue for browser-chrome traversal.
pub fn ChromeBfs(comptime queue_cap: usize) type {
    return struct {
        const Self = @This();

        pub const Entry = struct {
            element: win.ComPtr(win.Element),
            depth: usize,
        };

        queue: [queue_cap]Entry = undefined,
        head: usize = 0,
        count: usize = 0,
        expanded: usize = 0,
        max_containers: usize,
        max_depth: usize,
        truncated: bool = false,

        pub fn init(root_element: *win.Element, max_containers: usize, max_depth: usize) Self {
            var self: Self = .{ .max_containers = max_containers, .max_depth = max_depth };
            self.queue[0] = .{ .element = win.ComPtr(win.Element).initRetained(root_element), .depth = 0 };
            self.count = 1;
            return self;
        }

        pub fn deinit(self: *Self) void {
            var k: usize = 0;
            while (k < self.count) : (k += 1) {
                self.queue[(self.head + k) % queue_cap].element.deinit();
            }
            self.count = 0;
        }

        pub fn pop(self: *Self) ?Entry {
            if (self.count == 0 or self.expanded >= self.max_containers) return null;
            const entry = self.queue[self.head];
            self.head = (self.head + 1) % queue_cap;
            self.count -= 1;
            self.expanded += 1;
            return entry;
        }

        pub fn enqueueChild(self: *Self, child: *win.ComPtr(win.Element), next_depth: usize) void {
            if (next_depth < self.max_depth and self.count < queue_cap and self.expanded + self.count < self.max_containers) {
                self.queue[(self.head + self.count) % queue_cap] = .{ .element = child.move(), .depth = next_depth };
                self.count += 1;
            } else {
                self.truncated = true;
            }
        }

        pub fn isTruncated(self: *const Self) bool {
            return self.truncated or self.count > 0;
        }
    };
}

pub const ChromeBfsAction = enum { stop, skip_children, descend };
pub const ChromeBfsOutcome = enum { stopped, exhausted, truncated_or_unsupported };

pub fn walkChromeBfs(
    comptime queue_cap: usize,
    comptime skip_documents: bool,
    max_containers: usize,
    max_depth: usize,
    core: *UiaCore,
    root_element: *win.Element,
    cache: *win.CacheRequest,
    exec: protocol.ExecutionToken,
    visitor: anytype,
) !ChromeBfsOutcome {
    try exec.checkAbort();
    const automation = core.automation.get() orelse return .truncated_or_unsupported;
    if (root_element.lpVtbl.*.FindAllBuildCache == null or automation.lpVtbl.*.get_ControlViewCondition == null) {
        return .truncated_or_unsupported;
    }
    const control_cond = try core.conditionFor(.control_view);
    var bfs = ChromeBfs(queue_cap).init(root_element, max_containers, max_depth);
    defer bfs.deinit();

    var saw_any_child = false;
    while (bfs.pop()) |popped| {
        try exec.checkAbort();
        var parent_entry = popped;
        defer parent_entry.element.deinit();
        const parent = parent_entry.element.get().?;

        var iter = ElementArrayIter.init(parent, sdk.TreeScope_Children, control_cond, cache) catch |err| {
            if (win.isTransientElementError(err)) {
                bfs.truncated = true;
                continue;
            }
            return err;
        };
        defer iter.deinit();

        while (try iter.next()) |owned_child| {
            try exec.checkAbort();
            saw_any_child = true;
            var child_ptr = owned_child;
            defer child_ptr.deinit();
            const child = child_ptr.get().?;

            const role = win.get(i32, "get_CachedControlType", child, .{}) catch |err| {
                if (win.isTransientElementError(err)) {
                    bfs.truncated = true;
                    continue;
                }
                return err;
            };
            if (isChromeBaseLeafRole(role)) continue;
            if (skip_documents and role == document_control_type) continue;

            const offscreen = win.flag("get_CachedIsOffscreen", child) catch |err| {
                if (win.isTransientElementError(err)) {
                    bfs.truncated = true;
                    continue;
                }
                return err;
            };
            if (offscreen) continue;

            switch (try visitor.visit(child, role)) {
                .stop => return .stopped,
                .skip_children => continue,
                .descend => bfs.enqueueChild(&child_ptr, parent_entry.depth + 1),
            }
        }
    }
    return if (bfs.isTruncated() or !saw_any_child) .truncated_or_unsupported else .exhausted;
}
