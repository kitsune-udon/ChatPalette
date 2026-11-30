const std = @import("std");
const queries = @import("queries.zig");

const Database = opaque {};
const Prepared = opaque {};
const Destructor = ?*const fn (?*anyopaque) callconv(.c) void;
const ExecCallback = ?*const fn (?*anyopaque, c_int, [*c]?[*:0]u8, [*c]?[*:0]u8) callconv(.c) c_int;

const Api = struct {
    sqlite3_open_v2: *const fn ([*:0]const u8, *?*Database, c_int, ?[*:0]const u8) callconv(.c) c_int,
    sqlite3_close_v2: *const fn (*Database) callconv(.c) c_int,
    sqlite3_exec: *const fn (*Database, [*:0]const u8, ExecCallback, ?*anyopaque, ?*?[*:0]u8) callconv(.c) c_int,
    sqlite3_prepare_v2: *const fn (*Database, [*]const u8, c_int, *?*Prepared, ?*[*]const u8) callconv(.c) c_int,
    sqlite3_step: *const fn (*Prepared) callconv(.c) c_int,
    sqlite3_finalize: *const fn (*Prepared) callconv(.c) c_int,
    sqlite3_reset: *const fn (*Prepared) callconv(.c) c_int,
    sqlite3_clear_bindings: *const fn (*Prepared) callconv(.c) c_int,
    sqlite3_bind_int64: *const fn (*Prepared, c_int, i64) callconv(.c) c_int,
    sqlite3_bind_text: *const fn (*Prepared, c_int, [*]const u8, c_int, Destructor) callconv(.c) c_int,
    sqlite3_column_type: *const fn (*Prepared, c_int) callconv(.c) c_int,
    sqlite3_column_int64: *const fn (*Prepared, c_int) callconv(.c) i64,
    sqlite3_column_text: *const fn (*Prepared, c_int) callconv(.c) ?[*]const u8,
    sqlite3_column_bytes: *const fn (*Prepared, c_int) callconv(.c) c_int,
    sqlite3_get_autocommit: *const fn (*Database) callconv(.c) c_int,
    sqlite3_db_config: *const fn (*Database, c_int, ...) callconv(.c) c_int,
    sqlite3_total_changes: *const fn (*Database) callconv(.c) c_int,
    sqlite3_total_changes64: ?*const fn (*Database) callconv(.c) i64,
    sqlite3_changes: *const fn (*Database) callconv(.c) c_int,
    sqlite3_errcode: *const fn (*Database) callconv(.c) c_int,
};

pub const StmtId = queries.StmtId;

pub const ResultCode = struct {
    pub const ok: c_int = 0;
    pub const generic_error: c_int = 1;
    pub const busy: c_int = 5;
    pub const locked: c_int = 6;
    pub const nomem: c_int = 7;
    pub const readonly: c_int = 8;
    pub const ioerr: c_int = 10;
    pub const corrupt: c_int = 11;
    pub const full: c_int = 13;
    pub const cantopen: c_int = 14;
    pub const constraint: c_int = 19;
    pub const notadb: c_int = 26;
};

pub fn primaryCode(code: c_int) c_int {
    return code & 0xff;
}

pub const OpenMode = enum(c_int) { read_only = 1, read_write = 2, create = 6 };

pub const Value = union(enum) { text: []const u8, int: i64 };

/// The close result did not confirm whether the handle is still live.
/// Pin the DLL and keep the identity for diagnosis. Never retry or query this handle implicitly.
pub const RejectedClose = struct {
    cause: anyerror,
    sqlite_code: c_int,
    close_code: c_int,
    module: std.DynLib,
    handle: *Database,
};

