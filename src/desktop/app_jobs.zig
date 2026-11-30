//! Level 5 desktop async worker job dispatcher, queue drain, and lifecycle orchestrator.
//! Imports app_state, app_settings, app_input, app_reactions, app_jobs_core, and app_jobs_* — never main.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const input = @import("input.zig");
const operations = @import("operations.zig");
const transport = @import("worker_client");
const diagnostic = @import("diagnostics.zig");
const interaction = @import("interaction_state.zig");
const frame = @import("worker_frame");
const app_state = @import("app_state.zig");
const app_settings = @import("app_settings.zig");
const app_input = @import("app_input.zig");
const app_reactions = @import("app_reactions.zig");
const core = @import("app_jobs_core.zig");
const channel_jobs = @import("app_jobs_channel.zig");
const input_jobs = @import("app_jobs_input.zig");
const reaction_jobs = @import("app_jobs_reaction.zig");
const App = app_state.App;

const allocator = app_state.allocator;
const DetectJob = app_state.DetectJob;
const ShortcutJob = app_state.ShortcutJob;
pub const InputLease = app_state.InputLease;
pub const ActiveJob = app_state.ActiveJob;

pub const finishQuit = core.finishQuit;
pub const startStop = core.startStop;
pub const finishShowAfterDetect = core.finishShowAfterDetect;
pub const startChannelLookup = channel_jobs.startChannelLookup;
pub const startChannelVerifyForSave = channel_jobs.startChannelVerifyForSave;
pub const paletteReaction = reaction_jobs.paletteReaction;
pub const startPreparation = reaction_jobs.startPreparation;
pub const prepareNow = reaction_jobs.prepareNow;
pub const advanceReaction = reaction_jobs.advanceReaction;

pub fn drain(app: *App) void {
    const state = app.interactionState(false);
    if (!interaction.Policy.canDrain(state)) {
        if (interaction.Policy.shouldCancelQueueOnBlockedDrain(state)) {
            if (!app.queue.active and app.queue.pending.items.len != 0) app.queue.cancel();
        }
        return;
    }
    var ticket = app.queue.nextTicket() orelse return;
    defer ticket.deinit();
    const command = ticket.command;
    const quick = command.event.action == .reaction;
    if (quick) {
        app.reactions.activity = .{ .starting = .{
            .window = command.event.window,
            .generation = command.generation,
        } };
        app_reactions.updateReactionButtons(app);
    }
    const target = command.event.window;
    if (!app_reactions.checkCommandTarget(app, &ticket)) {
        if (quick and app.reactions.activity == .starting) app.reactions.activity = .idle;
        ticket.finish(false);
        core.finishAndSchedule(app);
        return;
    }
    const action = command.event.action;
    if (action == .palette) {
        show(app, .{ .shortcut = ticket.take() });
        if (app.active_job != null) return;
        core.finishAndSchedule(app);
        return;
    }
    const browser = input.browser(@ptrFromInt(target)) orelse {
        if (action == .reaction) _ = app_reactions.failReactionStart(app, &ticket, .wrong_window, "");
        ticket.finish(false);
        core.finishAndSchedule(app);
        return;
    };
    input_jobs.startShortcut(app, &ticket, browser);
    if (app.active_job == null and !app.reactions.isSending()) core.finishAndSchedule(app);
}

pub fn insertFromPalette(app: *App, index: usize) void {
    const snap = app.interactionState(false);
    if (!interaction.Policy.canStartPaletteInsert(snap) or !interaction.Policy.paletteOperationsAllowed(snap) or !app.ui.palette.canInsert()) return;
    const context = app.paletteContext();
    app.ui.palette.inputFailure("");
    input_jobs.startPaletteInsert(app, index, context);
    if (app.active_job == null) core.finishAndSchedule(app);
}

