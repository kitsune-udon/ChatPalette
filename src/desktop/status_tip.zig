const std = @import("std");
const windows = @import("desktop_win");
const layout_ui = @import("desktop_core").layout;
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const win = windows.api;

pub const class_name = @import("ui_contract").status_tip_class;

pub const StatusTip = struct {
    window: win.HWND = null,
    deadline: ?u64 = null,
    shell: WindowShell = .{},
    text_w: ?[:0]u16 = null,
    last_utf8: windows.CachedText = .{},
    last_area: ?win.RECT = null,
    measured_text_h: i32 = 0,

    fn onDpiChanged(self: *StatusTip, hwnd: win.HWND, area: ?win.RECT, lparam: win.LPARAM) void {
        if (self.text_w) |encoded| {
            self.placeInWorkArea(area, encoded, false) catch {};
        } else {
            windows.Dpi.applySuggestedRect(hwnd, lparam);
        }
        _ = win.InvalidateRect(hwnd, null, 0);
    }

    const window_hooks = window_shell.makeWindowHooks(StatusTip, .{
        .onDpiChanged = onDpiChanged,
        .scrollable = false,
    });

    pub fn show(self: *StatusTip, message: []const u8, now: u64, duration_ms: u32) !void {
        if (message.len == 0) {
            self.close();
            return;
        }
        const foreground = win.GetForegroundWindow();
        const monitor = windows.monitorInfo(foreground);
        const dpi = monitor.dpi;
        errdefer self.close();
        if (self.window == null) {
            if (!windows.registerClass(class_name, handle)) return error.RegisterStatusTip;
            const style = win.WS_POPUP | @as(win.DWORD, win.WS_BORDER) | @as(win.DWORD, win.WS_CLIPCHILDREN);
            self.shell.dpi = dpi;
            self.shell.font = try windows.GuiFont.init(dpi);
            self.window = win.CreateWindowExW(
                win.WS_EX_NOACTIVATE | win.WS_EX_TOOLWINDOW | win.WS_EX_LAYERED | win.WS_EX_TRANSPARENT,
                class_name,
                windows.wide(""),
                style,
                0,
                0,
                0,
                0,
                null,
                null,
                win.GetModuleHandleW(null),
                self,
            ) orelse return error.CreateStatusTip;
            if (win.SetLayeredWindowAttributes(self.window, 0, 255, win.LWA_ALPHA) == 0)
                return error.StatusTipTransparency;
        }
        const area = monitor.work_area orelse return error.StatusTipWorkArea;
        if (self.window != null and self.text_w != null and
            dpi.value == self.shell.dpi.value and
            std.meta.eql(self.last_area, area) and
            win.IsWindowVisible(self.window) != 0 and
            self.last_utf8.matches(message))
        {
            self.deadline = if (duration_ms == 0) null else now + duration_ms;
            return;
        }
        const encoded = try std.unicode.utf8ToUtf16LeAllocZ(windows.heap, message);
        if (self.text_w) |old| windows.heap.free(old);
        self.text_w = encoded;
        self.last_utf8.store(message);
        self.last_area = area;
        _ = win.SetWindowTextW(self.window, encoded);
        const PlaceCtx = struct {
            tip: *StatusTip,
            area: win.RECT,
            encoded: [:0]const u16,
            fn placeErased(raw: *anyopaque) anyerror!bool {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                try ctx.tip.placeInWorkArea(ctx.area, ctx.encoded, true);
                return true;
            }
        };
        var ctx: PlaceCtx = .{ .tip = self, .area = area, .encoded = encoded };
        const converged = try self.shell.convergeMonitorDpi(self.window, dpi, self, null, &ctx, PlaceCtx.placeErased);
        if (converged.dpi_changed) _ = win.InvalidateRect(self.window, null, 0);
        self.deadline = if (duration_ms == 0) null else now + duration_ms;
    }

    fn placeInWorkArea(self: *StatusTip, area: ?win.RECT, encoded: [:0]const u16, show_topmost: bool) !void {
        const active_dpi = self.shell.dpi;
        const m = layout_ui.Metrics.fromFont(active_dpi, self.shell.font.line_height);
        const margin = active_dpi.pixels(layout_ui.Space.md);
        const max_width = if (area) |work| @max(1, @min(active_dpi.pixels(430), work.right - work.left - 2 * margin)) else active_dpi.pixels(430);
        const max_height = if (area) |work| @max(1, work.bottom - work.top - 2 * margin) else std.math.maxInt(i32);
        const min_height = active_dpi.pixels(m.label + layout_ui.Space.sm * 2 + layout_ui.Space.md);
        const measured = measureTipHeight(self.shell.font, active_dpi, encoded, max_width);
        self.measured_text_h = if (measured) |value| value.text_h else 0;
        const width = max_width;
        const height = @max(1, @min(@max(min_height, if (measured) |value| value.total_h else min_height), max_height));
        const prev_repositioning = self.shell.repositioning;
        self.shell.repositioning = true;
        defer self.shell.repositioning = prev_repositioning;
        if (area) |work| {
            const x = @max(work.left, work.right - margin - width);
            const y = @max(work.top, work.bottom - margin - height);
            if (!windows.placeTopLevelNoActivate(self.window, x, y, width, height, true, show_topmost))
                return error.ShowStatusTip;
        } else if (!windows.resizeTopLevelNoActivate(self.window, width, height)) {
            return error.ShowStatusTip;
        }
    }

    pub fn close(self: *StatusTip) void {
        var window = self.window;
        var shell = self.shell;
        const text_w = self.text_w;
        self.* = .{};
        shell.closeWindow(&window);
        if (text_w) |old| windows.heap.free(old);
    }

    pub fn expire(self: *StatusTip, now: u64) void {
        const deadline = self.deadline orelse return;
        if (deadline <= now) self.close();
    }
};

