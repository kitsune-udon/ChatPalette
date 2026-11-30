//! Level 3 desktop async worker job submission, stop lifecycle, and palette presentation helpers.
//! Imports only app_state, app_reactions, and leaf modules — never app_jobs_* siblings or main.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const operations = @import("operations.zig");
const interaction = @import("interaction_state.zig");
const frame = @import("worker_frame");
const app_state = @import("app_state.zig");
const app_reactions = @import("app_reactions.zig");
const App = app_state.App;

const allocator = app_state.allocator;
const InputLease = app_state.InputLease;
const State = app_state.JobState;

pub fn submitTyped(app: *App, req: frame.TypedRequest, state: State) !void {
    return submitTypedWithLease(app, req, null, state);
}

pub fn submitTypedWithLease(app: *App, req: frame.TypedRequest, input_lease: ?InputLease, state: State) !void {
    var owned_lease = input_lease;
    errdefer if (owned_lease) |*lease| lease.deinit();
    if (app.isWorkerActive() or app.isWorkerStopping()) return error.WorkerBusy;
    const req_id = try app.async_worker.submitTyped(app.worker_allocator, app.executable, req);
    const page_str = req.pageField();
    const is_bind = std.mem.eql(u8, page_str, "bind");
    const saved_proof: ?operations.PageToken = if (!is_bind and page_str.len != 0) operations.pageToken(page_str) else null;
    app.active_job = .{
        .request_id = req_id,
        .mode = req.mode(),
        .bind_page = is_bind,
        .page_proof = saved_proof,
        .generation = app.queue.generation,
        .input_lease = owned_lease,
        .state = state,
    };
    owned_lease = null;
    app_reactions.syncOperationButtons(app);
}

pub fn submitRegistrationSync(app: *App, target_hwnd: usize, state: State) !void {
    const json = try app.db.loadRegistrationSnapshot(allocator);
    defer allocator.free(json);
    try submitTyped(app, .{ .reaction_configure = .{ .hwnd = target_hwnd, .payload = json } }, state);
}

pub fn submitVerifyAndInsert(
    app: *App,
    hwnd: usize,
    video: []const u8,
    page: []const u8,
    text: []const u8,
    focus_token: []const u8,
    state: State,
) !void {
    var lease = try InputLease.acquire(hwnd, text);
    const cancel_token: []const u8 = &lease.cancellation.token;
    try submitTypedWithLease(
        app,
        .{ .verify_and_insert = .{
            .hwnd = hwnd,
            .video = video,
            .page = page,
            .cancel_token = cancel_token,
            .payload_bytes = text.len,
            .inline_payload = InputLease.inlinePayload(text),
            .focus_token = focus_token,
        } },
        lease,
        state,
    );
}

pub fn finishQuit(app: *App) void {
    if (!interaction.Policy.canFinishQuit(app.interactionState(false))) return;
    if (startStop(app)) return;
    if (app.isSessionEnded()) return;
    app.diag.stop_failure = null;
    win.PostQuitMessage(0);
}

pub const BrowserContextTokens = struct {
    video: operations.VideoId,
    page: operations.PageToken,
};

pub const BrowserContextError = error{ MissingVideo, MissingPageToken };

pub fn parseBrowserContextTokens(reply: anytype) BrowserContextError!BrowserContextTokens {
    const video = operations.videoId(reply.video()) orelse return error.MissingVideo;
    const page = operations.pageToken(reply.pageToken()) orelse return error.MissingPageToken;
    return .{ .video = video, .page = page };
}

pub fn handleWorkerStopFailure(app: *App, failure: anyerror) void {
    const notice = if (app.isRestarting())
        "補助プロセスの終了を確認できませんでした。もう一度再起動してください。"
    else
        "補助プロセスの終了を確認できませんでした。もう一度終了してください。";
    app.diag.stop_failure = failure;
    app.lifecycle = .running;
    app.notify(notice);
}

pub fn startStop(app: *App) bool {
    if (app.active_job != null) return false;
    const maybe_id = app.async_worker.submitStop() catch |failure| {
        if (failure == error.WorkerBusy) return false;
        handleWorkerStopFailure(app, failure);
        return true;
    };
    const req_id = maybe_id orelse return false;
    app.active_job = .{
        .request_id = req_id,
        .mode = null,
        .generation = app.queue.generation,
        .state = .stopping_worker,
    };
    app_reactions.syncOperationButtons(app);
    return true;
}

pub fn finishAndSchedule(app: *App) void {
    app_reactions.syncOperationButtons(app);
    finishQuit(app);
    app.scheduleDrain();
}

pub fn finishShowAfterDetect(
    app: *App,
    target_source: *app_state.PaletteTarget,
    returning_from: win.HWND,
    browser_cache: app_state.BrowserCache,
) void {
    finishShowAfterDetectWithStatus(app, target_source, returning_from, browser_cache, null);
}

pub fn finishShowAfterDetectWithStatus(
    app: *App,
    target_source: *app_state.PaletteTarget,
    returning_from: win.HWND,
    browser_cache: app_state.BrowserCache,
    initial_status: ?[]const u8,
) void {
    defer target_source.deinit();
    if (app.isQuitting()) {
        target_source.finishShortcut(false);
        return finishQuit(app);
    }
    if (returning_from != null and (app.ui.manager.window != returning_from or app.ui.manager.isEditing())) return;
    // RegistrationCache.Key.forStore automatically invalidates on DB data_version or registration_revision changes.
    const ensured = app.ensurePaletteForBrowser(switch (browser_cache) {
        .known => |browser| browser,
        .unknown => null,
    });
    if (ensured == .failed) return;
    if (initial_status) |status_text| {
        app.ui.palette.status(status_text);
    }
    app.ui.palette.inputFailure("");
    if (ensured == .existing) {
        app.refreshPalette();
        switch (browser_cache) {
            .known => |browser| app.refreshRegistrationStatusFor(browser),
            .unknown => app.refreshRegistrationStatus(),
        }
    }
    app.ui.status_tip.close();
    target_source.finishShortcut(true);
    app_reactions.syncOperationButtons(app);
    app.ui.palette.show();
    if (returning_from != null and app.ui.manager.window == returning_from and
        !app.ui.manager.isEditing() and win.IsWindowVisible(app.ui.palette.window) != 0)
        _ = win.ShowWindow(returning_from, win.SW_HIDE);
}
