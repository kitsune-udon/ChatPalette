const std = @import("std");
const r = @import("runner.zig");
const Runner = r.Runner;
const State = r.State;
const cdp = r.cdp;
const driver = r.driver;
const sdk = r.sdk;
const automation = r.automation;
const transport = r.transport;
const keyboard_io = r.keyboard_io;
const FieldName = r.worker_frame.FieldName;
const equal = r.equal;
const require = r.require;

const pipePump = transport.signalPump;

fn faultDuringFocus(self: *Runner, fault: enum { video, chat }) !State {
    try self.reset(.search, "SOURCE_CHAT");
    defer self.fixtureAction("window.fixture.restore()") catch |failure| {
        if (self.report.cleanup_error == null) self.report.cleanup_error = @errorName(failure);
    };
    try self.action(switch (fault) {
        .video => "window.fixture.armFocusFault('video')",
        .chat => "window.fixture.armFocusFault('chat')",
    });
    {
        try self.front();
        var paused = try driver.Paused.init(self.app);
        defer paused.unpause();
        try self.record("owned worker paused while focus, input, and Enter are queued", .{ .pid = paused.pid });
        try self.chord('F');
        try self.chord('3');
        try self.chord('E');
        sdk.Sleep(125);
        const before = try self.observe("before worker resumes", false);
        try require(equal(before.active, "search") and equal(before.video, r.original_video) and equal(before.chat, "SOURCE_CHAT") and before.noDelivery());
    }
    const marker = switch (fault) {
        .video => "video_replaced",
        .chat => "chat_replaced",
    };
    const changed = try self.waitState(.{ .event = marker }, "DOM changes target inside candidate's chat-focus action", 5000);
    try require(changed.count(marker) == 1 and changed.noDelivery());
    // Wait for the queued operations to settle, plus a short margin to verify no trailing delivery.
    try self.waitUntilEditableAnyForeground(r.context_completion_ms);
    sdk.Sleep(400);
    const after = try self.observe("after the queued actions had time to run", false);
    try require(after.count(marker) == 1 and after.noDelivery() and equal(after.search, "KEEP"));
    return after;
}

pub fn changeVideo(self: *Runner) !void {
    const after = try faultDuringFocus(self, .video);
    try require(equal(after.video, r.changed_video) and equal(after.chat, "SOURCE_CHAT"));
}

pub fn changeChat(self: *Runner) !void {
    const after = try faultDuringFocus(self, .chat);
    try require(equal(after.video, r.original_video) and equal(after.active, "input") and
        equal(after.chat, "REPLACEMENT") and equal(after.retired_chat orelse "", "SOURCE_CHAT"));
}

