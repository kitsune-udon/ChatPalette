//! Level 2 DB5 reaction registration persistence and DOM-free semantic JSON verification.
const std = @import("std");
const types = @import("types.zig");
const sqlite = @import("sqlite.zig");
const domain = @import("domain");
const reaction_domain = domain.reaction;

pub fn read(scratch: std.mem.Allocator, owned: std.mem.Allocator, db: *sqlite.Connection) ![]const types.Registration {
    var out: std.ArrayList(types.Registration) = .empty;
    var row_arena = std.heap.ArenaAllocator.init(scratch);
    defer row_arena.deinit();
    var bytes: usize = 0;
    var rows = try db.acquireById(.reg_read_all);
    defer rows.close();
    while (try rows.next()) {
        _ = row_arena.reset(.retain_capacity);
        const browser = try rows.rawText(0);
        if (out.items.len != 0 and std.mem.eql(u8, out.items[out.items.len - 1].browser, browser))
            return error.DuplicateRegistration;
        const stored_payload = try rows.rawText(1);
        const hydrated = try reaction_domain.streamHydrateStored(row_arena.allocator(), stored_payload, browser);
        bytes += hydrated.len;
        if (bytes > types.max_registrations_bytes) return error.RegistrationsTooLarge;
        try out.append(owned, .{
            .browser = try owned.dupe(u8, browser),
            .payload_json = try owned.dupe(u8, hydrated),
        });
    }
    return out.toOwnedSlice(owned);
}

/// Streams `{"version":1,"profiles":[...]}` directly from SQLite into `out` using a single reusable
/// scratch arena per row (eliminating intermediate `Registration` array and 3x string copies).
pub fn writeSnapshotJson(scratch: std.mem.Allocator, db: *sqlite.Connection, out: *std.Io.Writer) !void {
    var row_arena = std.heap.ArenaAllocator.init(scratch);
    defer row_arena.deinit();
    var prev_browser: [64]u8 = undefined;
    var prev_browser_len: usize = 0;
    var has_prev = false;
    var bytes: usize = 0;

    var rows = try db.acquireById(.reg_read_all);
    defer rows.close();
    try out.writeAll("{\"version\":1,\"profiles\":[");
    var index: usize = 0;
    while (try rows.next()) {
        _ = row_arena.reset(.retain_capacity);
        const browser = try rows.rawText(0);
        if (has_prev and std.mem.eql(u8, prev_browser[0..prev_browser_len], browser))
            return error.DuplicateRegistration;
        const stored_payload = try rows.rawText(1);
        const hydrated = try reaction_domain.streamHydrateStored(row_arena.allocator(), stored_payload, browser);
        bytes += hydrated.len;
        if (bytes > types.max_registrations_bytes) return error.RegistrationsTooLarge;
        if (index != 0) try out.writeByte(',');
        try out.writeAll(hydrated);
        // `streamHydrateStored` verified `browser.len <= 64` via `validateBrowserName`.
        @memcpy(prev_browser[0..browser.len], browser);
        prev_browser_len = browser.len;
        has_prev = true;
        index += 1;
    }
    try out.writeAll("]}");
}

pub const ValidatedPayload = struct {
    browser: []const u8,
    /// Canonical JSON object with top-level `"browser"` key removed for direct SQLite storage.
    stored_payload_json: []const u8,
    hydrated_len: usize,

    pub fn deinitOwned(self: ValidatedPayload, allocator: std.mem.Allocator) void {
        allocator.free(self.browser);
        allocator.free(self.stored_payload_json);
    }
};

pub fn validateAndCanonicalize(allocator: std.mem.Allocator, payload_json: []const u8) !ValidatedPayload {
    const canonical = try reaction_domain.canonicalizeRegistrationWithoutBrowser(allocator, payload_json);
    return .{
        .browser = canonical.browser,
        .stored_payload_json = canonical.stored_payload_json,
        .hydrated_len = canonical.hydrated_len,
    };
}

pub fn semanticJsonEql(allocator: std.mem.Allocator, left_json: []const u8, right_json: []const u8) !bool {
    return reaction_domain.canonicalJsonEql(allocator, left_json, right_json);
}

pub fn hasBrowser(allocator: std.mem.Allocator, db: *sqlite.Connection, browser: []const u8) !bool {
    var rows = try db.acquireById(.reg_has_browser);
    defer rows.close();
    try rows.bind(&.{.{ .text = browser }});
    if (!try rows.next()) return false;
    const stored_payload = try rows.rawText(0);
    try reaction_domain.validateStoredRegistrationSlice(allocator, stored_payload, browser);
    if (try rows.next()) return error.DuplicateRegistration;
    return true;
}

/// Checks combined registration budget by summing exact canonical hydrated byte lengths
/// across all stored rows using a single reused scratch arena (immune to SQLite `json_set`
/// numeric normalization shrinking exact lexemes like `1.0000...` below the true hydrated size).
pub fn checkTotalSize(scratch: std.mem.Allocator, db: *sqlite.Connection) !void {
    var stack = std.heap.stackFallback(8192, scratch);
    var arena = std.heap.ArenaAllocator.init(stack.get());
    defer arena.deinit();
    var rows = try db.acquireById(.reg_read_all);
    defer rows.close();
    var total_canonical: usize = 0;
    while (try rows.next()) {
        _ = arena.reset(.{ .retain_with_limit = 16 * 1024 });
        const browser = try rows.rawText(0);
        const stored_payload = try rows.rawText(1);
        total_canonical += try reaction_domain.validateStoredRegistrationLen(arena.allocator(), stored_payload, browser);
        if (total_canonical > types.max_registrations_bytes) return error.RegistrationsTooLarge;
    }
}

pub fn saveStored(scratch: std.mem.Allocator, db: *sqlite.Connection, browser: []const u8, stored_payload_json: []const u8, verify_total: bool) !void {
    try db.runId(.reg_upsert, &.{ .{ .text = browser }, .{ .text = stored_payload_json } });
    if (verify_total) try checkTotalSize(scratch, db);
}

test "semanticJsonEql ignores object key ordering, preserves exact numeric strings, and enforces depth/case-insensitive duplicates" {
    const alloc = std.testing.allocator;
    const a = "{\"browser\":\"edge\",\"extra\":1.2500,\"nested\":{\"b\":2,\"a\":1}}";
    const b = "{\"nested\":{\"a\":1,\"b\":2},\"extra\":1.2500,\"browser\":\"edge\"}";
    const c = "{\"nested\":{\"a\":1,\"b\":2},\"extra\":1.25,\"browser\":\"edge\"}";
    const dup = "{\"browser\":\"edge\",\"Browser\":\"edge\"}";
    try std.testing.expect(try semanticJsonEql(alloc, a, b));
    try std.testing.expect(!try semanticJsonEql(alloc, a, c));
    try std.testing.expect(!try semanticJsonEql(alloc, dup, dup));
}
