//! Desktop reaction state transitions, progress UI, preparation, and burst-send workflows.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const input = @import("input.zig");
const operations = @import("operations.zig");
const feedback = @import("reaction_progress.zig");
const transport = @import("worker_host.zig");
const frame = transport.protocol;
const view = @import("palette.zig");
const interaction = @import("desktop_core").interaction_state;
const app_state = @import("app_state.zig");
const app_ui = @import("app_ui.zig");
const App = app_state.App;
const Preparation = app_state.Preparation;
const ReactionContextPurpose = app_state.ReactionContextPurpose;
const ReactionContextJob = app_state.ReactionContextJob;
const ReactionPrepareJob = app_state.ReactionPrepareJob;
const ReactionSendJob = app_state.ReactionSendJob;
const WorkerErrorInfo = app_state.WorkerErrorInfo;

pub const timer_reaction_feedback = app_state.timer_reaction_feedback;
const summary_capacity = app_state.summary_capacity;

pub const ProgressUpdate = app_state.ProgressUpdate;
pub const Origin = app_state.ReactionOrigin;
const ReactionGen = app_state.ReactionGen;

const ui_contract = @import("ui_contract");

/// Read-only structured snapshot of the reaction state machine for `ui_contract.wm_reaction_progress_state`.
pub fn progressSnapshot(app: *const App) ui_contract.ReactionProgressSnapshot {
    return switch (app.reactions.activity) {
        .sending => |sending| .{
            .phase = if (sending.job.stop_requested) .stopping else .sending,
            .reason = .none,
            .completed = @intCast(@min(sending.job.completed, std.math.maxInt(u16))),
            .total = @intCast(@min(sending.job.count, std.math.maxInt(u16))),
        },
        .preparing => .{ .phase = .preparing },
        .starting => .{ .phase = .starting },
        .idle => blk: {
            if (app.reactions.last_outcome) |outcome| {
                const counts = outcome.counts;
                break :blk .{
                    .phase = if (app.reactions.hide_at != null) .finished else .idle,
                    .reason = outcome.reason,
                    .completed = if (counts) |c| @intCast(@min(c.completed, std.math.maxInt(u16))) else 0,
                    .total = if (counts) |c| @intCast(@min(c.total, std.math.maxInt(u16))) else 0,
                };
            }
            break :blk .{};
        },
    };
}

// ============================================================================
// Reaction Lifecycle & UI Updates
// ============================================================================

pub fn checkCommandTarget(app: *App, ticket: *operations.QueueTicket) bool {
    const command = ticket.command;
    if (app.commandCurrent(command)) return true;
    if (command.event.action == .reaction and app.shortcutAllowed(.reaction) and !app.isQuitting() and
        app.queue.active and command.generation == app.queue.generation)
        return failReactionStart(app, ticket, .wrong_window);
    return false;
}

pub fn failReactionStart(app: *App, ticket: ?*operations.QueueTicket, reason: feedback.Reason) bool {
    const revision = app.reactions.revision;
    const meta = app.reactions.takeStarting();
    if (ticket) |t| {
        t.finish(false);
    } else if (app.active_job) |*active| {
        active.finishReactionShortcutTicket(false);
    }
    app_state.syncOperationButtons(app);
    if (app.reactions.revision == revision)
        showReactionResult(app, if (meta) |starting| @ptrFromInt(starting.window) else null, feedback.Result.quickStart(reason));
    return false;
}

fn reactionSetupFailed(app: *App, job: operations.Reaction, shortcut_ticket: ?*operations.QueueTicket) bool {
    if (shortcut_ticket != null) return failReactionStart(app, shortcut_ticket, .unavailable);
    publishReactionResult(app, @ptrFromInt(job.target), .unavailable, null);
    return false;
}

