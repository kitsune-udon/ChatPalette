//! Interactive desktop-session App lifecycle, modal, and management tests.
const std = @import("std");
const t = std.testing;
const h = @import("desktop_harness.zig");
const windows = h.windows;
const win = h.win;
const storage = h.storage;
const shortcuts = h.shortcuts;
const feedback = h.feedback;
const transport = h.transport;
const view = h.view;
const palette_library = h.palette_library;
const host_bridge = h.host_bridge;
const app_state = h.app_state;
const app_ui = h.app_ui;
const app_channel = h.app_channel;
const main = h.main;
const allocator = h.allocator;
const App = h.App;
const AppTestHarness = h.AppTestHarness;
const FakeForeground = h.FakeForeground;
const TempStore = h.TempStore;
const createDummyWindow = h.createDummyWindow;

fn expectModeless(condition: bool, comptime message: []const u8, args: anytype) !void {
    if (!condition) {
        std.debug.print(message ++ "\n", args);
        return error.TestExpectedEqual;
    }
}

test "desktop: context menu omits controls already present on the active screen" {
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

    const tray = app_ui.buildContextMenu(.tray) orelse return error.CreateTrayMenu;
    defer _ = win.DestroyMenu(tray);
    try t.expect(hasCommand(tray, main.menu_open));
    try t.expect(hasCommand(tray, main.menu_import));
    try t.expect(hasCommand(tray, main.menu_export));
    try t.expect(hasCommand(tray, main.menu_restart));
    try t.expect(hasCommand(tray, main.menu_quit));
    try t.expect(!hasCommand(tray, main.menu_capture));
    try t.expect(!hasCommand(tray, main.menu_check));

    const palette = app_ui.buildContextMenu(.palette) orelse return error.CreatePaletteMenu;
    defer _ = win.DestroyMenu(palette);
    try t.expect(!hasCommand(palette, main.menu_open));
    try t.expect(!hasCommand(palette, main.menu_capture));
    try t.expect(!hasCommand(palette, main.menu_check));
    try t.expect(hasCommand(palette, main.menu_import));
    try t.expect(hasCommand(palette, main.menu_export));
    try t.expect(hasCommand(palette, main.menu_restart));
    try t.expect(hasCommand(palette, main.menu_quit));
}

test "desktop: inline shortcut editing persists keys, blocks exit while dirty, and stays non-modal" {
    var harness: AppTestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    const app = &harness.app;
    _ = try harness.attachDummyHost();
    try app.ui.palette.open();
    app.ui.palette.attachStorage(&harness.store.db, &app.snapshot);
    app.ui.palette.refreshSnapshot(&app.snapshot, "");
    const parent = app.ui.palette.window;
    _ = win.ShowWindow(parent, win.SW_SHOWNOACTIVATE);

    app.ui.palette.setActiveTab(.shortcuts);
    try t.expectEqual(view.ActiveTab.shortcuts, app.ui.palette.activeTab());
    try expectModeless(!app.isModal() and app.canEdit(), "inline shortcut tab should not hold modal lock", .{});
    try expectModeless(win.IsWindowEnabled(parent) != 0, "palette window stays enabled on shortcuts tab", .{});
    const first_edit = app.ui.palette.shortcuts_tab.firstEdit();
    windows.setText(first_edit, "^+F12");
    try t.expect(app.ui.palette.hasUnsavedShortcuts());

    // Unsaved shortcut changes block quit and restart and keep the Shortcuts tab active.
    main.quit(app, false);
    try t.expect(!app.isQuitting());
    main.requestRestart(app);
    try t.expect(!app.isQuitting() and !app.coordinator.isRestarting());

    h.clickControl(parent, app.ui.palette.shortcuts_tab.save_button);
    try t.expect(!app.ui.palette.hasUnsavedShortcuts());
    var persisted = try harness.store.readSnapshot();
    defer persisted.deinit();
    try t.expectEqualStrings("^+F12", persisted.data.preferences.shortcut_keys[0]);
    try t.expectEqualStrings("^+F12", app.snapshot.data.preferences.shortcut_keys[0]);
}

