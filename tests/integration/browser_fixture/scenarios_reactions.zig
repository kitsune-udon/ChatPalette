const std = @import("std");
const r = @import("runner.zig");
const Runner = r.Runner;
const ui_contract = r.ui_contract;
const sqlite = r.sqlite;
const fixture_browser = r.fixture_browser;
const driver = r.driver;
const sdk = r.sdk;
const equal = r.equal;
const require = r.require;

// These are user-visible choices. Keep them independent of the application's option table.
const expected_intervals = [_]u32{ 0, 25, 50, 100, 150, 200, 250, 500, 1000 };
const reaction_buttons = [_][]const u8{ "fixture-heart", "fixture-smile", "fixture-party", "fixture-wow", "fixture-hundred" };

pub fn register(self: *Runner) !void {
    try self.action("window.fixture.resetReactions() && window.fixture.showReactions(false)");
    try self.reactionMenu(.register);
    _ = try self.waitProgress("登録を待っています", "registration starts with buttons hidden", 5000);
    try self.pointToButton("Show reactions");
    sdk.Sleep(1300);
    const overlay = self.progress() orelse return error.FixtureProgressMissing;
    if (sdk.IsWindowEnabled(sdk.GetDlgItem(overlay, ui_contract.reaction_progress_stop_id)) == 0) return error.FixtureRegistrationDidNotRetry;
    _ = try self.waitProgress("登録を待っています", "registration retries", 2000);
    try self.action("window.fixture.showReactions(true)");
    try self.pointToButton("Heart");
    _ = try self.waitProgress("登録しました", "registration saved", 5000);
    try require((try self.observe("no registration operations", false)).reactions.len == 0);

    const path = try std.fs.path.join(self.alloc, &.{ self.output, "candidate", r.database });
    const saved = try registrationPayload(self.alloc, path, try fixture_browser.Browser.fromPath(self.browser_exe));
    try self.action("(document.getElementById('fixture-heart').setAttribute('aria-label', 'ハート'), true)");
    {
        // A competing write transaction leaves the committed registration available to readers.
        var lock = try sqlite.Connection.open(self.alloc, path, .read_write);
        defer lock.close();
        try lock.exec("BEGIN IMMEDIATE");
        defer lock.rollback();
        try self.reactionMenu(.register);
        _ = try self.waitProgress("登録を待っています", "capture with the database locked", 5000);
        try self.pointToButton("ハート");
        _ = try self.waitProgress("以前の登録を保持しています", "save failure preserves registration", 6000);
    }
    const detail = try self.reactionDocument(.last_result, "database lock was reported after capture");
    try require(std.mem.indexOf(u8, detail, "DatabaseLocked") != null);
    try require(equal(saved, try registrationPayload(self.alloc, path, try fixture_browser.Browser.fromPath(self.browser_exe))));
    try require((try self.observe("no reaction from the failed capture", false)).reactions.len == 0);
    try self.action("(document.getElementById('fixture-heart').setAttribute('aria-label', 'Heart'), true)");
    try diagnosisWhileRegistering(self);
}

