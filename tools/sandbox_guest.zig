//! Windows Sandbox guest Core Audio mute, startup settle, 9P single-pass staging, and evidence helpers.
const std = @import("std");
const abi = @import("win_abi_core");
const tools_abi = abi.tools;
const files = @import("files.zig");
const process = @import("process.zig");

const win = std.os.windows;

pub const input_guest = "C:\\ChatPaletteInput";
pub const output_guest = "C:\\ChatPaletteEvidence";
pub const browser_guest = "C:\\ChatPaletteBrowser";
pub const tool_name = "ChatPaletteTools.exe";
pub const job_manifest_name = "job-manifest.json";

// Sandbox logon tasks (notably `rgnupdt.exe` ~12-15s after Explorer starts) can steal foreground.
// Wait for Explorer (`Shell_TrayWnd`) with its own 30 s budget (`waitGuestShell`), then for GUI
// browser runs (`waitGuestDesktopReady`) anchor the 16 s settle window to `Shell_TrayWnd` appearance
// with 50 ms foreground polling and a 3 s post-change cooldown under an independent 25 s cap.
pub const guest_shell_wait_ms: u64 = 30_000;
pub const guest_settle_ms: u64 = 16_000;
pub const guest_post_change_cooldown_ms: u64 = 3_000;
pub const guest_settle_cap_ms: u64 = 25_000;
const shell_poll_ms: u64 = 250;
const settle_poll_ms: u64 = 50;

// ============================================================================
// Core Audio COM Guest Mute
// ============================================================================

const eRender: c_int = 0;
const DEVICE_STATE_ACTIVE: u32 = 0x00000001;

fn guid(a: u32, b: u16, c: u16, d: [8]u8) abi.GUID {
    return .{ .Data1 = a, .Data2 = b, .Data3 = c, .Data4 = d };
}

const enumerator_class = guid(0xbcde0395, 0xe52f, 0x467c, .{ 0x8e, 0x3d, 0xc4, 0x57, 0x92, 0x91, 0x69, 0x2e });
const enumerator_iid = guid(0xa95664d2, 0x9614, 0x4f35, .{ 0xa7, 0x46, 0xde, 0x8d, 0xb6, 0x36, 0x17, 0xe6 });
const volume_iid = guid(0x5cdf2c82, 0x841e, 0x4546, .{ 0x97, 0x22, 0x0c, 0xf7, 0x40, 0x78, 0x22, 0x9a });

pub fn muteGuestAudio() !u32 {
    // Read the actual Windows account. The environment can be set by any caller.
    const guest_user = std.unicode.utf8ToUtf16LeStringLiteral("WDAGUtilityAccount");
    var user: [256 + 1]u16 = undefined;
    var len: win.DWORD = user.len;
    if (tools_abi.GetUserNameW(&user, &len) == 0 or len != guest_user.len + 1 or
        !std.mem.eql(u16, user[0..guest_user.len], guest_user)) return error.SandboxAudioGuestRequired;

    if (abi.CoInitializeEx(null, abi.COINIT_MULTITHREADED) < 0) return error.SandboxAudioComUnavailable;
    defer abi.CoUninitialize();

    var enumerator_raw: ?*anyopaque = null;
    if (abi.CoCreateInstance(&enumerator_class, null, abi.CLSCTX_INPROC_SERVER, &enumerator_iid, &enumerator_raw) < 0)
        return error.SandboxAudioEnumeratorUnavailable;
    const enumerator: *tools_abi.IMMDeviceEnumerator = @ptrCast(@alignCast(enumerator_raw orelse return error.SandboxAudioEnumeratorUnavailable));
    defer _ = enumerator.lpVtbl.Release(enumerator);

    var list: *tools_abi.IMMDeviceCollection = undefined;
    var count: u32 = 0;
    const max_enum_attempts: usize = 15; // up to ~3s for Windows Sandbox audio endpoint initialization
    for (0..max_enum_attempts) |attempt| {
        var list_opt: ?*tools_abi.IMMDeviceCollection = null;
        if (enumerator.lpVtbl.EnumAudioEndpoints(enumerator, eRender, DEVICE_STATE_ACTIVE, &list_opt) < 0)
            return error.SandboxAudioOutputsUnavailable;
        const current_list = list_opt orelse return error.SandboxAudioOutputsUnavailable;
        var current_count: u32 = 0;
        if (current_list.lpVtbl.GetCount(current_list, &current_count) < 0) {
            _ = current_list.lpVtbl.Release(current_list);
            return error.SandboxAudioOutputsUnavailable;
        }
        if (current_count > 0) {
            list = current_list;
            count = current_count;
            break;
        }
        _ = current_list.lpVtbl.Release(current_list);
        if (attempt + 1 == max_enum_attempts) return error.SandboxAudioOutputsUnavailable;
        std.Thread.sleep(200 * std.time.ns_per_ms);
    }
    defer _ = list.lpVtbl.Release(list);
    for (0..count) |index| {
        var device_opt: ?*tools_abi.IMMDevice = null;
        if (list.lpVtbl.Item(list, @intCast(index), &device_opt) < 0)
            return error.SandboxAudioOutputUnavailable;
        const device = device_opt orelse return error.SandboxAudioOutputUnavailable;
        defer _ = device.lpVtbl.Release(device);

        var volume_raw: ?*anyopaque = null;
        if (device.lpVtbl.Activate(device, &volume_iid, abi.CLSCTX_INPROC_SERVER, null, &volume_raw) < 0)
            return error.SandboxAudioVolumeUnavailable;
        const volume: *tools_abi.IAudioEndpointVolume = @ptrCast(@alignCast(volume_raw orelse return error.SandboxAudioVolumeUnavailable));
        defer _ = volume.lpVtbl.Release(volume);
        var muted: win.BOOL = 0;
        if (volume.lpVtbl.SetMute(volume, 1, null) < 0 or
            volume.lpVtbl.GetMute(volume, &muted) < 0 or muted == 0) return error.SandboxAudioMuteUnverified;
    }
    return count;
}