test "desktop: palette preserves reaction options, profile context, and tray tooltip across mode switches" {
    const Probe = struct {
        fn expectOptions(palette: view.Palette, indices: [3]win.LRESULT) !void {
            for ([_]win.HWND{ palette.reaction.kind, palette.reaction.count, palette.reaction.interval }, indices) |control, index|
                try t.expectEqual(index, win.SendMessageW(control, win.CB_GETCURSEL, 0, 0));
        }

        fn expectProfile(app: *const App, label: []const u8, tooltip: []const u16) !void {
            try h.expectWindowText(app.ui.palette.danmaku.input_context, label);
            var tip: [128]u16 = undefined;
            _ = app_state.Tray.formatTip(app.trayProfileName(), &tip);
            try t.expectEqualSlices(u16, tooltip, std.mem.sliceTo(&tip, 0));
        }
    };
    var harness: AppTestHarness = undefined;
    try harness.initWith(.{
        .preferences = .{ .auto_mode = false, .input_profile_id = "profile", .reaction_kind = 3, .reaction_count = 100, .reaction_interval_ms = 150 },
        .profiles = &.{.{ .id = "profile", .name = "試験配信者", .items = &.{.{ .id = "entry", .name = "試験用", .text = "本文" }} }},
    });
    defer harness.deinit();
    const app = &harness.app;
    var host_window = try h.TestHostWindow.open(app, windows.wide("ChatPalette.TestManagementReturn"));
    defer host_window.deinit();
    try app.ui.palette.open();
    app.ui.palette.attachStorage(&harness.store.db, &app.snapshot);
    app.ui.palette.refreshSnapshot(&app.snapshot, app.effectiveProfileId());
    app.target = @ptrFromInt(42);
    app.ui.palette.resetReaction(.{ .reaction_kind = 2, .reaction_count = 10, .reaction_interval_ms = 25 });
    app.ui.palette.show();
    try t.expectEqual(@as(usize, 42), windows.number(app.target));
    try Probe.expectOptions(app.ui.palette, .{ 1, 1, 1 });
    try Probe.expectProfile(app, "手動選択：試験配信者", windows.wide("ChatPalette：試験配信者"));

    h.clickControl(app.ui.palette.window, app.ui.palette.reaction.load_defaults);
    try Probe.expectOptions(app.ui.palette, .{ 2, 2, 4 });
    try t.expectEqual(@as(u64, 0), app.input_settings_revision);

    var detected = app.snapshot.data.preferences;
    detected.auto_mode = true;
    try t.expect(app.setDetectedProfileId("profile"));
    try app_ui.writePreferences(app, detected);
    try t.expectEqualStrings("profile", (app.ui.palette.selectedRow() orelse return error.MissingSelectedProfileRow).profile_id);
    try Probe.expectProfile(app, "自動判別：試験配信者", windows.wide("ChatPalette：試験配信者"));
    app.setDetectedProfileActive(false);
    app.refreshPalette();
    try t.expect(app.ui.palette.danmaku.rows.len == 0);
    try Probe.expectProfile(app, "自動判別：共通の弾幕のみ", windows.wide("ChatPalette：配信者未選択"));
    try t.expectEqualStrings("profile", app.snapshot.data.preferences.input_profile_id);
}

