//! Dedicated desktop-session GUI tests for StatusTip,
//! ReactionProgress, and ReactionTimer — imported only by `desktop_tests.zig` so
//! headless `chatpalette-app-tests` never compiles or skips these Win32 screen tests.
const std = @import("std");
const t = std.testing;
const h = @import("desktop_harness.zig");
const windows = h.windows;
const win = h.win;
const desktop = h.desktop;
const shortcuts = h.shortcuts;
const status_tip = desktop.status_tip;
const reaction_progress = desktop.reaction_progress;
const createDummyWindow = h.createDummyWindow;

const StatusTip = status_tip.StatusTip;
const Overlay = reaction_progress.Overlay;
const Timer = desktop.app_state.ReactionTimer;

test "desktop: status messages expire from their latest replacement, unless persistent or cleared" {
    var tip: StatusTip = .{};
    defer tip.close();
    try tip.show("old", 0, 150);
    try tip.show("new", 50, 500);
    tip.expire(300);
    try h.expectWindowText(tip.window, "new");
    try t.expect(win.IsWindowVisible(tip.window) != 0);
    const ex_style: u32 = @bitCast(win.GetWindowLongW(tip.window, win.GWL_EXSTYLE));
    try t.expect((ex_style & win.WS_EX_NOACTIVATE) != 0);
    try t.expect(win.GetForegroundWindow() != tip.window);
    tip.expire(550);
    try t.expect(tip.window == null);

    try tip.show("temporary", 550, 150);
    try tip.show("waiting", 550, 0);
    tip.expire(800);
    try t.expect(win.IsWindowVisible(tip.window) != 0);
    h.sendDpiChanged(tip.window, 192, 430, 54);
    try t.expectEqual(@as(u32, 192), tip.shell.dpi.value);
    try tip.show("", 800, 0);
    try t.expect(tip.window == null);

    // External DestroyWindow triggers WM_NCDESTROY cleanup and allows clean reopen.
    try tip.show("external", 900, 500);
    try t.expect(tip.window != null and tip.shell.font.handle != null);
    _ = win.DestroyWindow(tip.window);
    try t.expect(tip.window == null and tip.shell.font.handle == null);
    try tip.show("reopened", 950, 500);
    try t.expect(tip.window != null and win.IsWindowVisible(tip.window) != 0);
}

test "desktop: finished reaction applies pointer passthrough until the next run" {
    const host = try createDummyWindow(0, null);
    defer _ = win.DestroyWindow(host);
    var overlay: Overlay = .{};
    defer overlay.close();
    try overlay.open(host);
    const keys = try shortcuts.validate(shortcuts.default_keys);
    const flags = win.WS_EX_LAYERED | win.WS_EX_TRANSPARENT;
    try t.expect(overlay.update("進捗", keys, .running));
    try t.expect(overlay.showChecked());
    try t.expect(win.GetWindowLongW(overlay.window, win.GWL_EXSTYLE) & flags == 0);
    try t.expect(win.IsWindowVisible(overlay.stop) != 0 and win.IsWindowEnabled(overlay.stop) != 0);

    try t.expect(overlay.update("完了", keys, .finished));
    try t.expect(win.IsWindowVisible(overlay.window) != 0);
    try t.expect(win.GetWindowLongW(overlay.window, win.GWL_EXSTYLE) & flags == flags);
    try t.expect(win.IsWindowVisible(overlay.stop) == 0);

    try t.expect(overlay.update("進捗", keys, .running));
    try t.expect(win.GetWindowLongW(overlay.window, win.GWL_EXSTYLE) & flags == 0);
    try t.expect(win.IsWindowVisible(overlay.stop) != 0 and win.IsWindowEnabled(overlay.stop) != 0);
    var stop_rect: win.RECT = undefined;
    var hint_rect: win.RECT = undefined;
    try t.expect(win.GetWindowRect(overlay.stop, &stop_rect) != 0);
    try t.expect(win.GetWindowRect(overlay.hint, &hint_rect) != 0);
    try t.expect(stop_rect.top >= hint_rect.bottom);

    h.sendDpiChanged(overlay.window, 192, 800, 456);
    try t.expectEqual(@as(u32, 192), overlay.shell.dpi.value);
}

