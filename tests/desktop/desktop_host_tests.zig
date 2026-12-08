//! Desktop-session host/GDI/COM-worker tests separated from headless unit tests so
//! `test-headless` executes zero `CreateWindowExW`, zero GDI `HDC`/`HFONT`, and zero live COM worker threads.
const std = @import("std");
const desktop = @import("desktop");
const storage = @import("storage");
const windows = @import("desktop_win");

const t = std.testing;
const allocator = app_state.allocator;
const win = windows.api;

const dt = desktop.test_api;
const main = dt.main;
const app_state = dt.app_state;
const app_ui = dt.app_ui;
const app_input = dt.app_input;
const app_reaction = dt.app_reaction;
const app_channel = dt.app_channel;
const input = dt.input;
const host_bridge = dt.host_bridge;
const transport = dt.worker_host;
const window_shell = dt.window_shell;
const test_support = dt.test_support;

const AppTestHarness = test_support.AppTestHarness;
const FakeForeground = test_support.FakeForeground;
const createDummyWindow = test_support.createDummyWindow;

test "desktop: DPI converts 96-unit layout, creates GDI GuiFont, and handoffForegroundFromPair verifies live HWND" {
    const cases = [_]struct { dpi: u32, extent: i32, step: i32, font_height: i32 }{
        .{ .dpi = 96, .extent = 360, .step = 24, .font_height = -13 },
        .{ .dpi = 120, .extent = 450, .step = 30, .font_height = -17 },
        .{ .dpi = 144, .extent = 540, .step = 36, .font_height = -20 },
        .{ .dpi = 192, .extent = 720, .step = 48, .font_height = -27 },
    };
    for (cases) |record| {
        const dpi: windows.Dpi = .{ .value = record.dpi };
        try t.expectEqual(record.extent, dpi.pixels(360));
        try t.expectEqual(@as(i32, 360), dpi.fittingUnits(record.extent));
        const edge = dpi.pixels(535);
        try t.expectEqual(@as(i32, 535), dpi.fittingUnits(edge));
        try t.expectEqual(@as(i32, 534), dpi.fittingUnits(edge - 1));
        try t.expectEqual(record.step, dpi.pixels(24));
        try t.expectEqual(record.font_height, dpi.fontHeight());
    }
    try t.expectEqual(@as(u32, 144), windows.Dpi.fromDpiChanged((@as(usize, 144) << 16) | 144).value);

    var fonts = try windows.GuiFont.init(.{ .value = 96 });
    defer fonts.deinit();
    try t.expect(fonts.handle != null);
    try t.expect(fonts.heading != null);
    try t.expect(fonts.caption != null);
    try t.expect(fonts.line_height > 0);
    const old_height = fonts.line_height;
    var previous_fonts = try fonts.replace(.{ .value = 192 });
    previous_fonts.deinit();
    try t.expect(fonts.line_height >= old_height);
    try t.expect(windows.surfaceBrush() != null);
    _ = windows.alertTextColor();

    const FakeFg = struct {
        var current: win.HWND = null;
        fn read() callconv(.winapi) win.HWND {
            return current;
        }
    };
    try t.expect(!windows.handoffForegroundFromPair(null, null, null, 20, FakeFg.read));
    try t.expect(!windows.handoffForegroundFromPair(null, null, @ptrFromInt(0x1234), 20, FakeFg.read));
    const target = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide("fg"), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.CreateTestWindow;
    defer _ = win.DestroyWindow(target);
    FakeFg.current = target;
    defer FakeFg.current = null;
    try t.expect(windows.handoffForegroundFromPair(null, null, target, 20, FakeFg.read));
}

