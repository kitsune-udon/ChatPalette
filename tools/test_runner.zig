const std = @import("std");
const files = @import("files.zig");
const process = @import("process.zig");
const reports = @import("reports.zig");
const spec_constants = @import("spec_constants");

const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");
const Session = manifest.Session;
const Case = manifest.TestCase;
const cases = manifest.test_cases;
const source_gate_name = "source-check";
const evidence_limit = 4 * 1024 * 1024;

fn match(args: []const []const u8, default_session: ?Session) ![cases.len]bool {
    return parseSelection(args, default_session, null, null);
}

fn parseSelection(args: []const []const u8, default_session: ?Session, browser_exe: ?*?[]const u8, skip_source_check: ?*bool) ![cases.len]bool {
    var requested = @as([cases.len]bool, @splat(false));
    var named = false;
    var session: ?Session = null;
    var index: usize = 0;
    while (index < args.len) {
        const flag = args[index];
        if (std.mem.eql(u8, flag, "--skip-source-check")) {
            const target = skip_source_check orelse return error.InvalidTestSelection;
            if (target.*) return error.InvalidTestSelection;
            target.* = true;
            index += 1;
            continue;
        }
        if (index + 1 >= args.len) return error.InvalidTestSelection;
        const value = args[index + 1];
        index += 2;
        if (std.mem.eql(u8, flag, "--session")) {
            if (session != null) return error.InvalidTestSelection;
            session = std.meta.stringToEnum(Session, value) orelse return error.InvalidTestSession;
        } else if (std.mem.eql(u8, flag, "--name")) {
            const selected = manifest.testCaseIndex(value) orelse return error.UnknownTestName;
            requested[selected] = true;
            named = true;
        } else if (std.mem.eql(u8, flag, "--browser-exe")) {
            const path = browser_exe orelse return error.InvalidTestSelection;
            if (path.* != null or value.len == 0) return error.InvalidTestSelection;
            path.* = value;
        } else {
            return error.InvalidTestSelection;
        }
    }
    const effective_session = session orelse default_session;
    var selected = @as([cases.len]bool, @splat(false));
    for (cases, requested, &selected) |entry, explicit, *include| {
        const belongs = effective_session == null or effective_session == entry.session;
        if (explicit and !belongs)
            return if (session == null) error.DesktopSessionRequired else error.TestOutsideSelectedSession;
        include.* = belongs and (!named or explicit);
    }
    return selected;
}

pub fn list(alloc: Allocator, args: []const []const u8) ![]u8 {
    const selected = try match(args, null);
    var out = std.Io.Writer.Allocating.init(alloc);
    errdefer out.deinit();
    for (cases, selected) |entry, include| {
        if (include) try out.writer.print("{s}\n", .{entry.name});
    }
    return out.toOwnedSlice();
}

const Image = files.SealedFile;

const Group = struct {
    name: []const u8,
    session: ?Session,
    passed: bool = false,
    executable_sha256: files.HexDigest,
    result: ?process.Result = null,
    failure: ?[]const u8 = null,
    child_cleanup_failure: ?[]const u8 = null,
    work_cleanup_failure: ?[]const u8 = null,
    unit_names: ?[]const []const u8 = null,
};

fn observeFailure(observed: process.Observation) ?anyerror {
    if (observed.failure) |failure| return failure;
    const result = observed.result.?;
    if (result.timed_out) return error.TestDeadlineExpired;
    if (result.exit_code != 0) return error.TestExitedUnsuccessfully;
    return null;
}

fn collectObservation(alloc: Allocator, group_dir: std.fs.Dir, absolute_work: []const u8, subdir: []const u8, out_name: []const u8) ![]u8 {
    const path = try std.fs.path.join(alloc, &.{ absolute_work, subdir, "result.json" });
    const data = try std.fs.cwd().readFileAlloc(alloc, path, evidence_limit);
    try files.writeNew(group_dir, out_name, data);
    return data;
}

