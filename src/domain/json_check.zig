const std = @import("std");

pub const max_nesting_depth: usize = 64;

/// Parses a strict base-10 signed integer token (rejects floats, exponents, and non-digit tokens).
pub fn parseStrictInt(raw: []const u8) ?i64 {
    if (raw.len == 0) return null;
    for (raw, 0..) |char, i| {
        if (!std.ascii.isDigit(char) and !(i == 0 and char == '-')) return null;
    }
    return std.fmt.parseInt(i64, raw, 10) catch null;
}

pub const FoldedString = struct {
    pub fn hash(_: @This(), key: []const u8) u64 {
        var hasher = std.hash.Wyhash.init(0);
        var chunk: [64]u8 = undefined;
        var offset: usize = 0;
        while (offset < key.len) {
            const n = @min(chunk.len, key.len - offset);
            for (key[offset .. offset + n], chunk[0..n]) |byte, *out| out.* = std.ascii.toLower(byte);
            hasher.update(chunk[0..n]);
            offset += n;
        }
        return hasher.final();
    }

    pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

/// Case-insensitive JSON object key duplicate detector.
/// Contract: `alloc` MUST be a scratch arena (or caller calls `deinit(alloc)`).
pub const KeyTracker = struct {
    small: [16][]const u8 = undefined,
    small_len: usize = 0,
    large: ?std.HashMapUnmanaged([]const u8, void, FoldedString, 80) = null,

    pub fn deinit(self: *KeyTracker, alloc: std.mem.Allocator) void {
        if (self.large) |*map| map.deinit(alloc);
        self.* = .{};
    }

    pub fn insert(self: *KeyTracker, alloc: std.mem.Allocator, key: []const u8) !void {
        if (self.large) |*map| {
            if ((try map.getOrPut(alloc, key)).found_existing) return error.DuplicateJsonField;
            return;
        }
        for (self.small[0..self.small_len]) |existing| {
            if (std.ascii.eqlIgnoreCase(existing, key)) return error.DuplicateJsonField;
        }
        if (self.small_len < self.small.len) {
            self.small[self.small_len] = key;
            self.small_len += 1;
            return;
        }
        var map: std.HashMapUnmanaged([]const u8, void, FoldedString, 80) = .empty;
        try map.ensureTotalCapacity(alloc, 32);
        for (self.small[0..self.small_len]) |existing| map.putAssumeCapacity(existing, {});
        map.putAssumeCapacity(key, {});
        self.large = map;
    }
};

test "KeyTracker detects case-insensitive duplicates across small and large key sets" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var small: KeyTracker = .{};
    try small.insert(alloc, "Name");
    try t.expectError(error.DuplicateJsonField, small.insert(alloc, "name"));

    var large: KeyTracker = .{};
    for (1..18) |i| {
        const key = try std.fmt.allocPrint(alloc, "k{d}", .{i});
        try large.insert(alloc, key);
    }
    try t.expect(large.large != null);
    try t.expectError(error.DuplicateJsonField, large.insert(alloc, "K1"));
    try t.expectError(error.DuplicateJsonField, large.insert(alloc, "K17"));
}
