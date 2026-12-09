//! Unit tests for single-JSON storage (`data/settings.json`), validation, atomic save, and import/export.
const std = @import("std");
const storage = @import("store.zig");
const codec = @import("codec.zig");
const domain = @import("domain");

const t = std.testing;

const sample_registration: domain.reaction.Registration = .{
    .browser = "brave",
    .tokens = .{
        .{ .name = "ハート", .id = "r1", .class = "c1", .type = 50000 },
        .{ .name = "笑顔", .id = "r2", .class = "c2", .type = 50000 },
        .{ .name = "お祝い", .id = "r3", .class = "c3", .type = 50000 },
        .{ .name = "驚き", .id = "r4", .class = "c4", .type = 50000 },
        .{ .name = "100点", .id = "r5", .class = "c5", .type = 50000 },
    },
};

const TestDir = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !TestDir {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .root = try tmp.dir.realpathAlloc(t.allocator, ".") };
    }

    fn deinit(self: *TestDir) void {
        t.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn join(self: *const TestDir, parts: []const []const u8) ![]u8 {
        var full: [4][]const u8 = undefined;
        full[0] = self.root;
        @memcpy(full[1 .. 1 + parts.len], parts);
        return std.fs.path.join(t.allocator, full[0 .. 1 + parts.len]);
    }
};

fn expectMutatedJsonError(base: []const u8, needle: []const u8, replacement: []const u8, expected: anyerror) !void {
    const mutated = try std.mem.replaceOwned(u8, t.allocator, base, needle, replacement);
    defer t.allocator.free(mutated);
    try t.expectError(expected, codec.parseBytes(t.allocator, mutated));
}

test "Store.openAndLoad creates default settings.json and reloads cleanly" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.join(&.{ "data", "settings.json" });
    defer t.allocator.free(path);

    var opened = try storage.Store.openAndLoad(t.allocator, path);
    defer opened.store.close();
    defer opened.snapshot.deinit();

    try t.expectEqual(@as(usize, 0), opened.snapshot.data.profiles.len);
    try t.expectEqual(@as(usize, 0), opened.snapshot.data.shared_items.len);
    try t.expect(opened.snapshot.data.preferences.auto_mode);
    try t.expectEqual(@as(u8, 1), opened.snapshot.data.preferences.reaction_kind);
    try t.expect(!opened.snapshot.data.hasRegistration("brave"));
}

test "Store supports profile, item, slot, preference, and registration CRUD across reopen" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.join(&.{"settings.json"});
    defer t.allocator.free(path);

    const opened = try storage.Store.openAndLoad(t.allocator, path);
    var store = opened.store;
    var snap = opened.snapshot;

    const pid = (try store.applyProfile(&snap, .{ .add = .{ .name = "配信者A", .channel = "/@a" } }));
    const id1 = (try store.applyItem(&snap, pid.slice(), .{ .add = .{ .name = "挨拶", .text = "こんちゃ", .slot = 1 } }));
    const id2 = (try store.applyItem(&snap, pid.slice(), .{ .add = .{ .name = "草", .text = "www", .slot = 2 } }));

    // Move item2 up -> [id2, id1]
    _ = try store.applyItem(&snap, pid.slice(), .{ .up = id2.slice() });
    const items_after_up = try snap.data.itemsFor(pid.slice());
    try t.expectEqualStrings(id2.slice(), items_after_up[0].id);
    try t.expectEqualStrings(id1.slice(), items_after_up[1].id);

    // Reassign slots
    try t.expect(try store.assignSlots(&snap, pid.slice(), id2.slice(), id1.slice()));
    try t.expectEqual(@as(u8, 1), (try snap.data.itemsFor(pid.slice()))[0].slot);
    try t.expectEqual(@as(u8, 2), (try snap.data.itemsFor(pid.slice()))[1].slot);

    // Move item1 to shared scope (slot cleared)
    _ = try store.applyItem(&snap, pid.slice(), .{ .move = .{ .id = id1.slice(), .destination = "" } });
    try t.expectEqual(@as(usize, 1), (try snap.data.itemsFor(pid.slice())).len);
    try t.expectEqual(@as(usize, 1), snap.data.shared_items.len);
    try t.expectEqual(@as(u8, 0), snap.data.shared_items[0].slot);

    // Save preferences and registration
    var prefs = snap.data.preferences;
    prefs.input_profile_id = pid.slice();
    prefs.auto_mode = false;
    try store.savePreferencesForSnapshot(&snap, prefs);
    try store.saveStructuredRegistration(&snap, sample_registration);
    try t.expect(snap.data.hasRegistration("brave"));
    try t.expectEqual(@as(usize, 1), snap.data.registrations.len);
    try t.expectEqualStrings("brave", snap.data.registrations[0].browser);

    snap.deinit();
    store.close();

    // Reopen from disk and verify everything survived atomically
    var reopened = try storage.Store.openAndLoad(t.allocator, path);
    defer reopened.store.close();
    defer reopened.snapshot.deinit();
    try t.expectEqual(@as(usize, 1), reopened.snapshot.data.profiles.len);
    try t.expectEqualStrings("配信者A", reopened.snapshot.data.profiles[0].name);
    try t.expectEqual(@as(usize, 1), reopened.snapshot.data.shared_items.len);
    try t.expect(!reopened.snapshot.data.preferences.auto_mode);
    try t.expectEqualStrings(pid.slice(), reopened.snapshot.data.preferences.input_profile_id);
    try t.expect(reopened.snapshot.data.hasRegistration("brave"));
}