fn checkOutcome(
    alloc: Allocator,
    group_dir: std.fs.Dir,
    work: []const u8,
    entry: Case,
    application: ?Image,
    report: *Group,
) !void {
    switch (entry.kind) {
        .unit => {
            const log = try group_dir.readFileAlloc(alloc, "stderr.txt", evidence_limit);
            report.unit_names = try reports.unitTestNamesWithPolicy(alloc, log, entry.skip_policy);
            return;
        },
        .browser => {
            const data = try collectObservation(alloc, group_dir, work, entry.kind.observationSubdir().?, entry.kind.observationReportName().?);
            try reports.validateBrowserReport(alloc, data, files.hex(application.?.digest));
        },
        .ime => {
            const data = try collectObservation(alloc, group_dir, work, entry.kind.observationSubdir().?, entry.kind.observationReportName().?);
            try reports.validateImeReport(alloc, data);
        },
        .startup => {
            const data = try collectObservation(alloc, group_dir, work, entry.kind.observationSubdir().?, entry.kind.observationReportName().?);
            reports.validateStartupBytes(alloc, data, files.hex(application.?.digest)) catch return error.StartupEvidenceMismatch;
        },
        .transfer => {
            const data = try collectObservation(alloc, group_dir, work, entry.kind.observationSubdir().?, entry.kind.observationReportName().?);
            try reports.validateTransferReport(alloc, data, files.hex(application.?.digest));
        },
        .worker_lifecycle => {
            const data = try collectObservation(alloc, group_dir, work, entry.kind.observationSubdir().?, entry.kind.observationReportName().?);
            try reports.validateWorkerLifecycle(alloc, data, files.hex(application.?.digest), spec_constants.worker_acquisition_failure_count);
        },
    }
    if (report.result.?.stderr_bytes != 0) return error.UnexpectedTestStderr;
}

fn runSourceGate(alloc: Allocator, output: []const u8, project: []const u8, bin: []const u8) !Group {
    const path = try std.fs.path.join(alloc, &.{ output, source_gate_name });
    try std.fs.cwd().makeDir(path);
    var group_dir = try std.fs.cwd().openDir(path, .{ .no_follow = true });
    defer group_dir.close();
    const exe_name = manifest.standaloneToolExe("chatpalette-source-check");
    const bin_tool = try std.fs.path.join(alloc, &.{ bin, exe_name });
    const tool_path = if (std.fs.cwd().access(bin_tool, .{})) |_|
        bin_tool
    else |_| blk: {
        const self_dir = std.fs.path.dirname(try std.fs.selfExePathAlloc(alloc)) orelse bin;
        break :blk try std.fs.path.join(alloc, &.{ self_dir, exe_name });
    };
    const tool = try Image.open(alloc, tool_path);
    defer tool.close();
    const observed = process.observe(alloc, &.{ tool.path, project }, project, group_dir, 60_000);
    var report = Group{
        .name = source_gate_name,
        .session = null,
        .executable_sha256 = files.hex(tool.digest),
        .result = observed.result,
        .failure = if (observeFailure(observed)) |failure| @errorName(failure) else null,
        .child_cleanup_failure = if (observed.cleanup_failure) |failure| @errorName(failure) else null,
    };
    if (report.failure == null and report.result.?.stderr_bytes != 0) report.failure = @errorName(error.UnexpectedTestStderr);
    if (report.failure == null) tool.verifyUnchangedOr(error.TestImageChanged) catch |err| {
        report.failure = @errorName(err);
    };
    report.failure = report.failure orelse report.child_cleanup_failure;
    report.passed = report.failure == null;
    try process.saveResult(alloc, path, report);
    return report;
}

