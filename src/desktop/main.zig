//! Desktop host entry point, Win32 message loop, HostSink wiring, and top-level job orchestration.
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
const transport = @import("worker_host.zig");
const interaction = @import("desktop_core").interaction_state;
const ui_contract = @import("ui_contract");
const host_bridge = @import("host_bridge.zig");
const messages = @import("messages.zig");
const app_state = @import("app_state.zig");
const app_ui = @import("app_ui.zig");
const app_input = @import("app_input.zig");
const app_reaction = @import("app_reaction.zig");
const app_channel = @import("app_channel.zig");

const allocator = app_state.allocator;
pub const App = app_state.App;
pub const Startup = app_state.Startup;
pub const ActiveJob = app_state.ActiveJob;

pub fn parseArgs(args: []const []const u8) !Startup {
    if (args.len == 0) return .normal;
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--smoke")) return .smoke;
        if (std.mem.eql(u8, args[0], "--quiet")) return .quiet;
    }
    return error.InvalidStartupArguments;
}

pub const PaletteTarget = app_state.PaletteTarget;
const MenuSource = app_ui.MenuSource;
pub const tray_message = ui_contract.wm_tray;
const timer_reaction_feedback = app_state.timer_reaction_feedback;
const timer_status_tip = app_state.timer_status_tip;
pub const menu_open = ui_contract.menu_open;
pub const menu_quit = ui_contract.menu_quit;
pub const menu_restart = ui_contract.menu_restart;
pub const menu_manage = ui_contract.menu_manage;
pub const menu_keys = ui_contract.menu_keys;
pub const menu_import = ui_contract.menu_import;
pub const menu_export = ui_contract.menu_export;
pub const menu_capture = ui_contract.menu_capture;
pub const menu_check = ui_contract.menu_check;

// ============================================================================
// Startup & Main Loop
// ============================================================================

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
            error.OtherInstanceAlreadyRunning => messages.messageBox(null, "別のフォルダーのChatPaletteが稼働中です。その本体を終了してから起動してください。", windows.wide("ChatPalette"), win.MB_ICONWARNING),
            error.InstanceNotResponding => messages.messageBox(null, "稼働中のChatPaletteが表示要求に応答しませんでした。", windows.wide("ChatPalette"), win.MB_ICONWARNING),
            else => {},
        };
        return failure;
    }) orelse return;
    const restarting = resident: {
        defer owner.release();
        break :resident try runResident(mode, dir, &owner.window_name);
    };
    if (restarting) try instance.restart(allocator, executable);
}

/// Reports fatal startup errors visibly in `.Windows` GUI subsystem (skipping `--smoke`
/// and errors that `run` / `runResident` already presented via a dialog).
pub fn reportStartupError(mode: ?Startup, err: anyerror) void {
    std.debug.print("ChatPalette: {s}\n", .{@errorName(err)});
    if (mode == .smoke) return;
    switch (err) {
        error.OtherInstanceAlreadyRunning,
        error.InstanceNotResponding,
        error.InstallKeyboardHook,
        error.SettingsResetCancelled,
        => return,
        error.InvalidStartupArguments => {
            messages.messageBox(null, "起動引数が不正です。引数なし、--smoke、--quiet のいずれかで起動してください。", windows.wide("起動エラー"), win.MB_ICONWARNING);
            return;
        },
        else => {},
    }
    var buf: [256]u8 = undefined;
    const msg = windows.fmtTruncate(&buf, "ChatPalette の起動に失敗しました。\r\n原因: {s}", .{@errorName(err)});
    messages.messageBox(null, msg, windows.wide("起動エラー"), win.MB_ICONERROR);
}

