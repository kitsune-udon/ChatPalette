//! Level 7 desktop host and lifecycle unit/desktop test suite.
//! Compiled only under `zig test` via `src/desktop/main.zig`.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const shortcuts = @import("shortcuts.zig");
const operations = @import("operations.zig");
const feedback = @import("reaction_progress.zig");
const reaction_registration = @import("reaction_registration.zig");
const Preparation = reaction_registration.Preparation;
const transport = @import("worker_client");
const transport_test = @import("worker_client_test_support");
const instance = @import("instance.zig");
const storage = @import("storage");
const view = @import("palette.zig");
const management = @import("management.zig");
const diagnostic = @import("diagnostics.zig");
const messages = @import("app_messages.zig");
const host_bridge = @import("host_bridge.zig");
const interaction = @import("interaction_state.zig");
const test_support = @import("test_support.zig");
const app_state = @import("app_state.zig");
const app_settings = @import("app_settings.zig");
const app_jobs = @import("app_jobs.zig");
const app_input = @import("app_input.zig");
const app_reactions = @import("app_reactions.zig");
const app_tray = @import("app_tray.zig");
const main = @import("main.zig");
const version = @import("app_info").version;

const allocator = app_state.allocator;
const App = app_state.App;
const advance_reaction_message = app_reactions.advance_reaction_message;
const hookFailureMessage = messages.hookFailureMessage;
const saveFailureMessage = messages.saveFailureMessage;
const worker_exit_notice = app_state.worker_exit_notice;
const menu_open = main.menu_open;
const menu_quit = main.menu_quit;
const menu_restart = main.menu_restart;
const menu_manage = main.menu_manage;
const menu_keys = main.menu_keys;
const menu_help = main.menu_help;
const menu_diag = main.menu_diag;
const menu_import = main.menu_import;
const menu_export = main.menu_export;
const menu_capture = main.menu_capture;
const menu_check = main.menu_check;
const menu_reaction_result = main.menu_reaction_result;
const attachHost = main.attachHost;
const openApp = main.openApp;
const contextMenu = main.contextMenu;
const reactionMenu = main.reactionMenu;
const menuCommand = main.menuCommand;
const keyboardContext = main.keyboardContext;
const shortcut = main.shortcut;
const messageHandler = main.messageHandler;
const handleHostMessage = main.handleHostMessage;
const dispatch = main.dispatch;

const FakeForeground = struct {
    threadlocal var current: win.HWND = null;

    fn read() callconv(.winapi) win.HWND {
        return current;
    }
};

test "spec_constants worker_acquisition_failure_count matches LifecycleProbe.Acquisition" {
    try @import("test_mode.zig").requireHeadless();
    const sc = @import("spec_constants");
    try std.testing.expectEqual(sc.worker_acquisition_failure_count, std.meta.tags(transport_test.LifecycleProbe.Acquisition).len);
}

test "desktop: verify_for_save channel check does not clobber Management.notice" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(home);
    const path = try std.fs.path.join(t.allocator, &.{ home, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    var app: App = .{
        .executable = windows.wide("verify-notice-fixture.exe"),
        .db = &db,
        .snapshot = try db.load(t.allocator),
        .history = storage.LibraryHistory.init(t.allocator),
        .running_digest = null,
    };
    defer app.deinit();
    attachHost(&app);
    try app.ui.manager.open(null, &db, &app.snapshot, &app.history);
    app.ui.manager.host_sink = app.managementSink();
    app.ui.manager.setNotice("保持すべき管理通知");
    const before = try windows.text(app.ui.manager.notice, t.allocator);
    defer t.allocator.free(before);
    try t.expectEqualStrings("通知：保持すべき管理通知", before);

    // Calling startChannelVerifyForSave when worker cannot start (missing browser target)
    // must never replace Management.notice with channel_lookup_notice.
    const started = app_jobs.startChannelVerifyForSave(&app, null, 0, "p1", "Caster");
    try t.expect(!started);
    try t.expect(!app.ui.manager.lookup_notice_active);
}

test "diagnostics publish version and runtime conditions without sharing user data" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    const heap = testing.allocator;
    const body = "PRIVATE-DANMAKU-BODY-5C23";
    const url = "https://www.youtube.com/watch?v=Private0099";
    const name = "PRIVATE-CHANNEL-NAME-5C23";
    const settings_path = "C:\\PRIVATE-SETTINGS-5C23\\settings.db";
    const install_name = "PRIVATE-INSTALL-5C23.exe";
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    try directory.dir.writeFile(.{ .sub_path = install_name, .data = "startup binary bytes" });
    const path = try directory.dir.realpathAlloc(heap, install_name);
    defer heap.free(path);
    const executable = try std.unicode.utf8ToUtf16LeAllocZ(heap, path);
    defer heap.free(executable);
    var stored_path = settings_path.*;
    var db: storage.Store = undefined;
    db.path = &stored_path;

    const detail = body ++ "\r\n" ++ url ++ "\r\n" ++ name ++ "\r\n" ++ settings_path;
    var app: App = .{
        .executable = executable,
        .db = &db,
        .snapshot = .{
            .arena = std.heap.ArenaAllocator.init(heap),
            .data = .{
                .profiles = &.{.{ .id = "caster", .name = name, .channel = "/@secret-caster" }},
                .shared_items = &.{.{ .id = "shared", .name = "合成弾幕", .text = body }},
            },
        },
        .history = undefined,
        .running_digest = (try messages.readExecutableFingerprint(executable)).digest,
        .diag = .{
            .mode = .reaction_send,
            .state = .menu_closed,
            .elapsed_ms = 1234,
        },
        .reactions = .{
            .result = feedback.Result.init(.unknown, null, detail),
        },
    };
    defer app.snapshot.deinit();
    defer if (app.reactions.result) |result| result.deinit();

    var buffer: [1024]u8 = undefined;
    const published = try app.diagnosticSnapshot(5000).format(&buffer, version);
    try testing.expect(std.mem.startsWith(u8, published, "ChatPalette " ++ version ++ "\r\n"));
    for ([_][]const u8{
        "起動時の配布物と一致",
        "直近の操作 reaction_send",
        "結果 menu_closed",
        "処理時間 1234 ms",
        "リアクション 終了 (finished)",
        "再起動は現在の展開先の ChatPalette.exe",
    }) |expected| try testing.expect(std.mem.indexOf(u8, published, expected) != null);
    for ([_][]const u8{ body, url, name, settings_path, install_name, path, "/@secret-caster" }) |private| {
        try testing.expect(std.mem.indexOf(u8, published, private) == null);
    }

    // Unknown protocol values are summarized rather than copied as text.
    app.diag.state = diagnostic.State.fromWorker(detail);
    const sanitized = try app.diagnosticSnapshot(5000).format(&buffer, version);
    try testing.expect(std.mem.indexOf(u8, sanitized, "結果 unknown") != null);
    try testing.expect(std.mem.indexOf(u8, sanitized, body) == null);
    try testing.expectEqual(diagnostic.Browser.unselected, diagnostic.Browser.fromName(url));

    try directory.dir.writeFile(.{ .sub_path = install_name, .data = "replaced binary bytes" });
    try testing.expectEqual(diagnostic.Distribution.modified, app.diagnosticSnapshot(5000).distribution);
    app.executable = windows.wide("");
    try testing.expectEqual(diagnostic.Distribution.disk_unknown, app.diagnosticSnapshot(5000).distribution);
    app.running_digest = null;
    try testing.expectEqual(diagnostic.Distribution.running_unknown, app.diagnosticSnapshot(5000).distribution);
}

test "desktop: a page acknowledgement requires the expected video and reports the rejection" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    var app: App = .{
        .executable = windows.wide(""),
        .db = undefined,
        .snapshot = .{ .arena = std.heap.ArenaAllocator.init(testing.allocator), .data = .{} },
        .history = undefined,
        .running_digest = null,
        .diag = .{ .mode = .verify_chat },
    };
    defer app.snapshot.deinit();
    try app.ui.palette.open(null);
    defer app.ui.palette.close();
    const expected = operations.videoId("ZigTest0001").?;
    const accepted = try transport.Reply.initBinary(testing.allocator, 1, 0, .ok, "ZigTest0001", "", "", "", null);
    defer accepted.deinit();
    try testing.expect(app_input.pageReplySucceeded(&app, &accepted, expected, .ok));
    for ([_][]const u8{ "ZigTest0002", "" }) |video| {
        const mismatch = try transport.Reply.initBinary(testing.allocator, 1, 0, .ok, video, "", "", "", null);
        defer mismatch.deinit();
        try testing.expect(!app_input.pageReplySucceeded(&app, &mismatch, expected, .ok));
        try testing.expectEqual(diagnostic.State.changed, app.diagnosticSnapshot(0).state);
        const notice = try windows.text(app.ui.palette.message, testing.allocator);
        defer testing.allocator.free(notice);
        try testing.expectEqualStrings("動画・タブ・ウィンドウが切り替わりました。", notice);
    }
    for ([_]struct { frame_s: @import("worker_frame").State, diag_s: diagnostic.State }{
        .{ .frame_s = .wrong_input, .diag_s = .wrong_input },
        .{ .frame_s = .wrong_window, .diag_s = .wrong_window },
        .{ .frame_s = .changed, .diag_s = .changed },
        .{ .frame_s = .unavailable, .diag_s = .unavailable },
        .{ .frame_s = .unknown, .diag_s = .unknown },
    }) |pair| {
        const rejected = try transport.Reply.initBinary(testing.allocator, 1, 0, pair.frame_s, "ZigTest0001", "", "", "", null);
        defer rejected.deinit();
        try testing.expect(!app_input.pageReplySucceeded(&app, &rejected, expected, .ok));
        try testing.expectEqual(pair.diag_s, app.diagnosticSnapshot(0).state);
        if (pair.diag_s == .wrong_window) {
            const notice = try windows.text(app.ui.palette.message, testing.allocator);
            defer testing.allocator.free(notice);
            try testing.expectEqualStrings("操作先のブラウザーを最前面にして、やり直してください。", notice);
        }
    }
}

test "desktop: palette operation buttons follow the worker wait, search publication and stop" {
    try @import("test_mode.zig").requireDesktop();
    const Probe = struct {
        const inspect = win.WM_APP + 155;
        var observed_waits: usize = 0;
        var observed_draws: usize = 0;
        var blocked = true;

        fn buttons(p: *const view.Palette, insert: bool, options: bool) bool {
            return (win.IsWindowEnabled(p.insert_button) != 0) == insert and
                (win.IsWindowEnabled(p.start_button) != 0) == options and
                (win.IsWindowEnabled(p.save_defaults) != 0) == options;
        }

        fn click(p: *const view.Palette) void {
            for ([_]win.HWND{ p.insert_button, p.start_button, p.save_defaults }) |button| {
                _ = win.SendMessageW(p.window, win.WM_COMMAND, @intCast(win.GetDlgCtrlID(button)), @bitCast(@intFromPtr(button)));
            }
        }

        fn host(hwnd: win.HWND, message: win.UINT, w: win.WPARAM, l: win.LPARAM, _: usize, ref: usize) callconv(.winapi) win.LRESULT {
            if (message == inspect) {
                const app: *App = @ptrFromInt(ref);
                const p = &app.ui.palette;
                observed_waits += 1;
                blocked = blocked and buttons(p, false, false);
                windows.setText(p.search, "absent");
                windows.setText(p.search, "");
                blocked = blocked and buttons(p, false, false);
                click(p);
                return 0;
            }
            return windows.DefSubclassProc(hwnd, message, w, l);
        }

        fn list(hwnd: win.HWND, message: win.UINT, w: win.WPARAM, l: win.LPARAM, _: usize, ref: usize) callconv(.winapi) win.LRESULT {
            if (message == windows.LVM_SETITEMCOUNT) {
                const app: *App = @ptrFromInt(ref);
                const p = &app.ui.palette;
                observed_draws += 1;
                blocked = blocked and buttons(p, false, false);
                click(p);
            }
            return windows.DefSubclassProc(hwnd, message, w, l);
        }

        fn simulateAsyncJob(app: *App, fail: bool) !void {
            app.async_worker.active.store(true, .release);
            app_reactions.syncOperationButtons(app);
            if (win.PostMessageW(app.window, inspect, 0, 0) == 0) return error.PostTestMessage;
            var msg: win.MSG = undefined;
            if (win.PeekMessageW(&msg, app.window, inspect, inspect, win.PM_REMOVE) != 0) dispatch(app, &msg);
            app.async_worker.active.store(false, .release);
            const outcome: transport.AsyncClient.Outcome = if (fail)
                .{ .failed = error.ReadWorkerReply }
            else
                .{ .reply = try transport.Reply.initBinary(allocator, 1, 0, .ok, "", "", "", "", null) };
            const sim_job: app_jobs.ActiveJob = .{
                .request_id = 1,
                .mode = .browser_context,
                .state = .stopping_worker,
            };
            const sim_done: transport.AsyncClient.Completed = .{
                .request_id = 1,
                .mode = .browser_context,
                .outcome = outcome,
                .elapsed_ms = 0,
            };
            const res = app_jobs.validateCompletedReply(app, &sim_job, &sim_done);
            app_reactions.syncOperationButtons(app);
            if (res) |reply| {
                reply.deinit();
            } else |err| return err;
        }
    };
    var app: App = .{ .executable = windows.wide("fixture"), .db = undefined, .snapshot = undefined, .history = undefined, .running_digest = null };
    var sink: test_support.TestSink = .{};
    app.window = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 10, 10, null, null, win.GetModuleHandleW(null), null) orelse return error.CreateTestWindow;
    defer _ = win.DestroyWindow(app.window);
    defer app.queue.deinit(allocator);
    try app.ui.palette.open(app.window);
    app.ui.palette.host_sink = sink.paletteSink();
    defer app.ui.palette.close();
    try std.testing.expect(windows.SetWindowSubclass(app.window, Probe.host, 87, @intFromPtr(&app)) != 0);
    defer _ = windows.RemoveWindowSubclass(app.window, Probe.host, 87);
    try std.testing.expect(windows.SetWindowSubclass(app.ui.palette.list, Probe.list, 87, @intFromPtr(&app)) != 0);
    defer _ = windows.RemoveWindowSubclass(app.ui.palette.list, Probe.list, 87);
    const data: storage.Data = .{ .shared_items = &.{.{ .id = "fixture", .name = "one", .text = "text", .slot = 0 }} };
    app.ui.palette.resetReaction(data.preferences);
    app.ui.palette.refresh(data);
    try std.testing.expect(Probe.buttons(&app.ui.palette, true, true));
    windows.setText(app.ui.palette.search, "absent");
    try std.testing.expect(Probe.buttons(&app.ui.palette, false, true));
    windows.setText(app.ui.palette.search, "");
    try Probe.simulateAsyncJob(&app, false);
    try std.testing.expect(Probe.buttons(&app.ui.palette, true, true));
    try std.testing.expectError(error.ReadWorkerReply, Probe.simulateAsyncJob(&app, true));
    try std.testing.expect(Probe.buttons(&app.ui.palette, true, true));
    try app.queue.enqueue(allocator, .{ .action = .chat_focus, .window = 1 }, 0, null);
    app_reactions.syncOperationButtons(&app);
    try std.testing.expect(Probe.buttons(&app.ui.palette, false, false));
    app_reactions.stop(&app);
    try std.testing.expect(Probe.buttons(&app.ui.palette, true, true));
    defer app.ui.reaction_progress.close();
    defer if (app.reactions.result) |result| result.deinit();
    app.reactions.activity = .{ .sending = .{
        .job = .{ .target = 1, .video = "Fixture0001".*, .page = @splat(0), .kind = 1, .count = 5, .interval = 200 },
        .clock = try std.time.Timer.start(),
    } };
    app_reactions.updateReactionButtons(&app);
    try std.testing.expect(Probe.buttons(&app.ui.palette, false, false) and win.IsWindowEnabled(app.ui.palette.stop_button) != 0);
    app_reactions.stop(&app);
    try std.testing.expect(Probe.buttons(&app.ui.palette, true, true) and win.IsWindowEnabled(app.ui.palette.stop_button) == 0);
    try std.testing.expect(Probe.observed_waits == 2 and Probe.observed_draws >= 4 and Probe.blocked and sink.insert_count == 0 and sink.reaction_count == 0);
}

fn expectModeless(condition: bool, comptime message: []const u8, args: anytype) !void {
    if (condition) return;
    std.debug.print("Modeless document check: " ++ message ++ "\n", args);
    return error.TestUnexpectedResult;
}

