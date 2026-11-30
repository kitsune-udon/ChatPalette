//! Pure-Zig Win32 UI helpers extracted from `win.zig` (zero `@cImport`, zero generic wrapper):
//! `Dpi`, `GuiFont`, `ColorRoles`, `ModalOwner`, non-generic `CachedText`, monitor work area, and window placement.
const std = @import("std");
const spec_constants = @import("spec_constants");
const ui_contract = @import("ui_contract");
const api = @import("win_abi.zig");

pub const heap = std.heap.c_allocator;

pub fn wide(comptime value: []const u8) [:0]const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral(value);
}

pub fn number(handle: ?*anyopaque) usize {
    return if (handle) |ptr| @intFromPtr(ptr) else 0;
}

pub fn low(value: usize) u16 {
    return @truncate(value);
}

pub fn high(value: usize) u16 {
    return @truncate(value >> 16);
}

pub fn surfaceBrush() api.HBRUSH {
    return api.GetSysColorBrush(api.COLOR_3DFACE);
}

pub fn bringToForeground(hwnd: api.HWND) void {
    if (hwnd == null or api.IsWindow(hwnd) == 0) return;
    if (api.IsIconic(hwnd) != 0) _ = api.ShowWindow(hwnd, api.SW_RESTORE);
    _ = api.SetForegroundWindow(hwnd);
}

pub fn setText(hwnd: api.HWND, value: []const u8) void {
    var stack = std.heap.stackFallback(512, heap);
    const allocator = stack.get();
    const buffer = std.unicode.utf8ToUtf16LeAllocZ(allocator, value) catch return;
    defer allocator.free(buffer);
    _ = api.SetWindowTextW(hwnd, buffer);
}

pub fn setTextChecked(hwnd: api.HWND, value: []const u8) bool {
    var stack = std.heap.stackFallback(512, heap);
    const allocator = stack.get();
    const buffer = std.unicode.utf8ToUtf16LeAllocZ(allocator, value) catch return false;
    defer allocator.free(buffer);
    // These controls are owned by this thread. Use their acknowledgement of the text update.
    return api.SendMessageW(hwnd, api.WM_SETTEXT, 0, @bitCast(@intFromPtr(buffer.ptr))) > 0;
}

pub const ColorRoles = struct {
    muted: []const api.HWND = &.{},
    alert: []const api.HWND = &.{},
    field: []const api.HWND = &.{},
};

fn rgb(r: u8, g: u8, b: u8) api.COLORREF {
    return @as(api.COLORREF, r) | (@as(api.COLORREF, g) << 8) | (@as(api.COLORREF, b) << 16);
}

threadlocal var cached_high_contrast: ?bool = null;

fn isHighContrast() bool {
    if (cached_high_contrast) |cached| return cached;
    var info = std.mem.zeroes(api.HIGHCONTRASTW);
    info.cbSize = @sizeOf(api.HIGHCONTRASTW);
    const active = api.SystemParametersInfoW(api.SPI_GETHIGHCONTRAST, info.cbSize, &info, 0) != 0 and
        (info.dwFlags & api.HCF_HIGHCONTRASTON) != 0;
    cached_high_contrast = active;
    return active;
}

fn invalidateSystemThemeCache() void {
    cached_high_contrast = null;
}

pub fn alertTextColor() api.COLORREF {
    // Fall back to system text color under High Contrast so legibility is preserved.
    if (isHighContrast()) return api.GetSysColor(api.COLOR_WINDOWTEXT);
    return rgb(0xB4, 0x23, 0x18);
}

