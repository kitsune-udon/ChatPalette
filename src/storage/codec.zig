//! Unified JSON2 streaming reader/writer, exclusive file lock, and resilient atomic file replacement
//! for `data/settings.json` and import/export.
const std = @import("std");
const domain = @import("domain");
const win_core = @import("win_abi_core");
const types = @import("types.zig");
const validator = @import("validator.zig");

const Allocator = std.mem.Allocator;
const reaction = domain.reaction;

const format_version: u32 = types.json_format_version;

const schema = domain.json2_schema;
const RootKey = schema.RootKey;
const PrefKey = schema.PrefKey;
const ProfileKey = schema.ProfileKey;
const ItemKey = schema.ItemKey;
const RegKey = schema.RegKey;
const TokenKey = schema.TokenKey;
const reg_required_mask = schema.reg_required_mask;
const action_names: [types.action_count][]const u8 = blk: {
    var names: [types.action_count][]const u8 = undefined;
    for (std.enums.values(types.Action), 0..) |action, i| names[i] = @tagName(action);
    break :blk names;
};

/// Parses a strict canonical base-10 signed integer token (rejects floats, exponents, `-0`, leading zeros, non-digits).
pub fn parseStrictInt(raw: []const u8) ?i64 {
    if (raw.len == 0) return null;
    const negative = raw[0] == '-';
    const digits = if (negative) raw[1..] else raw;
    if (digits.len == 0) return null;
    if (digits[0] == '0' and (digits.len > 1 or negative)) return null;
    for (digits) |char| {
        if (!std.ascii.isDigit(char)) return null;
    }
    return std.fmt.parseInt(i64, raw, 10) catch null;
}