test "desktop: modeless diagnostics and reaction details leave waiting and palette ownership intact" {
    try @import("test_mode.zig").requireDesktop();
    const ActivationProbe = struct {
        threadlocal var activated: win.HWND = null;

        fn observe(code: c_int, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
            if (code == win.HCBT_ACTIVATE) activated = @ptrFromInt(wparam);
            return win.CallNextHookEx(null, code, wparam, lparam);
        }
    };
    const CopyProbe = struct {
        shown: []const u8,
        copied_snapshot: bool = false,

        fn observe(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: win.UINT_PTR, context: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            if (message != win.WM_COPY) return windows.DefSubclassProc(hwnd, message, wparam, lparam);
            const self: *@This() = @ptrFromInt(context);
            const text = windows.text(hwnd, std.testing.allocator) catch return 0;
            defer std.testing.allocator.free(text);
            self.copied_snapshot = std.mem.eql(u8, self.shown, text);
            return 0; // Observe the native copy request without writing the clipboard.
        }
    };
    const t = std.testing;
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);
    const path = try std.fs.path.join(t.allocator, &.{ root, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    try db.save(.{ .preferences = .{ .auto_mode = false } });
    var wc = std.mem.zeroes(win.WNDCLASSW);
    wc.hInstance = win.GetModuleHandleW(null);
    wc.lpszClassName = windows.wide("ChatPalette.ModelessInformationTest");
    wc.lpfnWndProc = messageHandler;
    if (win.RegisterClassW(&wc) == 0) return error.RegisterInformationHost;
    defer _ = win.UnregisterClassW(wc.lpszClassName, wc.hInstance);
    var app: App = .{
        .executable = windows.wide("information-fixture.exe"),
        .db = &db,
        .snapshot = try db.load(t.allocator),
        .history = storage.LibraryHistory.init(t.allocator),
        .running_digest = null,
    };
    var live = true;
    defer if (live) app.deinit();
    attachHost(&app);
    app.window = win.CreateWindowExW(0, wc.lpszClassName, windows.wide(""), 0, 0, 0, 1, 1, null, null, wc.hInstance, &app) orelse
        return error.CreateInformationHost;
    try app.ui.palette.open(app.window);
    app.ui.palette.host_sink = app.paletteSink();
    const palette = app.ui.palette.window;
    const target = app.window;
    app.target = target;
    app.startup_ready = true;
    app.presentExisting();
    try t.expect(win.IsWindowVisible(palette) != 0);
    try t.expectEqual(target, app.target);
    app.reactions.activity = .{ .preparing = .{
        .mode = .reaction_capture,
        .target = windows.number(target),
        .video = "ZigTest0001".*,
        .page = @splat('a'),
        .generation = app.reactions.generation,
        .due = win.GetTickCount64() + 60_000,
    } };
    // Capture activation on this GUI thread, independently of other desktop windows.
    const activation_hook = win.SetWindowsHookExW(win.WH_CBT, @ptrCast(&ActivationProbe.observe), null, win.GetCurrentThreadId()) orelse
        return error.InstallDocumentActivationProbe;
    defer _ = win.UnhookWindowsHookEx(activation_hook);
    ActivationProbe.activated = null;
    app.presentExisting();
    try t.expect(ActivationProbe.activated == null and app.reactions.activity == .preparing and app.target == target);
    menuCommand(&app, menu_diag);
    const diagnostics_window = app.ui.diagnostic_view.dialog.window orelse return error.ShowDiagnosticView;
    try expectModeless(ActivationProbe.activated == null, "diagnostic display activated window {x}", .{windows.number(ActivationProbe.activated)});
    const diagnostic_edit = win.GetDlgItem(diagnostics_window, 100);
    const registration_text = try windows.text(diagnostic_edit, t.allocator);
    defer t.allocator.free(registration_text);
    try expectModeless(std.mem.indexOf(u8, registration_text, "(waiting)") != null, "registration snapshot omitted waiting", .{});
    try expectModeless(!app.isModal() and app.reactions.activity == .preparing and !app.canEdit(), "registration changed after opening diagnostics: modal={} preparation={} allowed={}", .{ app.isModal(), app.reactions.activity == .preparing, app.canEdit() });
    const owner = win.GetWindow(diagnostics_window, win.GW_OWNER);
    try expectModeless(owner == palette and win.IsWindowEnabled(palette) != 0, "diagnostics owner: palette={x} owner={x} enabled={d}", .{ windows.number(palette), windows.number(owner), win.IsWindowEnabled(palette) });

    app.reactions.activity = .{ .sending = .{
        .job = .{
            .target = windows.number(target),
            .video = "ZigTest0001".*,
            .page = @splat('a'),
            .kind = 1,
            .count = 3,
            .interval = 2000,
            .due_ns = 60 * std.time.ns_per_s,
        },
        .clock = try std.time.Timer.start(),
    } };
    app.async_worker.active.store(true, .release);
    app.diag.mode = .reaction_send;
    app.diag.state = .menu_closed;
    menuCommand(&app, menu_diag);
    try t.expectEqual(diagnostics_window, app.ui.diagnostic_view.dialog.window);
    try expectModeless(app.isWorkerActive() and app.reactions.sendingPtr().?.job.completed == 0 and !app.reactions.sendingPtr().?.job.active_request, "reopening diagnostics changed an active worker or send", .{});
    app.async_worker.active.store(false, .release);
    _ = win.SendMessageW(diagnostics_window, win.WM_COMMAND, 4, 0);
    const shown = try windows.text(diagnostic_edit, t.allocator);
    defer t.allocator.free(shown);
    try expectModeless(std.mem.indexOf(u8, shown, "結果 menu_closed") != null and std.mem.indexOf(u8, shown, "(waiting)") != null, "refreshed diagnostics omitted result or waiting", .{});
    var copy: CopyProbe = .{ .shown = shown };
    try expectModeless(windows.SetWindowSubclass(diagnostic_edit, CopyProbe.observe, 93, @intFromPtr(&copy)) != 0, "diagnostic edit subclass could not be installed", .{});
    app.diag.state = .changed;
    _ = win.SendMessageW(diagnostics_window, win.WM_COMMAND, 3, 0);
    _ = windows.RemoveWindowSubclass(diagnostic_edit, CopyProbe.observe, 93);
    try expectModeless(copy.copied_snapshot and !app.queue.busy() and !app.isModal() and app.target == target, "diagnostic copy: snapshot={} queue_busy={} modal={} target_preserved={}", .{ copy.copied_snapshot, app.queue.busy(), app.isModal(), app.target == target });

    ActivationProbe.activated = null;
    menuCommand(&app, menu_reaction_result);
    const result_window = app.ui.reaction_details.dialog.window orelse return error.ShowReactionDetails;
    try expectModeless(ActivationProbe.activated == null, "reaction details activated window {x}", .{windows.number(ActivationProbe.activated)});
    try expectModeless(win.IsWindowEnabled(win.GetDlgItem(result_window, 3)) == 0, "copy enabled with no reaction result", .{});
    try expectModeless(app.reactions.isSending() and app.reactions.sendingPtr().?.job.completed == 0, "showing previous result changed the waiting send", .{});
    app.reactions.activity = .idle;
    app.reactions.result = feedback.Result.init(.wrong_window, null, "fixture detail");
    menuCommand(&app, menu_reaction_result);
    try t.expectEqual(result_window, app.ui.reaction_details.dialog.window);
    const result_text = try windows.text(win.GetDlgItem(result_window, 100), t.allocator);
    defer t.allocator.free(result_text);
    try expectModeless(std.mem.indexOf(u8, result_text, "fixture detail") != null and win.IsWindowEnabled(win.GetDlgItem(result_window, 3)) != 0, "reaction result did not refresh its text and copy action", .{});
    menuCommand(&app, menu_help);
    const help_window = app.ui.help.dialog.window orelse return error.ShowModelessHelp;
    app.foreground_reader = FakeForeground.read;
    defer FakeForeground.current = null;
    for ([_]win.HWND{ diagnostics_window, result_window, help_window }) |document_window| {
        _ = win.ShowWindow(palette, win.SW_HIDE);
        // Drive the real shortcut path with the foreground snapshot a hook would supply.
        const event: shortcuts.Event = .{ .action = .palette, .window = windows.number(document_window) };
        FakeForeground.current = palette;
        shortcut(&app, event);
        try t.expect(!app.queue.busy());
        FakeForeground.current = document_window;
        shortcut(&app, event);
        var posted: win.MSG = undefined;
        if (win.PeekMessageW(&posted, app.window, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE) == 0 or
            posted.message != host_bridge.wm_host_event) return error.ModelessPaletteShortcutNotPosted;
        dispatch(&app, &posted);
        try expectModeless(win.IsWindowVisible(palette) != 0 and win.IsWindowVisible(document_window) != 0, "palette shortcut visibility: from_diagnostic={} palette={d} document={d}", .{ document_window == diagnostics_window, win.IsWindowVisible(palette), win.IsWindowVisible(document_window) });
        try expectModeless(app.target == target and !app.isModal(), "palette shortcut changed target or installed a modal lock", .{});
    }

    app_jobs.quit(&app, false);
    try expectModeless(app.isQuitting(), "normal app quit did not begin with documents visible", .{});
    try t.expectEqual(@as(?win.WPARAM, 0), testTakeQuitMessage(&app));
    app.deinit();
    live = false;
    try expectModeless(win.IsWindow(diagnostics_window) == 0 and win.IsWindow(result_window) == 0 and
        win.IsWindow(help_window) == 0 and win.IsWindow(palette) == 0, "normal app quit left a document or palette alive", .{});
}

test "desktop: context menu omits controls already present on the active screen" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    const hasCommand = struct {
        fn check(menu: win.HMENU, id: u16) bool {
            const count = win.GetMenuItemCount(menu);
            if (count <= 0) return false;
            for (0..@intCast(count)) |index| {
                if (win.GetMenuItemID(menu, @intCast(index)) == id) return true;
            }
            return false;
        }
    }.check;

    const tray = app_tray.buildContextMenu(.tray) orelse return error.CreateTrayMenu;
    defer _ = win.DestroyMenu(tray);
    try t.expect(hasCommand(tray, menu_open));
    try t.expect(hasCommand(tray, menu_manage));
    try t.expect(hasCommand(tray, menu_keys));
    try t.expect(hasCommand(tray, menu_capture));
    try t.expect(hasCommand(tray, menu_check));
    try t.expect(hasCommand(tray, menu_reaction_result));
    try t.expect(hasCommand(tray, menu_help));

    const palette = app_tray.buildContextMenu(.palette) orelse return error.CreatePaletteMenu;
    defer _ = win.DestroyMenu(palette);
    try t.expect(!hasCommand(palette, menu_open));
    try t.expect(!hasCommand(palette, menu_manage));
    try t.expect(!hasCommand(palette, menu_capture));
    try t.expect(!hasCommand(palette, menu_check));
    try t.expect(!hasCommand(palette, menu_reaction_result));
    try t.expect(hasCommand(palette, menu_keys));
    try t.expect(hasCommand(palette, menu_help));
    try t.expect(hasCommand(palette, menu_diag));
    try t.expect(hasCommand(palette, menu_import));
    try t.expect(hasCommand(palette, menu_export));
    try t.expect(hasCommand(palette, menu_restart));
    try t.expect(hasCommand(palette, menu_quit));

    const manage = app_tray.buildContextMenu(.management) orelse return error.CreateManagementMenu;
    defer _ = win.DestroyMenu(manage);
    try t.expect(!hasCommand(manage, menu_open));
    try t.expect(!hasCommand(manage, menu_manage));
    try t.expect(hasCommand(manage, menu_keys));
    try t.expect(hasCommand(manage, menu_capture));
    try t.expect(hasCommand(manage, menu_check));
    try t.expect(hasCommand(manage, menu_reaction_result));
    try t.expect(hasCommand(manage, menu_help));
}

test "desktop: modeless help stays independent while non-nested shortcut editing locks and restores palette" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);
    const path = try std.fs.path.join(t.allocator, &.{ root, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    var app: App = .{
        .executable = windows.wide("modeless-help-fixture.exe"),
        .db = &db,
        .snapshot = try db.load(t.allocator),
        .history = storage.LibraryHistory.init(t.allocator),
        .running_digest = null,
    };
    defer app.deinit();
    attachHost(&app);
    const module = win.GetModuleHandleW(null);
    app.window = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, module, null) orelse
        return error.CreateModelessHelpHost;
    try app.ui.palette.open(app.window);
    app.ui.palette.host_sink = app.paletteSink();
    const parent = app.ui.palette.window;
    _ = win.ShowWindow(parent, win.SW_SHOWNOACTIVATE);
    menuCommand(&app, menu_help);
    const help_window = app.ui.help.dialog.window orelse return error.ShowModelessHelp;
    try t.expect(win.GetDlgItem(help_window, 5) == null);
    const document_control = win.GetDlgItem(help_window, 100) orelse return error.MissingHelpDocument;
    const owner = win.GetWindow(help_window, win.GW_OWNER);
    try expectModeless(owner == parent and win.IsWindowEnabled(parent) != 0 and app.canEdit(), "help owner: parent={x} owner={x} enabled={d} allowed={}", .{ windows.number(parent), windows.number(owner), win.IsWindowEnabled(parent), app.canEdit() });

    // Option 6B: menu_keys opens ShortcutDialog without blocking in a nested message loop.
    menuCommand(&app, menu_keys);
    const editor = app.ui.shortcuts.window orelse return error.MissingShortcutEditor;
    try expectModeless(app.ui.shortcuts.isOpen() and app.isModal() and !app.canEdit(), "shortcut dialog did not activate modal lock", .{});
    try expectModeless(win.IsWindowEnabled(parent) == 0 and win.GetWindow(editor, win.GW_OWNER) == parent, "shortcut dialog did not lock parent", .{});
    try t.expectEqual(editor, app.ui.shortcuts.windowAwayFrom(parent));
    try t.expect(win.GetDlgItem(editor, 200) == null);
    windows.setText(win.GetDlgItem(editor, 100), "^+F12");
    _ = win.SendMessageW(editor, win.WM_COMMAND, 1, 0);
    _ = win.SendMessageW(editor, win.WM_CLOSE, 0, 0);
    try expectModeless(!app.ui.shortcuts.isOpen() and win.IsWindow(editor) == 0 and app.canEdit() and !app.isModal(), "shortcut editor did not release its modal ownership", .{});
    try t.expect(win.IsWindowEnabled(parent) != 0 and win.IsWindowVisible(help_window) != 0);
    try t.expectEqual(document_control, win.GetDlgItem(help_window, 100));
    var persisted = try db.load(t.allocator);
    defer persisted.deinit();
    try t.expectEqualStrings("^+F12", persisted.data.preferences.shortcut_keys[0]);
    try t.expectEqualStrings("^+F12", app.snapshot.data.preferences.shortcut_keys[0]);

    const other = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), win.WS_OVERLAPPEDWINDOW, 0, 0, 1, 1, null, null, module, null) orelse
        return error.CreateAlternateHelpWindow;
    defer _ = win.DestroyWindow(other);
    _ = win.ShowWindow(other, win.SW_SHOW);
    _ = win.SetForegroundWindow(other);
    const foreground = win.GetForegroundWindow();
    _ = win.SendMessageW(help_window, win.WM_CLOSE, 0, 0);
    if (foreground == other) try t.expectEqual(other, win.GetForegroundWindow());
    try expectModeless(win.IsWindowVisible(help_window) == 0 and win.IsWindowEnabled(parent) != 0, "help close: visible={d} parent_enabled={d}", .{ win.IsWindowVisible(help_window), win.IsWindowEnabled(parent) });
    menuCommand(&app, menu_help);
    const reopened = app.ui.help.dialog.window orelse return error.ReopenModelessHelp;
    try expectModeless(win.GetWindow(reopened, win.GW_OWNER) == parent and win.IsWindowVisible(reopened) != 0, "reopened help owner or visibility changed", .{});
    app.ui.help.close();
    try expectModeless(win.IsWindow(reopened) == 0 and win.IsWindowEnabled(parent) != 0, "destroying help left a window or parent lock", .{});
}

test "desktop: management channel lookup distinguishes current failures and drops obsolete notifications" {
    try @import("test_mode.zig").requireDesktop();
    const Case = enum { no_target, no_result, network, metadata, automation, deadline, transport_error, timeout, changed_page, retargeted, stopped };
    const t = std.testing;
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);
    const path = try std.fs.path.join(t.allocator, &.{ root, "settings.db" });
    defer t.allocator.free(path);
    var db = try storage.Store.openForTest(t.allocator, path);
    defer db.close();
    var app: App = .{
        .executable = windows.wide("channel-lookup-fixture.exe"),
        .db = &db,
        .snapshot = try db.load(t.allocator),
        .history = storage.LibraryHistory.init(t.allocator),
        .running_digest = null,
    };
    defer app.deinit();
    attachHost(&app);
    app.window = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.CreateChannelLookupHost;
    const alternate = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.CreateAlternateChannelTarget;
    defer _ = win.DestroyWindow(alternate);
    try app.ui.manager.open(app.window, &db, &app.snapshot, &app.history);
    app.ui.manager.host_sink = app.managementSink();
    var owner_pid: win.DWORD = 0;
    _ = win.GetWindowThreadProcessId(app.window, &owner_pid);
    const prior = "以前の管理通知";
    for ([_]struct { scenario: Case, expected: []const u8 }{
        .{ .scenario = .no_target, .expected = "通知：YouTubeを前面にし、Ctrl+Alt+Q でパレットを開いて連携してください。" },
        .{ .scenario = .no_result, .expected = "通知：チャンネルを確認できませんでした。YouTubeの動画を開いてやり直してください。" },
        .{ .scenario = .network, .expected = "通知：YouTubeから配信者情報を受け取れませんでした。" },
        .{ .scenario = .metadata, .expected = "通知：YouTubeから受け取った配信者情報を確認できませんでした。" },
        .{ .scenario = .deadline, .expected = "通知：配信者情報を時間内に取得できませんでした。もう一度お試しください。" },
        .{ .scenario = .automation, .expected = "通知：ブラウザーから動画情報を確認できませんでした。" },
        .{ .scenario = .transport_error, .expected = "通知：補助プロセスと通信できず、チャンネルを確認できませんでした。" },
        .{ .scenario = .timeout, .expected = "通知：チャンネルを確認する補助プロセスの応答が時間内に届きませんでした。" },
        .{ .scenario = .changed_page, .expected = prior },
        .{ .scenario = .retargeted, .expected = prior },
        .{ .scenario = .stopped, .expected = prior },
    }) |sample| {
        app.target = if (sample.scenario == .no_target) null else app.window;
        windows.setText(app.ui.manager.notice, prior);
        if (sample.scenario == .no_target) {
            app.ui.manager.linkFromPalette();
        } else {
            const origin_scope = try allocator.dupe(u8, "");
            app.active_job = .{
                .request_id = 1,
                .mode = .resolve,
                .generation = app.queue.generation,
                .state = .{ .resolve_channel = .{
                    .purpose = .{ .open_dialog = .{ .origin_scope = origin_scope, .return_to_palette = true } },
                    .lookup_origin = .{
                        .target = app.window,
                        .owner = owner_pid,
                        .foreground = win.GetForegroundWindow(),
                        .generation = app.queue.generation,
                    },
                    .manager_window = app.ui.manager.window,
                    .editor_generation = app.ui.manager.dialog.generation,
                } },
            };
            const outcome: transport.AsyncClient.Outcome = switch (sample.scenario) {
                .no_target => unreachable,
                .no_result => .{ .reply = try transport.Reply.initBinary(t.allocator, 1, 0, .unavailable, "", "", "", "unrecognized detail", null) },
                .network => .{ .reply = try transport.Reply.initBinary(t.allocator, 1, 0, .unavailable, "", "", "", "HttpResponseFailed", null) },
                .metadata => .{ .reply = try transport.Reply.initBinary(t.allocator, 1, 0, .unavailable, "", "", "", "MissingAuthor", null) },
                .automation => .{ .reply = try transport.Reply.initBinary(t.allocator, 1, 0, .unavailable, "", "", "", "AutomationUnavailable", null) },
                .deadline => .{ .reply = try transport.Reply.initBinary(t.allocator, 1, 0, .unavailable, "", "", "", "ResolveDeadlineExceeded", null) },
                .transport_error => .{ .failed = error.WorkerWaitFailed },
                .timeout => .{ .failed = error.WorkerTimeout },
                .changed_page => .{ .reply = try transport.Reply.initBinary(t.allocator, 1, 0, .changed, "", "", "", "old detail", null) },
                .retargeted => blk: {
                    app.target = alternate;
                    break :blk .{ .failed = error.WorkerWaitFailed };
                },
                .stopped => blk: {
                    app_reactions.stop(&app);
                    break :blk .{ .failed = error.WorkerTimeout };
                },
            };
            const done: transport.AsyncClient.Completed = .{
                .request_id = 1,
                .mode = .resolve,
                .outcome = outcome,
                .elapsed_ms = 5,
            };
            app_jobs.completeJob(&app, &done);
        }
        const notice = try windows.text(app.ui.manager.notice, t.allocator);
        defer t.allocator.free(notice);
        try t.expectEqualStrings(sample.expected, notice);
        try t.expect(!app.ui.manager.isEditing() and !app.isWorkerActive());
    }
    try t.expectEqual(@as(usize, 0), app.history.length);
}

