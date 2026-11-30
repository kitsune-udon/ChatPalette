//! Level 4 desktop shortcut execution and palette text-insertion worker job handlers.
//! Imports app_state, app_settings, app_input, app_reactions, app_jobs_core, and leaf modules.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const input = @import("input.zig");
const operations = @import("operations.zig");
const feedback = @import("reaction_progress.zig");
const transport = @import("worker_client");
const diagnostic = @import("diagnostics.zig");
const interaction = @import("interaction_state.zig");
const messages = @import("app_messages.zig");
const frame = @import("worker_frame");
const app_state = @import("app_state.zig");
const app_settings = @import("app_settings.zig");
const app_input = @import("app_input.zig");
const app_reactions = @import("app_reactions.zig");
const core = @import("app_jobs_core.zig");
const App = app_state.App;

const allocator = app_state.allocator;
const InputLease = app_state.InputLease;
const ShortcutJob = app_state.ShortcutJob;
const PaletteInsertJob = app_state.PaletteInsertJob;

pub fn startShortcut(app: *App, ticket: *operations.QueueTicket, browser_name: []const u8) void {
    const command = ticket.command;
    const target = command.event.window;
    const known_video = app.queue.video;
    const known_page = app.queue.page;
    const page_arg: []const u8 = if (known_page) |*known| known else "bind";
    const video_arg: []const u8 = if (known_video) |*known| known else "";
    var job: ShortcutJob = .{
        .ticket = ticket.take(),
        .browser = diagnostic.Browser.fromName(browser_name),
        .video = known_video,
        .page_token = known_page,
    };
    switch (command.event.action) {
        .reaction => {
            job.step = .browser_context;
            core.submitTyped(app, .{ .browser_context = .{ .hwnd = target, .page = page_arg } }, .{ .shortcut = job }) catch |failure|
                finishShortcutError(app, &job, failure);
        },
        .chat_focus => {
            job.page_diag = .{ .started = win.GetTickCount64(), .stage = .focus };
            job.step = .page_focus;
            app.queue.focus.len = 0;
            core.submitTyped(app, .{ .chat_focus = .{ .hwnd = target, .video = video_arg, .page = page_arg } }, .{ .shortcut = job }) catch |failure|
                finishShortcutError(app, &job, failure);
        },
        .chat_clear => {
            job.page_diag = .{ .started = win.GetTickCount64(), .stage = .clear_keys };
            app.queue.focus.len = 0;
            submitShortcutCommit(app, job, .chat_focus_and_clear, null, false);
        },
        .chat_send => {
            job.page_diag = .{ .started = win.GetTickCount64(), .stage = .enter_key };
            submitShortcutCommit(app, job, .verify_and_enter, null, true);
        },
        .reactions_show => {
            job.page_diag = .{ .started = win.GetTickCount64(), .stage = .show_reactions };
            job.step = .page_hover;
            core.submitTyped(app, .{ .reactions_show = .{ .hwnd = target, .video = video_arg, .page = page_arg } }, .{ .shortcut = job }) catch |failure|
                finishShortcutError(app, &job, failure);
        },
        .profile1, .profile2, .shared1, .shared2 => {
            const source = command.slot orelse return finishShortcut(app, &job, false);
            if (!source.scope.current(app.snapshot.data.preferences)) return finishShortcut(app, &job, false);
            switch (source.scope) {
                .shared => advanceShortcutSlotWithProfile(app, job, ""),
                .manual => |id| {
                    if (id.len == 0) return finishShortcut(app, &job, false);
                    advanceShortcutSlotWithProfile(app, job, id);
                },
                .automatic => {
                    job.step = .slot_resolve;
                    core.submitTyped(app, .{ .resolve = .{ .hwnd = target, .video = video_arg, .page = page_arg } }, .{ .shortcut = job }) catch |failure|
                        finishShortcutError(app, &job, failure);
                },
            }
        },
        .palette, .stop => unreachable,
    }
}

