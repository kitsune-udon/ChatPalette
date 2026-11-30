const std = @import("std");
const store_mod = @import("store.zig");
const types = @import("types.zig");
const chunked_scope = @import("chunked_scope.zig");
const validator = @import("validator.zig");
const snapshot_mod = @import("snapshot.zig");
const sqlite = @import("sqlite.zig");
const exchange = @import("exchange.zig");
const registrations = @import("registration.zig");
const sync = @import("sync.zig");

const Store = store_mod.Store;
const Action = types.Action;
const Data = types.Data;
const Item = types.Item;
const Preferences = types.Preferences;
const Profile = types.Profile;
const Snapshot = snapshot_mod.Snapshot;
const LibraryHistory = store_mod.LibraryHistory;
const ItemCommand = store_mod.ItemCommand;
const readJson = store_mod.readJson;
const validate = validator.validate;
const normalizedTextScopes = sync.normalizedTextScopes;
const eql = std.mem.eql;

const model = struct {
    const max_file_bytes = types.max_file_bytes;
    const max_registration_bytes = types.max_registration_bytes;
    const max_registrations_bytes = types.max_registrations_bytes;
    const max_profiles = types.max_profiles;
    const max_items = types.max_items;
    const max_text_bytes = types.max_text_bytes;
    const ChunkedScope = chunked_scope.ChunkedScope;
    const ChunkedData = chunked_scope.ChunkedData;
    const validatedTextBytes = validator.validatedTextBytes;
};
test "DB5 opens, preserves exact ranks, handles swaps and detects independent updates" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var first = try Store.open(alloc, path);
    defer first.close();
    var defaults = try first.load(alloc);
    defer defaults.deinit();
    try std.testing.expect(defaults.data.preferences.auto_mode);
    try std.testing.expectEqual(@as(usize, 0), defaults.data.profiles.len);
    const a: Item = .{ .id = "A", .name = "多言語👏", .text = "full", .slot = 1 };
    const b: Item = .{ .id = "a", .name = "two", .text = "second", .slot = 2 };
    try first.saveLibrary(.{ .shared_items = &.{ a, b } });
    try first.db.exec("UPDATE items SET position=9007199254740993 WHERE id='A'; UPDATE items SET position=9007199254740994 WHERE id='a'");
    var prior = try first.load(alloc);
    defer prior.deinit();
    const changes = try first.db.scalarInt("SELECT total_changes()", &.{});
    try first.saveLibrary(prior.data);
    try std.testing.expectEqual(changes, try first.db.scalarInt("SELECT total_changes()", &.{}));
    try std.testing.expectEqual(@as(i64, 9007199254740993), try first.db.scalarInt("SELECT position FROM items WHERE id='A'", &.{}));

    var second = try Store.open(alloc, path);
    defer second.close();
    var baseline = try second.load(alloc);
    defer baseline.deinit();
    var updated = b;
    updated.slot = 0;
    try first.saveLibrary(.{ .profiles = &.{.{ .id = "P", .name = "配信者", .items = &.{updated} }}, .shared_items = &.{a} });
    try std.testing.expectError(error.DatabaseChanged, second.saveLibrary(baseline.data));
    var published = try first.load(alloc);
    defer published.deinit();
    try std.testing.expectEqualStrings("a", published.data.profiles[0].items[0].id);
    try std.testing.expectEqualStrings("多言語👏", published.data.shared_items[0].name);
}

test "direct mutations use minimal writes, preserve exact ranks, and respect external changes and triggers" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var store = try Store.openForTest(alloc, path);
    defer store.close();

    var values = [_]Item{
        .{ .id = "A", .name = "one", .text = "first", .slot = 1 },
        .{ .id = "B", .name = "two", .text = "second", .slot = 2 },
    };
    const desired: Data = .{ .shared_items = &values };
    try store.saveLibrary(desired);

    try store.db.exec(
        "UPDATE items SET position=9007199254740993 WHERE id='A';" ++
            "UPDATE items SET position=9007199254740994 WHERE id='B'",
    );
    var snap = try store.load(alloc);
    defer snap.deinit();
    var hist = LibraryHistory.init(alloc);
    defer hist.deinit();

    // Adjacent swap uses 3 SQL writes and preserves exact 53-bit ranks.
    const before_swap = try store.db.scalarInt("SELECT total_changes()", &.{});
    _ = try hist.item(&store, &snap, "", .{ .up = "B" });
    try std.testing.expectEqual(before_swap + 3, try store.db.scalarInt("SELECT total_changes()", &.{}));
    try std.testing.expectEqual(@as(i64, 9007199254740993), try store.db.scalarInt("SELECT position FROM items WHERE id='B'", &.{}));
    try std.testing.expectEqual(@as(i64, 9007199254740994), try store.db.scalarInt("SELECT position FROM items WHERE id='A'", &.{}));

    // Slot reassignment swaps slots via direct mutation (4 SQL writes).
    const before_assign = try store.db.scalarInt("SELECT total_changes()", &.{});
    try std.testing.expect(try hist.assign(&store, &snap, "", "B", "A"));
    try std.testing.expectEqual(before_assign + 4, try store.db.scalarInt("SELECT total_changes()", &.{}));

    // Append and delete each use 1 SQL write.
    const before_add = try store.db.scalarInt("SELECT total_changes()", &.{});
    const added_id = (try hist.item(&store, &snap, "", .{ .add = .{ .name = "three", .text = "third" } })).?;
    const added_copy = try alloc.dupe(u8, added_id);
    defer alloc.free(added_copy);
    try std.testing.expectEqual(before_add + 1, try store.db.scalarInt("SELECT total_changes()", &.{}));
    const before_del = try store.db.scalarInt("SELECT total_changes()", &.{});
    _ = try hist.item(&store, &snap, "", .{ .delete = added_copy });
    try std.testing.expectEqual(before_del + 1, try store.db.scalarInt("SELECT total_changes()", &.{}));

    // Profile rename uses 1 SQL write.
    const prof_id = (try hist.profile(&store, &snap, .{ .add = .{ .name = "P1", .channel = "/@p1" } })).?;
    const prof_copy = try alloc.dupe(u8, prof_id);
    defer alloc.free(prof_copy);
    const before_rename = try store.db.scalarInt("SELECT total_changes()", &.{});
    _ = try hist.profile(&store, &snap, .{ .rename = .{ .id = prof_copy, .name = "P1-new" } });
    try std.testing.expectEqual(before_rename + 1, try store.db.scalarInt("SELECT total_changes()", &.{}));

    // Temp triggers disable direct mutations cleanly and are still enforced.
    try store.db.exec("CREATE TEMP TRIGGER reject_cached_scope BEFORE INSERT ON main.scopes BEGIN SELECT RAISE(ABORT,'injected'); END");
    try std.testing.expectError(error.ConstraintViolation, hist.profile(&store, &snap, .{ .rename = .{ .id = prof_copy, .name = "P1-trigger" } }));
    try store.db.exec("DROP TRIGGER reject_cached_scope; PRAGMA busy_timeout=0");
    var refreshed = try store.load(alloc);
    defer refreshed.deinit();

    var separate = try sqlite.Connection.open(alloc, path, .read_write);
    defer separate.close();
    try separate.exec("BEGIN");
    _ = try separate.scalarInt("SELECT COUNT(*) FROM items", &.{});
    try std.testing.expectError(error.DatabaseLocked, store.saveLibrary(refreshed.data));
    try separate.exec("ROLLBACK");
    try separate.exec("UPDATE items SET body='other connection' WHERE id='A'");
    try std.testing.expectError(error.DatabaseChanged, store.saveLibrary(refreshed.data));
    var external = try store.load(alloc);
    defer external.deinit();
    try std.testing.expectEqualStrings("other connection", external.data.shared_items[1].text);
    try store.saveLibrary(refreshed.data);
    var restored = try store.load(alloc);
    defer restored.deinit();
    try std.testing.expect(Data.eql(refreshed.data, restored.data));
}

const sample_registration =
    \\{"browser":"edge","tokens":[{"name":"👏","id":"one","class":"button","type":50000,"extra":1.2500},{"name":"a","id":"two","class":"button","type":50000},{"name":"b","id":"three","class":"button","type":50000},{"name":"c","id":"four","class":"button","type":50000},{"name":"d","id":"five","class":"button","type":50000}],"extra":{"flag":true}}
;

test "JSON2 backup and replacement preserve selected profile, ranks, and registration extension fields" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const db_path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(db_path);
    const exported = try std.fs.path.join(alloc, &.{ parent, "export.json" });
    defer alloc.free(exported);
    const backup = try std.fs.path.join(alloc, &.{ parent, "before.json" });
    defer alloc.free(backup);
    var store = try Store.open(alloc, db_path);
    defer store.close();
    const old: Data = .{
        .preferences = .{ .input_profile_id = "Caster", .auto_mode = false, .reaction_interval_ms = 250 },
        .profiles = &.{.{
            .id = "Caster",
            .name = "配信者",
            .channel = "/@名前",
            .items = &.{.{ .id = "Id", .name = "表示", .text = "👏", .slot = 2 }},
        }},
        .shared_items = &.{.{ .id = "id", .name = "共通", .text = "😀", .slot = 1 }},
    };
    try store.save(old);
    try store.saveRegistration(sample_registration);
    const worker = try store.loadRegistrationSnapshot(alloc);
    defer alloc.free(worker);
    try std.testing.expect(std.mem.indexOf(u8, worker, "\"extra\":1.2500") != null);
    var before = try store.load(alloc);
    defer before.deinit();
    try store.exportJson(exported);
    try std.testing.expectError(error.PathAlreadyExists, store.exportJson(exported));
    var roundtrip = try readJson(alloc, exported);
    defer roundtrip.deinit();
    try std.testing.expect(Data.eql(before.data, roundtrip.data));
    const missing_parent = try std.fs.path.join(alloc, &.{ parent, "missing", "before.json" });
    defer alloc.free(missing_parent);
    try std.testing.expectError(error.FileNotFound, store.replaceFromBackup(.{}, missing_parent));
    var preserved = try store.load(alloc);
    defer preserved.deinit();
    try std.testing.expect(Data.eql(before.data, preserved.data));

    var other = try sqlite.Connection.open(alloc, db_path, .read_write);
    defer other.close();
    const conflict = try std.fs.path.join(alloc, &.{ parent, "conflict.json" });
    defer alloc.free(conflict);
    try other.exec("UPDATE preferences SET reaction_count=10");
    try std.testing.expectError(error.DatabaseChanged, store.replaceFromBackup(.{}, conflict));
    try std.testing.expectError(error.FileNotFound, directory.dir.access("conflict.json", .{}));
    var externally_changed = try store.load(alloc);
    defer externally_changed.deinit();
    var expected = before.data;
    expected.preferences.reaction_count = 10;
    try std.testing.expect(Data.eql(expected, externally_changed.data));

    try other.exec("UPDATE preferences SET reaction_count=1");
    try other.exec("CREATE TRIGGER fail_import BEFORE INSERT ON items BEGIN SELECT RAISE(ABORT, 'fixture import failure'); END");
    var with_trigger = try store.load(alloc);
    defer with_trigger.deinit();
    try std.testing.expect(Data.eql(before.data, with_trigger.data));
    const failed = try std.fs.path.join(alloc, &.{ parent, "before-failed-import.json" });
    defer alloc.free(failed);
    const incoming: Data = .{ .shared_items = &.{.{ .id = "new", .name = "New", .text = "Replacement" }} };
    try std.testing.expectError(error.ConstraintViolation, store.replaceFromBackup(incoming, failed));
    var failure_backup = try readJson(alloc, failed);
    defer failure_backup.deinit();
    try std.testing.expect(Data.eql(before.data, failure_backup.data));
    var after_failure = try store.load(alloc);
    defer after_failure.deinit();
    try std.testing.expect(Data.eql(before.data, after_failure.data));
    try other.exec("DROP TRIGGER fail_import");
    var after_trigger = try store.load(alloc);
    defer after_trigger.deinit();
    try std.testing.expect(Data.eql(before.data, after_trigger.data));

    _ = try store.replaceFromBackup(.{}, backup);
    var empty = try store.load(alloc);
    defer empty.deinit();
    try std.testing.expect(Data.eql(.{}, empty.data));
    var restore = try readJson(alloc, backup);
    defer restore.deinit();
    try store.save(restore.data);
    var restored = try store.load(alloc);
    defer restored.deinit();
    try std.testing.expect(Data.eql(before.data, restored.data));
}

test "DB5 and JSON2 preserve shortcut spelling and distinguish an empty binding from a missing action" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const db_path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(db_path);
    const json_path = try std.fs.path.join(alloc, &.{ parent, "keys.json" });
    defer alloc.free(json_path);

    var store = try Store.openForTest(alloc, db_path);
    defer store.close();
    var prefs: Preferences = .{};
    prefs.shortcut_keys[@intFromEnum(Action.profile1)] = "";
    prefs.shortcut_keys[@intFromEnum(Action.chat_focus)] = "!^f12";
    prefs.shortcut_keys[@intFromEnum(Action.stop)] = "eSC";
    try store.savePreferences(prefs);
    var readback = try store.load(alloc);
    defer readback.deinit();
    try std.testing.expect(Data.eql(.{ .preferences = prefs }, readback.data));

    try store.exportJson(json_path);
    var exchanged = try readJson(alloc, json_path);
    defer exchanged.deinit();
    try std.testing.expect(Data.eql(readback.data, exchanged.data));
    const encoded = try directory.dir.readFileAlloc(alloc, "keys.json", 4096);
    defer alloc.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"profile1\":\"\",") != null);
    const missing = try std.mem.replaceOwned(u8, alloc, encoded, "\"profile1\":\"\",", "");
    defer alloc.free(missing);
    try directory.dir.writeFile(.{ .sub_path = "keys.json", .data = missing });
    try std.testing.expectError(error.InvalidShortcut, readJson(alloc, json_path));

    try store.db.exec("DELETE FROM shortcut_bindings WHERE action='profile1'");
    try std.testing.expectError(error.RequiredShortcut, store.load(alloc));
}

test "DB5 rejects malformed persisted data without rewriting the database" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const baseline: Data = .{ .shared_items = &.{.{ .id = "integrity-item", .name = "kept", .text = "important" }} };
    const corruptions = [_][:0]const u8{
        "DELETE FROM preferences",
        "DELETE FROM scopes WHERE id='@shared'",
        "DELETE FROM shortcut_bindings WHERE action='chat_focus'",
        "UPDATE shortcut_bindings SET action='CHAT_FOCUS' WHERE action='chat_focus'",
        "INSERT INTO shortcut_bindings VALUES('CHAT_FOCUS','^!f')",
        "DELETE FROM shortcut_bindings WHERE action='reaction'",
        "UPDATE preferences SET reaction_count=7",
        "UPDATE preferences SET reaction_kind=1.5",
        "UPDATE preferences SET reaction_count=10.5",
        "UPDATE preferences SET reaction_interval=200.5",
        "UPDATE scopes SET position=0.5",
        "UPDATE items SET position=1024.5",
        "UPDATE preferences SET reaction_interval=-0.5",
        "UPDATE preferences SET reaction_kind='0x1'",
        "UPDATE items SET position='0x10000000000000400'",
        "UPDATE items SET position=1e30",
        "UPDATE preferences SET reaction_kind=CAST('1' AS BLOB)",
        "UPDATE items SET position=CAST('1024' AS BLOB)",
        "UPDATE items SET body=char(10)",
        "UPDATE items SET id=''",
        "UPDATE items SET body='prefix'||char(0)||'suffix'",
        "UPDATE items SET body=char(0)||'suffix'",
        "UPDATE items SET body='prefix'||char(0)",
        "UPDATE items SET id=id||char(0)||'other'",
    };
    for (corruptions, 0..) |sql, index| {
        const name = try std.fmt.allocPrint(alloc, "corrupt-{d}.db", .{index});
        defer alloc.free(name);
        const path = try std.fs.path.join(alloc, &.{ parent, name });
        defer alloc.free(path);
        {
            var writer = try Store.open(alloc, path);
            defer writer.close();
            try writer.save(baseline);
            try writer.db.exec("PRAGMA foreign_keys=OFF; PRAGMA ignore_check_constraints=ON");
            try writer.db.exec(sql);
        }
        const before = try directory.dir.readFileAlloc(alloc, name, model.max_file_bytes);
        defer alloc.free(before);
        {
            var reader = try Store.open(alloc, path);
            defer reader.close();
            if (reader.load(alloc)) |result| {
                var accepted = result;
                accepted.deinit();
                std.debug.print("Unexpectedly loaded DB5 after {s}\n", .{sql});
                return error.MalformedDatabaseAccepted;
            } else |_| {}
        }
        const after = try directory.dir.readFileAlloc(alloc, name, model.max_file_bytes);
        defer alloc.free(after);
        if (!eql(u8, before, after)) {
            std.debug.print("DB5 bytes changed on rejection after {s}\n", .{sql});
            return error.RejectedDatabaseChanged;
        }
    }
}

