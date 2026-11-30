//! Level 6 desktop host entry point, Win32 message loop, HostSink wiring, and shortcut hook bridge.
//! Imports app_state, app_settings, app_input, app_reactions, and app_jobs — no circular dependencies, no global App pointer.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const input = @import("input.zig");
const shortcuts = @import("shortcuts.zig");
const instance = @import("instance.zig");
const storage = @import("storage");
const view = @import("palette.zig");
const management = @import("management.zig");
const support = @import("support.zig");
const messages = @import("app_messages.zig");
const interaction = @import("interaction_state.zig");
const host_bridge = @import("host_bridge.zig");
const app_state = @import("app_state.zig");
const app_settings = @import("app_settings.zig");
const app_jobs = @import("app_jobs.zig");
const app_reactions = @import("app_reactions.zig");
const app_tray = @import("app_tray.zig");

const allocator = app_state.allocator;
pub const App = app_state.App;
pub const Startup = app_state.Startup;
pub const Entry = union(enum) {
    desktop: Startup,
    worker: []const u8,
};

pub fn parseArgs(args: []const []const u8) !Entry {
    if (args.len == 0) return .{ .desktop = .normal };
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--smoke")) return .{ .desktop = .smoke };
        if (std.mem.eql(u8, args[0], "--quiet")) return .{ .desktop = .quiet };
    }
    if (args.len == 2 and std.mem.eql(u8, args[0], "-PipeName"))
        return .{ .worker = args[1] };
    return error.InvalidStartupArguments;
}

pub const exports = struct {
    pub const instance = @import("instance.zig");
    pub const management = @import("management.zig");
    pub const operations = @import("operations.zig");
    pub const palette = @import("palette.zig");
    pub const reaction_progress = @import("reaction_progress.zig");
    pub const status_tip = @import("status_tip.zig");
    pub const support = @import("support.zig");
};
pub const PaletteTarget = app_state.PaletteTarget;
const MenuSource = app_tray.MenuSource;
pub const tray_message = windows.app_msg.tray;
const advance_reaction_message = app_reactions.advance_reaction_message;
const timer_reaction_feedback = app_state.timer_reaction_feedback;
const timer_status_tip = app_state.timer_status_tip;
const settingsReadReason = messages.settingsReadReason;
const backupFailureReason = messages.backupFailureReason;
const reportBackupFailure = messages.reportBackupFailure;
const messageBox = messages.messageBox;
const hookFailureMessage = messages.hookFailureMessage;
pub const menu_open = app_tray.menu_open;
pub const menu_quit = app_tray.menu_quit;
pub const menu_restart = app_tray.menu_restart;
pub const menu_manage = app_tray.menu_manage;
pub const menu_keys = app_tray.menu_keys;
pub const menu_help = app_tray.menu_help;
pub const menu_diag = app_tray.menu_diag;
pub const menu_import = app_tray.menu_import;
pub const menu_export = app_tray.menu_export;
pub const menu_capture = app_tray.menu_capture;
pub const menu_check = app_tray.menu_check;
pub const menu_reaction_result = app_tray.menu_reaction_result;

pub fn run(mode: Startup) !void {
    try windows.enableSystemDpi();
    const executable = try windows.currentExecutable(allocator);
    defer allocator.free(executable);
    const path = try std.unicode.utf16LeToUtf8Alloc(allocator, executable);
    defer allocator.free(path);
    const dir = std.fs.path.dirname(path) orelse return error.ExecutablePath;
    const instance_id = try std.ascii.allocLowerString(allocator, dir);
    defer allocator.free(instance_id);
    const owner = (instance.Instance.acquire(instance_id, switch (mode) {
        .normal => .reveal,
        .quiet => .quiet,
        .smoke => null,
    }) catch |failure| {
        if (mode == .normal) switch (failure) {
            error.OtherInstanceAlreadyRunning => messageBox(null, "別のフォルダーのChatPaletteが稼働中です。その本体を終了してから起動してください。", windows.wide("ChatPalette"), win.MB_ICONWARNING),
            error.InstanceNotResponding => messageBox(null, "稼働中のChatPaletteが表示要求に応答しませんでした。", windows.wide("ChatPalette"), win.MB_ICONWARNING),
            else => {},
        };
        return failure;
    }) orelse return;
    const restarting = resident: {
        defer owner.release();
        break :resident try runResident(mode, executable, dir, &owner.window_name);
    };
    if (restarting) try instance.restart(allocator, executable);
}

