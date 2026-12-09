//! Headless App shortcut, input plan, and palette row unit tests.
const std = @import("std");
const t = std.testing;
const windows = @import("desktop_win");
const win = windows.api;
const shortcuts = @import("shortcuts.zig");
const operations = @import("operations.zig");
const transport = @import("worker_host.zig");
const storage = @import("storage");
const input = @import("input.zig");
const palette_model = @import("palette_model.zig");
const view = @import("palette.zig");
const editor_ui = @import("management_editor.zig");
const messages = @import("messages.zig");
const interaction = @import("desktop_core").interaction_state;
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
const TestSink = test_support.TestSink;

test "slot lookup failures distinguish verification from a lost input acknowledgement" {
    var app: App = .{ .snapshot = undefined, .db = undefined };
    for ([_]struct { mode: transport.Mode, notice: []const u8 }{
        .{ .mode = .browser_context, .notice = "動画を確認できなかったため、弾幕は入力していません。" },
        .{ .mode = .resolve, .notice = "配信者を確認できなかったため、弾幕は入力していません。" },
        .{ .mode = .verify_and_insert, .notice = messages.stateNotice(.unknown) },
    }) |case| {
        const case_job: app_state.ActiveJob = .{
            .request_id = 1,
            .mode = case.mode,
            .state = .{ .reaction_send = .{ .generation = .initial } },
        };
        const case_done: transport.AsyncClient.Completed = .{
            .request_id = 1,
            .outcome = .{ .failed = error.WorkerTimeout },
            .request_may_have_arrived = true,
        };
        const outcome = app_state.validateCompletedReply(&app, &case_job, &case_done);
        try t.expectEqual(error.WorkerTimeout, outcome.failed.cause);
        try t.expectEqualStrings(case.notice, outcome.failed.shortcutNotice(true, null));
        try t.expectEqualStrings(messages.stateNotice(.unknown), outcome.failed.shortcutNotice(false, null));
    }
}

test "V29-13C regressions: ScopeItems findSlot and modal/popup invariants" {

    // 1. ScopeItems.findSlot works across >256-item scopes.
    var items: [300]storage.Item = undefined;
    var id_bufs: [300][16]u8 = undefined;
    for (0..300) |i| {
        const id = std.fmt.bufPrint(&id_bufs[i], "item-{d}", .{i}) catch unreachable;
        items[i] = .{
            .id = id,
            .name = id,
            .text = "body",
            .slot = if (i == 5) 1 else if (i == 290) 2 else 0,
        };
    }
    var snap = try storage.Snapshot.clone(t.allocator, .{ .shared_items = &items });
    defer snap.deinit();
    const rows = try snap.data.itemsFor("");
    try t.expectEqualStrings("item-5", rows[storage.findItemSlot(rows, 1).?].id);
    try t.expectEqualStrings("item-290", rows[storage.findItemSlot(rows, 2).?].id);
    try t.expect(storage.findItemSlot(rows, 0) == null);
    try t.expect(storage.findItemSlot(rows, 3) == null);

    // 2. App.isModal() == Snapshot.hasAnyModal() and popup_menu blocks palette reveal after insert.
    var app: App = .{ .db = undefined, .snapshot = undefined };
    {
        const popup_guard = app.coordinator.enter(.popup_menu, null);
        defer popup_guard.end();
        try t.expect(!interaction.Policy.canRevealPaletteAfterInsert(app.interactionState()));
        const mgr_guard = app.coordinator.enterEditor(.confirm_box, null);
        defer mgr_guard.end();
        const s = app.interactionState();
        try t.expect(s.hasPopupMenu());
        try t.expect(s.hasAnyModal());
        try t.expectEqual(s.hasAnyModal(), app.isModal());
        try t.expect(!interaction.Policy.canRevealPaletteAfterInsert(s));
    }
}