fn runOne(alloc: Allocator, output: []const u8, entry: Case, image: Image, application: ?Image, browser_exe: ?[]const u8) !Group {
    const path = try std.fs.path.join(alloc, &.{ output, entry.name });
    try std.fs.cwd().makeDir(path);
    var group_dir = try std.fs.cwd().openDir(path, .{ .no_follow = true });
    defer group_dir.close();
    try group_dir.makeDir("work");
    const work = try std.fs.path.join(alloc, &.{ path, "work" });

    const argv: []const []const u8 = switch (entry.kind) {
        .unit => &.{image.path},
        .browser => args: {
            const observations = try std.fs.path.join(alloc, &.{ work, entry.kind.observationSubdir().? });
            break :args if (browser_exe) |executable| try alloc.dupe([]const u8, &.{ image.path, application.?.path, observations, executable }) else try alloc.dupe([]const u8, &.{ image.path, application.?.path, observations });
        },
        .ime => &.{ image.path, try std.fs.path.join(alloc, &.{ work, entry.kind.observationSubdir().? }) },
        .startup, .transfer, .worker_lifecycle => &.{ image.path, application.?.path, try std.fs.path.join(alloc, &.{ work, entry.kind.observationSubdir().? }) },
    };
    const env_buf = [_]process.EnvOverride{.{ .key = "CHATPALETTE_TEST_SESSION", .value = entry.session_env orelse "" }};
    const env_overrides: []const process.EnvOverride = if (entry.session_env != null) &env_buf else &.{};
    const observed = process.observeWithEnv(alloc, argv, work, group_dir, entry.timeout_ms, env_overrides);
    var report = Group{
        .name = entry.name,
        .session = entry.session,
        .executable_sha256 = files.hex(image.digest),
        .result = observed.result,
        .failure = if (observeFailure(observed)) |failure| @errorName(failure) else null,
        .child_cleanup_failure = if (observed.cleanup_failure) |failure| @errorName(failure) else null,
    };
    if (report.failure == null) checkOutcome(alloc, group_dir, work, entry, application, &report) catch |failure| {
        report.failure = @errorName(failure);
    };
    if (report.failure == null) image.verifyUnchangedOr(error.TestImageChanged) catch |failure| {
        report.failure = @errorName(failure);
    };
    if (report.failure == null and entry.kind.usesApplication()) {
        application.?.verifyUnchangedOr(error.TestImageChanged) catch |failure| {
            report.failure = @errorName(failure);
        };
    }
    if (report.failure == null and report.child_cleanup_failure == null) group_dir.deleteTree("work") catch |failure| {
        report.work_cleanup_failure = @errorName(failure);
    };
    report.failure = report.failure orelse report.child_cleanup_failure orelse report.work_cleanup_failure;
    report.passed = report.failure == null;
    try process.saveResult(alloc, path, report);
    return report;
}

