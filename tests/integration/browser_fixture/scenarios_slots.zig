const std = @import("std");
const files = @import("tool_support").files;
const ui_contract = @import("ui_contract");
const r = @import("runner.zig");
const driver = @import("win.zig");
const fixture_unit = @import("fixture_unit.zig");

const Runner = r.Runner;
const w = driver.w;
const win_core = driver.win_core;
const equal = r.equal;
const require = r.require;

fn slots(self: *Runner, modifier: i16, payloads: [4][]const u8) !void {
    const keys = [_]i16{ '1', '2', '3', '4' };
    const labels = [_][]const u8{ "manual caster slot 1", "manual caster slot 2", "shared slot 1", "shared slot 2" };
    for (keys, labels, payloads) |key, label, payload| {
        try self.reset(.input, "");
        try self.chordWith(key, modifier);
        _ = try self.waitState(.{ .chat = payload }, label, 3500);
        win_core.Sleep(150);
        const stable = try self.observe(label, false);
        try require(equal(stable.active, "input") and equal(stable.chat, payload) and equal(stable.search, "KEEP") and stable.count("input") > 0);
        if (!stable.noEnter()) return error.UnexpectedEnterForSlot;
    }
}

pub fn defaultSlots(self: *Runner) !void {
    try slots(self, win_core.VK_LMENU, .{ fixture_unit.a1, fixture_unit.a2, fixture_unit.alpha, fixture_unit.beta });
}

pub fn paletteDoubleClick(self: *Runner) !void {
    try self.reset(.input, "leftREMOVEright");
    try self.action("(document.getElementById('input').setSelectionRange(4, 10), true)");
    try self.chord('Q');
    const palette = try self.app.waitWindow(ui_contract.palette_class, true, 3500);
    const list_id = @intFromEnum(ui_contract.PaletteId.list);
    const list = w.GetDlgItem(palette, list_id) orelse return error.FixturePaletteListMissing;
    try require(driver.windowPid(list) == self.app.pid and w.GetParent(list) == palette);
    const first_row = try self.listViewItemCenter(list, 0);
    const first_row_x: w.LPARAM = @as(u16, @bitCast(@as(i16, @intCast(first_row.x))));
    const first_row_y: w.LPARAM = @as(u16, @bitCast(@as(i16, @intCast(first_row.y))));
    const first_row_point: w.LPARAM = first_row_x | (first_row_y << 16);
    if (w.PostMessageW(list, w.WM_LBUTTONDBLCLK, w.MK_LBUTTON, first_row_point) == 0) return error.FixtureWindowMessage;
    _ = w.PostMessageW(list, w.WM_LBUTTONUP, 0, first_row_point);
    // Allow Palette to dequeue the double-click and hand foreground back to the browser via handoffForeground.
    const HandoffCtx = struct {
        runner: *Runner,
        palette: win_core.HWND,
        fn probe(ctx: @This()) !?void {
            const fg = win_core.GetForegroundWindow();
            if (win_core.IsWindowVisible(ctx.palette) == 0 and fg == ctx.runner.browser_hwnd) return {};
            if (fg != null and fg != ctx.runner.browser_hwnd and driver.windowPid(fg) != ctx.runner.app.pid) return error.FixturePaletteHandoffStolen;
            return null;
        }
    };
    try self.pollApp(void, 1500, 15, error.FixturePaletteHandoffTimeout, HandoffCtx{
        .runner = self,
        .palette = palette,
    }, HandoffCtx.probe);
    _ = try self.waitState(.{ .chat = "left" ++ fixture_unit.a1 ++ "right" }, "palette double-click replaces only the selection", 4000);
    try self.waitUntilEditable();
    const inserted = try self.observe("palette double-click inserted without sending Enter", false);
    try require(equal(inserted.chat, "left" ++ fixture_unit.a1 ++ "right") and equal(inserted.search, "KEEP"));
    try require(inserted.noEnter() and inserted.count("input") > 0);
}