pub fn startReaction(app: *App, job: operations.Reaction, shortcut_ticket: ?*operations.QueueTicket, delay: u32) bool {
    if (app.reactions.isSending() or app.isQuitting() or job.count == 0) return false;
    const before_open = app.reactions.generation;
    const revision = app.reactions.revision;
    const clock = std.time.Timer.start() catch return reactionSetupFailed(app, job, shortcut_ticket);
    const anchor: win.HWND = @ptrFromInt(job.target);
    openReactionProgress(app, anchor) catch {
        if (app.reactions.generation != before_open or (shortcut_ticket == null and app.reactions.revision != revision)) return false;
        if (shortcut_ticket) |t| if (!checkCommandTarget(app, t)) return false;
        return reactionSetupFailed(app, job, shortcut_ticket);
    };
    if (app.reactions.generation != before_open or (shortcut_ticket == null and app.reactions.revision != revision)) {
        if (!app.reactions.isRunning() and app.reactions.hide_at == null) app.ui.reaction_progress.hide();
        return false;
    }
    if (shortcut_ticket) |t| if (!checkCommandTarget(app, t)) {
        if (!app.reactions.isRunning() and app.reactions.hide_at == null) app.ui.reaction_progress.hide();
        return false;
    };
    const generation = before_open.next();
    app.reactions.generation = generation;
    app.reactions.revision +%= 1;
    var active_job = job;
    active_job.due_ns = @as(u64, delay) * std.time.ns_per_ms;
    app.reactions.setActivity(.{ .sending = .{
        .job = active_job,
        .clock = clock,
        .shortcut_ticket = if (shortcut_ticket) |t| t.take() else null,
    } });
    app.reactions.initializing_activity = true;
    defer app.reactions.initializing_activity = false;
    app.queue.bindTargetContext(job.target, job.video, job.page);
    app_state.syncOperationButtons(app);
    // EnableWindow can dispatch a stop before control returns here.
    if (app.reactions.generation != generation or !app.reactions.isSending()) return true;
    const text_updated = if (delay == 0)
        showReactionCounts(app, "標準設定で実行します。", job, .running)
    else
        showReactionCountdown(app, job, delay);
    if (app.isQuitting() or app.reactions.generation != generation or !app.reactions.isSending()) return true;
    const shown = text_updated and app.ui.reaction_progress.showChecked();
    if (app.isQuitting() or app.reactions.generation != generation or !app.reactions.isSending()) return true;
    if (!shown) {
        finishReaction(app, .unavailable);
        return true;
    }
    if (!scheduleReactionAdvance(app, generation, @min(delay, 1000))) {
        finishReaction(app, .unavailable);
    }
    return true;
}

pub fn scheduleReactionAdvance(app: *App, generation: ReactionGen, wait_ms: u32) bool {
    return scheduleReactionAdvanceNs(app, generation, @as(u64, wait_ms) * std.time.ns_per_ms);
}

pub fn scheduleReactionAdvanceNs(app: *App, generation: ReactionGen, wait_ns: u64) bool {
    app.reactions.advance_queued = false;
    if (wait_ns != 0) return app.reactions.timer.armNs(app.window, .send, wait_ns);
    app.reactions.timer.cancel(app.window);
    if (app.isSessionEnded()) return false;
    const pushed = app.events.push(app.window, .{ .advance_reaction = generation });
    app.reactions.advance_queued = pushed;
    return pushed;
}

pub fn openReactionProgress(app: *App, anchor: win.HWND) !void {
    try app.ui.reaction_progress.openWithPort(app.window, app.host_port, anchor);
    app.reactions.hide_at = null;
    _ = win.KillTimer(app.window, timer_reaction_feedback);
}