test "DB5 schema rejects invalid writes and preserves the prior data" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var store = try Store.open(alloc, path);
    defer store.close();
    const baseline: Data = .{ .shared_items = &.{.{ .id = "constraint-item", .name = "kept", .text = "important" }} };
    try store.save(baseline);
    const writes = try store.db.scalarInt("SELECT total_changes()", &.{});

    for ([_][:0]const u8{
        "UPDATE items SET id=''",
        "UPDATE scopes SET id=''",
        "UPDATE scopes SET name='unexpected' WHERE id='@shared'",
        "UPDATE scopes SET channel='unexpected' WHERE id='@shared'",
        "UPDATE scopes SET position=1 WHERE id='@shared'",
        "UPDATE scopes SET position=0.5",
        "UPDATE items SET position=1.5",
        "UPDATE items SET slot=1.5",
        "UPDATE preferences SET active_scope='@shared'",
        "UPDATE preferences SET auto_mode=0.5",
        "UPDATE preferences SET reaction_kind=1.5",
        "UPDATE preferences SET reaction_kind=0",
        "UPDATE preferences SET reaction_count=0",
        "UPDATE preferences SET reaction_count=10.5",
        "UPDATE preferences SET reaction_interval=-1",
        "UPDATE preferences SET reaction_interval=200.5",
        "UPDATE preferences SET reaction_kind=CAST('1' AS BLOB)",
    }) |sql| {
        errdefer std.debug.print("Unexpected result for DB5 constraint: {s}\n", .{sql});
        try std.testing.expectError(error.ConstraintViolation, store.db.exec(sql));
        try std.testing.expectEqual(writes, try store.db.scalarInt("SELECT total_changes()", &.{}));
        var verified = try store.load(alloc);
        defer verified.deinit();
        try std.testing.expect(Data.eql(baseline, verified.data));
        try store.db.checkIntegrity();
    }
}

test "DB5 failed reload leaves the validated revision and cannot overwrite a later row" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var store = try Store.open(alloc, path);
    defer store.close();
    try store.save(.{ .shared_items = &.{
        .{ .id = "first", .name = "First", .text = "before" },
        .{ .id = "last", .name = "Last", .text = "old" },
    } });
    var baseline = try store.load(alloc);
    defer baseline.deinit();
    const old_version = store.tx.data_version;

    var writer = try sqlite.Connection.open(alloc, path, .read_write);
    defer writer.close();
    try writer.exec("UPDATE items SET body='prefix'||char(0)||'suffix' WHERE id='last'");
    try std.testing.expectError(error.InvalidDatabase, store.load(alloc));
    try std.testing.expectEqual(old_version, store.tx.data_version);
    try std.testing.expectEqualStrings("old", baseline.data.shared_items[1].text);
    try std.testing.expectError(error.DatabaseChanged, store.saveLibrary(baseline.data));
    const kept = try writer.scalarText(alloc, "SELECT hex(body) FROM items WHERE id='last'", &.{});
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("70726566697800737566666978", kept);

    try writer.exec("UPDATE items SET body='repaired' WHERE id='last'");
    var repaired = try store.load(alloc);
    defer repaired.deinit();
    try std.testing.expectEqualStrings("before", repaired.data.shared_items[0].text);
    try std.testing.expectEqualStrings("repaired", repaired.data.shared_items[1].text);
    try store.saveLibrary(repaired.data);
    try store.db.checkIntegrity();
}

test "JSON2 rejects invalid scope, duplicate names, unexpected keys, and malformed Unicode" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "import.json" });
    defer alloc.free(path);
    const json = try exchange.write(alloc, .{ .shared_items = &.{.{ .id = "a", .name = "あ", .text = "hello" }} });
    defer alloc.free(json);
    const cases = [_]struct { needle: []const u8, replacement: []const u8 }{
        .{ .needle = "\"version\":2", .replacement = "\"Version\":2,\"version\":2" },
        .{ .needle = "\"version\":2", .replacement = "\"version\":1" },
        .{ .needle = "\"version\":2", .replacement = "\"version\":2.0" },
        .{ .needle = "\"version\":2", .replacement = "\"version\":2,\"extra\":1" },
        .{ .needle = "\"inputProfileId\":\"\"", .replacement = "\"inputProfileId\":\"missing\"" },
        .{ .needle = "\"slot\":0", .replacement = "\"slot\":3" },
        .{ .needle = "hello", .replacement = "\\u0000" },
        .{ .needle = "hello", .replacement = "\\udc00" },
        .{ .needle = "hello", .replacement = "\xf0\x80\x80\x80" },
    };
    for (cases) |case| {
        const variant = try std.mem.replaceOwned(u8, alloc, json, case.needle, case.replacement);
        defer alloc.free(variant);
        try directory.dir.writeFile(.{ .sub_path = "import.json", .data = variant });
        if (readJson(alloc, path)) |result| {
            var accepted = result;
            accepted.deinit();
            return error.IllegalJsonWasAccepted;
        } else |_| {}
    }
    const bom = try std.fmt.allocPrint(alloc, "\xef\xbb\xbf{s}", .{json});
    defer alloc.free(bom);
    try directory.dir.writeFile(.{ .sub_path = "import.json", .data = bom });
    var accepted = try readJson(alloc, path);
    defer accepted.deinit();
    try std.testing.expectEqualStrings("あ", accepted.data.shared_items[0].name);
}

test "text saves and undo use one row and reject stale snapshots on the same connection" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var store = try Store.openForTest(alloc, path);
    defer store.close();
    try store.save(.{ .shared_items = &.{
        .{ .id = "first", .name = "First", .text = "最初の本文", .slot = 1 },
        .{ .id = "second", .name = "Second", .text = "original" },
    } });
    try store.db.exec("UPDATE items SET position=47 WHERE id='first'");

    var first = try store.load(alloc);
    defer first.deinit();
    var stale = try store.load(alloc);
    defer stale.deinit();
    var first_history = LibraryHistory.init(alloc);
    defer first_history.deinit();
    var other_history = LibraryHistory.init(alloc);
    defer other_history.deinit();
    const edit_first: ItemCommand = .{ .edit = .{ .id = "first", .values = .{ .name = "一番", .text = "変更後👏", .slot = 1 } } };
    const edit_second: ItemCommand = .{ .edit = .{ .id = "second", .values = .{ .name = "Second", .text = "new value" } } };
    const start_writes = try store.db.scalarInt("SELECT total_changes()", &.{});
    _ = try first_history.item(&store, &first, "", edit_first);
    try std.testing.expectEqual(start_writes + 1, first.library_origin.?.revision.writes);
    try std.testing.expectEqual(try model.validatedTextBytes(alloc, first.data), first.library_origin.?.text_bytes);
    try std.testing.expectError(error.DatabaseChanged, other_history.item(&store, &stale, "", edit_second));
    try std.testing.expectEqual(@as(usize, 0), other_history.length);
    try std.testing.expectEqualStrings("original", stale.data.shared_items[1].text);

    try std.testing.expect(try first_history.undo(&store, &first));
    try std.testing.expectEqual(start_writes + 2, first.library_origin.?.revision.writes);
    try std.testing.expectEqualStrings("最初の本文", first.data.shared_items[0].text);
    try std.testing.expectEqual(@as(i64, 47), try store.db.scalarInt("SELECT position FROM items WHERE id='first'", &.{}));

    _ = try first_history.item(&store, &first, "", edit_first);
    var other = try store.load(alloc);
    defer other.deinit();
    _ = try other_history.item(&store, &other, "", edit_second);
    try std.testing.expectError(error.DatabaseChanged, first_history.undo(&store, &first));
    try std.testing.expectEqual(@as(usize, 1), first_history.length);
    try std.testing.expectError(error.DatabaseChanged, first_history.item(&store, &first, "", .{ .delete = "first" }));
    var readback = try store.load(alloc);
    defer readback.deinit();
    try std.testing.expect(Data.eql(other.data, readback.data));

    readback.data.preferences.auto_mode = false;
    try store.savePreferences(readback.data.preferences);
    _ = try first_history.item(&store, &readback, "", .{ .edit = .{ .id = "first", .values = .{ .name = "First", .text = "after settings", .slot = 1 } } });
    var after_settings = try store.load(alloc);
    defer after_settings.deinit();
    try std.testing.expect(Data.eql(readback.data, after_settings.data));

    // A structural save must carry the same revision protection. A snapshot
    // without a stamp must also be compared to the database before saving.
    _ = try first_history.item(&store, &readback, "", .{ .add = .{ .name = "Third", .text = "added" } });
    try std.testing.expect(readback.library_origin != null);
    var unstamped = try Snapshot.clone(alloc, readback.data);
    defer unstamped.deinit();
    var after_add = try store.load(alloc);
    defer after_add.deinit();
    _ = try other_history.item(&store, &after_add, "", .{ .edit = .{ .id = "second", .values = .{ .name = "Second", .text = "later edit" } } });
    try std.testing.expectError(error.DatabaseChanged, first_history.item(&store, &readback, "", edit_first));
    try std.testing.expectError(error.DatabaseChanged, first_history.item(&store, &unstamped, "", edit_first));
    var final = try store.load(alloc);
    defer final.deinit();
    try std.testing.expect(Data.eql(after_add.data, final.data));
}

test "library edits preserve identity and original slot owners through undo" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var store = try Store.openForTest(alloc, path);
    defer store.close();
    var current = try store.load(alloc);
    defer current.deinit();
    var history = LibraryHistory.init(alloc);
    defer history.deinit();

    const new_profile = (try history.profile(&store, &current, .{ .add = .{ .name = " 作成 ", .channel = "/@creator" } })).?;
    const profile = try alloc.dupe(u8, new_profile);
    defer alloc.free(profile);
    try std.testing.expectEqualStrings("作成", current.data.findProfile(profile).?.name);
    try std.testing.expectEqualStrings("作成", history.latest().?.target.?);
    try std.testing.expectEqual(.add, history.latest().?.operation.profile);
    const first_id = (try history.item(&store, &current, "", .{ .add = .{ .name = " First ", .text = "👏", .slot = 1 } })).?;
    const first = try alloc.dupe(u8, first_id);
    defer alloc.free(first);
    const second_id = (try history.item(&store, &current, "", .{ .add = .{ .name = "Second", .text = "short", .slot = 1 } })).?;
    const second = try alloc.dupe(u8, second_id);
    defer alloc.free(second);
    try std.testing.expectEqual(@as(u8, 0), current.data.shared_items[0].slot);
    try std.testing.expectEqual(@as(u8, 1), current.data.shared_items[1].slot);
    _ = try history.item(&store, &current, "", .{ .edit = .{ .id = first, .values = .{ .name = "First", .text = " changed ", .slot = 2 } } });
    try std.testing.expect(try history.assign(&store, &current, "", first, second));
    try std.testing.expect(history.latest().?.target == null and history.latest().?.operation == .assignment);
    try std.testing.expectEqual(@as(u8, 1), current.data.shared_items[0].slot);
    try std.testing.expectEqual(@as(u8, 2), current.data.shared_items[1].slot);
    _ = try history.item(&store, &current, "", .{ .up = second });
    try std.testing.expectEqualStrings(second, current.data.shared_items[0].id);
    _ = try history.item(&store, &current, "", .{ .down = second });
    const duplicated = (try history.item(&store, &current, "", .{ .duplicate = first })).?;
    try std.testing.expect(!eql(u8, first, duplicated));
    try std.testing.expectEqualStrings("First（コピー）", current.data.shared_items[1].name);
    _ = try history.item(&store, &current, "", .{ .delete = duplicated });
    _ = try history.item(&store, &current, "", .{ .move = .{ .id = first, .destination = profile } });
    try std.testing.expectEqual(@as(u8, 0), current.data.findProfile(profile).?.items[0].slot);
    _ = try history.profile(&store, &current, .{ .rename = .{ .id = profile, .name = "Changed" } });
    _ = try history.profile(&store, &current, .{ .unbind = profile });
    _ = try history.profile(&store, &current, .{ .bind = .{ .id = profile, .channel = "/@new" } });
    _ = try history.profile(&store, &current, .{ .delete = profile });
    try std.testing.expectEqual(@as(usize, 0), current.data.profiles.len);
    try std.testing.expectEqualStrings("Changed", history.latest().?.target.?);
    try std.testing.expectEqual(.delete, history.latest().?.operation.profile);

    try std.testing.expect(try history.undo(&store, &current));
    try std.testing.expectEqual(.bind, history.latest().?.operation.profile);
    try std.testing.expectEqualStrings(first, current.data.profiles[0].items[0].id);
    try std.testing.expectEqualStrings("/@new", current.data.profiles[0].channel);
    for (0..4) |_| try std.testing.expect(try history.undo(&store, &current));
    try std.testing.expectEqualStrings("作成", current.data.profiles[0].name);
    try std.testing.expectEqualStrings(first, current.data.shared_items[0].id);
    try std.testing.expectEqual(@as(u8, 1), current.data.shared_items[0].slot);
    var readback = try store.load(alloc);
    defer readback.deinit();
    try std.testing.expect(Data.eql(current.data, readback.data));
    while (try history.undo(&store, &current)) {}
    try std.testing.expect(Data.eql(.{}, current.data));
}

test "library keeps only 30 successful edits and preserves undo when save fails" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var store = try Store.openForTest(alloc, path);
    defer store.close();
    var current = try store.load(alloc);
    defer current.deinit();
    var history = LibraryHistory.init(alloc);
    defer history.deinit();
    const id = (try history.item(&store, &current, "", .{ .add = .{ .name = "name", .text = "first" } })).?;
    const saved_id = try alloc.dupe(u8, id);
    defer alloc.free(saved_id);
    for (0..31) |count| {
        var buffer: [24]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "Text {d}", .{count});
        _ = try history.item(&store, &current, "", .{ .edit = .{ .id = saved_id, .values = .{ .name = "name", .text = text } } });
    }
    try std.testing.expectEqual(@as(usize, 30), history.length);
    var writer = try Store.openForTest(alloc, path);
    defer writer.close();
    var other = try writer.load(alloc);
    defer other.deinit();
    var preferences = other.data.preferences;
    preferences.auto_mode = false;
    try writer.savePreferences(preferences);
    try std.testing.expectError(error.DatabaseChanged, history.undo(&store, &current));
    try std.testing.expectEqualStrings("Text 30", current.data.shared_items[0].text);
    try std.testing.expectEqual(@as(usize, 30), history.length);
}

test "a version committed only to WAL is refused without rewriting existing files" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var store = try Store.open(alloc, path);
    store.close();
    var keeper = try sqlite.Connection.open(alloc, path, .read_write);
    defer keeper.close();
    try keeper.exec("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; PRAGMA user_version=4");
    const db_before = try directory.dir.readFileAlloc(alloc, "settings.db", model.max_file_bytes);
    defer alloc.free(db_before);
    const wal_before = try directory.dir.readFileAlloc(alloc, "settings.db-wal", model.max_file_bytes);
    defer alloc.free(wal_before);
    try std.testing.expectError(error.UnsupportedDatabaseVersion, Store.open(alloc, path));
    const db_after = try directory.dir.readFileAlloc(alloc, "settings.db", model.max_file_bytes);
    defer alloc.free(db_after);
    const wal_after = try directory.dir.readFileAlloc(alloc, "settings.db-wal", model.max_file_bytes);
    defer alloc.free(wal_after);
    try std.testing.expectEqualSlices(u8, db_before, db_after);
    try std.testing.expectEqualSlices(u8, wal_before, wal_after);
}

test "storage bounds leave the committed DB intact on a failed write" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var store = try Store.open(alloc, path);
    defer store.close();
    var empty = try store.load(alloc);
    defer empty.deinit();
    const pages = try store.db.scalarInt("PRAGMA page_count", &.{});
    const limit = try std.fmt.allocPrintSentinel(alloc, "PRAGMA max_page_count={d}", .{pages + 1}, 0);
    defer alloc.free(limit);
    try std.testing.expectEqual(pages + 1, try store.db.scalarInt(limit, &.{}));
    const text = try alloc.alloc(u8, 1_024 * 1_024);
    defer alloc.free(text);
    @memset(text, 'x');
    const too_large: Data = .{ .shared_items = &.{.{ .id = "id", .name = "name", .text = text }} };
    try std.testing.expectError(error.DatabaseFull, store.saveLibrary(too_large));
    var after = try store.load(alloc);
    defer after.deinit();
    try std.testing.expect(Data.eql(empty.data, after.data));
}

test "registration limits count the trailing NUL and reject an oversized combined snapshot" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var store = try Store.openForTest(alloc, path);
    defer store.close();
    const template = sample_registration[0 .. sample_registration.len - 1] ++ ",\"padding\":\"";
    const target_size = model.max_registration_bytes - 1;
    const padding = try alloc.alloc(u8, target_size - template.len - 2);
    defer alloc.free(padding);
    @memset(padding, 'x');
    const exact = try std.fmt.allocPrint(alloc, "{s}{s}\"}}", .{ template, padding });
    defer alloc.free(exact);
    try std.testing.expectEqual(@as(usize, target_size), exact.len);
    try store.saveRegistration(exact);
    const second = try std.mem.replaceOwned(u8, alloc, exact, "\"edge\"", "\"test\"");
    defer alloc.free(second);
    try store.saveRegistration(second);
    const third_over = try std.mem.replaceOwned(u8, alloc, exact, "\"edge\"", "\"fire\"");
    defer alloc.free(third_over);
    const third_size = model.max_registrations_bytes - 2 * target_size;
    const third = try std.fmt.allocPrint(alloc, "{s}\"}}", .{third_over[0 .. third_size - 2]});
    defer alloc.free(third);
    try store.saveRegistration(third);
    const combined = try store.db.scalarInt(
        "SELECT SUM(length(CAST(json_set(payload,'$.browser',browser) AS BLOB))) FROM reaction_registrations",
        &.{},
    );
    try std.testing.expectEqual(@as(i64, model.max_registrations_bytes), combined);
    const extra_byte = try std.fmt.allocPrint(alloc, "{s}x\"}}", .{third_over[0 .. third_size - 2]});
    defer alloc.free(extra_byte);
    try std.testing.expectError(error.RegistrationsTooLarge, store.saveRegistration(extra_byte));
    const over = try std.fmt.allocPrint(alloc, "{s} ", .{exact});
    defer alloc.free(over);
    try std.testing.expectError(error.RegistrationTooLarge, store.saveRegistration(over));
    var data = try store.load(alloc);
    defer data.deinit();
    try std.testing.expectEqual(@as(usize, 3), data.data.registrations.len);
}

