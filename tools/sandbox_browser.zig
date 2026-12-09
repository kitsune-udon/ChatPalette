const std = @import("std");
const abi = @import("win_abi_core").tools;
const Browser = @import("fixture_browser.zig").Browser;
const files = @import("files.zig");
const manifest = @import("manifest.zig");
const process = @import("process.zig");
const reports = @import("reports.zig");
const sandbox_wsb = @import("sandbox_wsb.zig");
const sandbox_guest = @import("sandbox_guest.zig");

const app_name = manifest.app_name;
const fixture_name = "chatpalette-browser-fixture.exe";
const selection_name = sandbox_guest.job_manifest_name;
const observations_name = "browser-observations.json";
const fixture_deadline_ms = manifest.default_test_timeout_ms;
const guest_deadline_ms = manifest.sandbox_browser_guest_deadline_ms;

const Pins = struct {
    application: files.HexDigest,
    fixture: files.HexDigest,
    controller: files.HexDigest,
    browser: Browser,
    browser_executable: files.HexDigest,
    runtime_dll: files.HexDigest,
};

const Report = struct {
    passed: bool = false,
    failure: ?[]const u8 = null,
    cleanup_failure: ?[]const u8 = null,
    fixture: ?process.Result = null,
    browser_version: ?[]const u8 = null,
    pins: ?Pins = null,
    observations_sha256: ?files.HexDigest = null,
    desktop_wait_ms: ?u64 = null,
};

const isInsideDirectory = sandbox_guest.isSameOrChildPath;

fn executableVersion(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    const wide = try files.toExtendedWinPathW(alloc, path);
    defer alloc.free(wide);
    var unused: u32 = 0;
    const needed = abi.GetFileVersionInfoSizeW(wide, &unused);
    if (needed == 0 or needed > 1024 * 1024) return error.BrowserVersionUnavailable;
    const data = try alloc.alloc(u8, needed);
    defer alloc.free(data);
    if (abi.GetFileVersionInfoW(wide, 0, needed, data.ptr) == 0) return error.BrowserVersionUnavailable;
    var raw: ?*anyopaque = null;
    var size: u32 = 0;
    if (abi.VerQueryValueW(data.ptr, std.unicode.utf8ToUtf16LeStringLiteral("\\"), &raw, &size) == 0 or
        size < @sizeOf(abi.FixedFileInfo)) return error.BrowserVersionUnavailable;
    const value: *align(1) const abi.FixedFileInfo = @ptrCast(raw orelse return error.BrowserVersionUnavailable);
    if (value.signature != 0xfeef04bd) return error.BrowserVersionUnavailable;
    return std.fmt.allocPrint(alloc, "{d}.{d}.{d}.{d}", .{
        value.file_version_msb >> 16,
        value.file_version_msb & 0xffff,
        value.file_version_lsb >> 16,
        value.file_version_lsb & 0xffff,
    });
}

