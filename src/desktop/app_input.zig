//! Desktop shortcut execution and palette text-insertion worker job workflows.
const std = @import("std");
const spec_constants = @import("spec_constants");
const windows = @import("desktop_win");
const win = windows.api;
const storage = @import("storage");
const input = @import("input.zig");
const operations = @import("operations.zig");
const feedback = @import("reaction_progress.zig");
const transport = @import("worker_host.zig");
const interaction = @import("desktop_core").interaction_state;
const frame = transport.protocol;
const messages = @import("messages.zig");
const app_state = @import("app_state.zig");
const app_ui = @import("app_ui.zig");
const app_reaction = @import("app_reaction.zig");
const App = app_state.App;

const ShortcutJob = app_state.ShortcutJob;
const PaletteInsertJob = app_state.PaletteInsertJob;
const WorkerErrorInfo = app_state.WorkerErrorInfo;

const PaletteInsertFailure = union(enum) {
    notice: []const u8,
    worker: WorkerErrorInfo,
    local: anyerror,

    fn message(self: PaletteInsertFailure) []const u8 {
        return switch (self) {
            .notice => |text| text,
            .worker => |err| messages.stateNotice(feedback.reasonToFrameState(err.reason())),
            .local => |failure| switch (failure) {
                error.ProfileChanged => "配信者が変わりました。弾幕を選び直してください。",
                error.TargetChanged, error.ForegroundChanged => messages.stateNotice(.changed),
                error.VideoUnavailable => messages.stateNotice(.unavailable),
                else => messages.stateNotice(.unknown),
            },
        };
    }
};

/// Presents a palette-insert failure by re-showing the palette only when `Policy.canRevealPaletteAfterInsert`
/// permits it and the target/palette is still foreground. Returns `true` if the failure was shown in the palette.
fn reportPaletteFailure(app: *App, context: app_state.QueueTarget, failure: PaletteInsertFailure) bool {
    return reportPaletteFailureWithRefresh(app, context, failure, true);
}

fn reportPaletteFailureWithRefresh(app: *App, context: app_state.QueueTarget, failure: PaletteInsertFailure, do_refresh: bool) bool {
    if (!interaction.Policy.canRevealPaletteAfterInsert(app.interactionState())) return false;
    if (app.paletteContextCurrent(context) and (app.foreground(windows.number(context.target)) or
        app.foreground(windows.number(app.ui.palette.window))))
    {
        if (do_refresh) app.refreshPalette();
        app.ui.palette.inputFailure(failure.message());
        app.ui.palette.show();
        return true;
    }
    return false;
}

pub fn insertFromPalette(app: *App, index: usize) void {
    const snap = app.interactionState();
    if (!interaction.Policy.canStartPaletteInsert(snap) or !app.ui.palette.canInsert()) return;
    const context = app.paletteContext();
    startPaletteInsert(app, index, context);
}

fn submitShortcutStep(
    app: *App,
    owned_job: *?ShortcutJob,
    step: app_state.ShortcutStep,
    typed: frame.TypedRequest,
    input_target: ?usize,
) void {
    var moved = owned_job.*.?.take();
    owned_job.* = null;
    moved.step = step;
    app_state.submitTypedWithInputTarget(app, typed, input_target, .{ .shortcut = moved }) catch |failure| {
        owned_job.* = moved;
        finishShortcutError(app, &owned_job.*.?, WorkerErrorInfo.fromSubmitError(typed.mode(), failure));
    };
}