pub const Connection = struct {
    const stmt_count = @typeInfo(StmtId).@"enum".fields.len;

    const StmtSlot = struct {
        handle: ?*Prepared = null,
        in_use: bool = false,
    };

    const StmtCache = [stmt_count]StmtSlot;

    allocator: std.mem.Allocator,
    dll: std.DynLib,
    handle: *Database,
    api: Api,
    unusable: bool = false,
    closed: bool = false,
    last_code: c_int = 0,
    rollback_code: ?c_int = null,
    recovery_close_code: ?c_int = null,
    commit_attempts: usize = 0,
    supports_update_from: ?bool = null,
    stmt_cache: ?*StmtCache = null,

    const SharedLibrary = struct {
        mutex: std.Thread.Mutex = .{},
        loaded: bool = false,
        dll: std.DynLib = undefined,
        api: Api = undefined,

        fn acquire(self: *SharedLibrary) !struct { dll: std.DynLib, api: Api } {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.loaded) {
                var dll: std.DynLib = .{ .inner = try @FieldType(std.DynLib, "inner").openExW(
                    std.unicode.utf8ToUtf16LeStringLiteral("winsqlite3.dll"),
                    .load_library_search_system32,
                ) };
                errdefer dll.close();
                var api: Api = undefined;
                inline for (std.meta.fields(Api)) |field| {
                    if (@typeInfo(field.type) == .optional) {
                        const Child = @typeInfo(field.type).optional.child;
                        @field(api, field.name) = dll.lookup(Child, field.name);
                    } else {
                        @field(api, field.name) = dll.lookup(field.type, field.name) orelse return error.IncompatibleSqlite;
                    }
                }
                self.dll = dll;
                self.api = api;
                self.loaded = true;
            }
            return .{ .dll = self.dll, .api = self.api };
        }
    };

    var shared_library: SharedLibrary = .{};

    pub fn open(allocator: std.mem.Allocator, path: []const u8, mode: OpenMode) !Connection {
        return openReporting(allocator, path, mode, null);
    }

    pub fn openReporting(allocator: std.mem.Allocator, path: []const u8, mode: OpenMode, rejected: ?*?RejectedClose) !Connection {
        if (std.mem.indexOfScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path))
            return error.InvalidPath;
        const path_z = try allocator.dupeZ(u8, path);
        defer allocator.free(path_z);

        const loaded = try shared_library.acquire();
        var handle: ?*Database = null;
        const code = loaded.api.sqlite3_open_v2(path_z, &handle, @intFromEnum(mode), null);
        const opened = handle orelse {
            try checkCode(code);
            return error.SqliteFailure;
        };
        var connection = Connection{ .allocator = allocator, .dll = loaded.dll, .api = loaded.api, .handle = opened };
        errdefer |cause| connection.finish(cause, rejected);
        try connection.check(code);
        try connection.exec("PRAGMA busy_timeout=100");
        return connection;
    }

    pub fn close(self: *Connection) void {
        self.finish(null, null);
    }

    fn clearStatementCache(self: *Connection) void {
        const cache = self.stmt_cache orelse return;
        for (cache) |*slot| {
            if (slot.handle) |handle| {
                // Leave in-use handles detached so Statement.close() -> releaseCached() finalizes them once.
                if (!slot.in_use) _ = self.api.sqlite3_finalize(handle);
                slot.* = .{};
            }
        }
        self.allocator.destroy(cache);
        self.stmt_cache = null;
    }

    fn acquireCachedId(self: *Connection, id: StmtId) !?*Prepared {
        const cache = self.stmt_cache orelse blk: {
            const created = try self.allocator.create(StmtCache);
            created.* = @splat(.{});
            self.stmt_cache = created;
            break :blk created;
        };
        const slot = &cache[@intFromEnum(id)];
        if (slot.handle) |handle| {
            if (slot.in_use) return null;
            slot.in_use = true;
            return handle;
        }
        const sql = id.sql();
        var statement: ?*Prepared = null;
        // Include the NUL terminator so SQLite avoids an internal SQL copy during prepare.
        try self.check(self.api.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len + 1), &statement, null));
        const prepared = statement orelse return error.InvalidStatement;
        slot.* = .{ .handle = prepared, .in_use = true };
        return prepared;
    }

    fn releaseCachedId(self: *Connection, id: StmtId, handle: *Prepared) void {
        _ = self.api.sqlite3_reset(handle);
        _ = self.api.sqlite3_clear_bindings(handle);
        if (self.stmt_cache) |cache| {
            const slot = &cache[@intFromEnum(id)];
            if (slot.handle == handle) {
                slot.in_use = false;
                return;
            }
        }
        _ = self.api.sqlite3_finalize(handle);
    }

    pub fn totalChanges(self: *const Connection) !i64 {
        if (self.unusable) return error.DatabaseClosedAfterRollbackFailure;
        if (self.api.sqlite3_total_changes64) |fn64| return fn64(self.handle);
        return @as(i64, self.api.sqlite3_total_changes(self.handle));
    }

    pub fn changes(self: *const Connection) !i64 {
        if (self.unusable) return error.DatabaseClosedAfterRollbackFailure;
        return @as(i64, self.api.sqlite3_changes(self.handle));
    }

    pub fn finish(self: *Connection, cause: ?anyerror, rejected: ?*?RejectedClose) void {
        // Every prepared statement (including cached ones) must be finalized before closing.
        self.clearStatementCache();
        if (!self.closed) {
            const code = self.api.sqlite3_close_v2(self.handle);
            if (code != 0) {
                const primary = cause orelse error.CloseDatabaseFailed;
                if (rejected) |slot| {
                    std.debug.assert(slot.* == null);
                    slot.* = .{ .cause = primary, .sqlite_code = self.last_code, .close_code = code, .module = self.dll, .handle = self.handle };
                    self.* = undefined;
                    return;
                }
                self.recovery_close_code = code;
                self.unusable = true;
                self.closed = true;
                std.log.err("SQLite {s} (code {d}), close failed ({d})", .{ @errorName(primary), self.last_code, code });
                return;
            }
        }
        self.* = undefined;
    }

    pub fn isGenericError(self: *const Connection) bool {
        return primaryCode(self.last_code) == ResultCode.generic_error;
    }

    fn checkCode(code: c_int) !void {
        return switch (primaryCode(code)) {
            ResultCode.ok => {},
            ResultCode.busy, ResultCode.locked => error.DatabaseLocked,
            ResultCode.nomem => error.OutOfMemory,
            ResultCode.readonly => error.DatabaseReadOnly,
            ResultCode.ioerr => error.DatabaseIoFailure,
            ResultCode.corrupt, ResultCode.notadb => error.InvalidDatabase,
            ResultCode.full => error.DatabaseFull,
            ResultCode.cantopen => error.OpenDatabaseFailed,
            ResultCode.constraint => error.ConstraintViolation,
            else => error.SqliteFailure,
        };
    }

    fn check(self: *Connection, code: c_int) !void {
        if (code != 0) self.last_code = code;
        return checkCode(code);
    }

    pub fn exec(self: *Connection, sql: [:0]const u8) !void {
        if (self.unusable) return error.DatabaseClosedAfterRollbackFailure;
        try self.check(self.api.sqlite3_exec(self.handle, sql, null, null, null));
    }

    pub fn prepare(self: *Connection, sql: []const u8) !Statement {
        if (self.unusable) return error.DatabaseClosedAfterRollbackFailure;
        var statement: ?*Prepared = null;
        try self.check(self.api.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len), &statement, null));
        return .{ .connection = self, .handle = statement orelse return error.InvalidStatement };
    }

    pub fn acquireById(self: *Connection, id: StmtId) !Statement {
        if (self.unusable) return error.DatabaseClosedAfterRollbackFailure;
        if (try self.acquireCachedId(id)) |handle| {
            return .{ .connection = self, .handle = handle, .cached_id = id };
        }
        return self.prepare(id.sql());
    }

    pub fn runId(self: *Connection, id: StmtId, values: []const Value) !void {
        if (id == .tx_commit) self.commit_attempts += 1;
        var statement = try self.acquireById(id);
        defer statement.close();
        try statement.bind(values);
        if (try statement.next()) return error.InvalidStatement;
    }

    pub fn scalarIntId(self: *Connection, id: StmtId, values: []const Value) !i64 {
        var statement = try self.acquireById(id);
        defer statement.close();
        try statement.bind(values);
        if (!try statement.next()) return error.InvalidDatabase;
        return statement.int(0);
    }

    pub fn scalarTextId(self: *Connection, allocator: std.mem.Allocator, id: StmtId, values: []const Value) ![]u8 {
        var statement = try self.acquireById(id);
        defer statement.close();
        try statement.bind(values);
        if (!try statement.next()) return error.InvalidDatabase;
        return allocator.dupe(u8, try statement.text(0));
    }

    pub fn run(self: *Connection, sql: []const u8, values: []const Value) !void {
        var statement = try self.prepare(sql);
        defer statement.close();
        try statement.bind(values);
        if (try statement.next()) return error.InvalidStatement;
    }

    pub fn scalarIntUncached(self: *Connection, sql: []const u8) !i64 {
        var statement = try self.prepare(sql);
        defer statement.close();
        if (!try statement.next()) return error.InvalidDatabase;
        return statement.int(0);
    }

    pub fn scalarInt(self: *Connection, sql: []const u8, values: []const Value) !i64 {
        var statement = try self.prepare(sql);
        defer statement.close();
        try statement.bind(values);
        if (!try statement.next()) return error.InvalidDatabase;
        return statement.int(0);
    }

    pub fn scalarText(self: *Connection, allocator: std.mem.Allocator, sql: []const u8, values: []const Value) ![]u8 {
        var statement = try self.prepare(sql);
        defer statement.close();
        try statement.bind(values);
        if (!try statement.next()) return error.InvalidDatabase;
        return allocator.dupe(u8, try statement.text(0));
    }

    pub fn rollback(self: *Connection) void {
        if (self.unusable or self.api.sqlite3_get_autocommit(self.handle) != 0) return;
        const original_code = self.last_code;
        const result = self.runId(.tx_rollback, &.{}) catch |err| switch (err) {
            error.OutOfMemory => self.exec("ROLLBACK"),
            else => err,
        };
        result catch {
            self.rollback_code = self.last_code;
            self.clearStatementCache();
            const code = self.api.sqlite3_close_v2(self.handle);
            if (code != 0) self.recovery_close_code = code;
            // Never retry sqlite3_close_v2 on an indeterminate handle in finish().
            self.closed = true;
            self.unusable = true;
        };
        self.last_code = original_code;
    }

    pub fn preserveWalOnClose(self: *Connection) !void {
        const no_checkpoint_on_close: c_int = 1006;
        var enabled: c_int = 0;
        try self.check(self.api.sqlite3_db_config(self.handle, no_checkpoint_on_close, @as(c_int, 1), &enabled));
        if (enabled != 1) return error.UnsafeSqliteOptions;
    }

    pub fn clearFailure(self: *Connection) void {
        if (self.unusable) return;
        self.last_code = 0;
        self.rollback_code = null;
        self.recovery_close_code = null;
    }

    pub fn checkIntegrity(self: *Connection) !void {
        var integrity = try self.prepare("PRAGMA integrity_check");
        defer integrity.close();
        if (!try integrity.next() or !std.mem.eql(u8, try integrity.text(0), "ok") or try integrity.next())
            return error.InvalidDatabase;
        var foreign_key = try self.prepare("PRAGMA foreign_key_check");
        defer foreign_key.close();
        if (try foreign_key.next()) return error.InvalidDatabase;
    }
};