test "data limits allow exact profile and item counts and use UTF-16 bytes for Japanese and emoji" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const owned = arena.allocator();
    const profiles = try owned.alloc(Profile, model.max_profiles + 1);
    for (profiles, 0..) |*profile, i| profile.* = .{
        .id = try std.fmt.allocPrint(owned, "profile-{d}", .{i}),
        .name = "配信者",
    };
    const items = try owned.alloc(Item, model.max_items + 1);
    for (items, 0..) |*item, i| item.* = .{
        .id = try std.fmt.allocPrint(owned, "item-{d}", .{i}),
        .name = "弾幕",
        .text = "👏",
    };
    try validate(alloc, .{ .profiles = profiles[0..model.max_profiles], .shared_items = items[0..model.max_items] });
    try std.testing.expectError(error.TooManyProfiles, validate(alloc, .{ .profiles = profiles }));
    try std.testing.expectError(error.TooManyItems, validate(alloc, .{ .shared_items = items }));

    const text = try owned.alloc(u8, model.max_text_bytes);
    for (0..text.len / 4) |i| @memcpy(text[i * 4 ..][0..4], "👏");
    const max_text: Item = .{ .id = "i", .name = "一二", .text = text[0 .. text.len - 4] };
    try validate(alloc, .{ .shared_items = &.{max_text} });
    var longer = max_text;
    longer.text = text;
    try std.testing.expectError(error.TotalTextTooLong, validate(alloc, .{ .shared_items = &.{longer} }));
}

test "DB5 and JSON2 accept 128 MiB files and reject the first excess byte" {
    const alloc = std.testing.allocator;
    // Verify the production constant and live PRAGMA max_page_count are wired to the exact 128 MiB limit.
    try std.testing.expectEqual(@as(usize, 128 * 1024 * 1024), model.max_file_bytes);

    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    {
        const prod_db = try std.fs.path.join(alloc, &.{ parent, "prod-limit.db" });
        defer alloc.free(prod_db);
        var prod = try Store.open(alloc, prod_db);
        defer prod.close();
        var snap = try prod.load(alloc);
        defer snap.deinit();
        const page_size = try prod.db.scalarInt("PRAGMA page_size", &.{});
        const prod_limit = @divExact(@as(i64, @intCast(model.max_file_bytes)), page_size);
        try std.testing.expectEqual(prod_limit, try prod.db.scalarInt("PRAGMA max_page_count", &.{}));
    }

    // Exercise the exact `limit` acceptance and `limit + 1` rejection boundary using a compact 128 KiB limit
    // instead of writing 256 MiB to disk on every test invocation.
    const test_limit: u64 = 128 * 1024;
    const database_path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(database_path);
    {
        var store = try Store.openWithLimitForTest(alloc, database_path, test_limit);
        defer store.close();
        var snapshot = try store.load(alloc);
        defer snapshot.deinit();
        const page_size = try store.db.scalarInt("PRAGMA page_size", &.{});
        const limit: i64 = @intCast(@divExact(test_limit, @as(u64, @intCast(page_size))));
        try std.testing.expectEqual(limit, try store.db.scalarInt("PRAGMA max_page_count", &.{}));
        try store.db.exec("CREATE TABLE capacity_test(value BLOB)");
        try store.db.exec("BEGIN IMMEDIATE");
        errdefer store.db.rollback();
        var append = try store.db.prepare("INSERT INTO capacity_test VALUES(zeroblob(480))");
        defer append.close();
        var count: i64 = 0;
        for (0..2_000) |_| {
            try append.run(&.{});
            count = try store.db.scalarInt("PRAGMA page_count", &.{});
            if (count == limit) break;
        }
        try std.testing.expectEqual(limit, count);
        try store.db.exec("COMMIT");
    }
    try std.testing.expectEqual(test_limit, (try directory.dir.statFile("settings.db")).size);
    {
        var reopened = try Store.openWithLimitForTest(alloc, database_path, test_limit);
        defer reopened.close();
        var settings = try reopened.load(alloc);
        defer settings.deinit();
        try std.testing.expect(Data.eql(.{}, settings.data));
        try reopened.db.checkIntegrity();
    }
    {
        const file = try directory.dir.openFile("settings.db", .{ .mode = .write_only });
        defer file.close();
        try file.setEndPos(test_limit + 1);
    }
    try std.testing.expectError(error.DatabaseTooLarge, Store.openWithLimitForTest(alloc, database_path, test_limit));
    try std.testing.expectEqual(test_limit + 1, (try directory.dir.statFile("settings.db")).size);

    const document = try exchange.write(alloc, .{});
    defer alloc.free(document);
    const json_path = try std.fs.path.join(alloc, &.{ parent, "large.json" });
    defer alloc.free(json_path);
    {
        const file = try directory.dir.createFile("large.json", .{});
        defer file.close();
        try file.writeAll(document);
        const spaces: [16 * 1024]u8 = @splat(' ');
        var remaining: usize = @intCast(test_limit - document.len);
        while (remaining != 0) {
            const length = @min(remaining, spaces.len);
            try file.writeAll(spaces[0..length]);
            remaining -= length;
        }
    }
    try std.testing.expectEqual(test_limit, (try directory.dir.statFile("large.json")).size);
    var parsed = try exchange.readFileWithLimit(alloc, json_path, test_limit);
    defer parsed.deinit();
    try std.testing.expect(Data.eql(.{}, parsed.data));
    {
        const file = try directory.dir.openFile("large.json", .{ .mode = .write_only });
        defer file.close();
        try file.seekFromEnd(0);
        try file.writeAll(" ");
    }
    try std.testing.expectError(error.InvalidJsonSize, exchange.readFileWithLimit(alloc, json_path, test_limit));
}

test "savePreferences active_scope change invalidates stale library snapshots and saveRegistration rejects invalid UTF-8" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var store = try Store.openForTest(alloc, path);
    defer store.close();
    try store.save(.{
        .profiles = &.{.{ .id = "p1", .name = "配信者1" }},
        .shared_items = &.{.{ .id = "i1", .name = "弾幕1", .text = "本文1" }},
    });
    var stale = try store.load(alloc);
    defer stale.deinit();
    var lease = try stale.retainLibrary();
    defer lease.release();
    try std.testing.expect(lease.matches(&stale));

    // Changing active_scope via savePreferences must invalidate stale snapshots.
    var prefs = stale.data.preferences;
    prefs.input_profile_id = "p1";
    try store.savePreferences(prefs);
    var history = LibraryHistory.init(alloc);
    defer history.deinit();
    try std.testing.expectError(
        error.DatabaseChanged,
        history.item(&store, &stale, "", .{ .edit = .{ .id = "i1", .values = .{ .name = "変更", .text = "更新" } } }),
    );

    // Reloading succeeds, updates Snapshot.version so old lease no longer matches, and direct add/duplicate/delete/undo work.
    var fresh = try store.load(alloc);
    defer fresh.deinit();
    try std.testing.expect(!lease.matches(&fresh));
    const added_profile = (try history.profile(&store, &fresh, .{ .add = .{ .name = "配信者2" } })).?;
    try std.testing.expect(fresh.library_origin != null);
    try std.testing.expect(try history.undo(&store, &fresh));
    try std.testing.expect(fresh.data.findProfile(added_profile) == null);
    const dup_id = (try history.item(&store, &fresh, "", .{ .duplicate = "i1" })).?;
    try std.testing.expectEqual(@as(usize, 2), fresh.data.shared_items.len);
    _ = try history.item(&store, &fresh, "", .{ .delete = "i1" });
    try std.testing.expectEqual(@as(usize, 1), fresh.data.shared_items.len);
    try std.testing.expectEqualStrings(dup_id, fresh.data.shared_items[0].id);
    try std.testing.expect(try history.undo(&store, &fresh));
    try std.testing.expectEqual(@as(usize, 2), fresh.data.shared_items.len);
    try std.testing.expectEqualStrings("i1", fresh.data.shared_items[0].id);

    // Invalid UTF-8 registration is rejected before SQLite write, and clears prior SQLite failure codes.
    try std.testing.expectError(error.InvalidEncoding, store.saveRegistration("{\"browser\":\"edge\",\"tokens\":[],\"bad\":\"\xff\"}"));
    try std.testing.expectEqual(@as(c_int, 0), store.failureCodes().original);
}

test "saveLibraryDelta direct mutations match full validation for reserved profile id and duplicate ids" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var store = try Store.openForTest(alloc, path);
    defer store.close();
    try store.save(.{
        .profiles = &.{.{ .id = "p1", .name = "配信者1" }},
        .shared_items = &.{.{ .id = "i1", .name = "弾幕1", .text = "本文1" }},
    });
    var snap = try store.load(alloc);
    defer snap.deinit();

    // Case-insensitive reserved scope "@SHARED" must be rejected as InvalidProfileId on direct add_profile.
    const reserved_profiles = [_]Profile{
        snap.data.profiles[0],
        .{ .id = "@SHARED", .name = "不正" },
    };
    var reserved_after = snap.data;
    reserved_after.profiles = &reserved_profiles;
    try std.testing.expectError(
        error.InvalidProfileId,
        store.executeLibraryDeltaForTest(&snap, model.ChunkedData.fromData(reserved_after), .add_profile),
    );

    // Duplicate profile ID must return InvalidProfileId (matching model.validate) instead of DuplicateProfileId.
    const dup_profiles = [_]Profile{
        snap.data.profiles[0],
        .{ .id = "p1", .name = "重複" },
    };
    var dup_profile_after = snap.data;
    dup_profile_after.profiles = &dup_profiles;
    try std.testing.expectError(
        error.InvalidProfileId,
        store.executeLibraryDeltaForTest(&snap, model.ChunkedData.fromData(dup_profile_after), .add_profile),
    );

    // Duplicate item ID across scopes must return InvalidItemId without hitting SQLite constraint failure.
    const p1_dup_items = [_]Item{
        .{ .id = "i1", .name = "重複弾幕", .text = "本文" },
    };
    const profiles_with_dup_item = [_]Profile{
        .{ .id = "p1", .name = "配信者1", .items = &p1_dup_items },
    };
    var dup_item_after = snap.data;
    dup_item_after.profiles = &profiles_with_dup_item;
    try std.testing.expectError(
        error.InvalidItemId,
        store.executeLibraryDeltaForTest(&snap, model.ChunkedData.fromData(dup_item_after), .{ .insert_item = .{ .scope = "p1" } }),
    );
    try std.testing.expectEqual(@as(c_int, 0), store.failureCodes().original);
}

test "direct edit_with_slot, move_item, and lease-backed profile delete undo use minimal writes" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(path);
    var store = try Store.openForTest(alloc, path);
    defer store.close();
    try store.save(.{
        .profiles = &.{.{ .id = "p1", .name = "配信者1", .items = &.{.{ .id = "pi1", .name = "専用", .text = "専用本文" }} }},
        .shared_items = &.{
            .{ .id = "i1", .name = "弾幕1", .text = "本文1", .slot = 1 },
            .{ .id = "i2", .name = "弾幕2", .text = "本文2", .slot = 0 },
        },
    });
    var snap = try store.load(alloc);
    defer snap.deinit();
    var history = LibraryHistory.init(alloc);
    defer history.deinit();

    // edit_with_slot stealing slot 1 from i1 -> 2 SQL writes (clear i1 slot + update i2)
    const before_edit = try store.db.scalarInt("SELECT total_changes()", &.{});
    _ = try history.item(&store, &snap, "", .{ .edit = .{ .id = "i2", .values = .{ .name = "弾幕2改", .text = "本文2改", .slot = 1 } } });
    try std.testing.expectEqual(@as(i64, 2), (try store.db.scalarInt("SELECT total_changes()", &.{})) - before_edit);
    try std.testing.expectEqual(@as(u8, 0), snap.data.shared_items[0].slot);
    try std.testing.expectEqual(@as(u8, 1), snap.data.shared_items[1].slot);

    // Undo of slot-stealing edit runs via DirectMutation (2 SQL writes: update i2 + restore i1 slot 1)
    const before_edit_undo = try store.db.scalarInt("SELECT total_changes()", &.{});
    try std.testing.expect(try history.undo(&store, &snap));
    try std.testing.expectEqual(@as(i64, 2), (try store.db.scalarInt("SELECT total_changes()", &.{})) - before_edit_undo);
    try std.testing.expectEqual(@as(u8, 1), snap.data.shared_items[0].slot);
    try std.testing.expectEqual(@as(u8, 0), snap.data.shared_items[1].slot);

    // Slot-stealing add + undo both run via DirectMutation (2 SQL writes each)
    const before_slot_add = try store.db.scalarInt("SELECT total_changes()", &.{});
    _ = try history.item(&store, &snap, "", .{ .add = .{ .name = "奪取追加", .text = "本文3", .slot = 1 } });
    try std.testing.expectEqual(@as(i64, 2), (try store.db.scalarInt("SELECT total_changes()", &.{})) - before_slot_add);
    try std.testing.expectEqual(@as(u8, 0), snap.data.shared_items[0].slot);
    try std.testing.expectEqual(@as(u8, 1), snap.data.shared_items[2].slot);

    const before_slot_add_undo = try store.db.scalarInt("SELECT total_changes()", &.{});
    try std.testing.expect(try history.undo(&store, &snap));
    try std.testing.expectEqual(@as(i64, 2), (try store.db.scalarInt("SELECT total_changes()", &.{})) - before_slot_add_undo);
    try std.testing.expectEqual(@as(usize, 2), snap.data.shared_items.len);
    try std.testing.expectEqual(@as(u8, 1), snap.data.shared_items[0].slot);

    // Re-apply edit_with_slot before move_item test
    _ = try history.item(&store, &snap, "", .{ .edit = .{ .id = "i2", .values = .{ .name = "弾幕2改", .text = "本文2改", .slot = 1 } } });

    // move_item from shared to p1 -> 1 SQL write, slot cleared to 0
    const before_move = try store.db.scalarInt("SELECT total_changes()", &.{});
    _ = try history.item(&store, &snap, "", .{ .move = .{ .id = "i2", .destination = "p1" } });
    try std.testing.expectEqual(@as(i64, 1), (try store.db.scalarInt("SELECT total_changes()", &.{})) - before_move);
    try std.testing.expectEqual(@as(usize, 1), snap.data.shared_items.len);
    try std.testing.expectEqual(@as(usize, 2), snap.data.profiles[0].items.len);
    try std.testing.expectEqual(@as(u8, 0), snap.data.profiles[0].items[1].slot);

    // Delete non-empty profile + undo via zero-copy LibraryLease
    _ = try history.profile(&store, &snap, .{ .delete = "p1" });
    try std.testing.expectEqual(@as(usize, 0), snap.data.profiles.len);
    try std.testing.expect(try history.undo(&store, &snap));
    try std.testing.expectEqual(@as(usize, 1), snap.data.profiles.len);
    try std.testing.expectEqual(@as(usize, 2), snap.data.profiles[0].items.len);
    try std.testing.expectEqualStrings("pi1", snap.data.profiles[0].items[0].id);
    try std.testing.expectEqualStrings("i2", snap.data.profiles[0].items[1].id);
}

test "saveRegistration canonicalizes JSON escapes while preserving numeric formatting across export and backup" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const db_path = try std.fs.path.join(alloc, &.{ parent, "settings.db" });
    defer alloc.free(db_path);
    const export_path = try std.fs.path.join(alloc, &.{ parent, "export.json" });
    defer alloc.free(export_path);
    const backup_path = try std.fs.path.join(alloc, &.{ parent, "backup.json" });
    defer alloc.free(backup_path);
    const legacy_export_path = try std.fs.path.join(alloc, &.{ parent, "legacy_export.json" });
    defer alloc.free(legacy_export_path);

    var store = try Store.openForTest(alloc, db_path);
    defer store.close();

    const escaped_payload =
        \\{"browser":"brave","extra":1.2500,"tokens":[
        \\{"name":"A\/B","id":"\u00411","class":"cls\/1","type":50000},
        \\{"name":"2","id":"","class":"","type":50000},
        \\{"name":"3","id":"","class":"","type":50000},
        \\{"name":"4","id":"","class":"","type":50000},
        \\{"name":"5","id":"","class":"","type":50000}]}
    ;
    try store.saveRegistration(escaped_payload);
    try store.exportJson(export_path);

    var exported = try readJson(alloc, export_path);
    defer exported.deinit();
    try std.testing.expectEqual(@as(usize, 1), exported.data.registrations.len);
    try std.testing.expect(std.mem.indexOf(u8, exported.data.registrations[0].payload_json, "\"extra\":1.2500") != null);
    try std.testing.expect(std.mem.indexOf(u8, exported.data.registrations[0].payload_json, "\"A/B\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, exported.data.registrations[0].payload_json, "\"A1\"") != null);

    _ = try store.replaceFromBackup(exported.data, backup_path);

    // Pre-existing legacy DB row with unnormalized escapes must also verify cleanly on export.
    try store.db.run(
        "UPDATE reaction_registrations SET payload=? WHERE browser='brave'",
        &.{.{ .text =
            \\{"extra":1.2500,"tokens":[{"name":"A\/B","id":"\u00411","class":"cls\/1","type":50000},{"name":"2","id":"","class":"","type":50000},{"name":"3","id":"","class":"","type":50000},{"name":"4","id":"","class":"","type":50000},{"name":"5","id":"","class":"","type":50000}]}
        }},
    );
    try store.exportJson(legacy_export_path);
}

