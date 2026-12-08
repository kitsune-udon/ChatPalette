const std = @import("std");
const ui_contract = @import("ui_contract");
const windows = @import("desktop_win");
const layout_mod = @import("desktop_core").layout;
const win = windows.api;

const wm_focus_changed = ui_contract.wm_viewport_focus_changed;
const wm_reflow = ui_contract.wm_viewport_reflow;

fn minimumTrack(window: win.HWND, dpi: windows.Dpi, limits: *win.MINMAXINFO) void {
    // The legacy minimum is a DPI-scaled client size. Its outer frame
    // should stay fixed while the viewport's scrollbars appear or disappear.
    const client = dpi.pixels(160);
    var outer = win.RECT{ .left = 0, .top = 0, .right = client, .bottom = client };
    const style: u32 = @bitCast(win.GetWindowLongW(window, win.GWL_STYLE));
    const ex_style: u32 = @bitCast(win.GetWindowLongW(window, win.GWL_EXSTYLE));
    const frame = style & ~@as(u32, win.WS_VSCROLL | win.WS_HSCROLL);
    if (win.AdjustWindowRectExForDpi(&outer, frame, @intFromBool(win.GetMenu(window) != null), ex_style, dpi.value) == 0) return;
    const area = windows.workArea(window);
    const width = if (area) |work| work.right - work.left else std.math.maxInt(i32);
    const height = if (area) |work| work.bottom - work.top else std.math.maxInt(i32);
    limits.ptMinTrackSize.x = trackAxis(outer.right - outer.left, limits.ptMinTrackSize.x, limits.ptMaxTrackSize.x, width);
    limits.ptMinTrackSize.y = trackAxis(outer.bottom - outer.top, limits.ptMinTrackSize.y, limits.ptMaxTrackSize.y, height);
}

fn trackAxis(requested: i32, system_minimum: i32, system_maximum: i32, work_area: i32) i32 {
    const ceiling = if (system_maximum > 0) @min(system_maximum, work_area) else work_area;
    return @max(system_minimum, @min(requested, ceiling));
}

fn trackFocus(child: win.HWND, parent: win.HWND, styles: win.DWORD) !void {
    if (styles & win.WS_TABSTOP == 0) return;
    if (win.SetWindowSubclass(child, focusProcedure, 1, windows.number(parent)) == 0) return error.TrackViewportFocus;
}

inline fn resolveControlId(id: anytype) u16 {
    const T = @TypeOf(id);
    if (T == @TypeOf(null)) return 0;
    return switch (@typeInfo(T)) {
        .optional => if (id) |v| resolveControlId(v) else 0,
        .@"enum" => @intFromEnum(id),
        .int, .comptime_int => @intCast(id),
        else => @compileError("unsupported control id type: " ++ @typeName(T)),
    };
}

/// Non-generic child control creation core shared across all desktop screens (zero monomorphizations).
pub fn createControlRaw(parent: win.HWND, kind: [:0]const u16, caption: [:0]const u16, styles: win.DWORD, id: u16, visible: bool) !win.HWND {
    const hwnd = windows.createChildControlWide(parent, kind, caption, styles, id, visible);
    if (hwnd == null) return error.CreateDesktopControl;
    try trackFocus(hwnd, parent, styles);
    return hwnd;
}

pub fn createControlUtf8Raw(parent: win.HWND, kind: [:0]const u16, caption: []const u8, styles: win.DWORD, id: u16) !win.HWND {
    var stack = std.heap.stackFallback(512, windows.heap);
    const scratch = stack.get();
    const wide_text = try std.unicode.utf8ToUtf16LeAllocZ(scratch, caption);
    defer scratch.free(wide_text);
    return createControlRaw(parent, kind, wide_text, styles, id, true);
}

pub inline fn createControlWide(parent: win.HWND, kind: [:0]const u16, caption: [:0]const u16, styles: win.DWORD, id: anytype) !win.HWND {
    return createControlRaw(parent, kind, caption, styles, resolveControlId(id), true);
}

