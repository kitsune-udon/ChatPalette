const std = @import("std");
const files = @import("files.zig");
const manifest = @import("manifest.zig");
const process = @import("process.zig");
const release = @import("release.zig");
const reports = @import("reports.zig");
const sandbox = @import("sandbox.zig");
const spec_constants = @import("spec_constants");
const zip = @import("zip.zig");

const Allocator = std.mem.Allocator;
const compiler_version = manifest.zig_version;
const compiler_sha256 = manifest.zig_compiler_sha256;
const build_timeout_ms = manifest.build_timeout_ms;
const test_timeout_ms = manifest.default_test_timeout_ms;
const max_evidence_file_size = 4 * 1024 * 1024;
const startup_trials = reports.startup_trials;

const StartupReport = reports.StartupReport;
const LockedExecutable = files.SealedFile;

const WorkerLifecycleReport = reports.WorkerLifecycleReport;

const Stage = struct {
    alloc: Allocator,
    root: []const u8,
    evidence: std.ArrayList(zip.Entry) = .empty,

    fn path(self: Stage, rel: []const u8) ![]const u8 {
        return std.fs.path.join(self.alloc, &.{ self.root, rel });
    }

    fn read(self: Stage, rel: []const u8) ![]const u8 {
        return std.fs.cwd().readFileAlloc(self.alloc, try self.path(rel), max_evidence_file_size);
    }

    fn record(self: *Stage, name: []const u8, bytes: []const u8) !void {
        try self.evidence.append(self.alloc, .{ .name = name, .bytes = bytes });
    }

    fn recordFile(self: *Stage, name: []const u8, rel: []const u8) !void {
        try self.record(name, try self.read(rel));
    }

    fn runStep(self: *Stage, name: []const u8, argv: []const []const u8, cwd: []const u8, timeout_ms: u32) !process.Result {
        return self.runStepWithEnv(name, argv, cwd, timeout_ms, &.{});
    }

    fn runStepWithEnv(
        self: *Stage,
        name: []const u8,
        argv: []const []const u8,
        cwd: []const u8,
        timeout_ms: u32,
        env_overrides: []const process.EnvOverride,
    ) !process.Result {
        std.debug.print("配布候補の検査 {s}\n", .{name});
        const directory = try self.path(name);
        try std.fs.cwd().makeDir(directory);
        var logs = try std.fs.cwd().openDir(directory, .{ .no_follow = true });
        defer logs.close();
        const result = if (env_overrides.len == 0)
            try process.run(self.alloc, argv, cwd, logs, timeout_ms)
        else blk: {
            const observed = process.observeWithEnv(self.alloc, argv, cwd, logs, timeout_ms, env_overrides);
            if (observed.failure) |err| return err;
            if (observed.cleanup_failure) |err| return err;
            break :blk observed.result orelse return error.FreezeTestResultMissing;
        };
        try process.saveResult(self.alloc, directory, result);
        if (result.timed_out or result.exit_code != 0) return error.FreezeTestCommandFailed;
        for ([_][]const u8{ "stdout.txt", "stderr.txt", "result.json" }) |file| {
            try self.recordFile(
                try std.fmt.allocPrint(self.alloc, "{s}-{s}", .{ name, file }),
                try std.fs.path.join(self.alloc, &.{ name, file }),
            );
        }
        return result;
    }

    fn testList(self: *Stage, suite: manifest.FreezeHostUnitSuite, exe: LockedExecutable) ![]const []const u8 {
        const env_buf = [_]process.EnvOverride{.{ .key = "CHATPALETTE_TEST_SESSION", .value = suite.session_env orelse "" }};
        const env_overrides: []const process.EnvOverride = if (suite.session_env != null) &env_buf else &.{};
        _ = try self.runStepWithEnv(suite.step_name, &.{exe.path}, self.root, test_timeout_ms, env_overrides);
        try exe.verifyUnchangedOr(error.ExecutableChangedDuringTest);
        const log_path = try std.fs.path.join(self.alloc, &.{ suite.step_name, "stderr.txt" });
        return reports.unitTestNamesWithPolicy(self.alloc, try self.read(log_path), suite.skip_policy);
    }

    fn recordGuestStep(self: *Stage, name: []const u8, allow_stderr: bool) ![]const u8 {
        const dir = try std.fs.path.join(self.alloc, &.{ "sandbox/results", name });
        const stdout = try self.read(try std.fs.path.join(self.alloc, &.{ dir, "stdout.txt" }));
        const stderr = try self.read(try std.fs.path.join(self.alloc, &.{ dir, "stderr.txt" }));
        const metadata = try self.read(try std.fs.path.join(self.alloc, &.{ dir, "result.json" }));
        const result = try std.json.parseFromSliceLeaky(process.Result, self.alloc, metadata, .{ .ignore_unknown_fields = true });
        if (result.timed_out or result.exit_code != 0 or result.stderr_bytes != stderr.len) return error.FreezeTestCommandFailed;
        if (!allow_stderr and stderr.len != 0) return error.UnexpectedTestStderr;
        for ([_][]const u8{ "stdout.txt", "stderr.txt", "result.json" }, [_][]const u8{ stdout, stderr, metadata }) |file, bytes|
            try self.record(try std.fmt.allocPrint(self.alloc, "{s}-{s}", .{ name, file }), bytes);
        return stderr;
    }
};