fn diagnosisWhileRegistering(self: *Runner) !void {
    try self.reset(.input, "KEEP_CHAT");
    try self.action("window.fixture.resetReactions() && window.fixture.showReactions(false)");
    try self.reactionMenu(.register);
    _ = try self.waitProgress("登録を待っています", "registration is pending before opening diagnostics", 5000);
    try self.app.post(self.host, r.host_class, sdk.WM_COMMAND, r.diagnostics_command, 0);
    const dialog = try self.app.waitWindow(r.document_class, true, 3000);
    errdefer self.app.post(dialog, r.document_class, sdk.WM_CLOSE, 0, 0) catch {};
    try require(equal(try driver.text(self.alloc, self.app, dialog), "診断情報"));
    try self.front();
    try require(!try self.editAllowed());
    const edit = sdk.GetDlgItem(dialog, ui_contract.document_edit_id);
    const waiting = try driver.text(self.alloc, self.app, edit);
    try require(std.mem.indexOf(u8, waiting, "(waiting)") != null);
    try self.record("visible diagnostics while registration waits", .{ .text = waiting, .pid = self.app.pid, .hwnd = driver.number(dialog) });

    const sequence = sdk.GetClipboardSequenceNumber();
    try self.app.post(dialog, r.document_class, sdk.WM_COMMAND, ui_contract.document_copy_id, 0);
    const copy_until = sdk.GetTickCount64() + 2000;
    while (sdk.GetClipboardSequenceNumber() == sequence or sdk.OpenClipboard(null) == 0) {
        if (sdk.GetTickCount64() >= copy_until) return error.FixtureDiagnosticCopyUnavailable;
        sdk.Sleep(20);
    }
    {
        defer _ = sdk.CloseClipboard();
        const data = sdk.GetClipboardData(sdk.CF_UNICODETEXT) orelse return error.FixtureClipboardTextMissing;
        const locked = sdk.GlobalLock(data) orelse return error.FixtureClipboardTextUnavailable;
        defer _ = sdk.GlobalUnlock(data);
        const units: [*:0]const u16 = @ptrCast(@alignCast(locked));
        const copied = try std.unicode.utf16LeToUtf8Alloc(self.alloc, std.mem.span(units));
        try require(equal(copied, waiting));
    }
    try self.front();
    try require(!try self.editAllowed());

    try self.app.activate(dialog, r.document_class);
    const stop_until = sdk.GetTickCount64() + 4000;
    while (!try self.editAllowed()) {
        if (sdk.GetTickCount64() >= stop_until) return error.FixtureRegistrationIgnoredForegroundChange;
        sdk.Sleep(25);
    }
    try self.app.foreground(dialog, r.document_class);
    const overlay = self.progress() orelse return error.FixtureProgressMissing;
    const stopped = try self.progressText(overlay);
    try require(std.mem.indexOf(u8, stopped, "操作先が変わったため中止しました") != null);
    try self.app.post(dialog, r.document_class, sdk.WM_COMMAND, ui_contract.document_refresh_id, 0);
    const refresh_until = sdk.GetTickCount64() + 2000;
    while (true) {
        var poll = std.heap.ArenaAllocator.init(r.allocator);
        defer poll.deinit();
        const updated = try driver.text(poll.allocator(), self.app, edit);
        if (std.mem.indexOf(u8, updated, "(finished)") != null) {
            try self.record("diagnostic refresh after foreground interruption", .{ .text = try self.alloc.dupe(u8, updated), .pid = self.app.pid, .hwnd = driver.number(dialog) });
            break;
        }
        if (sdk.GetTickCount64() >= refresh_until) return error.FixtureDiagnosticDidNotRefresh;
        sdk.Sleep(20);
    }
    const chord_keys = [_]i16{ sdk.VK_LCONTROL, sdk.VK_LMENU, 'Q', -'Q', -sdk.VK_LMENU, -sdk.VK_LCONTROL };
    try self.keyboard.send(self.app, dialog, r.document_class, &chord_keys);
    const palette = try self.app.waitWindow(r.palette_class, true, 3000);
    try self.app.foreground(palette, r.palette_class);
    try require(sdk.IsWindowVisible(dialog) != 0);
    var child: sdk.HWND = null;
    while (sdk.FindWindowExW(palette, child, driver.wide("Static"), null)) |next| {
        child = next;
        if (std.mem.startsWith(u8, try driver.text(self.alloc, self.app, child), "設定済み")) break;
    } else return error.FixtureDiagnosticLostOriginalBrowser;
    try self.closeOwnedDialog(dialog, r.document_class, .hide);
    try self.closePalette(palette);
    const state = try self.observe("registration interruption sent no page operation", false);
    try require(state.noDelivery() and state.reactions.len == 0);
    try self.action("window.fixture.showReactions(true)");
}

fn registrationPayload(alloc: std.mem.Allocator, path: []const u8, browser: fixture_browser.Browser) ![]u8 {
    var reader = try sqlite.Connection.open(alloc, path, .read_only);
    defer reader.close();
    return reader.scalarText(alloc, "SELECT payload FROM reaction_registrations WHERE browser=?", &.{.{ .text = @tagName(browser) }});
}

pub fn confirm(self: *Runner) !void {
    try self.reactionMenu(.confirm);
    _ = try self.waitProgress("送信せずに確認", "confirmation countdown", 4000);
    _ = try self.waitProgress("確認しました", "confirmation succeeded", 8500);
    try require((try self.observe("no confirmation operations", false)).reactions.len == 0);
}

