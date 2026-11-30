//! Shared Windows Sandbox host/guest helpers used by `sandbox_browser`, `sandbox_transfer`,
//! `sandbox_package`, and `sandbox_freeze` (without modifying preserved `tools/sandbox.zig`).
const std = @import("std");
const abi = @import("win_abi_core");
const files = @import("files.zig");
const process = @import("process.zig");
const sandbox = @import("sandbox.zig");

pub const input_guest = "C:\\ChatPaletteInput";
pub const output_guest = "C:\\ChatPaletteEvidence";
// Sandbox logon tasks can steal foreground after Explorer/browser starts.
// Poll for Explorer (`Shell_TrayWnd`) then settle conservatively up to this ceiling.
pub const guest_startup_ms: u64 = 35_000;
pub const guest_settle_ms: u64 = 6_000;
const shell_poll_ms: u64 = 250;

pub fn appendXml(out: *std.Io.Writer, value: []const u8) !void {
    for (value) |ch| {
        switch (ch) {
            '&' => try out.writeAll("&amp;"),
            '<' => try out.writeAll("&lt;"),
            '>' => try out.writeAll("&gt;"),
            '"' => try out.writeAll("&quot;"),
            '\'' => try out.writeAll("&apos;"),
            else => try out.writeByte(ch),
        }
    }
}

pub fn buildWsbConfig(
    alloc: std.mem.Allocator,
    input_host: []const u8,
    output_host: []const u8,
    guest_subcommand: []const u8,
) ![]u8 {
    var builder = std.Io.Writer.Allocating.init(alloc);
    errdefer builder.deinit();
    const out = &builder.writer;
    try out.writeAll(
        \\<Configuration>
        \\  <Networking>Disable</Networking>
        \\  <ClipboardRedirection>Disable</ClipboardRedirection>
        \\  <AudioInput>Disable</AudioInput>
        \\  <VideoInput>Disable</VideoInput>
        \\  <PrinterRedirection>Disable</PrinterRedirection>
        \\  <MappedFolders>
        \\    <MappedFolder><HostFolder>
    );
    try appendXml(out, input_host);
    try out.print("</HostFolder><SandboxFolder>{s}</SandboxFolder><ReadOnly>true</ReadOnly></MappedFolder>\n    <MappedFolder><HostFolder>", .{input_guest});
    try appendXml(out, output_host);
    try out.print("</HostFolder><SandboxFolder>{s}</SandboxFolder><ReadOnly>false</ReadOnly></MappedFolder>\n  </MappedFolders>\n  <LogonCommand><Command>{s}\\{s} {s} {s} {s}</Command></LogonCommand>\n</Configuration>\n", .{
        output_guest, input_guest, sandbox.tool_name, guest_subcommand, input_guest, output_guest,
    });
    return builder.toOwnedSlice();
}

pub fn writeWsbConfig(
    alloc: std.mem.Allocator,
    config_path: []const u8,
    input_host: []const u8,
    output_host: []const u8,
    guest_subcommand: []const u8,
) !void {
    const xml = try buildWsbConfig(alloc, input_host, output_host, guest_subcommand);
    defer alloc.free(xml);
    try files.writeNew(std.fs.cwd(), config_path, xml);
}

/// Ensures no stale evidence entries exist and exclusively creates the guest start marker.
pub fn claimGuestEvidenceDir(
    evidence: std.fs.Dir,
    marker_name: []const u8,
    forbidden_existing: []const []const u8,
    exists_err: anyerror,
) !void {
    for (forbidden_existing) |existing| {
        if (evidence.access(existing, .{})) |_| {
            return exists_err;
        } else |err| if (err != error.FileNotFound) {
            return err;
        }
    }
    try files.writeNew(evidence, marker_name, "");
}

/// Waits until the Explorer shell (`Shell_TrayWnd`) is ready plus a conservative settle margin
/// (capped at `startup_ms`) so logon tasks cannot steal foreground from guest UI tests.
pub fn waitGuestStartup(timer: *std.time.Timer, startup_ms: u64) u64 {
    const start_ns = timer.read();
    const ceiling_ns = startup_ms * std.time.ns_per_ms;
    const shell_class = std.unicode.utf8ToUtf16LeStringLiteral("Shell_TrayWnd");
    while (timer.read() < ceiling_ns) {
        if (abi.FindWindowW(shell_class, null) != null) break;
        const left_ns = ceiling_ns -| timer.read();
        std.Thread.sleep(@min(left_ns, shell_poll_ms * std.time.ns_per_ms));
    }
    const settle_target = @min(ceiling_ns, timer.read() + guest_settle_ms * std.time.ns_per_ms);
    const settle_remaining = settle_target -| timer.read();
    if (settle_remaining != 0) std.Thread.sleep(settle_remaining);
    return (timer.read() -| start_ns) / std.time.ns_per_ms;
}

