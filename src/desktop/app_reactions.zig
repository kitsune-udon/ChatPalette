//! Level 2 desktop reaction state transitions and UI progress/button updates.
//! Imports only app_state, app_settings, and leaf modules — never app_jobs or main.
const std = @import("std");
const spec_constants = @import("spec_constants");
const windows = @import("desktop_win");
const win = windows.api;
const operations = @import("operations.zig");
const feedback = @import("reaction_progress.zig");
const reaction_registration = @import("reaction_registration.zig");
const Preparation = reaction_registration.Preparation;
const transport = @import("worker_client");
const view = @import("palette.zig");
const diagnostic = @import("diagnostics.zig");
const interaction = @import("interaction_state.zig");
const app_state = @import("app_state.zig");
const app_settings = @import("app_settings.zig");
const App = app_state.App;

pub const advance_reaction_message = windows.app_msg.advance_reaction;
pub const timer_reaction_feedback = app_state.timer_reaction_feedback;
const summary_capacity = app_state.summary_capacity;

pub const ProgressUpdate = app_state.ProgressUpdate;
pub const Origin = app_state.ReactionOrigin;

pub fn checkCommandTarget(app: *App, ticket: *operations.QueueTicket) bool {
    const command = ticket.command;
    if (app.commandCurrent(command)) return true;
    if (command.event.action == .reaction and app.shortcutAllowed(.reaction) and !app.isQuitting() and
        app.queue.active and command.generation == app.queue.generation)
        return failReactionStart(app, ticket, .wrong_window, "");
    return false;
}

pub fn failReactionStart(app: *App, ticket: ?*operations.QueueTicket, reason: feedback.Reason, detail: []const u8) bool {
    const revision = app.reactions.revision;
    const meta = app.reactions.takeStarting();
    if (ticket) |t| {
        t.finish(false);
    } else if (app.active_job) |*active| {
        if (active.state == .shortcut and active.state.shortcut.command().event.action == .reaction) {
            active.state.shortcut.ticket.finish(false);
        }
    }
    updateReactionButtons(app);
    if (app.reactions.revision == revision)
        showReactionResult(app, if (meta) |starting| @ptrFromInt(starting.window) else null, feedback.Result.quickStart(reason, detail));
    return false;
}

fn reactionSetupFailed(app: *App, job: operations.Reaction, shortcut_ticket: ?*operations.QueueTicket, detail: []const u8) bool {
    if (job.shortcut != null) return failReactionStart(app, shortcut_ticket, .unavailable, detail);
    publishReactionResult(app, @ptrFromInt(job.target), .unavailable, null, detail);
    return false;
}

pub fn startReaction(app: *App, job: operations.Reaction, shortcut_ticket: ?*operations.QueueTicket, delay: u32) bool {
    if (app.reactions.isSending() or app.isQuitting() or job.count == 0) return false;
    const before_open = app.reactions.generation;
    const revision = app.reactions.revision;
    const clock = std.time.Timer.start() catch |failure| return reactionSetupFailed(app, job, shortcut_ticket, @errorName(failure));
    const anchor: win.HWND = @ptrFromInt(job.target);
    openReactionProgress(app, anchor) catch |failure| {
        if (app.reactions.generation != before_open or (job.shortcut == null and app.reactions.revision != revision)) return false;
        if (shortcut_ticket) |t| if (!checkCommandTarget(app, t)) return false;
        return reactionSetupFailed(app, job, shortcut_ticket, @errorName(failure));
    };
    if (app.reactions.generation != before_open or (job.shortcut == null and app.reactions.revision != revision)) return false;
    if (shortcut_ticket) |t| if (!checkCommandTarget(app, t)) return false;
    const generation = before_open +% 1;
    app.reactions.generation = generation;
    app.reactions.revision +%= 1;
    var active_job = job;
    active_job.due_ns = @as(u64, delay) * std.time.ns_per_ms;
    app.reactions.activity = .{ .sending = .{
        .job = active_job,
        .clock = clock,
        .shortcut_ticket = if (shortcut_ticket) |t| t.take() else null,
    } };
    app.reactions.starting_reaction = true;
    defer app.reactions.starting_reaction = false;
    if (app.queue.target == job.target) {
        _ = app.queue.bindVideo(job.video);
        _ = app.queue.bindPage(job.page);
    }
    updateReactionButtons(app);
    // EnableWindow can dispatch a stop before control returns here.
    if (app.reactions.generation != generation or !app.reactions.isSending()) return true;
    const text_updated = if (delay == 0)
        showReactionCountsChecked(app, "標準設定で実行します。", job, .running)
    else
        showReactionCountdownChecked(app, job, delay);
    if (app.isQuitting() or app.reactions.generation != generation or !app.reactions.isSending()) return true;
    const shown = text_updated and app.ui.reaction_progress.showChecked();
    if (app.isQuitting() or app.reactions.generation != generation or !app.reactions.isSending()) return true;
    if (!shown) {
        finishReaction(app, .unavailable, "ShowReactionProgress");
        return true;
    }
    if (!scheduleReactionAdvance(app, generation, @min(delay, 1000))) {
        finishReaction(app, .unavailable, "リアクションのタイマーを開始できませんでした。");
    }
    return true;
}