test "slot lookup failures distinguish verification from a lost input acknowledgement" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var app: App = .{ .executable = windows.wide("fixture"), .snapshot = undefined, .db = undefined, .history = undefined, .running_digest = null };
    for ([_]struct { mode: transport.Mode, notice: []const u8 }{
        .{ .mode = .browser_context, .notice = "動画を確認できなかったため、弾幕は入力していません。 補助プロセスの要求失敗 WorkerTimeout" },
        .{ .mode = .verify_input, .notice = "入力欄を確認できなかったため、弾幕は入力していません。 補助プロセスの要求失敗 WorkerTimeout" },
        .{ .mode = .input_insert, .notice = "unknown" },
    }) |case| {
        const case_job: app_jobs.ActiveJob = .{
            .request_id = 1,
            .mode = case.mode,
            .state = .stopping_worker,
        };
        const case_done: transport.AsyncClient.Completed = .{
            .request_id = 1,
            .mode = case.mode,
            .outcome = .{ .failed = error.WorkerTimeout },
            .elapsed_ms = 0,
            .request_may_have_arrived = true,
        };
        try t.expectError(error.WorkerTimeout, app_jobs.validateCompletedReply(&app, &case_job, &case_done));
        var buffer: [512]u8 = undefined;
        try t.expectEqualStrings(case.notice, app.shortcutFailureNotice(true, error.WorkerTimeout, &buffer));
        try t.expectEqualStrings("unknown", app.shortcutFailureNotice(false, error.WorkerTimeout, &buffer));
        try t.expectEqual(case.mode, app.diag.mode.?);
        app.diag.worker_failure.?.cleanup = error.WorkerDidNotExit;
        try t.expectEqualStrings(worker_exit_notice, app.shortcutFailureNotice(true, error.WorkerTimeout, &buffer));
    }
}

test "desktop: desktop records the communication cause and an unconfirmed worker exit together" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;

    const heap = testing.allocator;
    const path = try std.fs.selfExePathAlloc(heap);
    defer heap.free(path);
    const executable = try std.unicode.utf8ToUtf16LeAllocZ(heap, path);
    defer heap.free(executable);
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const db_path = try std.fs.path.join(heap, &.{ root, "settings.db" });
    defer heap.free(db_path);
    var db = try storage.Store.openForTest(heap, db_path);
    defer db.close();
    var app: App = .{
        .executable = executable,
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
        .diag = .{
            .mode = .chat_focus,
            .state = .focused,
        },
    };
    defer app.deinit();
    try app.ui.palette.open(null);
    try app.ui.manager.open(null, &db, &app.snapshot, &app.history);

    // Exercise LifecycleProbe.requestWithUnconfirmedExit on transport_test.Client directly and feed its outcome into App.
    var client: transport_test.Client = .{};
    defer client.stop() catch {};
    var startup = std.mem.zeroes(win.STARTUPINFOW);
    startup.cb = @sizeOf(win.STARTUPINFOW);
    var child: win.PROCESS_INFORMATION = undefined;
    if (win.CreateProcessW(executable, null, null, null, 0, win.CREATE_SUSPENDED | win.CREATE_NO_WINDOW, null, null, &startup, &child) == 0)
        return error.FailedToCreateSuspendedTestWorker;
    client.process = child.hProcess;
    _ = win.CloseHandle(child.hThread);
    client.channel.pipe = win.CreateEventW(null, 0, 0, null) orelse return error.FailedToCreateTestWorkerEndpoint;
    client.channel.ready_event = win.CreateEventW(null, 0, 0, null) orelse return error.FailedToCreateTestWorkerEndpoint;

    const oversized = [_]u8{'x'} ** 32768;
    const fields = &.{transport.Field{ .name = "PageToken", .value = &oversized }};
    try testing.expectError(error.InvalidWorkerRequestSize, transport_test.LifecycleProbe.requestWithUnconfirmedExit(&client, heap, .{ .executable = executable }, .verify_input, fields, transport_test.signalPump));
    try testing.expectEqual(@as(u64, 1), client.sequence);
    try testing.expectEqual(child.hProcess, client.process);
    try testing.expectEqual(win.WAIT_OBJECT_0, win.WaitForSingleObject(client.process, 0));
    try testing.expect(client.channel.pipe == null and client.channel.ready_event == null);
    try testing.expectEqual(@as(?anyerror, error.WorkerDidNotExit), client.cleanup_failure);

    const verify_job: app_jobs.ActiveJob = .{
        .request_id = 1,
        .mode = .verify_input,
        .state = .stopping_worker,
    };
    const verify_done: transport.AsyncClient.Completed = .{
        .request_id = 1,
        .mode = .verify_input,
        .outcome = .{ .failed = error.InvalidWorkerRequestSize },
        .elapsed_ms = 1,
        .request_may_have_arrived = false,
        .cleanup_failure = client.cleanup_failure,
    };
    try testing.expectError(error.InvalidWorkerRequestSize, app_jobs.validateCompletedReply(&app, &verify_job, &verify_done));
    try testing.expect(app.canEdit());
    try testing.expect(win.IsWindowEnabled(app.ui.palette.window) != 0 and win.IsWindowEnabled(app.ui.manager.window) != 0);

    var buffer: [1024]u8 = undefined;
    const observed = try app.diagnosticSnapshot(win.GetTickCount64()).format(&buffer, version);
    for ([_][]const u8{ "直近の操作 verify_input", "結果 unavailable", "InvalidWorkerRequestSize", "WorkerDidNotExit" }) |expected|
        try testing.expect(std.mem.indexOf(u8, observed, expected) != null);
    try testing.expectEqual(feedback.Reason.unavailable, app.workerFailureReason(error.InvalidWorkerRequestSize));
    try testing.expect(app.cleanupNotice(error.InvalidWorkerRequestSize) != null);
    try testing.expect(app.cleanupNotice(error.WorkerBusy) == null);
    app.async_worker.active.store(true, .release);
    try testing.expectError(error.WorkerBusy, app.async_worker.submitTyped(heap, executable, .{ .reaction_check = .{ .hwnd = 0, .video = "", .page = "0123456789abcdef0123456789abcdef" } }));
    app.async_worker.active.store(false, .release);
    try testing.expectEqual(transport.Mode.verify_input, app.diag.mode.?);
    try testing.expectEqual(error.InvalidWorkerRequestSize, app.diag.worker_failure.?.cause);

    try client.stop();
    try testing.expect(client.process == null);

    // Async stop failure clears quitting/restarting and records stop_failure without posting WM_QUIT.
    for ([_]bool{ false, true }) |restarting| {
        app.lifecycle = if (restarting) .restarting else .quitting;
        app.active_job = .{ .request_id = 9, .mode = null, .state = .stopping_worker };
        const stop_done: transport.AsyncClient.Completed = .{
            .request_id = 9,
            .mode = null,
            .outcome = .{ .failed = error.WorkerDidNotExit },
            .elapsed_ms = 5,
        };
        app_jobs.completeJob(&app, &stop_done);
        try testing.expect(!app.isQuitting() and !app.isRestarting() and app.canEdit());
        const notice = try windows.text(app.ui.palette.message, heap);
        defer heap.free(notice);
        try testing.expectEqualStrings(if (restarting)
            "補助プロセスの終了を確認できませんでした。もう一度再起動してください。"
        else
            "補助プロセスの終了を確認できませんでした。もう一度終了してください。", notice);
    }
    const after_quit = try app.diagnosticSnapshot(win.GetTickCount64()).format(&buffer, version);
    for ([_][]const u8{ "InvalidWorkerRequestSize", "補助プロセスの終了失敗 WorkerDidNotExit" }) |expected|
        try testing.expect(std.mem.indexOf(u8, after_quit, expected) != null);

    app.diag.page = .{ .action = .chat_clear, .browser = .brave, .stage = .clear_keys, .state = .cleared, .elapsed_ms = 42 };
    const ctx_job: app_jobs.ActiveJob = .{
        .request_id = 10,
        .mode = .browser_context,
        .state = .stopping_worker,
    };
    const ctx_done: transport.AsyncClient.Completed = .{
        .request_id = 10,
        .mode = .browser_context,
        .outcome = .{ .reply = try transport.Reply.initBinary(heap, 10, 0, .ok, "", "", "", "", null) },
        .elapsed_ms = 2,
    };
    const reply = try app_jobs.validateCompletedReply(&app, &ctx_job, &ctx_done);
    defer reply.deinit();
    try testing.expectEqual(transport.Mode.browser_context, app.diag.mode.?);
    try testing.expectEqual(diagnostic.State.ok, app.diag.state.?);
    try testing.expect(app.diag.worker_failure == null and app.diag.stop_failure == null);
    const retained = try app.diagnosticSnapshot(win.GetTickCount64()).format(&buffer, version);
    for ([_][]const u8{ "直近の操作 browser_context\r\n結果 ok", "直近のページ操作 chat_clear", "ページ操作の処理段階 クリアキー送信", "ページ操作の結果 cleared", "ページ操作のブラウザー Brave" }) |expected|
        try testing.expect(std.mem.indexOf(u8, retained, expected) != null);
}

fn testTakeQuitMessage(app: ?*App) ?win.WPARAM {
    // The queue delivers PostQuitMessage after pending posted messages have been serviced.
    var message: win.MSG = undefined;
    while (win.PeekMessageW(&message, null, 0, 0, win.PM_REMOVE) != 0) {
        if (message.message == win.WM_QUIT) return message.wParam;
        if (app) |target_app| {
            dispatch(target_app, &message);
        } else {
            _ = win.TranslateMessage(&message);
            _ = win.DispatchMessageW(&message);
        }
    }
    return null;
}

test "a launch recall preserves active work and explicit close still drains it" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    var app: App = .{
        .executable = undefined,
        .db = undefined,
        .snapshot = undefined,
        .history = undefined,
        .running_digest = null,
    };
    defer app.queue.deinit(allocator);
    const lease = try app_jobs.InputLease.acquire(1, null);
    const cancel_handle = lease.cancellation.handle;
    app.active_job = .{
        .request_id = 1,
        .mode = .input_insert,
        .input_lease = lease,
        .state = .{ .shortcut = .{
            .ticket = .{ .command = .{ .event = .{ .action = .shared1, .window = 1 }, .generation = 0, .library = 0 } },
            .browser = .brave,
            .step = .commit_input,
        } },
    };
    defer if (app.active_job) |*job| {
        job.deinit();
        app.active_job = null;
    };

    app.ui.manager.dialog.lifecycle = .opening;
    _ = handleHostMessage(&app, null, win.WM_COMMAND, menu_restart, 0);
    try testing.expect(!app.isQuitting() and !app.isRestarting());
    app.ui.manager.dialog.lifecycle = .idle;
    _ = handleHostMessage(&app, null, win.WM_COMMAND, menu_restart, 0);
    try testing.expect(!app.isQuitting() and !app.isRestarting());
    try testing.expectEqual(@as(win.DWORD, win.WAIT_TIMEOUT), win.WaitForSingleObject(cancel_handle, 0));

    try app.queue.enqueue(allocator, .{ .action = .reaction, .window = 1 }, 0, null);
    const generation = app.queue.generation;
    _ = handleHostMessage(&app, null, win.WM_COMMAND, menu_restart, 0);
    try testing.expect(!app.isQuitting() and !app.isRestarting());
    try testing.expectEqual(@as(usize, 1), app.queue.pending.items.len);
    try testing.expectEqual(generation, app.queue.generation);
    try testing.expectEqual(@as(?win.WPARAM, null), testTakeQuitMessage(&app));

    app.startup_ready = true;
    app.target = @ptrFromInt(1);
    try testing.expectEqual(@as(win.LRESULT, 1), handleHostMessage(&app, null, instance.recall, @intFromEnum(instance.Request.quiet), 0));
    _ = handleHostMessage(&app, null, instance.present, 0, 0);
    try testing.expect(!app.isQuitting() and !app.isRestarting());
    try testing.expectEqual(@as(win.HWND, @ptrFromInt(1)), app.target);
    try testing.expectEqual(generation, app.queue.generation);
    try testing.expectEqual(@as(usize, 1), app.queue.pending.items.len);
    try testing.expectEqual(@as(win.DWORD, win.WAIT_TIMEOUT), win.WaitForSingleObject(cancel_handle, 0));

    _ = handleHostMessage(&app, null, win.WM_CLOSE, 0, 0);
    try testing.expect(app.isQuitting() and !app.isRestarting());
    try testing.expectEqual(@as(usize, 0), app.queue.pending.items.len);
    try testing.expectEqual(@as(win.DWORD, win.WAIT_OBJECT_0), win.WaitForSingleObject(cancel_handle, 0));
    try testing.expectEqual(@as(?win.WPARAM, null), testTakeQuitMessage(&app));
    if (app.active_job) |*job| {
        job.deinit();
        app.active_job = null;
    }
    app_jobs.finishQuit(&app);
    try testing.expectEqual(@as(?win.WPARAM, 0), testTakeQuitMessage(&app));
}

test "the idle restart menu requests an exit with restart intent" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    var app: App = .{
        .executable = undefined,
        .db = undefined,
        .snapshot = undefined,
        .history = undefined,
        .running_digest = null,
    };
    _ = handleHostMessage(&app, null, win.WM_COMMAND, menu_restart, 0);
    try testing.expect(app.isQuitting() and app.isRestarting());
    try testing.expectEqual(@as(?win.WPARAM, 0), testTakeQuitMessage(&app));
    try testing.expectEqual(@as(?win.WPARAM, null), testTakeQuitMessage(&app));
}

test "diagnostics derive phases from pending and live reaction work" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    var app: App = .{
        .executable = undefined,
        .db = undefined,
        .snapshot = undefined,
        .history = undefined,
        .running_digest = null,
    };
    defer app.queue.deinit(testing.allocator);
    try testing.expectEqual(diagnostic.Phase.idle, app.diagnosticReactionPhase(1000));
    try app.queue.enqueue(testing.allocator, .{ .action = .reaction, .window = 1 }, 0, null);
    try testing.expectEqual(diagnostic.Phase.queued, app.diagnosticReactionPhase(1000));

    app.reactions.activity = .{ .sending = .{
        .job = .{ .target = 1, .video = "Fixture0001".*, .page = @splat(0), .kind = 1, .count = 10, .interval = 200, .due_ns = 3000 * std.time.ns_per_ms },
        .clock = try std.time.Timer.start(),
    } };
    try testing.expectEqual(diagnostic.Phase.waiting, app.diagnosticReactionPhase(1000));
    app.reactions.sendingPtr().?.job.active_request = true;
    try testing.expectEqual(diagnostic.Phase.running, app.diagnosticReactionPhase(3000));
    app.reactions.sendingPtr().?.job.stop_requested = true;
    try testing.expectEqual(diagnostic.Phase.stopping, app.diagnosticReactionPhase(3000));
    app.reactions.activity = .idle;
    app.queue.cancel();

    app.reactions.activity = .{ .preparing = .{ .mode = .reaction_capture, .target = 1, .video = "Fixture0001".*, .page = @splat(0), .generation = 0, .due = 5000 } };
    try testing.expectEqual(diagnostic.Phase.waiting, app.diagnosticReactionPhase(4000));
    app.async_worker.active.store(true, .release);
    try testing.expectEqual(diagnostic.Phase.running, app.diagnosticReactionPhase(5000));
    app.reactions.generation += 1;
    try testing.expectEqual(diagnostic.Phase.stopping, app.diagnosticReactionPhase(5000));
    app.async_worker.active.store(false, .release);
    app.reactions.activity = .idle;
    app.reactions.result = feedback.Result.init(.stopped, null, "");
    defer app.reactions.result.?.deinit();
    try testing.expectEqual(diagnostic.Phase.finished, app.diagnosticReactionPhase(5000));
}

test "desktop: reaction progress preserves palette input and settings notices" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    var app: App = .{ .executable = undefined, .db = undefined, .snapshot = undefined, .history = undefined, .running_digest = null };
    try app.ui.palette.open(null);
    defer app.ui.palette.close();
    app.window = app.ui.palette.window;
    app.ui.palette.status("入力欄を確認してください。");
    app.ui.palette.loadReactionDefaults(.{});
    try app_reactions.openReactionProgress(&app, null);
    defer app.ui.reaction_progress.close();
    app_reactions.updateReactionProgress(&app, "リアクションの操作が完了しました。", .finished);
    const input_notice = try windows.text(app.ui.palette.message, testing.allocator);
    defer testing.allocator.free(input_notice);
    const reaction_notice = try windows.text(app.ui.palette.reaction_notice, testing.allocator);
    defer testing.allocator.free(reaction_notice);
    const settings_notice = try windows.text(app.ui.palette.settings_notice, testing.allocator);
    defer testing.allocator.free(settings_notice);
    try testing.expectEqualStrings("入力欄を確認してください。", input_notice);
    try testing.expectEqualStrings("リアクションの操作が完了しました。", reaction_notice);
    try testing.expectEqualStrings("標準設定を読み込みました。変更は今回の実行だけに適用します。", settings_notice);
}

test "desktop: a completed reaction does not suppress the next shortcut notice" {
    try @import("test_mode.zig").requireDesktop();
    var app: App = .{ .executable = undefined, .db = undefined, .snapshot = undefined, .history = undefined, .running_digest = null };
    try app.ui.palette.open(null);
    defer app.ui.palette.close();
    app.window = app.ui.palette.window;
    defer app.ui.status_tip.close();
    defer app.ui.reaction_progress.close();
    defer if (app.reactions.result) |result| result.deinit();
    try app_reactions.openReactionProgress(&app, null);
    try std.testing.expect(app.ui.reaction_progress.showChecked());
    app.report("このキーに弾幕が割り当てられていません。");
    try std.testing.expect(app.ui.status_tip.window == null);

    app_reactions.publishReactionResult(&app, null, .stopped, null, "");
    app.report("このキーに弾幕が割り当てられていません。");
    try std.testing.expect(win.IsWindowVisible(app.ui.status_tip.window) != 0);
    try std.testing.expect(win.IsWindowVisible(app.ui.reaction_progress.window) != 0);
    try std.testing.expectEqual(feedback.Reason.stopped, app.reactions.result.?.reason);

    app.ui.reaction_progress.anchor = app.window;
    app.reactions.activity = .{ .starting = .{
        .window = windows.number(app.ui.reaction_progress.window),
        .generation = app.queue.generation,
    } };
    try std.testing.expect(!app_reactions.failReactionStart(&app, null, .wrong_window, ""));
    try std.testing.expectEqual(app.ui.reaction_progress.window, app.ui.reaction_progress.anchor);
}

test "stop invalidates a reaction context even before a preparation or send job exists" {
    try @import("test_mode.zig").requireHeadless();
    var app: App = .{
        .executable = undefined,
        .db = undefined,
        .snapshot = undefined,
        .history = undefined,
        .running_digest = null,
        .target = @ptrFromInt(42),
    };
    const old = app_reactions.reactionOrigin(&app);
    try std.testing.expect(app_reactions.reactionContextCurrent(&app, old));
    app_reactions.stop(&app);
    try std.testing.expect(!app_reactions.reactionContextCurrent(&app, old));
    const next = app_reactions.reactionOrigin(&app);
    try std.testing.expect(app_reactions.reactionContextCurrent(&app, next));
    app.target = @ptrFromInt(43);
    try std.testing.expect(!app_reactions.reactionContextCurrent(&app, next));
    app.target = next.target;
    app.reactions.revision +%= 1;
    try std.testing.expect(!app_reactions.reactionContextCurrent(&app, next));
}