pub fn run(
    allocator: Allocator,
    project_root: []const u8,
    compiler_path: []const u8,
    output: []const u8,
    prepare_only: bool,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const project_absolute = try std.fs.cwd().realpathAlloc(alloc, project_root);
    const compiler = try LockedExecutable.open(alloc, compiler_path);
    defer compiler.close();
    if (!std.mem.eql(u8, &files.hex(compiler.digest), compiler_sha256)) return error.UnexpectedZigCompilerDigest;
    const out_path = try files.prepareNewOutputPath(alloc, output);
    const output_absolute = out_path.absolute;
    var stage = Stage{ .alloc = alloc, .root = try files.newDirectory(alloc, out_path.parent, "freeze-") };
    std.debug.print("配布候補の作業記録 {s}\n", .{stage.root});
    const snapshot_path = try stage.path("source");
    try std.fs.cwd().makeDir(snapshot_path);
    var project = try std.fs.cwd().openDir(project_absolute, .{});
    defer project.close();
    var snapshot = try std.fs.cwd().openDir(snapshot_path, .{ .no_follow = true });
    defer snapshot.close();
    const source_manifest = try release.captureSources(alloc, project, snapshot);
    try files.writeNew(std.fs.cwd(), try stage.path("SOURCE-SHA256SUMS"), source_manifest);

    _ = try stage.runStep("zig-version", &.{ compiler.path, "version" }, stage.root, 10_000);
    const version = std.mem.trim(u8, try stage.read("zig-version/stdout.txt"), " \r\n\t");
    if (!std.mem.eql(u8, version, compiler_version)) return error.UnexpectedZigVersion;
    const prefix = try stage.path("built");
    _ = try stage.runStep("build", &.{
        compiler.path, "build", "install",     "freeze-tools",          "freeze-test-artifacts", "-Doptimize=ReleaseSafe",
        "--prefix",    prefix,  "--cache-dir", try stage.path("cache"), "--global-cache-dir",    try stage.path("global"),
        "--summary",   "all",
    }, snapshot_path, build_timeout_ms);
    try compiler.verifyUnchangedOr(error.ExecutableChangedDuringTest);
    try release.requireSources(alloc, snapshot, source_manifest);
    try release.requireSources(alloc, project, source_manifest);

    // Run and seal the freshly built snapshot `chatpalette-source-check.exe` (never an unpinned host binary).
    const source_check_exe = try LockedExecutable.open(alloc, try stage.path("built/bin/" ++ comptime manifest.standaloneToolExe("chatpalette-source-check")));
    defer source_check_exe.close();
    const sc_result = try stage.runStep("source-check", &.{ source_check_exe.path, snapshot_path }, snapshot_path, 60_000);
    if (sc_result.stderr_bytes != 0) return error.UnexpectedTestStderr;
    try source_check_exe.verifyUnchangedOr(error.ExecutableChangedDuringTest);

    const host_unit_suites = manifest.freeze_host_unit_suites;

    const app = try LockedExecutable.open(alloc, try stage.path("built/bin/" ++ manifest.app_name));
    defer app.close();
    const desktop_ui_tests = try LockedExecutable.open(alloc, try stage.path("built/bin/" ++ comptime manifest.testCaseByName("desktop-ui-unit").executable));
    defer desktop_ui_tests.close();
    var host_unit_exes = std.EnumArray(manifest.FreezeHostUnitId, ?LockedExecutable).initFill(null);
    defer {
        var it = host_unit_exes.iterator();
        while (it.next()) |entry| {
            if (entry.value.*) |exe| exe.close();
        }
    }
    for (host_unit_suites) |suite| {
        host_unit_exes.set(suite.id, try LockedExecutable.open(alloc, try std.fs.path.join(alloc, &.{ stage.root, "built/bin", suite.executable })));
    }
    // Reuse the already-locked `app_headless` handle (`chatpalette-app-tests.exe`) instead of double-opening it.
    const app_tests = host_unit_exes.get(.app_headless).?;
    const startup_test = try LockedExecutable.open(alloc, try stage.path("built/bin/" ++ comptime manifest.testCaseByName("startup").executable));
    defer startup_test.close();
    const worker_test = try LockedExecutable.open(alloc, try stage.path("built/bin/" ++ comptime manifest.testCaseByName("worker-lifecycle").executable));
    defer worker_test.close();
    const sandbox_harness = try LockedExecutable.open(alloc, try stage.path("built/bin/" ++ manifest.tools_cli_name));
    defer sandbox_harness.close();

    var host_unit_names = std.EnumArray(manifest.FreezeHostUnitId, []const []const u8).initFill(&.{});
    for (host_unit_suites) |suite| {
        host_unit_names.set(suite.id, try stage.testList(suite, host_unit_exes.get(suite.id).?));
    }
    const app_sha = files.hex(app.digest);

    comptime {
        if (manifest.sandbox_freeze_steps.len != 4 or
            !std.mem.eql(u8, manifest.sandbox_freeze_steps[0].name, "unit-app") or
            !std.mem.eql(u8, manifest.sandbox_freeze_steps[1].name, "unit-desktop-ui") or
            !std.mem.eql(u8, manifest.sandbox_freeze_steps[2].name, "startup") or
            !std.mem.eql(u8, manifest.sandbox_freeze_steps[3].name, "worker-lifecycle"))
        {
            @compileError("freeze.zig sealed sandbox runner order must match manifest.sandbox_freeze_steps");
        }
    }
    std.debug.print("配布候補の検査 Windows Sandbox{s}\n", .{if (prepare_only) " の準備" else ""});
    try sandbox.hostFreezeSealed(alloc, app, sandbox_harness, try stage.path("sandbox"), prepare_only, .{
        .runners = .{ app_tests, desktop_ui_tests, startup_test, worker_test },
        .pins = .{
            .harness_sha256 = files.hex(sandbox_harness.digest),
            .runners_sha256 = .{
                files.hex(app_tests.digest),
                files.hex(desktop_ui_tests.digest),
                files.hex(startup_test.digest),
                files.hex(worker_test.digest),
            },
        },
    });
    try app.verifyUnchangedOr(error.ExecutableChangedDuringTest);
    try app_tests.verifyUnchangedOr(error.ExecutableChangedDuringTest);
    try desktop_ui_tests.verifyUnchangedOr(error.ExecutableChangedDuringTest);
    try startup_test.verifyUnchangedOr(error.ExecutableChangedDuringTest);
    try worker_test.verifyUnchangedOr(error.ExecutableChangedDuringTest);
    try sandbox_harness.verifyUnchangedOr(error.ExecutableChangedDuringTest);
    if (prepare_only) {
        try release.requireSources(alloc, snapshot, source_manifest);
        try release.requireSources(alloc, project, source_manifest);
    }

    if (!prepare_only) {
        var app_names: []const []const u8 = &.{};
        var desktop_ui_names: []const []const u8 = &.{};
        inline for (manifest.sandbox_freeze_steps) |step| {
            const allow_stderr = step.details == null;
            const step_stderr = try stage.recordGuestStep(step.name, allow_stderr);
            if (std.mem.eql(u8, step.name, "unit-app")) {
                app_names = try reports.unitTestNamesWithPolicy(alloc, step_stderr, step.skip_policy);
            } else if (std.mem.eql(u8, step.name, "unit-desktop-ui")) {
                desktop_ui_names = try reports.unitTestNamesWithPolicy(alloc, step_stderr, step.skip_policy);
            } else if (step.details) |details_dir| {
                const report_bytes = try stage.read("sandbox/results/" ++ details_dir ++ "/result.json");
                if (std.mem.eql(u8, step.name, "startup")) {
                    try reports.validateStartupBytes(alloc, report_bytes, app_sha);
                    try stage.record("startup-report.json", report_bytes);
                } else if (std.mem.eql(u8, step.name, "worker-lifecycle")) {
                    try reports.validateWorkerLifecycle(alloc, report_bytes, app_sha, spec_constants.worker_acquisition_failure_count);
                    try stage.record("worker-lifecycle-report.json", report_bytes);
                }
            }
        }
        var test_list_out = std.Io.Writer.Allocating.init(alloc);
        var test_list_jw: std.json.Stringify = .{ .writer = &test_list_out.writer, .options = .{ .whitespace = .indent_2 } };
        try test_list_jw.beginObject();
        try test_list_jw.objectField("app");
        try test_list_jw.write(.{ .count = app_names.len, .names = app_names });
        try test_list_jw.objectField("desktop_ui");
        try test_list_jw.write(.{ .count = desktop_ui_names.len, .names = desktop_ui_names });
        for (host_unit_suites) |suite| {
            const names = host_unit_names.get(suite.id);
            try test_list_jw.objectField(@tagName(suite.id));
            try test_list_jw.write(.{ .count = names.len, .names = names });
        }
        try test_list_jw.objectField("startup");
        try test_list_jw.write(startup_trials);
        try test_list_jw.objectField("worker");
        try test_list_jw.write("worker-lifecycle");
        try test_list_jw.objectField("sandbox");
        try test_list_jw.write([_][]const u8{"--smoke"});
        try test_list_jw.endObject();
        const test_names = try test_list_out.toOwnedSlice();
        try files.writeNew(std.fs.cwd(), try stage.path("test-list.json"), test_names);
        try stage.record("test-list.json", test_names);
        var sandbox_results = try std.fs.cwd().openDir(try stage.path("sandbox/results"), .{ .no_follow = true });
        defer sandbox_results.close();
        const audio = try sandbox.verifyAudioMuted(alloc, sandbox_results);
        try stage.record("sandbox-audio.json", audio);
        const outcome = try stage.read("sandbox/results/result.json");
        try reports.validateSandbox(alloc, outcome, app_sha);
        try stage.record("sandbox-report.json", outcome);
        try stage.recordFile("sandbox-stdout.txt", "sandbox/results/stdout.txt");
        try stage.recordFile("sandbox-stderr.txt", "sandbox/results/stderr.txt");
        try stage.recordFile("sandbox-selection.json", "sandbox/input/selection.json");
        const launcher_data = try stage.read("sandbox/launcher.json");
        const launch = try std.json.parseFromSliceLeaky(struct { session_id: ?[]const u8 }, alloc, launcher_data, .{ .ignore_unknown_fields = true });
        const session_id = launch.session_id orelse return error.SandboxSessionOwnershipUnverified;
        try stage.record("sandbox-launcher.json", launcher_data);
        const cleanup = try stage.read("sandbox/session-cleanup.json");
        try stage.record("sandbox-cleanup.json", cleanup);
        try stage.recordFile("sandbox-config.wsb", "sandbox/tests.wsb");
        const lifecycle: sandbox.LifecycleEvidence = .{
            .request = try stage.read("sandbox/session-start/request.json"),
            .start = try stage.read("sandbox/session-start/stdout.txt"),
            .preflight = try stage.read("sandbox/session-preflight/stdout.txt"),
            .before_cleanup = try stage.read("sandbox/session-before-cleanup/stdout.txt"),
            .after_cleanup = try stage.read("sandbox/session-after-cleanup/stdout.txt"),
        };
        try sandbox.validateCleanupEvidence(alloc, session_id, cleanup, lifecycle);
        try stage.record("sandbox-session-request.json", lifecycle.request);
        try stage.record("sandbox-session-start.json", lifecycle.start);
        try stage.record("sandbox-session-preflight.json", lifecycle.preflight);
        try stage.record("sandbox-session-before-cleanup.json", lifecycle.before_cleanup);
        try stage.record("sandbox-session-after-cleanup.json", lifecycle.after_cleanup);
    }
    var receipt_out = std.Io.Writer.Allocating.init(alloc);
    var receipt_jw: std.json.Stringify = .{ .writer = &receipt_out.writer, .options = .{ .whitespace = .indent_2 } };
    try receipt_jw.beginObject();
    try receipt_jw.objectField("format");
    try receipt_jw.write(@as(u32, 1));
    try receipt_jw.objectField("checks");
    try receipt_jw.write(if (prepare_only) "SandboxPrepared" else "FrozenSourceAutomatedChecks");
    try receipt_jw.objectField("source_manifest_sha256");
    try receipt_jw.write(files.hex(files.digest(source_manifest)));
    try receipt_jw.objectField("candidate_executable_sha256");
    try receipt_jw.write(app_sha);
    try receipt_jw.objectField("zig_executable_sha256");
    try receipt_jw.write(files.hex(compiler.digest));
    try receipt_jw.objectField("zig_version");
    try receipt_jw.write(compiler_version);
    try receipt_jw.objectField("target");
    try receipt_jw.write("x86_64-windows-gnu");
    try receipt_jw.objectField("optimize");
    try receipt_jw.write("ReleaseSafe");
    try receipt_jw.objectField("app_test_executable_sha256");
    try receipt_jw.write(files.hex(app_tests.digest));
    try receipt_jw.objectField("desktop_ui_test_executable_sha256");
    try receipt_jw.write(files.hex(desktop_ui_tests.digest));
    for (host_unit_suites) |suite| {
        const field_name = try std.fmt.allocPrint(alloc, "{s}_test_executable_sha256", .{@tagName(suite.id)});
        try receipt_jw.objectField(field_name);
        try receipt_jw.write(files.hex(host_unit_exes.get(suite.id).?.digest));
    }
    try receipt_jw.objectField("startup_test_executable_sha256");
    try receipt_jw.write(files.hex(startup_test.digest));
    try receipt_jw.objectField("worker_test_executable_sha256");
    try receipt_jw.write(files.hex(worker_test.digest));
    try receipt_jw.objectField("sandbox_harness_executable_sha256");
    try receipt_jw.write(files.hex(sandbox_harness.digest));
    try receipt_jw.objectField("source_check_executable_sha256");
    try receipt_jw.write(files.hex(source_check_exe.digest));
    try receipt_jw.endObject();
    const receipt = try receipt_out.toOwnedSlice();
    try files.writeNew(std.fs.cwd(), try stage.path("freeze-run.json"), receipt);
    if (prepare_only) return allocator.dupe(u8, stage.root);

    try stage.record("freeze-run.json", receipt);
    try release.makeVerifiedCandidate(alloc, app.path, app.digest, snapshot_path, output_absolute, .{
        .source_manifest = source_manifest,
        .original_source = project,
        .files = stage.evidence.items,
        .clean_output = try stage.path("clean-extract"),
    });
    return allocator.dupe(u8, output_absolute);
}

