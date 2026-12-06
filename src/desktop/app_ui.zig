//! Desktop UI presentation, settings persistence, and context menus.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const ui_contract = @import("ui_contract");
const storage = @import("storage");
const interaction = @import("desktop_core").interaction_state;
const input = @import("input.zig");
const shortcuts = @import("shortcuts.zig");
const management = @import("management.zig");
const app_state = @import("app_state.zig");
const App = app_state.App;

// ============================================================================
// Context Menus
// ============================================================================

pub const MenuSource = enum { tray, palette, management };

pub fn buildContextMenu(source: MenuSource) ?win.HMENU {
    const menu = win.CreatePopupMenu() orelse return null;
    if (source == .tray) {
        _ = win.AppendMenuW(menu, win.MF_STRING, ui_contract.menu_open, windows.wide("ChatPaletteを開く"));
        _ = win.AppendMenuW(menu, win.MF_STRING, ui_contract.menu_manage, windows.wide("弾幕を管理…"));
        _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
    }
    _ = win.AppendMenuW(menu, win.MF_STRING, ui_contract.menu_keys, windows.wide("ショートカットを管理…"));
    if (source != .palette) {
        _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
        _ = win.AppendMenuW(menu, win.MF_STRING, ui_contract.menu_capture, windows.wide("リアクション：① ボタンを登録…"));
        _ = win.AppendMenuW(menu, win.MF_STRING, ui_contract.menu_check, windows.wide("リアクション：② 送らずに確認"));
    }
    _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
    _ = win.AppendMenuW(menu, win.MF_STRING, ui_contract.menu_import, windows.wide("ユーザーデータをインポート…"));
    _ = win.AppendMenuW(menu, win.MF_STRING, ui_contract.menu_export, windows.wide("ユーザーデータをエクスポート…"));
    _ = win.AppendMenuW(menu, win.MF_SEPARATOR, 0, null);
    _ = win.AppendMenuW(menu, win.MF_STRING, ui_contract.menu_restart, windows.wide(ui_contract.ui_labels.context_menu_restart));
    _ = win.AppendMenuW(menu, win.MF_STRING, ui_contract.menu_quit, windows.wide(ui_contract.ui_labels.context_menu_quit));
    return menu;
}

pub fn chooseContextMenu(parent: win.HWND, source: MenuSource, anchor: win.HWND) u16 {
    const menu = buildContextMenu(source) orelse return 0;
    defer _ = win.DestroyMenu(menu);
    return @intCast(windows.trackAnchoredPopupMenu(parent, anchor, menu, win.TPM_RIGHTBUTTON));
}

pub fn chooseReactionMenu(parent: win.HWND, anchor: win.HWND) u16 {
    const menu = win.CreatePopupMenu() orelse return 0;
    defer _ = win.DestroyMenu(menu);
    _ = win.AppendMenuW(menu, win.MF_STRING, ui_contract.menu_capture, windows.wide(ui_contract.ui_labels.reaction_menu_register));
    _ = win.AppendMenuW(menu, win.MF_STRING, ui_contract.menu_check, windows.wide(ui_contract.ui_labels.reaction_menu_check));
    return @intCast(windows.trackAnchoredPopupMenu(parent, anchor, menu, win.TPM_RIGHTBUTTON));
}

// ============================================================================
// Screen Presentation & View Creation
// ============================================================================

pub fn presentExisting(app: *App) void {
    if (!app.startup_ready) return;
    switch (interaction.Policy.presentExisting(app.interactionState(false))) {
        .reject => return,
        .busy_notice => return app.announceBusyRecall(),
        .recall_manager => {
            if (app.ui.manager.activeDialogWindow()) |editor| windows.recallOwnedWindow(editor) else app.ui.manager.show();
            return;
        },
        .recall_modal => {
            app.recallActiveModal();
            return;
        },
        .allow => {},
    }
    if (app.ui.palette.window != null and win.IsWindowVisible(app.ui.palette.window) != 0) {
        windows.recallOwnedWindow(app.ui.palette.window);
    } else if (ensurePalette(app)) {
        app.ui.palette.operationButtons(app.paletteOperationsAllowed(), app.reactionButtonsActive());
        app.ui.palette.show();
    }
}

