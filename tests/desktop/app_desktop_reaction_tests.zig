//! Interactive desktop-session App reaction progress and timer tests.
const std = @import("std");
const t = std.testing;
const h = @import("desktop_harness.zig");
const windows = h.windows;
const win = h.win;
const operations = h.operations;
const feedback = h.feedback;
const host_bridge = h.host_bridge;
const app_state = h.app_state;
const Preparation = h.Preparation;
const app_reactions = h.app_reaction;
const main = h.main;
const allocator = h.allocator;
const App = h.App;
const createDummyWindow = h.createDummyWindow;
const handleHostMessage = main.handleHostMessage;

test "desktop: reaction progress updates unified palette status bar and overlay summary" {
    var app: App = .{ .db = undefined, .snapshot = undefined };
    try app.ui.palette.open();
    defer app.ui.palette.close();
    app.window = app.ui.palette.window;
    app.ui.palette.alert("警告バナーを維持します。");
    app.ui.palette.loadReactionDefaults(.{});
    try h.expectWindowText(app.ui.palette.message, "標準設定を読み込みました。変更は今回の実行だけに適用します。");
    try t.expect(!app.ui.palette.alert_banner.isVisible());
    try app_reactions.openReactionProgress(&app, null);
    defer app.ui.reaction_progress.close();
    _ = app_reactions.updateReactionProgress(&app, "リアクションの操作が完了しました。", .finished);
    try h.expectWindowText(app.ui.palette.message, "リアクションの操作が完了しました。");
    try h.expectWindowText(app.ui.reaction_progress.summary, "リアクションの操作が完了しました。");
}

test "desktop: a completed reaction does not suppress the next shortcut notice" {
    var app: App = .{ .db = undefined, .snapshot = undefined };
    try app.ui.palette.open();
    defer app.ui.palette.close();
    app.window = app.ui.palette.window;
    defer app.ui.status_tip.close();
    defer app.ui.reaction_progress.close();
    try app_reactions.openReactionProgress(&app, null);
    try t.expect(app.ui.reaction_progress.showChecked());
    app.reportText("このキーに弾幕が割り当てられていません。");
    try t.expect(app.ui.status_tip.window == null);

    app_reactions.publishReactionResult(&app, null, .stopped, null);
    app.reportText("このキーに弾幕が割り当てられていません。");
    try t.expect(win.IsWindowVisible(app.ui.status_tip.window) != 0);
    try t.expect(win.IsWindowVisible(app.ui.reaction_progress.window) != 0);
    try t.expectEqual(feedback.Reason.stopped, app.reactions.last_outcome.?.reason);

    app.ui.reaction_progress.anchor = app.window;
    app.reactions.activity = .{ .starting = .{
        .window = windows.number(app.ui.reaction_progress.window),
        .generation = app.queue.generation,
    } };
    try t.expect(!app_reactions.failReactionStart(&app, null, .wrong_window));
    try t.expectEqual(app.ui.reaction_progress.window, app.ui.reaction_progress.anchor);
}

test "desktop: a due reaction posts an immediate continuation to the current generation" {
    const handle = try createDummyWindow(0, null);
    defer _ = win.DestroyWindow(handle);
    var app: App = .{ .db = undefined, .snapshot = undefined, .window = handle };
    try t.expect(app_reactions.scheduleReactionAdvance(&app, @enumFromInt(42), 0));
    var message: win.MSG = undefined;
    try t.expect(win.PeekMessageW(&message, handle, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE) != 0);
    const event = app.events.pop() orelse return error.MissingAdvanceEvent;
    try t.expectEqual(host_bridge.HostEvent{ .advance_reaction = @enumFromInt(42) }, event);
    try t.expectEqual(@as(win.BOOL, 0), win.PeekMessageW(&message, handle, win.WM_TIMER, win.WM_TIMER, win.PM_REMOVE));
}