pub fn show(app: *App, target_source_in: app_state.PaletteTarget) void {
    var target_source = target_source_in;
    defer target_source.deinit();
    const snap = app.interactionState(false);
    if (target_source == .shortcut) {
        const command = target_source.shortcut.command;
        if (snap.lifecycle.isQuitting() or snap.hasPopupMenu()) return;
        if (!app.commandCurrent(command) or command.library != app.library_revision) return;
    }
    switch (interaction.Policy.showPalette(snap, target_source == .shortcut)) {
        .reject => return,
        .recall_modal => {
            if (target_source == .active_window or target_source == .tray) app.recallActiveModal();
            return;
        },
        .recall_manager => {
            app.ui.manager.show();
            return;
        },
        .present_reaction => {
            app.ui.reaction_progress.show();
            return;
        },
        .allow => {},
    }
    const returning_from = if (target_source == .previous_target) app.ui.manager.window else null;
    if (returning_from != null and app.updatingViews()) return;
    const active_window = app.foregroundWindow();
    var browser_cache: app_state.BrowserCache = .unknown;
    if (target_source == .tray) {
        if (input.browser(active_window)) |kind| {
            app.target = active_window;
            browser_cache = .{ .known = kind };
        } else if (app.target != null) {
            const existing_browser = input.browser(app.target);
            if (existing_browser == null) app.target = null;
            browser_cache = .{ .known = existing_browser };
        } else {
            browser_cache = .{ .known = null };
        }
    } else if (target_source != .previous_target) {
        if (target_source == .shortcut and windows.number(active_window) != target_source.shortcut.command.event.window) return;
        if (input.browser(active_window)) |kind| {
            app.target = active_window;
            browser_cache = .{ .known = kind };
        } else {
            var owner: win.DWORD = 0;
            _ = win.GetWindowThreadProcessId(active_window, &owner);
            if (owner != win.GetCurrentProcessId()) {
                app.target = null;
                browser_cache = .{ .known = null };
            }
        }
    }
    const had_detected = app.ui.palette.detected_profile;
    app.ui.palette.setDetectedProfile(false);
    if (app.snapshot.data.preferences.auto_mode) {
        const detect_origin: ?win.HWND = if (target_source == .tray) null else active_window;
        if (app.target != null and (target_source == .tray or active_window != null)) {
            const context = app.paletteContext();
            if (browser_cache == .unknown) {
                browser_cache = .{ .known = input.browser(context.target) };
            }
            var detect_job: DetectJob = .{
                .source = .{ .show = .{
                    .target_source = target_source.take(),
                    .returning_from = returning_from,
                    .had_detected = had_detected,
                } },
                .context = context,
                .origin = detect_origin,
                .browser_cache = browser_cache,
            };
            defer detect_job.deinit();
            const start_result = channel_jobs.startDetectProfile(app, &detect_job);
            if (start_result == .started) return;
            target_source = detect_job.source.show.target_source.take();
            if (!app.isQuitting() and (!app.paletteContextCurrent(context) or !channel_jobs.detectOriginCurrent(app, detect_origin, context.target))) {
                if (had_detected != app.ui.palette.detected_profile) app.refreshSavedPalette();
                return;
            }
            const fallback_status: ?[]const u8 = switch (start_result) {
                .started => unreachable,
                .skipped => null,
                .failed => |msg| msg,
            };
            return core.finishShowAfterDetectWithStatus(app, &target_source, returning_from, browser_cache, fallback_status);
        } else {
            return core.finishShowAfterDetectWithStatus(app, &target_source, returning_from, browser_cache, "YouTubeの入力欄からパレットを開いてください。");
        }
    }
    core.finishShowAfterDetect(app, &target_source, returning_from, browser_cache);
}

