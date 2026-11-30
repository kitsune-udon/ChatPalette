const std = @import("std");
const r = @import("runner.zig");
const Runner = r.Runner;
const State = r.State;
const driver = r.driver;
const sdk = r.sdk;
const equal = r.equal;
const require = r.require;

pub fn focus(self: *Runner) !void {
    try self.reset(.search, "");
    try self.chord('F');
    const state = try self.waitState(.{ .active = "input" }, "chat focused", 3500);
    try require(equal(state.search, "KEEP") and state.chat.len == 0);
    try self.waitStatusTip("チャット欄へ移動しました。");
    try self.expectPageDiagnostic("diagnostic after a successful focus", .{
        .action = "chat_focus",
        .state = "focused",
        .stage = "フォーカス",
        .worker = "chat_focus",
    });
}

pub fn releaseOrder(self: *Runner) !void {
    try self.reset(.input, "");
    try self.keys(&.{ sdk.VK_LCONTROL, sdk.VK_LMENU, '3', '4' });
    sdk.Sleep(180);
    try require((try self.observe("while held", false)).chat.len == 0);
    try self.keys(&.{-'4'});
    _ = try self.waitState(.{ .chat = r.beta }, "slot four first", 3500);
    try self.keys(&.{ -'3', -sdk.VK_LMENU, -sdk.VK_LCONTROL });
    const state = try self.waitState(.{ .chat = r.beta ++ r.alpha }, "slot three follows", 3500);
    try require(state.count("Enter") == 0);
}

pub fn longPress(self: *Runner) !void {
    try self.reset(.input, "");
    try self.keys(&.{ sdk.VK_LCONTROL, sdk.VK_LMENU, '3' });
    for (0..5) |_| {
        try self.keys(&.{'3'});
        sdk.Sleep(55);
    }
    try require((try self.observe("repeat before release", false)).chat.len == 0);
    try self.keys(&.{ -'3', -sdk.VK_LMENU, -sdk.VK_LCONTROL });
    _ = try self.waitState(.{ .chat = r.alpha }, "one insertion", 3500);
    sdk.Sleep(250);
    const state = try self.observe("no delayed repeat", false);
    try require(equal(state.chat, r.alpha) and state.count("Enter") == 0);
}

pub fn explicitSend(self: *Runner) !void {
    try self.reset(.input, "TO_SEND");
    try self.keys(&.{ sdk.VK_LCONTROL, sdk.VK_LMENU, 'E' });
    sdk.Sleep(180);
    try require((try self.observe("E still held", false)).count("Enter") == 0);
    try require((try self.modifiers("Ctrl and Alt held before E release")).all(true));
    try self.keys(&.{-'E'});
    _ = try self.waitState(.enter, "explicit Enter with Ctrl and Alt physically held", 3500);
    sdk.Sleep(200);
    const state = try self.observe("Enter count and target", false);
    try require(state.count("Enter") == 1);
    for (state.events) |entry| {
        if (!equal(entry.type, "Enter")) continue;
        try require(equal(entry.id, "input") and equal(entry.value orelse "", "TO_SEND") and
            entry.ctrl == false and entry.alt == false and entry.shift == false and entry.meta == false);
    }
    try require((try self.modifiers("Ctrl and Alt restored after Enter")).all(true));
    try self.keys(&.{ -sdk.VK_LMENU, -sdk.VK_LCONTROL });
    sdk.Sleep(120);
    try require((try self.modifiers("Ctrl and Alt released by fixture")).all(false));
    try require((try self.observe("no second Enter after modifier release", false)).count("Enter") == 1);
    try self.waitStatusTip("チャット欄へEnterキーを送りました（送信受理は未確認）。");
    try self.expectPageDiagnostic("diagnostic after sending one Enter key", .{
        .action = "chat_send",
        .state = "enter_sent",
        .stage = "Enterキー送信",
        .worker = "chat_enter",
    });
}

pub fn rejectSearch(self: *Runner) !void {
    try self.reset(.search, "KEEP_CHAT");
    try self.chord('E');
    try self.waitStatusTip("現在の入力欄を操作できません。");
    const state = try self.observe("search remained unchanged", false);
    try require(equal(state.active, "search") and equal(state.search, "KEEP") and equal(state.chat, "KEEP_CHAT") and state.count("Enter") == 0);
    try self.waitUntilEditable();
    try self.expectPageDiagnostic("diagnostic after rejecting Enter in search", .{
        .action = "chat_send",
        .state = "wrong_input",
        .stage = "送信前の確認",
        .worker = "verify_input",
    });
}

