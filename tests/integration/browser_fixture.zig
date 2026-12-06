const std = @import("std");
const support = @import("tool_support");
const ui_contract = @import("ui_contract");
const harness = @import("harness.zig");
const r = @import("browser_fixture/runner.zig");
const driver = @import("browser_fixture/win.zig");
const observations = @import("browser_fixture/observations.zig");
const fixture_unit = @import("browser_fixture/fixture_unit.zig");
const scenarios_input = @import("browser_fixture/scenarios_input.zig");
const scenarios_guards = @import("browser_fixture/scenarios_guards.zig");
const scenarios_slots = @import("browser_fixture/scenarios_slots.zig");
const scenarios_reactions = @import("browser_fixture/scenarios_reactions.zig");

const files = support.files;
const reports = support.reports;
const fixture_browser = support.fixture_browser;
const w = driver.w;
const win_core = driver.win_core;
const test_abi = driver.test_abi;
const Case = observations.Case;
const Report = observations.Report;
const Runner = r.Runner;
const allocator = fixture_unit.allocator;
const app_name = support.manifest.app_name;

pub fn main() !void {
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    const config = fixture_unit.arguments(args[1..]) catch |failure| {
        std.debug.print("chatpalette-browser-fixture <ChatPalette.exe> <新規結果フォルダー> [<ブラウザーEXEの絶対パス>] [--ime-only]\n{s}\n", .{@errorName(failure)});
        std.process.exit(2);
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cwd = std.fs.cwd();
    const source = try cwd.realpathAlloc(alloc, config.candidate);
    const browser_exe = try fixture_browser.installed(alloc, config.browser_exe);
    const output = try harness.createOutputDir(alloc, config.output);
    var report: Report = .{};
    var case_list: std.ArrayList(Case) = .empty;
    const selected: []const Scenario = if (config.ime_only) &ime_cases else &cases;
    verify(alloc, source, browser_exe, output, selected, &report, &case_list) catch |failure| {
        report.failure = @errorName(failure);
    };
    report.run = case_list.items;
    report.passed = report.failure == null and report.cleanup_error == null and case_list.items.len == selected.len;
    const fail_msg = if (!report.passed)
        try std.fmt.allocPrint(alloc, "合成ブラウザー試験失敗 {s} {s}", .{ report.failure orelse "", report.cleanup_error orelse "" })
    else
        "";
    const ok_msg = if (report.passed)
        try std.fmt.allocPrint(alloc, "合成ブラウザー試験 {d}件成功\n", .{case_list.items.len})
    else
        null;
    try harness.saveAndFinish(alloc, output, report, report.passed, fail_msg, ok_msg);
}

fn verify(alloc: std.mem.Allocator, source: []const u8, browser_exe: []const u8, output: []const u8, selected: []const Scenario, report: *Report, case_list: *std.ArrayList(Case)) !void {
    var dir = try std.fs.cwd().openDir(output, .{});
    defer dir.close();
    const sealed = try files.SealedFile.open(alloc, source);
    defer sealed.close();
    report.sha256 = files.hex(sealed.digest);
    try dir.makeDir("candidate");
    var candidate = try dir.openDir("candidate", .{});
    defer candidate.close();
    try sealed.copyVerified(candidate, app_name, error.FixtureCandidateCopy);
    const candidate_dir = try std.fs.path.join(alloc, &.{ output, "candidate" });
    const candidate_path = try std.fs.path.join(alloc, &.{ candidate_dir, app_name });
    try candidate.makeDir("data");
    try fixture_unit.seed(try std.fs.path.join(alloc, &.{ candidate_dir, r.database }));
    try dir.makeDir("profile");
    const profile = try std.fs.path.join(alloc, &.{ output, "profile" });

    // A bound, never-serviced loopback proxy plus resolver denial covers Chromium before Fetch is armed.
    var sink = try (try std.net.Address.parseIp4("127.0.0.1", 0)).listen(.{});
    defer sink.deinit();
    const proxy_arg = try std.fmt.allocPrint(alloc, "--proxy-server=http://127.0.0.1:{d}", .{sink.listen_address.getPort()});
    var session = try r.BrowserSession.open(
        alloc,
        browser_exe,
        output,
        profile,
        proxy_arg,
        report,
        &report.browser_exit,
        &report.browser_pid,
        &report.browser_hwnd,
        &report.devtools_page_attempts,
    );
    defer session.close(&report.browser_exit, report);
    const browser = session.child;
    const browser_hwnd = session.hwnd;

    const app = try driver.Child.start(&.{ candidate_path, "--quiet" }, candidate_dir, false);
    defer app.deinit();
    defer r.closeChild(app, ui_contract.instance_class, &report.app_exit, report);
    report.app_pid = app.pid;
    const host = try app.waitWindow(ui_contract.instance_class, false, 6000);
    try app.waitForDispatch(host, ui_contract.instance_class);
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
        .page = &session.page,
        .started = win_core.GetTickCount64(),
    };
    defer runner.deinit();
    defer runner.keyboard.release(browser, browser_hwnd, r.browser_class) catch |failure| {
        if (report.cleanup_error == null) report.cleanup_error = @errorName(failure);
    };
    const original_pointer = pointer: {
        var point: win_core.POINT = undefined;
        break :pointer if (w.GetCursorPos(&point) != 0) point else null;
    };
    defer if (original_pointer) |point| {
        const front = win_core.GetForegroundWindow();
        if (front == browser_hwnd or driver.windowPid(front) == app.pid) _ = test_abi.SetCursorPos(point.x, point.y);
    };
    try runner.ensureIdleBoundaryForeground();
    try runner.waitFixture();
    try driver.clearModifiers();
    var progress: [256]u8 = undefined;
    for (selected) |test_case| {
        try case_list.append(alloc, .{ .name = test_case.name });
        const case_entry = &case_list.items[case_list.items.len - 1];
        runner.current = case_entry;
        runner.ensureIdleBoundaryForeground() catch |failure| {
            case_entry.failure = @errorName(failure);
            std.debug.print("FAIL {s} {s}\n", .{ test_case.name, @errorName(failure) });
            return error.BrowserFixtureCasesFailed;
        };
        test_case.run(&runner) catch |failure| {
            case_entry.failure = @errorName(failure);
            _ = runner.observe("failure", true) catch null;
            if (runner.progress()) |overlay| {
                if (runner.progressText(overlay)) |summary| {
                    runner.record("progress at failure", .{ .text = summary, .hwnd = driver.number(overlay), .pid = app.pid }) catch {};
                } else |_| {}
            }
            runner.keyboard.release(browser, browser_hwnd, r.browser_class) catch |cleanup| {
                if (report.cleanup_error == null) report.cleanup_error = @errorName(cleanup);
            };
            std.debug.print("FAIL {s} {s}\n", .{ test_case.name, @errorName(failure) });
            // A failed case may leave a shortcut queued in the owned app. Do not mix its effects with the next case.
            return error.BrowserFixtureCasesFailed;
        };
        case_entry.passed = true;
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
    .{ .name = "different foreground window rejects background reaction starts", .run = scenarios_guards.changeWindow },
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
    .{ .name = "completion preserves counts, deferred clear, and diagnostics", .run = scenarios_reactions.completedAndUnknown },
    .{ .name = "same-path restart retires the previous process and publishes saved slot keys", .run = scenarios_slots.restartedSlots },
};

comptime {
    if (cases.len != reports.browser_case_count) @compileError("browser fixture case count mismatch");
}

const ime_cases = [_]Scenario{
    .{ .name = "browser IME closes on literal slot insertion without Enter", .run = scenarios_input.browserIme },
};