// ============================================================================
// Guest Environment, Evidence, and Single-Pass Staging Helpers
// ============================================================================

/// Fails fast before any `%TEMP%` staging or `waitGuestStartup` sleep when invoked outside the Sandbox guest mapping.
pub fn requireGuestPaths(input_path: []const u8, output_path: []const u8) !void {
    if (!std.mem.eql(u8, input_path, input_guest) or !std.mem.eql(u8, output_path, output_guest))
        return error.SandboxAudioGuestRequired;
}

pub fn silenceGuest(alloc: std.mem.Allocator, input_path: []const u8, output_path: []const u8, evidence: std.fs.Dir) !void {
    try requireGuestPaths(input_path, output_path);
    const muted_outputs = try muteGuestAudio();
    const report = try std.json.Stringify.valueAlloc(alloc, .{ .muted_outputs = muted_outputs }, .{});
    defer alloc.free(report);
    try files.writeNew(evidence, "audio.json", report);
}

pub fn verifyAudioMuted(alloc: std.mem.Allocator, evidence: std.fs.Dir) ![]u8 {
    const audio_bytes = try evidence.readFileAlloc(alloc, "audio.json", 4096);
    errdefer alloc.free(audio_bytes);
    const parsed = std.json.parseFromSlice(struct { muted_outputs: u32 }, alloc, audio_bytes, .{}) catch
        return error.SandboxAudioMuteUnverified;
    defer parsed.deinit();
    if (parsed.value.muted_outputs == 0) return error.SandboxAudioMuteUnverified;
    return audio_bytes;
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

pub const ShellWaitOutcome = struct {
    shell_found: bool,
    elapsed_ms: u64,
};

/// Waits until the Explorer shell (`Shell_TrayWnd`) appears (up to `guest_shell_wait_ms` = 30 s,
/// with a minimum 10 s floor after `timer` started staging). Sufficient for non-browser package tests.
pub fn waitGuestShell(timer: *std.time.Timer) ShellWaitOutcome {
    const start_ns = timer.read();
    const shell_deadline_ns = @max(guest_shell_wait_ms * std.time.ns_per_ms, start_ns + 10 * std.time.ns_per_s);
    const shell_class = std.unicode.utf8ToUtf16LeStringLiteral("Shell_TrayWnd");
    var shell_found = false;
    while (timer.read() < shell_deadline_ns) {
        if (abi.FindWindowW(shell_class, null) != null) {
            shell_found = true;
            break;
        }
        const left_ns = shell_deadline_ns -| timer.read();
        std.Thread.sleep(@min(left_ns, shell_poll_ms * std.time.ns_per_ms));
    }
    if (!shell_found) shell_found = abi.FindWindowW(shell_class, null) != null;
    return .{
        .shell_found = shell_found,
        .elapsed_ms = (timer.read() -| start_ns) / std.time.ns_per_ms,
    };
}

/// Waits for `Shell_TrayWnd` via `waitGuestShell`, then waits for desktop logon tasks (such as
/// `rgnupdt.exe` ~12–15 s after Explorer starts) to finish: anchors the 16 s initial window to
/// `Shell_TrayWnd` appearance, polls foreground every 50 ms, and enforces a 3 s quietness cooldown
/// after any foreground transition under an independent 25 s cap.
pub fn waitGuestDesktopReady(timer: *std.time.Timer) u64 {
    const start_ns = timer.read();
    const shell = waitGuestShell(timer);

    const settle_start_ns = timer.read();
    const settle_cap_ns = settle_start_ns + guest_settle_cap_ms * std.time.ns_per_ms;
    const settle_ns = guest_settle_ms * std.time.ns_per_ms;
    const cooldown_ns = guest_post_change_cooldown_ms * std.time.ns_per_ms;
    var last_foreground = abi.GetForegroundWindow();
    var stable_since = settle_start_ns;
    var settled = false;
    while (timer.read() < settle_cap_ns) {
        const now = timer.read();
        const current_foreground = abi.GetForegroundWindow();
        if (current_foreground != last_foreground) {
            last_foreground = current_foreground;
            stable_since = now;
        } else if (now -| settle_start_ns >= settle_ns and now -| stable_since >= cooldown_ns) {
            settled = true;
            break;
        }
        const left_ceiling = settle_cap_ns -| now;
        const left_settle = @max(settle_ns -| (now -| settle_start_ns), cooldown_ns -| (now -| stable_since));
        std.Thread.sleep(@min(@min(left_ceiling, left_settle), settle_poll_ms * std.time.ns_per_ms));
    }
    const elapsed_ms = (timer.read() -| start_ns) / std.time.ns_per_ms;
    if (!shell.shell_found or !settled) {
        std.debug.print(
            "警告: Sandbox ゲスト起動待機が上限に到達 (shell_found={} settled={} elapsed_ms={d})\n",
            .{ shell.shell_found, settled, elapsed_ms },
        );
    }
    return elapsed_ms;
}

/// Returns true iff `candidate` is equal to `root` or strictly nested inside `root`.
pub fn isSameOrChildPath(alloc: std.mem.Allocator, root: []const u8, candidate: []const u8) !bool {
    const relative = try std.fs.path.relative(alloc, root, candidate);
    defer alloc.free(relative);
    if (std.fs.path.isAbsolute(relative)) return false;
    var components = try std.fs.path.componentIterator(relative);
    const first = components.next() orelse return true;
    return !std.mem.eql(u8, first.name, "..");
}

pub const SealedCheck = struct {
    file: files.SealedFile,
    mismatch: anyerror,
};

pub fn verifySealedSlice(sealed_files: []const files.SealedFile, changed_err: anyerror) !void {
    for (sealed_files) |locked| try locked.verifyUnchanged(changed_err);
}

pub fn verifySealedChecks(checks: []const SealedCheck) !void {
    for (checks) |item| try item.file.verifyUnchanged(item.mismatch);
}

/// Writes `bytes` exclusively into `dir/name` and seals it immutably with the already-computed digest.
pub fn writeNewSealed(
    alloc: std.mem.Allocator,
    dir: std.fs.Dir,
    dir_path: []const u8,
    name: []const u8,
    bytes: []const u8,
) !files.SealedFile {
    try files.writeNew(dir, name, bytes);
    const expected = files.digest(bytes);
    const full_path = try std.fs.path.join(alloc, &.{ dir_path, name });
    defer alloc.free(full_path);
    return files.SealedFile.openWithKnownDigest(alloc, full_path, expected, bytes.len) catch |err|
        return if (err == error.CopiedFileDigestMismatch) error.SandboxInputChanged else err;
}

/// Opens `dir_path/selection_name` as a `SealedFile`, reads and hashes its bytes in one pass,
/// parses it as JSON `T`, and returns both the parsed pins and the active `SealedFile` lock.
pub fn readSealedGuestPins(
    comptime T: type,
    alloc: std.mem.Allocator,
    dir_path: []const u8,
    selection_name: []const u8,
    max_bytes: usize,
) !struct { value: T, sealed: files.SealedFile } {
    const full_path = try std.fs.path.join(alloc, &.{ dir_path, selection_name });
    const opened = try files.SealedFile.openAndRead(alloc, full_path, max_bytes);
    errdefer opened.sealed.close();
    const parsed = try std.json.parseFromSliceLeaky(T, alloc, opened.bytes, .{ .max_value_len = 32767 });
    return .{ .value = parsed, .sealed = opened.sealed };
}

pub fn runGuestEntry(
    comptime ReportType: type,
    allocator: std.mem.Allocator,
    input: []const u8,
    output: []const u8,
    marker_name: []const u8,
    extra_forbidden: []const u8,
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
        &.{ "result.json", "result.pending.json", "stdout.txt", "stderr.txt", extra_forbidden },
        exists_err,
    );
    var report: ReportType = .{};
    run_fn(alloc, input, output, evidence, &report) catch |failure| {
        report.failure = @errorName(failure);
    };
    if (report.failure != null or report.cleanup_failure != null) {
        report.passed = false;
    }
    try process.saveResult(alloc, output, report);
    if (!report.passed) return fail_err;
}

