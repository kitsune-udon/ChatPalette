//! Headless App lifecycle, settings, modal/quit, and EventQueue unit tests.
const std = @import("std");
const t = std.testing;
const windows = @import("desktop_win");
const win = windows.api;
const shortcuts = @import("shortcuts.zig");
const operations = @import("operations.zig");
const transport = @import("worker_host.zig");
const instance = @import("instance.zig");
const storage = @import("storage");
const view = @import("palette.zig");
const messages = @import("messages.zig");
const host_bridge = @import("host_bridge.zig");
const interaction = @import("desktop_core").interaction_state;
const modal_shell = @import("modal_shell.zig");
const test_support = @import("test_support.zig");
const app_state = @import("app_state.zig");
const app_ui = @import("app_ui.zig");
const app_reactions = @import("app_reaction.zig");
const app_channel = @import("app_channel.zig");
const app_input = @import("app_input.zig");
const main = @import("main.zig");

const allocator = app_state.allocator;
const App = app_state.App;
const FakeForeground = test_support.FakeForeground;
const AppTestHarness = test_support.AppTestHarness;
const TempStore = test_support.TempStore;
const testTakeQuitMessage = test_support.testTakeQuitMessage;

test "a launch recall preserves active work and explicit close still drains it" {
    var app: App = .{
        .db = undefined,
        .snapshot = undefined,
    };
    defer app.queue.deinit();
    try app.keyboard.initSharedState();
    defer app.keyboard.deinitSharedState();
    const epoch0 = app.keyboard.cancelEpoch();
    app.active_job = .{
        .request_id = 1,
        .mode = .verify_and_insert,
        .input_target = 1,
        .state = .{ .shortcut = .{
            .ticket = .{ .command = .{ .event = .{ .action = .shared1, .window = 1 }, .generation = .initial, .library = 0 } },
            .step = .{ .commit_input = .verify_and_insert },
        } },
    };
    defer if (app.active_job) |*job| {
        job.deinit();
        app.active_job = null;
    };

    app.ui.palette.library.dialog.setOpeningForTest(true);
    _ = main.handleHostMessage(&app, null, win.WM_COMMAND, main.menu_restart, 0);
    try t.expect(!app.isQuitting() and !app.coordinator.isRestarting());
    app.ui.palette.library.dialog.setOpeningForTest(false);
    _ = main.handleHostMessage(&app, null, win.WM_COMMAND, main.menu_restart, 0);
    try t.expect(!app.isQuitting() and !app.coordinator.isRestarting());
    try t.expectEqual(epoch0, app.keyboard.cancelEpoch());

    try app.queue.enqueue(.{ .action = .reaction, .window = 1 }, 0, null);
    const generation = app.queue.generation;
    _ = main.handleHostMessage(&app, null, win.WM_COMMAND, main.menu_restart, 0);
    try t.expect(!app.isQuitting() and !app.coordinator.isRestarting());
    try t.expectEqual(@as(usize, 1), app.queue.pendingLen());
    try t.expectEqual(generation, app.queue.generation);
    try t.expectEqual(@as(?win.WPARAM, null), testTakeQuitMessage(&app));

    app.startup_ready = true;
    app.target = @ptrFromInt(1);
    try t.expectEqual(@as(win.LRESULT, 1), main.handleHostMessage(&app, null, instance.recall, @intFromEnum(instance.Request.quiet), 0));
    _ = main.handleHostMessage(&app, null, instance.present, 0, 0);
    try t.expect(!app.isQuitting() and !app.coordinator.isRestarting());
    try t.expectEqual(@as(win.HWND, @ptrFromInt(1)), app.target);
    try t.expectEqual(generation, app.queue.generation);
    try t.expectEqual(@as(usize, 1), app.queue.pendingLen());
    try t.expectEqual(epoch0, app.keyboard.cancelEpoch());

    _ = main.handleHostMessage(&app, null, win.WM_CLOSE, 0, 0);
    try t.expect(app.isQuitting() and !app.coordinator.isRestarting());
    try t.expectEqual(@as(usize, 0), app.queue.pendingLen());
    try t.expect(app.keyboard.cancelEpoch().? > epoch0.?);
    try t.expectEqual(@as(?win.WPARAM, null), testTakeQuitMessage(&app));
    if (app.active_job) |*job| {
        job.deinit();
        app.active_job = null;
    }
    app_state.finishQuit(&app);
    try t.expectEqual(@as(?win.WPARAM, 0), testTakeQuitMessage(&app));
}

