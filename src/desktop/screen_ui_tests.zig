//! Dedicated desktop-session GUI tests for Support, SupportDocument, StatusTip,
//! ReactionProgress, and ReactionTimer — imported only by `ui_tests.zig` so
//! headless `chatpalette-app-tests` never compiles or skips these 7 Win32 screen tests.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const storage = @import("storage");
const shortcuts = @import("shortcuts.zig");
const support = @import("support.zig");
const support_document = @import("support_document.zig");
const status_tip = @import("status_tip.zig");
const reaction_progress = @import("reaction_progress.zig");
const reaction_timer = @import("reaction_timer.zig");

const ShortcutDialog = support.ShortcutDialog;
const Document = support_document.Document;
const StatusTip = status_tip.StatusTip;
const Overlay = reaction_progress.Overlay;
const Timer = reaction_timer.Timer;

test "desktop: modal shortcut dialog retries a disabled owner without changing its draft or successor" {
    try @import("test_mode.zig").requireDesktop();
    const Probe = struct {
        fail: bool = true,
        successor: win.HWND = null,
        enable_attempts: usize = 0,
        closed_count: usize = 0,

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
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }

        fn noopSave(_: *anyopaque, _: win.HWND, _: [storage.action_count][]const u8) bool {
            return false;
        }

        fn onClosed(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.closed_count += 1;
        }
    };
    const t = std.testing;
    const module = win.GetModuleHandleW(null);
    const parent = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), win.WS_OVERLAPPEDWINDOW, 0, 0, 360, 260, null, null, module, null) orelse
        return error.CreateSupportRestoreParent;
    defer _ = win.DestroyWindow(parent);
    const successor = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), win.WS_POPUP, 0, 0, 50, 50, parent, null, module, null) orelse
        return error.CreateSupportRestoreSuccessor;
    defer _ = win.DestroyWindow(successor);
    var probe: Probe = .{};
    try t.expect(windows.SetWindowSubclass(parent, Probe.observe, 82, @intFromPtr(&probe)) != 0);
    defer _ = windows.RemoveWindowSubclass(parent, Probe.observe, 82);
    _ = win.ShowWindow(parent, win.SW_SHOWNOACTIVATE);
    var snapshot = try storage.Snapshot.clone(t.allocator, .{});
    defer snapshot.deinit();
    {
        var dialog: ShortcutDialog = .{};
        defer dialog.close();
        try dialog.openDialog(parent, &snapshot, &probe, Probe.noopSave, Probe.onClosed);
        try t.expect(dialog.isOpen() and win.IsWindowEnabled(parent) == 0);
        _ = win.SendMessageW(dialog.window, win.WM_CLOSE, 0, 0);
        try t.expect(dialog.isOpen() and dialog.owner.parent == parent);
        try t.expect(win.IsWindowVisible(dialog.window) != 0 and win.IsWindowEnabled(parent) == 0);
        try t.expectEqual(@as(usize, 1), probe.enable_attempts);
        const title = try windows.text(dialog.window, t.allocator);
        defer t.allocator.free(title);
        try t.expect(std.mem.indexOf(u8, title, "親画面を有効にできませんでした") != null);
        probe.fail = false;
        _ = win.SendMessageW(dialog.window, win.WM_CLOSE, 0, 0);
        try t.expect(!dialog.isOpen() and dialog.window == null and win.IsWindowEnabled(parent) != 0);
        try t.expectEqual(@as(usize, 2), probe.enable_attempts);
        try t.expectEqual(@as(usize, 1), probe.closed_count);
    }
    {
        var dialog: ShortcutDialog = .{};
        defer dialog.close();
        try dialog.openDialog(parent, &snapshot, &probe, Probe.noopSave, Probe.onClosed);
        probe.successor = successor;
        _ = win.SendMessageW(dialog.window, win.WM_CLOSE, 0, 0);
        try t.expect(!dialog.isOpen() and dialog.window == null);
        try t.expect(win.IsWindowVisible(successor) != 0 and win.IsWindowEnabled(parent) == 0);
        try t.expectEqual(@as(usize, 3), probe.enable_attempts);
        try t.expectEqual(@as(usize, 2), probe.closed_count);
    }
}