pub fn startShortcut(app: *App, ticket: *operations.QueueTicket) void {
    const command = ticket.command;
    const target = command.event.window;
    const known_video = app.queue.video;
    const known_page = app.queue.page;
    const page_arg: frame.PageTarget = if (known_page) |known| .{ .token = known } else .bind;
    var owned_job: ?ShortcutJob = .{
        .ticket = ticket.take(),
        .video = known_video,
        .page_token = known_page,
    };
    defer if (owned_job) |*j| j.deinit();
    const job = &owned_job.?;
    switch (command.event.action) {
        .reaction => submitShortcutStep(app, &owned_job, .browser_context, .{ .hwnd = target, .page = page_arg, .op = .browser_context }, null),
        .chat_focus => {
            app.queue.focus.len = 0;
            submitShortcutStep(app, &owned_job, .page_focus, .{ .hwnd = target, .video = known_video, .page = page_arg, .op = .chat_focus }, null);
        },
        .chat_clear => {
            app.queue.focus.len = 0;
            submitShortcutCommit(app, &owned_job, .chat_focus_and_clear, null, false);
        },
        .chat_send => {
            submitShortcutCommit(app, &owned_job, .verify_and_enter, null, true);
        },
        .reactions_show => submitShortcutStep(app, &owned_job, .page_hover, .{ .hwnd = target, .video = known_video, .page = page_arg, .op = .reactions_show }, null),
        .profile1, .profile2, .shared1, .shared2 => {
            const source = command.slot orelse return finishShortcut(app, job, false);
            if (!source.scope.current(app.snapshot.data.preferences)) return finishShortcut(app, job, false);
            switch (source.scope) {
                .shared => advanceShortcutSlotWithProfile(app, &owned_job, ""),
                .manual => |id| {
                    if (id.len == 0) return finishShortcut(app, job, false);
                    advanceShortcutSlotWithProfile(app, &owned_job, id);
                },
                .automatic => submitShortcutStep(app, &owned_job, .slot_resolve, .{ .hwnd = target, .video = known_video, .page = page_arg, .op = .resolve }, null),
            }
        },
        .palette, .stop => unreachable,
    }
}

pub fn paletteInsertStillValid(app: *App, owner: app_state.QueueTarget, hwnd: usize, plan: *const operations.InputPlan) bool {
    return interaction.Policy.canStartPaletteInsert(app.interactionState()) and
        app.paletteContextCurrent(owner) and
        app.foreground(hwnd) and
        plan.currentSnapshot(&app.snapshot, app.input_settings_revision);
}

pub fn startPaletteInsert(app: *App, index: usize, owner: app_state.QueueTarget) void {
    const row = app.ui.palette.rowAt(index) orelse {
        app.ui.palette.inputFailure("");
        return;
    };
    const target = owner.target;
    if (input.browser(target) == null) return app.ui.palette.inputFailure(messages.stateNotice(.unavailable));
    app.ui.palette.inputFailure("");
    var owned_plan: ?operations.InputPlan = operations.InputPlan.captureSnapshot(&app.snapshot, app.input_settings_revision, row.profile_id, row.item) catch |failure| {
        _ = reportPaletteFailure(app, owner, .{ .local = failure });
        return;
    };
    defer if (owned_plan) |*p| p.deinit();
    const auto_profile = owned_plan.?.scope.len != 0 and app.snapshot.data.preferences.auto_mode;
    const hwnd = windows.number(target);
    const handed_off = app.handoffForeground(target);
    if (!handed_off) {
        if (!reportPaletteFailure(app, owner, .{ .local = error.ForegroundChanged })) {
            app.reportState(.changed);
        }
        return;
    }
    // Re-validate after the 200ms MsgWait foreground handoff in case quit, Esc stop,
    // snapshot mutation, or another worker/shortcut arrived synchronously during wait.
    if (!paletteInsertStillValid(app, owner, hwnd, &owned_plan.?)) {
        if (!app.isQuitting() and !reportPaletteFailure(app, owner, .{ .local = error.ForegroundChanged })) {
            app.reportState(.changed);
        }
        return;
    }
    var owned_job: ?PaletteInsertJob = .{
        .owner = owner,
        .plan = owned_plan.?.take(),
        .auto_profile = auto_profile,
        .profile_confirmed = !auto_profile,
    };
    owned_plan = null;
    defer if (owned_job) |*j| j.deinit();
    const moved = owned_job.?.take();
    owned_job = null;
    const expected_channel = if (auto_profile) moved.plan.channel else "";
    submitVerifyAndInsertWithChannel(app, hwnd, null, .bind, moved.plan.text, expected_channel, .{ .palette_insert = moved }) catch |failure| {
        owned_job = moved;
        finishPaletteInsert(app, &owned_job.?, .{ .worker = WorkerErrorInfo.fromSubmitError(.verify_and_insert, failure) }, true);
    };
}

pub fn submitVerifyAndInsertWithChannel(
    app: *App,
    hwnd: usize,
    video: ?frame.VideoId,
    page: frame.PageTarget,
    text: []const u8,
    expected_channel: []const u8,
    state: app_state.JobState,
) !void {
    try app_state.submitTypedWithInputTarget(
        app,
        .{
            .hwnd = hwnd,
            .video = video,
            .page = page,
            .op = .{ .verify_and_insert = .{
                .focus_token = null,
                .text = text,
                .expected_channel = expected_channel,
            } },
        },
        hwnd,
        state,
    );
}