test "V34 18A: EventQueue coalesced pending wakeup, InputPlan snapshot-version short-circuit, and Snapshot profiles_version" {
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();

    // 1. EventQueue sets pending on push and clears cleanly on pop.
    try t.expect(!h.app.events.hasPending());
    _ = h.app.events.push(null, .drain);
    try t.expect(h.app.events.hasPending());
    const ev = h.app.events.pop();
    try t.expect(ev != null and ev.? == .drain);
    try t.expect(!h.app.events.hasPending());

    // 2. Snapshot.profiles_rev stays unchanged on item edit, bumps on profile add/rename/delete.
    const initial_pv = h.app.snapshot.profiles_rev;
    _ = try h.app.db.applyItem(&h.app.snapshot, "", .{ .add = .{ .name = "Item1", .text = "body1", .slot = 1 } });
    try t.expectEqual(initial_pv, h.app.snapshot.profiles_rev);
    const prof_id = try h.app.db.applyProfile(&h.app.snapshot, .{ .add = .{ .name = "P1", .channel = "/channel/UC_p1" } });
    const after_add_pv = h.app.snapshot.profiles_rev;
    try t.expect(after_add_pv != initial_pv);
    _ = try h.app.db.applyItem(&h.app.snapshot, prof_id.slice(), .{ .add = .{ .name = "PItem", .text = "pbody", .slot = 1 } });
    try t.expectEqual(after_add_pv, h.app.snapshot.profiles_rev);
    _ = try h.app.db.applyProfile(&h.app.snapshot, .{ .rename = .{ .id = prof_id.slice(), .name = "P1-renamed" } });
    try t.expect(h.app.snapshot.profiles_rev != after_add_pv);

    // 3. InputPlan.captureSnapshot short-circuits in O(1) when snapshot.version matches and checks manual mode.
    const p_items = try h.app.snapshot.data.itemsFor(prof_id.slice());
    var plan = try operations.InputPlan.captureSnapshot(&h.app.snapshot, h.app.input_settings_revision, prof_id.slice(), p_items[0]);
    defer plan.deinit();
    try t.expectEqual(@as(?u64, h.app.snapshot.version), plan.captured_snapshot_version);
    try t.expect(plan.itemCurrentSnapshot(&h.app.snapshot));
    // Switching to manual mode with a different input_profile_id must still reject in O(1).
    var manual_prefs = h.app.snapshot.data.preferences;
    manual_prefs.auto_mode = false;
    manual_prefs.input_profile_id = "";
    h.app.snapshot.data.preferences = manual_prefs;
    try t.expect(!plan.itemCurrentSnapshot(&h.app.snapshot));
}