test "desktop: a due reaction posts an immediate continuation to the current generation" {
    try @import("test_mode.zig").requireDesktop();
    const handle = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 16, 16, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestReactionWindow;
    defer _ = win.DestroyWindow(handle);
    var app: App = .{ .executable = undefined, .db = undefined, .snapshot = undefined, .history = undefined, .running_digest = null, .window = handle };
    try std.testing.expect(app_reactions.scheduleReactionAdvance(&app, 42, 0));
    var message: win.MSG = undefined;
    try std.testing.expect(win.PeekMessageW(&message, handle, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE) != 0);
    const event = app.events.pop() orelse return error.MissingAdvanceEvent;
    try std.testing.expectEqual(host_bridge.HostEvent{ .advance_reaction = 42 }, event);
    try std.testing.expectEqual(@as(win.BOOL, 0), win.PeekMessageW(&message, handle, win.WM_TIMER, win.WM_TIMER, win.PM_REMOVE));
}

test "desktop: queued timers from finished reactions and preparations cannot finish later operations" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const handle = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 16, 16, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestReactionWindow;
    defer _ = win.DestroyWindow(handle);
    var app: App = .{
        .executable = undefined,
        .db = undefined,
        .snapshot = undefined,
        .history = undefined,
        .running_digest = null,
        .window = handle,
        .lifecycle = .quitting,
    };
    defer app.reactions.timer.deinit(app.window);
    defer if (app.reactions.result) |result| result.deinit();

    const job: operations.Reaction = .{ .target = 1, .video = "Fixture0001".*, .page = @splat(0), .kind = 1, .count = 2, .interval = 100 };
    app.reactions.activity = .{ .sending = .{ .job = job, .clock = try std.time.Timer.start() } };
    try testing.expect(app_reactions.scheduleReactionAdvance(&app, 0, 60000));
    const obsolete_send = app.reactions.timer.armed.?.id;
    app_reactions.finishReaction(&app, .stopped, "");
    try testing.expect(app.reactions.timer.armed == null);

    app.reactions.generation = 1;
    app.reactions.activity = .{ .preparing = .{ .mode = .reaction_check, .target = 1, .video = job.video, .page = job.page, .generation = 1, .due = 0 } };
    try testing.expect(app.reactions.timer.arm(app.window, .preparation, 60000));
    const obsolete_preparation = app.reactions.timer.armed.?.id;
    _ = handleHostMessage(&app, handle, win.WM_TIMER, obsolete_send, 0);
    try testing.expect(app.reactions.activity == .preparing and app.reactions.result.?.reason == .stopped);
    _ = handleHostMessage(&app, handle, win.WM_TIMER, obsolete_preparation, 0);
    try testing.expect(app.reactions.activity == .idle and app.reactions.result.?.reason == .wrong_window);

    app.reactions.generation = 2;
    app.reactions.activity = .{ .sending = .{ .job = job, .clock = try std.time.Timer.start() } };
    try testing.expect(app_reactions.scheduleReactionAdvance(&app, 2, 60000));
    const current_send = app.reactions.timer.armed.?.id;
    try testing.expect(current_send != obsolete_send and current_send != obsolete_preparation);
    _ = handleHostMessage(&app, handle, win.WM_TIMER, obsolete_send, 0);
    _ = handleHostMessage(&app, handle, win.WM_TIMER, obsolete_preparation, 0);
    _ = handleHostMessage(&app, handle, advance_reaction_message, 0, 0);
    try testing.expectEqualDeep(job, app.reactions.sendingPtr().?.job);
    _ = handleHostMessage(&app, handle, win.WM_TIMER, current_send, 0);
    try testing.expect(app.reactions.activity == .idle and app.reactions.timer.armed == null);
}

test "desktop: a stop reentered from progress rendering leaves the terminal controls and retires the clock" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const Reentry = struct {
        fn stopDuringText(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, id: win.UINT_PTR, data: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            if (message == win.WM_SETTEXT) {
                _ = windows.RemoveWindowSubclass(hwnd, stopDuringText, id);
                const app: *App = @ptrFromInt(data);
                app_reactions.stop(app);
            }
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };

    const module = win.GetModuleHandleW(null);
    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 40, 40, null, null, module, null) orelse
        return error.TestReactionWindow;
    defer _ = win.DestroyWindow(host);
    const status = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), win.WS_CHILD, 0, 0, 20, 20, host, null, module, null) orelse
        return error.TestReactionStatusControl;
    var app: App = .{
        .executable = undefined,
        .db = undefined,
        .snapshot = undefined,
        .history = undefined,
        .running_digest = null,
        .window = host,
    };
    defer app.ui.reaction_progress.close();
    defer app.reactions.timer.deinit(app.window);
    defer if (app.reactions.result) |result| result.deinit();
    app.ui.palette.reaction_notice = status;
    app.reactions.activity = .{ .sending = .{
        .job = .{
            .target = 1,
            .video = "Fixture0001".*,
            .page = @splat(0),
            .kind = 1,
            .count = 10,
            .interval = 200,
            .completed = 1,
        },
        .clock = try std.time.Timer.start(),
    } };
    try app_reactions.openReactionProgress(&app, null);
    try testing.expect(app_reactions.scheduleReactionAdvance(&app, app.reactions.generation, 60000));
    try testing.expect(windows.SetWindowSubclass(status, Reentry.stopDuringText, 1, @intFromPtr(&app)) != 0);
    defer _ = windows.RemoveWindowSubclass(status, Reentry.stopDuringText, 1);
    app_reactions.updateReactionProgress(&app, "実行中の古い表示", .running);

    try testing.expect(app.reactions.activity == .idle and app.reactions.timer.armed == null);
    const result = app.reactions.result orelse return error.TestReactionResultMissing;
    try testing.expectEqual(feedback.Reason.stopped, result.reason);
    try testing.expectEqual(@as(u32, 1), result.counts.?.completed);
    const palette_status = try windows.text(status, testing.allocator);
    defer testing.allocator.free(palette_status);
    const overlay_status = try windows.text(app.ui.reaction_progress.summary, testing.allocator);
    defer testing.allocator.free(overlay_status);
    try testing.expect(std.mem.indexOf(u8, palette_status, "中止しました。") != null);
    try testing.expectEqualStrings(palette_status, overlay_status);
    try testing.expect(win.IsWindowEnabled(app.ui.reaction_progress.stop) == 0);
    try testing.expect(win.GetWindowLongW(app.ui.reaction_progress.stop, win.GWL_STYLE) & win.WS_VISIBLE == 0);

    const pending: Preparation = .{
        .mode = .reaction_check,
        .target = 1,
        .video = "Fixture0001".*,
        .page = @splat(0),
        .generation = app.reactions.generation,
        .due = 0,
    };
    app.reactions.activity = .{ .preparing = pending };
    try testing.expect(app_reactions.schedulePreparation(&app, pending, 60000));
    try testing.expect(windows.SetWindowSubclass(status, Reentry.stopDuringText, 1, @intFromPtr(&app)) != 0);
    app_reactions.showPreparationCountdown(&app, 3000);
    try testing.expect(app.reactions.activity == .idle and app.reactions.timer.armed == null);
    try testing.expect(!app_reactions.schedulePreparation(&app, pending, 1000));
    try testing.expectEqual(feedback.Reason.stopped, app.reactions.result.?.reason);
}

test "desktop: reaction buttons reconcile a stop while starting and a replacement while releasing" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const Reentry = struct {
        app: *App,
        replacement: ?operations.Reaction = null,
        replacement_started: bool = false,
        replacement_enqueue_error: ?anyerror = null,

        fn duringEnable(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, id: win.UINT_PTR, data: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            if (message == win.WM_ENABLE) {
                _ = windows.RemoveWindowSubclass(hwnd, duringEnable, id);
                const probe: *@This() = @ptrFromInt(data);
                if (probe.replacement) |job| probe.replacement_started = app_reactions.startReaction(probe.app, job, null, 1000);
                app_reactions.stop(probe.app);
            }
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }

        fn duringTerminalStatus(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, id: win.UINT_PTR, data: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
            if (message == win.WM_SETTEXT) {
                _ = windows.RemoveWindowSubclass(hwnd, duringTerminalStatus, id);
                const probe: *@This() = @ptrFromInt(data);
                probe.app.queue.enqueue(allocator, .{ .action = .reaction, .window = 1 }, 0, null) catch |failure| {
                    probe.replacement_enqueue_error = failure;
                    return windows.DefSubclassProc(hwnd, message, wparam, lparam);
                };
                probe.app.reactions.revision +%= 1;
            }
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };

    const module = win.GetModuleHandleW(null);
    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 40, 40, null, null, module, null) orelse
        return error.TestReactionWindow;
    defer _ = win.DestroyWindow(host);
    const start = win.CreateWindowExW(0, windows.wide("BUTTON"), windows.wide(""), win.WS_CHILD, 0, 0, 20, 20, host, null, module, null) orelse
        return error.TestReactionStartControl;
    const stop_button = win.CreateWindowExW(0, windows.wide("BUTTON"), windows.wide(""), win.WS_CHILD, 0, 0, 20, 20, host, null, module, null) orelse
        return error.TestReactionStopControl;
    const status = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), win.WS_CHILD, 0, 0, 20, 20, host, null, module, null) orelse
        return error.TestReactionStatusControl;
    var app: App = .{ .executable = undefined, .db = undefined, .snapshot = undefined, .history = undefined, .running_digest = null, .window = host };
    defer app.ui.reaction_progress.close();
    defer app.reactions.timer.deinit(app.window);
    defer if (app.reactions.result) |result| result.deinit();
    defer app.queue.deinit(allocator);
    app.ui.palette.start_button = start;
    app.ui.palette.stop_button = stop_button;
    app_reactions.updateReactionButtons(&app);
    var probe: Reentry = .{ .app = &app };
    const job: operations.Reaction = .{ .target = 1, .video = "Fixture0001".*, .page = @splat(0), .kind = 1, .count = 10, .interval = 200 };

    try testing.expect(windows.SetWindowSubclass(start, Reentry.duringEnable, 1, @intFromPtr(&probe)) != 0);
    defer _ = windows.RemoveWindowSubclass(start, Reentry.duringEnable, 1);
    try testing.expect(app_reactions.startReaction(&app, job, null, 1000));
    try testing.expectEqual(feedback.Reason.stopped, app.reactions.result.?.reason);
    try testing.expect(app.reactions.activity == .idle and app.reactions.timer.armed == null);
    try testing.expect(win.IsWindowEnabled(start) != 0 and win.IsWindowEnabled(stop_button) == 0);
    const summary = try windows.text(app.ui.reaction_progress.summary, testing.allocator);
    defer testing.allocator.free(summary);
    try testing.expect(std.mem.indexOf(u8, summary, "中止しました。") != null);

    try testing.expect(app_reactions.startReaction(&app, job, null, 1000));
    probe.replacement = job;
    probe.replacement.?.count = 5;
    try testing.expect(windows.SetWindowSubclass(start, Reentry.duringEnable, 1, @intFromPtr(&probe)) != 0);
    app_reactions.finishReaction(&app, .completed, "obsolete result");
    try testing.expect(probe.replacement_started);
    try testing.expectEqual(feedback.Reason.stopped, app.reactions.result.?.reason);
    try testing.expectEqual(@as(u32, 5), app.reactions.result.?.counts.?.total);
    try testing.expect(app.reactions.activity == .idle and app.reactions.timer.armed == null);
    try testing.expect(win.IsWindowEnabled(start) != 0 and win.IsWindowEnabled(stop_button) == 0);

    app.ui.palette.reaction_notice = status;
    try app.queue.enqueue(allocator, .{ .action = .reaction, .window = 1 }, 0, null);
    const generation = app.queue.generation;
    try testing.expect(windows.SetWindowSubclass(status, Reentry.duringTerminalStatus, 2, @intFromPtr(&probe)) != 0);
    defer _ = windows.RemoveWindowSubclass(status, Reentry.duringTerminalStatus, 2);
    app_jobs.drain(&app);
    try testing.expectEqual(@as(?anyerror, null), probe.replacement_enqueue_error);
    try testing.expectEqual(@as(usize, 1), app.queue.pending.items.len);
    try testing.expect(!app.queue.active and app.queue.pending.items[0].generation != generation);
    try testing.expectEqual(feedback.Reason.wrong_window, app.reactions.result.?.reason);
    try testing.expectEqual(@as(u32, 0), app.reactions.result.?.counts.?.completed);
    try testing.expect(win.IsWindowEnabled(start) == 0 and win.IsWindowEnabled(stop_button) != 0);
}

test "registration display reads only the selected browser and preserves operation state on read failure" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    const heap = testing.allocator;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "settings.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    var app: App = .{
        .executable = undefined,
        .db = &db,
        .snapshot = undefined,
        .history = undefined,
        .running_digest = null,
        .diag = .{
            .mode = .reaction_send,
            .state = .menu_closed,
        },
    };
    app.async_worker.active.store(true, .release);

    var buffer: [192]u8 = undefined;
    try testing.expectEqualStrings("対象ブラウザー：未選択", app.registrationLabel(null, &buffer));
    try testing.expectEqualStrings("未設定（「ボタン設定・結果…」から設定）", app.registrationLabel("brave", &buffer));
    try db.saveRegistration(
        \\{"browser":"brave","tokens":[{"name":"one","id":"","class":"","type":50000},{"name":"two","id":"","class":"","type":50000},{"name":"three","id":"","class":"","type":50000},{"name":"four","id":"","class":"","type":50000},{"name":"five","id":"","class":"","type":50000}]}
    );
    try testing.expectEqualStrings("未設定（「ボタン設定・結果…」から設定）", app.registrationLabel("firefox", &buffer));
    try testing.expectEqualStrings("設定済み（メニューの認識は未確認）", app.registrationLabel("brave", &buffer));

    const missing = try std.fs.path.join(heap, &.{ root, "missing.db" });
    defer heap.free(missing);
    var unreadable = db;
    unreadable.path = missing;
    app.db = &unreadable;
    try testing.expect(std.mem.startsWith(u8, app.registrationLabel("brave", &buffer), "設定状態：未確認"));
    app.db = &db;
    try testing.expectEqualStrings("設定済み（メニューの認識は未確認）", app.registrationLabel("brave", &buffer));
    try testing.expect(app.isWorkerActive() and !app.registrationsReady());
    try testing.expectEqual(transport.Mode.reaction_send, app.diag.mode.?);
    try testing.expectEqual(diagnostic.State.menu_closed, app.diag.state.?);
}

test "registration diagnostics retain the outcome of saving and synchronizing" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    var app: App = .{ .executable = undefined, .db = undefined, .snapshot = .init(testing.allocator), .history = undefined, .running_digest = null, .lifecycle = .quitting };
    defer app.snapshot.deinit();
    defer if (app.reactions.result) |result| result.deinit();
    var out: [1600]u8 = undefined;
    for ([_]struct { reason: feedback.Reason, state: diagnostic.State, mode: transport.Mode, reply: diagnostic.State, committed: bool }{
        .{ .reason = .saved, .state = .registered, .mode = .reaction_configure, .reply = .configured, .committed = true },
        .{ .reason = .save_failed, .state = .save_failed, .mode = .reaction_capture, .reply = .captured, .committed = false },
        .{ .reason = .saved_sync_failed, .state = .sync_failed, .mode = .reaction_configure, .reply = .unavailable, .committed = true },
        .{ .reason = .stopped, .state = .cancelled, .mode = .reaction_capture, .reply = .captured, .committed = false },
    }) |scenario| {
        app.diag.mode = scenario.mode;
        app.diag.state = scenario.reply;
        app.reactions.activity = .{ .preparing = .{ .mode = .reaction_capture, .target = 1, .video = "Fixture0001".*, .page = @splat('0'), .generation = 1, .due = 0, .committed = scenario.committed, .browser = .firefox } };
        app_reactions.finishPreparation(&app, scenario.reason, "PRIVATE-TOKEN-LABEL");
        const record = app.diag.registration orelse return error.TestRegistrationOutcomeMissing;
        try testing.expectEqual(scenario.state, record.state);
        try testing.expect(app.reactions.activity == .idle and record.latest);
        const snapshot = app.diagnosticSnapshot(win.GetTickCount64());
        const text = try snapshot.format(&out, version);
        try testing.expect(std.mem.indexOf(u8, text, "ブラウザー Firefox\r\n直近の操作 reaction_capture") != null);
        var expected: [256]u8 = undefined;
        const outcome = try std.fmt.bufPrint(&expected, "結果 {s}\r\n補助プロセスの要求 {s}\r\n補助プロセスの応答 {s}", .{ @tagName(scenario.state), @tagName(scenario.mode), @tagName(scenario.reply) });
        try testing.expect(std.mem.indexOf(u8, text, outcome) != null);
        try testing.expect(std.mem.indexOf(u8, text, "PRIVATE-TOKEN-LABEL") == null);
    }
}

test "desktop: automatic profile selection persists the match before exposing its input and preserves queued shortcuts" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const heap = testing.allocator;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "settings.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    try db.save(.{
        .preferences = .{ .input_profile_id = "profile-a" },
        .profiles = &.{
            .{ .id = "profile-a", .name = "A", .channel = "/channel/a" },
            .{ .id = "profile-b", .name = "B", .channel = "/channel/b", .items = &.{
                .{ .id = "slot-b", .name = "Slot B", .text = "body B", .slot = 1 },
            } },
        },
    });
    var app: App = .{
        .executable = undefined,
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
    };
    defer app.deinit();
    const bindings = try shortcuts.validate(app.snapshot.data.preferences.shortcut_keys);
    try app.ui.palette.open(null);
    app.keyboard.tracker.replace(bindings);
    const held = bindings[@intFromEnum(shortcuts.Action.shared1)].?;
    const vk = shortcuts.virtualKey(held.key);
    try testing.expect(app.keyboard.tracker.key(vk, false, held.modifiers, 42, true, false).consume);
    try app.queue.enqueue(allocator, .{ .action = .profile1, .window = 42 }, app.library_revision, null);

    const missing = try app_settings.selectDetectedProfile(&app, "/channel/missing", .immediate);
    try testing.expect(missing.profile == null and !missing.changed);
    try testing.expectEqualStrings("profile-a", app.snapshot.data.preferences.input_profile_id);
    const displayed = app.ui.palette.items_revision;
    const found = try app_settings.selectDetectedProfile(&app, "/channel/b", .deferred);
    try testing.expect(found.changed);
    const selection = found.profile.?;
    try testing.expectEqualStrings("profile-b", selection.id);
    try testing.expectEqualStrings("body B", selection.items[0].text);
    try testing.expectEqual(displayed, app.ui.palette.items_revision);
    try testing.expectEqualStrings("profile-b", app.ui.palette.data.preferences.input_profile_id);
    app.refreshPalette();
    try testing.expectEqual(displayed + 1, app.ui.palette.items_revision);
    try testing.expectEqualStrings(selection.id, app.ui.palette.visibleProfileId());
    try testing.expectEqual(app.queue.next().?.library, app.library_revision);
    try testing.expectEqual(shortcuts.Action.shared1, app.keyboard.tracker.key(vk, true, 0, 42, true, false).event.?.action);

    var other = try storage.Store.openForTest(heap, path);
    defer other.close();
    var saved = try other.load(heap);
    defer saved.deinit();
    try testing.expectEqualStrings("profile-b", saved.data.preferences.input_profile_id);
    var changed = saved.data.preferences;
    changed.reaction_count = 10;
    try other.savePreferences(changed);

    try testing.expectError(error.DatabaseChanged, app_settings.selectDetectedProfile(&app, "/channel/a", .immediate));
    try testing.expectEqualStrings("profile-b", app.snapshot.data.preferences.input_profile_id);
    var readback = try other.load(heap);
    defer readback.deinit();
    try testing.expectEqualStrings("profile-b", readback.data.preferences.input_profile_id);
    try testing.expectEqual(changed.reaction_count, readback.data.preferences.reaction_count);
}

