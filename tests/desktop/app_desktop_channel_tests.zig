//! Interactive desktop-session App channel lookup, auto-detect, and async worker tests.
const std = @import("std");
const t = std.testing;
const h = @import("desktop_harness.zig");
const windows = h.windows;
const win = h.win;
const storage = h.storage;
const shortcuts = h.shortcuts;
const operations = h.operations;
const feedback = h.feedback;
const transport = h.transport;
const view = h.view;
const palette_library = h.palette_library;
const app_state = h.app_state;
const app_ui = h.app_ui;
const app_reaction = h.app_reaction;
const app_channel = h.app_channel;
const main = h.main;
const allocator = h.allocator;
const App = h.App;
const AppTestHarness = h.AppTestHarness;
const FakeForeground = h.FakeForeground;
const TestSink = h.TestSink;
const createDummyWindow = h.createDummyWindow;
const dispatch = main.dispatch;

test "desktop: verify_for_save channel check does not clobber Palette status or lookup notice" {
    var harness: AppTestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    try harness.app.ui.palette.open();
    harness.app.ui.palette.attachStorage(&harness.store.db, &harness.app.snapshot);
    harness.app.ui.palette.status("保持すべき通知");
    try h.expectWindowText(harness.app.ui.palette.message, "保持すべき通知");

    // Calling startChannelVerifyForSave when worker cannot start (missing browser target)
    // must never replace Palette.message with channel_lookup_notice.
    const started = app_channel.startChannelVerifyForSave(&harness.app, null, 0, "p1", "Caster");
    try t.expect(!started);
    try t.expect(!harness.app.ui.palette.library.lookup_notice_active);
    try h.expectWindowText(harness.app.ui.palette.message, "保持すべき通知");
}

test "desktop: a page acknowledgement requires the expected video and reports the rejection" {
    var app: App = .{
        .db = undefined,
        .snapshot = storage.Snapshot.init(),
    };
    defer app.snapshot.deinit();
    try app.ui.palette.open();
    defer app.ui.palette.close();
    const expected = operations.videoId("ZigTest0001").?;
    var accepted = transport.Reply.initState(0, .ok, "ZigTest0001", null);
    defer accepted.deinit();
    try t.expect(app_state.pageReplySucceeded(&app, &accepted, expected, .ok));
    for ([_][]const u8{ "ZigTest0002", "" }) |video| {
        var mismatch = transport.Reply.initState(0, .ok, video, null);
        defer mismatch.deinit();
        try t.expect(!app_state.pageReplySucceeded(&app, &mismatch, expected, .ok));
        try h.expectWindowText(app.ui.palette.message, "動画・タブ・ウィンドウが切り替わりました。");
    }
    for ([_]transport.protocol.State{ .wrong_input, .wrong_window, .changed, .unavailable, .unknown }) |frame_s| {
        var rejected = transport.Reply.initState(0, frame_s, "ZigTest0001", null);
        defer rejected.deinit();
        try t.expect(!app_state.pageReplySucceeded(&app, &rejected, expected, .ok));
        if (frame_s == .wrong_window) {
            try h.expectWindowText(app.ui.palette.message, "操作先のブラウザーを最前面にして、やり直してください。");
        }
    }
}