fn reactionButtonsActive(app: *const App) bool {
    return app.reactionButtonsActive();
}

pub fn updateReactionButtons(app: *App) void {
    if (app.reactions.updating_buttons) return;
    app.reactions.updating_buttons = true;
    defer app.reactions.updating_buttons = false;
    while (true) {
        const active = reactionButtonsActive(app);
        const snap = app.interactionState(false);
        const can_edit = interaction.Policy.canEdit(snap);
        const palette_allowed = interaction.Policy.paletteOperationsAllowed(snap);
        app.ui.palette.operationButtons(palette_allowed, active);
        if (app.ui.manager.window != null and win.IsWindowVisible(app.ui.manager.window) != 0)
            app.ui.manager.updateActionsFor(can_edit);
        const after = app.interactionState(false);
        if (active == reactionButtonsActive(app) and
            can_edit == interaction.Policy.canEdit(after) and
            palette_allowed == interaction.Policy.paletteOperationsAllowed(after)) return;
    }
}

pub fn syncOperationButtons(app: *App) void {
    const snap = app.interactionState(false);
    const allowed = interaction.Policy.paletteOperationsAllowed(snap);
    const active = reactionButtonsActive(app);
    const can_edit = interaction.Policy.canEdit(snap);
    const manager_visible = app.ui.manager.window != null and win.IsWindowVisible(app.ui.manager.window) != 0;
    const manager_out_of_sync = manager_visible and app.ui.manager.last_applied_edit_allowed != can_edit;
    if (app.ui.palette.operations_allowed != allowed or app.ui.palette.stop_active != active or manager_out_of_sync)
        updateReactionButtons(app);
}

/// Syncs only Palette operation buttons without re-entering `Management.updateActionsFor`
/// (called from `Management.editAllowed()` right before `Management` updates its own actions).
pub fn syncPaletteButtonsOnly(app: *App) void {
    if (app.reactions.updating_buttons) return;
    const allowed = app.paletteOperationsAllowed();
    const active = reactionButtonsActive(app);
    if (app.ui.palette.operations_allowed != allowed or app.ui.palette.stop_active != active) {
        app.ui.palette.operationButtons(allowed, active);
    }
}

pub fn scheduleReactionAdvance(app: *App, generation: u64, wait_ms: u32) bool {
    return scheduleReactionAdvanceNs(app, generation, @as(u64, wait_ms) * std.time.ns_per_ms);
}

pub fn scheduleReactionAdvanceNs(app: *App, generation: u64, wait_ns: u64) bool {
    if (wait_ns != 0) return app.reactions.timer.armNs(app.window, .send, wait_ns);
    app.reactions.timer.cancel(app.window);
    if (app.isSessionEnded()) return false;
    return app.events.push(app.window, .{ .advance_reaction = generation });
}

pub fn openReactionProgress(app: *App, anchor: win.HWND) !void {
    try app.ui.reaction_progress.openWithSink(app.window, app.eventSink(), anchor);
    app.reactions.hide_at = null;
    _ = win.KillTimer(app.window, timer_reaction_feedback);
}

/// Pure UI progress renderer: updates Palette status + overlay text without implicit timer side effects.
pub fn updateReactionProgress(app: *App, message: []const u8, phase: feedback.Phase) void {
    _ = updateReactionProgressChecked(app, message, phase);
}

