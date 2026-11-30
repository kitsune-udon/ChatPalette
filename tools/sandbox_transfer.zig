//! Windows Sandbox isolated host/guest runner for `chatpalette-transfer-test.exe` (Option 8D).
//! Uses only `tools/sandbox.zig` public APIs (`Layout`, `Host`, `silenceGuest`, `verifyAudioMuted`).
const std = @import("std");
const files = @import("files.zig");
const manifest = @import("manifest.zig");
const process = @import("process.zig");
const reports = @import("reports.zig");
const sandbox = @import("sandbox.zig");
const sandbox_common = @import("sandbox_common.zig");

const app_name = manifest.app_name;
const runner_name = manifest.testCaseByName("transfer").executable;
const selection_name = "transfer-inputs.json";
const observations_name = "transfer-observations.json";
const runner_deadline_ms = manifest.testCaseByName("transfer").timeout_ms;
const guest_deadline_ms = manifest.sandbox_transfer_guest_deadline_ms;
const guest_startup_ms = sandbox_common.guest_startup_ms;

const Pins = struct {
    application: files.HexDigest,
    runner: files.HexDigest,
    controller: files.HexDigest,
};

const Report = struct {
    passed: bool = false,
    failure: ?[]const u8 = null,
    cleanup_failure: ?[]const u8 = null,
    runner: ?process.Result = null,
    pins: ?Pins = null,
    observations_sha256: ?files.HexDigest = null,
    desktop_wait_ms: ?u64 = null,
};

pub fn host(allocator: std.mem.Allocator, app: []const u8, runner: []const u8, output: []const u8, prepare_only: bool) !void {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(app), app_name) or
        !std.ascii.eqlIgnoreCase(std.fs.path.basename(runner), runner_name))
        return error.UnexpectedSandboxTransferExecutable;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const session = try sandbox.Host.openOwned(alloc, prepare_only);
    defer session.close();
    const cwd = std.fs.cwd();

    const prepared = try files.prepareNewOutputPath(alloc, output);
    const layout = try sandbox.Layout.create(alloc, prepared.absolute);
    var input = try cwd.openDir(layout.input, .{ .no_follow = true });
    defer input.close();
    const core = try sandbox_common.StagedHostCore.stage(alloc, input, layout.input, app, app_name, runner, runner_name);
    defer core.close();

    const expected: Pins = .{
        .application = files.hex(core.app.digest),
        .runner = files.hex(core.runner.digest),
        .controller = files.hex(core.tool.digest),
    };
    try files.writeNew(input, selection_name, try std.json.Stringify.valueAlloc(alloc, expected, .{ .whitespace = .indent_2 }));
    try sandbox_common.writeWsbConfig(alloc, layout.configuration, layout.input, layout.evidence, "sandbox-transfer-guest");

    if (try session.run(Report, alloc, layout, guest_deadline_ms)) |report| {
        const runner_result = report.runner orelse return error.SandboxTransferFailed;
        const expected_obs = report.observations_sha256 orelse return error.SandboxTransferFailed;
        if (!report.passed or report.failure != null or report.cleanup_failure != null or
            !runner_result.passed() or !guestPinsMatch(report, expected))
            return error.SandboxTransferFailed;
        const raw = try sandbox_common.verifyHostPostRun(
            alloc,
            layout.evidence,
            observations_name,
            &.{ core.app, core.runner, core.tool },
        );
        if (!std.mem.eql(u8, &files.hex(files.digest(raw)), &expected_obs))
            return error.SandboxTransferEvidenceChanged;
        try reports.validateTransferReport(alloc, raw, expected.application);
    }
}

fn guestPinsMatch(report: Report, expected: Pins) bool {
    return std.meta.eql(report.pins orelse return false, expected);
}

pub fn guest(allocator: std.mem.Allocator, input: []const u8, output: []const u8) !void {
    return sandbox_common.runGuestEntry(
        Report,
        allocator,
        input,
        output,
        "sandbox-transfer.started",
        observations_name,
        error.SandboxTransferEvidenceExists,
        error.SandboxTransferFailed,
        runTransfer,
    );
}

fn runTransfer(alloc: std.mem.Allocator, input_path: []const u8, output_path: []const u8, evidence: std.fs.Dir, report: *Report) !void {
    const cwd = std.fs.cwd();
    var input = try cwd.openDir(input_path, .{ .no_follow = true });
    defer input.close();
    const expected = try sandbox_common.readGuestPins(Pins, alloc, input, selection_name);
    const work_path = try sandbox_common.createGuestWorkDir(alloc, "ChatPaletteTransfer-");
    var work = try cwd.openDir(work_path, .{ .no_follow = true });
    defer work.close();
    const core = try sandbox_common.StagedGuestCore.stage(alloc, input, work, work_path, app_name, runner_name);
    defer core.close();
    report.pins = .{
        .application = files.hex(core.app.digest),
        .runner = files.hex(core.runner.digest),
        .controller = files.hex(core.controller.digest),
    };
    if (!std.meta.eql(report.pins.?, expected)) return error.SandboxInputChanged;

    var startup = try std.time.Timer.start();
    report.desktop_wait_ms = sandbox_common.waitGuestStartup(&startup, guest_startup_ms);

    try sandbox.silenceGuest(alloc, input_path, output_path, evidence);
    const raw = try std.fs.path.join(alloc, &.{ work_path, "transfer-observations" });
    const observed = process.observe(alloc, &.{
        core.runner.path,
        core.app.path,
        raw,
    }, work_path, evidence, runner_deadline_ms);
    report.runner = observed.result;
    const text = try sandbox_common.finishGuestObservation(
        alloc,
        raw,
        evidence,
        observations_name,
        observed,
        &report.cleanup_failure,
        &.{ core.app, core.runner, core.controller },
        error.TransferRunnerDidNotStart,
        error.TransferRunnerFailed,
        error.TransferEvidenceMissing,
    );
    report.observations_sha256 = files.hex(files.digest(text));
    try reports.validateTransferReport(alloc, text, expected.application);
}

test "sandbox transfer builds valid XML configuration and verifies pinned hashes" {
    const t = std.testing;
    const xml = try sandbox_common.buildWsbConfig(t.allocator, "C:\\in&1", "C:\\out<2>", "sandbox-transfer-guest");
    defer t.allocator.free(xml);
    try t.expect(std.mem.indexOf(u8, xml, "C:\\in&amp;1") != null);
    try t.expect(std.mem.indexOf(u8, xml, "C:\\out&lt;2&gt;") != null);
    try t.expect(std.mem.indexOf(u8, xml, "sandbox-transfer-guest C:\\ChatPaletteInput C:\\ChatPaletteEvidence") != null);

    const h = files.hex(files.digest("transfer-pin"));
    const pins: Pins = .{ .application = h, .runner = h, .controller = h };
    try t.expect(guestPinsMatch(.{ .passed = true, .pins = pins }, pins));
    try t.expect(!guestPinsMatch(.{ .passed = true, .pins = null }, pins));
}