test "desktop: saved library edits and imports report view failures and recover without replaying the save" {
    const Fault = struct {
        fn rejectRefresh(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: usize, _: usize) callconv(.winapi) win.LRESULT {
            if (message == win.CB_ADDSTRING) return win.CB_ERRSPACE;
            if (message == win.LB_ADDSTRING) return win.LB_ERRSPACE;
            if (message == win.LVM_SETITEMCOUNT and wparam != 0) return 0;
            return win.DefSubclassProc(hwnd, message, wparam, lparam);
        }
    };
    var harness: AppTestHarness = undefined;
    try harness.initWith(.{ .shared_items = &.{.{ .id = "alpha", .name = "Alpha", .text = "first" }} });
    defer harness.deinit();
    const root = harness.store.root;
    const db = &harness.store.db;
    const app = &harness.app;

    var host_window = try h.TestHostWindow.open(app, windows.wide("ChatPalette.TestSavedRefresh"));
    defer host_window.deinit();
    try app.ui.palette.open();
    app.ui.palette.attachStorage(db, &app.snapshot);
    app.ui.palette.refreshSnapshot(&app.snapshot, app.effectiveProfileId());
    _ = win.ShowWindow(app.ui.palette.window, win.SW_SHOWNOACTIVATE);

    {
        try t.expect(win.SetWindowSubclass(app.ui.palette.danmaku.list, Fault.rejectRefresh, 1, 0) != 0);
        defer _ = win.RemoveWindowSubclass(app.ui.palette.danmaku.list, Fault.rejectRefresh, 1);
        app.ui.palette.library.duplicateItem("", app.snapshot.data.shared_items[0]);
        try h.expectWindowText(app.ui.palette.alert_notice, "保存済みです。パレットを更新できませんでした。パレットを開き直してください。");
        try t.expect(app.ui.palette.hasRefreshFailure());
        try t.expectEqual(@as(win.LRESULT, 0), win.SendMessageW(app.ui.palette.danmaku.list, win.LVM_GETITEMCOUNT, 0, 0));
        var duplicated = try harness.store.readSnapshot();
        defer duplicated.deinit();
        try t.expectEqual(@as(usize, 2), duplicated.data.shared_items.len);
    }
    app.ui.palette.refreshSnapshot(&app.snapshot, app.effectiveProfileId());
    try t.expect(!app.ui.palette.hasRefreshFailure());
    try t.expectEqual(@as(usize, 2), app.ui.palette.danmaku.rows.len);
    var restored = try harness.store.readSnapshot();
    defer restored.deinit();
    try t.expectEqual(@as(usize, 2), restored.data.shared_items.len);
    try t.expectEqualStrings("alpha", restored.data.shared_items[0].id);
    try t.expectEqual(@as(u64, 1), app.library_revision);

    const backup_path = try std.fs.path.join(t.allocator, &.{ root, "before-import.json" });
    defer t.allocator.free(backup_path);
    var before_import = try harness.store.readSnapshot();
    defer before_import.deinit();
    var imported: storage.Data = .{ .shared_items = &.{.{ .id = "imported", .name = "Imported", .text = "replacement" }} };
    imported.preferences.shortcut_keys[@intFromEnum(shortcuts.Action.palette)] = "^+F12";
    const bindings = try shortcuts.validate(imported.preferences.shortcut_keys);
    const import_path = try std.fs.path.join(t.allocator, &.{ root, "incoming-import.json" });
    defer t.allocator.free(import_path);
    try storage.writeSeedFile(t.allocator, import_path, imported);
    {
        try t.expect(win.SetWindowSubclass(app.ui.palette.danmaku.list, Fault.rejectRefresh, 2, 0) != 0);
        defer _ = win.RemoveWindowSubclass(app.ui.palette.danmaku.list, Fault.rejectRefresh, 2);
        const warning = commit: {
            var incoming = try storage.readJsonImport(t.allocator, import_path);
            defer incoming.deinit();
            break :commit try app_ui.commitImportedData(app, &incoming, bindings, backup_path);
        };
        try t.expectEqualStrings("保存済みです。パレットを更新できませんでした。パレットを開き直してください。", warning);
        try t.expect(app.ui.palette.hasRefreshFailure());
        try t.expectEqual(@as(?u64, db.registration_revision), app.synced_reg_revision);
        try t.expectEqualDeep(bindings, app.keyboard.tracker.bindings);
        var saved = try harness.store.readSnapshot();
        defer saved.deinit();
        try t.expect(storage.Data.eql(imported, saved.data));
    }
    var backup = try storage.readJsonImport(t.allocator, backup_path);
    defer backup.deinit();
    try t.expect(storage.Data.eql(before_import.data, backup.data));
    app.ui.palette.refreshSnapshot(&app.snapshot, app.effectiveProfileId());
    try t.expect(!app.ui.palette.hasRefreshFailure());
    try t.expectEqual(@as(usize, 1), app.ui.palette.danmaku.rows.len);
    try t.expectEqual(@as(u64, 2), app.library_revision);
}

