//! Full-library snapshot reader, preferences writer, schema checks, and diff-based full-sync writer.
const std = @import("std");
const spec_constants = @import("spec_constants");
const domain = @import("domain");
const types = @import("types.zig");
const chunked_scope = @import("chunked_scope.zig");
const validator_mod = @import("validator.zig");
const snapshot_mod = @import("snapshot.zig");
const sqlite = @import("sqlite.zig");
const registrations = @import("registration.zig");

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const Action = types.Action;
const Data = types.Data;
const Item = types.Item;
const Preferences = types.Preferences;
const Profile = types.Profile;
const Snapshot = snapshot_mod.Snapshot;
const LibraryRevision = types.LibraryRevision;
const scope_id = types.shared_id;

pub const scopes_table = "CREATE TABLE scopes(id TEXT PRIMARY KEY NOT NULL CHECK(id!=''), name TEXT NOT NULL, channel TEXT UNIQUE, position INTEGER NOT NULL CHECK(typeof(position)='integer' AND position>=0), CHECK(id!='@shared' OR (name='' AND channel IS NULL AND position=0)))";
pub const items_table = "CREATE TABLE items(id TEXT PRIMARY KEY NOT NULL CHECK(id!=''), scope_id TEXT NOT NULL REFERENCES scopes(id) ON DELETE CASCADE, position INTEGER NOT NULL CHECK(typeof(position)='integer'), name TEXT NOT NULL, body TEXT NOT NULL, slot INTEGER CHECK(slot IS NULL OR (typeof(slot)='integer' AND slot IN(1,2))), UNIQUE(scope_id,position), UNIQUE(scope_id,slot))";
pub const preferences_table = "CREATE TABLE preferences(id INTEGER PRIMARY KEY CHECK(id=1), active_scope TEXT REFERENCES scopes(id) ON DELETE SET NULL CHECK(active_scope IS NULL OR active_scope!='@shared'), auto_mode INTEGER NOT NULL CHECK(typeof(auto_mode)='integer' AND auto_mode IN(0,1)), reaction_kind INTEGER NOT NULL CHECK(typeof(reaction_kind)='integer' AND reaction_kind>=1), reaction_count INTEGER NOT NULL CHECK(typeof(reaction_count)='integer' AND reaction_count>0), reaction_interval INTEGER NOT NULL CHECK(typeof(reaction_interval)='integer' AND reaction_interval>=0))";
pub const schema = scopes_table ++ ";\n" ++ items_table ++ ";\n" ++ preferences_table ++ ";\n" ++
    \\CREATE TABLE reaction_registrations(browser TEXT PRIMARY KEY NOT NULL CHECK(browser!=''), payload TEXT NOT NULL CHECK(json_valid(payload) AND json_type(payload)='object' AND json_type(payload,'$.browser') IS NULL));
    \\CREATE TABLE shortcut_bindings(action TEXT PRIMARY KEY NOT NULL, key TEXT NOT NULL);
    \\
++ std.fmt.comptimePrint("PRAGMA application_id={d};\nPRAGMA user_version={d};\n", .{
    spec_constants.db_application_id,
    spec_constants.db_schema_version,
});

pub fn verifyFormat(db: *sqlite.Connection, expected_app_id: i64, expected_schema_version: i64) !void {
    if (try db.scalarIntId(.pragma_application_id, &.{}) != expected_app_id)
        return error.WrongApplication;
    if (try db.scalarIntId(.pragma_user_version, &.{}) != expected_schema_version)
        return error.UnsupportedDatabaseVersion;
}

pub fn readLibraryRevisionWithWrites(db: *sqlite.Connection, version: i64, writes: i64) !LibraryRevision {
    // data_version sees external commits and total_changes sees this connection's
    // writes (including writes later rolled back). DDL also has its own revision.
    return .{
        .data_version = version,
        .writes = writes,
        .schema = try db.scalarIntId(.pragma_main_schema_version, &.{}),
        .temp_schema = try db.scalarIntId(.pragma_temp_schema_version, &.{}),
    };
}

pub fn hasStandardLibraryTables(db: *sqlite.Connection) !bool {
    // Triggers can modify other rows and temporary objects can shadow tables.
    if (try db.scalarIntId(.check_triggers_or_temp, &.{}) != 0) return false;
    return try db.scalarIntId(
        .check_standard_tables,
        &.{ .{ .text = scopes_table }, .{ .text = items_table }, .{ .text = preferences_table } },
    ) == 3;
}

pub fn normalizedTextScopes(db: *sqlite.Connection, active_scope: []const u8) !bool {
    // The full writer normalizes the ranks and empty channels of scopes.
    return try db.scalarIntId(.check_normalized_scopes, &.{.{ .text = active_scope }}) == 1;
}

pub fn readCheckedSnapshot(allocator: Allocator, db: *sqlite.Connection, expected_app_id: i64, expected_schema_version: i64) !Snapshot {
    try db.checkIntegrity();
    return readSnapshot(allocator, db, expected_app_id, expected_schema_version, .{});
}

pub const ReadOptions = struct {
    text_bytes: ?*usize = null,
    scopes_normalized: ?*bool = null,
    standard_tables: bool = false,
    verify_format: bool = true,
};