fn copyLog(dir: std.fs.Dir, name: []const u8, destination: std.fs.File) !void {
    const source = dir.openFile(name, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer source.close();
    var buffer: [8192]u8 = undefined;
    while (true) {
        const count = try source.read(&buffer);
        if (count == 0) break;
        try destination.writeAll(buffer[0..count]);
    }
}

fn replayFailure(alloc: Allocator, output: []const u8, name: []const u8, timeout_ms: u32, report: Group) !void {
    const path = try std.fs.path.join(alloc, &.{ output, name });
    var dir = try std.fs.cwd().openDir(path, .{ .no_follow = true });
    defer dir.close();
    copyLog(dir, "stdout.txt", std.fs.File.stdout()) catch |err| {
        std.debug.print("{s}: stdout replay failed ({s})\n", .{ name, @errorName(err) });
    };
    copyLog(dir, "stderr.txt", std.fs.File.stderr()) catch |err| {
        std.debug.print("{s}: stderr replay failed ({s})\n", .{ name, @errorName(err) });
    };
    if (timeout_ms == 0) {
        std.debug.print("\n{s}: {s}\n", .{ name, report.failure.? });
    } else {
        std.debug.print("\n{s}: {s} (deadline {d} ms)\n", .{ name, report.failure.?, timeout_ms });
    }
    if (report.child_cleanup_failure) |failure|
        std.debug.print("{s}: child cleanup failed ({s})\n", .{ name, failure });
    if (report.work_cleanup_failure) |failure|
        std.debug.print("{s}: work directory cleanup failed ({s})\n", .{ name, failure });
}

pub fn run(allocator: Allocator, project_path: []const u8, bin_path: []const u8, output_path: []const u8, args: []const []const u8) !bool {
    var browser_argument: ?[]const u8 = null;
    var skip_source_check = false;
    const selected = try parseSelection(args, .headless, &browser_argument, &skip_source_check);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cwd = std.fs.cwd();
    const browser_exe = if (browser_argument) |path| resolved: {
        if (!selected[manifest.testCaseIndex("browser-fixture").?]) return error.InvalidTestSelection;
        const absolute = try cwd.realpathAlloc(alloc, path);
        _ = try @import("fixture_browser.zig").Browser.fromPath(absolute);
        break :resolved absolute;
    } else null;
    const project = try cwd.realpathAlloc(alloc, project_path);
    const bin = try cwd.realpathAlloc(alloc, bin_path);
    var images: [cases.len]?Image = @splat(null);
    defer for (images) |image| if (image) |loaded| loaded.close();
    var application: ?Image = null;
    defer if (application) |image| image.close();
    var names: std.ArrayList([]const u8) = .empty;
    for (cases, selected, &images) |entry, include, *image| {
        if (!include) continue;
        image.* = try Image.open(alloc, try std.fs.path.join(alloc, &.{ bin, entry.executable }));
        if (application == null and entry.kind.usesApplication())
            application = try Image.open(alloc, try std.fs.path.join(alloc, &.{ bin, manifest.app_name }));
        try names.append(alloc, entry.name);
    }

    const prepared = try files.prepareNewOutputPath(alloc, output_path);
    try cwd.makeDir(prepared.absolute);
    const output = try cwd.realpathAlloc(alloc, prepared.absolute);
    var results: std.ArrayList(Group) = .empty;
    var failed: ?struct { name: []const u8, timeout_ms: u32 } = null;
    if (!skip_source_check) {
        const gate = try runSourceGate(alloc, output, project, bin);
        try results.append(alloc, gate);
        if (!gate.passed) failed = .{ .name = source_gate_name, .timeout_ms = 0 };
    }
    for (cases, images) |entry, image| {
        if (failed != null) break;
        const image_to_run = image orelse continue;
        const group = try runOne(alloc, output, entry, image_to_run, application, browser_exe);
        try results.append(alloc, group);
        if (!group.passed) failed = .{ .name = entry.name, .timeout_ms = entry.timeout_ms };
    }
    try process.saveResult(alloc, output, .{
        .passed = failed == null,
        .coverage = "RegisteredNativeCases",
        .selected = names.items,
        .attempted = results.items,
    });
    if (failed) |entry| replayFailure(alloc, output, entry.name, entry.timeout_ms, results.items[results.items.len - 1]) catch |err| {
        std.debug.print("{s}: log replay failed ({s})\n", .{ entry.name, @errorName(err) });
    };
    return failed == null;
}

test "test inventory validates names and sessions and deduplicates in inventory order" {
    const allocator = std.testing.allocator;
    const named = try list(allocator, &.{ "--name", "tools-unit", "--name", "app-unit", "--name", "tools-unit" });
    defer allocator.free(named);
    try std.testing.expectEqualStrings("app-unit\ntools-unit\n", named);
    const desktop = try list(allocator, &.{ "--session", "desktop" });
    defer allocator.free(desktop);
    try std.testing.expectEqualStrings("app-desktop-unit\nbrowser-fixture\ndesktop-ui-unit\nime-input\nstartup\ntransfer\n", desktop);
    try std.testing.expectEqual(try match(&.{ "--name", "browser-fixture" }, null), try match(&.{ "--name", "brave-fixture" }, null));
    var browser_exe: ?[]const u8 = null;
    var skip_source = false;
    const explicit = try parseSelection(&.{ "--name", "browser-fixture", "--session", "desktop", "--browser-exe", "msedge.exe", "--skip-source-check" }, .headless, &browser_exe, &skip_source);
    try std.testing.expect(explicit[manifest.testCaseIndex("browser-fixture").?]);
    try std.testing.expect(skip_source);
    try std.testing.expectEqualStrings("msedge.exe", browser_exe.?);
    try std.testing.expectError(error.UnknownTestName, list(allocator, &.{ "--name", "not-a-test" }));
    try std.testing.expectError(error.TestOutsideSelectedSession, list(allocator, &.{ "--name", "startup", "--session", "headless" }));
    try std.testing.expectError(error.InvalidTestSelection, list(allocator, &.{ "--session", "headless", "--session", "desktop" }));
}

test "test runs default to headless and desktop cases require explicit selection" {
    const selected = try match(&.{}, .headless);
    for (cases, selected) |entry, include| {
        try std.testing.expectEqual(entry.session == .headless, include);
        if (entry.session == .desktop)
            try std.testing.expectError(error.DesktopSessionRequired, match(&.{ "--name", entry.name }, .headless));
    }
    try std.testing.expectEqual(
        try match(&.{ "--name", "browser-fixture" }, null),
        try match(&.{ "--name", "browser-fixture", "--session", "desktop" }, .headless),
    );
}

test "browser evidence requires distinct passed cases including reaction timing" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const hash = files.hex(files.digest("candidate"));
    var browser_cases: [reports.browser_case_count]reports.BrowserCaseResult = undefined;
    for (&browser_cases, 0..) |*entry, i| entry.* = .{ .name = try std.fmt.allocPrint(alloc, "case {d}", .{i}), .passed = true };
    const report = .{
        .passed = true,
        .sha256 = &hash,
        .browser_exit = @as(u32, 0),
        .second_browser_exit = @as(u32, 0),
        .app_exit = @as(u32, 0),
        .restarted_app_exit = @as(u32, 0),
        .previous_worker_exit = @as(u32, 1),
        .run = &browser_cases,
    };
    var data = try std.json.Stringify.valueAlloc(alloc, report, .{});
    try testing.expectError(error.BrowserFixtureEvidenceMismatch, reports.validateBrowserReport(alloc, data, hash));
    browser_cases[0].name = reports.reaction_timing_case_name;
    data = try std.json.Stringify.valueAlloc(alloc, report, .{});
    try reports.validateBrowserReport(alloc, data, hash);
    browser_cases[1].name = reports.reaction_timing_case_name;
    data = try std.json.Stringify.valueAlloc(alloc, report, .{});
    try testing.expectError(error.BrowserFixtureEvidenceMismatch, reports.validateBrowserReport(alloc, data, hash));
}