test "desktop: modal recall preserves hidden host invisibility and dialogParent excludes minimized windows" {
    var opened = try TempStore.open(t.allocator, "recall.db");
    defer opened.store.deinit();
    var app: App = .{
        .db = &opened.store.db,
        .snapshot = opened.snapshot,
    };
    defer app.deinit();
    try main.openApp(&app, windows.wide("ChatPalette.TestRecall"));
    try t.expect(app_ui.ensurePalette(&app));
    app.startup_ready = true;
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(app.window));

    // When palette is visible and disabled by a modal dialog, presentExisting must not expose the hidden host window.
    _ = win.ShowWindow(app.ui.palette.window, win.SW_SHOWNOACTIVATE);
    _ = win.EnableWindow(app.ui.palette.window, 0);
    defer _ = win.EnableWindow(app.ui.palette.window, 1);
    const modal_guard = app.enterModal(.modal_dialog, app.ui.palette.window);
    app_ui.presentExisting(&app);
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(app.window));
    modal_guard.end();

    // Even when modal_owner is the hidden host itself (tray-launched modal), presentExisting must not expose it.
    const host_modal_guard = app.enterModal(.modal_dialog, app.window);
    app_ui.presentExisting(&app);
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowVisible(app.window));
    host_modal_guard.end();

    // Minimized palette must not be chosen by dialogParent().
    _ = win.EnableWindow(app.ui.palette.window, 1);
    _ = win.ShowWindow(app.ui.palette.window, win.SW_SHOWMINNOACTIVE);
    try t.expect(win.IsIconic(app.ui.palette.window) != 0);
    try t.expectEqual(app.window, app.dialogParent());
}

test "desktop: hidden deferred refresh records snapshot version rather than library_revision so later edits still refresh" {
    var harness: AppTestHarness = undefined;
    try harness.initWith(.{
        .preferences = .{ .auto_mode = true, .input_profile_id = "profile-1" },
        .profiles = &.{.{ .id = "profile-1", .name = "Tester", .channel = "/channel/UC-VER-0001" }},
        .shared_items = &.{.{ .id = "s1", .name = "Initial", .text = "body-1" }},
    });
    defer harness.deinit();
    const app = &harness.app;
    _ = try harness.attachDummyHost();
    try app.ui.palette.open();

    // Advance library_revision ahead of snapshot.version (e.g. via preference saves),
    // then trigger hidden deferred refresh.
    const initial_version = app.snapshot.version;
    app.library_revision = initial_version + 1;
    try t.expect(app.setDetectedProfileId("profile-1"));
    app.setDetectedProfileActive(false);
    app.ui.palette.deferHiddenRefreshSnapshot(&app.snapshot, app.effectiveProfileId());
    try t.expect(app.ui.palette.danmaku.source_snapshot == &app.snapshot);
    try t.expectEqual(initial_version, app.ui.palette.danmaku.source_snapshot.?.version);
    app.ui.palette.show();
    try t.expectEqual(@as(usize, 1), app.ui.palette.danmaku.rows.len);
    try t.expectEqual(initial_version, app.ui.palette.danmaku.rendered_items_sig.?.snapshot_version);

    // Now publish a new library snapshot whose version equals the old library_revision (initial_version + 1).
    var next = try storage.Snapshot.clone(t.allocator, .{
        .preferences = app.snapshot.data.preferences,
        .profiles = app.snapshot.data.profiles,
        .shared_items = &.{
            .{ .id = "s1", .name = "Initial", .text = "body-1" },
            .{ .id = "s2", .name = "Added", .text = "body-2" },
        },
    });
    next.setUniformVersion(initial_version + 1);
    app.snapshot.deinit();
    app.snapshot = next;
    try t.expectEqual(initial_version + 1, app.snapshot.version);
    app.refreshPalette();
    try t.expectEqual(@as(usize, 2), app.ui.palette.danmaku.rows.len);
}