pub fn handleCtlColorRoles(message: api.UINT, wparam: api.WPARAM, lparam: api.LPARAM, roles: ColorRoles) ?api.LRESULT {
    if (message != api.WM_CTLCOLORSTATIC and message != api.WM_CTLCOLORBTN) return null;
    const hdc: api.HDC = @ptrFromInt(wparam);
    const child: api.HWND = if (lparam == 0) null else @ptrFromInt(@as(usize, @bitCast(lparam)));
    var text_color = api.GetSysColor(api.COLOR_WINDOWTEXT);
    var is_field = false;
    if (child != null) {
        for (roles.field) |target| {
            if (target != null and target == child) {
                is_field = true;
                break;
            }
        }
        var matched = false;
        for (roles.alert) |target| {
            if (target != null and target == child) {
                text_color = alertTextColor();
                matched = true;
                break;
            }
        }
        if (!matched) {
            for (roles.muted) |target| {
                if (target != null and target == child) {
                    text_color = api.GetSysColor(api.COLOR_GRAYTEXT);
                    break;
                }
            }
        }
    }
    _ = api.SetTextColor(hdc, text_color);
    if (is_field) {
        _ = api.SetBkColor(hdc, api.GetSysColor(api.COLOR_WINDOW));
        return @bitCast(number(api.GetSysColorBrush(api.COLOR_WINDOW)));
    }
    _ = api.SetBkColor(hdc, api.GetSysColor(api.COLOR_3DFACE));
    return @bitCast(number(surfaceBrush()));
}

fn forwardSysColorChange(child: api.HWND, _: api.LPARAM) callconv(.winapi) api.BOOL {
    _ = api.SendMessageW(child, api.WM_SYSCOLORCHANGE, 0, 0);
    return 1;
}

pub fn handleSysColorChange(hwnd: api.HWND, message: api.UINT) bool {
    if (message == api.WM_SETTINGCHANGE) {
        invalidateSystemThemeCache();
        return false;
    }
    if (message != api.WM_SYSCOLORCHANGE and message != api.WM_THEMECHANGED) return false;
    invalidateSystemThemeCache();
    if (message == api.WM_SYSCOLORCHANGE and hwnd != null) {
        _ = api.EnumChildWindows(hwnd, forwardSysColorChange, 0);
    }
    _ = api.RedrawWindow(hwnd, null, null, api.RDW_INVALIDATE | api.RDW_ERASE | api.RDW_ALLCHILDREN);
    return message == api.WM_SYSCOLORCHANGE;
}

threadlocal var suppress_font_redraw: bool = false;

pub fn setSuppressFontRedraw(suppress: bool) bool {
    const previous = suppress_font_redraw;
    suppress_font_redraw = suppress;
    return previous;
}

pub fn handleDpiChanged(
    hwnd: api.HWND,
    wparam: api.WPARAM,
    lparam: api.LPARAM,
    dpi: *Dpi,
    font: *GuiFont,
    ctx: *anyopaque,
    apply_fonts: ?*const fn (*anyopaque) void,
    resize_fn: ?*const fn (*anyopaque) void,
) void {
    var before: api.RECT = undefined;
    const had_before = api.GetClientRect(hwnd, &before) != 0;
    const next_dpi = Dpi.fromDpiChanged(wparam);
    var previous_font: ?GuiFont = null;
    defer if (previous_font) |*old| old.deinit();
    if (font.replace(next_dpi)) |prev| {
        previous_font = prev;
        dpi.* = next_dpi;
        const prev_suppress = setSuppressFontRedraw(true);
        if (apply_fonts) |cb| cb(ctx);
        _ = setSuppressFontRedraw(prev_suppress);
    } else |_| {}
    Dpi.applySuggestedRect(hwnd, lparam);
    var after: api.RECT = undefined;
    const size_changed = had_before and api.GetClientRect(hwnd, &after) != 0 and
        (before.right != after.right or before.bottom != after.bottom);
    if (!size_changed) {
        if (resize_fn) |cb| cb(ctx);
    }
    if (hwnd != null and api.IsWindowVisible(hwnd) != 0) {
        _ = api.RedrawWindow(hwnd, null, null, api.RDW_INVALIDATE | api.RDW_ERASE | api.RDW_ALLCHILDREN);
    }
}