test "Store.exportJson, readJsonImport, and replaceFromBackupImport roundtrip cleanly" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path1 = try dir.join(&.{"s1.json"});
    defer t.allocator.free(path1);
    const path2 = try dir.join(&.{"s2.json"});
    defer t.allocator.free(path2);
    const exported = try dir.join(&.{"export.json"});
    defer t.allocator.free(exported);
    const backup = try dir.join(&.{"backup.json"});
    defer t.allocator.free(backup);

    var o1 = try storage.Store.openAndLoad(t.allocator, path1);
    defer o1.store.close();
    defer o1.snapshot.deinit();
    _ = try o1.store.applyItem(&o1.snapshot, "", .{ .add = .{ .name = "共通", .text = "ナイス！🎉", .slot = 1 } });
    try o1.store.saveStructuredRegistration(&o1.snapshot, sample_registration);
    try o1.store.exportJson(exported);
    try t.expectError(error.PathAlreadyExists, o1.store.exportJson(exported));

    var o2 = try storage.Store.openAndLoad(t.allocator, path2);
    defer o2.store.close();
    defer o2.snapshot.deinit();
    var imported = try storage.readJsonImport(t.allocator, exported);
    defer imported.deinit();
    try t.expectEqual(@as(usize, 1), imported.data.totalItems());
    try t.expectEqual(@as(usize, 1), imported.data.registrations.len);

    var replaced = try o2.store.replaceFromBackupImport(&imported, backup);
    defer replaced.deinit();
    try t.expectEqual(@as(usize, 1), replaced.data.totalItems());
    try t.expectEqualStrings("ナイス！🎉", replaced.data.shared_items[0].text);
    try t.expect(replaced.data.hasRegistration("brave"));
    try dir.tmp.dir.access("backup.json", .{});
}