pub fn createGuestWorkDir(alloc: std.mem.Allocator, prefix: []const u8) ![]u8 {
    return files.newDirectory(alloc, try std.process.getEnvVarOwned(alloc, "TEMP"), prefix);
}

pub fn openSealedSelf(alloc: std.mem.Allocator) !files.SealedFile {
    return files.SealedFile.open(alloc, try std.fs.selfExePathAlloc(alloc));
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

/// Unified sealed triple (`app`, `runner`, `tool`) used on both host staging (`stageHost*`)
/// and guest local staging (`stageGuest`).
pub const StagedTriple = struct {
    app: files.SealedFile,
    runner: files.SealedFile,
    tool: files.SealedFile,

    pub const HostSpec = struct {
        app: files.SealedFile,
        app_name: []const u8,
        app_err: anyerror = error.CopiedFileDigestMismatch,
        runner: files.SealedFile,
        runner_name: []const u8,
        runner_err: anyerror = error.CopiedFileDigestMismatch,
        tool: files.SealedFile,
        tool_err: anyerror = error.CopiedFileDigestMismatch,
    };

    pub const GuestSpec = struct {
        app_name: []const u8,
        expected_app: ?files.Digest = null,
        app_err: anyerror = error.SandboxInputChanged,
        runner_name: []const u8,
        expected_runner: ?files.Digest = null,
        runner_err: anyerror = error.SandboxInputChanged,
        expected_tool: ?files.Digest = null,
        tool_err: anyerror = error.SandboxInputChanged,
    };

    pub fn stageHost(
        alloc: std.mem.Allocator,
        input_dir: std.fs.Dir,
        input_path: []const u8,
        app_src: []const u8,
        app_name: []const u8,
        runner_src: []const u8,
        runner_name: []const u8,
    ) !StagedTriple {
        const sealed_app = try files.SealedFile.open(alloc, app_src);
        defer sealed_app.close();
        const sealed_runner = try files.SealedFile.open(alloc, runner_src);
        defer sealed_runner.close();
        const sealed_tool = try openSealedSelf(alloc);
        defer sealed_tool.close();

        return stageHostFromSealed(alloc, input_dir, input_path, .{
            .app = sealed_app,
            .app_name = app_name,
            .runner = sealed_runner,
            .runner_name = runner_name,
            .tool = sealed_tool,
        });
    }

    pub fn stageHostFromSealed(alloc: std.mem.Allocator, input_dir: std.fs.Dir, input_path: []const u8, spec: HostSpec) !StagedTriple {
        const mounted_app = try spec.app.copyVerifiedSealed(alloc, input_dir, input_path, spec.app_name, spec.app_err);
        errdefer mounted_app.close();
        const mounted_runner = try spec.runner.copyVerifiedSealed(alloc, input_dir, input_path, spec.runner_name, spec.runner_err);
        errdefer mounted_runner.close();
        const mounted_tool = try spec.tool.copyVerifiedSealed(alloc, input_dir, input_path, tool_name, spec.tool_err);
        return .{ .app = mounted_app, .runner = mounted_runner, .tool = mounted_tool };
    }

    pub fn stageGuest(alloc: std.mem.Allocator, input_dir: std.fs.Dir, work_dir: std.fs.Dir, work_path: []const u8, spec: GuestSpec) !StagedTriple {
        const self_tool = try openSealedSelf(alloc);
        errdefer self_tool.close();
        if (spec.expected_tool) |exp| {
            if (!std.mem.eql(u8, &self_tool.digest, &exp)) return spec.tool_err;
        }
        const work_app = try files.SealedFile.copyFromDirSealed(alloc, input_dir, spec.app_name, work_dir, work_path, spec.app_name, spec.expected_app, spec.app_err);
        errdefer work_app.close();
        const work_runner = try files.SealedFile.copyFromDirSealed(alloc, input_dir, spec.runner_name, work_dir, work_path, spec.runner_name, spec.expected_runner, spec.runner_err);
        return .{ .app = work_app, .runner = work_runner, .tool = self_tool };
    }

    pub fn close(self: StagedTriple) void {
        self.tool.close();
        self.runner.close();
        self.app.close();
    }
};

test "verifyAudioMuted requires muted_outputs > 0" {
    const alloc = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try std.testing.expectError(error.FileNotFound, verifyAudioMuted(alloc, temp.dir));
    try files.writeNew(temp.dir, "audio.json", "{\"muted_outputs\":0}");
    try std.testing.expectError(error.SandboxAudioMuteUnverified, verifyAudioMuted(alloc, temp.dir));
    try temp.dir.deleteFile("audio.json");
    try files.writeNew(temp.dir, "audio.json", "{\"muted_outputs\":1}");
    const bytes = try verifyAudioMuted(alloc, temp.dir);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("{\"muted_outputs\":1}", bytes);
}

test "SealedFile.copyFromDirSealed stages in one pass and deletes destination on digest mismatch" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makeDir("src");
    try tmp.dir.makeDir("dst");
    var src = try tmp.dir.openDir("src", .{ .no_follow = true });
    defer src.close();
    var dst = try tmp.dir.openDir("dst", .{ .no_follow = true });
    defer dst.close();
    try files.writeNew(src, "payload.exe", "single-pass-9p-bytes");
    const dst_path = try dst.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(dst_path);

    const good_digest = files.digest("single-pass-9p-bytes");
    const bad_digest = files.digest("different-bytes");

    try t.expectError(
        error.CustomStageMismatch,
        files.SealedFile.copyFromDirSealed(t.allocator, src, "payload.exe", dst, dst_path, "rejected.exe", bad_digest, error.CustomStageMismatch),
    );
    try t.expectError(error.FileNotFound, dst.access("rejected.exe", .{}));

    const sealed = try files.SealedFile.copyFromDirSealed(t.allocator, src, "payload.exe", dst, dst_path, "staged.exe", good_digest, error.CustomStageMismatch);
    defer {
        sealed.close();
        t.allocator.free(sealed.path);
    }
    try t.expectEqual(good_digest, sealed.digest);
    try sealed.verifyUnchanged(null);
}