pub fn ensurePalette(app: *App) bool {
    if (app.ui.palette.window == null) {
        app.ui.palette.open() catch {
            app.ui.palette.close();
            app.reportText("パレットを開けませんでした。");
            return false;
        };
        app.ui.palette.shell.host_port = app.host_port;
        app.ui.palette.refreshSnapshot(&app.snapshot, app.effectiveProfileId());
        app.ui.palette.resetReaction(app.snapshot.data.preferences);
        app.refreshRegistrationStatus();
        app.ui.palette.operationButtons(app.paletteOperationsAllowed(), app.reactionButtonsActive());
        app.refreshTray();
    }
    return true;
}

pub fn ensureManagement(app: *App) bool {
    if (app.ui.manager.window == null) {
        app.ui.manager.create(app.db, &app.snapshot) catch {
            app.ui.manager.close();
            app.reportText("管理画面を開けませんでした。");
            return false;
        };
        app.ui.manager.shell.host_port = app.host_port;
    }
    return true;
}

pub fn openManagement(app: *App, from_palette: bool) void {
    const first_display = app.ui.manager.window == null;
    if (!app.canEdit() or !ensureManagement(app)) return;
    if (app.ui.manager.isEditing()) return showManagementAndHidePalette(app);
    if (from_palette) {
        const lost_automatic_target = app.snapshot.data.preferences.auto_mode and input.browser(app.target) == null;
        const row = if (app.ui.palette.selectedRow()) |selected|
            if (lost_automatic_target and selected.profile_id.len != 0) null else selected
        else
            null;
        app.ui.manager.selectForEditing(
            if (row) |value| value.profile_id else if (lost_automatic_target) "" else app.effectiveProfileId(),
            if (row) |value| value.item.id else "",
        ) catch return app.reportText("編集する弾幕を選択できませんでした。");
        if (lost_automatic_target) {
            app.setDetectedProfileActive(false);
            app.ui.palette.deferHiddenRefreshSnapshot(&app.snapshot, app.effectiveProfileId());
            app.refreshTray();
        }
    } else if (first_display and app.snapshot.data.shared_items.len != 0) {
        app.ui.manager.selectForEditing("", app.snapshot.data.shared_items[0].id) catch
            return app.reportText("編集する弾幕を選択できませんでした。");
    }
    showManagementAndHidePalette(app);
}

pub fn linkFromPalette(app: *App) void {
    if (!app.canEdit() or !ensureManagement(app)) return;
    const editing = app.ui.manager.isEditing();
    showManagementAndHidePalette(app);
    if (!editing) app.ui.manager.linkFromPalette();
}

/// Presents Management and hides Palette so only one library screen stays visible.
fn showManagementAndHidePalette(app: *App) void {
    app.ui.manager.show();
    if (app.ui.palette.window != null) _ = win.ShowWindow(app.ui.palette.window, win.SW_HIDE);
}

// ============================================================================
// Settings Persistence, Profile Selection, Shortcut Save & JSON Import
// ============================================================================

pub fn writePreferences(app: *App, requested: storage.Preferences) !void {
    const bindings = try storage.validatePreferences(requested);
    try app.db.savePreferencesForSnapshot(&app.snapshot, requested);
    app.input_settings_revision +%= 1;
    if (!std.meta.eql(app.keyboard.tracker.bindings, bindings))
        app.keyboard.replaceBindings(bindings);
    app.libraryChanged();
}

pub fn changeProfile(app: *App, index: usize) void {
    if (app.ui.palette.isRefreshing()) return;
    if (!app.canStartEdit()) return app.refreshPalette();
    const id = app.ui.palette.resolveProfileChoice(app.snapshot.data, index) orelse {
        app.refreshPalette();
        return app.reportText("対象が見つかりません。配信者を選び直してください。");
    };
    var preferences = app.snapshot.data.preferences;
    preferences.input_profile_id = id;
    writePreferences(app, preferences) catch {
        app.refreshPalette();
        app.reportText("配信者を選択できませんでした。");
    };
}