pub inline fn createControlHidden(parent: win.HWND, comptime kind: []const u8, comptime caption: []const u8, styles: win.DWORD, id: anytype) !win.HWND {
    return createControlRaw(parent, windows.wide(kind), windows.wide(caption), styles, resolveControlId(id), false);
}

pub inline fn createControl(parent: win.HWND, comptime kind: []const u8, comptime caption: []const u8, styles: win.DWORD, id: anytype) !win.HWND {
    return createControlRaw(parent, windows.wide(kind), windows.wide(caption), styles, resolveControlId(id), true);
}

pub inline fn createControlUtf8(parent: win.HWND, comptime kind: []const u8, caption: []const u8, styles: win.DWORD, id: anytype) !win.HWND {
    return createControlUtf8Raw(parent, windows.wide(kind), caption, styles, resolveControlId(id));
}

fn isReadOnlyMultilineEdit(child: win.HWND) bool {
    const style: u32 = @bitCast(win.GetWindowLongW(child, win.GWL_STYLE));
    if (style & (win.ES_MULTILINE | win.ES_READONLY) != (win.ES_MULTILINE | win.ES_READONLY)) return false;
    var class_name: [16]u16 = undefined;
    const len = win.GetClassNameW(child, &class_name, class_name.len);
    return len == 4 and std.os.windows.eqlIgnoreCaseWTF16(class_name[0..4], windows.wide("Edit"));
}

fn focusProcedure(child: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, id: usize, parent: usize) callconv(.winapi) win.LRESULT {
    if (message == win.WM_NCDESTROY) _ = win.RemoveWindowSubclass(child, focusProcedure, id);
    if (message == win.WM_ENTERMENULOOP or message == win.WM_EXITMENULOOP) {
        _ = win.SendMessageW(@ptrFromInt(parent), message, wparam, lparam);
    }
    const result = win.DefSubclassProc(child, message, wparam, lparam);
    if (message == win.WM_GETDLGCODE and (wparam == win.VK_TAB or wparam == windows.core.VK_RETURN) and lparam != 0 and isReadOnlyMultilineEdit(child)) {
        return result & ~@as(win.LRESULT, win.DLGC_WANTALLKEYS | win.DLGC_WANTTAB);
    }
    if (message == win.WM_SETFOCUS and win.GetFocus() == child)
        _ = win.SendMessageW(@ptrFromInt(parent), wm_focus_changed, 0, 0);
    return result;
}