test "sandbox helpers claim fresh evidence dir, seal JSON pins, and collect guest report" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(alloc, ".");
    const sealed = try writeNewSealed(alloc, tmp.dir, root, "pins.json", "{\"ok\":true}");
    defer sealed.close();
    const loaded = try readSealedGuestPins(struct { ok: bool }, alloc, root, "pins.json", 1024);
    defer loaded.sealed.close();
    try t.expect(loaded.value.ok);
    try verifySealedSlice(&.{ sealed, loaded.sealed }, error.SandboxInputChanged);

    try claimGuestEvidenceDir(tmp.dir, "started.flag", &.{ "result.json", "obs.json" }, error.AlreadyClaimed);
    try files.writeNew(tmp.dir, "result.json", "{\"ok\":true}");
    try t.expectError(error.AlreadyClaimed, claimGuestEvidenceDir(tmp.dir, "started2.flag", &.{"result.json"}, error.AlreadyClaimed));

    try tmp.dir.makeDir("raw");
    try files.writeNew(tmp.dir, "raw/result.json", "{\"passed\":true}");
    const raw_path = try tmp.dir.realpathAlloc(alloc, "raw");
    const collected = (try collectGuestReport(alloc, raw_path, tmp.dir, "obs.json", 4096)).?;
    try t.expectEqualStrings("{\"passed\":true}", collected);
    try t.expectEqual(files.digest(collected), try files.readDigest(tmp.dir, "obs.json"));

    try t.expect(try isSameOrChildPath(alloc, "C:\\Browser\\Application", "C:\\Browser\\Application"));
    try t.expect(try isSameOrChildPath(alloc, "C:\\Browser\\Application", "c:\\browser\\application\\out"));
    try t.expect(!try isSameOrChildPath(alloc, "C:\\Browser\\Application", "C:\\Browser\\Application2"));
    try t.expect(!try isSameOrChildPath(alloc, "C:\\Browser\\Application", "D:\\Browser\\Application"));
}
