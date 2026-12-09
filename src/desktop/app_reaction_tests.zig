//! Headless App reaction preparation, stop, and timer unit tests.
const std = @import("std");
const t = std.testing;
const win = @import("desktop_win").api;
const operations = @import("operations.zig");
const feedback = @import("reaction_progress.zig");
const transport = @import("worker_host.zig");
const storage = @import("storage");
const host_bridge = @import("host_bridge.zig");
const window_shell = @import("window_shell.zig");
const test_support = @import("test_support.zig");
const app_state = @import("app_state.zig");
const app_reactions = @import("app_reaction.zig");
const app_input = @import("app_input.zig");
const main = @import("main.zig");

const allocator = app_state.allocator;
const App = app_state.App;
const Preparation = app_state.Preparation;
const FakeForeground = test_support.FakeForeground;
const AppTestHarness = test_support.AppTestHarness;

test "stop invalidates a reaction context even before a preparation or send job exists" {
    var app: App = .{
        .db = undefined,
        .snapshot = undefined,
        .target = @ptrFromInt(42),
    };
    const old = app_reactions.reactionOrigin(&app);
    try t.expect(old.isCurrent(&app));
    app_reactions.stop(&app);
    try t.expect(!old.isCurrent(&app));
    const next = app_reactions.reactionOrigin(&app);
    try t.expect(next.isCurrent(&app));
    app.target = @ptrFromInt(43);
    try t.expect(!next.isCurrent(&app));
    app.target = next.target;
    app.reactions.revision +%= 1;
    try t.expect(!next.isCurrent(&app));
}

test "registration display reads only the selected browser and reports unreadable or closed store" {
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();
    h.app.async_worker.setTestState(.active);
    defer h.app.async_worker.setTestState(null);

    try t.expectEqualStrings("対象ブラウザー：未選択", h.app.registrationLabel(null));
    try t.expectEqualStrings("未設定（「ボタン設定…」から設定）", h.app.registrationLabel("brave"));
    try h.store.db.saveStructuredRegistration(&h.app.snapshot, .{
        .browser = "brave",
        .tokens = .{
            .{ .name = "one", .id = "", .class = "", .type = 50000 },
            .{ .name = "two", .id = "", .class = "", .type = 50000 },
            .{ .name = "three", .id = "", .class = "", .type = 50000 },
            .{ .name = "four", .id = "", .class = "", .type = 50000 },
            .{ .name = "five", .id = "", .class = "", .type = 50000 },
        },
    });
    try t.expectEqualStrings("未設定（「ボタン設定…」から設定）", h.app.registrationLabel("firefox"));
    try t.expectEqualStrings("設定済み（メニューの認識は未確認）", h.app.registrationLabel("brave"));

    h.store.db.usable = false;
    try t.expect(std.mem.startsWith(u8, h.app.registrationLabel("brave"), "設定状態：未確認"));
    h.store.db.usable = true;
    try t.expectEqualStrings("設定済み（メニューの認識は未確認）", h.app.registrationLabel("brave"));
    try t.expect(h.app.isWorkerActive());

    h.store.db.close();
    try t.expect(!h.store.db.isUsable());
    try t.expect(std.mem.startsWith(u8, h.app.registrationLabel("brave"), "設定状態：未確認"));
}

test "committed reaction preparation finishes after stop and worker stopping rejects new requests" {
    var app: App = .{
        .db = undefined,
        .snapshot = undefined,
    };

    // D9-1: App.stop() increments reactions.generation while keeping a committed preparation alive.
    // Completing the post-save sync must still clear preparation and publish the final result.
    const pending: Preparation = .{
        .mode = .reaction_capture,
        .target = 1,
        .video = "Fixture0001".*,
        .page = @splat(0),
        .generation = .initial,
        .due = 0,
    };
    app.reactions.activity = .{ .preparing = pending };
    app_reactions.stop(&app);
    try t.expectEqual(@as(app_state.ReactionGen, @enumFromInt(1)), app.reactions.generation);
    try t.expect(app.reactions.activity == .idle and !app.reactions.isRunning());
    try t.expectEqual(feedback.Reason.stopped, app.reactions.last_outcome.?.reason);

    // D9-4: Worker stopping must reject new requests with WorkerBusy.
    app.async_worker.setTestState(.stopping);
    defer app.async_worker.setTestState(null);
    try t.expectError(error.WorkerBusy, app.async_worker.submitTypedWithEpoch(.{ .hwnd = 0, .page = .{ .token = "0123456789abcdef0123456789abcdef".* }, .op = .reaction_check }, null));
}

