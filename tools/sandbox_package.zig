const std = @import("std");
const files = @import("files.zig");
const manifest = @import("manifest.zig");
const process = @import("process.zig");
const reports = @import("reports.zig");
const sandbox_wsb = @import("sandbox_wsb.zig");
const sandbox_guest = @import("sandbox_guest.zig");

const Allocator = std.mem.Allocator;
const archive_name = "Candidate.zip";
const harness_name = "ChatPaletteCleanInstall.exe";
const manifest_name = sandbox_guest.job_manifest_name;
const guest_timeout_ms = manifest.sandbox_package_guest_timeout_ms;
const max_report_bytes = 4 * 1024 * 1024;
const scenario_logs = .{ "stdout.txt", "stderr.txt" };

const Pins = struct {
    archive_sha256: files.HexDigest,
    harness_sha256: files.HexDigest,
    controller_sha256: files.HexDigest,

    fn fromDigests(archive: files.Digest, harness: files.Digest, controller: files.Digest) Pins {
        return .{
            .archive_sha256 = files.hex(archive),
            .harness_sha256 = files.hex(harness),
            .controller_sha256 = files.hex(controller),
        };
    }

    fn parsed(self: Pins) !struct { archive: files.Digest, harness: files.Digest, controller: files.Digest } {
        return .{
            .archive = try digestArgument(&self.archive_sha256),
            .harness = try digestArgument(&self.harness_sha256),
            .controller = try digestArgument(&self.controller_sha256),
        };
    }
};

const FailureStage = enum { prepare, execute, collect, validate };
const CollectionOperation = enum { open_source, create_destination, open_destination, read_file, write_file };
const CollectionFailure = struct {
    member: []const u8,
    cause: []const u8,
    operation: ?CollectionOperation = null,
};
const CollectionFailures = struct {
    items: [16]CollectionFailure = undefined,
    len: usize = 0,

    fn append(self: *CollectionFailures, entry: CollectionFailure) void {
        if (self.len < self.items.len) {
            self.items[self.len] = entry;
            self.len += 1;
        }
    }

    fn slice(self: *const CollectionFailures) []const CollectionFailure {
        return self.items[0..self.len];
    }
};

const Report = struct {
    passed: bool = false,
    result: ?process.Result = null,
    archive_sha256: ?files.HexDigest = null,
    harness_sha256: ?files.HexDigest = null,
    controller_sha256: ?files.HexDigest = null,
    executable_sha256: ?files.HexDigest = null,
    clean_install_report_sha256: ?files.HexDigest = null,
    scenario_report_sha256: ?files.HexDigest = null,
    failure: ?[]const u8 = null,
    failure_stage: ?FailureStage = null,
    cleanup_failure: ?[]const u8 = null,
    collection_failures: []const CollectionFailure = &.{},
};

const InstallReport = reports.CleanInstallReport;
const ScenarioReport = reports.CleanInstallScenarioSummary;

fn digestArgument(text: []const u8) !files.Digest {
    return files.parseHexDigest(text) catch error.InvalidPackageDigest;
}

const Sealed = files.SealedFile;