fn extractStringNoNul(tok: std.json.Token, wrong_type_err: anyerror) ![]const u8 {
    const bytes: []const u8 = switch (tok) {
        .string => |s| s,
        .allocated_string => |s| s,
        else => return wrong_type_err,
    };
    if (std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidJson;
    return bytes;
}

fn extractRawNumber(tok: std.json.Token, wrong_type_err: anyerror) ![]const u8 {
    return switch (tok) {
        .number => |s| s,
        .allocated_number => |s| s,
        else => wrong_type_err,
    };
}

const Scanner = struct {
    scratch: Allocator,
    lib_arena: Allocator,
    meta_arena: Allocator,
    reader: std.json.Scanner,
    total_items: usize = 0,

    fn nextRaw(self: *Scanner) !std.json.Token {
        return self.reader.next() catch return error.InvalidJson;
    }

    fn peekType(self: *Scanner) !std.json.TokenType {
        return self.reader.peekNextTokenType() catch return error.InvalidJson;
    }

    fn nextStringWith(
        self: *Scanner,
        alloc: Allocator,
        mode: std.json.AllocWhen,
        max_len: usize,
        shape_err: anyerror,
        len_err: anyerror,
    ) ![]const u8 {
        if (try self.peekType() != .string) return shape_err;
        const tok = self.reader.nextAllocMax(alloc, mode, max_len) catch |err| switch (err) {
            error.ValueTooLong => return len_err,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
        const bytes = try extractStringNoNul(tok, shape_err);
        if (bytes.len > max_len) return len_err;
        return bytes;
    }

    fn nextLibString(self: *Scanner, max_len: usize, shape_err: anyerror, len_err: anyerror) ![]const u8 {
        return self.nextStringWith(self.lib_arena, .alloc_always, max_len, shape_err, len_err);
    }

    fn nextMetaString(self: *Scanner, max_len: usize, shape_err: anyerror, len_err: anyerror) ![]const u8 {
        return self.nextStringWith(self.meta_arena, .alloc_always, max_len, shape_err, len_err);
    }

    fn nextScratchString(self: *Scanner, max_len: usize, shape_err: anyerror, len_err: anyerror) ![]const u8 {
        return self.nextStringWith(self.scratch, .alloc_if_needed, max_len, shape_err, len_err);
    }

    fn nextObjectKey(self: *Scanner) !?[]const u8 {
        if (try self.peekType() == .object_end) {
            _ = try self.nextRaw();
            return null;
        }
        return try self.nextScratchString(1024, error.InvalidJson, error.InvalidJson);
    }

    fn nextStrictI64(self: *Scanner, shape_err: anyerror) !i64 {
        if (try self.peekType() != .number) return shape_err;
        const tok = self.reader.nextAllocMax(self.scratch, .alloc_if_needed, 256) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
        const raw = try extractRawNumber(tok, shape_err);
        return parseStrictInt(raw) orelse shape_err;
    }

    fn nextStrictInt(self: *Scanner, comptime T: type, shape_err: anyerror, range_err: anyerror) !T {
        const v = try self.nextStrictI64(shape_err);
        return std.math.cast(T, v) orelse range_err;
    }

    fn expect(self: *Scanner, expected: std.meta.Tag(std.json.Token), shape_err: anyerror) !void {
        if (std.meta.activeTag(try self.nextRaw()) != expected) return shape_err;
    }
};

fn EnumFieldSet(comptime KeyEnum: type) type {
    const fields = @typeInfo(KeyEnum).@"enum".fields;
    comptime std.debug.assert(fields.len > 0 and fields.len <= 31);
    return struct {
        const all_mask: u32 = (@as(u32, 1) << fields.len) - 1;
        seen: u32 = 0,

        fn match(self: *@This(), candidate: []const u8, shape_err: anyerror) !KeyEnum {
            inline for (fields, 0..) |f, idx| {
                if (std.mem.eql(u8, candidate, f.name)) {
                    const bit = @as(u32, 1) << @intCast(idx);
                    if ((self.seen & bit) != 0) return error.DuplicateJsonField;
                    self.seen |= bit;
                    return @enumFromInt(f.value);
                }
            }
            return shape_err;
        }

        fn requireMask(self: @This(), required_mask: u32, shape_err: anyerror) !void {
            if ((self.seen & required_mask) != required_mask) return shape_err;
        }

        fn requireAll(self: @This(), shape_err: anyerror) !void {
            return self.requireMask(all_mask, shape_err);
        }
    };
}

pub fn parseBytes(allocator: Allocator, raw_bytes: []const u8) !types.Snapshot {
    if (raw_bytes.len == 0 or raw_bytes.len > types.max_file_bytes) return error.InvalidJsonSize;
    const input = if (raw_bytes.len >= 3 and std.mem.eql(u8, raw_bytes[0..3], "\xef\xbb\xbf"))
        raw_bytes[3..]
    else
        raw_bytes;
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;

    const slab = try types.ArenaSlab.create(allocator);
    errdefer slab.release();
    const meta = try types.ArenaSlab.create(allocator);
    errdefer meta.release();

    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    var s: Scanner = .{
        .scratch = scratch,
        .lib_arena = slab.arena.allocator(),
        .meta_arena = meta.arena.allocator(),
        .reader = std.json.Scanner.initCompleteInput(scratch, input),
    };
    defer s.reader.deinit();

    try s.expect(.object_begin, error.InvalidJsonShape);
    var fields: EnumFieldSet(RootKey) = .{};
    var profiles: []const types.Profile = &.{};
    var shared_items: []const types.Item = &.{};
    var prefs: types.Preferences = .{};
    var regs: []const types.Registration = &.{};

    while (try s.nextObjectKey()) |key| {
        switch (try fields.match(key, error.InvalidJsonShape)) {
            .format => {
                const fmt = try s.nextScratchString(64, error.InvalidJsonShape, error.UnsupportedJsonVersion);
                if (!std.mem.eql(u8, fmt, "ChatPalette")) return error.UnsupportedJsonVersion;
            },
            .version => {
                if (try s.nextStrictI64(error.InvalidJsonShape) != format_version) return error.UnsupportedJsonVersion;
            },
            .profiles => profiles = try parseProfiles(&s),
            .sharedItems => shared_items = try parseItems(&s),
            .preferences => prefs = try parsePreferences(&s),
            .reactionRegistrations => regs = try parseRegistrations(&s),
        }
    }
    try fields.requireAll(error.InvalidJsonShape);
    try s.expect(.end_of_document, error.InvalidJson);

    const data: types.Data = .{
        .profiles = profiles,
        .shared_items = shared_items,
        .preferences = prefs,
        .registrations = regs,
    };
    const total_text = try validator.validateLibraryAndPrefs(scratch, data);
    return types.Snapshot.fromParts(slab, meta, data, types.Snapshot.nextSyntheticVersion(), total_text);
}

fn parseProfiles(s: *Scanner) ![]const types.Profile {
    try s.expect(.array_begin, error.InvalidJsonShape);
    var list: std.ArrayList(types.Profile) = .empty;
    while (true) {
        const tok = try s.nextRaw();
        if (tok == .array_end) break;
        if (tok != .object_begin) return error.InvalidJsonShape;
        if (list.items.len >= types.max_profiles) return error.TooManyProfiles;

        var fields: EnumFieldSet(ProfileKey) = .{};
        var id: []const u8 = "";
        var name: []const u8 = "";
        var channel: []const u8 = "";
        var items: []const types.Item = &.{};
        while (try s.nextObjectKey()) |key| {
            switch (try fields.match(key, error.InvalidJsonShape)) {
                .id => id = try s.nextLibString(domain.text.max_id_bytes, error.InvalidJsonShape, error.InvalidProfileId),
                .name => name = try s.nextLibString(domain.text.max_utf8_bytes, error.InvalidJsonShape, error.TextTooLong),
                .channel => channel = try s.nextLibString(domain.text.max_utf8_bytes, error.InvalidJsonShape, error.TextTooLong),
                .items => items = try parseItems(s),
            }
        }
        try fields.requireAll(error.InvalidJsonShape);
        try list.append(s.scratch, .{ .id = id, .name = name, .channel = channel, .items = items });
    }
    return try s.lib_arena.dupe(types.Profile, list.items);
}

fn parseItems(s: *Scanner) ![]const types.Item {
    try s.expect(.array_begin, error.InvalidJsonShape);
    var list: std.ArrayList(types.Item) = .empty;
    while (true) {
        const tok = try s.nextRaw();
        if (tok == .array_end) break;
        if (tok != .object_begin) return error.InvalidJsonShape;
        if (s.total_items >= types.max_items) return error.TooManyItems;

        var fields: EnumFieldSet(ItemKey) = .{};
        var item: types.Item = .{ .id = "", .name = "", .text = "", .slot = 0 };
        while (try s.nextObjectKey()) |key| {
            switch (try fields.match(key, error.InvalidJsonShape)) {
                .id => item.id = try s.nextLibString(domain.text.max_id_bytes, error.InvalidJsonShape, error.InvalidItemId),
                .name => item.name = try s.nextLibString(domain.text.max_utf8_bytes, error.InvalidJsonShape, error.TextTooLong),
                .text => item.text = try s.nextLibString(domain.text.max_utf8_bytes, error.InvalidJsonShape, error.TextTooLong),
                .slot => item.slot = try s.nextStrictInt(u8, error.InvalidJsonShape, error.InvalidSlot),
            }
        }
        try fields.requireAll(error.InvalidJsonShape);
        s.total_items += 1;
        try list.append(s.scratch, item);
    }
    return try s.lib_arena.dupe(types.Item, list.items);
}

fn parsePreferences(s: *Scanner) !types.Preferences {
    try s.expect(.object_begin, error.InvalidJsonShape);
    var fields: EnumFieldSet(PrefKey) = .{};
    var auto_mode: u8 = 0;
    var prefs: types.Preferences = .{};
    while (try s.nextObjectKey()) |key| {
        switch (try fields.match(key, error.InvalidJsonShape)) {
            .inputProfileId => prefs.input_profile_id = try s.nextMetaString(domain.text.max_id_bytes, error.InvalidJsonShape, error.InvalidProfileId),
            .autoMode => auto_mode = try s.nextStrictInt(u8, error.InvalidJsonShape, error.InvalidPreferences),
            .reactionKind => prefs.reaction_kind = try s.nextStrictInt(u8, error.InvalidJsonShape, error.InvalidPreferences),
            .reactionCount => prefs.reaction_count = try s.nextStrictInt(u32, error.InvalidJsonShape, error.InvalidPreferences),
            .reactionIntervalMs => prefs.reaction_interval_ms = try s.nextStrictInt(u32, error.InvalidJsonShape, error.InvalidPreferences),
            .shortcutKeys => prefs.shortcut_keys = try parseShortcutKeys(s),
        }
    }
    try fields.requireAll(error.InvalidJsonShape);
    if (auto_mode != 0 and auto_mode != 1) return error.InvalidPreferences;
    prefs.auto_mode = auto_mode == 1;
    return prefs;
}

fn parseShortcutKeys(s: *Scanner) ![types.action_count][]const u8 {
    try s.expect(.object_begin, error.InvalidJsonShape);
    var fields: EnumFieldSet(types.Action) = .{};
    var keys = types.default_shortcut_keys;
    while (try s.nextObjectKey()) |key| {
        const action = try fields.match(key, error.InvalidJsonShape);
        keys[@intFromEnum(action)] = try s.nextMetaString(256, error.InvalidJsonShape, error.InvalidShortcut);
    }
    try fields.requireAll(error.InvalidJsonShape);
    return keys;
}

fn parseRegistrationObjectBody(s: *Scanner) !struct { reg: types.Registration, encoded_len: usize } {
    var fields: EnumFieldSet(RegKey) = .{};
    var browser: []const u8 = "";
    var tokens: [reaction.token_count]reaction.Token = undefined;
    while (try s.nextObjectKey()) |key| {
        switch (try fields.match(key, error.InvalidRegistration)) {
            .browser => browser = try s.nextMetaString(reaction.max_registration_bytes, error.InvalidRegistration, error.RegistrationTooLarge),
            .tokens => tokens = try parseReactionTokens(s),
            // Legacy JSON2 exports (0.4.x–0.9.x) emitted unused group metadata; validate string shape and drop on normalization.
            .groupClass, .groupId => _ = try s.nextScratchString(reaction.max_registration_bytes, error.InvalidRegistration, error.RegistrationTooLarge),
        }
    }
    try fields.requireMask(reg_required_mask, error.InvalidRegistration);
    const reg: types.Registration = .{ .browser = browser, .tokens = tokens };
    const encoded_len = try reaction.validateRegistration(reg);
    return .{ .reg = reg, .encoded_len = encoded_len };
}

fn parseReactionTokens(s: *Scanner) ![reaction.token_count]reaction.Token {
    try s.expect(.array_begin, error.InvalidRegistration);
    var tokens: [reaction.token_count]reaction.Token = undefined;
    var count: usize = 0;
    while (true) {
        const tok = try s.nextRaw();
        if (tok == .array_end) break;
        if (tok != .object_begin) return error.InvalidRegistration;
        if (count >= reaction.token_count) return error.InvalidRegistration;

        var fields: EnumFieldSet(TokenKey) = .{};
        var out: reaction.Token = .{ .name = "", .id = "", .class = "", .type = 0 };
        while (try s.nextObjectKey()) |key| {
            switch (try fields.match(key, error.InvalidRegistration)) {
                .name => out.name = try s.nextMetaString(reaction.max_registration_bytes, error.InvalidRegistration, error.RegistrationTooLarge),
                .id => out.id = try s.nextMetaString(reaction.max_registration_bytes, error.InvalidRegistration, error.RegistrationTooLarge),
                .class => out.class = try s.nextMetaString(reaction.max_registration_bytes, error.InvalidRegistration, error.RegistrationTooLarge),
                .type => out.type = try s.nextStrictInt(i32, error.InvalidRegistration, error.InvalidRegistration),
            }
        }
        try fields.requireAll(error.InvalidRegistration);
        tokens[count] = out;
        count += 1;
    }
    if (count != reaction.token_count) return error.InvalidRegistration;
    return tokens;
}

fn parseRegistrations(s: *Scanner) ![]const types.Registration {
    try s.expect(.array_begin, error.InvalidJsonShape);
    var list: std.ArrayList(types.Registration) = .empty;
    var budget: reaction.BudgetTracker = .{};

    while (true) {
        const start_tok = try s.nextRaw();
        if (start_tok == .array_end) break;
        if (start_tok != .object_begin) return error.InvalidRegistration;
        const parsed = try parseRegistrationObjectBody(s);
        try budget.add(s.scratch, parsed.reg.browser, parsed.encoded_len);
        try list.append(s.scratch, parsed.reg);
    }
    return try s.meta_arena.dupe(types.Registration, list.items);
}

pub const DiskStamp = struct {
    hash: [32]u8,
    size: u64,
};

pub const LoadedFile = struct {
    snapshot: types.Snapshot,
    stamp: DiskStamp,
};

pub fn hashBytes(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

fn streamHashAndOptionalCopy(src: std.fs.File, dst: ?std.fs.File) !DiskStamp {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = try src.read(&buf);
        if (n == 0) break;
        total += n;
        if (total > types.max_file_bytes) return error.InvalidJsonSize;
        const chunk = buf[0..n];
        hasher.update(chunk);
        if (dst) |out_file| try out_file.writeAll(chunk);
    }
    if (total == 0) return error.InvalidJsonSize;
    return .{ .hash = hasher.finalResult(), .size = total };
}

/// Verifies `path` against `expected` (O(1) size pre-check before streaming 64 KiB SHA-256).
pub fn verifyFileStamp(path: []const u8, expected: DiskStamp) !void {
    const file = std.fs.cwd().openFile(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.DatabaseChanged,
        else => return err,
    };
    defer file.close();
    const size = try file.getEndPos();
    if (size != expected.size) return error.DatabaseChanged;
    const actual = streamHashAndOptionalCopy(file, null) catch |err| switch (err) {
        error.InvalidJsonSize => return error.DatabaseChanged,
        else => return err,
    };
    if (actual.size != expected.size or !std.mem.eql(u8, &expected.hash, &actual.hash)) {
        return error.DatabaseChanged;
    }
}

fn readFileInternal(allocator: Allocator, path: []const u8, comptime compute_hash: bool) !(if (compute_hash) LoadedFile else types.Snapshot) {
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();
    const size = try file.getEndPos();
    if (size == 0 or size > types.max_file_bytes) return error.InvalidJsonSize;
    const raw = file.readToEndAlloc(allocator, types.max_file_bytes) catch |err| switch (err) {
        error.FileTooBig => return error.InvalidJsonSize,
        else => return err,
    };
    defer allocator.free(raw);
    const snap = try parseBytes(allocator, raw);
    if (compute_hash) {
        return .{ .snapshot = snap, .stamp = .{ .hash = hashBytes(raw), .size = raw.len } };
    }
    return snap;
}

pub fn readFileWithHash(allocator: Allocator, path: []const u8) !LoadedFile {
    return readFileInternal(allocator, path, true);
}

pub fn readFile(allocator: Allocator, path: []const u8) !types.Snapshot {
    return readFileInternal(allocator, path, false);
}

const keyLit = schema.keyLit;

/// Canonical fixed-schema registration JSON writer owned by `domain.reaction`.
pub const writeRegistrationJson = domain.reaction.writeRegistrationJson;

/// Streams JSON2 encoding of `data` to any `std.Io.Writer` driven strictly from `domain.json2_schema`.
fn writeJson(w: *std.Io.Writer, data: types.Data) !void {
    try w.print(
        "{{" ++ keyLit(RootKey, .format) ++ "\"ChatPalette\"," ++
            keyLit(RootKey, .version) ++ "{d}," ++
            keyLit(RootKey, .profiles) ++ "[",
        .{format_version},
    );
    for (data.profiles, 0..) |profile, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{" ++ keyLit(ProfileKey, .id));
        try writeJsonString(w, profile.id);
        try w.writeAll("," ++ keyLit(ProfileKey, .name));
        try writeJsonString(w, profile.name);
        try w.writeAll("," ++ keyLit(ProfileKey, .channel));
        try writeJsonString(w, profile.channel);
        try w.writeAll("," ++ keyLit(ProfileKey, .items) ++ "[");
        try writeItems(w, profile.items);
        try w.writeAll("]}");
    }
    try w.writeAll("]," ++ keyLit(RootKey, .sharedItems) ++ "[");
    try writeItems(w, data.shared_items);
    try w.writeAll("]," ++ keyLit(RootKey, .preferences) ++ "{" ++ keyLit(PrefKey, .inputProfileId));
    try writeJsonString(w, data.preferences.input_profile_id);
    try w.print(
        "," ++ keyLit(PrefKey, .autoMode) ++ "{d}," ++
            keyLit(PrefKey, .reactionKind) ++ "{d}," ++
            keyLit(PrefKey, .reactionCount) ++ "{d}," ++
            keyLit(PrefKey, .reactionIntervalMs) ++ "{d}," ++
            keyLit(PrefKey, .shortcutKeys) ++ "{{",
        .{
            @intFromBool(data.preferences.auto_mode),
            data.preferences.reaction_kind,
            data.preferences.reaction_count,
            data.preferences.reaction_interval_ms,
        },
    );
    for (action_names, data.preferences.shortcut_keys, 0..) |name, key, i| {
        if (i != 0) try w.writeByte(',');
        try writeJsonString(w, name);
        try w.writeByte(':');
        try writeJsonString(w, key);
    }
    try w.writeAll("}}," ++ keyLit(RootKey, .reactionRegistrations) ++ "[");
    for (data.registrations, 0..) |reg, i| {
        if (i != 0) try w.writeByte(',');
        try writeRegistrationJson(w, reg);
    }
    try w.writeAll("]}\n");
}

pub fn encodeJson(allocator: Allocator, data: types.Data) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try writeJson(&out.writer, data);
    return out.toOwnedSlice();
}

fn writeItems(w: *std.Io.Writer, items: []const types.Item) !void {
    for (items, 0..) |item, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{" ++ keyLit(ItemKey, .id));
        try writeJsonString(w, item.id);
        try w.writeAll("," ++ keyLit(ItemKey, .name));
        try writeJsonString(w, item.name);
        try w.writeAll("," ++ keyLit(ItemKey, .text));
        try writeJsonString(w, item.text);
        try w.print("," ++ keyLit(ItemKey, .slot) ++ "{d}}}", .{item.slot});
    }
}

fn writeJsonString(w: *std.Io.Writer, value: []const u8) !void {
    try std.json.Stringify.encodeJsonString(value, .{}, w);
}

const HashingFileWriter = struct {
    file: std.fs.File,
    hasher: std.crypto.hash.sha2.Sha256,
    written_bytes: u64 = 0,
    io_err: ?anyerror = null,
    interface: std.Io.Writer,

    fn init(file: std.fs.File, buf: []u8) HashingFileWriter {
        return .{
            .file = file,
            .hasher = std.crypto.hash.sha2.Sha256.init(.{}),
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = buf,
            },
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *HashingFileWriter = @alignCast(@fieldParentPtr("interface", w));
        if (w.end > 0) {
            self.writeChunk(w.buffer[0..w.end]) catch |err| {
                self.io_err = err;
                return error.WriteFailed;
            };
            w.end = 0;
        }
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            if (slice.len == 0) continue;
            self.writeChunk(slice) catch |err| {
                self.io_err = err;
                return error.WriteFailed;
            };
            written += slice.len;
        }
        const last = data[data.len - 1];
        if (last.len != 0) {
            for (0..splat) |_| {
                self.writeChunk(last) catch |err| {
                    self.io_err = err;
                    return error.WriteFailed;
                };
                written += last.len;
            }
        }
        return written;
    }

    fn writeChunk(self: *HashingFileWriter, chunk: []const u8) !void {
        if (chunk.len > types.max_file_bytes -| self.written_bytes) return error.InvalidJsonSize;
        self.hasher.update(chunk);
        try self.file.writeAll(chunk);
        self.written_bytes += chunk.len;
    }
};