test "desktop: quit while modal is active refuses without setting quitting and Store.close is idempotent" {
    var harness: AppTestHarness = undefined;
    try harness.init();
    defer harness.deinit();
    const app = &harness.app;
    _ = try harness.attachDummyHost();
    {
        const modal_guard = app.coordinator.app_scope.enter(.modal_dialog);
        defer modal_guard.end();
        main.quit(app, false);
        try t.expect(!app.isQuitting());
    }
    // D16-2 / D17-1 / D17-2 / D18-2 / D18-3 / V19-2: Popup menus on App or Management, quitting, and confirming/busy states
    // consistently gate idle, edit, menu entry, shortcuts, and the low-level keyboard hook context via InteractionPolicy.
    {
        const guard = app.coordinator.app_scope.enter(.popup_menu);
        defer guard.end();
        try t.expect(app.coordinator.hasPopupMenu());
        try t.expect(!app.canEdit());
        try t.expect(!app.shortcutAllowed(.palette));
        try t.expect(main.keyboardContext(app, .stop).suspended);
        try t.expect(!main.keyboardContext(app, .stop).stoppable);
    }

    {
        const guard = app.coordinator.editor_scope.enter(.popup_menu);
        defer guard.end();
        try t.expect(app.coordinator.hasPopupMenu());
        try t.expect(!app.canEdit());
        try t.expect(!app.shortcutAllowed(.palette));
        try t.expect(main.keyboardContext(app, .palette).suspended);
    }

    {
        const guard = app.coordinator.editor_scope.enter(.confirm_box);
        defer guard.end();
        try t.expect(!app.canStartEdit());
        try t.expect(!main.keyboardContext(app, .chat_focus).browser);
        // D18-2: contextMenu / reactionMenu must return immediately while confirming instead of nesting TrackPopupMenu.
        main.contextMenu(app, .palette, null);
        main.reactionMenu(app, null);
    }

    app.async_worker.setTestState(.active);
    app.coordinator.setLifecycle(.quitting);
    try t.expect(main.keyboardContext(app, .stop).suspended);
    try t.expect(!main.keyboardContext(app, .stop).stoppable);
    app.async_worker.setTestState(null);
    app.coordinator.setLifecycle(.running);

    // D16-1 / D17-3 / D18-1 / V19-1: Closed Store.failureCodes returns zero codes safely and session_ended keeps quitting locked.
    harness.store.db.close();
    try t.expect(!harness.store.db.isUsable());
    app.coordinator.setLifecycle(.session_ended);
    app_state.finishQuit(app);
    try t.expect(app.isQuitting() and app.isSessionEnded());
}