pub fn changeMode(app: *App, automatic: bool) void {
    if (!app.canStartEdit()) return app.refreshPalette();
    if (automatic == app.snapshot.data.preferences.auto_mode) return;
    var preferences = app.snapshot.data.preferences;
    preferences.auto_mode = automatic;
    const previous_detected = app.ui.palette.detected_profile;
    app.ui.palette.setDetectedProfile(false);
    app_settings.writePreferences(app, preferences) catch {
        app.ui.palette.setDetectedProfile(previous_detected);
        app.refreshPalette();
        return app.report("自動判別の設定を保存できませんでした。");
    };
    app.ui.palette.status("");
    if (automatic and app.target != null) {
        const context = app.paletteContext();
        const origin = win.GetForegroundWindow();
        var detect_job: DetectJob = .{
            .source = .change_mode,
            .context = context,
            .origin = origin,
            .browser_cache = .{ .known = input.browser(app.target) },
        };
        if (channel_jobs.startDetectProfile(app, &detect_job) == .started) return;
        if (!app.isQuitting()) app.refreshPalette();
    }
    core.finishQuit(app);
}

pub fn requestRestart(app: *App) void {
    switch (interaction.Policy.requestRestart(app.interactionState(false), app.reactionQueued())) {
        .reject => return,
        .updating_views => return app.notify("一覧を更新しています。完了後にもう一度操作してください。"),
        .reactions_busy => return app.notify("リアクション処理中です。停止してから押してください。"),
        .busy => return app.notify("前の処理を確認中です。完了後にもう一度押してください。"),
        .allow => quit(app, true),
    }
}

pub fn quit(app: *App, restarting: bool) void {
    switch (interaction.Policy.quit(app.interactionState(false))) {
        .reject, .busy_notice => return,
        .recall_manager => {
            app.ui.manager.show();
            return app.report("編集中の内容を保存または破棄してから終了してください。");
        },
        .recall_modal => {
            app.recallActiveModal();
            return app.report("開いている画面を閉じてから終了してください。");
        },
        .allow => {},
    }
    app.lifecycle = if (restarting) .restarting else .quitting;
    if (app.hasPopupMenu()) _ = win.EndMenu();
    app_reactions.stop(app);
    core.finishQuit(app);
}

pub fn shutdownForEndSession(app: *App) void {
    if (app.isSessionEnded()) return;
    app.lifecycle = .session_ended;
    if (app.hasPopupMenu()) _ = win.EndMenu();
    app_reactions.stop(app);
    app.reactions.timer.cancel(app.window);
    app.reactions.hide_at = null;
    if (app.window != null) {
        _ = win.KillTimer(app.window, app_state.timer_reaction_feedback);
        _ = win.KillTimer(app.window, app_state.timer_status_tip);
    }
    app.events.clear();
    if (app.active_job) |*job| {
        job.deinit();
        app.active_job = null;
    }
    app.ui.closeAll();
    app.keyboard.remove();
    app.tray.remove(app.window);
    app.executable_hash.cancel();
    app.async_worker.terminateForShutdown();
    app.db.close();
    win.PostQuitMessage(0);
}

pub fn handleWorkerDone(app: *App, completed_id: u64) void {
    const done = app.async_worker.takeResult(completed_id) orelse return;
    completeJob(app, &done);
}

pub fn completeJob(app: *App, done: *const transport.AsyncClient.Completed) void {
    defer done.deinit();
    if (app.isSessionEnded()) return;
    var current_job = app.active_job orelse return;
    if (current_job.request_id != done.request_id) return;
    // Detach active_job and release any input lease before running continuation so state transitions and UI refreshes observe clean ownership.
    app.active_job = null;
    defer current_job.deinit();
    current_job.clearInputLease();
    var run_post_finish = true;
    defer if (!app.isSessionEnded()) {
        if (run_post_finish and app.active_job == null) {
            core.finishQuit(app);
            if (!app.reactions.isSending()) app.scheduleDrain();
        }
        app_reactions.syncOperationButtons(app);
    };

    if (current_job.state == .stopping_worker) {
        run_post_finish = false;
        switch (done.outcome) {
            .stopped => {
                app.diag.stop_failure = null;
                if (!app.isSessionEnded()) win.PostQuitMessage(0);
            },
            .failed => |failure| {
                if (app.isSessionEnded() or failure == error.SessionEnded or failure == error.QuitPosted) return;
                core.handleWorkerStopFailure(app, failure);
            },
            .reply => {},
        }
        return;
    }

    const validated = validateCompletedReply(app, &current_job, done);
    switch (current_job.state) {
        .stopping_worker => unreachable,
        .detect_profile => |*job| channel_jobs.handleDetectDone(app, job, validated),
        .resolve_channel => |*job| channel_jobs.handleResolveChannelDone(app, job, validated),
        .shortcut => |*job| input_jobs.handleShortcutDone(app, job, validated),
        .palette_insert => |*job| input_jobs.handlePaletteInsertDone(app, job, validated),
        .reaction_context => |job| reaction_jobs.handleReactionContextDone(app, job, validated),
        .reaction_prepare => |job| reaction_jobs.handleReactionPrepareDone(app, job, validated),
        .reaction_send => |job| reaction_jobs.handleReactionSendDone(app, job, validated),
    }
}

