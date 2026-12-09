//! Shared non-generic Win32 top-level screen skeleton consolidating (DPI, GuiFont, Viewport)
//! lifecycle, `WindowHooks` VTable dispatch, unified `WM_NCDESTROY`, `NoticeBanner` text caching,
//! WM_DPICHANGED, WM_SYSCOLORCHANGE, and color-role-gated WM_CTLCOLOR* dispatch.
const std = @import("std");
const windows = @import("desktop_win");
const viewport_mod = @import("viewport.zig");
const layout_ui = @import("desktop_core").layout;
const host_bridge = @import("host_bridge.zig");
const win = windows.api;

/// `@field`-free comptime thunk builder preserving non-generic runtime VTables (`*anyopaque`).
pub fn thunk0(comptime T: type, comptime func: fn (*T) void) *const fn (*anyopaque) void {
    return &struct {
        fn call(ctx: *anyopaque) void {
            func(@ptrCast(@alignCast(ctx)));
        }
    }.call;
}

/// Declarative control visual role driving both font assignment (`WM_SETFONT`) and
/// `WM_CTLCOLOR*` styling from a single per-screen table.
pub const ControlRole = enum {
    heading,
    caption_muted,
    caption_alert,
    caption_dynamic_alert,
    alert,
    field,
    field_dynamic_alert,
};

pub const RoleEntry = struct {
    hwnd: win.HWND,
    role: ControlRole,
    alert: bool = false,
};

/// Applies font hierarchy (`heading` / `caption` / default `body`) to `window` children using `entries`,
/// sizing buffers from the compile-time array length so role entries can never silently truncate.
pub fn applyRoleFonts(font: windows.GuiFont, window: win.HWND, entries: anytype, redraw: bool) void {
    const PtrInfo = @typeInfo(@TypeOf(entries));
    const max_len: usize = comptime switch (PtrInfo) {
        .pointer => |p| switch (@typeInfo(p.child)) {
            .array => |a| a.len,
            else => @compileError("applyRoleFonts expects a pointer to a fixed-size RoleEntry array"),
        },
        else => @compileError("applyRoleFonts expects a pointer to a fixed-size RoleEntry array"),
    };
    const slice: []const RoleEntry = entries;
    var headings_buf: [max_len]win.HWND = undefined;
    var headings_len: usize = 0;
    var captions_buf: [max_len]win.HWND = undefined;
    var captions_len: usize = 0;
    for (slice) |entry| {
        if (entry.hwnd == null) continue;
        switch (entry.role) {
            .heading => {
                headings_buf[headings_len] = entry.hwnd;
                headings_len += 1;
            },
            .caption_muted, .caption_alert, .caption_dynamic_alert => {
                captions_buf[captions_len] = entry.hwnd;
                captions_len += 1;
            },
            .alert, .field, .field_dynamic_alert => {},
        }
    }
    font.applyHierarchy(window, headings_buf[0..headings_len], captions_buf[0..captions_len], redraw);
}

/// Handles `WM_CTLCOLORSTATIC` / `WM_CTLCOLORBTN` directly in one pass over a screen's `RoleEntry` table.
pub fn handleRoleCtlColor(
    message: win.UINT,
    wparam: win.WPARAM,
    lparam: win.LPARAM,
    entries: []const RoleEntry,
) ?win.LRESULT {
    if (message != win.WM_CTLCOLORSTATIC and message != win.WM_CTLCOLORBTN) return null;
    const hdc: win.HDC = @ptrFromInt(wparam);
    const child: win.HWND = if (lparam == 0) null else @ptrFromInt(@as(usize, @bitCast(lparam)));
    var text_color = win.GetSysColor(win.COLOR_WINDOWTEXT);
    var is_field = false;
    if (child != null) {
        for (entries) |entry| {
            if (entry.hwnd == null or entry.hwnd != child) continue;
            switch (entry.role) {
                .heading => {},
                .caption_muted => text_color = win.GetSysColor(win.COLOR_GRAYTEXT),
                .caption_alert, .alert => text_color = windows.alertTextColor(),
                .caption_dynamic_alert => text_color = if (entry.alert) windows.alertTextColor() else win.GetSysColor(win.COLOR_GRAYTEXT),
                .field => is_field = true,
                .field_dynamic_alert => {
                    is_field = true;
                    if (entry.alert) text_color = windows.alertTextColor();
                },
            }
            break;
        }
    }
    _ = win.SetTextColor(hdc, text_color);
    if (is_field) {
        _ = win.SetBkColor(hdc, win.GetSysColor(win.COLOR_WINDOW));
        return @bitCast(windows.number(win.GetSysColorBrush(win.COLOR_WINDOW)));
    }
    _ = win.SetBkColor(hdc, win.GetSysColor(win.COLOR_3DFACE));
    return @bitCast(windows.number(windows.surfaceBrush()));
}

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