pub const Statement = struct {
    connection: *Connection,
    handle: *Prepared,
    cached_id: ?StmtId = null,

    pub fn close(self: *Statement) void {
        if (self.cached_id) |id| {
            self.connection.releaseCachedId(id, self.handle);
        } else {
            _ = self.connection.api.sqlite3_finalize(self.handle);
        }
        self.* = undefined;
    }

    pub fn bind(self: *Statement, values: []const Value) !void {
        const api = &self.connection.api;
        for (values, 1..) |value, index| {
            const i: c_int = @intCast(index);
            const code = switch (value) {
                .int => |x| api.sqlite3_bind_int64(self.handle, i, x),
                // SQLITE_STATIC. All callers retain the slice until step and reset/finalize.
                .text => |x| api.sqlite3_bind_text(self.handle, i, x.ptr, @intCast(x.len), null),
            };
            try self.connection.check(code);
        }
    }

    pub fn run(self: *Statement, values: []const Value) !void {
        const api = &self.connection.api;
        defer {
            _ = api.sqlite3_reset(self.handle);
            _ = api.sqlite3_clear_bindings(self.handle);
        }
        try self.bind(values);
        if (try self.next()) return error.InvalidStatement;
    }

    pub fn next(self: *Statement) !bool {
        const code = self.connection.api.sqlite3_step(self.handle);
        switch (code) {
            100 => return true,
            101 => return false,
            else => {
                try self.connection.check(code);
                return error.InvalidStatement;
            },
        }
    }

    pub fn int(self: *const Statement, column: c_int) !i64 {
        if (self.connection.api.sqlite3_column_type(self.handle, column) != 1)
            return error.InvalidDatabase;
        return self.connection.api.sqlite3_column_int64(self.handle, column);
    }

    /// Returns raw UTF-8 column bytes without scanning for NUL or UTF-8 validity.
    /// Callers must validate the returned bytes (e.g. via `domain.text.validateStorageText`).
    pub fn rawText(self: *const Statement, column: c_int) ![]const u8 {
        const api = &self.connection.api;
        if (api.sqlite3_column_type(self.handle, column) != 3) return error.InvalidDatabase;
        const ptr = api.sqlite3_column_text(self.handle, column) orelse {
            const code = api.sqlite3_errcode(self.connection.handle);
            if ((code & 0xff) == 7) return error.OutOfMemory;
            if (api.sqlite3_column_bytes(self.handle, column) == 0 and (code & 0xff) == 0) return "";
            return error.InvalidDatabase;
        };
        return ptr[0..@intCast(api.sqlite3_column_bytes(self.handle, column))];
    }

    pub fn text(self: *const Statement, column: c_int) ![]const u8 {
        const value = try self.rawText(column);
        if (std.mem.indexOfScalar(u8, value, 0) != null or !std.unicode.utf8ValidateSlice(value))
            return error.InvalidDatabase;
        return value;
    }
};

