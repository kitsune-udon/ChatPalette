const std = @import("std");
const ui_contract = @import("ui_contract");
const r = @import("runner.zig");
const driver = @import("win.zig");
const observations = @import("observations.zig");
const fixture_unit = @import("fixture_unit.zig");

const Runner = r.Runner;
const State = observations.State;
const w = driver.w;
const win_core = driver.win_core;
const test_abi = driver.test_abi;
const equal = r.equal;
const require = r.require;

const vk_lctrl: i16 = @intCast(win_core.VK_LCONTROL);
const vk_lmenu: i16 = @intCast(win_core.VK_LMENU);
const vk_escape: i16 = @intCast(w.VK_ESCAPE);
const vk_ime_on: i16 = @intCast(test_abi.VK_IME_ON);
const vk_ime_off: i16 = @intCast(win_core.VK_IME_OFF);

pub fn focus(self: *Runner) !void {
    try self.reset(.search, "");
    try self.chord('F');
    const state = try self.waitState(.{ .active = "input" }, "chat focused", 3500);
    try require(equal(state.search, "KEEP") and state.chat.len == 0);
    try self.waitStatusTip("チャット欄へ移動しました。");
    try self.waitUntilEditable();
}

pub fn releaseOrder(self: *Runner) !void {
    try self.reset(.input, "");
    try self.keys(&.{ vk_lctrl, vk_lmenu, '3', '4' });
    win_core.Sleep(180);
    try require((try self.observe("while held", false)).chat.len == 0);
    try self.keys(&.{-'4'});
    _ = try self.waitState(.{ .chat = fixture_unit.beta }, "slot four first", 3500);
    try self.keys(&.{ -'3', -vk_lmenu, -vk_lctrl });
    const state = try self.waitState(.{ .chat = fixture_unit.beta ++ fixture_unit.alpha }, "slot three follows", 3500);
    try require(state.count("Enter") == 0);
}

pub fn longPress(self: *Runner) !void {
    try self.reset(.input, "");
    try self.keys(&.{ vk_lctrl, vk_lmenu, '3' });
    for (0..5) |_| {
        try self.keys(&.{'3'});
        win_core.Sleep(55);
    }
    try require((try self.observe("repeat before release", false)).chat.len == 0);
    try self.keys(&.{ -'3', -vk_lmenu, -vk_lctrl });
    _ = try self.waitState(.{ .chat = fixture_unit.alpha }, "one insertion", 3500);
    win_core.Sleep(250);
    const state = try self.observe("no delayed repeat", false);
    try require(equal(state.chat, fixture_unit.alpha) and state.count("Enter") == 0);
}

pub fn explicitSend(self: *Runner) !void {
    try self.reset(.input, "TO_SEND");
    try self.keys(&.{ vk_lctrl, vk_lmenu, 'E' });
    win_core.Sleep(180);
    try require((try self.observe("E still held", false)).count("Enter") == 0);
    try require((try self.modifiers("Ctrl and Alt held before E release")).all(true));
    try self.keys(&.{-'E'});
    _ = try self.waitState(.enter, "explicit Enter with Ctrl and Alt physically held", 3500);
    win_core.Sleep(200);
    const state = try self.observe("Enter count and target", false);
    try require(state.count("Enter") == 1);
    for (state.events) |entry| {
        if (!equal(entry.type, "Enter")) continue;
        try require(equal(entry.id, "input") and equal(entry.value orelse "", "TO_SEND") and
            entry.ctrl == false and entry.alt == false and entry.shift == false and entry.meta == false);
    }
    try require((try self.modifiers("Ctrl and Alt restored after Enter")).all(true));
    try self.keys(&.{ -vk_lmenu, -vk_lctrl });
    win_core.Sleep(120);
    try require((try self.modifiers("Ctrl and Alt released by fixture")).all(false));
    try require((try self.observe("no second Enter after modifier release", false)).count("Enter") == 1);
    try self.waitStatusTip("チャット欄へEnterキーを送りました（送信受理は未確認）。");
    try self.waitUntilEditable();
}

pub fn rejectSearch(self: *Runner) !void {
    try self.reset(.search, "KEEP_CHAT");
    try self.chord('E');
    try self.waitStatusTip("現在の入力欄を操作できません。");
    const state = try self.observe("search remained unchanged", false);
    try require(equal(state.active, "search") and equal(state.search, "KEEP") and equal(state.chat, "KEEP_CHAT") and state.count("Enter") == 0);
    try self.waitUntilEditable();
}