fn runResident(mode: Startup, executable: [:0]const u16, dir: []const u8, window_name: [:0]const u16) !bool {
    const data_dir = try std.fs.path.join(allocator, &.{ dir, "data" });
    defer allocator.free(data_dir);
    std.fs.cwd().makePath(data_dir) catch |failure| {
        std.debug.print("データフォルダーの準備失敗: {s}\n", .{@errorName(failure)});
        if (mode != .smoke) {
            const guidance = "データフォルダーを準備できません。同じ名前のファイルがないか、書き込み権限があるかを確認してください。";
            if (std.fmt.allocPrint(allocator, "{s}\r\n対象: {s}\r\n原因: {s}", .{ guidance, data_dir, @errorName(failure) })) |details| {
                defer allocator.free(details);
                messageBox(null, details, windows.wide("起動エラー"), win.MB_ICONWARNING);
            } else |_| {
                messageBox(null, guidance, windows.wide("起動エラー"), win.MB_ICONWARNING);
            }
        }
        return failure;
    };
    const db_path = try std.fs.path.join(allocator, &.{ data_dir, "settings.db" });
    defer allocator.free(db_path);
    const opened = try openSettings(db_path, mode);
    var db = opened.db;
    defer db.close();
    const async_hash = if (mode == .smoke) messages.AsyncExecutableHash{} else (messages.AsyncExecutableHash.start(executable) catch messages.AsyncExecutableHash{});
    var app = App{
        .executable = executable,
        .db = &db,
        .snapshot = opened.snapshot,
        .history = storage.LibraryHistory.init(allocator),
        .executable_hash = async_hash,
        .running_executable_stat = async_hash.stat,
        .worker_allocator = allocator,
    };
    defer app.deinit();
    openApp(&app, window_name) catch |failure| {
        if (failure == error.InstallKeyboardHook and mode != .smoke) {
            const details = hookFailureMessage(allocator, app.keyboard.install_error_code) catch return failure;
            defer allocator.free(details);
            messageBox(app.window, details, windows.wide("ショートカットを利用できません"), win.MB_ICONERROR);
        }
        return failure;
    };
    if (mode == .smoke) return false;
    app.startup_ready = true;
    if (mode == .normal) app_jobs.show(&app, .active_window);
    app.events.setMainLoopActive(true);
    defer app.events.setMainLoopActive(false);
    var message: win.MSG = undefined;
    while (true) {
        if (app.isSessionEnded()) break;
        var wait_handles: [2]win.HANDLE = undefined;
        var wait_count: win.DWORD = 0;
        var event_index: ?win.DWORD = null;
        var timer_index: ?win.DWORD = null;
        if (app.events.waitHandle()) |ev| {
            event_index = wait_count;
            wait_handles[wait_count] = ev;
            wait_count += 1;
        }
        if (app.reactions.timer.waitHandle()) |timer_handle| {
            timer_index = wait_count;
            wait_handles[wait_count] = timer_handle;
            wait_count += 1;
        }
        if (wait_count != 0) {
            if (app.events.hasPending()) {
                drainHostEvents(&app);
                continue;
            }
            if (win.PeekMessageW(&message, null, 0, 0, win.PM_REMOVE) != 0) {
                if (message.message == win.WM_QUIT) break;
                dispatch(&app, &message);
                continue;
            }
            if (app.isSessionEnded()) break;
            const wait_result = win.MsgWaitForMultipleObjectsEx(wait_count, &wait_handles, win.INFINITE, win.QS_ALLINPUT, win.MWMO_INPUTAVAILABLE);
            if (wait_result == win.WAIT_FAILED) return error.DesktopMessageLoop;
            if (event_index) |idx| {
                if (wait_result == win.WAIT_OBJECT_0 + idx) {
                    drainHostEvents(&app);
                    continue;
                }
            }
            if (timer_index) |idx| {
                if (wait_result == win.WAIT_OBJECT_0 + idx) {
                    if (interaction.Policy.canAdvanceReactionTimer(app.interactionState(false))) {
                        if (app.reactions.timer.consumeWaitable(app.window)) |kind| switch (kind) {
                            .preparation => app_jobs.prepareNow(&app),
                            .send => app_jobs.advanceReaction(&app),
                        };
                    } else {
                        // Disarm only the signaled waitable handle to avoid spinning, while keeping backup WM_TIMER armed.
                        app.reactions.timer.disarmWaitableOnly();
                    }
                }
            }
            continue;
        }
        const result = win.GetMessageW(&message, null, 0, 0);
        if (result == -1) return error.DesktopMessageLoop;
        if (result == 0) break;
        dispatch(&app, &message);
    }
    return app.isRestarting();
}

