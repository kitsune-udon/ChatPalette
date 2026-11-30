//! Shared non-generic Win32 top-level screen skeleton consolidating (DPI, GuiFont, Viewport)
//! lifecycle, `WindowHooks` VTable dispatch, unified `WM_NCDESTROY`, `NoticeBanner` text caching,
//! WM_DPICHANGED, WM_SYSCOLORCHANGE, and color-role-gated WM_CTLCOLOR* dispatch.
const std = @import("std");
const windows = @import("desktop_win");
const viewport_mod = @import("viewport.zig");
const layout_ui = @import("layout.zig");
const win = windows.api;

/// Shared DPI + font + visibility-flags minimum-height cache for top-level desktop windows.
pub const MinHeightCache = struct {
    dpi: u32 = 0,
    line_height: i32 = 0,
    flags: u8 = 0,
    min_h: i32 = 0,
    compact_min_h: i32 = 0,
    valid: bool = false,

    pub fn matches(self: MinHeightCache, dpi: u32, line_height: i32, flags: u8) bool {
        return self.valid and self.dpi == dpi and self.line_height == line_height and self.flags == flags;
    }

    pub fn store(self: *MinHeightCache, dpi: u32, line_height: i32, flags: u8, min_h: i32, compact_min_h: i32) void {
        self.* = .{
            .dpi = dpi,
            .line_height = line_height,
            .flags = flags,
            .min_h = min_h,
            .compact_min_h = compact_min_h,
            .valid = true,
        };
    }
};

pub const NoticeTone = enum {
    hidden,
    info,
    alert,

    pub fn isVisible(self: NoticeTone) bool {
        return self != .hidden;
    }

    pub fn isAlert(self: NoticeTone) bool {
        return self == .alert;
    }
};

/// Shared notice visibility + tone controller for optional top/bottom banners.
/// Includes an optional external/internal text cache so identical notice strings skip redundant Win32 calls.
pub const NoticeBanner = struct {
    tone: NoticeTone = .hidden,
    text_cache: windows.CachedText = .{},
    always_visible: bool = false,

    pub fn isVisible(self: NoticeBanner) bool {
        return self.tone.isVisible();
    }

    pub fn isAlert(self: NoticeBanner) bool {
        return self.tone.isAlert();
    }

    pub fn reset(self: *NoticeBanner) void {
        self.* = .{ .always_visible = self.always_visible };
    }

    /// Updates banner text, tone, and visibility (with optional caller-owned cache buffer).
    /// Returns `true` when visibility toggled (caller should re-layout).
    pub fn setCached(self: *NoticeBanner, cache_buf: ?[]u8, control: win.HWND, text: []const u8, is_alert: bool) bool {
        if (control == null) return false;
        const next_tone: NoticeTone = if (text.len == 0) .hidden else if (is_alert) .alert else .info;
        if (!self.always_visible and self.tone == .hidden and next_tone == .hidden) return false;
        const prev_visible = self.tone.isVisible();
        const next_visible = next_tone.isVisible();
        const tone_changed = self.tone != next_tone;
        self.tone = next_tone;
        if (cache_buf) |buf| {
            _ = self.text_cache.set(buf, control, text);
        } else {
            windows.setText(control, text);
        }
        if (tone_changed and (next_visible or self.always_visible)) _ = win.InvalidateRect(control, null, 1);
        if (!self.always_visible and prev_visible != next_visible) {
            _ = win.ShowWindow(control, if (next_visible) win.SW_SHOWNA else win.SW_HIDE);
            return true;
        }
        return false;
    }

    pub fn set(self: *NoticeBanner, control: win.HWND, text: []const u8, is_alert: bool) bool {
        return self.setCached(null, control, text, is_alert);
    }

    /// Checked variant (used when the host observes `WM_SETTEXT` acknowledgement, e.g. management/reaction).
    pub fn setCheckedCached(self: *NoticeBanner, cache_buf: ?[]u8, control: win.HWND, text: []const u8, is_alert: bool) ?bool {
        if (control == null) return false;
        const next_tone: NoticeTone = if (text.len == 0) .hidden else if (is_alert) .alert else .info;
        const prev_visible = self.tone.isVisible();
        const next_visible = next_tone.isVisible();
        const tone_changed = self.tone != next_tone;
        if (cache_buf) |buf| {
            if (self.text_cache.setChecked(buf, control, text) == null) return null;
        } else {
            if (!windows.setTextChecked(control, text)) return null;
        }
        self.tone = next_tone;
        if (tone_changed and next_visible) _ = win.InvalidateRect(control, null, 1);
        if (prev_visible != next_visible) {
            _ = win.ShowWindow(control, if (next_visible) win.SW_SHOWNA else win.SW_HIDE);
            return true;
        }
        return false;
    }

    pub fn setChecked(self: *NoticeBanner, control: win.HWND, text: []const u8, is_alert: bool) ?bool {
        return self.setCheckedCached(null, control, text, is_alert);
    }
};