test "a rejected settings save leaves the active bindings and database shortcut keys intact" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    const heap = testing.allocator;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "settings.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    var app: App = .{
        .executable = undefined,
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
    };
    defer app.deinit();
    const original = app.snapshot.data.preferences;
    const active = try shortcuts.validate(original.shortcut_keys);
    app.keyboard.tracker.replace(active);

    var other = try storage.Store.openForTest(heap, path);
    defer other.close();
    var other_change = original;
    other_change.reaction_count = 10;
    try other.savePreferences(other_change);

    var requested = original;
    requested.shortcut_keys[0] = "^+q";
    try testing.expectError(error.DatabaseChanged, app_settings.writePreferences(&app, requested));
    try testing.expectEqualDeep(active, app.keyboard.tracker.bindings);
    try testing.expectEqualStrings(original.shortcut_keys[0], app.snapshot.data.preferences.shortcut_keys[0]);
    try testing.expectEqual(@as(u64, 0), app.library_revision);
    var stored = try other.load(heap);
    defer stored.deinit();
    try testing.expectEqualStrings(original.shortcut_keys[0], stored.data.preferences.shortcut_keys[0]);
    try testing.expectEqual(other_change.reaction_count, stored.data.preferences.reaction_count);
}

test "shortcut save publishes committed keys including swaps and the stop binding" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    const heap = testing.allocator;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "settings.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    var app: App = .{
        .executable = undefined,
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
    };
    defer app.deinit();
    app.keyboard.tracker.replace(try shortcuts.validate(app.snapshot.data.preferences.shortcut_keys));

    var changed = app.snapshot.data.preferences;
    const palette = @intFromEnum(shortcuts.Action.palette);
    const focus = @intFromEnum(shortcuts.Action.chat_focus);
    const clear = @intFromEnum(shortcuts.Action.chat_clear);
    const stop = @intFromEnum(shortcuts.Action.stop);
    changed.shortcut_keys[palette] = "^+q";
    changed.shortcut_keys[focus] = "^!q";
    changed.shortcut_keys[stop] = "^+s";
    try app_settings.writePreferences(&app, changed);
    try testing.expectEqualDeep(try shortcuts.validate(changed.shortcut_keys), app.keyboard.tracker.bindings);

    var duplicate = changed;
    duplicate.shortcut_keys[clear] = "!^Q";
    try testing.expectError(error.DuplicateShortcut, app_settings.writePreferences(&app, duplicate));
    try testing.expectEqualDeep(try shortcuts.validate(changed.shortcut_keys), app.keyboard.tracker.bindings);
    try testing.expectEqual(@as(u64, 1), app.library_revision);

    std.mem.swap([]const u8, &changed.shortcut_keys[focus], &changed.shortcut_keys[clear]);
    try app_settings.writePreferences(&app, changed);
    try testing.expectEqualDeep(try shortcuts.validate(changed.shortcut_keys), app.keyboard.tracker.bindings);
    try testing.expectEqual(@as(u64, 2), app.library_revision);
    var reopened = try storage.Store.openForTest(heap, path);
    defer reopened.close();
    var saved = try reopened.load(heap);
    defer saved.deinit();
    try testing.expect(storage.Data.eql(.{ .preferences = changed }, saved.data));

    const pressed = app.keyboard.tracker.key('Q', false, shortcuts.ctrl | shortcuts.shift, 42, false, false);
    try testing.expect(pressed.consume and pressed.event == null);
    app_jobs.paletteReaction(&app, .{ .kind = 2, .count = 10, .interval = 25 }, true);
    const released = app.keyboard.tracker.key('Q', true, 0, 42, false, false);
    try testing.expect(released.consume);
    try testing.expectEqual(@as(?shortcuts.Event, .{ .action = .palette, .window = 42 }), released.event);
}

test "unchanged reaction defaults and detection mode skip database writes" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    const heap = testing.allocator;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "settings.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    var app: App = .{
        .executable = undefined,
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
    };
    defer app.deinit();
    const prefs = app.snapshot.data.preferences;
    const unchanged: view.ReactionOptions = .{ .kind = prefs.reaction_kind, .count = prefs.reaction_count, .interval = prefs.reaction_interval_ms };
    const changed: view.ReactionOptions = .{ .kind = 2, .count = unchanged.count, .interval = unchanged.interval };

    try db.db.exec("PRAGMA query_only=ON");
    try app_reactions.saveReactionDefaults(&app, unchanged);
    app.ui.palette.detected_profile = true;
    app_jobs.changeMode(&app, prefs.auto_mode);
    try testing.expect(app.ui.palette.detected_profile);
    try testing.expectError(error.DatabaseReadOnly, app_reactions.saveReactionDefaults(&app, changed));
    try testing.expectEqual(unchanged.kind, app.snapshot.data.preferences.reaction_kind);
    try testing.expectEqual(@as(u64, 0), app.input_settings_revision);
    try testing.expectEqual(@as(u64, 0), app.library_revision);
    var original = try db.load(heap);
    defer original.deinit();
    try testing.expectEqual(unchanged.kind, original.data.preferences.reaction_kind);

    try db.db.exec("PRAGMA query_only=OFF");
    try app_reactions.saveReactionDefaults(&app, changed);
    try testing.expectEqual(changed.kind, app.snapshot.data.preferences.reaction_kind);
    try testing.expectEqual(@as(u64, 1), app.input_settings_revision);
    app_jobs.changeMode(&app, !prefs.auto_mode);
    try testing.expectEqual(@as(u64, 2), app.input_settings_revision);
    var saved = try db.load(heap);
    defer saved.deinit();
    try testing.expectEqual(changed.kind, saved.data.preferences.reaction_kind);
    try testing.expectEqual(!prefs.auto_mode, saved.data.preferences.auto_mode);
}

test "desktop: return from management keeps its window open until the palette can be shown" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const heap = testing.allocator;
    const Probe = struct {
        fn click(owner: win.HWND, button: win.HWND) void {
            _ = win.SendMessageW(owner, win.WM_COMMAND, @intCast(win.GetDlgCtrlID(button)), @bitCast(@intFromPtr(button)));
        }

        fn expectOptions(palette: view.Palette, indices: [3]win.LRESULT) !void {
            for ([_]win.HWND{ palette.reaction_kind, palette.reaction_count, palette.reaction_interval }, indices) |control, index|
                try testing.expectEqual(index, win.SendMessageW(control, win.CB_GETCURSEL, 0, 0));
        }

        fn expectProfile(app: *const App, label: []const u8, tooltip: []const u16) !void {
            const shown = try windows.text(app.ui.palette.input_context, heap);
            defer heap.free(shown);
            try testing.expectEqualStrings(label, shown);
            var tip: [128]u16 = undefined;
            _ = app_tray.Tray.formatTip(app.trayProfileName(), &tip);
            try testing.expectEqualSlices(u16, tooltip, std.mem.sliceTo(&tip, 0));
        }
    };
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "settings.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    try db.save(.{
        .preferences = .{ .auto_mode = false, .input_profile_id = "profile", .reaction_kind = 3, .reaction_count = 100, .reaction_interval_ms = 150 },
        .profiles = &.{.{ .id = "profile", .name = "試験配信者", .items = &.{.{ .id = "entry", .name = "試験用", .text = "本文" }} }},
    });
    var app: App = .{
        .executable = undefined,
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
    };
    defer app.deinit();
    attachHost(&app);
    var wc = std.mem.zeroes(win.WNDCLASSW);
    wc.hInstance = win.GetModuleHandleW(null);
    wc.lpfnWndProc = messageHandler;
    wc.lpszClassName = windows.wide("ChatPalette.TestManagementReturn");
    if (win.RegisterClassW(&wc) == 0) return error.TestManagementReturnClass;
    defer _ = win.UnregisterClassW(wc.lpszClassName, wc.hInstance);
    app.window = win.CreateWindowExW(0, wc.lpszClassName, windows.wide("test"), 0, 0, 0, 0, 0, null, null, wc.hInstance, &app) orelse return error.TestManagementReturnHost;
    try app.ui.palette.open(app.window);
    app.ui.palette.host_sink = app.paletteSink();
    try app.ui.manager.open(app.window, &db, &app.snapshot, &app.history);
    app.ui.manager.host_sink = app.managementSink();
    app.ui.manager.show();
    app.target = @ptrFromInt(42);
    app.ui.palette.resetReaction(.{ .reaction_kind = 2, .reaction_count = 10, .reaction_interval_ms = 25 });
    for ([_]enum { worker, page, modal }{ .worker, .page, .modal }) |blocked| {
        app.async_worker.active.store(blocked == .worker, .release);
        app.queue.active = blocked == .page;
        app.loop_scope = if (blocked == .modal) .{ .kind = .modal_dialog, .depth = 1 } else .{};
        Probe.click(app.ui.manager.window, app.ui.manager.back);
        try testing.expect(win.IsWindowVisible(app.ui.manager.window) != 0);
        try testing.expect(win.IsWindowVisible(app.ui.palette.window) == 0);
        try testing.expectEqual(@as(usize, 42), windows.number(app.target));
        try Probe.expectOptions(app.ui.palette, .{ 1, 1, 1 });
    }
    app.async_worker.active.store(false, .release);
    app.loop_scope = .{};
    Probe.click(app.ui.manager.window, app.ui.manager.back);
    try testing.expect(win.IsWindowVisible(app.ui.palette.window) != 0);
    try testing.expect(win.IsWindowVisible(app.ui.manager.window) == 0);
    try testing.expectEqual(@as(usize, 42), windows.number(app.target));
    try Probe.expectOptions(app.ui.palette, .{ 1, 1, 1 });
    try Probe.expectProfile(&app, "手動選択：試験配信者", windows.wide("ChatPalette：試験配信者"));

    Probe.click(app.ui.palette.window, app.ui.palette.load_defaults);
    try Probe.expectOptions(app.ui.palette, .{ 2, 2, 4 });
    try testing.expectEqual(@as(u64, 0), app.input_settings_revision);

    var detected = app.snapshot.data.preferences;
    detected.auto_mode = true;
    app.ui.palette.detected_profile = true;
    try app_settings.writePreferences(&app, detected);
    try testing.expectEqualStrings("profile", (app.ui.palette.selectedRow() orelse return error.MissingSelectedProfileRow).profile_id);
    try Probe.expectProfile(&app, "自動判別：試験配信者", windows.wide("ChatPalette：試験配信者"));
    app.openManagement(true);
    try testing.expect(win.IsWindowVisible(app.ui.manager.window) != 0);
    try testing.expect(app.ui.manager.editing == null and app.ui.manager.selection == null);
    try testing.expectEqualStrings("profile", app.snapshot.data.preferences.input_profile_id);
    app.target = null;
    Probe.click(app.ui.manager.window, app.ui.manager.back);
    try testing.expect(app.ui.palette.count == 0);
    try Probe.expectProfile(&app, "自動判別：共通の弾幕のみ", windows.wide("ChatPalette：配信者未選択"));
    try testing.expectEqualStrings("profile", app.snapshot.data.preferences.input_profile_id);
}

test "desktop: saved library edits and imports report view failures and recover without replaying the save" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const heap = testing.allocator;
    const Fault = struct {
        fn rejectRefresh(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: usize, _: usize) callconv(.winapi) win.LRESULT {
            if (message == win.CB_ADDSTRING) return win.CB_ERRSPACE;
            if (message == win.LB_ADDSTRING) return win.LB_ERRSPACE;
            if (message == windows.LVM_SETITEMCOUNT) return 0;
            return windows.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "settings.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    try db.save(.{ .shared_items = &.{.{ .id = "alpha", .name = "Alpha", .text = "first" }} });

    var class = std.mem.zeroes(win.WNDCLASSW);
    class.hInstance = win.GetModuleHandleW(null);
    class.lpszClassName = windows.wide("ChatPalette.TestSavedRefresh");
    class.lpfnWndProc = messageHandler;
    try testing.expect(win.RegisterClassW(&class) != 0);
    defer _ = win.UnregisterClassW(class.lpszClassName, class.hInstance);
    var app: App = .{
        .executable = undefined,
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
    };
    defer app.deinit();
    attachHost(&app);
    app.window = win.CreateWindowExW(0, class.lpszClassName, windows.wide("test"), 0, 0, 0, 0, 0, null, null, class.hInstance, &app) orelse return error.TestHost;
    try app.ui.palette.open(app.window);
    app.ui.palette.host_sink = app.paletteSink();
    app.ui.palette.refreshSnapshot(&app.snapshot);
    _ = win.ShowWindow(app.ui.palette.window, win.SW_SHOWNOACTIVATE);
    try app.ui.manager.open(app.window, &db, &app.snapshot, &app.history);
    app.ui.manager.host_sink = app.managementSink();
    var row = std.mem.zeroes(windows.LVITEMW);
    row.stateMask = windows.LVIS_SELECTED | windows.LVIS_FOCUSED;
    row.state = row.stateMask;
    try testing.expect(win.SendMessageW(app.ui.manager.list, windows.LVM_SETITEMSTATE, 0, @bitCast(@intFromPtr(&row))) != 0);
    const duplicate = win.FindWindowExW(app.ui.manager.window, null, windows.wide("Button"), windows.wide("複製")) orelse return error.TestDuplicateButton;
    const duplicate_id: win.WPARAM = @intCast(win.GetDlgCtrlID(duplicate));

    {
        try testing.expect(windows.SetWindowSubclass(app.ui.palette.list, Fault.rejectRefresh, 1, 0) != 0);
        defer _ = windows.RemoveWindowSubclass(app.ui.palette.list, Fault.rejectRefresh, 1);
        _ = win.SendMessageW(app.ui.manager.window, win.WM_COMMAND, duplicate_id, @bitCast(@intFromPtr(duplicate)));
        const duplicate_notice = try windows.text(app.ui.manager.notice, heap);
        defer heap.free(duplicate_notice);
        try testing.expectEqualStrings("通知：保存済みです。パレットを更新できませんでした。パレットを開き直してください。", duplicate_notice);
        try testing.expect(app.ui.palette.refresh_failed and !app.ui.manager.list_update_failed);
        try testing.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(app.ui.manager.list, windows.LVM_GETITEMCOUNT, 0, 0));
        var duplicated = try db.load(heap);
        defer duplicated.deinit();
        try testing.expectEqual(@as(usize, 2), duplicated.data.shared_items.len);
        try testing.expectEqual(@as(usize, 1), app.history.length);

        try testing.expect(windows.SetWindowSubclass(app.ui.manager.list, Fault.rejectRefresh, 2, 0) != 0);
        defer _ = windows.RemoveWindowSubclass(app.ui.manager.list, Fault.rejectRefresh, 2);
        const undo = app.ui.manager.undo_button;
        _ = win.SendMessageW(app.ui.manager.window, win.WM_COMMAND, @intCast(win.GetDlgCtrlID(undo)), @bitCast(@intFromPtr(undo)));
        const undo_notice = try windows.text(app.ui.manager.notice, heap);
        defer heap.free(undo_notice);
        try testing.expectEqualStrings("通知：保存済みです。管理画面とパレットを更新できませんでした。両方の画面を開き直してください。", undo_notice);
        try testing.expect(app.ui.palette.refresh_failed and app.ui.manager.list_update_failed);
        try testing.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(app.ui.manager.list, windows.LVM_GETITEMCOUNT, 0, 0));
        try testing.expectEqual(@as(usize, 0), app.history.length);
    }
    app.ui.manager.refresh();
    app.ui.palette.refreshSnapshot(&app.snapshot);
    try testing.expect(!app.ui.palette.refresh_failed and !app.ui.manager.list_update_failed);
    try testing.expectEqual(@as(win.LRESULT, 1), win.SendMessageW(app.ui.manager.list, windows.LVM_GETITEMCOUNT, 0, 0));
    try testing.expectEqual(@as(usize, 1), app.ui.palette.count);
    var restored = try db.load(heap);
    defer restored.deinit();
    try testing.expectEqual(@as(usize, 1), restored.data.shared_items.len);
    try testing.expectEqualStrings("alpha", restored.data.shared_items[0].id);
    try testing.expectEqual(@as(u64, 2), app.library_revision);

    // Duplicate once and add/switch back from a profile, then inject a scope-combo rebuild failure via undo.
    try testing.expect(win.SendMessageW(app.ui.manager.list, windows.LVM_SETITEMSTATE, 0, @bitCast(@intFromPtr(&row))) != 0);
    _ = win.SendMessageW(app.ui.manager.window, win.WM_COMMAND, duplicate_id, @bitCast(@intFromPtr(duplicate)));
    try testing.expect(!app.ui.manager.refreshFailed() and !app.ui.palette.refresh_failed);
    try testing.expectEqual(@as(usize, 2), app.ui.palette.count);
    const add_profile_id: win.WPARAM = @intFromEnum(management.Id.add_profile);
    const add_profile = win.GetDlgItem(app.ui.manager.window, @intCast(add_profile_id));
    _ = win.SendMessageW(app.ui.manager.window, win.WM_COMMAND, add_profile_id, @bitCast(@intFromPtr(add_profile)));
    const editor = app.ui.manager.activeDialogWindow() orelse return error.MissingProfileEditor;
    windows.setText(win.GetDlgItem(editor, @intFromEnum(management.Id.name)), "FaultProfile");
    _ = win.SendMessageW(editor, win.WM_COMMAND, win.IDOK, 0);
    try testing.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(app.ui.manager.scope, win.CB_GETCOUNT, 0, 0));
    _ = win.SendMessageW(app.ui.manager.scope, win.CB_SETCURSEL, 0, 0);
    _ = win.SendMessageW(app.ui.manager.window, win.WM_COMMAND, @as(win.WPARAM, @intFromEnum(management.Id.scope)) | (@as(win.WPARAM, win.CBN_SELCHANGE) << 16), @bitCast(@intFromPtr(app.ui.manager.scope)));
    try testing.expect(win.SendMessageW(app.ui.manager.list, windows.LVM_SETITEMSTATE, 0, @bitCast(@intFromPtr(&row))) != 0);

    {
        try testing.expect(windows.SetWindowSubclass(app.ui.manager.scope, Fault.rejectRefresh, 3, 0) != 0);
        defer _ = windows.RemoveWindowSubclass(app.ui.manager.scope, Fault.rejectRefresh, 3);
        const undo_id: win.WPARAM = @intFromEnum(management.Id.undo);
        const undo_btn = win.GetDlgItem(app.ui.manager.window, @intCast(undo_id));
        _ = win.SendMessageW(app.ui.manager.window, win.WM_COMMAND, undo_id, @bitCast(@intFromPtr(undo_btn)));
        const scope_notice = try windows.text(app.ui.manager.notice, heap);
        defer heap.free(scope_notice);
        try testing.expectEqualStrings("通知：保存済みです。管理画面を更新できませんでした。管理画面を開き直してください。", scope_notice);
        try testing.expect(app.ui.manager.refreshFailed() and !app.ui.manager.list_update_failed and !app.ui.palette.refresh_failed);
        try testing.expect(win.IsWindowEnabled(app.ui.manager.scope) == 0);
        try testing.expect(win.IsWindowEnabled(duplicate) != 0);
        // A row button may retry the failed view, but the stale row cannot trigger another write.
        _ = win.SendMessageW(app.ui.manager.window, win.WM_COMMAND, duplicate_id, @bitCast(@intFromPtr(duplicate)));
        try testing.expect(app.ui.manager.refreshFailed() and !app.ui.manager.isEditing());
        try testing.expectEqual(@as(usize, 2), app.ui.palette.count);
        var saved = try db.load(heap);
        defer saved.deinit();
        try testing.expectEqual(@as(usize, 2), saved.data.shared_items.len);
        try testing.expectEqual(@as(usize, 0), saved.data.profiles.len);
        try testing.expectEqual(@as(usize, 1), app.history.length);
    }
    _ = win.SendMessageW(app.ui.manager.window, win.WM_COMMAND, duplicate_id, @bitCast(@intFromPtr(duplicate)));
    try testing.expect(!app.ui.manager.refreshFailed() and win.IsWindowEnabled(app.ui.manager.scope) != 0);
    try testing.expectEqual(@as(win.LRESULT, 1), win.SendMessageW(app.ui.manager.scope, win.CB_GETCOUNT, 0, 0));
    try testing.expectEqual(@as(win.LRESULT, -1), win.SendMessageW(app.ui.manager.list, windows.LVM_GETNEXTITEM, std.math.maxInt(usize), windows.LVNI_SELECTED));
    try testing.expectEqual(@as(usize, 1), app.history.length);
    try testing.expectEqual(@as(u64, 5), app.library_revision);

    const backup_path = try std.fs.path.join(heap, &.{ root, "before-import.json" });
    defer heap.free(backup_path);
    var before_import = try db.load(heap);
    defer before_import.deinit();
    var imported: storage.Data = .{ .shared_items = &.{.{ .id = "imported", .name = "Imported", .text = "replacement" }} };
    imported.preferences.shortcut_keys[@intFromEnum(shortcuts.Action.palette)] = "^+F12";
    const bindings = try shortcuts.validate(imported.preferences.shortcut_keys);
    app.async_worker.registrations_current.store(true, .release);
    {
        try testing.expect(windows.SetWindowSubclass(app.ui.manager.list, Fault.rejectRefresh, 2, 0) != 0);
        defer _ = windows.RemoveWindowSubclass(app.ui.manager.list, Fault.rejectRefresh, 2);
        const warning = commit: {
            var incoming = storage.Snapshot.init(heap);
            errdefer incoming.deinit();
            incoming.data = imported;
            break :commit try app_settings.commitImportedSnapshot(&app, incoming, bindings, backup_path);
        };
        try testing.expectEqualStrings("保存済みです。管理画面を更新できませんでした。管理画面を開き直してください。", warning);
        try testing.expect(app.ui.manager.list_update_failed and !app.ui.palette.refresh_failed);
        try testing.expectEqual(@as(win.LRESULT, 2), win.SendMessageW(app.ui.manager.list, windows.LVM_GETITEMCOUNT, 0, 0));
        try testing.expectEqual(@as(usize, 1), app.ui.palette.count);
        try testing.expectEqual(@as(usize, 0), app.history.length);
        try testing.expect(!app.async_worker.registrations_current.load(.acquire));
        try testing.expectEqualDeep(bindings, app.keyboard.tracker.bindings);
        var saved = try db.load(heap);
        defer saved.deinit();
        try testing.expect(storage.Data.eql(imported, saved.data));
    }
    var backup = try storage.readJson(heap, backup_path);
    defer backup.deinit();
    try testing.expect(storage.Data.eql(before_import.data, backup.data));
    app.ui.manager.refresh();
    try testing.expect(!app.ui.manager.refreshFailed());
    try testing.expectEqual(@as(win.LRESULT, 1), win.SendMessageW(app.ui.manager.list, windows.LVM_GETITEMCOUNT, 0, 0));
    try testing.expectEqual(@as(u64, 6), app.library_revision);
}