pub fn syncWindowDpiSize(hwnd: api.HWND, initial_dpi: Dpi, width_dip: i32, height_dip: i32) Dpi {
    const actual = Dpi.forWindow(hwnd);
    if (hwnd != null and actual.value != initial_dpi.value) {
        _ = api.SetWindowPos(
            hwnd,
            null,
            0,
            0,
            actual.pixels(width_dip),
            actual.pixels(height_dip),
            api.SWP_NOMOVE | api.SWP_NOZORDER | api.SWP_NOACTIVATE,
        );
    }
    return actual;
}

const GetDpiForMonitorFn = *const fn (api.HMONITOR, c_int, *api.UINT, *api.UINT) callconv(.winapi) api.HRESULT;
var shcore_once = std.once(loadShcore);
var get_dpi_for_monitor_fn: ?GetDpiForMonitorFn = null;

fn loadShcore() void {
    const mod = api.GetModuleHandleW(wide("shcore.dll")) orelse
        api.LoadLibraryExW(wide("shcore.dll"), null, api.LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (mod) |handle| {
        if (api.GetProcAddress(handle, "GetDpiForMonitor")) |proc| {
            get_dpi_for_monitor_fn = @ptrCast(@alignCast(proc));
        }
    }
}

fn resolveGetDpiForMonitor() ?GetDpiForMonitorFn {
    shcore_once.call();
    return get_dpi_for_monitor_fn;
}

/// Exact integer equivalent of Win32 `MulDiv(a, b, denom)` for positive `b` and `denom` (half away from zero).
inline fn mulDivPos(a: i32, b: u32, comptime denom: i64) i32 {
    const product = @as(i64, a) * @as(i64, b);
    const half = @divTrunc(denom, 2);
    return @intCast(if (product >= 0) @divTrunc(product + half, denom) else @divTrunc(product - half, denom));
}

pub const Dpi = struct {
    value: u32 = 96,

    pub fn system() Dpi {
        const dpi = api.GetDpiForSystem();
        return if (dpi == 0) .{} else .{ .value = dpi };
    }

    pub fn forWindow(hwnd: api.HWND) Dpi {
        if (hwnd == null) return system();
        const dpi = api.GetDpiForWindow(hwnd);
        return if (dpi == 0) system() else .{ .value = dpi };
    }

    pub fn forMonitor(monitor: api.HMONITOR) ?Dpi {
        if (monitor == null) return null;
        const func = resolveGetDpiForMonitor() orelse return null;
        var x: api.UINT = 0;
        var y: api.UINT = 0;
        if (func(monitor, 0, &x, &y) >= 0 and x != 0) return .{ .value = x };
        return null;
    }

    pub fn fromDpiChanged(wparam: api.WPARAM) Dpi {
        const dpi: u32 = low(wparam);
        return if (dpi == 0) system() else .{ .value = dpi };
    }

    pub fn applySuggestedRect(hwnd: api.HWND, lparam: api.LPARAM) void {
        if (lparam == 0) return;
        const rect: *const api.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
        _ = api.SetWindowPos(
            hwnd,
            null,
            rect.left,
            rect.top,
            rect.right - rect.left,
            rect.bottom - rect.top,
            api.SWP_NOZORDER | api.SWP_NOACTIVATE,
        );
    }

    pub fn pixels(self: Dpi, units: i32) i32 {
        return mulDivPos(units, self.value, 96);
    }

    pub fn fittingUnits(self: Dpi, dimension: i32) i32 {
        // Invert the positive MulDiv rounding so the result still fits in the measured pixels.
        return @intCast(@divFloor(@as(i64, dimension) * 96 + 47, self.value));
    }

    pub const heading_pt: i32 = spec_constants.font_heading_pt;
    pub const body_pt: i32 = spec_constants.font_body_pt;
    pub const caption_pt: i32 = spec_constants.font_caption_pt;

    pub fn fontHeight(self: Dpi) i32 {
        return -mulDivPos(body_pt, self.value, 72);
    }

    fn headingHeight(self: Dpi) i32 {
        return -mulDivPos(heading_pt, self.value, 72);
    }

    fn captionHeight(self: Dpi) i32 {
        return -mulDivPos(caption_pt, self.value, 72);
    }
};

pub const GuiFont = struct {
    handle: api.HFONT = null,
    heading: api.HFONT = null,
    caption: api.HFONT = null,
    line_height: i32 = 16,
    shared: bool = false,

    const CacheEntry = struct {
        dpi: u32 = 0,
        font: GuiFont = .{},
    };

    const SharedCache = struct {
        mutex: std.Thread.Mutex = .{},
        entries: [8]CacheEntry = [_]CacheEntry{.{}} ** 8,
        count: usize = 0,

        fn get(self: *SharedCache, dpi: Dpi) ?GuiFont {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.entries[0..self.count]) |entry| {
                if (entry.dpi == dpi.value) return entry.font;
            }
            return null;
        }

        fn putOrGet(self: *SharedCache, dpi: Dpi, candidate: GuiFont) struct { font: GuiFont, inserted: bool } {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.entries[0..self.count]) |entry| {
                if (entry.dpi == dpi.value) return .{ .font = entry.font, .inserted = false };
            }
            if (self.count < self.entries.len) {
                var stored = candidate;
                stored.shared = true;
                self.entries[self.count] = .{ .dpi = dpi.value, .font = stored };
                self.count += 1;
                return .{ .font = stored, .inserted = true };
            }
            return .{ .font = candidate, .inserted = false };
        }
    };

    var shared_cache: SharedCache = .{};

    pub fn init(dpi: Dpi) !GuiFont {
        if (shared_cache.get(dpi)) |cached| return cached;
        const body = createFont(dpi.fontHeight(), api.FW_NORMAL) orelse return error.CreateDesktopFont;
        errdefer _ = api.DeleteObject(body);
        const heading = createFont(dpi.headingHeight(), api.FW_SEMIBOLD) orelse return error.CreateDesktopFont;
        errdefer _ = api.DeleteObject(heading);
        const caption = createFont(dpi.captionHeight(), api.FW_NORMAL) orelse return error.CreateDesktopFont;
        errdefer _ = api.DeleteObject(caption);
        var created: GuiFont = .{
            .handle = body,
            .heading = heading,
            .caption = caption,
            .line_height = measureLineHeight(body, dpi.pixels(16)),
            .shared = false,
        };
        const result = shared_cache.putOrGet(dpi, created);
        if (!result.inserted and result.font.shared) {
            created.deinit();
        }
        return result.font;
    }

    pub fn replace(self: *GuiFont, dpi: Dpi) !GuiFont {
        const next = try GuiFont.init(dpi);
        const previous = self.*;
        self.* = next;
        return previous;
    }

    pub fn initOrReplace(self: *GuiFont, dpi: Dpi) !void {
        var previous = try self.replace(dpi);
        previous.deinit();
    }

    pub fn deinit(self: *GuiFont) void {
        if (!self.shared) {
            if (self.handle) |font| _ = api.DeleteObject(font);
            if (self.heading) |font| _ = api.DeleteObject(font);
            if (self.caption) |font| _ = api.DeleteObject(font);
        }
        self.* = .{};
    }

    const HierarchyApply = struct {
        body: api.HFONT,
        heading: api.HFONT,
        caption: api.HFONT,
        headings: []const api.HWND,
        captions: []const api.HWND,

        fn visit(child: api.HWND, param: api.LPARAM) callconv(.winapi) api.BOOL {
            const ctx: *const @This() = @ptrFromInt(@as(usize, @bitCast(param)));
            var selected = ctx.body;
            for (ctx.headings) |target| {
                if (target != null and target == child) {
                    selected = ctx.heading;
                    break;
                }
            } else {
                for (ctx.captions) |target| {
                    if (target != null and target == child) {
                        selected = ctx.caption;
                        break;
                    }
                }
            }
            _ = api.SendMessageW(child, api.WM_SETFONT, number(selected), 0);
            return 1;
        }
    };

    pub fn applyHierarchy(self: GuiFont, window: api.HWND, headings: []const api.HWND, captions: []const api.HWND) void {
        if (window == null) return;
        const ctx: HierarchyApply = .{
            .body = self.handle,
            .heading = self.heading orelse self.handle,
            .caption = self.caption orelse self.handle,
            .headings = headings,
            .captions = captions,
        };
        _ = api.EnumChildWindows(window, HierarchyApply.visit, @bitCast(@intFromPtr(&ctx)));
        if (!suppress_font_redraw and api.IsWindowVisible(window) != 0) {
            _ = api.RedrawWindow(window, null, null, api.RDW_INVALIDATE | api.RDW_ALLCHILDREN);
        }
    }

    fn createFont(height: i32, weight: c_int) api.HFONT {
        return api.CreateFontW(
            height,
            0,
            0,
            0,
            weight,
            0,
            0,
            0,
            api.DEFAULT_CHARSET,
            api.OUT_DEFAULT_PRECIS,
            api.CLIP_DEFAULT_PRECIS,
            api.CLEARTYPE_QUALITY,
            api.DEFAULT_PITCH,
            wide("Yu Gothic UI"),
        );
    }

    fn measureLineHeight(font: api.HFONT, fallback: i32) i32 {
        const dc = api.GetDC(null) orelse return fallback;
        defer _ = api.ReleaseDC(null, dc);
        const previous = api.SelectObject(dc, font);
        defer _ = api.SelectObject(dc, previous);
        var metrics = std.mem.zeroes(api.TEXTMETRICW);
        if (api.GetTextMetricsW(dc, &metrics) == 0) return fallback;
        return @max(1, metrics.tmHeight + metrics.tmExternalLeading);
    }
};