/// Updates banner text, tone, and visibility using hash-backed `CachedText`.
    /// Returns `true` when visibility toggled (caller should re-layout).
    pub fn set(self: *NoticeBanner, control: win.HWND, text: []const u8, is_alert: bool) bool {
        return self.setImpl(control, text, is_alert, false).?;
    }

    /// Checked variant (used when the host observes `WM_SETTEXT` acknowledgement, e.g. management/reaction).
    pub fn setChecked(self: *NoticeBanner, control: win.HWND, text: []const u8, is_alert: bool) ?bool {
        return self.setImpl(control, text, is_alert, true);
    }

    fn setImpl(self: *NoticeBanner, control: win.HWND, text: []const u8, is_alert: bool, comptime checked: bool) ?bool {
        if (control == null) return false;
        const next_tone: NoticeTone = if (text.len == 0) .hidden else if (is_alert) .alert else .info;
        if (!checked and !self.always_visible and self.tone == .hidden and next_tone == .hidden) return false;
        const prev_visible = self.tone.isVisible();
        const next_visible = next_tone.isVisible();
        const tone_changed = self.tone != next_tone;
        if (checked) {
            if (self.text_cache.setChecked(control, text) == null) return null;
        } else {
            _ = self.text_cache.set(control, text);
        }
        self.tone = next_tone;
        if (tone_changed and (next_visible or self.always_visible)) _ = win.InvalidateRect(control, null, 1);
        if (!self.always_visible and prev_visible != next_visible) {
            _ = win.ShowWindow(control, if (next_visible) win.SW_SHOWNA else win.SW_HIDE);
            return true;
        }
        return false;
    }
};

/// Generates a non-generic `WindowHooks` table from screen methods without per-screen `*Erased` thunks.
pub fn makeWindowHooks(comptime T: type, comptime opts: anytype) WindowHooks {
    const Opts = @TypeOf(opts);
    const has_roles = @hasField(Opts, "roleEntries");
    const has_resize = @hasField(Opts, "resize");
    const has_dpi = @hasField(Opts, "onDpiChanged");
    const scrollable = if (@hasField(Opts, "scrollable")) opts.scrollable else true;

    const ctl_color: ?*const fn (*anyopaque, win.UINT, win.WPARAM, win.LPARAM) ?win.LRESULT = if (has_roles)
        &struct {
            fn call(ctx: *anyopaque, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) ?win.LRESULT {
                const self: *const T = @ptrCast(@alignCast(ctx));
                const roles_res = opts.roleEntries(self);
                if (@typeInfo(@TypeOf(roles_res)) == .optional) {
                    const roles = roles_res orelse return null;
                    return handleRoleCtlColor(message, wparam, lparam, &roles);
                }
                return handleRoleCtlColor(message, wparam, lparam, &roles_res);
            }
        }.call
    else
        null;

    const apply_fonts: ?*const fn (*anyopaque, windows.GuiFont, win.HWND) void = if (has_roles)
        &struct {
            fn call(ctx: *anyopaque, font: windows.GuiFont, hwnd: win.HWND) void {
                const self: *const T = @ptrCast(@alignCast(ctx));
                const roles_res = opts.roleEntries(self);
                if (@typeInfo(@TypeOf(roles_res)) == .optional) {
                    const roles = roles_res orelse return;
                    applyRoleFonts(font, hwnd, &roles, false);
                } else {
                    applyRoleFonts(font, hwnd, &roles_res, false);
                }
            }
        }.call
    else
        null;

    const resize_fn: ?*const fn (*anyopaque) void = if (has_resize) thunk0(T, opts.resize) else null;

    const on_dpi: ?*const fn (*anyopaque, win.HWND, ?win.RECT, win.LPARAM) void = if (has_dpi)
        &struct {
            fn call(ctx: *anyopaque, hwnd: win.HWND, area: ?win.RECT, lparam: win.LPARAM) void {
                opts.onDpiChanged(@ptrCast(@alignCast(ctx)), hwnd, area, lparam);
            }
        }.call
    else
        null;

    return .{
        .ctlColor = ctl_color,
        .applyFonts = apply_fonts,
        .resize = resize_fn,
        .onDpiChanged = on_dpi,
        .scrollable = scrollable,
    };
}

