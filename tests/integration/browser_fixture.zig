const std = @import("std");
const r = @import("browser_fixture/runner.zig");
const fixture_unit = @import("browser_fixture/fixture_unit.zig");
const scenarios_input = @import("browser_fixture/scenarios_input.zig");
const scenarios_guards = @import("browser_fixture/scenarios_guards.zig");
const scenarios_slots = @import("browser_fixture/scenarios_slots.zig");
const scenarios_reactions = @import("browser_fixture/scenarios_reactions.zig");

const files = r.files;
const process = r.process;
const reports = r.reports;
const fixture_browser = r.fixture_browser;
const driver = r.driver;
const sdk = r.sdk;
const Report = r.Report;
const Runner = r.Runner;
const allocator = r.allocator;
const app_name = r.support.manifest.app_name;
const arguments = fixture_unit.arguments;

pub fn main() !void {
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    const config = arguments(args[1..]) catch |failure| {
        std.debug.print("chatpalette-browser-fixture <ChatPalette.exe> <新規結果フォルダー> [<ブラウザーEXEの絶対パス>] [--ime-only]\n{s}\n", .{@errorName(failure)});
        std.process.exit(2);
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cwd = std.fs.cwd();
    const source = try cwd.realpathAlloc(alloc, config.candidate);
    const browser_exe = try fixture_browser.installed(alloc, config.browser_exe);
    try cwd.makeDir(config.output);
    const output = try cwd.realpathAlloc(alloc, config.output);
    var report: Report = .{};
    const selected: []const Scenario = if (config.ime_only) &ime_cases else &cases;
    verify(alloc, source, browser_exe, output, selected, &report) catch |failure| {
        report.failure = @errorName(failure);
    };
    report.passed = report.failure == null and report.cleanup_error == null and report.cases.items.len == selected.len;
    try process.saveResult(alloc, output, try report.serialized(alloc));
    if (!report.passed) {
        std.debug.print("合成ブラウザー試験失敗 {s} {s}\n", .{ report.failure orelse "", report.cleanup_error orelse "" });
        std.process.exit(1);
    }
    var summary: [128]u8 = undefined;
    try std.fs.File.stdout().writeAll(try std.fmt.bufPrint(&summary, "合成ブラウザー試験 {d}件成功\n", .{report.cases.items.len}));
}

fn verify(alloc: std.mem.Allocator, source: []const u8, browser_exe: []const u8, output: []const u8, selected: []const Scenario, report: *Report) !void {
    var dir = try std.fs.cwd().openDir(output, .{});
    defer dir.close();
    const sealed = try files.SealedFile.open(alloc, source);
    defer sealed.close();
    report.sha256 = files.hex(sealed.digest);
    try dir.makeDir("candidate");
    var candidate = try dir.openDir("candidate", .{});
    defer candidate.close();
    try sealed.copyVerifiedOr(candidate, app_name, error.FixtureCandidateCopy);
    const candidate_dir = try std.fs.path.join(alloc, &.{ output, "candidate" });
    const candidate_path = try std.fs.path.join(alloc, &.{ candidate_dir, app_name });
    try candidate.makeDir("data");
    try r.seed(try std.fs.path.join(alloc, &.{ candidate_dir, r.database }));
    try dir.makeDir("profile");
    const profile = try std.fs.path.join(alloc, &.{ output, "profile" });

    // A bound, never-serviced loopback proxy plus resolver denial covers Chromium before Fetch is armed.
    var sink = try (try std.net.Address.parseIp4("127.0.0.1", 0)).listen(.{});
    defer sink.deinit();
    const proxy_arg = try std.fmt.allocPrint(alloc, "--proxy-server=http://127.0.0.1:{d}", .{sink.listen_address.getPort()});
    const browser = try r.startBrowser(alloc, browser_exe, output, profile, proxy_arg);
    defer browser.deinit();
    defer r.closeChild(browser, r.browser_class, &report.browser_exit, report);
    report.browser_pid = browser.pid;
    const browser_hwnd = try browser.waitWindow(r.browser_class, true, 10000);
    report.browser_hwnd = driver.number(browser_hwnd);
    const port = try r.debuggingPort(alloc, browser, profile);
    var page = try r.waitPage(browser, browser_hwnd, port, &report.devtools_page_attempts);
    defer page.close();
    try page.navigate();
    try browser.activate(browser_hwnd, r.browser_class);

    const app = try driver.Child.start(&.{ candidate_path, "--quiet" }, candidate_dir, false);
    defer app.deinit();
    defer r.closeChild(app, r.host_class, &report.app_exit, report);
    report.app_pid = app.pid;
    const host = try app.waitWindow(r.host_class, false, 6000);
    try app.waitForDispatch(host, r.host_class);
    var runner = Runner{
        .alloc = alloc,
        .browser_exe = browser_exe,
        .output = output,
        .proxy_arg = proxy_arg,
        .report = report,
        .browser = browser,
        .browser_hwnd = browser_hwnd,
        .app = app,
        .host = host,
        .page = &page,
        .started = sdk.GetTickCount64(),
    };
    defer runner.deinit();
    defer runner.keyboard.release(browser, browser_hwnd, r.browser_class) catch |failure| {
        if (report.cleanup_error == null) report.cleanup_error = @errorName(failure);
    };
    const original_pointer = pointer: {
        var point: sdk.POINT = undefined;
        break :pointer if (sdk.GetCursorPos(&point) != 0) point else null;
    };
    defer if (original_pointer) |point| {
        const front = sdk.GetForegroundWindow();
        if (front == browser_hwnd or driver.windowPid(front) == app.pid) _ = sdk.SetCursorPos(point.x, point.y);
    };
    try runner.waitFixture();
    try driver.clearModifiers();
    var progress: [256]u8 = undefined;
    for (selected) |test_case| {
        try report.cases.append(alloc, .{ .name = test_case.name });
        runner.current = &report.cases.items[report.cases.items.len - 1];
        test_case.run(&runner) catch |failure| {
            runner.current.failure = @errorName(failure);
            _ = runner.observe("failure", true) catch null;
            if (runner.progress()) |overlay| {
                if (runner.progressText(overlay)) |summary| {
                    runner.record("progress at failure", .{ .text = summary, .hwnd = driver.number(overlay), .pid = app.pid }) catch {};
                } else |_| {}
            }
            _ = runner.supportDocument(.diagnostics, "diagnostic at failure") catch {};
            runner.keyboard.release(browser, browser_hwnd, r.browser_class) catch |cleanup| {
                if (report.cleanup_error == null) report.cleanup_error = @errorName(cleanup);
            };
            std.debug.print("FAIL {s} {s}\n", .{ test_case.name, @errorName(failure) });
            // A failed case may leave a shortcut queued in the owned app. Do not mix its effects with the next case.
            return error.BrowserFixtureCasesFailed;
        };
        runner.current.passed = true;
        try std.fs.File.stdout().writeAll(try std.fmt.bufPrint(&progress, "PASS {s}\n", .{test_case.name}));
    }
}

const Scenario = struct { name: []const u8, run: *const fn (*Runner) anyerror!void };
const cases = [_]Scenario{
    .{ .name = "chat focus from search", .run = scenarios_input.focus },
    .{ .name = "two held chords run in release order", .run = scenarios_input.releaseOrder },
    .{ .name = "held chord ignores repeat", .run = scenarios_input.longPress },
    .{ .name = "explicit Enter reaches chat once", .run = scenarios_input.explicitSend },
    .{ .name = "explicit send rejects search", .run = scenarios_input.rejectSearch },
    .{ .name = "clear only modifies chat", .run = scenarios_input.clearChat },
    .{ .name = "Escape suppresses queued input and Enter", .run = scenarios_input.stopKeys },
    .{ .name = "video change during focus request suppresses input and Enter", .run = scenarios_guards.changeVideo },
    .{ .name = "different foreground window suppresses input, Enter and reaction starts", .run = scenarios_guards.changeWindow },
    .{ .name = "focus replacement during request suppresses input and Enter", .run = scenarios_guards.changeChat },
    .{ .name = "same-video tab proof rejects stale Enter and allows a fresh Enter shortcut", .run = scenarios_guards.sameVideoTabSend },
    .{ .name = "same-video tab proof rejects stale insertion and allows a fresh slot shortcut", .run = scenarios_guards.sameVideoTabSlot },
    .{ .name = "default keys select both manual caster slots and both shared slots without Enter", .run = scenarios_slots.defaultSlots },
    .{ .name = "palette double-click replaces the selected text without sending Enter", .run = scenarios_slots.paletteDoubleClick },
    .{ .name = "default palette and reaction display keys open and hover without sending", .run = scenarios_slots.paletteAndReactionHover },
    .{ .name = "registration retries and captures at the physical pointer", .run = scenarios_reactions.register },
    .{ .name = "confirmation shows progress and sends nothing", .run = scenarios_reactions.confirm },
    .{ .name = "the palette reaction countdown cannot send to a same-video replacement tab", .run = scenarios_guards.sameVideoTabReaction },
    .{ .name = reports.reaction_timing_case_name, .run = scenarios_reactions.reactionTiming },
    .{ .name = "palette key recalls progress and physical stop does not activate", .run = scenarios_reactions.buttonStop },
    .{ .name = "completion and timeout preserve distinct counts and diagnostics", .run = scenarios_reactions.completedAndUnknown },
    .{ .name = "same-path restart retires the live worker and publishes saved slot keys", .run = scenarios_slots.restartedSlots },
};

comptime {
    if (cases.len != reports.browser_case_count) @compileError("browser fixture case count mismatch");
}

const ime_cases = [_]Scenario{
    .{ .name = "browser IME closes on literal slot insertion without Enter", .run = scenarios_input.browserIme },
};