test "savePreferencesForSnapshot keeps owning snapshot on direct-mutation fast path while invalidating stale snapshots" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const parent = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(parent);
    const db_path = try std.fs.path.join(alloc, &.{ parent, "prefs_origin.db" });
    defer alloc.free(db_path);

    var store = try Store.openForTest(alloc, db_path);
    defer store.close();
    try store.save(.{
        .profiles = &.{.{ .id = "p1", .name = "配信者1" }},
        .shared_items = &.{.{ .id = "i1", .name = "弾幕1", .text = "本文1" }},
    });
    var current = try store.load(alloc);
    defer current.deinit();
    var stale = try store.load(alloc);
    defer stale.deinit();

    var next_prefs = current.data.preferences;
    next_prefs.input_profile_id = "p1";
    try store.savePreferencesForSnapshot(&current, next_prefs);
    current.data.preferences.input_profile_id = "p1";

    // The owning snapshot's origin advanced, so direct edit_text still executes in 1 write.
    var history = LibraryHistory.init(alloc);
    defer history.deinit();
    const before_edit = try store.db.scalarInt("SELECT total_changes()", &.{});
    _ = try history.item(&store, &current, "", .{ .edit = .{ .id = "i1", .values = .{ .name = "弾幕1改", .text = "本文1改", .slot = 0 } } });
    try std.testing.expectEqual(@as(i64, 1), (try store.db.scalarInt("SELECT total_changes()", &.{})) - before_edit);

    // The stale snapshot still detects the mismatch.
    try std.testing.expectError(error.DatabaseChanged, store.executeLibraryDeltaForTest(&stale, stale.chunkedData(), null));
}

test "early validation failures clear stale SQLite failure codes on all Store entry points" {
    const alloc = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);
    const db_path = try std.fs.path.join(alloc, &.{ root, "clear-failure.db" });
    defer alloc.free(db_path);
    var store = try Store.openForTest(alloc, db_path);
    defer store.close();
    var snap = try store.load(alloc);
    defer snap.deinit();

    // D10-6: executeLibraryDelta must clear stale last_code even on connection-id mismatch.
    store.db.last_code = 19;
    var foreign = try Snapshot.clone(alloc, snap.data);
    defer foreign.deinit();
    foreign.library_origin = .{ .connection = store.connection_id +% 1, .revision = snap.library_origin.?.revision, .text_bytes = 0 };
    try std.testing.expectError(error.DatabaseChanged, store.executeLibraryDeltaForTest(&foreign, model.ChunkedData.fromData(snap.data), null));
    try std.testing.expectEqual(@as(c_int, 0), store.failureCodes().original);

    // D10-6: replaceFromBackup must clear stale last_code even when validateData fails before writing.
    store.db.last_code = 19;
    var bad_data = snap.data;
    bad_data.preferences.reaction_count = 0;
    const backup_path = try std.fs.path.join(alloc, &.{ root, "unused-backup.json" });
    defer alloc.free(backup_path);
    try std.testing.expectError(error.InvalidPreferences, store.replaceFromBackup(bad_data, backup_path));
    try std.testing.expectEqual(@as(c_int, 0), store.failureCodes().original);

    // D10-6: hasReactionRegistration must clear stale last_code even if checkSize fails.
    const missing_path = try std.fs.path.join(alloc, &.{ root, "missing.db" });
    defer alloc.free(missing_path);
    const saved_path = store.path;
    store.path = missing_path;
    defer store.path = saved_path;
    store.db.last_code = 19;
    try std.testing.expectError(error.FileNotFound, store.hasReactionRegistration("brave"));
    try std.testing.expectEqual(@as(c_int, 0), store.failureCodes().original);
}

test "assign_slots rejects duplicate slots before SQLite, readSnapshot uses binary collation, and registration.read rejects duplicates" {
    const alloc = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);

    // D11-5: Direct assign_slots must return DuplicateSlot with last_code == 0 even when colliding with an unchanged row.
    const slot_db = try std.fs.path.join(alloc, &.{ root, "slots.db" });
    defer alloc.free(slot_db);
    var store = try Store.openForTest(alloc, slot_db);
    defer store.close();
    try store.save(.{
        .shared_items = &.{
            .{ .id = "a", .name = "A", .text = "ta", .slot = 1 },
            .{ .id = "b", .name = "B", .text = "tb", .slot = 0 },
        },
    });
    var before = try store.load(alloc);
    defer before.deinit();
    var bad_items = [_]Item{ before.data.shared_items[0], before.data.shared_items[1] };
    bad_items[1].slot = 1;
    try std.testing.expectError(error.DuplicateSlot, store.executeLibraryDeltaForTest(&before, model.ChunkedData.fromData(.{ .preferences = before.data.preferences, .shared_items = &bad_items }), .{ .assign_slots = .{ .scope = "" } }));
    try std.testing.expectEqual(@as(c_int, 0), store.failureCodes().original);

    // D11-4: Non-binary collation on items.scope_id must not silently drop interleaved items.
    const collate_db = try std.fs.path.join(alloc, &.{ root, "collate.db" });
    defer alloc.free(collate_db);
    {
        var cstore = try Store.open(alloc, collate_db);
        defer cstore.close();
        try cstore.save(.{
            .profiles = &.{
                .{ .id = "A", .name = "Upper" },
                .{ .id = "a", .name = "Lower" },
            },
        });
        try cstore.db.exec(
            \\PRAGMA foreign_keys=OFF;
            \\DROP TABLE items;
            \\CREATE TABLE items(id TEXT PRIMARY KEY NOT NULL, scope_id TEXT COLLATE NOCASE NOT NULL, position INTEGER NOT NULL, name TEXT NOT NULL, body TEXT NOT NULL, slot INTEGER);
            \\INSERT INTO items VALUES('i1','A',1,'N1','B1',NULL),('i2','a',2,'N2','B2',NULL),('i3','A',3,'N3','B3',NULL);
            \\PRAGMA foreign_keys=ON;
        );
    }
    var reopened = try Store.open(alloc, collate_db);
    defer reopened.close();
    var loaded = try reopened.load(alloc);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), loaded.data.profiles[0].items.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.data.profiles[1].items.len);

    // D11-6: Duplicate browser rows in a non-PK reaction_registrations table must be rejected.
    const dup_reg_db = try std.fs.path.join(alloc, &.{ root, "dup-reg.db" });
    defer alloc.free(dup_reg_db);
    {
        var rstore = try Store.open(alloc, dup_reg_db);
        defer rstore.close();
        try rstore.save(.{});
        const sample_payload = "{\"tokens\":[{\"name\":\"A\",\"id\":\"a\",\"class\":\"\",\"type\":50000},{\"name\":\"B\",\"id\":\"b\",\"class\":\"\",\"type\":50000},{\"name\":\"C\",\"id\":\"c\",\"class\":\"\",\"type\":50000},{\"name\":\"D\",\"id\":\"d\",\"class\":\"\",\"type\":50000},{\"name\":\"E\",\"id\":\"e\",\"class\":\"\",\"type\":50000}]}";
        try rstore.db.exec(
            \\DROP TABLE reaction_registrations;
            \\CREATE TABLE reaction_registrations(browser TEXT NOT NULL, payload TEXT NOT NULL);
        );
        try rstore.db.run("INSERT INTO reaction_registrations VALUES('brave', ?)", &.{.{ .text = sample_payload }});
        try rstore.db.run("INSERT INTO reaction_registrations VALUES('brave', ?)", &.{.{ .text = sample_payload }});
    }
    var dup_reopened = try Store.open(alloc, dup_reg_db);
    defer dup_reopened.close();
    try std.testing.expectError(error.DuplicateRegistration, dup_reopened.load(alloc));
}

test "DirectMutation handles move undo with slot restore and non-trailing empty profile delete" {
    const alloc = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "direct-e14.db" });
    defer alloc.free(path);

    var store = try Store.openForTest(alloc, path);
    defer store.close();
    try store.save(.{
        .shared_items = &.{
            .{ .id = "s1", .name = "共通1", .text = "a", .slot = 1 },
            .{ .id = "s2", .name = "共通2", .text = "b", .slot = 2 },
            .{ .id = "s3", .name = "共通3", .text = "c", .slot = 0 },
        },
        .profiles = &.{
            .{ .id = "p1", .name = "空配信者1" },
            .{ .id = "p2", .name = "配信者2", .items = &.{.{ .id = "i1", .name = "固有1", .text = "x", .slot = 1 }} },
            .{ .id = "p3", .name = "配信者3" },
        },
    });
    var snap = try store.load(alloc);
    defer snap.deinit();
    var hist = LibraryHistory.init(alloc);
    defer hist.deinit();

    // Move s2 (slot 2, middle index 1) to p2, then undo via DirectMutation (restoring index 1 and slot 2).
    const writes_before_move = try store.db.scalarInt("SELECT total_changes()", &.{});
    _ = try hist.item(&store, &snap, "", .{ .move = .{ .id = "s2", .destination = "p2" } });
    const writes_after_move = try store.db.scalarInt("SELECT total_changes()", &.{});
    try std.testing.expectEqual(@as(i64, 1), writes_after_move - writes_before_move);
    try std.testing.expectEqual(@as(usize, 2), snap.data.profiles[1].items.len);
    try std.testing.expectEqual(@as(u8, 0), snap.data.profiles[1].items[1].slot);

    try std.testing.expect(try hist.undo(&store, &snap));
    const writes_after_undo = try store.db.scalarInt("SELECT total_changes()", &.{});
    try std.testing.expectEqual(@as(i64, 1), writes_after_undo - writes_after_move);
    try std.testing.expectEqual(@as(usize, 3), snap.data.shared_items.len);
    try std.testing.expectEqualStrings("s2", snap.data.shared_items[1].id);
    try std.testing.expectEqual(@as(u8, 2), snap.data.shared_items[1].slot);

    // Delete non-trailing empty profile p1 (index 0) via DirectMutation (1 DELETE + 2 position shifts = 3 writes).
    _ = try hist.profile(&store, &snap, .{ .delete = "p1" });
    const writes_after_del = try store.db.scalarInt("SELECT total_changes()", &.{});
    try std.testing.expectEqual(@as(i64, 3), writes_after_del - writes_after_undo);
    try std.testing.expectEqual(@as(usize, 2), snap.data.profiles.len);
    try std.testing.expectEqualStrings("p2", snap.data.profiles[0].id);
    try std.testing.expectEqualStrings("p3", snap.data.profiles[1].id);

    // Verify persisted DB matches in-memory snapshot and positions remain normalized (0, 1, 2).
    var reloaded = try store.load(alloc);
    defer reloaded.deinit();
    try std.testing.expect(Data.libraryEql(snap.data, reloaded.data));
    try std.testing.expect(try normalizedTextScopes(&store.db, ""));
}

test "S15-1 and S15-2: triggered DB5 detects DatabaseChanged and extreme i64 positions fall back without panic" {
    const alloc = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);

    // S15-1: Trigger modifying items during savePreferencesForSnapshot must trigger DatabaseChanged on next library edit.
    const trig_path = try std.fs.path.join(alloc, &.{ root, "trigger.db" });
    defer alloc.free(trig_path);
    var tstore = try Store.openForTest(alloc, trig_path);
    defer tstore.close();
    try tstore.save(.{
        .shared_items = &.{.{ .id = "item-1", .name = "N1", .text = "before" }},
    });
    try tstore.db.exec("CREATE TRIGGER trig_pref AFTER UPDATE ON preferences BEGIN UPDATE items SET body='trigger-edited' WHERE id='item-1'; END;");
    var tsnap = try tstore.load(alloc);
    defer tsnap.deinit();
    var next_prefs = tsnap.data.preferences;
    next_prefs.auto_mode = !next_prefs.auto_mode;
    try tstore.savePreferencesForSnapshot(&tsnap, next_prefs);
    var thist = LibraryHistory.init(alloc);
    defer thist.deinit();
    try std.testing.expectError(error.DatabaseChanged, thist.item(&tstore, &tsnap, "", .{
        .edit = .{ .id = "item-1", .values = .{ .name = "N1", .text = "overwrite" } },
    }));

    // S15-2: Adjacent extreme maxInt(i64) positions must fall back to full writer without i64 overflow.
    const pos_path = try std.fs.path.join(alloc, &.{ root, "extreme-pos.db" });
    defer alloc.free(pos_path);
    var pstore = try Store.openForTest(alloc, pos_path);
    defer pstore.close();
    try pstore.save(.{
        .shared_items = &.{
            .{ .id = "a1", .name = "A1", .text = "1" },
            .{ .id = "a2", .name = "A2", .text = "2" },
            .{ .id = "a3", .name = "A3", .text = "3" },
        },
    });
    try pstore.db.run("UPDATE items SET position=? WHERE id='a2'", &.{.{ .int = std.math.maxInt(i64) - 1 }});
    try pstore.db.run("UPDATE items SET position=? WHERE id='a3'", &.{.{ .int = std.math.maxInt(i64) }});
    var psnap = try pstore.load(alloc);
    defer psnap.deinit();
    var phist = LibraryHistory.init(alloc);
    defer phist.deinit();
    // Duplicate a2 -> DirectMutation.insert_item between maxInt(i64)-1 and maxInt(i64),
    // which safely falls back to the full writer and renumbers positions.
    _ = try phist.item(&pstore, &psnap, "", .{ .duplicate = "a2" });
    var preloaded = try pstore.load(alloc);
    defer preloaded.deinit();
    try std.testing.expectEqual(@as(usize, 4), preloaded.data.shared_items.len);
    try std.testing.expectEqualStrings("a2", preloaded.data.shared_items[1].id);
    try std.testing.expectEqualStrings("a3", preloaded.data.shared_items[3].id);
}

test "bulk position staging reverses both even and odd scopes preserving slots and post-commit failure leaves snapshot untouched" {
    const alloc = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "bulk-stage.db" });
    defer alloc.free(path);

    var store = try Store.openForTest(alloc, path);
    defer store.close();

    // Odd count (135 items >= 64 chunked update threshold) with slots 1 and 2, verifying middle unchanged item + slots survive chunked bulk staging.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const owned = arena.allocator();
    const count: usize = 135;
    const items = try owned.alloc(Item, count);
    for (items, 0..) |*it, i| {
        it.* = .{
            .id = try std.fmt.allocPrint(owned, "item-{d:0>3}", .{i}),
            .name = try std.fmt.allocPrint(owned, "N{d}", .{i}),
            .text = try std.fmt.allocPrint(owned, "Body {d}", .{i}),
            .slot = if (i == 0) 1 else if (i == count - 1) 2 else 0,
        };
    }
    try store.saveLibrary(.{ .shared_items = items });
    std.mem.reverse(Item, items);
    try store.saveLibrary(.{ .shared_items = items });

    var loaded = try store.load(alloc);
    defer loaded.deinit();
    try std.testing.expectEqual(count, loaded.data.shared_items.len);
    try std.testing.expectEqualStrings("item-134", loaded.data.shared_items[0].id);
    try std.testing.expectEqual(@as(u8, 2), loaded.data.shared_items[0].slot);
    try std.testing.expectEqualStrings("item-067", loaded.data.shared_items[67].id);
    try std.testing.expectEqualStrings("item-000", loaded.data.shared_items[134].id);
    try std.testing.expectEqual(@as(u8, 1), loaded.data.shared_items[134].slot);

    // Failed publish must not seal/mutate `loaded.retained` or allocate undo history.
    try std.testing.expect(loaded.retained == null);
    var hist = LibraryHistory.init(alloc);
    defer hist.deinit();
    try std.testing.expectError(error.InvalidText, hist.item(&store, &loaded, "", .{ .add = .{ .name = "   ", .text = "ok" } }));
    try std.testing.expect(loaded.retained == null);
    try std.testing.expectEqual(@as(usize, 0), hist.length);
}