/// Generates a screen `WNDPROC` sharing one prologue: `bindWindow` (`GWLP_USERDATA` publication on
/// `WM_NCCREATE`), live-shell resolution (`opts.shell`, falling back to `self.shell`), the non-generic
/// `WindowShell.handleCommon` dispatch, and `WM_NCDESTROY` cleanup (`opts.destroyed`, falling back to
/// clearing `self.window` and calling `self.close()`). Unbound messages go to `handleUnboundWindow`.
pub fn makeWndProc(
    comptime T: type,
    comptime hooks: *const WindowHooks,
    comptime opts: anytype,
    comptime on_message: fn (*T, win.HWND, win.UINT, win.WPARAM, win.LPARAM) win.LRESULT,
) win.WNDPROC {
    const Opts = @TypeOf(opts);
    const track_minimum: bool = opts.track_minimum;
    const unbound_ctl_color: bool = opts.unbound_ctl_color;
    return &struct {
        fn shellOf(self: *T, hwnd: win.HWND) ?*WindowShell {
            return if (@hasField(Opts, "shell")) opts.shell(self, hwnd) else &self.shell;
        }

        fn destroyed(self: *T, hwnd: win.HWND) void {
            if (@hasField(Opts, "destroyed")) {
                opts.destroyed(self, hwnd);
            } else if (self.window == hwnd) {
                self.window = null;
                self.close();
            }
        }

        fn call(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
            const self = windows.bindWindow(T, hwnd, message, lparam) orelse
                return WindowShell.handleUnboundWindow(hwnd, message, wparam, lparam, unbound_ctl_color);
            const shell = shellOf(self, hwnd) orelse
                return WindowShell.handleUnboundWindow(hwnd, message, wparam, lparam, unbound_ctl_color);
            switch (shell.handleCommon(hwnd, message, wparam, lparam, track_minimum, self, hooks)) {
                .unhandled => {},
                .handled => |result| return result,
                .destroyed => |result| {
                    destroyed(self, hwnd);
                    return result;
                },
            }
            return on_message(self, hwnd, message, wparam, lparam);
        }
    }.call;
}

/// Non-generic screen callback table eliminating per-screen monomorphizations of `WindowShell`.
/// `WM_NCDESTROY` returns `CommonResult.destroyed` instead of calling a self-destroying callback
/// while `self: *WindowShell` is still live on the call stack.
pub const WindowHooks = struct {
    ctlColor: ?*const fn (*anyopaque, win.UINT, win.WPARAM, win.LPARAM) ?win.LRESULT = null,
    /// Re-applies role fonts with the shell's replaced `GuiFont` to `hwnd` without an immediate redraw.
    applyFonts: ?*const fn (*anyopaque, windows.GuiFont, win.HWND) void = null,
    resize: ?*const fn (*anyopaque) void = null,
    onDpiChanged: ?*const fn (*anyopaque, win.HWND, ?win.RECT, win.LPARAM) void = null,
    scrollable: bool = true,
};

pub const CommonResult = union(enum) {
    unhandled,
    handled: win.LRESULT,
    destroyed: win.LRESULT,
};

