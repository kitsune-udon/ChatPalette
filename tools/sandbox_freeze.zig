const std = @import("std");
const files = @import("files.zig");
const process = @import("process.zig");
const manifest = @import("manifest.zig");
const sandbox_common = @import("sandbox_common.zig");

pub const steps = manifest.sandbox_freeze_steps;
pub const timeout_ms = manifest.sandbox_freeze_timeout_ms;

pub const Pins = struct {
    harness_sha256: files.HexDigest,
    runners_sha256: [steps.len]files.HexDigest,
};

pub const SealedInputs = struct {
    runners: [steps.len]files.SealedFile,
    pins: Pins,
};

pub fn verify(dir: std.fs.Dir, name: []const u8, expected: files.HexDigest) !void {
    const actual = files.hex(try files.readDigest(dir, name));
    if (!std.mem.eql(u8, &actual, &expected)) return error.SandboxFreezeInputChanged;
}

pub fn stageSealed(
    alloc: std.mem.Allocator,
    input: std.fs.Dir,
    input_path: []const u8,
    sources: SealedInputs,
) ![steps.len]files.SealedFile {
    var mounted: [steps.len]?files.SealedFile = @splat(null);
    errdefer for (mounted) |item| {
        if (item) |sealed| sealed.close();
    };
    for (steps, sources.runners, sources.pins.runners_sha256, &mounted) |step, sealed, sha, *slot| {
        if (!std.mem.eql(u8, &files.hex(sealed.digest), &sha)) return error.SandboxFreezeInputChanged;
        slot.* = sealed.copyVerifiedSealed(alloc, input, input_path, step.image) catch |err|
            return if (err == error.CopiedFileDigestMismatch) error.SandboxFreezeInputChanged else err;
    }
    var result: [steps.len]files.SealedFile = undefined;
    for (&result, mounted) |*dst, item| dst.* = item.?;
    return result;
}

// The startup harness launches executable copies beside its synthetic databases. Run it on
// the guest filesystem, then retain its complete output including individual trial logs.
fn preserveDetails(work: std.fs.Dir, output: std.fs.Dir, name: []const u8) !void {
    var source = try work.openDir(name, .{ .iterate = true, .no_follow = true });
    defer source.close();
    try output.makeDir(name);
    var dest = try output.openDir(name, .{ .no_follow = true });
    defer dest.close();
    files.copyTree(source, dest, {}, null) catch |err|
        return if (err == error.UnexpectedTreeEntry) error.UnexpectedFreezeEvidenceEntry else err;
}

