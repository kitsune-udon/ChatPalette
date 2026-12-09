//! Pure reaction domain types, token validation, canonical byte-size accounting, and byte-budget tracking.
const std = @import("std");
const spec_constants = @import("spec_constants");
const browser_domain = @import("browser.zig");
const text = @import("text.zig");
const json2_schema = @import("json2_schema.zig");

pub const Token = struct {
    name: []const u8,
    id: []const u8,
    class: []const u8,
    type: i32,

    pub fn equal(a: Token, b: Token) bool {
        return a.type == b.type and std.mem.eql(u8, a.name, b.name) and
            std.mem.eql(u8, a.id, b.id) and std.mem.eql(u8, a.class, b.class);
    }

    pub fn dupe(self: Token, allocator: std.mem.Allocator) !Token {
        const name = try allocator.dupe(u8, self.name);
        errdefer allocator.free(name);
        const id = try allocator.dupe(u8, self.id);
        errdefer allocator.free(id);
        const class = try allocator.dupe(u8, self.class);
        return .{ .name = name, .id = id, .class = class, .type = self.type };
    }

    pub fn deinit(self: Token, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.id);
        allocator.free(self.class);
    }
};

pub fn dupeTokens(allocator: std.mem.Allocator, tokens: [token_count]Token) ![token_count]Token {
    var owned: [token_count]Token = undefined;
    var copied: usize = 0;
    errdefer for (owned[0..copied]) |tok| tok.deinit(allocator);
    for (tokens, &owned) |src, *dst| {
        dst.* = try src.dupe(allocator);
        copied += 1;
    }
    return owned;
}

pub fn freeTokens(allocator: std.mem.Allocator, tokens: [token_count]Token) void {
    for (tokens) |tok| tok.deinit(allocator);
}

pub const token_count: usize = spec_constants.reaction_token_count;
pub const kind_count: u8 = spec_constants.reaction_kind_count;
pub const max_registration_bytes: usize = spec_constants.max_registration_bytes;
pub const max_registrations_bytes: usize = spec_constants.max_registrations_bytes;

pub const counts = [_]u32{ 1, 10, 100, 1_000, 10_000 };
pub const intervals = [_]u32{ 0, 25, 50, 100, 150, 200, 250, 500, 1000 };

pub const Registration = struct {
    browser: []const u8,
    tokens: [token_count]Token = @splat(.{ .name = "", .id = "", .class = "", .type = 0 }),

    pub fn eql(a: Registration, b: Registration) bool {
        if (!std.mem.eql(u8, a.browser, b.browser)) return false;
        for (a.tokens, b.tokens) |ta, tb| {
            if (!ta.equal(tb)) return false;
        }
        return true;
    }

    pub fn dupe(self: Registration, allocator: std.mem.Allocator) !Registration {
        const owned_browser = try allocator.dupe(u8, self.browser);
        errdefer allocator.free(owned_browser);
        return .{ .browser = owned_browser, .tokens = try dupeTokens(allocator, self.tokens) };
    }

    pub fn deinit(self: Registration, allocator: std.mem.Allocator) void {
        allocator.free(self.browser);
        freeTokens(allocator, self.tokens);
    }
};

const keyLit = json2_schema.keyLit;

/// Canonical fixed-schema registration JSON writer shared by `encodedRegistrationSize`
/// and `storage/codec.zig`, guaranteeing byte-for-byte identical size accounting and output.
pub fn writeRegistrationJson(w: *std.Io.Writer, reg: Registration) !void {
    const RegKey = json2_schema.RegKey;
    const TokenKey = json2_schema.TokenKey;
    try w.writeAll("{" ++ keyLit(RegKey, .browser));
    try std.json.Stringify.encodeJsonString(reg.browser, .{}, w);
    try w.writeAll("," ++ keyLit(RegKey, .tokens) ++ "[");
    for (reg.tokens, 0..) |tok, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{" ++ keyLit(TokenKey, .name));
        try std.json.Stringify.encodeJsonString(tok.name, .{}, w);
        try w.writeAll("," ++ keyLit(TokenKey, .id));
        try std.json.Stringify.encodeJsonString(tok.id, .{}, w);
        try w.writeAll("," ++ keyLit(TokenKey, .class));
        try std.json.Stringify.encodeJsonString(tok.class, .{}, w);
        try w.print("," ++ keyLit(TokenKey, .type) ++ "{d}}}", .{tok.type});
    }
    try w.writeAll("]}");
}

/// Computes the exact canonical JSON byte length of `reg` without heap allocation
/// by streaming `writeRegistrationJson` into a single discarding writer.
pub fn encodedRegistrationSize(reg: Registration) usize {
    var discarding = std.Io.Writer.Discarding.init(&.{});
    writeRegistrationJson(&discarding.writer, reg) catch unreachable;
    return @intCast(discarding.count);
}