pub fn changeWindow(self: *Runner) !void {
    try self.front();
    const profile = try std.fs.path.join(self.alloc, &.{ self.output, "profile-secondary" });
    try std.fs.cwd().makeDir(profile);
    const other = try r.startBrowser(self.alloc, self.browser_exe, self.output, profile, self.proxy_arg);
    defer other.deinit();
    defer r.closeChild(other, r.browser_class, &self.report.second_browser_exit, self.report);
    defer if (other.owned(sdk.GetForegroundWindow(), r.browser_class)) {
        self.browser.activate(self.browser_hwnd, r.browser_class) catch |failure| {
            if (self.report.cleanup_error == null) self.report.cleanup_error = @errorName(failure);
        };
    };
    const window = try other.waitWindow(r.browser_class, true, 10000);
    try require(other.pid != self.browser.pid and window != self.browser_hwnd);
    const port = try r.debuggingPort(self.alloc, other, profile);
    var attempts: u32 = 0;
    var other_page = try r.waitPage(other, window, port, &attempts);
    defer other_page.close();
    errdefer _ = self.observeOther(other, window, &other_page, "second window at failure") catch null;
    try other_page.navigate();
    try other.activate(window, r.browser_class);
    try r.waitDocument(other, window, &other_page);
    const reset = try other_page.evaluate(self.alloc, "window.fixture.reset('input', 'DESTINATION_CHAT')");
    if (reset != .bool or !reset.bool) return error.BrowserFixtureDocumentChanged;
    try focusSecondaryChat(self, other, window, &other_page);
    try self.record("verified second isolated browser window", .{ .pid = other.pid, .hwnd = driver.number(window) });

    try self.browser.activate(self.browser_hwnd, r.browser_class);
    try self.reset(.input, "SOURCE_CHAT");
    {
        try self.front();
        var paused = try driver.Paused.init(self.app);
        defer paused.unpause();
        try self.record("owned worker paused before original-window requests", .{ .pid = paused.pid });
        try self.chord('3');
        try self.chord('E');
        sdk.Sleep(125);
        const before = try self.observe("before the other window takes foreground", false);
        try require(before.noDelivery() and equal(before.chat, "SOURCE_CHAT") and equal(before.video, r.original_video));
        try self.front();
        try other.activate(window, r.browser_class);
        try other.foreground(window, r.browser_class);
        try self.record("second browser foreground before worker resumes", .{ .pid = other.pid, .hwnd = driver.number(window) });
    }
    try self.waitUntilEditableAnyForeground(r.context_completion_ms);
    sdk.Sleep(400);
    try other.foreground(window, r.browser_class);
    const source = try self.observe("original window in background after worker resumes", true);
    const destination = try self.observeOther(other, window, &other_page, "second window after worker resumes");
    try other.foreground(window, r.browser_class);
    try require(source.noDelivery() and equal(source.chat, "SOURCE_CHAT") and equal(source.search, "KEEP"));
    try require(destination.noDelivery() and equal(destination.chat, "DESTINATION_CHAT") and equal(destination.search, "KEEP"));
    try rejectOldKeyRelease(self, other, window, &other_page);
    try rejectReactionAfterForegroundChange(self, other, window, &other_page);
    // Restore the original foreground before closing the secondary window, so Windows does not choose the next foreground.
    try self.browser.activate(self.browser_hwnd, r.browser_class);
    try other.post(window, r.browser_class, sdk.WM_CLOSE, 0, 0);
    if (!other.waitExit(6000)) return error.SecondBrowserDidNotExit;
    try self.front();
}

fn rejectOldKeyRelease(self: *Runner, other: driver.Child, window: sdk.HWND, other_page: *cdp.Page) !void {
    try self.browser.activate(self.browser_hwnd, r.browser_class);
    try self.waitUntilEditable();
    try self.reset(.input, "SOURCE_CHAT");
    {
        var paused = try driver.Paused.init(self.app);
        defer paused.unpause();
        try self.chord('3');
        const started = sdk.GetTickCount64() + 1250;
        while (try self.editAllowed()) {
            try self.front();
            if (sdk.GetTickCount64() >= started) return error.FixtureOperationDidNotStart;
            sdk.Sleep(15);
        }
        // W owns its release in the original window even if the modifiers go up first.
        try self.keys(&.{ sdk.VK_LCONTROL, sdk.VK_LMENU, 'W', -sdk.VK_LMENU, -sdk.VK_LCONTROL });
        try other.activate(window, r.browser_class);
        try focusSecondaryChat(self, other, window, other_page);
        const keys: []const i16 = &.{ sdk.VK_LCONTROL, sdk.VK_LMENU, 'E', -'E', -sdk.VK_LMENU, -sdk.VK_LCONTROL, -'W' };
        try self.record("new window releases its Enter shortcut before the old window's held W", .{ .pid = other.pid, .hwnd = driver.number(window), .keys = keys });
        try self.keyboard.send(other, window, r.browser_class, keys);
        sdk.Sleep(80);
        const before = try self.observeOther(other, window, other_page, "new window before the blocked request returns");
        try require(before.noDelivery() and !try self.editAllowed());
    }

    const deadline = sdk.GetTickCount64() + 5000;
    while (true) {
        try other.foreground(window, r.browser_class);
        if (!other.owned(window, r.browser_class)) return error.FixtureWindowOwnership;
        var poll_arena = std.heap.ArenaAllocator.init(r.allocator);
        defer poll_arena.deinit();
        const poll_alloc = poll_arena.allocator();
        const value = try other_page.evaluate(poll_alloc, "window.fixture.state()");
        const state = try std.json.parseFromValueLeaky(State, poll_alloc, value, .{});
        try require(state.count("input") == 0 and state.count("Backspace") == 0 and equal(state.chat, "DESTINATION_CHAT"));
        var enter_released = false;
        for (state.events) |event| {
            if (!equal(event.type, "keyup")) continue;
            const key = event.key orelse "";
            try require(!std.ascii.eqlIgnoreCase(key, "w"));
            if (equal(key, "Enter")) enter_released = true;
        }
        if (enter_released and try self.editAllowed()) {
            const owned = try std.json.parseFromValueLeaky(State, self.alloc, value, .{});
            try self.record("new window after the old key release", .{ .pid = other.pid, .hwnd = driver.number(window), .state = owned });
            try require(owned.count("Enter") == 1 and equal(owned.active, "input"));
            break;
        }
        if (sdk.GetTickCount64() >= deadline) return error.FixtureNewWindowEnterMissing;
        sdk.Sleep(30);
    }
    const source = try self.observe("old window after its captured W is discarded", true);
    try require(source.noDelivery() and source.count("Backspace") == 0 and equal(source.chat, "SOURCE_CHAT"));
    const reset = try other_page.evaluate(self.alloc, "window.fixture.reset('input', 'DESTINATION_CHAT')");
    try require(reset == .bool and reset.bool);
    try self.browser.activate(self.browser_hwnd, r.browser_class);
    try self.reset(.input, "SOURCE_CHAT");
}