pub fn host(
    allocator: Allocator,
    archive_path: []const u8,
    expected_archive: []const u8,
    harness_path: []const u8,
    output: []const u8,
    prepare_only: bool,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const expected = try digestArgument(expected_archive);
    const archive = try Sealed.open(alloc, archive_path);
    defer archive.close();
    if (!std.mem.eql(u8, &archive.digest, &expected)) return error.SandboxPackageArchiveDigestMismatch;
    const harness = try Sealed.open(alloc, harness_path);
    defer harness.close();
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(harness.path), ".exe")) return error.ExpectedExecutable;
    const controller = try sandbox_guest.openSealedSelf(alloc);
    defer controller.close();
    const pins = Pins.fromDigests(expected, harness.digest, controller.digest);

    const session = try sandbox_wsb.Host.open(alloc, prepare_only);
    defer session.close();
    const prepared = try files.prepareNewOutputPath(alloc, output);
    const layout = try sandbox_wsb.Layout.create(alloc, prepared.absolute);
    var input = try std.fs.cwd().openDir(layout.input, .{ .no_follow = true });
    defer input.close();
    const core = try sandbox_guest.StagedTriple.stageHostFromSealed(alloc, input, layout.input, .{
        .app = archive,
        .app_name = archive_name,
        .app_err = error.SandboxPackageArchiveDigestMismatch,
        .runner = harness,
        .runner_name = harness_name,
        .runner_err = error.SandboxPackageHarnessDigestMismatch,
        .tool = controller,
        .tool_err = error.SandboxPackageControllerDigestMismatch,
    });
    defer core.close();

    const manifest_json = try std.json.Stringify.valueAlloc(alloc, pins, .{ .whitespace = .indent_2 });
    const sealed_manifest = try sandbox_guest.writeNewSealed(alloc, input, layout.input, manifest_name, manifest_json);
    defer sealed_manifest.close();

    const receipt = try std.json.Stringify.valueAlloc(alloc, .{
        .archive_sha256 = pins.archive_sha256,
        .harness_sha256 = pins.harness_sha256,
        .controller_sha256 = pins.controller_sha256,
        .prepare_only = prepare_only,
    }, .{ .whitespace = .indent_2 });
    try files.writeNew(std.fs.cwd(), try std.fs.path.join(alloc, &.{ layout.root, "package-inputs.json" }), receipt);
    try layout.configure(alloc, .package);
    if (try session.run(Report, allocator, alloc, layout, guest_timeout_ms)) |report| {
        try sandbox_guest.verifySealedChecks(&.{
            .{ .file = core.app, .mismatch = error.SandboxPackageArchiveDigestMismatch },
            .{ .file = core.runner, .mismatch = error.SandboxPackageHarnessDigestMismatch },
            .{ .file = core.tool, .mismatch = error.SandboxPackageControllerDigestMismatch },
            .{ .file = sealed_manifest, .mismatch = error.SandboxInputChanged },
        });
        try requirePassed(report, pins);
        var evidence = try std.fs.cwd().openDir(layout.evidence, .{ .no_follow = true });
        defer evidence.close();
        _ = try sandbox_guest.verifyAudioMuted(alloc, evidence);
        const observed_install = try files.readDigest(evidence, "clean-install/result.json");
        const scenario_text = try evidence.readFileAlloc(alloc, "clean-install/scenario/result.json", max_report_bytes);
        const observed_scenario = files.digest(scenario_text);
        if (!hexMatches(report.clean_install_report_sha256, files.hex(observed_install)) or
            !hexMatches(report.scenario_report_sha256, files.hex(observed_scenario))) return error.SandboxPackageEvidenceChanged;
        const scenario = try std.json.parseFromSliceLeaky(ScenarioReport, alloc, scenario_text, .{ .ignore_unknown_fields = true });
        if (!scenario.allPassed()) return error.SandboxPackageTestsFailed;
    }
}

fn hexMatches(observed: ?files.HexDigest, expected: files.HexDigest) bool {
    const actual = observed orelse return false;
    return std.mem.eql(u8, &actual, &expected);
}

fn requirePassed(report: Report, pins: Pins) !void {
    const result = report.result orelse return error.SandboxPackageTestsFailed;
    if (!report.passed or report.failure != null or report.failure_stage != null or
        report.cleanup_failure != null or report.collection_failures.len != 0 or
        !result.passed())
        return error.SandboxPackageTestsFailed;
    if (!hexMatches(report.archive_sha256, pins.archive_sha256)) return error.SandboxPackageArchiveDigestMismatch;
    if (!hexMatches(report.harness_sha256, pins.harness_sha256)) return error.SandboxPackageHarnessDigestMismatch;
    if (!hexMatches(report.controller_sha256, pins.controller_sha256)) return error.SandboxPackageControllerDigestMismatch;
    _ = try digestArgument(&(report.executable_sha256 orelse return error.SandboxPackageTestsFailed));
}