test "updateReactionProgress clamps messages exceeding summary_capacity on a valid UTF-8 boundary" {
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();

    // 250 repeats of 3-byte Japanese char "あ" = 750 bytes (> 600 summary_capacity), with 1 ASCII prefix
    // so byte 600 lands mid-codepoint (600 - 1 = 599 = 199*3 + 2).
    const long_msg = "x" ++ ("あ" ** 250);
    try t.expect(long_msg.len > app_state.summary_capacity);
    // Enter rendering_progress so pending_progress is captured without needing native windows.
    h.app.reactions.rendering_progress = true;
    _ = app_reactions.updateReactionProgress(&h.app, long_msg, .running);
    h.app.reactions.rendering_progress = false;
    if (!h.app.reactions.has_pending_progress) return error.ExpectedClampedProgress;
    const captured = &h.app.reactions.pending_progress_slot;
    try t.expect(captured.len <= app_state.summary_capacity);
    try t.expectEqual(@as(usize, 1 + 199 * 3), captured.len);
    try t.expect(std.unicode.utf8ValidateSlice(captured.text[0..captured.len]));
}

test "V41 25A regressions: lock-free hook ring -> drainHostEvents -> single .stop publishes .stopped, worker_done FIFO, AppTestHarness, RefreshCoalescer" {

    // 1. AppTestHarness initializes & tears down cleanly without `= undefined` boilerplate.
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();

    // 2. End-to-end lock-free WH_KEYBOARD_LL ring -> EventQueue -> drainHostEvents -> single `.stop` handler:
    //    when a `.reaction` shortcut is queued, pressing `.stop` cancels the queue AND publishes `.stopped`
    //    (proving the V40 split-brain `.stop` bug is eliminated!).
    try h.app.keyboard.initSharedState();
    const epoch_before = h.app.keyboard.cancelEpoch().?;
    try h.app.queue.enqueue(.{ .action = .reaction, .window = 0x555 }, 0, null);
    try t.expect(h.app.queue.hasQueuedReaction());
    main.shortcut(&h.app, .{ .action = .stop, .window = 0x555 });
    // Hook bumped atomic cancel_epoch without touching queue or acquiring EventQueue.mutex.
    try t.expect(h.app.keyboard.cancelEpoch().? != epoch_before);
    try t.expect(h.app.queue.hasQueuedReaction());
    // Main loop drains `.stop_reaction` through the single `app_reactions.stop` handler.
    main.drainHostEvents(&h.app);
    try t.expect(!h.app.queue.busy());
    try t.expect(h.app.reactions.last_outcome != null);
    try t.expectEqual(feedback.Reason.stopped, h.app.reactions.last_outcome.?.reason);

    // 3. Single-slot EventQueue.worker_done keeps the latest completion ID matching HostCore.completed.
    var q: host_bridge.EventQueue = .{};
    defer q.deinit();
    q.pushFromWorker(.{ .worker_done = 101 });
    q.pushFromWorker(.{ .worker_done = 102 });
    q.pushFromWorker(.{ .worker_done = 103 });
    try t.expectEqual(@as(u64, 103), q.pop().?.worker_done);
    try t.expect(q.pop() == null);

    // 4. RefreshCoalescer invariants.
    var rc: window_shell.RefreshCoalescer = .{};
    try t.expect(rc.beginOrDefer());
    try t.expect(!rc.beginOrDefer()); // nested re-entry defers
    try t.expect(rc.nextPass()); // runs 1 coalesced trailing pass
    try t.expect(!rc.nextPass()); // completes cleanly
}