/// Pure UI progress renderer: updates Palette status + overlay text without implicit timer side effects.
pub fn updateReactionProgress(app: *App, message: []const u8, phase: feedback.Phase) bool {
    app.reactions.setPendingProgress(message, phase);
    // Win32 control updates are synchronous. A newer, nested update takes precedence.
    if (app.reactions.rendering_progress) return true;
    app.reactions.rendering_progress = true;
    defer app.reactions.rendering_progress = false;
    var last_ok = false;
    var current_update: ProgressUpdate = .{ .len = 0, .phase = .running, .revision = 0 };
    while (app.reactions.takePendingProgressInto(&current_update)) {
        const terminal = current_update.phase == .finished;
        if (terminal and current_update.revision != app.reactions.revision) continue;
        const text = current_update.text[0..current_update.len];
        if (text.len != 0) app.ui.palette.status(text);
        if (app.reactions.has_pending_progress or (terminal and current_update.revision != app.reactions.revision)) continue;
        const overlay_updated = app.ui.reaction_progress.update(text, app.keyboard.tracker.bindings, current_update.phase);
        app.reactions.render_at = win.GetTickCount64();
        last_ok = overlay_updated;
    }
    return last_ok;
}

fn reactionCounts(job: operations.Reaction) feedback.Counts {
    return .{ .completed = job.completed, .total = job.count, .mean_ms = job.meanStartIntervalMs() };
}

pub fn showReactionCounts(app: *App, caption: []const u8, job: operations.Reaction, phase: feedback.Phase) bool {
    var counts: [120]u8 = undefined;
    var message: [360]u8 = undefined;
    const text = reactionCounts(job).text(&counts) catch "";
    return updateReactionProgress(app, windows.fmtTruncate(&message, "{s}\r\n{s}", .{ caption, text }), phase);
}

pub fn showReactionCountdown(app: *App, job: operations.Reaction, remaining: u64) bool {
    var buffer: [180]u8 = undefined;
    const text = windows.fmtTruncate(&buffer, "今回の設定で{d}秒後に実行します。♡のメニューを開いてください。", .{(remaining + 999) / 1000});
    return showReactionCounts(app, text, job, .running);
}

pub fn publishReactionResult(app: *App, target: win.HWND, reason: feedback.Reason, counts: ?feedback.Counts) void {
    showReactionResult(app, target, feedback.Result.init(reason, counts));
}

pub fn showReactionResult(app: *App, target: win.HWND, result: feedback.Result) void {
    app.reactions.revision +%= 1;
    const revision = app.reactions.revision;
    app.reactions.last_outcome = result;
    if (app.isQuitting()) return;
    var summary: [summary_capacity]u8 = undefined;
    const summary_text = result.summary(&summary);
    app.ui.reaction_progress.openWithPort(app.window, app.host_port, target) catch {
        // Fallback to StatusTip when overlay creation fails so the user still sees the outcome.
        if (app.reactions.revision == revision and !app.isQuitting()) {
            if (summary_text.len != 0) app.ui.palette.status(summary_text);
            app.showStatusTip(summary_text);
        }
        return;
    };
    if (app.reactions.revision != revision) return;
    _ = updateReactionProgress(app, summary_text, .finished);
    if (app.reactions.revision != revision or app.isQuitting() or app.reactions.isRunning() or app.ui.reaction_progress.window == null) return;
    app.reactions.hide_at = win.GetTickCount64() + feedback.finish_hide_ms;
    if (app.window == null or win.SetTimer(app.window, timer_reaction_feedback, feedback.finish_hide_ms, null) == 0) {
        app.ui.reaction_progress.hide();
        app.reactions.hide_at = null;
    } else app.ui.reaction_progress.show();
}

pub fn hideFinishedReaction(app: *App) void {
    const due = app.reactions.hide_at orelse return;
    const now = win.GetTickCount64();
    if (now < due) {
        if (app.window != null and win.SetTimer(app.window, timer_reaction_feedback, @intCast(due - now), null) != 0)
            return;
    }
    app.reactions.hide_at = null;
    if (app.window != null) _ = win.KillTimer(app.window, timer_reaction_feedback);
    app.ui.reaction_progress.hide();
}