test "the idle restart menu requests an exit with restart intent" {
    var app: App = .{
        .db = undefined,
        .snapshot = undefined,
    };
    _ = main.handleHostMessage(&app, null, win.WM_COMMAND, main.menu_restart, 0);
    try t.expect(app.isQuitting() and app.coordinator.isRestarting());
    try t.expectEqual(@as(?win.WPARAM, 0), testTakeQuitMessage(&app));
    try t.expectEqual(@as(?win.WPARAM, null), testTakeQuitMessage(&app));
}

test "a rejected settings save leaves the active bindings and database shortcut keys intact" {
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();

    const original = h.app.snapshot.data.preferences;
    const active = try shortcuts.validate(original.shortcut_keys);
    h.app.keyboard.tracker.replace(active);

    var other_opened = try storage.Store.openAndLoad(t.allocator, h.store.path);
    defer other_opened.store.close();
    defer other_opened.snapshot.deinit();
    var other_change = original;
    other_change.reaction_count = 10;
    try other_opened.store.savePreferencesForSnapshot(&other_opened.snapshot, other_change);

    var requested = original;
    requested.shortcut_keys[0] = "^+q";
    h.store.db.usable = false;
    try t.expectError(error.StoreClosed, app_ui.writePreferences(&h.app, requested));
    h.store.db.usable = true;
    try t.expectEqualDeep(active, h.app.keyboard.tracker.bindings);
    try t.expectEqualStrings(original.shortcut_keys[0], h.app.snapshot.data.preferences.shortcut_keys[0]);
    try t.expectEqual(@as(u64, 0), h.app.library_revision);
    var stored = try h.store.readSnapshot();
    defer stored.deinit();
    try t.expectEqualStrings(original.shortcut_keys[0], stored.data.preferences.shortcut_keys[0]);
    try t.expectEqual(other_change.reaction_count, stored.data.preferences.reaction_count);
}

test "shortcut save publishes committed keys including swaps and the stop binding" {
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();
    h.app.keyboard.tracker.replace(try shortcuts.validate(h.app.snapshot.data.preferences.shortcut_keys));

    var changed = h.app.snapshot.data.preferences;
    const palette = @intFromEnum(shortcuts.Action.palette);
    const focus = @intFromEnum(shortcuts.Action.chat_focus);
    const clear = @intFromEnum(shortcuts.Action.chat_clear);
    const stop = @intFromEnum(shortcuts.Action.stop);
    changed.shortcut_keys[palette] = "^+q";
    changed.shortcut_keys[focus] = "^!q";
    changed.shortcut_keys[stop] = "^+s";
    try app_ui.writePreferences(&h.app, changed);
    changed = h.app.snapshot.data.preferences;
    try t.expectEqualDeep(try shortcuts.validate(changed.shortcut_keys), h.app.keyboard.tracker.bindings);

    var duplicate = changed;
    duplicate.shortcut_keys[clear] = "!^Q";
    try t.expectError(error.DuplicateShortcut, app_ui.writePreferences(&h.app, duplicate));
    try t.expectEqualDeep(try shortcuts.validate(changed.shortcut_keys), h.app.keyboard.tracker.bindings);
    try t.expectEqual(@as(u64, 1), h.app.library_revision);

    std.mem.swap([]const u8, &changed.shortcut_keys[focus], &changed.shortcut_keys[clear]);
    try app_ui.writePreferences(&h.app, changed);
    changed = h.app.snapshot.data.preferences;
    try t.expectEqualDeep(try shortcuts.validate(changed.shortcut_keys), h.app.keyboard.tracker.bindings);
    try t.expectEqual(@as(u64, 2), h.app.library_revision);
    var saved = try h.store.readSnapshot();
    defer saved.deinit();
    try t.expect(storage.Data.eql(.{ .preferences = changed }, saved.data));

    const pressed = h.app.keyboard.tracker.key('Q', false, shortcuts.ctrl | shortcuts.shift, 42, false, false);
    try t.expect(pressed.consume and pressed.event == null);
    app_reactions.paletteReaction(&h.app, .{ .kind = 2, .count = 10, .interval = 25 }, true);
    const released = h.app.keyboard.tracker.key('Q', true, 0, 42, false, false);
    try t.expect(released.consume);
    try t.expectEqual(@as(?shortcuts.Event, .{ .action = .palette, .window = 42 }), released.event);
}