test "desktop: non-nested shortcut dialog locks parent, scrolls with wheel, and fires onClosed without a nested loop" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const Probe = struct {
        closed: usize = 0,
        fn noopSave(_: *anyopaque, _: win.HWND, _: [storage.action_count][]const u8) bool {
            return false;
        }
        fn onClosed(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.closed += 1;
        }
    };
    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), win.WS_OVERLAPPEDWINDOW, 0, 0, 320, 240, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestOwnerUnavailable;
    defer _ = win.DestroyWindow(host);
    _ = win.ShowWindow(host, win.SW_SHOWNOACTIVATE);
    var snapshot = try storage.Snapshot.clone(testing.allocator, .{});
    defer snapshot.deinit();

    var probe: Probe = .{};
    var dialog: ShortcutDialog = .{};
    defer dialog.close();
    try dialog.openDialog(host, &snapshot, &probe, Probe.noopSave, Probe.onClosed);
    try testing.expect(dialog.isOpen());
    try testing.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(host));
    try testing.expect(dialog.windowAwayFrom(host) == dialog.window);
    try testing.expect(dialog.windowAwayFrom(dialog.window) == null);

    // Wheel message routed via handleDialogMessage exercises scrollShortcutsWithWheel.
    var wheel_msg = std.mem.zeroes(win.MSG);
    wheel_msg.hwnd = dialog.edits[0];
    wheel_msg.message = win.WM_MOUSEWHEEL;
    wheel_msg.wParam = @as(win.WPARAM, @as(u16, @bitCast(@as(i16, -win.WHEEL_DELTA)))) << 16;
    try testing.expect(dialog.handleDialogMessage(&wheel_msg));

    // Closing via WM_CLOSE destroys dialog, re-enables host, and invokes onClosed immediately.
    _ = win.SendMessageW(dialog.window, win.WM_CLOSE, 0, 0);
    try testing.expect(!dialog.isOpen());
    try testing.expect(dialog.window == null);
    try testing.expect(win.IsWindowEnabled(host) != 0);
    try testing.expectEqual(@as(usize, 1), probe.closed);

    // External DestroyWindow triggers WM_NCDESTROY cleanup without permanent modal lock.
    try dialog.openDialog(host, &snapshot, &probe, Probe.noopSave, Probe.onClosed);
    try testing.expect(dialog.isOpen());
    try testing.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(host));
    _ = win.DestroyWindow(dialog.window);
    try testing.expect(!dialog.isOpen());
    try testing.expect(dialog.window == null);
    try testing.expect(win.IsWindowEnabled(host) != 0);
    try testing.expectEqual(@as(usize, 2), probe.closed);
}

test "desktop: copying a copyable support document shows confirmation status" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 80, 50, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestOwnerUnavailable;
    defer _ = win.DestroyWindow(host);

    var doc: Document = .{};
    defer doc.close();
    try doc.show(host, .{ .reaction = "結果テスト本文" }, false);
    const window = doc.dialog.window orelse return error.MissingReactionDocument;
    try t.expect(doc.dialog.document_status != null);
    try t.expectEqual(@as(win.LONG, 0), win.GetWindowLongW(doc.dialog.document_status, win.GWL_STYLE) & win.WS_VISIBLE);
    {
        const before = try windows.text(doc.dialog.document_status, t.allocator);
        defer t.allocator.free(before);
        try t.expectEqualStrings("", before);
    }
    _ = win.SendMessageW(window, win.WM_COMMAND, support_document.copy_id, 0);
    try t.expect((win.GetWindowLongW(doc.dialog.document_status, win.GWL_STYLE) & win.WS_VISIBLE) != 0);
    {
        const after = try windows.text(doc.dialog.document_status, t.allocator);
        defer t.allocator.free(after);
        try t.expectEqualStrings("クリップボードにコピーしました。", after);
    }
    try t.expectEqual(windows.defaultButtonResult(support_document.cancel_id), win.SendMessageW(window, win.DM_GETDEFID, 0, 0));
    try doc.show(host, .{ .reaction = "更新後の結果" }, false);
    try t.expectEqual(@as(win.LONG, 0), win.GetWindowLongW(doc.dialog.document_status, win.GWL_STYLE) & win.WS_VISIBLE);
    {
        const cleared = try windows.text(doc.dialog.document_status, t.allocator);
        defer t.allocator.free(cleared);
        try t.expectEqualStrings("", cleared);
    }
    var enter = std.mem.zeroes(win.MSG);
    enter.hwnd = doc.dialog.document;
    enter.message = win.WM_KEYDOWN;
    enter.wParam = win.VK_RETURN;
    try t.expect(doc.filterMessage(&enter));
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(window));

    // External WM_NCDESTROY (without calling doc.close()) must release shell resources and reset all child HWNDs.
    _ = win.DestroyWindow(window);
    try t.expect(doc.dialog.window == null);
    try t.expect(doc.dialog.document == null and doc.dialog.cancel == null and doc.dialog.document_status == null);
    try t.expect(doc.dialog.shell.font.handle == null);
}