test "SQLite preserves signed integers, numeric text, and Unicode identifiers" {
    const alloc = std.testing.allocator;
    var db = try Connection.open(alloc, ":memory:", .create);
    defer db.close();

    for ([_]i64{ 0, -1, 2_147_483_648, 9_007_199_254_740_993, std.math.minInt(i64), std.math.maxInt(i64) }) |integer| {
        try std.testing.expectEqual(integer, try db.scalarInt("SELECT ?", &.{.{ .int = integer }}));
    }

    var row = try db.prepare("SELECT 7,'0007',NULL,1.5");
    defer row.close();
    try std.testing.expect(try row.next());
    try std.testing.expectEqual(@as(i64, 7), try row.int(0));
    try std.testing.expectEqualStrings("0007", try row.text(1));
    try std.testing.expectError(error.InvalidDatabase, row.text(0));
    try std.testing.expectError(error.InvalidDatabase, row.int(1));
    for (2..4) |index| {
        try std.testing.expectError(error.InvalidDatabase, row.int(@intCast(index)));
        try std.testing.expectError(error.InvalidDatabase, row.text(@intCast(index)));
    }
    try std.testing.expect(!try row.next());

    try db.exec(
        \\CREATE TABLE "日本語🎉"(value TEXT);
        \\INSERT INTO "日本語🎉" VALUES('日本語👏');
    );
    const unicode = try db.scalarText(alloc, "SELECT value FROM \"日本語🎉\"", &.{});
    defer alloc.free(unicode);
    try std.testing.expectEqualStrings("日本語👏", unicode);
}