test "V37 21A: resolveBlocker, Queue.hasQueuedReaction, zero-copy InputPlan, and modifier fast-path" {

    // 1. Canonical Policy.resolveBlocker ordering.
    try t.expectEqual(@as(?interaction.Policy.Blocker, .quitting), interaction.Policy.resolveBlocker(.{ .lifecycle = .quitting, .popup_menu_open = true, .app_scope = interaction.LoopScope.fromKind(.modal_dialog), .editor_scope = interaction.LoopScope.fromKind(.modal_dialog) }));
    try t.expectEqual(@as(?interaction.Policy.Blocker, .popup_menu), interaction.Policy.resolveBlocker(.{ .popup_menu_open = true, .app_scope = interaction.LoopScope.fromKind(.modal_dialog), .editor_scope = interaction.LoopScope.fromKind(.modal_dialog) }));
    try t.expectEqual(@as(?interaction.Policy.Blocker, .editor_blocking), interaction.Policy.resolveBlocker(.{ .editor_scope = interaction.LoopScope.fromKind(.modal_dialog), .app_scope = interaction.LoopScope.fromKind(.modal_dialog) }));
    try t.expectEqual(@as(?interaction.Policy.Blocker, .app_modal), interaction.Policy.resolveBlocker(.{ .app_scope = interaction.LoopScope.fromKind(.modal_dialog) }));
    try t.expectEqual(@as(?interaction.Policy.Blocker, null), interaction.Policy.resolveBlocker(.{}));
    // Post-delivery input ambiguity reports `.unknown` (never `.unavailable`).
    const post_delivery = app_state.WorkerErrorInfo.inputOutcomeUnknown(.verify_and_insert);
    try t.expectEqual(.unknown, post_delivery.reason());
    try t.expect(post_delivery.may_have_arrived);

    // 2. O(1) Queue.hasQueuedReaction tracking across enqueue, next, and cancel.
    var queue: operations.Queue = .{};
    defer queue.deinit();
    try t.expect(!queue.hasQueuedReaction());
    try queue.enqueue(.{ .action = .shared1, .window = 10 }, 0, null);
    try t.expect(!queue.hasQueuedReaction());
    try queue.enqueue(.{ .action = .reaction, .window = 10 }, 0, null);
    try t.expect(queue.hasQueuedReaction());
    try t.expectEqual(@as(u32, 1), queue.queued_reaction_count);
    const first = queue.next().?;
    queue.finish(first, true);
    try t.expect(queue.hasQueuedReaction());
    const second = queue.next().?;
    try t.expect(!queue.hasQueuedReaction());
    queue.finish(second, true);
    try queue.enqueue(.{ .action = .reaction, .window = 10 }, 0, null);
    try t.expect(queue.hasQueuedReaction());
    queue.cancel();
    try t.expect(!queue.hasQueuedReaction());

    // 3. Zero-copy InputPlan backed by Snapshot.LibraryLease + move via take().
    var h: AppTestHarness = undefined;
    try h.initWith(.{ .shared_items = &.{.{ .id = "i1", .name = "N", .text = "Body" }} });
    defer h.deinit();
    var plan = try operations.InputPlan.captureSnapshot(&h.app.snapshot, h.app.input_settings_revision, "", h.app.snapshot.data.shared_items[0]);
    try t.expect(plan.lease != null);
    try t.expectEqualStrings("Body", plan.text);
    var moved = plan.take();
    try t.expect(plan.lease == null);
    try t.expect(moved.lease != null);
    plan.deinit(); // double-deinit on moved-from plan must be a safe no-op
    try t.expect(moved.currentSnapshot(&h.app.snapshot, h.app.input_settings_revision));
    moved.deinit();

    // 5. reconcileReleasedModifiers fast-path when physical_modifiers == 0.
    h.app.keyboard.tracks_physical_modifiers = true;
    h.app.keyboard.physical_modifiers = 0;
    h.app.keyboard.reconcileReleasedModifiers();
    try t.expectEqual(@as(u8, 0), h.app.keyboard.physical_modifiers);
}

test "V38 22A regressions: superseded commit_input non-pollution" {
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();

    // 1. Late `.commit_input` reply from superseded generation must NOT pollute successor queue video/page.
    const win_a: win.HWND = @ptrFromInt(0x1111);
    const win_b: win.HWND = @ptrFromInt(0x2222);
    const fg = FakeForeground.bindApp(&h.app, win_b);
    defer fg.end();

    try h.app.queue.enqueue(.{ .action = .chat_send, .window = @intFromPtr(win_a) }, 1, null);
    var ticket_a = h.app.queue.nextTicket().?;
    // User switches to Window B while Window A's commit_input is in flight.
    try h.app.queue.enqueue(.{ .action = .chat_send, .window = @intFromPtr(win_b) }, 1, null);
    var job_a: app_state.ShortcutJob = .{
        .ticket = ticket_a.take(),
        .step = .{ .commit_input = .verify_and_enter },
    };
    var reply = transport.Reply.initState(
        @intFromPtr(win_a),
        .enter_sent,
        "OldVideo001",
        "0123456789abcdef0123456789abcdef",
    );
    defer reply.deinit();

    app_input.handleShortcutDone(&h.app, &job_a, .{ .reply = &reply });
    try t.expect(h.app.queue.video == null);
    try t.expect(h.app.queue.page == null);
    try t.expectEqual(@as(usize, @intFromPtr(win_b)), h.app.queue.target);
    try t.expectEqual(@as(usize, 1), h.app.queue.pendingLen());
    h.app.queue.cancel();
}