test "desktop: handleRoleCtlColor styles muted, alert, field, and dynamic alert entries on a GDI DC" {
    const dc = win.CreateCompatibleDC(null) orelse return error.CreateTestDc;
    defer _ = win.DeleteDC(dc);
    const muted_hwnd: win.HWND = @ptrFromInt(0x1000);
    const alert_hwnd: win.HWND = @ptrFromInt(0x1800);
    const field_hwnd: win.HWND = @ptrFromInt(0x1C00);
    const dyn_field_hwnd: win.HWND = @ptrFromInt(0x1E00);
    const primary_hwnd: win.HWND = @ptrFromInt(0x2000);
    const entries = [_]window_shell.RoleEntry{
        .{ .hwnd = muted_hwnd, .role = .caption_muted },
        .{ .hwnd = alert_hwnd, .role = .alert },
        .{ .hwnd = field_hwnd, .role = .field },
        .{ .hwnd = dyn_field_hwnd, .role = .field_dynamic_alert, .alert = true },
    };
    try t.expect(window_shell.handleRoleCtlColor(win.WM_CTLCOLORSTATIC, @intFromPtr(dc), @bitCast(@intFromPtr(muted_hwnd)), &entries) != null);
    try t.expectEqual(win.GetSysColor(win.COLOR_GRAYTEXT), win.GetTextColor(dc));
    try t.expect(window_shell.handleRoleCtlColor(win.WM_CTLCOLORSTATIC, @intFromPtr(dc), @bitCast(@intFromPtr(alert_hwnd)), &entries) != null);
    try t.expectEqual(windows.alertTextColor(), win.GetTextColor(dc));
    try t.expect(window_shell.handleRoleCtlColor(win.WM_CTLCOLORSTATIC, @intFromPtr(dc), @bitCast(@intFromPtr(field_hwnd)), &entries) != null);
    try t.expectEqual(win.GetSysColor(win.COLOR_WINDOW), win.GetBkColor(dc));
    try t.expectEqual(win.GetSysColor(win.COLOR_WINDOWTEXT), win.GetTextColor(dc));
    try t.expect(window_shell.handleRoleCtlColor(win.WM_CTLCOLORSTATIC, @intFromPtr(dc), @bitCast(@intFromPtr(dyn_field_hwnd)), &entries) != null);
    try t.expectEqual(win.GetSysColor(win.COLOR_WINDOW), win.GetBkColor(dc));
    try t.expectEqual(windows.alertTextColor(), win.GetTextColor(dc));
    try t.expect(window_shell.handleRoleCtlColor(win.WM_CTLCOLORSTATIC, @intFromPtr(dc), @bitCast(@intFromPtr(primary_hwnd)), &entries) != null);
    try t.expectEqual(win.GetSysColor(win.COLOR_WINDOWTEXT), win.GetTextColor(dc));
}

test "desktop: EventQueue posts coalesced wm_host_event from worker thread and re-arms on acknowledge" {
    var queue: host_bridge.EventQueue = .{};
    defer queue.deinit();

    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestEventQueueHost;
    defer _ = win.DestroyWindow(host);
    queue.attachWindow(host);
    defer queue.detachWindow();

    // Cross-thread worker push posts exactly one coalesced wm_host_event directly to the host window.
    const Worker = struct {
        fn run(q: *host_bridge.EventQueue) void {
            q.pushFromWorker(.{ .worker_done = 77 });
            q.pushFromWorker(.drain);
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&queue});
    thread.join();

    var msg: win.MSG = undefined;
    try t.expect(win.PeekMessageW(&msg, host, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE) != 0);
    try t.expectEqual(@as(win.BOOL, 0), win.PeekMessageW(&msg, host, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE));
    queue.acknowledgeWakeupMessage();
    try t.expectEqual(@as(u64, 77), queue.pop().?.worker_done);
    try t.expectEqual(host_bridge.HostEvent.drain, queue.pop().?);
    try t.expect(!queue.hasPending());

    // Multiple GUI pushes + lock-free shortcut coalesce into a single wakeup, and re-arm after acknowledge.
    try t.expect(queue.push(host, .popup_closed));
    try t.expect(queue.push(host, .drain));
    try t.expect(queue.pushShortcutLockFree(host, .{ .action = .palette, .window = 123 }));
    try t.expect(queue.hasPending());

    try t.expect(win.PeekMessageW(&msg, host, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE) != 0);
    try t.expectEqual(@as(win.BOOL, 0), win.PeekMessageW(&msg, host, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE));

    queue.acknowledgeWakeupMessage();
    try t.expectEqual(host_bridge.HostEvent.popup_closed, queue.pop().?);
    queue.pushFromWorker(.{ .worker_done = 99 });
    try t.expect(win.PeekMessageW(&msg, host, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE) != 0);
    queue.acknowledgeWakeupMessage();
    try t.expectEqual(@as(u64, 99), queue.pop().?.worker_done);
    try t.expectEqual(dt.shortcuts.Action.palette, queue.pop().?.shortcut.action);
    try t.expectEqual(host_bridge.HostEvent.drain, queue.pop().?);
    try t.expect(queue.pop() == null);
    try t.expect(!queue.hasPending());
}

