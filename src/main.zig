const std = @import("std");
const desktop = @import("desktop");
const worker = @import("worker");

pub fn main() void {
    const allocator = std.heap.page_allocator;
    const args = std.process.argsAlloc(allocator) catch |err| return fatal(err);
    defer std.process.argsFree(allocator, args);
    const entry = desktop.parseArgs(args[1..]) catch {
        std.debug.print("起動引数が不正です。引数なし、--smoke、--quiet のいずれかで起動してください。\n", .{});
        std.process.exit(1);
    };
    switch (entry) {
        .desktop => |mode| desktop.run(mode) catch |err| fatal(err),
        .worker => |name| worker.run(name) catch |err| fatal(err),
    }
}

fn fatal(err: anyerror) void {
    std.debug.print("ChatPalette: {s}\n", .{@errorName(err)});
    std.process.exit(1);
}
