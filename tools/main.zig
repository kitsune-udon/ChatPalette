const std = @import("std");
const files = @import("files.zig");
const release = @import("release.zig");
const sandbox_browser = @import("sandbox_browser.zig");
const sandbox_package = @import("sandbox_package.zig");

pub fn main() void {
    command(std.heap.c_allocator) catch |err| {
        std.debug.print("chatpalette-tools {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

const print = files.printStdout;

fn command(allocator: std.mem.Allocator) !void {
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    if (args.len == 1) return error.CommandRequired;
    const action = args[1];
    if (std.mem.eql(u8, action, "sha256") and args.len == 3) {
        const digest = try files.readDigest(std.fs.cwd(), args[2]);
        return print("{s}\n", .{files.hex(digest)});
    }
    if (std.mem.eql(u8, action, "release") and args.len == 6) {
        try release.makeCandidate(allocator, args[2], args[3], args[4], args[5]);
        return print("{s}\n", .{args[5]});
    }
    if (std.mem.eql(u8, action, "verify") and args.len == 4) {
        const digest = try release.verifyCandidate(allocator, args[2], args[3]);
        return print("{s}\n", .{files.hex(digest)});
    }
    if (std.mem.eql(u8, action, "extract") and args.len == 5) {
        const digest = try release.extractCandidate(allocator, args[2], args[3], args[4]);
        return print("{s}\n", .{files.hex(digest)});
    }
    if (std.mem.eql(u8, action, "sandbox-browser") and (args.len == 6 or args.len == 7)) {
        const prepare_only = args.len == 7;
        if (prepare_only and !std.mem.eql(u8, args[6], "--prepare-only")) return error.InvalidArguments;
        try sandbox_browser.host(allocator, args[2], args[3], args[4], args[5], prepare_only);
        return print("{s}\n", .{args[5]});
    }
    if (std.mem.eql(u8, action, "sandbox-browser-guest") and args.len == 4) {
        return sandbox_browser.guest(allocator, args[2], args[3]);
    }
    if (std.mem.eql(u8, action, "sandbox-package") and (args.len == 6 or args.len == 7)) {
        const prepare_only = args.len == 7;
        if (prepare_only and !std.mem.eql(u8, args[6], "--prepare-only")) return error.InvalidArguments;
        try sandbox_package.host(allocator, args[2], args[3], args[4], args[5], prepare_only);
        return print("{s}\n", .{args[5]});
    }
    if (std.mem.eql(u8, action, "sandbox-package-guest") and args.len == 4) {
        return sandbox_package.guest(allocator, args[2], args[3]);
    }
    if (std.mem.eql(u8, action, "--help") and args.len == 2) {
        return print(
            \\chatpalette-tools sha256 <path>
            \\chatpalette-tools release <app-exe> <app-exe-sha256> <project-root> <new-output-dir>
            \\chatpalette-tools verify <zip> <SHA256SUMS>
            \\chatpalette-tools extract <zip> <SHA256SUMS> <new-output-dir>
            \\chatpalette-tools sandbox-browser <ChatPalette.exe> <chatpalette-browser-fixture.exe> <browser-exe> <new-output-dir> [--prepare-only]
            \\chatpalette-tools sandbox-browser-guest <input-dir> <result-dir>
            \\chatpalette-tools sandbox-package <candidate.zip> <archive-sha256> <clean-install-test.exe> <new-output-dir> [--prepare-only]
            \\chatpalette-tools sandbox-package-guest <input-dir> <result-dir>
            \\
        , .{});
    }
    return error.InvalidArguments;
}

test {
    _ = files;
    _ = release;
    _ = @import("sandbox_wsb.zig");
    _ = @import("sandbox_guest.zig");
    _ = @import("sandbox_wait.zig");
    _ = sandbox_browser;
    _ = sandbox_package;
    _ = @import("process.zig");
    _ = @import("zip.zig");
    _ = @import("reports.zig");
    _ = @import("manifest.zig");
    _ = @import("fixture_browser.zig");
}