test "desktop: worker_host AsyncClient shares RegSnapshot directly, runs request, and stops cleanly with zero leaks" {
    const Notifier = struct {
        mutex: std.Thread.Mutex = .{},
        cond: std.Thread.Condition = .{},
        done_id: u64 = 0,

        fn onDone(raw: *anyopaque, id: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.mutex.lock();
            self.done_id = id;
            self.cond.signal();
            self.mutex.unlock();
        }

        fn wait(self: *@This(), expected: u64) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            while (self.done_id != expected) {
                self.cond.wait(&self.mutex);
            }
        }
    };

    var notifier: Notifier = .{};
    const shared = try transport.SharedHandle.create();
    defer shared.release();

    var client: transport.AsyncClient = .{};
    defer client.deinit();
    try client.configureNotifier(&notifier, Notifier.onDone);
    try client.setSharedHandle(shared);

    try client.setRegistrations(&.{});
    const id = try client.submitTypedWithEpoch(.{ .hwnd = 0, .op = .browser_context }, shared.state.cancelEpoch());
    notifier.wait(id);

    var done: transport.AsyncClient.Completed = undefined;
    try t.expect(client.takeResultInto(id, &done));
    defer done.deinit();
    try t.expect(done.outcome == .reply);
    try t.expect(done.outcome.reply.isState(.unavailable));
    try t.expect(client.isWorkerRunning());

    const stop_id = (try client.submitStop()) orelse return error.TestUnexpectedResult;
    notifier.wait(stop_id);
    var stopped: transport.AsyncClient.Completed = undefined;
    try t.expect(client.takeResultInto(stop_id, &stopped));
    defer stopped.deinit();
    try t.expect(stopped.outcome == .stopped);
}

test "desktop: detectProfile schedules queued drain, preserves ticket on start failure, and handles reentrant EventQueue wakeups" {
    var h: AppTestHarness = undefined;
    try h.initWith(.{
        .preferences = .{ .auto_mode = true, .input_profile_id = "profile-1" },
        .profiles = &.{.{ .id = "profile-1", .name = "Tester", .channel = "/channel/UC-TEST-0001" }},
    });
    defer h.deinit();

    const host = try h.attachDummyHost();
    h.app.target = host;
    const fg = FakeForeground.bindApp(&h.app, host);
    defer fg.end();

    // 1. A shortcut enqueued while detectProfile runs must re-post a drain host event on async completion.
    h.app.active_job = .{
        .request_id = 5,
        .mode = .resolve,
        .generation = h.app.queue.generation,
        .state = .{ .detect_profile = .{
            .source = .change_mode,
            .context = h.app.paletteContext(),
            .origin = host,
        } },
    };
    try h.app.queue.enqueue(allocator, .{ .action = .chat_focus, .window = 1 }, 0, null);
    var detect_done: transport.AsyncClient.Completed = .{
        .request_id = 5,
        .outcome = .{ .failed = error.WorkerTimeout },
    };
    main.completeJob(&h.app, &detect_done);
    try t.expect(h.app.queue.busy());
    var posted: win.MSG = undefined;
    try t.expect(win.PeekMessageW(&posted, host, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE) != 0);
    try t.expectEqual(host_bridge.HostEvent.drain, h.app.events.pop().?);
    h.app.queue.cancel();

    // 2. Failed changeMode must restore detected_profile instead of corrupting live state.
    h.app.setDetectedProfileActive(true);
    h.store.db.usable = false;
    app_channel.changeMode(&h.app, false);
    try t.expect(h.app.snapshot.data.preferences.auto_mode);
    try t.expect(h.app.detected_profile_active);
    h.store.db.usable = true;

    // 3. Flipping detected_profile on a hidden palette marks saved_refresh_pending without writing disk.
    h.app.setDetectedProfileActive(false);
    h.app.ui.palette.danmaku.refresh_state.flags.saved_pending = false;
    const matched = app_ui.selectDetectedProfile(&h.app, "/channel/UC-TEST-0001", .immediate);
    try t.expect(matched.profile != null and matched.changed);
    try t.expect(h.app.detected_profile_active);
    try t.expect(h.app.ui.palette.danmaku.refresh_state.flags.saved_pending);

    // 4. startDetectProfile failing submitTyped (worker stopping) preserves queue.generation and paletteContext.
    h.app.async_worker.setTestState(.stopping);
    defer h.app.async_worker.setTestState(null);
    const gen_before = h.app.queue.generation;
    const ctx = h.app.paletteContext();
    var detect_job: app_state.DetectJob = .{
        .source = .show,
        .context = ctx,
        .origin = host,
    };
    try t.expect(app_channel.startDetectProfile(&h.app, &detect_job) == .failed);
    try t.expectEqual(gen_before, h.app.queue.generation);
    try t.expect(h.app.paletteContextCurrent(ctx));
}