test "desktop: V30-14C regressions: Editor modal lock on Palette, filterMessageForRoot, syncOperationButtons, coordinator owner" {
    var harness: AppTestHarness = undefined;
    try harness.initWith(.{
        .shared_items = &.{.{ .id = "s1", .name = "Item 1", .text = "hello" }},
    });
    defer harness.deinit();
    const app = &harness.app;

    _ = try harness.attachDummyHost();
    try app.ui.palette.open();
    app.ui.palette.attachStorage(&harness.store.db, &app.snapshot);
    app.ui.palette.refreshSnapshot(&app.snapshot, "");
    app.ui.palette.show();

    app_state.syncOperationButtons(app);
    try t.expect(win.IsWindowEnabled(app.ui.palette.danmaku.add_item_button) != 0);
    app.queue.active = true;
    app.reactions.activity = .{ .starting = .{ .window = 1, .generation = app.queue.generation } };
    app_state.syncOperationButtons(app);
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(app.ui.palette.danmaku.add_item_button));
    app.reactions.activity = .idle;
    app.queue.active = false;
    app_state.syncOperationButtons(app);
    try t.expect(win.IsWindowEnabled(app.ui.palette.danmaku.add_item_button) != 0);

    // Open Palette item editor and verify parent lock & editor_scope modal tracking.
    try app.ui.palette.library.dialog.openAt(app.ui.palette.library.editorHost(), .add_item, null, "");
    try t.expect(app.ui.palette.library.dialog.hwnd() != null);
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(app.ui.palette.window));
    try t.expect(app.isModal());
    try t.expectEqual(@as(?usize, @intFromPtr(app.ui.palette.window)), app.coordinator.modal_owner);
    try t.expectEqual(@as(u8, 1), app.coordinator.editor_scope.modal_dialog_depth);

    // filterMessageForRoot with root == palette.window must NOT misroute VK_ESCAPE into dialog.
    var escape_msg = h.keyDownMsg(app.ui.palette.window, win.VK_ESCAPE);
    _ = app.ui.palette.filterMessageForRoot(app.ui.palette.window, &escape_msg);
    try t.expect(app.ui.palette.library.dialog.hwnd() != null);

    // While a visible owned successor modal holds palette.window disabled, closing Editor must NOT
    // re-enable palette.window or trigger a false parent-restore error notice.
    const successor = try createDummyWindow(win.WS_POPUP | win.WS_VISIBLE, app.ui.palette.window);
    defer {
        _ = win.DestroyWindow(successor);
        if (app.ui.palette.window != null) _ = win.EnableWindow(app.ui.palette.window, 1);
    }
    app.ui.palette.library.dialog.close();
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(app.ui.palette.window));
    try t.expect(!app.ui.palette.alert_banner.isVisible());
    try t.expect(!app.isModal());
    try t.expectEqual(@as(?usize, null), app.coordinator.modal_owner);
    try t.expectEqual(@as(u8, 0), app.coordinator.editor_scope.modal_dialog_depth);
    _ = win.DestroyWindow(successor);
    _ = win.EnableWindow(app.ui.palette.window, 1);
    try t.expect(win.IsWindowEnabled(app.ui.palette.window) != 0);
}