test "SQLite commit and recovery failures preserve the live shortcuts and expose the failure to the editor" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    const heap = testing.allocator;
    const Connection = @FieldType(storage.Store, "db");
    const SqliteApi = @FieldType(Connection, "api");
    const Exec = @FieldType(SqliteApi, "sqlite3_exec");
    const Step = @FieldType(SqliteApi, "sqlite3_step");
    const Close = @FieldType(SqliteApi, "sqlite3_close_v2");
    const Args = @typeInfo(@typeInfo(Exec).pointer.child).@"fn".params;
    const StepArg = @typeInfo(@typeInfo(Step).pointer.child).@"fn".params[0].type.?;
    const Fault = struct {
        const Mode = enum { observe, rollback, rollback_and_close };
        threadlocal var mode: Mode = undefined;
        threadlocal var exec_original: Exec = undefined;
        threadlocal var step_original: Step = undefined;
        threadlocal var close_original: Close = undefined;
        threadlocal var rollback_handle: ?StepArg = null;
        threadlocal var commits: usize = 0;
        threadlocal var rollbacks: usize = 0;
        threadlocal var recovery_closes: usize = 0;

        fn exec(
            db: Args[0].type.?,
            sql: Args[1].type.?,
            callback: Args[2].type.?,
            context: Args[3].type.?,
            message: Args[4].type.?,
        ) callconv(.c) c_int {
            const text = std.mem.span(sql);
            if (std.mem.eql(u8, text, "COMMIT")) commits += 1;
            if (std.mem.eql(u8, text, "ROLLBACK")) {
                rollbacks += 1;
                if (mode != .observe) return 10; // SQLITE_IOERR
            }
            return exec_original(db, sql, callback, context, message);
        }

        fn step(stmt: StepArg) callconv(.c) c_int {
            if (rollback_handle != null and stmt == rollback_handle.?) {
                rollbacks += 1;
                if (mode != .observe) return 10; // SQLITE_IOERR
            }
            return step_original(stmt);
        }

        fn close(db: Args[0].type.?) callconv(.c) c_int {
            recovery_closes += 1;
            if (mode == .rollback_and_close) return 5; // SQLITE_BUSY
            return close_original(db);
        }
    };
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const default_data: storage.Data = .{};
    const original_bindings = try shortcuts.validate(default_data.preferences.shortcut_keys);
    var requested = default_data.preferences;
    requested.shortcut_keys[@intFromEnum(shortcuts.Action.palette)] = "^+q";
    requested.shortcut_keys[@intFromEnum(shortcuts.Action.chat_focus)] = "^+f";
    requested.shortcut_keys[@intFromEnum(shortcuts.Action.stop)] = "^+s";
    requested.reaction_count = 10;

    for (std.meta.tags(Fault.Mode)) |mode| {
        const path = try std.fmt.allocPrint(heap, "{s}\\shortcut-{s}.db", .{ root, @tagName(mode) });
        defer heap.free(path);
        {
            var db = try storage.Store.openForTest(heap, path);
            defer db.close();
            var app: App = .{
                .executable = undefined,
                .db = &db,
                .snapshot = try db.load(heap),
                .history = storage.LibraryHistory.init(heap),
                .running_digest = null,
            };
            defer app.deinit();
            app.keyboard.tracker.replace(original_bindings);
            try db.db.exec(
                \\CREATE TABLE verify_key_commit_parent(id INTEGER PRIMARY KEY);
                \\CREATE TABLE verify_key_commit_child(id INTEGER REFERENCES verify_key_commit_parent(id) DEFERRABLE INITIALLY DEFERRED);
                \\CREATE TRIGGER reject_test_draft AFTER UPDATE OF key ON shortcut_bindings
                \\WHEN NEW.action='palette' AND NEW.key='^+q'
                \\BEGIN INSERT INTO verify_key_commit_child(id) VALUES(1); END;
            );
            var primed_rb = try db.db.acquireById(.tx_rollback);
            const rb_handle = primed_rb.handle;
            primed_rb.close();
            const exec_original = db.db.api.sqlite3_exec;
            const step_original = db.db.api.sqlite3_step;
            const close_original = db.db.api.sqlite3_close_v2;
            defer {
                Fault.rollback_handle = null;
                db.db.api.sqlite3_exec = exec_original;
                db.db.api.sqlite3_step = step_original;
                db.db.api.sqlite3_close_v2 = close_original;
            }
            Fault.mode = mode;
            Fault.exec_original = exec_original;
            Fault.step_original = step_original;
            Fault.close_original = close_original;
            Fault.rollback_handle = rb_handle;
            Fault.commits = 0;
            Fault.rollbacks = 0;
            Fault.recovery_closes = 0;
            db.db.commit_attempts = 0;
            db.db.api.sqlite3_exec = Fault.exec;
            db.db.api.sqlite3_step = Fault.step;
            db.db.api.sqlite3_close_v2 = Fault.close;

            try testing.expectError(error.ConstraintViolation, app_settings.writePreferences(&app, requested));
            try testing.expectEqual(@as(usize, 1), Fault.commits + db.db.commit_attempts);
            try testing.expectEqual(@as(usize, 1), Fault.rollbacks);
            try testing.expectEqual(@as(usize, if (mode == .observe) 0 else 1), Fault.recovery_closes);
            try testing.expectEqualDeep(original_bindings, app.keyboard.tracker.bindings);
            try testing.expect(storage.Data.eql(default_data, app.snapshot.data));
            try testing.expectEqual(@as(u64, 0), app.library_revision);
            const codes = db.failureCodes();
            try testing.expectEqual(@as(c_int, 19), codes.original & 0xff); // SQLITE_CONSTRAINT
            try testing.expectEqual(@as(?c_int, if (mode == .observe) null else 10), codes.rollback);
            try testing.expectEqual(@as(?c_int, if (mode == .rollback_and_close) 5 else null), codes.close);

            const text = try saveFailureMessage(heap, error.ConstraintViolation, codes);
            defer heap.free(text);
            try testing.expect(std.mem.startsWith(u8, text, "ConstraintViolation"));
            if (mode == .observe) {
                try testing.expectEqualStrings("ConstraintViolation", text);
            } else {
                try testing.expect(std.mem.indexOf(u8, text, "ロールバック エラー 10") != null);
                try testing.expect(std.mem.indexOf(u8, text, "再起動して設定を確認") != null);
                try testing.expectEqual(mode == .rollback_and_close, std.mem.indexOf(u8, text, "接続終了 エラー 5") != null);
                try testing.expectError(error.DatabaseClosedAfterRollbackFailure, app_settings.writePreferences(&app, requested));
                try testing.expectEqualDeep(codes, db.failureCodes());
            }
        }
        var reopened = try storage.Store.openForTest(heap, path);
        defer reopened.close();
        var saved = try reopened.load(heap);
        defer saved.deinit();
        try testing.expect(storage.Data.eql(default_data, saved.data));
        try testing.expectEqual(@as(i64, 0), try reopened.db.scalarInt("SELECT COUNT(*) FROM verify_key_commit_child", &.{}));
    }
}

test "startup keyboard-hook failure advice includes the native cause" {
    try @import("test_mode.zig").requireHeadless();
    const heap = std.testing.allocator;
    const text = try hookFailureMessage(heap, win.ERROR_ACCESS_DENIED);
    defer heap.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "再起動") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Windows エラー 5") != null);
}

test "desktop: modal recall preserves hidden host invisibility and dialogParent excludes minimized windows" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const heap = testing.allocator;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "recall.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    try db.save(.{});
    var app: App = .{
        .executable = undefined,
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
    };
    defer app.deinit();
    try openApp(&app, windows.wide("ChatPalette.TestRecall"));
    try testing.expect(app.ensurePalette());
    app.startup_ready = true;
    try testing.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(app.window));

    // When palette is visible and disabled by a modal dialog, presentExisting must not expose the hidden host window.
    _ = win.ShowWindow(app.ui.palette.window, win.SW_SHOWNOACTIVATE);
    _ = win.EnableWindow(app.ui.palette.window, 0);
    defer _ = win.EnableWindow(app.ui.palette.window, 1);
    const modal_guard = app.enterModal(.modal_dialog, app.ui.palette.window);
    app.presentExisting();
    try testing.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(app.window));
    modal_guard.end();

    // Even when modal_owner is the hidden host itself (tray-launched modal), presentExisting must not expose it.
    const host_modal_guard = app.enterModal(.modal_dialog, app.window);
    app.presentExisting();
    try testing.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(app.window));
    host_modal_guard.end();

    // Minimized palette must not be chosen by dialogParent().
    _ = win.EnableWindow(app.ui.palette.window, 1);
    _ = win.ShowWindow(app.ui.palette.window, win.SW_SHOWMINNOACTIVE);
    if (win.IsIconic(app.ui.palette.window) != 0) {
        try testing.expectEqual(app.window, app.dialogParent());
    }
}

test "committed reaction preparation finishes after stop and worker stopping rejects new requests" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    var app: App = .{
        .executable = undefined,
        .db = undefined,
        .snapshot = undefined,
        .history = undefined,
        .running_digest = null,
    };
    defer if (app.reactions.result) |result| result.deinit();

    // D9-1: App.stop() increments reactions.generation while keeping a committed preparation alive.
    // Completing the post-save sync must still clear preparation and publish the final result.
    const pending: reaction_registration.Preparation = .{
        .mode = .reaction_capture,
        .browser = .brave,
        .target = 1,
        .video = "Fixture0001".*,
        .page = @splat(0),
        .generation = 0,
        .due = 0,
        .committed = true,
    };
    app.reactions.activity = .{ .preparing = pending };
    app_reactions.stop(&app);
    try testing.expectEqual(@as(u64, 1), app.reactions.generation);
    try testing.expect(app.reactions.activity == .preparing and app.reactions.isRunning());
    try testing.expectEqual(diagnostic.Phase.stopping, app.diagnosticReactionPhase(0));

    app_reactions.finishCommittedPreparation(&app, pending, null);
    try testing.expect(app.reactions.activity == .idle);
    try testing.expect(!app.reactions.isRunning());
    try testing.expectEqual(feedback.Reason.saved, app.reactions.result.?.reason);
    try testing.expectEqual(diagnostic.State.registered, app.diag.registration.?.state);

    // Also verify the sync-failure branch after stop().
    const failed_pending: reaction_registration.Preparation = .{
        .mode = .reaction_capture,
        .browser = .brave,
        .target = 1,
        .video = "Fixture0001".*,
        .page = @splat(0),
        .generation = app.reactions.generation,
        .due = 0,
        .committed = true,
    };
    app.reactions.activity = .{ .preparing = failed_pending };
    app_reactions.stop(&app);
    try testing.expect(app.reactions.activity == .preparing);
    app_reactions.finishCommittedPreparation(&app, failed_pending, "sync failed");
    try testing.expect(app.reactions.activity == .idle);
    try testing.expect(!app.reactions.isRunning());
    try testing.expectEqual(feedback.Reason.saved_sync_failed, app.reactions.result.?.reason);
    try testing.expectEqual(diagnostic.State.sync_failed, app.diag.registration.?.state);

    // D9-4: Worker stopping must reject new requests with WorkerBusy without overwriting diagnostics.
    app.diag.mode = .verify_input;
    app.async_worker.stopping.store(true, .release);
    defer app.async_worker.stopping.store(false, .release);
    try testing.expectError(error.WorkerBusy, app.async_worker.submitTyped(testing.allocator, windows.wide("fixture.exe"), .{ .reaction_check = .{ .hwnd = 0, .video = "", .page = "0123456789abcdef0123456789abcdef" } }));
    try testing.expectEqual(transport.Mode.verify_input, app.diag.mode.?);
}

test "detectProfile schedules queued drain, failed changeMode preserves detected_profile, and hidden detect marks pending refresh" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    const heap = testing.allocator;

    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "mode-and-drain.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    try db.save(.{
        .preferences = .{ .auto_mode = true, .input_profile_id = "profile-1" },
        .profiles = &.{.{ .id = "profile-1", .name = "Tester", .channel = "UC-TEST-0001" }},
    });
    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
    };
    defer app.deinit();

    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestDrainHost;
    app.window = host;
    app.target = host;
    FakeForeground.current = host;
    defer FakeForeground.current = null;
    app.foreground_reader = FakeForeground.read;

    // D10-1: A shortcut enqueued while detectProfile runs must re-post a drain host event on async completion.
    app.active_job = .{
        .request_id = 5,
        .mode = .resolve,
        .generation = app.queue.generation,
        .state = .{ .detect_profile = .{
            .source = .change_mode,
            .context = app.paletteContext(),
            .origin = host,
            .browser_cache = .{ .known = "brave" },
        } },
    };
    try app.queue.enqueue(allocator, .{ .action = .chat_focus, .window = 1 }, 0, null);
    const detect_done: transport.AsyncClient.Completed = .{
        .request_id = 5,
        .mode = .resolve,
        .outcome = .{ .failed = error.WorkerTimeout },
        .elapsed_ms = 10,
    };
    app_jobs.completeJob(&app, &detect_done);
    try testing.expect(app.queue.busy());
    var posted: win.MSG = undefined;
    try testing.expect(win.PeekMessageW(&posted, host, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE) != 0);
    try testing.expectEqual(host_bridge.HostEvent.drain, app.events.pop().?);
    app.queue.cancel();

    // D10-2: Failed changeMode must restore detected_profile instead of corrupting live state.
    app.ui.palette.setDetectedProfile(true);
    try db.db.exec("PRAGMA query_only=ON");
    app_jobs.changeMode(&app, false);
    try testing.expect(app.snapshot.data.preferences.auto_mode);
    try testing.expect(app.ui.palette.detected_profile);
    try db.db.exec("PRAGMA query_only=OFF");

    // D10-5: Flipping detected_profile on a hidden palette without changing input_profile_id must mark saved_refresh_pending.
    app.ui.palette.setDetectedProfile(false);
    app.ui.palette.saved_refresh_pending = false;
    const matched = try app_settings.selectDetectedProfile(&app, "UC-TEST-0001", .immediate);
    try testing.expect(matched.profile != null and !matched.changed);
    try testing.expect(app.ui.palette.detected_profile);
    try testing.expect(app.ui.palette.saved_refresh_pending);
}