pub fn reactionOrigin(app: *const App) Origin {
    return .{ .target = app.target, .foreground = app.foregroundWindow(), .generation = app.reactions.generation, .revision = app.reactions.revision };
}

pub fn saveReactionDefaults(app: *App, options: view.ReactionOptions) !void {
    var prefs = app.snapshot.data.preferences;
    if (prefs.reaction_kind == options.kind and prefs.reaction_count == options.count and
        prefs.reaction_interval_ms == options.interval) return;
    prefs.reaction_kind = options.kind;
    prefs.reaction_count = options.count;
    prefs.reaction_interval_ms = options.interval;
    try app_ui.writeReactionPreferences(app, prefs);
}

pub fn launchPaletteReaction(app: *App, origin: Origin, video: operations.VideoId, page_proof: operations.PageToken, options: view.ReactionOptions) void {
    if (!origin.isCurrent(app) or !interaction.Policy.canStartPaletteReaction(app.interactionState())) return;
    const delay: u64 = 3000;
    const handed_off = app.handoffForeground(origin.target);
    if (!origin.isCurrent(app) or !interaction.Policy.canStartPaletteReaction(app.interactionState())) return;
    if (!handed_off) {
        publishReactionResult(app, origin.target, .wrong_window, null);
        return;
    }
    _ = startReaction(app, .{
        .target = windows.number(origin.target),
        .video = video,
        .page = page_proof,
        .kind = options.kind,
        .count = options.count,
        .interval = options.interval,
    }, null, delay);
}

pub fn launchPreparation(app: *App, origin: Origin, video: operations.VideoId, page_proof: operations.PageToken, mode: transport.Mode) void {
    if (!origin.isCurrent(app) or !interaction.Policy.canStartEdit(app.interactionState())) return;
    const target = windows.number(origin.target);
    const handed_off = app.handoffForeground(origin.target);
    if (!origin.isCurrent(app) or !interaction.Policy.canStartEdit(app.interactionState())) return;
    if (!handed_off) {
        publishReactionResult(app, origin.target, .wrong_window, null);
        return;
    }
    openReactionProgress(app, origin.target) catch {
        if (origin.isCurrent(app)) publishReactionResult(app, origin.target, .unavailable, null);
        return;
    };
    if (!origin.isCurrent(app) or !interaction.Policy.canStartEdit(app.interactionState())) {
        if (!app.reactions.isRunning() and app.reactions.hide_at == null) app.ui.reaction_progress.hide();
        return;
    }
    const delay: u32 = if (mode == .reaction_capture) 1000 else 5000;
    app.reactions.generation = app.reactions.generation.next();
    app.reactions.revision +%= 1;
    const pending: Preparation = .{
        .mode = mode,
        .target = target,
        .video = video,
        .page = page_proof,
        .generation = app.reactions.generation,
        .due = win.GetTickCount64() + delay,
    };
    app.reactions.setActivity(.{ .preparing = pending });
    app.reactions.initializing_activity = true;
    defer app.reactions.initializing_activity = false;
    app.queue.bindTargetContext(target, video, page_proof);
    app_state.syncOperationButtons(app);
    if (!preparationCurrent(app, pending)) return;
    const text_updated = if (mode == .reaction_capture)
        updateReactionProgress(app, "登録を待っています。♡のメニューを開き、マウスをメニューに重ねてください。", .running)
    else
        showPreparationCountdown(app, delay);
    if (!preparationCurrent(app, pending)) return;
    const shown = text_updated and app.ui.reaction_progress.showChecked();
    if (!preparationCurrent(app, pending)) return;
    if (!shown) {
        finishPreparation(app, .unavailable);
        return;
    }
    app.reactions.advance_queued = false;
    if (!app.reactions.timer.arm(app.window, .preparation, 1000)) {
        finishPreparation(app, .unavailable);
    }
}