pub const Settings = struct { db: storage.Store, snapshot: storage.Snapshot };

pub fn openSettings(path: []const u8, mode: Startup) !Settings {
    while (true) {
        var rejected: ?storage.RejectedClose = null;
        if (readSettingsReporting(path, &rejected)) |settings| return settings else |failure| {
            const reason = settingsReadReason(failure);
            if (rejected) |report| {
                var buffer: [512]u8 = undefined;
                const details = windows.fmtTruncate(&buffer, "{s}\r\n原因: {s} (SQLite {d})\r\n接続の終了を確認できませんでした (SQLite {d})。", .{ reason, @errorName(report.cause), report.sqlite_code, report.close_code });
                std.debug.print("{s}\n", .{details});
                if (mode != .smoke) messageBox(null, details, windows.wide("設定の読み込み失敗"), win.MB_ICONERROR);
                // Returning terminates this startup. Do not move the DB or retry an uncertain handle.
                return failure;
            }
            if (mode == .smoke) {
                std.debug.print("設定の読み込み失敗: {s}\n{s}\n", .{ @errorName(failure), reason });
                return failure;
            }
            var buffer: [640]u8 = undefined;
            const details = windows.fmtTruncate(&buffer, "{s}\r\n原因: {s}\r\n\r\n再試行で読み直し、無視で元の設定を退避して新規起動します。", .{ reason, @errorName(failure) });
            var wide: [buffer.len + 1]u16 = undefined;
            windows.copyText(&wide, details);
            const len = std.mem.indexOfScalar(u16, &wide, 0) orelse wide.len - 1;
            const choice = messages.startupMessageBoxW(null, wide[0..len :0], windows.wide("設定の復旧"), win.MB_ABORTRETRYIGNORE | win.MB_ICONERROR | win.MB_DEFBUTTON1);
            if (choice == win.IDRETRY) continue;
            if (choice != win.IDIGNORE) return failure;
            if (messages.startupMessageBoxW(null, windows.wide("DBと付随ファイルを退避し、空の設定で起動しますか？"), windows.wide("初期化の確認"), win.MB_YESNO | win.MB_ICONWARNING | win.MB_DEFBUTTON2) != win.IDYES) continue;
            var report = storage.backupForReset(allocator, path) catch |cause| {
                reportBackupFailure(path, cause);
                return cause;
            };
            defer report.deinit();
            if (report.failure) |cause| {
                const source = if (report.failure_index) |index| report.files[index].source else path;
                reportBackupFailure(source, cause);
                for (report.files) |file| {
                    if (file.failed_to_restore) |restore| {
                        const message = try std.fmt.allocPrint(allocator, "{s}\r\n退避先 {s}\r\n{s}", .{ file.source, file.destination, backupFailureReason(restore) });
                        defer allocator.free(message);
                        messageBox(null, message, windows.wide("元に戻せなかったファイル"), win.MB_ICONERROR);
                    }
                }
                return cause;
            }
        }
    }
}

pub fn readSettingsReporting(path: []const u8, rejected: ?*?storage.RejectedClose) !Settings {
    var db = try storage.Store.openReporting(allocator, path, rejected);
    errdefer |cause| db.finish(cause, rejected);
    const snapshot = try db.load(allocator);
    return .{ .db = db, .snapshot = snapshot };
}

fn onAsyncWorkerDone(ctx: *anyopaque, request_id: u64) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    app.events.pushFromWorker(.{ .worker_done = request_id });
}

fn onWindowNestedLoop(ctx: *anyopaque, entering: bool, is_menu: bool) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (entering) {
        if (is_menu) app.loop_scope.enterMenuLoop();
        app.events.enterNestedLoop();
    } else {
        app.events.leaveNestedLoop();
        if (is_menu) {
            app.loop_scope.leaveMenuLoop();
            if (!app.hasPopupMenu()) app.postHostEvent(.popup_closed);
        }
    }
}