/// Verifies every sealed file in `sealed_files` remained unchanged, mapping `ImmutableFileChanged` to `changed_err`.
pub fn verifySealedSlice(sealed_files: []const files.SealedFile, changed_err: anyerror) !void {
    for (sealed_files) |locked| try locked.verifyUnchangedOr(changed_err);
}

/// Shared guest entrypoint wrapper: claims a fresh evidence directory, runs `run_fn`, saves `result.json`,
/// and exits with `fail_err` if either `report.failure` or `report.cleanup_failure` is non-null.
pub fn runGuestEntry(
    comptime ReportType: type,
    allocator: std.mem.Allocator,
    input: []const u8,
    output: []const u8,
    marker_name: []const u8,
    observations_name: []const u8,
    exists_err: anyerror,
    fail_err: anyerror,
    comptime run_fn: fn (std.mem.Allocator, []const u8, []const u8, std.fs.Dir, *ReportType) anyerror!void,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var evidence = try std.fs.cwd().openDir(output, .{ .no_follow = true });
    defer evidence.close();
    try claimGuestEvidenceDir(
        evidence,
        marker_name,
        &.{ "result.json", "result.pending.json", "stdout.txt", "stderr.txt", observations_name },
        exists_err,
    );
    var report: ReportType = .{};
    run_fn(alloc, input, output, evidence, &report) catch |failure| {
        report.failure = @errorName(failure);
    };
    report.passed = report.failure == null and report.cleanup_failure == null;
    try process.saveResult(alloc, output, report);
    if (!report.passed) return fail_err;
}

/// Shared post-process verification for guest runners: publishes `observations_name`, enforces zero exit/timeout/stderr,
/// verifies all sealed inputs remained intact, and returns the collected report JSON bytes.
pub fn finishGuestObservation(
    alloc: std.mem.Allocator,
    raw_dir: []const u8,
    evidence: std.fs.Dir,
    observations_name: []const u8,
    observed: process.Observation,
    cleanup_failure_out: *?[]const u8,
    sealed_files: []const files.SealedFile,
    not_started_err: anyerror,
    failed_err: anyerror,
    missing_err: anyerror,
) ![]u8 {
    if (observed.cleanup_failure) |failure| cleanup_failure_out.* = @errorName(failure);
    // Preserve child failure/timeout diagnosis before failing on missing or corrupt guest reports.
    const child_failed = observed.failure != null or observed.result == null or
        observed.result.?.exit_code != 0 or observed.result.?.timed_out;
    const text = if (child_failed)
        collectGuestReport(alloc, raw_dir, evidence, observations_name, 4 * 1024 * 1024) catch null
    else
        try collectGuestReport(alloc, raw_dir, evidence, observations_name, 4 * 1024 * 1024);
    if (observed.failure) |failure| return failure;
    const result = observed.result orelse return not_started_err;
    if (result.exit_code != 0 or result.timed_out) return failed_err;
    try verifySealedSlice(sealed_files, error.SandboxInputChanged);
    const bytes = text orelse return missing_err;
    if (result.stderr_bytes != 0) return error.UnexpectedTestStderr;
    return bytes;
}

/// Shared host-side post-run verification: ensures sealed mounted inputs stayed intact,
/// audio was muted inside the Sandbox guest, and returns the raw observations JSON bytes.
pub fn verifyHostPostRun(
    alloc: std.mem.Allocator,
    evidence_dir_path: []const u8,
    observations_name: []const u8,
    sealed_files: []const files.SealedFile,
) ![]u8 {
    try verifySealedSlice(sealed_files, error.SandboxInputChanged);
    var results = try std.fs.cwd().openDir(evidence_dir_path, .{ .no_follow = true });
    defer results.close();
    _ = try sandbox.verifyAudioMuted(alloc, results);
    return results.readFileAlloc(alloc, observations_name, 4 * 1024 * 1024);
}

/// Creates a fresh guest working directory under `%TEMP%` with `prefix`.
pub fn createGuestWorkDir(alloc: std.mem.Allocator, prefix: []const u8) ![]u8 {
    return files.newDirectory(alloc, try std.process.getEnvVarOwned(alloc, "TEMP"), prefix);
}

/// Opens the currently running tool executable as an immutable sealed file.
pub fn openSealedSelf(alloc: std.mem.Allocator) !files.SealedFile {
    return files.SealedFile.open(alloc, try std.fs.selfExePathAlloc(alloc));
}