pub const WindowShell = struct {
    dpi: windows.Dpi = .{},
    font: windows.GuiFont = .{},
    viewport: viewport_mod.Viewport = .{},
    min_height_cache: MinHeightCache = .{},
    repositioning: bool = false,
    nested_menu_loop: bool = false,
    host_port: ?host_bridge.HostPort = null,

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

    /// Creates a popup overlay/toast window with `WS_POPUP | WS_CLIPCHILDREN` enforced centrally.
    pub fn createPopupWindow(
        self: *WindowShell,
        ex_style: win.DWORD,
        class_name: [:0]const u16,
        title: [:0]const u16,
        extra_style: win.DWORD,
        x: i32,
        y: i32,
        width_px: i32,
        height_px: i32,
        param: ?*anyopaque,
    ) !win.HWND {
        _ = self;
        return win.CreateWindowExW(
            ex_style,
            class_name,
            title,
            @as(win.DWORD, win.WS_POPUP | win.WS_CLIPCHILDREN) | extra_style,
            x,
            y,
            width_px,
            height_px,
            null,
            null,
            win.GetModuleHandleW(null),
            param,
        ) orelse return error.CreateWindowFailed;
    }

    /// Idempotently unwinds any active Win32 internal nested menu loop (`WM_ENTERMENULOOP`)
    /// so programmatic `DestroyWindow` (which detaches `GWLP_USERDATA` beforehand) can never leak
    /// `menu_loop_depth`.
    pub fn unwindNestedLoops(self: *WindowShell) void {
        const port = self.host_port;
        const had_menu_loop = self.nested_menu_loop;
        self.nested_menu_loop = false;
        if (port) |p| {
            if (had_menu_loop) p.send(.{ .nested_loop = false });
        }
    }

    pub fn deinit(self: *WindowShell) void {
        self.unwindNestedLoops();
        self.font.deinit();
        self.* = .{};
    }

    /// Unified top-level window teardown: unwinds nested loops, removes optional window property,
    /// detaches GWLP_USERDATA, destroys the HWND, clears the handle slot, and releases the shell font.
    pub fn closeWindow(self: *WindowShell, window: *win.HWND) void {
        self.closeWindowWithProp(window, null);
    }

    pub fn closeWindowWithProp(self: *WindowShell, window: *win.HWND, prop: ?[:0]const u16) void {
        self.unwindNestedLoops();
        if (window.* != null) {
            const hwnd = window.*;
            window.* = null;
            if (prop) |name| _ = win.RemovePropW(hwnd, name);
            _ = win.SetWindowLongPtrW(hwnd, win.GWLP_USERDATA, 0);
            _ = win.DestroyWindow(hwnd);
        }
        self.deinit();
    }

    fn childHandlesOwnWheel(root: win.HWND, target: win.HWND) bool {
        if (target == null or target == root) return false;
        const style: u32 = @bitCast(win.GetWindowLongW(target, win.GWL_STYLE));
        if ((style & win.WS_VSCROLL) != 0) return true;
        var class_name: [32]u16 = undefined;
        const len = win.GetClassNameW(target, &class_name, class_name.len);
        if (len <= 0) return false;
        const slice = class_name[0..@intCast(len)];
        return std.os.windows.eqlIgnoreCaseWTF16(slice, windows.wide("SysListView32")) or
            std.os.windows.eqlIgnoreCaseWTF16(slice, windows.wide("ComboBox")) or
            std.os.windows.eqlIgnoreCaseWTF16(slice, windows.wide("ComboLBox"));
    }

    pub fn filterMessageForRoot(
        self: *WindowShell,
        hwnd: win.HWND,
        root: win.HWND,
        message: *win.MSG,
        require_enabled: bool,
        ctx: *anyopaque,
        close_on_escape: bool,
        on_resize: ?*const fn (*anyopaque) void,
    ) bool {
        if (hwnd == null or hwnd != root or win.IsWindowVisible(hwnd) == 0 or
            (require_enabled and win.IsWindowEnabled(hwnd) == 0)) return false;
        if (message.message == win.WM_MOUSEWHEEL) {
            if ((message.hwnd == hwnd or win.IsChild(hwnd, message.hwnd) != 0) and
                !childHandlesOwnWheel(hwnd, message.hwnd) and
                self.viewport.wheel(hwnd, message.wParam, self.dpi))
            {
                if (on_resize) |cb| cb(ctx);
                return true;
            }
            return false;
        }
        return windows.filterDialogMessageForRoot(hwnd, root, message, false, &self.viewport, viewport_mod.Viewport.revealFocusErased, ctx, close_on_escape, on_resize);
    }

    pub fn placeRect(self: *WindowShell, hwnd: win.HWND, rect: layout_ui.Rect) void {
        self.viewport.placeRect(self.dpi, hwnd, rect);
    }

    pub fn arrange(self: *WindowShell, hwnd: win.HWND, capacity: c_int, ctx: anytype, comptime draw: fn (@TypeOf(ctx)) void) void {
        const thunk = struct {
            fn call(raw: *anyopaque) void {
                draw(@ptrCast(@alignCast(raw)));
            }
        }.call;
        self.viewport.arrangeWithCapacity(hwnd, capacity, @ptrCast(ctx), thunk);
    }

    /// Arranges a scrollable screen with cached single- or dual-breakpoint minimum heights,
    /// eliminating per-screen `measure*Erased` and `placeControlsErased` thunks.
    pub fn arrangeLayout(
        self: *WindowShell,
        hwnd: win.HWND,
        capacity: c_int,
        min_width: i32,
        compact_width: ?i32,
        flags: u8,
        ctx: anytype,
        comptime layout_fn: fn (@TypeOf(ctx), i32, i32, bool) i32,
    ) void {
        const Ctx = @TypeOf(ctx);
        const Runner = struct {
            shell: *WindowShell,
            hwnd: win.HWND,
            min_width: i32,
            compact_width: ?i32,
            flags: u8,
            ctx: Ctx,

            fn draw(raw: *anyopaque) void {
                const r: *@This() = @ptrCast(@alignCast(raw));
                if (!r.shell.min_height_cache.matches(r.shell.dpi.value, r.shell.font.line_height, r.flags)) {
                    if (r.compact_width) |cw| {
                        const normal_h = layout_fn(r.ctx, cw, 0, false);
                        const compact_h = layout_fn(r.ctx, r.min_width, 0, false);
                        r.shell.min_height_cache.store(r.shell.dpi.value, r.shell.font.line_height, r.flags, normal_h, compact_h);
                    } else {
                        const min_h = layout_fn(r.ctx, r.min_width, 0, false);
                        r.shell.min_height_cache.store(r.shell.dpi.value, r.shell.font.line_height, r.flags, min_h, min_h);
                    }
                }
                const compact_rule: ?viewport_mod.Viewport.Compact = if (r.compact_width) |cw|
                    .{ .below_width = cw, .minimum_height = r.shell.min_height_cache.compact_min_h }
                else
                    null;
                const content = r.shell.viewport.layout(r.hwnd, r.shell.dpi, .{ .width = r.min_width, .height = r.shell.min_height_cache.min_h }, compact_rule) orelse return;
                _ = layout_fn(r.ctx, r.shell.dpi.fittingUnits(content.width), r.shell.dpi.fittingUnits(content.height), true);
            }
        };
        var runner: Runner = .{
            .shell = self,
            .hwnd = hwnd,
            .min_width = min_width,
            .compact_width = compact_width,
            .flags = flags,
            .ctx = ctx,
        };
        const structure_changed = !self.min_height_cache.valid or self.min_height_cache.flags != flags;
        self.viewport.arrangeWithCapacity(hwnd, capacity, &runner, Runner.draw);
        if (structure_changed) redrawAll(hwnd);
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
        const zoomed = win.IsZoomed(hwnd) != 0;
        if (!zoomed) {
            if (win.IsIconic(hwnd) != 0) _ = win.ShowWindow(hwnd, win.SW_RESTORE);
            windows.fitWindow(hwnd, null);
        }
        _ = win.ShowWindow(hwnd, if (zoomed) win.SW_SHOW else win.SW_SHOWNORMAL);
        const activated = windows.activateWindow(hwnd);
        if (focus_target != null and (activated or win.GetForegroundWindow() == hwnd)) _ = win.SetFocus(focus_target);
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

    /// Shared post-DPI client-size check and redraw helper: re-lays out only when the suggested rect
    /// did not already change the client size (and synchronously trigger `WM_SIZE`).
    pub fn finishDpiResize(
        hwnd: win.HWND,
        had_before: bool,
        before: win.RECT,
        ctx: *anyopaque,
        resize_fn: ?*const fn (*anyopaque) void,
        redraw_only_if_visible: bool,
    ) void {
        var after: win.RECT = undefined;
        const size_changed = had_before and win.GetClientRect(hwnd, &after) != 0 and
            (before.right != after.right or before.bottom != after.bottom);
        if (!size_changed) {
            if (resize_fn) |cb| cb(ctx);
        }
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
            if (handleRoleCtlColor(message, wparam, lparam, &.{})) |brush| return brush;
        }
        if (windows.handleSysColorChange(hwnd, message)) return 0;
        return win.DefWindowProcW(hwnd, message, wparam, lparam);
    }

    /// Replaces font and DPI without immediately destroying the prior font, re-applying role fonts
    /// to `hwnd` without redraw and returning the prior font so callers keep it alive across placement.
    pub fn applyMonitorDpi(
        self: *WindowShell,
        hwnd: win.HWND,
        next_dpi: windows.Dpi,
        ctx: *anyopaque,
        apply_fonts: ?*const fn (*anyopaque, windows.GuiFont, win.HWND) void,
    ) ?windows.GuiFont {
        const previous = self.font.replace(next_dpi) catch return null;
        self.dpi = next_dpi;
        if (apply_fonts) |cb| cb(ctx, self.font, hwnd);
        return previous;
    }

    /// 2-stage monitor DPI convergence for anchored overlay/toast windows:
    /// applies `target_dpi`, runs `place_fn`, then re-checks `Dpi.forWindow(hwnd)` and re-places if needed.
    pub fn convergeMonitorDpi(
        self: *WindowShell,
        hwnd: win.HWND,
        target_dpi: windows.Dpi,
        screen: *anyopaque,
        apply_fonts: ?*const fn (*anyopaque, windows.GuiFont, win.HWND) void,
        place_ctx: *anyopaque,
        place_fn: *const fn (*anyopaque) anyerror!bool,
    ) !struct { placed: bool, dpi_changed: bool } {
        var dpi_changed = false;
        var previous_font: ?windows.GuiFont = null;
        defer if (previous_font) |*old| old.deinit();
        if (target_dpi.value != self.dpi.value) {
            if (self.applyMonitorDpi(hwnd, target_dpi, screen, apply_fonts)) |prev| {
                previous_font = prev;
                dpi_changed = true;
            }
        }
        const prev_repositioning = self.repositioning;
        self.repositioning = true;
        defer self.repositioning = prev_repositioning;
        var placed = try place_fn(place_ctx);
        // Fallback convergence if GetDpiForMonitor was unavailable and anchor was non-PMv2.
        const actual_dpi = windows.Dpi.forWindow(hwnd);
        var previous_font2: ?windows.GuiFont = null;
        defer if (previous_font2) |*old| old.deinit();
        if (actual_dpi.value != self.dpi.value) {
            if (self.applyMonitorDpi(hwnd, actual_dpi, screen, apply_fonts)) |prev| {
                previous_font2 = prev;
                dpi_changed = true;
                placed = try place_fn(place_ctx);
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
        const next_dpi = windows.Dpi.fromDpiChanged(wparam);
        if (hooks.onDpiChanged) |on_dpi| {
            var previous_font: ?windows.GuiFont = if (next_dpi.value != self.dpi.value)
                self.applyMonitorDpi(hwnd, next_dpi, ctx, hooks.applyFonts)
            else
                null;
            defer if (previous_font) |*old| old.deinit();
            const prev_repositioning = self.repositioning;
            self.repositioning = true;
            defer self.repositioning = prev_repositioning;
            on_dpi(ctx, hwnd, windows.workAreaForDpiChanged(hwnd, lparam), lparam);
            return;
        }
        var before: win.RECT = undefined;
        const had_before = win.GetClientRect(hwnd, &before) != 0;
        var previous_font = self.applyMonitorDpi(hwnd, next_dpi, ctx, hooks.applyFonts);
        defer if (previous_font) |*old| old.deinit();
        // Keep DPI synchronized with the new monitor even if font recreation fails so layout metrics stay coherent.
        if (previous_font == null) self.dpi = next_dpi;
        windows.Dpi.applySuggestedRect(hwnd, lparam);
        finishDpiResize(hwnd, had_before, before, ctx, hooks.resize, true);
    }

    /// Dispatches the common top-level screen messages:
    /// WM_NCDESTROY (unwinding nested loops, detaching GWLP_USERDATA, and returning `.destroyed`),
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
    ) CommonResult {
        if (message == win.WM_NCDESTROY) {
            self.unwindNestedLoops();
            _ = win.SetWindowLongPtrW(hwnd, win.GWLP_USERDATA, 0);
            return .{ .destroyed = win.DefWindowProcW(hwnd, message, wparam, lparam) };
        }
        switch (message) {
            win.WM_ENTERMENULOOP => {
                if (!self.nested_menu_loop) {
                    self.nested_menu_loop = true;
                    if (self.host_port) |port| port.send(.{ .nested_loop = true });
                }
                return .unhandled;
            },
            win.WM_EXITMENULOOP => {
                if (self.nested_menu_loop) {
                    self.nested_menu_loop = false;
                    if (self.host_port) |port| port.send(.{ .nested_loop = false });
                }
                return .unhandled;
            },
            else => {},
        }
        if (message == win.WM_CTLCOLORSTATIC or message == win.WM_CTLCOLORBTN) {
            if (hooks.ctlColor) |ctl_color| {
                if (ctl_color(ctx, message, wparam, lparam)) |brush| return .{ .handled = brush };
            }
        }
        if (windows.handleSysColorChange(hwnd, message)) return .{ .handled = 0 };
        if (self.viewport.handleMessage(hwnd, message, wparam, lparam, self.dpi, hooks.scrollable, track_minimum, ctx, hooks.resize)) return .{ .handled = 0 };
        if (message == win.WM_DPICHANGED) {
            self.handleDpiChanged(hwnd, wparam, lparam, ctx, hooks);
            return .{ .handled = 0 };
        }
        return .unhandled;
    }
};

/// Zero-allocation nested UI transaction that coalesces feedback, projection, and layout updates
/// into a single commit pass when the outermost scope completes.
pub const UiTx = struct {
    pub const Dirty = packed struct(u8) {
        feedback: bool = false,
        projection: bool = false,
        layout: bool = false,
        _pad: u5 = 0,
    };

    depth: u8 = 0,
    dirty: Dirty = .{},

    pub fn begin(self: *UiTx) void {
        self.depth +|= 1;
    }

    pub fn markFeedback(self: *UiTx) void {
        self.dirty.feedback = true;
    }

    pub fn markProjection(self: *UiTx) void {
        self.dirty.projection = true;
    }

    pub fn markLayout(self: *UiTx) void {
        self.dirty.layout = true;
    }

    pub fn end(self: *UiTx, ctx: anytype, comptime commit_fn: fn (@TypeOf(ctx), Dirty) void) void {
        if (self.depth == 0) return;
        self.depth -= 1;
        if (self.depth != 0) return;
        var passes: u8 = 0;
        while (passes < 4) : (passes += 1) {
            const pending = self.dirty;
            if (!pending.feedback and !pending.projection and !pending.layout) break;
            self.dirty = .{};
            self.depth = 1;
            commit_fn(ctx, pending);
            self.depth = 0;
        }
    }
};

pub fn setEnabledIfChanged(hwnd: win.HWND, enabled: bool) void {
    if (hwnd == null) return;
    const want: win.BOOL = if (enabled) 1 else 0;
    if ((win.IsWindowEnabled(hwnd) != 0) != enabled) {
        _ = win.EnableWindow(hwnd, want);
    }
}

pub fn setVisibleIfChanged(hwnd: win.HWND, visible: bool) void {
    if (hwnd == null) return;
    const style: u32 = @bitCast(win.GetWindowLongW(hwnd, win.GWL_STYLE));
    const has_visible = (style & win.WS_VISIBLE) != 0;
    if (has_visible != visible) {
        _ = win.ShowWindow(hwnd, if (visible) win.SW_SHOWNA else win.SW_HIDE);
    }
}

pub fn hideWindow(hwnd: win.HWND) void {
    if (hwnd != null) _ = win.ShowWindow(hwnd, win.SW_HIDE);
}

pub fn redrawAll(hwnd: win.HWND) void {
    if (hwnd != null and win.IsWindowVisible(hwnd) != 0) {
        _ = win.RedrawWindow(hwnd, null, null, win.RDW_INVALIDATE | win.RDW_ERASE | win.RDW_ALLCHILDREN);
    }
}

test "WindowShell.closeWindowWithProp unwinds active nested menu loops idempotently" {
    const t = std.testing;
    const Tracker = struct {
        menu_depth: i32 = 0,

        fn dispatch(ctx: *anyopaque, cmd: host_bridge.HostCommand) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (cmd) {
                .nested_loop => |entering| self.menu_depth += if (entering) @as(i32, 1) else -1,
                else => {},
            }
        }
    };
    var tracker: Tracker = .{};
    var shell: WindowShell = .{
        .host_port = .{ .context = &tracker, .command_fn = Tracker.dispatch },
    };
    const hooks: WindowHooks = .{};
    try t.expect(shell.handleCommon(null, win.WM_ENTERMENULOOP, 0, 0, false, &tracker, &hooks) == .unhandled);
    try t.expectEqual(@as(i32, 1), tracker.menu_depth);

    // Programmatic closeWindowWithProp (and subsequent redundant deinit/unwind) unwinds once cleanly.
    var hwnd: win.HWND = null;
    shell.closeWindowWithProp(&hwnd, windows.modal_dialog_property);
    try t.expectEqual(@as(i32, 0), tracker.menu_depth);
    shell.unwindNestedLoops();
    try t.expectEqual(@as(i32, 0), tracker.menu_depth);
}