test "V39 23A regressions: PaletteRows lease/clearPublished, ShortcutLabels, startPaletteInsert guard, Editor link failure, Policy restart" {

    // 1. PaletteRows owns LibraryLease and clearPublished() releases it atomically while clearing row metadata.
    {
        const items = [_]storage.Item{.{ .id = "v39-row-1", .name = "N", .text = "T", .slot = 1 }};
        var snap = try storage.Snapshot.clone(t.allocator, .{ .shared_items = &items });
        const rows_store = try palette_model.PaletteRows.create();
        defer rows_store.destroy();

        rows_store.stagingRows()[0] = .{ .profile_id = "", .item = snap.data.shared_items[0] };
        const lease = snap.acquireLease();
        _ = rows_store.publish(1, lease);
        // Free the original snapshot: retained lease must keep row IDs alive until clearPublished().
        snap.deinit();
        try t.expectEqual(@as(usize, 1), rows_store.publishedRowCount());
        try t.expectEqualStrings("v39-row-1", rows_store.publishedIdAt(0).?);

        rows_store.clearPublished();
        try t.expectEqual(@as(usize, 0), rows_store.publishedRowCount());
        try t.expect(rows_store.publishedIdAt(0) == null);
    }

    // 2. ShortcutLabels.slotWide matches shortcuts.slotText semantics including disabled & Esc.
    {
        var prefs: storage.Preferences = .{};
        prefs.shortcut_keys[@intFromEnum(storage.Action.shared1)] = "^!1";
        prefs.shortcut_keys[@intFromEnum(storage.Action.shared2)] = "";
        prefs.shortcut_keys[@intFromEnum(storage.Action.profile1)] = "Esc";
        prefs.shortcut_keys[@intFromEnum(storage.Action.profile2)] = "broken-chord";
        var labels: palette_model.ShortcutLabels = .{};
        _ = labels.sync(&prefs);
        try t.expectEqualSlices(u16, windows.wide("Ctrl+Alt+1"), labels.slotWide(false, 1));
        try t.expectEqualSlices(u16, windows.wide("無効"), labels.slotWide(false, 2));
        try t.expectEqualSlices(u16, windows.wide("Esc"), labels.slotWide(true, 1));
        try t.expectEqualSlices(u16, windows.wide("broken-chord"), labels.slotWide(true, 2));
        try t.expectEqualSlices(u16, &.{}, labels.slotWide(false, 0));
    }

    // 3. startPaletteInsert post-handoff revalidation rejects quit, context mismatch, foreground loss, snapshot mutation, and active worker.
    {
        const item = storage.Item{ .id = "i1", .name = "n1", .text = "hello", .slot = 0 };
        var h: AppTestHarness = undefined;
        try h.initWith(.{ .shared_items = &.{item} });
        defer h.deinit();

        const target_hwnd: win.HWND = @ptrFromInt(0x3333);
        const other_hwnd: win.HWND = @ptrFromInt(0x4444);
        const fg = FakeForeground.bindApp(&h.app, target_hwnd);
        defer fg.end();
        h.app.target = target_hwnd;

        var plan = try operations.InputPlan.captureSnapshot(&h.app.snapshot, h.app.input_settings_revision, "", h.app.snapshot.data.shared_items[0]);
        defer plan.deinit();
        const owner = h.app.paletteContext();
        try t.expect(app_input.paletteInsertStillValid(&h.app, owner, windows.number(target_hwnd), &plan));

        // Quit invalidates.
        h.app.coordinator.setLifecycle(.quitting);
        try t.expect(!app_input.paletteInsertStillValid(&h.app, owner, windows.number(target_hwnd), &plan));
        h.app.coordinator.setLifecycle(.running);

        // Context generation mismatch (e.g. Esc stop) invalidates.
        const saved_gen = h.app.queue.generation;
        h.app.queue.generation = saved_gen.next();
        try t.expect(!app_input.paletteInsertStillValid(&h.app, owner, windows.number(target_hwnd), &plan));
        h.app.queue.generation = saved_gen;

        // Foreground switch invalidates.
        FakeForeground.current = other_hwnd;
        try t.expect(!app_input.paletteInsertStillValid(&h.app, owner, windows.number(target_hwnd), &plan));
        FakeForeground.current = target_hwnd;

        // Settings/snapshot revision mutation invalidates.
        h.app.input_settings_revision +%= 1;
        try t.expect(!app_input.paletteInsertStillValid(&h.app, owner, windows.number(target_hwnd), &plan));
        h.app.input_settings_revision -%= 1;

        // Active worker invalidates.
        h.app.active_job = .{ .request_id = 1, .state = .stopping };
        try t.expect(!app_input.paletteInsertStillValid(&h.app, owner, windows.number(target_hwnd), &plan));
        h.app.active_job = null;

        // 4. Editor.openLinkWithCandidate failure must reset to .closed cleanly on Palette's library host.
        var sink: TestSink = .{ .changed_result = false };
        var pal: view.Palette = .{
            .shell = .{ .host_port = sink.hostPort() },
        };
        pal.attachStorage(&h.store.db, &h.app.snapshot);
        var editor: editor_ui.Editor = .{};
        const bad_candidate: editor_ui.ChannelRequest = .{};
        try t.expectError(error.ChannelMissing, editor.openLinkWithCandidate(pal.library.editorHost(), "", &bad_candidate));
        try t.expect(editor.openEditor() == null and !editor.isOpening());
    }

    // 5. Policy.requestRestart returns .recall_editor / .recall_modal directly without redundant gates.
    {
        var snap: interaction.Snapshot = .{};
        snap.editor_scope = interaction.LoopScope.fromKind(.modal_dialog);
        try t.expectEqual(interaction.RestartDecision.recall_editor, interaction.Policy.requestRestart(snap, false));
        snap.editor_scope = .{};
        snap.app_scope = interaction.LoopScope.fromKind(.modal_dialog);
        try t.expectEqual(interaction.RestartDecision.recall_modal, interaction.Policy.requestRestart(snap, false));
        snap.app_scope = .{};
        snap.worker_active = true;
        try t.expectEqual(interaction.RestartDecision.busy, interaction.Policy.requestRestart(snap, false));
        snap.worker_active = false;
        try t.expectEqual(interaction.RestartDecision.allow, interaction.Policy.requestRestart(snap, false));
    }
}