test "desktop: queued timers from finished reactions and preparations cannot finish later operations" {
    const handle = try createDummyWindow(0, null);
    defer _ = win.DestroyWindow(handle);
    var app: App = .{
        .db = undefined,
        .snapshot = undefined,
        .window = handle,
    };
    defer app.ui.reaction_progress.close();
    defer app.reactions.timer.deinit(app.window);

    const job: operations.Reaction = .{ .target = 1, .video = "Fixture0001".*, .page = @splat(0), .kind = 1, .count = 2, .interval = 100 };
    app.reactions.activity = .{ .sending = .{ .job = job, .clock = try std.time.Timer.start() } };
    try t.expect(app_reactions.scheduleReactionAdvance(&app, .initial, 60000));
    const obsolete_send = app.reactions.timer.armed.?.id;
    app_reactions.finishReaction(&app, .stopped);
    try t.expect(app.reactions.timer.armed == null);

    app.reactions.generation = @enumFromInt(1);
    app.reactions.activity = .{ .preparing = .{ .mode = .reaction_check, .target = 1, .video = job.video, .page = job.page, .generation = @enumFromInt(1), .due = 0 } };
    try t.expect(app.reactions.timer.arm(app.window, .preparation, 60000));
    const obsolete_preparation = app.reactions.timer.armed.?.id;
    _ = handleHostMessage(&app, handle, win.WM_TIMER, obsolete_send, 0);
    try t.expect(app.reactions.activity == .preparing and app.reactions.last_outcome.?.reason == .stopped);
    _ = handleHostMessage(&app, handle, win.WM_TIMER, obsolete_preparation, 0);
    try t.expect(app.reactions.activity == .idle and app.reactions.last_outcome.?.reason == .wrong_window);

    app.reactions.generation = @enumFromInt(2);
    app.reactions.activity = .{ .sending = .{ .job = job, .clock = try std.time.Timer.start() } };
    try t.expect(app_reactions.scheduleReactionAdvance(&app, @enumFromInt(2), 60000));
    const current_send = app.reactions.timer.armed.?.id;
    try t.expect(current_send != obsolete_send and current_send != obsolete_preparation);
    _ = handleHostMessage(&app, handle, win.WM_TIMER, obsolete_send, 0);
    _ = handleHostMessage(&app, handle, win.WM_TIMER, obsolete_preparation, 0);
    app.postHostEvent(.{ .advance_reaction = .initial });
    main.drainHostEvents(&app);
    try t.expectEqualDeep(job, app.reactions.sendingPtr().?.job);
    _ = handleHostMessage(&app, handle, win.WM_TIMER, current_send, 0);
    try t.expect(app.reactions.activity == .idle and app.reactions.timer.armed == null);
}