const palette_sink_vtable: host_bridge.PaletteSink.VTable = .{
    .paletteInsert = struct {
        fn call(ctx: *anyopaque, index: usize) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            app_jobs.insertFromPalette(app, index);
        }
    }.call,
    .paletteStop = struct {
        fn call(ctx: *anyopaque) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            app_reactions.stop(app);
        }
    }.call,
    .paletteManage = struct {
        fn call(ctx: *anyopaque) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            app.openManagement(true);
        }
    }.call,
    .paletteLink = struct {
        fn call(ctx: *anyopaque) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            app.linkFromPalette();
        }
    }.call,
    .paletteSupport = struct {
        fn call(ctx: *anyopaque, anchor: win.HWND) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            contextMenu(app, .palette, anchor);
        }
    }.call,
    .paletteReactionMenu = struct {
        fn call(ctx: *anyopaque, anchor: win.HWND) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            reactionMenu(app, anchor);
        }
    }.call,
    .paletteMode = struct {
        fn call(ctx: *anyopaque, automatic: bool) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            app_jobs.changeMode(app, automatic);
        }
    }.call,
    .paletteProfile = struct {
        fn call(ctx: *anyopaque, index: usize) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            app_settings.changeProfile(app, index);
        }
    }.call,
    .paletteReaction = struct {
        fn call(ctx: *anyopaque, choice: host_bridge.ReactionChoice, save_defaults: bool) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            app_jobs.paletteReaction(app, .{ .kind = choice.kind, .count = choice.count, .interval = choice.interval }, save_defaults);
        }
    }.call,
    .paletteNestedLoop = onWindowNestedLoop,
};

const management_sink_vtable: host_bridge.ManagementSink.VTable = .{
    .managementChanged = struct {
        fn call(ctx: *anyopaque) bool {
            const app: *App = @ptrCast(@alignCast(ctx));
            app.libraryChanged();
            return app.ui.palette.hasRefreshFailure();
        }
    }.call,
    .managementBack = struct {
        fn call(ctx: *anyopaque) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            app_jobs.show(app, .previous_target);
        }
    }.call,
    .managementSupport = struct {
        fn call(ctx: *anyopaque, anchor: win.HWND) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            contextMenu(app, .management, anchor);
        }
    }.call,
    .managementShortcuts = struct {
        fn call(ctx: *anyopaque) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            dialogCommand(app, menu_keys);
        }
    }.call,
    .managementEditAllowed = struct {
        fn call(ctx: *anyopaque) bool {
            const app: *App = @ptrCast(@alignCast(ctx));
            app_reactions.syncPaletteButtonsOnly(app);
            return app.canEdit();
        }
    }.call,
    .managementStartChannelLookup = struct {
        fn call(ctx: *anyopaque, origin: []const u8, return_to_palette: bool) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            app_jobs.startChannelLookup(app, origin, return_to_palette);
        }
    }.call,
    .managementStartChannelVerify = struct {
        fn call(ctx: *anyopaque, editor_window: win.HWND, editor_generation: u64, target_id: []const u8, display_name: []const u8) bool {
            const app: *App = @ptrCast(@alignCast(ctx));
            return app_jobs.startChannelVerifyForSave(app, editor_window, editor_generation, target_id, display_name);
        }
    }.call,
    .managementPopupClosed = struct {
        fn call(ctx: *anyopaque) void {
            const app: *App = @ptrCast(@alignCast(ctx));
            app.postHostEvent(.popup_closed);
        }
    }.call,
    .managementNestedLoop = onWindowNestedLoop,
};

fn onHostPostEvent(ctx: *anyopaque, event: host_bridge.HostEvent) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    app.postHostEvent(event);
}

const host_vtables: host_bridge.HostVTables = .{
    .palette = &palette_sink_vtable,
    .management = &management_sink_vtable,
    .post_event = onHostPostEvent,
    .nested_loop = onWindowNestedLoop,
};

pub fn attachHost(app: *App) void {
    app.host_vtables = &host_vtables;
    app.keyboard.user_data = app;
    app.keyboard.context = keyboardContext;
    app.keyboard.enqueue = shortcut;
    app.async_worker.configureNotifier(app, onAsyncWorkerDone);
}

fn onExecutableHashDone(ctx: *anyopaque) void {
    const events: *host_bridge.EventQueue = @ptrCast(@alignCast(ctx));
    events.pushFromWorker(.executable_hash_done);
}