fn diagnosticModeForComposite(mode: transport.Mode, state: diagnostic.State, committed_or_unknown: bool) transport.Mode {
    return switch (mode) {
        .verify_and_insert => if (committed_or_unknown) .input_insert else .verify_input,
        .verify_and_enter => if (committed_or_unknown) .chat_enter else .verify_input,
        .chat_focus_and_clear => if (committed_or_unknown)
            .chat_clear
        else switch (state) {
            .chat_missing, .chat_ambiguous, .focus_failed, .wrong_window => .chat_focus,
            else => .verify_chat,
        },
        else => mode,
    };
}

pub fn validateCompletedReply(app: *App, job: *const ActiveJob, done: *const transport.AsyncClient.Completed) anyerror!*const transport.Reply {
    const mode = job.mode.?;
    const superseded = job.allowsShortcutSupersede() and app_input.shortcutSuperseded(app, job.generation);
    if (superseded) {
        switch (done.outcome) {
            .reply => |*reply| return reply,
            .failed => |failure| {
                const cleanup: ?anyerror = done.cleanup_failure orelse if (failure == error.WorkerDidNotExit) failure else null;
                if (cleanup) |cause| {
                    app.diag.stop_failure = cause;
                    app.notify(app_state.worker_exit_notice);
                }
                return failure;
            },
            .stopped => return error.WorkerExited,
        }
    }
    if (app.diag.page) |*page_operation| page_operation.latest = false;
    if (app.diag.registration) |*registration| registration.latest = false;
    app.diag.resolve_failure = null;
    app.diag.mode = mode;
    app.diag.elapsed_ms = done.elapsed_ms;
    const reply: *const transport.Reply = switch (done.outcome) {
        .reply => |*r| r,
        .failed => |failure| {
            const fail_state: diagnostic.State = if (done.request_may_have_arrived) .unknown else .unavailable;
            app.diag.mode = diagnosticModeForComposite(mode, fail_state, done.request_may_have_arrived);
            if (mode == .resolve and failure == error.WorkerTimeout) app.diag.resolve_failure = .deadline;
            app.diag.state = fail_state;
            app.diag.worker_failure = .{
                .cause = failure,
                .cleanup = done.cleanup_failure orelse if (failure == error.WorkerDidNotExit) failure else null,
                .may_have_arrived = done.request_may_have_arrived,
            };
            if (app.cleanupNotice(failure)) |notice| app.notify(notice);
            return failure;
        },
        .stopped => return error.WorkerExited,
    };
    app.diag.worker_failure = null;
    app.diag.stop_failure = null;
    const frame_state = reply.stateKind();
    const parsed_state = diagnostic.State.fromFrameState(frame_state);
    const input_sent = if (mode.inputOutcomeState()) |outcome| frame_state == outcome else false;
    const committed_or_unknown = input_sent or parsed_state == .unknown;
    app.diag.mode = diagnosticModeForComposite(mode, parsed_state, committed_or_unknown);
    if (mode == .resolve and frame_state == .unavailable)
        app.diag.resolve_failure = diagnostic.ResolveFailure.fromWorker(reply.detail());
    app.diag.state = if (input_sent) switch (frame_state) {
        .cleared => .cleared,
        .enter_sent => .enter_sent,
        .inserted => .inserted,
        else => parsed_state,
    } else parsed_state;

    if (job.bind_page or job.page_proof != null) {
        if (frame_state.bindsPageProof(mode)) {
            const returned = reply.pageToken();
            const valid = if (job.bind_page)
                operations.pageToken(returned) != null
            else
                std.mem.eql(u8, &job.page_proof.?, returned);
            if (!valid) {
                if (input_sent) {
                    app.diag.state = .unknown;
                    return error.InputOutcomeUnknown;
                }
                app.diag.state = .changed;
                return error.PageProofMissing;
            }
        }
    }
    return reply;
}