test "a child cleanup failure does not displace a timeout or test exit" {
    var observed: process.Observation = .{
        .result = .{ .exit_code = 124, .timed_out = true, .elapsed_ms = 11, .stderr_bytes = 15 },
        .cleanup_failure = error.CouldNotTerminateTestJob,
    };
    try std.testing.expectEqual(error.TestDeadlineExpired, observeFailure(observed).?);
    observed.result.?.timed_out = false;
    observed.result.?.exit_code = 17;
    try std.testing.expectEqual(error.TestExitedUnsuccessfully, observeFailure(observed).?);
    try std.testing.expectEqual(error.CouldNotTerminateTestJob, observed.cleanup_failure.?);
    observed.failure = error.WaitFailed;
    try std.testing.expectEqual(error.WaitFailed, observeFailure(observed).?);
}

test "TransferChecks.allPassed requires app_process and all required digests and flags" {
    const hash = files.hex(files.digest("candidate"));
    const other = files.hex(files.digest("other"));
    const ok_proc: process.Result = .{ .exit_code = 0, .timed_out = false, .stderr_bytes = 0, .elapsed_ms = 12 };
    var checks = reports.TransferChecks.testFixture(hash);
    try std.testing.expect(checks.allPassed(hash));
    try std.testing.expect(!checks.allPassed(other));
    checks.process.app_process = null;
    try std.testing.expect(!checks.allPassed(hash));
    checks.process.app_process = .{ .exit_code = 1, .timed_out = false, .stderr_bytes = 0, .elapsed_ms = 12 };
    try std.testing.expect(!checks.allPassed(hash));
    checks.process.app_process = ok_proc;
    checks.transfer.db_after_cancel = other;
    try std.testing.expect(!checks.allPassed(hash));
}