test "unchanged reaction defaults and detection mode skip database writes" {
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();
    const prefs = h.app.snapshot.data.preferences;
    const unchanged: view.ReactionOptions = .{ .kind = prefs.reaction_kind, .count = prefs.reaction_count, .interval = prefs.reaction_interval_ms };
    const changed: view.ReactionOptions = .{ .kind = 2, .count = unchanged.count, .interval = unchanged.interval };

    h.store.db.usable = false;
    try app_reactions.saveReactionDefaults(&h.app, unchanged);
    h.app.setDetectedProfileActive(true);
    app_channel.changeMode(&h.app, prefs.auto_mode);
    try t.expect(h.app.detected_profile_active);
    try t.expectError(error.StoreClosed, app_reactions.saveReactionDefaults(&h.app, changed));
    try t.expectEqual(unchanged.kind, h.app.snapshot.data.preferences.reaction_kind);
    try t.expectEqual(@as(u64, 0), h.app.input_settings_revision);
    try t.expectEqual(@as(u64, 0), h.app.library_revision);
    h.store.db.usable = true;
    var original = try h.store.readSnapshot();
    defer original.deinit();
    try t.expectEqual(unchanged.kind, original.data.preferences.reaction_kind);

    try app_reactions.saveReactionDefaults(&h.app, changed);
    try t.expectEqual(changed.kind, h.app.snapshot.data.preferences.reaction_kind);
    try t.expectEqual(@as(u64, 1), h.app.input_settings_revision);
    app_channel.changeMode(&h.app, !prefs.auto_mode);
    try t.expectEqual(@as(u64, 2), h.app.input_settings_revision);
    var saved = try h.store.readSnapshot();
    defer saved.deinit();
    try t.expectEqual(changed.kind, saved.data.preferences.reaction_kind);
    try t.expectEqual(!prefs.auto_mode, saved.data.preferences.auto_mode);
}

test "startup keyboard-hook failure advice includes the native cause" {
    const text = try messages.hookFailureMessage(t.allocator, windows.core.ERROR_ACCESS_DENIED);
    defer t.allocator.free(text);
    try t.expect(std.mem.indexOf(u8, text, "再起動") != null);
    try t.expect(std.mem.indexOf(u8, text, "Windows エラー 5") != null);
}

test "async worker job gates interaction state, drops stale completions, and aborts cleanly on WM_ENDSESSION" {
    var h: AppTestHarness = undefined;
    try h.initWith(.{
        .shared_items = &.{.{ .id = "s1", .name = "N", .text = "Hello", .slot = 0 }},
    });
    defer h.deinit();

    // Unexpected `.ok` reply on `.commit` while foreground moved elsewhere skips UI reveal safely.
    {
        const fg = FakeForeground.bindApp(&h.app, @ptrFromInt(0x9999));
        defer fg.end();
        h.app.target = @ptrFromInt(0x1000);
        const plan = try operations.InputPlan.captureSnapshot(&h.app.snapshot, h.app.input_settings_revision, "", h.app.snapshot.data.shared_items[0]);
        var job: app_state.PaletteInsertJob = .{
            .owner = h.app.paletteContext(),
            .plan = plan,
            .auto_profile = false,
            .profile_confirmed = false,
        };
        defer job.deinit();
        var reply = transport.Reply.initState(0x1000, .ok, "dQw4w9WgXcQ", null);
        defer reply.deinit();
        app_input.handlePaletteInsertDone(&h.app, &job, .{ .reply = &reply });
        try t.expect(h.app.ui.palette.window == null);
    }

    // Active async job gates edit/worker state cleanly without setting legacy worker.active.
    h.app.active_job = .{ .request_id = 77, .state = .stopping };
    try t.expect(h.app.isWorkerActive());
    try t.expect(!h.app.canEdit());

    // Stale completion IDs must be ignored without clearing the active job.
    main.handleWorkerDone(&h.app, 76);
    try t.expect(h.app.active_job != null);
    try t.expectEqual(@as(u64, 77), h.app.active_job.?.request_id);

    // WM_ENDSESSION clears active_job and pending host events, terminates async_worker cleanly, and prevents respawning.
    _ = h.app.events.push(null, .drain);
    try t.expect(h.app.events.hasPending());
    main.shutdownForEndSession(&h.app);
    try t.expect(h.app.active_job == null);
    try t.expect(h.app.isSessionEnded());
    try t.expect(!h.app.events.hasPending());
    try t.expect(!h.app.isWorkerActive());
    try t.expect(!h.app.async_worker.isWorkerRunning());
    // Consume the WM_QUIT posted by shutdownForEndSession so subsequent tests see a clean thread queue.
    _ = testTakeQuitMessage(&h.app);
}