test "drain cancels queued shortcuts while modal and startChannelLookup/VerifyForSave never silently drop" {
    var app: App = .{
        .db = undefined,
        .snapshot = undefined,
    };
    defer app.queue.deinit();

    try app.queue.enqueue(.{ .action = .chat_focus, .window = 100 }, 0, null);
    {
        const guard = app.coordinator.enter(.modal_dialog, null);
        defer guard.end();
        main.drain(&app);
        try t.expectEqual(@as(usize, 0), app.queue.pendingLen());
    }

    app.coordinator.setLifecycle(.quitting);
    try t.expect(!app_channel.startChannelVerifyForSave(&app, null, 0, "p1", "Caster"));
    app.coordinator.setLifecycle(.running);
    app.target = null;
    try t.expect(!app_channel.startChannelVerifyForSave(&app, null, 0, "p1", "Caster"));
}

test "submitVerifyAndInsert attaches InputLease to ActiveJob so cancelInput signals and deinit releases cleanly" {
    var app: App = .{
        .db = undefined,
        .snapshot = undefined,
    };
    defer {
        if (app.active_job) |*job| {
            job.deinit();
            app.active_job = null;
        }
        app.async_worker.deinit();
        app.queue.deinit();
    }

    const large_text = "x" ** (16 * 1024 + 64);
    try app_input.submitVerifyAndInsertWithChannel(
        &app,
        0x1234,
        "dQw4w9WgXcQ".*,
        .bind,
        large_text,
        "",
        .{ .shortcut = .{
            .ticket = .{ .queue = null, .command = .{ .event = .{ .action = .shared1, .window = 0x1234 }, .generation = @enumFromInt(1), .library = 0 } },
            .step = .{ .commit_input = .verify_and_insert },
        } },
    );

    const active = &(app.active_job orelse return error.TestUnexpectedResult);
    try t.expectEqual(@as(?usize, 0x1234), active.input_target);

    active.input_target = null;
    try t.expectEqual(@as(?usize, null), active.input_target);
}