pub fn host(allocator: std.mem.Allocator, app: []const u8, fixture: []const u8, browser_path: []const u8, output: []const u8, prepare_only: bool) !void {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(app), app_name) or
        !std.ascii.eqlIgnoreCase(std.fs.path.basename(fixture), fixture_name)) return error.UnexpectedSandboxBrowserExecutable;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const session = try sandbox_wsb.Host.open(alloc, prepare_only);
    defer session.close();
    const cwd = std.fs.cwd();
    const resolved_browser = try cwd.realpathAlloc(alloc, browser_path);
    const selected = try Browser.fromPath(resolved_browser);
    const browser_root = std.fs.path.dirname(resolved_browser) orelse return error.InvalidBrowserPath;
    const version = try executableVersion(alloc, resolved_browser);
    const runtime = try std.fs.path.join(alloc, &.{ browser_root, version });
    var runtime_dir = try cwd.openDir(runtime, .{ .no_follow = true });
    runtime_dir.close();

    // Validate the resolved output path BEFORE creating parent directories so an output
    // targeting inside the browser installation never creates stray directories there.
    const resolved_out = try files.resolveNewOutputPath(alloc, output);
    if (try isInsideDirectory(alloc, browser_root, resolved_out.absolute)) return error.SandboxBrowserOutputInsideRuntime;
    try cwd.makePath(resolved_out.parent);
    const parent = try cwd.realpathAlloc(alloc, resolved_out.parent);
    const destination = try std.fs.path.join(alloc, &.{ parent, std.fs.path.basename(resolved_out.absolute) });
    if (try isInsideDirectory(alloc, browser_root, destination)) return error.SandboxBrowserOutputInsideRuntime;

    // Seal the browser executable and versioned runtime DLL in place and mount `browser_root` directly
    // as a second ReadOnly MappedFolder (`C:\ChatPaletteBrowser`) — eliminating ~300 MB host copying.
    const sealed_browser = try files.SealedFile.open(alloc, resolved_browser);
    defer sealed_browser.close();
    const sealed_dll = try files.SealedFile.open(alloc, try std.fs.path.join(alloc, &.{ runtime, selected.runtimeDll() }));
    defer sealed_dll.close();

    const layout = try sandbox_wsb.Layout.create(alloc, destination);
    var input = try cwd.openDir(layout.input, .{ .no_follow = true });
    defer input.close();
    const core = try sandbox_guest.StagedTriple.stageHost(alloc, input, layout.input, app, app_name, fixture, fixture_name);
    defer core.close();

    const expected: Pins = .{
        .application = files.hex(core.app.digest),
        .fixture = files.hex(core.runner.digest),
        .controller = files.hex(core.tool.digest),
        .browser = selected,
        .browser_executable = files.hex(sealed_browser.digest),
        .runtime_dll = files.hex(sealed_dll.digest),
    };
    const selection_json = try std.json.Stringify.valueAlloc(alloc, expected, .{ .whitespace = .indent_2 });
    const sealed_selection = try sandbox_guest.writeNewSealed(alloc, input, layout.input, selection_name, selection_json);
    defer sealed_selection.close();

    try layout.configureWithExtraFolders(alloc, &.{
        .{ .host_path = browser_root, .guest_path = sandbox_guest.browser_guest, .read_only = true },
    }, .browser);
    if (try session.run(Report, allocator, alloc, layout, guest_deadline_ms)) |report| {
        const result = report.fixture orelse return error.SandboxBrowserFailed;
        const expected_obs = report.observations_sha256 orelse return error.SandboxBrowserFailed;
        if (!report.passed or report.failure != null or report.cleanup_failure != null or !result.passed() or !guestImagesMatch(report, version, expected))
            return error.SandboxBrowserFailed;
        try sandbox_guest.verifySealedSlice(&.{ core.app, core.runner, core.tool, sealed_selection, sealed_browser, sealed_dll }, error.SandboxInputChanged);
        var results = try cwd.openDir(layout.evidence, .{ .no_follow = true });
        defer results.close();
        _ = try sandbox_guest.verifyAudioMuted(alloc, results);
        const obs = try results.readFileAlloc(alloc, observations_name, 4 * 1024 * 1024);
        if (!std.mem.eql(u8, &files.hex(files.digest(obs)), &expected_obs))
            return error.SandboxBrowserEvidenceChanged;
        try reports.validateBrowserReport(alloc, obs, expected.application);
    }
}

fn guestImagesMatch(report: Report, version: []const u8, expected: Pins) bool {
    return std.mem.eql(u8, report.browser_version orelse return false, version) and
        std.meta.eql(report.pins orelse return false, expected);
}

pub fn guest(allocator: std.mem.Allocator, input: []const u8, output: []const u8) !void {
    return sandbox_guest.runGuestEntry(
        Report,
        allocator,
        input,
        output,
        "sandbox-browser.started",
        observations_name,
        error.SandboxBrowserEvidenceExists,
        error.SandboxBrowserFailed,
        runFixture,
    );
}