pub fn preparationCurrent(app: *App, pending: Preparation) bool {
    return !app.isQuitting() and app.reactions.activity == .preparing and app.reactions.generation == pending.generation;
}

pub fn schedulePreparation(app: *App, pending: Preparation, wait: u32) bool {
    if (!preparationCurrent(app, pending)) return false;
    app.reactions.advance_queued = false;
    if (app.reactions.timer.arm(app.window, .preparation, wait)) return true;
    finishPreparation(app, .unavailable);
    return false;
}

pub fn showPreparationCountdown(app: *App, remaining: u64) bool {
    var buffer: [180]u8 = undefined;
    const text = windows.fmtTruncate(&buffer, "{d}秒後に、送信せずに確認します。♡のメニューを開いてください。", .{(remaining + 999) / 1000});
    return updateReactionProgress(app, text, .running);
}

pub fn finishPreparation(app: *App, reason: feedback.Reason) void {
    const pending = app.reactions.takePreparation() orelse return;
    const revision = app.reactions.revision;
    app.reactions.timer.cancel(app.window);
    app_state.syncOperationButtons(app);
    if (app.reactions.revision == revision and (!app.queue.hasQueuedReaction() or app.queue.target == pending.target)) {
        publishReactionResult(app, @ptrFromInt(pending.target), reason, null);
    }
    app.notifyBlockerReleased();
}

pub fn reactionTargetCurrent(app: *App, sending: *const app_state.ReactionState.Sending) bool {
    if (sending.job.stop_requested or !app.foreground(sending.job.target)) return false;
    return if (sending.shortcut_ticket) |ticket| app.queue.accepts(ticket.command, sending.job.target) else true;
}

pub fn finishReaction(app: *App, reason: feedback.Reason) void {
    const sending = app.reactions.takeSending() orelse return;
    const job = sending.job;
    var shortcut_ticket = sending.shortcut_ticket;
    const is_shortcut = shortcut_ticket != null;
    const revision = app.reactions.revision;
    const superseded = job.stop_requested or app.queue.target != job.target or
        if (shortcut_ticket) |ticket| ticket.command.generation != app.queue.generation else false;
    app.reactions.timer.cancel(app.window);
    if (shortcut_ticket) |*ticket| ticket.finish(job.succeeded());
    app_state.syncOperationButtons(app);
    // A replacement queued during the old request owns the next result and progress display.
    if (app.reactions.revision == revision and !(superseded and app.queue.hasQueuedReaction())) {
        var result = feedback.Result.init(reason, reactionCounts(job));
        result.settings = .{ .kind = job.kind, .standard = is_shortcut };
        showReactionResult(app, @ptrFromInt(job.target), result);
    }
    app.notifyBlockerReleased();
}

pub fn stop(app: *App) void {
    defer app_state.syncOperationButtons(app);
    const stop_quick_start = !app.reactions.isRunning() and
        (app.quickReactionStarting() or app.queue.hasQueuedReaction());
    app.keyboard.bumpCancelEpoch();
    app.async_worker.abortActiveHttp();
    app.queue.cancel();
    app.reactions.generation = app.reactions.generation.next();
    switch (app.reactions.activity) {
        .preparing => {
            finishPreparation(app, .stopped);
            return;
        },
        .sending => |*sending| {
            const job = &sending.job;
            job.stop();
            if (job.awaiting_worker) {
                if (!app.isQuitting()) _ = showReactionCounts(app, "停止を受け付けました。", job.*, .stopping);
            } else finishReaction(app, .stopped);
            return;
        },
        .starting, .idle => {},
    }
    if (stop_quick_start) {
        _ = failReactionStart(app, null, .stopped);
    }
}

pub fn resumeReactionTimersAfterPopup(app: *App) void {
    app.reactions.advance_queued = false;
    switch (app.reactions.activity) {
        .preparing => prepareNow(app),
        .sending => |*sending| {
            if (!sending.job.awaiting_worker) advanceReaction(app);
        },
        .idle, .starting => {},
    }
}