test "desktop: openManagement records snapshot version rather than library_revision so later edits still refresh" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const heap = testing.allocator;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "open-mgmt-version.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    try db.save(.{
        .preferences = .{ .auto_mode = true, .input_profile_id = "profile-1" },
        .profiles = &.{.{ .id = "profile-1", .name = "Tester", .channel = "UC-VER-0001" }},
        .shared_items = &.{.{ .id = "s1", .name = "Initial", .text = "body-1" }},
    });
    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
    };
    defer app.deinit();
    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestOpenManagementHost;
    app.window = host;
    try app.ui.palette.open(host);
    try app.ui.manager.open(host, &db, &app.snapshot, &app.history);

    // D11-1: Advance library_revision ahead of snapshot.version (e.g. via preference saves),
    // then trigger openManagement(true) with lost_automatic_target.
    const initial_version = app.snapshot.version;
    app.library_revision = initial_version + 1;
    app.ui.palette.setDetectedProfile(true);
    app.target = null;
    app.openManagement(true);
    try testing.expectEqual(@as(?u64, initial_version), app.ui.palette.current_snapshot_version);
    app.ui.palette.show();
    try testing.expectEqual(@as(usize, 1), app.ui.palette.count);

    // Now publish a new library snapshot whose version equals the old library_revision (initial_version + 1).
    const next = try storage.Snapshot.clone(heap, .{
        .preferences = app.snapshot.data.preferences,
        .profiles = app.snapshot.data.profiles,
        .shared_items = &.{
            .{ .id = "s1", .name = "Initial", .text = "body-1" },
            .{ .id = "s2", .name = "Added", .text = "body-2" },
        },
    });
    app.snapshot.deinit();
    app.snapshot = next;
    try testing.expectEqual(initial_version + 1, app.snapshot.version);
    app.refreshPalette();
    try testing.expectEqual(@as(usize, 2), app.ui.palette.count);
}

test "desktop: quit while modal is active refuses without setting quitting and Store.close is idempotent" {
    try @import("test_mode.zig").requireDesktop();
    const testing = std.testing;
    const heap = testing.allocator;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "quit-modal.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    try db.save(.{});
    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
    };
    defer app.deinit();
    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestQuitModalHost;
    app.window = host;
    {
        const modal_guard = app.loop_scope.enter(.modal_dialog);
        defer modal_guard.end();
        app_jobs.quit(&app, false);
        try testing.expect(!app.isQuitting());
    }
    // D16-2 / D17-1 / D17-2 / D18-2 / D18-3 / V19-2: Popup menus on App or Management, quitting, and confirming/busy states
    // consistently gate idle, edit, menu entry, shortcuts, and the low-level keyboard hook context via InteractionPolicy.
    {
        const guard = app.loop_scope.enter(.popup_menu);
        defer guard.end();
        try testing.expect(app.hasPopupMenu());
        try testing.expect(!app.canEdit());
        try testing.expect(!app.shortcutAllowed(.palette));
        try testing.expect(keyboardContext(&app, .stop).suspended);
        try testing.expect(!keyboardContext(&app, .stop).stoppable);
    }

    {
        const guard = app.ui.manager.loop_scope.enter(.popup_menu);
        defer guard.end();
        try testing.expect(app.hasPopupMenu());
        try testing.expect(!app.canEdit());
        try testing.expect(!app.shortcutAllowed(.palette));
        try testing.expect(keyboardContext(&app, .palette).suspended);
    }

    {
        const guard = app.ui.manager.loop_scope.enter(.confirm_box);
        defer guard.end();
        try testing.expect(!app.canStartEdit());
        try testing.expect(!keyboardContext(&app, .chat_focus).browser);
        // D18-2: contextMenu / reactionMenu must return immediately while confirming instead of nesting TrackPopupMenu.
        contextMenu(&app, .palette, null);
        reactionMenu(&app, null);
    }

    app.async_worker.active.store(true, .release);
    app.lifecycle = .quitting;
    try testing.expect(keyboardContext(&app, .stop).suspended);
    try testing.expect(!keyboardContext(&app, .stop).stoppable);
    app.async_worker.active.store(false, .release);
    app.lifecycle = .running;

    // D16-1 / D17-3 / D18-1 / V19-1: Closed Store.failureCodes returns zero codes safely and session_ended keeps quitting locked.
    db.close();
    const codes = db.failureCodes();
    try testing.expectEqual(@as(c_int, 0), codes.original);
    try testing.expect(codes.rollback == null);
    try testing.expect(codes.close == null);
    app.lifecycle = .session_ended;
    app_jobs.finishQuit(&app);
    try testing.expect(app.isQuitting() and app.isSessionEnded());
}

test "desktop: link_profile save completes asynchronously through single async_worker path without legacy worker" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    const heap = t.allocator;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const db_path = try std.fs.path.join(heap, &.{ root, "async-link-save.db" });
    defer heap.free(db_path);
    var db = try storage.Store.openForTest(heap, db_path);
    defer db.close();
    try db.save(.{ .profiles = &.{.{ .id = "p1", .name = "既存配信者" }} });
    var app: App = .{
        .executable = windows.wide("missing-async-link.exe"),
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
    };
    defer app.deinit();
    attachHost(&app);
    app.window = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestAsyncLinkHost;
    try app.ui.palette.open(app.window);
    app.ui.palette.host_sink = app.paletteSink();
    try app.ui.manager.open(app.window, &db, &app.snapshot, &app.history);
    app.ui.manager.host_sink = app.managementSink();
    app.target = app.window;

    var owner_pid: win.DWORD = 0;
    _ = win.GetWindowThreadProcessId(app.window, &owner_pid);
    var initial: management.ChannelRequest = .{
        .author = "AsyncCaster",
        .channel = "/@async-caster",
        .target = windows.number(app.window),
        .target_pid = owner_pid,
    };
    app.ui.manager.openResolvedLink("p1", &initial, false);
    try t.expect(app.ui.manager.dialog.window != null);
    const editor_hwnd = app.ui.manager.dialog.window;
    const editor_gen = app.ui.manager.dialog.generation;

    // Simulate async verify-for-save completion through app_jobs without spawning any second worker.
    app.ui.manager.dialog.lifecycle = .saving;
    app.active_job = .{
        .request_id = 33,
        .mode = .resolve,
        .generation = app.queue.generation,
        .state = .{ .resolve_channel = .{
            .purpose = .{ .verify_for_save = .{
                .editor_window = editor_hwnd,
                .target_id = try allocator.dupe(u8, "p1"),
                .display_name = try allocator.dupe(u8, "AsyncCaster"),
            } },
            .lookup_origin = .{
                .target = app.window,
                .owner = owner_pid,
                .foreground = win.GetForegroundWindow(),
                .generation = app.queue.generation,
            },
            .manager_window = app.ui.manager.window,
            .editor_generation = editor_gen,
        } },
    };
    const link_done: transport.AsyncClient.Completed = .{
        .request_id = 33,
        .mode = .resolve,
        .outcome = .{ .reply = try transport.Reply.initBinary(heap, 33, 0, .ok, "", "AsyncCaster", "/@async-caster", "", null) },
        .elapsed_ms = 4,
    };
    app_jobs.completeJob(&app, &link_done);
    try t.expect(app.ui.manager.dialog.window == null);
    try t.expect(app.ui.manager.dialog.lifecycle != .saving);
    try t.expect(!app.isWorkerRunning());
    try t.expectEqualStrings("/@async-caster", app.snapshot.data.findProfile("p1").?.channel);
}

test "async worker job gates interaction state, drops stale completions, and aborts cleanly on WM_ENDSESSION" {
    try @import("test_mode.zig").requireHeadless();
    const testing = std.testing;
    const heap = testing.allocator;
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realpathAlloc(heap, ".");
    defer heap.free(root);
    const path = try std.fs.path.join(heap, &.{ root, "async-jobs.db" });
    defer heap.free(path);
    var db = try storage.Store.openForTest(heap, path);
    defer db.close();
    try db.save(.{});
    var app: App = .{
        .executable = windows.wide("missing-async-fixture.exe"),
        .db = &db,
        .snapshot = try db.load(heap),
        .history = storage.LibraryHistory.init(heap),
        .running_digest = null,
    };
    defer app.deinit();

    // Active async job gates edit/worker state cleanly without setting legacy worker.active.
    app.active_job = .{
        .request_id = 77,
        .mode = .browser_context,
        .state = .stopping_worker,
    };
    try testing.expect(app.isWorkerActive());
    try testing.expect(!app.canEdit());

    // Stale completion IDs must be ignored without clearing the active job.
    app_jobs.handleWorkerDone(&app, 76);
    try testing.expect(app.active_job != null);
    try testing.expectEqual(@as(u64, 77), app.active_job.?.request_id);

    // WM_ENDSESSION clears active_job, terminates async_worker cleanly, and prevents respawning.
    app_jobs.shutdownForEndSession(&app);
    try testing.expect(app.active_job == null);
    try testing.expect(app.isSessionEnded());
    try testing.expect(!app.isWorkerActive());
    try testing.expect(!app.isWorkerRunning());
    // Consume the WM_QUIT posted by shutdownForEndSession so subsequent tests see a clean thread queue.
    _ = testTakeQuitMessage(&app);
}

test "RegistrationCache tracks all 6 supported browsers and misses immediately when Store is unusable" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);
    const db_path = try std.fs.path.join(t.allocator, &.{ root, "reg-cache.db" });
    defer t.allocator.free(db_path);
    var db = try storage.Store.openForTest(t.allocator, db_path);
    var snap = try db.load(t.allocator);
    defer snap.deinit();

    var cache: app_state.RegistrationCache = .{};
    const browsers = [_][]const u8{ "chrome", "msedge", "firefox", "brave", "opera", "vivaldi" };
    for (browsers, 0..) |name, i| {
        cache.put(&db, name, (i % 2) == 0);
    }
    for (browsers, 0..) |name, i| {
        try t.expectEqual(@as(?bool, (i % 2) == 0), cache.lookup(&db, name));
    }
    // Unrecognized browser names are never cached.
    cache.put(&db, "unrecognized", true);
    try t.expect(cache.lookup(&db, "unrecognized") == null);

    // Closing the store makes it unusable; cache must immediately miss instead of returning stale booleans.
    db.close();
    try t.expect(!db.isUsable());
    for (browsers) |name| {
        try t.expect(cache.lookup(&db, name) == null);
    }
}

test "updateReactionProgress clamps messages exceeding summary_capacity on a valid UTF-8 boundary" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);
    const db_path = try std.fs.path.join(t.allocator, &.{ root, "progress-clamp.db" });
    defer t.allocator.free(db_path);
    var db = try storage.Store.openForTest(t.allocator, db_path);
    defer db.close();
    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = &db,
        .snapshot = try db.load(t.allocator),
        .history = storage.LibraryHistory.init(t.allocator),
        .running_digest = null,
    };
    defer app.deinit();

    // 250 repeats of 3-byte Japanese char "あ" = 750 bytes (> 600 summary_capacity), with 1 ASCII prefix
    // so byte 600 lands mid-codepoint (600 - 1 = 599 = 199*3 + 2).
    const long_msg = "x" ++ ("あ" ** 250);
    try t.expect(long_msg.len > app_state.summary_capacity);
    // Enter rendering_progress so pending_progress is captured without needing native windows.
    app.reactions.rendering_progress = true;
    app_reactions.updateReactionProgress(&app, long_msg, .running);
    app.reactions.rendering_progress = false;
    const captured = app.reactions.pending_progress orelse return error.ExpectedClampedProgress;
    try t.expect(captured.len <= app_state.summary_capacity);
    try t.expectEqual(@as(usize, 1 + 199 * 3), captured.len);
    try t.expect(std.unicode.utf8ValidateSlice(captured.text[0..captured.len]));
}

test "V29-13C regressions: PublishedList O(1) slotOwner, RegistrationCache persistence, and modal/popup invariants" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    const PublishedList = @import("management_list.zig").PublishedList;

    // 1. PublishedList.slotOwner uses O(1) ScopeItems.findSlot across >256-item chunked scopes.
    var items: [300]storage.Item = undefined;
    var id_bufs: [300][16]u8 = undefined;
    for (0..300) |i| {
        const id = std.fmt.bufPrint(&id_bufs[i], "item-{d}", .{i}) catch unreachable;
        items[i] = .{
            .id = id,
            .name = id,
            .text = "body",
            .slot = if (i == 5) 1 else if (i == 290) 2 else 0,
        };
    }
    var snap = try storage.Snapshot.clone(t.allocator, .{ .shared_items = &items });
    defer snap.deinit();
    const published = try PublishedList.capture(t.allocator, &snap, "", .{ "K1", "K2" });
    defer published.release();
    try t.expectEqualStrings("item-5", published.slotOwner(1).?.id);
    try t.expectEqualStrings("item-290", published.slotOwner(2).?.id);
    try t.expect(published.slotOwner(0) == null);
    try t.expect(published.slotOwner(3) == null);

    // 2. RegistrationCache persists across palette presentation and auto-invalidates on registration save.
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);
    const db_path = try std.fs.path.join(t.allocator, &.{ root, "v29-reg-cache.db" });
    defer t.allocator.free(db_path);
    var db = try storage.Store.openForTest(t.allocator, db_path);
    defer db.close();
    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = &db,
        .snapshot = try db.load(t.allocator),
        .history = storage.LibraryHistory.init(t.allocator),
        .running_digest = null,
    };
    defer app.deinit();

    var label_buf: [192]u8 = undefined;
    _ = app.registrationLabel("brave", &label_buf);
    try t.expectEqual(@as(?bool, false), app.registration_cache.lookup(&db, "brave"));
    // Saving a new registration advances db.registration_revision and auto-misses the cache.
    try db.saveRegistration(
        \\{"browser":"brave","tokens":[{"name":"Heart","id":"","class":"","type":50000},{"name":"Smile","id":"","class":"","type":50000},{"name":"Party","id":"","class":"","type":50000},{"name":"Surprise","id":"","class":"","type":50000},{"name":"100 points","id":"","class":"","type":50000}]}
    );
    try t.expect(app.registration_cache.lookup(&db, "brave") == null);
    _ = app.registrationLabel("brave", &label_buf);
    try t.expectEqual(@as(?bool, true), app.registration_cache.lookup(&db, "brave"));

    // 3. App.isModal() == Snapshot.hasAnyModal() and popup_menu blocks palette reveal after insert.
    {
        const mgr_guard = app.ui.manager.loop_scope.enter(.confirm_box);
        defer mgr_guard.end();
        const popup_guard = app.loop_scope.enter(.popup_menu);
        defer popup_guard.end();
        const s = app.interactionState(false);
        try t.expect(s.hasPopupMenu());
        try t.expect(s.hasAnyModal());
        try t.expectEqual(s.hasAnyModal(), app.isModal());
        try t.expect(!interaction.Policy.canRevealPaletteAfterInsert(s));
    }
}

test "V30-14C headless regressions: detectProfile ticket preservation and Policy-gated reportPaletteFailure" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    const channel_jobs = @import("app_jobs_channel.zig");

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);
    const db_path = try std.fs.path.join(t.allocator, &.{ root, "v30-14c-headless.db" });
    defer t.allocator.free(db_path);
    var db = try storage.Store.openForTest(t.allocator, db_path);
    defer db.close();

    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = &db,
        .snapshot = try db.load(t.allocator),
        .history = storage.LibraryHistory.init(t.allocator),
        .running_digest = null,
    };
    defer app.deinit();

    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestV30Host;
    app.window = host;
    app.target = host;
    FakeForeground.current = host;
    defer FakeForeground.current = null;
    app.foreground_reader = FakeForeground.read;

    // BUG #1: startDetectProfile failing submitTyped (e.g. worker stopping/busy) must restore QueueTicket
    // ownership so queue.generation does not advance and paletteContextCurrent() stays true.
    app.async_worker.stopping.store(true, .release);
    defer app.async_worker.stopping.store(false, .release);
    try app.queue.enqueue(allocator, .{ .action = .palette, .window = windows.number(host) }, 0, null);
    var ticket = app.queue.nextTicket() orelse return error.ExpectedQueueTicket;
    const gen_before = app.queue.generation;
    const ctx = app.paletteContext();
    var detect_job: app_state.DetectJob = .{
        .source = .{ .show = .{
            .target_source = .{ .shortcut = ticket.take() },
            .returning_from = null,
            .had_detected = false,
        } },
        .context = ctx,
        .origin = host,
        .browser_cache = .{ .known = "brave" },
    };
    defer detect_job.deinit();
    try t.expect(channel_jobs.startDetectProfile(&app, &detect_job) != .started);
    try t.expectEqual(gen_before, app.queue.generation);
    try t.expect(app.paletteContextCurrent(ctx));
    try t.expect(detect_job.source.show.target_source == .shortcut);
    try t.expect(detect_job.source.show.target_source.shortcut.isActive());

    // BUG #2: reportPaletteFailure must honor Policy.canRevealPaletteAfterInsert (returns false during popup menu).
    {
        const popup = app.loop_scope.enter(.popup_menu);
        defer popup.end();
        try t.expect(!app_input.reportPaletteFailure(&app, ctx, error.VideoUnavailable));
    }
}

test "desktop: V30-14C regressions: Editor modal lock, Management filterMessageForRoot, syncOperationButtons, ShortcutDialog owner" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);
    const db_path = try std.fs.path.join(t.allocator, &.{ root, "v30-14c-desktop.db" });
    defer t.allocator.free(db_path);
    var db = try storage.Store.openForTest(t.allocator, db_path);
    defer db.close();
    try db.save(.{
        .shared_items = &.{.{ .id = "s1", .name = "Item 1", .text = "hello" }},
    });

    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = &db,
        .snapshot = try db.load(t.allocator),
        .history = storage.LibraryHistory.init(t.allocator),
        .running_digest = null,
    };
    defer app.deinit();

    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestV30DesktopHost;
    app.window = host;
    attachHost(&app);
    try app.ui.palette.open(host);
    try app.ui.manager.open(host, &db, &app.snapshot, &app.history);
    app.ui.manager.host_sink = app.managementSink();
    app.ui.manager.show();

    // BUG #5: syncOperationButtons syncs Management whenever last_applied_edit_allowed != can_edit,
    // even if Palette's button state was already updated separately.
    app_reactions.syncOperationButtons(&app);
    try t.expectEqual(@as(?bool, true), app.ui.manager.last_applied_edit_allowed);
    app.queue.active = true;
    app.reactions.activity = .{ .starting = .{ .window = 1, .generation = app.queue.generation } };
    app_reactions.syncPaletteButtonsOnly(&app);
    try t.expectEqual(@as(?bool, true), app.ui.manager.last_applied_edit_allowed);
    app_reactions.syncOperationButtons(&app);
    try t.expectEqual(@as(?bool, false), app.ui.manager.last_applied_edit_allowed);
    app.reactions.activity = .idle;
    app.queue.active = false;
    app_reactions.syncOperationButtons(&app);
    try t.expectEqual(@as(?bool, true), app.ui.manager.last_applied_edit_allowed);

    // Open Management item editor for BUG #3 & BUG #4.
    try app.ui.manager.dialog.openAt(app.ui.manager.editorHost(), .add_item, null, "");
    try t.expect(app.ui.manager.dialog.window != null);
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(app.ui.manager.window));

    // BUG #4: filterMessageForRoot with root == manager.window must NOT misroute VK_ESCAPE into dialog.
    var escape_msg = std.mem.zeroes(win.MSG);
    escape_msg.hwnd = app.ui.manager.window;
    escape_msg.message = win.WM_KEYDOWN;
    escape_msg.wParam = win.VK_ESCAPE;
    _ = app.ui.manager.filterMessageForRoot(app.ui.manager.window, &escape_msg);
    try t.expect(app.ui.manager.dialog.window != null);

    // BUG #3: While a visible owned successor modal holds manager.window disabled, closing Editor must NOT
    // re-enable manager.window or trigger a false parent-restore error notice.
    const successor = win.CreateWindowExW(
        0,
        windows.wide("STATIC"),
        windows.wide(""),
        windows.ws_popup | win.WS_VISIBLE,
        0,
        0,
        10,
        10,
        app.ui.manager.window,
        null,
        win.GetModuleHandleW(null),
        null,
    ) orelse return error.TestV30Successor;
    defer {
        _ = win.DestroyWindow(successor);
        if (app.ui.manager.window != null) _ = win.EnableWindow(app.ui.manager.window, 1);
    }
    app.ui.manager.dialog.close();
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(app.ui.manager.window));
    try t.expect(!app.ui.manager.notice_banner.isAlert());
    _ = win.DestroyWindow(successor);
    _ = win.EnableWindow(app.ui.manager.window, 1);
    try t.expect(win.IsWindowEnabled(app.ui.manager.window) != 0);

    // BUG #6: ShortcutDialog derives modal owner from shortcuts.owner.parent without polluting App.modal_state.
    menuCommand(&app, menu_keys);
    try t.expect(app.ui.shortcuts.isOpen());
    try t.expect(app.isModal());
    try t.expectEqual(app.ui.manager.window, app.ui.shortcuts.owner.parent);
    try t.expectEqual(app_state.ModalState.none, app.modal_state);
    app.ui.shortcuts.close();
    try t.expect(!app.isModal());
    try t.expectEqual(@as(win.HWND, null), app.ui.shortcuts.owner.parent);
    try t.expectEqual(app_state.ModalState.none, app.modal_state);
}