fn finishShortcut(app: *App, job: *ShortcutJob, success: bool) void {
    const command = job.command();
    if (command.event.action == .reaction and app.reactions.activity == .starting) {
        app.reactions.clearActivity();
    }
    job.ticket.finish(success);
}

fn finishShortcutError(app: *App, job: *ShortcutJob, err: WorkerErrorInfo) void {
    const command = job.command();
    const superseded = app_state.shortcutSuperseded(app, command.generation);
    const page_state: ?frame.State = if (!superseded)
        (if (err.cause == error.ForegroundChanged)
            .cancelled
        else if (err.cause == error.PageProofMissing)
            .changed
        else
            err.state)
    else
        null;
    const quick = command.event.action == .reaction;
    if (quick) {
        if (!app.isQuitting() and app.quickReactionStarting()) {
            _ = app_reaction.failReactionStart(app, &job.ticket, err.reason());
        }
    } else if (!superseded) {
        app.reportText(err.shortcutNotice(command.slot != null, page_state));
    }
    finishShortcut(app, job, false);
}

fn rejectShortcut(app: *App, job: *ShortcutJob, state: frame.State) void {
    _ = app_state.rejectPage(app, state);
    finishShortcut(app, job, false);
}

fn submitShortcutCommit(app: *App, owned_job: *?ShortcutJob, mode: app_state.ShortcutCommitMode, text: ?[]const u8, include_focus_token: bool) void {
    const job = &owned_job.*.?;
    const target_hwnd = job.command().event.window;
    var focus_buffer: [64]u8 = undefined;
    const focus: ?frame.FocusToken = if (include_focus_token) frame.pageToken(app.queue.focus.take(&focus_buffer)) else null;
    const typed: frame.TypedRequest = .{
        .hwnd = target_hwnd,
        .video = job.video,
        .page = if (job.page_token) |p| .{ .token = p } else .bind,
        .op = switch (mode) {
            .verify_and_insert => .{ .verify_and_insert = .{ .focus_token = focus, .text = text orelse "" } },
            .verify_and_enter => .{ .verify_and_enter = .{ .focus_token = focus } },
            .chat_focus_and_clear => .chat_focus_and_clear,
        },
    };
    submitShortcutStep(app, owned_job, .{ .commit_input = mode }, typed, target_hwnd);
}

fn bindShortcutReplyContext(job: *ShortcutJob, reply: *const transport.Reply) ?feedback.Reason {
    const tokens = app_state.parseBrowserContextTokens(reply) catch return .unavailable;
    if (job.video) |expected| {
        if (!std.mem.eql(u8, &expected, &tokens.video)) return .changed;
    } else {
        if (!job.ticket.bindVideo(tokens.video)) return .changed;
        job.video = tokens.video;
    }
    if (job.page_token) |expected| {
        if (!std.mem.eql(u8, &expected, &tokens.page)) return .changed;
    } else {
        if (!job.ticket.bindPage(tokens.page)) return .changed;
        job.page_token = tokens.page;
    }
    return null;
}

fn advanceShortcutSlotWithProfile(app: *App, owned_job: *?ShortcutJob, profile_id: []const u8) void {
    const next = &owned_job.*.?;
    const command = next.command();
    const source = command.slot orelse return finishShortcut(app, next, false);
    const action = command.event.action;
    const slot_number: u8 = if (action == .profile1 or action == .shared1) 1 else 2;
    const items = source.library.itemsFor(profile_id) catch return rejectShortcut(app, next, .changed);
    const item = blk: {
        const idx = storage.findItemSlot(items, slot_number) orelse {
            app.reportText("このキーに弾幕が割り当てられていません。");
            return finishShortcut(app, next, false);
        };
        break :blk items[idx];
    };
    const prefs = app.snapshot.data.preferences;
    if (profile_id.len != 0) {
        const cur_profile = app.snapshot.data.findProfile(profile_id) orelse return rejectShortcut(app, next, .changed);
        if (source.library.findProfile(profile_id)) |leased_profile| {
            if (!std.mem.eql(u8, leased_profile.channel, cur_profile.channel)) return rejectShortcut(app, next, .changed);
        }
        if (!prefs.auto_mode and !std.mem.eql(u8, profile_id, prefs.input_profile_id)) return rejectShortcut(app, next, .changed);
    }
    if (!source.library.matches(&app.snapshot)) {
        const cur_items = app.snapshot.data.itemsFor(profile_id) catch return rejectShortcut(app, next, .changed);
        const cur_idx = storage.findItemSlot(cur_items, slot_number) orelse return rejectShortcut(app, next, .changed);
        const cur_item = cur_items[cur_idx];
        if (!std.mem.eql(u8, cur_item.id, item.id) or !std.mem.eql(u8, cur_item.text, item.text))
            return rejectShortcut(app, next, .changed);
    }
    submitShortcutCommit(app, owned_job, .verify_and_insert, item.text, true);
}