test "validateCompletedReply enforces page_proof for non-shortcut jobs even when shortcut queue supersedes" {
    var app: App = .{
        .db = undefined,
        .snapshot = undefined,
    };
    defer app.queue.deinit();
    try app.queue.enqueue(.{ .action = .chat_focus, .window = 100 }, 0, null);
    try app.queue.enqueue(.{ .action = .chat_focus, .window = 200 }, 0, null);
    try t.expect(app_state.shortcutSuperseded(&app, .initial));

    const expected_token: operations.PageToken = @splat('a');
    const reaction_job: app_state.ActiveJob = .{
        .request_id = 1,
        .mode = .reaction_send,
        .page = .{ .token = expected_token },
        .generation = .initial,
        .state = .{ .reaction_send = .{ .generation = @enumFromInt(1) } },
    };
    var bad_done: transport.AsyncClient.Completed = .{
        .request_id = 1,
        .outcome = .{ .reply = transport.Reply.initState(0, .operated, "", "ffffffffffffffffffffffffffffffff") },
    };
    defer bad_done.deinit();
    const bad_outcome = app_state.validateCompletedReply(&app, &reaction_job, &bad_done);
    try t.expectEqual(error.PageProofMissing, bad_outcome.failed.cause);
    try t.expectEqual(transport.protocol.State.changed, bad_outcome.failed.state);

    const shortcut_job: app_state.ActiveJob = .{
        .request_id = 2,
        .mode = .browser_context,
        .page = .bind,
        .generation = .initial,
        .state = .{ .shortcut = .{
            .ticket = .{ .queue = null, .command = .{ .event = .{ .action = .chat_focus, .window = 100 }, .generation = .initial, .library = 0 } },
        } },
    };
    var ok_done: transport.AsyncClient.Completed = .{
        .request_id = 2,
        .outcome = .{ .reply = transport.Reply.initState(0, .ok, "", null) },
    };
    defer ok_done.deinit();
    const raw = app_state.validateCompletedReply(&app, &shortcut_job, &ok_done);
    try t.expect(raw.reply.isState(.ok));
}

test "reaction browser_context reply with invalid pageToken fails reaction start cleanly" {
    var snap = try storage.Snapshot.clone(t.allocator, .{});
    defer snap.deinit();
    var app: App = .{
        .db = undefined,
        .snapshot = snap,
    };
    defer app.queue.deinit();
    const fg = FakeForeground.bindApp(&app, @ptrFromInt(0x200));
    defer fg.end();

    try app.queue.enqueue(.{ .action = .reaction, .window = 0x200 }, 0, null);
    const ticket = app.queue.nextTicket() orelse return error.TestUnexpectedResult;
    app.reactions.activity = .{ .starting = .{
        .window = ticket.command.event.window,
        .generation = ticket.command.generation,
    } };
    try t.expect(app.queue.active);

    var job: app_state.ShortcutJob = .{
        .ticket = ticket,
        .step = .browser_context,
    };
    defer job.deinit();
    var reply = transport.Reply.initState(0, .ok, "dQw4w9WgXcQ", "invalid-short-token");
    defer reply.deinit();
    app_input.handleShortcutDone(&app, &job, .{ .reply = &reply });

    try t.expect(!app.queue.active);
    try t.expect(app.reactions.activity == .idle);
    const result = app.reactions.last_outcome orelse return error.TestUnexpectedResult;
    try t.expectEqual(feedback.Reason.unavailable, result.reason);
}

