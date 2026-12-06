const std = @import("std");
const domain = @import("domain");
const ui_contract = @import("ui_contract");
const worker = @import("worker");
const r = @import("runner.zig");
const cdp = @import("cdp.zig");
const driver = @import("win.zig");
const observations = @import("observations.zig");
const fixture_unit = @import("fixture_unit.zig");
const harness = @import("../harness.zig");

const Runner = r.Runner;
const State = observations.State;
const w = driver.w;
const win_core = driver.win_core;
const uia = worker.uia_api;
const automation = worker.win_api;
const worker_frame = worker.protocol;
const equal = r.equal;
const require = r.require;

pub fn changeWindow(self: *Runner) !void {
    try self.front();
    const profile = try std.fs.path.join(self.alloc, &.{ self.output, "profile-secondary" });
    try std.fs.cwd().makeDir(profile);
    var second = try r.BrowserSession.open(
        self.alloc,
        self.browser_exe,
        self.output,
        profile,
        self.proxy_arg,
        self.report,
        &self.report.second_browser_exit,
        null,
        null,
        null,
    );
    defer second.close(&self.report.second_browser_exit, self.report);
    const other = second.child;
    const window = second.hwnd;
    defer if (other.owned(win_core.GetForegroundWindow(), r.browser_class)) {
        self.browser.activate(self.browser_hwnd, r.browser_class) catch |failure| {
            if (self.report.cleanup_error == null) self.report.cleanup_error = @errorName(failure);
        };
    };
    try require(other.pid != self.browser.pid and window != self.browser_hwnd);
    errdefer _ = self.observeOther(other, window, &second.page, "second window at failure") catch null;
    try r.waitDocument(other, window, &second.page);
    const reset = try second.page.evaluate(self.alloc, "window.fixture.reset('input', 'DESTINATION_CHAT')");
    if (reset != .bool or !reset.bool) return error.BrowserFixtureDocumentChanged;
    try focusSecondaryChat(self, other, window, &second.page);
    try self.record("verified second isolated browser window", .{ .pid = other.pid, .hwnd = driver.number(window) });

    try rejectReactionAfterForegroundChange(self, other, window, &second.page);
    // Restore the original foreground before closing the secondary window, so Windows does not choose the next foreground.
    try self.browser.activate(self.browser_hwnd, r.browser_class);
    try other.post(window, r.browser_class, w.WM_CLOSE, 0, 0);
    if (!other.waitExit(6000)) return error.SecondBrowserDidNotExit;
    try self.front();
}

fn focusSecondaryChat(self: *Runner, other: driver.Child, window: win_core.HWND, page: *cdp.Page) !void {
    try r.waitDocument(other, window, page);
    try page.bringToFront();
    const focused = "document.hasFocus() && document.activeElement?.id === 'input'";
    const initial = try page.evaluate(self.alloc, focused);
    if (initial == .bool and initial.bool) return;

    // Foreground activation can leave keyboard focus in the browser chrome.
    const client = try self.ensureUiaClient();
    var condition = try automation.textCondition(client.automation.get().?, automation.sdk.UIA_NamePropertyId, "Chat");
    defer condition.deinit();
    var poll = std.heap.ArenaAllocator.init(fixture_unit.allocator);
    defer poll.deinit();
    const Ctx = struct {
        other: driver.Child,
        window: win_core.HWND,
        page: *cdp.Page,
        client: *uia.UiaCore,
        condition: *automation.Condition,
        poll: *std.heap.ArenaAllocator,
        fn probe(ctx: @This()) !?void {
            try ctx.other.foreground(ctx.window, r.browser_class);
            _ = ctx.poll.reset(.retain_capacity);
            const value = try ctx.page.evaluate(ctx.poll.allocator(), focused);
            if (value == .bool and value.bool) return {};
            var root = try ctx.client.root(driver.number(ctx.window));
            defer root.deinit();
            var found = try automation.objectOrNull(automation.Element, "FindFirst", root.get().?, .{ automation.sdk.TreeScope_Descendants, ctx.condition });
            defer found.deinit();
            if (found.get()) |element| {
                try ctx.other.foreground(ctx.window, r.browser_class);
                try automation.check(automation.call("SetFocus", element, .{}));
            }
            return null;
        }
    };
    try harness.pollUntil(void, 3500, 25, error.FixtureChatFocusMissing, other.supervised(), Ctx{
        .other = other,
        .window = window,
        .page = page,
        .client = client,
        .condition = condition.get().?,
        .poll = &poll,
    }, Ctx.probe);
}