fn updateReactionProgressChecked(app: *App, message: []const u8, phase: feedback.Phase) bool {
    var len = @min(message.len, summary_capacity);
    if (len < message.len) {
        while (len > 0 and (message[len] & 0xc0) == 0x80) len -= 1;
    }
    var update: ProgressUpdate = .{ .len = len, .phase = phase, .revision = app.reactions.revision };
    @memcpy(update.text[0..len], message[0..len]);
    app.reactions.pending_progress = update;
    // Win32 control updates are synchronous. A newer, nested update takes precedence.
    if (app.reactions.rendering_progress) return true;
    app.reactions.rendering_progress = true;
    defer app.reactions.rendering_progress = false;
    var last_ok = false;
    while (app.reactions.pending_progress) |current_update| {
        app.reactions.pending_progress = null;
        const terminal = current_update.phase == .finished;
        if (terminal and current_update.revision != app.reactions.revision) continue;
        const text = current_update.text[0..current_update.len];
        const status_updated = app.ui.palette.reactionStatus(text);
        if (app.reactions.pending_progress != null or (terminal and current_update.revision != app.reactions.revision)) continue;
        const overlay_updated = app.ui.reaction_progress.update(text, app.keyboard.tracker.bindings, current_update.phase);
        app.reactions.render_at = win.GetTickCount64();
        last_ok = status_updated and overlay_updated;
    }
    return last_ok;
}

fn reactionCounts(job: operations.Reaction) feedback.Counts {
    return .{ .completed = job.completed, .total = job.count, .mean_ms = job.meanStartIntervalMs() };
}

fn showReactionCountsChecked(app: *App, caption: []const u8, job: operations.Reaction, phase: feedback.Phase) bool {
    var counts: [120]u8 = undefined;
    var message: [360]u8 = undefined;
    const text = reactionCounts(job).text(&counts) catch "";
    return updateReactionProgressChecked(app, windows.fmtTruncate(&message, "{s}\r\n{s}", .{ caption, text }), phase);
}

pub fn showReactionCounts(app: *App, caption: []const u8, job: operations.Reaction, phase: feedback.Phase) void {
    _ = showReactionCountsChecked(app, caption, job, phase);
}

fn showReactionCountdownChecked(app: *App, job: operations.Reaction, remaining: u64) bool {
    var buffer: [180]u8 = undefined;
    const text = windows.fmtTruncate(&buffer, "今回の設定で{d}秒後に実行します。♡のメニューを開いてください。", .{(remaining + 999) / 1000});
    return showReactionCountsChecked(app, text, job, .running);
}

pub fn showReactionCountdown(app: *App, job: operations.Reaction, remaining: u64) void {
    _ = showReactionCountdownChecked(app, job, remaining);
}

pub fn publishReactionResult(app: *App, target: win.HWND, reason: feedback.Reason, counts: ?feedback.Counts, detail: []const u8) void {
    showReactionResult(app, target, feedback.Result.init(reason, counts, detail));
}

pub fn showReactionResult(app: *App, target: win.HWND, result: feedback.Result) void {
    app.reactions.revision +%= 1;
    const revision = app.reactions.revision;
    if (app.reactions.result) |previous| previous.deinit();
    app.reactions.result = result;
    if (app.isQuitting()) return;
    app.ui.reaction_progress.openWithSink(app.window, app.eventSink(), target) catch {};
    if (app.reactions.revision != revision) return;
    var summary: [summary_capacity]u8 = undefined;
    updateReactionProgress(app, result.summary(&summary), .finished);
    if (app.reactions.revision != revision or app.isQuitting() or app.reactions.isRunning() or app.ui.reaction_progress.window == null) return;
    app.reactions.hide_at = win.GetTickCount64() + spec_constants.reaction_finish_hide_ms;
    if (win.SetTimer(app.window, timer_reaction_feedback, spec_constants.reaction_finish_hide_ms, null) == 0) {
        app.ui.reaction_progress.hide();
        app.reactions.hide_at = null;
    } else app.ui.reaction_progress.show();
}

pub fn hideFinishedReaction(app: *App) void {
    const due = app.reactions.hide_at orelse return;
    const now = win.GetTickCount64();
    if (now < due) {
        _ = win.SetTimer(app.window, timer_reaction_feedback, @intCast(due - now), null);
        return;
    }
    app.reactions.hide_at = null;
    _ = win.KillTimer(app.window, timer_reaction_feedback);
    app.ui.reaction_progress.hide();
}