test "V32 16C: handlePaletteInsertDone records diag.state even when UI reveal is skipped, and shutdownForEndSession clears events and blocks disk I/O" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    const input_jobs = @import("app_jobs_input.zig");
    var snap = try storage.Snapshot.clone(t.allocator, .{
        .shared_items = &.{.{ .id = "s1", .name = "N", .text = "Hello", .slot = 0 }},
    });
    defer snap.deinit();
    const FakeFg = struct {
        fn other() callconv(.winapi) win.HWND {
            return @ptrFromInt(0x9999);
        }
    };
    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = undefined,
        .snapshot = snap,
        .history = undefined,
        .running_digest = null,
        .foreground_reader = FakeFg.other,
    };
    defer app.queue.deinit(allocator);
    app.target = @ptrFromInt(0x1000);

    const plan = try operations.InputPlan.capture(allocator, app.snapshot.data, app.input_settings_revision, "", app.snapshot.data.shared_items[0]);
    var job: app_state.PaletteInsertJob = .{
        .owner = app.paletteContext(),
        .plan = plan,
        .auto_profile = false,
        .profile_confirmed = false,
        .step = .commit,
        .video = "dQw4w9WgXcQ".*,
    };
    defer job.deinit();
    // Unexpected `.ok` reply on `.commit` while foreground moved elsewhere (UI reveal skipped).
    const reply = try transport.Reply.initBinary(allocator, 1, 0x1000, .ok, "dQw4w9WgXcQ", "", "", "", null);
    defer reply.deinit();
    input_jobs.handlePaletteInsertDone(&app, &job, &reply);
    try t.expectEqual(diagnostic.State.unknown, app.diag.state.?);

    // shutdownForEndSession clears pending host events and disables distributionStatus I/O.
    _ = app.events.push(null, .drain);
    try t.expect(app.events.hasPending());
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);
    const db_path = try std.fs.path.join(t.allocator, &.{ root, "end-session.db" });
    defer t.allocator.free(db_path);
    var db = try storage.Store.open(t.allocator, db_path);
    defer db.close();
    app.db = &db;
    app_jobs.shutdownForEndSession(&app);
    try t.expect(app.isSessionEnded());
    try t.expect(!app.events.hasPending());
    try t.expectEqual(diagnostic.Distribution.running_unknown, app.distributionStatus(true));
    // Drain WM_QUIT posted by shutdownForEndSession so subsequent tests on this thread stay clean.
    var msg: win.MSG = undefined;
    _ = win.PeekMessageW(&msg, null, win.WM_QUIT, win.WM_QUIT, win.PM_REMOVE);
}

test "desktop: V32 16C ModalOwner.lockInPlace reentrancy, Overlay anchor DPI/border, and fitWindow hidden-owner centering" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;

    // 1. ModalOwner.lockInPlace: reentrant unlock inside WM_ENABLE(FALSE) must leave parent enabled and owner cleared.
    const parent = win.CreateWindowExW(
        0,
        windows.wide("STATIC"),
        windows.wide(""),
        windows.ws_popup | win.WS_VISIBLE,
        100,
        100,
        200,
        150,
        null,
        null,
        win.GetModuleHandleW(null),
        null,
    ) orelse return error.TestCreateParent;
    defer _ = win.DestroyWindow(parent);

    const Reentry = struct {
        owner: *windows.ModalOwner,
        fired: bool = false,

        fn subclass(hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: usize, ref: usize) callconv(.winapi) win.LRESULT {
            const self: *@This() = @ptrFromInt(ref);
            if (msg == win.WM_ENABLE and wparam == 0 and !self.fired) {
                self.fired = true;
                _ = self.owner.unlock(null, null);
            }
            return windows.DefSubclassProc(hwnd, msg, wparam, lparam);
        }
    };
    var modal_owner: windows.ModalOwner = .{};
    var reentry: Reentry = .{ .owner = &modal_owner };
    try t.expect(windows.SetWindowSubclass(parent, Reentry.subclass, 91, @intFromPtr(&reentry)) != 0);
    defer _ = windows.RemoveWindowSubclass(parent, Reentry.subclass, 91);

    modal_owner.lockInPlace(parent);
    try t.expect(reentry.fired);
    try t.expect(win.IsWindowEnabled(parent) != 0);
    try t.expectEqual(@as(win.HWND, null), modal_owner.parent);
    try t.expect(!modal_owner.was_enabled);

    // 2. Overlay.openWithSink(host, sink, anchor): initial creation uses anchor DPI and preserves 2*SM_CXBORDER / 2*SM_CYBORDER.
    var overlay: feedback.Overlay = .{};
    defer overlay.close();
    try overlay.openWithSink(parent, null, parent);
    try t.expectEqual(parent, overlay.anchor);
    var ov_rect: win.RECT = undefined;
    try t.expect(win.GetWindowRect(overlay.window, &ov_rect) != 0);
    const expected_bx = win.GetSystemMetricsForDpi(win.SM_CXBORDER, overlay.shell.dpi.value) * 2;
    const expected_by = win.GetSystemMetricsForDpi(win.SM_CYBORDER, overlay.shell.dpi.value) * 2;
    try t.expectEqual(overlay.shell.dpi.pixels(400) + expected_bx, ov_rect.right - ov_rect.left);
    try t.expect((ov_rect.bottom - ov_rect.top) >= overlay.shell.dpi.pixels(230) + expected_by);

    // 3. fitWindow with a hidden 0x0 owner centers in work area instead of pinning to (0, 0).
    const hidden_owner = win.CreateWindowExW(
        0,
        windows.wide("STATIC"),
        windows.wide(""),
        windows.ws_popup,
        0,
        0,
        0,
        0,
        null,
        null,
        win.GetModuleHandleW(null),
        null,
    ) orelse return error.TestCreateHiddenOwner;
    defer _ = win.DestroyWindow(hidden_owner);
    const dialog = win.CreateWindowExW(
        0,
        windows.wide("STATIC"),
        windows.wide(""),
        windows.ws_popup,
        0,
        0,
        300,
        200,
        hidden_owner,
        null,
        win.GetModuleHandleW(null),
        null,
    ) orelse return error.TestCreateDialog;
    defer _ = win.DestroyWindow(dialog);
    windows.fitWindow(dialog, hidden_owner);
    const area = windows.workArea(dialog) orelse return error.TestWorkArea;
    var fitted: win.RECT = undefined;
    try t.expect(win.GetWindowRect(dialog, &fitted) != 0);
    const expected_x = area.left + @divTrunc((area.right - area.left) - (fitted.right - fitted.left), 2);
    const expected_y = area.top + @divTrunc((area.bottom - area.top) - (fitted.bottom - fitted.top), 2);
    try t.expectEqual(expected_x, fitted.left);
    try t.expectEqual(expected_y, fitted.top);
}

test "V33 17C: WH_KEYBOARD_LL HostEvent deferral and superseded worker exit notice" {
    try @import("test_mode.zig").requireHeadless();
    const t = std.testing;
    var snap = try storage.Snapshot.clone(t.allocator, .{});
    defer snap.deinit();
    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = undefined,
        .snapshot = snap,
        .history = undefined,
        .running_digest = null,
    };
    try app.events.init();
    defer {
        app.events.deinit();
        app.queue.deinit(allocator);
    }
    attachHost(&app);

    // 1. WH_KEYBOARD_LL `.stop` immediately cancels queue + input lease and enqueues `.stop_reaction`.
    try app.queue.enqueue(allocator, .{ .action = .chat_focus, .window = 0x500 }, 0, null);
    const lease = try app_state.InputLease.acquire(0x500, null);
    const cancel_handle = lease.cancellation.handle;
    app.active_job = .{
        .request_id = 11,
        .mode = .chat_focus,
        .generation = app.queue.generation,
        .input_lease = lease,
        .state = .stopping_worker,
    };
    defer if (app.active_job) |*j| {
        j.deinit();
        app.active_job = null;
    };
    shortcut(&app, .{ .action = .stop, .window = 0x500 });
    try t.expect(!app.queue.busy());
    try t.expectEqual(@as(win.DWORD, win.WAIT_OBJECT_0), win.WaitForSingleObject(cancel_handle, 0));
    try t.expectEqual(host_bridge.HostEvent.stop_reaction, app.events.pop().?);
    app.active_job.?.deinit();
    app.active_job = null;

    // 2. WH_KEYBOARD_LL `.recall_manager` posts `.recall_manager` instead of invoking UI synchronously.
    const FakeFg = struct {
        fn read() callconv(.winapi) win.HWND {
            return @ptrFromInt(0x600);
        }
    };
    app.foreground_reader = FakeFg.read;
    app.ui.manager.dialog.lifecycle = .opening;
    shortcut(&app, .{ .action = .palette, .window = 0x600 });
    try t.expectEqual(host_bridge.HostEvent.recall_manager, app.events.pop().?);
    app.ui.manager.dialog.lifecycle = .idle;

    // 3. `validateCompletedReply` on superseded shortcut job with worker exit failure records `stop_failure`.
    try app.queue.enqueue(allocator, .{ .action = .chat_focus, .window = 0x500 }, 0, null);
    const ticket = app.queue.nextTicket() orelse return error.ExpectedQueueTicket;
    const old_gen = ticket.command.generation;
    try app.queue.enqueue(allocator, .{ .action = .chat_focus, .window = 0x501 }, 0, null);
    try t.expect(app_input.shortcutSuperseded(&app, old_gen));
    var superseded_job: app_jobs.ActiveJob = .{
        .request_id = 12,
        .mode = .chat_focus,
        .generation = old_gen,
        .state = .{ .shortcut = .{ .ticket = ticket, .browser = .brave } },
    };
    defer superseded_job.deinit();
    const done: transport.AsyncClient.Completed = .{
        .request_id = 12,
        .mode = .chat_focus,
        .elapsed_ms = 5,
        .request_may_have_arrived = false,
        .cleanup_failure = error.WorkerDidNotExit,
        .outcome = .{ .failed = error.WorkerTimeout },
    };
    try t.expectError(error.WorkerTimeout, app_jobs.validateCompletedReply(&app, &superseded_job, &done));
    try t.expectEqual(@as(?anyerror, error.WorkerDidNotExit), app.diag.stop_failure);
}

test "desktop: V33 17C positive modal tracking, StatusTip non-owned, WM_ENTERSIZEMOVE/WM_ENTERMENULOOP, tray detect, first-show notice, and async link cancel" {
    try @import("test_mode.zig").requireDesktop();
    const t = std.testing;
    const channel_jobs = @import("app_jobs_channel.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);
    const db_path = try std.fs.path.join(t.allocator, &.{ root, "v33-17c.db" });
    defer t.allocator.free(db_path);
    var db = try storage.Store.openForTest(t.allocator, db_path);
    defer db.close();
    try db.save(.{
        .preferences = .{ .auto_mode = true },
        .shared_items = &.{.{ .id = "s1", .name = "N", .text = "T" }},
    });

    var app: App = .{
        .executable = windows.wide("fixture.exe"),
        .db = &db,
        .snapshot = try db.load(t.allocator),
        .history = storage.LibraryHistory.init(t.allocator),
        .running_digest = null,
    };
    try app.events.init();
    defer app.deinit();
    attachHost(&app);

    const host = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide(""), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestV33Host;
    app.window = host;
    app.events.attachWindow(host);

    // 1. StatusTip is non-owned top-level (`GW_OWNER == null`), and a visible WS_EX_TOOLWINDOW tooltip
    //    does NOT prevent Editor/ShortcutDialog from re-enabling parent, whereas a true `modal_dialog_property` successor DOES.
    try app.ui.status_tip.show(host, "notice", 1000, 5000);
    try t.expect(app.ui.status_tip.window != null);
    try t.expectEqual(@as(win.HWND, null), win.GetWindow(app.ui.status_tip.window, win.GW_OWNER));
    app.ui.status_tip.close();

    try app.ui.manager.open(host, &db, &app.snapshot, &app.history);
    app.ui.manager.host_sink = app.managementSink();
    _ = win.ShowWindow(app.ui.manager.window, win.SW_SHOWNOACTIVATE);

    const tooltip = win.CreateWindowExW(
        win.WS_EX_TOOLWINDOW | win.WS_EX_NOACTIVATE | win.WS_EX_TRANSPARENT,
        windows.wide("STATIC"),
        windows.wide("tip"),
        win.WS_POPUP | win.WS_VISIBLE,
        0,
        0,
        60,
        24,
        app.ui.manager.window,
        null,
        win.GetModuleHandleW(null),
        null,
    ) orelse return error.TestV33Tooltip;
    defer _ = win.DestroyWindow(tooltip);

    try app.ui.manager.dialog.openAt(app.ui.manager.editorHost(), .add_item, null, "");
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(app.ui.manager.window));
    app.ui.manager.dialog.cancel();
    try t.expect(win.IsWindowEnabled(app.ui.manager.window) != 0);

    // True modal successor with `modal_dialog_property` keeps parent disabled on close.
    const successor = win.CreateWindowExW(
        0,
        windows.wide("STATIC"),
        windows.wide("modal"),
        win.WS_POPUP | win.WS_VISIBLE,
        0,
        0,
        80,
        40,
        app.ui.manager.window,
        null,
        win.GetModuleHandleW(null),
        null,
    ) orelse return error.TestV33Successor;
    defer _ = win.DestroyWindow(successor);
    _ = win.SetPropW(successor, windows.modal_dialog_property, successor);
    defer _ = win.RemovePropW(successor, windows.modal_dialog_property);

    try app.ui.manager.dialog.openAt(app.ui.manager.editorHost(), .add_item, null, "");
    app.ui.manager.dialog.cancel();
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(app.ui.manager.window));
    _ = win.EnableWindow(app.ui.manager.window, 1);

    // 2. WM_ENTERSIZEMOVE / WM_ENTERMENULOOP route through WindowShell -> EventQueue nested_loops + hasPopupMenu().
    app.events.setMainLoopActive(true);
    defer app.events.setMainLoopActive(false);
    var msg: win.MSG = undefined;
    _ = win.SendMessageW(app.ui.manager.window, win.WM_ENTERSIZEMOVE, 0, 0);
    app.events.pushFromWorker(.{ .worker_done = 55 });
    try t.expect(win.PeekMessageW(&msg, host, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE) != 0);
    try t.expectEqual(@as(u64, 55), app.events.pop().?.worker_done);
    _ = win.SendMessageW(app.ui.manager.window, win.WM_EXITSIZEMOVE, 0, 0);
    app.events.clear();

    _ = win.SendMessageW(app.ui.manager.window, win.WM_ENTERMENULOOP, 0, 0);
    try t.expect(app.hasPopupMenu());
    _ = win.SendMessageW(app.ui.manager.window, win.WM_EXITMENULOOP, 0, 0);
    try t.expect(!app.hasPopupMenu());
    app.events.clear();

    // 3. First-show auto-detect unlinked channel message persists on newly created Palette (not lost before ensurePalette).
    try t.expect(app.ui.palette.window == null);
    const non_browser_fg = win.CreateWindowExW(0, windows.wide("STATIC"), windows.wide("tray"), 0, 0, 0, 1, 1, null, null, win.GetModuleHandleW(null), null) orelse
        return error.TestV33Fg;
    defer _ = win.DestroyWindow(non_browser_fg);
    FakeForeground.current = non_browser_fg;
    defer FakeForeground.current = null;
    app.foreground_reader = FakeForeground.read;
    app.target = non_browser_fg;
    var detect_job: app_state.DetectJob = .{
        .source = .{ .show = .{ .target_source = .active_window, .returning_from = null, .had_detected = false } },
        .context = app.paletteContext(),
        .origin = non_browser_fg,
        .browser_cache = .{ .known = "brave" },
    };
    defer detect_job.deinit();
    const unlinked_reply = try transport.Reply.initBinary(allocator, 1, 0, .ok, "dQw4w9WgXcQ", "UC_unlinked_v33", "Author", "", null);
    defer unlinked_reply.deinit();
    channel_jobs.handleDetectDone(&app, &detect_job, &unlinked_reply);
    try t.expect(app.ui.palette.window != null);
    const palette_status = try windows.text(app.ui.palette.message, t.allocator);
    defer t.allocator.free(palette_status);
    try t.expect(std.mem.indexOf(u8, palette_status, "未連携") != null);

    // 4. Editor async link save cancel immediately transitions to `.idle`, closes window, and late finishAsyncLinkSave is no-op.
    const candidate: management.ChannelRequest = .{
        .author = "Streamer",
        .channel = "UC_v33_cancel",
        .target = 0x777,
        .target_pid = 42,
    };
    try app.ui.manager.dialog.openLinkWithCandidate(app.ui.manager.editorHost(), "", &candidate, false);
    const editor_hwnd = app.ui.manager.dialog.window;
    const editor_gen = app.ui.manager.dialog.generation;
    app.ui.manager.dialog.lifecycle = .saving;
    app.ui.manager.dialog.cancel();
    try t.expect(app.ui.manager.dialog.lifecycle == .idle);
    try t.expect(app.ui.manager.dialog.window == null);
    try t.expect(app.ui.manager.dialog.generation != editor_gen);
    // Late async completion with stale window & generation must be an absolute no-op (no profile added).
    const before_profiles = app.snapshot.data.profiles.len;
    app.ui.manager.dialog.finishAsyncLinkSave(editor_hwnd, editor_gen, "", "Streamer", &candidate);
    try t.expectEqual(before_profiles, app.snapshot.data.profiles.len);
}