fn noteCollectionFailure(failures: *CollectionFailures, member: []const u8, operation: CollectionOperation, err: anyerror) void {
    failures.append(.{ .member = member, .operation = operation, .cause = @errorName(err) });
}

fn collectFile(alloc: Allocator, source: std.fs.Dir, output: std.fs.Dir, name: []const u8, member: []const u8, failures: *CollectionFailures) ?[]const u8 {
    const text = source.readFileAlloc(alloc, name, max_report_bytes) catch |err| {
        noteCollectionFailure(failures, member, .read_file, err);
        return null;
    };
    files.writeNew(output, name, text) catch |err| {
        noteCollectionFailure(failures, member, .write_file, err);
        return null;
    };
    return text;
}

const Evidence = struct {
    install: ?[]const u8 = null,
    scenario: ?[]const u8 = null,
};

fn openCollectionPair(
    src_parent: std.fs.Dir,
    src_name: []const u8,
    dst_parent: std.fs.Dir,
    dst_name: []const u8,
    member: []const u8,
    expect_source: bool,
    failures: *CollectionFailures,
) ?struct { src: std.fs.Dir, dst: std.fs.Dir } {
    var src = src_parent.openDir(src_name, .{ .no_follow = true }) catch |err| {
        if (err != error.FileNotFound or expect_source) noteCollectionFailure(failures, member, .open_source, err);
        return null;
    };
    var keep_src = false;
    defer if (!keep_src) src.close();
    dst_parent.makeDir(dst_name) catch |err| {
        noteCollectionFailure(failures, member, .create_destination, err);
        return null;
    };
    const dst = dst_parent.openDir(dst_name, .{ .no_follow = true }) catch |err| {
        noteCollectionFailure(failures, member, .open_destination, err);
        return null;
    };
    keep_src = true;
    return .{ .src = src, .dst = dst };
}

fn harvest(alloc: Allocator, work_path: []const u8, output: std.fs.Dir, expect_output: bool, failures: *CollectionFailures) Evidence {
    var evidence: Evidence = .{};
    var root = openCollectionPair(std.fs.cwd(), work_path, output, "clean-install", "clean-install", expect_output, failures) orelse return evidence;
    defer root.src.close();
    defer root.dst.close();
    evidence.install = collectFile(alloc, root.src, root.dst, "result.json", "clean-install/result.json", failures);
    var sub = openCollectionPair(root.src, "scenario", root.dst, "scenario", "clean-install/scenario", true, failures) orelse return evidence;
    defer sub.src.close();
    defer sub.dst.close();
    evidence.scenario = collectFile(alloc, sub.src, sub.dst, "result.json", "clean-install/scenario/result.json", failures);
    inline for (scenario_logs) |name| {
        _ = collectFile(alloc, sub.src, sub.dst, name, "clean-install/scenario/" ++ name, failures);
    }
    return evidence;
}

fn rememberChild(report: *Report, observed: process.Observation) void {
    report.result = observed.result;
    report.cleanup_failure = if (observed.cleanup_failure) |err| @errorName(err) else null;
    report.failure = failure: {
        if (observed.failure) |err| break :failure @errorName(err);
        if (observed.result) |child| {
            if (child.timed_out) break :failure "SandboxPackageHarnessDeadlineExpired";
            if (child.exit_code != 0) break :failure "SandboxPackageHarnessFailed";
            if (child.stderr_bytes != 0) break :failure "UnexpectedTestStderr";
        }
        break :failure report.cleanup_failure;
    };
    if (report.failure != null) report.failure_stage = .execute;
}

