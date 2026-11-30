const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const storage = @import("storage");
const process = @import("tool_support").process;
const files = @import("tool_support").files;
const harness = @import("harness.zig");

const fixed_zip_sha = @import("tool_support").manifest.legacy_080_zip_sha256;
const app_name = @import("tool_support").manifest.app_name;
const old_fixture = "rollback-fixture.ahk";
const changed_name = "更新後の弾幕🎉";
const changed_body = "更新後も残る本文📝";
const added_profile_name = "候補版で追加した配信者";
const limit_ms = 30000;
const allocator = windows.heap;

const Trial = struct { name: []const u8, result: process.Result };
const Entry = struct { path: []const u8, sha256: files.HexDigest, size: u64 };
const Report = struct {
    failure: ?[]const u8 = null,
    legacy_zip_sha256: ?files.HexDigest = null,
    legacy_ahk_sha256: ?files.HexDigest = null,
    candidate_sha256: ?files.HexDigest = null,
    original_data: ?[]const Entry = null,
    changed_data: ?[]const Entry = null,
    unchanged_data: ?[]const Entry = null,
    rolled_back_data: ?[]const Entry = null,
    candidate_ui_saved: bool = false,
    original_data_preserved: bool = false,
    changed_values_read_by_legacy: bool = false,
    unchanged_values_read_by_legacy: bool = false,
};

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const args = try std.process.argsAlloc(scratch);
    if (args.len != 5) {
        std.debug.print("chatpalette-rollback-test <0.8.0 ZIP> <AutoHotkey64.exe> <ChatPalette.exe> <新規の結果フォルダー>\n", .{});
        std.process.exit(2);
    }
    const cwd = std.fs.cwd();
    const legacy_zip = try cwd.realpathAlloc(scratch, args[1]);
    const ahk = try cwd.realpathAlloc(scratch, args[2]);
    const candidate = try cwd.realpathAlloc(scratch, args[3]);
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(ahk), "AutoHotkey64.exe") or
        !std.ascii.eqlIgnoreCase(std.fs.path.basename(candidate), app_name)) return error.UnexpectedExecutableName;
    try cwd.makeDir(args[4]);
    const output = try cwd.realpathAlloc(scratch, args[4]);
    var dest = try cwd.openDir(output, .{});
    defer dest.close();

    var report: Report = .{};
    var trials: std.ArrayList(Trial) = .empty;
    verify(scratch, legacy_zip, ahk, candidate, output, dest, &report, &trials) catch |failure| {
        report.failure = @errorName(failure);
    };
    try process.saveResult(allocator, output, .{
        .passed = report.failure == null,
        .scope = "0.8.0 recovery and update compatibility",
        .checks = report,
        .trials = trials.items,
    });
    if (report.failure) |failure| {
        std.debug.print("更新・切り戻し試験に失敗しました。{s}\n", .{failure});
        std.process.exit(1);
    }
    try std.fs.File.stdout().writeAll("更新・切り戻しの互換試験に合格しました。\n");
}