test "V33 17C: WH_KEYBOARD_LL HostEvent deferral and superseded worker exit notice" {
    var snap = try storage.Snapshot.clone(t.allocator, .{});
    defer snap.deinit();
    var app: App = .{
        .db = undefined,
        .snapshot = snap,
    };
    try app.keyboard.initSharedState();
    defer {
        app.keyboard.deinitSharedState();
        app.events.deinit();
        app.queue.deinit();
    }
    try main.attachHost(&app);

    // 1. WH_KEYBOARD_LL `.stop` immediately bumps cancel_epoch & posts `.stop_reaction` lock-free;
    //    `drainHostEvents` runs `app_reactions.stop` as the single handler cancelling the queue.
    try app.queue.enqueue(.{ .action = .chat_focus, .window = 0x500 }, 0, null);
    const epoch0 = app.keyboard.cancelEpoch();
    app.active_job = .{
        .request_id = 11,
        .mode = .chat_focus,
        .generation = app.queue.generation,
        .input_target = 0x500,
        .state = .{ .reaction_send = .{ .generation = .initial } },
    };
    defer if (app.active_job) |*j| {
        j.deinit();
        app.active_job = null;
    };
    main.shortcut(&app, .{ .action = .stop, .window = 0x500 });
    try t.expect(app.keyboard.cancelEpoch().? > epoch0.?);
    try t.expectEqual(host_bridge.HostEvent.stop_reaction, app.events.pop().?);
    app_reactions.stop(&app);
    try t.expect(!app.queue.busy());
    app.active_job.?.deinit();
    app.active_job = null;

    // 2. WH_KEYBOARD_LL `.palette` defers via lock-free `.shortcut` ring instead of invoking UI synchronously.
    const fg = FakeForeground.bindApp(&app, @ptrFromInt(0x600));
    defer fg.end();
    app.ui.palette.library.dialog.setOpeningForTest(true);
    main.shortcut(&app, .{ .action = .palette, .window = 0x600 });
    const popped = app.events.pop().?;
    try t.expect(popped == .shortcut and popped.shortcut.action == .palette and popped.shortcut.window == 0x600);
    app.ui.palette.library.dialog.setOpeningForTest(false);

    // 3. `validateCompletedReply` on superseded shortcut job with worker exit failure records `stop_failure`.
    try app.queue.enqueue(.{ .action = .chat_focus, .window = 0x500 }, 0, null);
    const ticket = app.queue.nextTicket() orelse return error.ExpectedQueueTicket;
    const old_gen = ticket.command.generation;
    try app.queue.enqueue(.{ .action = .chat_focus, .window = 0x501 }, 0, null);
    try t.expect(app_state.shortcutSuperseded(&app, old_gen));
    var superseded_job: app_state.ActiveJob = .{
        .request_id = 12,
        .mode = .chat_focus,
        .generation = old_gen,
        .state = .{ .shortcut = .{ .ticket = ticket } },
    };
    defer superseded_job.deinit();
    const done: transport.AsyncClient.Completed = .{
        .request_id = 12,
        .request_may_have_arrived = false,
        .outcome = .{ .failed = error.WorkerTimeout },
    };
    const sup_outcome = app_state.validateCompletedReply(&app, &superseded_job, &done);
    try t.expectEqual(error.WorkerTimeout, sup_outcome.failed.cause);
}