test "R23 P0: COLLATE NOCASE bulk staging preserves sibling scopes, 2KB registration keys export cleanly, and real DELETE+EXTRA Store.open verifies direct mutations" {
    const alloc = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);

    // 1. COLLATE NOCASE DB5 with "A" (20 items reversed -> bulk stage) and "a" (unchanged).
    const nocase_items_path = try std.fs.path.join(alloc, &.{ root, "nocase-items.db" });
    defer alloc.free(nocase_items_path);
    {
        var db = try Store.openForTest(alloc, nocase_items_path);
        defer db.close();
        try db.save(.{
            .profiles = &.{
                .{ .id = "A", .name = "Upper" },
                .{ .id = "a", .name = "Lower" },
            },
        });
        try db.db.exec(
            \\PRAGMA foreign_keys=OFF;
            \\DROP TABLE items;
            \\CREATE TABLE items(id TEXT PRIMARY KEY NOT NULL, scope_id TEXT COLLATE NOCASE NOT NULL REFERENCES scopes(id) ON DELETE CASCADE, position INTEGER NOT NULL, name TEXT NOT NULL, body TEXT NOT NULL, slot INTEGER);
            \\PRAGMA foreign_keys=ON;
        );
    }
    {
        var db = try Store.openForTest(alloc, nocase_items_path);
        defer db.close();
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const owned = arena.allocator();
        const upper_items = try owned.alloc(Item, 20);
        for (upper_items, 0..) |*it, i| {
            it.* = .{
                .id = try std.fmt.allocPrint(owned, "u-{d:0>2}", .{i}),
                .name = try std.fmt.allocPrint(owned, "U{d}", .{i}),
                .text = "upper",
            };
        }
        const lower_items = [_]Item{.{ .id = "l-01", .name = "L1", .text = "lower" }};
        const profiles = [_]Profile{
            .{ .id = "A", .name = "Upper", .items = upper_items },
            .{ .id = "a", .name = "Lower", .items = &lower_items },
        };
        try db.saveLibrary(.{ .profiles = &profiles });
        std.mem.reverse(Item, upper_items);
        try db.saveLibrary(.{ .profiles = &profiles });

        var reloaded = try db.load(alloc);
        defer reloaded.deinit();
        try std.testing.expectEqual(@as(usize, 2), reloaded.data.profiles.len);
        try std.testing.expectEqualStrings("u-19", reloaded.data.profiles[0].items[0].id);
        try std.testing.expectEqualStrings("l-01", reloaded.data.profiles[1].items[0].id);
    }

    // 2. Real DELETE + synchronous=EXTRA Store.open with DirectMutation, SAVEPOINT rollback, 2KB registration key export, and JSON1 version error.
    const real_path = try std.fs.path.join(alloc, &.{ root, "real-extra.db" });
    defer alloc.free(real_path);
    var real = try Store.open(alloc, real_path);
    defer real.close();
    var snap = try real.load(alloc);
    defer snap.deinit();
    var hist = LibraryHistory.init(alloc);
    defer hist.deinit();
    _ = try hist.item(&real, &snap, "", .{ .add = .{ .name = "One", .text = "Body 1", .slot = 1 } });
    _ = try hist.item(&real, &snap, "", .{ .add = .{ .name = "Two", .text = "Body 2", .slot = 1 } });
    _ = try hist.undo(&real, &snap);
    try std.testing.expectEqual(@as(usize, 1), snap.data.shared_items.len);
    try std.testing.expectEqual(@as(u8, 1), snap.data.shared_items[0].slot);

    // 2000-byte registration extension key must survive saveRegistration -> exportJson -> readJson.
    const big_key = [_]u8{'k'} ** 2000;
    const reg_json = try std.fmt.allocPrint(alloc,
        \\{{"browser":"chrome","{s}":"ok","tokens":[
        \\{{"name":"a","id":"1","class":"","type":50000}},
        \\{{"name":"b","id":"2","class":"","type":50000}},
        \\{{"name":"c","id":"3","class":"","type":50000}},
        \\{{"name":"d","id":"4","class":"","type":50000}},
        \\{{"name":"e","id":"5","class":"","type":50000}}
        \\]}}
    , .{&big_key});
    defer alloc.free(reg_json);
    try real.saveRegistration(reg_json);
    const exp_path = try std.fs.path.join(alloc, &.{ root, "export-2kb-key.json" });
    defer alloc.free(exp_path);
    try real.exportJson(exp_path);
    var exp_snap = try exchange.readFile(alloc, exp_path);
    defer exp_snap.deinit();
    try std.testing.expectEqual(@as(usize, 1), exp_snap.data.registrations.len);

    // Oversized registration string value maps to RegistrationTooLarge; JSON1 maps to UnsupportedJsonVersion.
    const huge_val = [_]u8{'x'} ** 9000;
    const too_large_json = try std.fmt.allocPrint(alloc,
        \\{{"format":"ChatPalette","version":2,"profiles":[],"sharedItems":[],
        \\"preferences":{{"inputProfileId":"","autoMode":1,"reactionKind":1,"reactionCount":10,"reactionIntervalMs":1000,
        \\"shortcutKeys":{{"palette":"^!q","profile1":"^!1","profile2":"^!2","shared1":"^!3","shared2":"^!4","chat_focus":"^!f","chat_clear":"^!w","reactions_show":"^!r","reaction":"^!t","chat_send":"^!e","stop":"Esc"}}}},
        \\"reactionRegistrations":[{{"browser":"chrome","extra":"{s}","tokens":[]}}]}}
    , .{&huge_val});
    defer alloc.free(too_large_json);
    const large_path = try std.fs.path.join(alloc, &.{ root, "too-large-reg.json" });
    defer alloc.free(large_path);
    try temp.dir.writeFile(.{ .sub_path = "too-large-reg.json", .data = too_large_json });
    try std.testing.expectError(error.RegistrationTooLarge, exchange.readFile(alloc, large_path));

    const v1_path = try std.fs.path.join(alloc, &.{ root, "v1.json" });
    defer alloc.free(v1_path);
    try temp.dir.writeFile(.{ .sub_path = "v1.json", .data = "{\"format\":\"ChatPalette\",\"version\":1,\"profiles\":[]}" });
    try std.testing.expectError(error.UnsupportedJsonVersion, exchange.readFile(alloc, v1_path));
}

test "Milestone 1 regressions: malformed JSON does not leak, WAL size limit is enforced, and duplicate browser registration is rejected" {
    const alloc = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);

    // 1. Malformed JSON with escaped string / allocated number must not leak on testing.allocator,
    //    and version != 2 must take precedence over subsequent bad shapes.
    const bad_num_path = try std.fs.path.join(alloc, &.{ root, "bad-num.json" });
    defer alloc.free(bad_num_path);
    try temp.dir.writeFile(.{ .sub_path = "bad-num.json", .data = "{\"format\":\"Chat\\u0050alette\",\"version\":\"not\\u0020int\"}" });
    try std.testing.expectError(error.InvalidJsonShape, exchange.readFile(alloc, bad_num_path));

    const bad_ver_path = try std.fs.path.join(alloc, &.{ root, "bad-ver-extra.json" });
    defer alloc.free(bad_ver_path);
    try temp.dir.writeFile(.{ .sub_path = "bad-ver-extra.json", .data = "{\"format\":\"ChatPalette\",\"version\":99,\"unknownKey\":123}" });
    try std.testing.expectError(error.UnsupportedJsonVersion, exchange.readFile(alloc, bad_ver_path));

    // 2. Combined DB + -wal size exceeding max_file_bytes_limit is rejected before checkpointing.
    const wal_db_path = try std.fs.path.join(alloc, &.{ root, "wal-limit.db" });
    defer alloc.free(wal_db_path);
    {
        var created = try Store.openWithLimitForTest(alloc, wal_db_path, 64 * 1024);
        created.close();
    }
    const wal_file = try std.fs.path.join(alloc, &.{ root, "wal-limit.db-wal" });
    defer alloc.free(wal_file);
    const wal_pad = try alloc.alloc(u8, 60 * 1024);
    defer alloc.free(wal_pad);
    @memset(wal_pad, 0x55);
    try temp.dir.writeFile(.{ .sub_path = "wal-limit.db-wal", .data = wal_pad });
    try std.testing.expectError(error.DatabaseTooLarge, Store.openWithLimitForTest(alloc, wal_db_path, 64 * 1024));
    std.fs.cwd().deleteFile(wal_file) catch {};

    // 3. hasBrowser rejects duplicate rows in reaction_registrations (e.g. from tampered non-PK table).
    {
        var custom_raw = try sqlite.Connection.open(alloc, ":memory:", .create);
        defer custom_raw.close();
        try custom_raw.exec(
            \\CREATE TABLE reaction_registrations(browser TEXT NOT NULL, payload TEXT NOT NULL);
            \\INSERT INTO reaction_registrations VALUES('brave','{"tokens":[{"name":"h1","id":"i1","class":"c1","type":50000},{"name":"h2","id":"i2","class":"c2","type":50000},{"name":"h3","id":"i3","class":"c3","type":50000},{"name":"h4","id":"i4","class":"c4","type":50000},{"name":"h5","id":"i5","class":"c5","type":50000}]}');
            \\INSERT INTO reaction_registrations VALUES('brave','{"tokens":[{"name":"h1","id":"i1","class":"c1","type":50000},{"name":"h2","id":"i2","class":"c2","type":50000},{"name":"h3","id":"i3","class":"c3","type":50000},{"name":"h4","id":"i4","class":"c4","type":50000},{"name":"h5","id":"i5","class":"c5","type":50000}]}');
        );
        try std.testing.expectError(error.DuplicateRegistration, registrations.hasBrowser(alloc, &custom_raw, "brave"));
    }
}

test "Option 8B chunked Snapshot shares leaf chunks across 100 consecutive edits on 10,000 items without compaction" {
    const alloc = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);
    const db_path = try std.fs.path.join(alloc, &.{ root, "chunked-10k.db" });
    defer alloc.free(db_path);

    var store = try Store.openForTest(alloc, db_path);
    defer store.close();

    var seed_arena = std.heap.ArenaAllocator.init(alloc);
    defer seed_arena.deinit();
    const seed_alloc = seed_arena.allocator();
    const count: usize = 10_000;
    const items = try seed_alloc.alloc(Item, count);
    for (items, 0..) |*item, i| {
        item.* = .{
            .id = try std.fmt.allocPrint(seed_alloc, "item-{d:0>5}", .{i}),
            .name = try std.fmt.allocPrint(seed_alloc, "name-{d}", .{i}),
            .text = try std.fmt.allocPrint(seed_alloc, "body-{d}", .{i}),
        };
    }
    try store.saveLibrary(.{ .shared_items = items });

    var snap = try store.load(alloc);
    defer snap.deinit();
    var history = LibraryHistory.init(alloc);
    defer history.deinit();

    // First edit initializes chunked representation; subsequent edits share untouched chunks.
    const tail_text_ptr = snap.sharedItems().at(count - 1).text.ptr;
    var first_edit_tail_chunk_ptr: [*]const Item = undefined;

    for (0..100) |step| {
        var text_buf: [32]u8 = undefined;
        const new_text = try std.fmt.bufPrint(&text_buf, "edited-{d}", .{step});
        const edited_id = try history.item(&store, &snap, "", .{
            .edit = .{ .id = "item-00000", .values = .{ .name = "name-0", .text = new_text, .slot = 0 } },
        });
        try std.testing.expectEqualStrings("item-00000", edited_id.?);
        try std.testing.expect(snap.retained != null);
        try std.testing.expect(snap.shared_chunks != null);
        const chunks = snap.shared_chunks.?.chunks;
        if (step == 0) {
            first_edit_tail_chunk_ptr = chunks[chunks.len - 1].ptr;
        } else {
            try std.testing.expectEqual(first_edit_tail_chunk_ptr, chunks[chunks.len - 1].ptr);
        }
        try std.testing.expectEqual(tail_text_ptr, snap.sharedItems().at(count - 1).text.ptr);
        try std.testing.expect(snap.arena.queryCapacity() < 64 * 1024);
    }

    try std.testing.expectEqualStrings("edited-99", snap.sharedItems().at(0).text);
    var reloaded = try store.load(alloc);
    defer reloaded.deinit();
    try std.testing.expectEqual(count, reloaded.data.shared_items.len);
    try std.testing.expectEqualStrings("edited-99", reloaded.data.shared_items[0].text);
    try std.testing.expectEqualStrings("body-9999", reloaded.data.shared_items[count - 1].text);
}

test "Option 8B disjoint positive rank skips negative staging and falls back safely near i64 max" {
    const alloc = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);
    const db_path = try std.fs.path.join(alloc, &.{ root, "disjoint-rank.db" });
    defer alloc.free(db_path);

    var store = try Store.openForTest(alloc, db_path);
    defer store.close();

    var seed_arena = std.heap.ArenaAllocator.init(alloc);
    defer seed_arena.deinit();
    const seed_alloc = seed_arena.allocator();
    const count: usize = 600;
    const items = try seed_alloc.alloc(Item, count);
    for (items, 0..) |*item, i| {
        item.* = .{
            .id = try std.fmt.allocPrint(seed_alloc, "r-{d:0>4}", .{i}),
            .name = try std.fmt.allocPrint(seed_alloc, "name-{d}", .{i}),
            .text = try std.fmt.allocPrint(seed_alloc, "body-{d}", .{i}),
        };
    }
    try store.saveLibrary(.{ .shared_items = items });
    const initial_max = try store.db.scalarInt("SELECT MAX(position) FROM items", &.{});
    try std.testing.expectEqual(@as(i64, @intCast(count)) * 1024, initial_max);

    // Reverse: Disjoint Positive Rank shifts all ranks strictly above initial_max in 1 pass (zero negative staging).
    const reversed = try seed_alloc.dupe(Item, items);
    std.mem.reverse(Item, reversed);
    const changes_before = try store.db.totalChanges();
    try store.saveLibrary(.{ .shared_items = reversed });
    const changes_after = try store.db.totalChanges();
    // Single-pass update touches exactly `count` rows (not 2 * count from negative staging + rewrite).
    try std.testing.expectEqual(@as(i64, @intCast(count)), changes_after - changes_before);
    const min_after = try store.db.scalarInt("SELECT MIN(position) FROM items", &.{});
    try std.testing.expect(min_after > initial_max);

    var verify_rev = try store.load(alloc);
    defer verify_rev.deinit();
    try std.testing.expect(Data.eql(.{ .shared_items = reversed }, verify_rev.data));

    // Near i64 max: push ranks close to maxInt(i64) so disjoint range overflows -> must fall back to bulk staging.
    const near_max_base: i64 = std.math.maxInt(i64) - @as(i64, @intCast(count)) * 1024 - 4096;
    try store.db.run("UPDATE items SET position = position + ?", &.{.{ .int = near_max_base - min_after }});
    var near_snap = try store.load(alloc);
    defer near_snap.deinit();
    try store.saveLibrary(.{ .shared_items = items });
    const compacted_max = try store.db.scalarInt("SELECT MAX(position) FROM items", &.{});
    try std.testing.expect(compacted_max < @divTrunc(std.math.maxInt(i64), 2));

    var verify_orig = try store.load(alloc);
    defer verify_orig.deinit();
    try std.testing.expect(Data.eql(.{ .shared_items = items }, verify_orig.data));
}

test "replaceFromBackup writes automatic backup before failing with DatabaseLocked under shared read lock" {
    const alloc = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);
    const db_path = try std.fs.path.join(alloc, &.{ root, "locked-import.db" });
    defer alloc.free(db_path);
    const backup_path = try std.fs.path.join(alloc, &.{ root, "settings.db.before-import-test.json" });
    defer alloc.free(backup_path);

    var store = try Store.open(alloc, db_path);
    defer store.close();
    try store.save(.{ .shared_items = &.{.{ .id = "i1", .name = "Before", .text = "BeforeText" }} });
    var snap = try store.load(alloc);
    defer snap.deinit();

    var reader = try sqlite.Connection.open(alloc, db_path, .read_only);
    defer reader.close();
    try reader.exec("BEGIN");
    defer reader.rollback();
    _ = try reader.scalarInt("SELECT COUNT(*) FROM shortcut_bindings", &.{});

    const incoming: Data = .{ .shared_items = &.{.{ .id = "i2", .name = "After", .text = "AfterText" }} };
    try std.testing.expectError(error.DatabaseLocked, store.replaceFromBackup(incoming, backup_path));
    // Backup MUST exist on disk even when the subsequent save commit fails with DatabaseLocked!
    var backup = try readJson(alloc, backup_path);
    defer backup.deinit();
    try std.testing.expect(Data.eql(snap.data, backup.data));
}

test "P0-1 regression: >256-item profile edit preserves LibraryLease.itemsFor and Snapshot.itemsFor counts" {
    const alloc = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);
    const db_path = try std.fs.path.join(alloc, &.{ root, "chunked-profile.db" });
    defer alloc.free(db_path);

    var store = try Store.openForTest(alloc, db_path);
    defer store.close();
    var seed_arena = std.heap.ArenaAllocator.init(alloc);
    defer seed_arena.deinit();
    const salloc = seed_arena.allocator();
    const count: usize = 270;
    const items = try salloc.alloc(Item, count);
    for (items, 0..) |*item, i| {
        item.* = .{
            .id = try std.fmt.allocPrint(salloc, "p-item-{d:0>3}", .{i}),
            .name = try std.fmt.allocPrint(salloc, "Name-{d}", .{i}),
            .text = try std.fmt.allocPrint(salloc, "Body-{d}", .{i}),
            .slot = if (i == 0) 1 else 0,
        };
    }
    try store.save(.{
        .profiles = &.{.{ .id = "p-big", .name = "BigCaster", .items = items }},
    });
    var snap = try store.load(alloc);
    defer snap.deinit();
    var history = LibraryHistory.init(alloc);
    defer history.deinit();
    // Editing an item in a >256-item profile promotes it to ChunkedScope.
    _ = try history.item(&store, &snap, "p-big", .{ .edit = .{
        .id = "p-item-269",
        .values = .{ .name = "Edited-269", .text = "Body-269-edited", .slot = 2 },
    } });
    // Snapshot.itemsFor and LibraryLease.itemsFor MUST expose all 270 items and both slots!
    try std.testing.expectEqual(count, (try snap.itemsFor("p-big")).len());
    const lease = try snap.retainLibrary();
    defer lease.release();
    const leased_items = try lease.itemsFor("p-big");
    try std.testing.expectEqual(count, leased_items.len());
    try std.testing.expectEqual(@as(?usize, 0), leased_items.findSlot(1));
    try std.testing.expectEqual(@as(?usize, 269), leased_items.findSlot(2));
    // Undo via fast-path replaceAt restores original state cleanly.
    try std.testing.expect(try history.undo(&store, &snap));
    try std.testing.expectEqualStrings("Body-269", (try snap.itemsFor("p-big")).at(269).text);
}