fn runResident(mode: Startup, dir: []const u8, window_name: [:0]const u16) !bool {
    const data_dir = try std.fs.path.join(allocator, &.{ dir, "data" });
    defer allocator.free(data_dir);
    std.fs.cwd().makePath(data_dir) catch |failure| {
        std.debug.print("データフォルダーの準備失敗: {s}\n", .{@errorName(failure)});
        if (mode != .smoke) {
            const guidance = "データフォルダーを準備できません。同じ名前のファイルがないか、書き込み権限があるかを確認してください。";
            if (std.fmt.allocPrint(allocator, "{s}\r\n対象: {s}\r\n原因: {s}", .{ guidance, data_dir, @errorName(failure) })) |details| {
                defer allocator.free(details);
                messages.messageBox(null, details, windows.wide("起動エラー"), win.MB_ICONWARNING);
            } else |_| {
                messages.messageBox(null, guidance, windows.wide("起動エラー"), win.MB_ICONWARNING);
            }
        }
        return failure;
    };
    const db_path = try std.fs.path.join(allocator, &.{ data_dir, "settings.json" });
    defer allocator.free(db_path);
    const opened = try openSettings(db_path, mode);
    var db = opened.db;
    defer db.close();
    const app = App.create(&db, opened.snapshot) catch |err| {
        var snap = opened.snapshot;
        snap.deinit();
        return err;
    };
    defer {
        app.destroy();
        windows.GuiFont.clearSharedCache();
    }
    openApp(app, window_name) catch |failure| {
        if (failure == error.InstallKeyboardHook and mode != .smoke) {
            const details = messages.hookFailureMessage(allocator, app.keyboard.install_error_code) catch return failure;
            defer allocator.free(details);
            messages.messageBox(app.window, details, windows.wide("ショートカットを利用できません"), win.MB_ICONERROR);
        }
        return failure;
    };
    if (mode == .smoke) return false;
    app.startup_ready = true;
    if (mode == .normal) show(app, .active_window);
    var message: win.MSG = undefined;
    while (true) {
        if (app.isSessionEnded()) break;
        if (app.reactions.timer.waitHandle()) |timer_handle| {
            if (win.PeekMessageW(&message, null, 0, 0, win.PM_REMOVE) != 0) {
                if (message.message == win.WM_QUIT) break;
                dispatch(app, &message);
                continue;
            }
            if (app.isSessionEnded()) break;
            var wait_handles = [1]win.HANDLE{timer_handle};
            const wait_result = win.MsgWaitForMultipleObjectsEx(1, &wait_handles, windows.core.INFINITE, win.QS_ALLINPUT, win.MWMO_INPUTAVAILABLE);
            if (wait_result == windows.core.WAIT_FAILED) return error.DesktopMessageLoop;
            if (wait_result == windows.core.WAIT_OBJECT_0) dispatchReactionTimer(app, null);
            continue;
        }
        const result = win.GetMessageW(&message, null, 0, 0);
        if (result == -1) return error.DesktopMessageLoop;
        if (result == 0) break;
        dispatch(app, &message);
    }
    return app.coordinator.isRestarting();
}

/// Runs a due reaction timer (`matched` from `WM_TIMER`, or `null` to consume the high-resolution waitable
/// timer) only when policy allows; otherwise cancels both the waitable handle and the backup `WM_TIMER`
/// while blocked, and `reconcileRuntimeState` explicitly resumes reaction timers once unblocked.
fn dispatchReactionTimer(app: *App, matched: ?app_state.ReactionTimer.Kind) void {
    if (!interaction.Policy.canAdvanceReactionTimer(app.interactionState(false))) {
        app.reactions.timer.cancel(app.window);
        return;
    }
    const kind = matched orelse app.reactions.timer.consumeWaitable(app.window) orelse return;
    switch (kind) {
        .preparation => app_reaction.prepareNow(app),
        .send => app_reaction.advanceReaction(app),
    }
}

pub const Settings = struct {
    db: storage.Store,
    snapshot: storage.Snapshot,
};

pub fn openSettings(path: []const u8, mode: Startup) !Settings {
    while (true) {
        if (readSettings(path)) |settings| return settings else |failure| {
            const reason = messages.settingsReadReason(failure);
            if (mode == .smoke) {
                std.debug.print("設定の読み込み失敗: {s}\n{s}\n", .{ @errorName(failure), reason });
                return failure;
            }
            var buffer: [640]u8 = undefined;
            const details = windows.fmtTruncate(&buffer, "{s}\r\n原因: {s}\r\n\r\n再試行で読み直し、無視で元の設定を退避して新規起動します。", .{ reason, @errorName(failure) });
            var wide: [buffer.len + 1]u16 = undefined;
            windows.copyText(&wide, details);
            const len = std.mem.indexOfScalar(u16, &wide, 0) orelse wide.len - 1;
            const choice = windows.messageBoxW(null, wide[0..len :0], windows.wide("設定の復旧"), win.MB_ABORTRETRYIGNORE | win.MB_ICONERROR | win.MB_DEFBUTTON1);
            if (choice == win.IDRETRY) continue;
            if (choice != win.IDIGNORE) return failure;
            if (windows.messageBoxW(null, windows.wide("設定ファイルを退避し、空の設定で起動しますか？"), windows.wide("初期化の確認"), win.MB_YESNO | win.MB_ICONWARNING | win.MB_DEFBUTTON2) != win.IDYES) continue;
            const moved = storage.backupForReset(allocator, path) catch |cause| {
                messages.reportBackupFailure(path, cause);
                return cause;
            };
            allocator.free(moved);
        }
    }
}

pub fn readSettings(path: []const u8) !Settings {
    const opened = try storage.Store.openAndLoad(allocator, path);
    return .{ .db = opened.store, .snapshot = opened.snapshot };
}

// ============================================================================
// Top-Level Job Orchestration (Drain, Show, Quit, Completion)
// ============================================================================