test "migrated browser_fixture races: changeWindow reaction start rejection and completedAndUnknown timeout" {
    const browser_a: win.HWND = @ptrFromInt(0x1100);
    const browser_b: win.HWND = @ptrFromInt(0x2200);

    // 4c. changeWindow (reaction start from palette): foreground switches to browser_b before
    //     browser_context returns -> rejected as .wrong_window with zero reactions sent.
    {
        var h: AppTestHarness = undefined;
        try h.init();
        defer h.deinit();
        h.app.target = browser_a;
        const fg = FakeForeground.bindApp(&h.app, browser_a);
        defer fg.end();

        const origin = app_reactions.reactionOrigin(&h.app);
        FakeForeground.current = browser_b;
        const ctx_job: app_state.ReactionContextJob = .{
            .origin = origin,
            .purpose = .{ .start = .{ .kind = 1, .count = 10, .interval = 1000 } },
        };
        var reply = transport.Reply.initState(0, .ok, "dQw4w9WgXcQ", "0123456789abcdef0123456789abcdef");
        defer reply.deinit();

        app_reactions.handleReactionContextDone(&h.app, ctx_job, .{ .reply = &reply });
        try t.expect(h.app.reactions.activity == .idle);
        const outcome = h.app.reactions.last_outcome orelse return error.TestUnexpectedResult;
        try t.expectEqual(feedback.Reason.wrong_window, outcome.reason);
        var summary_buf: [256]u8 = undefined;
        try t.expect(std.mem.indexOf(u8, outcome.summary(&summary_buf), "操作先が変わったため中止しました") != null);
    }

    // 5. completedAndUnknown (timeout after 1/10 reaction): 2nd reaction_send times out with
    //    request_may_have_arrived = true -> transitions to .unknown ("自動再送しません"),
    //    preserves exact count 1 / 10, does not auto-retry, and restores editable state.
    {
        var h: AppTestHarness = undefined;
        try h.init();
        defer h.deinit();
        const fg = FakeForeground.bindApp(&h.app, browser_a);
        defer fg.end();

        const video = "dQw4w9WgXcQ".*;
        const page = "0123456789abcdef0123456789abcdef".*;
        var rx_job: operations.Reaction = .{
            .target = @intFromPtr(browser_a),
            .video = video,
            .page = page,
            .kind = 1,
            .count = 10,
            .interval = 1000,
            .awaiting_worker = true,
        };
        try t.expect(rx_job.acknowledge(true));
        try t.expectEqual(@as(u32, 1), rx_job.completed);
        rx_job.awaiting_worker = true;

        h.app.reactions.generation = h.app.reactions.generation.next();
        const gen = h.app.reactions.generation;
        h.app.reactions.setActivity(.{ .sending = .{
            .job = rx_job,
            .clock = try std.time.Timer.start(),
        } });
        const timeout_err: app_state.WorkerErrorInfo = .{
            .cause = error.WorkerTimeout,
            .mode = .reaction_send,
            .state = .unknown,
            .may_have_arrived = true,
        };
        app_reactions.handleReactionSendDone(&h.app, .{ .generation = gen }, .{ .failed = timeout_err });

        try t.expect(h.app.reactions.activity == .idle);
        try t.expect(h.app.reactions.timer.armed == null);
        try t.expect(h.app.canEdit());
        const outcome = h.app.reactions.last_outcome orelse return error.TestUnexpectedResult;
        try t.expectEqual(feedback.Reason.unknown, outcome.reason);
        const counts = outcome.counts orelse return error.TestUnexpectedResult;
        try t.expectEqual(@as(u32, 1), counts.completed);
        try t.expectEqual(@as(u32, 10), counts.total);
        var summary_buf: [256]u8 = undefined;
        try t.expect(std.mem.indexOf(u8, outcome.summary(&summary_buf), "自動再送しません") != null);
    }
}