pub fn startPaletteInsert(app: *App, index: usize, owner: app_state.PaletteContext) void {
    if (!interaction.Policy.canStartPaletteInsert(app.interactionState(false))) return;
    const row = app.ui.palette.rowAt(index) orelse return;
    const target = owner.target;
    if (input.browser(target) == null) return app.ui.palette.inputFailure(messages.stateNotice(.unavailable));
    const plan = operations.InputPlan.capture(allocator, app.snapshot.data, app.input_settings_revision, row.profile_id, row.item) catch |failure| {
        _ = app_input.reportPaletteFailure(app, owner, failure);
        return;
    };
    const auto_profile = plan.scope.len != 0 and app.snapshot.data.preferences.auto_mode;
    _ = win.ShowWindow(app.ui.palette.window, win.SW_HIDE);
    _ = win.SetForegroundWindow(target);
    const hwnd = windows.number(target);
    if (!app.foreground(hwnd)) {
        var p = plan;
        p.deinit();
        if (!app_input.reportPaletteFailure(app, owner, error.ForegroundChanged)) {
            app.report(messages.stateNotice(.changed));
        }
        return;
    }
    var job: PaletteInsertJob = .{
        .owner = owner,
        .plan = plan,
        .auto_profile = auto_profile,
        .profile_confirmed = !auto_profile,
        .step = if (auto_profile) .context else .commit,
    };
    if (auto_profile) {
        core.submitTyped(app, .{ .resolve = .{ .hwnd = hwnd, .page = "bind" } }, .{ .palette_insert = job }) catch |failure| {
            finishPaletteInsertError(app, &job, failure);
        };
        return;
    }
    core.submitVerifyAndInsert(app, hwnd, "", "bind", job.plan.text, "", .{ .palette_insert = job }) catch |failure|
        finishPaletteInsertError(app, &job, failure);
}

fn finishShortcut(app: *App, job: *ShortcutJob, success: bool) void {
    const command = job.command();
    if (job.page_diag) |page_diag| {
        if (!app_input.shortcutSuperseded(app, command.generation)) {
            app.diag.page = .{
                .action = command.event.action,
                .browser = job.browser,
                .stage = page_diag.stage,
                .state = app.diag.state orelse .unknown,
                .elapsed_ms = win.GetTickCount64() -| page_diag.started,
            };
        }
    }
    if (command.event.action == .reaction and app.reactions.activity == .starting) {
        app.reactions.activity = .idle;
    }
    job.ticket.finish(success);
    job.deinit();
}

fn finishShortcutError(app: *App, job: *ShortcutJob, failure: anyerror) void {
    const command = job.command();
    if (job.page_diag != null and !app_input.shortcutSuperseded(app, command.generation)) {
        if (failure == error.ForegroundChanged) {
            app.diag.state = .cancelled;
        } else if (failure == error.PageProofMissing) {
            app.diag.state = .changed;
        } else if (app.diag.worker_failure == null) {
            app.diag.state = .unknown;
        }
    }
    const quick = command.event.action == .reaction;
    if (quick) {
        var detail: [256]u8 = undefined;
        if (!app.isQuitting() and app.quickReactionStarting())
            _ = app_reactions.failReactionStart(app, &job.ticket, app.workerFailureReason(failure), app.workerFailureDetail(failure, &detail));
    } else if (!app_input.shortcutSuperseded(app, command.generation)) {
        var notice: [512]u8 = undefined;
        app.report(app.shortcutFailureNotice(command.slot != null, failure, &notice));
    }
    finishShortcut(app, job, false);
}

fn submitShortcutCommit(app: *App, job: ShortcutJob, mode: transport.Mode, text: ?[]const u8, include_focus_token: bool) void {
    var next = job;
    const target_hwnd = next.command().event.window;
    next.step = .commit_input;
    next.commit_mode = mode;
    var focus_buffer: [64]u8 = undefined;
    const focus: []const u8 = if (include_focus_token) app.queue.focus.take(&focus_buffer) else "";
    const video_arg: []const u8 = if (next.video) |*v| v else "";
    const page_arg: []const u8 = if (next.page_token) |*p| p else "bind";
    if (mode == .verify_and_insert) {
        core.submitVerifyAndInsert(app, target_hwnd, video_arg, page_arg, text orelse "", focus, .{ .shortcut = next }) catch |failure|
            finishShortcutError(app, &next, failure);
        return;
    }
    const lease = InputLease.acquire(target_hwnd, text) catch |failure| return finishShortcutError(app, &next, failure);
    const cancel_token: []const u8 = &lease.cancellation.token;
    const typed: frame.TypedRequest = switch (mode) {
        .verify_and_enter => .{ .verify_and_enter = .{
            .hwnd = target_hwnd,
            .video = video_arg,
            .page = page_arg,
            .cancel_token = cancel_token,
            .focus_token = focus,
        } },
        .chat_focus_and_clear => .{ .chat_focus_and_clear = .{
            .hwnd = target_hwnd,
            .video = video_arg,
            .page = page_arg,
            .cancel_token = cancel_token,
        } },
        else => unreachable,
    };
    core.submitTypedWithLease(app, typed, lease, .{ .shortcut = next }) catch |failure| finishShortcutError(app, &next, failure);
}