pub const modal_dialog_property = ui_contract.modal_dialog_property;
const non_modal_ex_styles: api.DWORD = api.WS_EX_NOACTIVATE | api.WS_EX_TRANSPARENT | api.WS_EX_TOOLWINDOW;

fn parentHasSuccessor(parent: api.HWND, current_dialog: api.HWND, ignore_property: ?[:0]const u16) bool {
    const popup = api.GetWindow(parent, api.GW_ENABLEDPOPUP);
    if (popup != null and popup != parent and popup != current_dialog and
        api.GetWindow(popup, api.GW_OWNER) == parent and api.IsWindowVisible(popup) != 0 and
        (ignore_property == null or api.GetPropW(popup, ignore_property.?) == null))
    {
        if (api.GetPropW(popup, modal_dialog_property) != null) return true;
        const ex_style: api.DWORD = @truncate(@as(usize, @bitCast(api.GetWindowLongPtrW(popup, api.GWL_EXSTYLE))));
        if ((ex_style & non_modal_ex_styles) == 0) return true;
    }
    const Search = struct {
        parent: api.HWND,
        current: api.HWND,
        ignore: ?[:0]const u16,
        found: bool = false,
        fn visit(candidate: api.HWND, param: api.LPARAM) callconv(.winapi) api.BOOL {
            const state: *@This() = @ptrFromInt(@as(usize, @bitCast(param)));
            if (candidate == state.current or candidate == state.parent) return 1;
            if (api.GetWindow(candidate, api.GW_OWNER) == state.parent and api.IsWindowVisible(candidate) != 0 and
                api.GetPropW(candidate, modal_dialog_property) != null and
                (state.ignore == null or api.GetPropW(candidate, state.ignore.?) == null))
            {
                state.found = true;
                return 0;
            }
            return 1;
        }
    };
    var search: Search = .{ .parent = parent, .current = current_dialog, .ignore = ignore_property };
    _ = api.EnumThreadWindows(api.GetCurrentThreadId(), Search.visit, @bitCast(@intFromPtr(&search)));
    return search.found;
}

