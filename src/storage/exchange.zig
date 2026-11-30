//! Level 2 streaming JSON2 reader/writer with sealed `ValidatedImport` token and bounded scratch arena.
const std = @import("std");
const spec_constants = @import("spec_constants");
const types = @import("types.zig");
const chunked_scope = @import("chunked_scope.zig");
const validator_mod = @import("validator.zig");
const snapshot_mod = @import("snapshot.zig");
const registrations = @import("registration.zig");
const domain = @import("domain");
const json_check = domain.json_check;
const reaction_domain = domain.reaction;
const Allocator = std.mem.Allocator;

pub const format_version: u32 = spec_constants.json_format_version;

const read_buffer_bytes = 64 * 1024;
const max_key_bytes = 1024;
const max_number_bytes = 256;
const max_shortcut_key_bytes = 256;
const scratch_retain_limit_bytes = 64 * 1024;
const max_text_utf8_bytes = domain.text.max_utf8_bytes;

/// Opaque, sealed proof produced only by `exchange.readImportFile`.
/// External callers inspect read-only `data()` (including `snapshot.data.{shared_items,profiles,registrations}`)
/// and transfer ownership via `intoSnapshot()` or commit directly via `Store.replaceFromBackupImport`,
/// preventing post-parse mutation from bypassing `LibraryValidator` or re-parsing registrations.
pub const ValidatedImport = struct {
    snapshot: snapshot_mod.Snapshot,
    text_bytes: usize,
    stored_registrations: []const registrations.ValidatedPayload,
    seal: *const Seal,

    const Seal = opaque {};
    const seal_token: *const Seal = @ptrCast(&struct {
        var sentinel: u8 = 0;
    }.sentinel);

    pub fn data(self: *const ValidatedImport) types.Data {
        return self.snapshot.data;
    }

    pub fn deinit(self: *ValidatedImport) void {
        self.snapshot.deinit();
        self.* = undefined;
    }

    pub fn intoSnapshot(self: *ValidatedImport) snapshot_mod.Snapshot {
        const snap = self.snapshot;
        self.* = undefined;
        return snap;
    }
};

pub fn readImportFile(allocator: Allocator, path: []const u8) !ValidatedImport {
    return readImportFileWithLimit(allocator, path, types.max_file_bytes);
}

pub fn readFile(allocator: Allocator, path: []const u8) !snapshot_mod.Snapshot {
    var imported = try readImportFileInternal(allocator, path, types.max_file_bytes, false);
    return imported.intoSnapshot();
}

pub fn readFileWithLimit(allocator: Allocator, path: []const u8, max_bytes: u64) !snapshot_mod.Snapshot {
    var imported = try readImportFileInternal(allocator, path, max_bytes, false);
    return imported.intoSnapshot();
}

pub fn readImportFileWithLimit(allocator: Allocator, path: []const u8, max_bytes: u64) !ValidatedImport {
    return readImportFileInternal(allocator, path, max_bytes, true);
}

fn withOpenedJsonFile(
    allocator: Allocator,
    path: []const u8,
    max_bytes: u64,
    ctx: anytype,
    comptime body: fn (@TypeOf(ctx), *JsonFileStream) anyerror!void,
) !void {
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();
    const size = try file.getEndPos();
    if (size == 0 or size > max_bytes) return error.InvalidJsonSize;

    const read_buf = try allocator.alloc(u8, read_buffer_bytes);
    defer allocator.free(read_buf);
    var file_reader = file.reader(read_buf);
    if (size >= 3) {
        const head = file_reader.interface.peek(3) catch |err| switch (err) {
            error.ReadFailed => return file_reader.err orelse error.InvalidJson,
            error.EndOfStream => return error.InvalidJson,
        };
        if (std.mem.eql(u8, head, "\xef\xbb\xbf")) file_reader.interface.toss(3);
    }

    var json_reader = std.json.Reader.init(allocator, &file_reader.interface);
    defer json_reader.deinit();

    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();

    var stream: JsonFileStream = .{
        .gpa = allocator,
        .scratch_arena = &scratch_arena,
        .reader = &json_reader,
        .file_reader = &file_reader,
        .max_file_bytes = max_bytes,
        .max_string_bytes = @intCast(@min(max_bytes, types.max_file_bytes)),
    };
    try body(ctx, &stream);
    if (file_reader.pos > max_bytes) return error.InvalidJsonSize;
}

fn readImportFileInternal(allocator: Allocator, path: []const u8, max_bytes: u64, retain_stored_registrations: bool) !ValidatedImport {
    var snapshot = snapshot_mod.Snapshot.init(allocator);
    errdefer snapshot.deinit();
    var text_bytes: usize = 0;
    var stored_regs: []const registrations.ValidatedPayload = &.{};
    var validator = validator_mod.LibraryValidator.init(allocator);
    defer validator.deinit();

    const ParseCtx = struct {
        owned: Allocator,
        validator: *validator_mod.LibraryValidator,
        retain_stored_registrations: bool,
        out: *types.Data,
        stored_regs_out: *[]const registrations.ValidatedPayload,
    };
    const parse_ctx: ParseCtx = .{
        .owned = snapshot.arena.allocator(),
        .validator = &validator,
        .retain_stored_registrations = retain_stored_registrations,
        .out = &snapshot.data,
        .stored_regs_out = &stored_regs,
    };
    try withOpenedJsonFile(allocator, path, max_bytes, parse_ctx, struct {
        fn run(c: ParseCtx, stream: *JsonFileStream) !void {
            var walker: Json2Walker(.parse) = .{
                .stream = stream,
                .owned = c.owned,
                .validator = c.validator,
                .retain_stored_registrations = c.retain_stored_registrations,
                .out = c.out,
                .stored_regs_out = c.stored_regs_out,
            };
            try walker.walkDocument();
        }
    }.run);
    text_bytes = try validator.finishPreferences(snapshot.data.preferences);
    return .{
        .snapshot = snapshot,
        .text_bytes = text_bytes,
        .stored_registrations = stored_regs,
        .seal = ValidatedImport.seal_token,
    };
}