pub fn openApp(app: *App, owner: [:0]const u16) !void {
    if (!windows.registerClass(instance.class_name, messageHandler)) return error.RegisterDesktopWindow;
    app.taskbar_created = win.RegisterWindowMessageW(windows.wide("TaskbarCreated"));
    try app.events.init();
    attachHost(app);
    app.window = win.CreateWindowExW(0, instance.class_name, owner, 0, 0, 0, 0, 0, null, null, win.GetModuleHandleW(null), app) orelse return error.CreateDesktopWindow;
    app.events.attachWindow(app.window);
    app.executable_hash.attachNotifier(&app.events, onExecutableHashDone);
    // Option 7C-2: Palette (31 child controls) is lazily created on first presentation via App.ensurePalette().
    app.ui.palette.host_sink = app.paletteSink();
    app.ui.palette.deferHiddenRefreshSnapshot(&app.snapshot);
    app_reactions.updateReactionButtons(app);
    try app.keyboard.install(try shortcuts.validate(app.snapshot.data.preferences.shortcut_keys));
    app.tray.install(app.window, tray_message, app.trayProfileName());
}

pub fn drainHostEvents(app: *App) void {
    if (app.draining_events) return;
    app.draining_events = true;
    defer {
        app.draining_events = false;
        app.events.clearWakeIfEmpty();
    }
    while (app.events.pop()) |event| {
        switch (event) {
            .drain => {
                app_reactions.syncOperationButtons(app);
                app_jobs.drain(app);
            },
            .advance_reaction => |generation| if (generation == app.reactions.generation) app_jobs.advanceReaction(app),
            .popup_closed => {
                app_reactions.syncOperationButtons(app);
                app_jobs.finishQuit(app);
                app.scheduleDrain();
            },
            .recall_shortcut_editor => {
                if (app.ui.shortcuts.windowAwayFrom(win.GetForegroundWindow())) |editor| windows.recallOwnedWindow(editor);
            },
            .recall_manager => app.ui.manager.show(),
            .sync_buttons => app_reactions.syncOperationButtons(app),
            .present_reaction_progress => {
                if (!app.isQuitting() and (app.reactions.isRunning() or app.reactions.hide_at != null))
                    app.ui.reaction_progress.show();
            },
            .stop_reaction => app_reactions.stop(app),
            .worker_done => |request_id| app_jobs.handleWorkerDone(app, request_id),
            .executable_hash_done => app.completeExecutableHash(),
        }
        if (app.isSessionEnded()) break;
    }
}

fn finishPopupMenu(app: *App, command: u16) void {
    app_reactions.syncOperationButtons(app);
    if (command != 0 and !app.isQuitting()) menuCommand(app, command);
    app_jobs.finishQuit(app);
    app.scheduleDrain();
}

const PopupGuard = struct {
    app: *App,
    scope: interaction.LoopScope.Guard,

    fn enter(a: *App) PopupGuard {
        const scope = a.loop_scope.enter(.popup_menu);
        a.events.enterNestedLoop();
        app_reactions.syncOperationButtons(a);
        return .{ .app = a, .scope = scope };
    }

    fn end(self: PopupGuard) void {
        self.app.events.leaveNestedLoop();
        self.scope.end();
    }
};

pub fn contextMenu(app: *App, source: MenuSource, anchor: win.HWND) void {
    switch (interaction.Policy.menuOpen(app.interactionState(false), source == .tray)) {
        .allow => {},
        .recall_manager => {
            app.ui.manager.show();
            return;
        },
        .recall_modal => {
            app.recallActiveModal();
            return;
        },
        .busy_notice, .reject => return,
    }
    const owner = if (source == .tray) app.window else app.dialogParent();
    const command = blk: {
        const guard = PopupGuard.enter(app);
        defer guard.end();
        break :blk app_tray.chooseContextMenu(owner, source, anchor);
    };
    finishPopupMenu(app, command);
}

pub fn reactionMenu(app: *App, anchor: win.HWND) void {
    if (interaction.Policy.menuOpen(app.interactionState(false), false) != .allow) return;
    const command = blk: {
        const guard = PopupGuard.enter(app);
        defer guard.end();
        break :blk app_tray.chooseReactionMenu(app.dialogParent(), anchor);
    };
    finishPopupMenu(app, command);
}

pub fn menuCommand(app: *App, command: u16) void {
    switch (command) {
        menu_open => app_jobs.show(app, .tray),
        menu_quit => app_jobs.quit(app, false),
        menu_restart => app_jobs.requestRestart(app),
        menu_manage => app.openManagement(false),
        menu_help, menu_diag, menu_reaction_result => app.showInformation(command),
        menu_keys, menu_import, menu_export => dialogCommand(app, command),
        menu_capture => app_jobs.startPreparation(app, .reaction_capture),
        menu_check => app_jobs.startPreparation(app, .reaction_check),
        else => {},
    }
}

fn onShortcutsClosed(ctx: *anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    app_reactions.updateReactionButtons(app);
    app_jobs.finishQuit(app);
    app.scheduleDrain();
}