fn verify(scratch: std.mem.Allocator, legacy_zip: []const u8, ahk: []const u8, candidate: []const u8, output: []const u8, dest: std.fs.Dir, report: *Report, trials: *std.ArrayList(Trial)) !void {
    const zip_file = try files.openImmutable(scratch, legacy_zip);
    defer zip_file.close();
    report.legacy_zip_sha256 = files.hex(try files.fileDigest(zip_file));
    if (!std.mem.eql(u8, &report.legacy_zip_sha256.?, fixed_zip_sha)) return error.LegacyArchiveDigestMismatch;
    const ahk_file = try files.openImmutable(scratch, ahk);
    defer ahk_file.close();
    report.legacy_ahk_sha256 = files.hex(try files.fileDigest(ahk_file));
    const candidate_sealed = try files.SealedFile.open(scratch, candidate);
    defer candidate_sealed.close();
    report.candidate_sha256 = files.hex(candidate_sealed.digest);

    var logs = try makeDir(dest, "logs");
    defer logs.close();
    var original = try Folder.create(scratch, dest, output, "original");
    defer original.dir.close();
    try unpackLegacy(zip_file, original.dir);
    try assertAbsent(original.dir, "data");
    const before_path = try join(scratch, output, "legacy-before.json");
    try runLegacy(scratch, logs, trials, ahk, original, "01-legacy-seed", "seed", before_path);
    var before = try storage.readJson(scratch, before_path);
    defer before.deinit();
    try verifySeed(before.data);

    var changed = try Folder.create(scratch, dest, output, "changed");
    defer changed.dir.close();
    var unchanged = try Folder.create(scratch, dest, output, "unchanged");
    defer unchanged.dir.close();
    for ([_]Folder{ changed, unchanged }) |folder| {
        try candidate_sealed.copyVerifiedOr(folder.dir, app_name, error.ExecutablesDiffer);
    }
    var original_data = try original.dir.openDir("data", .{ .iterate = true, .no_follow = true });
    defer original_data.close();
    var changed_data = try makeDir(changed.dir, "data");
    defer changed_data.close();
    var unchanged_data = try makeDir(unchanged.dir, "data");
    defer unchanged_data.close();
    const orig_snap = try snapshotWithSettingsDb(scratch, original_data, changed_data);
    const unchanged_copy = try snapshotWithSettingsDb(scratch, original_data, unchanged_data);
    if (!harness.equalSnapshots(orig_snap, unchanged_copy) or
        !harness.equalSnapshots(orig_snap, try snapshotWithSettingsDb(scratch, changed_data, null)) or
        !harness.equalSnapshots(orig_snap, try snapshotWithSettingsDb(scratch, unchanged_data, null)))
        return error.DataCopyMismatch;
    report.original_data = try toReportEntries(scratch, orig_snap);

    const unchanged_exe = try join(scratch, unchanged.path, app_name);
    try run(scratch, logs, trials, "02-zig-unchanged", unchanged, &.{ unchanged_exe, "--smoke" });
    const unchanged_snap = try snapshotWithSettingsDb(scratch, unchanged_data, null);
    report.unchanged_data = try toReportEntries(scratch, unchanged_snap);
    if (!harness.equalSnapshots(orig_snap, unchanged_snap)) return error.UnchangedDataWasWritten;

    try driveCandidate(scratch, logs, trials, changed);
    const changed_snap = try snapshotWithSettingsDb(scratch, changed_data, null);
    report.changed_data = try toReportEntries(scratch, changed_snap);
    if (harness.equalSnapshots(orig_snap, changed_snap)) return error.CandidateDidNotSave;
    report.candidate_ui_saved = true;
    report.original_data_preserved = harness.equalSnapshots(orig_snap, try snapshotWithSettingsDb(scratch, original_data, null));
    if (!report.original_data_preserved) return error.OriginalDataWasWritten;

    // Open the exact directories written by the candidate with the unmodified legacy entry.
    try unpackLegacy(zip_file, changed.dir);
    try unpackLegacy(zip_file, unchanged.dir);
    for ([_]Folder{ changed, unchanged }, [_][]const u8{ "04-old-open-changed", "05-old-open-unchanged" }) |folder, name| {
        try run(scratch, logs, trials, name, folder, &.{ ahk, "/ErrorStdOut=UTF-8", try join(scratch, folder.path, "main.ahk"), "--smoke" });
    }
    const after_path = try join(scratch, output, "legacy-after-change.json");
    const still_path = try join(scratch, output, "legacy-after-no-change.json");
    try runLegacy(scratch, logs, trials, ahk, changed, "06-old-read-changed", "read", after_path);
    try runLegacy(scratch, logs, trials, ahk, unchanged, "07-old-read-unchanged", "read", still_path);
    var after = try storage.readJson(scratch, after_path);
    defer after.deinit();
    var still = try storage.readJson(scratch, still_path);
    defer still.deinit();
    try verifyChanged(before.data, after.data);
    report.changed_values_read_by_legacy = true;
    if (!before.data.eql(still.data)) return error.UnchangedValuesDiffer;
    report.unchanged_values_read_by_legacy = true;
    const rolled_back_snap = try snapshotWithSettingsDb(scratch, changed_data, null);
    report.rolled_back_data = try toReportEntries(scratch, rolled_back_snap);
    if (!harness.equalSnapshots(changed_snap, rolled_back_snap) or
        !harness.equalSnapshots(unchanged_snap, try snapshotWithSettingsDb(scratch, unchanged_data, null))) return error.LegacyReadChangedDatabase;
}