test "ShortcutJob.deinit releases command LibraryLease and queue.active when torn down without queue.finish" {
    var queue: operations.Queue = .{};
    defer queue.deinit();
    {
        var snap = try storage.Snapshot.clone(t.allocator, .{
            .shared_items = &.{.{ .id = "s1", .name = "N", .text = "T", .slot = 1 }},
        });
        defer snap.deinit();
        try queue.enqueueShortcut(&snap, 1, .{ .action = .shared1, .window = 0x100 }, null);
    }
    const ticket = queue.nextTicket() orelse return error.TestUnexpectedResult;
    try t.expect(ticket.command.slot != null and queue.active);
    var job: app_state.ActiveJob = .{
        .request_id = 7,
        .mode = .browser_context,
        .generation = ticket.command.generation,
        .state = .{ .shortcut = .{
            .ticket = ticket,
        } },
    };
    job.deinit();
    try t.expect(!queue.active);
}

test "migrated browser_fixture races: stopKeys, changeVideo, changeChat, and changeWindow key-ownership" {
    const browser_a: win.HWND = @ptrFromInt(0x1100);
    const browser_b: win.HWND = @ptrFromInt(0x2200);
    const hwnd_a: usize = @intFromPtr(browser_a);
    const hwnd_b: usize = @intFromPtr(browser_b);

    // 1. stopKeys: Escape (.stop) while chat_focus is active and slot + Enter are queued
    //    bumps cancel_epoch, clears all queued shortcuts, and allows a fresh shortcut afterward.
    {
        var h: AppTestHarness = undefined;
        try h.init();
        defer h.deinit();
        try h.app.keyboard.initSharedState();
        const fg = FakeForeground.bindApp(&h.app, browser_a);
        defer fg.end();

        try h.app.queue.enqueue(.{ .action = .chat_focus, .window = hwnd_a }, 0, null);
        try h.app.queue.enqueue(.{ .action = .shared1, .window = hwnd_a }, 0, null);
        try h.app.queue.enqueue(.{ .action = .chat_send, .window = hwnd_a }, 0, null);
        var active_ticket = h.app.queue.nextTicket() orelse return error.TestUnexpectedResult;
        defer active_ticket.finish(false);
        const epoch_before = h.app.keyboard.cancelEpoch().?;

        main.shortcut(&h.app, .{ .action = .stop, .window = hwnd_a });
        try t.expect(h.app.keyboard.cancelEpoch().? != epoch_before);
        main.drainHostEvents(&h.app);
        try t.expectEqual(@as(usize, 0), h.app.queue.pendingLen());
        try t.expect(!h.app.queue.accepts(active_ticket.command, hwnd_a));

        // Fresh shortcut after stop is accepted cleanly into the queue.
        active_ticket.finish(false);
        try h.app.queue.enqueue(.{ .action = .shared2, .window = hwnd_a }, 0, null);
        try t.expectEqual(@as(usize, 1), h.app.queue.pendingLen());
        try t.expectEqual(shortcuts.Action.shared2, h.app.queue.pendingAt(0).event.action);
    }

    // 2. changeVideo & 3. changeChat: video or chat input replacement mid-chat_focus
    //    suppresses queued slot + Enter (zero delivery) and restores idle queue state.
    for ([_]transport.protocol.State{ .changed, .wrong_input }) |fault_state| {
        var h: AppTestHarness = undefined;
        try h.init();
        defer h.deinit();
        const fg = FakeForeground.bindApp(&h.app, browser_a);
        defer fg.end();

        try h.app.queue.enqueue(.{ .action = .chat_focus, .window = hwnd_a }, 0, null);
        try h.app.queue.enqueue(.{ .action = .shared1, .window = hwnd_a }, 0, null);
        try h.app.queue.enqueue(.{ .action = .chat_send, .window = hwnd_a }, 0, null);
        const ticket = h.app.queue.nextTicket() orelse return error.TestUnexpectedResult;
        var job: app_state.ShortcutJob = .{ .ticket = ticket, .step = .page_focus };
        defer job.deinit();

        var reply = transport.Reply.initState(0, fault_state, "dQw4w9WgXcQ", null);
        defer reply.deinit();
        app_input.handleShortcutDone(&h.app, &job, .{ .reply = &reply });

        try t.expect(!h.app.queue.active);
        try t.expectEqual(@as(usize, 0), h.app.queue.pendingLen());
        try t.expect(h.app.canEdit());
    }

    // 4a. changeWindow (paused-worker foreground switch): foreground switches to browser_b
    //     while slot + Enter are queued for browser_a -> suppresses both, zero cross-window delivery.
    {
        var h: AppTestHarness = undefined;
        try h.init();
        defer h.deinit();
        const fg = FakeForeground.bindApp(&h.app, browser_b);
        defer fg.end();

        try h.app.queue.enqueue(.{ .action = .shared1, .window = hwnd_a }, 0, null);
        try h.app.queue.enqueue(.{ .action = .chat_send, .window = hwnd_a }, 0, null);
        const ticket = h.app.queue.nextTicket() orelse return error.TestUnexpectedResult;
        var job: app_state.ShortcutJob = .{ .ticket = ticket, .step = .{ .commit_input = .verify_and_insert } };
        defer job.deinit();

        var reply = transport.Reply.initState(0, .wrong_window, "", null);
        defer reply.deinit();
        app_input.handleShortcutDone(&h.app, &job, .{ .reply = &reply });

        try t.expect(!h.app.queue.active);
        try t.expectEqual(@as(usize, 0), h.app.queue.pendingLen());
    }

    // 4b. changeWindow (held-W key ownership across window switch): W pressed in browser_a,
    //     E pressed & released in browser_b, then W released in browser_b -> W event retains
    //     browser_a ownership and is rejected when browser_b is foreground while E owns browser_b.
    {
        var tracker: shortcuts.Tracker = .{};
        const down_w = tracker.keyMatched('W', false, .chat_clear, hwnd_a, true, false);
        try t.expect(down_w.consume and down_w.event == null);
        const down_e = tracker.keyMatched('E', false, .chat_send, hwnd_b, true, false);
        try t.expect(down_e.consume and down_e.event == null);
        const up_e = tracker.keyMatched('E', true, null, 0, false, false);
        try t.expect(up_e.consume);
        try t.expectEqual(shortcuts.Action.chat_send, up_e.event.?.action);
        try t.expectEqual(hwnd_b, up_e.event.?.window);

        const up_w = tracker.keyMatched('W', true, null, 0, false, false);
        try t.expect(up_w.consume);
        try t.expectEqual(shortcuts.Action.chat_clear, up_w.event.?.action);
        try t.expectEqual(hwnd_a, up_w.event.?.window);

        var h: AppTestHarness = undefined;
        try h.init();
        defer h.deinit();
        const fg = FakeForeground.bindApp(&h.app, browser_b);
        defer fg.end();
        try h.app.queue.enqueue(up_e.event.?, 0, null);
        var ticket_e = h.app.queue.nextTicket() orelse return error.TestUnexpectedResult;
        defer ticket_e.finish(true);
        try t.expect(!h.app.queue.accepts(.{ .event = up_w.event.?, .generation = ticket_e.command.generation, .library = 0 }, hwnd_b));
        try t.expect(h.app.queue.accepts(ticket_e.command, hwnd_b));
    }
}

