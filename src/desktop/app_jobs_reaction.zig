//! Level 4 desktop reaction context, preparation, and send worker job handlers.
//! Imports app_state, app_reactions, app_jobs_core, and leaf modules — never app_jobs or main.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const input = @import("input.zig");
const operations = @import("operations.zig");
const feedback = @import("reaction_progress.zig");
const reaction_registration = @import("reaction_registration.zig");
const Preparation = reaction_registration.Preparation;
const transport = @import("worker_client");
const frame = @import("worker_frame");
const interaction = @import("interaction_state.zig");
const view = @import("palette.zig");
const app_state = @import("app_state.zig");
const app_reactions = @import("app_reactions.zig");
const core = @import("app_jobs_core.zig");
const App = app_state.App;

const ReactionContextPurpose = app_state.ReactionContextPurpose;
const ReactionContextJob = app_state.ReactionContextJob;
const ReactionPrepareJob = app_state.ReactionPrepareJob;
const ReactionSendJob = app_state.ReactionSendJob;

fn publishContextWorkerError(app: *App, origin: app_reactions.Origin, failure: anyerror) void {
    var detail: [256]u8 = undefined;
    if (app_reactions.reactionContextCurrent(app, origin))
        app_reactions.publishReactionResult(app, origin.target, .unavailable, null, app.workerFailureDetail(failure, &detail));
}

fn finishPrepWorkerError(app: *App, pending: Preparation, reason: feedback.Reason, failure: anyerror) void {
    var detail: [256]u8 = undefined;
    if (app_reactions.preparationCurrent(app, pending))
        app_reactions.finishPreparation(app, reason, app.workerFailureDetail(failure, &detail));
}

fn finishCommittedPrepWorkerError(app: *App, pending: Preparation, failure: anyerror) void {
    var detail: [256]u8 = undefined;
    app_reactions.finishCommittedPreparation(app, pending, app.workerFailureDetail(failure, &detail));
}

fn finishReactionWorkerError(app: *App, job: *operations.Reaction, reason: feedback.Reason, failure: anyerror) void {
    _ = job.acknowledge(false);
    var detail: [256]u8 = undefined;
    app_reactions.finishReaction(app, reason, app.workerFailureDetail(failure, &detail));
}

pub fn paletteReaction(app: *App, options: view.ReactionOptions, save: bool) void {
    if (!interaction.Policy.canStartPaletteReaction(app.interactionState(false))) return;
    if (save) {
        app_reactions.saveReactionDefaults(app, options) catch return app.ui.palette.settingsError("標準設定を保存できませんでした。");
        return app.ui.palette.settingsStatus("リアクションの標準設定を保存しました。ショートカット実行にも使います。");
    }
    const origin = app_reactions.reactionOrigin(app);
    if (origin.foreground != app.ui.palette.window) return app_reactions.publishReactionResult(app, origin.target, .wrong_window, null, "");
    startReactionContext(app, origin, .{ .start = options });
}

pub fn startPreparation(app: *App, mode: transport.Mode) void {
    if (!interaction.Policy.canStartEdit(app.interactionState(false))) return;
    const origin = app_reactions.reactionOrigin(app);
    if (origin.foreground != null and origin.foreground == app.ui.manager.window and input.browser(origin.target) == null) {
        const notice = "YouTubeを前面にし、パレットを開いて対象を選んでください。";
        const result = feedback.Result.init(.wrong_window, null, notice);
        app.ui.manager.setAlertNotice(notice);
        if (app_reactions.reactionContextCurrent(app, origin)) app_reactions.showReactionResult(app, origin.target, result) else result.deinit();
        return;
    }
    startReactionContext(app, origin, .{ .prepare = mode });
}