/// Shared parent-window disable/restore helper for owned modal dialogs.
pub const ModalOwner = struct {
    parent: api.HWND = null,
    was_enabled: bool = false,

    /// Records `parent` and its prior enabled state in-place BEFORE invoking `EnableWindow(parent, 0)`
    /// so a reentrant `close()` / `unlock()` during synchronous `WM_ENABLE` restores `parent` and
    /// is never overwritten on return.
    pub fn lockInPlace(self: *ModalOwner, parent: api.HWND) void {
        self.* = .{};
        if (parent == null or api.IsWindow(parent) == 0) return;
        const enabled = api.IsWindowEnabled(parent) != 0;
        self.* = .{ .parent = parent, .was_enabled = enabled };
        if (enabled) _ = api.EnableWindow(parent, 0);
    }

    pub fn unlock(self: *ModalOwner, current_dialog: api.HWND, ignore_property: ?[:0]const u16) bool {
        const parent = self.parent;
        const should_enable = self.was_enabled;
        self.* = .{};
        if (!should_enable or parent == null or api.IsWindow(parent) == 0) return true;
        if (parentHasSuccessor(parent, current_dialog, ignore_property)) return true;
        if (api.IsWindowEnabled(parent) == 0) _ = api.EnableWindow(parent, 1);
        if (api.IsWindow(parent) == 0 or parentHasSuccessor(parent, current_dialog, ignore_property)) return true;
        if (api.IsWindowEnabled(parent) == 0) {
            self.* = .{ .parent = parent, .was_enabled = true };
            return false;
        }
        return true;
    }

    pub fn restoreFocus(current_dialog: api.HWND, parent: api.HWND, original_focus: api.HWND) void {
        if (parent == null or api.IsWindowVisible(parent) == 0 or api.IsWindowEnabled(parent) == 0) return;
        const current = api.GetForegroundWindow();
        if (current != current_dialog and current != parent) return;
        bringToForeground(parent);
        if (api.GetForegroundWindow() == parent and original_focus != null and api.IsChild(parent, original_focus) != 0 and
            api.IsWindowVisible(original_focus) != 0 and api.IsWindowEnabled(original_focus) != 0)
            _ = api.SetFocus(original_focus);
    }

    pub fn releaseAndRestoreFocus(self: *ModalOwner, current_dialog: api.HWND, ignore_property: ?[:0]const u16, original_focus: api.HWND) bool {
        const parent = self.parent orelse return true;
        if (api.IsWindow(parent) == 0 or api.GetWindow(current_dialog, api.GW_OWNER) != parent) {
            self.* = .{};
            return true;
        }
        const owned = api.GetForegroundWindow() == current_dialog;
        if (!self.unlock(current_dialog, ignore_property)) return false;
        if (owned) restoreFocus(current_dialog, parent, original_focus);
        return true;
    }
};