fn verifySeed(data: storage.Data) !void {
    const prefs = data.preferences;
    if (!equal(prefs.input_profile_id, "Caster") or prefs.auto_mode or prefs.reaction_kind != 1 or
        prefs.reaction_count != 10 or prefs.reaction_interval_ms != 250) return error.UnexpectedSeedPreferences;
    var keys = storage.default_shortcut_keys;
    keys[0] = "^+q";
    for (keys, prefs.shortcut_keys) |want, found| if (!equal(want, found)) return error.UnexpectedSeedKeys;
    if (data.profiles.len != 1 or data.shared_items.len != 2 or data.registrations.len != 1) return error.UnexpectedSeedCounts;
    const profile = data.profiles[0];
    if (!equal(profile.id, "Caster") or !equal(profile.name, "合成配信者") or !equal(profile.channel, "/@synthetic") or
        profile.items.len != 1 or !itemEqual(profile.items[0], "scoped", "配信者の弾幕", "既存の配信者本文👏", 2))
        return error.UnexpectedSeedProfile;
    if (!itemEqual(data.shared_items[0], "A", "変更前の名前", "変更前の本文🌐", 1) or
        !itemEqual(data.shared_items[1], "a", "無変更の弾幕", "そのまま残す本文🌙", 0)) return error.UnexpectedSeedItems;
    const registration = data.registrations[0];
    if (!equal(registration.browser, "edge") or std.mem.indexOf(u8, registration.payload_json, "\"extra\":1.2500") == null or
        std.mem.indexOf(u8, registration.payload_json, "\"synthetic\":true") == null) return error.UnexpectedSeedRegistration;
}

fn verifyChanged(before: storage.Data, after: storage.Data) !void {
    if (after.shared_items.len != 2 or after.profiles.len != 2) return error.UnexpectedEditedCounts;
    if (!itemEqual(after.shared_items[0], "A", changed_name, changed_body, 1)) return error.LegacyDidNotReadItemEdit;
    const added = after.profiles[1];
    if (added.id.len == 0 or equal(added.id, before.profiles[0].id) or !equal(added.name, added_profile_name) or
        added.items.len != 0 or added.channel.len != 0) return error.LegacyDidNotReadNewProfile;
    const keep = [_]storage.Item{ before.shared_items[0], after.shared_items[1] };
    var unchanged = after;
    unchanged.shared_items = &keep;
    unchanged.profiles = after.profiles[0..1];
    if (!before.eql(unchanged)) return error.LegacyDidNotPreserveExistingValues;
}

fn itemEqual(item: storage.Item, id: []const u8, name: []const u8, text: []const u8, slot: u8) bool {
    return equal(item.id, id) and equal(item.name, name) and equal(item.text, text) and item.slot == slot;
}

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn snapshotWithSettingsDb(scratch: std.mem.Allocator, origin: std.fs.Dir, copy: ?std.fs.Dir) ![]harness.DirEntry {
    const entries = harness.snapshotDirectory(scratch, origin, copy) catch |err|
        return if (err == error.UnexpectedBackupEntry) error.UnexpectedDataEntry else err;
    for (entries) |entry| if (equal(entry.path, "settings.db")) return entries;
    return error.SettingsDatabaseMissing;
}

fn toReportEntries(scratch: std.mem.Allocator, entries: []const harness.DirEntry) ![]const Entry {
    const out = try scratch.alloc(Entry, entries.len);
    for (entries, out) |entry, *dst| dst.* = .{
        .path = entry.path,
        .sha256 = files.hex(entry.digest),
        .size = entry.size,
    };
    return out;
}

const Folder = harness.TestFolder;

fn join(scratch: std.mem.Allocator, directory: []const u8, name: []const u8) ![]const u8 {
    return std.fs.path.join(scratch, &.{ directory, name });
}

const makeDir = files.createSubdir;

fn assertAbsent(dir: std.fs.Dir, name: []const u8) !void {
    if (!try files.isAbsent(dir, name)) return error.SyntheticDirectoryNotEmpty;
}

fn unpackLegacy(archive: std.fs.File, dest: std.fs.Dir) !void {
    try archive.seekTo(0);
    var scratch: [16 * 1024]u8 = undefined;
    var reader = archive.reader(&scratch);
    // The pinned Windows release archive contains backslashes in entry names.
    try std.zip.extract(dest, &reader, .{ .allow_backslashes = true });
    const version = try dest.readFileAlloc(allocator, "VERSION", 64);
    defer allocator.free(version);
    if (!equal(std.mem.trim(u8, version, " \t\r\n"), "0.8.0")) return error.UnexpectedLegacyVersion;
    try files.writeNew(dest, old_fixture, legacy_ahk);
}

fn runLegacy(scratch: std.mem.Allocator, logs: std.fs.Dir, trials: *std.ArrayList(Trial), ahk: []const u8, folder: Folder, name: []const u8, phase: []const u8, export_path: []const u8) !void {
    try run(scratch, logs, trials, name, folder, &.{ ahk, "/ErrorStdOut=UTF-8", try join(scratch, folder.path, old_fixture), phase, export_path });
}

