//! Shared constants, database/JSON assertions, and fixture baselines for `transfer_test`.
const std = @import("std");
const windows = @import("desktop_win");
const ui_contract = @import("ui_contract");
const ManagementId = ui_contract.ManagementId;
const win = windows.api;
const ui = @import("../harness.zig");
const support = @import("tool_support");
const files = support.files;
const reports = support.reports;
const storage = @import("storage");
const sqlite = storage.sqlite_api;

pub const allocator = windows.heap;
pub const app_name = support.manifest.app_name;
pub const db_path = "data/settings.db";
pub const backup_prefix = "settings.db.before-import-";
pub const export_stem = "日本語の書出し 🎉";
pub const export_name = export_stem ++ ".json";
pub const replacement_name = "別の合成データ.json";
pub const invalid_name = "形式エラー.json";
pub const created_name = "GUIで確定した弾幕🎉";
pub const draft_name = "破棄確認専用の合成名🌙";
pub const search_marker = "取込前の検索";
pub const step_timeout_ms = ui.step_timeout_ms;
pub const shortcut_title = ui.shortcut_title;
pub const duplicate_shortcut_warning = "キーの割当が重複しています。";
pub const shortcut_key_status_id = ui.shortcut_key_status_id;

pub const Report = reports.TransferChecks;
pub const ShortcutKeys = ui.ShortcutKeys;
pub const ProductMenu = ui.ProductMenu;
pub const AppTrial = ui.AppTrial;
pub const OwnedProduct = ui.OwnedProduct;

pub const PaletteKey = enum(u16) {
    initial = win.VK_F11,
    retry = win.VK_F12,

    pub fn setting(self: PaletteKey) []const u8 {
        return switch (self) {
            .initial => "^+F11",
            .retry => "^+F12",
        };
    }
};

pub fn chooseShared(manager: win.HWND) !void {
    try ui.selectManagementScope(manager, 0);
}

pub fn countRows(manager: win.HWND, expected: win.LRESULT) !void {
    if ((try ui.message(try ui.control(manager, @intFromEnum(ManagementId.list)), windows.LVM_GETITEMCOUNT, 0, 0)) != expected)
        return error.UnexpectedManagementItems;
}

pub fn selectedRow(manager: win.HWND) !i32 {
    // ListView_GetNextItem returns int even when SendMessage has a 64-bit result.
    const result = try ui.message(try ui.control(manager, @intFromEnum(ManagementId.list)), windows.LVM_GETNEXTITEM, std.math.maxInt(win.WPARAM), windows.LVNI_SELECTED);
    return @truncate(result);
}

pub fn holdShortcutReadLock(path: []const u8) !sqlite.Connection {
    var reader = try sqlite.Connection.open(allocator, path, .read_only);
    errdefer reader.close();
    const journal = try reader.scalarText(allocator, "PRAGMA journal_mode", &.{});
    defer allocator.free(journal);
    if (!std.mem.eql(u8, journal, "delete")) return error.ShortcutCommitFixtureRequiresDeleteJournal;
    try reader.exec("BEGIN");
    // Reading the actual table acquires the SHARED lock for the whole transaction.
    if (try reader.scalarInt("SELECT COUNT(*) FROM shortcut_bindings", &.{}) != storage.action_count)
        return error.ShortcutCommitFixtureDidNotReadBindings;
    return reader;
}

pub fn proveShortcutCommitBlocked(path: []const u8, attempted_key: []const u8) !void {
    var probe = try sqlite.Connection.open(allocator, path, .read_write);
    defer probe.close();
    try probe.exec("PRAGMA busy_timeout=0");
    // A SHARED read transaction lets this writer acquire RESERVED and update.
    // Only the COMMIT's promotion to an exclusive lock must refuse it.
    try probe.exec("BEGIN IMMEDIATE");
    defer probe.rollback();
    try probe.run("UPDATE shortcut_bindings SET key=? WHERE action='palette' AND key IS NOT ?", &.{ .{ .text = attempted_key }, .{ .text = attempted_key } });
    if (try probe.scalarInt("SELECT changes()", &.{}) != 1) return error.ShortcutCommitProbeDidNotStageWrite;
    if (probe.exec("COMMIT")) |_| {
        return error.ShortcutCommitProbeUnexpectedlyCommitted;
    } else |failure| {
        if (failure != error.DatabaseLocked or probe.last_code & 0xff != 5) return failure;
    }
}

