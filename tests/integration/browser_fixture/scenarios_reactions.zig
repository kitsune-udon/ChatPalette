const std = @import("std");
const domain = @import("domain");
const storage = @import("storage");
const ui_contract = @import("ui_contract");
const fixture_browser = @import("tool_support").fixture_browser;
const r = @import("runner.zig");
const driver = @import("win.zig");

const Runner = r.Runner;
const w = driver.w;
const win_core = driver.win_core;
const equal = r.equal;
const require = r.require;

const expected_intervals = domain.reaction.intervals;
// Boundary representatives (min/random=0ms, mid=100ms, max=1000ms) keep E2E fast while validating option indexing & timing.
const tested_interval_indices = [_]usize{ 0, 3, 8 };
const reaction_buttons = [_][]const u8{ "fixture-heart", "fixture-smile", "fixture-party", "fixture-wow", "fixture-hundred" };

pub fn register(self: *Runner) !void {
    try self.action("window.fixture.resetReactions() && window.fixture.showReactions(false)");
    try self.reactionMenu(.register);
    _ = try self.waitReactionPhase(.preparing, "registration starts with buttons hidden", 5000);
    try self.pointToButton("Show reactions");
    win_core.Sleep(1300);
    const overlay = self.progress() orelse return error.FixtureProgressMissing;
    if (w.IsWindowEnabled(w.GetDlgItem(overlay, ui_contract.reaction_progress_stop_id)) == 0) return error.FixtureRegistrationDidNotRetry;
    _ = try self.waitReactionPhase(.preparing, "registration retries", 2000);
    try self.action("window.fixture.showReactions(true)");
    try self.pointToButton("Heart");
    _ = try self.waitReactionFinished(.saved, "registration saved", 5000);
    try require((try self.observe("no registration operations", false)).reactions.len == 0);

    const path = try std.fs.path.join(self.alloc, &.{ self.output, "candidate", r.database });
    try requireRegistered(self.alloc, path, try fixture_browser.Browser.fromPath(self.browser_exe));
}

fn requireRegistered(alloc: std.mem.Allocator, path: []const u8, browser: fixture_browser.Browser) !void {
    var loaded = try storage.readJsonImport(alloc, path);
    defer loaded.deinit();
    for (loaded.data.registrations) |reg| {
        if (std.mem.eql(u8, reg.browser, @tagName(browser))) {
            for (reg.tokens) |tok| if (tok.name.len == 0) return error.FixtureRegistrationMissing;
            return;
        }
    }
    return error.FixtureRegistrationMissing;
}

pub fn confirm(self: *Runner) !void {
    try self.reactionMenu(.confirm);
    _ = try self.waitReactionPhase(.preparing, "confirmation countdown", 4000);
    _ = try self.waitReactionFinished(.ready, "confirmation succeeded", 8500);
    try require((try self.observe("no confirmation operations", false)).reactions.len == 0);
}

fn ensureReactionDefaults(self: *Runner, path: []const u8, kind: u8, interval_index: usize) !void {
    const interval = expected_intervals[interval_index];
    if (storage.readJsonImport(self.alloc, path)) |loaded_val| {
        var loaded = loaded_val;
        defer loaded.deinit();
        const p = loaded.data.preferences;
        if (p.reaction_kind == kind and p.reaction_count == 10 and p.reaction_interval_ms == interval) return;
    } else |_| {}
    try saveReactionDefaults(self, path, kind, interval_index);
}

fn saveReactionDefaults(self: *Runner, path: []const u8, kind: u8, interval_index: usize) !void {
    try self.chord('Q');
    const palette = try self.app.waitWindow(ui_contract.palette_class, true, 3500);
    try self.foregroundPalette(palette);
    const rx_tab = w.GetDlgItem(palette, @intFromEnum(ui_contract.PaletteId.tab_reaction));
    if (w.GetParent(rx_tab) != palette) return error.FixtureWindowOwnership;
    try self.app.post(rx_tab, driver.wide("Button"), w.BM_CLICK, 0, 0);
    for ([_]c_int{
        @intFromEnum(ui_contract.PaletteId.reaction_kind),
        @intFromEnum(ui_contract.PaletteId.reaction_count),
        @intFromEnum(ui_contract.PaletteId.reaction_interval),
    }, [_]usize{ kind - 1, 1, interval_index }) |id, index| {
        const control = w.GetDlgItem(palette, id);
        if (!self.app.owned(control, driver.wide("ComboBox")) or w.GetParent(control) != palette)
            return error.FixtureWindowOwnership;
        var result: w.DWORD_PTR = undefined;
        if (w.SendMessageTimeoutW(control, w.CB_SETCURSEL, index, 0, w.SMTO_ABORTIFHUNG, 1000, &result) == 0 or result != index)
            return error.FixtureReactionChoice;
    }
    const save = w.GetDlgItem(palette, @intFromEnum(ui_contract.PaletteId.save_defaults));
    if (w.GetParent(save) != palette) return error.FixtureWindowOwnership;
    try self.app.foreground(palette, ui_contract.palette_class);
    try self.app.post(save, driver.wide("Button"), w.BM_CLICK, 0, 0);
    const interval = expected_intervals[interval_index];
    const SaveCtx = struct {
        alloc: std.mem.Allocator,
        path: []const u8,
        kind: u8,
        interval: u32,
        fn probe(ctx: @This()) !?void {
            if (storage.readJsonImport(ctx.alloc, ctx.path)) |loaded_val| {
                var loaded = loaded_val;
                defer loaded.deinit();
                const p = loaded.data.preferences;
                if (p.reaction_kind == ctx.kind and p.reaction_count == 10 and p.reaction_interval_ms == ctx.interval) return {};
            } else |_| {}
            return null;
        }
    };
    try self.pollApp(void, 3000, 25, error.FixtureReactionDefaultsNotSaved, SaveCtx{
        .alloc = self.alloc,
        .path = path,
        .kind = kind,
        .interval = interval,
    }, SaveCtx.probe);
    try self.closePalette(palette);
}