fn runGuest(alloc: Allocator, mapped_input: []const u8, mapped_output: []const u8, output: std.fs.Dir, report: *Report) !void {
    report.failure_stage = .prepare;
    var failures: CollectionFailures = .{};
    const input_path = try std.fs.cwd().realpathAlloc(alloc, mapped_input);
    const loaded_manifest = try sandbox_guest.readSealedGuestPins(Pins, alloc, input_path, manifest_name, 4096);
    defer loaded_manifest.sealed.close();
    const pins = loaded_manifest.value;
    const raw_pins = try pins.parsed();
    // Fail fast before `%TEMP%` staging and `waitGuestShell` when invoked outside the Sandbox guest mapping.
    try sandbox_guest.requireGuestPaths(mapped_input, mapped_output);
    var startup = try std.time.Timer.start();

    const work_path = try sandbox_guest.createGuestWorkDir(alloc, "ChatPalettePackage-");
    const install_output = try std.fs.path.join(alloc, &.{ work_path, "clean-install" });
    var input_dir = try std.fs.cwd().openDir(input_path, .{ .no_follow = true });
    defer input_dir.close();
    var work_dir = try std.fs.cwd().openDir(work_path, .{ .no_follow = true });
    defer work_dir.close();

    // Single-pass 9P-to-NTFS streaming copy + SHA-256 verification + local seal.
    const core = try sandbox_guest.StagedTriple.stageGuest(alloc, input_dir, work_dir, work_path, .{
        .app_name = archive_name,
        .expected_app = raw_pins.archive,
        .app_err = error.SandboxPackageArchiveDigestMismatch,
        .runner_name = harness_name,
        .expected_runner = raw_pins.harness,
        .runner_err = error.SandboxPackageHarnessDigestMismatch,
        .expected_tool = raw_pins.controller,
        .tool_err = error.SandboxPackageControllerDigestMismatch,
    });
    defer core.close();
    report.controller_sha256 = files.hex(core.tool.digest);
    report.archive_sha256 = files.hex(core.app.digest);
    report.harness_sha256 = files.hex(core.runner.digest);

    _ = sandbox_guest.waitGuestShell(&startup);
    // The guest guard checks the configured mappings, before path resolution changes their spelling.
    try sandbox_guest.silenceGuest(alloc, mapped_input, mapped_output, output);
    const observed = process.observe(alloc, &.{ core.runner.path, core.app.path, &pins.archive_sha256, install_output }, work_path, output, guest_timeout_ms, .canonical);
    rememberChild(report, observed);
    const evidence = harvest(alloc, install_output, output, report.failure == null, &failures);
    report.collection_failures = try alloc.dupe(CollectionFailure, failures.slice());
    if (evidence.install) |text| report.clean_install_report_sha256 = files.hex(files.digest(text));
    if (evidence.scenario) |text| report.scenario_report_sha256 = files.hex(files.digest(text));
    if (report.failure != null) return;
    if (report.collection_failures.len != 0) {
        const failure = report.collection_failures[0];
        report.failure_stage = .collect;
        report.failure = if (std.mem.eql(u8, failure.cause, "FileNotFound"))
            if (evidence.install == null) "SandboxPackageResultMissing" else "SandboxPackageScenarioMissing"
        else
            failure.cause;
        return;
    }
    report.failure_stage = .validate;
    try sandbox_guest.verifySealedChecks(&.{
        .{ .file = core.app, .mismatch = error.SandboxPackageArchiveDigestMismatch },
        .{ .file = core.runner, .mismatch = error.SandboxPackageHarnessDigestMismatch },
        .{ .file = core.tool, .mismatch = error.SandboxPackageControllerDigestMismatch },
        .{ .file = loaded_manifest.sealed, .mismatch = error.SandboxInputChanged },
    });
    const text = evidence.install orelse return error.SandboxPackageResultMissing;
    const scenario_result = evidence.scenario orelse return error.SandboxPackageScenarioMissing;
    const install = try std.json.parseFromSliceLeaky(InstallReport, alloc, text, .{ .ignore_unknown_fields = true });
    if (!install.passed) return error.SandboxPackageTestsFailed;
    if (!hexMatches(install.archive_sha256, pins.archive_sha256)) return error.SandboxPackageArchiveDigestMismatch;
    const scenario = try std.json.parseFromSliceLeaky(ScenarioReport, alloc, scenario_result, .{ .ignore_unknown_fields = true });
    if (!scenario.allPassed()) return error.SandboxPackageTestsFailed;
    const installed_hex = install.executable_sha256 orelse return error.SandboxPackageTestsFailed;
    const installed_digest = try digestArgument(&installed_hex);
    report.executable_sha256 = files.hex(installed_digest);
    report.failure_stage = null;
    report.passed = true;
}