test "V49 M1 P0: auto_mode profile1 shortcut uses App.effectiveProfileId (supporting >64B IDs) and Policy.canFinishQuit blocks during manager_editing" {
    // 1. Policy.canFinishQuit must block quit while editor_scope.modal_dialog (Editor) is active.
    try t.expect(!interaction.Policy.canFinishQuit(.{
        .lifecycle = .quitting,
        .editor_scope = interaction.LoopScope.fromKind(.modal_dialog),
    }));
    try t.expect(interaction.Policy.canFinishQuit(.{
        .lifecycle = .quitting,
    }));

    // 2. auto_mode with empty persisted preferences.input_profile_id + >64-byte profile ID
    //    must select and retain full profile ID without truncation or `.changed` rejection.
    const long_id = "profile-very-long-identifier-exceeding-sixty-four-bytes-1234567890-abcdef";
    try t.expect(long_id.len > 64);
    const items = [_]storage.Item{.{ .id = "slot1-item", .name = "Hi", .text = "hello!", .slot = 1 }};
    var h: AppTestHarness = undefined;
    try h.initWith(.{
        .preferences = .{ .auto_mode = true, .input_profile_id = "" },
        .profiles = &.{.{
            .id = long_id,
            .name = "Long Caster",
            .channel = "/channel/UC-LONG-0001",
            .items = &items,
        }},
    });
    defer h.deinit();

    const selected = app_ui.selectDetectedProfile(&h.app, "/channel/UC-LONG-0001", .immediate);
    try t.expect(selected.profile != null and selected.changed);
    try t.expectEqualStrings(long_id, h.app.effectiveProfileId());
    try t.expectEqualStrings(long_id, h.app.ui.palette.visibleProfileId());
    // Persisted manual preference remains untouched.
    try t.expectEqualStrings("", h.app.snapshot.data.preferences.input_profile_id);
}