pub const Viewport = struct {
    x: i32 = 0,
    y: i32 = 0,
    owner: win.HWND = null,
    updating: bool = false,
    repaint: bool = false,
    follow_focus: bool = false,
    pending_scroll: ?Position = null,
    posted: bool = false,
    batch: win.HDWP = null,
    const Position = struct { x: i32, y: i32 };

    pub fn arrangeWithCapacity(self: *Viewport, window: win.HWND, capacity: c_int, ctx: *anyopaque, draw: *const fn (*anyopaque) void) void {
        if (self.owner != window) self.* = .{ .owner = window };
        if (self.updating) {
            self.repaint = true;
            return;
        }
        self.updating = true;
        for (0..2) |_| {
            self.repaint = false;
            if (self.pending_scroll) |position| {
                self.x = position.x;
                self.y = position.y;
                self.pending_scroll = null;
            }
            var before: win.RECT = undefined;
            const measured = win.GetWindowRect(window, &before) != 0;
            self.batch = win.BeginDeferWindowPos(capacity);
            draw(ctx);
            if (self.batch) |hdwp| {
                _ = win.EndDeferWindowPos(hdwp);
                self.batch = null;
            }
            if (self.owner != window) return;
            if (win.IsWindow(window) == 0) {
                self.* = .{};
                return;
            }
            var after: win.RECT = undefined;
            if (measured and win.GetWindowRect(window, &after) != 0 and
                (before.right - before.left != after.right - after.left or before.bottom - before.top != after.bottom - after.top))
                self.repaint = true;
            if (!self.repaint and self.follow_focus) {
                self.follow_focus = false;
                self.repaint = self.revealFocusNow(window);
            }
            if (!self.repaint) break;
        }
        self.updating = false;
        if (self.repaint and !self.posted) self.posted = win.PostMessageW(window, wm_reflow, 0, 0) != 0;
    }

    fn takeReflow(self: *Viewport, window: win.HWND) bool {
        if (!self.posted or self.owner != window) return false;
        self.posted = false;
        return self.repaint;
    }

    pub fn handleMessage(
        self: *Viewport,
        hwnd: win.HWND,
        message: win.UINT,
        wparam: win.WPARAM,
        lparam: win.LPARAM,
        dpi: windows.Dpi,
        scrollable: bool,
        track_minimum: bool,
        ctx: *anyopaque,
        resize_fn: ?*const fn (*anyopaque) void,
    ) bool {
        switch (message) {
            win.WM_SIZE => {
                if (!self.updating and wparam != win.SIZE_MINIMIZED) {
                    const prev_follow = self.follow_focus;
                    if (scrollable) self.follow_focus = true;
                    if (resize_fn) |cb| cb(ctx);
                    if (!prev_follow) self.follow_focus = false;
                }
                return true;
            },
            wm_reflow => {
                if (self.takeReflow(hwnd)) {
                    if (resize_fn) |cb| cb(ctx);
                }
                return true;
            },
            wm_focus_changed => {
                if (!scrollable) return false;
                if (self.revealFocus(hwnd)) {
                    if (resize_fn) |cb| cb(ctx);
                }
                return true;
            },
            win.WM_GETMINMAXINFO => {
                if (!scrollable or !track_minimum) return false;
                const limits: *win.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
                minimumTrack(hwnd, dpi, limits);
                return true;
            },
            win.WM_HSCROLL, win.WM_VSCROLL => {
                if (!scrollable or lparam != 0) return false;
                const bar: c_int = if (message == win.WM_HSCROLL) win.SB_HORZ else win.SB_VERT;
                if (self.scroll(hwnd, bar, wparam, dpi)) {
                    if (resize_fn) |cb| cb(ctx);
                }
                return true;
            },
            win.WM_MOUSEWHEEL => {
                if (!scrollable) return false;
                if (self.wheel(hwnd, wparam, dpi)) {
                    if (resize_fn) |cb| cb(ctx);
                }
                return true;
            },
            else => return false,
        }
    }

    pub fn revealFocusErased(ctx: *anyopaque, hwnd: win.HWND) bool {
        const self: *Viewport = @ptrCast(@alignCast(ctx));
        return self.revealFocus(hwnd);
    }

    fn acceptScroll(self: *Viewport, destination: Position, changed: bool) bool {
        self.follow_focus = false;
        if (self.updating) {
            if (changed) self.pending_scroll = destination;
        } else {
            self.pending_scroll = null;
            self.x = destination.x;
            self.y = destination.y;
        }
        return changed;
    }

    fn scrollPosition(self: Viewport) Position {
        return self.pending_scroll orelse .{ .x = self.x, .y = self.y };
    }

    pub const Size = struct { width: i32, height: i32 };
    pub const Compact = struct { below_width: i32, minimum_height: i32 };

    pub fn layout(self: *Viewport, window: win.HWND, dpi: windows.Dpi, normal: Size, compact: ?Compact) ?Size {
        var client: win.RECT = undefined;
        if (win.GetClientRect(window, &client) == 0 or client.right <= 0 or client.bottom <= 0) return null;
        const style: u32 = @bitCast(win.GetWindowLongW(window, win.GWL_STYLE));
        const vertical = win.GetSystemMetricsForDpi(win.SM_CXVSCROLL, dpi.value);
        const horizontal = win.GetSystemMetricsForDpi(win.SM_CYHSCROLL, dpi.value);
        const available: Size = .{
            .width = client.right + if (style & win.WS_VSCROLL != 0) vertical else @as(i32, 0),
            .height = client.bottom + if (style & win.WS_HSCROLL != 0) horizontal else @as(i32, 0),
        };
        const visible, const content = measure(dpi, available, normal, compact, vertical, horizontal);
        setBar(window, style, win.SB_HORZ, &self.x, visible.width, content.width);
        setBar(window, style, win.SB_VERT, &self.y, visible.height, content.height);
        return content;
    }

    fn place(self: *Viewport, dpi: windows.Dpi, hwnd: win.HWND, x: i32, y: i32, width: i32, height: i32) void {
        if (hwnd == null) return;
        const left = dpi.pixels(x);
        const top = dpi.pixels(y);
        const px_x = left - self.x;
        const px_y = top - self.y;
        const px_w = dpi.pixels(x + width) - left;
        const px_h = dpi.pixels(y + height) - top;
        if (self.owner != null) {
            var cur: win.RECT = undefined;
            if (win.GetWindowRect(hwnd, &cur) != 0) {
                _ = win.MapWindowPoints(null, self.owner, @ptrCast(&cur), 2);
                if (cur.left == px_x and cur.top == px_y and
                    (cur.right - cur.left) == px_w and (cur.bottom - cur.top) == px_h)
                {
                    return;
                }
            }
        }
        if (self.batch) |hdwp| {
            const next = win.DeferWindowPos(hdwp, hwnd, null, px_x, px_y, px_w, px_h, win.SWP_NOZORDER | win.SWP_NOACTIVATE | win.SWP_NOCOPYBITS);
            if (next != null) {
                self.batch = next;
                return;
            }
            self.batch = null;
        }
        _ = win.MoveWindow(hwnd, px_x, px_y, px_w, px_h, 1);
    }

    pub fn placeRect(self: *Viewport, dpi: windows.Dpi, hwnd: win.HWND, rect: layout_mod.Rect) void {
        self.place(dpi, hwnd, rect.x, rect.y, rect.width, rect.height);
    }

    pub fn scroll(self: *Viewport, window: win.HWND, bar: c_int, wparam: win.WPARAM, dpi: windows.Dpi) bool {
        const info = scrollInfo(window, bar) orelse return false;
        var destination = self.scrollPosition();
        const offset = if (bar == win.SB_HORZ) &destination.x else &destination.y;
        const page: i32 = @intCast(@min(info.nPage, @as(win.UINT, std.math.maxInt(i32))));
        const line = dpi.pixels(24);
        const next = switch (windows.low(wparam)) {
            win.SB_LINEUP => offset.* - line,
            win.SB_LINEDOWN => offset.* + line,
            win.SB_PAGEUP => offset.* - page,
            win.SB_PAGEDOWN => offset.* + page,
            win.SB_TOP => info.nMin,
            win.SB_BOTTOM => info.nMax,
            win.SB_THUMBTRACK => info.nTrackPos,
            win.SB_THUMBPOSITION => if (info.nMax <= std.math.maxInt(u16)) @as(i32, windows.high(wparam)) else offset.*,
            else => return false,
        };
        const changed = moveOffset(offset, info, next);
        return self.acceptScroll(destination, changed);
    }

    pub fn wheel(self: *Viewport, window: win.HWND, wparam: win.WPARAM, dpi: windows.Dpi) bool {
        const info = scrollInfo(window, win.SB_VERT) orelse return false;
        const delta: i16 = @bitCast(windows.high(wparam));
        var destination = self.scrollPosition();
        const changed = moveOffset(&destination.y, info, destination.y - win.MulDiv(delta, dpi.pixels(96), win.WHEEL_DELTA));
        return self.acceptScroll(destination, changed);
    }

    pub fn revealFocus(self: *Viewport, window: win.HWND) bool {
        if (self.owner != window or window == null) return false;
        if (self.updating or self.repaint) {
            self.pending_scroll = null;
            self.follow_focus = true;
            return false;
        }
        return self.revealFocusNow(window);
    }

    fn revealFocusNow(self: *Viewport, window: win.HWND) bool {
        if (self.x == 0 and self.y == 0) {
            const style: u32 = @bitCast(win.GetWindowLongW(window, win.GWL_STYLE));
            if ((style & (win.WS_HSCROLL | win.WS_VSCROLL)) == 0) return false;
        }
        const focus = win.GetFocus();
        if (focus == null or win.IsChild(window, focus) == 0) return false;
        var child: win.RECT = undefined;
        var client: win.RECT = undefined;
        if (win.GetWindowRect(focus, &child) == 0 or win.GetClientRect(window, &client) == 0) return false;
        _ = win.MapWindowPoints(null, window, @ptrCast(&child), 2);
        const dx = revealOffset(child.left, child.right, client.right);
        const dy = revealOffset(child.top, child.bottom, client.bottom);
        self.x += dx;
        self.y += dy;
        return dx != 0 or dy != 0;
    }

    fn setBar(window: win.HWND, style: u32, bar: c_int, offset: *i32, visible: i32, content: i32) void {
        const safe_visible = @max(1, visible);
        const safe_content = @max(safe_visible, content);
        const page_u32: win.UINT = @intCast(safe_visible);
        offset.* = std.math.clamp(offset.*, 0, safe_content - safe_visible);
        const style_flag: u32 = if (bar == win.SB_HORZ) win.WS_HSCROLL else win.WS_VSCROLL;
        const currently_shown = (style & style_flag) != 0;
        const needs_bar = safe_content > safe_visible;
        if (!currently_shown and !needs_bar) return;
        if (scrollInfo(window, bar)) |existing| {
            if (currently_shown == needs_bar and
                existing.nMin == 0 and
                existing.nMax == safe_content - 1 and
                existing.nPage == page_u32 and
                existing.nPos == offset.*) return;
        }
        var info = std.mem.zeroes(win.SCROLLINFO);
        info.cbSize = @sizeOf(win.SCROLLINFO);
        info.fMask = win.SIF_RANGE | win.SIF_PAGE | win.SIF_POS;
        info.nMax = safe_content - 1;
        info.nPage = page_u32;
        info.nPos = offset.*;
        _ = win.SetScrollInfo(window, bar, &info, 1);
    }
};

