//! Dedicated desktop-session GUI tests for Support (`ShortcutDialog`), StatusTip,
//! ReactionProgress, and ReactionTimer — imported only by `desktop_tests.zig` so
//! headless `chatpalette-app-tests` never compiles or skips these Win32 screen tests.
const std = @import("std");
const t = std.testing;
const h = @import("desktop_harness.zig");
const windows = h.windows;
const win = h.win;
const storage = h.storage;
const desktop = h.desktop;
const host_bridge = h.host_bridge;
const shortcuts = h.shortcuts;
const support = desktop.support;
const status_tip = desktop.status_tip;
const reaction_progress = desktop.reaction_progress;
const TestSink = h.TestSink;
const createDummyWindow = h.createDummyWindow;

const ShortcutDialog = support.ShortcutDialog;
const StatusTip = status_tip.StatusTip;
const Overlay = reaction_progress.Overlay;
const Timer = desktop.app_state.ReactionTimer;

test "desktop: modal shortcut dialog retries a disabled owner without changing its draft or successor" {
    const Probe = struct {
        fail: bool = true,
        successor: win.HWND = null,
        enable_attempts: usize = 0,

        fn observe(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, context: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            const self: *@This() = @ptrFromInt(context);
            if (message == win.WM_ENABLE and wparam != 0) {
                self.enable_attempts += 1;
                if (self.successor != null) {
                    _ = win.SetWindowPos(self.successor, win.HWND_TOP, 0, 0, 0, 0, win.SWP_NOMOVE | win.SWP_NOSIZE | win.SWP_NOACTIVATE | win.SWP_SHOWWINDOW);
                    _ = win.EnableWindow(hwnd, 0);
                } else if (self.fail) {
                    _ = win.EnableWindow(hwnd, 0);
                }
            }
            return win.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };
    const parent = try h.createDummyWindowEx(0, win.WS_OVERLAPPEDWINDOW, 0, 0, 360, 260, null);
    defer _ = win.DestroyWindow(parent);
    const successor = try createDummyWindow(win.WS_POPUP, parent);
    defer _ = win.DestroyWindow(successor);
    var probe: Probe = .{};
    try t.expect(win.SetWindowSubclass(parent, Probe.observe, 82, @intFromPtr(&probe)) != 0);
    defer _ = win.RemoveWindowSubclass(parent, Probe.observe, 82);
    _ = win.ShowWindow(parent, win.SW_SHOWNOACTIVATE);
    var snapshot = try storage.Snapshot.clone(t.allocator, .{});
    defer snapshot.deinit();
    var sink: TestSink = .{};
    const host_port = sink.hostPort();
    {
        var dialog: ShortcutDialog = .{};
        defer dialog.close();
        _ = try dialog.openDialogWithPort(parent, &snapshot, host_port);
        try t.expect(dialog.isOpen() and win.IsWindowEnabled(parent) == 0);
        _ = win.SendMessageW(dialog.hwnd(), win.WM_CLOSE, 0, 0);
        try t.expect(dialog.isOpen() and dialog.modalOwnerParent() == parent);
        try t.expect(win.IsWindowVisible(dialog.hwnd()) != 0 and win.IsWindowEnabled(parent) == 0);
        try t.expectEqual(@as(usize, 1), probe.enable_attempts);
        try h.expectWindowTextContains(dialog.hwnd(), "親画面を有効にできませんでした");
        probe.fail = false;
        _ = win.SendMessageW(dialog.hwnd(), win.WM_CLOSE, 0, 0);
        try t.expect(!dialog.isOpen() and dialog.hwnd() == null and win.IsWindowEnabled(parent) != 0);
        try t.expectEqual(@as(usize, 2), probe.enable_attempts);
        try t.expectEqual(@as(usize, 1), sink.shortcut_closed_count);
    }
    {
        var dialog: ShortcutDialog = .{};
        defer dialog.close();
        _ = try dialog.openDialogWithPort(parent, &snapshot, host_port);
        probe.successor = successor;
        _ = win.SendMessageW(dialog.hwnd(), win.WM_CLOSE, 0, 0);
        try t.expect(!dialog.isOpen() and dialog.hwnd() == null);
        try t.expect(win.IsWindowVisible(successor) != 0 and win.IsWindowEnabled(parent) == 0);
        try t.expectEqual(@as(usize, 3), probe.enable_attempts);
        try t.expectEqual(@as(usize, 2), sink.shortcut_closed_count);
    }
}

test "desktop: non-nested shortcut dialog locks parent, scrolls with wheel, and fires onClosed without a nested loop" {
    const host = try h.createDummyWindowEx(0, win.WS_OVERLAPPEDWINDOW, 0, 0, 320, 240, null);
    defer _ = win.DestroyWindow(host);
    _ = win.ShowWindow(host, win.SW_SHOWNOACTIVATE);
    var snapshot = try storage.Snapshot.clone(t.allocator, .{});
    defer snapshot.deinit();

    var sink: TestSink = .{};
    const host_port = sink.hostPort();
    var dialog: ShortcutDialog = .{};
    defer dialog.close();
    _ = try dialog.openDialogWithPort(host, &snapshot, host_port);
    try t.expect(dialog.isOpen());
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(host));
    try t.expect(dialog.windowAwayFrom(host) == dialog.hwnd());
    try t.expect(dialog.windowAwayFrom(dialog.hwnd()) == null);

    // Wheel message routed via handleDialogMessageForRoot exercises scrollShortcutsWithWheel.
    var wheel_msg = std.mem.zeroes(win.MSG);
    wheel_msg.hwnd = dialog.firstEdit();
    wheel_msg.message = win.WM_MOUSEWHEEL;
    wheel_msg.wParam = @as(win.WPARAM, @as(u16, @bitCast(@as(i16, -win.WHEEL_DELTA)))) << 16;
    try t.expect(dialog.handleDialogMessageForRoot(dialog.hwnd(), &wheel_msg));

    // Closing via WM_CLOSE destroys dialog, re-enables host, and invokes onClosed immediately.
    _ = win.SendMessageW(dialog.hwnd(), win.WM_CLOSE, 0, 0);
    try t.expect(!dialog.isOpen());
    try t.expect(dialog.hwnd() == null);
    try t.expect(win.IsWindowEnabled(host) != 0);
    try t.expectEqual(@as(usize, 1), sink.shortcut_closed_count);

    // External DestroyWindow triggers WM_NCDESTROY cleanup without permanent modal lock.
    _ = try dialog.openDialogWithPort(host, &snapshot, host_port);
    try t.expect(dialog.isOpen());
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(host));
    _ = win.DestroyWindow(dialog.hwnd());
    try t.expect(!dialog.isOpen());
    try t.expect(dialog.hwnd() == null);
    try t.expect(win.IsWindowEnabled(host) != 0);
    try t.expectEqual(@as(usize, 2), sink.shortcut_closed_count);
}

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
    try t.expect(timer.matches(armed_id) == null);
    try t.expect(elapsed_ms >= 15 and elapsed_ms < 1000);
}