pub fn readSnapshot(allocator: Allocator, db: *sqlite.Connection, expected_app_id: i64, expected_schema_version: i64, options: ReadOptions) !Snapshot {
    if (options.verify_format) try verifyFormat(db, expected_app_id, expected_schema_version);

    var snapshot = Snapshot.init(allocator);
    errdefer snapshot.deinit();
    const owned = snapshot.arena.allocator();

    var profiles_list: std.ArrayList(Profile) = .empty;
    defer profiles_list.deinit(allocator);
    var db_validator = validator_mod.LibraryValidatorWith(.strict_db).init(allocator);
    defer db_validator.deinit();

    var seen_shared = false;
    var scopes_normalized = true;
    var expected_pos: i64 = 0;
    {
        var scopes = try db.acquireById(.select_scopes_ordered);
        defer scopes.close();
        while (try scopes.next()) {
            const id = try scopes.rawText(0);
            const name = try scopes.rawText(1);
            const channel = try scopes.rawText(2);
            const position = try scopes.int(3);
            const channel_is_null = try scopes.int(4) == 1;
            if (position != expected_pos) scopes_normalized = false;
            expected_pos += 1;
            if (eql(u8, id, scope_id)) {
                if (seen_shared or name.len != 0 or channel.len != 0 or position != 0)
                    return error.InvalidSharedScope;
                if (!channel_is_null) scopes_normalized = false;
                seen_shared = true;
                continue;
            }
            if (position < 0) return error.InvalidDatabase;
            if (channel.len == 0 and !channel_is_null) scopes_normalized = false;
            const profile = try db_validator.addProfileToArena(owned, id, name, channel);
            try profiles_list.append(allocator, profile);
        }
    }
    if (!seen_shared) return error.InvalidSharedScope;
    const profiles = try owned.dupe(Profile, profiles_list.items);
    snapshot.data.profiles = profiles;

    const ScopeRange = struct { start: usize = 0, end: usize = 0, assigned: bool = false };
    const ranges = try allocator.alloc(ScopeRange, profiles.len + 1);
    defer allocator.free(ranges);
    @memset(ranges, .{});

    var items_list: std.ArrayList(Item) = .empty;
    defer items_list.deinit(allocator);
    {
        var rows = try db.acquireById(.select_items_ordered);
        defer rows.close();
        var prior_scope: ?usize = null;
        var prior_scope_id: []const u8 = "";
        var position: i64 = 0;
        var first: usize = 0;
        var slots: u3 = 0;
        while (try rows.next()) {
            const raw_scope = try rows.rawText(1);
            const group = if (prior_scope != null and eql(u8, raw_scope, prior_scope_id))
                prior_scope.?
            else blk: {
                if (std.mem.indexOfScalar(u8, raw_scope, 0) != null or !std.unicode.utf8ValidateSlice(raw_scope))
                    return error.InvalidDatabase;
                const resolved = if (eql(u8, raw_scope, scope_id))
                    profiles.len
                else
                    db_validator.profiles.get(raw_scope) orelse return error.ProfileMissing;
                prior_scope_id = if (resolved == profiles.len) scope_id else profiles[resolved].id;
                break :blk resolved;
            };
            if (prior_scope == null or group != prior_scope.?) {
                if (prior_scope) |previous| {
                    if (ranges[previous].assigned) return error.InvalidDatabase;
                    ranges[previous] = .{ .start = first, .end = items_list.items.len, .assigned = true };
                }
                first = items_list.items.len;
                prior_scope = group;
                position = 0;
                slots = 0;
            }
            const rank = try rows.int(2);
            if (rank <= position) return error.InvalidItemOrder;
            position = rank;
            const slot = std.math.cast(u8, try rows.int(5)) orelse return error.InvalidSlot;
            const copied = try db_validator.addItemToArenaChecked(owned, .{
                .id = try rows.rawText(0),
                .name = try rows.rawText(3),
                .text = try rows.rawText(4),
                .slot = slot,
            }, &slots, !options.standard_tables);
            try items_list.append(allocator, copied);
        }
        if (prior_scope) |previous| {
            if (ranges[previous].assigned) return error.InvalidDatabase;
            ranges[previous] = .{ .start = first, .end = items_list.items.len, .assigned = true };
        }
    }
    const all_items = try owned.dupe(Item, items_list.items);
    for (profiles, 0..) |*profile, i| {
        if (ranges[i].assigned) profile.items = all_items[ranges[i].start..ranges[i].end];
    }
    if (ranges[profiles.len].assigned) {
        snapshot.data.shared_items = all_items[ranges[profiles.len].start..ranges[profiles.len].end];
    }

    snapshot.data.preferences = try readPreferences(owned, db);
    _ = try db_validator.finishPreferences(snapshot.data.preferences);
    snapshot.data.registrations = try registrations.read(allocator, owned, db);
    if (options.text_bytes) |out| out.* = db_validator.text_bytes;
    if (options.scopes_normalized) |out| out.* = options.standard_tables and scopes_normalized;
    return snapshot;
}

fn readPreferences(allocator: Allocator, db: *sqlite.Connection) !Preferences {
    var row = try db.acquireById(.select_preferences);
    defer row.close();
    if (!try row.next() or try row.int(0) != 1) return error.InvalidPreferences;
    const auto = try row.int(2);
    if (auto != 0 and auto != 1) return error.InvalidPreferences;
    var result: Preferences = .{
        .input_profile_id = try allocator.dupe(u8, try row.text(1)),
        .auto_mode = auto == 1,
        .reaction_kind = std.math.cast(u8, try row.int(3)) orelse return error.InvalidPreferences,
        .reaction_count = std.math.cast(u32, try row.int(4)) orelse return error.InvalidPreferences,
        .reaction_interval_ms = std.math.cast(u32, try row.int(5)) orelse return error.InvalidPreferences,
    };
    if (try row.next()) return error.InvalidPreferences;

    var binding = try db.acquireById(.select_shortcut_bindings);
    defer binding.close();
    var seen: std.StaticBitSet(types.action_count) = .initEmpty();
    while (try binding.next()) {
        const name = try binding.text(0);
        const action = std.meta.stringToEnum(Action, name) orelse return error.InvalidShortcut;
        const i = @intFromEnum(action);
        if (seen.isSet(i)) return error.DuplicateShortcut;
        seen.set(i);
        result.shortcut_keys[i] = try allocator.dupe(u8, try binding.text(1));
    }
    if (seen.count() != types.action_count) return error.RequiredShortcut;
    return result;
}