fn saveReactionDefaults(self: *Runner, reader: *sqlite.Connection, kind: u8, interval_index: usize) !void {
    try self.chord('Q');
    const palette = try self.app.waitWindow(r.palette_class, true, 3500);
    try self.foregroundPalette(palette);
    for ([_]c_int{ r.reaction_kind_id, r.reaction_count_id, r.reaction_interval_id }, [_]usize{ kind - 1, 1, interval_index }) |id, index| {
        const control = sdk.GetDlgItem(palette, id);
        if (!self.app.owned(control, driver.wide("ComboBox")) or sdk.GetParent(control) != palette)
            return error.FixtureWindowOwnership;
        var result: sdk.DWORD_PTR = undefined;
        if (sdk.SendMessageTimeoutW(control, sdk.CB_SETCURSEL, index, 0, sdk.SMTO_ABORTIFHUNG, 1000, &result) == 0 or result != index)
            return error.FixtureReactionChoice;
    }
    const save = sdk.GetDlgItem(palette, r.reaction_save_id);
    if (sdk.GetParent(save) != palette) return error.FixtureWindowOwnership;
    try self.app.foreground(palette, r.palette_class);
    try self.app.post(save, driver.wide("Button"), sdk.BM_CLICK, 0, 0);
    const interval = expected_intervals[interval_index];
    const until = sdk.GetTickCount64() + 3000;
    while (true) {
        const saved = reader.scalarInt("SELECT count(*) FROM preferences WHERE reaction_kind=? AND reaction_count=10 AND reaction_interval=?", &.{ .{ .int = kind }, .{ .int = interval } }) catch |failure| switch (failure) {
            error.DatabaseLocked => 0,
            else => return failure,
        };
        if (saved == 1) break;
        if (sdk.GetTickCount64() >= until) return error.FixtureReactionDefaultsNotSaved;
        sdk.Sleep(30);
    }
    try self.closePalette(palette);
}

pub fn reactionTiming(self: *Runner) !void {
    const path = try std.fs.path.join(self.alloc, &.{ self.output, "candidate", r.database });
    var reader = try sqlite.Connection.open(self.alloc, path, .read_only);
    defer reader.close();
    try self.action("window.fixture.showReactions(true)");
    for (expected_intervals, 0..) |interval, index| {
        const kind: u8 = if (index == 0) 6 else @intCast((index - 1) % reaction_buttons.len + 1);
        try saveReactionDefaults(self, &reader, kind, index);
        try self.action("window.fixture.resetReactions()");
        try self.chord('T');
        const until = sdk.GetTickCount64() + 5000 + @as(u64, interval) * 10;
        while (true) {
            try self.front();
            var poll = std.heap.ArenaAllocator.init(r.allocator);
            defer poll.deinit();
            if (!self.browser.owned(self.browser_hwnd, r.browser_class)) return error.FixtureWindowOwnership;
            const enough = try self.page.evaluate(poll.allocator(), "window.fixture.state().reactions.length >= 10");
            if (enough == .bool and enough.bool) break;
            if (sdk.GetTickCount64() >= until) return error.FixtureReactionCountTimeout;
            sdk.Sleep(50);
        }
        const label = try std.fmt.allocPrint(self.alloc, "{d} ms interval, kind {d}", .{ interval, kind });
        const progress = try self.waitProgress("完了しました", label, 3000);
        const state = try self.observe(label, false);
        try require(state.reactions.len == 10 and std.mem.indexOf(u8, progress, "10 / 10") != null);
        const prefix = "平均開始間隔 ";
        const mean_start = (std.mem.indexOf(u8, progress, prefix) orelse return error.FixtureMeanIntervalMissing) + prefix.len;
        const mean_end = std.mem.indexOfPos(u8, progress, mean_start, " ms") orelse return error.FixtureMeanIntervalMissing;
        const mean = try std.fmt.parseInt(u32, progress[mean_start..mean_end], 10);
        try require(mean >= interval);
        for (state.reactions) |event| {
            if (kind != 6) {
                try require(equal(event.id, reaction_buttons[kind - 1]));
            } else {
                for (reaction_buttons) |button| {
                    if (equal(event.id, button)) break;
                } else return error.FixtureRandomReactionOutsideButtons;
            }
        }
    }
    try saveReactionDefaults(self, &reader, 1, expected_intervals.len - 1);
}