pub fn guest(
    allocator: Allocator,
    input: []const u8,
    output: []const u8,
) !void {
    var path_arena = std.heap.ArenaAllocator.init(allocator);
    defer path_arena.deinit();
    const path_alloc = path_arena.allocator();
    const input_path = try std.fs.cwd().realpathAlloc(path_alloc, input);
    const output_path = try std.fs.cwd().realpathAlloc(path_alloc, output);
    if (try sandbox_guest.isSameOrChildPath(path_alloc, input_path, output_path) or
        try sandbox_guest.isSameOrChildPath(path_alloc, output_path, input_path))
        return error.SandboxPackageInputOutputOverlap;
    // A second invocation must not race the logs or publish its failure over the first guest.
    return sandbox_guest.runGuestEntry(
        Report,
        allocator,
        input,
        output,
        "package-guest.started",
        "clean-install",
        error.SandboxPackageEvidenceExists,
        error.SandboxPackageTestsFailed,
        runGuest,
    );
}

test "package staging pins all inputs in sealed job-manifest.json and keeps the app inside the ZIP" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realpathAlloc(alloc, ".");
    const archive = try std.fs.path.join(alloc, &.{ root, "Original.zip" });
    const harness = try std.fs.path.join(alloc, &.{ root, "Synthetic.exe" });
    const output = try std.fs.path.join(alloc, &.{ root, "staged" });
    try files.writeNew(temporary.dir, "Original.zip", "candidate fixture");
    try files.writeNew(temporary.dir, "Synthetic.exe", "harness fixture");
    const archive_pin = files.hex(files.digest("candidate fixture"));
    const bad_pin = files.hex(files.digest("another package"));
    try std.testing.expectError(error.SandboxPackageArchiveDigestMismatch, host(alloc, archive, &bad_pin, harness, output, true));
    try std.testing.expectError(error.FileNotFound, temporary.dir.access("staged", .{}));
    try host(alloc, archive, &archive_pin, harness, output, true);

    const bytes = try temporary.dir.readFileAlloc(alloc, "staged/tests.wsb", 8192);
    const harness_pin = files.hex(files.digest("harness fixture"));
    const controller_pin = files.hex(try files.readDigest(temporary.dir, "staged/input/ChatPaletteTools.exe"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "sandbox-package-guest C:\\ChatPaletteInput C:\\ChatPaletteEvidence</Command>") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "<ReadOnly>true</ReadOnly>") != null);
    const manifest_bytes = try temporary.dir.readFileAlloc(alloc, "staged/input/" ++ manifest_name, 4096);
    const parsed_manifest = try std.json.parseFromSliceLeaky(Pins, alloc, manifest_bytes, .{});
    try std.testing.expectEqualStrings(&archive_pin, &parsed_manifest.archive_sha256);
    try std.testing.expectEqualStrings(&harness_pin, &parsed_manifest.harness_sha256);
    try std.testing.expectEqualStrings(&controller_pin, &parsed_manifest.controller_sha256);
    try std.testing.expectEqual(files.digest("candidate fixture"), try files.readDigest(temporary.dir, "staged/input/Candidate.zip"));
    try std.testing.expectEqual(files.digest("harness fixture"), try files.readDigest(temporary.dir, "staged/input/ChatPaletteCleanInstall.exe"));
    try std.testing.expectError(error.FileNotFound, temporary.dir.access("staged/input/ChatPalette.exe", .{}));
    try std.testing.expectError(error.FileNotFound, temporary.dir.access("staged/results/result.json", .{}));

    const input = try std.fs.path.join(alloc, &.{ output, "input" });
    const results = try std.fs.path.join(alloc, &.{ output, "results" });
    try std.testing.expectError(error.SandboxPackageInputOutputOverlap, guest(alloc, input, input));
    {
        const changed = try temporary.dir.createFile("staged/input/Candidate.zip", .{ .truncate = true });
        defer changed.close();
        try changed.writeAll("changed candidate");
    }
    // Single-pass 9P staging rejects mutated archive bytes cleanly.
    var staged_in = try temporary.dir.openDir("staged/input", .{ .no_follow = true });
    defer staged_in.close();
    try temporary.dir.makeDir("stage-check");
    var stage_check = try temporary.dir.openDir("stage-check", .{ .no_follow = true });
    defer stage_check.close();
    const stage_check_path = try stage_check.realpathAlloc(alloc, ".");
    try std.testing.expectError(
        error.SandboxPackageArchiveDigestMismatch,
        files.SealedFile.copyFromDirSealed(alloc, staged_in, archive_name, stage_check, stage_check_path, archive_name, files.digest("candidate fixture"), error.SandboxPackageArchiveDigestMismatch),
    );
    try std.testing.expectError(error.FileNotFound, stage_check.access(archive_name, .{}));

    try std.testing.expectError(error.SandboxPackageTestsFailed, guest(alloc, input, results));
    const report = try std.json.parseFromSliceLeaky(Report, alloc, try temporary.dir.readFileAlloc(alloc, "staged/results/result.json", 4096), .{});
    try std.testing.expect(!report.passed and report.result == null);
    try std.testing.expectEqualStrings("SandboxAudioGuestRequired", report.failure.?);
    try std.testing.expectEqual(@as(?FailureStage, .prepare), report.failure_stage);
    try std.testing.expectEqual(@as(usize, 0), report.collection_failures.len);
    try std.testing.expectError(error.FileNotFound, temporary.dir.access("staged/results/stdout.txt", .{}));
    try std.testing.expectError(error.SandboxPackageEvidenceExists, guest(alloc, input, results));
}