pub fn run(
    alloc: std.mem.Allocator,
    input: std.fs.Dir,
    work: std.fs.Dir,
    work_path: []const u8,
    output: std.fs.Dir,
    output_path: []const u8,
    app: []const u8,
    expected: Pins,
) !void {
    const harness = try files.SealedFile.open(alloc, try std.fs.selfExePathAlloc(alloc));
    defer harness.close();
    if (!std.mem.eql(u8, &files.hex(harness.digest), &expected.harness_sha256)) return error.SandboxFreezeInputChanged;
    var locks: [steps.len]?files.SealedFile = @splat(null);
    defer for (locks) |lock| {
        if (lock) |sealed| sealed.close();
    };
    const input_path = try input.realpathAlloc(alloc, ".");
    for (steps, expected.runners_sha256, &locks) |step, sha, *lock| {
        const src_sealed = try files.SealedFile.open(alloc, try std.fs.path.join(alloc, &.{ input_path, step.image }));
        defer src_sealed.close();
        if (!std.mem.eql(u8, &files.hex(src_sealed.digest), &sha)) return error.SandboxFreezeInputChanged;
        lock.* = src_sealed.copyVerifiedSealed(alloc, work, work_path, step.image) catch |err|
            return if (err == error.CopiedFileDigestMismatch) error.SandboxFreezeInputChanged else err;
    }

    var startup = try std.time.Timer.start();
    _ = sandbox_common.waitGuestStartup(&startup, sandbox_common.guest_startup_ms);

    for (steps, locks) |step, lock| {
        const sealed = lock.?;
        try output.makeDir(step.name);
        var logs = try output.openDir(step.name, .{ .no_follow = true });
        defer logs.close();
        const logs_path = try std.fs.path.join(alloc, &.{ output_path, step.name });
        const argv: []const []const u8 = if (step.details) |dir|
            &.{ sealed.path, app, try std.fs.path.join(alloc, &.{ work_path, dir }) }
        else
            &.{sealed.path};
        const env_buf = [_]process.EnvOverride{.{ .key = "CHATPALETTE_TEST_SESSION", .value = step.session_env orelse "" }};
        const env_overrides: []const process.EnvOverride = if (step.session_env != null) &env_buf else &.{};
        const observation = process.observeWithEnv(alloc, argv, work_path, logs, step.timeout_ms, env_overrides);
        if (observation.result) |result| try process.saveResult(alloc, logs_path, result);
        const copy_failure: ?anyerror = if (step.details) |name| retained: {
            preserveDetails(work, output, name) catch |err| break :retained err;
            break :retained null;
        } else null;
        if (observation.failure != null or observation.cleanup_failure != null or copy_failure != null) {
            const detail = try std.json.Stringify.valueAlloc(alloc, .{
                .failure = if (observation.failure) |err| @errorName(err) else null,
                .cleanup_failure = if (observation.cleanup_failure) |err| @errorName(err) else null,
                .copy_failure = if (copy_failure) |err| @errorName(err) else null,
            }, .{});
            try files.writeNew(logs, "failure.json", detail);
        }
        if (observation.failure) |failure| return failure;
        if (observation.cleanup_failure) |failure| return failure;
        const result = observation.result orelse return error.FreezeTestResultMissing;
        if (result.timed_out or result.exit_code != 0) return error.FreezeTestCommandFailed;
        // Zig's native unit runner writes its test names and summary to stderr.
        if (step.details != null and result.stderr_bytes != 0) return error.UnexpectedTestStderr;
        if (copy_failure) |failure| return failure;
        try sandbox_common.verifySealedSlice(&.{sealed}, error.SandboxFreezeInputChanged);
    }
    try sandbox_common.verifySealedSlice(&.{harness}, error.SandboxFreezeInputChanged);
}

test "sandbox_freeze verifies digests, rejects tampered sealed inputs, and preserves detail trees" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try files.writeNew(tmp.dir, "probe.bin", "freeze-bytes");
    const good_hex = files.hex(files.digest("freeze-bytes"));
    const bad_hex = files.hex(files.digest("other-bytes"));
    try verify(tmp.dir, "probe.bin", good_hex);
    try t.expectError(error.SandboxFreezeInputChanged, verify(tmp.dir, "probe.bin", bad_hex));

    // stageSealed rejects mismatched pinned SHA before copying.
    const root = try tmp.dir.realpathAlloc(alloc, ".");
    const probe_path = try std.fs.path.join(alloc, &.{ root, "probe.bin" });
    var runners: [steps.len]files.SealedFile = undefined;
    var opened: usize = 0;
    defer for (runners[0..opened]) |r| r.close();
    for (&runners) |*slot| {
        slot.* = try files.SealedFile.open(alloc, probe_path);
        opened += 1;
    }
    var bad_pins: Pins = .{
        .harness_sha256 = good_hex,
        .runners_sha256 = @splat(good_hex),
    };
    bad_pins.runners_sha256[0] = bad_hex;
    try tmp.dir.makeDir("staged");
    var staged_dir = try tmp.dir.openDir("staged", .{ .no_follow = true });
    defer staged_dir.close();
    const staged_path = try std.fs.path.join(alloc, &.{ root, "staged" });
    try t.expectError(error.SandboxFreezeInputChanged, stageSealed(alloc, staged_dir, staged_path, .{
        .runners = runners,
        .pins = bad_pins,
    }));

    // preserveDetails copies nested detail directory tree into output.
    try tmp.dir.makePath("work/startup-result/sub");
    try files.writeNew(tmp.dir, "work/startup-result/sub/trial.json", "{\"ok\":true}");
    var work_dir = try tmp.dir.openDir("work", .{ .no_follow = true });
    defer work_dir.close();
    try tmp.dir.makeDir("out");
    var out_dir = try tmp.dir.openDir("out", .{ .no_follow = true });
    defer out_dir.close();
    try preserveDetails(work_dir, out_dir, "startup-result");
    const copied = try out_dir.readFileAlloc(alloc, "startup-result/sub/trial.json", 1024);
    try t.expectEqualStrings("{\"ok\":true}", copied);
}