test "desktop: palette operation buttons follow the worker wait, search publication and stop" {
    const ProbeState = struct {
        app: *App,
        observed_waits: usize = 0,
        observed_draws: usize = 0,
        blocked: bool = true,
    };
    const Probe = struct {
        const inspect = win.WM_APP + 155;

        fn buttons(p: *const view.Palette, insert: bool, options: bool) bool {
            return (win.IsWindowEnabled(p.danmaku.insert_button) != 0) == insert and
                (win.IsWindowEnabled(p.reaction.start_button) != 0) == options and
                (win.IsWindowEnabled(p.reaction.save_defaults) != 0) == options;
        }

        fn click(p: *const view.Palette) void {
            for ([_]win.HWND{ p.danmaku.insert_button, p.reaction.start_button, p.reaction.save_defaults }) |button| {
                h.clickControl(p.window, button);
            }
        }

        fn host(hwnd: win.HWND, message: win.UINT, w: win.WPARAM, l: win.LPARAM, _: usize, ref: usize) callconv(.winapi) win.LRESULT {
            if (message == inspect) {
                const state: *ProbeState = @ptrFromInt(ref);
                const p = &state.app.ui.palette;
                state.observed_waits += 1;
                state.blocked = state.blocked and buttons(p, false, false);
                windows.setText(p.danmaku.search, "absent");
                windows.setText(p.danmaku.search, "");
                state.blocked = state.blocked and buttons(p, false, false);
                click(p);
                return 0;
            }
            return win.DefSubclassProc(hwnd, message, w, l);
        }

        fn list(hwnd: win.HWND, message: win.UINT, w: win.WPARAM, l: win.LPARAM, _: usize, ref: usize) callconv(.winapi) win.LRESULT {
            if (message == win.LVM_SETITEMCOUNT) {
                const state: *ProbeState = @ptrFromInt(ref);
                const p = &state.app.ui.palette;
                state.observed_draws += 1;
                state.blocked = state.blocked and !p.canInsert();
                click(p);
            }
            return win.DefSubclassProc(hwnd, message, w, l);
        }

        fn simulateAsyncJob(app: *App, fail: bool) !void {
            app.async_worker.setTestState(.active);
            app_state.syncOperationButtons(app);
            if (win.PostMessageW(app.window, inspect, 0, 0) == 0) return error.PostTestMessage;
            var msg: win.MSG = undefined;
            if (win.PeekMessageW(&msg, app.window, inspect, inspect, win.PM_REMOVE) != 0) dispatch(app, &msg);
            app.async_worker.setTestState(null);
            const outcome: transport.AsyncClient.Outcome = if (fail)
                .{ .failed = error.ReadWorkerReply }
            else
                .{ .reply = transport.Reply.initState(0, .ok, "", null) };
            const sim_job: app_state.ActiveJob = .{
                .request_id = 1,
                .mode = .browser_context,
                .state = .{ .reaction_send = .{ .generation = .initial } },
            };
            var sim_done: transport.AsyncClient.Completed = .{
                .request_id = 1,
                .outcome = outcome,
            };
            defer sim_done.deinit();
            const res = app_state.validateCompletedReply(app, &sim_job, &sim_done);
            app_state.syncOperationButtons(app);
            switch (res) {
                .reply => {},
                .failed => |err| return err.cause,
            }
        }
    };
    var app: App = .{ .db = undefined, .snapshot = undefined };
    var probe_state: ProbeState = .{ .app = &app };
    var sink: TestSink = .{};
    app.window = try createDummyWindow(0, null);
    defer _ = win.DestroyWindow(app.window);
    defer app.queue.deinit(allocator);
    try app.ui.palette.open();
    app.ui.palette.shell.host_port = sink.hostPort();
    defer app.ui.palette.close();
    _ = win.ShowWindow(app.ui.palette.window, win.SW_SHOWNOACTIVATE);
    try t.expect(win.SetWindowSubclass(app.window, Probe.host, 87, @intFromPtr(&probe_state)) != 0);
    defer _ = win.RemoveWindowSubclass(app.window, Probe.host, 87);
    try t.expect(win.SetWindowSubclass(app.ui.palette.danmaku.list, Probe.list, 87, @intFromPtr(&probe_state)) != 0);
    defer _ = win.RemoveWindowSubclass(app.ui.palette.danmaku.list, Probe.list, 87);
    var fixture_snap = storage.Snapshot.init();
    defer fixture_snap.deinit();
    fixture_snap.data = .{ .shared_items = &.{.{ .id = "fixture", .name = "one", .text = "text", .slot = 0 }} };
    app.ui.palette.resetReaction(fixture_snap.data.preferences);
    app.ui.palette.refreshSnapshot(&fixture_snap, "");
    defer app.ui.palette.clearSnapshot();
    try t.expect(Probe.buttons(&app.ui.palette, true, true));
    windows.setText(app.ui.palette.danmaku.search, "absent");
    try t.expect(Probe.buttons(&app.ui.palette, false, true));
    windows.setText(app.ui.palette.danmaku.search, "");
    try Probe.simulateAsyncJob(&app, false);
    try t.expect(Probe.buttons(&app.ui.palette, true, true));
    try t.expectError(error.ReadWorkerReply, Probe.simulateAsyncJob(&app, true));
    try t.expect(Probe.buttons(&app.ui.palette, true, true));
    try app.queue.enqueue(allocator, .{ .action = .chat_focus, .window = 1 }, 0, null);
    app_state.syncOperationButtons(&app);
    try t.expect(Probe.buttons(&app.ui.palette, false, false));
    app_reaction.stop(&app);
    try t.expect(Probe.buttons(&app.ui.palette, true, true));
    defer app.ui.reaction_progress.close();
    app.reactions.activity = .{ .sending = .{
        .job = .{ .target = 1, .video = "Fixture0001".*, .page = @splat(0), .kind = 1, .count = 5, .interval = 200 },
        .clock = try std.time.Timer.start(),
    } };
    app_state.updateReactionButtons(&app);
    try t.expect(Probe.buttons(&app.ui.palette, false, false) and win.IsWindowEnabled(app.ui.palette.reaction.stop_button) != 0);
    app_reaction.stop(&app);
    try t.expect(Probe.buttons(&app.ui.palette, true, true) and win.IsWindowEnabled(app.ui.palette.reaction.stop_button) == 0);
    try t.expect(probe_state.observed_waits == 2 and probe_state.observed_draws >= 4 and probe_state.blocked and sink.insert_count == 0 and sink.reaction_count == 0);
}