test "codec rejects corrupt JSON, unknown fields, duplicate keys, non-canonical channels, and unknown registration fields" {
    try t.expectError(error.InvalidJson, codec.parseBytes(t.allocator, "{bad"));
    try t.expectError(error.InvalidJsonSize, codec.parseBytes(t.allocator, ""));
    try t.expectError(error.InvalidJsonShape, codec.parseBytes(t.allocator, "{\"format\":\"ChatPalette\",\"version\":2,\"unknown\":1}"));

    const base_json = try codec.encodeJson(t.allocator, .{});
    defer t.allocator.free(base_json);

    // Non-canonical profile channel is rejected by validator.
    try expectMutatedJsonError(
        base_json,
        "\"profiles\":[]",
        "\"profiles\":[{\"id\":\"p1\",\"name\":\"A\",\"channel\":\"https://www.youtube.com/@a\",\"items\":[]}]",
        error.InvalidChannel,
    );
    // Unknown field inside reactionRegistrations token or object is rejected consistently with fixed schema.
    try expectMutatedJsonError(
        base_json,
        "\"reactionRegistrations\":[]",
        "\"reactionRegistrations\":[{\"browser\":\"brave\",\"tokens\":[{\"name\":\"a\",\"id\":\"\",\"class\":\"\",\"type\":50000,\"extra\":1},{\"name\":\"b\",\"id\":\"\",\"class\":\"\",\"type\":50000},{\"name\":\"c\",\"id\":\"\",\"class\":\"\",\"type\":50000},{\"name\":\"d\",\"id\":\"\",\"class\":\"\",\"type\":50000},{\"name\":\"e\",\"id\":\"\",\"class\":\"\",\"type\":50000}]}]",
        error.InvalidRegistration,
    );
    try expectMutatedJsonError(
        base_json,
        "\"reactionRegistrations\":[]",
        "\"reactionRegistrations\":[{\"browser\":\"brave\",\"extra\":true,\"tokens\":[{\"name\":\"a\",\"id\":\"\",\"class\":\"\",\"type\":50000},{\"name\":\"b\",\"id\":\"\",\"class\":\"\",\"type\":50000},{\"name\":\"c\",\"id\":\"\",\"class\":\"\",\"type\":50000},{\"name\":\"d\",\"id\":\"\",\"class\":\"\",\"type\":50000},{\"name\":\"e\",\"id\":\"\",\"class\":\"\",\"type\":50000}]}]",
        error.InvalidRegistration,
    );

    // Legacy JSON2 reactionRegistrations with groupClass/groupId parse cleanly and normalize to canonical {browser, tokens}.
    const legacy_reg_json = try std.mem.replaceOwned(
        u8,
        t.allocator,
        base_json,
        "\"reactionRegistrations\":[]",
        "\"reactionRegistrations\":[{\"groupClass\":\"\",\"groupId\":\"RootWebArea\",\"tokens\":[{\"class\":\"btn\",\"id\":\"\",\"name\":\"❤を送信\",\"type\":50000},{\"class\":\"btn\",\"id\":\"\",\"name\":\"😄を送信\",\"type\":50000},{\"class\":\"btn\",\"id\":\"\",\"name\":\"🎉を送信\",\"type\":50000},{\"class\":\"btn\",\"id\":\"\",\"name\":\"😳を送信\",\"type\":50000},{\"class\":\"btn\",\"id\":\"\",\"name\":\"💯を送信\",\"type\":50000}],\"browser\":\"brave\"}]",
    );
    defer t.allocator.free(legacy_reg_json);
    var legacy_snap = try codec.parseBytes(t.allocator, legacy_reg_json);
    defer legacy_snap.deinit();
    try t.expectEqual(@as(usize, 1), legacy_snap.data.registrations.len);
    try t.expectEqualStrings("brave", legacy_snap.data.registrations[0].browser);
    try t.expectEqualStrings("❤を送信", legacy_snap.data.registrations[0].tokens[0].name);
    const normalized_json = try codec.encodeJson(t.allocator, legacy_snap.data);
    defer t.allocator.free(normalized_json);
    try t.expect(std.mem.indexOf(u8, normalized_json, "groupClass") == null);
    try t.expect(std.mem.indexOf(u8, normalized_json, "groupId") == null);

    // Non-string legacy groupClass or duplicate groupId is still rejected.
    try expectMutatedJsonError(legacy_reg_json, "\"groupClass\":\"\"", "\"groupClass\":123", error.InvalidRegistration);
    try expectMutatedJsonError(legacy_reg_json, "\"groupId\":\"RootWebArea\"", "\"groupId\":\"a\",\"groupId\":\"b\"", error.DuplicateJsonField);

    var dir = try TestDir.init();
    defer dir.deinit();
    const broken = try dir.join(&.{"settings.json"});
    defer t.allocator.free(broken);
    try dir.tmp.dir.writeFile(.{ .sub_path = "settings.json", .data = "{corrupt" });

    try t.expectError(error.InvalidJson, storage.Store.openAndLoad(t.allocator, broken));
    const moved = try storage.backupForReset(t.allocator, broken);
    defer t.allocator.free(moved);
    try t.expectError(error.FileNotFound, dir.tmp.dir.access("settings.json", .{}));

    var fresh = try storage.Store.openAndLoad(t.allocator, broken);
    defer fresh.store.close();
    defer fresh.snapshot.deinit();
}

test "Snapshot.acquireLease keeps arena alive after Snapshot.deinit" {
    var snap = try storage.Snapshot.clone(t.allocator, .{
        .shared_items = &.{.{ .id = "i1", .name = "N", .text = "T", .slot = 1 }},
    });
    var lease = snap.acquireLease();
    const text_ptr = snap.data.shared_items[0].text;
    snap.deinit();
    try t.expectEqualStrings("T", text_ptr);
    lease.release();
}