pub const DetectedProfileSelection = struct {
    profile: ?storage.Profile,
    changed: bool,
};

/// Updates the volatile runtime detected profile selection in memory without writing
/// `data/settings.json` on every tab switch (manual selection remains persisted via `writePreferences`).
pub fn selectDetectedProfile(app: *App, channel: []const u8, update: enum { immediate, deferred }) DetectedProfileSelection {
    const profile = if (channel.len == 0) null else for (app.snapshot.data.profiles) |entry| {
        if (std.mem.eql(u8, entry.channel, channel)) break entry;
    } else null;
    if (profile) |entry| {
        const current_id = app.effectiveProfileId();
        const changed = !app.detected_profile_active or !std.mem.eql(u8, current_id, entry.id);
        if (!app.setDetectedProfileId(entry.id)) {
            if (update == .immediate) app.refreshSavedPalette();
            return .{ .profile = null, .changed = changed };
        }
        if (changed and update == .immediate) app.refreshSavedPalette();
        return .{ .profile = entry, .changed = changed };
    }
    if (app.detected_profile_active) {
        app.setDetectedProfileActive(false);
        if (update == .immediate) app.refreshSavedPalette();
    }
    return .{ .profile = null, .changed = false };
}

pub fn saveFailure(app: *App, parent: win.HWND, failure: anyerror) void {
    if (app.isQuitting()) return;
    _ = app.showMessageBox(parent, @errorName(failure), windows.wide("操作に失敗しました"), win.MB_ICONERROR);
}

pub fn saveShortcutDraft(app: *App, dialog: win.HWND, keys: [storage.action_count][]const u8) bool {
    if (app.isQuitting()) return false;
    var next = app.snapshot.data.preferences;
    next.shortcut_keys = keys;
    writePreferences(app, next) catch |failure| {
        saveFailure(app, dialog, failure);
        return false;
    };
    app.ui.manager.refresh();
    if (management.savedViewWarning(app.ui.manager.refreshFailed(), app.ui.palette.hasRefreshFailure())) |notice|
        _ = app.showMessageBox(dialog, notice, windows.wide("ショートカットを管理"), win.MB_ICONWARNING);
    return true;
}

// On success the app owns the imported snapshot even if a view fails to refresh.
pub fn commitImportedData(app: *App, imported: *storage.Snapshot, bindings: shortcuts.Bindings, backup: []const u8) ![]const u8 {
    const snap = try app.db.replaceFromBackupImport(imported, backup);
    return finishImportedSnapshot(app, snap, bindings);
}

fn finishImportedSnapshot(app: *App, incoming: storage.Snapshot, bindings: shortcuts.Bindings) []const u8 {
    app.input_settings_revision +%= 1;
    var previous = app.snapshot;
    // Release the previous snapshot only after all views have switched to incoming.
    defer previous.deinit();
    app.snapshot = incoming;
    const sync_ok = if (app_state.syncRegistrationsToWorker(app)) |_| true else |_| false;
    app.keyboard.replaceBindings(bindings);
    const prev_batch = app.beginPaletteRefreshBatch();
    app.setDetectedProfileActive(false);
    app.ui.palette.resetSearch();
    app.ui.manager.resetSelection();
    app.libraryChanged();
    app.ui.palette.resetReaction(app.snapshot.data.preferences);
    app.refreshRegistrationStatus();
    app.endPaletteRefreshBatch(prev_batch);
    app.ui.manager.refresh();
    const outcome = management.savedViewWarning(app.ui.manager.refreshFailed(), app.ui.palette.hasRefreshFailure()) orelse
        if (sync_ok) "ユーザーデータを取り込みました。" else "ユーザーデータを取り込みました（登録情報は次回操作時に再同期します）。";
    app.reportText(outcome);
    return outcome;
}

