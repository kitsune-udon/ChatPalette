//! Level 4 Storage facade: DB5 transactions (`TxCoordinator`), sealed delta/import commits, and JSON2 backup verification.
const std = @import("std");
const builtin = @import("builtin");
const spec_constants = @import("spec_constants");
const types = @import("types.zig");
const ops = @import("ops.zig");
const chunked_scope = @import("chunked_scope.zig");
const validator = @import("validator.zig");
const snapshot_mod = @import("snapshot.zig");
const sqlite = @import("sqlite.zig");
const registrations = @import("registration.zig");
const exchange = @import("exchange.zig");
const recovery = @import("recovery.zig");
const library = @import("library.zig");
const delta = @import("delta.zig");
const sync = @import("sync.zig");

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Action = types.Action;
pub const ChunkedScope = chunked_scope.ChunkedScope;
pub const ChunkedData = chunked_scope.ChunkedData;
pub const ScopeItems = chunked_scope.ScopeItems;
pub const Data = types.Data;
pub const Item = types.Item;
pub const Preferences = types.Preferences;
pub const Profile = types.Profile;
pub const Registration = types.Registration;
pub const Snapshot = snapshot_mod.Snapshot;
pub const LibraryOrigin = types.LibraryOrigin;
pub const LibraryView = snapshot_mod.LibraryView;
pub const ValidatedImport = exchange.ValidatedImport;
pub const sqlite_api = sqlite;
pub const RejectedClose = sqlite.RejectedClose;
pub const action_count = types.action_count;
pub const default_shortcut_keys = types.default_shortcut_keys;
pub const validatePreferences = types.validatePreferences;
pub const validate = validator.validate;
pub const backupForReset = recovery.backupForReset;
pub const LibraryHistory = library.History;
pub const ItemCommand = ops.ItemCommand;
pub const UndoDescription = ops.UndoDescription;
pub const ProfileCommand = ops.ProfileCommand;

pub const application_id = spec_constants.db_application_id;
pub const schema_version = spec_constants.db_schema_version;
pub const json_format_version = exchange.format_version;
pub const max_profiles = types.max_profiles;
pub const max_items = types.max_items;
pub const max_text_bytes = types.max_text_bytes;
pub const max_file_bytes = types.max_file_bytes;
const LibraryRevision = types.LibraryRevision;

comptime {
    if (@typeInfo(@FieldType(LibraryHistory, "entries")).array.len != spec_constants.undo_limit) @compileError("undo_limit mismatch");
}

pub const FailureCodes = struct {
    original: c_int,
    rollback: ?c_int,
    close: ?c_int,
};

/// Encapsulates all DB5 revision, schema-cache, write-accounting, and transaction state transitions.
const TxCoordinator = struct {
    const StandardTableCache = struct {
        schema: i64,
        temp_schema: i64,
        standard: bool,
    };

    data_version: ?i64 = null,
    format_verified_version: ?i64 = null,
    non_library_writes: i64 = 0,
    prefs_generation: u64 = 0,
    standard_tables: ?StandardTableCache = null,
    normalized_scopes_revision: ?LibraryRevision = null,

    fn readRevision(self: *const TxCoordinator, db: *sqlite.Connection, version: i64) !LibraryRevision {
        return self.readRevisionWithWrites(db, version, try db.totalChanges());
    }

    fn readRevisionWithWrites(self: *const TxCoordinator, db: *sqlite.Connection, version: i64, total_writes: i64) !LibraryRevision {
        var revision = try sync.readLibraryRevisionWithWrites(db, version, total_writes);
        revision.writes -= self.non_library_writes;
        return revision;
    }

    fn readRevisionAfterDml(self: *const TxCoordinator, db: *sqlite.Connection, prior: LibraryRevision) !LibraryRevision {
        return .{
            .data_version = prior.data_version,
            .writes = (try db.totalChanges()) - self.non_library_writes,
            .schema = prior.schema,
            .temp_schema = prior.temp_schema,
        };
    }

    fn hasStandardLibraryTablesCached(self: *TxCoordinator, db: *sqlite.Connection, revision: LibraryRevision) !bool {
        if (self.standard_tables) |cached| {
            if (cached.schema == revision.schema and cached.temp_schema == revision.temp_schema)
                return cached.standard;
        }
        const standard = try sync.hasStandardLibraryTables(db);
        self.standard_tables = .{
            .schema = revision.schema,
            .temp_schema = revision.temp_schema,
            .standard = standard,
        };
        return standard;
    }

    fn hasNormalizedScopesCached(self: *const TxCoordinator, db: *sqlite.Connection, before: ChunkedData, revision: LibraryRevision) !bool {
        if (self.normalized_scopes_revision) |known| {
            if (std.meta.eql(known, revision)) return true;
        }
        return sync.normalizedTextScopes(db, before.preferences.input_profile_id);
    }

    fn noteLoad(self: *TxCoordinator, version: i64, revision: LibraryRevision, scopes_normalized: bool) void {
        self.data_version = version;
        self.format_verified_version = version;
        self.normalized_scopes_revision = if (scopes_normalized) revision else null;
    }

    fn noteDeltaCommit(self: *TxCoordinator, revision: LibraryRevision) void {
        self.normalized_scopes_revision = revision;
    }

    fn noteNonLibraryWrite(self: *TxCoordinator, standard_tables: bool, writes_before: i64, writes_after: i64) void {
        if (standard_tables) self.non_library_writes += writes_after - writes_before;
    }

    fn absorbRolledBackWrites(self: *TxCoordinator, db: *sqlite.Connection, writes_before: i64) void {
        db.rollback();
        if (!db.unusable) {
            if (db.totalChanges()) |after| {
                self.non_library_writes += after - writes_before;
            } else |_| {}
        }
    }
};