test "package success requires the expected inventory of executed input bytes" {
    const pins = Pins.fromDigests(files.digest("archive"), files.digest("harness"), files.digest("controller"));
    var report: Report = .{
        .passed = true,
        .result = .{ .exit_code = 0, .timed_out = false, .elapsed_ms = 7, .stderr_bytes = 0 },
        .archive_sha256 = pins.archive_sha256,
        .harness_sha256 = pins.harness_sha256,
        .controller_sha256 = pins.controller_sha256,
        .executable_sha256 = files.hex(files.digest("extracted app")),
    };
    try requirePassed(report, pins);
    report.harness_sha256 = files.hex(files.digest("different harness"));
    try std.testing.expectError(error.SandboxPackageHarnessDigestMismatch, requirePassed(report, pins));
    report.harness_sha256 = pins.harness_sha256;
    report.result.?.exit_code = 1;
    try std.testing.expectError(error.SandboxPackageTestsFailed, requirePassed(report, pins));
    report.result.?.exit_code = 0;
    report.result.?.stderr_bytes = 1;
    try std.testing.expectError(error.SandboxPackageTestsFailed, requirePassed(report, pins));
    report.result.?.stderr_bytes = 0;
    var stderr_report: Report = .{};
    rememberChild(&stderr_report, .{
        .result = .{ .exit_code = 0, .timed_out = false, .elapsed_ms = 5, .stderr_bytes = 12 },
    });
    try std.testing.expectEqual(@as(?FailureStage, .execute), stderr_report.failure_stage);
    try std.testing.expectEqualStrings("UnexpectedTestStderr", stderr_report.failure.?);
    try std.testing.expect(!stderr_report.passed);
    report.collection_failures = &.{.{ .member = "clean-install/scenario/stderr.txt", .cause = "FileTooBig" }};
    try std.testing.expectError(error.SandboxPackageTestsFailed, requirePassed(report, pins));
}