test "desktop: V36 20D handlePaletteHotkey recalls active modal without queuing and suppresses re-press during detect_profile" {
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();

    const host = try h.attachDummyHost();
    const fg = FakeForeground.bindApp(&h.app, host);
    defer fg.end();

    {
        const guard = h.app.enterModal(.file_picker, host);
        defer guard.end();
        FakeForeground.current = host;
        _ = main.handleHostMessage(&h.app, host, win.WM_HOTKEY, input.PaletteHotkey.id, 0);
        try t.expect(!h.app.queue.busy());
        try t.expect(!h.app.isWorkerActive());
        try t.expect(h.app.ui.palette.window == null);
    }
    {
        const guard = h.app.enterModal(.confirm_box, host);
        defer guard.end();
        FakeForeground.current = host;
        _ = main.handleHostMessage(&h.app, host, win.WM_HOTKEY, input.PaletteHotkey.id, 0);
        try t.expect(!h.app.queue.busy());
        try t.expect(!h.app.isWorkerActive());
    }

    const fake_palette = try createDummyWindow(win.WS_POPUP | win.WS_VISIBLE, null);
    defer _ = win.DestroyWindow(fake_palette);
    h.app.ui.palette.window = fake_palette;
    defer h.app.ui.palette.window = null;
    FakeForeground.current = fake_palette;
    h.app.active_job = .{
        .request_id = 77,
        .mode = .resolve,
        .generation = h.app.queue.generation,
        .state = .{ .detect_profile = .{
            .source = .show,
            .context = h.app.paletteContext(),
            .origin = null,
        } },
    };
    _ = main.handleHostMessage(&h.app, host, win.WM_HOTKEY, input.PaletteHotkey.id, 0);
    try t.expect(!h.app.queue.busy());
}

test "desktop: V38/V48 reaction timers resume after popup/modal blocks and detachWindow suppresses PostMessageW" {
    var h: AppTestHarness = undefined;
    try h.init();
    defer h.deinit();

    const win_a: win.HWND = @ptrFromInt(0x1111);
    const win_b: win.HWND = @ptrFromInt(0x2222);
    const host = try h.attachDummyHost();
    const fg = FakeForeground.bindApp(&h.app, win_a);
    defer fg.end();

    // 1. wait_ns == 0 reaction scheduled before popup menu resumes via ReactionState.activity.
    h.app.reactions.generation = @enumFromInt(7);
    h.app.reactions.activity = .{ .sending = .{
        .job = .{
            .target = @intFromPtr(win_a),
            .video = "VidReact001".*,
            .page = "0123456789abcdef0123456789abcdef".*,
            .kind = 1,
            .count = 5,
            .interval = 0,
            .due_ns = 0,
        },
        .clock = try std.time.Timer.start(),
    } };
    try t.expect(app_reaction.scheduleReactionAdvanceNs(&h.app, @enumFromInt(7), 0));
    try t.expect(h.app.reactions.timer.armed == null);
    try t.expect(!h.app.reactions.sendingPtr().?.job.awaiting_worker);
    try t.expectEqual(@as(?app_state.ReactionGen, @enumFromInt(7)), h.app.events.advance_reaction);
    _ = h.app.events.pop();
    var stale_msg: win.MSG = undefined;
    while (win.PeekMessageW(&stale_msg, host, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE) != 0) {}
    h.app.events.acknowledgeWakeupMessage();
    FakeForeground.current = win_b;
    app_reaction.resumeReactionTimersAfterPopup(&h.app);
    try t.expect(!h.app.reactions.isSending());

    // 2. Reaction timer cancelled while blocked resumes automatically via reconcileRuntimeState.
    FakeForeground.current = @ptrFromInt(0x700);
    h.app.events.attachWindow(host);
    var clock = try std.time.Timer.start();
    h.app.reactions.setActivity(.{ .sending = .{
        .job = .{
            .target = 0x700,
            .video = "dQw4w9WgXcQ".*,
            .page = @splat('a'),
            .kind = 1,
            .count = 3,
            .interval = 5000,
            .due_ns = clock.read() + 5000 * std.time.ns_per_ms,
        },
        .clock = clock,
    } });
    h.app.reactions.timer.cancel(host);
    try t.expect(!h.app.reactions.timer.isArmed());

    app_state.reconcileRuntimeState(&h.app, false);
    try t.expect(h.app.reactions.timer.isArmed());
    h.app.reactions.timer.cancel(host);

    // 3. EventQueue.detachWindow blocks PostMessageW even when explicit_window is non-null.
    while (win.PeekMessageW(&stale_msg, host, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE) != 0) {}
    h.app.events.acknowledgeWakeupMessage();
    h.app.events.detachWindow();
    try t.expect(!h.app.events.push(host, .drain));
    var msg: win.MSG = undefined;
    try t.expectEqual(@as(win.BOOL, 0), win.PeekMessageW(&msg, host, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE));
}