fn focusSecondaryChat(self: *Runner, other: driver.Child, window: sdk.HWND, page: *cdp.Page) !void {
    try r.waitDocument(other, window, page);
    try page.bringToFront();
    const focused = "document.hasFocus() && document.activeElement?.id === 'input'";
    const initial = try page.evaluate(self.alloc, focused);
    if (initial == .bool and initial.bool) return;

    // Foreground activation can leave keyboard focus in the browser chrome.
    const client = try self.ensureUiaClient();
    const condition = try automation.textCondition(client.automation.get().?, automation.sdk.UIA_NamePropertyId, "Chat");
    defer automation.release(condition);
    const deadline = sdk.GetTickCount64() + 3500;
    while (sdk.GetTickCount64() < deadline) {
        try other.foreground(window, r.browser_class);
        var poll = std.heap.ArenaAllocator.init(r.allocator);
        defer poll.deinit();
        const value = try page.evaluate(poll.allocator(), focused);
        if (value == .bool and value.bool) return;
        var root = try client.root(driver.number(window));
        defer root.deinit();
        if (try automation.objectOrNull(automation.Element, "FindFirst", root.get().?, .{ automation.sdk.TreeScope_Descendants, condition })) |element| {
            defer automation.release(element);
            try other.foreground(window, r.browser_class);
            try automation.check(automation.call("SetFocus", element, .{}));
        }
        sdk.Sleep(30);
    }
    return error.FixtureChatFocusMissing;
}

fn rejectReactionAfterForegroundChange(self: *Runner, other: driver.Child, window: sdk.HWND, other_page: *cdp.Page) !void {
    try self.browser.activate(self.browser_hwnd, r.browser_class);
    try self.chord('Q');
    const palette = try self.app.waitWindow(r.palette_class, true, 3500);
    try self.foregroundPalette(palette);
    const start = try self.paletteReactionButton(palette);
    try require(try self.editAllowed());

    {
        var paused = try driver.Paused.init(self.app);
        defer paused.unpause();
        try self.app.foreground(palette, r.palette_class);
        if (sdk.PostMessageW(start, sdk.BM_CLICK, 0, 0) == 0) return error.FixtureWindowMessage;
        const until = sdk.GetTickCount64() + 2000;
        while (try self.editAllowed()) {
            try self.app.foreground(palette, r.palette_class);
            if (sdk.GetTickCount64() >= until) return error.FixtureReactionRequestDidNotStart;
            sdk.Sleep(20);
        }
        try require(self.progress() == null);
        try self.record("operation is waiting for its paused worker before countdown", .{ .pid = paused.pid });
        try other.activate(window, r.browser_class);
        try other.foreground(window, r.browser_class);
        try self.record("another owned browser has foreground before the reaction reply", .{ .pid = other.pid, .hwnd = driver.number(window) });
    }
    const closeOverlay = struct {
        fn run(runner: *Runner, overlay: sdk.HWND) !void {
            try runner.app.post(overlay, r.overlay_class, sdk.WM_CLOSE, 0, 0);
            const deadline = sdk.GetTickCount64() + 2000;
            while (runner.progress() != null) {
                if (sdk.GetTickCount64() >= deadline) return error.FixtureProgressDidNotHide;
                sdk.Sleep(20);
            }
        }
    }.run;
    const first_result = try waitReactionRejectionInOtherWindow(self, other, window, palette, "reaction started from the palette rejects foreground change during its request");
    try closeOverlay(self, first_result);

    try other.foreground(window, r.browser_class);
    // A click notification can still be in the palette's message queue after it loses foreground.
    try self.app.post(palette, r.palette_class, sdk.WM_COMMAND, r.reaction_start_id, @bitCast(driver.number(start)));
    const second_result = try waitReactionRejectionInOtherWindow(self, other, window, palette, "a queued start from the background palette is rejected");
    try closeOverlay(self, second_result);
    const source = try self.observe("original browser after both rejected reaction starts", true);
    const destination = try self.observeOther(other, window, other_page, "foreground browser after both rejected reaction starts");
    try require(source.reactions.len == 0 and destination.reactions.len == 0 and source.noDelivery() and destination.noDelivery());
    try self.app.post(palette, r.palette_class, sdk.WM_CLOSE, 0, 0);
    const palette_closed = sdk.GetTickCount64() + 1500;
    while (sdk.IsWindowVisible(palette) != 0) {
        if (sdk.GetTickCount64() >= palette_closed) return error.PaletteDidNotClose;
        sdk.Sleep(20);
    }
}