test "desktop: status messages expire from their latest replacement, unless persistent or cleared" {
    try @import("test_mode.zig").requireDesktop();
    var tip: StatusTip = .{};
    defer tip.close();
    const foreground = win.GetForegroundWindow();
    try tip.show(null, "old", 0, 150);
    try tip.show(null, "new", 50, 500);
    tip.expire(300);
    const caption = try windows.text(tip.window, std.testing.allocator);
    defer std.testing.allocator.free(caption);
    try std.testing.expectEqualStrings("new", caption);
    try std.testing.expect(win.IsWindowVisible(tip.window) != 0);
    try std.testing.expectEqual(foreground, win.GetForegroundWindow());
    tip.expire(550);
    try std.testing.expect(tip.window == null);

    try tip.show(null, "temporary", 550, 150);
    try tip.show(null, "waiting", 550, 0);
    tip.expire(800);
    try std.testing.expect(win.IsWindowVisible(tip.window) != 0);
    var suggested = win.RECT{ .left = 0, .top = 0, .right = 430, .bottom = 54 };
    _ = win.SendMessageW(tip.window, win.WM_DPICHANGED, (@as(usize, 192) << 16) | 192, @bitCast(@intFromPtr(&suggested)));
    try std.testing.expectEqual(@as(u32, 192), tip.shell.dpi.value);
    try tip.show(null, "", 800, 0);
    try std.testing.expect(tip.window == null);

    // External DestroyWindow triggers WM_NCDESTROY cleanup and allows clean reopen.
    try tip.show(null, "external", 900, 500);
    try std.testing.expect(tip.window != null and tip.shell.font.handle != null);
    _ = win.DestroyWindow(tip.window);
    try std.testing.expect(tip.window == null and tip.shell.font.handle == null and tip.text_w == null);
    try tip.show(null, "reopened", 950, 500);
    try std.testing.expect(tip.window != null and win.IsWindowVisible(tip.window) != 0);
}

test "desktop: finished reaction applies pointer passthrough until the next run" {
    try @import("test_mode.zig").requireDesktop();
    const expect = std.testing.expect;
    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.CreateOverlayTestHost;
    defer _ = win.DestroyWindow(host);
    var overlay: Overlay = .{};
    defer overlay.close();
    try overlay.open(host);
    const keys = try shortcuts.validate(shortcuts.default_keys);
    const flags = win.WS_EX_LAYERED | win.WS_EX_TRANSPARENT;
    try expect(overlay.update("進捗", keys, .running));
    try expect(overlay.showChecked());
    try expect(win.GetWindowLongW(overlay.window, win.GWL_EXSTYLE) & flags == 0);
    try expect(win.IsWindowVisible(overlay.stop) != 0 and win.IsWindowEnabled(overlay.stop) != 0);

    try expect(overlay.update("完了", keys, .finished));
    try expect(win.IsWindowVisible(overlay.window) != 0);
    try expect(win.GetWindowLongW(overlay.window, win.GWL_EXSTYLE) & flags == flags);
    try expect(win.IsWindowVisible(overlay.stop) == 0);

    try expect(overlay.update("進捗", keys, .running));
    try expect(win.GetWindowLongW(overlay.window, win.GWL_EXSTYLE) & flags == 0);
    try expect(win.IsWindowVisible(overlay.stop) != 0 and win.IsWindowEnabled(overlay.stop) != 0);
    var stop_rect: win.RECT = undefined;
    var hint_rect: win.RECT = undefined;
    try expect(win.GetWindowRect(overlay.stop, &stop_rect) != 0);
    try expect(win.GetWindowRect(overlay.hint, &hint_rect) != 0);
    try expect(stop_rect.top >= hint_rect.bottom);

    var suggested = win.RECT{ .left = 0, .top = 0, .right = 800, .bottom = 456 };
    _ = win.SendMessageW(overlay.window, win.WM_DPICHANGED, (@as(usize, 192) << 16) | 192, @bitCast(@intFromPtr(&suggested)));
    try std.testing.expectEqual(@as(u32, 192), overlay.shell.dpi.value);
}