test "desktop: ShortcutDialog onDestroy transitions to closed atomically before callbacks and tolerates reentrant close" {
    const Probe = struct {
        dialog: *ShortcutDialog,
        saw_open_in_closed: bool = true,
        closed_calls: usize = 0,

        fn dispatchCommand(ctx: *anyopaque, cmd: host_bridge.HostCommand) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (cmd) {
                .shortcut_closed => {
                    self.closed_calls += 1;
                    self.saw_open_in_closed = self.dialog.isOpen() or self.dialog.hwnd() != null;
                    // Reentrant close() must be an idempotent no-op without double-freeing baseline.
                    self.dialog.close();
                },
                else => {},
            }
        }
    };
    const host = try createDummyWindow(0, null);
    defer _ = win.DestroyWindow(host);

    var snapshot = try storage.Snapshot.clone(t.allocator, .{});
    defer snapshot.deinit();
    var dialog: ShortcutDialog = .{};
    defer dialog.close();
    var probe: Probe = .{ .dialog = &dialog };
    _ = try dialog.openDialogWithPort(host, &snapshot, .{ .context = &probe, .command_fn = Probe.dispatchCommand });
    const hwnd = dialog.hwnd() orelse return error.MissingShortcutDialog;
    try t.expect(dialog.isOpen());
    _ = win.DestroyWindow(hwnd);
    try t.expectEqual(@as(usize, 1), probe.closed_calls);
    try t.expect(!probe.saw_open_in_closed);
    try t.expect(!dialog.isOpen() and dialog.hwnd() == null);
}

test "desktop: V40 24A ShortcutDialog.requestClose survives synchronous DestroyWindow during parent EnableWindow without double onClosed" {
    const Probe = struct {
        dialog: *ShortcutDialog,
        reentered: bool = false,

        fn parentSubclass(hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: usize, ref: usize) callconv(.winapi) win.LRESULT {
            const self: *@This() = @ptrFromInt(ref);
            if (msg == win.WM_ENABLE and wparam != 0 and !self.reentered) {
                self.reentered = true;
                if (self.dialog.hwnd()) |dlg_hwnd| {
                    _ = win.DestroyWindow(dlg_hwnd);
                }
            }
            return win.DefSubclassProc(hwnd, msg, wparam, lparam);
        }
    };
    const host = try createDummyWindow(win.WS_POPUP | win.WS_VISIBLE, null);
    defer _ = win.DestroyWindow(host);

    var snapshot = try storage.Snapshot.clone(t.allocator, .{});
    defer snapshot.deinit();
    var dialog: ShortcutDialog = .{};
    defer dialog.close();
    var sink: TestSink = .{};
    var probe: Probe = .{ .dialog = &dialog };
    _ = try dialog.openDialogWithPort(host, &snapshot, sink.hostPort());
    const hwnd = dialog.hwnd() orelse return error.MissingShortcutDialog;
    try t.expect(win.SetWindowSubclass(host, Probe.parentSubclass, 97, @intFromPtr(&probe)) != 0);
    defer _ = win.RemoveWindowSubclass(host, Probe.parentSubclass, 97);

    // WM_CLOSE drives requestClose() -> releaseParent() -> WM_ENABLE(TRUE) -> synchronous DestroyWindow(hwnd).
    _ = win.SendMessageW(hwnd, win.WM_CLOSE, 0, 0);
    try t.expect(probe.reentered);
    try t.expectEqual(@as(usize, 1), sink.shortcut_closed_count);
    try t.expect(!dialog.isOpen() and dialog.hwnd() == null);
    try t.expect(win.IsWindowEnabled(host) != 0);
}

test "desktop: V45 29A ShortcutDialog open failure performs 0 double-free and rolls back lifecycle cleanly" {
    var sink: TestSink = .{};
    var snapshot = try storage.Snapshot.clone(t.allocator, .{});
    defer snapshot.deinit();
    var dialog: ShortcutDialog = .{};
    defer dialog.close();
    const invalid_parent: win.HWND = @ptrFromInt(0xDEAD);
    try t.expectError(error.CreateSupportDialog, dialog.openDialogWithPort(invalid_parent, &snapshot, sink.hostPort()));
    try t.expect(!dialog.isOpen());
    try t.expect(!dialog.lifecycle.isActive());
    try t.expect(dialog.hwnd() == null);
}