test "desktop: palette channel lookup distinguishes current failures and drops obsolete notifications" {
    const Case = enum { no_target, no_result, network, metadata, automation, deadline, transport_error, timeout, changed_page, retargeted, stopped };
    var harness: AppTestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    const app = &harness.app;
    _ = try harness.attachDummyHost();
    const alternate = try createDummyWindow(0, null);
    defer _ = win.DestroyWindow(alternate);
    try app.ui.palette.open();
    app.ui.palette.attachStorage(&harness.store.db, &app.snapshot);
    const fg = FakeForeground.bindApp(app, app.window);
    defer fg.end();
    const fake_fg = FakeForeground.current;
    var owner_pid: win.DWORD = 0;
    _ = win.GetWindowThreadProcessId(app.window, &owner_pid);
    const prior = "以前の警告通知";
    for ([_]struct { scenario: Case, expected: []const u8 }{
        .{ .scenario = .no_target, .expected = "先にYouTubeの動画を開いたブラウザーを前面にしてください。" },
        .{ .scenario = .no_result, .expected = "チャンネルを確認できませんでした。YouTubeの動画を開いてやり直してください。" },
        .{ .scenario = .network, .expected = "配信者情報の取得に失敗しました。ネットワーク接続を確認してやり直してください。" },
        .{ .scenario = .metadata, .expected = "配信者情報を解釈できませんでした。対応するYouTubeページを開いてやり直してください。" },
        .{ .scenario = .deadline, .expected = "配信者情報の確認が時間内に終わりませんでした。時間をおいてやり直してください。" },
        .{ .scenario = .automation, .expected = "ブラウザーからページ情報を取得できませんでした。YouTubeのウィンドウを前面にしてやり直してください。" },
        .{ .scenario = .transport_error, .expected = "ワーカーと通信できず、チャンネルを確認できませんでした。" },
        .{ .scenario = .timeout, .expected = "チャンネル確認の応答が時間内に届きませんでした。" },
        .{ .scenario = .changed_page, .expected = prior },
        .{ .scenario = .retargeted, .expected = prior },
        .{ .scenario = .stopped, .expected = prior },
    }) |sample| {
        app.target = if (sample.scenario == .no_target) null else app.window;
        app.ui.palette.alert(prior);
        if (sample.scenario == .no_target) {
            app.ui.palette.library.startChannelLookup("");
        } else {
            const origin_scope = try allocator.dupe(u8, "");
            app.active_job = .{
                .request_id = 1,
                .mode = .resolve,
                .generation = app.queue.generation,
                .state = .{ .resolve_channel = .{
                    .purpose = .{ .open_dialog = .{ .origin_scope = origin_scope } },
                    .lookup_origin = .{
                        .target = app.window,
                        .owner = owner_pid,
                        .foreground = fake_fg,
                        .generation = app.queue.generation,
                    },
                    .palette_window = app.ui.palette.window,
                    .editor_generation = app.ui.palette.library.dialog.lifecycle.generation,
                } },
            };
            const outcome: transport.AsyncClient.Outcome = switch (sample.scenario) {
                .no_target => unreachable,
                .no_result => .{ .reply = transport.Reply.initResolveError(0, null, "", null) },
                .network => .{ .reply = transport.Reply.initResolveError(0, .network, "", null) },
                .metadata => .{ .reply = transport.Reply.initResolveError(0, .metadata, "", null) },
                .automation => .{ .reply = transport.Reply.initResolveError(0, .automation, "", null) },
                .deadline => .{ .reply = transport.Reply.initResolveError(0, .deadline, "", null) },
                .transport_error => .{ .failed = error.WorkerWaitFailed },
                .timeout => .{ .failed = error.WorkerTimeout },
                .changed_page => .{ .reply = transport.Reply.initState(0, .changed, "", null) },
                .retargeted => blk: {
                    app.target = alternate;
                    break :blk .{ .failed = error.WorkerWaitFailed };
                },
                .stopped => blk: {
                    app_reaction.stop(app);
                    break :blk .{ .failed = error.WorkerTimeout };
                },
            };
            var done: transport.AsyncClient.Completed = .{
                .request_id = 1,
                .outcome = outcome,
            };
            main.completeJob(app, &done);
        }
        try h.expectWindowText(app.ui.palette.alert_notice, sample.expected);
        try t.expect(!app.ui.palette.isEditingLibrary() and !app.isWorkerActive());
    }
}

