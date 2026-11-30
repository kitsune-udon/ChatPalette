//! Pure argument/port parsing, fixture DB seeding, and headless unit tests for `browser_fixture` (zero `@cImport`, zero `worker`).
const std = @import("std");
const support = @import("tool_support");
const storage = @import("storage");
const fixture_browser = support.fixture_browser;
const observations = @import("observations.zig");
const app_name = support.manifest.app_name;

pub const allocator = std.heap.c_allocator;
pub const alpha = "甲👏";
pub const beta = "乙";
pub const manual_a = "fixture-manual-a";
pub const manual_b = "fixture-manual-b";
pub const a1 = "配信者A・一🎈";
pub const a2 = "配信者A・二🌸";
pub const b1 = "配信者B・一🎆";
pub const b2 = "配信者B・二🌿";
pub const restarted_keys: [storage.action_count][]const u8 = .{
    "^+q", "^+1", "^+2", "^+3", "^+4", "^+f", "^+w", "^+r", "^+t", "^+e", "^+s",
};
pub const original_video = "ZigTest0001";
pub const changed_video = "ZigTest0002";

pub const Arguments = struct {
    candidate: []const u8,
    output: []const u8,
    browser_exe: ?[]const u8,
    ime_only: bool,
};

pub fn arguments(args: []const []const u8) !Arguments {
    const ime_only = args.len > 2 and std.mem.eql(u8, args[args.len - 1], "--ime-only");
    const paths = args[0 .. args.len - @intFromBool(ime_only)];
    if (paths.len < 2 or paths.len > 3 or paths[1].len == 0) return error.FixtureUsage;
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(args[0]), app_name)) return error.ExpectedChatPaletteExecutable;
    if (paths.len == 3) {
        if (!std.fs.path.isAbsolute(paths[2])) return error.ExpectedAbsoluteBrowserExecutable;
        _ = try fixture_browser.Browser.fromPath(paths[2]);
    }
    return .{ .candidate = paths[0], .output = paths[1], .browser_exe = if (paths.len == 3) paths[2] else null, .ime_only = ime_only };
}