test "SQLite clears write bindings on step and bind failures and preserves rejected text" {
    const alloc = std.testing.allocator;
    var db = try Connection.open(alloc, ":memory:", .create);
    defer db.close();
    try db.exec("CREATE TABLE sample(id INTEGER PRIMARY KEY, value TEXT)");
    var write = try db.prepare("INSERT INTO sample VALUES(?,?)");
    defer write.close();

    try write.run(&.{ .{ .int = 1 }, .{ .text = "first" } });
    try std.testing.expectError(error.ConstraintViolation, write.run(&.{ .{ .int = 1 }, .{ .text = "duplicate" } }));
    try write.run(&.{.{ .int = 2 }});
    try std.testing.expectError(error.SqliteFailure, write.run(&.{ .{ .int = 3 }, .{ .text = "partial" }, .{ .int = 99 } }));
    try std.testing.expectEqual(@as(c_int, 25), db.last_code); // SQLITE_RANGE
    try write.run(&.{.{ .int = 3 }});
    try std.testing.expectEqual(@as(i64, 2), try db.scalarInt("SELECT COUNT(*) FROM sample WHERE id IN (2,3) AND value IS NULL", &.{}));

    const first = try db.scalarText(alloc, "SELECT value FROM sample WHERE id=?", &.{.{ .int = 1 }});
    defer alloc.free(first);
    try std.testing.expectEqualStrings("first", first);
    try std.testing.expectError(error.InvalidDatabase, db.scalarText(alloc, "SELECT value FROM sample WHERE id=?", &.{}));

    try db.exec("INSERT INTO sample VALUES(6,'prefix'||char(0)||'suffix'); INSERT INTO sample VALUES(7,CAST(X'80' AS TEXT))");
    for ([_]struct { id: i64, bytes: []const u8 }{
        .{ .id = 6, .bytes = "70726566697800737566666978" },
        .{ .id = 7, .bytes = "80" },
    }) |example| {
        const id: []const Value = &.{.{ .int = example.id }};
        try std.testing.expectError(error.InvalidDatabase, db.scalarText(alloc, "SELECT value FROM sample WHERE id=?", id));
        const bytes = try db.scalarText(alloc, "SELECT hex(value) FROM sample WHERE id=?", id);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings(example.bytes, bytes);
    }
    try write.run(&.{ .{ .int = 8 }, .{ .text = "Ω" } });
    const retry = try db.scalarText(alloc, "SELECT value FROM sample WHERE id=8", &.{});
    defer alloc.free(retry);
    try std.testing.expectEqualStrings("Ω", retry);
}