pub fn writePreferences(db: *sqlite.Connection, prefs: Preferences, write_shortcuts: bool) !void {
    if (prefs.input_profile_id.len > 0 and (eql(u8, prefs.input_profile_id, scope_id) or
        try db.scalarIntId(.exists_scope_by_id, &.{.{ .text = prefs.input_profile_id }}) != 1))
        return error.ProfileMissing;
    try db.runId(.upsert_preferences, &.{
        .{ .text = prefs.input_profile_id },    .{ .int = @intFromBool(prefs.auto_mode) },
        .{ .int = prefs.reaction_kind },        .{ .int = prefs.reaction_count },
        .{ .int = prefs.reaction_interval_ms },
    });
    if (!write_shortcuts) return;
    var write = try db.acquireById(.update_shortcut_binding);
    defer write.close();
    for (std.enums.values(Action), prefs.shortcut_keys) |action, key|
        try write.run(&.{ .{ .text = key }, .{ .text = @tagName(action) } });
}

pub fn writeActiveScope(db: *sqlite.Connection, selected: []const u8) !void {
    // Editing a library owns the active scope without changing common preferences.
    try db.runId(.update_active_scope, &.{.{ .text = selected }});
}

const SavedItem = struct {
    rowid: i64,
    item: Item,
    scope_id: []const u8,
    rank: i64,
    matched: bool = false,
};

const SavedScope = struct {
    id: []const u8,
    name: []const u8,
    channel: []const u8,
    position: i64,
    channel_is_null: bool,
    released: bool = false,
};

const ScopeSyncStats = struct {
    total: usize = 0,
    deleted: usize = 0,
    moved_out: usize = 0,
    all_positive: bool = true,
    max_rank: i64 = 0,
};

const PosChange = struct {
    rowid: i64,
    rank: i64,
};

const ItemChange = struct {
    item: Item,
    scope_id: []const u8,
    rank: i64,
};

const StageOp = struct {
    id: []const u8,
    clear_slot: bool,
    stage_rank: bool,
};