pub fn clearChat(self: *Runner) !void {
    try self.reset(.search, "CLEAR_ME");
    try self.chord('W');
    const state = try self.waitState(.{ .chat = "" }, "clear only identified chat", 3500);
    try require(equal(state.active, "input") and equal(state.search, "KEEP") and state.count("Enter") == 0);
    try self.waitStatusTip("クリアキーを送りました（内容は未取得）。");
    try self.waitUntilEditable();

    try self.reset(.comment, "KEEP_CHAT");
    try self.chord('E');
    try self.waitStatusTip("現在の入力欄を操作できません。");
    const rejected = try self.observe("explicit Enter was rejected in the comment editor", false);
    try require(equal(rejected.active, "comment") and equal(rejected.comment, "KEEP_COMMENT") and
        equal(rejected.chat, "KEEP_CHAT") and equal(rejected.search, "KEEP") and rejected.noDelivery());
    try self.waitUntilEditable();

    for ([_]struct { setup: []const u8, message: []const u8, result: []const u8, second: []const u8, redirect: bool = false }{
        .{ .setup = "window.fixture.setChatCount(0)", .message = "入力可能なチャット欄が見つかりません。", .result = "chat_missing", .second = "" },
        .{ .setup = "window.fixture.setChatCount(2)", .message = "チャット入力欄が複数あります。", .result = "chat_ambiguous", .second = "KEEP_SECOND_CHAT" },
        .{
            .setup = "window.fixture.armFocusFault('search')",
            .message = "チャット欄へのフォーカス移動を確認できませんでした。",
            .result = "focus_failed",
            .second = "",
            .redirect = true,
        },
    }) |scenario| {
        try self.reset(if (scenario.redirect) .search else .comment, "KEEP_CHAT");
        try self.action(scenario.setup);
        if (equal(scenario.result, "chat_missing")) {
            _ = try self.waitFixtureElement("Chat", false);
            try self.record("hidden chat is no longer visible to UI Automation before clear", .{});
        }
        if (scenario.second.len != 0) {
            _ = try self.visibleElementCenter("Type a message");
            try self.record("second chat is visible to UI Automation before clear", .{});
        }
        try self.chord('W');
        try self.waitStatusTip(scenario.message);
        const observed = try self.observe("clear refused without touching any field", false);
        try require(equal(observed.active, if (scenario.redirect) "search" else "comment") and equal(observed.chat, "KEEP_CHAT") and equal(observed.search, "KEEP") and
            equal(observed.comment, "KEEP_COMMENT") and equal(observed.second_chat orelse "", scenario.second) and observed.noDelivery());
        if (scenario.redirect) try require(observed.count("focus_redirected") == 1);
        try self.waitUntilEditable();
    }
    try self.reset(.search, "CLEAR_AFTER_RECOVERY");
    try self.chord('W');
    const recovered = try self.waitState(.{ .chat = "" }, "fresh clear succeeds after rejected attempts", 3500);
    try require(equal(recovered.active, "input") and equal(recovered.search, "KEEP") and equal(recovered.comment, "KEEP_COMMENT") and recovered.noEnter());
    try self.waitUntilEditable();
    try pageKeysDuringModal(self, .shortcut_settings);
    try pageKeysDuringModal(self, .library_edit);
}

fn pageKeysDuringModal(self: *Runner, kind: enum { shortcut_settings, library_edit }) !void {
    const keep_text = if (kind == .shortcut_settings) "KEEP_WHILE_EDITING_KEYS" else "KEEP_WHILE_EDITING_LIBRARY";
    try self.pointToButton("Search");
    try self.reset(.search, keep_text);

    var manager: ?win_core.HWND = null;
    errdefer if (manager) |mgr| self.app.post(mgr, ui_contract.management_class, w.WM_CLOSE, 0, 0) catch {};

    const dialog_class: []const u16 = if (kind == .shortcut_settings) ui_contract.shortcut_dialog_class else ui_contract.management_editor_class;
    const dialog = switch (kind) {
        .shortcut_settings => blk: {
            try self.app.post(self.host, ui_contract.instance_class, w.WM_COMMAND, ui_contract.menu_keys, 0);
            break :blk try self.app.waitWindow(dialog_class, true, 3500);
        },
        .library_edit => blk: {
            try self.app.post(self.host, ui_contract.instance_class, w.WM_COMMAND, ui_contract.menu_manage, 0);
            const mgr = try self.app.waitWindow(ui_contract.management_class, true, 3500);
            manager = mgr;
            const add = w.GetDlgItem(mgr, @intFromEnum(ui_contract.ManagementId.add));
            if (w.GetAncestor(add, w.GA_ROOT) != mgr or w.IsWindowEnabled(add) == 0) return error.FixtureWindowOwnership;
            try self.app.post(add, driver.wide("Button"), w.BM_CLICK, 0, 0);
            break :blk try self.app.waitWindow(dialog_class, true, 3500);
        },
    };
    errdefer self.app.post(dialog, dialog_class, w.WM_CLOSE, 0, 0) catch {};
    try self.app.waitForDispatch(dialog, dialog_class);
    const title = try driver.text(self.alloc, self.app, dialog);
    switch (kind) {
        .shortcut_settings => {
            try require(equal(title, "ショートカットを管理") and w.IsWindowEnabled(self.host) == 0 and !try self.editAllowed());
            try self.record("owned shortcut editor has made the app modal", .{ .text = title, .pid = self.app.pid, .hwnd = driver.number(dialog) });
        },
        .library_edit => {
            try require(equal(title, "弾幕を追加") and w.GetWindow(dialog, w.GW_OWNER) == manager.? and w.IsWindowEnabled(manager.?) == 0);
            try self.record("owned library editor has disabled its parent", .{ .text = title, .hwnd = driver.number(dialog), .pid = self.app.pid });
        },
    }

    try self.returnFromOwnedUi();
    for ([_]i16{ 'F', 'W', 'R' }) |key| try self.chord(key);
    const blocked = try self.waitState(.{ .event = "Control" }, if (kind == .shortcut_settings)
        "page keys while shortcut settings stay open"
    else
        "page keys while the library editor stays open", 3000);
    try require(self.app.owned(dialog, dialog_class) and win_core.IsWindowVisible(dialog) != 0);
    if (kind == .shortcut_settings) try require(!try self.editAllowed());
    try self.closeOwnedDialog(dialog, dialog_class, .destroy, 2000, error.FixtureDialogDidNotClose);
    if (manager) |mgr| try self.closeOwnedDialog(mgr, ui_contract.management_class, .hide, 2000, error.FixtureDialogDidNotClose);
    try self.waitUntilEditable();
    const closed = try self.observe(if (kind == .shortcut_settings)
        "page keys did not target the browser after settings closed"
    else
        "page keys did not take effect after library editing", false);
    for ([_]State{ blocked, closed }) |observed| {
        try require(equal(observed.active, "search") and equal(observed.chat, keep_text) and
            equal(observed.search, "KEEP") and observed.noDelivery() and observed.count("launcher_hover") == 0);
    }
    try self.chord('W');
    _ = try self.waitState(.{ .chat = "" }, if (kind == .shortcut_settings)
        "new page key works after editor closes"
    else
        "fresh clear works after closing the library editor", 3500);
    try self.waitUntilEditable();
}