test "desktop: reaction overlay keeps construction private and recovers from native child failure" {
    try @import("test_mode.zig").requireDesktop();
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
                self.overlay.hint == null and self.overlay.stop == null and self.overlay.shell.font.handle == null;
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
            try std.testing.expect(self.unpublished and !self.nested_update and !self.nested_show);
            try std.testing.expectEqual(@as(?anyerror, error.ReactionProgressBusy), self.nested_open);
        }
    };
    const expect = std.testing.expect;
    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.CreateOverlayTestHost;
    defer _ = win.DestroyWindow(host);
    var overlay: Overlay = .{};
    defer overlay.close();
    const keys = try shortcuts.validate(shortcuts.default_keys);
    var probe: Probe = .{ .overlay = &overlay, .host = host, .keys = keys, .mode = .fail_child };
    Probe.active = &probe;
    defer Probe.active = null;
    const hook = win.SetWindowsHookExW(win.WH_CBT, @ptrCast(&Probe.observe), null, win.GetCurrentThreadId()) orelse
        return error.CreateOverlayTestHook;
    defer _ = win.UnhookWindowsHookEx(hook);

    try std.testing.expectError(error.CreateReactionProgressControl, overlay.open(host));
    try probe.expectUnpublished();
    try expect(probe.children == 4 and probe.destroyed and win.IsWindow(probe.parent) == 0);
    try expect(overlay.window == null and overlay.lifecycle == .stable);

    probe = .{ .overlay = &overlay, .host = host, .keys = keys, .mode = .cancel_open };
    try std.testing.expectError(error.ReactionProgressClosed, overlay.open(host));
    try probe.expectUnpublished();
    try expect(probe.destroyed and win.IsWindow(probe.parent) == 0);
    try expect(overlay.window == null and overlay.lifecycle == .stable);

    probe = .{ .overlay = &overlay, .host = host, .keys = keys, .mode = .construct };
    try overlay.open(host);
    try probe.expectUnpublished();
    try expect(probe.children == 4 and overlay.window == probe.parent and win.IsWindow(overlay.window) != 0);
    try expect(overlay.summary != null and overlay.hint != null and overlay.stop != null and overlay.shell.font.handle != null);
    for ([_]win.HWND{ overlay.summary, overlay.hint, overlay.stop }) |child|
        try expect(win.GetParent(child) == overlay.window);
    try expect(win.IsWindowVisible(overlay.window) == 0);
    const done = overlay.window;
    try overlay.open(host);
    try expect(overlay.window == done and probe.children == 4);

    probe = .{ .overlay = &overlay, .host = host, .keys = keys, .mode = .close, .parent = done };
    overlay.close();
    try probe.expectUnpublished();
    try expect(probe.destroyed and win.IsWindow(done) == 0 and overlay.window == null);

    // External DestroyWindow triggers WM_NCDESTROY cleanup and allows clean reopen.
    try overlay.open(host);
    const ext_hwnd = overlay.window orelse return error.MissingOverlayWindow;
    try expect(overlay.shell.font.handle != null);
    _ = win.DestroyWindow(ext_hwnd);
    try expect(overlay.window == null and overlay.shell.font.handle == null and overlay.lifecycle == .stable);
    try overlay.open(host);
    try expect(overlay.window != null and win.IsWindow(overlay.window) != 0);
}

test "desktop: high-resolution reaction timer wakes waitable handle near target duration and disarms backup WM_TIMER" {
    try @import("test_mode.zig").requireDesktop();
    const handle = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 16, 16, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestReactionWindow;
    defer _ = win.DestroyWindow(handle);

    var timer = Timer.init(10);
    defer timer.deinit(handle);
    var clock = try std.time.Timer.start();
    try std.testing.expect(timer.armNs(handle, .send, 25 * std.time.ns_per_ms));
    const armed_id = timer.armed.?.id;
    const wait_handle = timer.waitHandle() orelse return error.MissingHighResTimer;
    try std.testing.expectEqual(@as(win.DWORD, win.WAIT_OBJECT_0), win.WaitForSingleObject(wait_handle, 500));
    const elapsed_ms = clock.read() / std.time.ns_per_ms;
    try std.testing.expectEqual(@as(?Timer.Kind, .send), timer.consumeWaitable(handle));
    try std.testing.expect(timer.waitHandle() == null);
    try std.testing.expect(timer.armed == null);
    try std.testing.expect(timer.matches(armed_id) == null);
    try std.testing.expect(elapsed_ms >= 20 and elapsed_ms < 200);
}