fn waitReactionRejectionInOtherWindow(self: *Runner, other: driver.Child, window: sdk.HWND, palette: sdk.HWND, label: []const u8) !sdk.HWND {
    const until = sdk.GetTickCount64() + 4500;
    while (sdk.GetTickCount64() < until) {
        try other.foreground(window, r.browser_class);
        try require(sdk.IsWindowVisible(palette) != 0);
        if (self.progress()) |overlay| {
            var poll = std.heap.ArenaAllocator.init(r.allocator);
            defer poll.deinit();
            const summary = try self.progressTextWith(poll.allocator(), overlay);
            if (std.mem.indexOf(u8, summary, "操作先が変わったため中止しました") != null) {
                try self.record(label, .{ .pid = other.pid, .hwnd = driver.number(window), .text = try self.alloc.dupe(u8, summary) });
                return overlay;
            }
            if (std.mem.indexOf(u8, summary, "秒後に実行します") != null) return error.FixtureStaleReactionStarted;
        }
        sdk.Sleep(20);
    }
    return error.FixtureProgressTimeout;
}

fn waitTabChat(self: *Runner, page: *cdp.Page, label: []const u8) !State {
    const until = sdk.GetTickCount64() + 3500;
    while (sdk.GetTickCount64() < until) {
        try self.front();
        if (!self.browser.owned(self.browser_hwnd, r.browser_class)) return error.FixtureWindowOwnership;
        var poll_arena = std.heap.ArenaAllocator.init(r.allocator);
        defer poll_arena.deinit();
        const poll_alloc = poll_arena.allocator();
        const value = try page.evaluate(poll_alloc, "window.fixture.state()");
        const state = try std.json.parseFromValueLeaky(State, poll_alloc, value, .{});
        if (state.visible and state.focused and equal(state.active, "input") and equal(state.url, cdp.fixture_url)) {
            const owned = try std.json.parseFromValueLeaky(State, self.alloc, value, .{});
            try self.record(label, .{ .pid = self.browser.pid, .hwnd = driver.number(self.browser_hwnd), .state = owned });
            return owned;
        }
        sdk.Sleep(30);
    }
    return error.FixtureTabNotSelected;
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
        if (self.browser.owned(self.browser_hwnd, r.browser_class) and sdk.GetForegroundWindow() == self.browser_hwnd)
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
    try require(original.noDelivery() and equal(original.chat, "SOURCE_CHAT") and equal(original.video, r.original_video));
    try self.record("different CDP targets for the same owned browser HWND", .{
        .pid = self.browser.pid,
        .hwnd = driver.number(self.browser_hwnd),
        .text = try std.fmt.allocPrint(self.alloc, "{s} to {s}", .{ &source_page.target_id, &destination.target_id }),
    });
    if (action == .reaction) return rejectReactionOnNewTab(self, source_page, &destination);

    var pipe_worker: transport.Client = .{};
    defer pipe_worker.stop() catch |failure| {
        if (self.report.cleanup_error == null) self.report.cleanup_error = @errorName(failure);
    };
    const executable = try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, self.app.path);
    const hwnd = driver.number(self.browser_hwnd);
    try self.front();
    const bound = try pipe_worker.request(self.alloc, executable, .browser_context, hwnd, "", &.{.{ .name = FieldName.page_token, .value = "bind" }}, pipePump);
    defer bound.deinit();
    try require(bound.is("ok") and equal(bound.field(FieldName.video), r.original_video));
    const page_token = r.domain.text.hexToken32(bound.field(FieldName.page_token)) orelse return error.FixturePageProof;
    try self.record("named-pipe worker bound the original visible document", .{ .pid = sdk.GetProcessId(pipe_worker.process) });
    const scoped = [_]transport.Field{.{ .name = FieldName.page_token, .value = &page_token }};
    const confirmed = try pipe_worker.request(self.alloc, executable, .verify_input, hwnd, r.original_video, &scoped, pipePump);
    defer confirmed.deinit();
    try require(confirmed.is("ok") and equal(confirmed.field(FieldName.detail), "chat") and equal(confirmed.field(FieldName.page_token), &page_token));

    if (action == .slot) {
        const rejected = try requestFixtureInsertion(self, &pipe_worker, executable, scoped[0], "unsafe\ttext");
        defer rejected.deinit();
        try require(rejected.is("invalid_text"));
        const unchanged = try self.observe("an existing body with an editing key is rejected before sending", false);
        try require(unchanged.noDelivery() and equal(unchanged.chat, "SOURCE_CHAT"));
        const prepared = try pipe_worker.request(self.alloc, executable, .verify_input, hwnd, r.original_video, &scoped, pipePump);
        defer prepared.deinit();
        try require(prepared.is("ok") and equal(prepared.field(FieldName.page_token), &page_token));
    }

    try self.selectTab(&destination);
    self.page = &destination;
    const selected = try waitTabChat(self, &destination, "second tab selected with the same video and URL");
    try require(selected.noDelivery() and equal(selected.chat, "DESTINATION_CHAT") and equal(selected.video, r.original_video));
    if (action == .send) {
        var cancellation = try keyboard_io.Cancellation.create();
        defer cancellation.close();
        const enter_fields = [_]transport.Field{
            scoped[0],
            .{ .name = FieldName.cancel_token, .value = &cancellation.token },
        };
        const refused = try pipe_worker.request(self.alloc, executable, .chat_enter, hwnd, r.original_video, &enter_fields, pipePump);
        defer refused.deinit();
        try require(refused.is("changed") and refused.field(FieldName.page_token).len == 0);
        try self.record("Enter commit rejects the other tab using the original input proof", .{ .pid = sdk.GetProcessId(pipe_worker.process) });
        try self.selectTab(source_page);
        const shown = try waitTabChat(self, source_page, "the original tab is shown again without preparing a new Enter");
        try require(shown.noDelivery() and equal(shown.chat, "SOURCE_CHAT"));
        const replay = try pipe_worker.request(self.alloc, executable, .chat_enter, hwnd, r.original_video, &enter_fields, pipePump);
        defer replay.deinit();
        try require(replay.is("changed") and replay.field(FieldName.page_token).len == 0);
        try self.record("reselecting the original tab does not restore the consumed input proof", .{ .pid = sdk.GetProcessId(pipe_worker.process) });
        try self.selectTab(&destination);
        _ = try waitTabChat(self, &destination, "the second tab is shown again after the refused Enter attempts");
    } else {
        const rejected_input = try requestFixtureInsertion(self, &pipe_worker, executable, scoped[0], r.alpha);
        defer rejected_input.deinit();
        try require(rejected_input.is("changed") and rejected_input.field(FieldName.page_token).len == 0);
        try self.record("input commit rejects the other tab using the original input proof", .{ .pid = sdk.GetProcessId(pipe_worker.process) });
    }
    const baseline = try pipe_worker.request(self.alloc, executable, .verify_input, hwnd, r.original_video, &.{}, pipePump);
    defer baseline.deinit();
    try require(baseline.is("ok") and equal(baseline.field(FieldName.detail), "chat") and baseline.field(FieldName.page_token).len == 0);
    try self.record("HWND and video alone approve the new tab", .{ .pid = sdk.GetProcessId(pipe_worker.process), .text = try self.alloc.dupe(u8, baseline.field(FieldName.state)) });
    const verified = try pipe_worker.request(self.alloc, executable, .verify_input, hwnd, r.original_video, &scoped, pipePump);
    defer verified.deinit();
    try require(verified.is("changed") and equal(verified.field(FieldName.video), r.original_video) and verified.field(FieldName.page_token).len == 0);
    try self.record("original document proof rejects the other tab before input", .{ .pid = sdk.GetProcessId(pipe_worker.process), .text = try self.alloc.dupe(u8, verified.field(FieldName.state)) });
    const source = try self.observeOther(self.browser, self.browser_hwnd, source_page, "original document after rejected verification");
    const target = try self.observe("destination document after rejected verification", false);
    try require(!source.visible and source.noDelivery() and equal(source.chat, "SOURCE_CHAT") and equal(source.url, cdp.fixture_url));
    try require(target.visible and target.noDelivery() and equal(target.chat, "DESTINATION_CHAT") and equal(target.search, "KEEP"));

    if (action == .send) {
        try pipe_worker.stop();
        const restarted = try pipe_worker.request(self.alloc, executable, .verify_input, hwnd, r.original_video, &scoped, pipePump);
        defer restarted.deinit();
        try require(restarted.is("changed") and restarted.field(FieldName.page_token).len == 0);
        try self.record("an old page proof is rejected after worker restart", .{ .pid = sdk.GetProcessId(pipe_worker.process), .text = try self.alloc.dupe(u8, restarted.field(FieldName.state)) });

        _ = try waitTabChat(self, &destination, "confirm the destination before pressing the fresh Enter shortcut");
        try self.chord('E');
        _ = try self.waitState(.enter, "fresh Enter shortcut delivered in the new tab", 3500);
        sdk.Sleep(150);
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
        _ = try self.waitState(.{ .chat = r.alpha }, "fresh slot shortcut delivered in the new tab", 3500);
        sdk.Sleep(150);
        const positive = try self.observe("fresh slot inserted without Enter in the new tab", false);
        try require(positive.visible and positive.count("input") > 0 and positive.count("Enter") == 0 and equal(positive.chat, r.alpha));
        for (positive.events) |event| try require(!(equal(event.type, "keyup") and equal(event.key orelse "", "Enter")));
    }
    const untouched = try self.observeOther(self.browser, self.browser_hwnd, source_page, "original tab remains untouched after a new shortcut");
    try require(!untouched.visible and untouched.noDelivery() and equal(untouched.chat, "SOURCE_CHAT"));
}

