//! Standalone legacy-0.8.0 vs native worker comparison CLI (`chatpalette-compare-tool.exe`).
//! Keeps `worker_client_test_support` out of `chatpalette-tools.exe`.
const std = @import("std");
const comparator = @import("compare.zig");
const files = @import("files.zig");
const print = files.printStdout;

pub fn main() void {
    run(std.heap.c_allocator) catch |err| {
        std.debug.print("chatpalette-compare-tool {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(allocator: std.mem.Allocator) !void {
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    if (args.len != 6 and args.len != 8) return error.InvalidArguments;
    const with_expectation = args.len == 8;
    if (with_expectation and !std.mem.eql(u8, args[6], "--expect")) return error.InvalidArguments;
    const passed = try comparator.run(allocator, args[1], args[2], args[3], args[4], args[5], if (with_expectation) args[7] else null);
    try print("{s}\n", .{args[5]});
    if (!passed) return error.ImplementationsDisagreed;
}

test {
    _ = comparator;
}