fn rejectReactionAfterForegroundChange(self: *Runner, other: driver.Child, window: win_core.HWND, other_page: *cdp.Page) !void {
    try self.browser.activate(self.browser_hwnd, r.browser_class);
    try self.reset(.input, "SOURCE_CHAT");
    try self.chord('Q');
    const palette = try self.app.waitWindow(ui_contract.palette_class, true, 3500);
    try self.foregroundPalette(palette);
    const start = try self.paletteReactionButton(palette);
    try require(try self.editAllowed());

    // Switch foreground to the secondary browser window, then deliver a queued start click from the background palette.
    try other.activate(window, r.browser_class);
    try other.foreground(window, r.browser_class);
    try self.app.post(palette, ui_contract.palette_class, w.WM_COMMAND, @intFromEnum(ui_contract.PaletteId.start), @bitCast(driver.number(start)));
    const overlay = try waitReactionRejectionInOtherWindow(self, other, window, palette, "a queued start from the background palette is rejected");
    try self.app.post(overlay, ui_contract.reaction_progress_class, w.WM_CLOSE, 0, 0);
    try self.waitProgressHidden(2000);

    const source = try self.observe("original browser after rejected reaction start", true);
    const destination = try self.observeOther(other, window, other_page, "foreground browser after rejected reaction start");
    try require(source.reactions.len == 0 and destination.reactions.len == 0 and source.noDelivery() and destination.noDelivery());
    try self.app.post(palette, ui_contract.palette_class, w.WM_CLOSE, 0, 0);
    try self.waitWindowHidden(palette, ui_contract.palette_class, false, 1500, error.PaletteDidNotClose);
}

fn waitReactionRejectionInOtherWindow(self: *Runner, other: driver.Child, window: win_core.HWND, palette: win_core.HWND, label: []const u8) !win_core.HWND {
    var poll = std.heap.ArenaAllocator.init(fixture_unit.allocator);
    defer poll.deinit();
    const Ctx = struct {
        runner: *Runner,
        other: driver.Child,
        window: win_core.HWND,
        palette: win_core.HWND,
        label: []const u8,
        poll: *std.heap.ArenaAllocator,
        fn probe(ctx: @This()) !?win_core.HWND {
            try ctx.other.foreground(ctx.window, r.browser_class);
            try require(win_core.IsWindowVisible(ctx.palette) != 0);
            if (ctx.runner.progress()) |overlay| {
                _ = ctx.poll.reset(.retain_capacity);
                const summary = try ctx.runner.progressTextWith(ctx.poll.allocator(), overlay);
                if (std.mem.indexOf(u8, summary, "操作先が変わったため中止しました") != null) {
                    try ctx.runner.record(ctx.label, .{ .pid = ctx.other.pid, .hwnd = driver.number(ctx.window), .text = try ctx.runner.alloc.dupe(u8, summary) });
                    return overlay;
                }
                if (std.mem.indexOf(u8, summary, "秒後に実行します") != null) return error.FixtureStaleReactionStarted;
            }
            return null;
        }
    };
    return self.pollApp(win_core.HWND, 4500, harness.default_poll_ms, error.FixtureProgressTimeout, Ctx{
        .runner = self,
        .other = other,
        .window = window,
        .palette = palette,
        .label = label,
        .poll = &poll,
    }, Ctx.probe);
}

fn waitTabChat(self: *Runner, page: *cdp.Page, label: []const u8) !State {
    return self.waitPageState(page, .tab_chat, label, 3500, error.FixtureTabNotSelected);
}

