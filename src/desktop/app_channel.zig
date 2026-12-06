//! Desktop channel auto-detection, mode toggle, and channel link-resolution workflows.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const input = @import("input.zig");
const management = @import("management.zig");
const messages = @import("messages.zig");
const app_state = @import("app_state.zig");
const app_ui = @import("app_ui.zig");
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
    return !app.isQuitting() and target != null and win.IsWindow(target) != 0 and
        app.ui.palette.window != null and win.IsWindowVisible(app.ui.palette.window) != 0;
}

pub fn changeMode(app: *App, automatic: bool) void {
    if (!app.canStartEdit()) return app.refreshPalette();
    if (automatic == app.snapshot.data.preferences.auto_mode) return;
    var preferences = app.snapshot.data.preferences;
    preferences.auto_mode = automatic;
    const previous_detected = app.detected_profile_active;
    // Deactivate without discarding `detected_profile_id` until persistence succeeds so rollback is infallible (no OOM).
    app.detected_profile_active = false;
    app_ui.writePreferences(app, preferences) catch {
        app.detected_profile_active = previous_detected;
        app.refreshPalette();
        return app.reportText("自動判別の設定を保存できませんでした。");
    };
    app.setDetectedProfileActive(false);
    app.ui.palette.status("");
    if (automatic and app.target != null) {
        if (input.browser(app.target) == null) {
            app.reportState(.unavailable);
        } else {
            const context = app.paletteContext();
            const origin = app.foregroundWindow();
            var detect_job: DetectJob = .{
                .source = .change_mode,
                .context = context,
                .origin = origin,
            };
            if (startDetectProfile(app, &detect_job) == .started) return;
        }
    }
    app_state.reconcileRuntimeState(app, false);
}

pub fn startDetectProfile(app: *App, job: *DetectJob) DetectStartResult {
    if (!detectOriginCurrent(app, job.origin, job.context.target)) return .skipped;
    app_state.submitTyped(app, .{ .hwnd = windows.number(job.context.target), .op = .resolve }, .{ .detect_profile = job.* }) catch {
        if (app.paletteContextCurrent(job.context) and detectOriginCurrent(app, job.origin, job.context.target)) {
            const msg = "補助プロセスと通信できず、配信者情報を確認できませんでした。";
            if (job.source == .show) return .{ .failed = msg };
            app.reportText(msg);
        }
        return .skipped;
    };
    return .started;
}

pub fn handleDetectDone(app: *App, job: *DetectJob, outcome: app_state.ValidatedOutcome) void {
    const context_ok = app.paletteContextCurrent(job.context) and detectOriginCurrent(app, job.origin, job.context.target);
    const classified = outcome.classifyResolve();
    var status_msg: ?[]const u8 = null;
    if (context_ok) {
        switch (classified) {
            .ok => |resolved| {
                const selected = app_ui.selectDetectedProfile(app, resolved.channel, .deferred);
                status_msg = if (selected.profile == null)
                    "配信者が未連携です。管理からチャンネルを連携できます。"
                else
                    "";
            },
            .stale => |state| {
                app.setDetectedProfileActive(false);
                status_msg = messages.stateNotice(state);
            },
            .failed => |fail| {
                app.setDetectedProfileActive(false);
                status_msg = fail.notice;
            },
        }
    }
    if (app.isQuitting()) return;
    if (!context_ok) {
        if (app.detected_profile_active) {
            app.setDetectedProfileActive(false);
            app.refreshSavedPalette();
        }
        if (job.source == .show and app.ui.palette.window != null) {
            app.ui.palette.status("");
        }
        return;
    }
    const created = (job.source == .show and app.ui.palette.window == null);
    if (created) {
        _ = app_ui.ensurePalette(app);
    }
    if (app.ui.palette.window != null) {
        if (!created) {
            if (win.IsWindowVisible(app.ui.palette.window) != 0) {
                app.refreshPalette();
            } else {
                app.refreshSavedPalette();
            }
        }
        if (status_msg) |msg| {
            if (job.source == .show or msg.len == 0) {
                app.ui.palette.status(msg);
            } else {
                app.reportText(msg);
            }
        }
    } else if (status_msg) |msg| {
        if (msg.len != 0) app.reportText(msg);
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
            .foreground = app.foregroundWindow(),
            .generation = app.queue.generation,
        },
        .manager_window = app.ui.manager.window,
        .editor_generation = switch (req) {
            .lookup => app.ui.manager.dialog.lifecycle.generation,
            .verify => |v| v.editor_generation,
        },
    };
    app_state.submitTyped(app, .{ .hwnd = windows.number(target), .op = .resolve }, .{ .resolve_channel = job }) catch |failure| {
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

pub fn handleResolveChannelDone(app: *App, job: *ResolveChannelJob, outcome: app_state.ValidatedOutcome) void {
    const current_ok = app.channelLookupCurrent(job.lookup_origin) and
        app.ui.manager.window == job.manager_window and
        app.ui.manager.dialog.lifecycle.generation == job.editor_generation;
    const classified = outcome.classifyResolve();
    if (!current_ok) {
        deliverChannelOutcome(app, job, error.ChannelLookupStale);
        return;
    }
    switch (classified) {
        .stale => deliverChannelOutcome(app, job, error.ChannelLookupStale),
        .failed => |fail| deliverChannelOutcome(app, job, fail.channel_error),
        .ok => |resolved| {
            // Borrow directly from `reply` until `defer reply.deinit()` runs after synchronous delivery.
            const req: management.ChannelRequest = .{
                .author = resolved.author,
                .channel = resolved.channel,
                .target = windows.number(job.lookup_origin.target),
                .target_pid = job.lookup_origin.owner,
            };
            deliverChannelOutcome(app, job, &req);
        },
    }
}