test "MinHeightCache invalidates only on DPI, line_height, or flags change" {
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

pub const RefreshCoalescer = struct {
    active: bool = false,
    pending: bool = false,

    pub fn beginOrDefer(self: *RefreshCoalescer) bool {
        if (self.active) {
            self.pending = true;
            return false;
        }
        self.active = true;
        self.pending = false;
        return true;
    }

    pub fn nextPass(self: *RefreshCoalescer) bool {
        if (self.pending) {
            self.pending = false;
            return true;
        }
        self.active = false;
        return false;
    }

    pub fn isActive(self: RefreshCoalescer) bool {
        return self.active;
    }

    pub fn isPending(self: RefreshCoalescer) bool {
        return self.pending;
    }

    pub fn beginGuard(self: *RefreshCoalescer) void {
        self.active = true;
    }

    pub fn endGuardAndTakePending(self: *RefreshCoalescer) bool {
        self.active = false;
        if (!self.pending) return false;
        self.pending = false;
        return true;
    }
};

test "CachedText and NoticeBanner skip redundant writes on identical text" {
    const t = std.testing;
    var ct: windows.CachedText = .{};
    try t.expect(!ct.matches("hello"));
    ct.store("hello");
    try t.expect(ct.matches("hello"));
    try t.expect(!ct.matches("world"));
    // Hash-backed cache handles arbitrarily long strings without buffer overflow invalidation.
    const long_text = "0123456789abcdef_overflow_arbitrary_length_string";
    ct.store(long_text);
    try t.expect(ct.matches(long_text));
    ct.store("ok");
    try t.expect(ct.matches("ok"));
    ct.reset();
    try t.expect(!ct.matches("ok"));

    var banner: NoticeBanner = .{};
    try t.expect(!banner.isVisible());
    try t.expect(!banner.set(null, "ignored", false));
    try t.expect(!banner.isVisible());
}

test "UiTx coalesces nested mutations into a single outermost commit" {
    const t = std.testing;
    const Tracker = struct {
        tx: UiTx = .{},
        commits: usize = 0,
        last_dirty: UiTx.Dirty = .{},
        trigger_reentrant_once: bool = false,

        fn commit(self: *@This(), dirty: UiTx.Dirty) void {
            self.commits += 1;
            self.last_dirty = dirty;
            if (self.trigger_reentrant_once) {
                self.trigger_reentrant_once = false;
                self.tx.markLayout();
            }
        }
    };
    var tr: Tracker = .{};
    tr.tx.begin();
    tr.tx.markFeedback();
    tr.tx.begin();
    tr.tx.markProjection();
    tr.tx.end(&tr, Tracker.commit);
    try t.expectEqual(@as(usize, 0), tr.commits);
    tr.tx.markLayout();
    tr.tx.end(&tr, Tracker.commit);
    try t.expectEqual(@as(usize, 1), tr.commits);
    try t.expect(tr.last_dirty.feedback and tr.last_dirty.projection and tr.last_dirty.layout);

    // Re-entrant dirty mark during commit runs one clean follow-up pass.
    tr.commits = 0;
    tr.trigger_reentrant_once = true;
    tr.tx.begin();
    tr.tx.markFeedback();
    tr.tx.end(&tr, Tracker.commit);
    try t.expectEqual(@as(usize, 2), tr.commits);
    try t.expect(!tr.last_dirty.feedback and !tr.last_dirty.projection and tr.last_dirty.layout);
}
