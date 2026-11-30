//! Level 4 desktop channel detection and link-resolution worker job handlers.
//! Imports app_state, app_settings, app_jobs_core, and leaf modules — never app_jobs or main.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const input = @import("input.zig");
const transport = @import("worker_client");
const diagnostic = @import("diagnostics.zig");
const management = @import("management.zig");
const messages = @import("app_messages.zig");
const app_state = @import("app_state.zig");
const app_settings = @import("app_settings.zig");
const core = @import("app_jobs_core.zig");
const App = app_state.App;

const allocator = app_state.allocator;
const DetectJob = app_state.DetectJob;
const ResolveChannelJob = app_state.ResolveChannelJob;

pub const DetectStartResult = union(enum) {
    started,
    skipped,
    failed: []const u8,
};

pub fn detectOriginCurrent(app: *App, origin: ?win.HWND, target: win.HWND) bool {
    if (origin) |hwnd| return app.foreground(windows.number(hwnd));
    return !app.isQuitting() and target != null and input.browser(target) != null;
}

pub fn startDetectProfile(app: *App, job: *DetectJob) DetectStartResult {
    if (!detectOriginCurrent(app, job.origin, job.context.target)) return .skipped;
    const known_browser: ?[]const u8 = switch (job.browser_cache) {
        .known => |b| b,
        .unknown => null,
    };
    if (known_browser == null) {
        if (job.source == .show) return .{ .failed = messages.stateNotice(.unavailable) };
        app.reportState(.unavailable);
        return .skipped;
    }
    var owned: DetectJob = .{
        .source = switch (job.source) {
            .change_mode => .change_mode,
            .show => |*show_ctx| .{ .show = .{
                .target_source = show_ctx.target_source.take(),
                .returning_from = show_ctx.returning_from,
                .had_detected = show_ctx.had_detected,
            } },
        },
        .context = job.context,
        .origin = job.origin,
        .browser_cache = job.browser_cache,
    };
    core.submitTyped(app, .{ .resolve = .{ .hwnd = windows.number(owned.context.target) } }, .{ .detect_profile = owned }) catch |failure| {
        // Restore QueueTicket ownership BEFORE owned.deinit() so queue.generation stays intact
        // for paletteContextCurrent() and the caller's fallback show path.
        switch (job.source) {
            .show => |*show_ctx| show_ctx.target_source = owned.source.show.target_source.take(),
            .change_mode => {},
        }
        owned.deinit();
        if (app.paletteContextCurrent(job.context) and detectOriginCurrent(app, job.origin, job.context.target)) {
            const msg = app.cleanupNotice(failure) orelse "補助プロセスと通信できず、配信者情報を確認できませんでした。";
            if (job.source == .show) return .{ .failed = msg };
            app.report(msg);
        }
        return .skipped;
    };
    return .started;
}

pub fn handleDetectDone(app: *App, job: *DetectJob, result: anyerror!*const transport.Reply) void {
    const is_show = job.source == .show;
    var ok_or_reported = true;
    var profile_changed = false;
    var show_status: ?[]const u8 = null;
    if (result) |response| {
        if (app.paletteContextCurrent(job.context) and detectOriginCurrent(app, job.origin, job.context.target)) {
            const channel = response.channel();
            if (!response.isState(.ok) or channel.len == 0) {
                const msg = app.resolveFailureNotice();
                if (is_show) show_status = msg else app.report(msg);
            } else {
                if (app_settings.selectDetectedProfile(app, channel, .deferred)) |selected| {
                    profile_changed = selected.changed;
                    if (selected.profile == null) {
                        const msg = "配信者が未連携です。管理からチャンネルを連携できます。";
                        if (is_show) show_status = msg else app.report(msg);
                    } else {
                        if (is_show) show_status = "" else app.ui.palette.status("");
                    }
                } else |_| {
                    const msg = "自動選択を保存できませんでした。";
                    if (is_show) show_status = msg else app.report(msg);
                }
            }
        } else {
            ok_or_reported = false;
        }
    } else |failure| {
        if (app.paletteContextCurrent(job.context) and detectOriginCurrent(app, job.origin, job.context.target)) {
            const msg = app.cleanupNotice(failure) orelse if (failure == error.WorkerTimeout)
                diagnostic.ResolveFailure.deadline.message()
            else
                "補助プロセスと通信できず、配信者情報を確認できませんでした。";
            if (is_show) show_status = msg else app.report(msg);
        } else {
            ok_or_reported = false;
        }
    }
    switch (job.source) {
        .change_mode => {
            if (!app.isQuitting()) app.refreshPalette();
        },
        .show => |*show_ctx| {
            if (app.isQuitting()) {
                show_ctx.target_source.finishShortcut(false);
                return;
            }
            if (!ok_or_reported or !app.paletteContextCurrent(job.context) or !detectOriginCurrent(app, job.origin, job.context.target)) {
                if (show_ctx.had_detected != app.ui.palette.detected_profile or profile_changed) app.refreshSavedPalette();
                return;
            }
            core.finishShowAfterDetectWithStatus(app, &show_ctx.target_source, show_ctx.returning_from, job.browser_cache, show_status);
        },
    }
}

const ChannelResolveRequest = union(enum) {
    lookup: struct { origin_scope: []const u8, return_to_palette: bool },
    verify: struct { editor_window: win.HWND, editor_generation: u64, target_id: []const u8, display_name: []const u8 },
};

fn reportChannelStartFailure(app: *App, is_lookup: bool, err: anyerror) void {
    if (app.ui.manager.window == null) return;
    if (is_lookup) {
        app.ui.manager.failChannelLookup(err);
    } else {
        app.ui.manager.showError(err);
    }
}