fn scrollInfo(window: win.HWND, bar: c_int) ?win.SCROLLINFO {
    var info = std.mem.zeroes(win.SCROLLINFO);
    info.cbSize = @sizeOf(win.SCROLLINFO);
    info.fMask = win.SIF_ALL;
    return if (win.GetScrollInfo(window, bar, &info) != 0) info else null;
}

fn moveOffset(offset: *i32, info: win.SCROLLINFO, next: i32) bool {
    if (info.nPage == 0) return false;
    const page: i32 = @intCast(@min(info.nPage, @as(win.UINT, std.math.maxInt(i32))));
    const max_pos = @max(info.nMin, info.nMax -| (page - 1));
    const clipped = std.math.clamp(next, info.nMin, max_pos);
    if (offset.* == clipped) return false;
    offset.* = clipped;
    return true;
}

fn measure(dpi: windows.Dpi, available: Viewport.Size, normal: Viewport.Size, compact: ?Viewport.Compact, vertical: i32, horizontal: i32) struct { Viewport.Size, Viewport.Size } {
    var minimum: Viewport.Size = .{ .width = dpi.pixels(normal.width), .height = dpi.pixels(normal.height) };
    var visible = pageSize(available, minimum, vertical, horizontal);
    if (compact) |rule| {
        if (visible.width < dpi.pixels(rule.below_width)) {
            minimum.height = @max(minimum.height, dpi.pixels(rule.minimum_height));
            visible = pageSize(available, minimum, vertical, horizontal);
        }
    }
    return .{ visible, .{ .width = @max(minimum.width, visible.width), .height = @max(minimum.height, visible.height) } };
}