test "Store.saveRegistration keeps disk hash in sync for subsequent snapshot writes" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.join(&.{"settings.json"});
    defer t.allocator.free(path);

    var opened = try storage.Store.openAndLoad(t.allocator, path);
    defer opened.store.close();
    defer opened.snapshot.deinit();

    try opened.store.saveStructuredRegistration(&opened.snapshot, sample_registration);

    var prefs = opened.snapshot.data.preferences;
    prefs.reaction_kind = 6;
    prefs.reaction_interval_ms = 0;
    try opened.store.savePreferencesForSnapshot(&opened.snapshot, prefs);

    var reread = try storage.readJsonImport(t.allocator, path);
    defer reread.deinit();
    try t.expectEqual(@as(u8, 6), reread.data.preferences.reaction_kind);
    try t.expectEqual(@as(u32, 0), reread.data.preferences.reaction_interval_ms);
    try t.expectEqual(@as(usize, 1), reread.data.registrations.len);

    // Distinct `readJson` calls must produce distinct synthetic versions (never colliding on `1`).
    var reread_second = try storage.readJsonImport(t.allocator, path);
    defer reread_second.deinit();
    try t.expect(reread.version != reread_second.version);
}

test "Store.saveRegistration rejects external disk modifications and Registration JSON has fixed schema" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.join(&.{"settings.json"});
    defer t.allocator.free(path);

    var opened = try storage.Store.openAndLoad(t.allocator, path);
    defer opened.store.close();
    defer opened.snapshot.deinit();

    // External process edits settings.json on disk.
    var other = try storage.Store.openAndLoad(t.allocator, path);
    defer other.store.close();
    defer other.snapshot.deinit();
    _ = try other.store.applyItem(&other.snapshot, "", .{ .add = .{ .name = "外部追加", .text = "external", .slot = 0 } });

    // Stale store MUST reject registration write with DatabaseChanged instead of silently overwriting.
    try t.expectError(error.DatabaseChanged, opened.store.saveStructuredRegistration(&opened.snapshot, sample_registration));

    // Registration JSON writer emits exact fixed schema matching domain.reaction.encodedRegistrationSize byte-for-byte.
    var aw = std.Io.Writer.Allocating.init(t.allocator);
    defer aw.deinit();
    try codec.writeRegistrationJson(&aw.writer, sample_registration);
    try t.expectEqual(domain.reaction.encodedRegistrationSize(sample_registration), aw.written().len);
    try t.expect(std.mem.indexOf(u8, aw.written(), "\"backing\"") == null);
    try t.expect(std.mem.indexOf(u8, aw.written(), "\"browser\":\"brave\"") != null);
}