pub fn closeOk(dialog: win.HWND, pid: u32) !void {
    // Some Windows builds use IDCANCEL for the single OK button in a MessageBox.
    try ui.clickDialog(dialog, if (win.GetDlgItem(dialog, win.IDOK) != null) win.IDOK else win.IDCANCEL);
    try ui.waitClosed(dialog, pid);
}

pub fn modalText(scratch: std.mem.Allocator, dialog: win.HWND) ![]const u8 {
    var previous: win.HWND = null;
    while (win.FindWindowExW(dialog, previous, windows.wide("Static"), null)) |label| {
        previous = label;
        if ((try ui.message(label, win.WM_GETTEXTLENGTH, 0, 0)) > 0) return ui.readText(scratch, label);
    }
    return error.ProductModalTextMissing;
}

pub fn includes(value: []const u8, piece: []const u8) bool {
    return std.mem.indexOf(u8, value, piece) != null;
}

pub fn expectDigest(dir: std.fs.Dir, name: []const u8, expected: files.Digest) !void {
    if (!std.mem.eql(u8, &(try files.readDigest(dir, name)), &expected)) return error.FileContentsChanged;
}

pub fn waitForFile(dir: std.fs.Dir, name: []const u8) !void {
    const started = win.GetTickCount64();
    while (win.GetTickCount64() - started < step_timeout_ms) {
        if (dir.access(name, .{})) |_| return else |failure| {
            if (failure != error.FileNotFound) return failure;
        }
        std.Thread.sleep(20 * std.time.ns_per_ms);
    }
    return error.ExportNotPublished;
}

pub fn seedDatabase(path: []const u8, data: storage.Data) !void {
    var db = try storage.Store.open(allocator, path);
    defer db.close();
    try db.save(data);
}

pub fn expectDb(path: []const u8, expected: storage.Data) !void {
    var actual = try ui.readDatabase(path);
    defer actual.deinit();
    if (!expected.eql(actual.data)) return error.DatabaseValuesDiffer;
}

pub fn expectJson(path: []const u8, expected: storage.Data) !void {
    var actual = try storage.readJson(allocator, path);
    defer actual.deinit();
    if (!expected.eql(actual.data)) return error.JsonValuesDiffer;
}

pub fn newDirectory(parent: std.fs.Dir, name: []const u8) !std.fs.Dir {
    return files.createSubdir(parent, name);
}

pub fn join(scratch: std.mem.Allocator, directory: []const u8, name: []const u8) ![]const u8 {
    return std.fs.path.join(scratch, &.{ directory, name });
}

pub fn baseline() storage.Data {
    return .{
        .preferences = .{ .input_profile_id = "fixture-profile", .auto_mode = false, .reaction_count = 10, .reaction_interval_ms = 250 },
        .profiles = &.{.{
            .id = "fixture-profile",
            .name = "元の合成配信者",
            .channel = "/@fixtureOriginal",
            .items = &.{
                .{ .id = "profile-row", .name = "配信者別文章", .text = "配信者向け🙌", .slot = 2 },
                .{ .id = "profile-row-two", .name = "取込前に選ぶ行", .text = "別の配信者別文章", .slot = 1 },
            },
        }},
        .shared_items = &.{.{ .id = "legacy", .name = "元の共通弾幕", .text = "引用 \" と \\ と 👏", .slot = 1 }},
        .registrations = &.{.{
            .browser = "edge",
            .payload_json =
            \\{"tokens":[{"name":"👏","id":"one","class":"button","type":50000,"extra":1.2500},{"name":"b","id":"two","class":"button","type":50000},{"name":"c","id":"three","class":"button","type":50000},{"name":"d","id":"four","class":"button","type":50000},{"name":"e","id":"five","class":"button","type":50000}],"extension":"保持","browser":"edge"}
            ,
        }},
    };
}

pub fn replacement() storage.Data {
    var keys = storage.default_shortcut_keys;
    keys[@intFromEnum(storage.Action.reaction)] = "+^r";
    keys[@intFromEnum(storage.Action.profile2)] = "";
    return .{
        .preferences = .{ .input_profile_id = "fixture-profile", .auto_mode = true, .reaction_kind = 3, .reaction_count = 100, .reaction_interval_ms = 0, .shortcut_keys = keys },
        .profiles = &.{.{ .id = "fixture-profile", .name = "置換後の配信者", .channel = "/channel/replacement" }},
        .shared_items = &.{.{ .id = "replacement", .name = "置換用の共通弾幕", .text = "取り込んだ値🌙", .slot = 2 }},
    };
}