fn bindShortcutReplyContext(app: *App, job: *ShortcutJob, reply: *const transport.Reply) bool {
    const tokens = core.parseBrowserContextTokens(reply) catch return false;
    if (job.video) |expected| {
        if (!std.mem.eql(u8, &expected, &tokens.video)) return false;
    } else {
        if (!app.queue.bindVideo(tokens.video)) return false;
        job.video = tokens.video;
    }
    if (job.page_token) |expected| {
        if (!std.mem.eql(u8, &expected, &tokens.page)) return false;
    } else {
        if (!app.queue.bindPage(tokens.page)) return false;
        job.page_token = tokens.page;
    }
    return true;
}

fn advanceShortcutSlotWithProfile(app: *App, job: ShortcutJob, profile_id: []const u8) void {
    var next = job;
    const command = next.command();
    const source = command.slot orelse return finishShortcut(app, &next, false);
    const action = command.event.action;
    const slot_number: u8 = if (action == .profile1 or action == .shared1) 1 else 2;
    const items = source.library.itemsFor(profile_id) catch {
        _ = app_input.rejectPage(app, .changed);
        return finishShortcut(app, &next, false);
    };
    const item = blk: {
        const idx = items.findSlot(slot_number) orelse {
            app.report("このキーに弾幕が割り当てられていません。");
            return finishShortcut(app, &next, false);
        };
        break :blk items.at(idx);
    };
    var plan = operations.InputPlan.capture(allocator, app.snapshot.data, app.input_settings_revision, profile_id, item) catch |failure|
        return finishShortcutError(app, &next, failure);
    plan.expected_slot = slot_number;
    if (!plan.itemCurrentSnapshot(&app.snapshot)) {
        plan.deinit();
        _ = app_input.rejectPage(app, .changed);
        return finishShortcut(app, &next, false);
    }
    next.plan = plan;
    submitShortcutCommit(app, next, .verify_and_insert, next.plan.?.text, true);
}