test "V26-10A regressions: PrefsBlock ownership, >256-item replaceFromBackupSnapshot, DB corruption, long format, and sparse-chunk merge" {
    const alloc = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);

    // 1. savePreferencesForSnapshot copies owned strings so freeing caller strings never causes UAF.
    const prefs_db = try std.fs.path.join(alloc, &.{ root, "prefs-own.db" });
    defer alloc.free(prefs_db);
    {
        var store = try Store.openForTest(alloc, prefs_db);
        defer store.close();
        try store.save(.{
            .profiles = &.{.{ .id = "prof-1", .name = "Caster1" }},
        });
        var snap = try store.load(alloc);
        defer snap.deinit();
        {
            const tmp_id = try alloc.dupe(u8, "prof-1");
            defer alloc.free(tmp_id);
            const tmp_key = try alloc.dupe(u8, "^+F11");
            defer alloc.free(tmp_key);
            var next = snap.data.preferences;
            next.input_profile_id = tmp_id;
            next.shortcut_keys[@intFromEnum(Action.palette)] = tmp_key;
            try store.savePreferencesForSnapshot(&snap, next);
        }
        // Caller buffers are freed; snapshot preferences must still hold valid owned strings.
        try std.testing.expectEqualStrings("prof-1", snap.data.preferences.input_profile_id);
        try std.testing.expectEqualStrings("^+F11", snap.data.preferences.shortcut_keys[@intFromEnum(Action.palette)]);
    }

    // 2. replaceFromBackupSnapshot persists all >256 items from a chunked Snapshot without truncation.
    const src_db = try std.fs.path.join(alloc, &.{ root, "chunked-src.db" });
    defer alloc.free(src_db);
    const dst_db = try std.fs.path.join(alloc, &.{ root, "chunked-dst.db" });
    defer alloc.free(dst_db);
    const bak_json = try std.fs.path.join(alloc, &.{ root, "chunked-bak.json" });
    defer alloc.free(bak_json);
    {
        var src = try Store.openForTest(alloc, src_db);
        defer src.close();
        var seed = std.heap.ArenaAllocator.init(alloc);
        defer seed.deinit();
        const salloc = seed.allocator();
        const items = try salloc.alloc(Item, 270);
        for (items, 0..) |*item, i| {
            item.* = .{
                .id = try std.fmt.allocPrint(salloc, "sh-{d:0>3}", .{i}),
                .name = try std.fmt.allocPrint(salloc, "Shared-{d}", .{i}),
                .text = try std.fmt.allocPrint(salloc, "Text-{d}", .{i}),
            };
        }
        try src.save(.{ .shared_items = items });
        var chunked_snap = try src.load(alloc);
        defer chunked_snap.deinit();
        var hist = LibraryHistory.init(alloc);
        defer hist.deinit();
        _ = try hist.item(&src, &chunked_snap, "", .{ .edit = .{
            .id = "sh-269",
            .values = .{ .name = "Shared-269-E", .text = "Text-269-E", .slot = 1 },
        } });
        try std.testing.expect(chunked_snap.shared_chunks != null);
        try std.testing.expectEqual(@as(usize, 0), chunked_snap.data.shared_items.len);

        var dst = try Store.openForTest(alloc, dst_db);
        defer dst.close();
        _ = try dst.replaceFromBackupSnapshot(&chunked_snap, bak_json);
        var reloaded = try dst.load(alloc);
        defer reloaded.deinit();
        try std.testing.expectEqual(@as(usize, 270), reloaded.data.shared_items.len);
        try std.testing.expectEqualStrings("Text-269-E", reloaded.data.shared_items[269].text);
    }

    // 3. validateDbText classifies newline + invalid UTF-8 as InvalidDatabase (not InvalidText).
    const bad_db = try std.fs.path.join(alloc, &.{ root, "bad-utf8-nl.db" });
    defer alloc.free(bad_db);
    {
        var store = try Store.openForTest(alloc, bad_db);
        defer store.close();
        try store.db.exec("INSERT INTO items VALUES('bad1','@shared',1,'Name',CAST(X'610AFF' AS TEXT),NULL)");
        try std.testing.expectError(error.InvalidDatabase, store.load(alloc));
    }

    // 4. Overlong JSON "format" string (>64 bytes) maps to UnsupportedJsonVersion.
    const long_fmt_path = try std.fs.path.join(alloc, &.{ root, "long-fmt.json" });
    defer alloc.free(long_fmt_path);
    {
        const long_fmt = "{\"format\":\"" ++ ("X" ** 80) ++ "\",\"version\":2,\"profiles\":[],\"sharedItems\":[],\"preferences\":{\"inputProfileId\":\"\",\"autoMode\":1,\"reactionKind\":1,\"reactionCount\":1,\"reactionIntervalMs\":200,\"shortcutKeys\":{}},\"reactionRegistrations\":[]}";
        try dir.dir.writeFile(.{ .sub_path = "long-fmt.json", .data = long_fmt });
        try std.testing.expectError(error.UnsupportedJsonVersion, exchange.readFile(alloc, long_fmt_path));
    }

    // 5. ChunkedScope sparse-chunk merge + binary search locate keep chunk count bounded under deletions.
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const flat = try a.alloc(Item, 1600);
        for (flat, 0..) |*it, i| {
            it.* = .{
                .id = try std.fmt.allocPrint(a, "m-{d}", .{i}),
                .name = "n",
                .text = "t",
            };
        }
        var scope = try model.ChunkedScope.fromFlat(a, flat);
        const initial_chunks = scope.chunks.len;
        try std.testing.expect(initial_chunks >= 6);
        try std.testing.expectEqualStrings("m-1599", scope.at(1599).id);
        for (0..130) |_| scope = try scope.removeAt(a, 256);
        try std.testing.expect(scope.chunks.len < initial_chunks);
        try std.testing.expectEqual(@as(usize, 1470), scope.len);
        try std.testing.expectEqualStrings("m-1599", scope.at(1469).id);
    }
}

test "V27 11A regressions: non-bulk rank exhaustion, active_scope across prefs_block+undo, direct cascade delete, and O(1) slot index" {
    const alloc = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);

    // 1. P0-1: Non-bulk rank renumbering on gap exhaustion must stage holder rows whose old.rank collides with target ranks.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "rank-exhaust.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        try store.save(.{
            .shared_items = &.{
                .{ .id = "a1", .name = "A1", .text = "T1", .slot = 1 },
                .{ .id = "a2", .name = "A2", .text = "T2", .slot = 0 },
                .{ .id = "a3", .name = "A3", .text = "T3", .slot = 2 },
            },
        });
        // Exhaust the integer gap between a1 (1024) and a2 (1025) while keeping a3 at 2048.
        try store.db.exec("UPDATE items SET position=1025 WHERE id='a2'; UPDATE items SET position=2048 WHERE id='a3'");
        var snap = try store.load(alloc);
        defer snap.deinit();
        var history = LibraryHistory.init(alloc);
        defer history.deinit();
        const dup_id = (try history.item(&store, &snap, "", .{ .duplicate = "a1" })).?;
        try std.testing.expectEqual(@as(usize, 4), snap.sharedItems().len());
        try std.testing.expectEqualStrings(dup_id, snap.sharedItems().at(1).id);
        var reloaded = try store.load(alloc);
        defer reloaded.deinit();
        try std.testing.expectEqual(@as(usize, 4), reloaded.data.shared_items.len);
        try std.testing.expectEqualStrings("a3", reloaded.data.shared_items[3].id);
        try std.testing.expectEqual(@as(u8, 2), reloaded.data.shared_items[3].slot);
    }

    // 2. P0-2: Deleting active profile -> saving preferences (creates prefs_block with "") -> undoing profile delete -> editing item
    //    must preserve restored input_profile_id and SQLite active_scope instead of reverting to stale prefs_block.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "active-scope-undo.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        try store.save(.{
            .preferences = .{ .input_profile_id = "prof-1", .auto_mode = true },
            .profiles = &.{.{ .id = "prof-1", .name = "配信者1" }},
            .shared_items = &.{.{ .id = "i1", .name = "弾幕1", .text = "本文1" }},
        });
        var snap = try store.load(alloc);
        defer snap.deinit();
        var history = LibraryHistory.init(alloc);
        defer history.deinit();

        // Delete active profile (direct mutation via ON DELETE SET NULL).
        const before_del = try store.db.totalChanges();
        _ = try history.profile(&store, &snap, .{ .delete = "prof-1" });
        // 1 scope delete + 1 active_scope ON DELETE SET NULL = 2 writes (direct path, no full sync).
        try std.testing.expectEqual(@as(i64, 2), (try store.db.totalChanges()) - before_del);
        try std.testing.expectEqualStrings("", snap.data.preferences.input_profile_id);

        // Save preferences (attaches prefs_block with input_profile_id = "").
        var prefs = snap.data.preferences;
        prefs.auto_mode = false;
        try store.savePreferencesForSnapshot(&snap, prefs);

        // Undo profile deletion (empty profile undo runs via direct insert_profile + active_scope restore).
        const before_undo = try store.db.totalChanges();
        try std.testing.expect(try history.undo(&store, &snap));
        try std.testing.expectEqual(@as(i64, 2), (try store.db.totalChanges()) - before_undo);
        try std.testing.expectEqualStrings("prof-1", snap.data.preferences.input_profile_id);

        // Edit an item: beginSharedDraft must NOT revert input_profile_id to prefs_block.prefs ("").
        const before_edit = try store.db.totalChanges();
        _ = try history.item(&store, &snap, "", .{ .edit = .{ .id = "i1", .values = .{ .name = "弾幕1改", .text = "本文1改", .slot = 0 } } });
        try std.testing.expectEqual(@as(i64, 1), (try store.db.totalChanges()) - before_edit);
        try std.testing.expectEqualStrings("prof-1", snap.data.preferences.input_profile_id);

        var reloaded = try store.load(alloc);
        defer reloaded.deinit();
        try std.testing.expectEqualStrings("prof-1", reloaded.data.preferences.input_profile_id);
        try std.testing.expect(!reloaded.data.preferences.auto_mode);
    }

    // 3. P1-1: Direct delete_profile cascades items + active_scope without falling back to full sync.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "cascade-delete.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        try store.save(.{
            .preferences = .{ .input_profile_id = "p1" },
            .profiles = &.{
                .{
                    .id = "p1",
                    .name = "P1",
                    .items = &.{
                        .{ .id = "pi1", .name = "N1", .text = "T1", .slot = 1 },
                        .{ .id = "pi2", .name = "N2", .text = "T2" },
                    },
                },
                .{ .id = "p2", .name = "P2" },
            },
        });
        var snap = try store.load(alloc);
        defer snap.deinit();
        var history = LibraryHistory.init(alloc);
        defer history.deinit();
        const before = try store.db.totalChanges();
        _ = try history.profile(&store, &snap, .{ .delete = "p1" });
        // 1 scope delete + 2 cascaded items + 1 active_scope SET NULL + 1 trailing scope shift = 5 writes.
        try std.testing.expectEqual(@as(i64, 5), (try store.db.totalChanges()) - before);
        try std.testing.expectEqual(@as(usize, 1), snap.data.profiles.len);
        try std.testing.expectEqualStrings("", snap.data.preferences.input_profile_id);
    }

    // 4. O(1) ChunkedScope slot_indices stays consistent across insert, swap, replaceAndClearOtherSlot, and remove.
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const flat = try a.alloc(Item, 300);
        for (flat, 0..) |*it, i| {
            it.* = .{
                .id = try std.fmt.allocPrint(a, "s-{d}", .{i}),
                .name = "n",
                .text = "t",
                .slot = if (i == 10) 1 else if (i == 280) 2 else 0,
            };
        }
        var sc = try model.ChunkedScope.fromFlat(a, flat);
        try std.testing.expect(!sc.slot_ambiguous);
        try std.testing.expectEqual(@as(?usize, 10), sc.findSlot(1));
        try std.testing.expectEqual(@as(?usize, 280), sc.findSlot(2));
        sc = try sc.insertAt(a, 5, .{ .id = "ins", .name = "n", .text = "t" });
        try std.testing.expectEqual(@as(?usize, 11), sc.findSlot(1));
        try std.testing.expectEqual(@as(?usize, 281), sc.findSlot(2));
        sc = try sc.swapAdjacent(a, 10);
        try std.testing.expectEqual(@as(?usize, 10), sc.findSlot(1));
        sc = try sc.replaceAndClearOtherSlot(a, 12, .{ .id = "s-11", .name = "n", .text = "t", .slot = 1 }, 10);
        try std.testing.expectEqual(@as(?usize, 12), sc.findSlot(1));
        try std.testing.expectEqual(@as(?usize, null), sc.findOtherSlot(12, 1));
        sc = try sc.removeAt(a, 12);
        try std.testing.expectEqual(@as(?usize, null), sc.findSlot(1));
        try std.testing.expectEqual(@as(?usize, 280), sc.findSlot(2));
    }
}

test "V28-12A regressions: non-empty profile undo direct delta, prefs shortcut skip & StringBlob reuse, swap payload guard, assign O(1), and exact reg_total_size" {
    const alloc = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);

    // 1. Deleting a non-empty active profile and undoing uses direct `restore_profile` delta (exact minimal SQLite writes).
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "restore-profile.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        try store.save(.{
            .preferences = .{ .input_profile_id = "p1" },
            .profiles = &.{
                .{
                    .id = "p1",
                    .name = "配信者1",
                    .items = &.{
                        .{ .id = "pi1", .name = "N1", .text = "T1", .slot = 1 },
                        .{ .id = "pi2", .name = "N2", .text = "T2", .slot = 2 },
                    },
                },
                .{ .id = "p2", .name = "配信者2" },
            },
        });
        var snap = try store.load(alloc);
        defer snap.deinit();
        var history = LibraryHistory.init(alloc);
        defer history.deinit();
        _ = try history.profile(&store, &snap, .{ .delete = "p1" });
        const before_undo = try store.db.totalChanges();
        try std.testing.expect(try history.undo(&store, &snap));
        // 1 unshift p2 + 1 insert p1 + 2 insert items + 1 active_scope restore = 5 writes.
        try std.testing.expectEqual(@as(i64, 5), (try store.db.totalChanges()) - before_undo);
        try std.testing.expectEqualStrings("p1", snap.data.preferences.input_profile_id);
        try std.testing.expectEqual(@as(usize, 2), (try snap.itemsFor("p1")).len());
    }

    // 2. savePreferencesForSnapshot skips 11 shortcut UPDATEs and reuses StringBlob when strings are unchanged.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "prefs-opt.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        var snap = try store.load(alloc);
        defer snap.deinit();
        var prefs = snap.data.preferences;
        prefs.auto_mode = false;
        prefs.reaction_count = 10;
        try store.savePreferencesForSnapshot(&snap, prefs);
        try std.testing.expect(snap.prefs_blob == null);
        try std.testing.expect(!snap.data.preferences.auto_mode);
        try std.testing.expectEqual(@as(u32, 10), snap.data.preferences.reaction_count);
    }

    // 3. Direct swap_adjacent refuses mutated item payloads (cannot smuggle text edits via swap).
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "swap-guard.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        try store.save(.{
            .shared_items = &.{
                .{ .id = "a", .name = "A", .text = "ta" },
                .{ .id = "b", .name = "B", .text = "tb" },
            },
        });
        var snap = try store.load(alloc);
        defer snap.deinit();
        const tampered = [_]Item{
            .{ .id = "b", .name = "B", .text = "TAMPERED" },
            .{ .id = "a", .name = "A", .text = "ta" },
        };
        const before_changes = try store.db.totalChanges();
        _ = try store.executeLibraryDeltaForTest(
            &snap,
            model.ChunkedData.fromData(.{ .preferences = snap.data.preferences, .shared_items = &tampered }),
            .{ .swap_adjacent = .{ .scope = "" , .index = 0 } },
        );
        // Direct swap must have rejected and fallen back to full sync, which persisted TAMPERED rather than leaving DB diverged.
        var reloaded = try store.load(alloc);
        defer reloaded.deinit();
        try std.testing.expectEqualStrings("TAMPERED", reloaded.data.shared_items[0].text);
        try std.testing.expect((try store.db.totalChanges()) - before_changes != 3);
    }

    // 4. Sealed ValidatedImport commits without re-parsing registrations, and reg_total_size preserves exact numeric lexeme length (1.2500).
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "import-sealed.db" });
        defer alloc.free(db_path);
        const json_path = try std.fs.path.join(alloc, &.{ root, "in.json" });
        defer alloc.free(json_path);
        const backup_path = try std.fs.path.join(alloc, &.{ root, "bak.json" });
        defer alloc.free(backup_path);

        const reg_json =
            \\{"browser":"brave","extra":1.2500,"tokens":[
            \\{"name":"1","id":"","class":"","type":50000},
            \\{"name":"2","id":"","class":"","type":50000},
            \\{"name":"3","id":"","class":"","type":50000},
            \\{"name":"4","id":"","class":"","type":50000},
            \\{"name":"5","id":"","class":"","type":50000}]}
        ;
        const raw = try exchange.write(alloc, .{
            .registrations = &.{.{ .browser = "brave", .payload_json = reg_json }},
        });
        defer alloc.free(raw);
        try dir.dir.writeFile(.{ .sub_path = "in.json", .data = raw });

        var imported = try store_mod.readJsonImport(alloc, json_path);
        defer imported.deinit();
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        _ = try store.replaceFromBackupImport(&imported, backup_path);

        const db_total = try store.db.scalarIntId(.reg_total_size, &.{});
        try std.testing.expectEqual(@as(i64, @intCast(imported.data().registrations[0].payload_json.len)), db_total);
    }
}

