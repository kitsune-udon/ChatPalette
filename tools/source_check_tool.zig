//! Standalone repository static source gate CLI (`chatpalette-source-check.exe`).
//! Keeps `std.zig.Ast` compilation out of `chatpalette-tools.exe` and enables fast CI fail-fast checks.
const std = @import("std");
const source_check = @import("source_check.zig");

pub fn main() void {
    run(std.heap.c_allocator) catch |err| {
        std.debug.print("chatpalette-source-check {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(allocator: std.mem.Allocator) !void {
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    if (args.len != 2) return error.InvalidArguments;
    try source_check.run(allocator, args[1]);
    try std.fs.File.stdout().writeAll("PASS\n");
}

test {
    _ = source_check;
}
