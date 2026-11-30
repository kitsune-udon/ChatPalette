//! Standalone storage/load/startup/budget benchmark CLI (`chatpalette-benchmark-tool.exe`).
//! Keeps heavy `storage` compilation out of `chatpalette-tools.exe`.
const std = @import("std");
const benchmark = @import("benchmark.zig");
const files = @import("files.zig");
const print = files.printStdout;

pub fn main() void {
    run(std.heap.c_allocator) catch |err| {
        std.debug.print("chatpalette-benchmark-tool {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(allocator: std.mem.Allocator) !void {
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    if (args.len == 6 and std.mem.eql(u8, args[1], "check-budget")) {
        try benchmark.checkBudget(allocator, args[2], args[3], args[4], args[5]);
        return print("PASS\n", .{});
    }
    if (args.len >= 4) {
        try benchmark.run(allocator, args[1], args[2], args[3], args[4..]);
        return print("{s}\n", .{args[2]});
    }
    return error.InvalidArguments;
}

test {
    _ = benchmark;
}