test "V40 24A regressions: Palette.markSearchDirty, quit cancels read-only worker, Coordinator ownership, stack budget" {

    // 1. Heap-allocated App.create/destroy works cleanly with inline UI states and zero leaks.
    {
        var opened = try TempStore.open(t.allocator, "v48-t.allocator-app.json");
        defer opened.store.deinit();
        const heap_app = try App.create(&opened.store.db, opened.snapshot);
        heap_app.destroy();
    }

    // 2. quit() with an active read-only worker request signals cancellation immediately.
    {
        var h: AppTestHarness = undefined;
        try h.init();
        defer h.deinit();

        h.app.window = @ptrFromInt(1);
        defer h.app.window = null;
        h.app.async_worker.setTestState(.active);
        defer h.app.async_worker.setTestState(null);
        h.app.active_job = .{
            .request_id = 40,
            .mode = .resolve,
            .state = .{ .detect_profile = .{
                .source = .show,
                .context = h.app.paletteContext(),
                .origin = null,
            } },
        };
        main.quit(&h.app, false);
        try t.expect(h.app.isQuitting());
        // Clean up posted WM_QUIT if any.
        _ = testTakeQuitMessage(&h.app);
    }

    // 4. Palette.markSearchDirty() clears rendered_items_sig so hidden-edit search updates trigger refresh on next show.
    {
        var palette: view.Palette = .{};
        palette.danmaku.rendered_items_sig = .{
            .snapshot_version = 1,
            .profile_hash = 2,
            .shortcut_hash = 3,
            .sort_order = .saved,
        };
        palette.markSearchDirty();
        try t.expect(palette.danmaku.rendered_items_sig == null);
    }

    // 5. InteractionCoordinator owns lifecycle, app_scope, and editor_scope as single source of truth.
    {
        var coord: interaction.InteractionCoordinator = .{};
        coord.setLifecycle(.quitting);
        try t.expect(coord.isQuitting());
        try t.expect(!coord.isRestarting());
        coord.setLifecycle(.restarting);
        try t.expect(coord.isQuitting() and coord.isRestarting());
        const guard = coord.enterEditor(.popup_menu, null);
        try t.expect(coord.hasPopupMenu());
        guard.end();
        try t.expect(!coord.hasPopupMenu());
    }
}

test "V43 27A: ProgressUpdate slot reuse, ParentLockedLifecycle recovery transitions, and close() binding preservation" {

    // 1. ReactionState stores ProgressUpdate inline without heap pool churn.
    var rs: app_state.ReactionState = .{};
    defer rs.deinit(null);
    rs.revision = 1;
    rs.setPendingProgress("step 1", .running);
    var taken1: app_state.ProgressUpdate = .{ .len = 0, .phase = .running, .revision = 0 };
    try t.expect(rs.takePendingProgressInto(&taken1));
    try t.expectEqual(@as(u64, 1), taken1.revision);
    try t.expectEqualStrings("step 1", taken1.text[0..taken1.len]);
    try t.expect(!rs.has_pending_progress);
    rs.revision = 2;
    rs.setPendingProgress("done", .finished);
    try t.expect(rs.has_pending_progress);
    try t.expectEqual(@as(u64, 2), rs.pending_progress_slot.revision);
    rs.has_pending_progress = false;
    try t.expect(!rs.has_pending_progress);

    // 2. ParentLockedLifecycle generation advances on every beginOpen and markClosed.
    var dlg: modal_shell.ParentLockedLifecycle = .{};
    try t.expect(!dlg.isActive());
    const gen = dlg.beginOpen();
    try t.expect(dlg.isActive() and dlg.isOpening());
    try t.expect(!dlg.markOpen(gen +% 1));
    try t.expect(dlg.markOpen(gen));
    try t.expect(dlg.isOpen());
    dlg.markClosed();
    try t.expect(!dlg.isActive());
    try t.expect(dlg.generation != gen);
    try t.expect(!dlg.markOpen(gen));

    // 3. Palette.close() preserves persistent shell.host_port and library.storage bindings.
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();
    try t.expect(h.app.ui.palette.shell.host_port != null);
    try t.expect(h.app.ui.palette.library.storage != null);
    h.app.ui.palette.close();
    try t.expect(h.app.ui.palette.shell.host_port != null);
    try t.expect(h.app.ui.palette.library.storage != null);
}