pub fn reactionOrigin(app: *const App) Origin {
    return .{ .target = app.target, .foreground = win.GetForegroundWindow(), .generation = app.reactions.generation, .revision = app.reactions.revision };
}

pub fn reactionContextCurrent(app: *const App, origin: Origin) bool {
    return !app.isQuitting() and app.target == origin.target and app.reactions.generation == origin.generation and
        app.reactions.revision == origin.revision;
}

pub fn saveReactionDefaults(app: *App, options: view.ReactionOptions) !void {
    var prefs = app.snapshot.data.preferences;
    if (prefs.reaction_kind == options.kind and prefs.reaction_count == options.count and
        prefs.reaction_interval_ms == options.interval) return;
    prefs.reaction_kind = options.kind;
    prefs.reaction_count = options.count;
    prefs.reaction_interval_ms = options.interval;
    try app_settings.writePreferences(app, prefs);
}

pub fn launchPaletteReaction(app: *App, origin: Origin, video: operations.VideoId, page_proof: operations.PageToken, options: view.ReactionOptions) void {
    const delay = spec_constants.reaction_start_countdown_ms;
    _ = win.ShowWindow(app.ui.palette.window, win.SW_HIDE);
    _ = win.SetForegroundWindow(origin.target);
    if (!reactionContextCurrent(app, origin)) return;
    _ = startReaction(app, .{
        .target = windows.number(origin.target),
        .video = video,
        .page = page_proof,
        .kind = options.kind,
        .count = options.count,
        .interval = options.interval,
    }, null, delay);
}

pub fn launchPreparation(app: *App, origin: Origin, video: operations.VideoId, page_proof: operations.PageToken, browser_name: []const u8, mode: transport.Mode) void {
    const target = windows.number(origin.target);
    _ = win.ShowWindow(app.ui.palette.window, win.SW_HIDE);
    if (app.ui.manager.window != null) _ = win.ShowWindow(app.ui.manager.window, win.SW_HIDE);
    _ = win.SetForegroundWindow(origin.target);
    if (!reactionContextCurrent(app, origin)) return;
    openReactionProgress(app, origin.target) catch |failure| {
        if (reactionContextCurrent(app, origin)) publishReactionResult(app, origin.target, .unavailable, null, @errorName(failure));
        return;
    };
    if (!reactionContextCurrent(app, origin)) return;
    const delay: u32 = if (mode == .reaction_capture) 1000 else @intCast(spec_constants.reaction_check_countdown_ms);
    app.reactions.generation +%= 1;
    app.reactions.revision +%= 1;
    const pending: Preparation = .{
        .mode = mode,
        .target = target,
        .video = video,
        .page = page_proof,
        .generation = app.reactions.generation,
        .due = win.GetTickCount64() + delay,
        .browser = diagnostic.Browser.fromName(browser_name),
    };
    app.reactions.activity = .{ .preparing = pending };
    app.reactions.starting_reaction = true;
    defer app.reactions.starting_reaction = false;
    if (app.queue.target == target) {
        _ = app.queue.bindVideo(video);
        _ = app.queue.bindPage(page_proof);
    }
    updateReactionButtons(app);
    if (!preparationCurrent(app, pending)) return;
    const text_updated = if (mode == .reaction_capture)
        updateReactionProgressChecked(app, "登録を待っています。♡のメニューを開き、マウスをメニューに重ねてください。", .running)
    else
        showPreparationCountdownChecked(app, delay);
    if (!preparationCurrent(app, pending)) return;
    const shown = text_updated and app.ui.reaction_progress.showChecked();
    if (!preparationCurrent(app, pending)) return;
    if (!shown) {
        finishPreparation(app, .unavailable, "ShowReactionProgress");
        return;
    }
    if (!app.reactions.timer.arm(app.window, .preparation, 1000)) {
        finishPreparation(app, .unavailable, "リアクションの登録・確認のタイマーを開始できませんでした。");
    }
}

pub fn preparationCurrent(app: *App, pending: Preparation) bool {
    return !app.isQuitting() and app.reactions.activity == .preparing and app.reactions.generation == pending.generation;
}

pub fn committedPreparationCurrent(app: *App, pending: Preparation) bool {
    const current = app.reactions.preparationPtr() orelse return false;
    return current.committed and current.generation == pending.generation;
}