pub fn drain(app: *App) void {
    const state = app.interactionState(false);
    if (!interaction.Policy.canDrain(state)) {
        if (interaction.Policy.shouldCancelQueueOnBlockedDrain(state)) {
            if (!app.queue.active and app.queue.pending.items.len != 0) app.queue.cancel();
        }
        return;
    }
    var ticket = app.queue.nextTicket() orelse return;
    defer ticket.deinit();
    const command = ticket.command;
    const quick = command.event.action == .reaction;
    if (quick) {
        app.reactions.setActivity(.{ .starting = .{
            .window = command.event.window,
            .generation = command.generation,
        } });
        app_state.syncOperationButtons(app);
    }
    const target = command.event.window;
    if (!app_reaction.checkCommandTarget(app, &ticket)) {
        if (quick and app.reactions.activity == .starting) app.reactions.activity = .idle;
        ticket.finish(false);
        app_state.finishAndSchedule(app);
        return;
    }
    const action = command.event.action;
    if (action == .palette) {
        show(app, .{ .shortcut = ticket.take() });
        if (app.active_job != null) return;
        app_state.finishAndSchedule(app);
        return;
    }
    if (input.browser(@ptrFromInt(target)) == null) {
        if (action == .reaction) _ = app_reaction.failReactionStart(app, &ticket, .wrong_window);
        ticket.finish(false);
        app_state.finishAndSchedule(app);
        return;
    }
    app_input.startShortcut(app, &ticket);
    if (app.active_job == null and !app.reactions.isSending()) app_state.finishAndSchedule(app);
}

pub fn finishShowAfterDetectWithStatus(
    app: *App,
    target_source: *app_state.PaletteTarget,
    returning_from: win.HWND,
    initial_status: ?[]const u8,
    defer_button_sync: bool,
) void {
    defer target_source.deinit();
    if (app.isQuitting()) {
        target_source.finishShortcut(false);
        return app_state.reconcileRuntimeState(app, false);
    }
    if (returning_from != null and (app.ui.manager.window != returning_from or app.ui.manager.isEditing())) return;
    const existed = app.ui.palette.window != null;
    if (!app_ui.ensurePalette(app)) return;
    if (initial_status) |status_text| {
        app.ui.palette.status(status_text);
    }
    app.ui.palette.inputFailure("");
    if (existed) {
        if (!defer_button_sync or app.ui.palette.needsSavedRefresh()) {
            app.refreshPalette();
        }
        app.refreshRegistrationStatus();
    }
    app.closeStatusTip();
    target_source.finishShortcut(true);
    if (!defer_button_sync) app_state.syncOperationButtons(app);
    app.ui.palette.show();
    if (returning_from != null and app.ui.manager.window == returning_from and
        !app.ui.manager.isEditing() and win.IsWindowVisible(app.ui.palette.window) != 0)
        _ = win.ShowWindow(returning_from, win.SW_HIDE);
}

pub fn show(app: *App, target_source_in: app_state.PaletteTarget) void {
    var target_source = target_source_in;
    defer target_source.deinit();
    const snap = app.interactionState(false);
    if (target_source == .shortcut) {
        const command = target_source.shortcut.command;
        if (!app.commandCurrent(command) or command.library != app.library_revision) return;
    }
    switch (interaction.Policy.showPalette(snap, target_source == .shortcut)) {
        .reject => return,
        .recall_modal => {
            if (target_source == .active_window or target_source == .tray) app.recallActiveModal();
            return;
        },
        .recall_manager => {
            app.ui.manager.show();
            return;
        },
        .present_reaction => {
            app.ui.reaction_progress.show();
            return;
        },
        .allow => {},
    }
    const returning_from = if (target_source == .previous_target) app.ui.manager.window else null;
    if (returning_from != null and app.updatingViews()) return;
    const active_window = app.foregroundWindow();
    if (target_source == .tray) {
        if (input.browser(active_window) != null) {
            app.target = active_window;
        } else if (app.target != null and input.browser(app.target) == null) {
            app.target = null;
        }
    } else if (target_source != .previous_target) {
        if (target_source == .shortcut and windows.number(active_window) != target_source.shortcut.command.event.window) return;
        if (input.browser(active_window) != null) {
            app.target = active_window;
        } else {
            var owner: win.DWORD = 0;
            _ = win.GetWindowThreadProcessId(active_window, &owner);
            if (owner != windows.core.GetCurrentProcessId()) {
                app.target = null;
            }
        }
    }
    var initial_status: ?[]const u8 = null;
    var need_detect = false;
    if (app.snapshot.data.preferences.auto_mode) {
        if (app.target != null and (target_source == .tray or active_window != null)) {
            if (input.browser(app.target) == null) {
                if (target_source == .previous_target or target_source == .active_window) app.target = null;
                initial_status = messages.stateNotice(.unavailable);
            } else {
                initial_status = "配信者を確認しています…";
                need_detect = true;
            }
        } else {
            initial_status = "YouTubeの入力欄からパレットを開いてください。";
        }
    }
    // Preserve previously matched rows while async auto-detect runs so Palette does not flicker or
    // rebuild its list twice; insert still fail-closes via channel re-verification.
    if (!need_detect) app.setDetectedProfileActive(false);
    // Always present Palette immediately while OS foreground activation permission (WM_HOTKEY / tray) is active.
    finishShowAfterDetectWithStatus(app, &target_source, returning_from, initial_status, need_detect);
    if (need_detect and !app.isQuitting() and app.ui.palette.window != null) {
        var detect_job: app_state.DetectJob = .{
            .source = .show,
            .context = app.paletteContext(),
            .origin = null,
        };
        switch (app_channel.startDetectProfile(app, &detect_job)) {
            .started => {},
            .skipped => {
                app.setDetectedProfileActive(false);
                app.refreshSavedPalette();
                app_state.syncOperationButtons(app);
            },
            .failed => |msg| {
                app.setDetectedProfileActive(false);
                app.refreshSavedPalette();
                app.ui.palette.status(msg);
                app_state.syncOperationButtons(app);
            },
        }
    } else if (need_detect) {
        app_state.syncOperationButtons(app);
    }
}