pub fn handleShortcutDone(app: *App, job: *ShortcutJob, result: anyerror!*const transport.Reply) void {
    const command = job.command();
    const target = command.event.window;
    const action = command.event.action;

    const reply = result catch |failure| {
        if (job.step == .slot_resolve) {
            const source = command.slot orelse return finishShortcut(app, job, false);
            if (!app.commandCurrent(command) or !source.scope.current(app.snapshot.data.preferences))
                return finishShortcut(app, job, false);
            if (failure == error.WorkerTimeout and app.cleanupNotice(failure) == null) {
                app.report(app.resolveFailureNotice());
                return finishShortcut(app, job, false);
            }
        }
        return finishShortcutError(app, job, failure);
    };

    switch (job.step) {
        .browser_context => {
            std.debug.assert(action == .reaction);
            if (!app_reactions.checkCommandTarget(app, &job.ticket)) return finishShortcut(app, job, false);
            if (!reply.isState(.ok)) {
                _ = app_reactions.failReactionStart(app, &job.ticket, feedback.Reason.fromFrameState(reply.stateKind()), reply.detail());
                return finishShortcut(app, job, false);
            }
            const video = operations.videoId(reply.video()) orelse {
                _ = app_reactions.failReactionStart(app, &job.ticket, .unavailable, reply.detail());
                return finishShortcut(app, job, false);
            };
            if (!app.queue.bindVideo(video)) {
                _ = app_reactions.failReactionStart(app, &job.ticket, .changed, reply.detail());
                return finishShortcut(app, job, false);
            }
            const page_token = operations.pageToken(reply.pageToken()) orelse {
                _ = app_reactions.failReactionStart(app, &job.ticket, .unavailable, "invalid_page_token");
                return finishShortcut(app, job, false);
            };
            if (!app.queue.bindPage(page_token)) {
                _ = app_reactions.failReactionStart(app, &job.ticket, .changed, reply.detail());
                return finishShortcut(app, job, false);
            }
            job.video = video;
            job.page_token = page_token;
            const prefs = app.snapshot.data.preferences;
            const started = app_reactions.startReaction(app, .{
                .target = target,
                .video = video,
                .page = page_token,
                .kind = prefs.reaction_kind,
                .count = prefs.reaction_count,
                .interval = prefs.reaction_interval_ms,
                .shortcut = command,
            }, &job.ticket, 0);
            return finishShortcut(app, job, started);
        },
        .page_focus => {
            if (!app_input.pageCommandCurrent(app, command) or !app_input.pageReplySucceeded(app, reply, job.video, .focused))
                return finishShortcut(app, job, false);
            if (!bindShortcutReplyContext(app, job, reply)) {
                _ = app_input.rejectPage(app, .changed);
                return finishShortcut(app, job, false);
            }
            if (!app.queue.focus.save(reply.detail())) {
                _ = app_input.rejectPage(app, .focus_failed);
                return finishShortcut(app, job, false);
            }
            app.report("チャット欄へ移動しました。");
            return finishShortcut(app, job, true);
        },
        .page_hover => {
            if (!app_input.pageCommandCurrent(app, command) or !app_input.pageReplySucceeded(app, reply, job.video, .hovered))
                return finishShortcut(app, job, false);
            if (!bindShortcutReplyContext(app, job, reply)) {
                _ = app_input.rejectPage(app, .changed);
                return finishShortcut(app, job, false);
            }
            app.report("表示用UIへマウスを移動しました（表示は未確認）。");
            return finishShortcut(app, job, true);
        },
        .slot_resolve => {
            const source = command.slot orelse return finishShortcut(app, job, false);
            if (!app.commandCurrent(command) or !source.scope.current(app.snapshot.data.preferences))
                return finishShortcut(app, job, false);
            if (reply.isState(.unavailable)) {
                app.report(app.resolveFailureNotice());
                return finishShortcut(app, job, false);
            }
            if (!app_input.pageReplySucceeded(app, reply, job.video, .ok)) return finishShortcut(app, job, false);
            if (!bindShortcutReplyContext(app, job, reply)) {
                _ = app_input.rejectPage(app, .changed);
                return finishShortcut(app, job, false);
            }
            const channel = reply.channel();
            const detected = app_settings.selectDetectedProfile(app, channel, .immediate) catch {
                app.report("自動選択を保存できませんでした。");
                return finishShortcut(app, job, false);
            };
            if (detected.profile == null) {
                app.report("配信者が未連携です。管理からチャンネルを連携できます。");
                return finishShortcut(app, job, false);
            }
            if (!app.commandCurrent(command) or !source.scope.current(app.snapshot.data.preferences))
                return finishShortcut(app, job, false);
            const data = app.snapshot.data;
            const selected = data.findProfile(data.preferences.input_profile_id) orelse {
                _ = app_input.rejectPage(app, .changed);
                return finishShortcut(app, job, false);
            };
            if (!std.mem.eql(u8, selected.channel, channel)) {
                _ = app_input.rejectPage(app, .changed);
                return finishShortcut(app, job, false);
            }
            advanceShortcutSlotWithProfile(app, job.take(), selected.id);
        },
        .commit_input => {
            const success_state = job.commit_mode.inputOutcomeState().?;
            const outcome: diagnostic.State = if (reply.isState(success_state)) blk: {
                if (bindShortcutReplyContext(app, job, reply))
                    break :blk switch (success_state) {
                        .cleared => .cleared,
                        .enter_sent => .enter_sent,
                        .inserted => .inserted,
                        else => .unknown,
                    };
                if (!app_input.shortcutSuperseded(app, command.generation)) app.diag.state = .unknown;
                return finishShortcutError(app, job, error.InputOutcomeUnknown);
            } else switch (diagnostic.State.fromFrameState(reply.stateKind())) {
                .changed, .cancelled, .wrong_input, .invalid_text, .unavailable, .chat_missing, .chat_ambiguous, .focus_failed, .wrong_window => |s| s,
                else => .unknown,
            };
            if (app_input.shortcutSuperseded(app, command.generation)) return finishShortcut(app, job, false);
            switch (job.commit_mode) {
                .chat_clear, .chat_focus_and_clear => {
                    if (outcome != .cleared) {
                        if (job.page_diag) |*diag| diag.stage = switch (outcome) {
                            .chat_missing, .chat_ambiguous, .focus_failed, .wrong_window => .focus,
                            .unknown => .clear_keys,
                            else => .clear_check,
                        };
                        _ = app_input.rejectPage(app, outcome);
                        return finishShortcut(app, job, false);
                    }
                    app.report("クリアキーを送りました（内容は未取得）。");
                    return finishShortcut(app, job, true);
                },
                .chat_enter, .verify_and_enter => {
                    if (outcome != .enter_sent) {
                        if (outcome != .unknown) {
                            if (job.page_diag) |*diag| diag.stage = .send_check;
                        }
                        _ = app_input.rejectPage(app, outcome);
                        return finishShortcut(app, job, false);
                    }
                    app.report("チャット欄へEnterキーを送りました（送信受理は未確認）。");
                    return finishShortcut(app, job, true);
                },
                .input_insert, .verify_and_insert => {
                    if (outcome != .inserted) {
                        _ = app_input.rejectPage(app, outcome);
                        return finishShortcut(app, job, false);
                    }
                    app.report("弾幕を入力しました。");
                    return finishShortcut(app, job, true);
                },
                else => unreachable,
            }
        },
    }
}