pub fn handleShortcutDone(app: *App, job: *ShortcutJob, outcome: app_state.ValidatedOutcome) void {
    const command = job.command();
    const target = command.event.window;
    const action = command.event.action;

    if (job.step == .slot_resolve) {
        const source = command.slot orelse return finishShortcut(app, job, false);
        if (!app.commandCurrent(command) or !source.scope.current(app.snapshot.data.preferences)) {
            return finishShortcut(app, job, false);
        }
        switch (outcome.classifyResolve()) {
            .stale => |state| return rejectShortcut(app, job, state),
            .failed => |fail| {
                if (fail.worker_error) |err| {
                    if (err.cause != error.WorkerTimeout) {
                        return finishShortcutError(app, job, err);
                    }
                }
                app.reportText(fail.notice);
                return finishShortcut(app, job, false);
            },
            .ok => |resolved| {
                const reply = resolved.reply;
                if (!app_state.pageReplySucceeded(app, reply, job.video, .ok)) return finishShortcut(app, job, false);
                if (bindShortcutReplyContext(job, reply) != null) return rejectShortcut(app, job, .changed);
                const detected = app_ui.selectDetectedProfile(app, resolved.channel, .immediate);
                const entry = detected.profile orelse {
                    app.reportText("配信者が未連携です。「配信者…」からチャンネルを連携できます。");
                    return finishShortcut(app, job, false);
                };
                if (!app.commandCurrent(command) or !source.scope.current(app.snapshot.data.preferences))
                    return finishShortcut(app, job, false);
                const data = app.snapshot.data;
                const selected = data.findProfile(app.effectiveProfileId()) orelse return rejectShortcut(app, job, .changed);
                if (!std.mem.eql(u8, selected.id, entry.id) or !std.mem.eql(u8, selected.channel, resolved.channel))
                    return rejectShortcut(app, job, .changed);
                var next_slot_job: ?ShortcutJob = job.take();
                defer if (next_slot_job) |*j| j.deinit();
                advanceShortcutSlotWithProfile(app, &next_slot_job, selected.id);
                return;
            },
        }
    }

    const reply = switch (outcome) {
        .reply => |r| r,
        .failed => |err| return finishShortcutError(app, job, err),
    };

    switch (job.step) {
        .browser_context => {
            std.debug.assert(action == .reaction);
            if (!app_reaction.checkCommandTarget(app, &job.ticket)) return finishShortcut(app, job, false);
            if (!reply.isState(.ok)) {
                _ = app_reaction.failReactionStart(app, &job.ticket, feedback.reasonFromFrameState(reply.stateKind()));
                return finishShortcut(app, job, false);
            }
            if (bindShortcutReplyContext(job, reply)) |reason| {
                _ = app_reaction.failReactionStart(app, &job.ticket, reason);
                return finishShortcut(app, job, false);
            }
            const prefs = app.snapshot.data.preferences;
            const started = app_reaction.startReaction(app, .{
                .target = target,
                .video = job.video.?,
                .page = job.page_token.?,
                .kind = prefs.reaction_kind,
                .count = prefs.reaction_count,
                .interval = prefs.reaction_interval_ms,
            }, &job.ticket, 0);
            return finishShortcut(app, job, started);
        },
        .page_focus => {
            if (!app_state.pageCommandCurrent(app, command) or !app_state.pageReplySucceeded(app, reply, job.video, .focused))
                return finishShortcut(app, job, false);
            if (bindShortcutReplyContext(job, reply) != null) return rejectShortcut(app, job, .changed);
            const focus_tok = reply.focusToken() orelse return rejectShortcut(app, job, .focus_failed);
            if (!app.queue.focus.save(&focus_tok)) return rejectShortcut(app, job, .focus_failed);
            app.reportText("チャット欄へ移動しました。");
            return finishShortcut(app, job, true);
        },
        .page_hover => {
            if (!app_state.pageCommandCurrent(app, command) or !app_state.pageReplySucceeded(app, reply, job.video, .hovered))
                return finishShortcut(app, job, false);
            if (bindShortcutReplyContext(job, reply) != null) return rejectShortcut(app, job, .changed);
            app.reportText("表示用UIへマウスを移動しました（表示は未確認）。");
            return finishShortcut(app, job, true);
        },
        .slot_resolve => unreachable,
        .commit_input => |commit_mode| {
            if (app_state.shortcutSuperseded(app, command.generation)) return finishShortcut(app, job, false);
            const success_state = commit_mode.outcomeState();
            const reply_outcome: frame.State = if (reply.isState(success_state)) blk: {
                if (bindShortcutReplyContext(job, reply) == null) break :blk success_state;
                return finishShortcutError(app, job, WorkerErrorInfo.inputOutcomeUnknown(commit_mode.workerMode()));
            } else switch (reply.stateKind()) {
                .changed, .cancelled, .wrong_input, .invalid_text, .unavailable, .chat_missing, .chat_ambiguous, .focus_failed, .wrong_window => |s| s,
                else => .unknown,
            };
            if (reply_outcome != success_state) return rejectShortcut(app, job, reply_outcome);
            app.reportText(commit_mode.successNotice());
            return finishShortcut(app, job, true);
        },
    }
}