// ============================================================================
// Worker Reaction Context, Preparation, and Send Steps
// ============================================================================

fn publishContextWorkerError(app: *App, origin: Origin) void {
    if (origin.isCurrent(app))
        publishReactionResult(app, origin.target, .unavailable, null);
}

fn finishPrepWorkerError(app: *App, pending: Preparation, reason: feedback.Reason) void {
    if (preparationCurrent(app, pending))
        finishPreparation(app, reason);
}

fn finishReactionWorkerError(app: *App, job: *operations.Reaction, reason: feedback.Reason) void {
    _ = job.acknowledge(false);
    finishReaction(app, reason);
}

pub fn paletteReaction(app: *App, options: view.ReactionOptions, save: bool) void {
    if (!interaction.Policy.canStartPaletteReaction(app.interactionState())) return;
    if (save) {
        saveReactionDefaults(app, options) catch return app.ui.palette.alert("標準設定を保存できませんでした。");
        return app.ui.palette.settingsStatus("リアクションの標準設定を保存しました。ショートカット実行にも使います。");
    }
    const origin = reactionOrigin(app);
    if (origin.foreground != app.ui.palette.window) return publishReactionResult(app, origin.target, .wrong_window, null);
    startReactionContext(app, origin, .{ .start = options });
}

pub fn startPreparation(app: *App, mode: transport.Mode) void {
    if (!interaction.Policy.canStartEdit(app.interactionState())) return;
    const origin = reactionOrigin(app);
    if (origin.foreground != null and origin.foreground == app.ui.palette.window and input.browser(origin.target) == null) {
        app.ui.palette.alert("YouTubeを前面にし、パレットを開いて対象を選んでください。");
        return;
    }
    startReactionContext(app, origin, .{ .prepare = mode });
}

pub fn prepareNow(app: *App) void {
    if (!interaction.Policy.canAdvanceReactionTimer(app.interactionState())) return;
    const pending = app.reactions.copyPreparation() orelse return;
    if (!app.foreground(pending.target)) return finishPreparation(app, .wrong_window);
    const now = win.GetTickCount64();
    if (now < pending.due) {
        if (pending.mode == .reaction_check) _ = showPreparationCountdown(app, pending.due - now);
        const wait: u32 = @intCast(@min(pending.due - now, 1000));
        _ = schedulePreparation(app, pending, wait);
        return;
    }
    app.reactions.timer.cancel(app.window);
    _ = updateReactionProgress(app, if (pending.mode == .reaction_capture) "ボタンを登録しています。" else "5種類のボタンを確認しています。", .running);
    if (!preparationCurrent(app, pending)) return;
    const current_pending = app.reactions.copyPreparation() orelse return;
    startReactionPrepare(app, current_pending);
}

pub fn advanceReaction(app: *App) void {
    if (!interaction.Policy.canAdvanceReactionTimer(app.interactionState())) return;
    const sending = app.reactions.sendingPtr() orelse return;
    const job = &sending.job;
    if (job.awaiting_worker) return;
    if (!reactionTargetCurrent(app, sending)) return finishReaction(app, .wrong_window);
    const generation = app.reactions.generation;
    const now = sending.clock.read();
    if (!job.begin(now)) {
        const wait_ns = job.remainingNs(now);
        if (wait_ns != 0) {
            const countdown = job.completed == 0 and sending.shortcut_ticket == null;
            if (countdown) _ = showReactionCountdown(app, job.*, job.remainingMs(now));
            if (app.reactions.generation != generation or !app.reactions.isSending()) return;
            // Re-arm with exact remaining nanoseconds (capped at 1 s only during the initial countdown).
            const arm_ns = if (countdown) @min(wait_ns, 1000 * std.time.ns_per_ms) else wait_ns;
            if (!scheduleReactionAdvanceNs(app, generation, arm_ns))
                finishReaction(app, .unavailable);
        }
        return;
    }
    app.reactions.timer.cancel(app.window);
    startReactionSend(app, generation);
}