pub fn reactionTiming(self: *Runner) !void {
    const path = try std.fs.path.join(self.alloc, &.{ self.output, "candidate", r.database });
    try self.action("window.fixture.showReactions(true)");
    for (tested_interval_indices, 0..) |index, step| {
        const interval = expected_intervals[index];
        const kind: u8 = if (step == 0) 6 else @intCast((step - 1) % reaction_buttons.len + 1);
        try saveReactionDefaults(self, path, kind, index);
        try self.action("window.fixture.resetReactions()");
        try self.chord('T');
        const label = try std.fmt.allocPrint(self.alloc, "{d} ms interval, kind {d}", .{ interval, kind });
        _ = try self.waitPageState(self.page, .{ .reactions = 10 }, label, 5000 + @as(u64, interval) * 10, error.FixtureReactionCountTimeout);
        const done = try self.waitReactionFinished(.completed, label, 3000);
        const state = try self.observe(label, false);
        try require(state.reactions.len == 10 and done.snapshot.completed == 10 and done.snapshot.total == 10);
        const prefix = "平均開始間隔 ";
        const mean_start = (std.mem.indexOf(u8, done.text, prefix) orelse return error.FixtureMeanIntervalMissing) + prefix.len;
        const mean_end = std.mem.indexOfPos(u8, done.text, mean_start, " ms") orelse return error.FixtureMeanIntervalMissing;
        const mean = try std.fmt.parseInt(u32, done.text[mean_start..mean_end], 10);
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
    try saveReactionDefaults(self, path, 1, expected_intervals.len - 1);
}

pub fn buttonStop(self: *Runner) !void {
    const path = try std.fs.path.join(self.alloc, &.{ self.output, "candidate", r.database });
    try ensureReactionDefaults(self, path, 1, expected_intervals.len - 1);
    try self.reset(.input, "KEEP_IF_STOPPED");
    try self.action("window.fixture.resetReactions() && window.fixture.showReactions(true)");
    try self.chord('T');
    _ = try self.waitState(.{ .reactions = 1 }, "first observed reaction", 5000);
    const overlay = self.progress() orelse return error.FixtureProgressMissing;
    const before = try self.progressText(overlay);
    try self.record("progress initially visible", .{ .hwnd = driver.number(overlay), .pid = self.app.pid, .text = before });
    try self.app.post(overlay, ui_contract.reaction_progress_class, w.WM_CLOSE, 0, 0);
    try self.waitProgressHidden(1300);
    try self.chord('Q');
    _ = try self.waitReactionPhase(.sending, "palette key returns the nonactivating overlay", 1500);
    try require(self.progress() == overlay);
    _ = try self.waitState(.{ .reactions = 2 }, "second observed reaction", 3500);
    try self.chord('W');
    const waiting = try self.observe("clear cannot take effect while the reaction owns its queue", false);
    try require(equal(waiting.chat, "KEEP_IF_STOPPED") and waiting.noDelivery() and !try self.editAllowed());
    try self.record("foreground before physical stop click", .{ .hwnd = driver.number(overlay), .pid = self.app.pid });
    var proof: driver.MouseProof = .{};
    driver.clickStop(self.browser, self.browser_hwnd, r.browser_class, self.app, overlay, ui_contract.reaction_progress_class, ui_contract.reaction_progress_stop_id, &proof) catch |failure| {
        try self.record("owned physical stop click failed", .{ .pointer = proof, .text = @errorName(failure) });
        return failure;
    };
    try self.record("owned physical stop click sent", .{ .pointer = proof });
    const result = try self.waitReactionFinished(.stopped, "stopped at the button without moving focus", 5000);
    try require(std.mem.indexOf(u8, result.text, "平均開始間隔") != null);
    const after_stop = try self.assertStoppedReactions(result.snapshot, 2, 1150, "state after stop", "no operation after stop");
    try require(equal(after_stop.chat, "KEEP_IF_STOPPED") and after_stop.noDelivery());
}

pub fn completedAndUnknown(self: *Runner) !void {
    try self.waitPriorReaction();
    const path = try std.fs.path.join(self.alloc, &.{ self.output, "candidate", r.database });
    try ensureReactionDefaults(self, path, 1, expected_intervals.len - 1);
    try self.reset(.input, "CLEAR_AFTER_REACTION");
    try self.action("window.fixture.resetReactions() && window.fixture.showReactions(true)");
    try self.chord('T');
    _ = try self.waitState(.{ .reactions = 1 }, "first event from fresh completion job", 5000);
    try self.chord('W');
    const waiting = try self.observe("clear waits for the live reaction to finish", false);
    try require(equal(waiting.chat, "CLEAR_AFTER_REACTION") and waiting.noDelivery() and !try self.editAllowed());
    const completed = try self.waitReactionFinished(.completed, "all ten complete", 16000);
    const observed = try self.observe("complete count", false);
    try require(observed.reactions.len == 10 and completed.snapshot.completed == 10 and completed.snapshot.total == 10 and std.mem.indexOf(u8, completed.text, "平均開始間隔") != null);
    const cleared = try self.waitState(.{ .chat = "" }, "one deferred clear after the tenth reaction", 3500);
    try require(cleared.reactions.len == 10 and cleared.count("input") == 1 and cleared.noEnter() and equal(cleared.active, "input"));
    try self.waitUntilEditable();
}