fn ensureParentDir(path: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len != 0) try std.fs.cwd().makePath(parent);
    }
}

/// Sibling advisory exclusive lock (`<path>.lock`) using Win32 `LockFileEx` so concurrent writers
/// serialize cleanly without `FILE_FLAG_DELETE_ON_CLOSE` races and read-only directories fail immediately
/// (`error.AccessDenied`, 0ms) instead of sleeping for 1 second.
pub const FileLock = struct {
    handle: win_core.HANDLE,

    pub fn acquire(allocator: Allocator, path: []const u8) !FileLock {
        return acquireWithOptions(allocator, path, true);
    }

    pub fn acquireExisting(allocator: Allocator, path: []const u8) !FileLock {
        return acquireWithOptions(allocator, path, false);
    }

    fn acquireWithOptions(allocator: Allocator, path: []const u8, create_parent: bool) !FileLock {
        if (create_parent) try ensureParentDir(path);
        const lock_path = try std.fmt.allocPrint(allocator, "{s}.lock", .{path});
        defer allocator.free(lock_path);
        const lock_w = try win_core.toExtendedWinPathW(allocator, lock_path);
        defer allocator.free(lock_w);

        const h = win_core.CreateFileW(
            lock_w.ptr,
            win_core.GENERIC_READ | win_core.GENERIC_WRITE,
            win_core.FILE_SHARE_READ | win_core.FILE_SHARE_WRITE,
            null,
            win_core.OPEN_ALWAYS,
            win_core.FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (h == win_core.INVALID_HANDLE_VALUE) {
            return switch (win_core.GetLastError()) {
                win_core.ERROR_ACCESS_DENIED => error.AccessDenied,
                win_core.ERROR_PATH_NOT_FOUND => error.FileNotFound,
                win_core.ERROR_DISK_FULL => error.NoSpaceLeft,
                win_core.ERROR_SHARING_VIOLATION => error.FileBusy,
                else => error.Unexpected,
            };
        }
        errdefer _ = win_core.CloseHandle(h);

        var ov: win_core.OVERLAPPED = .{};
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            if (win_core.LockFileEx(
                h,
                win_core.LOCKFILE_EXCLUSIVE_LOCK | win_core.LOCKFILE_FAIL_IMMEDIATELY,
                0,
                1,
                0,
                &ov,
            ) != 0) {
                return .{ .handle = h };
            }
            const err = win_core.GetLastError();
            switch (err) {
                win_core.ERROR_LOCK_VIOLATION => {
                    if (attempt >= 40) return error.FileBusy;
                    std.Thread.sleep(25 * std.time.ns_per_ms);
                },
                win_core.ERROR_ACCESS_DENIED => return error.AccessDenied,
                else => return error.Unexpected,
            }
        }
    }

    pub fn release(self: FileLock) void {
        var ov: win_core.OVERLAPPED = .{};
        _ = win_core.UnlockFileEx(self.handle, 0, 1, 0, &ov);
        _ = win_core.CloseHandle(self.handle);
    }
};