pub fn startReactionContext(app: *App, origin: Origin, purpose: ReactionContextPurpose) void {
    if (origin.foreground == null or app.foregroundWindow() != origin.foreground or input.browser(origin.target) == null) {
        publishReactionResult(app, origin.target, .wrong_window, null);
        return;
    }
    const job: ReactionContextJob = .{
        .origin = origin,
        .purpose = purpose,
    };
    app_state.submitTyped(app, .{ .hwnd = windows.number(origin.target), .page = .bind, .op = .browser_context }, .{ .reaction_context = job }) catch {
        publishContextWorkerError(app, origin);
        app.notifyBlockerReleased();
    };
}

pub fn startReactionPrepare(app: *App, pending: Preparation) void {
    if (!preparationCurrent(app, pending)) return;
    if (!app.foreground(pending.target)) {
        finishPreparation(app, .wrong_window);
        return;
    }
    if (pending.mode == .reaction_check) {
        app_state.ensureRegistrationsSynced(app) catch {
            finishPrepWorkerError(app, pending, .sync_failed);
            return;
        };
    }
    const typed: frame.TypedRequest = if (pending.mode == .reaction_capture) blk: {
        var point: win.POINT = undefined;
        if (win.GetPhysicalCursorPos(&point) == 0) {
            finishPreparation(app, .unavailable);
            return;
        }
        break :blk .{
            .hwnd = pending.target,
            .video = pending.video,
            .page = .{ .token = pending.page },
            .op = .{ .reaction_capture = .{ .x = point.x, .y = point.y } },
        };
    } else .{
        .hwnd = pending.target,
        .video = pending.video,
        .page = .{ .token = pending.page },
        .op = .reaction_check,
    };
    app_state.submitTyped(app, typed, .{ .reaction_prepare = .{ .generation = pending.generation } }) catch {
        finishPrepWorkerError(app, pending, .unavailable);
    };
}

pub fn startReactionSend(app: *App, generation: ReactionGen) void {
    const sending = app.reactions.sendingPtr() orelse return;
    const job = &sending.job;
    app_state.ensureRegistrationsSynced(app) catch {
        finishReactionWorkerError(app, job, .sync_failed);
        return;
    };
    if (job.stop_requested) {
        _ = job.acknowledge(false);
        finishReaction(app, .stopped);
        return;
    }
    if (!reactionTargetCurrent(app, sending)) {
        _ = job.acknowledge(false);
        finishReaction(app, .wrong_window);
        return;
    }
    const kind = if (job.kind == 6) app.reactions.nextRandomReactionKind() else job.kind;
    job.markSendStart(sending.clock.read());
    app_state.submitTyped(
        app,
        .{
            .hwnd = job.target,
            .video = job.video,
            .page = .{ .token = job.page },
            .op = .{ .reaction_send = .{ .reaction = kind } },
        },
        .{ .reaction_send = .{ .generation = generation } },
    ) catch |failure| {
        const err = WorkerErrorInfo.fromSubmitError(.reaction_send, failure);
        finishReactionWorkerError(app, job, err.reason());
    };
}

pub fn handleReactionContextDone(app: *App, job: ReactionContextJob, outcome: app_state.ValidatedOutcome) void {
    const response = switch (outcome) {
        .reply => |r| r,
        .failed => {
            publishContextWorkerError(app, job.origin);
            return;
        },
    };
    if (!job.origin.isCurrent(app)) return;
    if (app.foregroundWindow() != job.origin.foreground) {
        publishReactionResult(app, job.origin.target, .wrong_window, null);
        return;
    }
    if (!response.isState(.ok)) {
        publishReactionResult(app, job.origin.target, feedback.reasonFromFrameState(response.stateKind()), null);
        return;
    }
    const tokens = app_state.parseBrowserContextTokens(response) catch {
        publishReactionResult(app, job.origin.target, .unavailable, null);
        return;
    };
    switch (job.purpose) {
        .start => |options| launchPaletteReaction(app, job.origin, tokens.video, tokens.page, options),
        .prepare => |mode| launchPreparation(app, job.origin, tokens.video, tokens.page, mode),
    }
}