pub fn clearChat(self: *Runner) !void {
    try self.reset(.search, "CLEAR_ME");
    try self.chord('W');
    const state = try self.waitState(.{ .chat = "" }, "clear only identified chat", 3500);
    try require(equal(state.active, "input") and equal(state.search, "KEEP") and state.count("Enter") == 0);
    try self.waitStatusTip("クリアキーを送りました（内容は未取得）。");
    try self.expectPageDiagnostic("diagnostic after sending the clear keys", .{
        .action = "chat_clear",
        .state = "cleared",
        .stage = "クリアキー送信",
        .worker = "chat_clear",
    });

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
        self.waitStatusTip(scenario.message) catch |failure| {
            _ = self.supportDocument(.diagnostics, "diagnostic after unexpected clear refusal") catch {};
            return failure;
        };
        const observed = try self.observe("clear refused without touching any field", false);
        try require(equal(observed.active, if (scenario.redirect) "search" else "comment") and equal(observed.chat, "KEEP_CHAT") and equal(observed.search, "KEEP") and
            equal(observed.comment, "KEEP_COMMENT") and equal(observed.second_chat orelse "", scenario.second) and observed.noDelivery());
        if (scenario.redirect) try require(observed.count("focus_redirected") == 1);
        try self.expectPageDiagnostic("diagnostic preserves rejected clear at the focus stage", .{
            .action = "chat_clear",
            .state = scenario.result,
            .stage = "フォーカス",
            .worker = "chat_focus",
        });
    }
    try self.reset(.search, "CLEAR_AFTER_RECOVERY");
    try self.chord('W');
    const recovered = try self.waitState(.{ .chat = "" }, "fresh clear succeeds after rejected attempts", 3500);
    try require(equal(recovered.active, "input") and equal(recovered.search, "KEEP") and equal(recovered.comment, "KEEP_COMMENT") and recovered.noEnter());
    try self.waitUntilEditable();
    try pageKeysDuringShortcutSettings(self);
    try pageKeysDuringLibraryEdit(self);
}

fn pageKeysDuringShortcutSettings(self: *Runner) !void {
    try self.pointToButton("Search");
    try self.reset(.search, "KEEP_WHILE_EDITING_KEYS");
    try self.app.post(self.host, r.host_class, sdk.WM_COMMAND, r.shortcut_settings_command, 0);
    const dialog = try self.app.waitWindow(r.shortcut_class, true, 3500);
    errdefer self.app.post(dialog, r.shortcut_class, sdk.WM_CLOSE, 0, 0) catch {};
    try self.app.waitForDispatch(dialog, r.shortcut_class);
    const title = try driver.text(self.alloc, self.app, dialog);
    try require(equal(title, "ショートカットを管理") and sdk.IsWindowEnabled(self.host) == 0 and !try self.editAllowed());
    try self.record("owned shortcut editor has made the app modal", .{ .text = title, .pid = self.app.pid, .hwnd = driver.number(dialog) });
    try self.returnFromOwnedUi();
    for ([_]i16{ 'F', 'W', 'R' }) |key| try self.chord(key);
    const blocked = try self.waitState(.{ .event = "Control" }, "page keys while shortcut settings stay open", 3000);
    try require(self.app.owned(dialog, r.shortcut_class) and sdk.IsWindowVisible(dialog) != 0 and !try self.editAllowed());
    try self.closeOwnedDialog(dialog, r.shortcut_class, .destroy);
    try self.waitUntilEditable();
    const closed = try self.observe("page keys did not target the browser after settings closed", false);
    for ([_]State{ blocked, closed }) |observed| {
        try require(equal(observed.active, "search") and equal(observed.chat, "KEEP_WHILE_EDITING_KEYS") and
            equal(observed.search, "KEEP") and observed.noDelivery() and observed.count("launcher_hover") == 0);
    }
    try self.chord('W');
    _ = try self.waitState(.{ .chat = "" }, "new page key works after editor closes", 3500);
    try self.waitUntilEditable();
}