test "Sandbox release evidence requires the exact executable and successful guest result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = files.hex(files.digest("candidate"));
    const data = try std.json.Stringify.valueAlloc(alloc, .{
        .passed = true,
        .result = process.Result{ .exit_code = 0, .timed_out = false, .stderr_bytes = 0, .elapsed_ms = 31 },
        .input_matches = true,
        .executable_sha256 = app,
        .failure = null,
    }, .{});
    try reports.validateSandbox(alloc, data, app);
    try std.testing.expectError(error.SandboxTestExecutableMismatch, reports.validateSandbox(alloc, data, files.hex(files.digest("different app"))));
    const incomplete = try std.json.Stringify.valueAlloc(alloc, .{
        .passed = true,
        .result = null,
        .input_matches = true,
        .executable_sha256 = app,
        .failure = null,
    }, .{});
    try std.testing.expectError(error.SandboxTestsIncomplete, reports.validateSandbox(alloc, incomplete, app));
}

test "worker lifecycle release evidence requires every acquisition failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = files.hex(files.digest("candidate"));
    const required = spec_constants.worker_acquisition_failure_count;
    var report: WorkerLifecycleReport = .{
        .passed = true,
        .executable_sha256 = app,
        .executable_sha256_after = app,
        .first_worker_pid = 100,
        .replacement_worker_pid = 200,
        .oversized_request_cause = "InvalidWorkerRequestSize",
        .timeout_cause = "WorkerTimeout",
        .in_flight_cause = "WorkerDisconnected",
        .recovery_sequence = 3,
        .acquisition_failures_checked = required - 1,
        .registration_rejected_without_publication = true,
        .registration_recovered_on_same_process = true,
        .registration_reapplied_after_restart = true,
        .no_data_directory = true,
    };
    const incomplete = try std.json.Stringify.valueAlloc(alloc, report, .{});
    try std.testing.expectError(error.WorkerLifecycleEvidenceMismatch, reports.validateWorkerLifecycle(alloc, incomplete, app, required));
    report.acquisition_failures_checked = required;
    const complete = try std.json.Stringify.valueAlloc(alloc, report, .{});
    try reports.validateWorkerLifecycle(alloc, complete, app, required);
    report.replacement_worker_pid = report.first_worker_pid;
    try std.testing.expectError(error.WorkerLifecycleEvidenceMismatch, reports.validateWorkerLifecycle(alloc, try std.json.Stringify.valueAlloc(alloc, report, .{}), app, required));
    report.replacement_worker_pid = 200;
    report.failure = "UnexpectedFailure";
    try std.testing.expectError(error.WorkerLifecycleEvidenceMismatch, reports.validateWorkerLifecycle(alloc, try std.json.Stringify.valueAlloc(alloc, report, .{}), app, required));
}