pub fn prepareNow(app: *App) void {
    if (!interaction.Policy.canAdvanceReactionTimer(app.interactionState(false))) return;
    const pending = app.reactions.copyPreparation() orelse return;
    if (!app.foreground(pending.target)) return app_reactions.finishPreparation(app, .wrong_window, "");
    const now = win.GetTickCount64();
    if (now < pending.due) {
        if (pending.mode == .reaction_check) app_reactions.showPreparationCountdown(app, pending.due - now);
        const wait: u32 = @intCast(@min(pending.due - now, 1000));
        _ = app_reactions.schedulePreparation(app, pending, wait);
        return;
    }
    app.reactions.timer.cancel(app.window);
    if (app.reactions.preparationPtr()) |ptr| ptr.started_at = now;
    app_reactions.updateReactionProgress(app, if (pending.mode == .reaction_capture) "ボタンを登録しています。" else "5種類のボタンを確認しています。", .running);
    if (!app_reactions.preparationCurrent(app, pending)) return;
    const current_pending = app.reactions.copyPreparation() orelse return;
    startReactionPrepare(app, current_pending);
    if (app.active_job == null) {
        core.finishQuit(app);
        app.scheduleDrain();
    }
}

pub fn advanceReaction(app: *App) void {
    if (!interaction.Policy.canAdvanceReactionTimer(app.interactionState(false))) return;
    const sending = app.reactions.sendingPtr() orelse return;
    const job = &sending.job;
    if (job.active_request) return;
    if (!app_reactions.reactionTargetCurrent(app, job)) return app_reactions.finishReaction(app, .wrong_window, "");
    const generation = app.reactions.generation;
    const now = sending.clock.read();
    if (!job.begin(now)) {
        const wait_ns = job.remainingNs(now);
        if (wait_ns != 0) {
            const countdown = job.completed == 0 and job.shortcut == null;
            if (countdown) app_reactions.showReactionCountdown(app, job.*, job.remainingMs(now));
            if (app.reactions.generation != generation or !app.reactions.isSending()) return;
            // Re-arm with exact remaining nanoseconds (capped at 1 s only during the initial countdown).
            const arm_ns = if (countdown) @min(wait_ns, 1000 * std.time.ns_per_ms) else wait_ns;
            if (!app_reactions.scheduleReactionAdvanceNs(app, generation, arm_ns))
                app_reactions.finishReaction(app, .unavailable, "リアクションのタイマーを再開できませんでした。");
        }
        return;
    }
    app.reactions.timer.cancel(app.window);
    startReactionSend(app, generation);
}

pub fn startReactionContext(app: *App, origin: app_reactions.Origin, purpose: ReactionContextPurpose) void {
    const browser_name = input.browser(origin.target);
    if (origin.foreground == null or win.GetForegroundWindow() != origin.foreground or browser_name == null) {
        app_reactions.publishReactionResult(app, origin.target, .wrong_window, null, "");
        return;
    }
    const job: ReactionContextJob = .{
        .origin = origin,
        .browser = browser_name.?,
        .purpose = purpose,
    };
    core.submitTyped(app, .{ .browser_context = .{ .hwnd = windows.number(origin.target), .page = "bind" } }, .{ .reaction_context = job }) catch |failure| {
        publishContextWorkerError(app, origin, failure);
        core.finishAndSchedule(app);
    };
}

pub fn startReactionPrepare(app: *App, pending: Preparation) void {
    if (!app.foreground(pending.target)) {
        app_reactions.finishPreparation(app, .wrong_window, "");
        return;
    }
    if (!app.registrationsReady()) {
        core.submitRegistrationSync(app, pending.target, .{ .reaction_prepare = .{ .pending = pending, .step = .pre_sync } }) catch |failure| {
            finishPrepWorkerError(app, pending, .sync_failed, failure);
        };
        return;
    }
    submitReactionPrepareOperate(app, pending);
}

fn submitReactionPrepareOperate(app: *App, pending: Preparation) void {
    if (!app_reactions.preparationCurrent(app, pending)) return;
    if (!app.foreground(pending.target)) {
        app_reactions.finishPreparation(app, .wrong_window, "");
        return;
    }
    const typed: frame.TypedRequest = if (pending.mode == .reaction_capture) blk: {
        var point: win.POINT = undefined;
        if (win.GetPhysicalCursorPos(&point) == 0) {
            app_reactions.finishPreparation(app, .unavailable, "CursorPosition");
            return;
        }
        break :blk .{ .reaction_capture = .{
            .hwnd = pending.target,
            .video = &pending.video,
            .page = &pending.page,
            .x = point.x,
            .y = point.y,
        } };
    } else .{ .reaction_check = .{
        .hwnd = pending.target,
        .video = &pending.video,
        .page = &pending.page,
    } };
    core.submitTyped(app, typed, .{ .reaction_prepare = .{ .pending = pending, .step = .operate } }) catch |failure| {
        finishPrepWorkerError(app, pending, .unavailable, failure);
    };
}