pub fn parsePort(data: []const u8) !u16 {
    var lines = std.mem.tokenizeAny(u8, data, "\r\n");
    const value = lines.next() orelse return error.InvalidDebuggingPort;
    const path = lines.next() orelse return error.InvalidDebuggingPort;
    if (!std.mem.startsWith(u8, path, "/devtools/browser/") or lines.next() != null) return error.InvalidDebuggingPort;
    for (value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidDebuggingPort;
    const port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidDebuggingPort;
    if (port == 0) return error.InvalidDebuggingPort;
    return port;
}

pub fn seed(path: []const u8) !void {
    var db = try storage.Store.open(allocator, path);
    defer db.close();
    try db.save(.{
        .preferences = .{ .auto_mode = false, .input_profile_id = manual_a, .reaction_count = 10, .reaction_interval_ms = 1000 },
        .profiles = &.{
            .{ .id = manual_a, .name = "配信者A", .items = &.{
                .{ .id = "fixture-a1", .name = "配信者A 1", .text = a1, .slot = 1 },
                .{ .id = "fixture-a2", .name = "配信者A 2", .text = a2, .slot = 2 },
            } },
            .{ .id = manual_b, .name = "配信者B", .items = &.{
                .{ .id = "fixture-b1", .name = "配信者B 1", .text = b1, .slot = 1 },
                .{ .id = "fixture-b2", .name = "配信者B 2", .text = b2, .slot = 2 },
            } },
        },
        .shared_items = &.{
            .{ .id = "fixture-a", .name = "Alpha", .text = alpha, .slot = 1 },
            .{ .id = "fixture-b", .name = "Beta", .text = beta, .slot = 2 },
        },
    });
}

pub fn changeFixturePreferences(path: []const u8) !void {
    var db = try storage.Store.open(allocator, path);
    defer db.close();
    var snapshot = try db.load(allocator);
    defer snapshot.deinit();
    var prefs = snapshot.data.preferences;
    if (prefs.auto_mode or !std.mem.eql(u8, prefs.input_profile_id, manual_a)) return error.FixtureManualCasterMismatch;
    for (prefs.shortcut_keys, storage.default_shortcut_keys) |saved, expected| {
        if (!std.mem.eql(u8, saved, expected)) return error.FixtureDefaultBindingMismatch;
    }
    prefs.shortcut_keys = restarted_keys;
    prefs.input_profile_id = manual_b;
    try db.savePreferences(prefs);
}

test "browser fixture refuses invalid executable arguments and malformed debugging ports before any GUI work" {
    try std.testing.expectError(error.FixtureUsage, arguments(&.{}));
    try std.testing.expectError(error.ExpectedChatPaletteExecutable, arguments(&.{ "Other.exe", "result" }));
    try std.testing.expectError(error.ExpectedAbsoluteBrowserExecutable, arguments(&.{ "ChatPalette.exe", "result", "brave.exe" }));
    try std.testing.expectError(error.UnsupportedFixtureBrowser, arguments(&.{ "ChatPalette.exe", "result", "C:\\Apps\\firefox.exe" }));
    try std.testing.expect(!(try arguments(&.{ "ChatPalette.exe", "result" })).ime_only);
    try std.testing.expect((try arguments(&.{ "ChatPalette.exe", "result", "--ime-only" })).ime_only);
    try std.testing.expectEqualStrings("C:\\Apps\\brave.exe", (try arguments(&.{ "ChatPalette.exe", "result", "C:\\Apps\\brave.exe", "--ime-only" })).browser_exe.?);
    try std.testing.expectEqual(@as(u16, 65535), try parsePort("65535\r\n/devtools/browser/fixture\r\n"));
    try std.testing.expectError(error.InvalidDebuggingPort, parsePort("0\n/devtools/browser/fixture"));
    try std.testing.expectError(error.InvalidDebuggingPort, parsePort("80\nhttp://example.invalid"));
    try std.testing.expectError(error.InvalidDebuggingPort, parsePort("+80\n/devtools/browser/fixture"));
}

test "delivery checks detect DOM input plus both Enter edges" {
    var state: observations.State = .{ .active = "input", .chat = "", .search = "", .video = original_video, .retired_chat = null, .events = &.{}, .reactions = &.{}, .pointers = &.{} };
    try std.testing.expect(state.noDelivery());
    for ([_]observations.Event{
        .{ .type = "input", .id = "input" },
        .{ .type = "Enter", .id = "input" },
        .{ .type = "keyup", .id = "input", .key = "Enter" },
    }) |event| {
        var observed = [_]observations.Event{event};
        state.events = &observed;
        try std.testing.expect(!state.noDelivery());
    }
}

test "restart preferences preserve all remapped keys and distinct caster and shared slot bodies" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "slots.db" });
    defer std.testing.allocator.free(path);
    try seed(path);
    try changeFixturePreferences(path);
    var db = try storage.Store.open(allocator, path);
    defer db.close();
    var snapshot = try db.load(std.testing.allocator);
    defer snapshot.deinit();
    const data = snapshot.data;
    try std.testing.expect(!data.preferences.auto_mode);
    try std.testing.expectEqualStrings(manual_b, data.preferences.input_profile_id);
    for (restarted_keys, data.preferences.shortcut_keys) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
    const selected = try data.itemsFor(data.preferences.input_profile_id);
    try std.testing.expectEqualStrings(b1, selected[0].text);
    try std.testing.expectEqualStrings(b2, selected[1].text);
    try std.testing.expectEqualStrings(a1, (try data.itemsFor(manual_a))[0].text);
    const shared = try data.itemsFor("");
    try std.testing.expectEqualStrings(alpha, shared[0].text);
    try std.testing.expectEqualStrings(beta, shared[1].text);
}
