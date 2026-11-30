//! End-to-end desktop data transfer, management editor, viewport, and shortcut dialog scenario runner.
const std = @import("std");
const windows = @import("desktop_win");
const ui_contract = @import("ui_contract");
const PaletteId = ui_contract.PaletteId;
const ManagementId = ui_contract.ManagementId;
const win = windows.api;
const ui = @import("harness.zig");
const viewport = @import("transfer_viewport.zig");
const support = @import("tool_support");
const files = support.files;
const process = support.process;
const storage = @import("storage");

const common = @import("transfer/common.zig");
const editor_cases = @import("transfer/editor.zig");
const shortcut_cases = @import("transfer/shortcuts.zig");
const io_cases = @import("transfer/io.zig");

const allocator = common.allocator;
const Report = common.Report;

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const args = try std.process.argsAlloc(scratch);
    if (args.len != 3) {
        std.debug.print("chatpalette-transfer-test <ChatPalette.exe> <新規の結果フォルダー>\n", .{});
        std.process.exit(2);
    }
    const cwd = std.fs.cwd();
    const candidate = try cwd.realpathAlloc(scratch, args[1]);
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(candidate), common.app_name)) return error.UnexpectedExecutableName;
    try cwd.makeDir(args[2]);
    const output = try cwd.realpathAlloc(scratch, args[2]);
    var root = try cwd.openDir(output, .{});
    defer root.close();
    var report: Report = .{};
    verify(scratch, candidate, output, root, &report) catch |failure| {
        report.failure = @errorName(failure);
    };
    report.passed = report.failure == null;
    try process.saveResult(allocator, output, .{
        .passed = report.passed,
        .checks = report,
    });
    if (report.failure) |failure| {
        std.debug.print("データ移行試験に失敗しました。{s} {s}\n", .{ report.stage, failure });
        std.process.exit(1);
    }
    try std.fs.File.stdout().writeAll("データ移行試験に合格しました。\n");
}

fn verify(scratch: std.mem.Allocator, candidate: []const u8, output: []const u8, root: std.fs.Dir, report: *Report) !void {
    var installation = try common.newDirectory(root, "installation");
    defer installation.close();
    try installation.makeDir("data");
    const installation_path = try common.join(scratch, output, "installation");
    const db_absolute = try common.join(scratch, installation_path, common.db_path);
    const executable = try common.join(scratch, installation_path, common.app_name);
    const source = try files.SealedFile.open(scratch, candidate);
    defer source.close();
    report.process.executable_sha256 = files.hex(source.digest);
    try source.copyVerifiedOr(installation, common.app_name, error.ExecutableCopyMismatch);

    const before = common.baseline();
    const incoming = common.replacement();
    try common.seedDatabase(db_absolute, before);
    const synthetic_db = try common.join(scratch, output, "synthetic-source.db");
    const incoming_path = try common.join(scratch, output, common.replacement_name);
    {
        var source_db = try storage.Store.open(allocator, synthetic_db);
        defer source_db.close();
        try source_db.save(incoming);
        try source_db.exportJson(incoming_path);
    }
    const invalid_path = try common.join(scratch, output, common.invalid_name);
    try files.writeNew(root, common.invalid_name, "{\"format\":\"ChatPalette\",");

    var logs = try common.newDirectory(root, "app");
    defer logs.close();
    var trial = try common.AppTrial.start(executable, installation_path, logs);
    const scenarios = drive(scratch, output, root, installation, installation_path, db_absolute, executable, before, incoming, incoming_path, invalid_path, report);
    if (scenarios) |_| {} else |_| trial.abort();
    const finish_result = trial.finish();
    if (finish_result) |res| {
        report.process.app_process = res;
    } else |finish_err| {
        try scenarios;
        return finish_err;
    }
    try scenarios;
    if (!report.process.app_process.?.passed()) return error.ProductDidNotExitCleanly;

    var restart_logs = try common.newDirectory(root, "shortcut-restart-app");
    defer restart_logs.close();
    var restart_trial = try common.AppTrial.start(executable, installation_path, restart_logs);
    const shortcut_restart = shortcut_cases.observeShortcutRestart(scratch, installation, installation_path, executable, report);
    if (shortcut_restart) |_| {} else |_| restart_trial.abort();
    const restart_finish = restart_trial.finish();
    if (restart_finish) |res| {
        report.process.shortcut_restart_process = res;
    } else |finish_err| {
        try shortcut_restart;
        return finish_err;
    }
    try shortcut_restart;
    if (!report.process.shortcut_restart_process.?.passed()) return error.RestartedProductDidNotExitCleanly;
    report.stage = "complete";
}