fn pageSize(available: Viewport.Size, minimum: Viewport.Size, vertical: i32, horizontal: i32) Viewport.Size {
    var width = available.width;
    var height = available.height;
    if (width < minimum.width) height = @max(1, available.height - horizontal);
    if (height < minimum.height) width = @max(1, available.width - vertical);
    if (width < minimum.width) height = @max(1, available.height - horizontal);
    return .{ .width = width, .height = height };
}

fn revealOffset(near: i32, far: i32, extent: i32) i32 {
    if (far - near >= extent or near < 0) return near;
    return @max(far - extent, 0);
}

test "one scrollbar reserves space for the other only when necessary" {
    const minimum: Viewport.Size = .{ .width = 344, .height = 405 };
    try std.testing.expectEqual(Viewport.Size{ .width = 343, .height = 388 }, pageSize(.{ .width = 360, .height = 405 - 1 }, minimum, 17, 16));
    try std.testing.expectEqual(Viewport.Size{ .width = 360, .height = 405 }, pageSize(.{ .width = 360, .height = 405 }, minimum, 17, 16));
    try std.testing.expectEqual(Viewport.Size{ .width = 340, .height = 424 }, pageSize(.{ .width = 340, .height = 440 }, minimum, 17, 16));
}

test "desktop DPI scales compact viewport thresholds and scrollbar pages once" {
    const dpi: windows.Dpi = .{ .value = 144 };
    const normal: Viewport.Size = .{ .width = 344, .height = 373 };
    const compact: Viewport.Compact = .{ .below_width = 535, .minimum_height = 405 };
    const width = dpi.pixels(compact.below_width);
    const height = dpi.pixels(normal.height);
    const wide_page, const wide_content = measure(dpi, .{ .width = width, .height = height }, normal, compact, 26, 24);
    try std.testing.expectEqual(wide_content, wide_page);
    const narrow_page, const narrow_content = measure(dpi, .{ .width = width - 1, .height = height }, normal, compact, 26, 24);
    try std.testing.expectEqual(width - 1 - 26, narrow_page.width);
    try std.testing.expectEqual(height, narrow_page.height);
    try std.testing.expectEqual(@as(i32, 608), narrow_content.height);
}