fn runFixture(alloc: std.mem.Allocator, input_path: []const u8, output_path: []const u8, evidence: std.fs.Dir, report: *Report) !void {
    try sandbox_guest.requireGuestPaths(input_path, output_path);
    var startup = try std.time.Timer.start();
    const cwd = std.fs.cwd();
    var input = try cwd.openDir(input_path, .{ .no_follow = true });
    defer input.close();
    const loaded_pins = try sandbox_guest.readSealedGuestPins(Pins, alloc, input_path, selection_name, 4096);
    defer loaded_pins.sealed.close();
    const expected = loaded_pins.value;
    const work_path = try sandbox_guest.createGuestWorkDir(alloc, "ChatPaletteBrowser-");
    var work = try cwd.openDir(work_path, .{ .no_follow = true });
    defer work.close();
    const selected = expected.browser;
    const browser_name = selected.executable();
    // Copy only writable app & fixture binaries to `%TEMP%`; launch browser directly from the
    // read-only mapped browser installation (`C:\ChatPaletteBrowser`) with `--user-data-dir` in `%TEMP%`.
    const core = try sandbox_guest.StagedTriple.stageGuest(alloc, input, work, work_path, .{
        .app_name = app_name,
        .runner_name = fixture_name,
    });
    defer core.close();
    const mapped_browser = try files.SealedFile.open(alloc, try std.fs.path.join(alloc, &.{ sandbox_guest.browser_guest, browser_name }));
    defer mapped_browser.close();
    const version = try executableVersion(alloc, mapped_browser.path);
    const mapped_dll = try files.SealedFile.open(alloc, try std.fs.path.join(alloc, &.{ sandbox_guest.browser_guest, version, selected.runtimeDll() }));
    defer mapped_dll.close();
    report.browser_version = version;
    report.pins = .{
        .application = files.hex(core.app.digest),
        .fixture = files.hex(core.runner.digest),
        .controller = files.hex(core.tool.digest),
        .browser = selected,
        .browser_executable = files.hex(mapped_browser.digest),
        .runtime_dll = files.hex(mapped_dll.digest),
    };
    if (!std.meta.eql(report.pins.?, expected)) return error.SandboxInputChanged;

    report.desktop_wait_ms = sandbox_guest.waitGuestDesktopReady(&startup);
    try sandbox_guest.silenceGuest(alloc, input_path, output_path, evidence);
    const raw = try std.fs.path.join(alloc, &.{ work_path, "fixture" });
    const observed = process.observe(alloc, &.{ core.runner.path, core.app.path, raw, mapped_browser.path }, work_path, evidence, fixture_deadline_ms, .canonical);
    report.fixture = observed.result;
    if (observed.cleanup_failure) |failure| report.cleanup_failure = @errorName(failure);

    const child_failed = observed.failure != null or observed.result == null or
        observed.result.?.exit_code != 0 or observed.result.?.timed_out;
    const collected = if (child_failed)
        sandbox_guest.collectGuestReport(alloc, raw, evidence, observations_name, 4 * 1024 * 1024) catch null
    else
        try sandbox_guest.collectGuestReport(alloc, raw, evidence, observations_name, 4 * 1024 * 1024);
    if (observed.failure) |failure| return failure;
    const result = observed.result orelse return error.BrowserFixtureDidNotStart;
    if (result.exit_code != 0 or result.timed_out) return error.BrowserFixtureFailed;
    try sandbox_guest.verifySealedSlice(&.{ core.app, core.runner, loaded_pins.sealed, core.tool, mapped_browser, mapped_dll }, error.SandboxInputChanged);
    const obs = collected orelse return error.BrowserFixtureEvidenceMissing;
    if (result.stderr_bytes != 0) return error.UnexpectedTestStderr;
    report.observations_sha256 = files.hex(files.digest(obs));
    try reports.validateBrowserReport(alloc, obs, expected.application);
    report.passed = true;
}

test "sandbox browser rejects output inside browser root and matches pinned images" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    try t.expect(try isInsideDirectory(alloc, "C:\\Browser\\Application", "C:\\Browser\\Application"));
    try t.expect(try isInsideDirectory(alloc, "C:\\Browser\\Application", "C:\\Browser\\Application\\out"));
    try t.expect(!try isInsideDirectory(alloc, "C:\\Browser\\Application", "C:\\Temp\\out"));

    const hash = files.hex(files.digest("pin"));
    const pins: Pins = .{
        .application = hash,
        .fixture = hash,
        .controller = hash,
        .browser = .brave,
        .browser_executable = hash,
        .runtime_dll = hash,
    };
    const ok: Report = .{ .passed = true, .browser_version = "130.0.0.1", .pins = pins };
    try t.expect(guestImagesMatch(ok, "130.0.0.1", pins));
    try t.expect(!guestImagesMatch(ok, "130.0.0.2", pins));
    try t.expect(!guestImagesMatch(.{ .passed = true, .browser_version = "130.0.0.1", .pins = null }, "130.0.0.1", pins));

    try t.expectError(error.BrowserVersionUnavailable, executableVersion(t.allocator, "C:\\nonexistent_chatpalette_probe_0000.exe"));
    const ver = try executableVersion(t.allocator, "C:\\Windows\\System32\\kernel32.dll");
    defer t.allocator.free(ver);
    var dot_count: usize = 0;
    for (ver) |ch| {
        if (ch == '.') dot_count += 1;
    }
    try t.expectEqual(@as(usize, 3), dot_count);
}