/// Non-generic slice-backed text cache preventing redundant `SetWindowTextW` / `WM_SETTEXT` calls.
pub const CachedText = struct {
    len: ?usize = null,

    pub fn matches(self: CachedText, buf: []const u8, value: []const u8) bool {
        const cached = self.len orelse return false;
        return cached == value.len and std.mem.eql(u8, buf[0..cached], value);
    }

    pub fn store(self: *CachedText, buf: []u8, value: []const u8) void {
        if (value.len <= buf.len) {
            @memcpy(buf[0..value.len], value);
            self.len = value.len;
        } else {
            self.len = null;
        }
    }

    pub fn reset(self: *CachedText) void {
        self.len = null;
    }

    pub fn set(self: *CachedText, buf: []u8, hwnd: api.HWND, value: []const u8) bool {
        if (self.matches(buf, value)) return false;
        setText(hwnd, value);
        self.store(buf, value);
        return true;
    }

    pub fn setChecked(self: *CachedText, buf: []u8, hwnd: api.HWND, value: []const u8) ?bool {
        if (self.matches(buf, value)) return false;
        if (!setTextChecked(hwnd, value)) return null;
        self.store(buf, value);
        return true;
    }
};

pub const MonitorContext = struct {
    dpi: Dpi,
    work_area: ?api.RECT,
};