fn moveFileAtomic(allocator: Allocator, src_path: []const u8, dest_path: []const u8, replace_existing: bool) !void {
    const src_w = try win_core.toExtendedWinPathW(allocator, src_path);
    defer allocator.free(src_w);
    const dest_w = try win_core.toExtendedWinPathW(allocator, dest_path);
    defer allocator.free(dest_w);
    const flags: win_core.DWORD = if (replace_existing)
        win_core.MOVEFILE_REPLACE_EXISTING | win_core.MOVEFILE_WRITE_THROUGH
    else
        win_core.MOVEFILE_WRITE_THROUGH;

    // Retry transient Windows Defender / antivirus / indexer sharing or range locks.
    var delay_ms: u64 = 10;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        if (win_core.MoveFileExW(src_w.ptr, dest_w.ptr, flags) != 0) return;
        const err = win_core.GetLastError();
        switch (err) {
            win_core.ERROR_ALREADY_EXISTS, win_core.ERROR_FILE_EXISTS => return error.PathAlreadyExists,
            win_core.ERROR_FILE_NOT_FOUND, win_core.ERROR_PATH_NOT_FOUND => return error.FileNotFound,
            win_core.ERROR_DISK_FULL => return error.NoSpaceLeft,
            win_core.ERROR_ACCESS_DENIED => {
                if (attempt >= 2) return error.AccessDenied;
                std.Thread.sleep(delay_ms * std.time.ns_per_ms);
                delay_ms *= 2;
            },
            win_core.ERROR_SHARING_VIOLATION, win_core.ERROR_LOCK_VIOLATION => {
                if (attempt >= 4) return error.FileBusy;
                std.Thread.sleep(delay_ms * std.time.ns_per_ms);
                delay_ms *= 2;
            },
            else => return error.Unexpected,
        }
    }
}