/// Non-generic screen callback table eliminating per-screen monomorphizations of `WindowShell`.
pub const WindowHooks = struct {
    ctlColor: ?*const fn (*anyopaque, win.UINT, win.WPARAM, win.LPARAM) ?win.LRESULT = null,
    applyFonts: ?*const fn (*anyopaque) void = null,
    resize: ?*const fn (*anyopaque) void = null,
    onDpiChanged: ?*const fn (*anyopaque, win.HWND, ?win.RECT, win.LPARAM) void = null,
    onNestedLoop: ?*const fn (*anyopaque, bool, bool) void = null,
    onDestroy: ?*const fn (*anyopaque, win.HWND) void = null,
    use_viewport: bool = true,
};

pub const WindowShell = struct {
    dpi: windows.Dpi = .{},
    font: windows.GuiFont = .{},
    viewport: viewport_mod.Viewport = .{},
    min_height_cache: MinHeightCache = .{},
    repositioning: bool = false,
    nested_size_move: bool = false,
    nested_menu_loop: bool = false,

    pub fn initForWindow(self: *WindowShell, hwnd: win.HWND, initial_dpi: windows.Dpi, width: i32, height: i32) !void {
        self.dpi = windows.syncWindowDpiSize(hwnd, initial_dpi, width, height);
        try self.font.initOrReplace(self.dpi);
    }

    pub fn createTopLevel(
        self: *WindowShell,
        class_name: [:0]const u16,
        title: [:0]const u16,
        width: i32,
        height: i32,
        param: ?*anyopaque,
    ) !win.HWND {
        const initial_dpi = windows.Dpi.system();
        self.dpi = initial_dpi;
        const hwnd = win.CreateWindowExW(
            win.WS_EX_CONTROLPARENT,
            class_name,
            title,
            win.WS_OVERLAPPEDWINDOW | win.WS_CLIPCHILDREN,
            win.CW_USEDEFAULT,
            win.CW_USEDEFAULT,
            initial_dpi.pixels(width),
            initial_dpi.pixels(height),
            null,
            null,
            win.GetModuleHandleW(null),
            param,
        ) orelse return error.CreateWindowFailed;
        errdefer {
            _ = win.SetWindowLongPtrW(hwnd, win.GWLP_USERDATA, 0);
            _ = win.DestroyWindow(hwnd);
        }
        try self.initForWindow(hwnd, initial_dpi, width, height);
        return hwnd;
    }

    pub fn createOwnedDialog(
        self: *WindowShell,
        class_name: [:0]const u16,
        title: [:0]const u16,
        window_style: win.DWORD,
        width: i32,
        height: i32,
        parent: win.HWND,
        param: ?*anyopaque,
    ) !win.HWND {
        const monitor = windows.monitorInfo(parent);
        const initial_dpi = monitor.dpi;
        const init_x = if (monitor.work_area) |area| area.left else win.CW_USEDEFAULT;
        const init_y = if (monitor.work_area) |area| area.top else win.CW_USEDEFAULT;
        self.dpi = initial_dpi;
        const hwnd = win.CreateWindowExW(
            win.WS_EX_DLGMODALFRAME | win.WS_EX_CONTROLPARENT,
            class_name,
            title,
            window_style,
            init_x,
            init_y,
            initial_dpi.pixels(width),
            initial_dpi.pixels(height),
            parent,
            null,
            win.GetModuleHandleW(null),
            param,
        ) orelse return error.CreateWindowFailed;
        errdefer {
            _ = win.SetWindowLongPtrW(hwnd, win.GWLP_USERDATA, 0);
            _ = win.DestroyWindow(hwnd);
        }
        try self.initForWindow(hwnd, initial_dpi, width, height);
        return hwnd;
    }

    pub fn deinit(self: *WindowShell) void {
        self.font.deinit();
        self.* = .{};
    }

    /// Unified top-level window teardown: removes optional window property, detaches GWLP_USERDATA,
    /// destroys the HWND, clears the handle slot, and releases the shell font.
    pub fn closeWindow(self: *WindowShell, window: *win.HWND) void {
        self.closeWindowWithProp(window, null);
    }

    pub fn closeWindowWithProp(self: *WindowShell, window: *win.HWND, prop: ?[:0]const u16) void {
        if (window.* != null) {
            const hwnd = window.*;
            window.* = null;
            if (prop) |name| _ = win.RemovePropW(hwnd, name);
            _ = win.SetWindowLongPtrW(hwnd, win.GWLP_USERDATA, 0);
            _ = win.DestroyWindow(hwnd);
        }
        self.deinit();
    }

    pub fn filterMessageVerified(
        self: *WindowShell,
        hwnd: win.HWND,
        message: *win.MSG,
        require_enabled: bool,
        ctx: *anyopaque,
        on_escape: ?*const fn (*anyopaque) void,
        on_resize: ?*const fn (*anyopaque) void,
    ) bool {
        if (hwnd == null or win.IsWindowVisible(hwnd) == 0 or (require_enabled and win.IsWindowEnabled(hwnd) == 0)) return false;
        return windows.filterDialogMessageVerified(hwnd, message, &self.viewport, viewport_mod.Viewport.revealFocusErased, ctx, on_escape, on_resize);
    }

    pub fn filterMessage(
        self: *WindowShell,
        hwnd: win.HWND,
        message: *win.MSG,
        require_enabled: bool,
        ctx: *anyopaque,
        on_escape: ?*const fn (*anyopaque) void,
        on_resize: ?*const fn (*anyopaque) void,
    ) bool {
        return windows.filterDialogMessage(hwnd, message, require_enabled, &self.viewport, viewport_mod.Viewport.revealFocusErased, ctx, on_escape, on_resize);
    }

    pub fn placeRect(self: *WindowShell, hwnd: win.HWND, rect: layout_ui.Rect) void {
        self.viewport.placeRect(self.dpi, hwnd, rect);
    }

    pub fn arrange(self: *WindowShell, hwnd: win.HWND, ctx: *anyopaque, draw: *const fn (*anyopaque) void) void {
        self.viewport.arrange(hwnd, ctx, draw);
    }

    pub fn arrangeWithCapacity(self: *WindowShell, hwnd: win.HWND, capacity: c_int, ctx: *anyopaque, draw: *const fn (*anyopaque) void) void {
        self.viewport.arrangeWithCapacity(hwnd, capacity, ctx, draw);
    }

    /// Returns cached minimum height for single-column screens, recomputing only on DPI/font/flags change.
    pub fn cachedMinHeightSingle(
        self: *WindowShell,
        flags: u8,
        ctx: *anyopaque,
        measure: *const fn (*anyopaque) i32,
    ) i32 {
        if (!self.min_height_cache.matches(self.dpi.value, self.font.line_height, flags)) {
            const min_h = measure(ctx);
            self.min_height_cache.store(self.dpi.value, self.font.line_height, flags, min_h, min_h);
        }
        return self.min_height_cache.min_h;
    }

    /// Returns cached normal/compact minimum heights for dual-breakpoint screens (Palette / Management).
    pub fn cachedMinHeightDual(
        self: *WindowShell,
        flags: u8,
        ctx: *anyopaque,
        measure_normal: *const fn (*anyopaque) i32,
        measure_compact: *const fn (*anyopaque) i32,
    ) struct { min_h: i32, compact_min_h: i32 } {
        if (!self.min_height_cache.matches(self.dpi.value, self.font.line_height, flags)) {
            self.min_height_cache.store(
                self.dpi.value,
                self.font.line_height,
                flags,
                measure_normal(ctx),
                measure_compact(ctx),
            );
        }
        return .{ .min_h = self.min_height_cache.min_h, .compact_min_h = self.min_height_cache.compact_min_h };
    }

    /// Presents a top-level window without redundant `IsIconic` checks: restores if minimized,
    /// fits into monitor work area unless maximized, shows, activates, sets focus, and reveals focus in viewport.
    pub fn presentWindow(
        self: *WindowShell,
        hwnd: win.HWND,
        focus_target: win.HWND,
        ctx: *anyopaque,
        on_resize: *const fn (*anyopaque) void,
    ) void {
        if (hwnd == null or win.IsWindow(hwnd) == 0) return;
        if (win.IsIconic(hwnd) != 0) _ = win.ShowWindow(hwnd, win.SW_RESTORE);
        const zoomed = win.IsZoomed(hwnd) != 0;
        if (!zoomed) windows.fitWindow(hwnd, null);
        _ = win.ShowWindow(hwnd, if (zoomed) win.SW_SHOW else win.SW_SHOWNORMAL);
        _ = win.SetForegroundWindow(hwnd);
        if (focus_target != null) _ = win.SetFocus(focus_target);
        if (self.viewport.revealFocus(hwnd)) on_resize(ctx);
    }

    /// Fits `hwnd` into its anchor monitor work area and invokes `resize_fn` only if `fitWindow`
    /// did not already change the client size (and synchronously trigger `WM_SIZE`).
    pub fn fitAndResizeOnce(
        hwnd: win.HWND,
        owner: win.HWND,
        ctx: *anyopaque,
        resize_fn: *const fn (*anyopaque) void,
    ) void {
        var before: win.RECT = undefined;
        const had_before = win.GetClientRect(hwnd, &before) != 0;
        windows.fitWindow(hwnd, owner);
        var after: win.RECT = undefined;
        const size_changed = had_before and win.GetClientRect(hwnd, &after) != 0 and
            (before.right != after.right or before.bottom != after.bottom);
        if (!size_changed) resize_fn(ctx);
    }

    /// Shared post-DPI client-size check and redraw helper for anchored overlay windows.
    pub fn finishDpiResize(
        hwnd: win.HWND,
        had_before: bool,
        before: win.RECT,
        ctx: *anyopaque,
        resize_fn: *const fn (*anyopaque) void,
        redraw_only_if_visible: bool,
    ) void {
        var after: win.RECT = undefined;
        const size_changed = had_before and win.GetClientRect(hwnd, &after) != 0 and
            (before.right != after.right or before.bottom != after.bottom);
        if (!size_changed) resize_fn(ctx);
        if (!redraw_only_if_visible or win.IsWindowVisible(hwnd) != 0) {
            _ = win.RedrawWindow(hwnd, null, null, win.RDW_INVALIDATE | win.RDW_ERASE | win.RDW_ALLCHILDREN);
        }
    }

    /// Unified fallback WndProc dispatch for messages arriving before `GWLP_USERDATA` is bound.
    pub fn handleUnboundWindow(
        hwnd: win.HWND,
        message: win.UINT,
        wparam: win.WPARAM,
        lparam: win.LPARAM,
        include_ctl_color: bool,
    ) win.LRESULT {
        if (include_ctl_color) {
            if (windows.handleCtlColorRoles(message, wparam, lparam, .{})) |brush| return brush;
        }
        if (windows.handleSysColorChange(hwnd, message)) return 0;
        return win.DefWindowProcW(hwnd, message, wparam, lparam);
    }

    /// Replaces font and DPI on an anchored overlay without immediately destroying the prior font,
    /// returning the prior font so callers keep it alive across redraw/placement.
    pub fn applyMonitorDpi(
        self: *WindowShell,
        next_dpi: windows.Dpi,
        ctx: *anyopaque,
        apply_fonts: ?*const fn (*anyopaque) void,
    ) ?windows.GuiFont {
        const previous = self.font.replace(next_dpi) catch return null;
        self.dpi = next_dpi;
        const prev_suppress = windows.setSuppressFontRedraw(true);
        if (apply_fonts) |cb| cb(ctx);
        _ = windows.setSuppressFontRedraw(prev_suppress);
        return previous;
    }

    /// 2-stage monitor DPI convergence for anchored overlay/toast windows:
    /// applies `target_dpi`, runs `place_fn`, then re-checks `Dpi.forWindow(hwnd)` and re-places if needed.
    pub fn convergeMonitorDpi(
        self: *WindowShell,
        hwnd: win.HWND,
        target_dpi: windows.Dpi,
        ctx: *anyopaque,
        apply_fonts: ?*const fn (*anyopaque) void,
        place_fn: *const fn (*anyopaque) anyerror!bool,
    ) !struct { placed: bool, dpi_changed: bool } {
        var dpi_changed = false;
        var previous_font: ?windows.GuiFont = null;
        defer if (previous_font) |*old| old.deinit();
        if (target_dpi.value != self.dpi.value) {
            if (self.applyMonitorDpi(target_dpi, ctx, apply_fonts)) |prev| {
                previous_font = prev;
                dpi_changed = true;
            }
        }
        const prev_repositioning = self.repositioning;
        self.repositioning = true;
        defer self.repositioning = prev_repositioning;
        var placed = try place_fn(ctx);
        // Fallback convergence if GetDpiForMonitor was unavailable and anchor was non-PMv2.
        const actual_dpi = windows.Dpi.forWindow(hwnd);
        var previous_font2: ?windows.GuiFont = null;
        defer if (previous_font2) |*old| old.deinit();
        if (actual_dpi.value != self.dpi.value) {
            if (self.applyMonitorDpi(actual_dpi, ctx, apply_fonts)) |prev| {
                previous_font2 = prev;
                dpi_changed = true;
                placed = try place_fn(ctx);
            }
        }
        return .{ .placed = placed, .dpi_changed = dpi_changed };
    }

    pub fn handleDpiChanged(
        self: *WindowShell,
        hwnd: win.HWND,
        wparam: win.WPARAM,
        lparam: win.LPARAM,
        ctx: *anyopaque,
        hooks: *const WindowHooks,
    ) void {
        if (self.repositioning) return;
        if (hooks.onDpiChanged) |on_dpi| {
            const next_dpi = windows.Dpi.fromDpiChanged(wparam);
            var previous_font: ?windows.GuiFont = if (next_dpi.value != self.dpi.value)
                self.applyMonitorDpi(next_dpi, ctx, hooks.applyFonts)
            else
                null;
            defer if (previous_font) |*old| old.deinit();
            const prev_repositioning = self.repositioning;
            self.repositioning = true;
            defer self.repositioning = prev_repositioning;
            on_dpi(ctx, hwnd, windows.workAreaForDpiChanged(hwnd, lparam), lparam);
            return;
        }
        windows.handleDpiChanged(hwnd, wparam, lparam, &self.dpi, &self.font, ctx, hooks.applyFonts, hooks.resize);
    }

    /// Dispatches the common top-level screen messages:
    /// WM_NCDESTROY (detaching GWLP_USERDATA and invoking `onDestroy`),
    /// WM_CTLCOLORSTATIC / WM_CTLCOLORBTN (gated), WM_SYSCOLORCHANGE / WM_THEMECHANGED,
    /// Viewport scrolling/sizing/minmax messages, and WM_DPICHANGED.
    pub fn handleCommon(
        self: *WindowShell,
        hwnd: win.HWND,
        message: win.UINT,
        wparam: win.WPARAM,
        lparam: win.LPARAM,
        track_minimum: bool,
        ctx: *anyopaque,
        hooks: *const WindowHooks,
    ) ?win.LRESULT {
        if (message == win.WM_NCDESTROY) {
            if (self.nested_size_move) {
                self.nested_size_move = false;
                if (hooks.onNestedLoop) |on_nested| on_nested(ctx, false, false);
            }
            if (self.nested_menu_loop) {
                self.nested_menu_loop = false;
                if (hooks.onNestedLoop) |on_nested| on_nested(ctx, false, true);
            }
            _ = win.SetWindowLongPtrW(hwnd, win.GWLP_USERDATA, 0);
            if (hooks.onDestroy) |on_destroy| on_destroy(ctx, hwnd);
            return win.DefWindowProcW(hwnd, message, wparam, lparam);
        }
        switch (message) {
            win.WM_ENTERSIZEMOVE => {
                if (!self.nested_size_move) {
                    self.nested_size_move = true;
                    if (hooks.onNestedLoop) |on_nested| on_nested(ctx, true, false);
                }
                return null;
            },
            win.WM_EXITSIZEMOVE => {
                if (self.nested_size_move) {
                    self.nested_size_move = false;
                    if (hooks.onNestedLoop) |on_nested| on_nested(ctx, false, false);
                }
                return null;
            },
            win.WM_ENTERMENULOOP => {
                if (!self.nested_menu_loop) {
                    self.nested_menu_loop = true;
                    if (hooks.onNestedLoop) |on_nested| on_nested(ctx, true, true);
                }
                return null;
            },
            win.WM_EXITMENULOOP => {
                if (self.nested_menu_loop) {
                    self.nested_menu_loop = false;
                    if (hooks.onNestedLoop) |on_nested| on_nested(ctx, false, true);
                }
                return null;
            },
            else => {},
        }
        if (message == win.WM_CTLCOLORSTATIC or message == win.WM_CTLCOLORBTN) {
            if (hooks.ctlColor) |ctl_color| {
                if (ctl_color(ctx, message, wparam, lparam)) |brush| return brush;
            }
        }
        if (windows.handleSysColorChange(hwnd, message)) return 0;
        if (hooks.use_viewport) {
            if (self.viewport.handleMessage(hwnd, message, wparam, lparam, self.dpi, track_minimum, ctx, hooks.resize)) return 0;
        } else if (message == win.WM_SIZE and wparam != win.SIZE_MINIMIZED) {
            if (hooks.resize) |resize_fn| resize_fn(ctx);
            return 0;
        }
        if (message == win.WM_DPICHANGED) {
            self.handleDpiChanged(hwnd, wparam, lparam, ctx, hooks);
            return 0;
        }
        return null;
    }
};

