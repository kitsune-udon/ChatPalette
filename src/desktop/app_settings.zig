//! Level 1 desktop settings persistence, preference commits, shortcut save, and JSON import commit.
//! Imports only app_state and leaf desktop/storage modules — never app_input, app_reactions, app_jobs, or main.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const shortcuts = @import("shortcuts.zig");
const storage = @import("storage");
const management = @import("management.zig");
const messages = @import("app_messages.zig");
const app_state = @import("app_state.zig");
const App = app_state.App;
const allocator = app_state.allocator;

pub fn writePreferences(app: *App, requested: storage.Preferences) !void {
    try commitPreferences(app, requested, .user_setting);
}

const PreferenceChange = enum { user_setting, automatic_profile };

fn commitPreferences(app: *App, requested: storage.Preferences, change: PreferenceChange) !void {
    const bindings = try storage.validatePreferences(requested);
    // The process owns one OS hook. savePreferencesForSnapshot copies strings into Snapshot's PrefsBlock
    // before COMMIT so post-COMMIT publication is infallible.
    try app.db.savePreferencesForSnapshot(&app.snapshot, requested);
    switch (change) {
        .user_setting => {
            app.input_settings_revision +%= 1;
            if (!std.meta.eql(app.keyboard.tracker.bindings, bindings))
                app.keyboard.tracker.replace(bindings);
            app.libraryChanged();
        },
        .automatic_profile => {
            // The palette borrows the snapshot-owned preferences even while row publication is deferred.
            app.ui.palette.applyDetectedPreferences(app.snapshot.data.preferences);
        },
    }
}

pub fn changeProfile(app: *App, index: usize) void {
    if (app.ui.palette.refreshing) return;
    if (!app.canStartEdit()) return app.refreshPalette();
    const id = app.ui.palette.profile_choices.resolve(app.snapshot.data, index) orelse {
        app.refreshPalette();
        return app.report("対象が見つかりません。配信者を選び直してください。");
    };
    var preferences = app.snapshot.data.preferences;
    preferences.input_profile_id = id;
    writePreferences(app, preferences) catch {
        app.refreshPalette();
        app.report("配信者を選択できませんでした。");
    };
}

pub const DetectedProfileSelection = struct {
    profile: ?storage.Profile,
    changed: bool,
};

pub fn selectDetectedProfile(app: *App, channel: []const u8, update: enum { immediate, deferred }) !DetectedProfileSelection {
    const profile = if (channel.len == 0) null else for (app.snapshot.data.profiles) |entry| {
        if (std.mem.eql(u8, entry.channel, channel)) break entry;
    } else null;
    if (profile) |entry| {
        var preferences = app.snapshot.data.preferences;
        if (!std.mem.eql(u8, preferences.input_profile_id, entry.id)) {
            preferences.input_profile_id = entry.id;
            // The automatic selection changes no item, manual assignment, binding or mode.
            try commitPreferences(app, preferences, .automatic_profile);
            if (update == .immediate) app.refreshSavedPalette();
            return .{ .profile = entry, .changed = true };
        }
    }
    if (app.ui.palette.detected_profile != (profile != null)) {
        app.ui.palette.setDetectedProfile(profile != null);
        if (update == .immediate) app.refreshSavedPalette();
    }
    return .{ .profile = profile, .changed = false };
}

pub fn saveFailure(app: *App, parent: win.HWND, failure: anyerror) void {
    if (app.isQuitting()) return;
    const codes = app.db.failureCodes();
    const title = windows.wide("操作に失敗しました");
    const details = messages.saveFailureMessage(allocator, failure, codes) catch {
        _ = app.showMessageBox(parent, @errorName(failure), title, win.MB_ICONERROR);
        return;
    };
    defer allocator.free(details);
    _ = app.showMessageBox(parent, details, title, win.MB_ICONERROR);
}

pub fn saveShortcutDraft(context: *anyopaque, dialog: win.HWND, keys: [storage.action_count][]const u8) bool {
    const app: *App = @ptrCast(@alignCast(context));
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
pub fn commitImportedData(app: *App, imported: *storage.ValidatedImport, bindings: shortcuts.Bindings, backup: []const u8) ![]const u8 {
    const origin = try app.db.replaceFromBackupImport(imported, backup);
    return finishImportedSnapshot(app, imported.intoSnapshot(), origin, bindings);
}

pub fn commitImportedSnapshot(app: *App, incoming: storage.Snapshot, bindings: shortcuts.Bindings, backup: []const u8) ![]const u8 {
    const origin = try app.db.replaceFromBackupSnapshot(&incoming, backup);
    return finishImportedSnapshot(app, incoming, origin, bindings);
}

fn finishImportedSnapshot(app: *App, incoming: storage.Snapshot, origin: ?storage.LibraryOrigin, bindings: shortcuts.Bindings) []const u8 {
    app.input_settings_revision +%= 1;
    var previous = app.snapshot;
    // Release the previous snapshot only after all views have switched to incoming.
    defer previous.deinit();
    app.snapshot = incoming;
    app.snapshot.library_origin = origin;
    app.history.clear();
    app.invalidateRegistrations();
    app.keyboard.tracker.replace(bindings);
    app.ui.palette.setDetectedProfile(false);
    app.ui.palette.resetSearch();
    app.ui.manager.resetSelection();
    app.libraryChanged();
    app.ui.palette.resetReaction(app.snapshot.data.preferences);
    app.refreshRegistrationStatus();
    app.ui.manager.refresh();
    const outcome = management.savedViewWarning(app.ui.manager.refreshFailed(), app.ui.palette.hasRefreshFailure()) orelse "ユーザーデータを取り込みました。";
    app.report(outcome);
    return outcome;
}