test "desktop: async worker error and stop failure restore editing and report clear notices" {
    var harness: AppTestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    const app = &harness.app;
    try app.ui.palette.open();

    const verify_job: app_state.ActiveJob = .{
        .request_id = 1,
        .mode = .verify_and_insert,
        .state = .{ .reaction_send = .{ .generation = .initial } },
    };
    const verify_done: transport.AsyncClient.Completed = .{
        .request_id = 1,
        .outcome = .{ .failed = error.InvalidWorkerRequestSize },
        .request_may_have_arrived = false,
    };
    const outcome = app_state.validateCompletedReply(app, &verify_job, &verify_done);
    try t.expectEqual(error.InvalidWorkerRequestSize, outcome.failed.cause);
    try t.expect(app.canEdit());
    try t.expect(win.IsWindowEnabled(app.ui.palette.window) != 0);
    try t.expectEqual(feedback.Reason.unavailable, outcome.failed.reason());
    app.async_worker.setTestState(.active);
    try t.expectError(error.WorkerBusy, app.async_worker.submitTypedWithEpoch(.{ .hwnd = 0, .page = .{ .token = "0123456789abcdef0123456789abcdef".* }, .op = .reaction_check }, null));
    app.async_worker.setTestState(null);

    const ctx_job: app_state.ActiveJob = .{
        .request_id = 10,
        .mode = .browser_context,
        .state = .{ .reaction_send = .{ .generation = .initial } },
    };
    var ctx_done: transport.AsyncClient.Completed = .{
        .request_id = 10,
        .outcome = .{ .reply = transport.Reply.initState(0, .ok, "", null) },
    };
    defer ctx_done.deinit();
    const ctx_outcome = app_state.validateCompletedReply(app, &ctx_job, &ctx_done);
    try t.expect(ctx_outcome == .reply);
}