fn finishPaletteInsert(app: *App, job: *PaletteInsertJob, failure_opt: ?PaletteInsertFailure, refresh_on_reveal: bool) void {
    const owner = job.owner;
    const unconfirmed = !job.profile_confirmed;
    var refreshed = false;
    if (unconfirmed and app.detected_profile_active and owner.matchesTarget(app)) {
        app.setDetectedProfileActive(false);
        if (!app.isQuitting()) {
            app.refreshSavedPalette();
            refreshed = true;
        }
    }
    if (failure_opt) |failure| {
        const revealed = reportPaletteFailureWithRefresh(app, owner, failure, refresh_on_reveal and !refreshed);
        if (!revealed and refresh_on_reveal and !refreshed and !app.isQuitting()) {
            app.refreshSavedPalette();
        }
    }
}

pub fn handlePaletteInsertDone(app: *App, job: *PaletteInsertJob, outcome: app_state.ValidatedOutcome) void {
    const reply = switch (outcome) {
        .reply => |r| r,
        .failed => |err| return finishPaletteInsert(app, job, .{ .worker = err }, true),
    };
    if (reply.isState(.inserted)) {
        if (operations.videoId(reply.video()) == null) {
            return finishPaletteInsert(app, job, .{ .worker = WorkerErrorInfo.inputOutcomeUnknown(.verify_and_insert) }, true);
        }
        job.profile_confirmed = true;
        return finishPaletteInsert(app, job, null, false);
    }
    if (job.auto_profile) {
        if (job.owner.matchesTarget(app) and reply.isState(.changed) and reply.channel().len != 0) {
            _ = app_ui.selectDetectedProfile(app, reply.channel(), .deferred);
            job.profile_confirmed = true;
            return finishPaletteInsert(app, job, .{ .local = error.ProfileChanged }, true);
        }
        if (reply.resolveFailureKind()) |kind| {
            return finishPaletteInsert(app, job, .{ .notice = messages.resolveFailureMessage(kind) }, true);
        }
    }
    const reply_outcome: frame.State = switch (reply.stateKind()) {
        .changed, .cancelled, .wrong_input, .invalid_text, .unavailable, .chat_missing, .chat_ambiguous, .focus_failed, .wrong_window => |s| s,
        else => .unknown,
    };
    const reveal: ?PaletteInsertFailure = if (job.plan.currentSnapshot(&app.snapshot, app.input_settings_revision))
        .{ .notice = messages.stateNotice(reply_outcome) }
    else
        null;
    finishPaletteInsert(app, job, reveal, false);
}