fn drive(scratch: std.mem.Allocator, output: []const u8, root: std.fs.Dir, installation: std.fs.Dir, installation_path: []const u8, db_absolute: []const u8, exe: []const u8, before: storage.Data, incoming: storage.Data, incoming_path: []const u8, invalid_path: []const u8, report: *Report) !void {
    report.stage = "wait-for-owned-app";
    const app = try common.OwnedProduct.wait(scratch, installation_path, exe);
    defer _ = win.CloseHandle(app.handle);
    errdefer app.abort();
    const host = app.host;
    const pid = app.pid;
    report.process.first_app_pid = pid;
    _ = try ui.message(host, ui_contract.wm_management_back, 0, 0);
    const palette = try ui.waitWindow(ui_contract.palette_class, null, pid);
    report.stage = "narrow-palette";
    report.viewport.palette_window_dpi = win.GetDpiForWindow(palette);
    report.viewport.palette_minimum_track = try viewport.observeMinimumTrack(palette);
    try viewport.verifyNarrowPalette(palette);
    report.viewport.narrow_palette_reveals_tab_focus = true;
    report.stage = "channel-link-without-browser";
    const before_link = try files.readDigest(installation, common.db_path);
    try ui.click(palette, @intFromEnum(PaletteId.link));
    var manager = try ui.waitWindow(ui_contract.management_class, null, pid);
    _ = try ui.message(manager, win.WM_NULL, 0, 0);
    const notice = try ui.control(manager, @intFromEnum(ManagementId.notice));
    const notice_text = try ui.readText(scratch, notice);
    if (ui.windowPid(notice) != pid or win.IsWindowVisible(notice) == 0 or win.IsWindowVisible(palette) != 0 or
        win.GetWindowLongW(notice, win.GWL_STYLE) & win.ES_READONLY == 0 or
        !std.mem.eql(u8, notice_text, "通知：YouTubeを前面にし、Ctrl+Alt+Q でパレットを開いて連携してください。"))
        return error.MissingChannelLinkNotice;
    try common.expectDigest(installation, common.db_path, before_link);
    report.editor.link_without_browser_explains_failure = true;
    report.stage = "narrow-management";
    report.viewport.management_minimum_track = try viewport.observeMinimumTrack(manager);
    try viewport.verifyNarrowManagement(manager);
    report.viewport.narrow_management_scrolls_to_actions = true;
    try common.chooseShared(manager);
    report.stage = "editor-commit";
    var draft = try editor_cases.addFixtureRow(scratch, installation, db_absolute, manager, pid, before, report);
    defer draft.deinit();
    try editor_cases.checkEditorHistory(scratch, installation, db_absolute, manager, pid, draft.data, report);
    if (win.PostMessageW(manager, win.WM_CLOSE, 0, 0) == 0) return error.ManagementDidNotClose;
    try ui.waitClosed(manager, pid);
    manager = try ui.management(host, pid);
    try common.chooseShared(manager);
    try common.countRows(manager, 2);
    const original = draft.data;
    const db_digest = try files.readDigest(installation, common.db_path);
    const source_digest = try files.readDigest(root, common.replacement_name);
    const invalid_digest = try files.readDigest(root, common.invalid_name);

    report.stage = "export";
    const export_path = try common.join(scratch, output, common.export_name);
    const export_path_without_extension = try common.join(scratch, output, common.export_stem);
    try io_cases.transfer(scratch, host, pid, .{ .export_file = export_path_without_extension });
    try common.waitForFile(root, common.export_name);
    try common.expectJson(export_path, original);
    try io_cases.assertJsonEnvelope(scratch, root, common.export_name, original.shared_items[1].text);
    const exported = try files.readDigest(root, common.export_name);
    report.transfer.export_sha256 = files.hex(exported);
    report.transfer.complete_export = true;

    report.stage = "existing-export";
    try io_cases.transfer(scratch, host, pid, .{ .export_existing = export_path });
    try common.expectDigest(root, common.export_name, exported);
    report.transfer.existing_export_refused = true;

    const scope_id = @intFromEnum(ManagementId.scope);
    const scope = try ui.control(manager, scope_id);
    try ui.selectManagementScope(manager, 1);
    if ((try ui.message(scope, win.CB_GETCURSEL, 0, 0)) != 1) return error.EditingProfileNotSelected;
    const search = try ui.control(palette, @intFromEnum(PaletteId.search));
    try ui.setText(search, common.search_marker);
    const undo = try ui.control(manager, @intFromEnum(ManagementId.undo));
    if (win.IsWindowEnabled(undo) == 0) return error.FormerEditDidNotCreateUndo;

    var data_dir = try installation.openDir("data", .{ .iterate = true, .no_follow = true });
    defer data_dir.close();
    report.stage = "cancel-picker";
    try io_cases.transfer(scratch, host, pid, .cancel_picker);
    try io_cases.expectPreserved(scratch, installation, data_dir, &.{}, db_digest, search, scope);
    report.transfer.picker_cancel_preserved = true;

    report.stage = "invalid-json";
    try io_cases.transfer(scratch, host, pid, .{ .import_invalid = invalid_path });
    try io_cases.expectPreserved(scratch, installation, data_dir, &.{}, db_digest, search, scope);
    try common.expectDigest(root, common.invalid_name, invalid_digest);
    report.transfer.invalid_json_refused = true;

    report.stage = "decline-replacement";
    report.transfer.db_before_cancel = files.hex(db_digest);
    try io_cases.transfer(scratch, host, pid, .{ .import_no = incoming_path });
    report.transfer.import_confirmation_rejects_nested_transfer = true;
    try io_cases.expectPreserved(scratch, installation, data_dir, &.{}, db_digest, search, scope);
    report.transfer.db_after_cancel = files.hex(try files.readDigest(installation, common.db_path));
    report.transfer.undo_remained_enabled_after_decline = ui.waitUntilEnabled(undo, pid);
    if (!report.transfer.undo_remained_enabled_after_decline.?) {
        // Separate a control left disabled by the modal dialog from lost history.
        manager = try ui.management(host, pid);
        if (win.IsWindowEnabled(try ui.control(manager, @intFromEnum(ManagementId.undo))) == 0) return error.CancelClearedUndo;
    }
    report.transfer.declined_replacement_preserved = true;

    report.stage = "import-commit-failure";
    {
        var reader = try common.holdShortcutReadLock(db_absolute);
        defer reader.close();
        defer reader.rollback();
        try common.proveShortcutCommitBlocked(db_absolute, common.PaletteKey.retry.setting());
        try io_cases.transfer(scratch, host, pid, .{ .import_locked = incoming_path });
        try reader.exec("ROLLBACK");
    }
    const data_path = try common.join(scratch, installation_path, "data");
    const failed_backup = try io_cases.onlyBackup(scratch, data_dir, &.{});
    try common.expectJson(try common.join(scratch, data_path, failed_backup), original);
    const failed_backup_digest = try files.readDigest(data_dir, failed_backup);
    report.transfer.import_commit_failure_backup_sha256 = files.hex(failed_backup_digest);
    try io_cases.expectPreserved(scratch, installation, data_dir, &.{failed_backup}, db_digest, search, scope);
    if (!ui.waitUntilEnabled(undo, pid)) return error.FailedImportClearedUndo;
    try shortcut_cases.expectPublishedShortcuts(scratch, app, manager, original.preferences.shortcut_keys);
    try common.expectDigest(root, common.replacement_name, source_digest);
    report.transfer.import_commit_failure_preserved_state = true;

    report.stage = "confirm-import";
    const before_list = try ui.control(manager, @intFromEnum(ManagementId.list));
    _ = try ui.message(before_list, win.WM_KEYDOWN, win.VK_END, 0);
    _ = try ui.message(before_list, win.WM_KEYUP, win.VK_END, 0);
    report.transfer.selected_row_before_import = try common.selectedRow(manager);
    if (report.transfer.selected_row_before_import.? != 1) return error.CannotSelectPreImportRow;
    try io_cases.transfer(scratch, host, pid, .{ .import_yes = incoming_path });
    try common.expectDb(db_absolute, incoming);
    report.transfer.imported_database_verified = true;

    report.stage = "automatic-backup";
    const backup = try io_cases.onlyBackup(scratch, data_dir, &.{failed_backup});
    const backup_absolute = try common.join(scratch, data_path, backup);
    try common.expectJson(backup_absolute, original);
    const backup_digest = try files.readDigest(data_dir, backup);
    report.transfer.backup_name = backup;
    report.transfer.automatic_backup_verified = true;

    report.stage = "import-ui-refresh";
    report.transfer.search_length_after_import = try ui.message(search, win.WM_GETTEXTLENGTH, 0, 0);
    report.transfer.editing_scope_after_import = try ui.message(try ui.control(manager, scope_id), win.CB_GETCURSEL, 0, 0);
    report.transfer.selected_row_after_import = try common.selectedRow(manager);
    if (report.transfer.search_length_after_import.? != 0 or report.transfer.editing_scope_after_import.? != 0 or
        report.transfer.selected_row_after_import.? != -1)
        return error.ImportKeptStaleSelection;
    try common.countRows(manager, 1);
    if (win.IsWindowEnabled(try ui.control(manager, @intFromEnum(ManagementId.undo))) != 0) return error.ImportKeptUndo;
    if ((try ui.message(try ui.control(palette, @intFromEnum(PaletteId.reaction_count)), win.CB_GETCURSEL, 0, 0)) != 2) return error.ReactionDefaultsNotRefreshed;
    try shortcut_cases.expectPublishedShortcuts(scratch, app, manager, incoming.preferences.shortcut_keys);
    report.transfer.import_reset_search_and_scope = true;

    report.stage = "restore";
    try io_cases.transfer(scratch, host, pid, .{ .import_yes = backup_absolute });
    try common.expectDb(db_absolute, original);
    manager = try ui.management(host, pid);
    try common.countRows(manager, 2);
    try shortcut_cases.expectPublishedShortcuts(scratch, app, manager, original.preferences.shortcut_keys);
    if ((try ui.message(try ui.control(palette, @intFromEnum(PaletteId.reaction_count)), win.CB_GETCURSEL, 0, 0)) != 1) return error.RestoredDefaultsNotRefreshed;
    const restore_backup = try io_cases.onlyBackup(scratch, data_dir, &.{ failed_backup, backup });
    try common.expectJson(try common.join(scratch, data_path, restore_backup), incoming);
    try common.expectDigest(data_dir, failed_backup, failed_backup_digest);
    try common.expectDigest(data_dir, backup, backup_digest);
    try common.expectDigest(root, common.replacement_name, source_digest);
    try common.expectDigest(root, common.export_name, exported);
    report.transfer.restored_using_import = true;
    report.transfer.source_json_unchanged = true;

    report.stage = "management-native-typeahead";
    try editor_cases.expectNativeManagementSelection(scratch, app, manager, original.shared_items[1]);
    report.editor.management_native_typeahead_selected_identity = true;

    const final = try shortcut_cases.exerciseShortcutEditor(scratch, installation, db_absolute, app, manager, palette, original, report);
    report.stage = "quit";
    try app.quit();
    try common.expectDb(db_absolute, final);
    report.shortcuts.db_sha256 = files.hex(try files.readDigest(installation, common.db_path));
    report.editor.long_text_reloaded_after_exit = true;
    if (!report.transfer.undo_remained_enabled_after_decline.?) {
        report.stage = "decline-replacement-controls";
        return error.DeclinedTransferLeftUndoDisabled;
    }
}