/// Recalls the editor or modal blocking a restart/quit and explains what must close first.
fn reportBlockedExit(app: *App, blocker: enum { manager, modal }, restarting: bool) void {
    switch (blocker) {
        .manager => app.ui.manager.show(),
        .modal => app.recallActiveModal(),
    }
    app.reportText(switch (blocker) {
        .manager => if (restarting) "編集中の内容を保存または破棄してから再起動してください。" else "編集中の内容を保存または破棄してから終了してください。",
        .modal => if (restarting) "開いている画面を閉じてから再起動してください。" else "開いている画面を閉じてから終了してください。",
    });
}

pub fn requestRestart(app: *App) void {
    switch (interaction.Policy.requestRestart(app.interactionState(false), app.queue.hasQueuedReaction())) {
        .reject => return,
        .updating_views => return app.notify("一覧を更新しています。完了後にもう一度操作してください。"),
        .recall_manager => return reportBlockedExit(app, .manager, true),
        .recall_modal => return reportBlockedExit(app, .modal, true),
        .reactions_busy => return app.notify("リアクション処理中です。停止してから押してください。"),
        .busy => return app.notify("前の処理を確認中です。完了後にもう一度押してください。"),
        .allow => quit(app, true),
    }
}

pub fn quit(app: *App, restarting: bool) void {
    switch (interaction.Policy.quit(app.interactionState(false))) {
        .reject, .busy_notice => return,
        .recall_manager => return reportBlockedExit(app, .manager, restarting),
        .recall_modal => return reportBlockedExit(app, .modal, restarting),
        .allow => {},
    }
    app.coordinator.setLifecycle(if (restarting) .restarting else .quitting);
    if (app.coordinator.hasPopupMenu()) _ = win.EndMenu();
    app_reaction.stop(app);
    // Cancel read-only in-flight worker requests immediately so quit() does not stall up to 8s.
    if (app.active_job) |*active| {
        if (active.state.isReadOnlyForQuit()) {
            app.keyboard.bumpCancelEpoch();
            app.async_worker.cancelActiveForQuit();
        }
    }
    app_state.finishQuit(app);
}

pub fn shutdownForEndSession(app: *App) void {
    if (app.isSessionEnded()) return;
    app.coordinator.setLifecycle(.session_ended);
    if (app.coordinator.hasPopupMenu()) _ = win.EndMenu();
    app_reaction.stop(app);
    app.reactions.hide_at = null;
    if (app.window != null) {
        _ = win.KillTimer(app.window, app_state.timer_reaction_feedback);
        _ = win.KillTimer(app.window, app_state.timer_status_tip);
    }
    app.teardownRuntime(true);
    app.events.clear();
    app.db.close();
    win.PostQuitMessage(0);
}

pub fn handleWorkerDone(app: *App, completed_id: u64) void {
    var done: transport.AsyncClient.Completed = undefined;
    if (!app.async_worker.takeResultInto(completed_id, &done)) return;
    completeJob(app, &done);
}

pub fn completeJob(app: *App, done: *transport.AsyncClient.Completed) void {
    defer done.deinit();
    if (app.isSessionEnded()) return;
    var current_job = app.active_job orelse return;
    if (current_job.request_id != done.request_id) return;
    // Detach active_job and release any input lease before running continuation so state transitions and UI refreshes observe clean ownership.
    app.active_job = null;
    defer current_job.deinit();
    current_job.input_target = null;
    var run_post_finish = true;
    defer if (!app.isSessionEnded()) {
        if (run_post_finish) {
            app_state.reconcileRuntimeState(app, true);
        } else {
            app_state.syncOperationButtons(app);
        }
    };

    if (current_job.state == .stopping) {
        run_post_finish = false;
        switch (done.outcome) {
            .stopped, .failed => {
                if (!app.isSessionEnded()) win.PostQuitMessage(0);
            },
            .reply => {},
        }
        return;
    }
    const validated = app_state.validateCompletedReply(app, &current_job, done);
    switch (current_job.state) {
        .stopping => unreachable,
        .detect_profile => |*job| app_channel.handleDetectDone(app, job, validated),
        .resolve_channel => |*job| app_channel.handleResolveChannelDone(app, job, validated),
        .shortcut => |*job| app_input.handleShortcutDone(app, job, validated),
        .palette_insert => |*job| app_input.handlePaletteInsertDone(app, job, validated),
        .reaction_context => |job| app_reaction.handleReactionContextDone(app, job, validated),
        .reaction_prepare => |job| app_reaction.handleReactionPrepareDone(app, job, validated),
        .reaction_send => |job| app_reaction.handleReactionSendDone(app, job, validated),
    }
}