/// Shared host-side sealed staging for Sandbox runners that mount `(ChatPalette.exe, <runner>.exe, chatpalette-tools.exe)`.
pub const StagedHostCore = struct {
    app: files.SealedFile,
    runner: files.SealedFile,
    tool: files.SealedFile,

    pub fn stage(
        alloc: std.mem.Allocator,
        input_dir: std.fs.Dir,
        input_path: []const u8,
        app_src: []const u8,
        app_name: []const u8,
        runner_src: []const u8,
        runner_name: []const u8,
    ) !StagedHostCore {
        const sealed_app = try files.SealedFile.open(alloc, app_src);
        defer sealed_app.close();
        const sealed_runner = try files.SealedFile.open(alloc, runner_src);
        defer sealed_runner.close();
        const sealed_tool = try openSealedSelf(alloc);
        defer sealed_tool.close();

        const mounted_app = try sealed_app.copyVerifiedSealed(alloc, input_dir, input_path, app_name);
        errdefer mounted_app.close();
        const mounted_runner = try sealed_runner.copyVerifiedSealed(alloc, input_dir, input_path, runner_name);
        errdefer mounted_runner.close();
        const mounted_tool = try sealed_tool.copyVerifiedSealed(alloc, input_dir, input_path, sandbox.tool_name);
        return .{ .app = mounted_app, .runner = mounted_runner, .tool = mounted_tool };
    }

    pub fn close(self: StagedHostCore) void {
        self.tool.close();
        self.runner.close();
        self.app.close();
    }
};

/// Shared guest-side staging for Sandbox runners that copy `(ChatPalette.exe, <runner>.exe)` into `%TEMP%`
/// and seal them alongside the currently running controller binary.
pub const StagedGuestCore = struct {
    app: files.SealedFile,
    runner: files.SealedFile,
    controller: files.SealedFile,

    pub fn stage(
        alloc: std.mem.Allocator,
        input_dir: std.fs.Dir,
        work_dir: std.fs.Dir,
        work_path: []const u8,
        app_name: []const u8,
        runner_name: []const u8,
    ) !StagedGuestCore {
        for ([_][]const u8{ app_name, runner_name }) |name| try input_dir.copyFile(name, work_dir, name, .{});
        const work_app = try files.SealedFile.open(alloc, try std.fs.path.join(alloc, &.{ work_path, app_name }));
        errdefer work_app.close();
        const work_runner = try files.SealedFile.open(alloc, try std.fs.path.join(alloc, &.{ work_path, runner_name }));
        errdefer work_runner.close();
        const self_tool = try openSealedSelf(alloc);
        return .{ .app = work_app, .runner = work_runner, .controller = self_tool };
    }

    pub fn close(self: StagedGuestCore) void {
        self.controller.close();
        self.runner.close();
        self.app.close();
    }
};

/// Reads and parses a guest JSON pin manifest from `input_dir/<selection_name>`.
pub fn readGuestPins(comptime T: type, alloc: std.mem.Allocator, input_dir: std.fs.Dir, selection_name: []const u8) !T {
    const selection = try input_dir.readFileAlloc(alloc, selection_name, 4096);
    return std.json.parseFromSliceLeaky(T, alloc, selection, .{});
}

/// Reads `<raw_dir>/result.json` if present and publishes an exclusive copy into `evidence/<observations_name>`.
pub fn collectGuestReport(
    alloc: std.mem.Allocator,
    raw_dir: []const u8,
    evidence: std.fs.Dir,
    observations_name: []const u8,
    max_bytes: usize,
) !?[]u8 {
    const path = try std.fs.path.join(alloc, &.{ raw_dir, "result.json" });
    defer alloc.free(path);
    const text = std.fs.cwd().readFileAlloc(alloc, path, max_bytes) catch |failure| switch (failure) {
        error.FileNotFound => return null,
        else => return failure,
    };
    errdefer alloc.free(text);
    try files.writeNew(evidence, observations_name, text);
    return text;
}

test "sandbox_common escapes XML paths, claims fresh evidence dir, and collects guest report" {
    const t = std.testing;
    const xml = try buildWsbConfig(t.allocator, "C:\\in&1\"a", "C:\\out<2>'b", "sandbox-transfer-guest");
    defer t.allocator.free(xml);
    try t.expect(std.mem.indexOf(u8, xml, "C:\\in&amp;1&quot;a") != null);
    try t.expect(std.mem.indexOf(u8, xml, "C:\\out&lt;2&gt;&apos;b") != null);
    try t.expect(std.mem.indexOf(u8, xml, "sandbox-transfer-guest C:\\ChatPaletteInput C:\\ChatPaletteEvidence") != null);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try claimGuestEvidenceDir(tmp.dir, "started.flag", &.{ "result.json", "obs.json" }, error.AlreadyClaimed);
    try files.writeNew(tmp.dir, "result.json", "{\"ok\":true}");
    try t.expectError(error.AlreadyClaimed, claimGuestEvidenceDir(tmp.dir, "started2.flag", &.{"result.json"}, error.AlreadyClaimed));

    try tmp.dir.makeDir("raw");
    try files.writeNew(tmp.dir, "raw/result.json", "{\"passed\":true}");
    const raw_path = try tmp.dir.realpathAlloc(t.allocator, "raw");
    defer t.allocator.free(raw_path);
    const collected = (try collectGuestReport(t.allocator, raw_path, tmp.dir, "obs.json", 4096)).?;
    defer t.allocator.free(collected);
    try t.expectEqualStrings("{\"passed\":true}", collected);
    try t.expectEqual(files.digest(collected), try files.readDigest(tmp.dir, "obs.json"));
}
