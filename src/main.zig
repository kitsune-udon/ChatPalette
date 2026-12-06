const std = @import("std");
const desktop = @import("desktop");

pub fn main() void {
    const allocator = std.heap.page_allocator;
    const args = std.process.argsAlloc(allocator) catch |err| return fatal(null, err);
    defer std.process.argsFree(allocator, args);
    const mode = desktop.parseArgs(if (args.len > 1) args[1..] else &.{}) catch |err| return fatal(null, err);
    desktop.run(mode) catch |err| fatal(mode, err);
}

fn fatal(mode: ?desktop.Startup, err: anyerror) void {
    desktop.reportStartupError(mode, err);
    std.process.exit(1);
}