test "V29 13A: negative-rank staging avoids UNIQUE collision, restoreProfile rejects internal duplicate IDs, and compactIfNeeded preserves chunked scopes" {
    const alloc = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);

    // 1. Pre-existing negative positions (-1, -2) must not collide with staging ranks in sync.writeLibrary.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "neg-stage.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        try store.save(.{
            .shared_items = &.{
                .{ .id = "n1", .name = "N1", .text = "t1" },
                .{ .id = "n2", .name = "N2", .text = "t2" },
                .{ .id = "n3", .name = "N3", .text = "t3" },
            },
        });
        try store.db.exec("UPDATE items SET position=-2 WHERE id='n1'; UPDATE items SET position=-1 WHERE id='n2';");
        try store.saveLibrary(.{
            .shared_items = &.{
                .{ .id = "n3", .name = "N3", .text = "t3" },
                .{ .id = "n2", .name = "N2", .text = "t2" },
                .{ .id = "n1", .name = "N1", .text = "t1" },
            },
        });
        var reloaded = try store.load(alloc);
        defer reloaded.deinit();
        try std.testing.expectEqual(@as(usize, 3), reloaded.data.shared_items.len);
        try std.testing.expectEqualStrings("n3", reloaded.data.shared_items[0].id);
        try std.testing.expectEqualStrings("n2", reloaded.data.shared_items[1].id);
        try std.testing.expectEqualStrings("n1", reloaded.data.shared_items[2].id);
    }

    // 2. delta.restoreProfile must reject duplicate item IDs within restored_items as InvalidItemId (not ConstraintViolation),
    // and reject DB-existing item IDs cleanly as InvalidItemId without N per-item existence queries.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "restore-dup.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        try store.save(.{
            .shared_items = &.{.{ .id = "shared-1", .name = "S1", .text = "st1" }},
        });
        var snap = try store.load(alloc);
        defer snap.deinit();

        const dup_internal = [_]Profile{.{
            .id = "p-dup",
            .name = "Dup",
            .items = &.{
                .{ .id = "x1", .name = "A", .text = "ta" },
                .{ .id = "x1", .name = "B", .text = "tb" },
            },
        }};
        try std.testing.expectError(error.InvalidItemId, store.executeLibraryDeltaForTest(
            &snap,
            model.ChunkedData.fromData(.{
                .preferences = snap.data.preferences,
                .shared_items = snap.data.shared_items,
                .profiles = &dup_internal,
            }),
            .{ .restore_profile = .{ .index = 0 } },
        ));

        const dup_db = [_]Profile{.{
            .id = "p-dbdup",
            .name = "DbDup",
            .items = &.{
                .{ .id = "shared-1", .name = "A", .text = "ta" },
            },
        }};
        try std.testing.expectError(error.InvalidItemId, store.executeLibraryDeltaForTest(
            &snap,
            model.ChunkedData.fromData(.{
                .preferences = snap.data.preferences,
                .shared_items = snap.data.shared_items,
                .profiles = &dup_db,
            }),
            .{ .restore_profile = .{ .index = 0 } },
        ));
    }

    // 3. compactIfNeeded preserves chunked layout (>256 items), library_origin, and version.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "compact-chunked.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const items = try a.alloc(Item, 320);
        for (items, 0..) |*it, i| {
            it.* = .{
                .id = try std.fmt.allocPrint(a, "k-{d}", .{i}),
                .name = "Name",
                .text = "Body",
                .slot = if (i == 300) 1 else 0,
            };
        }
        try store.save(.{ .shared_items = items });
        var snap = try store.load(alloc);
        defer snap.deinit();
        var hist = LibraryHistory.init(alloc);
        defer hist.deinit();
        _ = try hist.item(&store, &snap, "", .{ .edit = .{ .id = "k-0", .values = .{ .name = "Name", .text = "Body2" } } });
        try std.testing.expect(snap.shared_chunks != null);
        const orig_origin = snap.library_origin;
        const orig_version = snap.version;
        // Force compaction via retained depth threshold.
        snap.retained.?.depth = Snapshot.LibraryArena.max_chain_depth;
        try snap.compactIfNeeded(alloc);
        try std.testing.expect(snap.shared_chunks != null);
        try std.testing.expect(snap.retained == null);
        try std.testing.expectEqual(orig_version, snap.version);
        try std.testing.expectEqual(orig_origin, snap.library_origin);
        try std.testing.expectEqual(@as(?usize, 300), snap.sharedItems().findSlot(1));
    }
}

test "V30-14A regressions: pointer profile_chunks, flat-vs-chunked span skip, flat <=256 direct mutation, padded reg consistency, and domain int errors" {
    const alloc = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);

    // 1. profile_chunks uses 8-byte pointer elements, metadata-only profile edits skip cloning it,
    //    and Undo(.restore_profile) after compaction preserves chunked layout (>256 items).
    try std.testing.expectEqual(@sizeOf(?*const chunked_scope.ChunkedScope), @sizeOf(usize));
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "v30-profile-chunks.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const items = try a.alloc(Item, 300);
        for (items, 0..) |*it, i| {
            it.* = .{
                .id = try std.fmt.allocPrint(a, "pc-{d}", .{i}),
                .name = "Name",
                .text = "Body",
                .slot = if (i == 280) 1 else 0,
            };
        }
        try store.save(.{ .profiles = &.{
            .{ .id = "p0", .name = "P0", .items = items },
            .{ .id = "p1", .name = "P1" },
        } });
        var snap = try store.load(alloc);
        defer snap.deinit();
        var hist = LibraryHistory.init(alloc);
        defer hist.deinit();

        _ = try hist.item(&store, &snap, "p0", .{ .edit = .{ .id = "pc-0", .values = .{ .name = "Name", .text = "Body2" } } });
        try std.testing.expect(snap.profile_chunks.len == 2 and snap.profile_chunks[0] != null);
        const chunks_ptr_before = snap.profile_chunks.ptr;
        _ = try hist.profile(&store, &snap, .{ .rename = .{ .id = "p1", .name = "P1-Renamed" } });
        try std.testing.expectEqual(chunks_ptr_before, snap.profile_chunks.ptr);
        _ = try hist.profile(&store, &snap, .{ .bind = .{ .id = "p1", .channel = "@ch1" } });
        try std.testing.expectEqual(chunks_ptr_before, snap.profile_chunks.ptr);
        _ = try hist.profile(&store, &snap, .{ .unbind = "p1" });
        try std.testing.expectEqual(chunks_ptr_before, snap.profile_chunks.ptr);

        // Delete chunked profile p0, force compaction to break retained-owner sharing, then undo.
        _ = try hist.profile(&store, &snap, .{ .delete = "p0" });
        snap.retained.?.depth = Snapshot.LibraryArena.max_chain_depth;
        try snap.compactIfNeeded(alloc);
        try std.testing.expect(try hist.undo(&store, &snap));
        try std.testing.expect(snap.profile_chunks.len == 2 and snap.profile_chunks[0] != null);
        try std.testing.expectEqual(@as(usize, 300), snap.profileItems(0).len());
        try std.testing.expectEqual(@as(?usize, 280), snap.profileItems(0).findSlot(1));
    }

    // 2. Flat-vs-chunked pointer-span skip in ScopeItems.eqlItems & validateSlotDelta (with fast_slots).
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const flat = try a.alloc(Item, 600);
        for (flat, 0..) |*it, i| {
            it.* = .{
                .id = try std.fmt.allocPrint(a, "sp-{d}", .{i}),
                .name = "N",
                .text = "T",
                .slot = if (i == 50) 1 else if (i == 550) 2 else 0,
            };
        }
        const chunked = try chunked_scope.ChunkedScope.fromFlat(a, flat);
        const flat_view: chunked_scope.ScopeItems = .{ .flat = flat };
        const chunked_view: chunked_scope.ScopeItems = .{ .chunked = chunked };
        try std.testing.expect(chunked_scope.ScopeItems.eqlItems(flat_view, chunked_view));
        const reassigned = try chunked.applySlotUpdates(a, 50, 560);
        const diffs = (try validator.validateSlotDelta(flat_view, .{ .chunked = reassigned })).?;
        try std.testing.expectEqual(@as(usize, 2), diffs.len);
    }

    // 3. Direct flat mutation for <=256 items (add with slot steal, edit, swap, move, delete, undo)
    //    never creates shared_chunks.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "v30-flat-direct.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        try store.save(.{
            .shared_items = &.{
                .{ .id = "f1", .name = "A", .text = "ta", .slot = 1 },
                .{ .id = "f2", .name = "B", .text = "tb", .slot = 0 },
            },
            .profiles = &.{.{ .id = "pf", .name = "PF" }},
        });
        var snap = try store.load(alloc);
        defer snap.deinit();
        var hist = LibraryHistory.init(alloc);
        defer hist.deinit();

        const added_id = (try hist.item(&store, &snap, "", .{ .add = .{ .name = "C", .text = "tc", .slot = 1 } })).?;
        try std.testing.expect(snap.shared_chunks == null);
        try std.testing.expectEqual(@as(u8, 0), snap.sharedItems().at(0).slot);
        try std.testing.expectEqual(@as(u8, 1), snap.sharedItems().at(2).slot);
        try std.testing.expectEqualStrings(added_id, snap.sharedItems().at(2).id);

        try std.testing.expect(try hist.undo(&store, &snap));
        try std.testing.expect(snap.shared_chunks == null);
        try std.testing.expectEqual(@as(usize, 2), snap.sharedItems().len());
        try std.testing.expectEqual(@as(u8, 1), snap.sharedItems().at(0).slot);

        // Move item with slot=1 to profile, then undo restores slot=1.
        _ = try hist.item(&store, &snap, "", .{ .move = .{ .id = "f1", .destination = "pf" } });
        try std.testing.expectEqual(@as(usize, 1), snap.sharedItems().len());
        try std.testing.expectEqual(@as(u8, 0), snap.profileItems(0).at(0).slot);
        try std.testing.expect(try hist.undo(&store, &snap));
        try std.testing.expectEqual(@as(usize, 2), snap.sharedItems().len());
        try std.testing.expectEqual(@as(u8, 1), snap.sharedItems().at(0).slot);
    }

    // 4. Whitespace-padded DB5 registration row remains consistent across load, loadRegistrationSnapshot, and saveRegistration.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "v30-reg-pad.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        var initial = try store.load(alloc);
        initial.deinit();

        // Insert a valid DB5 row padded with spaces whose raw length is near max_registration_bytes
        // so that 3 rows exceed raw 16384B while staying well below canonical 16384B.
        const core =
            \\"tokens":[{"name":"1","id":"a","class":"c","type":50000},
            \\{"name":"2","id":"b","class":"c","type":50000},
            \\{"name":"3","id":"c","class":"c","type":50000},
            \\{"name":"4","id":"d","class":"c","type":50000},
            \\{"name":"5","id":"e","class":"c","type":50000}]
        ;
        const spaces = try alloc.alloc(u8, 7000);
        defer alloc.free(spaces);
        @memset(spaces, ' ');
        const padded_db_payload = try std.fmt.allocPrint(alloc, "{{{s}{s}}}", .{ spaces, core });
        defer alloc.free(padded_db_payload);
        try store.db.runId(.reg_upsert, &.{ .{ .text = "brave" }, .{ .text = padded_db_payload } });
        try store.db.runId(.reg_upsert, &.{ .{ .text = "chrome" }, .{ .text = padded_db_payload } });
        // Reload so store tracks the external write, then save a third valid registration.
        var reloaded = try store.load(alloc);
        defer reloaded.deinit();
        try std.testing.expectEqual(@as(usize, 2), reloaded.data.registrations.len);
        const third = "{\"browser\":\"msedge\"," ++ core ++ "}";
        try store.saveRegistration(third);
        const worker_json = try store.loadRegistrationSnapshot(alloc);
        defer alloc.free(worker_json);
        try std.testing.expect(std.mem.indexOf(u8, worker_json, "\"browser\":\"msedge\"") != null);
    }

    // 5. exchange out-of-range integer slot reports domain error.InvalidSlot instead of InvalidJsonShape.
    {
        const bad_slot_path = try std.fs.path.join(alloc, &.{ root, "bad-slot.json" });
        defer alloc.free(bad_slot_path);
        const base = try exchange.write(alloc, .{
            .shared_items = &.{.{ .id = "s1", .name = "N", .text = "T", .slot = 1 }},
        });
        defer alloc.free(base);
        const over_slot = try std.mem.replaceOwned(u8, alloc, base, "\"slot\":1", "\"slot\":256");
        defer alloc.free(over_slot);
        try dir.dir.writeFile(.{ .sub_path = "bad-slot.json", .data = over_slot });
        try std.testing.expectError(error.InvalidSlot, exchange.readFile(alloc, bad_slot_path));

        const neg_slot = try std.mem.replaceOwned(u8, alloc, base, "\"slot\":1", "\"slot\":-1");
        defer alloc.free(neg_slot);
        try dir.dir.writeFile(.{ .sub_path = "bad-slot.json", .data = neg_slot });
        try std.testing.expectError(error.InvalidSlot, exchange.readFile(alloc, bad_slot_path));
    }

    // 6. canonicalJsonEql handles nested objects with shared scratch buffers and byte-identical fast path.
    {
        const deep_a = "{\"z\":{\"b\":[{\"d\":2,\"c\":1},{\"y\":true,\"x\":null}],\"a\":1.50},\"a\":\"ok\"}";
        const deep_b = "{\"a\":\"ok\",\"z\":{\"a\":1.50,\"b\":[{\"c\":1,\"d\":2},{\"x\":null,\"y\":true}]}}";
        try std.testing.expect(try registrations.semanticJsonEql(alloc, deep_a, deep_b));
        try std.testing.expect(try registrations.semanticJsonEql(alloc, deep_a, deep_a));
        try std.testing.expect(!try registrations.semanticJsonEql(alloc, "{\"a\":1,\"A\":2}", "{\"a\":1,\"A\":2}"));
    }
}

test "V31 15A: prefs_generation, streaming backup verification, LIS/batch sync, minInt staging, restore_profile bounds" {
    const alloc = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);

    // 1. savePreferences -> savePreferencesForSnapshot must NOT skip shortcut_bindings update.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "prefs-gen.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        var snap = try store.load(alloc);
        defer snap.deinit();

        var external_prefs = snap.data.preferences;
        external_prefs.shortcut_keys[@intFromEnum(Action.chat_focus)] = "^!g";
        try store.savePreferences(external_prefs);

        // Now save snap's original shortcuts back through savePreferencesForSnapshot(&snap, ...).
        const revert_prefs = snap.data.preferences;
        try store.savePreferencesForSnapshot(&snap, revert_prefs);

        var reloaded = try store.load(alloc);
        defer reloaded.deinit();
        try std.testing.expectEqualStrings(
            types.default_shortcut_keys[@intFromEnum(Action.chat_focus)],
            reloaded.data.preferences.shortcut_keys[@intFromEnum(Action.chat_focus)],
        );
    }

    // 2. verifyFileMatchesChunked matches valid files and rejects mismatches/corruptions in O(1) memory.
    {
        const json_path = try std.fs.path.join(alloc, &.{ root, "verify.json" });
        defer alloc.free(json_path);
        const reg_json =
            \\{"browser":"chrome","tokens":[
            \\{"name":"1","id":"","class":"","type":50000},
            \\{"name":"2","id":"","class":"","type":50000},
            \\{"name":"3","id":"","class":"","type":50000},
            \\{"name":"4","id":"","class":"","type":50000},
            \\{"name":"5","id":"","class":"","type":50000}]}
        ;
        const expected: Data = .{
            .shared_items = &.{.{ .id = "s1", .name = "N1", .text = "T1", .slot = 1 }},
            .profiles = &.{.{
                .id = "p1",
                .name = "P1",
                .channel = "/@p1",
                .items = &.{.{ .id = "i1", .name = "IN", .text = "IT", .slot = 2 }},
            }},
            .registrations = &.{.{ .browser = "chrome", .payload_json = reg_json }},
        };
        const written = try exchange.write(alloc, expected);
        defer alloc.free(written);
        try dir.dir.writeFile(.{ .sub_path = "verify.json", .data = written });
        try exchange.verifyFileMatchesChunked(alloc, json_path, chunked_scope.ChunkedData.fromData(expected));

        var wrong = expected;
        wrong.shared_items = &.{.{ .id = "s1", .name = "N1", .text = "DIFF", .slot = 1 }};
        try std.testing.expectError(error.BackupVerificationFailed, exchange.verifyFileMatchesChunked(alloc, json_path, chunked_scope.ChunkedData.fromData(wrong)));

        const trailing = try std.fmt.allocPrint(alloc, "{s}{{}}", .{written});
        defer alloc.free(trailing);
        try dir.dir.writeFile(.{ .sub_path = "verify.json", .data = trailing });
        try std.testing.expectError(error.InvalidJson, exchange.verifyFileMatchesChunked(alloc, json_path, chunked_scope.ChunkedData.fromData(expected)));
    }

    // 3. LIS preserves existing DB ranks on single-item move + batched upsert (>64) & batched delete (>128).
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "lis-batch.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        var init_snap = try store.load(alloc);
        init_snap.deinit();

        const n: usize = 200;
        var items = try alloc.alloc(Item, n);
        defer alloc.free(items);
        var ids = try alloc.alloc([]u8, n);
        defer {
            for (ids) |id| alloc.free(id);
            alloc.free(ids);
        }
        for (0..n) |i| {
            ids[i] = try std.fmt.allocPrint(alloc, "it-{d:0>3}", .{i});
            items[i] = .{ .id = ids[i], .name = "N", .text = "T", .slot = 0 };
        }
        // Batched upsert (>64 rows)
        try store.saveLibrary(.{ .shared_items = items });

        // Move item 0 to the end -> LIS keeps 199 items pinned, only 1 row updated in DB!
        const before_changes = try store.db.totalChanges();
        const first = items[0];
        std.mem.copyForwards(Item, items[0 .. n - 1], items[1..n]);
        items[n - 1] = first;
        try store.saveLibrary(.{ .shared_items = items });
        const after_changes = try store.db.totalChanges();
        try std.testing.expect(after_changes - before_changes <= 4);

        // Verify order persisted accurately.
        var check = try store.load(alloc);
        defer check.deinit();
        try std.testing.expectEqual(n, check.data.shared_items.len);
        try std.testing.expectEqualStrings("it-001", check.data.shared_items[0].id);
        try std.testing.expectEqualStrings("it-000", check.data.shared_items[n - 1].id);

        // Batched delete (>128 rows deleted while 10 remain matched).
        try store.saveLibrary(.{ .shared_items = items[0..10] });
        var after_del = try store.load(alloc);
        defer after_del.deinit();
        try std.testing.expectEqual(@as(usize, 10), after_del.data.shared_items.len);
    }

    // 4. minInt(i64) negative rank in external DB does not cause saturating-subtraction UNIQUE collision on save.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "min-rank.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        var s0 = try store.load(alloc);
        s0.deinit();
        try store.saveLibrary(.{
            .shared_items = &.{
                .{ .id = "a", .name = "A", .text = "TA", .slot = 0 },
                .{ .id = "b", .name = "B", .text = "TB", .slot = 0 },
                .{ .id = "c", .name = "C", .text = "TC", .slot = 0 },
            },
        });
        try store.db.exec("UPDATE items SET position=-9223372036854775808 WHERE id='a'");
        try store.saveLibrary(.{
            .shared_items = &.{
                .{ .id = "c", .name = "C", .text = "TC", .slot = 0 },
                .{ .id = "b", .name = "B", .text = "TB", .slot = 0 },
                .{ .id = "a", .name = "A", .text = "TA", .slot = 0 },
            },
        });
        var s1 = try store.load(alloc);
        defer s1.deinit();
        try std.testing.expectEqualStrings("c", s1.data.shared_items[0].id);
        try std.testing.expectEqualStrings("a", s1.data.shared_items[2].id);
    }

    // 5. LibraryHistory.undo .restore_profile checks bounds cleanly instead of panicking.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "undo-bounds.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        try store.saveLibrary(.{
            .profiles = &.{
                .{ .id = "p0", .name = "P0" },
                .{ .id = "p1", .name = "P1" },
                .{ .id = "p2", .name = "P2" },
            },
        });
        var snap = try store.load(alloc);
        defer snap.deinit();
        var history = LibraryHistory.init(alloc);
        defer history.deinit();
        _ = try history.profile(&store, &snap, .{ .delete = "p2" }); // records restore_profile at index 2
        // Replace snapshot externally with 0 profiles without clearing history.
        try store.saveLibrary(.{});
        var empty_snap = try store.load(alloc);
        defer empty_snap.deinit();
        try std.testing.expectError(error.ProfileMissing, history.undo(&store, &empty_snap));
    }

    // 6. Single-pass insertAndClearSlot and removeAndRestoreSlot across >256 chunked items.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "chunked-slot.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        const count: usize = 300;
        var flat = try alloc.alloc(Item, count);
        defer alloc.free(flat);
        var id_bufs = try alloc.alloc([]u8, count);
        defer {
            for (id_bufs) |b| alloc.free(b);
            alloc.free(id_bufs);
        }
        for (0..count) |i| {
            id_bufs[i] = try std.fmt.allocPrint(alloc, "cs-{d:0>3}", .{i});
            flat[i] = .{ .id = id_bufs[i], .name = "N", .text = "T", .slot = if (i == 5) 1 else 0 };
        }
        try store.saveLibrary(.{ .shared_items = flat });
        var snap = try store.load(alloc);
        defer snap.deinit();
        var history = LibraryHistory.init(alloc);
        defer history.deinit();
        // Add item with slot 1 (clears index 5's slot in single pass).
        _ = try history.item(&store, &snap, "", .{ .add = .{ .name = "New", .text = "NewT", .slot = 1 } });
        try std.testing.expectEqual(@as(usize, 301), snap.sharedItems().len());
        try std.testing.expectEqual(@as(u8, 0), snap.sharedItems().at(5).slot);
        try std.testing.expectEqual(@as(u8, 1), snap.sharedItems().at(300).slot);
        // Undo removes cs-new and restores index 5's slot 1 in single pass.
        try std.testing.expect(try history.undo(&store, &snap));
        try std.testing.expectEqual(@as(usize, 300), snap.sharedItems().len());
        try std.testing.expectEqual(@as(u8, 1), snap.sharedItems().at(5).slot);
    }
}