pub fn paletteAndReactionHover(self: *Runner) !void {
    try self.reset(.input, "UNCHANGED");
    try self.action("window.fixture.resetReactions() && window.fixture.showReactions(false)");
    try require(self.app.window(ui_contract.palette_class, true) == null);
    try self.chord('Q');
    const palette = try self.app.waitWindow(ui_contract.palette_class, true, 3500);
    try self.record("default palette key opened the owned palette", .{ .pid = self.app.pid, .hwnd = driver.number(palette) });
    try self.closePalette(palette);
    const after_palette = try self.observe("palette key has no input or Enter effect", false);
    try require(after_palette.noDelivery() and equal(after_palette.chat, "UNCHANGED") and equal(after_palette.search, "KEEP") and after_palette.reactions.len == 0);

    try self.pointToButton("Search");
    try self.reset(.input, "UNCHANGED");
    const before_hover = try self.observe("pointer starts away from the reaction launcher", false);
    try require(before_hover.count("launcher_hover") == 0);
    try self.chord('R');
    _ = try self.waitState(.{ .event = "launcher_hover" }, "reaction display key hovered the launcher", 3500);
    win_core.Sleep(200);
    const after_hover = try self.observe("launcher hover did not input, press Enter, or click", false);
    try require(after_hover.noDelivery() and after_hover.count("launcher_click") == 0 and after_hover.reactions.len == 0 and
        after_hover.pointers.len == 0 and equal(after_hover.chat, "UNCHANGED") and equal(after_hover.search, "KEEP"));
    try self.waitStatusTip("表示用UIへマウスを移動しました（表示は未確認）。");
    try self.waitUntilEditable();
}

pub fn restartedSlots(self: *Runner) !void {
    try self.returnFromOwnedUi();
    const previous = self.app;
    const previous_host = self.host;
    if (!previous.owned(previous_host, ui_contract.instance_class)) return error.FixtureWindowOwnership;
    try self.reset(.input, "");
    try self.chord('3');
    _ = try self.waitState(.{ .chat = fixture_unit.alpha }, "original candidate inserted with its live worker", 4500);

    const candidate_dir = std.fs.path.dirname(previous.path) orelse return error.FixtureCandidateCopy;
    try fixture_unit.changeFixturePreferences(try std.fs.path.join(self.alloc, &.{ candidate_dir, r.database }));
    const image = try files.openImmutable(self.alloc, previous.path);
    defer image.close();
    const digest = files.hex(try files.fileDigest(image));
    if (!std.mem.eql(u8, &digest, &self.report.sha256.?)) return error.FixtureCandidateCopy;
    try self.record("isolated DB saved manual caster B and all eleven remapped shortcuts", .{});

    if (!previous.running()) return error.FixtureWorkerMissing;
    const code = try previous.closeGracefully(ui_contract.instance_class);
    if (code != 0) return error.FixtureOriginalAppDidNotExitCleanly;
    self.report.app_exit = code;
    try previous.finishJob();
    try self.record("original app exited cleanly before same-path relaunch", .{ .pid = previous.pid, .hwnd = driver.number(previous_host) });

    // A duplicate quiet launch recalls the resident. Relaunch after closing it.
    const replacement = try driver.Child.start(&.{ previous.path, "--quiet" }, candidate_dir, false);
    defer replacement.deinit();
    defer r.closeChild(replacement, ui_contract.instance_class, &self.report.restarted_app_exit, self.report);
    try require(replacement.pid != previous.pid);
    self.report.restarted_app_pid = replacement.pid;
    const host = try replacement.waitWindow(ui_contract.instance_class, false, 9500);
    try replacement.waitForDispatch(host, ui_contract.instance_class);
    self.app = replacement;
    self.host = host;
    defer {
        self.app = previous;
        self.host = previous_host;
    }
    try self.returnFromOwnedUi();
    try self.record("same candidate running under a new PID", .{ .pid = replacement.pid, .hwnd = driver.number(host), .text = try self.alloc.dupe(u8, &digest) });
    errdefer self.recordRestartFailure() catch {};

    try self.reset(.input, "UNCHANGED");
    for ([_]i16{ '1', '2', '3', '4' }) |key| try self.chord(key);
    try self.app.waitForDispatch(self.host, ui_contract.instance_class);
    try self.waitUntilEditable();
    win_core.Sleep(300);
    const obsolete = try self.observe("old Ctrl+Alt bindings perform no insertion or Enter after restart", false);
    try require(obsolete.noDelivery() and equal(obsolete.chat, "UNCHANGED") and equal(obsolete.search, "KEEP"));
    try slots(self, win_core.VK_LSHIFT, .{ fixture_unit.b1, fixture_unit.b2, fixture_unit.alpha, fixture_unit.beta });
    try verifyRestartedPageKeys(self);
}