test "InputLease skips SHM for <= 16 KiB inline text and uses SHM handles for > 16 KiB text" {
    try @import("test_mode.zig").requireHeadless();
    var inline_lease = try InputLease.acquire(42, "hello");
    defer inline_lease.deinit();
    try std.testing.expectEqual(@as(usize, 42), inline_lease.target);
    try std.testing.expect(inline_lease.payload == null);
    try std.testing.expectEqualStrings("hello", InputLease.inlinePayload("hello").?);
    try std.testing.expectEqual(@as(win.DWORD, win.WAIT_TIMEOUT), win.WaitForSingleObject(inline_lease.cancellation.handle, 0));
    inline_lease.cancel();
    try std.testing.expectEqual(@as(win.DWORD, win.WAIT_OBJECT_0), win.WaitForSingleObject(inline_lease.cancellation.handle, 0));

    const large = [_]u8{'x'} ** (frame.inline_payload_max_bytes + 1);
    var shm_lease = try InputLease.acquire(43, &large);
    defer shm_lease.deinit();
    try std.testing.expect(shm_lease.payload != null);
    try std.testing.expect(InputLease.inlinePayload(&large) == null);
}

test "validateCompletedReply enforces page_proof for non-shortcut jobs even when shortcut queue supersedes" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = undefined,
        .snapshot = undefined,
        .history = undefined,
        .running_digest = null,
    };
    defer app.queue.deinit(allocator);
    // Advance queue generation with a pending shortcut so shortcutSuperseded(app, 0) is true.
    try app.queue.enqueue(allocator, .{ .action = .chat_focus, .window = 100 }, 0, null);
    try app.queue.enqueue(allocator, .{ .action = .chat_focus, .window = 200 }, 0, null);
    try t.expect(app_input.shortcutSuperseded(&app, 0));

    const expected_token: operations.PageToken = @splat('a');
    const reaction_job: ActiveJob = .{
        .request_id = 1,
        .mode = .reaction_send,
        .page_proof = expected_token,
        .generation = 0,
        .state = .{ .reaction_send = .{ .generation = 1, .step = .send } },
    };
    const bad_done: transport.AsyncClient.Completed = .{
        .request_id = 1,
        .mode = .reaction_send,
        .outcome = .{ .reply = try transport.Reply.initBinary(allocator, 1, 0, .operated, "", "", "", "", "ffffffffffffffffffffffffffffffff") },
        .elapsed_ms = 3,
    };
    try t.expectError(error.PageProofMissing, validateCompletedReply(&app, &reaction_job, &bad_done));
    try t.expectEqual(diagnostic.State.changed, app.diag.state.?);

    // By contrast, a superseded shortcut job still bypasses diagnostics and returns its raw reply.
    const shortcut_job: ActiveJob = .{
        .request_id = 2,
        .mode = .browser_context,
        .bind_page = true,
        .generation = 0,
        .state = .{ .shortcut = .{
            .ticket = .{ .queue = null, .command = .{ .event = .{ .action = .chat_focus, .window = 100 }, .generation = 0, .library = 0 } },
            .browser = .brave,
        } },
    };
    const ok_done: transport.AsyncClient.Completed = .{
        .request_id = 2,
        .mode = .browser_context,
        .outcome = .{ .reply = try transport.Reply.initBinary(allocator, 2, 0, .ok, "", "", "", "", null) },
        .elapsed_ms = 1,
    };
    const raw = try validateCompletedReply(&app, &shortcut_job, &ok_done);
    defer raw.deinit();
    try t.expect(raw.isState(.ok));
}