test "desktop: automatic profile selection updates volatile match without overwriting disk preferences and preserves queued shortcuts" {
    var harness: AppTestHarness = undefined;
    try harness.initWith(.{
        .preferences = .{ .input_profile_id = "profile-a" },
        .profiles = &.{
            .{ .id = "profile-a", .name = "A", .channel = "/channel/a" },
            .{ .id = "profile-b", .name = "B", .channel = "/channel/b", .items = &.{
                .{ .id = "slot-b", .name = "Slot B", .text = "body B", .slot = 1 },
            } },
        },
    });
    defer harness.deinit();
    const app = &harness.app;
    const bindings = try shortcuts.validate(app.snapshot.data.preferences.shortcut_keys);
    try app.ui.palette.open();
    app.keyboard.tracker.replace(bindings);
    const held = bindings[@intFromEnum(shortcuts.Action.shared1)].?;
    const vk = shortcuts.virtualKey(held.key);
    try t.expect(app.keyboard.tracker.key(vk, false, held.modifiers, 42, true, false).consume);
    try app.queue.enqueue(allocator, .{ .action = .profile1, .window = 42 }, app.library_revision, null);

    const missing = app_ui.selectDetectedProfile(app, "/channel/missing", .immediate);
    try t.expect(missing.profile == null and !missing.changed);
    try t.expectEqualStrings("profile-a", app.snapshot.data.preferences.input_profile_id);
    const displayed = app.ui.palette.danmaku.items_revision;
    const found = app_ui.selectDetectedProfile(app, "/channel/b", .deferred);
    try t.expect(found.changed);
    const selection = found.profile.?;
    try t.expectEqualStrings("profile-b", selection.id);
    try t.expectEqualStrings("body B", selection.items[0].text);
    try t.expectEqual(displayed, app.ui.palette.danmaku.items_revision);
    try t.expectEqualStrings("profile-b", app.effectiveProfileId());
    app.refreshPalette();
    try t.expectEqual(displayed + 1, app.ui.palette.danmaku.items_revision);
    try t.expectEqualStrings(selection.id, app.ui.palette.visibleProfileId());
    try t.expectEqual(app.queue.next().?.library, app.library_revision);
    try t.expectEqual(shortcuts.Action.shared1, app.keyboard.tracker.key(vk, true, 0, 42, true, false).event.?.action);

    // Auto-detected profile switch is volatile (memory-only) and MUST NOT overwrite manual disk preferences.
    var other_opened = try storage.Store.openAndLoad(t.allocator, harness.store.path);
    defer other_opened.store.close();
    defer other_opened.snapshot.deinit();
    try t.expectEqualStrings("profile-a", other_opened.snapshot.data.preferences.input_profile_id);
    var changed = other_opened.snapshot.data.preferences;
    changed.reaction_count = 10;
    try other_opened.store.savePreferencesForSnapshot(&other_opened.snapshot, changed);

    // Volatile switch continues succeeding without touching disk even after an external disk edit.
    const back_to_a = app_ui.selectDetectedProfile(app, "/channel/a", .immediate);
    try t.expect(back_to_a.changed and back_to_a.profile != null);
    try t.expectEqualStrings("profile-a", app.ui.palette.visibleProfileId());
    var readback = try harness.store.readSnapshot();
    defer readback.deinit();
    try t.expectEqualStrings("profile-a", readback.data.preferences.input_profile_id);
    try t.expectEqual(changed.reaction_count, readback.data.preferences.reaction_count);
}