pub const SyncState = struct {
    arena: std.heap.ArenaAllocator,
    persisted: std.StringHashMapUnmanaged(SavedItem) = .empty,
    prior_scopes_map: std.StringArrayHashMapUnmanaged(SavedScope) = .empty,
    scope_stats: std.StringHashMapUnmanaged(ScopeSyncStats) = .empty,
    min_rank: i64 = 0,
    duplicate_scope: bool = false,
    duplicate_item: bool = false,

    pub fn deinit(self: *SyncState) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Verifies that the persisted DB library matches `expected` identically (scopes, order, items,
    /// ranks, slots, and active scope) and optionally returns the verified UTF-16LE text byte total
    /// so `saveLibraryDelta` can reuse this `SyncState` on fallback without a second full DB scan.
    pub fn verifyMatchesLibrary(
        self: *const SyncState,
        allocator: Allocator,
        db: *sqlite.Connection,
        expected: chunked_scope.ChunkedData,
        compute_text_bytes: bool,
    ) !usize {
        if (self.duplicate_scope or self.duplicate_item) return error.DatabaseChanged;
        const active_scope = try db.scalarTextId(allocator, .select_active_scope, &.{});
        defer allocator.free(active_scope);
        if (!eql(u8, active_scope, expected.preferences.input_profile_id)) return error.DatabaseChanged;

        if (self.prior_scopes_map.count() != expected.profiles.len + 1) return error.DatabaseChanged;
        if (self.persisted.count() != expected.totalItems()) return error.DatabaseChanged;

        // Verify @shared exists at position 0 and every profile matches in (position, id) order.
        const shared_scope = self.prior_scopes_map.get(scope_id) orelse return error.DatabaseChanged;
        if (shared_scope.name.len != 0 or shared_scope.channel.len != 0 or shared_scope.position != 0)
            return error.DatabaseChanged;

        const ordered_scopes = try allocator.alloc(SavedScope, expected.profiles.len);
        defer allocator.free(ordered_scopes);
        var profile_count: usize = 0;
        for (self.prior_scopes_map.values()) |sc| {
            if (eql(u8, sc.id, scope_id)) continue;
            if (sc.position < 0) return error.DatabaseChanged;
            if (profile_count == ordered_scopes.len) return error.DatabaseChanged;
            ordered_scopes[profile_count] = sc;
            profile_count += 1;
        }
        if (profile_count != expected.profiles.len) return error.DatabaseChanged;
        std.mem.sort(SavedScope, ordered_scopes, {}, struct {
            fn less(_: void, a: SavedScope, b: SavedScope) bool {
                if (a.position != b.position) return a.position < b.position;
                return std.mem.lessThan(u8, a.id, b.id);
            }
        }.less);

        var total_bytes: usize = 0;
        for (ordered_scopes, expected.profiles) |saved, want| {
            if (!eql(u8, saved.id, want.id) or !eql(u8, saved.name, want.name) or !eql(u8, saved.channel, want.channel))
                return error.DatabaseChanged;
            if (compute_text_bytes) total_bytes += try types.profileTextBytes(want.name, want.channel);
        }

        total_bytes += try self.verifyScopeItems(scope_id, expected.shared_items, compute_text_bytes);
        for (expected.profiles, 0..) |profile, i| {
            total_bytes += try self.verifyScopeItems(profile.id, expected.profileItems(i), compute_text_bytes);
        }
        return total_bytes;
    }

    fn verifyScopeItems(self: *const SyncState, target_scope: []const u8, expected: chunked_scope.ScopeItems, compute_text_bytes: bool) !usize {
        const expected_len = expected.len();
        const actual_len = if (self.scope_stats.get(target_scope)) |st| st.total else 0;
        if (actual_len != expected_len) return error.DatabaseChanged;
        var prev_rank: i64 = 0;
        var bytes: usize = 0;
        var it = expected.chunks();
        while (it.next()) |chunk| {
            for (chunk) |want| {
                const saved = self.persisted.get(want.id) orelse return error.DatabaseChanged;
                if (!eql(u8, saved.scope_id, target_scope) or saved.rank <= prev_rank or
                    saved.item.slot != want.slot or !eql(u8, saved.item.name, want.name) or
                    !eql(u8, saved.item.text, want.text))
                    return error.DatabaseChanged;
                prev_rank = saved.rank;
                if (compute_text_bytes) bytes += try types.itemTextBytes(want.name, want.text);
            }
        }
        return bytes;
    }
};

pub fn loadSyncState(allocator: Allocator, db: *sqlite.Connection, expected_items: usize) !SyncState {
    var state: SyncState = .{
        .arena = std.heap.ArenaAllocator.init(allocator),
    };
    errdefer state.deinit();
    const scratch = state.arena.allocator();
    if (expected_items > 0) try state.persisted.ensureTotalCapacity(scratch, @intCast(expected_items));

    var prior_scopes = try db.acquireById(.select_scopes_sync);
    defer prior_scopes.close();
    while (try prior_scopes.next()) {
        const saved: SavedScope = .{
            .id = try scratch.dupe(u8, try prior_scopes.rawText(0)),
            .name = try scratch.dupe(u8, try prior_scopes.rawText(1)),
            .channel = try scratch.dupe(u8, try prior_scopes.rawText(2)),
            .position = try prior_scopes.int(3),
            .channel_is_null = try prior_scopes.int(4) == 1,
        };
        const gop = try state.prior_scopes_map.getOrPut(scratch, saved.id);
        if (gop.found_existing) state.duplicate_scope = true;
        gop.value_ptr.* = saved;
    }

    var old = try db.acquireById(.select_items_sync);
    defer old.close();
    var last_scope_id: []const u8 = "";
    var last_stats: ?*ScopeSyncStats = null;
    while (try old.next()) {
        const rowid = try old.int(0);
        const raw_id = try old.rawText(1);
        const raw_scope = try old.rawText(2);
        const rank = try old.int(3);
        const raw_name = try old.rawText(4);
        const raw_text = try old.rawText(5);
        const slot = std.math.cast(u8, try old.int(6)) orelse return error.InvalidSlot;

        const saved_scope = if (last_stats != null and eql(u8, raw_scope, last_scope_id))
            last_scope_id
        else blk: {
            const resolved = state.prior_scopes_map.getKey(raw_scope) orelse if (eql(u8, raw_scope, scope_id)) scope_id else try scratch.dupe(u8, raw_scope);
            last_scope_id = resolved;
            last_stats = (try state.scope_stats.getOrPutValue(scratch, resolved, .{})).value_ptr;
            break :blk resolved;
        };
        const copied = try types.copyItemContiguous(scratch, .{
            .id = raw_id,
            .name = raw_name,
            .text = raw_text,
            .slot = slot,
        });
        const gop = try state.persisted.getOrPut(scratch, copied.id);
        if (gop.found_existing) state.duplicate_item = true;
        gop.value_ptr.* = .{
            .rowid = rowid,
            .item = copied,
            .scope_id = saved_scope,
            .rank = rank,
        };
        last_stats.?.total += 1;
        if (rank <= 0) last_stats.?.all_positive = false;
        if (rank > last_stats.?.max_rank) last_stats.?.max_rank = rank;
        if (rank < state.min_rank) state.min_rank = rank;
    }
    return state;
}

pub fn writeLibrary(allocator: Allocator, db: *sqlite.Connection, data: chunked_scope.ChunkedData) !void {
    var state = try loadSyncState(allocator, db, data.totalItems());
    defer state.deinit();
    try writeLibraryWithState(allocator, db, data, &state);
}

pub fn writeLibraryWithState(allocator: Allocator, db: *sqlite.Connection, data: chunked_scope.ChunkedData, state: *SyncState) !void {
    const scratch = state.arena.allocator();
    const persisted = &state.persisted;
    const prior_scopes_map = &state.prior_scopes_map;
    const scope_stats = &state.scope_stats;

    var desired_scopes: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer desired_scopes.deinit(allocator);
    try desired_scopes.ensureTotalCapacity(allocator, @intCast(data.profiles.len));
    for (data.profiles) |profile| desired_scopes.putAssumeCapacity(profile.id, profile.channel);
    {
        // Release old channel values before an exchange of two UNIQUE bindings.
        var release: ?sqlite.Statement = null;
        defer if (release) |*stmt| stmt.close();
        for (prior_scopes_map.values()) |*prior| {
            const desired = desired_scopes.get(prior.id) orelse "";
            if (prior.channel.len != 0 and !eql(u8, desired, prior.channel)) {
                if (release == null) release = try db.acquireById(.release_scope_channel);
                try release.?.run(&.{.{ .text = prior.id }});
                prior.released = true;
            }
        }
    }
    try upsertScopes(db, data.profiles, prior_scopes_map);

    // Mark retained items once and cache the lookup pointers so appendItemChanges avoids a second 10k HashMap probe.
    var matched_count: usize = 0;
    const shared_matched = try scratch.alloc(?*const SavedItem, data.shared_items.len());
    {
        var idx: usize = 0;
        var it = data.shared_items.chunks();
        while (it.next()) |chunk| {
            for (chunk) |item| {
                if (persisted.getPtr(item.id)) |saved| {
                    saved.matched = true;
                    matched_count += 1;
                    if (!eql(u8, saved.scope_id, scope_id)) {
                        if (scope_stats.getPtr(saved.scope_id)) |st| st.moved_out += 1;
                    }
                    shared_matched[idx] = saved;
                } else {
                    shared_matched[idx] = null;
                }
                idx += 1;
            }
        }
    }
    const profile_matched = try scratch.alloc([]?*const SavedItem, data.profiles.len);
    for (data.profiles, 0..) |profile, pi| {
        const scope_items = data.profileItems(pi);
        const matches = try scratch.alloc(?*const SavedItem, scope_items.len());
        var idx: usize = 0;
        var it = scope_items.chunks();
        while (it.next()) |chunk| {
            for (chunk) |item| {
                if (persisted.getPtr(item.id)) |saved| {
                    saved.matched = true;
                    matched_count += 1;
                    if (!eql(u8, saved.scope_id, profile.id)) {
                        if (scope_stats.getPtr(saved.scope_id)) |st| st.moved_out += 1;
                    }
                    matches[idx] = saved;
                } else {
                    matches[idx] = null;
                }
                idx += 1;
            }
        }
        profile_matched[pi] = matches;
    }

    if (persisted.count() > 0 and matched_count == 0) {
        // Full replacement: remove all prior items in a single SQL statement.
        try db.runId(.delete_all_items, &.{});
        var stats_it = scope_stats.valueIterator();
        while (stats_it.next()) |st| st.deleted = st.total;
    } else {
        const queries = @import("queries.zig");
        var delete_batch_ids: [queries.delete_batch_size]sqlite.Value = undefined;
        var batch_len: usize = 0;
        var delete_batch: ?sqlite.Statement = null;
        defer if (delete_batch) |*stmt| stmt.close();
        var delete_item: ?sqlite.Statement = null;
        defer if (delete_item) |*stmt| stmt.close();
        var prior_items = persisted.iterator();
        while (prior_items.next()) |entry| {
            if (entry.value_ptr.matched) continue;
            if (scope_stats.getPtr(entry.value_ptr.scope_id)) |st| st.deleted += 1;
            delete_batch_ids[batch_len] = .{ .text = entry.key_ptr.* };
            batch_len += 1;
            if (batch_len == queries.delete_batch_size) {
                if (delete_batch == null) delete_batch = try db.acquireById(.delete_items_batch);
                try delete_batch.?.run(&delete_batch_ids);
                batch_len = 0;
            }
        }
        if (batch_len >= 4) {
            for (delete_batch_ids[batch_len..]) |*pad| pad.* = delete_batch_ids[0];
            if (delete_batch == null) delete_batch = try db.acquireById(.delete_items_batch);
            try delete_batch.?.run(&delete_batch_ids);
        } else if (batch_len != 0) {
            delete_item = try db.acquireById(.delete_item_by_id);
            for (delete_batch_ids[0..batch_len]) |val| {
                try delete_item.?.run(&.{val});
            }
        }
    }

    var bulk_stage_scopes: std.ArrayList([]const u8) = .empty;
    defer bulk_stage_scopes.deinit(allocator);
    var stage_ops: std.ArrayList(StageOp) = .empty;
    defer stage_ops.deinit(allocator);
    var pos_changes: std.ArrayList(PosChange) = .empty;
    defer pos_changes.deinit(allocator);
    var full_changes: std.ArrayList(ItemChange) = .empty;
    defer full_changes.deinit(allocator);
    var ranks_buf: std.ArrayList(i64) = .empty;
    defer ranks_buf.deinit(allocator);
    var lis_bufs: LisScratch = .{};
    defer lis_bufs.deinit(allocator);

    try appendItemChanges(allocator, &ranks_buf, &lis_bufs, scope_stats.get(scope_id), &bulk_stage_scopes, &stage_ops, &pos_changes, &full_changes, scope_id, data.shared_items, shared_matched);
    for (data.profiles, 0..) |profile, pi| {
        try appendItemChanges(allocator, &ranks_buf, &lis_bufs, scope_stats.get(profile.id), &bulk_stage_scopes, &stage_ops, &pos_changes, &full_changes, profile.id, data.profileItems(pi), profile_matched[pi]);
    }

    try applyItemChanges(allocator, db, persisted, @min(@as(i64, 0), state.min_rank), bulk_stage_scopes.items, stage_ops.items, pos_changes.items, full_changes.items);

    {
        var delete_scope: ?sqlite.Statement = null;
        defer if (delete_scope) |*stmt| stmt.close();
        for (prior_scopes_map.values()) |prior| {
            if (!eql(u8, prior.id, scope_id) and !desired_scopes.contains(prior.id)) {
                if (delete_scope == null) delete_scope = try db.acquireById(.delete_scope_by_id);
                try delete_scope.?.run(&.{.{ .text = prior.id }});
            }
        }
    }
}

fn scopeMatches(prior: SavedScope, name: []const u8, channel: []const u8, position: i64) bool {
    return !prior.released and prior.position == position and
        eql(u8, prior.name, name) and eql(u8, prior.channel, channel) and
        prior.channel_is_null == (channel.len == 0);
}

fn upsertScopes(db: *sqlite.Connection, profiles: []const Profile, prior_scopes: *const std.StringArrayHashMapUnmanaged(SavedScope)) !void {
    const shared_unchanged = if (prior_scopes.get(scope_id)) |prior| scopeMatches(prior, "", "", 0) else false;
    var write: ?sqlite.Statement = null;
    defer if (write) |*stmt| stmt.close();
    if (!shared_unchanged) {
        write = try db.acquireById(.upsert_scope);
        try write.?.run(&.{ .{ .text = scope_id }, .{ .text = "" }, .{ .text = "" }, .{ .int = 0 } });
    }
    for (profiles, 1..) |profile, i| {
        const position: i64 = @intCast(i);
        if (prior_scopes.get(profile.id)) |prior| {
            if (scopeMatches(prior, profile.name, profile.channel, position)) continue;
        }
        if (write == null) write = try db.acquireById(.upsert_scope);
        try write.?.run(&.{
            .{ .text = profile.id },      .{ .text = profile.name },
            .{ .text = profile.channel }, .{ .int = position },
        });
    }
}

const LisScratch = struct {
    known_pos: std.ArrayList(usize) = .empty,
    known_val: std.ArrayList(i64) = .empty,
    tails_val: std.ArrayList(i64) = .empty,
    tails_idx: std.ArrayList(usize) = .empty,
    prev_idx: std.ArrayList(usize) = .empty,
    pinned: std.ArrayList(bool) = .empty,

    fn deinit(self: *LisScratch, allocator: Allocator) void {
        self.known_pos.deinit(allocator);
        self.known_val.deinit(allocator);
        self.tails_val.deinit(allocator);
        self.tails_idx.deinit(allocator);
        self.prev_idx.deinit(allocator);
        self.pinned.deinit(allocator);
    }
};

fn applyItemChanges(
    allocator: Allocator,
    db: *sqlite.Connection,
    persisted: *const std.StringHashMapUnmanaged(SavedItem),
    stage_base: i64,
    bulk_stage_scopes: []const []const u8,
    stage_ops: []const StageOp,
    pos_changes: []PosChange,
    full_changes: []const ItemChange,
) !void {
    const queries = @import("queries.zig");
    if (bulk_stage_scopes.len == 0 and stage_ops.len == 0 and pos_changes.len == 0 and full_changes.len == 0) return;
    if (bulk_stage_scopes.len != 0) {
        var bulk_stage = try db.acquireById(.stage_scope_positions_bulk);
        defer bulk_stage.close();
        for (bulk_stage_scopes) |target_scope| {
            try bulk_stage.run(&.{.{ .text = target_scope }});
        }
    }
    if (stage_ops.len != 0) {
        var clear_slot: ?sqlite.Statement = null;
        defer if (clear_slot) |*stmt| stmt.close();
        var stage: ?sqlite.Statement = null;
        defer if (stage) |*stmt| stmt.close();

        // Guard against saturating subtraction collisions when external DB has ranks near minInt(i64).
        const near_min = stage_base <= std.math.minInt(i64) + @as(i64, @intCast(stage_ops.len));
        var used_neg: std.AutoHashMapUnmanaged(i64, void) = .empty;
        defer used_neg.deinit(allocator);
        var next_free_neg: i64 = -1;
        if (near_min) {
            var it = persisted.valueIterator();
            while (it.next()) |saved| {
                if (saved.rank <= 0) try used_neg.put(allocator, saved.rank, {});
            }
        }

        for (stage_ops, 1..) |op, i| {
            if (op.clear_slot) {
                if (clear_slot == null) clear_slot = try db.acquireById(.stage_clear_slot);
                try clear_slot.?.run(&.{.{ .text = op.id }});
            }
            if (op.stage_rank) {
                if (stage == null) stage = try db.acquireById(.stage_item);
                const stage_rank: i64 = if (!near_min)
                    stage_base - @as(i64, @intCast(i))
                else blk: {
                    while (used_neg.contains(next_free_neg)) {
                        next_free_neg -= 1;
                    }
                    const chosen = next_free_neg;
                    next_free_neg -= 1;
                    break :blk chosen;
                };
                try stage.?.run(&.{ .{ .int = stage_rank }, .{ .text = op.id } });
            }
        }
    }
    if (pos_changes.len != 0) {
        // Sort by rowid ascending so SQLite visits the primary B-tree sequentially in batched CTE updates.
        if (pos_changes.len > 1) {
            std.mem.sort(PosChange, pos_changes, {}, struct {
                fn less(_: void, a: PosChange, b: PosChange) bool {
                    return a.rowid < b.rowid;
                }
            }.less);
        }
        var write_pos: ?sqlite.Statement = null;
        defer if (write_pos) |*stmt| stmt.close();
        var write_pos_250: ?sqlite.Statement = null;
        defer if (write_pos_250) |*stmt| stmt.close();

        var idx: usize = 0;
        while (idx < pos_changes.len) {
            if (db.supports_update_from != false and idx + types.position_batch_size <= pos_changes.len) {
                if (write_pos_250 == null) {
                    const prev_code = db.last_code;
                    if (db.acquireById(.update_item_positions_250)) |stmt| {
                        db.supports_update_from = true;
                        write_pos_250 = stmt;
                    } else |err| {
                        // Only treat SQLITE_ERROR syntax/feature rejection as unsupported UPDATE FROM;
                        // propagate I/O, corruption, lock, or OOM errors immediately.
                        if (err != error.OutOfMemory and db.isGenericError()) {
                            db.last_code = prev_code;
                            db.supports_update_from = false;
                        } else {
                            return err;
                        }
                    }
                }
                if (write_pos_250) |*batch| {
                    var values: [types.position_batch_size * 2]sqlite.Value = undefined;
                    for (pos_changes[idx .. idx + types.position_batch_size], 0..) |entry, k| {
                        values[k * 2] = .{ .int = entry.rowid };
                        values[k * 2 + 1] = .{ .int = entry.rank };
                    }
                    try batch.run(&values);
                    idx += types.position_batch_size;
                    continue;
                }
            }
            if (write_pos == null) write_pos = try db.acquireById(.update_item_position_rowid);
            try write_pos.?.run(&.{ .{ .int = pos_changes[idx].rank }, .{ .int = pos_changes[idx].rowid } });
            idx += 1;
        }
    }
    if (full_changes.len != 0) {
        var write_full_batch: ?sqlite.Statement = null;
        defer if (write_full_batch) |*stmt| stmt.close();
        var write_full: ?sqlite.Statement = null;
        defer if (write_full) |*stmt| stmt.close();

        var idx: usize = 0;
        while (idx + queries.upsert_batch_size <= full_changes.len) : (idx += queries.upsert_batch_size) {
            if (write_full_batch == null) write_full_batch = try db.acquireById(.upsert_items_batch);
            var values: [queries.upsert_batch_size * 6]sqlite.Value = undefined;
            for (full_changes[idx .. idx + queries.upsert_batch_size], 0..) |change, k| {
                values[k * 6 + 0] = .{ .text = change.item.id };
                values[k * 6 + 1] = .{ .text = change.scope_id };
                values[k * 6 + 2] = .{ .int = change.rank };
                values[k * 6 + 3] = .{ .text = change.item.name };
                values[k * 6 + 4] = .{ .text = change.item.text };
                values[k * 6 + 5] = .{ .int = change.item.slot };
            }
            try write_full_batch.?.run(&values);
        }
        while (idx < full_changes.len) : (idx += 1) {
            if (write_full == null) write_full = try db.acquireById(.upsert_item);
            const change = full_changes[idx];
            try write_full.?.run(&.{
                .{ .text = change.item.id },   .{ .text = change.scope_id },  .{ .int = change.rank },
                .{ .text = change.item.name }, .{ .text = change.item.text }, .{ .int = change.item.slot },
            });
        }
    }
}

fn appendItemChanges(
    allocator: Allocator,
    ranks_buf: *std.ArrayList(i64),
    lis: *LisScratch,
    stats: ?ScopeSyncStats,
    bulk_stage_scopes: *std.ArrayList([]const u8),
    stage_ops: *std.ArrayList(StageOp),
    pos_changes: *std.ArrayList(PosChange),
    full_changes: *std.ArrayList(ItemChange),
    target: []const u8,
    items: chunked_scope.ScopeItems,
    prevs: []const ?*const SavedItem,
) !void {
    const item_count = items.len();
    if (item_count == 0) return;
    try ranks_buf.resize(allocator, item_count);
    const ranks = ranks_buf.items;

    var ordered = true;
    var last: i64 = 0;
    var known_count: usize = 0;
    for (prevs, ranks) |previous, *rank| {
        rank.* = if (previous != null and eql(u8, previous.?.scope_id, target) and previous.?.rank > 0) previous.?.rank else 0;
        if (rank.* != 0) {
            if (rank.* <= last) ordered = false;
            last = rank.*;
            known_count += 1;
        }
    }

    if (!ordered) {
        // Compute strict Longest Increasing Subsequence (O(N log N)) over existing positive ranks so
        // single-item moves keep the remaining N-1 items at their existing DB ranks instead of rewriting all N rows.
        lis.known_pos.clearRetainingCapacity();
        lis.known_val.clearRetainingCapacity();
        try lis.known_pos.ensureTotalCapacity(allocator, known_count);
        try lis.known_val.ensureTotalCapacity(allocator, known_count);
        for (ranks, 0..) |rank, idx| {
            if (rank != 0) {
                lis.known_pos.appendAssumeCapacity(idx);
                lis.known_val.appendAssumeCapacity(rank);
            }
        }
        const klen = lis.known_val.items.len;
        const none = std.math.maxInt(usize);
        lis.tails_val.clearRetainingCapacity();
        lis.tails_idx.clearRetainingCapacity();
        try lis.prev_idx.resize(allocator, klen);
        try lis.pinned.resize(allocator, klen);
        @memset(lis.pinned.items, false);

        for (lis.known_val.items, 0..) |val, ki| {
            // Binary search for first tail >= val (strictly increasing subsequence).
            var lo: usize = 0;
            var hi: usize = lis.tails_val.items.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (lis.tails_val.items[mid] < val) lo = mid + 1 else hi = mid;
            }
            lis.prev_idx.items[ki] = if (lo > 0) lis.tails_idx.items[lo - 1] else none;
            if (lo == lis.tails_val.items.len) {
                try lis.tails_val.append(allocator, val);
                try lis.tails_idx.append(allocator, ki);
            } else {
                lis.tails_val.items[lo] = val;
                lis.tails_idx.items[lo] = ki;
            }
        }
        if (lis.tails_idx.items.len != 0) {
            var cur = lis.tails_idx.items[lis.tails_idx.items.len - 1];
            while (cur != none) {
                lis.pinned.items[cur] = true;
                cur = lis.prev_idx.items[cur];
            }
        }
        for (lis.known_pos.items, lis.pinned.items) |pos, keep| {
            if (!keep) ranks[pos] = 0;
        }
    }

    // Fill all unpinned (rank == 0) runs between strictly ascending pinned ranks using even gap spacing.
    last = 0;
    var pos: usize = 0;
    var renumber = false;
    while (pos < item_count) {
        if (ranks[pos] != 0) {
            if (ranks[pos] <= last) {
                renumber = true;
                break;
            }
            last = ranks[pos];
            pos += 1;
            continue;
        }
        const run_start = pos;
        while (pos < item_count and ranks[pos] == 0) : (pos += 1) {}
        const run_len = pos - run_start;
        if (pos < item_count) {
            const next_pinned = ranks[pos];
            if (next_pinned <= last) {
                renumber = true;
                break;
            }
            var cur_last = last;
            for (0..run_len) |k| {
                const remaining: i64 = @intCast(run_len - k);
                const step = @divFloor(next_pinned - cur_last, remaining + 1);
                const assigned = cur_last + step;
                if (assigned <= cur_last or assigned >= next_pinned) {
                    renumber = true;
                    break;
                }
                ranks[run_start + k] = assigned;
                cur_last = assigned;
            }
            if (renumber) break;
            last = cur_last;
        } else {
            var cur_last = last;
            for (run_start..item_count) |j| {
                const assigned = cur_last +| types.rank_step;
                if (assigned <= cur_last) {
                    renumber = true;
                    break;
                }
                ranks[j] = assigned;
                cur_last = assigned;
            }
            if (renumber) break;
            last = cur_last;
        }
    }
    if (renumber) {
        for (ranks, 1..) |*entry, i| entry.* = @as(i64, @intCast(i)) * types.rank_step;
    }

    var staged_rank_count: usize = 0;
    for (prevs, ranks) |previous, rank| {
        if (previous) |old| {
            if (eql(u8, old.scope_id, target) and old.rank != rank) staged_rank_count += 1;
        }
    }

    const use_bulk_reorder = if (stats) |st|
        st.all_positive and st.moved_out == 0 and staged_rank_count >= 16 and staged_rank_count * 2 >= (st.total - st.deleted)
    else
        false;

    if (use_bulk_reorder) {
        const st = stats.?;
        const needed_span = @as(i64, @intCast(item_count)) *| types.rank_step;
        const can_use_disjoint = st.max_rank >= 0 and
            st.max_rank < @divTrunc(std.math.maxInt(i64), 2) and
            (std.math.maxInt(i64) - st.max_rank) > needed_span +| types.rank_step;
        if (can_use_disjoint) {
            // Assign strictly higher disjoint positive ranks (> max_rank) so all UNIQUE(scope_id,position)
            // updates succeed in a single write pass with zero negative staging!
            for (ranks, 1..) |*rank, i| {
                rank.* = st.max_rank + @as(i64, @intCast(i)) * types.rank_step;
            }
        } else {
            // Near i64 max: fall back to bulk negative staging and compact positive ranks from rank_step.
            try bulk_stage_scopes.append(allocator, target);
            for (ranks, 1..) |*rank, i| {
                rank.* = @as(i64, @intCast(i)) * types.rank_step;
            }
        }
        try pos_changes.ensureUnusedCapacity(allocator, item_count);
        var idx: usize = 0;
        var it = items.chunks();
        while (it.next()) |chunk| {
            for (chunk) |item| {
                const previous = prevs[idx];
                const rank = ranks[idx];
                idx += 1;
                if (previous) |old| {
                    if (eql(u8, target, old.scope_id)) {
                        const slot_changed = old.item.slot != item.slot;
                        const text_changed = !eql(u8, old.item.name, item.name) or !eql(u8, old.item.text, item.text);
                        if (!slot_changed and !text_changed) {
                            pos_changes.appendAssumeCapacity(.{ .rowid = old.rowid, .rank = rank });
                        } else {
                            if (old.item.slot != 0 and slot_changed) {
                                try stage_ops.append(allocator, .{ .id = item.id, .clear_slot = true, .stage_rank = false });
                            }
                            try full_changes.append(allocator, .{
                                .item = item,
                                .scope_id = target,
                                .rank = rank,
                            });
                        }
                        continue;
                    }
                    try stage_ops.append(allocator, .{ .id = item.id, .clear_slot = false, .stage_rank = true });
                }
                try full_changes.append(allocator, .{
                    .item = item,
                    .scope_id = target,
                    .rank = rank,
                });
            }
        }
        return;
    }

    const all_positive = if (stats) |st| st.all_positive else true;
    var idx: usize = 0;
    var it = items.chunks();
    while (it.next()) |chunk| {
        for (chunk) |item| {
            const previous = prevs[idx];
            const rank = ranks[idx];
            idx += 1;
            const same_scope = previous != null and eql(u8, target, previous.?.scope_id);
            const rank_changed = !same_scope or previous.?.rank != rank;
            const slot_changed = !same_scope or previous.?.item.slot != item.slot;
            const text_changed = previous == null or !eql(u8, previous.?.item.name, item.name) or !eql(u8, previous.?.item.text, item.text);
            if (!rank_changed and !slot_changed and !text_changed) continue;
            if (previous) |old| {
                // Stage any moved row whose *old* rank is targeted by a row in `ranks` (strictly ascending),
                // so the holder vacates `old.rank` before any insert or update claims it.
                const needs_stage_rank = if (!rank_changed)
                    false
                else if (!same_scope or !all_positive)
                    true
                else
                    std.sort.binarySearch(i64, ranks, old.rank, struct {
                        fn order(key: i64, mid: i64) std.math.Order {
                            return std.math.order(key, mid);
                        }
                    }.order) != null;
                const needs_clear_slot = !needs_stage_rank and slot_changed and old.item.slot != 0;
                if (needs_stage_rank or needs_clear_slot) {
                    try stage_ops.append(allocator, .{
                        .id = item.id,
                        .clear_slot = needs_clear_slot,
                        .stage_rank = needs_stage_rank,
                    });
                }
            }
            const pos_only = same_scope and !slot_changed and !text_changed and item.slot == 0;
            if (pos_only) {
                try pos_changes.append(allocator, .{ .rowid = previous.?.rowid, .rank = rank });
            } else {
                try full_changes.append(allocator, .{
                    .item = item,
                    .scope_id = target,
                    .rank = rank,
                });
            }
        }
    }
}