test "V53 M1: ByteBudget tracks exact UTF-16LE bytes across ASCII and Japanese CRUD mutations" {
    const validator = @import("validator.zig");
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.join(&.{"settings.json"});
    defer t.allocator.free(path);

    var opened = try storage.Store.openAndLoad(t.allocator, path);
    defer opened.store.close();
    defer opened.snapshot.deinit();
    const store = &opened.store;
    const snap = &opened.snapshot;

    // 1. Repeated ASCII add/delete must return budget to 0 (no UTF-8 vs UTF-16LE upward drift).
    for (0..5) |_| {
        const id = try store.applyItem(snap, "", .{ .add = .{ .name = "abc", .text = "12345", .slot = 0 } });
        const expected_after_add = try validator.validate(t.allocator, snap.data);
        try t.expectEqual(expected_after_add.bytes, snap.budget.bytes);
        _ = try store.applyItem(snap, "", .{ .delete = id.slice() });
        try t.expectEqual(@as(usize, 0), snap.budget.bytes);
    }

    // 2. Japanese (3B UTF-8 / 2B UTF-16LE) and surrogate-pair emoji (4B UTF-8 / 4B UTF-16LE)
    //    add, edit, duplicate, profile rename/bind/unbind/delete must match full validation exactly.
    const pid = try store.applyProfile(snap, .{ .add = .{ .name = "配信者あ", .channel = "/@chan_a" } });
    try t.expectEqual((try validator.validate(t.allocator, snap.data)).bytes, snap.budget.bytes);

    const item_id = try store.applyItem(snap, pid.slice(), .{ .add = .{ .name = "弾幕🎉", .text = "こんにちは世界", .slot = 1 } });
    try t.expectEqual((try validator.validate(t.allocator, snap.data)).bytes, snap.budget.bytes);

    _ = try store.applyItem(snap, pid.slice(), .{ .edit = .{ .id = item_id.slice(), .values = .{ .name = "短い", .text = "OK", .slot = 1 } } });
    try t.expectEqual((try validator.validate(t.allocator, snap.data)).bytes, snap.budget.bytes);

    _ = try store.applyItem(snap, pid.slice(), .{ .duplicate = item_id.slice() });
    try t.expectEqual((try validator.validate(t.allocator, snap.data)).bytes, snap.budget.bytes);

    _ = try store.applyProfile(snap, .{ .rename = .{ .id = pid.slice(), .name = "新しい名前" } });
    try t.expectEqual((try validator.validate(t.allocator, snap.data)).bytes, snap.budget.bytes);

    _ = try store.applyProfile(snap, .{ .bind = .{ .id = pid.slice(), .channel = "/channel/UC1234567890" } });
    try t.expectEqual((try validator.validate(t.allocator, snap.data)).bytes, snap.budget.bytes);

    _ = try store.applyProfile(snap, .{ .unbind = pid.slice() });
    try t.expectEqual((try validator.validate(t.allocator, snap.data)).bytes, snap.budget.bytes);

    _ = try store.applyProfile(snap, .{ .delete = pid.slice() });
    try t.expectEqual(@as(usize, 0), snap.budget.bytes);
}