test "V32 16A: ValueTooLong length errors, delete_item undo restore_slot_index bounds, LibraryOrigin prefs_generation, and batched restoreProfile" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);
    const db_path = try std.fs.path.join(alloc, &.{ root, "v32.db" });
    defer alloc.free(db_path);

    // 1. Escaped overlong "format" (>64B) must return UnsupportedJsonVersion (not InvalidJson).
    {
        const path = try std.fs.path.join(alloc, &.{ root, "esc-format.json" });
        defer alloc.free(path);
        const base = try exchange.write(alloc, .{});
        defer alloc.free(base);
        var long_fmt: [90]u8 = undefined;
        @memcpy(long_fmt[0..6], "\\u0058");
        @memset(long_fmt[6..], 'X');
        const repl_needle = try std.fmt.allocPrint(alloc, "\"{s}\"", .{&long_fmt});
        defer alloc.free(repl_needle);
        const bad = try std.mem.replaceOwned(u8, alloc, base, "\"ChatPalette\"", repl_needle);
        defer alloc.free(bad);
        try tmp.dir.writeFile(.{ .sub_path = "esc-format.json", .data = bad });
        try std.testing.expectError(error.UnsupportedJsonVersion, exchange.readFile(alloc, path));
        try std.testing.expectError(error.UnsupportedJsonVersion, exchange.verifyFileMatchesChunked(alloc, path, model.ChunkedData.fromData(.{})));
    }

    // 2. Escaped >8192B registration string must return RegistrationTooLarge (not InvalidJson).
    {
        const path = try std.fs.path.join(alloc, &.{ root, "esc-reg.json" });
        defer alloc.free(path);
        const big_str = try alloc.alloc(u8, 8300);
        defer alloc.free(big_str);
        @memcpy(big_str[0..6], "\\u0041");
        @memset(big_str[6..], 'a');
        const reg_json = try std.fmt.allocPrint(
            alloc,
            "{{\"browser\":\"brave\",\"extra\":\"{s}\",\"tokens\":[{{\"name\":\"1\",\"id\":\"\",\"class\":\"\",\"type\":50000}},{{\"name\":\"2\",\"id\":\"\",\"class\":\"\",\"type\":50000}},{{\"name\":\"3\",\"id\":\"\",\"class\":\"\",\"type\":50000}},{{\"name\":\"4\",\"id\":\"\",\"class\":\"\",\"type\":50000}},{{\"name\":\"5\",\"id\":\"\",\"class\":\"\",\"type\":50000}}]}}",
            .{big_str},
        );
        defer alloc.free(reg_json);
        const doc = try exchange.write(alloc, .{
            .registrations = &.{.{ .browser = "brave", .payload_json = reg_json }},
        });
        defer alloc.free(doc);
        try tmp.dir.writeFile(.{ .sub_path = "esc-reg.json", .data = doc });
        try std.testing.expectError(error.RegistrationTooLarge, exchange.readFile(alloc, path));
    }

    // 3. History.undo .delete_item with out-of-bounds restore_slot_index returns error.ItemMissing cleanly (no panic).
    {
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        var items: [6]Item = undefined;
        var ids: [6][4]u8 = undefined;
        for (0..6) |i| {
            _ = std.fmt.bufPrint(&ids[i], "i{d:0>2}x", .{i}) catch unreachable;
            items[i] = .{ .id = &ids[i], .name = "n", .text = "t", .slot = if (i == 5) 1 else 0 };
        }
        try store.save(.{ .shared_items = &items });
        var snap = try store.load(alloc);
        defer snap.deinit();
        var history = LibraryHistory.init(alloc);
        defer history.deinit();

        // Add item stealing slot 1 from index 5 -> undo records delete_item(index=6, restore_slot_index=5).
        _ = try history.item(&store, &snap, "", .{ .add = .{ .name = "new", .text = "body", .slot = 1 } });

        // Replace snapshot with a shrunk 2-item snapshot so restore_slot_index=5 is out of bounds.
        var shrunk = Snapshot.init(alloc);
        defer shrunk.deinit();
        const sa = shrunk.arena.allocator();
        const two = try sa.alloc(Item, 2);
        two[0] = .{ .id = "x0", .name = "a", .text = "b", .slot = 0 };
        two[1] = .{ .id = "x1", .name = "c", .text = "d", .slot = 0 };
        shrunk.data.shared_items = two;
        try std.testing.expectError(error.ItemMissing, history.undo(&store, &shrunk));

        // Normal undo on intact 7-item snapshot restores slot 1 at index 5.
        try std.testing.expect(try history.undo(&store, &snap));
        try std.testing.expectEqual(@as(usize, 6), snap.sharedItems().len());
        try std.testing.expectEqual(@as(u8, 1), snap.sharedItems().at(5).slot);
    }

    // 4. Batched restoreProfile (>64 items) + LibraryOrigin.prefs_generation carried across replaceFromBackupImport.
    {
        const db2_path = try std.fs.path.join(alloc, &.{ root, "v32-batch.db" });
        defer alloc.free(db2_path);
        var store = try Store.openForTest(alloc, db2_path);
        defer store.close();

        var p_items: [75]Item = undefined;
        var p_ids: [75][8]u8 = undefined;
        for (0..75) |i| {
            const id = std.fmt.bufPrint(&p_ids[i], "bi_{d:0>4}", .{i}) catch unreachable;
            p_items[i] = .{ .id = id, .name = "item", .text = "body", .slot = if (i == 0) 1 else 0 };
        }
        try store.save(.{
            .profiles = &.{.{ .id = "p_big", .name = "Big", .channel = "", .items = &p_items }},
        });
        var snap = try store.load(alloc);
        defer snap.deinit();
        var history = LibraryHistory.init(alloc);
        defer history.deinit();

        _ = try history.profile(&store, &snap, .{ .delete = "p_big" });
        try std.testing.expectEqual(@as(usize, 0), snap.data.profiles.len);
        try std.testing.expect(try history.undo(&store, &snap));
        try std.testing.expectEqual(@as(usize, 1), snap.data.profiles.len);
        try std.testing.expectEqual(@as(usize, 75), snap.profileItems(0).len());

        // Verify round-trip reload matches all 75 restored items.
        var reloaded = try store.load(alloc);
        defer reloaded.deinit();
        try std.testing.expectEqual(@as(usize, 75), reloaded.profileItems(0).len());
        try std.testing.expectEqualStrings("bi_0074", reloaded.profileItems(0).at(74).id);

        // Export -> import via replaceFromBackupImport carries matching LibraryOrigin.prefs_generation.
        const imp_path = try std.fs.path.join(alloc, &.{ root, "v32-imp.json" });
        defer alloc.free(imp_path);
        const bak_path = try std.fs.path.join(alloc, &.{ root, "v32-bak.json" });
        defer alloc.free(bak_path);
        try store.exportJson(imp_path);
        var imported = try exchange.readImportFile(alloc, imp_path);
        var imported_owned = true;
        defer if (imported_owned) imported.deinit();
        const origin = (try store.replaceFromBackupImport(&imported, bak_path)).?;
        var snap2 = imported.intoSnapshot();
        imported_owned = false;
        defer snap2.deinit();
        snap2.library_origin = origin;

        // First savePreferencesForSnapshot with unchanged shortcuts skips 11 shortcut UPDATEs (writes == 1 for auto_mode).
        var prefs2 = snap2.data.preferences;
        prefs2.auto_mode = !prefs2.auto_mode;
        const before_changes = try store.db.totalChanges();
        try store.savePreferencesForSnapshot(&snap2, prefs2);
        const after_changes = try store.db.totalChanges();
        try std.testing.expectEqual(@as(i64, 1), after_changes - before_changes);
    }
}

test "V33 17A: unverified prefs_generation, registration canonical size parity, insert_item cleared_index shift, and small profile undo without lease" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);

    // 1. Snapshot without LibraryOrigin (e.g. cloned) editing library MUST leave prefs_generation == null so
    //    subsequent savePreferencesForSnapshot writes shortcut_bindings instead of silently skipping them.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "v33-prefs-gen.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        try store.save(.{
            .shared_items = &.{.{ .id = "i1", .name = "One", .text = "Body" }},
        });
        var snap = try store.load(alloc);
        defer snap.deinit();
        var cloned = try Snapshot.clone(alloc, snap.data);
        defer cloned.deinit();
        var custom_prefs = cloned.data.preferences;
        custom_prefs.shortcut_keys[0] = "^!+F9";
        cloned.data.preferences = custom_prefs;
        try std.testing.expect(cloned.library_origin == null);

        var history = LibraryHistory.init(alloc);
        defer history.deinit();
        _ = try history.item(&store, &cloned, "", .{ .add = .{ .name = "Two", .text = "Body2", .slot = 0 } });
        try std.testing.expect(cloned.library_origin != null);
        try std.testing.expect(cloned.library_origin.?.prefs_generation == null);

        try store.savePreferencesForSnapshot(&cloned, custom_prefs);
        var reloaded = try store.load(alloc);
        defer reloaded.deinit();
        try std.testing.expectEqualStrings("^!+F9", reloaded.data.preferences.shortcut_keys[0]);
    }

    // 2. Exact canonical registration total-size check: long numeric lexemes (`1.0000...`, which SQLite
    //    `json_set` shrinks to `1.0`) are counted at their true canonical hydrated length at saveRegistration
    //    so DB5 never accepts a combined registration set that fails `Store.load`.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "v33-reg-size.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();

        const browsers = [_][]const u8{ "edge", "brave", "vivaldi", "opera" };
        var rejected_total = false;
        for (browsers) |br| {
            var br_buf: [32]u8 = undefined;
            const quoted_br = std.fmt.bufPrint(&br_buf, "\"{s}\"", .{br}) catch unreachable;
            const base = try std.mem.replaceOwned(u8, alloc, sample_registration[0 .. sample_registration.len - 1], "\"edge\"", quoted_br);
            defer alloc.free(base);
            var reg = std.Io.Writer.Allocating.init(alloc);
            defer reg.deinit();
            try reg.writer.writeAll(base);
            try reg.writer.writeAll(",\"num\":1.");
            try reg.writer.splatByteAll('0', 7000);
            try reg.writer.writeAll("}");
            store.saveRegistration(reg.written()) catch |err| {
                try std.testing.expectEqual(error.RegistrationsTooLarge, err);
                rejected_total = true;
                break;
            };
        }
        try std.testing.expect(rejected_total);
        // Database remains cleanly loadable!
        var loaded = try store.load(alloc);
        defer loaded.deinit();
    }

    // 3. Non-tail `insert_item` with `index <= cleared_index` uses O(1) delta (2 writes) without fallback.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "v33-insert-shift.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        try store.save(.{
            .shared_items = &.{
                .{ .id = "s1", .name = "One", .text = "1", .slot = 0 },
                .{ .id = "s2", .name = "Two", .text = "2", .slot = 1 },
            },
        });
        var snap = try store.load(alloc);
        defer snap.deinit();
        const after_data: Data = .{
            .preferences = snap.data.preferences,
            .shared_items = &.{
                .{ .id = "s0", .name = "Zero", .text = "0", .slot = 1 },
                .{ .id = "s1", .name = "One", .text = "1", .slot = 0 },
                .{ .id = "s2", .name = "Two", .text = "2", .slot = 0 },
            },
        };
        const writes_before = try store.db.totalChanges();
        _ = try store.executeLibraryDeltaForTest(
            &snap,
            model.ChunkedData.fromData(after_data),
            .{ .insert_item = .{ .scope = "", .index = 0, .cleared_index = 1 } },
        );
        const writes_after = try store.db.totalChanges();
        try std.testing.expectEqual(@as(i64, 2), writes_after - writes_before);
        var reloaded = try store.load(alloc);
        defer reloaded.deinit();
        try std.testing.expectEqualStrings("s0", reloaded.sharedItems().at(0).id);
        try std.testing.expectEqual(@as(u8, 1), reloaded.sharedItems().at(0).slot);
        try std.testing.expectEqual(@as(u8, 0), reloaded.sharedItems().at(2).slot);
    }

    // 4. Small non-empty profile delete Undo copies inline (does NOT retain LibraryLease) and restores all items intact.
    {
        const db_path = try std.fs.path.join(alloc, &.{ root, "v33-small-undo.db" });
        defer alloc.free(db_path);
        var store = try Store.openForTest(alloc, db_path);
        defer store.close();
        try store.save(.{
            .profiles = &.{.{
                .id = "p_small",
                .name = "Small",
                .channel = "",
                .items = &.{
                    .{ .id = "sm1", .name = "A", .text = "Alpha", .slot = 1 },
                    .{ .id = "sm2", .name = "B", .text = "Beta", .slot = 0 },
                },
            }},
        });
        var snap = try store.load(alloc);
        defer snap.deinit();
        var history = LibraryHistory.init(alloc);
        defer history.deinit();
        _ = try history.profile(&store, &snap, .{ .delete = "p_small" });
        // Undo entry for small profile must NOT pin the snapshot's LibraryArena (`lease == null`).
        const entry = &history.entries[history.start];
        try std.testing.expect(entry.payload == .restore_profile);
        try std.testing.expect(entry.payload.restore_profile.lease == null);
        try std.testing.expect(try history.undo(&store, &snap));
        try std.testing.expectEqual(@as(usize, 1), snap.data.profiles.len);
        try std.testing.expectEqual(@as(usize, 2), snap.profileItems(0).len());
        try std.testing.expectEqualStrings("Beta", snap.profileItems(0).at(1).text);
    }
}
