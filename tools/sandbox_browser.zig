const std = @import("std");
const win32 = @import("win32.zig");
const Browser = @import("fixture_browser.zig").Browser;
const files = @import("files.zig");
const manifest = @import("manifest.zig");
const process = @import("process.zig");
const reports = @import("reports.zig");
const sandbox = @import("sandbox.zig");
const sandbox_common = @import("sandbox_common.zig");

const app_name = manifest.app_name;
const fixture_name = manifest.testCaseByName("browser-fixture").executable;
const selection_name = "browser-inputs.json";
const observations_name = "browser-observations.json";
const fixture_deadline_ms = manifest.testCaseByName("browser-fixture").timeout_ms;
const guest_deadline_ms = manifest.sandbox_browser_guest_deadline_ms;
const guest_startup_ms = sandbox_common.guest_startup_ms;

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

pub fn host(allocator: std.mem.Allocator, app: []const u8, fixture: []const u8, browser_path: []const u8, output: []const u8, prepare_only: bool) !void {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(app), app_name) or
        !std.ascii.eqlIgnoreCase(std.fs.path.basename(fixture), fixture_name)) return error.UnexpectedSandboxBrowserExecutable;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const session = try sandbox.Host.openOwned(alloc, prepare_only);
    defer session.close();
    const cwd = std.fs.cwd();
    const resolved_browser = try cwd.realpathAlloc(alloc, browser_path);
    const selected = try Browser.fromPath(resolved_browser);
    const browser_name = selected.executable();
    const version = try win32.executableVersion(alloc, resolved_browser);
    const runtime = try std.fs.path.join(alloc, &.{ std.fs.path.dirname(resolved_browser).?, version });
    var source = try cwd.openDir(runtime, .{ .no_follow = true, .iterate = true });
    defer source.close();
    const prepared = try files.prepareNewOutputPath(alloc, output);
    const parent = try cwd.realpathAlloc(alloc, prepared.parent);
    const destination = try std.fs.path.join(alloc, &.{ parent, std.fs.path.basename(prepared.absolute) });
    const relative_output = try std.fs.path.relative(alloc, runtime, destination);
    if (!std.fs.path.isAbsolute(relative_output)) {
        var components = try std.fs.path.componentIterator(relative_output);
        const first = components.next() orelse return error.SandboxBrowserOutputInsideRuntime;
        if (!std.mem.eql(u8, first.name, "..")) return error.SandboxBrowserOutputInsideRuntime;
    }

    const sealed_browser = try files.SealedFile.open(alloc, resolved_browser);
    defer sealed_browser.close();

    const layout = try sandbox.Layout.create(alloc, destination);
    var input = try cwd.openDir(layout.input, .{ .no_follow = true });
    defer input.close();
    const core = try sandbox_common.StagedHostCore.stage(alloc, input, layout.input, app, app_name, fixture, fixture_name);
    defer core.close();
    const mounted_browser = try sealed_browser.copyVerifiedSealed(alloc, input, layout.input, browser_name);
    defer mounted_browser.close();
    const staged_version = try win32.executableVersion(alloc, mounted_browser.path);
    if (!std.mem.eql(u8, staged_version, version)) return error.SandboxInputChanged;

    try copyRuntime(source, input, version, selected);
    const mounted_dll = try files.SealedFile.open(alloc, try std.fs.path.join(alloc, &.{ layout.input, version, selected.runtimeDll() }));
    defer mounted_dll.close();
    const expected: Pins = .{
        .application = files.hex(core.app.digest),
        .fixture = files.hex(core.runner.digest),
        .controller = files.hex(core.tool.digest),
        .browser = selected,
        .browser_executable = files.hex(mounted_browser.digest),
        .runtime_dll = files.hex(mounted_dll.digest),
    };
    try files.writeNew(input, selection_name, try std.json.Stringify.valueAlloc(alloc, expected, .{ .whitespace = .indent_2 }));
    try layout.configure(alloc, .browser);
    if (try session.run(Report, alloc, layout, guest_deadline_ms)) |report| {
        const fixture_result = report.fixture orelse return error.SandboxBrowserFailed;
        const expected_obs = report.observations_sha256 orelse return error.SandboxBrowserFailed;
        if (!report.passed or report.failure != null or report.cleanup_failure != null or
            !fixture_result.passed() or !guestImagesMatch(report, version, expected))
            return error.SandboxBrowserFailed;
        const obs = try sandbox_common.verifyHostPostRun(
            alloc,
            layout.evidence,
            observations_name,
            &.{ core.app, core.runner, core.tool, mounted_browser, mounted_dll },
        );
        if (!std.mem.eql(u8, &files.hex(files.digest(obs)), &expected_obs))
            return error.SandboxBrowserEvidenceChanged;
        try reports.validateBrowserReport(alloc, obs, expected.application);
    }
}