test "desktop: link_profile save completes asynchronously through single async_worker path without legacy worker" {
    var harness: AppTestHarness = undefined;
    try harness.initWith(.{ .profiles = &.{.{ .id = "p1", .name = "既存配信者" }} });
    defer harness.deinit();
    const app = &harness.app;
    _ = try harness.attachDummyHost();
    try app.ui.palette.open();
    app.ui.palette.attachStorage(&harness.store.db, &app.snapshot);
    app.target = app.window;

    const fg = FakeForeground.bindApp(app, app.window);
    defer fg.end();
    const fake_fg = FakeForeground.current;
    var owner_pid: win.DWORD = 0;
    _ = win.GetWindowThreadProcessId(app.window, &owner_pid);
    var initial: palette_library.ChannelRequest = .{
        .author = "AsyncCaster",
        .channel = "/@async-caster",
        .target = windows.number(app.window),
        .target_pid = owner_pid,
    };
    app.ui.palette.openResolvedLink("p1", &initial);
    try t.expect(app.ui.palette.library.dialog.hwnd() != null);
    const editor_hwnd = app.ui.palette.library.dialog.hwnd();
    const editor_gen = app.ui.palette.library.dialog.lifecycle.generation;

    // Simulate async verify-for-save completion through app_jobs without spawning any second worker.
    app.ui.palette.library.dialog.enterSavingForTest();
    app.active_job = .{
        .request_id = 33,
        .mode = .resolve,
        .generation = app.queue.generation,
        .state = .{ .resolve_channel = .{
            .purpose = .{ .verify_for_save = .{
                .editor_window = editor_hwnd,
                .target_id = try allocator.dupe(u8, "p1"),
                .display_name = try allocator.dupe(u8, "AsyncCaster"),
            } },
            .lookup_origin = .{
                .target = app.window,
                .owner = owner_pid,
                .foreground = fake_fg,
                .generation = app.queue.generation,
            },
            .palette_window = app.ui.palette.window,
            .editor_generation = editor_gen,
        } },
    };
    var link_done: transport.AsyncClient.Completed = .{
        .request_id = 33,
        .outcome = .{ .reply = try transport.Reply.initResolved(t.allocator, 0, "", "AsyncCaster", "/@async-caster", null) },
    };
    main.completeJob(app, &link_done);
    try t.expect(app.ui.palette.library.dialog.hwnd() == null);
    try t.expect(!app.ui.palette.library.dialog.isSaving());
    try t.expect(!app.async_worker.isWorkerRunning());
    try t.expectEqualStrings("/@async-caster", app.snapshot.data.findProfile("p1").?.channel);
}

test "desktop: V35 19A immediate-show Palette opens before async auto-detect and updates in-place" {
    var harness: AppTestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    const app = &harness.app;

    const prof_id = try app.db.applyProfile(&app.snapshot, .{ .add = .{ .name = "V35Streamer", .channel = "/@v35streamer" } });
    var auto_prefs = app.snapshot.data.preferences;
    auto_prefs.auto_mode = true;
    try app.db.savePreferencesForSnapshot(&app.snapshot, auto_prefs);

    const dummy_target = try createDummyWindow(0, null);
    defer _ = win.DestroyWindow(dummy_target);
    const fg = FakeForeground.bindApp(app, dummy_target);
    defer fg.end();
    app.target = dummy_target;

    // 1. Immediate show presents Palette synchronously with "配信者を確認しています…" before async resolve finishes.
    var target_source: app_state.PaletteTarget = .active_window;
    main.finishShowAfterDetectWithStatus(app, &target_source, "配信者を確認しています…", false);
    try t.expect(app.ui.palette.window != null and win.IsWindowVisible(app.ui.palette.window) != 0);
    try h.expectWindowTextContains(app.ui.palette.message, "配信者を確認しています");

    // 2. Async handleDetectDone updates the already-visible Palette in-place to the matched streamer profile.
    var detect_job: app_state.DetectJob = .{
        .source = .show,
        .context = app.paletteContext(),
        .origin = null,
    };
    var matched_reply = try transport.Reply.initResolved(allocator, 0, "dQw4w9WgXcQ", "V35Streamer", "/@v35streamer", null);
    defer matched_reply.deinit();
    app_channel.handleDetectDone(app, &detect_job, .{ .reply = &matched_reply });
    try t.expect(win.IsWindowVisible(app.ui.palette.window) != 0);
    try t.expectEqualStrings(prof_id.slice(), app.ui.palette.visibleProfileId());
    try t.expectEqualStrings("", app.snapshot.data.preferences.input_profile_id);
    try h.expectWindowText(app.ui.palette.message, "");
}