fn pageKeysDuringLibraryEdit(self: *Runner) !void {
    try self.pointToButton("Search");
    try self.reset(.search, "KEEP_WHILE_EDITING_LIBRARY");
    try self.app.post(self.host, r.host_class, sdk.WM_COMMAND, r.open_management_command, 0);
    const manager = try self.app.waitWindow(r.manager_class, true, 3500);
    errdefer self.app.post(manager, r.manager_class, sdk.WM_CLOSE, 0, 0) catch {};
    const add = sdk.GetDlgItem(manager, r.add_library_item_id);
    if (sdk.GetAncestor(add, sdk.GA_ROOT) != manager or sdk.IsWindowEnabled(add) == 0) return error.FixtureWindowOwnership;
    try self.app.post(add, driver.wide("Button"), sdk.BM_CLICK, 0, 0);
    const editor = try self.app.waitWindow(r.library_editor_class, true, 3500);
    errdefer self.app.post(editor, r.library_editor_class, sdk.WM_CLOSE, 0, 0) catch {};
    try self.app.waitForDispatch(editor, r.library_editor_class);
    const title = try driver.text(self.alloc, self.app, editor);
    try require(equal(title, "弾幕を追加") and sdk.GetWindow(editor, sdk.GW_OWNER) == manager and sdk.IsWindowEnabled(manager) == 0);
    try self.record("owned library editor has disabled its parent", .{ .text = title, .hwnd = driver.number(editor), .pid = self.app.pid });
    try self.returnFromOwnedUi();
    for ([_]i16{ 'F', 'W', 'R' }) |key| try self.chord(key);
    const blocked = try self.waitState(.{ .event = "Control" }, "page keys while the library editor stays open", 3000);
    try require(self.app.owned(editor, r.library_editor_class) and sdk.IsWindowVisible(editor) != 0);
    try self.closeOwnedDialog(editor, r.library_editor_class, .destroy);
    try self.app.post(manager, r.manager_class, sdk.WM_CLOSE, 0, 0);
    const until = sdk.GetTickCount64() + 2000;
    while (sdk.IsWindowVisible(manager) != 0) {
        if (sdk.GetTickCount64() >= until) return error.FixtureManagementDidNotHide;
        sdk.Sleep(20);
    }
    try self.waitUntilEditable();
    const closed = try self.observe("page keys did not take effect after library editing", false);
    for ([_]State{ blocked, closed }) |observed| {
        try require(equal(observed.active, "search") and equal(observed.chat, "KEEP_WHILE_EDITING_LIBRARY") and
            equal(observed.search, "KEEP") and observed.noDelivery() and observed.count("launcher_hover") == 0);
    }
    try self.chord('W');
    _ = try self.waitState(.{ .chat = "" }, "fresh clear works after closing the library editor", 3500);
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
    try self.keys(&.{ sdk.VK_ESCAPE, -sdk.VK_ESCAPE });
    _ = try self.waitState(.{ .event = "compositionend" }, "IME composition cancelled in owned chat", 2000);
}

fn restoreBrowserIme(self: *Runner, original: bool) !void {
    try self.reset(.input, "");
    const restore_key: i16 = if (original) sdk.VK_IME_ON else sdk.VK_IME_OFF;
    try self.keys(&.{ restore_key, -restore_key });
    if (try probeBrowserIme(self, "", "original browser IME mode restored") != original)
        return error.BrowserImeModeNotRestored;
    if (original) try cancelBrowserComposition(self);
    try self.reset(.input, "");
}

pub fn browserIme(self: *Runner) !void {
    try self.front();
    const thread = sdk.GetWindowThreadProcessId(self.browser_hwnd, null);
    const layout = sdk.GetKeyboardLayout(thread) orelse return error.BrowserKeyboardLayoutUnavailable;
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
    try self.keys(&.{ sdk.VK_IME_ON, -sdk.VK_IME_ON });
    if (!try probeBrowserIme(self, "", "Japanese IME composed in the chat input"))
        return error.BrowserJapaneseImeDidNotCompose;
    try cancelBrowserComposition(self);
    try self.reset(.input, "");
    try self.chord('3');
    _ = try self.waitState(.{ .chat = r.alpha }, "literal from the shared slot reached chat", 4500);
    try self.waitUntilEditable();
    const inserted = try self.observe("literal unchanged and no Enter before the IME probe", false);
    try require(equal(inserted.active, "input") and equal(inserted.chat, r.alpha) and equal(inserted.search, "KEEP") and
        inserted.noEnter() and inserted.count("input") != 0 and inserted.count("compositionstart") == 0);
    if (try probeBrowserIme(self, r.alpha, "direct typing after insertion shows the IME is closed"))
        return error.BrowserJapaneseImeWasStillOpen;
}

pub fn stopKeys(self: *Runner) !void {
    try self.reset(.input, "");
    {
        try self.front();
        var paused = try driver.Paused.init(self.app);
        defer paused.unpause();
        try self.record("owned pipe worker paused", .{ .pid = paused.pid });
        try self.chord('F');
        sdk.Sleep(100);
        try self.chord('3');
        try self.chord('E');
        try self.keys(&.{sdk.VK_ESCAPE});
        sdk.Sleep(100);
    }
    sdk.Sleep(600);
    const state = try self.observe("stopped pending input and Enter", false);
    try require(state.chat.len == 0 and state.count("Enter") == 0 and state.count("Escape") == 0);
    try self.keys(&.{-sdk.VK_ESCAPE});
    try self.chord('4');
    _ = try self.waitState(.{ .chat = r.beta }, "new shortcut accepted", 3500);
    sdk.Sleep(500);
}