test "viewport minimum track preserves the OS floor and respects the available ceiling" {
    try std.testing.expectEqual(@as(i32, 192), trackAxis(192, 100, 1400, 1000));
    try std.testing.expectEqual(@as(i32, 212), trackAxis(192, 212, 1400, 1000));
    try std.testing.expectEqual(@as(i32, 180), trackAxis(192, 100, 180, 1000));
    try std.testing.expectEqual(@as(i32, 170), trackAxis(192, 100, 1400, 170));
    try std.testing.expectEqual(@as(i32, 100), trackAxis(192, 100, 1400, 60));
}

test "desktop_win copyText and fmtTruncate preserve UTF-8/UTF-16 surrogate boundaries" {
    var wide_buf: [16]u16 = undefined;
    windows.copyText(&wide_buf, "A\xff\xfe😀B");
    try std.testing.expectEqual(@as(u16, 'A'), wide_buf[0]);
    try std.testing.expectEqual(@as(u16, 0xFFFD), wide_buf[1]);
    try std.testing.expectEqual(@as(u16, 0xFFFD), wide_buf[2]);
    try std.testing.expectEqual(@as(u16, 0xD83D), wide_buf[3]);
    try std.testing.expectEqual(@as(u16, 0xDE00), wide_buf[4]);
    try std.testing.expectEqual(@as(u16, 'B'), wide_buf[5]);
    try std.testing.expectEqual(@as(u16, 0), wide_buf[6]);

    var small_utf8: [7]u8 = undefined;
    const truncated = windows.fmtTruncate(&small_utf8, "A{s}", .{"日本語テスト"});
    try std.testing.expect(std.unicode.utf8ValidateSlice(truncated));
    try std.testing.expectEqualStrings("A日本", truncated);
    var tiny_utf8: [3]u8 = undefined;
    const emoji_trunc = windows.fmtTruncate(&tiny_utf8, "{s}", .{"😀X"});
    try std.testing.expect(std.unicode.utf8ValidateSlice(emoji_trunc));
    try std.testing.expectEqualStrings("", emoji_trunc);

    var small: [3]u16 = undefined;
    windows.copyText(&small, "A👏B");
    try std.testing.expectEqual(@as(u16, 'A'), small[0]);
    try std.testing.expectEqual(@as(u16, 0), small[1]);
    var bigger: [5]u16 = undefined;
    windows.copyText(&bigger, "A👏B");
    try std.testing.expectEqualSlices(u16, &.{ 'A', 0xd83d, 0xdc4f, 'B', 0 }, &bigger);
}