pub fn selectJson(parent: win.HWND, export_data: bool) !?[]const u8 {
    const alloc = app_state.allocator;
    const name = try alloc.alloc(u16, 32768);
    defer alloc.free(name);
    @memset(name, 0);
    if (export_data) {
        const proposed = windows.wide("ChatPalette.json");
        @memcpy(name[0..proposed.len], proposed);
    }
    var params: win.OPENFILENAMEW = .{};
    params.lStructSize = @sizeOf(win.OPENFILENAMEW);
    params.hwndOwner = parent;
    params.lpstrFilter = windows.wide("ChatPalette JSON (*.json)\x00*.json\x00");
    params.lpstrFile = @ptrCast(name.ptr);
    params.nMaxFile = @intCast(name.len);
    params.lpstrDefExt = windows.wide("json");
    const base_flags: win.DWORD = windows.OFN_EXPLORER | windows.OFN_PATHMUSTEXIST | windows.OFN_NOCHANGEDIR;
    const path_flags: win.DWORD = if (export_data) windows.OFN_NOREADONLYRETURN else windows.OFN_FILEMUSTEXIST;
    params.Flags = base_flags | path_flags;
    const selected = if (export_data) win.GetSaveFileNameW(&params) else win.GetOpenFileNameW(&params);
    if (selected == 0) {
        if (win.CommDlgExtendedError() != 0) return error.JsonFileDialog;
        return null;
    }
    const end = std.mem.indexOfScalar(u16, name, 0) orelse return error.JsonFileDialog;
    return try std.unicode.utf16LeToUtf8Alloc(alloc, name[0..end]);
}

pub fn runFileDialog(app: *App, command: u16, parent: win.HWND) !void {
    switch (command) {
        ui_contract.menu_export => {
            const path = (try selectJson(parent, true)) orelse return;
            defer app_state.allocator.free(path);
            if (app.isQuitting()) return;
            try app.db.exportJson(path);
            app.reportText("ユーザーデータを保存しました。");
        },
        ui_contract.menu_import => try importData(app, parent),
        else => unreachable,
    }
}

pub fn importData(app: *App, parent: win.HWND) !void {
    const alloc = app_state.allocator;
    const path = (try selectJson(parent, false)) orelse return;
    defer alloc.free(path);
    if (app.isQuitting()) return;
    var imported = try storage.readJsonImport(alloc, path);
    errdefer imported.deinit();
    const bindings = try shortcuts.validate(imported.data.preferences.shortcut_keys);
    const item_count = imported.data.totalItems();
    const confirmation = try std.fmt.allocPrint(alloc, "{s}\r\n弾幕 {d}件、配信者 {d}件、登録 {d}件\r\n\r\nキー設定を含む全データを置き換えます。インポートしますか？", .{
        std.fs.path.basename(path), item_count, imported.data.profiles.len, imported.data.registrations.len,
    });
    defer alloc.free(confirmation);
    const confirmed = app.showMessageBox(parent, confirmation, windows.wide("ユーザーデータのインポート"), win.MB_YESNO | win.MB_ICONWARNING | win.MB_DEFBUTTON2) == win.IDYES;
    if (!confirmed or app.isQuitting()) {
        imported.deinit();
        return;
    }
    var nonce: [16]u8 = undefined;
    std.crypto.random.bytes(&nonce);
    const backup = try std.fmt.allocPrint(alloc, "{s}.before-import-{x}.json", .{ app.db.path, &nonce });
    defer alloc.free(backup);
    const outcome = try commitImportedData(app, &imported, bindings, backup);
    const details = std.fmt.allocPrint(alloc, "{s}\r\n\r\n取込前のバックアップ\r\n{s}", .{ outcome, backup }) catch return;
    defer alloc.free(details);
    _ = app.showMessageBox(parent, details, windows.wide("ユーザーデータのインポート"), win.MB_ICONINFORMATION);
}