const shortcut_sink_vtable: support.ShortcutSink.VTable = .{
    .save = app_settings.saveShortcutDraft,
    .onClosed = onShortcutsClosed,
    .confirm = App.confirmDialog,
    .onNestedLoop = onWindowNestedLoop,
};

pub fn dialogCommand(app: *App, command: u16) void {
    if (!app.canStartEdit()) return;
    const owner = app.dialogParent();
    if (command == menu_keys) {
        // Option 6B: non-nested parent-locked window — owner derives directly from `shortcuts.owner.parent`.
        app.ui.shortcuts.openDialogWithSink(owner, &app.snapshot, .{ .context = app, .vtable = &shortcut_sink_vtable }) catch |failure| {
            app_reactions.updateReactionButtons(app);
            if (!app.isQuitting()) app_settings.saveFailure(app, owner, failure);
            return;
        };
        app_reactions.updateReactionButtons(app);
        return;
    }
    const guard = app.enterModal(.file_picker, owner);
    defer {
        guard.end();
        app_reactions.updateReactionButtons(app);
        app_jobs.finishQuit(app);
    }
    app_reactions.updateReactionButtons(app);
    runFileDialog(app, command, owner) catch |failure| {
        if (!app.isQuitting()) app_settings.saveFailure(app, owner, failure);
    };
}

fn runFileDialog(app: *App, command: u16, parent: win.HWND) !void {
    switch (command) {
        menu_export => {
            const path = (try support.selectJson(parent, true)) orelse return;
            defer allocator.free(path);
            if (app.isQuitting()) return;
            try app.db.exportJson(path);
            app.report("ユーザーデータを保存しました。");
        },
        menu_import => try importData(app, parent),
        else => unreachable,
    }
}

pub fn importData(app: *App, parent: win.HWND) !void {
    const path = (try support.selectJson(parent, false)) orelse return;
    defer allocator.free(path);
    if (app.isQuitting()) return;
    var imported = try storage.readJsonImport(allocator, path);
    errdefer imported.deinit();
    const data = imported.data();
    const bindings = try shortcuts.validate(data.preferences.shortcut_keys);
    var item_count = data.shared_items.len;
    for (data.profiles) |profile| item_count += profile.items.len;
    const confirmation = try std.fmt.allocPrint(allocator, "{s}\r\n弾幕 {d}件、配信者 {d}件、登録 {d}件\r\n\r\nキー設定を含む全データを置き換えます。インポートしますか？", .{
        std.fs.path.basename(path), item_count, data.profiles.len, data.registrations.len,
    });
    defer allocator.free(confirmation);
    const confirmed = app.showMessageBox(parent, confirmation, windows.wide("ユーザーデータのインポート"), win.MB_YESNO | win.MB_ICONWARNING | win.MB_DEFBUTTON2) == win.IDYES;
    if (!confirmed or app.isQuitting()) {
        imported.deinit();
        return;
    }
    var nonce: [16]u8 = undefined;
    std.crypto.random.bytes(&nonce);
    const backup = try std.fmt.allocPrint(allocator, "{s}.before-import-{x}.json", .{ app.db.path, &nonce });
    defer allocator.free(backup);
    const outcome = try app_settings.commitImportedData(app, &imported, bindings, backup);
    const details = std.fmt.allocPrint(allocator, "{s}\r\n\r\n取込前のバックアップ\r\n{s}", .{ outcome, backup }) catch return;
    defer allocator.free(details);
    _ = app.showMessageBox(parent, details, windows.wide("ユーザーデータのインポート"), win.MB_ICONINFORMATION);
}

pub fn keyboardContext(user_data: ?*anyopaque, action: shortcuts.Action) input.ShortcutContext {
    const ptr = user_data orelse return .{ .window = 0, .browser = false, .stoppable = false };
    const app: *App = @ptrCast(@alignCast(ptr));
    const target = win.GetForegroundWindow();
    const decision = interaction.Policy.shortcutHook(app.interactionState(app.ui.shortcuts.windowAwayFrom(target) != null), action);
    return .{
        .window = windows.number(target),
        .browser = decision.browser_allowed and input.browser(target) != null,
        .stoppable = decision.stoppable,
        .suspended = decision.suspended,
    };
}