fn sameVideoTab(self: *Runner, action: enum { send, slot, reaction }) !void {
    try self.front();
    const source_page = self.page;
    if (!try driver.ownsLocalListener(self.browser, source_page.port)) return error.FixtureListenerOwnership;
    var destination = try source_page.openTab();
    defer destination.close();
    defer {
        self.page = source_page;
        self.selectTab(source_page) catch |failure| {
            if (self.report.cleanup_error == null) self.report.cleanup_error = @errorName(failure);
        };
        if (self.browser.owned(self.browser_hwnd, r.browser_class) and win_core.GetForegroundWindow() == self.browser_hwnd)
            source_page.closeTab(destination.target_id) catch |failure| {
                if (self.report.cleanup_error == null) self.report.cleanup_error = @errorName(failure);
            };
    }
    try self.front();
    try require(!equal(&source_page.target_id, &destination.target_id));
    try destination.navigate();
    try r.waitDocument(self.browser, self.browser_hwnd, &destination);
    self.page = &destination;
    try self.reset(.input, "DESTINATION_CHAT");
    try self.selectTab(source_page);
    self.page = source_page;
    try self.reset(.input, "SOURCE_CHAT");
    const original = try waitTabChat(self, source_page, "original selected tab");
    try require(original.noDelivery() and equal(original.chat, "SOURCE_CHAT") and equal(original.video, fixture_unit.original_video));
    try self.record("different CDP targets for the same owned browser HWND", .{
        .pid = self.browser.pid,
        .hwnd = driver.number(self.browser_hwnd),
        .text = try std.fmt.allocPrint(self.alloc, "{s} to {s}", .{ &source_page.target_id, &destination.target_id }),
    });
    if (action == .reaction) return rejectReactionOnNewTab(self, source_page, &destination);

    var inproc_worker = try worker.Worker.init();
    defer inproc_worker.deinit();
    const self_pid = win_core.GetCurrentProcessId();
    const hwnd = driver.number(self.browser_hwnd);
    const orig_video: worker_frame.VideoId = fixture_unit.original_video[0..11].*;
    try self.front();
    var bound = try inproc_worker.handle(self.alloc, self.alloc, .{ .hwnd = hwnd, .page = .bind, .op = .browser_context }, null, null, null);
    defer bound.deinit();
    try require(bound.isState(.ok) and equal(bound.video(), fixture_unit.original_video));
    const page_token = domain.text.hexToken32(bound.pageToken()) orelse return error.FixturePageProof;
    try self.record("in-process worker bound the original visible document", .{ .pid = self_pid });
    var focus_token: [32]u8 = undefined;
    switch (action) {
        .send => {
            var focused = try inproc_worker.handle(self.alloc, self.alloc, .{ .hwnd = hwnd, .video = orig_video, .page = .{ .token = page_token }, .op = .chat_focus }, null, null, null);
            defer focused.deinit();
            try require(focused.isState(.focused) and equal(focused.pageToken(), &page_token));
            focus_token = focused.focusToken() orelse return error.FixturePageProof;
        },
        .slot => {
            var rejected = try requestFixtureInsertion(self, &inproc_worker, .{ .token = page_token }, "unsafe\ttext");
            defer rejected.deinit();
            try require(rejected.isState(.invalid_text));
            const unchanged = try self.observe("an existing body with an editing key is rejected before sending", false);
            try require(unchanged.noDelivery() and equal(unchanged.chat, "SOURCE_CHAT"));
        },
        .reaction => unreachable,
    }

    try self.selectTab(&destination);
    self.page = &destination;
    const selected = try waitTabChat(self, &destination, "second tab selected with the same video and URL");
    try require(selected.noDelivery() and equal(selected.chat, "DESTINATION_CHAT") and equal(selected.video, fixture_unit.original_video));
    if (action == .send) {
        const enter_req: worker_frame.TypedRequest = .{
            .hwnd = hwnd,
            .video = orig_video,
            .page = .{ .token = page_token },
            .op = .{ .verify_and_enter = .{ .focus_token = focus_token } },
        };
        var refused = try inproc_worker.handle(self.alloc, self.alloc, enter_req, null, null, null);
        defer refused.deinit();
        try require(refused.isState(.changed) and refused.pageToken().len == 0);
        try self.record("Enter commit rejects the other tab using the original input proof", .{ .pid = self_pid });
        try self.selectTab(source_page);
        const shown = try waitTabChat(self, source_page, "the original tab is shown again without preparing a new Enter");
        try require(shown.noDelivery() and equal(shown.chat, "SOURCE_CHAT"));
        var replay = try inproc_worker.handle(self.alloc, self.alloc, enter_req, null, null, null);
        defer replay.deinit();
        try require(replay.isState(.wrong_input) and replay.pageToken().len == 0);
        try self.record("reselecting the original tab does not restore the consumed input proof", .{ .pid = self_pid });
        try self.selectTab(&destination);
        _ = try waitTabChat(self, &destination, "the second tab is shown again after the refused Enter attempts");
    } else {
        var rejected_input = try requestFixtureInsertion(self, &inproc_worker, .{ .token = page_token }, fixture_unit.alpha);
        defer rejected_input.deinit();
        try require(rejected_input.isState(.changed) and rejected_input.pageToken().len == 0);
        try self.record("input commit rejects the other tab using the original input proof", .{ .pid = self_pid });
    }
    var baseline = try inproc_worker.handle(self.alloc, self.alloc, .{ .hwnd = hwnd, .video = orig_video, .op = .chat_focus }, null, null, null);
    defer baseline.deinit();
    try require(baseline.isState(.focused) and baseline.pageToken().len == 0);
    try self.record("HWND and video alone approve the new tab", .{ .pid = self_pid, .text = try self.alloc.dupe(u8, @tagName(baseline.stateKind())) });
    var verified = try inproc_worker.handle(self.alloc, self.alloc, .{ .hwnd = hwnd, .video = orig_video, .page = .{ .token = page_token }, .op = .chat_focus }, null, null, null);
    defer verified.deinit();
    try require(verified.isState(.changed) and equal(verified.video(), fixture_unit.original_video) and verified.pageToken().len == 0);
    try self.record("original document proof rejects the other tab before input", .{ .pid = self_pid, .text = try self.alloc.dupe(u8, @tagName(verified.stateKind())) });
    const source = try self.observeOther(self.browser, self.browser_hwnd, source_page, "original document after rejected verification");
    const target = try self.observe("destination document after rejected verification", false);
    try require(!source.visible and source.noDelivery() and equal(source.chat, "SOURCE_CHAT") and equal(source.url, cdp.fixture_url));
    try require(target.visible and target.noDelivery() and equal(target.chat, "DESTINATION_CHAT") and equal(target.search, "KEEP"));

    if (action == .send) {
        inproc_worker.deinit();
        inproc_worker = try worker.Worker.init();
        var restarted = try inproc_worker.handle(self.alloc, self.alloc, .{ .hwnd = hwnd, .video = orig_video, .page = .{ .token = page_token }, .op = .chat_focus }, null, null, null);
        defer restarted.deinit();
        try require(restarted.isState(.changed) and restarted.pageToken().len == 0);
        try self.record("an old page proof is rejected after worker restart", .{ .pid = self_pid, .text = try self.alloc.dupe(u8, @tagName(restarted.stateKind())) });

        _ = try waitTabChat(self, &destination, "confirm the destination before pressing the fresh Enter shortcut");
        try self.chord('E');
        _ = try self.waitState(.enter, "fresh Enter shortcut delivered in the new tab", 3500);
        win_core.Sleep(150);
        const positive = try self.observe("fresh explicit Enter was delivered exactly once", false);
        try require(positive.visible and positive.count("Enter") == 1 and positive.count("input") == 0 and equal(positive.chat, "DESTINATION_CHAT"));
        var releases: usize = 0;
        for (positive.events) |event| {
            if (equal(event.type, "keyup") and equal(event.key orelse "", "Enter")) releases += 1;
        }
        try require(releases == 1);
    } else {
        try self.reset(.input, "");
        _ = try waitTabChat(self, &destination, "confirm the destination before pressing the fresh slot shortcut");
        try self.chord('3');
        _ = try self.waitState(.{ .chat = fixture_unit.alpha }, "fresh slot shortcut delivered in the new tab", 3500);
        win_core.Sleep(150);
        const positive = try self.observe("fresh slot inserted without Enter in the new tab", false);
        try require(positive.visible and positive.count("input") > 0 and positive.noEnter() and equal(positive.chat, fixture_unit.alpha));
    }
    const untouched = try self.observeOther(self.browser, self.browser_hwnd, source_page, "original tab remains untouched after a new shortcut");
    try require(!untouched.visible and untouched.noDelivery() and equal(untouched.chat, "SOURCE_CHAT"));
}