fn requestFixtureInsertion(self: *Runner, worker: *transport.Client, executable: [:0]const u16, scope: transport.Field, body: []const u8) !transport.Reply {
    var cancellation = try keyboard_io.Cancellation.create();
    defer cancellation.close();
    var payload = try keyboard_io.Payload.create(&cancellation.token, body);
    defer payload.close();
    var buffer: [20]u8 = undefined;
    const size = try std.fmt.bufPrint(&buffer, "{d}", .{body.len});
    return worker.request(self.alloc, executable, .input_insert, driver.number(self.browser_hwnd), r.original_video, &.{
        scope,
        .{ .name = FieldName.cancel_token, .value = &cancellation.token },
        .{ .name = FieldName.payload_bytes, .value = size },
    }, pipePump);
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
    const palette = try self.app.waitWindow(r.palette_class, true, 3500);
    try self.foregroundPalette(palette);
    const start = try self.paletteReactionButton(palette);
    if (sdk.PostMessageW(start, sdk.BM_CLICK, 0, 0) == 0) return error.FixtureWindowMessage;
    _ = try self.waitProgress("秒後に実行します", "palette starts the owned original tab countdown", 4000);
    try self.selectTab(destination);
    self.page = destination;
    _ = try waitTabChat(self, destination, "new tab is active before the original countdown expires");
    const reason = try self.waitProgress("タブが変わったため中止しました", "stale reaction stops on the same video in the other tab", 6500);
    try require(std.mem.indexOf(u8, reason, "0 /") != null);
    const original = try self.observeOther(self.browser, self.browser_hwnd, source, "original tab received no reaction");
    const replacement = try self.observe("replacement tab received no reaction from the old request", false);
    try require(!original.visible and replacement.visible and equal(original.video, r.original_video) and equal(replacement.video, r.original_video));
    try require(original.reactions.len == 0 and replacement.reactions.len == 0 and original.noDelivery() and replacement.noDelivery());
}

pub fn sameVideoTabReaction(self: *Runner) !void {
    try sameVideoTab(self, .reaction);
}