fn probeBrowserIme(self: *Runner, prefix: []const u8, label: []const u8) !bool {
    try self.action("window.fixture.clearEvents()");
    try self.keys(&.{ 'A', -'A' });
    _ = try self.waitState(.{ .event = "input" }, label, 2000);
    const observed = try self.observe(label, false);
    try require(equal(observed.active, "input") and equal(observed.search, "KEEP") and observed.noEnter());
    for (observed.events) |event| {
        if (!equal(event.type, "compositionupdate")) continue;
        if (equal(event.id, "input") and (event.value orelse "").len != 0) return true;
    }
    const expected = try std.fmt.allocPrint(self.alloc, "{s}a", .{prefix});
    if (!std.ascii.eqlIgnoreCase(observed.chat, expected) or observed.count("compositionstart") != 0)
        return error.UnexpectedBrowserImeInput;
    return false;
}

fn cancelBrowserComposition(self: *Runner) !void {
    try self.keys(&.{ vk_escape, -vk_escape });
    _ = try self.waitState(.{ .event = "compositionend" }, "IME composition cancelled in owned chat", 2000);
}

fn restoreBrowserIme(self: *Runner, original: bool) !void {
    try self.reset(.input, "");
    const restore_key: i16 = if (original) vk_ime_on else vk_ime_off;
    try self.keys(&.{ restore_key, -restore_key });
    if (try probeBrowserIme(self, "", "original browser IME mode restored") != original)
        return error.BrowserImeModeNotRestored;
    if (original) try cancelBrowserComposition(self);
    try self.reset(.input, "");
}

pub fn browserIme(self: *Runner) !void {
    try self.front();
    const thread = win_core.GetWindowThreadProcessId(self.browser_hwnd, null);
    const layout = test_abi.GetKeyboardLayout(thread) orelse return error.BrowserKeyboardLayoutUnavailable;
    try self.record("owned browser keyboard layout", .{
        .pid = self.browser.pid,
        .hwnd = driver.number(self.browser_hwnd),
        .text = try std.fmt.allocPrint(self.alloc, "0x{x}", .{@intFromPtr(layout)}),
    });
    if (@as(u16, @truncate(@intFromPtr(layout))) != 0x0411) return error.JapaneseBrowserKeyboardLayoutRequired;
    try self.reset(.input, "");
    const original = try probeBrowserIme(self, "", "original browser IME mode");
    defer restoreBrowserIme(self, original) catch |failure| {
        if (self.report.cleanup_error == null) self.report.cleanup_error = @errorName(failure);
    };
    if (original) try cancelBrowserComposition(self);

    try self.reset(.input, "");
    try self.keys(&.{ vk_ime_on, -vk_ime_on });
    if (!try probeBrowserIme(self, "", "Japanese IME composed in the chat input"))
        return error.BrowserJapaneseImeDidNotCompose;
    try cancelBrowserComposition(self);
    try self.reset(.input, "");
    try self.chord('3');
    _ = try self.waitState(.{ .chat = fixture_unit.alpha }, "literal from the shared slot reached chat", 4500);
    try self.waitUntilEditable();
    const inserted = try self.observe("literal unchanged and no Enter before the IME probe", false);
    try require(equal(inserted.active, "input") and equal(inserted.chat, fixture_unit.alpha) and equal(inserted.search, "KEEP") and
        inserted.noEnter() and inserted.count("input") != 0 and inserted.count("compositionstart") == 0);
    if (try probeBrowserIme(self, fixture_unit.alpha, "direct typing after insertion shows the IME is closed"))
        return error.BrowserJapaneseImeWasStillOpen;
}