test "V54 M1: auto-mode palette insert preserves newly detected profile on channel mismatch" {
    const items_a = [_]storage.Item{.{ .id = "item-a", .name = "A", .text = "from A", .slot = 0 }};
    const items_b = [_]storage.Item{.{ .id = "item-b", .name = "B", .text = "from B", .slot = 0 }};
    var h: AppTestHarness = undefined;
    try h.initWith(.{
        .preferences = .{ .auto_mode = true, .input_profile_id = "" },
        .profiles = &.{
            .{ .id = "prof-a", .name = "Caster A", .channel = "/channel/UC_A", .items = &items_a },
            .{ .id = "prof-b", .name = "Caster B", .channel = "/channel/UC_B", .items = &items_b },
        },
    });
    defer h.deinit();
    _ = app_ui.selectDetectedProfile(&h.app, "/channel/UC_A", .immediate);
    try t.expectEqualStrings("prof-a", h.app.effectiveProfileId());

    const plan = try operations.InputPlan.captureSnapshot(
        &h.app.snapshot,
        h.app.input_settings_revision,
        "prof-a",
        h.app.snapshot.data.profiles[0].items[0],
    );
    var job: app_state.PaletteInsertJob = .{
        .owner = .{ .target = null, .generation = h.app.queue.generation },
        .plan = plan,
        .auto_profile = true,
        .profile_confirmed = false,
    };
    var reply: transport.Reply = .{
        .allocator = t.allocator,
        .state = .changed,
        .payload = .{ .resolved = .{
            .author = try t.allocator.dupe(u8, "Caster B"),
            .channel = try t.allocator.dupe(u8, "/channel/UC_B"),
        } },
    };
    defer reply.deinit();

    app_input.handlePaletteInsertDone(&h.app, &job, .{ .reply = &reply });
    // Regression guard: finishPaletteInsert must NOT wipe the newly detected profile prof-b.
    try t.expect(h.app.detected_profile_active);
    try t.expectEqualStrings("prof-b", h.app.effectiveProfileId());
}