test "desktop: reaction overlay keeps construction private and recovers from native child failure" {
    const Probe = struct {
        const Mode = enum { fail_child, cancel_open, construct, close };
        threadlocal var active: ?*@This() = null;

        overlay: *Overlay,
        host: win.HWND,
        keys: shortcuts.Bindings,
        mode: Mode,
        parent: win.HWND = null,
        children: usize = 0,
        destroyed: bool = false,
        unpublished: bool = false,
        nested_open: ?anyerror = null,
        nested_update: bool = false,
        nested_show: bool = false,

        fn checkUnpublished(self: *@This()) void {
            self.unpublished = self.overlay.window == null and self.overlay.summary == null and
                self.overlay.stop == null and self.overlay.hint == null;
            self.overlay.open(self.host) catch |err| {
                self.nested_open = err;
            };
            self.nested_update = self.overlay.update("Reentrant progress", self.keys, .running);
            self.nested_show = self.overlay.showChecked();
        }

        fn observe(code: c_int, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
            const self = active orelse return win.CallNextHookEx(null, code, wparam, lparam);
            if (code == win.HCBT_CREATEWND) {
                const creating: *const win.CBT_CREATEWNDW = @ptrFromInt(@as(usize, @bitCast(lparam)));
                const parent = creating.lpcs[0].hwndParent orelse return win.CallNextHookEx(null, code, wparam, lparam);
                var name: [80]u16 = undefined;
                const length = win.GetClassNameW(parent, &name, name.len);
                if (length <= 0 or !std.mem.eql(u16, name[0..@intCast(length)], reaction_progress.class))
                    return win.CallNextHookEx(null, code, wparam, lparam);
                self.parent = parent;
                self.children += 1;
                if (self.children == 1) {
                    self.checkUnpublished();
                    if (self.mode == .cancel_open) self.overlay.close();
                }
                if (self.mode == .fail_child and self.children == 4) return 1;
            } else if (code == win.HCBT_DESTROYWND and self.parent != null and wparam == @intFromPtr(self.parent)) {
                self.destroyed = true;
                if (self.mode == .close) self.checkUnpublished();
            }
            return win.CallNextHookEx(null, code, wparam, lparam);
        }

        fn expectUnpublished(self: @This()) !void {
            try t.expect(self.unpublished and !self.nested_update and !self.nested_show);
            try t.expectEqual(@as(?anyerror, error.ReactionProgressBusy), self.nested_open);
        }
    };
    const host = try createDummyWindow(0, null);
    defer _ = win.DestroyWindow(host);
    var overlay: Overlay = .{};
    defer overlay.close();
    const keys = try shortcuts.validate(shortcuts.default_keys);
    var probe: Probe = .{ .overlay = &overlay, .host = host, .keys = keys, .mode = .fail_child };
    Probe.active = &probe;
    defer Probe.active = null;
    const hook = win.SetWindowsHookExW(win.WH_CBT, @ptrCast(&Probe.observe), null, windows.core.GetCurrentThreadId()) orelse
        return error.CreateOverlayTestHook;
    defer _ = win.UnhookWindowsHookEx(hook);

    try t.expectError(error.CreateReactionProgressControl, overlay.open(host));
    try probe.expectUnpublished();
    try t.expect(probe.children == 4 and probe.destroyed and win.IsWindow(probe.parent) == 0);
    try t.expect(overlay.window == null and overlay.lifecycle == .stable);

    probe = .{ .overlay = &overlay, .host = host, .keys = keys, .mode = .cancel_open };
    try t.expectError(error.ReactionProgressClosed, overlay.open(host));
    try probe.expectUnpublished();
    try t.expect(probe.destroyed and win.IsWindow(probe.parent) == 0);
    try t.expect(overlay.window == null and overlay.lifecycle == .stable);

    probe = .{ .overlay = &overlay, .host = host, .keys = keys, .mode = .construct };
    try overlay.open(host);
    try probe.expectUnpublished();
    try t.expect(probe.children == 4 and overlay.window == probe.parent and win.IsWindow(overlay.window) != 0);
    try t.expect(overlay.summary != null and overlay.hint != null and overlay.stop != null and overlay.shell.font.handle != null);
    for ([_]win.HWND{ overlay.summary, overlay.hint, overlay.stop }) |child|
        try t.expect(win.GetParent(child) == overlay.window);
    try t.expect(win.IsWindowVisible(overlay.window) == 0);
    const done = overlay.window;
    try overlay.open(host);
    try t.expect(overlay.window == done and probe.children == 4);

    probe = .{ .overlay = &overlay, .host = host, .keys = keys, .mode = .close, .parent = done };
    overlay.close();
    try probe.expectUnpublished();
    try t.expect(probe.destroyed and win.IsWindow(done) == 0 and overlay.window == null);

    // External DestroyWindow triggers WM_NCDESTROY cleanup and allows clean reopen.
    try overlay.open(host);
    const ext_hwnd = overlay.window orelse return error.MissingOverlayWindow;
    try t.expect(overlay.shell.font.handle != null);
    _ = win.DestroyWindow(ext_hwnd);
    try t.expect(overlay.window == null and overlay.hint == null and overlay.shell.font.handle == null and overlay.lifecycle == .stable);
    try overlay.open(host);
    try t.expect(overlay.window != null and win.IsWindow(overlay.window) != 0);
}

test "desktop: high-resolution reaction timer wakes waitable handle near target duration and disarms backup WM_TIMER" {
    const handle = try createDummyWindow(0, null);
    defer _ = win.DestroyWindow(handle);

    var timer = Timer.init(10);
    defer timer.deinit(handle);
    var clock = try std.time.Timer.start();
    try t.expect(timer.armNs(handle, .send, 25 * std.time.ns_per_ms));
    const armed_id = timer.armed.?.id;
    const wait_handle = timer.waitHandle() orelse return error.MissingHighResTimer;
    try t.expectEqual(@as(win.DWORD, windows.core.WAIT_OBJECT_0), windows.core.WaitForSingleObject(wait_handle, 500));
    const elapsed_ms = clock.read() / std.time.ns_per_ms;
    try t.expectEqual(@as(?Timer.Kind, .send), timer.consumeWaitable(handle));
    try t.expect(timer.waitHandle() == null);
    try t.expect(timer.armed == null);
    try t.expect(timer.consumeMessage(handle, armed_id) == null);
    try t.expect(elapsed_ms >= 15 and elapsed_ms < 1000);
}
