const std = @import("std");
const r = @import("runner.zig");
const Runner = r.Runner;
const files = r.files;
const ui_contract = r.ui_contract;
const storage = r.storage;
const driver = r.driver;
const sdk = r.sdk;
const equal = r.equal;
const require = r.require;

fn slots(self: *Runner, modifier: i16, payloads: [4][]const u8) !void {
    const keys = [_]i16{ '1', '2', '3', '4' };
    const labels = [_][]const u8{ "manual caster slot 1", "manual caster slot 2", "shared slot 1", "shared slot 2" };
    for (keys, labels, payloads) |key, label, payload| {
        try self.reset(.input, "");
        try self.chordWith(key, modifier);
        _ = try self.waitState(.{ .chat = payload }, label, 3500);
        sdk.Sleep(150);
        const stable = try self.observe(label, false);
        try require(equal(stable.active, "input") and equal(stable.chat, payload) and equal(stable.search, "KEEP") and stable.count("input") > 0);
        for (stable.events) |event| {
            if (equal(event.type, "Enter") or (equal(event.type, "keyup") and equal(event.key orelse "", "Enter")))
                return error.UnexpectedEnterForSlot;
        }
    }
}

pub fn defaultSlots(self: *Runner) !void {
    try slots(self, sdk.VK_LMENU, .{ r.a1, r.a2, r.alpha, r.beta });
}

pub fn paletteDoubleClick(self: *Runner) !void {
    try self.reset(.input, "leftREMOVEright");
    try self.action("(document.getElementById('input').setSelectionRange(4, 10), true)");
    try self.chord('Q');
    const palette = try self.app.waitWindow(r.palette_class, true, 3500);
    const list_id = @intFromEnum(ui_contract.PaletteId.list);
    const list = sdk.GetDlgItem(palette, list_id) orelse return error.FixturePaletteListMissing;
    try require(driver.windowPid(list) == self.app.pid and sdk.GetParent(list) == palette);
    const first_row_point: sdk.LPARAM = 8 | (8 << 16);
    if (sdk.PostMessageW(list, sdk.WM_LBUTTONDBLCLK, sdk.MK_LBUTTON, first_row_point) == 0) return error.FixtureWindowMessage;
    _ = sdk.PostMessageW(list, sdk.WM_LBUTTONUP, 0, first_row_point);
    _ = try self.waitState(.{ .chat = "left" ++ r.a1 ++ "right" }, "palette double-click replaces only the selection", 4000);
    try self.waitUntilEditable();
    const inserted = try self.observe("palette double-click inserted without sending Enter", false);
    try require(equal(inserted.chat, "left" ++ r.a1 ++ "right") and equal(inserted.search, "KEEP"));
    try require(inserted.count("Enter") == 0 and inserted.count("input") > 0);
    for (inserted.events) |event| try require(!equal(event.key orelse "", "Enter"));
}

pub fn paletteAndReactionHover(self: *Runner) !void {
    try self.reset(.input, "UNCHANGED");
    try self.action("window.fixture.resetReactions() && window.fixture.showReactions(false)");
    try require(self.app.window(r.palette_class, true) == null);
    try self.chord('Q');
    const palette = try self.app.waitWindow(r.palette_class, true, 3500);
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
    sdk.Sleep(200);
    const after_hover = try self.observe("launcher hover did not input, press Enter, or click", false);
    try require(after_hover.noDelivery() and after_hover.count("launcher_click") == 0 and after_hover.reactions.len == 0 and
        after_hover.pointers.len == 0 and equal(after_hover.chat, "UNCHANGED") and equal(after_hover.search, "KEEP"));
    try self.waitStatusTip("表示用UIへマウスを移動しました（表示は未確認）。");
    try self.expectPageDiagnostic("diagnostic after moving to the reaction launcher", .{
        .action = "reactions_show",
        .state = "hovered",
        .stage = "表示操作",
        .worker = "reactions_show",
    });
}

pub const changeFixturePreferences = r.fixture_unit.changeFixturePreferences;