test "startup release evidence requires unchanged databases and every expected trial" {
    const app = files.hex(files.digest("candidate"));
    const db_sha = files.hex(files.digest("settings"));
    var trials: [startup_trials.len]StartupReport.Trial = undefined;
    for (&trials, startup_trials, 1..) |*trial, expected, index| trial.* = .{
        .name = expected.name,
        .folder = expected.folder,
        .pid = @intCast(index),
        .exit_code = expected.exit_code,
        .timed_out = false,
        .ready_ms = if (expected.must_be_ready) 20 else null,
        .cleanup_error = null,
    };
    var report = StartupReport{
        .passed = true,
        .failure = null,
        .executable_sha256 = &app,
        .database_a_sha256_before = &db_sha,
        .database_a_sha256_after = &db_sha,
        .database_b_sha256_before = &db_sha,
        .database_b_sha256_after = &db_sha,
        .invalid_database_sha256_before = &db_sha,
        .invalid_database_sha256_after = &db_sha,
        .invalid_arguments_leave_no_data = true,
        .worker_leaves_no_data = true,
        .same_folder_recalled_existing_palette = true,
        .rejected_launches_preserved_resident = true,
        .alternate_folder_startup_after_exit = true,
        .explicit_restart_replaced_resident = true,
        .concurrent_launch_kept_one_resident = true,
        .trials = &trials,
    };
    try reports.validateStartup(report, app);
    try std.testing.expectError(error.StartupTestExecutableMismatch, reports.validateStartup(report, db_sha));
    report.database_b_sha256_after = &app;
    try std.testing.expectError(error.StartupTestsIncomplete, reports.validateStartup(report, app));
    report.database_b_sha256_after = &db_sha;
    trials[4].ready_ms = null;
    try std.testing.expectError(error.StartupTestsIncomplete, reports.validateStartup(report, app));
    report.trials = report.trials[0 .. trials.len - 1];
    try std.testing.expectError(error.StartupTestsIncomplete, reports.validateStartup(report, app));
}