test "drain cancels queued shortcuts while modal and startChannelLookup/VerifyForSave never silently drop" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = undefined,
        .snapshot = undefined,
        .history = undefined,
        .running_digest = null,
    };
    defer app.queue.deinit(allocator);

    // Modal guard cancels pending shortcuts on drain.
    try app.queue.enqueue(allocator, .{ .action = .chat_focus, .window = 100 }, 0, null);
    {
        const guard = app.loop_scope.enter(.modal_dialog);
        defer guard.end();
        drain(&app);
        try t.expectEqual(@as(usize, 0), app.queue.pending.items.len);
    }

    // Channel verify returns false cleanly when edit is blocked or target is missing.
    app.lifecycle = .quitting;
    try t.expect(!startChannelVerifyForSave(&app, null, 0, "p1", "Caster"));
    app.lifecycle = .running;
    app.target = null;
    try t.expect(!startChannelVerifyForSave(&app, null, 0, "p1", "Caster"));
}

test "submitVerifyAndInsert attaches InputLease to ActiveJob so cancelInput signals and deinit releases cleanly" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var app: App = .{
        .executable = windows.wide("nonexistent_chatpalette_fixture.exe"),
        .db = undefined,
        .snapshot = undefined,
        .history = undefined,
        .running_digest = null,
    };
    defer {
        if (app.active_job) |*job| {
            job.deinit();
            app.active_job = null;
        }
        app.async_worker.deinit();
        app.queue.deinit(allocator);
    }

    const large_text = "x" ** (frame.inline_payload_max_bytes + 64);
    try core.submitVerifyAndInsert(
        &app,
        0x1234,
        "dQw4w9WgXcQ",
        "bind",
        large_text,
        "",
        .{ .shortcut = .{
            .ticket = .{ .queue = null, .command = .{ .event = .{ .action = .shared1, .window = 0x1234 }, .generation = 1, .library = 0 } },
            .browser = .brave,
            .step = .commit_input,
        } },
    );

    const active = &(app.active_job orelse return error.TestUnexpectedResult);
    try t.expect(active.hasInputLease());
    const lease = active.inputLease().?;
    try t.expectEqual(@as(usize, 0x1234), lease.target);
    try t.expect(lease.payload != null);
    const cancel_handle = lease.cancellation.handle;
    try t.expectEqual(@as(win.DWORD, win.WAIT_TIMEOUT), win.WaitForSingleObject(cancel_handle, 0));

    active.cancelInput();
    try t.expectEqual(@as(win.DWORD, win.WAIT_OBJECT_0), win.WaitForSingleObject(cancel_handle, 0));

    active.clearInputLease();
    try t.expect(!active.hasInputLease());
}