pub fn startReactionSend(app: *App, generation: u64) void {
    const sending = app.reactions.sendingPtr() orelse return;
    const job = &sending.job;
    if (!app.registrationsReady()) {
        core.submitRegistrationSync(app, job.target, .{ .reaction_send = .{ .generation = generation, .step = .sync } }) catch |failure| {
            finishReactionWorkerError(app, job, .sync_failed, failure);
        };
        return;
    }
    submitReactionSendStep(app, generation);
}

fn submitReactionSendStep(app: *App, generation: u64) void {
    const sending = app.reactions.sendingPtr() orelse return;
    const job = &sending.job;
    if (job.stop_requested) {
        _ = job.acknowledge(false);
        app_reactions.finishReaction(app, .stopped, "");
        return;
    }
    if (!app_reactions.reactionTargetCurrent(app, job)) {
        _ = job.acknowledge(false);
        app_reactions.finishReaction(app, .wrong_window, "");
        return;
    }
    const kind = if (job.kind == 6) std.crypto.random.intRangeAtMost(u8, 1, 5) else job.kind;
    job.markSendStart(sending.clock.read());
    core.submitTyped(
        app,
        .{ .reaction_send = .{
            .hwnd = job.target,
            .video = &job.video,
            .page = &job.page,
            .reaction = kind,
        } },
        .{ .reaction_send = .{ .generation = generation, .step = .send } },
    ) catch |failure| {
        finishReactionWorkerError(app, job, app.workerFailureReason(failure), failure);
    };
}

pub fn handleReactionContextDone(app: *App, job: ReactionContextJob, result: anyerror!*const transport.Reply) void {
    const response = result catch |failure| {
        publishContextWorkerError(app, job.origin, failure);
        return;
    };
    if (!app_reactions.reactionContextCurrent(app, job.origin)) return;
    if (win.GetForegroundWindow() != job.origin.foreground) {
        app_reactions.publishReactionResult(app, job.origin.target, .wrong_window, null, "");
        return;
    }
    if (!response.isState(.ok)) {
        app_reactions.publishReactionResult(app, job.origin.target, feedback.Reason.fromFrameState(response.stateKind()), null, response.detail());
        return;
    }
    const tokens = core.parseBrowserContextTokens(response) catch |err| {
        const detail: []const u8 = if (err == error.MissingPageToken) "invalid_page_token" else "";
        app_reactions.publishReactionResult(app, job.origin.target, .unavailable, null, detail);
        return;
    };
    switch (job.purpose) {
        .start => |options| app_reactions.launchPaletteReaction(app, job.origin, tokens.video, tokens.page, options),
        .prepare => |mode| app_reactions.launchPreparation(app, job.origin, tokens.video, tokens.page, job.browser, mode),
    }
}