test "validateImeReport requires full Microsoft IME open/close, exact text, zero Enter events, and clean restoration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const state_open: reports.ImeState = .{ .foreground = 1, .focus = 2, .layout = 3, .microsoft_ime = true, .open = true };
    const state_closed: reports.ImeState = .{ .foreground = 1, .focus = 2, .layout = 3, .microsoft_ime = true, .open = false };
    var report: reports.ImeReport = .{
        .passed = true,
        .probe = false,
        .opened = state_open,
        .after_insert = state_closed,
        .expected_text = "弾幕テスト",
        .actual_text = "弾幕テスト",
        .restored_open = true,
        .restored_profile = true,
        .restored_original_open = true,
    };
    const valid = try std.json.Stringify.valueAlloc(alloc, report, .{});
    try reports.validateImeReport(alloc, valid);

    report.probe = true;
    try std.testing.expectError(error.ImeEvidenceMismatch, reports.validateImeReport(alloc, try std.json.Stringify.valueAlloc(alloc, report, .{})));
    report.probe = false;
    report.counts.enter_down = 1;
    try std.testing.expectError(error.ImeEvidenceMismatch, reports.validateImeReport(alloc, try std.json.Stringify.valueAlloc(alloc, report, .{})));
    report.counts.enter_down = 0;
    report.actual_text = "別テキスト";
    try std.testing.expectError(error.ImeEvidenceMismatch, reports.validateImeReport(alloc, try std.json.Stringify.valueAlloc(alloc, report, .{})));
    report.actual_text = "弾幕テスト";
    report.after_insert = state_open;
    try std.testing.expectError(error.ImeEvidenceMismatch, reports.validateImeReport(alloc, try std.json.Stringify.valueAlloc(alloc, report, .{})));
}

test "UpgradeRollbackReport.allPassed verifies pinned archives, DB transition, and all 4 ordered trials" {
    const base_zip = files.hex(files.digest("baseline.zip"));
    const cand_zip = files.hex(files.digest("candidate.zip"));
    const base_exe = files.hex(files.digest("baseline.exe"));
    const cand_exe = files.hex(files.digest("candidate.exe"));
    const base_db = files.hex(files.digest("db-v1"));
    const updated_db = files.hex(files.digest("db-v2"));
    const ok_res: process.Result = .{ .exit_code = 0, .timed_out = false, .stderr_bytes = 0, .elapsed_ms = 5 };
    var trials = [_]reports.UpgradeRollbackTrial{
        .{ .phase = .baseline_registration, .result = ok_res },
        .{ .phase = .candidate_save, .result = ok_res },
        .{ .phase = .candidate_restart, .result = ok_res },
        .{ .phase = .restored_baseline_start, .result = ok_res },
    };
    var report: reports.UpgradeRollbackReport = .{
        .passed = true,
        .phase = .complete,
        .baseline = .{ .expected_sha256 = base_zip, .sha256 = base_zip, .executable_sha256 = base_exe },
        .candidate = .{ .expected_sha256 = cand_zip, .sha256 = cand_zip, .executable_sha256 = cand_exe },
        .trials = &trials,
        .baseline_database_sha256 = base_db,
        .updated_database_sha256 = updated_db,
        .restored_database_sha256 = base_db,
        .original_and_backup_preserved = true,
        .updated_data_preserved = true,
    };
    try std.testing.expect(report.allPassed(base_zip, cand_zip));
    try std.testing.expect(!report.allPassed(cand_zip, cand_zip));

    report.restored_database_sha256 = updated_db;
    try std.testing.expect(!report.allPassed(base_zip, cand_zip));
    report.restored_database_sha256 = base_db;
    report.updated_database_sha256 = base_db;
    try std.testing.expect(!report.allPassed(base_zip, cand_zip));
    report.updated_database_sha256 = updated_db;

    trials[2].result.exit_code = 1;
    try std.testing.expect(!report.allPassed(base_zip, cand_zip));
    trials[2].result.exit_code = 0;
    report.trials = trials[0..3];
    try std.testing.expect(!report.allPassed(base_zip, cand_zip));
}