// ============================================================================
// Host Wiring, Menus, and Win32 Message Dispatch
// ============================================================================

fn onAsyncWorkerDone(ctx: *anyopaque, request_id: u64) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    app.events.pushFromWorker(.{ .worker_done = request_id });
}

fn dispatchHostCommand(ctx: *anyopaque, command: host_bridge.HostCommand) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    switch (command) {
        .palette_insert => |index| app_input.insertFromPalette(app, index),
        .palette_stop => app_reaction.stop(app),
        .palette_manage => app_ui.openManagement(app, true),
        .palette_link => app_ui.linkFromPalette(app),
        .palette_support => |anchor| contextMenu(app, .palette, anchor),
        .palette_reaction_menu => |anchor| reactionMenu(app, anchor),
        .palette_mode => |automatic| app_channel.changeMode(app, automatic),
        .palette_profile => |index| app_ui.changeProfile(app, index),
        .palette_reaction => |rx| app_reaction.paletteReaction(app, rx.choice, rx.save_defaults),
        .management_back => show(app, .previous_target),
        .management_support => |anchor| contextMenu(app, .management, anchor),
        .management_shortcuts => dialogCommand(app, menu_keys),
        .management_start_channel_lookup => |lookup| app_channel.startChannelLookup(app, lookup.origin, lookup.return_to_palette),
        .management_popup => |entering| app.notifyManagerPopup(entering),
        .management_editor_state => |st| {
            if (st.open) {
                app.acquireManagerEditorModal(st.owner);
            } else {
                app.releaseManagerEditorModal();
                app.onBlockerReleased(.queued);
            }
        },
        .shortcut_opened => |owner| app.acquireShortcutModal(owner),
        .shortcut_closed => {
            app.releaseShortcutModal();
            app.keyboard.resumeHotkeyAfterEditor();
            app.onBlockerReleased(.immediate);
        },
        .shortcut_parent_restore_failed => |parent| {
            if (parent != null and win.IsWindow(parent) != 0) {
                if (!app.isModal()) {
                    _ = win.EnableWindow(parent, 1);
                    if (win.IsWindowEnabled(parent) != 0) return;
                }
                app.shortcut_parent_restore = parent;
            }
        },
        .post_event => |ev| app.postHostEvent(ev),
        .nested_loop => |entering| app.notifyWindowNestedLoop(entering),
    }
}

fn dispatchHostQuery(ctx: *anyopaque, query: host_bridge.HostQuery) bool {
    const app: *App = @ptrCast(@alignCast(ctx));
    return switch (query) {
        .management_changed => blk: {
            app.libraryChanged();
            break :blk app.ui.palette.hasRefreshFailure();
        },
        .management_edit_allowed => interaction.Policy.canEdit(app.interactionState(false)),
        .management_start_channel_verify => |verify| app_channel.startChannelVerifyForSave(
            app,
            verify.editor_window,
            verify.editor_generation,
            verify.target_id,
            verify.display_name,
        ),
        .management_confirm => |c| app.confirmManagementDialog(c.parent, c.text, c.title, c.flags),
        .shortcut_save => |draft| app_ui.saveShortcutDraft(app, draft.dialog, draft.keys),
        .shortcut_confirm => |c| app.confirmDialog(c.parent, c.text, c.title, c.flags),
    };
}

fn inputSendingActive(user_data: ?*anyopaque) bool {
    const ptr = user_data orelse return false;
    const app: *const App = @ptrCast(@alignCast(ptr));
    return app.isSendingInput();
}

pub fn attachHost(app: *App) !void {
    const port: host_bridge.HostPort = .{
        .context = app,
        .command_fn = dispatchHostCommand,
        .query_fn = dispatchHostQuery,
    };
    app.host_port = port;
    app.resume_reaction_fn = app_reaction.resumeReactionTimersAfterPopup;
    app.ui.palette.shell.host_port = port;
    app.ui.manager.shell.host_port = port;
    app.keyboard.user_data = app;
    app.keyboard.context = keyboardContext;
    app.keyboard.enqueue = shortcut;
    app.keyboard.input_sending = inputSendingActive;
    try app.async_worker.configureNotifier(app, onAsyncWorkerDone);
}