test "MinHeightCache invalidates only on DPI, line_height, or flags change" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var cache: MinHeightCache = .{};
    try t.expect(!cache.matches(96, 16, 0));
    cache.store(96, 16, 1, 540, 620);
    try t.expect(cache.matches(96, 16, 1));
    try t.expectEqual(@as(i32, 540), cache.min_h);
    try t.expectEqual(@as(i32, 620), cache.compact_min_h);
    try t.expect(!cache.matches(120, 16, 1));
    try t.expect(!cache.matches(96, 20, 1));
    try t.expect(!cache.matches(96, 16, 0));
}

test "CachedText and NoticeBanner skip redundant writes on identical text" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var ct: windows.CachedText = .{};
    var buf: [16]u8 = undefined;
    try t.expect(!ct.matches(&buf, "hello"));
    ct.store(&buf, "hello");
    try t.expect(ct.matches(&buf, "hello"));
    try t.expect(!ct.matches(&buf, "world"));
    // Oversized text invalidates the cache safely without panicking.
    ct.store(&buf, "0123456789abcdef_overflow");
    try t.expect(!ct.matches(&buf, "0123456789abcdef_overflow"));
    ct.store(&buf, "ok");
    try t.expect(ct.matches(&buf, "ok"));
    ct.reset();
    try t.expect(!ct.matches(&buf, "ok"));

    var banner: NoticeBanner = .{};
    try t.expect(!banner.isVisible());
    try t.expect(!banner.setCached(&buf, null, "ignored", false));
    try t.expect(!banner.isVisible());
}