pub fn handleReactionPrepareDone(app: *App, job: ReactionPrepareJob, result: anyerror!*const transport.Reply) void {
    const pending = job.pending;
    switch (job.step) {
        .pre_sync => {
            const reply = result catch |failure| {
                finishPrepWorkerError(app, pending, .sync_failed, failure);
                return;
            };
            app.acceptRegistrationReply(reply) catch |failure| {
                const reason = reply.detail();
                if (app_reactions.preparationCurrent(app, pending))
                    app_reactions.finishPreparation(app, .sync_failed, if (reason.len != 0) reason else @errorName(failure));
                return;
            };
            submitReactionPrepareOperate(app, pending);
        },
        .operate => {
            const reply = result catch |failure| {
                finishPrepWorkerError(app, pending, .unavailable, failure);
                return;
            };
            if (!app_reactions.preparationCurrent(app, pending)) return;
            if (Preparation.retriesState(pending.mode, reply.stateKind())) {
                app_reactions.updateReactionProgress(app, "登録を待っています。♡のメニューを開き、マウスをメニューに重ねてください。", .running);
                if (app_reactions.schedulePreparation(app, pending, 1000)) {
                    if (app.reactions.preparationPtr()) |current| current.due = win.GetTickCount64() + 1000;
                }
                return;
            }
            if (!app.foreground(pending.target)) {
                app_reactions.finishPreparation(app, .wrong_window, "");
                return;
            }
            if (pending.mode == .reaction_capture and reply.isState(.captured)) {
                app.reactions.preparationPtr().?.saveCaptured(app.db, reply.detail()) catch |failure| {
                    app_reactions.finishPreparation(app, .save_failed, @errorName(failure));
                    return;
                };
                app.invalidateRegistrations();
                app.refreshRegistrationStatus();
                app_reactions.updateReactionProgress(app, "登録を保存しました。ワーカーへ反映しています。", .running);
                if (!app_reactions.committedPreparationCurrent(app, pending)) return;
                if (app.isQuitting()) {
                    app_reactions.finishPreparation(app, .saved_sync_failed, "終了処理のためワーカーへの反映を中断しました。");
                    return;
                }
                const committed_pending = if (app.reactions.preparationPtr()) |p| p.* else pending;
                core.submitRegistrationSync(app, pending.target, .{ .reaction_prepare = .{ .pending = committed_pending, .step = .post_sync } }) catch |failure| {
                    finishCommittedPrepWorkerError(app, pending, failure);
                };
            } else {
                app_reactions.finishPreparation(app, feedback.Reason.fromFrameState(reply.stateKind()), reply.detail());
            }
        },
        .post_sync => {
            const reply = result catch |failure| {
                finishCommittedPrepWorkerError(app, pending, failure);
                return;
            };
            var sync_error: ?[]const u8 = null;
            app.acceptRegistrationReply(reply) catch {
                const reason = reply.detail();
                sync_error = if (reason.len != 0) reason else "登録情報の同期に失敗しました。";
            };
            app_reactions.finishCommittedPreparation(app, pending, sync_error);
        },
    }
}

pub fn handleReactionSendDone(app: *App, state: ReactionSendJob, result: anyerror!*const transport.Reply) void {
    const sending = app.reactions.sendingPtr() orelse return;
    const job = &sending.job;
    switch (state.step) {
        .sync => {
            const reply = result catch |failure| {
                finishReactionWorkerError(app, job, if (job.stop_requested) .stopped else .sync_failed, failure);
                return;
            };
            if (job.stop_requested) {
                _ = job.acknowledge(false);
                app_reactions.finishReaction(app, .stopped, "");
                return;
            }
            if (!app_reactions.reactionTargetCurrent(app, job)) {
                _ = job.acknowledge(false);
                app_reactions.finishReaction(app, .wrong_window, "");
                return;
            }
            app.acceptRegistrationReply(reply) catch |failure| {
                _ = job.acknowledge(false);
                const reason = reply.detail();
                app_reactions.finishReaction(app, .sync_failed, if (reason.len != 0) reason else @errorName(failure));
                return;
            };
            submitReactionSendStep(app, state.generation);
        },
        .send => {
            const reply = result catch |failure| {
                finishReactionWorkerError(app, job, switch (failure) {
                    error.Stopped => .stopped,
                    error.TargetChanged => .wrong_window,
                    else => app.workerFailureReason(failure),
                }, failure);
                return;
            };
            const operated = reply.isState(.operated);
            if (job.shortcut) |command| {
                if (!app.queue.accepts(command, job.target)) job.stop();
            }
            if (!job.acknowledge(operated)) {
                const reason: feedback.Reason = if (!operated)
                    feedback.Reason.fromFrameState(reply.stateKind())
                else if (job.stop_requested)
                    .stopped
                else
                    .completed;
                app_reactions.finishReaction(app, reason, reply.detail());
                return;
            }
            const observed_at = win.GetTickCount64();
            if (observed_at -| app.reactions.render_at >= 100 or job.remainingMs(sending.clock.read()) >= 100)
                app_reactions.showReactionCounts(app, "リアクションを実行中です。", job.*, .running);
            if (app.reactions.generation != state.generation or !app.reactions.isSending()) return;
            const live_sending = app.reactions.sendingPtr().?;
            const wait_ns = live_sending.job.remainingNs(live_sending.clock.read());
            if (!app_reactions.scheduleReactionAdvanceNs(app, state.generation, wait_ns))
                app_reactions.finishReaction(app, .unavailable, "リアクションのタイマーを再開できませんでした。");
        },
    }
}