pub fn restartedSlots(self: *Runner) !void {
    const until = sdk.GetTickCount64() + 2000;
    while (self.app.window(r.document_class, true) != null or self.app.window(r.shortcut_class, true) != null) {
        if (sdk.GetTickCount64() >= until) return error.FixtureResultDialogDidNotClose;
        sdk.Sleep(20);
    }
    try self.returnFromOwnedUi();
    const previous = self.app;
    const previous_host = self.host;
    if (!previous.owned(previous_host, r.host_class)) return error.FixtureWindowOwnership;
    try self.reset(.input, "");
    try self.chord('3');
    _ = try self.waitState(.{ .chat = r.alpha }, "original candidate inserted with its live worker", 4500);
    const previous_worker = try driver.ownedWorker(previous);
    defer _ = sdk.CloseHandle(previous_worker.handle);

    const candidate_dir = std.fs.path.dirname(previous.path) orelse return error.FixtureCandidateCopy;
    try changeFixturePreferences(try std.fs.path.join(self.alloc, &.{ candidate_dir, r.database }));
    const image = try files.openImmutable(self.alloc, previous.path);
    defer image.close();
    const digest = files.hex(try files.fileDigest(image));
    if (!std.mem.eql(u8, &digest, &self.report.sha256.?)) return error.FixtureCandidateCopy;
    try self.record("isolated DB saved manual caster B and all eleven remapped shortcuts", .{});

    if (!previous.running() or sdk.WaitForSingleObject(previous_worker.handle, 0) != sdk.WAIT_TIMEOUT) return error.FixtureWorkerMissing;
    try self.record("original worker is alive before same-path restart", .{ .pid = previous_worker.pid });
    const code = try previous.closeGracefully(r.host_class);
    if (code != 0) return error.FixtureOriginalAppDidNotExitCleanly;
    self.report.app_exit = code;
    if (sdk.WaitForSingleObject(previous_worker.handle, 0) != sdk.WAIT_OBJECT_0) return error.FixturePreviousWorkerSurvivedRestart;
    var worker_exit: sdk.DWORD = undefined;
    if (sdk.GetExitCodeProcess(previous_worker.handle, &worker_exit) == 0 or worker_exit != 1)
        return error.FixtureUnexpectedPreviousWorkerExit;
    self.report.previous_worker_exit = worker_exit;
    try previous.finishJob();
    try self.record("original app exited before same-path relaunch", .{ .pid = previous.pid, .hwnd = driver.number(previous_host) });
    try self.record("original worker exited with the disconnect code", .{ .pid = previous_worker.pid });

    // A duplicate quiet launch recalls the resident. Relaunch after closing it.
    const replacement = try driver.Child.start(&.{ previous.path, "--quiet" }, candidate_dir, false);
    defer replacement.deinit();
    defer r.closeChild(replacement, r.host_class, &self.report.restarted_app_exit, self.report);
    try require(replacement.pid != previous.pid);
    self.report.restarted_app_pid = replacement.pid;
    const host = try replacement.waitWindow(r.host_class, false, 9500);
    try replacement.waitForDispatch(host, r.host_class);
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
    sdk.Sleep(3000);
    const obsolete = try self.observe("old Ctrl+Alt bindings perform no insertion or Enter after restart", false);
    try require(obsolete.noDelivery() and equal(obsolete.chat, "UNCHANGED") and equal(obsolete.search, "KEEP"));
    try slots(self, sdk.VK_LSHIFT, .{ r.b1, r.b2, r.alpha, r.beta });
    try verifyRestartedPageKeys(self);
}

fn verifyRestartedPageKeys(self: *Runner) !void {
    const shift = sdk.VK_LSHIFT;
    try self.chordWith('Q', shift);
    const palette = try self.app.waitWindow(r.palette_class, true, 3500);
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
    sdk.Sleep(150);
    const sent = try self.observe("remapped explicit Enter produced one Enter and no insertion", false);
    try require(sent.count("Enter") == 1 and sent.count("input") == 0 and equal(sent.chat, "SEND_CHAT"));
    try self.waitUntilEditable();

    try self.action("window.fixture.resetReactions() && window.fixture.showReactions(true)");
    try self.pointToButton("Heart");
    try self.reset(.input, "KEEP_CHAT");
    try self.chordWith('T', shift);
    _ = try self.waitState(.{ .reactions = 1 }, "remapped reaction shortcut started a real operation", 4500);
    try self.keys(&.{ sdk.VK_LCONTROL, shift, 'S' });
    const result = try self.waitProgress("中止しました", "remapped stop took effect while its keys were held", 4500);
    try self.keys(&.{ -'S', -shift, -sdk.VK_LCONTROL });
    const stopped = try self.observe("remapped stop retained the acknowledged count", false);
    try require(stopped.reactions.len > 0 and stopped.reactions.len < 10 and stopped.noDelivery());
    var counts: [32]u8 = undefined;
    const expected = try std.fmt.bufPrint(&counts, "{d} / 10", .{stopped.reactions.len});
    try require(std.mem.indexOf(u8, result, expected) != null);
    sdk.Sleep(1150);
    try require((try self.observe("no later operation followed the remapped stop", false)).reactions.len == stopped.reactions.len);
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