fn verifyRestartedPageKeys(self: *Runner) !void {
    const shift: i16 = @intCast(win_core.VK_LSHIFT);
    try self.chordWith('Q', shift);
    const palette = try self.app.waitWindow(ui_contract.palette_class, true, 3500);
    try self.foregroundPalette(palette);
    try self.record("remapped palette shortcut opened the owned palette", .{ .hwnd = driver.number(palette), .pid = self.app.pid });
    try self.closePalette(palette);

    try self.reset(.search, "KEEP_CHAT");
    try self.chordWith('F', shift);
    const focused = try self.waitState(.{ .active = "input" }, "remapped focus shortcut moved to chat", 3500);
    try require(focused.noDelivery() and equal(focused.chat, "KEEP_CHAT"));
    // Finish the request that changed focus before using CDP to move it again.
    try self.waitUntilEditable();

    try self.reset(.search, "CLEAR_CHAT");
    try self.chordWith('W', shift);
    const cleared = try self.waitState(.{ .chat = "" }, "remapped clear shortcut emptied only chat", 3500);
    try require(equal(cleared.active, "input") and equal(cleared.search, "KEEP") and cleared.count("Enter") == 0);
    try self.waitUntilEditable();

    try self.reset(.input, "SEND_CHAT");
    try self.chordWith('E', shift);
    _ = try self.waitState(.enter, "remapped explicit Enter shortcut reached chat", 3500);
    win_core.Sleep(150);
    const sent = try self.observe("remapped explicit Enter produced one Enter and no insertion", false);
    try require(sent.count("Enter") == 1 and sent.count("input") == 0 and equal(sent.chat, "SEND_CHAT"));
    try self.waitUntilEditable();

    try self.action("window.fixture.resetReactions() && window.fixture.showReactions(true)");
    try self.pointToButton("Heart");
    try self.reset(.input, "KEEP_CHAT");
    try self.chordWith('T', shift);
    _ = try self.waitState(.{ .reactions = 1 }, "remapped reaction shortcut started a real operation", 4500);
    const vk_lctrl: i16 = @intCast(win_core.VK_LCONTROL);
    try self.keys(&.{ vk_lctrl, shift, 'S' });
    const result = try self.waitReactionFinished(.stopped, "remapped stop took effect while its keys were held", 4500);
    try self.keys(&.{ -'S', -shift, -vk_lctrl });
    const after_stop = try self.assertStoppedReactions(result.snapshot, 1, 1150, "remapped stop retained the acknowledged count", "no later operation followed the remapped stop");
    try require(after_stop.noDelivery());
    try self.waitUntilEditable();

    try self.action("window.fixture.resetReactions() && window.fixture.showReactions(false)");
    const result_overlay = self.progress() orelse return error.FixtureProgressMissing;
    try self.pointToButton("Search");
    try require(self.progress() == result_overlay);
    try self.record("browser pointer reached Search before the result overlay closed", .{ .hwnd = driver.number(result_overlay), .pid = self.app.pid });
    try self.reset(.input, "KEEP_CHAT");
    try self.chordWith('R', shift);
    _ = try self.waitState(.{ .event = "launcher_hover" }, "remapped show shortcut hovered the reaction launcher", 3500);
    try self.waitUntilEditable();
    const hovered = try self.observe("remapped hover did not click or deliver", false);
    try require(hovered.noDelivery() and hovered.reactions.len == 0 and hovered.count("launcher_click") == 0 and hovered.pointers.len == 0);
}