pub fn openApp(app: *App, owner: [:0]const u16) !void {
    if (!windows.registerClass(instance.class_name, messageHandler)) return error.RegisterDesktopWindow;
    app.taskbar_created = win.RegisterWindowMessageW(windows.wide("TaskbarCreated"));
    try attachHost(app);
    app.window = win.CreateWindowExW(0, instance.class_name, owner, 0, 0, 0, 0, 0, null, null, win.GetModuleHandleW(null), app) orelse return error.CreateDesktopWindow;
    app.events.attachWindow(app.window);
    app.ui.palette.deferHiddenRefreshSnapshot(&app.snapshot, app.effectiveProfileId());
    app_state.updateReactionButtons(app);
    try app.keyboard.install(try shortcuts.validate(app.snapshot.data.preferences.shortcut_keys));
    app.keyboard.bindHotkeyWindow(app.window);
    app.session_notification.register(app.window);
    try app.async_worker.setSharedHandle(app.keyboard.sharedHandle());
    try app_state.ensureRegistrationsSynced(app);
    app.tray.install(app.window, tray_message, app.trayProfileName());
}

pub fn drainHostEvents(app: *App) void {
    // Pop-before-dispatch reentrant drain: an event handler may enter a nested Win32 modal loop
    // (e.g. MessageBoxW / TrackPopupMenuEx) where `wm_host_event` must still deliver `.worker_done`
    // and `.stop_reaction` without freezing.
    while (app.events.pop()) |event| {
        switch (event) {
            .drain => {
                app_state.syncOperationButtons(app);
                drain(app);
            },
            .advance_reaction => |generation| if (generation == app.reactions.generation) app_reaction.advanceReaction(app),
            .popup_closed => app_state.reconcileRuntimeState(app, true),
            .stop_reaction => app_reaction.stop(app),
            .shortcut => |ev| processShortcutEvent(app, ev),
            .worker_done => |request_id| handleWorkerDone(app, request_id),
        }
        if (app.isSessionEnded()) break;
    }
}

fn finishPopupMenu(app: *App, command: u16) void {
    if (command != 0 and !app.isQuitting()) menuCommand(app, command);
    app.onBlockerReleased(.immediate);
}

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
        const guard = app.coordinator.enter(.popup_menu, null);
        defer guard.end();
        app_state.syncOperationButtons(app);
        break :blk app_ui.chooseContextMenu(owner, source, anchor);
    };
    finishPopupMenu(app, command);
}

pub fn reactionMenu(app: *App, anchor: win.HWND) void {
    if (interaction.Policy.menuOpen(app.interactionState(false), false) != .allow) return;
    const command = blk: {
        const guard = app.coordinator.enter(.popup_menu, null);
        defer guard.end();
        app_state.syncOperationButtons(app);
        break :blk app_ui.chooseReactionMenu(app.dialogParent(), anchor);
    };
    finishPopupMenu(app, command);
}

pub fn menuCommand(app: *App, command: u16) void {
    switch (command) {
        menu_open => show(app, .tray),
        menu_quit => quit(app, false),
        menu_restart => requestRestart(app),
        menu_manage => app_ui.openManagement(app, false),
        menu_keys, menu_import, menu_export => dialogCommand(app, command),
        menu_capture => app_reaction.startPreparation(app, .reaction_capture),
        menu_check => app_reaction.startPreparation(app, .reaction_check),
        else => {},
    }
}

pub fn dialogCommand(app: *App, command: u16) void {
    if (!app.canStartEdit()) return;
    const owner = app.dialogParent();
    if (command == menu_keys) {
        const port = app.host_port orelse return;
        app.keyboard.suspendHotkeyForEditor();
        const presented = app.ui.shortcuts.openDialogWithPort(owner, &app.snapshot, port) catch |failure| {
            app.keyboard.resumeHotkeyAfterEditor();
            app_state.syncOperationButtons(app);
            if (!app.isQuitting()) app_ui.saveFailure(app, owner, failure);
            return;
        };
        if (!presented) app.keyboard.resumeHotkeyAfterEditor();
        app_state.syncOperationButtons(app);
        return;
    }
    const guard = app.enterModal(.file_picker, owner);
    defer {
        guard.end();
        app.onBlockerReleased(.immediate);
    }
    app_state.syncOperationButtons(app);
    app_ui.runFileDialog(app, command, owner) catch |failure| {
        if (!app.isQuitting()) app_ui.saveFailure(app, owner, failure);
    };
}

pub fn keyboardContext(user_data: ?*anyopaque, action: shortcuts.Action) input.ShortcutContext {
    const ptr = user_data orelse return .{ .window = 0, .browser = false, .stoppable = false };
    const app: *App = @ptrCast(@alignCast(ptr));
    const target = app.foregroundWindow();
    const decision = interaction.Policy.shortcutHook(
        app.interactionStateWithForeground(app.ui.shortcuts.windowAwayFrom(target) != null, target),
        action,
    );
    return .{
        .window = windows.number(target),
        .browser = decision.browser_allowed and input.browser(target) != null,
        .stoppable = decision.stoppable,
        .suspended = decision.suspended,
    };
}