test "handleDetectDone and finishShowAfterDetectWithStatus release queue.active on quit" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = undefined,
        .snapshot = undefined,
        .history = undefined,
        .running_digest = null,
    };
    defer app.queue.deinit(allocator);

    // Enqueue a palette shortcut and pop it so app.queue.active == true.
    try app.queue.enqueue(allocator, .{ .action = .palette, .window = 100 }, 0, null);
    const ticket1 = app.queue.nextTicket() orelse return error.TestUnexpectedResult;
    try t.expect(app.queue.active);

    // P0-1a: handleDetectDone(.show) while quitting must release queue.active.
    app.lifecycle = .quitting;
    var detect_job: DetectJob = .{
        .source = .{ .show = .{
            .target_source = .{ .shortcut = ticket1 },
            .returning_from = null,
            .had_detected = false,
        } },
        .context = app.paletteContext(),
        .origin = null,
        .browser_cache = .{ .known = null },
    };
    defer detect_job.deinit();
    channel_jobs.handleDetectDone(&app, &detect_job, error.WorkerTimeout);
    try t.expect(!app.queue.active);

    // P0-1b: finishShowAfterDetectWithStatus while quitting must also release queue.active.
    app.lifecycle = .running;
    try app.queue.enqueue(allocator, .{ .action = .palette, .window = 100 }, 0, null);
    const ticket2 = app.queue.nextTicket() orelse return error.TestUnexpectedResult;
    try t.expect(app.queue.active);
    app.lifecycle = .quitting;
    var target2: app_state.PaletteTarget = .{ .shortcut = ticket2 };
    core.finishShowAfterDetectWithStatus(&app, &target2, null, .{ .known = null }, "quitting");
    try t.expect(!app.queue.active);
}

test "ShortcutJob.deinit releases command LibraryLease and queue.active when torn down without queue.finish" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    const storage = @import("storage");
    var queue: operations.Queue = .{};
    defer queue.deinit(t.allocator);
    {
        var snap = try storage.Snapshot.clone(t.allocator, .{
            .shared_items = &.{.{ .id = "s1", .name = "N", .text = "T", .slot = 1 }},
        });
        defer snap.deinit();
        try queue.enqueueShortcut(t.allocator, &snap, 1, .{ .action = .shared1, .window = 0x100 }, null);
    }
    const ticket = queue.nextTicket() orelse return error.TestUnexpectedResult;
    try t.expect(ticket.command.slot != null and queue.active);
    var job: ActiveJob = .{
        .request_id = 7,
        .mode = .browser_context,
        .generation = ticket.command.generation,
        .state = .{ .shortcut = .{
            .ticket = ticket,
            .browser = .brave,
        } },
    };
    // Destroying the ActiveJob directly (as in App.deinit / shutdownForEndSession)
    // must release both the retained LibraryLease and queue.active without leaking memory.
    job.deinit();
    try t.expect(!queue.active);
}

test "reaction browser_context reply with invalid pageToken fails reaction start cleanly" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    const storage = @import("storage");
    const FakeFg = struct {
        fn read() callconv(.winapi) win.HWND {
            return @ptrFromInt(0x200);
        }
    };
    var snap = try storage.Snapshot.clone(t.allocator, .{});
    defer snap.deinit();
    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = undefined,
        .snapshot = snap,
        .history = undefined,
        .running_digest = null,
        .foreground_reader = FakeFg.read,
    };
    defer {
        if (app.reactions.result) |r| r.deinit();
        app.queue.deinit(allocator);
    }

    try app.queue.enqueue(allocator, .{ .action = .reaction, .window = 0x200 }, 0, null);
    const ticket = app.queue.nextTicket() orelse return error.TestUnexpectedResult;
    app.reactions.activity = .{ .starting = .{
        .window = ticket.command.event.window,
        .generation = ticket.command.generation,
    } };
    try t.expect(app.queue.active);

    var job: ShortcutJob = .{
        .ticket = ticket,
        .browser = .brave,
        .step = .browser_context,
    };
    defer job.deinit();
    const reply = try transport.Reply.initBinary(allocator, 9, 0, .ok, "dQw4w9WgXcQ", "", "", "", "invalid-short-token");
    defer reply.deinit();
    input_jobs.handleShortcutDone(&app, &job, &reply);

    try t.expect(!app.queue.active);
    try t.expect(app.reactions.activity == .idle);
    const result = app.reactions.result orelse return error.TestUnexpectedResult;
    try t.expectEqual(@import("reaction_progress.zig").Reason.unavailable, result.reason);
    try t.expectEqualStrings("invalid_page_token", result.detail orelse "");
}