fn skipBrowserRuntimeDir(selected: Browser, name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "Installer") or
        (selected == .brave and std.ascii.eqlIgnoreCase(name, "BraveVpnWireguardService"));
}

fn copyRuntime(source: std.fs.Dir, destination: std.fs.Dir, version: []const u8, selected: Browser) !void {
    try destination.makeDir(version);
    var output = try destination.openDir(version, .{ .no_follow = true });
    defer output.close();
    files.copyTree(source, output, selected, skipBrowserRuntimeDir) catch |err|
        return if (err == error.UnexpectedTreeEntry) error.UnexpectedBrowserBundleEntry else err;
}

fn guestImagesMatch(report: Report, version: []const u8, expected: Pins) bool {
    return std.mem.eql(u8, report.browser_version orelse return false, version) and
        std.meta.eql(report.pins orelse return false, expected);
}

pub fn guest(allocator: std.mem.Allocator, input: []const u8, output: []const u8) !void {
    return sandbox_common.runGuestEntry(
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
    const cwd = std.fs.cwd();
    var input = try cwd.openDir(input_path, .{ .no_follow = true });
    defer input.close();
    const expected = try sandbox_common.readGuestPins(Pins, alloc, input, selection_name);
    const work_path = try sandbox_common.createGuestWorkDir(alloc, "ChatPaletteBrowser-");
    var work = try cwd.openDir(work_path, .{ .no_follow = true });
    defer work.close();
    const selected = expected.browser;
    const browser_name = selected.executable();
    // Copy only writable app & fixture binaries to `%TEMP%`; launch browser directly from read-only
    // mapped input (with `--user-data-dir` in `%TEMP%`) to avoid duplicating ~300 MB of Chromium runtime.
    const core = try sandbox_common.StagedGuestCore.stage(alloc, input, work, work_path, app_name, fixture_name);
    defer core.close();
    const mapped_browser = try files.SealedFile.open(alloc, try std.fs.path.join(alloc, &.{ input_path, browser_name }));
    defer mapped_browser.close();
    const version = try win32.executableVersion(alloc, mapped_browser.path);
    const mapped_dll = try files.SealedFile.open(alloc, try std.fs.path.join(alloc, &.{ input_path, version, selected.runtimeDll() }));
    defer mapped_dll.close();
    report.browser_version = version;
    report.pins = .{
        .application = files.hex(core.app.digest),
        .fixture = files.hex(core.runner.digest),
        .controller = files.hex(core.controller.digest),
        .browser = selected,
        .browser_executable = files.hex(mapped_browser.digest),
        .runtime_dll = files.hex(mapped_dll.digest),
    };
    if (!std.meta.eql(report.pins.?, expected)) return error.SandboxInputChanged;

    // Start the guest shell-wait timer AFTER hashing the ~300 MB browser runtime so slow I/O cannot skip shell settle.
    var startup = try std.time.Timer.start();
    report.desktop_wait_ms = sandbox_common.waitGuestStartup(&startup, guest_startup_ms);

    try sandbox.silenceGuest(alloc, input_path, output_path, evidence);
    const raw = try std.fs.path.join(alloc, &.{ work_path, "fixture" });
    const observed = process.observe(alloc, &.{
        core.runner.path,
        core.app.path,
        raw,
        mapped_browser.path,
    }, work_path, evidence, fixture_deadline_ms);
    report.fixture = observed.result;
    const text = try sandbox_common.finishGuestObservation(
        alloc,
        raw,
        evidence,
        observations_name,
        observed,
        &report.cleanup_failure,
        &.{ core.app, core.runner, mapped_browser, mapped_dll, core.controller },
        error.BrowserFixtureDidNotStart,
        error.BrowserFixtureFailed,
        error.BrowserFixtureEvidenceMissing,
    );
    report.observations_sha256 = files.hex(files.digest(text));
    try reports.validateBrowserReport(alloc, text, expected.application);
}

test "sandbox browser filters installer dirs and matches pinned images" {
    const t = std.testing;
    try t.expect(skipBrowserRuntimeDir(.brave, "Installer"));
    try t.expect(skipBrowserRuntimeDir(.brave, "BraveVpnWireguardService"));
    try t.expect(!skipBrowserRuntimeDir(.chrome, "BraveVpnWireguardService"));
    try t.expect(!skipBrowserRuntimeDir(.brave, "Locales"));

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
}