/// Lock-free `WH_KEYBOARD_LL` shortcut entry: zero mutex, zero heap allocation, zero `LibraryLease`.
pub fn shortcut(user_data: ?*anyopaque, event: shortcuts.Event) void {
    const ptr = user_data orelse return;
    const app: *App = @ptrCast(@alignCast(ptr));
    if (event.action == .stop) {
        app.keyboard.bumpCancelEpoch();
    }
    _ = app.events.pushShortcutLockFree(app.window, event);
}

fn dispatchShortcutDecision(app: *App, decision: interaction.ShortcutDispatchDecision, editor_away: win.HWND) bool {
    switch (decision) {
        .reject => return false,
        .recall_shortcut_editor => {
            if (editor_away) |editor| windows.recallOwnedWindow(editor);
            return false;
        },
        .recall_modal => {
            app.recallActiveModal();
            return false;
        },
        .recall_manager => {
            app.ui.manager.show();
            return false;
        },
        .present_reaction => {
            if (!app.isQuitting() and (app.reactions.isRunning() or app.reactions.hide_at != null))
                app.ui.reaction_progress.show();
            return false;
        },
        .allow => return true,
    }
}

pub fn processShortcutEvent(app: *App, event: shortcuts.Event) void {
    if (event.action == .stop) {
        app_reaction.stop(app);
        return;
    }
    if (!app.foreground(event.window)) return;
    const editor_away = app.ui.shortcuts.windowAwayFrom(@ptrFromInt(event.window));
    const decision = interaction.Policy.shortcutDispatch(app.interactionState(editor_away != null), event.action);
    if (!dispatchShortcutDecision(app, decision, editor_away)) return;
    const video = switch (app.reactions.activity) {
        .sending => |sending| if (sending.job.target == event.window) sending.job.video else null,
        .preparing => |pending| if (pending.target == event.window) pending.video else null,
        .starting, .idle => null,
    };
    const generation = app.queue.generation;
    app.queue.enqueueShortcut(allocator, &app.snapshot, app.library_revision, event, video) catch {
        app.keyboard.bumpCancelEpoch();
        app.queue.cancel();
        app_state.syncOperationButtons(app);
        return;
    };
    if (event.action == .reaction) app.reactions.revision +%= 1;
    const gen_changed = app.queue.generation != generation;
    if (app.active_job) |*job| {
        if (job.inputTargetChanged(gen_changed, event.window)) {
            app.keyboard.bumpCancelEpoch();
        }
    }
    drain(app);
}

pub fn messageHandler(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
    const app = windows.bindWindow(App, hwnd, message, lparam) orelse return win.DefWindowProcW(hwnd, message, wparam, lparam);
    return handleHostMessage(app, hwnd, message, wparam, lparam);
}

fn handlePaletteHotkey(app: *App) void {
    if (app.keyboard.palette_hotkey.suspended) return;
    const target = app.foregroundWindow();
    const target_num = windows.number(target);
    const editor_away = app.ui.shortcuts.windowAwayFrom(target);
    const snap = app.interactionState(editor_away != null);
    if (interaction.Policy.shortcutHook(snap, .palette).suspended) return;
    if (!dispatchShortcutDecision(app, interaction.Policy.shortcutDispatch(snap, .palette), editor_away)) return;
    if (app.queue.busy() or app.isWorkerActive()) {
        processShortcutEvent(app, .{ .action = .palette, .window = target_num });
        return;
    }
    // Present synchronously while Windows's `WM_HOTKEY` foreground activation token is active.
    show(app, .active_window);
}

