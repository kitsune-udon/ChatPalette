const std = @import("std");

pub const Sample = struct {
    items: usize,
    operation: []const u8,
    median_ms: f64,
    max_ms: f64,
    samples_ms: []const f64,
};

pub fn summarize(alloc: std.mem.Allocator, items: usize, operation: []const u8, samples: []const f64) !Sample {
    const sorted = try alloc.dupe(f64, samples);
    defer alloc.free(sorted);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    const middle = sorted.len / 2;
    const median = if (sorted.len % 2 == 0) (sorted[middle - 1] + sorted[middle]) / 2 else sorted[middle];
    return .{ .items = items, .operation = operation, .median_ms = median, .max_ms = sorted[sorted.len - 1], .samples_ms = samples };
}

pub fn milliseconds(timer: *std.time.Timer) f64 {
    return @as(f64, @floatFromInt(timer.read())) / std.time.ns_per_ms;
}

pub fn parseCounts(alloc: std.mem.Allocator, args: []const []const u8) ![]const usize {
    if (args.len == 0) return &.{ 1_000, 10_000, 100_000 };
    const counts = try alloc.alloc(usize, args.len);
    errdefer alloc.free(counts);
    for (args, counts, 0..) |argument, *count, index| {
        count.* = try std.fmt.parseUnsigned(usize, argument, 10);
        if (count.* < 1 or count.* > 100_000 or std.mem.indexOfScalar(usize, counts[0..index], count.*) != null) {
            return error.InvalidBenchmarkCount;
        }
    }
    return counts;
}

pub const measurement_file = "measurements.json";

pub fn formatMeasurementsJson(
    alloc: std.mem.Allocator,
    mode: []const u8,
    repeats: usize,
    measurements: []const Sample,
) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, .{
        .mode = mode,
        .repeats = repeats,
        .warmups = @as(u8, 1),
        .measurements = measurements,
    }, .{ .whitespace = .indent_2 });
}

pub fn synthetic(comptime Store: type, alloc: std.mem.Allocator, count: usize) !Store.Data {
    const items = try alloc.alloc(Store.Item, count);
    for (items, 1..) |*item, i| {
        item.* = .{
            .id = try std.fmt.allocPrint(alloc, "bench-{d}", .{i}),
            .name = try std.fmt.allocPrint(alloc, "item {d}", .{i}),
            .text = try std.fmt.allocPrint(alloc, "synthetic body {d}", .{i}),
        };
    }
    return .{ .shared_items = items, .preferences = .{ .auto_mode = false } };
}

test "samples summarizes odd/even medians, validates count ranges, and formats measurement JSON" {
    const t = std.testing;
    const odd = [_]f64{ 9.0, 1.5, 4.0 };
    const s_odd = try summarize(t.allocator, 1000, "load", &odd);
    try t.expectEqual(@as(f64, 4.0), s_odd.median_ms);
    try t.expectEqual(@as(f64, 9.0), s_odd.max_ms);

    const even = [_]f64{ 10.0, 2.0, 6.0, 4.0 };
    const s_even = try summarize(t.allocator, 2000, "edit", &even);
    try t.expectEqual(@as(f64, 5.0), s_even.median_ms);
    try t.expectEqual(@as(f64, 10.0), s_even.max_ms);

    const defaults = try parseCounts(t.allocator, &.{});
    try t.expectEqualSlices(usize, &.{ 1_000, 10_000, 100_000 }, defaults);

    const custom = try parseCounts(t.allocator, &.{ "100", "5000" });
    defer t.allocator.free(custom);
    try t.expectEqualSlices(usize, &.{ 100, 5000 }, custom);

    try t.expectError(error.InvalidBenchmarkCount, parseCounts(t.allocator, &.{"0"}));
    try t.expectError(error.InvalidBenchmarkCount, parseCounts(t.allocator, &.{"100001"}));
    try t.expectError(error.InvalidBenchmarkCount, parseCounts(t.allocator, &.{ "500", "500" }));

    const json = try formatMeasurementsJson(t.allocator, "storage", 5, &.{ s_odd, s_even });
    defer t.allocator.free(json);
    try t.expect(std.mem.indexOf(u8, json, "\"mode\": \"storage\"") != null);
    try t.expect(std.mem.indexOf(u8, json, "\"repeats\": 5") != null);
    try t.expect(std.mem.indexOf(u8, json, "\"warmups\": 1") != null);
}