test "transfer fixture baselines roundtrip as independent DB5 and JSON2 data" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const root = try directory.dir.realpathAlloc(scratch, ".");
    const fixtures = [_]storage.Data{ common.baseline(), common.replacement() };
    for (fixtures, [_][]const u8{ "initial", "incoming" }) |data, name| {
        const db = try common.join(scratch, root, try std.fmt.allocPrint(scratch, "{s}.db", .{name}));
        const json = try common.join(scratch, root, try std.fmt.allocPrint(scratch, "{s}.json", .{name}));
        var connection = try storage.Store.open(allocator, db);
        defer connection.close();
        try connection.save(data);
        try connection.exportJson(json);
        try common.expectDb(db, data);
        try common.expectJson(json, data);
    }
    try std.testing.expect(!fixtures[0].eql(fixtures[1]));
}

test "shortcut commit fixture blocks only when the requested writes try to commit" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const root = try directory.dir.realpathAlloc(scratch, ".");
    const path = try common.join(scratch, root, "settings.db");
    var db = try storage.Store.open(scratch, path);
    defer db.close();
    var committed = common.baseline();
    committed.preferences.shortcut_keys = shortcut_cases.remappedKeys(committed.preferences.shortcut_keys);
    try db.save(committed);
    var draft = committed;
    draft.preferences.shortcut_keys = shortcut_cases.retriedKeys(committed.preferences.shortcut_keys);
    const digest = try files.readDigest(directory.dir, "settings.db");
    {
        var reader = try common.holdShortcutReadLock(path);
        defer reader.close();
        defer reader.rollback();
        try common.proveShortcutCommitBlocked(path, common.PaletteKey.retry.setting());
        try std.testing.expectError(error.DatabaseLocked, db.savePreferences(draft.preferences));
        try common.expectDigest(directory.dir, "settings.db", digest);
        try reader.exec("ROLLBACK");
    }
    try common.expectDb(path, committed);
    try db.savePreferences(draft.preferences);
    try common.expectDb(path, draft);
}

test "file picker UTF-16 chunking never splits a surrogate pair across SendInput batches" {
    const t = std.testing;
    const wide = try std.unicode.utf8ToUtf16LeAlloc(t.allocator, "0123456789abcde🎉tail");
    defer t.allocator.free(wide);
    // Index 15 is the high surrogate of 🎉; chunk_units=16 must back off to 15 so high+low stay together.
    const first_end = io_cases.nextWideChunkEnd(wide, 0, 16);
    try t.expectEqual(@as(usize, 15), first_end);
    const second_end = io_cases.nextWideChunkEnd(wide, first_end, 16);
    try t.expectEqual(wide.len, second_end);
    // Verify each chunk decodes as valid UTF-16 without DanglingSurrogateHalf.
    const part1 = try std.unicode.utf16LeToUtf8Alloc(t.allocator, wide[0..first_end]);
    defer t.allocator.free(part1);
    const part2 = try std.unicode.utf16LeToUtf8Alloc(t.allocator, wide[first_end..second_end]);
    defer t.allocator.free(part2);
    try t.expectEqualStrings("0123456789abcde", part1);
    try t.expectEqualStrings("🎉tail", part2);
}