fn makeSiblingNoncePath(allocator: Allocator, path: []const u8, tag: []const u8) ![]u8 {
    var nonce: [8]u8 = undefined;
    std.crypto.random.bytes(&nonce);
    return std.fmt.allocPrint(allocator, "{s}.{s}-{x}", .{ path, tag, &nonce });
}

const AtomicTempFile = struct {
    allocator: Allocator,
    tmp_path: []u8,
    file: ?std.fs.File,
    committed: bool = false,

    fn create(allocator: Allocator, target_path: []const u8) !AtomicTempFile {
        try ensureParentDir(target_path);
        const tmp_path = try makeSiblingNoncePath(allocator, target_path, "tmp");
        errdefer allocator.free(tmp_path);
        const file = try std.fs.cwd().createFile(tmp_path, .{ .exclusive = true });
        return .{ .allocator = allocator, .tmp_path = tmp_path, .file = file };
    }

    fn syncAndClose(self: *AtomicTempFile) !void {
        if (self.file) |f| {
            self.file = null;
            errdefer f.close();
            try f.sync();
            f.close();
        }
    }

    fn publish(self: *AtomicTempFile, dest_path: []const u8, replace_existing: bool) !void {
        try self.syncAndClose();
        try moveFileAtomic(self.allocator, self.tmp_path, dest_path, replace_existing);
        self.committed = true;
    }

    fn deinit(self: *AtomicTempFile) void {
        if (self.file) |f| {
            f.close();
            self.file = null;
        }
        if (!self.committed) deleteFileBestEffort(self.allocator, self.tmp_path);
        self.allocator.free(self.tmp_path);
    }
};