pub fn shortcut(user_data: ?*anyopaque, event: shortcuts.Event) void {
    const ptr = user_data orelse return;
    const app: *App = @ptrCast(@alignCast(ptr));
    if (event.action == .stop) {
        app.queue.cancel();
        if (app.active_job) |*job| job.cancelInput();
        app.postHostEvent(.stop_reaction);
        return;
    }
    // The hook owns a captured key's release even after its window loses foreground.
    if (!app.foreground(event.window)) return;
    const editor_away = app.ui.shortcuts.windowAwayFrom(@ptrFromInt(event.window));
    switch (interaction.Policy.shortcutDispatch(app.interactionState(editor_away != null), event.action)) {
        .reject => return,
        .recall_shortcut_editor => {
            app.postHostEvent(.recall_shortcut_editor);
            return;
        },
        .recall_manager => {
            app.postHostEvent(.recall_manager);
            return;
        },
        .present_reaction => {
            app.postHostEvent(.present_reaction_progress);
            return;
        },
        .allow => {},
    }
    const video = switch (app.reactions.activity) {
        .sending => |sending| if (sending.job.target == event.window) sending.job.video else null,
        .preparing => |pending| if (pending.target == event.window) pending.video else null,
        .starting, .idle => null,
    };
    const generation = app.queue.generation;
    app.queue.enqueueShortcut(allocator, &app.snapshot, app.library_revision, event, video) catch {
        app.queue.cancel();
        if (app.active_job) |*job| job.cancelInput();
        app.postHostEvent(.sync_buttons);
        return;
    };
    if (event.action == .reaction) app.reactions.revision +%= 1;
    if (app.active_job) |*job| job.cancelInputIfTargetChanged(app.queue.generation != generation, event.window);
    app.postHostEvent(.drain);
}

pub fn messageHandler(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
    const app = windows.bindWindow(App, hwnd, message, lparam) orelse return win.DefWindowProcW(hwnd, message, wparam, lparam);
    return handleHostMessage(app, hwnd, message, wparam, lparam);
}

pub fn handleHostMessage(app: *App, hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) win.LRESULT {
    switch (message) {
        host_bridge.wm_host_event => drainHostEvents(app),
        win.WM_CLOSE => app_jobs.quit(app, false),
        win.WM_QUERYENDSESSION => {
            app_reactions.stop(app);
            return 1;
        },
        win.WM_ENDSESSION => {
            if (wparam != 0) app_jobs.shutdownForEndSession(app);
            return 0;
        },
        instance.recall => {
            if (!app.startup_ready or app.isQuitting() or lparam != 0) return 0;
            if (wparam == @intFromEnum(instance.Request.quiet)) return 1;
            if (wparam != @intFromEnum(instance.Request.reveal)) return 0;
            return @intFromBool(win.PostMessageW(hwnd, instance.present, 0, 0) != 0);
        },
        instance.present => app.presentExisting(),
        win.WM_COMMAND => {
            if (lparam != 0 or windows.high(wparam) != 0) return win.DefWindowProcW(hwnd, message, wparam, lparam);
            if (interaction.Policy.canDispatchHostCommand(app.interactionState(false))) menuCommand(app, windows.low(wparam));
        },
        tray_message => switch (lparam) {
            win.WM_LBUTTONDBLCLK => app_jobs.show(app, .tray),
            win.WM_RBUTTONUP => contextMenu(app, .tray, null),
            else => {},
        },
        win.WM_TIMER => switch (wparam) {
            timer_reaction_feedback => app_reactions.hideFinishedReaction(app),
            timer_status_tip => app.expireStatusTip(),
            else => if (app.reactions.timer.matches(wparam)) |kind| switch (kind) {
                .preparation => app_jobs.prepareNow(app),
                .send => app_jobs.advanceReaction(app),
            },
        },
        advance_reaction_message => if (wparam == app.reactions.generation) app_jobs.advanceReaction(app),
        view.wm_manage => app.openManagement(true),
        // Preserve test/external command contract without ever dereferencing untrusted lparam pointers.
        view.wm_support => if (lparam == 0) contextMenu(app, .palette, null),
        management.wm_back => app_jobs.show(app, .previous_target),
        management.wm_edit_allowed => {
            app_reactions.syncOperationButtons(app);
            return @intFromBool(app.canEdit());
        },
        else => {
            if (app.taskbar_created != 0 and message == app.taskbar_created) {
                if (!app.isQuitting()) app.tray.install(hwnd, tray_message, app.trayProfileName());
                return 0;
            }
            return win.DefWindowProcW(hwnd, message, wparam, lparam);
        },
    }
    return 0;
}