test "V54 M5: wm_reaction_progress_state packs and unpacks structured reaction phases and counts losslessly" {
    const ui_contract = @import("ui_contract");
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Idle initial state.
    const raw_idle: usize = @intCast(main.handleHostMessage(&h.app, null, ui_contract.wm_reaction_progress_state, 0, 0));
    const snap_idle = ui_contract.ReactionProgressSnapshot.unpack(raw_idle).?;
    try t.expectEqual(ui_contract.ReactionProgressPhase.idle, snap_idle.phase);
    try t.expectEqual(ui_contract.ReactionProgressReason.none, snap_idle.reason);

    // Sending & stopping phases with live counts.
    const job: operations.Reaction = .{
        .target = 1,
        .video = "dQw4w9WgXcQ".*,
        .page = "0123456789abcdef0123456789abcdef".*,
        .kind = 1,
        .count = 10,
        .interval = 1000,
        .completed = 4,
    };
    h.app.reactions.setActivity(.{ .sending = .{ .job = job, .clock = try std.time.Timer.start() } });
    const raw_send: usize = @intCast(main.handleHostMessage(&h.app, null, ui_contract.wm_reaction_progress_state, 0, 0));
    const snap_send = ui_contract.ReactionProgressSnapshot.unpack(raw_send).?;
    try t.expectEqual(ui_contract.ReactionProgressPhase.sending, snap_send.phase);
    try t.expectEqual(@as(u16, 4), snap_send.completed);
    try t.expectEqual(@as(u16, 10), snap_send.total);

    h.app.reactions.sendingPtr().?.job.stop();
    const raw_stopping: usize = @intCast(main.handleHostMessage(&h.app, null, ui_contract.wm_reaction_progress_state, 0, 0));
    try t.expectEqual(ui_contract.ReactionProgressPhase.stopping, ui_contract.ReactionProgressSnapshot.unpack(raw_stopping).?.phase);

    // Finished phase with reason and counts.
    h.app.reactions.clearActivity();
    h.app.reactions.last_outcome = feedback.Result.init(.stopped, .{ .completed = 4, .total = 10, .mean_ms = 1005 });
    h.app.reactions.hide_at = 1;
    const raw_fin: usize = @intCast(main.handleHostMessage(&h.app, null, ui_contract.wm_reaction_progress_state, 0, 0));
    const snap_fin = ui_contract.ReactionProgressSnapshot.unpack(raw_fin).?;
    try t.expectEqual(ui_contract.ReactionProgressPhase.finished, snap_fin.phase);
    try t.expectEqual(ui_contract.ReactionProgressReason.stopped, snap_fin.reason);
    try t.expectEqual(@as(u16, 4), snap_fin.completed);
    try t.expectEqual(@as(u16, 10), snap_fin.total);
}

test "V55 M1: ReactionTimer.consumeMessage disarms one-shot and EventQueue drains both mutex and lock-free stops" {
    var rt = app_state.ReactionTimer.init(900);
    rt.armed = .{ .id = 900, .kind = .send };
    try t.expectEqual(@as(?app_state.ReactionTimer.Kind, .send), rt.consumeMessage(null, 900));
    try t.expect(!rt.isArmed());
    try t.expectEqual(@as(?app_state.ReactionTimer.Kind, null), rt.consumeMessage(null, 900));

    var q: host_bridge.EventQueue = .{};
    defer q.deinit();
    try t.expect(q.push(null, .stop_reaction));
    try t.expectEqual(@as(?host_bridge.HostEvent, .stop_reaction), q.pop());
    try t.expectEqual(@as(?host_bridge.HostEvent, null), q.pop());
    try t.expect(q.pushShortcutLockFree(null, .{ .action = .stop, .window = 1 }));
    try t.expectEqual(@as(?host_bridge.HostEvent, .stop_reaction), q.pop());
    try t.expectEqual(@as(?host_bridge.HostEvent, null), q.pop());
}

test "reconcileRuntimeState does not preempt wait_ns==0 advance_reaction ahead of stop_reaction and saveShortcutDraft enforces Policy" {
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();

    const browser: win.HWND = @ptrFromInt(0x1100);
    const fg = FakeForeground.bindApp(&h.app, browser);
    defer fg.end();

    const gen = h.app.reactions.generation.next();
    h.app.reactions.generation = gen;
    h.app.reactions.setActivity(.{ .sending = .{
        .job = .{
            .target = @intFromPtr(browser),
            .video = "dQw4w9WgXcQ".*,
            .page = "0123456789abcdef0123456789abcdef".*,
            .kind = 1,
            .count = 10,
            .interval = 0,
        },
        .clock = try std.time.Timer.start(),
    } });
    // Queue a zero-delay advance and a stop_reaction; reconcileRuntimeState must NOT synchronously
    // start a worker job ahead of `.stop_reaction` when `timer_paused_by_blocker` is false.
    try t.expect(app_reactions.scheduleReactionAdvanceNs(&h.app, gen, 0));
    try t.expect(h.app.events.push(null, .stop_reaction));
    main.reconcileRuntimeState(&h.app, true);
    try t.expect(h.app.active_job == null);
    try t.expectEqual(@as(?host_bridge.HostEvent, .stop_reaction), h.app.events.pop());

    // saveShortcutDraft must enforce Policy.canStartEdit (rejecting while reactions are running).
    const app_ui = @import("app_ui.zig");
    try t.expect(!app_ui.saveShortcutDraft(&h.app, h.app.snapshot.data.preferences.shortcut_keys));
}