pub fn buttonStop(self: *Runner) !void {
    try self.reset(.input, "KEEP_IF_STOPPED");
    try self.action("window.fixture.resetReactions()");
    try self.chord('T');
    _ = try self.waitState(.{ .reactions = 1 }, "first observed reaction", 5000);
    const overlay = self.progress() orelse return error.FixtureProgressMissing;
    const before = try self.progressText(overlay);
    try self.record("progress initially visible", .{ .hwnd = driver.number(overlay), .pid = self.app.pid, .text = before });
    try self.app.post(overlay, r.overlay_class, sdk.WM_CLOSE, 0, 0);
    const until = sdk.GetTickCount64() + 1300;
    while (self.progress() != null and sdk.GetTickCount64() < until) sdk.Sleep(20);
    try require(self.progress() == null);
    try self.chord('Q');
    _ = try self.waitProgress("操作済み", "palette key returns the nonactivating overlay", 1500);
    try require(self.progress() == overlay);
    _ = try self.waitState(.{ .reactions = 2 }, "second observed reaction", 3500);
    try self.chord('W');
    const waiting = try self.observe("clear cannot take effect while the reaction owns its queue", false);
    try require(equal(waiting.chat, "KEEP_IF_STOPPED") and waiting.noDelivery() and !try self.editAllowed());
    try self.record("foreground before physical stop click", .{ .hwnd = driver.number(overlay), .pid = self.app.pid });
    var proof: driver.MouseProof = .{};
    driver.clickStop(self.browser, self.browser_hwnd, r.browser_class, self.app, overlay, r.overlay_class, ui_contract.reaction_progress_stop_id, &proof) catch |failure| {
        try self.record("owned physical stop click failed", .{ .pointer = proof, .text = @errorName(failure) });
        return failure;
    };
    try self.record("owned physical stop click sent", .{ .pointer = proof });
    const result = try self.waitProgress("中止しました", "stopped at the button without moving focus", 5000);
    const stopped = try self.observe("state after stop", false);
    try require(stopped.reactions.len >= 2 and stopped.reactions.len < 10 and std.mem.indexOf(u8, result, "平均開始間隔") != null);
    var count_buffer: [32]u8 = undefined;
    const count = try std.fmt.bufPrint(&count_buffer, "{d} / 10", .{stopped.reactions.len});
    try require(std.mem.indexOf(u8, result, count) != null);
    sdk.Sleep(1250);
    const after_stop = try self.observe("no operation after stop", false);
    try require(after_stop.reactions.len == stopped.reactions.len and equal(after_stop.chat, "KEEP_IF_STOPPED") and after_stop.noDelivery());
}

pub fn completedAndUnknown(self: *Runner) !void {
    try self.waitPriorReaction();
    try self.reset(.input, "CLEAR_AFTER_REACTION");
    try self.action("window.fixture.resetReactions()");
    try self.chord('T');
    _ = try self.waitState(.{ .reactions = 1 }, "first event from fresh completion job", 5000);
    try self.chord('W');
    const waiting = try self.observe("clear waits for the live reaction to finish", false);
    try require(equal(waiting.chat, "CLEAR_AFTER_REACTION") and waiting.noDelivery() and !try self.editAllowed());
    const completed = try self.waitProgress("完了しました", "all ten complete", 16000);
    const observed = try self.observe("complete count", false);
    try require(observed.reactions.len == 10 and std.mem.indexOf(u8, completed, "10 / 10") != null and std.mem.indexOf(u8, completed, "平均開始間隔") != null);
    const cleared = try self.waitState(.{ .chat = "" }, "one deferred clear after the tenth reaction", 3500);
    try require(cleared.reactions.len == 10 and cleared.count("input") == 1 and cleared.noEnter() and equal(cleared.active, "input"));
    try self.waitUntilEditable();
    try self.action("window.fixture.resetReactions()");
    try self.chord('T');
    _ = try self.waitProgress("1 / 10", "first acknowledged operation before fault", 4000);
    try require((try self.observe("partial operation count before fault", false)).reactions.len == 1);
    {
        try self.front();
        var paused = try driver.Paused.init(self.app);
        defer paused.unpause();
        try self.record("same-job child paused after first operation", .{ .pid = paused.pid });
        const failed = try self.waitProgress("自動再送しません", "result unknown after timeout", 15500);
        try require(std.mem.indexOf(u8, failed, "1 / 10") != null);
    }
    try require((try self.observe("no more operations after timeout", false)).reactions.len == 1);
    const document = try self.reactionDocument(.last_result, "retained result dialog");
    try require(std.mem.indexOf(u8, document, "自動再送しません") != null and std.mem.indexOf(u8, document, "1 / 10") != null and std.mem.indexOf(u8, document, "WorkerTimeout") != null);
    const diagnostic = try self.supportDocument(.diagnostics, "diagnostic after the timed-out reaction");
    for ([_][]const u8{ "直近の操作 reaction_send", "結果 unknown", "WorkerTimeout" }) |expected|
        try require(std.mem.indexOf(u8, diagnostic, expected) != null);
}