pub fn deleteFileBestEffort(allocator: Allocator, path: []const u8) void {
    const path_w = win_core.toExtendedWinPathW(allocator, path) catch {
        std.fs.cwd().deleteFile(path) catch {};
        return;
    };
    defer allocator.free(path_w);
    _ = win_core.DeleteFileW(path_w.ptr);
}

/// Streams `data` directly to a sibling temp file while computing SHA-256 + byte length in a single
/// 64 KiB buffered pass, syncs to disk, atomically moves into `path`, and returns the `DiskStamp`.
pub fn writeAtomicJson(allocator: Allocator, path: []const u8, data: types.Data, replace_existing: bool) !DiskStamp {
    var tmp = try AtomicTempFile.create(allocator, path);
    defer tmp.deinit();
    var io_buf: [64 * 1024]u8 = undefined;
    var writer = HashingFileWriter.init(tmp.file.?, &io_buf);
    writeJson(&writer.interface, data) catch |err| return writer.io_err orelse err;
    writer.interface.flush() catch |err| return writer.io_err orelse err;
    if (writer.written_bytes == 0 or writer.written_bytes > types.max_file_bytes) return error.InvalidJsonSize;
    const stamp: DiskStamp = .{ .hash = writer.hasher.finalResult(), .size = writer.written_bytes };
    try tmp.publish(path, replace_existing);
    return stamp;
}