fn requestFixtureInsertion(self: *Runner, worker_inst: *worker.Worker, page: worker_frame.PageTarget, body: []const u8) !worker_frame.Reply {
    return worker_inst.handle(self.alloc, self.alloc, .{
        .hwnd = driver.number(self.browser_hwnd),
        .video = fixture_unit.original_video[0..11].*,
        .page = page,
        .op = .{ .verify_and_insert = .{ .text = body } },
    }, null, null, null);
}

pub fn sameVideoTabSend(self: *Runner) !void {
    try sameVideoTab(self, .send);
}

pub fn sameVideoTabSlot(self: *Runner) !void {
    try sameVideoTab(self, .slot);
}

fn rejectReactionOnNewTab(self: *Runner, source: *cdp.Page, destination: *cdp.Page) !void {
    const setup = "window.fixture.resetReactions() && window.fixture.showReactions(true)";
    try self.action(setup);
    const ready = try destination.evaluate(self.alloc, setup);
    try require(ready == .bool and ready.bool);
    try self.chord('Q');
    const palette = try self.app.waitWindow(ui_contract.palette_class, true, 3500);
    try self.foregroundPalette(palette);
    const start = try self.paletteReactionButton(palette);
    if (w.PostMessageW(start, w.BM_CLICK, 0, 0) == 0) return error.FixtureWindowMessage;
    _ = try self.waitReactionPhase(.sending, "palette starts the owned original tab countdown", 4000);
    try self.selectTab(destination);
    self.page = destination;
    _ = try waitTabChat(self, destination, "new tab is active before the original countdown expires");
    const finished = try self.waitReactionFinished(.changed, "stale reaction stops on the same video in the other tab", 6500);
    try require(finished.snapshot.completed == 0);
    const original = try self.observeOther(self.browser, self.browser_hwnd, source, "original tab received no reaction");
    const replacement = try self.observe("replacement tab received no reaction from the old request", false);
    try require(!original.visible and replacement.visible and equal(original.video, fixture_unit.original_video) and equal(replacement.video, fixture_unit.original_video));
    try require(original.reactions.len == 0 and replacement.reactions.len == 0 and original.noDelivery() and replacement.noDelivery());
}

pub fn sameVideoTabReaction(self: *Runner) !void {
    try sameVideoTab(self, .reaction);
}