test "package collection records every failed member and still recovers later files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.makePath("private/clean-install/scenario");
    try temporary.dir.makeDir("published");
    try files.writeNew(temporary.dir, "private/clean-install/result.json", "install report");
    try files.writeNew(temporary.dir, "private/clean-install/scenario/result.json", "scenario report");
    for ([_][]const u8{
        "private/clean-install/scenario/stdout.txt",
        "private/clean-install/scenario/stderr.txt",
    }) |name| {
        const oversized = try temporary.dir.createFile(name, .{ .exclusive = true });
        defer oversized.close();
        try oversized.setEndPos(max_report_bytes + 1);
    }
    const path = try temporary.dir.realpathAlloc(alloc, "private/clean-install");
    var published = try temporary.dir.openDir("published", .{});
    defer published.close();
    var report: Report = .{};
    rememberChild(&report, .{
        .result = .{ .exit_code = 17, .timed_out = false, .elapsed_ms = 12, .stderr_bytes = 0 },
        .cleanup_failure = error.CouldNotTerminateTestJob,
    });
    var failures: CollectionFailures = .{};
    const evidence = harvest(alloc, path, published, false, &failures);
    try std.testing.expectEqual(@as(?FailureStage, .execute), report.failure_stage);
    try std.testing.expectEqualStrings("SandboxPackageHarnessFailed", report.failure.?);
    try std.testing.expectEqualStrings("CouldNotTerminateTestJob", report.cleanup_failure.?);
    try std.testing.expectEqual(@as(usize, 2), failures.slice().len);
    for (failures.slice(), [_][]const u8{ "clean-install/scenario/stdout.txt", "clean-install/scenario/stderr.txt" }) |failure, member| {
        try std.testing.expectEqualStrings(member, failure.member);
        try std.testing.expectEqualStrings("FileTooBig", failure.cause);
        try std.testing.expectEqual(@as(?CollectionOperation, .read_file), failure.operation);
    }
    try std.testing.expectEqual(@as(u32, 17), report.result.?.exit_code);
    try std.testing.expect(!report.passed);
    try std.testing.expectEqualStrings("install report", evidence.install.?);
    try std.testing.expectEqualStrings("scenario report", evidence.scenario.?);

    // Regression: openCollectionPair closes `src` when destination creation collides (no handle leak).
    var collision_failures: CollectionFailures = .{};
    try std.testing.expect(openCollectionPair(std.fs.cwd(), path, published, "clean-install", "clean-install", true, &collision_failures) == null);
    try std.testing.expectEqual(@as(usize, 1), collision_failures.slice().len);
    try std.testing.expectEqual(@as(?CollectionOperation, .create_destination), collision_failures.slice()[0].operation);
}

test "package collection failures survive past stack frame and serialize cleanly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.makeDir("published");
    var published = try temporary.dir.openDir("published", .{});
    defer published.close();
    const missing = try temporary.dir.realpathAlloc(alloc, ".");
    const missing_src = try std.fs.path.join(alloc, &.{ missing, "missing-clean-install" });

    var report: Report = .{};
    const Helper = struct {
        fn collectInto(a: Allocator, src: []const u8, dst: std.fs.Dir, out: *Report) !void {
            var local_failures: CollectionFailures = .{};
            _ = harvest(a, src, dst, true, &local_failures);
            out.collection_failures = try a.dupe(CollectionFailure, local_failures.slice());
        }
    };
    try Helper.collectInto(alloc, missing_src, published, &report);
    // Clobber stack before serializing to catch any dangling slice into `Helper.collectInto`.
    var stack_clobber: [1024]u8 = @splat(0xAA);
    std.mem.doNotOptimizeAway(&stack_clobber);
    const json = try std.json.Stringify.valueAlloc(alloc, report, .{});
    try std.testing.expect(std.mem.indexOf(u8, json, "\"member\":\"clean-install\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"cause\":\"FileNotFound\"") != null);
}