pub const Store = struct {
    allocator: Allocator,
    db: sqlite.Connection,
    path: []u8,
    connection_id: u128,
    tx: TxCoordinator = .{},
    registration_revision: u64 = 0,
    configured: bool = false,
    closed: bool = false,
    test_fast_mode: bool = false,
    max_file_bytes_limit: u64 = types.max_file_bytes,

    /// The caller creates the parent directory and handles any explicit recovery prompt.
    pub fn open(allocator: Allocator, path: []const u8) !Store {
        return openReporting(allocator, path, null);
    }

    pub fn openReporting(allocator: Allocator, path: []const u8, rejected: ?*?RejectedClose) !Store {
        return openWithOptions(allocator, path, rejected, types.max_file_bytes, false);
    }

    /// Fast test-only Store using `journal_mode=MEMORY` + `synchronous=OFF`. Compile-time banned outside `builtin.is_test`.
    pub fn openForTest(allocator: Allocator, path: []const u8) !Store {
        if (!builtin.is_test) @compileError("Store.openForTest is only available in tests");
        return openWithOptions(allocator, path, null, types.max_file_bytes, true);
    }

    /// Test-only Store with a custom file size / page limit for fast boundary verification.
    pub fn openWithLimitForTest(allocator: Allocator, path: []const u8, max_bytes: u64) !Store {
        if (!builtin.is_test) @compileError("Store.openWithLimitForTest is only available in tests");
        return openWithOptions(allocator, path, null, max_bytes, false);
    }

    fn openWithOptions(allocator: Allocator, path: []const u8, rejected: ?*?RejectedClose, max_bytes: u64, fast_mode: bool) !Store {
        try checkSizeWithLimit(allocator, path, true, rejected, max_bytes, fast_mode);
        var db = try sqlite.Connection.openReporting(allocator, path, .read_write, rejected);
        errdefer |cause| db.finish(cause, rejected);
        if (!fast_mode) try db.preserveWalOnClose();
        try sync.verifyFormat(&db, application_id, schema_version);
        const verified_version = try db.scalarIntId(.pragma_data_version, &.{});
        const owned_path = try allocator.dupe(u8, path);
        return .{
            .db = db,
            .allocator = allocator,
            .path = owned_path,
            .connection_id = std.crypto.random.int(u128),
            .tx = .{ .format_verified_version = verified_version },
            .test_fast_mode = fast_mode,
            .max_file_bytes_limit = max_bytes,
        };
    }

    pub fn isUsable(self: *const Store) bool {
        return !self.closed and !self.db.unusable;
    }

    pub fn dataVersion(self: *const Store) ?i64 {
        return self.tx.data_version;
    }

    pub fn close(self: *Store) void {
        self.finish(null, null);
    }

    pub fn finish(self: *Store, cause: ?anyerror, rejected: ?*?RejectedClose) void {
        if (self.closed) return;
        self.closed = true;
        self.db.finish(cause, rejected);
        self.allocator.free(self.path);
        self.path = &.{};
    }

    pub fn failureCodes(self: *const Store) FailureCodes {
        if (self.closed) return .{ .original = 0, .rollback = null, .close = null };
        return .{
            .original = self.db.last_code,
            .rollback = self.db.rollback_code,
            .close = self.db.recovery_close_code,
        };
    }

    const ReadTx = struct {
        store: *Store,
        observed_version: i64,
        active: bool = true,

        fn begin(store: *Store, check_version: bool) !ReadTx {
            try store.db.runId(.tx_begin, &.{});
            errdefer store.db.rollback();
            const observed = try store.db.scalarIntId(.pragma_data_version, &.{});
            if (check_version) {
                if (store.tx.data_version) |expected| {
                    if (observed != expected) return error.DatabaseChanged;
                }
            }
            if (store.tx.format_verified_version != observed) {
                try sync.verifyFormat(&store.db, application_id, schema_version);
                if (store.tx.data_version != null) store.tx.format_verified_version = observed;
            }
            return .{ .store = store, .observed_version = observed };
        }

        fn end(self: *ReadTx) void {
            if (!self.active) return;
            self.active = false;
            self.store.db.rollback();
        }
    };

    const WriteTx = struct {
        store: *Store,
        writes_before: i64,
        committed: bool = false,

        fn begin(store: *Store) !WriteTx {
            const writes_before = try store.beginWriteTracked();
            return .{ .store = store, .writes_before = writes_before };
        }

        fn commit(self: *WriteTx) !void {
            try self.store.db.runId(.tx_commit, &.{});
            self.committed = true;
        }

        fn deinit(self: *WriteTx) void {
            if (!self.committed) {
                self.store.tx.absorbRolledBackWrites(&self.store.db, self.writes_before);
                self.committed = true;
            }
        }
    };

    pub fn load(self: *Store, allocator: Allocator) !Snapshot {
        self.db.clearFailure();
        try checkSizeWithLimit(self.allocator, self.path, false, null, self.max_file_bytes_limit, self.test_fast_mode);
        var rtx = try ReadTx.begin(self, false);
        defer rtx.end();
        const version = rtx.observed_version;
        const revision = try self.tx.readRevision(&self.db, version);
        const standard_tables = try self.tx.hasStandardLibraryTablesCached(&self.db, revision);
        var text_bytes: usize = undefined;
        var scopes_normalized = false;
        var snapshot = try sync.readSnapshot(allocator, &self.db, application_id, schema_version, .{
            .text_bytes = &text_bytes,
            .scopes_normalized = &scopes_normalized,
            .standard_tables = standard_tables,
            .verify_format = false,
        });
        errdefer snapshot.deinit();
        rtx.end();
        if (self.db.unusable) return error.DatabaseClosedAfterRollbackFailure;
        if (!self.configured) {
            try configureWithOptions(self.allocator, &self.db, self.max_file_bytes_limit, self.test_fast_mode);
            self.configured = true;
            if (try self.db.scalarIntId(.pragma_data_version, &.{}) != version) return error.DatabaseChanged;
        }
        self.tx.noteLoad(version, revision, scopes_normalized);
        self.registration_revision +%= 1;
        snapshot.library_origin = .{
            .connection = self.connection_id,
            .revision = revision,
            .text_bytes = text_bytes,
            .prefs_generation = self.tx.prefs_generation,
        };
        return snapshot;
    }

    fn beginWrite(self: *Store) !void {
        self.db.clearFailure();
        if (self.tx.data_version == null) {
            var initial = try self.load(self.allocator);
            initial.deinit();
        }
        try self.db.runId(.tx_begin_immediate, &.{});
        errdefer self.db.rollback();
        const current = try self.db.scalarIntId(.pragma_data_version, &.{});
        if (current != self.tx.data_version.?) return error.DatabaseChanged;
        if (self.tx.format_verified_version != current) {
            try sync.verifyFormat(&self.db, application_id, schema_version);
            self.tx.format_verified_version = current;
        }
    }

    fn beginWriteTracked(self: *Store) !i64 {
        try self.beginWrite();
        return self.db.totalChanges() catch |err| {
            self.db.rollback();
            return err;
        };
    }

    /// Writes the complete snapshot. Prefer saveLibrary and savePreferences for edits
    /// that do not own the registration state.
    pub fn save(self: *Store, data: Data) !void {
        try self.saveDataChunked(ChunkedData.fromData(data), .complete);
    }

    pub fn saveLibrary(self: *Store, data: Data) !void {
        try self.saveDataChunked(ChunkedData.fromData(data), .library);
    }

    /// Commits a sealed `PreparedDelta` constructed exclusively by `LibraryHistory`.
    pub fn commitPreparedDelta(self: *Store, prepared: library.PreparedDelta) !?LibraryOrigin {
        return self.executeLibraryDelta(prepared.before, prepared.after, prepared.op);
    }

    pub fn executeLibraryDeltaForTest(self: *Store, before: *const Snapshot, after: ChunkedData, op: ?ops.LibraryOp) !?LibraryOrigin {
        if (!builtin.is_test) @compileError("executeLibraryDeltaForTest is only available in tests");
        return self.executeLibraryDelta(before, after, op);
    }

    fn executeLibraryDelta(self: *Store, before: *const Snapshot, after: ChunkedData, op: ?ops.LibraryOp) !?LibraryOrigin {
        self.db.clearFailure();
        const baseline = before.library_origin;
        if (baseline) |origin| {
            if (origin.connection != self.connection_id) return error.DatabaseChanged;
        }
        const prevalidated_bytes: ?usize = if (op == null)
            try validator.validatedTextBytesChunked(self.allocator, after)
        else
            null;

        var wtx = try WriteTx.begin(self);
        defer wtx.deinit();
        const revision = try self.tx.readRevisionWithWrites(&self.db, self.tx.data_version.?, wtx.writes_before);
        const standard_tables = try self.tx.hasStandardLibraryTablesCached(&self.db, revision);
        const before_chunked = before.chunkedData();
        var loaded_state: ?sync.SyncState = null;
        defer if (loaded_state) |*st| st.deinit();
        const old_bytes = if (standard_tables and baseline != null and std.meta.eql(baseline.?.revision, revision))
            baseline.?.text_bytes
        else checked: {
            var state = try sync.loadSyncState(self.allocator, &self.db, before_chunked.totalItems());
            errdefer state.deinit();
            const text_bytes = try state.verifyMatchesLibrary(self.allocator, &self.db, before_chunked, standard_tables and op != null);
            loaded_state = state;
            break :checked text_bytes;
        };

        const origin_prefs_gen: ?u64 = if (baseline) |b| b.prefs_generation else null;
        if (standard_tables and op != null and try self.tx.hasNormalizedScopesCached(&self.db, before_chunked, revision)) {
            const origin: LibraryOrigin = .{
                .connection = self.connection_id,
                .revision = revision,
                .text_bytes = old_bytes,
                .prefs_generation = origin_prefs_gen,
            };
            if (try delta.execute(
                .{
                    .allocator = self.allocator,
                    .db = &self.db,
                    .non_library_writes = self.tx.non_library_writes,
                    .use_savepoint = loaded_state != null,
                },
                before_chunked,
                after,
                op.?,
                origin,
            )) |committed| {
                try wtx.commit();
                self.tx.noteDeltaCommit(committed.revision);
                return committed;
            }
        }

        var revision_for_dml: ?LibraryRevision = revision;
        const text_bytes = if (prevalidated_bytes) |known|
            known
        else if (loaded_state != null)
            // Keep the already-loaded SyncState and active transaction so fallback avoids a second full DB scan.
            try validator.validatedTextBytesChunked(self.allocator, after)
        else blk: {
            // Baseline matched without a SyncState scan; release lock during full validation before starting full-sync.
            wtx.deinit();
            const validated = try validator.validatedTextBytesChunked(self.allocator, after);
            wtx = try WriteTx.begin(self);
            revision_for_dml = null;
            break :blk validated;
        };
        var committed: LibraryRevision = undefined;
        const reuse_state: ?*sync.SyncState = if (loaded_state) |*st| st else null;
        try self.saveDataInTransaction(&wtx, after, .library, &.{}, if (standard_tables) &committed else null, revision_for_dml, reuse_state);
        if (standard_tables) {
            self.tx.noteDeltaCommit(committed);
            return .{
                .connection = self.connection_id,
                .revision = committed,
                .text_bytes = text_bytes,
                .prefs_generation = origin_prefs_gen,
            };
        }
        return null;
    }

    const SaveScope = enum { library, complete };

    const CanonicalRegistrations = struct {
        items: []registrations.ValidatedPayload = &.{},

        fn deinit(self: CanonicalRegistrations, alloc: Allocator) void {
            for (self.items) |item| item.deinitOwned(alloc);
            if (self.items.len != 0) alloc.free(self.items);
        }
    };

    fn validateDataWithKnownBytes(self: *Store, data: ChunkedData, scope: SaveScope, known_text_bytes: ?usize) !struct { text_bytes: usize, regs: CanonicalRegistrations } {
        const text_bytes = known_text_bytes orelse try validator.validatedTextBytesChunked(self.allocator, data);
        if (scope != .complete or data.registrations.len == 0) {
            return .{ .text_bytes = text_bytes, .regs = .{} };
        }
        var browsers = std.StringHashMap(void).init(self.allocator);
        defer browsers.deinit();
        var canonical = try self.allocator.alloc(registrations.ValidatedPayload, data.registrations.len);
        var count: usize = 0;
        errdefer {
            for (canonical[0..count]) |item| item.deinitOwned(self.allocator);
            self.allocator.free(canonical);
        }
        var reg_bytes: usize = 0;
        for (data.registrations) |registration| {
            const validated = try registrations.validateAndCanonicalize(self.allocator, registration.payload_json);
            reg_bytes += validated.hydrated_len;
            if (reg_bytes > types.max_registrations_bytes) {
                validated.deinitOwned(self.allocator);
                return error.RegistrationsTooLarge;
            }
            if (!eql(u8, registration.browser, validated.browser)) {
                validated.deinitOwned(self.allocator);
                return error.InvalidRegistration;
            }
            if ((try browsers.getOrPut(registration.browser)).found_existing) {
                validated.deinitOwned(self.allocator);
                return error.DuplicateRegistration;
            }
            canonical[count] = validated;
            count += 1;
        }
        return .{ .text_bytes = text_bytes, .regs = .{ .items = canonical } };
    }

    fn saveDataChunked(self: *Store, chunked: ChunkedData, scope: SaveScope) !void {
        self.db.clearFailure();
        const validated = try self.validateDataWithKnownBytes(chunked, scope, null);
        defer validated.regs.deinit(self.allocator);
        _ = try self.saveValidatedData(chunked, scope, validated.regs.items, validated.text_bytes, false);
    }

    fn saveValidatedData(
        self: *Store,
        data: ChunkedData,
        scope: SaveScope,
        canonical_regs: []const registrations.ValidatedPayload,
        text_bytes: usize,
        return_origin: bool,
    ) !?LibraryOrigin {
        self.db.clearFailure();
        var wtx = try WriteTx.begin(self);
        defer wtx.deinit();
        var rev_before: ?LibraryRevision = null;
        const standard_tables = if (return_origin) blk: {
            const rev = try self.tx.readRevisionWithWrites(&self.db, self.tx.data_version.?, wtx.writes_before);
            rev_before = rev;
            break :blk try self.tx.hasStandardLibraryTablesCached(&self.db, rev);
        } else false;
        var committed: LibraryRevision = undefined;
        try self.saveDataInTransaction(
            &wtx,
            data,
            scope,
            canonical_regs,
            if (standard_tables) &committed else null,
            rev_before,
            null,
        );
        if (standard_tables) {
            self.tx.noteDeltaCommit(committed);
            return .{
                .connection = self.connection_id,
                .revision = committed,
                .text_bytes = text_bytes,
                .prefs_generation = self.tx.prefs_generation,
            };
        }
        return null;
    }

    fn saveDataInTransaction(
        self: *Store,
        wtx: *WriteTx,
        data: ChunkedData,
        scope: SaveScope,
        canonical_regs: []const registrations.ValidatedPayload,
        committed_out: ?*LibraryRevision,
        revision_before: ?LibraryRevision,
        reuse_state: ?*sync.SyncState,
    ) !void {
        self.tx.normalized_scopes_revision = null;
        if (reuse_state) |state| {
            try sync.writeLibraryWithState(self.allocator, &self.db, data, state);
        } else {
            try sync.writeLibrary(self.allocator, &self.db, data);
        }
        if (scope == .complete) {
            try sync.writePreferences(&self.db, data.preferences, true);
            try self.db.runId(.reg_delete_all, &.{});
            for (canonical_regs) |reg| {
                try registrations.saveStored(self.allocator, &self.db, reg.browser, reg.stored_payload_json, false);
            }
        } else {
            try sync.writeActiveScope(&self.db, data.preferences.input_profile_id);
        }
        const committed = if (committed_out != null)
            if (revision_before) |prior|
                try self.tx.readRevisionAfterDml(&self.db, prior)
            else
                try self.tx.readRevision(&self.db, self.tx.data_version.?)
        else
            undefined;
        try wtx.commit();
        if (scope == .complete) {
            self.registration_revision +%= 1;
            self.tx.prefs_generation +%= 1;
        }
        if (committed_out) |out| out.* = committed;
    }

    pub fn savePreferences(self: *Store, prefs: Preferences) !void {
        return self.savePreferencesForSnapshot(null, prefs);
    }

    pub fn savePreferencesForSnapshot(self: *Store, snapshot: ?*Snapshot, prefs: Preferences) !void {
        self.db.clearFailure();
        _ = try types.validatePreferences(prefs);

        // Reuse existing StringBlob when strings are unchanged; otherwise pre-allocate before COMMIT.
        var new_blob: ?*Snapshot.StringBlob = null;
        var owned_prefs = prefs;
        if (snapshot) |snap| {
            if (snap.stringsMatchPreferences(prefs)) {
                owned_prefs.input_profile_id = snap.data.preferences.input_profile_id;
                owned_prefs.shortcut_keys = snap.data.preferences.shortcut_keys;
            } else {
                const created = try Snapshot.StringBlob.createForPreferences(snap.arena.child_allocator, prefs);
                new_blob = created.blob;
                owned_prefs = created.owned_prefs;
            }
        }
        errdefer if (new_blob) |blob| blob.release();

        var wtx = try WriteTx.begin(self);
        defer wtx.deinit();
        const revision_before = try self.tx.readRevisionWithWrites(&self.db, self.tx.data_version.?, wtx.writes_before);
        const standard_tables = try self.tx.hasStandardLibraryTablesCached(&self.db, revision_before);

        const origin_matches = if (snapshot) |snap| blk: {
            const origin = snap.library_origin orelse break :blk false;
            break :blk standard_tables and origin.connection == self.connection_id and std.meta.eql(origin.revision, revision_before);
        } else false;

        const scope_changed = if (origin_matches)
            !eql(u8, snapshot.?.data.preferences.input_profile_id, prefs.input_profile_id)
        else blk: {
            const old_scope = try self.db.scalarTextId(self.allocator, .select_active_scope, &.{});
            defer self.allocator.free(old_scope);
            break :blk !eql(u8, old_scope, prefs.input_profile_id);
        };
        const write_shortcuts = if (origin_matches and snapshot.?.library_origin.?.prefs_generation == self.tx.prefs_generation)
            !types.shortcutsEql(snapshot.?.data.preferences.shortcut_keys, prefs.shortcut_keys)
        else
            true;

        const was_normalized = self.tx.normalized_scopes_revision != null and
            std.meta.eql(self.tx.normalized_scopes_revision.?, revision_before);
        try sync.writePreferences(&self.db, prefs, write_shortcuts);
        const writes_after = if (standard_tables and !scope_changed) try self.db.totalChanges() else 0;
        const revision_after = if (standard_tables and scope_changed and (origin_matches or was_normalized))
            try self.tx.readRevisionAfterDml(&self.db, revision_before)
        else
            undefined;
        try wtx.commit();
        self.tx.prefs_generation +%= 1;
        if (snapshot) |snap| {
            snap.installPrefs(new_blob, owned_prefs);
            if (origin_matches) {
                snap.library_origin.?.prefs_generation = self.tx.prefs_generation;
                if (scope_changed) {
                    snap.library_origin.?.revision = revision_after;
                }
            }
        }
        if (scope_changed) {
            self.tx.normalized_scopes_revision = if (standard_tables and was_normalized) revision_after else null;
        } else {
            self.tx.noteNonLibraryWrite(standard_tables, wtx.writes_before, writes_after);
        }
    }

    pub fn saveRegistration(self: *Store, payload_json: []const u8) !void {
        self.db.clearFailure();
        const validated = try registrations.validateAndCanonicalize(self.allocator, payload_json);
        defer validated.deinitOwned(self.allocator);
        var wtx = try WriteTx.begin(self);
        defer wtx.deinit();
        const revision_before = try self.tx.readRevisionWithWrites(&self.db, self.tx.data_version.?, wtx.writes_before);
        const standard_tables = try self.tx.hasStandardLibraryTablesCached(&self.db, revision_before);
        try registrations.saveStored(self.allocator, &self.db, validated.browser, validated.stored_payload_json, true);
        const writes_after = if (standard_tables) try self.db.totalChanges() else 0;
        try wtx.commit();
        self.registration_revision +%= 1;
        self.tx.noteNonLibraryWrite(standard_tables, wtx.writes_before, writes_after);
    }

    pub fn hasReactionRegistration(self: *Store, browser: []const u8) !bool {
        self.db.clearFailure();
        try checkSizeWithLimit(self.allocator, self.path, false, null, self.max_file_bytes_limit, self.test_fast_mode);
        var rtx = try ReadTx.begin(self, true);
        defer rtx.end();
        const found = try registrations.hasBrowser(self.allocator, &self.db, browser);
        rtx.end();
        if (self.db.unusable) return error.DatabaseClosedAfterRollbackFailure;
        return found;
    }

    pub fn loadRegistrationSnapshot(self: *Store, allocator: Allocator) ![]u8 {
        self.db.clearFailure();
        try checkSizeWithLimit(self.allocator, self.path, false, null, self.max_file_bytes_limit, self.test_fast_mode);
        var rtx = try ReadTx.begin(self, true);
        defer rtx.end();
        var writer = std.Io.Writer.Allocating.init(allocator);
        errdefer writer.deinit();
        try registrations.writeSnapshotJson(self.allocator, &self.db, &writer.writer);
        rtx.end();
        if (self.db.unusable) return error.DatabaseClosedAfterRollbackFailure;
        return writer.toOwnedSlice();
    }

    pub fn exportJson(self: *Store, destination: []const u8) !void {
        self.db.clearFailure();
        try checkSizeWithLimit(self.allocator, self.path, false, null, self.max_file_bytes_limit, self.test_fast_mode);
        var reader = try sqlite.Connection.open(self.allocator, self.path, .read_only);
        defer reader.close();
        errdefer if (!self.db.unusable) {
            self.db.last_code = reader.last_code;
            self.db.rollback_code = reader.rollback_code;
            self.db.recovery_close_code = reader.recovery_close_code;
        };
        if (!self.test_fast_mode) try reader.preserveWalOnClose();
        try reader.runId(.tx_begin, &.{});
        errdefer reader.rollback();
        var current = try sync.readCheckedSnapshot(self.allocator, &reader, application_id, schema_version);
        defer current.deinit();
        reader.rollback();
        if (reader.unusable) return error.DatabaseClosedAfterRollbackFailure;
        try writeVerifiedJson(self.allocator, current.chunkedData(), destination, self.test_fast_mode);
    }

    fn createImportBackup(self: *Store, destination: []const u8) !void {
        var wtx = try WriteTx.begin(self);
        defer wtx.deinit();
        var current = try sync.readCheckedSnapshot(self.allocator, &self.db, application_id, schema_version);
        defer current.deinit();
        wtx.deinit();
        if (self.db.unusable) return error.DatabaseClosedAfterRollbackFailure;
        try writeVerifiedJson(self.allocator, current.chunkedData(), destination, self.test_fast_mode);
    }

    /// Saves a `Snapshot` directly from its chunked representation (never routing through `snap.data`).
    pub fn saveSnapshot(self: *Store, snapshot: *const Snapshot) !?LibraryOrigin {
        self.db.clearFailure();
        const chunked = snapshot.chunkedData();
        const validated = try self.validateDataWithKnownBytes(chunked, .complete, null);
        defer validated.regs.deinit(self.allocator);
        return self.saveValidatedData(chunked, .complete, validated.regs.items, validated.text_bytes, false);
    }

    pub fn replaceFromBackup(self: *Store, data: Data, backup_destination: []const u8) !?LibraryOrigin {
        self.db.clearFailure();
        const chunked = ChunkedData.fromData(data);
        const validated = try self.validateDataWithKnownBytes(chunked, .complete, null);
        defer validated.regs.deinit(self.allocator);
        try self.createImportBackup(backup_destination);
        return self.saveValidatedData(chunked, .complete, validated.regs.items, validated.text_bytes, true);
    }

    /// Commits a sealed `ValidatedImport` with zero duplicate validation and zero registration re-parsing.
    pub fn replaceFromBackupImport(self: *Store, imported: *const ValidatedImport, backup_destination: []const u8) !?LibraryOrigin {
        self.db.clearFailure();
        const chunked = imported.snapshot.chunkedData();
        try self.createImportBackup(backup_destination);
        return self.saveValidatedData(chunked, .complete, imported.stored_registrations, imported.text_bytes, true);
    }

    /// Compatibility import path for an arbitrary `Snapshot`: always re-validates completely (never trusts external flags).
    pub fn replaceFromBackupSnapshot(self: *Store, incoming: *const Snapshot, backup_destination: []const u8) !?LibraryOrigin {
        self.db.clearFailure();
        const chunked = incoming.chunkedData();
        const validated = try self.validateDataWithKnownBytes(chunked, .complete, null);
        defer validated.regs.deinit(self.allocator);
        try self.createImportBackup(backup_destination);
        return self.saveValidatedData(chunked, .complete, validated.regs.items, validated.text_bytes, true);
    }
};

