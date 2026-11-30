const std = @import("std");
const files = @import("files.zig");
const release = @import("release.zig");
const sandbox = @import("sandbox.zig");
const sandbox_browser = @import("sandbox_browser.zig");
const sandbox_package = @import("sandbox_package.zig");
const sandbox_transfer = @import("sandbox_transfer.zig");
const freeze = @import("freeze.zig");
const test_runner = @import("test_runner.zig");
const run_cmd = @import("run_cmd.zig");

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
    if (std.mem.eql(u8, action, "freeze") and (args.len == 5 or args.len == 6)) {
        const prepare_only = args.len == 6;
        if (prepare_only and !std.mem.eql(u8, args[5], "--prepare-only")) return error.InvalidArguments;
        const result = try freeze.run(allocator, args[2], args[3], args[4], prepare_only);
        defer allocator.free(result);
        return print("{s}\n", .{result});
    }
    if (std.mem.eql(u8, action, "verify") and args.len == 4) {
        const digest = try release.verifyCandidate(allocator, args[2], args[3]);
        return print("{s}\n", .{files.hex(digest)});
    }
    if (std.mem.eql(u8, action, "extract") and args.len == 5) {
        const digest = try release.extractCandidate(allocator, args[2], args[3], args[4]);
        return print("{s}\n", .{files.hex(digest)});
    }
    if (std.mem.eql(u8, action, "source-check") and args.len == 3) {
        return run_cmd.runSourceCheckTool(allocator, args[2..]);
    }
    if (std.mem.eql(u8, action, "test-list")) {
        const result = try test_runner.list(allocator, args[2..]);
        defer allocator.free(result);
        return print("{s}", .{result});
    }
    if (std.mem.eql(u8, action, "test-run") and args.len >= 5) {
        const passed = test_runner.run(allocator, args[2], args[3], args[4], args[5..]) catch |err| {
            if (err == error.DesktopSessionRequired)
                std.debug.print("Use --session desktop for the current interactive desktop, or sandbox-browser / sandbox-transfer for isolated Sandbox runs.\n", .{});
            return err;
        };
        try print("{s}\n", .{args[4]});
        if (!passed) return error.NativeTestRunFailed;
        return;
    }
    if (std.mem.eql(u8, action, "upgrade-rollback") and args.len == 7) {
        if (!std.mem.eql(u8, args[5], "--session") or !std.mem.eql(u8, args[6], "desktop"))
            return error.DesktopSessionRequired;
        return run_cmd.runUpgradeRollback(allocator, args[2], args[3], args[4]);
    }
    if (std.mem.eql(u8, action, "compare") and (args.len == 7 or args.len == 9)) {
        return run_cmd.runCompareTool(allocator, args[2..]);
    }
    if (std.mem.eql(u8, action, "run") and args.len >= 5) {
        return run_cmd.runExecutable(allocator, args[2], args[3], args[4], args[5..]);
    }
    if (std.mem.eql(u8, action, "sandbox") and args.len >= 4) {
        var index: usize = 4;
        const prepare_only = index < args.len and std.mem.eql(u8, args[index], "--prepare-only");
        if (prepare_only) index += 1;
        if (index < args.len and !std.mem.eql(u8, args[index], "--")) return error.InvalidArguments;
        const arguments: []const []const u8 = if (index == args.len) &.{"--smoke"} else args[index + 1 ..];
        try sandbox.host(allocator, args[2], args[3], prepare_only, arguments);
        return print("{s}\n", .{args[3]});
    }
    if (std.mem.eql(u8, action, "sandbox-guest") and args.len == 4) {
        return sandbox.guest(allocator, args[2], args[3]);
    }
    if (std.mem.eql(u8, action, "sandbox-watch") and args.len == 4) {
        return sandbox.watch(allocator, args[2], try std.fmt.parseInt(u32, args[3], 10));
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
    if (std.mem.eql(u8, action, "sandbox-transfer") and (args.len == 5 or args.len == 6)) {
        const prepare_only = args.len == 6;
        if (prepare_only and !std.mem.eql(u8, args[5], "--prepare-only")) return error.InvalidArguments;
        try sandbox_transfer.host(allocator, args[2], args[3], args[4], prepare_only);
        return print("{s}\n", .{args[4]});
    }
    if (std.mem.eql(u8, action, "sandbox-transfer-guest") and args.len == 4) {
        return sandbox_transfer.guest(allocator, args[2], args[3]);
    }
    if (std.mem.eql(u8, action, "sandbox-package") and (args.len == 6 or args.len == 7)) {
        const prepare_only = args.len == 7;
        if (prepare_only and !std.mem.eql(u8, args[6], "--prepare-only")) return error.InvalidArguments;
        try sandbox_package.host(allocator, args[2], args[3], args[4], args[5], prepare_only);
        return print("{s}\n", .{args[5]});
    }
    if (std.mem.eql(u8, action, "sandbox-package-guest") and args.len == 7) {
        return sandbox_package.guest(allocator, args[2], args[3], args[4], args[5], args[6]);
    }
    if (std.mem.eql(u8, action, "benchmark") and args.len >= 5) {
        return run_cmd.runBenchmarkTool(allocator, args[2..]);
    }
    if (std.mem.eql(u8, action, "browser") and args.len >= 3) {
        return run_cmd.runBrowserTool(allocator, args[2..]);
    }
    if (std.mem.eql(u8, action, "--help") and args.len == 2) {
        return print(
            \\chatpalette-tools sha256 <path>
            \\chatpalette-tools release <app-exe> <app-exe-sha256> <project-root> <new-output-dir> (rehearsal)
            \\chatpalette-tools freeze <project-root> <zig.exe> <new-output-dir> [--prepare-only]
            \\chatpalette-tools verify <zip> <SHA256SUMS>
            \\chatpalette-tools extract <zip> <SHA256SUMS> <new-output-dir>
            \\chatpalette-tools source-check <project-root>
            \\chatpalette-tools test-list [--name <native-test>]... [--session <headless|desktop>]
            \\chatpalette-tools test-run <project-root> <build-bin-dir> <new-results-dir> [--name <native-test>]... [--session <headless|desktop>] [--browser-exe <path>] [--skip-source-check]
            \\chatpalette-tools compare <verified-0.8.0.zip> <native-exe> <decimal-HWND> <repeats-per-order> <new-output-dir> [--expect <json>]
            \\chatpalette-tools upgrade-rollback <baseline.zip> <candidate.zip> <new-output-dir> --session desktop
            \\chatpalette-tools run <new-output-dir> <timeout-ms> <exe> [args...]
            \\chatpalette-tools sandbox <exe> <new-output-dir> [--prepare-only] [-- args...]
            \\chatpalette-tools sandbox-guest <input-dir> <result-dir>
            \\chatpalette-tools sandbox-watch <results-dir> <timeout-ms>
            \\chatpalette-tools sandbox-browser <ChatPalette.exe> <chatpalette-browser-fixture.exe> <browser-exe> <new-output-dir> [--prepare-only]
            \\chatpalette-tools sandbox-browser-guest <input-dir> <result-dir>
            \\chatpalette-tools sandbox-transfer <ChatPalette.exe> <chatpalette-transfer-test.exe> <new-output-dir> [--prepare-only]
            \\chatpalette-tools sandbox-transfer-guest <input-dir> <result-dir>
            \\chatpalette-tools sandbox-package <candidate.zip> <archive-sha256> <clean-install-test.exe> <new-output-dir> [--prepare-only]
            \\chatpalette-tools sandbox-package-guest <input-dir> <result-dir> <archive-sha256> <harness-sha256> <controller-sha256>
            \\chatpalette-tools benchmark <storage|load> <new-output-dir> <repeats> [counts...]
            \\chatpalette-tools benchmark startup <new-output-dir> <repeats> <exe>
            \\chatpalette-tools benchmark check-budget <load-json> <storage-json> <startup-json> <ui-json>
            \\chatpalette-tools browser list
            \\chatpalette-tools browser inspect <decimal-HWND> <auto|watch|popout> <new-report> [--exercise]
            \\
        , .{});
    }
    return error.InvalidArguments;
}

test {
    _ = files;
    _ = release;
    _ = sandbox;
    _ = @import("sandbox_audio.zig");
    _ = @import("sandbox_common.zig");
    _ = @import("sandbox_freeze.zig");
    _ = @import("sandbox_log.zig");
    _ = sandbox_browser;
    _ = sandbox_package;
    _ = sandbox_transfer;
    _ = run_cmd;
    _ = @import("process.zig");
    _ = @import("win32.zig");
    _ = @import("zip.zig");
    _ = freeze;
    _ = test_runner;
    _ = @import("reports.zig");
    _ = @import("manifest.zig");
    _ = @import("test_registry.zig");
    _ = @import("fixture_browser.zig");
}