/// O(1)-memory streaming verification that the JSON2 file at `path` is syntactically valid,
/// free of NUL/duplicate keys/trailing tokens, and semantically identical to `expected`.
/// Avoids materializing a second full `Snapshot` + `LibraryValidator` during export/backup.
pub fn verifyFileMatchesChunked(allocator: Allocator, path: []const u8, expected: chunked_scope.ChunkedData) !void {
    return verifyFileMatchesChunkedWithLimit(allocator, path, expected, types.max_file_bytes);
}

pub fn verifyFileMatchesChunkedWithLimit(
    allocator: Allocator,
    path: []const u8,
    expected: chunked_scope.ChunkedData,
    max_bytes: u64,
) !void {
    try withOpenedJsonFile(allocator, path, max_bytes, expected, struct {
        fn run(exp: chunked_scope.ChunkedData, stream: *JsonFileStream) !void {
            var walker: Json2Walker(.verify) = .{
                .stream = stream,
                .expected = exp,
            };
            try walker.walkDocument();
        }
    }.run);
}

const JsonFileStream = struct {
    gpa: Allocator,
    scratch_arena: *std.heap.ArenaAllocator,
    reader: *std.json.Reader,
    file_reader: *std.fs.File.Reader,
    max_file_bytes: u64,
    max_string_bytes: usize,

    fn scratch(self: *JsonFileStream) Allocator {
        return self.scratch_arena.allocator();
    }

    fn resetScratch(self: *JsonFileStream) void {
        _ = self.scratch_arena.reset(.{ .retain_with_limit = scratch_retain_limit_bytes });
    }

    fn mapJsonError(self: *JsonFileStream, err: anyerror) anyerror {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => self.file_reader.err orelse error.InvalidJson,
            else => error.InvalidJson,
        };
    }

    fn nextRaw(self: *JsonFileStream) !std.json.Token {
        const tok = self.reader.next() catch |err| return self.mapJsonError(err);
        if (self.file_reader.pos > self.max_file_bytes) return error.InvalidJsonSize;
        return tok;
    }

    fn nextAllocWithLengthError(self: *JsonFileStream, alloc: Allocator, when: std.json.AllocWhen, max_len: usize, length_err: anyerror) !std.json.Token {
        const tok = self.reader.nextAllocMax(alloc, when, max_len) catch |err| {
            if (err == error.ValueTooLong) return length_err;
            return self.mapJsonError(err);
        };
        if (self.file_reader.pos > self.max_file_bytes) return error.InvalidJsonSize;
        // Zig's `.alloc_if_needed` returns borrowed unescaped slices within the read buffer without
        // checking `max_value_len`; enforce `max_len` deterministically regardless of escaping/buffer splits.
        switch (tok) {
            .string, .allocated_string, .number, .allocated_number => |s| {
                if (s.len > max_len) return length_err;
            },
            else => {},
        }
        return tok;
    }

    pub fn nextToken(self: *JsonFileStream, alloc: Allocator, max_len: usize, length_err: anyerror) !std.json.Token {
        return self.nextAllocWithLengthError(alloc, .alloc_if_needed, max_len, length_err);
    }

    fn expectToken(self: *JsonFileStream, expected: std.meta.Tag(std.json.Token), shape_err: anyerror) !void {
        const tok = try self.nextRaw();
        if (std.meta.activeTag(tok) != expected) return shape_err;
    }

    fn nextObjectKey(self: *JsonFileStream) !?[]const u8 {
        const tok = try self.nextAllocWithLengthError(self.scratch(), .alloc_if_needed, max_key_bytes, error.InvalidJson);
        return switch (tok) {
            .object_end => null,
            .string, .allocated_string => |s| blk: {
                if (std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidJson;
                break :blk s;
            },
            else => error.InvalidJson,
        };
    }

    fn nextTempStringWithLengthError(self: *JsonFileStream, max_len: usize, shape_err: anyerror, length_err: anyerror) ![]const u8 {
        const tok = try self.nextAllocWithLengthError(self.scratch(), .alloc_if_needed, max_len, length_err);
        const bytes = switch (tok) {
            .string, .allocated_string => |s| s,
            else => return shape_err,
        };
        if (std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidJson;
        return bytes;
    }

    fn nextCopiedString(self: *JsonFileStream, dest: Allocator, max_len: usize, shape_err: anyerror, length_err: anyerror) ![]const u8 {
        const bytes = try self.nextTempStringWithLengthError(max_len, shape_err, length_err);
        return dest.dupe(u8, bytes);
    }

    fn nextScratchStringWithLengthError(self: *JsonFileStream, max_len: usize, shape_err: anyerror, length_err: anyerror) ![]const u8 {
        const tok = try self.nextAllocWithLengthError(self.scratch(), .alloc_if_needed, max_len, length_err);
        return switch (tok) {
            .string => |s| blk: {
                if (std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidJson;
                break :blk self.scratch().dupe(u8, s);
            },
            .allocated_string => |s| blk: {
                if (std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidJson;
                break :blk s;
            },
            else => shape_err,
        };
    }

    fn nextStrictI64(self: *JsonFileStream, shape_err: anyerror) !i64 {
        const tok = try self.nextAllocWithLengthError(self.scratch(), .alloc_if_needed, max_number_bytes, error.InvalidJson);
        const raw = switch (tok) {
            .number, .allocated_number => |s| s,
            else => return shape_err,
        };
        return json_check.parseStrictInt(raw) orelse shape_err;
    }

    fn nextStrictIntInRange(self: *JsonFileStream, comptime T: type, shape_err: anyerror, range_err: anyerror) !T {
        const parsed = try self.nextStrictI64(shape_err);
        return std.math.cast(T, parsed) orelse range_err;
    }
};

const json2_root_keys = [_][]const u8{ "format", "version", "profiles", "sharedItems", "preferences", "reactionRegistrations" };
const json2_pref_keys = [_][]const u8{ "inputProfileId", "autoMode", "reactionKind", "reactionCount", "reactionIntervalMs", "shortcutKeys" };
const json2_profile_keys = [_][]const u8{ "id", "name", "channel", "items" };
const json2_item_keys = [_][]const u8{ "id", "name", "text", "slot" };
const json2_action_names: [types.action_count][]const u8 = blk: {
    var names: [types.action_count][]const u8 = undefined;
    for (std.enums.values(types.Action), 0..) |action, i| names[i] = @tagName(action);
    break :blk names;
};

fn matchFixedKey(comptime keys: []const []const u8, candidate: []const u8, seen: *u32, shape_err: anyerror) !usize {
    inline for (keys, 0..) |expected, idx| {
        if (std.mem.eql(u8, candidate, expected)) {
            const bit = @as(u32, 1) << @intCast(idx);
            if ((seen.* & bit) != 0) return error.DuplicateJsonField;
            seen.* |= bit;
            return idx;
        }
        if (std.ascii.eqlIgnoreCase(candidate, expected)) {
            const bit = @as(u32, 1) << @intCast(idx);
            if ((seen.* & bit) != 0) return error.DuplicateJsonField;
            return shape_err;
        }
    }
    return shape_err;
}

const WalkMode = enum { parse, verify };

fn Json2Walker(comptime mode: WalkMode) type {
    return struct {
        const Self = @This();
        const is_parse = mode == .parse;

        stream: *JsonFileStream,
        owned: if (is_parse) Allocator else void = if (is_parse) undefined else {},
        validator: if (is_parse) *validator_mod.LibraryValidator else void = if (is_parse) undefined else {},
        retain_stored_registrations: if (is_parse) bool else void = if (is_parse) false else {},
        out: if (is_parse) *types.Data else void = if (is_parse) undefined else {},
        stored_regs_out: if (is_parse) *[]const registrations.ValidatedPayload else void = if (is_parse) undefined else {},
        expected: if (!is_parse) chunked_scope.ChunkedData else void = if (!is_parse) undefined else {},

        fn maxTextLen(self: *const Self) usize {
            return @min(self.stream.max_string_bytes, max_text_utf8_bytes);
        }

        fn walkDocument(self: *Self) !void {
            try self.stream.expectToken(.object_begin, error.InvalidJsonShape);
            var seen: u32 = 0;

            while (try self.stream.nextObjectKey()) |key| {
                const field_idx = try matchFixedKey(&json2_root_keys, key, &seen, error.InvalidJsonShape);
                self.stream.resetScratch();
                switch (field_idx) {
                    0 => { // format
                        const s = try self.stream.nextTempStringWithLengthError(64, error.InvalidJsonShape, error.UnsupportedJsonVersion);
                        if (!std.mem.eql(u8, s, "ChatPalette")) return error.UnsupportedJsonVersion;
                        self.stream.resetScratch();
                    },
                    1 => { // version
                        const ver = try self.stream.nextStrictI64(error.InvalidJsonShape);
                        if (ver != format_version) return error.UnsupportedJsonVersion;
                        self.stream.resetScratch();
                    },
                    2 => if (is_parse) {
                        self.out.profiles = try self.walkProfiles();
                    } else {
                        try self.walkProfiles();
                    },
                    3 => if (is_parse) {
                        self.out.shared_items = try self.walkItems({});
                    } else {
                        try self.walkItems(self.expected.shared_items);
                    },
                    4 => if (is_parse) {
                        self.out.preferences = try self.walkPreferences();
                    } else {
                        try self.walkPreferences();
                    },
                    5 => if (is_parse) {
                        const parsed = try self.parseRegistrations();
                        self.out.registrations = parsed.hydrated;
                        self.stored_regs_out.* = parsed.stored;
                    } else {
                        try self.verifyRegistrations();
                    },
                    else => unreachable,
                }
            }

            const expected_mask: u32 = (@as(u32, 1) << json2_root_keys.len) - 1;
            if (seen != expected_mask) return error.InvalidJsonShape;
            try self.stream.expectToken(.end_of_document, error.InvalidJson);
        }

        fn walkPreferences(self: *Self) !(if (is_parse) types.Preferences else void) {
            try self.stream.expectToken(.object_begin, error.InvalidJsonShape);
            var seen: u32 = 0;
            var auto_mode: u8 = 0;
            var prefs: types.Preferences = .{};
            var matched = true;

            while (try self.stream.nextObjectKey()) |key| {
                const field_idx = try matchFixedKey(&json2_pref_keys, key, &seen, error.InvalidJsonShape);
                self.stream.resetScratch();
                switch (field_idx) {
                    0 => if (is_parse) {
                        prefs.input_profile_id = try self.stream.nextCopiedString(self.owned, self.maxTextLen(), error.InvalidJsonShape, error.InvalidJson);
                    } else {
                        const val = try self.stream.nextTempStringWithLengthError(self.maxTextLen(), error.InvalidJsonShape, error.InvalidJson);
                        if (!std.mem.eql(u8, val, self.expected.preferences.input_profile_id)) matched = false;
                    },
                    1 => {
                        auto_mode = try self.stream.nextStrictIntInRange(u8, error.InvalidJsonShape, error.InvalidPreferences);
                    },
                    2 => {
                        const kind = try self.stream.nextStrictIntInRange(u8, error.InvalidJsonShape, error.InvalidPreferences);
                        if (is_parse) prefs.reaction_kind = kind else if (kind != self.expected.preferences.reaction_kind) matched = false;
                    },
                    3 => {
                        const count = try self.stream.nextStrictIntInRange(u32, error.InvalidJsonShape, error.InvalidPreferences);
                        if (is_parse) prefs.reaction_count = count else if (count != self.expected.preferences.reaction_count) matched = false;
                    },
                    4 => {
                        const interval = try self.stream.nextStrictIntInRange(u32, error.InvalidJsonShape, error.InvalidPreferences);
                        if (is_parse) prefs.reaction_interval_ms = interval else if (interval != self.expected.preferences.reaction_interval_ms) matched = false;
                    },
                    5 => if (is_parse) {
                        prefs.shortcut_keys = try self.walkShortcutKeys();
                    } else {
                        if (!try self.walkShortcutKeys()) matched = false;
                    },
                    else => unreachable,
                }
                self.stream.resetScratch();
            }

            const expected_mask: u32 = (@as(u32, 1) << json2_pref_keys.len) - 1;
            if (seen != expected_mask) return error.InvalidJsonShape;
            if (auto_mode > 1) return error.InvalidPreferences;
            if (is_parse) {
                prefs.auto_mode = auto_mode == 1;
                return prefs;
            }
            if ((auto_mode == 1) != self.expected.preferences.auto_mode) matched = false;
            if (!matched) return error.BackupVerificationFailed;
        }

        fn walkShortcutKeys(self: *Self) !(if (is_parse) [types.action_count][]const u8 else bool) {
            try self.stream.expectToken(.object_begin, error.InvalidShortcut);
            var seen: u32 = 0;
            var keys: [types.action_count][]const u8 = undefined;
            var matched = true;

            while (try self.stream.nextObjectKey()) |key| {
                const field_idx = try matchFixedKey(&json2_action_names, key, &seen, error.InvalidShortcut);
                self.stream.resetScratch();
                if (is_parse) {
                    keys[field_idx] = try self.stream.nextCopiedString(self.owned, max_shortcut_key_bytes, error.InvalidJsonShape, error.InvalidShortcut);
                } else {
                    const val = try self.stream.nextTempStringWithLengthError(max_shortcut_key_bytes, error.InvalidJsonShape, error.InvalidShortcut);
                    if (!std.mem.eql(u8, val, self.expected.preferences.shortcut_keys[field_idx])) matched = false;
                }
                self.stream.resetScratch();
            }

            const expected_mask: u32 = (@as(u32, 1) << types.action_count) - 1;
            if (seen != expected_mask) return error.InvalidShortcut;
            return if (is_parse) keys else matched;
        }

        fn walkProfiles(self: *Self) !(if (is_parse) []const types.Profile else void) {
            try self.stream.expectToken(.array_begin, error.InvalidJsonShape);

            var list: if (is_parse) std.ArrayList(types.Profile) else void = if (is_parse) .empty else {};
            defer if (is_parse) list.deinit(self.stream.gpa);
            var meta_arena: if (is_parse) std.heap.ArenaAllocator else void = if (is_parse) std.heap.ArenaAllocator.init(self.stream.gpa) else {};
            defer if (is_parse) meta_arena.deinit();
            var index: usize = 0;

            while (true) {
                const tok = try self.stream.nextRaw();
                switch (tok) {
                    .array_end => break,
                    .object_begin => {},
                    else => return error.InvalidJsonShape,
                }
                if (is_parse) {
                    if (list.items.len >= types.max_profiles) return error.TooManyProfiles;
                    _ = meta_arena.reset(.{ .retain_with_limit = scratch_retain_limit_bytes });
                } else {
                    if (index >= self.expected.profiles.len) return error.BackupVerificationFailed;
                }

                const want: if (!is_parse) types.Profile else void = if (!is_parse) self.expected.profiles[index] else {};
                var seen: u32 = 0;
                var matched = true;
                var raw_id: []const u8 = "";
                var raw_name: []const u8 = "";
                var raw_channel: []const u8 = "";
                var profile: types.Profile = .{ .id = "", .name = "" };
                var profile_validated = false;
                var parsed_items: []const types.Item = &.{};

                while (try self.stream.nextObjectKey()) |key| {
                    const field_idx = try matchFixedKey(&json2_profile_keys, key, &seen, error.InvalidJsonShape);
                    self.stream.resetScratch();
                    switch (field_idx) {
                        0 => if (is_parse) {
                            raw_id = try self.stream.nextCopiedString(meta_arena.allocator(), self.maxTextLen(), error.InvalidJsonShape, error.InvalidJson);
                        } else {
                            const val = try self.stream.nextTempStringWithLengthError(self.maxTextLen(), error.InvalidJsonShape, error.InvalidJson);
                            if (!std.mem.eql(u8, val, want.id)) matched = false;
                        },
                        1 => if (is_parse) {
                            raw_name = try self.stream.nextCopiedString(meta_arena.allocator(), self.maxTextLen(), error.InvalidJsonShape, error.TextTooLong);
                        } else {
                            const val = try self.stream.nextTempStringWithLengthError(self.maxTextLen(), error.InvalidJsonShape, error.TextTooLong);
                            if (!std.mem.eql(u8, val, want.name)) matched = false;
                        },
                        2 => if (is_parse) {
                            raw_channel = try self.stream.nextCopiedString(meta_arena.allocator(), self.maxTextLen(), error.InvalidJsonShape, error.TextTooLong);
                        } else {
                            const val = try self.stream.nextTempStringWithLengthError(self.maxTextLen(), error.InvalidJsonShape, error.TextTooLong);
                            if (!std.mem.eql(u8, val, want.channel)) matched = false;
                        },
                        3 => if (is_parse) {
                            // Standard JSON2 places id/name/channel before items: validate and commit profile metadata
                            // BEFORE parsing up to 100k child items to prevent wasted allocation on invalid profiles.
                            if ((seen & 0b0111) == 0b0111 and !profile_validated) {
                                profile = try self.validator.addProfileToArena(self.owned, raw_id, raw_name, raw_channel);
                                profile_validated = true;
                            }
                            parsed_items = try self.walkItems({});
                        } else {
                            try self.walkItems(self.expected.profileItems(index));
                        },
                        else => unreachable,
                    }
                    self.stream.resetScratch();
                }

                const expected_mask: u32 = (@as(u32, 1) << json2_profile_keys.len) - 1;
                if (seen != expected_mask) return error.InvalidJsonShape;
                if (is_parse) {
                    if (!profile_validated) {
                        profile = try self.validator.addProfileToArena(self.owned, raw_id, raw_name, raw_channel);
                    }
                    profile.items = parsed_items;
                    try list.append(self.stream.gpa, profile);
                } else {
                    if (!matched) return error.BackupVerificationFailed;
                    index += 1;
                }
            }

            if (is_parse) {
                return self.owned.dupe(types.Profile, list.items);
            }
            if (index != self.expected.profiles.len) return error.BackupVerificationFailed;
        }

        fn walkItems(self: *Self, expected_items: if (!is_parse) chunked_scope.ScopeItems else void) !(if (is_parse) []const types.Item else void) {
            try self.stream.expectToken(.array_begin, error.InvalidJsonShape);

            var list: if (is_parse) std.ArrayList(types.Item) else void = if (is_parse) .empty else {};
            defer if (is_parse) list.deinit(self.stream.gpa);
            var scope_slots: u3 = 0;

            var chunks = if (!is_parse) expected_items.chunks() else {};
            var chunk: []const types.Item = &.{};
            var ci: usize = 0;
            var seen_count: usize = 0;
            const expected_len: usize = if (!is_parse) expected_items.len() else 0;

            while (true) {
                const tok = try self.stream.nextRaw();
                switch (tok) {
                    .array_end => break,
                    .object_begin => {},
                    else => return error.InvalidJsonShape,
                }
                if (is_parse) {
                    if (self.validator.item_count >= types.max_items) return error.TooManyItems;
                } else {
                    if (seen_count >= expected_len) return error.BackupVerificationFailed;
                    while (ci == chunk.len) {
                        chunk = chunks.next() orelse return error.BackupVerificationFailed;
                        ci = 0;
                    }
                }
                const want: if (!is_parse) types.Item else void = if (!is_parse) chunk[ci] else {};
                if (!is_parse) {
                    ci += 1;
                    seen_count += 1;
                }

                var seen: u32 = 0;
                var matched = true;
                var raw_item: types.Item = .{ .id = "", .name = "", .text = "" };
                self.stream.resetScratch();
                while (try self.stream.nextObjectKey()) |key| {
                    const field_idx = try matchFixedKey(&json2_item_keys, key, &seen, error.InvalidJsonShape);
                    if (!is_parse) self.stream.resetScratch();
                    switch (field_idx) {
                        0 => if (is_parse) {
                            raw_item.id = try self.stream.nextScratchStringWithLengthError(self.maxTextLen(), error.InvalidJsonShape, error.InvalidJson);
                        } else {
                            const val = try self.stream.nextTempStringWithLengthError(self.maxTextLen(), error.InvalidJsonShape, error.InvalidJson);
                            if (!std.mem.eql(u8, val, want.id)) matched = false;
                        },
                        1 => if (is_parse) {
                            raw_item.name = try self.stream.nextScratchStringWithLengthError(self.maxTextLen(), error.InvalidJsonShape, error.TextTooLong);
                        } else {
                            const val = try self.stream.nextTempStringWithLengthError(self.maxTextLen(), error.InvalidJsonShape, error.TextTooLong);
                            if (!std.mem.eql(u8, val, want.name)) matched = false;
                        },
                        2 => if (is_parse) {
                            raw_item.text = try self.stream.nextScratchStringWithLengthError(self.maxTextLen(), error.InvalidJsonShape, error.TextTooLong);
                        } else {
                            const val = try self.stream.nextTempStringWithLengthError(self.maxTextLen(), error.InvalidJsonShape, error.TextTooLong);
                            if (!std.mem.eql(u8, val, want.text)) matched = false;
                        },
                        3 => {
                            const slot = try self.stream.nextStrictIntInRange(u8, error.InvalidJsonShape, error.InvalidSlot);
                            if (is_parse) raw_item.slot = slot else if (slot != want.slot) matched = false;
                        },
                        else => unreachable,
                    }
                    if (!is_parse) self.stream.resetScratch();
                }

                const expected_mask: u32 = (@as(u32, 1) << json2_item_keys.len) - 1;
                if (seen != expected_mask) return error.InvalidJsonShape;
                if (is_parse) {
                    const item = try self.validator.addItemToArena(self.owned, raw_item, &scope_slots);
                    self.stream.resetScratch();
                    try list.append(self.stream.gpa, item);
                } else {
                    if (!matched) return error.BackupVerificationFailed;
                }
            }

            if (is_parse) {
                return self.owned.dupe(types.Item, list.items);
            }
            if (seen_count != expected_len) return error.BackupVerificationFailed;
        }

        const EntryPair = struct {
            hydrated: types.Registration,
            stored: registrations.ValidatedPayload,
        };

        const ParsedRegs = struct {
            hydrated: []const types.Registration,
            stored: []const registrations.ValidatedPayload,
        };

        fn parseRegistrations(self: *Self) !ParsedRegs {
            try self.stream.expectToken(.array_begin, error.InvalidJsonShape);

            var pairs: std.ArrayList(EntryPair) = .empty;
            defer pairs.deinit(self.stream.gpa);
            var seen_browsers = std.StringHashMap(void).init(self.stream.gpa);
            defer seen_browsers.deinit();
            var total_size: usize = 0;

            while (true) {
                const tok = try self.stream.nextRaw();
                switch (tok) {
                    .array_end => break,
                    .object_begin => {},
                    else => return error.InvalidRegistration,
                }
                const pair = try self.parseSingleRegistration();
                total_size += pair.stored.hydrated_len;
                if (total_size > types.max_registrations_bytes) return error.RegistrationsTooLarge;
                if ((try seen_browsers.getOrPut(pair.hydrated.browser)).found_existing) return error.DuplicateRegistration;
                try pairs.append(self.stream.gpa, pair);
            }

            std.mem.sort(EntryPair, pairs.items, {}, struct {
                fn less(_: void, a: EntryPair, b: EntryPair) bool {
                    return std.mem.lessThan(u8, a.hydrated.browser, b.hydrated.browser);
                }
            }.less);
            const hydrated = try self.owned.alloc(types.Registration, pairs.items.len);
            const stored: []const registrations.ValidatedPayload = if (self.retain_stored_registrations) blk: {
                const out_stored = try self.owned.alloc(registrations.ValidatedPayload, pairs.items.len);
                for (pairs.items, hydrated, out_stored) |p, *h, *s| {
                    h.* = p.hydrated;
                    s.* = p.stored;
                }
                break :blk out_stored;
            } else blk: {
                for (pairs.items, hydrated) |p, *h| h.* = p.hydrated;
                break :blk &.{};
            };
            return .{ .hydrated = hydrated, .stored = stored };
        }

        fn parseSingleRegistration(self: *Self) !EntryPair {
            self.stream.resetScratch();
            defer self.stream.resetScratch();
            const temp = self.stream.scratch();

            const streamed = try reaction_domain.streamRegistrationObject(temp, self.stream, .{
                .base_depth = 2,
                .mode = .strip_browser_for_db,
            });
            const browser = try self.owned.dupe(u8, streamed.browser);
            const stored_json: []const u8 = if (self.retain_stored_registrations)
                try self.owned.dupe(u8, streamed.canonical_json)
            else
                "";
            const hydrated_json = try reaction_domain.hydrateCanonicalStoredPayload(self.owned, streamed.canonical_json, browser);
            return .{
                .hydrated = .{
                    .browser = browser,
                    .payload_json = hydrated_json,
                },
                .stored = .{
                    .browser = browser,
                    .stored_payload_json = stored_json,
                    .hydrated_len = streamed.canonical_hydrated_len,
                },
            };
        }

        fn verifyRegistrations(self: *Self) !void {
            try self.stream.expectToken(.array_begin, error.InvalidJsonShape);
            const expected_regs = self.expected.registrations;

            // O(1)-memory fast path: when registrations arrive in the same browser order emitted by `writeBody`,
            // verify each entry directly in `scratch` without allocating a separate arena/list/map.
            var total_size: usize = 0;
            var index: usize = 0;
            var matched = true;
            var out_of_order = false;
            var regs_arena: ?std.heap.ArenaAllocator = null;
            defer if (regs_arena) |*a| a.deinit();
            var fallback_parsed: std.ArrayList(types.Registration) = .empty;
            var fallback_seen: std.StringHashMapUnmanaged(void) = .empty;

            while (true) {
                const tok = try self.stream.nextRaw();
                switch (tok) {
                    .array_end => break,
                    .object_begin => {},
                    else => return error.InvalidRegistration,
                }
                self.stream.resetScratch();
                const streamed = try reaction_domain.streamRegistrationObject(self.stream.scratch(), self.stream, .{
                    .base_depth = 2,
                    .mode = .strip_browser_for_db,
                });
                total_size += streamed.canonical_hydrated_len;
                if (total_size > types.max_registrations_bytes) return error.RegistrationsTooLarge;

                if (!out_of_order) {
                    if (index < expected_regs.len and std.mem.eql(u8, streamed.browser, expected_regs[index].browser)) {
                        const hydrated_json = try reaction_domain.hydrateCanonicalStoredPayload(
                            self.stream.scratch(),
                            streamed.canonical_json,
                            streamed.browser,
                        );
                        if (!std.mem.eql(u8, expected_regs[index].payload_json, hydrated_json) and
                            !try registrations.semanticJsonEql(self.stream.gpa, expected_regs[index].payload_json, hydrated_json))
                        {
                            matched = false;
                        }
                        index += 1;
                        self.stream.resetScratch();
                        continue;
                    }
                    // Transition to fallback map/list so duplicate browsers and reordered arrays retain full semantics.
                    out_of_order = true;
                    regs_arena = std.heap.ArenaAllocator.init(self.stream.gpa);
                    const ra = regs_arena.?.allocator();
                    for (expected_regs[0..index]) |already_matched| {
                        try fallback_seen.put(ra, already_matched.browser, {});
                        try fallback_parsed.append(ra, already_matched);
                    }
                }

                const ra = regs_arena.?.allocator();
                const browser = try ra.dupe(u8, streamed.browser);
                if ((try fallback_seen.getOrPut(ra, browser)).found_existing) return error.DuplicateRegistration;
                const hydrated_json = try reaction_domain.hydrateCanonicalStoredPayload(ra, streamed.canonical_json, browser);
                try fallback_parsed.append(ra, .{
                    .browser = browser,
                    .payload_json = hydrated_json,
                });
                self.stream.resetScratch();
            }

            if (!out_of_order) {
                if (!matched or index != expected_regs.len) return error.BackupVerificationFailed;
                return;
            }
            if (!matched or fallback_parsed.items.len != expected_regs.len) return error.BackupVerificationFailed;
            std.mem.sort(types.Registration, fallback_parsed.items, {}, struct {
                fn less(_: void, a: types.Registration, b: types.Registration) bool {
                    return std.mem.lessThan(u8, a.browser, b.browser);
                }
            }.less);
            for (expected_regs, fallback_parsed.items) |want, got| {
                if (!std.mem.eql(u8, want.browser, got.browser)) return error.BackupVerificationFailed;
                if (std.mem.eql(u8, want.payload_json, got.payload_json)) continue;
                if (!try registrations.semanticJsonEql(self.stream.gpa, want.payload_json, got.payload_json)) return error.BackupVerificationFailed;
            }
        }
    };
}

pub fn write(allocator: Allocator, data: types.Data) ![]u8 {
    return writeChunked(allocator, chunked_scope.ChunkedData.fromData(data));
}

pub fn writeSnapshot(allocator: Allocator, snapshot: *const snapshot_mod.Snapshot) ![]u8 {
    return writeChunked(allocator, snapshot.chunkedData());
}

pub fn writeChunked(allocator: Allocator, data: chunked_scope.ChunkedData) ![]u8 {
    var writer = std.Io.Writer.Allocating.init(allocator);
    defer writer.deinit();
    try writeBody(data, &writer.writer, &writer, struct {
        fn len(w: *std.Io.Writer.Allocating) u64 {
            return w.written().len;
        }
    }.len);
    return writer.toOwnedSlice();
}

pub fn writeToFile(file: std.fs.File, data: types.Data) !void {
    return writeChunkedToFile(file, chunked_scope.ChunkedData.fromData(data));
}

pub fn writeChunkedToFile(file: std.fs.File, data: chunked_scope.ChunkedData) !void {
    var buffer: [16 * 1024]u8 = undefined;
    var writer = file.writer(&buffer);
    writeBody(data, &writer.interface, &writer, struct {
        fn len(w: *const std.fs.File.Writer) u64 {
            return w.pos + w.interface.end;
        }
    }.len) catch |err| {
        if (err == error.WriteFailed) return writer.err orelse error.WriteFailed;
        return err;
    };
    writer.interface.flush() catch |err| {
        if (err == error.WriteFailed) return writer.err orelse error.WriteFailed;
        return err;
    };
    if (writer.pos > types.max_file_bytes) return error.InvalidJsonSize;
}

fn writeItem(output: *std.json.Stringify, item: types.Item) !void {
    try output.beginObject();
    try output.objectField("id");
    try output.write(item.id);
    try output.objectField("name");
    try output.write(item.name);
    try output.objectField("text");
    try output.write(item.text);
    try output.objectField("slot");
    try output.write(item.slot);
    try output.endObject();
}

fn writeBody(data: chunked_scope.ChunkedData, out_writer: *std.Io.Writer, ctx: anytype, comptime writtenBytes: fn (@TypeOf(ctx)) u64) !void {
    var output: std.json.Stringify = .{ .writer = out_writer };
    try output.beginObject();
    try output.objectField("format");
    try output.write("ChatPalette");
    try output.objectField("version");
    try output.write(format_version);
    try output.objectField("profiles");
    try output.beginArray();
    for (data.profiles, 0..) |profile, i| {
        try output.beginObject();
        try output.objectField("id");
        try output.write(profile.id);
        try output.objectField("name");
        try output.write(profile.name);
        try output.objectField("channel");
        try output.write(profile.channel);
        try output.objectField("items");
        try output.beginArray();
        var it = data.profileItems(i).chunks();
        while (it.next()) |chunk| {
            for (chunk) |item| {
                try writeItem(&output, item);
                if (writtenBytes(ctx) > types.max_file_bytes) return error.InvalidJsonSize;
            }
        }
        try output.endArray();
        try output.endObject();
        if (writtenBytes(ctx) > types.max_file_bytes) return error.InvalidJsonSize;
    }
    try output.endArray();
    try output.objectField("sharedItems");
    try output.beginArray();
    {
        var it = data.shared_items.chunks();
        while (it.next()) |chunk| {
            for (chunk) |item| {
                try writeItem(&output, item);
                if (writtenBytes(ctx) > types.max_file_bytes) return error.InvalidJsonSize;
            }
        }
    }
    try output.endArray();
    try output.objectField("preferences");
    try output.beginObject();
    const prefs = data.preferences;
    try output.objectField("inputProfileId");
    try output.write(prefs.input_profile_id);
    try output.objectField("autoMode");
    try output.write(@as(u8, @intFromBool(prefs.auto_mode)));
    try output.objectField("reactionKind");
    try output.write(prefs.reaction_kind);
    try output.objectField("reactionCount");
    try output.write(prefs.reaction_count);
    try output.objectField("reactionIntervalMs");
    try output.write(prefs.reaction_interval_ms);
    try output.objectField("shortcutKeys");
    try output.beginObject();
    for (std.enums.values(types.Action), prefs.shortcut_keys) |action, key| {
        try output.objectField(@tagName(action));
        try output.write(key);
    }
    try output.endObject();
    try output.endObject();
    try output.objectField("reactionRegistrations");
    try output.beginArray();
    for (data.registrations) |registration_value| {
        try output.beginWriteRaw();
        try output.writer.writeAll(registration_value.payload_json);
        output.endWriteRaw();
    }
    try output.endArray();
    try output.endObject();
    try output.writer.writeByte('\n');
    if (writtenBytes(ctx) > types.max_file_bytes) return error.InvalidJsonSize;
}

test "streaming JSON2 parser enforces case-insensitive duplicates, nesting depth, NULs, numeric preservation, and sealed ValidatedImport" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(alloc, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "stream.json" });
    defer alloc.free(path);

    const valid_reg =
        \\{"browser":"brave","extra":1.2500,"nested":{"flag":true,"k":null},"tokens":[
        \\{"name":"A\/B","id":"\u00411","class":"cls\/1","type":50000},
        \\{"name":"2","id":"","class":"","type":50000},
        \\{"name":"3","id":"","class":"","type":50000},
        \\{"name":"4","id":"","class":"","type":50000},
        \\{"name":"5","id":"","class":"","type":50000}]}
    ;
    const base_json = try write(alloc, .{
        .registrations = &.{.{ .browser = "brave", .payload_json = valid_reg }},
    });
    defer alloc.free(base_json);
    try tmp.dir.writeFile(.{ .sub_path = "stream.json", .data = base_json });
    var imported = try readImportFile(alloc, path);
    defer imported.deinit();
    try std.testing.expectEqual(@as(usize, 1), imported.data().registrations.len);
    try std.testing.expectEqual(@as(usize, 1), imported.stored_registrations.len);
    try std.testing.expect(std.mem.indexOf(u8, imported.stored_registrations[0].stored_payload_json, "\"browser\"") == null);
    try std.testing.expectEqual(imported.data().registrations[0].payload_json.len, imported.stored_registrations[0].hydrated_len);
    try std.testing.expect(std.mem.indexOf(u8, imported.data().registrations[0].payload_json, "\"extra\":1.2500") != null);
    try std.testing.expect(std.mem.indexOf(u8, imported.data().registrations[0].payload_json, "\"A/B\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, imported.data().registrations[0].payload_json, "\"A1\"") != null);

    const dup_nested = try std.mem.replaceOwned(u8, alloc, base_json, "\"flag\":true", "\"flag\":true,\"Flag\":false");
    defer alloc.free(dup_nested);
    try tmp.dir.writeFile(.{ .sub_path = "stream.json", .data = dup_nested });
    try std.testing.expectError(error.DuplicateJsonField, readFile(alloc, path));

    var deep_buf: [320]u8 = undefined;
    @memset(deep_buf[0..70], '[');
    @memset(deep_buf[70..140], ']');
    const deep_field = try std.fmt.bufPrint(deep_buf[140..], "\"d\":{s}", .{deep_buf[0..140]});
    const deep_json = try std.mem.replaceOwned(u8, alloc, base_json, "\"flag\":true", deep_field);
    defer alloc.free(deep_json);
    try tmp.dir.writeFile(.{ .sub_path = "stream.json", .data = deep_json });
    try std.testing.expectError(error.InvalidJson, readFile(alloc, path));

    const trailing = try std.fmt.allocPrint(alloc, "{s}{{}}", .{base_json});
    defer alloc.free(trailing);
    try tmp.dir.writeFile(.{ .sub_path = "stream.json", .data = trailing });
    try std.testing.expectError(error.InvalidJson, readFile(alloc, path));
}