pub fn handleReactionPrepareDone(app: *App, job: ReactionPrepareJob, outcome: app_state.ValidatedOutcome) void {
    const pending = app.reactions.copyPreparation() orelse return;
    if (pending.generation != job.generation) return;
    const reply = switch (outcome) {
        .reply => |r| r,
        .failed => |err| {
            const reason: feedback.Reason = if (err.cause == error.WorkerRegistrationSyncFailed) .sync_failed else .unavailable;
            finishPrepWorkerError(app, pending, reason);
            return;
        },
    };
    if (!preparationCurrent(app, pending)) return;
    if (Preparation.retriesState(pending.mode, reply.stateKind())) {
        _ = updateReactionProgress(app, "登録を待っています。♡のメニューを開き、マウスをメニューに重ねてください。", .running);
        if (schedulePreparation(app, pending, 1000)) {
            if (app.reactions.preparationPtr()) |current| current.due = win.GetTickCount64() + 1000;
        }
        return;
    }
    if (!app.foreground(pending.target)) {
        finishPreparation(app, .wrong_window);
        return;
    }
    if (pending.mode == .reaction_capture and reply.isState(.captured)) {
        const captured = reply.capturedRegistration() orelse {
            finishPreparation(app, .save_failed);
            return;
        };
        app.db.saveStructuredRegistration(&app.snapshot, captured) catch {
            finishPreparation(app, .save_failed);
            return;
        };
        app.refreshRegistrationStatus();
        const synced = if (app_state.syncRegistrationsToWorker(app)) |_| true else |_| false;
        finishPreparation(app, if (synced) .saved else .saved_sync_failed);
    } else {
        finishPreparation(app, feedback.reasonFromFrameState(reply.stateKind()));
    }
}

pub fn handleReactionSendDone(app: *App, state: ReactionSendJob, outcome: app_state.ValidatedOutcome) void {
    const sending = app.reactions.sendingPtr() orelse return;
    const job = &sending.job;
    const reply = switch (outcome) {
        .reply => |r| r,
        .failed => |err| {
            finishReactionWorkerError(app, job, switch (err.cause) {
                error.Stopped => .stopped,
                error.TargetChanged => .wrong_window,
                error.WorkerRegistrationSyncFailed => if (job.stop_requested) .stopped else .sync_failed,
                else => err.reason(),
            });
            return;
        },
    };
    const operated = reply.isState(.operated);
    if (sending.shortcut_ticket) |ticket| {
        if (!app.queue.accepts(ticket.command, job.target)) job.stop();
    }
    if (!job.acknowledge(operated)) {
        const reason: feedback.Reason = if (!operated)
            feedback.reasonFromFrameState(reply.stateKind())
        else if (job.stop_requested)
            .stopped
        else
            .completed;
        finishReaction(app, reason);
        return;
    }
    const observed_at = win.GetTickCount64();
    if (observed_at -| app.reactions.render_at >= 100 or job.remainingMs(sending.clock.read()) >= 100)
        _ = showReactionCounts(app, "リアクションを実行中です。", job.*, .running);
    if (!app.reactions.isSending()) return;
    if (app.reactions.generation != state.generation) {
        finishReaction(app, .stopped);
        return;
    }
    const live_sending = app.reactions.sendingPtr().?;
    const wait_ns = live_sending.job.remainingNs(live_sending.clock.read());
    if (!scheduleReactionAdvanceNs(app, state.generation, wait_ns))
        finishReaction(app, .unavailable);
}