fn checkSizeWithLimit(allocator: Allocator, path: []const u8, create: bool, rejected: ?*?RejectedClose, max_bytes: u64, fast_mode: bool) !void {
    const stat = std.fs.cwd().statFile(path) catch |err| switch (err) {
        error.FileNotFound => if (create) return createDatabaseWithOptions(allocator, path, rejected, max_bytes, fast_mode) else return err,
        else => return err,
    };
    if (stat.kind != .file or stat.size == 0) return error.InvalidDatabase;
    if (stat.size > max_bytes) return error.DatabaseTooLarge;
    var wal_stack = std.heap.stackFallback(512, allocator);
    const wal_alloc = wal_stack.get();
    const wal_path = try std.fmt.allocPrint(wal_alloc, "{s}-wal", .{path});
    defer wal_alloc.free(wal_path);
    if (std.fs.cwd().statFile(wal_path)) |wal_stat| {
        if (wal_stat.kind != .file) return error.InvalidDatabase;
        if (stat.size +| wal_stat.size > max_bytes) return error.DatabaseTooLarge;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
}

fn configureWithOptions(allocator: Allocator, db: *sqlite.Connection, max_bytes: u64, fast_mode: bool) !void {
    if (builtin.is_test and fast_mode) {
        try db.exec("PRAGMA journal_mode=MEMORY; PRAGMA synchronous=OFF; PRAGMA foreign_keys=ON");
        try limitPagesWithLimit(allocator, db, max_bytes);
        return;
    }
    try limitPagesWithLimit(allocator, db, max_bytes);
    var mode = try db.prepare("PRAGMA journal_mode=DELETE");
    defer mode.close();
    if (!try mode.next() or !eql(u8, try mode.text(0), "delete") or try mode.next())
        return error.UnsafeJournalMode;
    try db.exec("PRAGMA synchronous=EXTRA; PRAGMA foreign_keys=ON");
    if (try db.scalarIntUncached("PRAGMA synchronous") != 3 or try db.scalarIntUncached("PRAGMA foreign_keys") != 1)
        return error.UnsafeSqliteOptions;
}

fn limitPagesWithLimit(allocator: Allocator, db: *sqlite.Connection, max_bytes: u64) !void {
    const page_size = try db.scalarIntUncached("PRAGMA page_size");
    if (page_size <= 0 or @as(u64, @intCast(page_size)) > max_bytes) return error.InvalidDatabase;
    const maximum: i64 = @intCast(@divFloor(max_bytes, @as(u64, @intCast(page_size))));
    const command = try std.fmt.allocPrintSentinel(allocator, "PRAGMA max_page_count={d}", .{maximum}, 0);
    defer allocator.free(command);
    if (try db.scalarIntUncached(command) != maximum) return error.DatabaseTooLarge;
}

const ReservedTemp = struct {
    path: []u8,
    file: std.fs.File,
};

fn createTemporary(allocator: Allocator, path: []const u8) !ReservedTemp {
    var nonce: [16]u8 = undefined;
    std.crypto.random.bytes(&nonce);
    const temporary = try std.fmt.allocPrint(allocator, "{s}.creating-{x}", .{ path, &nonce });
    errdefer allocator.free(temporary);
    const file = try std.fs.cwd().createFile(temporary, .{ .exclusive = true });
    return .{ .path = temporary, .file = file };
}

fn reserveTemporary(allocator: Allocator, path: []const u8) ![]u8 {
    const temp = try createTemporary(allocator, path);
    temp.file.close();
    return temp.path;
}

fn createDatabaseWithOptions(allocator: Allocator, path: []const u8, rejected: ?*?RejectedClose, max_bytes: u64, fast_mode: bool) !void {
    const temporary = try reserveTemporary(allocator, path);
    defer allocator.free(temporary);
    defer std.fs.cwd().deleteFile(temporary) catch {};
    const journal = try std.fmt.allocPrint(allocator, "{s}-journal", .{temporary});
    defer allocator.free(journal);
    defer std.fs.cwd().deleteFile(journal) catch {};
    {
        var db = try sqlite.Connection.openReporting(allocator, temporary, .create, rejected);
        var failed: ?anyerror = null;
        defer db.finish(failed, rejected);
        errdefer |cause| failed = cause;
        try configureWithOptions(allocator, &db, max_bytes, fast_mode);
        try initialize(&db);
        var check = try sync.readCheckedSnapshot(allocator, &db, application_id, schema_version);
        defer check.deinit();
        if (check.data.profiles.len != 0 or check.data.shared_items.len != 0 or check.data.registrations.len != 0)
            return error.InvalidDatabase;
    }
    if (rejected != null and rejected.?.* != null) return rejected.?.*.?.cause;
    if (builtin.is_test and fast_mode) {
        try std.fs.cwd().rename(temporary, path);
    } else {
        try recovery.moveNoReplace(temporary, path);
    }
}

fn initialize(db: *sqlite.Connection) !void {
    try db.runId(.tx_begin_immediate, &.{});
    errdefer db.rollback();
    try db.exec(sync.schema);
    try db.exec("INSERT INTO scopes VALUES('@shared','',NULL,0); INSERT INTO preferences VALUES(1,NULL,1,1,1,200)");
    var binding = try db.prepare("INSERT INTO shortcut_bindings VALUES(?,?)");
    defer binding.close();
    for (std.enums.values(Action), default_shortcut_keys) |action, key|
        try binding.run(&.{ .{ .text = @tagName(action) }, .{ .text = key } });
    try db.runId(.tx_commit, &.{});
}

pub fn readJson(allocator: Allocator, path: []const u8) !Snapshot {
    return exchange.readFile(allocator, path);
}

pub fn readJsonImport(allocator: Allocator, path: []const u8) !ValidatedImport {
    return exchange.readImportFile(allocator, path);
}

fn writeVerifiedJson(allocator: Allocator, data: ChunkedData, destination: []const u8, fast_mode: bool) !void {
    if (std.fs.cwd().statFile(destination)) |_| {
        return error.PathAlreadyExists;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    const temporary = blk: {
        const temp = try createTemporary(allocator, destination);
        errdefer {
            std.fs.cwd().deleteFile(temp.path) catch {};
            allocator.free(temp.path);
        }
        {
            defer temp.file.close();
            try exchange.writeChunkedToFile(temp.file, data);
            if (!(builtin.is_test and fast_mode)) try temp.file.sync();
        }
        break :blk temp.path;
    };
    defer allocator.free(temporary);
    defer std.fs.cwd().deleteFile(temporary) catch {};
    try exchange.verifyFileMatchesChunked(allocator, temporary, data);
    if (builtin.is_test and fast_mode) {
        try std.fs.cwd().rename(temporary, destination);
    } else {
        try recovery.moveNoReplace(temporary, destination);
    }
}

test {
    _ = types;
    _ = ops;
    _ = chunked_scope;
    _ = validator;
    _ = snapshot_mod;
    _ = exchange;
    _ = library;
    _ = registrations;
    _ = recovery;
    _ = sqlite;
    _ = delta;
    _ = sync;
    _ = @import("store_tests.zig");
}