fn startChannelResolve(app: *App, req: ChannelResolveRequest) bool {
    const is_lookup = req == .lookup;
    const target = app.target;
    if (!app.canEdit()) {
        reportChannelStartFailure(app, is_lookup, error.ChannelLookupStale);
        return false;
    }
    if (input.browser(target) == null) {
        reportChannelStartFailure(app, is_lookup, error.ChannelMissing);
        return false;
    }
    var owner: win.DWORD = 0;
    _ = win.GetWindowThreadProcessId(target, &owner);
    if (owner == 0) {
        reportChannelStartFailure(app, is_lookup, error.ChannelMissing);
        return false;
    }
    var job: ResolveChannelJob = .{
        .purpose = switch (req) {
            .lookup => |l| .{ .open_dialog = .{
                .origin_scope = allocator.dupe(u8, l.origin_scope) catch {
                    reportChannelStartFailure(app, is_lookup, error.OutOfMemory);
                    return false;
                },
                .return_to_palette = l.return_to_palette,
            } },
            .verify => |v| blk: {
                const owned_target = allocator.dupe(u8, v.target_id) catch {
                    reportChannelStartFailure(app, is_lookup, error.OutOfMemory);
                    return false;
                };
                const owned_name = allocator.dupe(u8, v.display_name) catch {
                    allocator.free(owned_target);
                    reportChannelStartFailure(app, is_lookup, error.OutOfMemory);
                    return false;
                };
                break :blk .{ .verify_for_save = .{
                    .editor_window = v.editor_window,
                    .target_id = owned_target,
                    .display_name = owned_name,
                } };
            },
        },
        .lookup_origin = .{
            .target = target,
            .owner = owner,
            .foreground = win.GetForegroundWindow(),
            .generation = app.queue.generation,
        },
        .manager_window = app.ui.manager.window,
        .editor_generation = switch (req) {
            .lookup => app.ui.manager.dialog.generation,
            .verify => |v| v.editor_generation,
        },
    };
    core.submitTyped(app, .{ .resolve = .{ .hwnd = windows.number(target) } }, .{ .resolve_channel = job }) catch |failure| {
        job.deinit();
        reportChannelStartFailure(app, is_lookup, if (failure == error.WorkerBusy) error.ChannelLookupStale else error.ChannelLookupCommunication);
        return false;
    };
    if (is_lookup and app.ui.manager.window != null) app.ui.manager.setNotice(management.Management.channel_lookup_notice);
    return true;
}

pub fn startChannelLookup(app: *App, origin_scope: []const u8, return_to_palette: bool) void {
    _ = startChannelResolve(app, .{ .lookup = .{
        .origin_scope = origin_scope,
        .return_to_palette = return_to_palette,
    } });
}

pub fn startChannelVerifyForSave(
    app: *App,
    editor_window: win.HWND,
    editor_generation: u64,
    target_id: []const u8,
    display_name: []const u8,
) bool {
    return startChannelResolve(app, .{ .verify = .{
        .editor_window = editor_window,
        .editor_generation = editor_generation,
        .target_id = target_id,
        .display_name = display_name,
    } });
}

fn deliverChannelOutcome(app: *App, job: *const ResolveChannelJob, outcome: anyerror!*const management.ChannelRequest) void {
    switch (job.purpose) {
        .open_dialog => |open| {
            const req = outcome catch |err| {
                if (err == error.ChannelLookupStale) {
                    app.ui.manager.clearChannelLookupNotice();
                } else {
                    app.ui.manager.failChannelLookup(err);
                }
                return;
            };
            app.ui.manager.openResolvedLink(open.origin_scope, req, open.return_to_palette);
        },
        .verify_for_save => |save| {
            app.ui.manager.dialog.finishAsyncLinkSave(save.editor_window, job.editor_generation, save.target_id, save.display_name, outcome);
        },
    }
}

pub fn handleResolveChannelDone(app: *App, job: *ResolveChannelJob, result: anyerror!*const transport.Reply) void {
    const current_ok = app.channelLookupCurrent(job.lookup_origin) and
        app.ui.manager.window == job.manager_window and
        app.ui.manager.dialog.generation == job.editor_generation;
    const reply = result catch |failure| {
        if (!current_ok) {
            deliverChannelOutcome(app, job, error.ChannelLookupStale);
            return;
        }
        const mapped = if (app.cleanupNotice(failure) != null)
            error.ChannelLookupWorkerExit
        else if (failure == error.WorkerTimeout)
            error.ChannelLookupTimeout
        else
            error.ChannelLookupCommunication;
        deliverChannelOutcome(app, job, mapped);
        return;
    };
    if (!current_ok or reply.isState(.changed) or reply.isState(.cancelled)) {
        deliverChannelOutcome(app, job, error.ChannelLookupStale);
        return;
    }
    if (!reply.isState(.ok)) {
        var mapped: anyerror = error.ChannelLookupResult;
        if (diagnostic.ResolveFailure.fromWorker(reply.detail())) |reason| {
            mapped = switch (reason) {
                .deadline => error.ChannelLookupDeadline,
                .network => error.ChannelLookupNetwork,
                .metadata => error.ChannelLookupMetadata,
                .automation => error.ChannelLookupAutomation,
            };
        }
        deliverChannelOutcome(app, job, mapped);
        return;
    }
    const channel_slice = reply.channel();
    if (channel_slice.len == 0) {
        deliverChannelOutcome(app, job, error.ChannelLookupResult);
        return;
    }
    // Borrow directly from `reply` until `defer reply.deinit()` runs after synchronous delivery.
    const req: management.ChannelRequest = .{
        .author = reply.author(),
        .channel = channel_slice,
        .target = windows.number(job.lookup_origin.target),
        .target_pid = job.lookup_origin.owner,
        .failure = null,
    };
    deliverChannelOutcome(app, job, &req);
}