pub fn finishCommittedPreparation(app: *App, pending: Preparation, sync_error: ?[]const u8) void {
    if (!committedPreparationCurrent(app, pending)) return;
    if (sync_error) |detail| {
        finishPreparation(app, .saved_sync_failed, detail);
    } else {
        finishPreparation(app, .saved, "");
    }
}

pub fn schedulePreparation(app: *App, pending: Preparation, wait: u32) bool {
    if (!preparationCurrent(app, pending)) return false;
    if (app.reactions.timer.arm(app.window, .preparation, wait)) return true;
    finishPreparation(app, .unavailable, "リアクションの準備タイマーを再開できませんでした。");
    return false;
}

fn showPreparationCountdownChecked(app: *App, remaining: u64) bool {
    var buffer: [180]u8 = undefined;
    const text = windows.fmtTruncate(&buffer, "{d}秒後に、送信せずに確認します。♡のメニューを開いてください。", .{(remaining + 999) / 1000});
    return updateReactionProgressChecked(app, text, .running);
}

pub fn showPreparationCountdown(app: *App, remaining: u64) void {
    _ = showPreparationCountdownChecked(app, remaining);
}

pub fn finishPreparation(app: *App, reason: feedback.Reason, detail: []const u8) void {
    const pending = app.reactions.takePreparation() orelse return;
    const revision = app.reactions.revision;
    app.reactions.timer.cancel(app.window);
    updateReactionButtons(app);
    // A committed registration still needs its confirmation even if another key is waiting.
    if (app.reactions.revision == revision and (pending.committed or !app.reactionQueued() or app.queue.target == pending.target)) {
        if (pending.mode == .reaction_capture) {
            if (app.diag.page) |*page_operation| page_operation.latest = false;
            app.diag.registration = .{
                .browser = pending.browser,
                .state = switch (reason) {
                    .saved => .registered,
                    .saved_sync_failed => .sync_failed,
                    .stopped => .cancelled,
                    else => reason.toDiagnosticState(),
                },
                .elapsed_ms = if (pending.started_at) |started| win.GetTickCount64() -| started else 0,
            };
        }
        publishReactionResult(app, @ptrFromInt(pending.target), reason, null, detail);
    }
    app.postDrain();
}

pub fn reactionTargetCurrent(app: *App, job: *const operations.Reaction) bool {
    if (job.stop_requested or !app.foreground(job.target)) return false;
    return if (job.shortcut) |command| app.queue.accepts(command, job.target) else true;
}

pub fn finishReaction(app: *App, reason: feedback.Reason, detail: []const u8) void {
    const sending = app.reactions.takeSending() orelse return;
    const job = sending.job;
    var shortcut_ticket = sending.shortcut_ticket;
    const revision = app.reactions.revision;
    const superseded = job.stop_requested or app.queue.target != job.target or
        if (job.shortcut) |command| command.generation != app.queue.generation else false;
    app.reactions.timer.cancel(app.window);
    if (shortcut_ticket) |*ticket| ticket.finish(job.succeeded());
    updateReactionButtons(app);
    // A replacement queued during the old request owns the next result and progress display.
    if (app.reactions.revision == revision and !(superseded and app.reactionQueued())) {
        var result = feedback.Result.init(reason, reactionCounts(job), detail);
        result.settings = .{ .kind = job.kind, .standard = job.shortcut != null };
        showReactionResult(app, @ptrFromInt(job.target), result);
    }
    app.postDrain();
}

pub fn stop(app: *App) void {
    defer syncOperationButtons(app);
    const stop_quick_start = !app.reactions.isRunning() and
        (app.quickReactionStarting() or app.reactionQueued());
    if (app.active_job) |*job| job.cancelInput();
    app.queue.cancel();
    app.reactions.generation +%= 1;
    switch (app.reactions.activity) {
        .preparing => |pending| {
            if (pending.committed) {
                if (!app.isQuitting()) updateReactionProgress(app, "登録は保存済みです。ワーカーへの反映を確認しています。", .stopping);
            } else finishPreparation(app, .stopped, "");
            return;
        },
        .sending => |*sending| {
            const job = &sending.job;
            job.stop();
            if (job.active_request) {
                if (!app.isQuitting()) showReactionCounts(app, "停止を受け付けました。", job.*, .stopping);
            } else finishReaction(app, .stopped, "");
            return;
        },
        .starting, .idle => {},
    }
    if (stop_quick_start) {
        _ = failReactionStart(app, null, .stopped, "");
    }
}
