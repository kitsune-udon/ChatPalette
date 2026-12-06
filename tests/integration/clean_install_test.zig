const std = @import("std");
const files = @import("tool_support").files;
const process = @import("tool_support").process;
const reports = @import("tool_support").reports;
const zip = @import("tool_support").zip;
const harness = @import("harness.zig");
const scenario = @import("clean_install_scenario.zig");

const allocator = std.heap.c_allocator;
const executable = @import("tool_support").manifest.app_name;
const max_archive = 256 * 1024 * 1024;
const deadline_ms = 75000;
const Report = reports.CleanInstallReport;

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const args = try std.process.argsAlloc(scratch);
    if (args.len == 5 and std.mem.eql(u8, args[1], "--inside-job"))
        return scenario.run(scratch, args[2], args[3], args[4]);
    if (args.len != 4) {
        std.debug.print("chatpalette-clean-install-test <候補ZIP> <ZIPのSHA-256> <新規の結果フォルダー>\n", .{});
        std.process.exit(2);
    }
    const expected = files.parseHexDigest(args[2]) catch return error.InvalidArchiveDigest;
    const cwd = std.fs.cwd();
    const archive = try cwd.realpathAlloc(scratch, args[1]);
    const output = try harness.createOutputDir(scratch, args[3]);
    var dir = try cwd.openDir(output, .{});
    defer dir.close();

    var report: Report = .{ .expected_archive_sha256 = files.hex(expected) };
    verify(scratch, archive, expected, output, dir, &report) catch |failure| {
        report.failure = @errorName(failure);
    };
    report.passed = report.failure == null;
    const fail_msg = if (report.failure) |failure|
        try std.fmt.allocPrint(scratch, "クリーン展開試験に失敗しました。{s}", .{failure})
    else
        "";
    try harness.saveAndFinish(allocator, output, report, report.passed, fail_msg, "クリーン展開試験に合格しました。\n");
}

fn verify(scratch: std.mem.Allocator, input: []const u8, expected_digest: files.Digest, output: []const u8, dir: std.fs.Dir, report: *Report) !void {
    const archive = try files.openImmutable(scratch, input);
    defer archive.close();
    if (try archive.getEndPos() > max_archive) return error.ArchiveTooLarge;

    var installed = try files.createSubdir(dir, "installation");
    defer installed.close();
    const archive_sha = try zip.verifyAndExtract(scratch, archive, installed, expected_digest, null);
    report.archive_sha256 = files.hex(archive_sha);
    if (!try files.isAbsent(installed, "data")) return error.PackageContainsUserData;
    report.executable_sha256 = files.hex(try files.readDigest(installed, executable));
    const version_raw = try installed.readFileAlloc(scratch, "VERSION", 256);
    const version = std.mem.trim(u8, version_raw, "\r\n\t ");
    if (version.len == 0) return error.MissingReleaseVersion;
    report.version = version;

    const installed_path = try std.fs.path.join(scratch, &.{ output, "installation" });
    const scenario_path = try std.fs.path.join(scratch, &.{ output, "scenario" });
    var logs = try files.createSubdir(dir, "scenario");
    defer logs.close();
    const self = try std.fs.selfExePathAlloc(scratch);
    // The scenario process keeps the Job Object alive through the application's restart.
    const command = [_][]const u8{ self, "--inside-job", installed_path, scenario_path, &report.executable_sha256.? };
    const result = try process.run(allocator, &command, installed_path, logs, deadline_ms, .canonical);
    report.scenario_process = result;
    if (!result.passed()) return error.CleanInstallScenarioFailed;
    const evidence = try logs.readFileAlloc(scratch, "result.json", 4 * 1024 * 1024);
    const completion = try std.json.parseFromSliceLeaky(struct { passed: bool }, scratch, evidence, .{ .ignore_unknown_fields = true });
    if (!completion.passed) return error.CleanInstallObservationFailed;
    const final_exe = files.hex(try files.readDigest(installed, executable));
    if (!std.mem.eql(u8, &report.executable_sha256.?, &final_exe)) return error.InstalledExecutableChanged;
}