const single_pass_copy_limit: usize = 4 * 1024 * 1024;

/// Streams raw bytes from `src_path` to a sibling temp file next to `dest_path`, verifying
/// `expected_stamp` BEFORE creating destination directories or temp files so `DatabaseChanged`
/// leaves zero filesystem side effects. Uses a single read + single SHA-256 pass for typical
/// settings files (`<= 4 MiB`) and falls back to bounded 64 KiB streaming for larger files.
pub fn copyFileAtomicExclusive(allocator: Allocator, src_path: []const u8, dest_path: []const u8, expected_stamp: ?DiskStamp) !DiskStamp {
    const src = std.fs.cwd().openFile(src_path, .{}) catch |err| {
        if (expected_stamp != null and err == error.FileNotFound) return error.DatabaseChanged;
        return err;
    };
    defer src.close();
    if (expected_stamp) |expected| {
        const size = try src.getEndPos();
        if (size != expected.size) return error.DatabaseChanged;
        if (size <= single_pass_copy_limit) {
            const buf = try allocator.alloc(u8, @intCast(size));
            defer allocator.free(buf);
            const got = try src.readAll(buf);
            if (got != buf.len) return error.DatabaseChanged;
            const digest = hashBytes(buf);
            if (!std.mem.eql(u8, &expected.hash, &digest)) return error.DatabaseChanged;
            var tmp = try AtomicTempFile.create(allocator, dest_path);
            defer tmp.deinit();
            try tmp.file.?.writeAll(buf);
            try tmp.publish(dest_path, false);
            return .{ .hash = digest, .size = size };
        }
        const verified = streamHashAndOptionalCopy(src, null) catch |err| {
            if (err == error.InvalidJsonSize) return error.DatabaseChanged;
            return err;
        };
        if (verified.size != expected.size or !std.mem.eql(u8, &expected.hash, &verified.hash)) {
            return error.DatabaseChanged;
        }
        try src.seekTo(0);
    }
    var tmp = try AtomicTempFile.create(allocator, dest_path);
    defer tmp.deinit();
    const actual_stamp = streamHashAndOptionalCopy(src, tmp.file.?) catch |err| {
        if (expected_stamp != null and err == error.InvalidJsonSize) return error.DatabaseChanged;
        return err;
    };
    if (expected_stamp) |expected| {
        if (actual_stamp.size != expected.size or !std.mem.eql(u8, &expected.hash, &actual_stamp.hash)) {
            return error.DatabaseChanged;
        }
    }
    try tmp.publish(dest_path, false);
    return actual_stamp;
}

/// Moves a broken settings file aside under `FileLock` with resilient Defender retry so startup can recreate a clean settings file.
pub fn backupForReset(allocator: Allocator, path: []const u8) ![]u8 {
    const lock = try FileLock.acquire(allocator, path);
    defer lock.release();
    const dest = try makeSiblingNoncePath(allocator, path, "broken");
    errdefer allocator.free(dest);
    try moveFileAtomic(allocator, path, dest, false);
    return dest;
}

test "parseStrictInt rejects -0, leading zeros, and non-integers" {
    const t = std.testing;
    try t.expectEqual(@as(?i64, 0), parseStrictInt("0"));
    try t.expectEqual(@as(?i64, -1), parseStrictInt("-1"));
    try t.expectEqual(@as(?i64, 42), parseStrictInt("42"));
    try t.expect(parseStrictInt("-0") == null);
    try t.expect(parseStrictInt("00") == null);
    try t.expect(parseStrictInt("01") == null);
    try t.expect(parseStrictInt("-01") == null);
    try t.expect(parseStrictInt("-") == null);
    try t.expect(parseStrictInt("+1") == null);
    try t.expect(parseStrictInt("50000.0") == null);
}