/// Fast work-area lookup without incurring `GetDpiForMonitor` (hot on `WM_GETMINMAXINFO`).
pub fn workArea(window: api.HWND) ?api.RECT {
    const monitor = api.MonitorFromWindow(window, api.MONITOR_DEFAULTTONEAREST);
    var info = std.mem.zeroes(api.MONITORINFO);
    info.cbSize = @sizeOf(api.MONITORINFO);
    return if (api.GetMonitorInfoW(monitor, &info) != 0) info.rcWork else null;
}

pub fn monitorInfo(window: api.HWND) MonitorContext {
    const monitor = api.MonitorFromWindow(window, api.MONITOR_DEFAULTTONEAREST);
    var info = std.mem.zeroes(api.MONITORINFO);
    info.cbSize = @sizeOf(api.MONITORINFO);
    const work_area = if (api.GetMonitorInfoW(monitor, &info) != 0) info.rcWork else null;
    const dpi = Dpi.forMonitor(monitor) orelse Dpi.forWindow(window);
    return .{ .dpi = dpi, .work_area = work_area };
}

pub fn workAreaForDpiChanged(window: api.HWND, lparam: api.LPARAM) ?api.RECT {
    if (lparam != 0) {
        const suggested: *const api.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
        const monitor = api.MonitorFromRect(suggested, api.MONITOR_DEFAULTTONEAREST);
        var info = std.mem.zeroes(api.MONITORINFO);
        info.cbSize = @sizeOf(api.MONITORINFO);
        if (api.GetMonitorInfoW(monitor, &info) != 0) return info.rcWork;
    }
    return workArea(window);
}

fn placeCenteredInArea(window: api.HWND, center_rect: ?api.RECT, area: api.RECT, own: api.RECT) struct { width: i32, height: i32 } {
    const width = @min(own.right - own.left, area.right - area.left);
    const height = @min(own.bottom - own.top, area.bottom - area.top);
    const left = if (center_rect) |ref| ref.left + @divTrunc(ref.right - ref.left - width, 2) else own.left;
    const top = if (center_rect) |ref| ref.top + @divTrunc(ref.bottom - ref.top - height, 2) else own.top;
    const x = std.math.clamp(left, area.left, area.right - width);
    const y = std.math.clamp(top, area.top, area.bottom - height);
    if (x != own.left or y != own.top or width != (own.right - own.left) or height != (own.bottom - own.top)) {
        _ = api.SetWindowPos(window, null, x, y, width, height, api.SWP_NOZORDER | api.SWP_NOACTIVATE);
    }
    return .{ .width = width, .height = height };
}

pub fn fitWindow(window: api.HWND, owner: api.HWND) void {
    const visible_owner = if (owner != null and api.IsWindowVisible(owner) != 0) owner else null;
    const anchor = visible_owner orelse window;
    var own: api.RECT = undefined;
    if (api.GetWindowRect(window, &own) == 0) return;
    const area = workArea(anchor) orelse return;
    const center_rect: ?api.RECT = if (visible_owner) |parent| blk: {
        var parent_rect: api.RECT = undefined;
        if (api.GetWindowRect(parent, &parent_rect) != 0) break :blk parent_rect;
        break :blk area;
    } else if (owner != null) area else null;
    const placed = placeCenteredInArea(window, center_rect, area, own);
    // Moving across mixed-DPI monitors can trigger WM_DPICHANGED synchronously and resize the window;
    // re-center and re-clamp once using the post-DPI dimensions so the dialog never overflows the work area.
    var after: api.RECT = undefined;
    if (api.GetWindowRect(window, &after) != 0 and
        ((after.right - after.left) != placed.width or (after.bottom - after.top) != placed.height))
    {
        _ = placeCenteredInArea(window, center_rect, area, after);
    }
}