pub fn handleHostMessage(app: *App, hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) win.LRESULT {
    switch (message) {
        host_bridge.wm_host_event => {
            app.events.acknowledgeWakeupMessage();
            drainHostEvents(app);
        },
        win.WM_HOTKEY => if (wparam == input.PaletteHotkey.id) handlePaletteHotkey(app),
        win.WM_WTSSESSION_CHANGE => {
            if (wparam == win.WTS_SESSION_LOCK or wparam == win.WTS_SESSION_UNLOCK) {
                app.keyboard.resyncPhysicalModifiers();
            }
        },
        win.WM_POWERBROADCAST => {
            if (wparam == win.PBT_APMRESUMEAUTOMATIC or wparam == win.PBT_APMRESUMESUSPEND) {
                app.keyboard.resyncPhysicalModifiers();
            }
        },
        win.WM_CLOSE => quit(app, false),
        win.WM_QUERYENDSESSION => {
            app_reaction.stop(app);
            return 1;
        },
        win.WM_ENDSESSION => {
            if (wparam != 0) shutdownForEndSession(app);
            return 0;
        },
        instance.recall => {
            if (!app.startup_ready or app.isQuitting() or lparam != 0) return 0;
            if (wparam == @intFromEnum(instance.Request.quiet)) return 1;
            if (wparam != @intFromEnum(instance.Request.reveal)) return 0;
            return @intFromBool(win.PostMessageW(hwnd, instance.present, 0, 0) != 0);
        },
        instance.present => app_ui.presentExisting(app),
        win.WM_COMMAND => {
            if (lparam != 0 or windows.high(wparam) != 0) return win.DefWindowProcW(hwnd, message, wparam, lparam);
            if (interaction.Policy.canDispatchHostCommand(app.interactionState(false))) menuCommand(app, windows.low(wparam));
        },
        tray_message => switch (lparam) {
            win.WM_LBUTTONDBLCLK => show(app, .tray),
            win.WM_RBUTTONUP => contextMenu(app, .tray, null),
            else => {},
        },
        win.WM_SYSCOLORCHANGE, win.WM_SETTINGCHANGE => windows.invalidateSystemThemeCache(),
        win.WM_TIMER => switch (wparam) {
            timer_reaction_feedback => app_reaction.hideFinishedReaction(app),
            timer_status_tip => app.expireStatusTip(),
            else => if (app.reactions.timer.consumeMessage(hwnd, wparam)) |kind| dispatchReactionTimer(app, kind),
        },
        // Explicit read-only synchronous observation contracts (`ui_contract.wm_management_edit_allowed`, `wm_reaction_progress_state`).
        ui_contract.wm_management_edit_allowed => return @intFromBool(app.canEdit()),
        ui_contract.wm_reaction_progress_state => return @intCast(app_reaction.progressSnapshot(app).pack()),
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
            if (app.ui.shortcuts.hwnd() == root) {
                if (app.ui.shortcuts.handleDialogMessageForRoot(root, message)) return;
            } else if (app.ui.manager.activeDialogWindow() == root or app.ui.manager.window == root) {
                if (app.ui.manager.filterMessageForRoot(root, message)) return;
            } else if (app.ui.palette.window == root) {
                if (app.ui.palette.filterMessageForRoot(root, message)) return;
            }
        }
    }
    _ = win.TranslateMessage(message);
    _ = win.DispatchMessageW(message);
}

const desktop_main = @This();

pub const test_api = if (@import("builtin").is_test) struct {
    pub const main = desktop_main;
    pub const app_state = @import("app_state.zig");
    pub const app_ui = @import("app_ui.zig");
    pub const app_input = @import("app_input.zig");
    pub const app_reaction = @import("app_reaction.zig");
    pub const app_channel = @import("app_channel.zig");
    pub const input = @import("input.zig");
    pub const shortcuts = @import("shortcuts.zig");
    pub const operations = @import("operations.zig");
    pub const reaction_progress = @import("reaction_progress.zig");
    pub const worker_host = @import("worker_host.zig");
    pub const palette = @import("palette.zig");
    pub const palette_model = @import("palette_model.zig");
    pub const management = @import("management.zig");
    pub const host_bridge = @import("host_bridge.zig");
    pub const window_shell = @import("window_shell.zig");
    pub const support = @import("support.zig");
    pub const status_tip = @import("status_tip.zig");
    pub const test_support = @import("test_support.zig");
} else struct {};

test "the executable parses startup arguments cleanly" {
    try std.testing.expectEqual(Startup.normal, try parseArgs(&.{}));
    try std.testing.expectEqual(Startup.quiet, try parseArgs(&.{"--quiet"}));
    try std.testing.expectEqual(Startup.smoke, try parseArgs(&.{"--smoke"}));
    try std.testing.expectError(error.InvalidStartupArguments, parseArgs(&.{"--check"}));
    try std.testing.expectError(error.InvalidStartupArguments, parseArgs(&.{ "--quiet", "--smoke" }));
    try std.testing.expectError(error.InvalidStartupArguments, parseArgs(&.{ "-PipeName", "test-worker" }));
}

test "spec_constants matches all subsystem definitions" {
    const sc = @import("spec_constants");
    const proto = @import("worker").protocol;
    const palette_model = @import("palette_model.zig");
    const domain = @import("domain");

    try std.testing.expectEqual(sc.worker_input_deadline_ms, proto.Mode.verify_and_insert.deadlineMs());
    try std.testing.expectEqual(sc.worker_default_deadline_ms, proto.Mode.browser_context.deadlineMs());
    try std.testing.expectEqual(sc.worker_default_deadline_ms, proto.resolve_total_ms);
    try std.testing.expectEqual(sc.palette_max_rows, palette_model.max_rows);
    try std.testing.expectEqual(sc.shortcut_action_count, domain.shortcuts.action_count);
    try std.testing.expectEqual(sc.reaction_token_count, domain.reaction.token_count);
    try std.testing.expectEqual(sc.max_text_bytes / 2, domain.text.max_utf16_units);
}

test {
    _ = @import("worker_host.zig");
    _ = @import("app_lifecycle_tests.zig");
    _ = @import("app_input_tests.zig");
    _ = @import("app_reaction_tests.zig");
    _ = @import("app_channel_tests.zig");
}