test "desktop: V32 16C ModalOwner.lockInPlace reentrancy, Overlay anchor DPI/border, and fitWindow hidden-owner centering" {

    // 1. ModalOwner.lockInPlace: reentrant unlock inside WM_ENABLE(FALSE) must leave parent enabled and owner cleared.
    const parent = try h.createDummyWindowEx(0, win.WS_POPUP | win.WS_VISIBLE, 100, 100, 200, 150, null);
    defer _ = win.DestroyWindow(parent);

    const Reentry = struct {
        owner: *windows.ModalOwner,
        fired: bool = false,

        fn subclass(hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, _: usize, ref: usize) callconv(.winapi) win.LRESULT {
            const self: *@This() = @ptrFromInt(ref);
            if (msg == win.WM_ENABLE and wparam == 0 and !self.fired) {
                self.fired = true;
                _ = self.owner.unlock(null);
            }
            return win.DefSubclassProc(hwnd, msg, wparam, lparam);
        }
    };
    var modal_owner: windows.ModalOwner = .{};
    var reentry: Reentry = .{ .owner = &modal_owner };
    try t.expect(win.SetWindowSubclass(parent, Reentry.subclass, 91, @intFromPtr(&reentry)) != 0);
    defer _ = win.RemoveWindowSubclass(parent, Reentry.subclass, 91);

    modal_owner.lockInPlace(parent);
    try t.expect(reentry.fired);
    try t.expect(win.IsWindowEnabled(parent) != 0);
    try t.expectEqual(@as(win.HWND, null), modal_owner.parent);
    try t.expect(!modal_owner.was_enabled);

    // 2. Overlay.openWithSink(host, sink, anchor): initial creation uses anchor DPI and preserves 2*SM_CXBORDER / 2*SM_CYBORDER.
    var overlay: feedback.Overlay = .{};
    defer overlay.close();
    try overlay.openWithPort(parent, null, parent);
    try t.expectEqual(parent, overlay.anchor);
    var ov_rect: win.RECT = undefined;
    try t.expect(win.GetWindowRect(overlay.window, &ov_rect) != 0);
    const overlay_dpi = overlay.shell.dpi;
    const expected_bx = win.GetSystemMetricsForDpi(win.SM_CXBORDER, overlay_dpi.value) * 2;
    const expected_by = win.GetSystemMetricsForDpi(win.SM_CYBORDER, overlay_dpi.value) * 2;
    try t.expectEqual(overlay_dpi.pixels(400) + expected_bx, ov_rect.right - ov_rect.left);
    try t.expect((ov_rect.bottom - ov_rect.top) >= overlay_dpi.pixels(230) + expected_by);

    // 3. fitWindow with a hidden 0x0 owner centers in work area instead of pinning to (0, 0).
    const hidden_owner = try h.createDummyWindowEx(0, win.WS_POPUP, 0, 0, 0, 0, null);
    defer _ = win.DestroyWindow(hidden_owner);
    const dialog = try h.createDummyWindowEx(0, win.WS_POPUP, 0, 0, 300, 200, hidden_owner);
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

test "desktop: V33 17C positive modal tracking, StatusTip non-owned, WM_ENTERSIZEMOVE/WM_ENTERMENULOOP, tray detect, first-show notice, and async link cancel" {
    var harness: AppTestHarness = undefined;
    try harness.initWith(.{
        .preferences = .{ .auto_mode = true },
        .shared_items = &.{.{ .id = "s1", .name = "N", .text = "T" }},
    });
    defer harness.deinit();
    const app = &harness.app;

    const host = try harness.attachDummyHost();
    app.events.attachWindow(host);

    // 1. StatusTip is non-owned top-level (`GW_OWNER == null`), and a visible WS_EX_TOOLWINDOW tooltip
    //    does NOT prevent Editor from re-enabling parent, whereas a true `modal_dialog_property` successor DOES.
    try app.ui.status_tip.show("notice", 1000, 5000);
    try t.expect(app.ui.status_tip.window != null);
    try t.expectEqual(@as(win.HWND, null), win.GetWindow(app.ui.status_tip.window, win.GW_OWNER));
    app.ui.status_tip.close();

    // 3 (before palette opens): First-show auto-detect unlinked channel message persists on newly created Palette (not lost before ensurePalette).
    try t.expect(app.ui.palette.window == null);
    const non_browser_fg = try createDummyWindow(0, null);
    defer _ = win.DestroyWindow(non_browser_fg);
    {
        const fg = FakeForeground.bindApp(app, non_browser_fg);
        defer fg.end();
        app.target = non_browser_fg;
        var detect_job: app_state.DetectJob = .{
            .source = .show,
            .context = app.paletteContext(),
            .origin = non_browser_fg,
        };
        var unlinked_reply = try transport.Reply.initResolved(allocator, 0, "dQw4w9WgXcQ", "Author", "UC_unlinked_v33", null);
        defer unlinked_reply.deinit();
        app_channel.handleDetectDone(app, &detect_job, .{ .reply = &unlinked_reply });
        try t.expect(app.ui.palette.window != null);
        try h.expectWindowTextContains(app.ui.palette.message, "未連携");
    }

    _ = win.ShowWindow(app.ui.palette.window, win.SW_SHOWNOACTIVATE);

    {
        const tooltip = try h.createDummyWindowEx(
            win.WS_EX_TOOLWINDOW | win.WS_EX_NOACTIVATE | win.WS_EX_TRANSPARENT,
            win.WS_POPUP | win.WS_VISIBLE,
            0,
            0,
            60,
            24,
            app.ui.palette.window,
        );
        defer _ = win.DestroyWindow(tooltip);

        try app.ui.palette.library.dialog.openAt(app.ui.palette.library.editorHost(), .add_item, null, "");
        try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(app.ui.palette.window));
        app.ui.palette.library.dialog.cancel();
        try t.expect(win.IsWindowEnabled(app.ui.palette.window) != 0);
    }

    // True modal successor opened after `dialog` keeps parent disabled on close (via O(1) GW_ENABLEDPOPUP).
    try app.ui.palette.library.dialog.openAt(app.ui.palette.library.editorHost(), .add_item, null, "");
    const successor = try createDummyWindow(win.WS_POPUP | win.WS_VISIBLE, app.ui.palette.window);
    defer _ = win.DestroyWindow(successor);
    _ = win.SetPropW(successor, windows.modal_dialog_property, successor);
    defer _ = win.RemovePropW(successor, windows.modal_dialog_property);

    app.ui.palette.library.dialog.cancel();
    try t.expectEqual(@as(win.BOOL, 0), win.IsWindowEnabled(app.ui.palette.window));
    _ = win.EnableWindow(app.ui.palette.window, 1);

    // 2. WM_ENTERSIZEMOVE / WM_ENTERMENULOOP route through WindowShell -> EventQueue (coalesced PostMessageW) + hasPopupMenu().
    var msg: win.MSG = undefined;
    _ = win.SendMessageW(app.ui.palette.window, win.WM_ENTERSIZEMOVE, 0, 0);
    app.events.pushFromWorker(.{ .worker_done = 55 });
    try t.expect(win.PeekMessageW(&msg, host, host_bridge.wm_host_event, host_bridge.wm_host_event, win.PM_REMOVE) != 0);
    try t.expectEqual(@as(u64, 55), app.events.pop().?.worker_done);
    _ = win.SendMessageW(app.ui.palette.window, win.WM_EXITSIZEMOVE, 0, 0);
    app.events.clear();

    _ = win.SendMessageW(app.ui.palette.window, win.WM_ENTERMENULOOP, 0, 0);
    try t.expect(app.coordinator.hasPopupMenu());
    _ = win.SendMessageW(app.ui.palette.window, win.WM_EXITMENULOOP, 0, 0);
    try t.expect(!app.coordinator.hasPopupMenu());
    app.events.clear();

    // 4. Editor async link save cancel immediately transitions to `.idle`, closes window, and late finishAsyncLinkSave is no-op.
    const candidate: palette_library.ChannelRequest = .{
        .author = "Streamer",
        .channel = "/channel/UC_v33_cancel",
        .target = 0x777,
        .target_pid = 42,
    };
    try app.ui.palette.library.dialog.openLinkWithCandidate(app.ui.palette.library.editorHost(), "", &candidate);
    const editor_hwnd = app.ui.palette.library.dialog.hwnd();
    const editor_gen = app.ui.palette.library.dialog.lifecycle.generation;
    app.ui.palette.library.dialog.enterSavingForTest();
    app.ui.palette.library.dialog.cancel();
    try t.expect(!app.ui.palette.library.dialog.isActive());
    try t.expect(app.ui.palette.library.dialog.hwnd() == null);
    try t.expect(app.ui.palette.library.dialog.lifecycle.generation != editor_gen);
    // Late async completion with stale window & generation must be an absolute no-op (no profile added).
    const before_profiles = app.snapshot.data.profiles.len;
    app.ui.palette.library.dialog.finishAsyncLinkSave(editor_hwnd, editor_gen, "", "Streamer", &candidate);
    try t.expectEqual(before_profiles, app.snapshot.data.profiles.len);
}
