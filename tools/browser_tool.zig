//! Standalone browser inspection CLI (`chatpalette-browser-tool.exe`).
//! Keeps Worker/COM/UIA dependencies out of `chatpalette-tools.exe`.
const std = @import("std");
const browser = @import("browser.zig");
const files = @import("files.zig");
const print = files.printStdout;

pub fn main() void {
    run(std.heap.c_allocator) catch |err| {
        std.debug.print("chatpalette-browser-tool {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(allocator: std.mem.Allocator) !void {
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    if (args.len < 2) return error.InvalidArguments;
    if (std.mem.eql(u8, args[1], "list") and args.len == 2) {
        const result = try browser.list(allocator);
        defer allocator.free(result);
        return print("{s}\n", .{result});
    }
    if (std.mem.eql(u8, args[1], "inspect") and (args.len == 5 or args.len == 6)) {
        const exercise = args.len == 6;
        if (exercise and !std.mem.eql(u8, args[5], "--exercise")) return error.InvalidArguments;
        const passed = try browser.inspect(allocator, args[2], args[3], args[4], exercise);
        try print("{s}\n", .{args[4]});
        if (!passed) return error.BrowserChecksIncomplete;
        return;
    }
    return error.InvalidArguments;
}

test {
    _ = browser;
}