test "V54 M4: Single LibraryArena structurally shares library slices across preference and registration saves" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.join(&.{"settings.json"});
    defer t.allocator.free(path);

    var opened = try storage.Store.openAndLoad(t.allocator, path);
    defer opened.store.close();
    defer opened.snapshot.deinit();
    const store = &opened.store;
    const snap = &opened.snapshot;

    const id1 = try store.applyItem(snap, "", .{ .add = .{ .name = "共有", .text = "body", .slot = 1 } });
    const shared_ptr = snap.data.shared_items.ptr;
    const items_rev_0 = snap.items_rev;
    const profiles_rev_0 = snap.profiles_rev;
    const version_0 = snap.version;

    // Preference save: bumps version ONLY, shares library slice pointer in O(1).
    var prefs = snap.data.preferences;
    prefs.reaction_kind = 3;
    try store.savePreferencesForSnapshot(snap, prefs);
    try t.expectEqual(shared_ptr, snap.data.shared_items.ptr);
    try t.expectEqual(items_rev_0, snap.items_rev);
    try t.expectEqual(profiles_rev_0, snap.profiles_rev);
    try t.expect(snap.version > version_0);

    // Registration save: bumps version ONLY, shares library slice pointer in O(1).
    const version_1 = snap.version;
    try store.saveStructuredRegistration(snap, sample_registration);
    try t.expectEqual(shared_ptr, snap.data.shared_items.ptr);
    try t.expectEqual(items_rev_0, snap.items_rev);
    try t.expectEqual(profiles_rev_0, snap.profiles_rev);
    try t.expect(snap.version > version_1);

    // Subsequent library mutation keeps both updated preferences and registration intact.
    const id2 = try store.applyItem(snap, "", .{ .add = .{ .name = "次", .text = "next", .slot = 2 } });
    try t.expectEqual(@as(u8, 3), snap.data.preferences.reaction_kind);
    try t.expectEqual(@as(usize, 1), snap.data.registrations.len);

    // 2-slab model: library mutations (`up`, `assignSlots`) rebuild `library_slab` cleanly while
    // structurally sharing `meta_slab` in O(1).
    const meta_before = snap.meta_slab;
    _ = try store.applyItem(snap, "", .{ .up = id2.slice() });
    try t.expectEqualStrings(id2.slice(), snap.data.shared_items[0].id);
    try t.expectEqualStrings(id1.slice(), snap.data.shared_items[1].id);
    try t.expectEqual(meta_before, snap.meta_slab);
    try t.expect(try store.assignSlots(snap, "", id2.slice(), null));
    try t.expectEqual(@as(u8, 1), snap.data.shared_items[0].slot);
    try t.expectEqual(@as(u8, 0), snap.data.shared_items[1].slot);
    try t.expectEqual(meta_before, snap.meta_slab);

    // Snapshot.clone rejects invalid IDs cleanly instead of panicking, and replaceFromBackupImport validates input.
    try t.expectError(error.InvalidProfileId, storage.Snapshot.clone(t.allocator, .{
        .profiles = &.{.{ .id = "bad\nid", .name = "A", .channel = "", .items = &.{} }},
    }));
    var invalid_snap = try storage.Snapshot.clone(t.allocator, .{
        .profiles = &.{.{ .id = "p1", .name = "A", .channel = "not-a-channel", .items = &.{} }},
    });
    defer invalid_snap.deinit();
    const bad_backup = try dir.join(&.{"bad-backup.json"});
    defer t.allocator.free(bad_backup);
    try t.expectError(error.InvalidChannel, store.replaceFromBackupImport(&invalid_snap, bad_backup));

    // exportJson must not recreate deleted parent directory or `.lock` when reporting DatabaseChanged.
    const nested_dir = try dir.join(&.{"gone-dir"});
    defer t.allocator.free(nested_dir);
    const nested_path = try dir.join(&.{ "gone-dir", "settings.json" });
    defer t.allocator.free(nested_path);
    var opened2 = try storage.Store.openAndLoad(t.allocator, nested_path);
    defer opened2.store.close();
    defer opened2.snapshot.deinit();
    try std.fs.cwd().deleteTree(nested_dir);
    const export_dest = try dir.join(&.{"export-should-not-exist.json"});
    defer t.allocator.free(export_dest);
    try t.expectError(error.DatabaseChanged, opened2.store.exportJson(export_dest));
    try t.expectError(error.FileNotFound, std.fs.cwd().access(nested_dir, .{}));
    try t.expectError(error.FileNotFound, std.fs.cwd().access(export_dest, .{}));

    // Save and backup-import paths must also reject externally deleted `data/` without recreating it or `.lock`.
    var next_prefs = opened2.snapshot.data.preferences;
    next_prefs.auto_mode = !next_prefs.auto_mode;
    try t.expectError(error.DatabaseChanged, opened2.store.savePreferencesForSnapshot(&opened2.snapshot, next_prefs));
    try t.expectError(error.FileNotFound, std.fs.cwd().access(nested_dir, .{}));
    var valid_import = try storage.Snapshot.clone(t.allocator, .{});
    defer valid_import.deinit();
    const import_backup = try dir.join(&.{"import-backup-should-not-exist.json"});
    defer t.allocator.free(import_backup);
    try t.expectError(error.DatabaseChanged, opened2.store.replaceFromBackupImport(&valid_import, import_backup));
    try t.expectError(error.FileNotFound, std.fs.cwd().access(nested_dir, .{}));
    try t.expectError(error.FileNotFound, std.fs.cwd().access(import_backup, .{}));
}

test "V54 M4: ID validation, LockFileEx mutual exclusion, and normalized toExtendedWinPathW" {
    const win_core = @import("win_abi_core");
    const base_json = try codec.encodeJson(t.allocator, .{});
    defer t.allocator.free(base_json);

    // Oversized (>256B) and control-char IDs are rejected.
    const long_id = "x" ** 257;
    const long_profile = try std.fmt.allocPrint(
        t.allocator,
        "\"profiles\":[{{\"id\":\"{s}\",\"name\":\"A\",\"channel\":\"\",\"items\":[]}}]",
        .{long_id},
    );
    defer t.allocator.free(long_profile);
    try expectMutatedJsonError(base_json, "\"profiles\":[]", long_profile, error.InvalidProfileId);
    try expectMutatedJsonError(
        base_json,
        "\"sharedItems\":[]",
        "\"sharedItems\":[{\"id\":\"bad\\nid\",\"name\":\"A\",\"text\":\"B\",\"slot\":0}]",
        error.InvalidItemId,
    );

    // LockFileEx serializes concurrent holders cleanly and releases promptly.
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.join(&.{"lock_test.json"});
    defer t.allocator.free(path);
    const first_lock = try codec.FileLock.acquire(t.allocator, path);
    const Releaser = struct {
        lock: codec.FileLock,
        fn run(self: @This()) void {
            std.Thread.sleep(50 * std.time.ns_per_ms);
            self.lock.release();
        }
    };
    const releaser = try std.Thread.spawn(.{}, Releaser.run, .{Releaser{ .lock = first_lock }});
    const second_lock = try codec.FileLock.acquire(t.allocator, path);
    second_lock.release();
    releaser.join();

    // toExtendedWinPathW resolves `..` and `/` before applying `\\?\` on long paths.
    const long_seg = "a" ** 130;
    const raw_long = try std.fmt.allocPrint(t.allocator, "C:/{s}/sub/../{s}/settings.json", .{ long_seg, long_seg });
    defer t.allocator.free(raw_long);
    const wide = try win_core.toExtendedWinPathW(t.allocator, raw_long);
    defer t.allocator.free(wide);
    const utf8 = try std.unicode.utf16LeToUtf8Alloc(t.allocator, wide);
    defer t.allocator.free(utf8);
    try t.expect(std.mem.startsWith(u8, utf8, "\\\\?\\C:\\"));
    try t.expect(std.mem.indexOf(u8, utf8, "..") == null);
    try t.expect(std.mem.indexOfScalar(u8, utf8, '/') == null);
}