const TipMetrics = struct { text_h: i32, total_h: i32 };

fn measureTipHeight(font: windows.GuiFont, dpi: windows.Dpi, text_w: [:0]const u16, width: i32) ?TipMetrics {
    const dc = win.GetDC(null) orelse return null;
    defer _ = win.ReleaseDC(null, dc);
    const previous = if (font.handle != null) win.SelectObject(dc, win.gdiObj(font.handle)) else null;
    defer if (previous != null) {
        _ = win.SelectObject(dc, previous);
    };
    const border_x = win.GetSystemMetricsForDpi(win.SM_CXBORDER, dpi.value);
    const border_y = win.GetSystemMetricsForDpi(win.SM_CYBORDER, dpi.value);
    const pad = dpi.pixels(layout_ui.Space.md);
    var measured: win.RECT = .{ .left = 0, .top = 0, .right = @max(1, width - (pad + border_x) * 2), .bottom = 0 };
    const text_h = win.DrawTextW(dc, text_w.ptr, @intCast(text_w.len), &measured, win.DT_LEFT | win.DT_WORDBREAK | win.DT_NOPREFIX | win.DT_CALCRECT);
    if (text_h <= 0) return null;
    return .{ .text_h = text_h, .total_h = text_h + (pad + border_y) * 2 };
}

const handle = window_shell.makeWndProc(StatusTip, &StatusTip.window_hooks, .{ .track_minimum = false, .unbound_ctl_color = false }, onMessage);

fn onMessage(self: *StatusTip, hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) win.LRESULT {
    switch (message) {
        win.WM_ERASEBKGND => return 1,
        win.WM_SETTEXT => {
            const result = win.DefWindowProcW(hwnd, message, wparam, lparam);
            _ = win.InvalidateRect(hwnd, null, 0);
            return result;
        },
        win.WM_PAINT => {
            var paint = std.mem.zeroes(win.PAINTSTRUCT);
            const dc = win.BeginPaint(hwnd, &paint) orelse return 0;
            defer _ = win.EndPaint(hwnd, &paint);
            var rect: win.RECT = undefined;
            if (win.GetClientRect(hwnd, &rect) == 0) return 0;
            _ = win.FillRect(dc, &rect, windows.surfaceBrush());
            const pad = self.shell.dpi.pixels(layout_ui.Space.md);
            rect = .{
                .left = pad,
                .top = pad,
                .right = @max(pad, rect.right - pad),
                .bottom = @max(pad + 1, rect.bottom - pad),
            };
            const previous = if (self.shell.font.handle != null) win.SelectObject(dc, win.gdiObj(self.shell.font.handle)) else null;
            defer if (previous != null) {
                _ = win.SelectObject(dc, previous);
            };
            _ = win.SetBkMode(dc, win.TRANSPARENT);
            _ = win.SetTextColor(dc, win.GetSysColor(win.COLOR_WINDOWTEXT));
            if (self.text_w) |encoded| {
                if (encoded.len > 0) {
                    const avail_h = rect.bottom - rect.top;
                    if (self.measured_text_h > 0 and self.measured_text_h < avail_h)
                        rect.top += @divTrunc(avail_h - self.measured_text_h, 2);
                    _ = win.DrawTextW(dc, encoded.ptr, @intCast(encoded.len), &rect, win.DT_LEFT | win.DT_WORDBREAK | win.DT_NOPREFIX);
                }
            }
            return 0;
        },
        else => return win.DefWindowProcW(hwnd, message, wparam, lparam),
    }
}