fn run(scratch: std.mem.Allocator, logs: std.fs.Dir, trials: *std.ArrayList(Trial), name: []const u8, folder: Folder, argv: []const []const u8) !void {
    var log = try makeDir(logs, name);
    defer log.close();
    const result = try process.run(allocator, argv, folder.path, log, limit_ms);
    try trials.append(scratch, .{ .name = name, .result = result });
    if (!result.passed()) return error.ProcessTrialFailed;
}

fn driveCandidate(scratch: std.mem.Allocator, logs: std.fs.Dir, trials: *std.ArrayList(Trial), folder: Folder) !void {
    const name = "03-zig-editor";
    var log = try makeDir(logs, name);
    defer log.close();
    const exe = try join(scratch, folder.path, app_name);
    var trial = try harness.AppTrial.start(exe, folder.path, log);
    const edited = editCandidate(scratch, exe, folder.path);
    if (edited) |_| {} else |_| trial.abort();
    const finish_result = trial.finish();
    const result = finish_result catch |finish_err| {
        try edited;
        return finish_err;
    };
    try trials.append(scratch, .{ .name = name, .result = result });
    try edited;
    if (!result.passed()) return error.CandidateEditorExitFailed;
}

fn editCandidate(scratch: std.mem.Allocator, exe: []const u8, directory: []const u8) !void {
    const app = try harness.OwnedProduct.wait(scratch, directory, exe);
    defer _ = win.CloseHandle(app.handle);
    errdefer app.abort();

    const management = try harness.management(app.host, app.pid);
    try harness.selectManagementScope(management, 0);
    const details = try harness.openManagementEditor(app, management, 2, false);
    try harness.saveManagementItem(app, details, changed_name, changed_body);
    try harness.addManagementProfile(app, management, added_profile_name);

    try app.requestClose();
}

// This fixture runs only against the pinned AHK distribution. The Zig product,
// its build, and its release package do not use these legacy adapters.
const legacy_ahk =
    \\#Requires AutoHotkey v2.0
    \\#NoTrayIcon
    \\#SingleInstance Off
    \\#Include %A_ScriptDir%\src\app\app_modules.ahk
    \\
    \\try {
    \\    if A_Args.Length != 2
    \\        throw Error("Expected seed or read and an unused JSON path")
    \\    InitializeApplication(false)
    \\    if A_Args[1] == "seed" {
    \\        repository := OpenSettingsRepository(SettingsDatabasePath)
    \\        state := repository.Load()
    \\        if state.Profiles.Length || state.SharedDanmakuItems.Length
    \\            throw Error("Seed settings are not empty")
    \\        state.Profiles.Push({Id:"Caster",Name:"合成配信者",Channel:"/@synthetic",
    \\            Items:[{Id:"scoped",Name:"配信者の弾幕",Text:"既存の配信者本文👏",Slot:2}]})
    \\        state.SharedDanmakuItems.Push({Id:"A",Name:"変更前の名前",Text:"変更前の本文🌐",Slot:1})
    \\        state.SharedDanmakuItems.Push({Id:"a",Name:"無変更の弾幕",Text:"そのまま残す本文🌙",Slot:0})
    \\        state.InputProfileId := "Caster"
    \\        state.AutoMode := false
    \\        state.DefaultReactionCount := 10
    \\        state.DefaultReactionIntervalMs := 250
    \\        state.ShortcutKeys["palette"] := "^+q"
    \\        repository.SaveAll(state)
    \\        payload := '{"browser":"edge","tokens":[{"name":"👏","id":"one","class":"button","type":50000,"extra":1.2500},{"name":"a","id":"two","class":"button","type":50000},{"name":"b","id":"three","class":"button","type":50000},{"name":"c","id":"four","class":"button","type":50000},{"name":"d","id":"five","class":"button","type":50000}],"extra":{"synthetic":true}}'
    \\        SaveReactionRegistration(payload)
    \\    } else if A_Args[1] != "read"
    \\        throw Error("Invalid rollback fixture phase")
    \\    CloseSettingsStore()
    \\    WriteUserData(ReadStoredUserData(SettingsDatabasePath), A_Args[2])
    \\    FileAppend("PASS 0.8.0 " A_Args[1] " using application settings" Chr(10), "*", "UTF-8-RAW")
    \\    ExitApp(0)
    \\} catch as failure {
    \\    FileAppend("FAIL " failure.Message Chr(10) failure.Stack Chr(10), "**", "UTF-8-RAW")
    \\    ExitApp(1)
    \\}
;
