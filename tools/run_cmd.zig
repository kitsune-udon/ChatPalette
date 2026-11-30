//! Subcommand runners extracted from `tools/main.zig` (`run`, `upgrade-rollback`, and sibling `browser` delegation).
const std = @import("std");
const files = @import("files.zig");
const manifest = @import("manifest.zig");
const process = @import("process.zig");
const reports = @import("reports.zig");

const print = files.printStdout;

fn verifyFileUnchanged(file: files.SealedFile) !bool {
    file.verifyUnchanged() catch |err| switch (err) {
        error.ImmutableFileChanged => return false,
        else => return err,
    };
    return true;
}

pub fn runUpgradeRollback(parent_allocator: std.mem.Allocator, baseline: []const u8, candidate: []const u8, output: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(parent_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cwd = std.fs.cwd();
    const self = try std.fs.selfExePathAlloc(alloc);
    const runner_path = try std.fs.path.join(alloc, &.{ std.fs.path.dirname(self) orelse return error.InvalidToolPath, manifest.standaloneToolExe("chatpalette-upgrade-rollback-test") });
    const runner = try files.SealedFile.open(alloc, runner_path);
    defer runner.close();
    const sealed_baseline = try files.SealedFile.open(alloc, baseline);
    defer sealed_baseline.close();
    const sealed_candidate = try files.SealedFile.open(alloc, candidate);
    defer sealed_candidate.close();

    const prepared = try files.prepareNewOutputPath(alloc, output);
    try cwd.makeDir(prepared.absolute);
    const absolute = try cwd.realpathAlloc(alloc, prepared.absolute);
    var directory = try cwd.openDir(absolute, .{ .no_follow = true });
    defer directory.close();
    const scenario = try std.fs.path.join(alloc, &.{ absolute, "scenario" });
    const observed = process.observe(alloc, &.{ runner.path, sealed_baseline.path, sealed_candidate.path, scenario }, absolute, directory, manifest.upgrade_rollback_timeout_ms);
    const runner_unchanged = try verifyFileUnchanged(runner);
    const baseline_unchanged = try verifyFileUnchanged(sealed_baseline);
    const candidate_unchanged = try verifyFileUnchanged(sealed_candidate);
    const expected_baseline = files.hex(sealed_baseline.digest);
    const expected_candidate = files.hex(sealed_candidate.digest);
    const report_path = "scenario/result.json";
    const report = directory.readFileAlloc(alloc, report_path, 64 * 1024) catch |failure| switch (failure) {
        error.FileNotFound => null,
        else => return failure,
    };
    var parse_error: ?[]const u8 = null;
    const scenario_passed = if (report) |content| parsed: {
        const parsed = std.json.parseFromSliceLeaky(reports.UpgradeRollbackReport, alloc, content, .{ .ignore_unknown_fields = true }) catch |err| {
            parse_error = @errorName(err);
            break :parsed false;
        };
        break :parsed parsed.allPassed(expected_baseline, expected_candidate);
    } else false;
    const process_passed = observed.failure == null and observed.cleanup_failure == null and
        (if (observed.result) |res| res.passed() else false);
    const passed = process_passed and runner_unchanged and baseline_unchanged and candidate_unchanged and scenario_passed;
    try process.saveResult(alloc, absolute, .{
        .passed = passed,
        .process = observed.result,
        .process_error = if (observed.failure) |err| @errorName(err) else null,
        .cleanup_error = if (observed.cleanup_failure) |err| @errorName(err) else null,
        .runner_sha256 = files.hex(runner.digest),
        .runner_unchanged = runner_unchanged,
        .baseline_sha256 = expected_baseline,
        .baseline_unchanged = baseline_unchanged,
        .candidate_sha256 = expected_candidate,
        .candidate_unchanged = candidate_unchanged,
        .scenario_report = if (report != null) report_path else null,
        .scenario_report_error = parse_error,
    });
    try print("{s}\n", .{absolute});
    if (!passed) return error.UpgradeRollbackFailed;
}

pub fn runExecutable(allocator: std.mem.Allocator, output_dir: []const u8, raw_timeout: []const u8, executable: []const u8, extra_args: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const timeout = try std.fmt.parseInt(u32, raw_timeout, 10);
    const work_dir = try std.process.getCwdAlloc(alloc);
    const locked = try files.SealedFile.open(alloc, executable);
    defer locked.close();
    const prepared = try files.prepareNewOutputPath(alloc, output_dir);
    try std.fs.cwd().makeDir(prepared.absolute);
    var output = try std.fs.cwd().openDir(prepared.absolute, .{ .no_follow = true });
    defer output.close();
    const argv = try alloc.alloc([]const u8, 1 + extra_args.len);
    argv[0] = locked.path;
    @memcpy(argv[1..], extra_args);
    const observed = process.observe(alloc, argv, work_dir, output, timeout);
    const unchanged = try verifyFileUnchanged(locked);
    const passed = observed.failure == null and observed.cleanup_failure == null and
        (if (observed.result) |result| result.passed() else false);
    try process.saveResult(alloc, prepared.absolute, .{
        .exit_code = if (observed.result) |result| result.exit_code else null,
        .timed_out = if (observed.result) |result| result.timed_out else null,
        .stderr_bytes = if (observed.result) |result| result.stderr_bytes else null,
        .elapsed_ms = if (observed.result) |result| result.elapsed_ms else null,
        .@"error" = if (observed.failure) |err| @errorName(err) else null,
        .cleanup_error = if (observed.cleanup_failure) |err| @errorName(err) else null,
        .executable_sha256 = files.hex(locked.digest),
        .unchanged = unchanged,
    });
    if (!unchanged) return error.ExecutableChangedDuringTest;
    if (observed.failure) |err| return err;
    if (observed.cleanup_failure) |err| return err;
    if (!passed) return error.TestFailed;
    try print("{s}\n", .{output_dir});
}

fn runSiblingTool(parent_allocator: std.mem.Allocator, exe_name: []const u8, tool_args: []const []const u8, exit_err: anyerror) !void {
    var arena = std.heap.ArenaAllocator.init(parent_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const self = try std.fs.selfExePathAlloc(alloc);
    const tool_path = try std.fs.path.join(alloc, &.{ std.fs.path.dirname(self) orelse return error.InvalidToolPath, exe_name });
    const argv = try alloc.alloc([]const u8, 1 + tool_args.len);
    argv[0] = tool_path;
    @memcpy(argv[1..], tool_args);
    const code = try process.runInherited(alloc, argv);
    if (code != 0) return exit_err;
}

pub fn runSourceCheckTool(parent_allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len != 1) return error.InvalidArguments;
    return runSiblingTool(parent_allocator, manifest.standaloneToolExe("chatpalette-source-check"), args, error.SourceCheckFailed);
}

pub fn runBrowserTool(parent_allocator: std.mem.Allocator, browser_args: []const []const u8) !void {
    if (browser_args.len == 0) return error.InvalidArguments;
    const is_list = std.mem.eql(u8, browser_args[0], "list") and browser_args.len == 1;
    const is_inspect = std.mem.eql(u8, browser_args[0], "inspect") and (browser_args.len == 4 or (browser_args.len == 5 and std.mem.eql(u8, browser_args[4], "--exercise")));
    if (!is_list and !is_inspect) return error.InvalidArguments;
    return runSiblingTool(parent_allocator, manifest.standaloneToolExe("chatpalette-browser-tool"), browser_args, if (is_inspect) error.BrowserChecksIncomplete else error.BrowserToolFailed);
}

pub fn runBenchmarkTool(parent_allocator: std.mem.Allocator, bench_args: []const []const u8) !void {
    if (bench_args.len < 3) return error.InvalidArguments;
    const is_budget = bench_args.len == 5 and std.mem.eql(u8, bench_args[0], "check-budget");
    return runSiblingTool(parent_allocator, manifest.standaloneToolExe("chatpalette-benchmark-tool"), bench_args, if (is_budget) error.BenchmarkBudgetExceeded else error.BenchmarkToolFailed);
}

pub fn runCompareTool(parent_allocator: std.mem.Allocator, compare_args: []const []const u8) !void {
    if (compare_args.len != 5 and compare_args.len != 7) return error.InvalidArguments;
    if (compare_args.len == 7 and !std.mem.eql(u8, compare_args[5], "--expect")) return error.InvalidArguments;
    return runSiblingTool(parent_allocator, manifest.standaloneToolExe("chatpalette-compare-tool"), compare_args, error.ImplementationsDisagreed);
}

test "run_cmd validates sibling tool arguments, timeout parsing, and sealed file integrity" {
    const t = std.testing;
    try t.expectError(error.InvalidArguments, runSourceCheckTool(t.allocator, &.{}));
    try t.expectError(error.InvalidArguments, runSourceCheckTool(t.allocator, &.{ "a", "b" }));
    try t.expectError(error.InvalidArguments, runBrowserTool(t.allocator, &.{}));
    try t.expectError(error.InvalidArguments, runBrowserTool(t.allocator, &.{ "list", "extra" }));
    try t.expectError(error.InvalidArguments, runBrowserTool(t.allocator, &.{ "inspect", "1", "auto", "out", "--bogus" }));
    try t.expectError(error.InvalidArguments, runBenchmarkTool(t.allocator, &.{ "load", "out" }));
    try t.expectError(error.InvalidArguments, runCompareTool(t.allocator, &.{ "a", "b", "c", "d" }));
    try t.expectError(error.InvalidArguments, runCompareTool(t.allocator, &.{ "a", "b", "c", "d", "e", "--wrong", "ok" }));

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try files.writeNew(tmp.dir, "target.bin", "payload");
    const root = try tmp.dir.realpathAlloc(alloc, ".");
    const target_path = try std.fs.path.join(alloc, &.{ root, "target.bin" });
    const out_dir = try std.fs.path.join(alloc, &.{ root, "out" });

    const sealed = try files.SealedFile.open(alloc, target_path);
    defer sealed.close();
    try t.expect(try verifyFileUnchanged(sealed));
    try t.expectError(error.InvalidCharacter, runExecutable(t.allocator, out_dir, "not-a-number", target_path, &.{}));
    try t.expectError(error.FileNotFound, runExecutable(t.allocator, out_dir, "1000", "C:\\nonexistent_chatpalette_tool_0000.exe", &.{}));
}