test "V55 M1: exportJson normalizes missing backing file to DatabaseChanged and control chars are rejected in storage" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.join(&.{"settings.json"});
    defer t.allocator.free(path);

    var opened = try storage.Store.openAndLoad(t.allocator, path);
    defer opened.store.close();
    defer opened.snapshot.deinit();

    // Control characters (C0/DEL/C1) cannot be stored, matching literal keyboard injection rules.
    try t.expectError(error.InvalidText, opened.store.applyItem(&opened.snapshot, "", .{
        .add = .{ .name = "tab\tname", .text = "ok" },
    }));
    try t.expectError(error.InvalidText, opened.store.applyItem(&opened.snapshot, "", .{
        .add = .{ .name = "ok", .text = "bad\x01text" },
    }));

    // Destination failure must NOT be misclassified as DatabaseChanged.
    const blocker_path = try dir.join(&.{"not_a_dir"});
    defer t.allocator.free(blocker_path);
    try dir.tmp.dir.writeFile(.{ .sub_path = "not_a_dir", .data = "x" });
    const bad_dest = try dir.join(&.{ "not_a_dir", "exported.json" });
    defer t.allocator.free(bad_dest);
    if (opened.store.exportJson(bad_dest)) |_| {
        return error.TestExpectedError;
    } else |err| {
        try t.expect(err != error.DatabaseChanged);
    }

    // Removing the backing file must surface as DatabaseChanged on exportJson without creating dest parent dirs.
    const nested_out = try dir.join(&.{ "never_created", "exported.json" });
    defer t.allocator.free(nested_out);
    try dir.tmp.dir.deleteFile("settings.json");
    try t.expectError(error.DatabaseChanged, opened.store.exportJson(nested_out));
    try t.expectError(error.FileNotFound, dir.tmp.dir.openDir("never_created", .{}));
}

test "Unicode-whitespace-only text is rejected uniformly (Option A) and empty Snapshot LibraryLease matches itself" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.join(&.{"settings.json"});
    defer t.allocator.free(path);

    var empty = storage.Snapshot.init();
    defer empty.deinit();
    const empty_lease = empty.acquireLease();
    defer empty_lease.release();
    try t.expect(empty_lease.matches(&empty));

    var opened = try storage.Store.openAndLoad(t.allocator, path);
    defer opened.store.close();
    defer opened.snapshot.deinit();

    // Full-width space only is rejected on both item and profile creation, while embedded full-width space is allowed.
    try t.expectError(error.InvalidText, opened.store.applyItem(&opened.snapshot, "", .{
        .add = .{ .name = "　", .text = "ok" },
    }));
    try t.expectError(error.InvalidText, opened.store.applyItem(&opened.snapshot, "", .{
        .add = .{ .name = "ok", .text = "　\u{00a0} " },
    }));
    try t.expectError(error.InvalidText, opened.store.applyProfile(&opened.snapshot, .{
        .add = .{ .name = "　", .channel = "" },
    }));
    _ = try opened.store.applyItem(&opened.snapshot, "", .{
        .add = .{ .name = "あ　い", .text = "う　え" },
    });
    try t.expectEqual(@as(usize, 1), opened.snapshot.data.shared_items.len);
}