/// Validates a single registration's browser name, token strings (UTF-8 / no-NUL),
/// control types, uniqueness, and canonical encoded byte limit (`<= max_registration_bytes`).
pub fn validateRegistration(reg: Registration) !usize {
    if (!browser_domain.validName(reg.browser)) return error.InvalidRegistration;
    for (reg.tokens, 0..) |tok, i| {
        if (!validControlType(tok.type)) return error.InvalidRegistration;
        inline for (.{ tok.name, tok.id, tok.class }) |s| {
            if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
            if (std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidJson;
        }
        for (reg.tokens[0..i]) |previous| if (tok.equal(previous)) return error.DuplicateReactionToken;
    }
    const size = encodedRegistrationSize(reg);
    if (size > max_registration_bytes) return error.RegistrationTooLarge;
    return size;
}

/// Single canonical enforcement point for combined `max_registrations_bytes` (24,000 B)
/// and duplicate browser rejection across storage validation and JSON2 parsing.
pub const BudgetTracker = struct {
    seen_browsers: std.StringHashMapUnmanaged(void) = .empty,
    total_bytes: usize = 0,

    pub fn deinit(self: *BudgetTracker, allocator: std.mem.Allocator) void {
        self.seen_browsers.deinit(allocator);
    }

    pub fn add(self: *BudgetTracker, allocator: std.mem.Allocator, browser: []const u8, canonical_len: usize) !void {
        const next_total = self.total_bytes +| canonical_len;
        if (next_total > max_registrations_bytes) return error.RegistrationsTooLarge;
        if ((try self.seen_browsers.getOrPut(allocator, browser)).found_existing) return error.DuplicateRegistration;
        self.total_bytes = next_total;
    }
};

pub fn validControlType(control_type: i64) bool {
    return control_type >= 50000 and control_type <= 50040;
}

pub fn validTokens(tokens: [token_count]Token) bool {
    for (tokens, 0..) |token, i| {
        if (!validControlType(token.type)) return false;
        for (tokens[0..i]) |previous| if (token.equal(previous)) return false;
    }
    return true;
}

pub fn validKind(kind: u8) bool {
    return kind >= 1 and kind <= kind_count;
}

pub fn validSlot(slot: u8) bool {
    return slot <= spec_constants.max_shortcut_slot;
}

pub const labels = [token_count][]const u8{ "ハート", "笑顔", "お祝い", "驚き", "100点" };
const aliases = [token_count][]const []const u8{
    &.{ "heart", "ハート", "❤", "♥" },
    &.{ "smil", "grin", "happy", "笑", "😀", "😁", "😄", "😊" },
    &.{ "party", "celebrat", "tada", "お祝い", "祝", "🎉" },
    &.{ "surpris", "shock", "astonish", "flushed", "openmouth", "open_mouth", "open-mouth", "open mouth", "驚", "びっくり", "赤面", "赤らめ", "😮", "😲", "😯", "😳" },
    &.{ "100", "hundred", "perfect", "💯" },
};

pub fn aliasMatches(token: Token, kind: usize) bool {
    for (aliases[kind]) |item| {
        if (std.ascii.indexOfIgnoreCase(token.name, item) != null or
            std.ascii.indexOfIgnoreCase(token.id, item) != null) return true;
    }
    return kind == 3 and (text.containsWord(token.name, "wow") or text.containsWord(token.id, "wow"));
}

test "reaction domain validates control types, unique tokens, aliases, and encoded size" {
    const t = std.testing;
    try t.expect(validControlType(50000));
    try t.expect(validControlType(50040));
    try t.expect(!validControlType(49999));
    try t.expect(!validControlType(50041));
    try t.expect(validKind(1) and validKind(kind_count) and !validKind(0) and !validKind(kind_count + 1));
    try t.expect(validSlot(0) and validSlot(spec_constants.max_shortcut_slot) and !validSlot(spec_constants.max_shortcut_slot + 1));

    var tokens = [_]Token{
        .{ .name = "ハート", .id = "", .class = "", .type = 50000 },
        .{ .name = "😀", .id = "", .class = "", .type = 50000 },
        .{ .name = "お祝い", .id = "", .class = "", .type = 50000 },
        .{ .name = "wow!", .id = "", .class = "", .type = 50000 },
        .{ .name = "100 points", .id = "", .class = "", .type = 50000 },
    };
    try t.expect(validTokens(tokens));
    for (tokens, 0..) |token, kind| try t.expect(aliasMatches(token, kind));

    const reg: Registration = .{ .browser = "brave", .tokens = tokens };
    const validated_size = try validateRegistration(reg);
    try t.expectEqual(encodedRegistrationSize(reg), validated_size);
    try t.expect(validated_size > 100 and validated_size <= max_registration_bytes);

    tokens[4].name = "ハート";
    try t.expect(!validTokens(tokens));
    try t.expectError(error.DuplicateReactionToken, validateRegistration(.{ .browser = "brave", .tokens = tokens }));
}