test "desktop: a stop reentered from progress rendering leaves the terminal controls and retires the clock" {
    const Reentry = struct {
        fn stopDuringText(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, id: win.UINT_PTR, data: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            if (message == win.WM_SETTEXT) {
                _ = win.RemoveWindowSubclass(hwnd, stopDuringText, id);
                const app: *App = @ptrFromInt(data);
                app_reactions.stop(app);
            }
            return win.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };

    const host = try createDummyWindow(0, null);
    defer _ = win.DestroyWindow(host);
    const status = try createDummyWindow(win.WS_CHILD, host);
    var app: App = .{
        .db = undefined,
        .snapshot = undefined,
        .window = host,
    };
    defer app.ui.reaction_progress.close();
    defer app.reactions.timer.deinit(app.window);
    app.ui.palette.message = status;
    app.reactions.activity = .{ .sending = .{
        .job = .{
            .target = 1,
            .video = "Fixture0001".*,
            .page = @splat(0),
            .kind = 1,
            .count = 10,
            .interval = 200,
            .completed = 1,
        },
        .clock = try std.time.Timer.start(),
    } };
    try app_reactions.openReactionProgress(&app, null);
    try t.expect(app_reactions.scheduleReactionAdvance(&app, app.reactions.generation, 60000));
    try t.expect(win.SetWindowSubclass(status, Reentry.stopDuringText, 1, @intFromPtr(&app)) != 0);
    defer _ = win.RemoveWindowSubclass(status, Reentry.stopDuringText, 1);
    _ = app_reactions.updateReactionProgress(&app, "実行中の古い表示", .running);

    try t.expect(app.reactions.activity == .idle and app.reactions.timer.armed == null);
    const result = app.reactions.last_outcome orelse return error.TestReactionResultMissing;
    try t.expectEqual(feedback.Reason.stopped, result.reason);
    try t.expectEqual(@as(u32, 1), result.counts.?.completed);
    const palette_status = try windows.text(status, t.allocator);
    defer t.allocator.free(palette_status);
    const overlay_status = try windows.text(app.ui.reaction_progress.summary, t.allocator);
    defer t.allocator.free(overlay_status);
    try t.expect(std.mem.indexOf(u8, palette_status, "中止しました。") != null);
    try t.expectEqualStrings(palette_status, overlay_status);
    try t.expect(win.IsWindowEnabled(app.ui.reaction_progress.stop) == 0);
    try t.expect(win.GetWindowLongW(app.ui.reaction_progress.stop, win.GWL_STYLE) & win.WS_VISIBLE == 0);

    const pending: Preparation = .{
        .mode = .reaction_check,
        .target = 1,
        .video = "Fixture0001".*,
        .page = @splat(0),
        .generation = app.reactions.generation,
        .due = 0,
    };
    app.reactions.activity = .{ .preparing = pending };
    try t.expect(app_reactions.schedulePreparation(&app, pending, 60000));
    try t.expect(win.SetWindowSubclass(status, Reentry.stopDuringText, 1, @intFromPtr(&app)) != 0);
    _ = app_reactions.showPreparationCountdown(&app, 3000);
    try t.expect(app.reactions.activity == .idle and app.reactions.timer.armed == null);
    try t.expect(!app_reactions.schedulePreparation(&app, pending, 1000));
    try t.expectEqual(feedback.Reason.stopped, app.reactions.last_outcome.?.reason);
}

test "desktop: reaction buttons reconcile a stop while starting and a replacement while releasing" {
    const Reentry = struct {
        app: *App,
        replacement: ?operations.Reaction = null,
        replacement_started: bool = false,
        replacement_enqueue_error: ?anyerror = null,

        fn duringEnable(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, id: win.UINT_PTR, data: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            if (message == win.WM_ENABLE) {
                _ = win.RemoveWindowSubclass(hwnd, duringEnable, id);
                const probe: *@This() = @ptrFromInt(data);
                if (probe.replacement) |job| probe.replacement_started = app_reactions.startReaction(probe.app, job, null, 1000);
                app_reactions.stop(probe.app);
            }
            return win.DefSubclassProc(hwnd, message, wparam, lparam);
        }

        fn duringTerminalStatus(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, id: win.UINT_PTR, data: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            if (message == win.WM_SETTEXT) {
                _ = win.RemoveWindowSubclass(hwnd, duringTerminalStatus, id);
                const probe: *@This() = @ptrFromInt(data);
                probe.app.queue.enqueue(allocator, .{ .action = .reaction, .window = 1 }, 0, null) catch |failure| {
                    probe.replacement_enqueue_error = failure;
                    return win.DefSubclassProc(hwnd, message, wparam, lparam);
                };
                probe.app.reactions.revision +%= 1;
            }
            return win.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };

    const module = win.GetModuleHandleW(null);
    const host = try createDummyWindow(0, null);
    defer _ = win.DestroyWindow(host);
    const start = win.CreateWindowExW(0, windows.wide("BUTTON"), windows.wide(""), win.WS_CHILD, 0, 0, 20, 20, host, null, module, null) orelse
        return error.TestReactionStartControl;
    const stop_button = win.CreateWindowExW(0, windows.wide("BUTTON"), windows.wide(""), win.WS_CHILD, 0, 0, 20, 20, host, null, module, null) orelse
        return error.TestReactionStopControl;
    const status = try createDummyWindow(win.WS_CHILD, host);
    var app: App = .{ .db = undefined, .snapshot = undefined, .window = host };
    defer app.ui.reaction_progress.close();
    defer app.reactions.timer.deinit(app.window);
    defer app.queue.deinit(allocator);
    app.ui.palette.reaction.start_button = start;
    app.ui.palette.reaction.stop_button = stop_button;
    app_state.updateReactionButtons(&app);
    var probe: Reentry = .{ .app = &app };
    const job: operations.Reaction = .{ .target = 1, .video = "Fixture0001".*, .page = @splat(0), .kind = 1, .count = 10, .interval = 200 };

    try t.expect(win.SetWindowSubclass(start, Reentry.duringEnable, 1, @intFromPtr(&probe)) != 0);
    defer _ = win.RemoveWindowSubclass(start, Reentry.duringEnable, 1);
    try t.expect(app_reactions.startReaction(&app, job, null, 1000));
    try t.expectEqual(feedback.Reason.stopped, app.reactions.last_outcome.?.reason);
    try t.expect(app.reactions.activity == .idle and app.reactions.timer.armed == null);
    try t.expect(win.IsWindowEnabled(start) != 0 and win.IsWindowEnabled(stop_button) == 0);
    try h.expectWindowTextContains(app.ui.reaction_progress.summary, "中止しました。");

    try t.expect(app_reactions.startReaction(&app, job, null, 1000));
    probe.replacement = job;
    probe.replacement.?.count = 5;
    try t.expect(win.SetWindowSubclass(start, Reentry.duringEnable, 1, @intFromPtr(&probe)) != 0);
    app_reactions.finishReaction(&app, .completed);
    try t.expect(probe.replacement_started);
    try t.expectEqual(feedback.Reason.stopped, app.reactions.last_outcome.?.reason);
    try t.expectEqual(@as(u32, 5), app.reactions.last_outcome.?.counts.?.total);
    try t.expect(app.reactions.activity == .idle and app.reactions.timer.armed == null);
    try t.expect(win.IsWindowEnabled(start) != 0 and win.IsWindowEnabled(stop_button) == 0);

    app.ui.palette.message = status;
    try app.queue.enqueue(allocator, .{ .action = .reaction, .window = 1 }, 0, null);
    const generation = app.queue.generation;
    try t.expect(win.SetWindowSubclass(status, Reentry.duringTerminalStatus, 2, @intFromPtr(&probe)) != 0);
    defer _ = win.RemoveWindowSubclass(status, Reentry.duringTerminalStatus, 2);
    main.drain(&app);
    try t.expectEqual(@as(?anyerror, null), probe.replacement_enqueue_error);
    try t.expectEqual(@as(usize, 1), app.queue.pending.items.len);
    try t.expect(!app.queue.active and app.queue.pending.items[0].generation != generation);
    try t.expectEqual(feedback.Reason.wrong_window, app.reactions.last_outcome.?.reason);
    try t.expectEqual(@as(u32, 0), app.reactions.last_outcome.?.counts.?.completed);
    try t.expect(win.IsWindowEnabled(start) == 0 and win.IsWindowEnabled(stop_button) != 0);
}