fn testWriteFailure(db: *Connection) !void {
    try db.exec("BEGIN IMMEDIATE");
    errdefer db.rollback();
    try db.exec("INSERT INTO sample VALUES(2)");
    try db.exec("INSERT INTO sample VALUES(1)");
    try db.exec("COMMIT");
}

test "failed transaction preserves both the original SQLite failure and cleanup outcomes" {
    const alloc = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const base = try directory.dir.realpathAlloc(alloc, ".");
    defer alloc.free(base);
    const test_api = struct {
        threadlocal var original_step: @FieldType(Api, "sqlite3_step") = undefined;
        threadlocal var rollback_handle: ?*Prepared = null;
        threadlocal var close_calls: usize = 0;
        fn failRollbackStep(stmt: *Prepared) callconv(.c) c_int {
            if (rollback_handle != null and stmt == rollback_handle.?) return 10;
            return original_step(stmt);
        }
        fn failClose(_: *Database) callconv(.c) c_int {
            close_calls += 1;
            return 5;
        }
    };
    for (0..3) |case| {
        const path = try std.fmt.allocPrint(alloc, "{s}\\recovery-{d}.db", .{ base, case });
        defer alloc.free(path);
        {
            var db = try Connection.open(alloc, path, .create);
            const raw_handle = db.handle;
            const close_original = db.api.sqlite3_close_v2;
            var closed_explicitly = false;
            defer {
                if (!closed_explicitly) db.close();
                if (case == 2) _ = close_original(raw_handle);
            }
            try db.exec("CREATE TABLE sample(id INTEGER PRIMARY KEY); INSERT INTO sample VALUES(1)");
            // Prime cached StmtId.tx_rollback so rollback failure intercepts the prepared ROLLBACK statement.
            var primed = try db.acquireById(.tx_rollback);
            test_api.rollback_handle = primed.handle;
            primed.close();
            test_api.original_step = db.api.sqlite3_step;
            test_api.close_calls = 0;
            defer {
                test_api.rollback_handle = null;
                if (!closed_explicitly) db.api.sqlite3_step = test_api.original_step;
            }
            if (case != 0) db.api.sqlite3_step = test_api.failRollbackStep;
            if (case == 2) db.api.sqlite3_close_v2 = test_api.failClose;
            try std.testing.expectError(error.ConstraintViolation, testWriteFailure(&db));
            try std.testing.expectEqual(@as(c_int, 19), db.last_code);
            try std.testing.expectEqual(@as(?c_int, if (case != 0) 10 else null), db.rollback_code);
            try std.testing.expectEqual(@as(?c_int, if (case == 2) 5 else null), db.recovery_close_code);
            try std.testing.expectEqual(case != 0, db.closed);
            if (case != 0) try std.testing.expectError(error.DatabaseClosedAfterRollbackFailure, db.exec("SELECT 1"));
            // Verify finish()/close() never retries sqlite3_close_v2 on an indeterminate handle.
            if (case == 2) {
                db.close();
                closed_explicitly = true;
                try std.testing.expectEqual(@as(usize, 1), test_api.close_calls);
            }
        }
        var reopened = try Connection.open(alloc, path, .read_write);
        defer reopened.close();
        try std.testing.expectEqual(@as(i64, 1), try reopened.scalarInt("SELECT COUNT(*) FROM sample", &.{}));
        try reopened.exec("INSERT INTO sample VALUES(2)");
    }
}

test "SQLite C API totalChanges/changes and StmtId fixed array cache operate without leaks" {
    const alloc = std.testing.allocator;
    var db = try Connection.open(alloc, ":memory:", .create);
    defer db.close();
    try db.exec("CREATE TABLE sample(id INTEGER PRIMARY KEY)");
    try std.testing.expectEqual(@as(i64, 0), try db.totalChanges());
    try db.exec("INSERT INTO sample VALUES(1),(2)");
    try std.testing.expectEqual(@as(i64, 2), try db.changes());
    try std.testing.expectEqual(@as(i64, 2), try db.totalChanges());
    try std.testing.expectEqual(try db.scalarInt("SELECT total_changes()", &.{}), try db.totalChanges());

    // Repeated StmtId acquisition reuses the exact same prepared handle in O(1).
    var first = try db.acquireById(.pragma_data_version);
    const first_handle = first.handle;
    first.close();
    var second = try db.acquireById(.pragma_data_version);
    const second_handle = second.handle;
    second.close();
    try std.testing.expectEqual(first_handle, second_handle);
}