pub fn dispatch(app: *App, message: *win.MSG) void {
    const idle_input = message.message == win.WM_MOUSEMOVE or message.message == win.WM_NCHITTEST or
        message.message == win.WM_SETCURSOR or message.message == win.WM_PAINT;
    const skip_dialog_filter = idle_input or message.message == win.WM_TIMER or message.message >= win.WM_APP;
    if (!skip_dialog_filter and message.hwnd != null) {
        const root = win.GetAncestor(message.hwnd, win.GA_ROOT);
        if (root != null) {
            // Non-nested ShortcutDialog handles WM_MOUSEWHEEL (hover scroll) and key capture directly on the main loop.
            if (app.ui.shortcuts.window == root) {
                if (app.ui.shortcuts.handleDialogMessageForRoot(root, message)) return;
            } else if (app.ui.manager.activeDialogWindow() == root or app.ui.manager.window == root) {
                if (app.ui.manager.filterMessageForRoot(root, message)) return;
            } else if (app.ui.palette.window == root) {
                if (app.ui.palette.filterMessageVerified(message)) return;
            } else if (app.ui.help.dialog.window == root) {
                if (app.ui.help.filterMessageVerified(message)) return;
            } else if (app.ui.diagnostic_view.dialog.window == root) {
                if (app.ui.diagnostic_view.filterMessageVerified(message)) return;
            } else if (app.ui.reaction_details.dialog.window == root) {
                if (app.ui.reaction_details.filterMessageVerified(message)) return;
            }
        }
    }
    _ = win.TranslateMessage(message);
    _ = win.DispatchMessageW(message);
}

test "the executable chooses its role before initializing a desktop instance" {
    try @import("test_mode.zig").requireHeadless();
    try std.testing.expectEqual(Startup.normal, (try parseArgs(&.{})).desktop);
    try std.testing.expectEqual(Startup.quiet, (try parseArgs(&.{"--quiet"})).desktop);
    try std.testing.expectEqual(Startup.smoke, (try parseArgs(&.{"--smoke"})).desktop);
    try std.testing.expectEqualStrings("test-worker", (try parseArgs(&.{ "-PipeName", "test-worker" })).worker);
    try std.testing.expectError(error.InvalidStartupArguments, parseArgs(&.{"--check"}));
    try std.testing.expectError(error.InvalidStartupArguments, parseArgs(&.{ "--quiet", "--smoke" }));
}

test "spec_constants matches all subsystem definitions" {
    try @import("test_mode.zig").requireHeadless();
    const sc = @import("spec_constants");
    const resolve_deadline = @import("resolve_deadline");
    const worker_frame = @import("worker_frame");
    const worker_client = @import("worker_client");
    const desktop_input = @import("input.zig");
    const palette_mod = @import("palette.zig");
    const palette_results = @import("palette_results.zig");
    const domain = @import("domain");

    try std.testing.expectEqual(sc.worker_frame_max_bytes, worker_frame.max_body_bytes);
    try std.testing.expectEqual(sc.inline_payload_max_bytes, worker_frame.inline_payload_max_bytes);
    try std.testing.expectEqual(sc.worker_input_deadline_ms, worker_frame.Mode.verify_input.deadlineMs());
    try std.testing.expectEqual(sc.worker_default_deadline_ms, worker_frame.Mode.browser_context.deadlineMs());
    try std.testing.expectEqual(sc.worker_default_deadline_ms, resolve_deadline.total_ms);
    try std.testing.expectEqual(sc.worker_close_wait_ms, worker_client.worker_close_wait_ms);
    try std.testing.expectEqual(sc.worker_kill_wait_ms, worker_client.worker_kill_wait_ms);
    try std.testing.expectEqual(sc.browser_cache_slots, desktop_input.browser_cache_slots);
    try std.testing.expectEqual(sc.font_heading_pt, windows.Dpi.heading_pt);
    try std.testing.expectEqual(sc.font_body_pt, windows.Dpi.body_pt);
    try std.testing.expectEqual(sc.font_caption_pt, windows.Dpi.caption_pt);
    try std.testing.expectEqual(sc.palette_search_debounce_ms, palette_mod.search_debounce_ms);
    try std.testing.expectEqual(sc.palette_max_rows, palette_results.max_rows);
    try std.testing.expectEqual(sc.shortcut_action_count, domain.shortcuts.action_count);
    try std.testing.expectEqual(sc.reaction_token_count, domain.reaction.token_count);
    try std.testing.expectEqual(sc.max_text_bytes / 2, domain.text.max_utf16_units);
}

test {
    _ = @import("app_tests.zig");
}