fn finishPaletteInsert(app: *App, job: *PaletteInsertJob, failure_opt: ?anyerror) void {
    const owner = job.owner;
    const unconfirmed = !job.profile_confirmed;
    job.deinit();
    if (unconfirmed and app.ui.palette.detected_profile) {
        app.ui.palette.setDetectedProfile(false);
        if (!app.isQuitting()) app.refreshSavedPalette();
    }
    if (failure_opt) |failure| _ = app_input.reportPaletteFailure(app, owner, failure);
}

fn finishPaletteInsertError(app: *App, job: *PaletteInsertJob, failure: anyerror) void {
    finishPaletteInsert(app, job, failure);
}

pub fn handlePaletteInsertDone(app: *App, job: *PaletteInsertJob, result: anyerror!*const transport.Reply) void {
    const hwnd = windows.number(job.owner.target);

    const reply = result catch |failure| {
        const mapped = if (job.step == .context and job.auto_profile and failure == error.WorkerTimeout and app.cleanupNotice(failure) == null)
            error.ProfileLookupFailed
        else
            failure;
        return finishPaletteInsertError(app, job, mapped);
    };

    switch (job.step) {
        .context => {
            if (!interaction.Policy.canRevealPaletteAfterInsert(app.interactionState(false))) return finishPaletteInsert(app, job, null);
            if (!app.foreground(hwnd) or !app.paletteTargetCurrent(job.owner) or !job.plan.currentSnapshot(&app.snapshot, app.input_settings_revision))
                return finishPaletteInsertError(app, job, error.TargetChanged);
            if (!reply.isState(.ok)) {
                return finishPaletteInsertError(app, job, if (job.auto_profile and reply.isState(.unavailable))
                    error.ProfileLookupFailed
                else
                    error.VideoUnavailable);
            }
            const tokens = core.parseBrowserContextTokens(reply) catch |err| return finishPaletteInsertError(
                app,
                job,
                if (err == error.MissingVideo) error.VideoUnavailable else error.TargetChanged,
            );
            if (job.auto_profile) {
                const selected = app_settings.selectDetectedProfile(app, reply.channel(), .immediate) catch
                    return finishPaletteInsertError(app, job, error.ProfileSelectionNotSaved);
                if (selected.profile == null)
                    return finishPaletteInsertError(app, job, error.ProfileChanged);
                job.profile_confirmed = true;
                if (!app.paletteTargetCurrent(job.owner) or !job.plan.currentSnapshot(&app.snapshot, app.input_settings_revision))
                    return finishPaletteInsertError(app, job, error.TargetChanged);
                if (!std.mem.eql(u8, reply.channel(), job.plan.channel))
                    return finishPaletteInsertError(app, job, error.ProfileChanged);
            }
            job.video = tokens.video;
            job.page_token = tokens.page;
            job.step = .commit;
            var next = job.take();
            core.submitVerifyAndInsert(app, hwnd, &next.video.?, &next.page_token.?, next.plan.text, "", .{ .palette_insert = next }) catch |failure|
                finishPaletteInsertError(app, &next, failure);
        },
        .commit => {
            const outcome: diagnostic.State = if (reply.isState(.inserted)) blk: {
                const video_ok = if (job.video) |expected|
                    std.mem.eql(u8, reply.video(), &expected)
                else
                    operations.videoId(reply.video()) != null;
                if (video_ok) break :blk .inserted;
                app.diag.state = .unknown;
                return finishPaletteInsertError(app, job, error.InputOutcomeUnknown);
            } else switch (diagnostic.State.fromFrameState(reply.stateKind())) {
                .changed, .cancelled, .wrong_input, .invalid_text, .unavailable => |s| s,
                else => .unknown,
            };
            if (outcome != .inserted) app.diag.state = outcome;
            if (outcome != .inserted and interaction.Policy.canRevealPaletteAfterInsert(app.interactionState(false)) and
                app.paletteTargetCurrent(job.owner) and app.foreground(hwnd) and job.plan.currentSnapshot(&app.snapshot, app.input_settings_revision))
            {
                app.ui.palette.inputFailure(messages.stateNotice(outcome));
                app.ui.palette.show();
            }
            finishPaletteInsert(app, job, null);
        },
    }
}
