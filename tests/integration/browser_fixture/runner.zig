const std = @import("std");
pub const support = @import("tool_support");
pub const files = support.files;
pub const process = support.process;
pub const reports = support.reports;
pub const domain = @import("domain");
pub const storage = @import("storage");
pub const sqlite = storage.sqlite_api;
pub const ui_contract = @import("ui_contract");
pub const worker_frame = @import("worker_frame");
pub const fixture_browser = support.fixture_browser;
pub const cdp = @import("cdp.zig");
pub const driver = @import("win.zig");
pub const sdk = driver.sdk;
pub const worker = @import("worker");
pub const uia = worker.uia_api;
pub const automation = worker.win_api;
pub const transport = @import("worker_client_test_support");
pub const keyboard_io = @import("worker_keyboard");

pub const observations = @import("observations.zig");
pub const Event = observations.Event;
pub const State = observations.State;
pub const Observation = observations.Observation;
pub const Modifiers = observations.Modifiers;
pub const Case = observations.Case;
pub const PageDiagnostic = observations.PageDiagnostic;
pub const Report = observations.Report;

pub const fixture_unit = @import("fixture_unit.zig");
pub const allocator = fixture_unit.allocator;
pub const browser_class = driver.wide("Chrome_WidgetWin_1");
pub const host_class = ui_contract.instance_class;
pub const palette_class = ui_contract.palette_class;
pub const manager_class = ui_contract.management_class;
pub const library_editor_class = ui_contract.management_editor_class;
pub const overlay_class = ui_contract.reaction_progress_class;
pub const shortcut_class = ui_contract.shortcut_dialog_class;
pub const document_class = ui_contract.document_class;
pub const reaction_start_id = @intFromEnum(ui_contract.PaletteId.start);
pub const reaction_kind_id = @intFromEnum(ui_contract.PaletteId.reaction_kind);
pub const reaction_count_id = @intFromEnum(ui_contract.PaletteId.reaction_count);
pub const reaction_interval_id = @intFromEnum(ui_contract.PaletteId.reaction_interval);
pub const reaction_save_id = @intFromEnum(ui_contract.PaletteId.save_defaults);
pub const open_management_command = ui_contract.menu_manage;
pub const shortcut_settings_command = ui_contract.menu_keys;
pub const diagnostics_command = ui_contract.menu_diag;
pub const add_library_item_id = @intFromEnum(ui_contract.ManagementId.add);
pub const edit_allowed_message = ui_contract.wm_management_edit_allowed;
pub const database = "data/settings.db";
pub const alpha = fixture_unit.alpha;
pub const beta = fixture_unit.beta;
pub const manual_a = fixture_unit.manual_a;
pub const manual_b = fixture_unit.manual_b;
pub const a1 = fixture_unit.a1;
pub const a2 = fixture_unit.a2;
pub const b1 = fixture_unit.b1;
pub const b2 = fixture_unit.b2;
pub const restarted_keys = fixture_unit.restarted_keys;
pub const original_video = fixture_unit.original_video;
pub const changed_video = fixture_unit.changed_video;
pub const context_completion_ms = 8250;
pub const seed = fixture_unit.seed;
pub const parsePort = fixture_unit.parsePort;

pub const SupportMenuPosition = enum(u8) {
    diagnostics = 3,
};

pub const ReactionMenuPosition = enum(u8) {
    register = 1,
    confirm = 2,
    last_result = 3,
};

pub fn startBrowser(alloc: std.mem.Allocator, browser_exe: []const u8, directory: []const u8, profile: []const u8, proxy_arg: []const u8) !driver.Child {
    const profile_arg = try std.fmt.allocPrint(alloc, "--user-data-dir={s}", .{profile});
    return driver.Child.start(&.{
        browser_exe,                            profile_arg,                             proxy_arg,
        "--proxy-bypass-list=<-loopback>",      "--host-resolver-rules=MAP * ~NOTFOUND", "--remote-debugging-port=0",
        "--remote-debugging-address=127.0.0.1", "--disable-background-networking",       "--disable-sync",
        "--disable-component-update",           "--disable-background-mode",             "--disable-extensions",
        "--disable-quic",                       "--force-renderer-accessibility",        "--no-first-run",
        "--no-default-browser-check",           "about:blank",
    }, directory, true);
}

pub fn closeChild(child: driver.Child, class: []const u16, exit: *?u32, report: *Report) void {
    defer child.finishJob() catch |failure| {
        if (report.cleanup_error == null) report.cleanup_error = @errorName(failure);
    };
    exit.* = child.closeGracefully(class) catch |failure| {
        if (report.cleanup_error == null) report.cleanup_error = @errorName(failure);
        return;
    };
    if (exit.*.? != 0 and report.cleanup_error == null) report.cleanup_error = "UnexpectedFixtureProcessExit";
}

pub fn debuggingPort(alloc: std.mem.Allocator, browser: driver.Child, profile: []const u8) !u16 {
    const path = try std.fs.path.join(alloc, &.{ profile, "DevToolsActivePort" });
    const until = sdk.GetTickCount64() + 15000;
    while (browser.running() and sdk.GetTickCount64() < until) {
        if (std.fs.cwd().readFileAlloc(allocator, path, 4096)) |data| {
            defer allocator.free(data);
            if (parsePort(data)) |port| {
                if (try driver.ownsLocalListener(browser, port)) return port;
            } else |_| {}
        } else |failure| switch (failure) {
            error.FileNotFound, error.AccessDenied, error.SharingViolation => {},
            else => return failure,
        }
        sdk.Sleep(25);
    }
    return error.FixtureDebuggingPortUnavailable;
}

pub fn waitPage(browser: driver.Child, hwnd: sdk.HWND, port: u16, attempts: *u32) !cdp.Page {
    const until = sdk.GetTickCount64() + 10000;
    while (sdk.GetTickCount64() < until) {
        if (!browser.owned(hwnd, browser_class)) return error.FixtureWindowOwnership;
        if (!try driver.ownsLocalListener(browser, port)) return error.FixtureListenerOwnership;
        attempts.* += 1;
        if (cdp.Page.open(allocator, port)) |page| return page else |failure| {
            if (failure != error.DevToolsTabPending) return failure;
        }
        sdk.Sleep(35);
    }
    return error.FixtureDevToolsPageTimeout;
}

pub fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn require(ok: bool) !void {
    if (!ok) return error.FixtureObservationMismatch;
}

pub fn waitDocument(browser: driver.Child, hwnd: sdk.HWND, page: *cdp.Page) !void {
    const until = sdk.GetTickCount64() + 6000;
    while (sdk.GetTickCount64() < until) {
        try browser.foreground(hwnd, browser_class);
        var poll = std.heap.ArenaAllocator.init(allocator);
        defer poll.deinit();
        const value = try page.evaluate(poll.allocator(), "location.href === '" ++ cdp.fixture_url ++ "' && window.fixture?.identity === 'chatpalette-zig-offline-1'");
        if (value == .bool and value.bool) return;
        sdk.Sleep(30);
    }
    return error.BrowserFixtureDocumentMissing;
}

pub const Want = union(enum) {
    active: []const u8,
    chat: []const u8,
    event: []const u8,
    enter,
    reactions: usize,

    pub fn matches(self: Want, state: State) bool {
        return switch (self) {
            .active => |value| equal(state.active, value),
            .chat => |value| equal(state.chat, value),
            .event => |value| state.count(value) > 0,
            .enter => state.count("Enter") > 0,
            .reactions => |value| state.reactions.len >= value,
        };
    }
};

pub const Runner = struct {
    alloc: std.mem.Allocator,
    browser_exe: []const u8,
    output: []const u8,
    proxy_arg: []const u8,
    report: *Report,
    browser: driver.Child,
    browser_hwnd: sdk.HWND,
    app: driver.Child,
    host: sdk.HWND,
    page: *cdp.Page,
    started: u64,
    keyboard: driver.Keyboard = .{},
    uia_client: ?uia.Client = null,
    current: *Case = undefined,

    pub fn deinit(self: *Runner) void {
        if (self.uia_client) |*client| {
            client.deinit();
            self.uia_client = null;
        }
    }

    pub fn ensureUiaClient(self: *Runner) !*uia.Client {
        if (self.uia_client == null) self.uia_client = try uia.Client.init();
        return &self.uia_client.?;
    }

    pub fn record(self: *Runner, label: []const u8, detail: Observation) !void {
        var data = detail;
        data.at_ms = sdk.GetTickCount64() - self.started;
        data.label = label;
        data.foreground = driver.number(sdk.GetForegroundWindow());
        try self.current.observations.append(self.alloc, data);
    }

    pub fn front(self: *Runner) !void {
        if (!self.app.running()) return error.FixtureAppExited;
        if (!self.browser.owned(self.browser_hwnd, browser_class)) return error.FixtureWindowOwnership;
        var active = sdk.GetForegroundWindow();
        if (active == self.browser_hwnd) return;
        const first_active = active;
        const until = sdk.GetTickCount64() + 200;
        while (driver.windowPid(active) == self.browser.pid and sdk.GetAncestor(active, sdk.GA_ROOTOWNER) == self.browser_hwnd) {
            if (sdk.GetTickCount64() >= until) break;
            sdk.Sleep(10);
            active = sdk.GetForegroundWindow();
            if (active == self.browser_hwnd) {
                try self.browser.foreground(active, browser_class);
                return self.record("owned browser child returned focus to the browser", .{ .hwnd = driver.number(first_active), .pid = self.browser.pid });
            }
        }
        const pid = driver.windowPid(active);
        const title: ?[]const u8 = if (pid == self.browser.pid) driver.text(self.alloc, self.browser, active) catch null else null;
        try self.record("unexpected foreground window", .{ .hwnd = driver.number(active), .pid = pid, .text = title orelse driver.processName(self.alloc, pid) });
        return error.FixtureForegroundChanged;
    }

    pub fn waitFixture(self: *Runner) !void {
        try self.front();
        try waitDocument(self.browser, self.browser_hwnd, self.page);
    }

    pub fn selectTab(self: *Runner, page: *cdp.Page) !void {
        try self.front();
        if (!try driver.ownsLocalListener(self.browser, page.port)) return error.FixtureListenerOwnership;
        try page.bringToFront();
        try self.front();
        const until = sdk.GetTickCount64() + 3500;
        while (sdk.GetTickCount64() < until) {
            try self.front();
            var poll = std.heap.ArenaAllocator.init(allocator);
            defer poll.deinit();
            const shown = try page.evaluate(poll.allocator(), "document.visibilityState === 'visible' && location.href === '" ++ cdp.fixture_url ++ "'");
            if (shown == .bool and shown.bool) return;
            sdk.Sleep(30);
        }
        return error.FixtureTabNotSelected;
    }

    pub fn eval(self: *Runner, expression: []const u8) !std.json.Value {
        if (!self.browser.owned(self.browser_hwnd, browser_class)) return error.FixtureWindowOwnership;
        return self.page.evaluate(self.alloc, expression);
    }

    pub fn action(self: *Runner, expression: []const u8) !void {
        try self.front();
        try self.fixtureAction(expression);
    }

    pub fn fixtureAction(self: *Runner, expression: []const u8) !void {
        const value = try self.eval(expression);
        if (value != .bool or !value.bool) return error.BrowserFixtureDocumentChanged;
    }

    pub fn reset(self: *Runner, field: enum { input, search, comment }, value: []const u8) !void {
        const literal = try std.json.Stringify.valueAlloc(self.alloc, value, .{});
        const command = try std.fmt.allocPrint(self.alloc, "window.fixture.reset('{s}', {s})", .{ @tagName(field), literal });
        try self.action(command);
    }

    pub fn observe(self: *Runner, label: []const u8, outcome: bool) !State {
        if (!outcome) try self.front();
        const raw = try self.eval("window.fixture.state()");
        const state = try std.json.parseFromValueLeaky(State, self.alloc, raw, .{});
        try self.record(label, .{ .state = state });
        return state;
    }

    pub fn observeOther(self: *Runner, other: driver.Child, window: sdk.HWND, page: *cdp.Page, label: []const u8) !State {
        if (!other.owned(window, browser_class)) return error.FixtureWindowOwnership;
        const value = try page.evaluate(self.alloc, "window.fixture.state()");
        const state = try std.json.parseFromValueLeaky(State, self.alloc, value, .{});
        try self.record(label, .{ .pid = other.pid, .hwnd = driver.number(window), .state = state });
        return state;
    }

    pub fn waitState(self: *Runner, want: Want, label: []const u8, timeout: u32) !State {
        const until = sdk.GetTickCount64() + timeout;
        while (sdk.GetTickCount64() < until) {
            try self.front();
            var poll_arena = std.heap.ArenaAllocator.init(allocator);
            defer poll_arena.deinit();
            const poll_alloc = poll_arena.allocator();
            if (!self.browser.owned(self.browser_hwnd, browser_class)) return error.FixtureWindowOwnership;
            const raw = try self.page.evaluate(poll_alloc, "window.fixture.state()");
            const state = try std.json.parseFromValueLeaky(State, poll_alloc, raw, .{});
            if (want.matches(state)) {
                const owned = try std.json.parseFromValueLeaky(State, self.alloc, raw, .{});
                try self.record(label, .{ .state = owned });
                return owned;
            }
            sdk.Sleep(30);
        }
        _ = self.observe(label, false) catch {};
        return error.BrowserFixtureStateTimeout;
    }

    pub fn keys(self: *Runner, keys_requested: []const i16) !void {
        try self.front();
        try self.record("browser keys", .{ .keys = try self.alloc.dupe(i16, keys_requested), .pid = self.browser.pid, .hwnd = driver.number(self.browser_hwnd) });
        try self.keyboard.send(self.browser, self.browser_hwnd, browser_class, keys_requested);
    }

    pub fn modifiers(self: *Runner, label: []const u8) !Modifiers {
        try self.front();
        const state: Modifiers = .{
            .ctrl = sdk.GetAsyncKeyState(sdk.VK_CONTROL) < 0,
            .alt = sdk.GetAsyncKeyState(sdk.VK_MENU) < 0,
            .left_ctrl = sdk.GetAsyncKeyState(sdk.VK_LCONTROL) < 0,
            .left_alt = sdk.GetAsyncKeyState(sdk.VK_LMENU) < 0,
        };
        try self.record(label, .{ .modifiers = state });
        return state;
    }

    pub fn chord(self: *Runner, key: i16) !void {
        try self.chordWith(key, sdk.VK_LMENU);
    }

    pub fn chordWith(self: *Runner, key: i16, modifier: i16) !void {
        try self.keys(&.{ sdk.VK_LCONTROL, modifier, key, -key, -modifier, -sdk.VK_LCONTROL });
    }

    pub fn returnFromOwnedUi(self: *Runner) !void {
        var foreground = sdk.GetForegroundWindow();
        const until = sdk.GetTickCount64() + 200;
        while (foreground != self.browser_hwnd and driver.windowPid(foreground) != self.app.pid) {
            const owned_browser_child = foreground != null and driver.windowPid(foreground) == self.browser.pid and
                sdk.GetAncestor(foreground, sdk.GA_ROOTOWNER) == self.browser_hwnd;
            if ((foreground != null and !owned_browser_child) or sdk.GetTickCount64() >= until) {
                const pid = driver.windowPid(foreground);
                const title: ?[]const u8 = if (pid == self.browser.pid) driver.text(self.alloc, self.browser, foreground) catch null else null;
                try self.record("unexpected foreground window", .{ .hwnd = driver.number(foreground), .pid = pid, .text = title orelse driver.processName(self.alloc, pid) });
                return error.FixtureForegroundChanged;
            }
            sdk.Sleep(10);
            foreground = sdk.GetForegroundWindow();
        }
        try self.browser.activate(self.browser_hwnd, browser_class);
        try self.front();
    }

    pub fn foregroundPalette(self: *Runner, palette: sdk.HWND) !void {
        if (sdk.GetForegroundWindow() != palette) {
            try self.front();
            try self.record("isolated palette activation fallback", .{ .pid = self.app.pid, .hwnd = driver.number(palette) });
            try self.app.activate(palette, palette_class);
        }
        try self.app.foreground(palette, palette_class);
    }

    pub fn closePalette(self: *Runner, palette: sdk.HWND) !void {
        if (driver.windowPid(sdk.GetForegroundWindow()) == self.app.pid) try self.returnFromOwnedUi();
        try self.app.post(palette, palette_class, sdk.WM_CLOSE, 0, 0);
        const until = sdk.GetTickCount64() + 1500;
        while (sdk.IsWindowVisible(palette) != 0) {
            if (sdk.GetTickCount64() >= until) return error.PaletteDidNotClose;
            sdk.Sleep(20);
        }
        try self.front();
    }

    pub fn paletteMenu(self: *Runner, button_id: c_int, position: u8) !void {
        try self.chord('Q');
        const palette = self.app.waitWindow(palette_class, true, 1200) catch retry: {
            try self.front();
            try self.record("isolated host menu-open fallback", .{ .pid = self.app.pid, .hwnd = driver.number(self.host) });
            try self.app.post(self.host, host_class, ui_contract.wm_tray, 0, sdk.WM_LBUTTONDBLCLK);
            break :retry try self.app.waitWindow(palette_class, true, 3500);
        };
        try self.foregroundPalette(palette);
        const button = sdk.GetDlgItem(palette, button_id);
        if (driver.windowPid(button) != self.app.pid or sdk.GetAncestor(button, sdk.GA_ROOT) != palette) return error.FixtureWindowOwnership;
        try self.app.post(button, driver.wide("Button"), sdk.BM_CLICK, 0, 0);
        const until = sdk.GetTickCount64() + 4500;
        while (!driver.supportMenuTracked(self.app, palette, palette_class)) {
            if (sdk.GetTickCount64() >= until) return error.FixtureMenuNotOwned;
            sdk.Sleep(20);
        }
        var navigation: [4 + 2 * 12]i16 = undefined;
        const length = 4 + @as(usize, position) * 2;
        if (length > navigation.len) return error.FixtureMenuPosition;
        navigation[0..2].* = .{ sdk.VK_HOME, -sdk.VK_HOME };
        for (0..position) |i| navigation[2 + i * 2 ..][0..2].* = .{ sdk.VK_DOWN, -sdk.VK_DOWN };
        navigation[length - 2 ..][0..2].* = .{ sdk.VK_RETURN, -sdk.VK_RETURN };
        try self.record(if (button_id == @intFromEnum(ui_contract.PaletteId.reaction_menu)) "verified reaction menu keys" else "verified support menu keys", .{ .pid = self.app.pid, .hwnd = driver.number(palette), .keys = try self.alloc.dupe(i16, navigation[0..length]) });
        if (!driver.supportMenuTracked(self.app, palette, palette_class)) return error.FixtureMenuNotOwned;
        try self.keyboard.send(self.app, palette, palette_class, navigation[0..length]);
    }

    pub fn supportMenu(self: *Runner, position: SupportMenuPosition) !void {
        try self.paletteMenu(@intFromEnum(ui_contract.PaletteId.support), @intFromEnum(position));
    }

    pub fn reactionMenu(self: *Runner, position: ReactionMenuPosition) !void {
        try self.paletteMenu(@intFromEnum(ui_contract.PaletteId.reaction_menu), @intFromEnum(position));
    }

    pub fn progress(self: *Runner) sdk.HWND {
        return self.app.window(overlay_class, true);
    }

    pub fn waitStatusTip(self: *Runner, expected: []const u8) !void {
        const deadline = sdk.GetTickCount64() + 3500;
        var last_buf: ?[]u8 = null;
        defer if (last_buf) |buf| allocator.free(buf);
        while (sdk.GetTickCount64() < deadline) {
            try self.front();
            if (self.app.window(ui_contract.status_tip_class, true)) |tip| {
                var poll = std.heap.ArenaAllocator.init(allocator);
                defer poll.deinit();
                const value = driver.text(poll.allocator(), self.app, tip) catch |err| switch (err) {
                    // StatusTip destroys its HWND after 3.5s; retry if a prior toast closed mid-read.
                    error.FixtureWindowOwnership, error.FixtureWindowText => {
                        sdk.Sleep(30);
                        continue;
                    },
                    else => return err,
                };
                if (std.mem.startsWith(u8, value, expected)) {
                    try self.record("owned status tip", .{ .text = try self.alloc.dupe(u8, value), .pid = self.app.pid, .hwnd = driver.number(tip) });
                    return;
                }
                if (last_buf) |buf| allocator.free(buf);
                last_buf = try allocator.dupe(u8, value);
            }
            sdk.Sleep(30);
        }
        const recorded_last: ?[]const u8 = if (last_buf) |buf| try self.alloc.dupe(u8, buf) else null;
        try self.record("status tip timeout", .{ .text = recorded_last, .hwnd = driver.number(self.app.window(palette_class, true)) });
        return error.FixtureStatusTipTimeout;
    }

    pub fn supportDocument(self: *Runner, position: SupportMenuPosition, label: []const u8) ![]const u8 {
        try self.supportMenu(position);
        return self.readSupportDocument(label);
    }

    pub fn reactionDocument(self: *Runner, position: ReactionMenuPosition, label: []const u8) ![]const u8 {
        try self.reactionMenu(position);
        return self.readSupportDocument(label);
    }

    pub fn expectPageDiagnostic(self: *Runner, label: []const u8, expected: PageDiagnostic) !void {
        try self.waitUntilEditable();
        try self.app.post(self.host, host_class, sdk.WM_COMMAND, diagnostics_command, 0);
        const document = try self.readSupportDocument(label);
        const lines = try std.fmt.allocPrint(self.alloc, "ブラウザー {s}\r\n直近の操作 {s}\r\n結果 {s}\r\n処理段階 {s}\r\n補助プロセスの要求 {s}\r\n", .{
            (try fixture_browser.Browser.fromPath(self.browser_exe)).label(), expected.action, expected.state, expected.stage, expected.worker,
        });
        try require(std.mem.indexOf(u8, document, lines) != null);
    }

    pub fn readSupportDocument(self: *Runner, label: []const u8) ![]const u8 {
        const dialog = try self.app.waitWindow(document_class, true, 4000);
        errdefer self.app.post(dialog, document_class, sdk.WM_CLOSE, 0, 0) catch {};
        const activation_deadline = sdk.GetTickCount64() + 750;
        while (sdk.GetForegroundWindow() != dialog and self.app.owned(dialog, document_class) and sdk.GetTickCount64() < activation_deadline)
            sdk.Sleep(15);
        if (sdk.GetForegroundWindow() != dialog) {
            const foreground = sdk.GetForegroundWindow();
            try self.record("support dialog did not take the foreground", .{ .hwnd = driver.number(foreground), .pid = driver.windowPid(foreground) });
            if (foreground != self.browser_hwnd and driver.windowPid(foreground) != self.app.pid) return error.FixtureForegroundChanged;
            try self.app.activate(dialog, document_class);
        }
        try self.app.foreground(dialog, document_class);
        const document = try driver.text(self.alloc, self.app, sdk.FindWindowExW(dialog, null, driver.wide("Edit"), null));
        try self.record(label, .{ .text = document, .pid = self.app.pid, .hwnd = driver.number(dialog) });
        try self.closeOwnedDialog(dialog, document_class, .hide);
        return document;
    }

    pub fn closeOwnedDialog(self: *Runner, dialog: sdk.HWND, class: []const u16, closure: enum { hide, destroy }) !void {
        if (driver.windowPid(sdk.GetForegroundWindow()) == self.app.pid) try self.returnFromOwnedUi();
        try self.app.post(dialog, class, sdk.WM_CLOSE, 0, 0);
        const until = sdk.GetTickCount64() + 2000;
        while (self.app.owned(dialog, class) and (closure == .destroy or sdk.IsWindowVisible(dialog) != 0)) {
            if (sdk.GetTickCount64() >= until) return error.FixtureDialogDidNotClose;
            sdk.Sleep(20);
        }
        try self.front();
    }

    pub fn progressTextWith(self: *Runner, alloc: std.mem.Allocator, overlay: sdk.HWND) ![]const u8 {
        if (!self.app.owned(overlay, overlay_class)) return error.FixtureWindowOwnership;
        const title = sdk.FindWindowExW(overlay, null, driver.wide("Static"), null);
        if (title == null) return error.FixtureProgressSummary;
        return driver.text(alloc, self.app, sdk.FindWindowExW(overlay, title, driver.wide("Static"), null));
    }

    pub fn progressText(self: *Runner, overlay: sdk.HWND) ![]const u8 {
        return self.progressTextWith(self.alloc, overlay);
    }

    pub fn waitProgress(self: *Runner, contains: []const u8, label: []const u8, timeout: u32) ![]const u8 {
        const until = sdk.GetTickCount64() + timeout;
        while (sdk.GetTickCount64() < until) {
            if (self.progress()) |hwnd| {
                var poll = std.heap.ArenaAllocator.init(allocator);
                defer poll.deinit();
                const summary = try self.progressTextWith(poll.allocator(), hwnd);
                if (summary.len != 0 and std.mem.indexOf(u8, summary, contains) != null) {
                    try self.front();
                    const owned = try self.alloc.dupe(u8, summary);
                    try self.record(label, .{ .text = owned, .hwnd = driver.number(hwnd), .pid = self.app.pid });
                    return owned;
                }
            }
            sdk.Sleep(30);
        }
        if (self.progress()) |hwnd| try self.record("last progress", .{ .text = try self.progressText(hwnd), .hwnd = driver.number(hwnd), .pid = self.app.pid });
        return error.FixtureProgressTimeout;
    }

    pub fn waitPriorReaction(self: *Runner) !void {
        const deadline = sdk.GetTickCount64() + 11000;
        while (sdk.GetTickCount64() < deadline) {
            try self.front();
            const overlay = self.app.window(overlay_class, false) orelse return;
            var poll = std.heap.ArenaAllocator.init(allocator);
            defer poll.deinit();
            const summary = try self.progressTextWith(poll.allocator(), overlay);
            if (std.mem.indexOf(u8, summary, "操作済み") == null) return;
            if (std.mem.indexOf(u8, summary, "YouTube側で受理された回数は未確認です。") != null) {
                try self.record("prior reaction reached a terminal state before event reset", .{ .text = try self.alloc.dupe(u8, summary), .hwnd = driver.number(overlay), .pid = self.app.pid });
                return;
            }
            sdk.Sleep(30);
        }
        return error.PriorReactionDidNotFinish;
    }

    pub fn editAllowed(self: *Runner) !bool {
        if (!self.app.owned(self.host, host_class)) return error.FixtureWindowOwnership;
        var result: sdk.DWORD_PTR = 0;
        if (sdk.SendMessageTimeoutW(self.host, edit_allowed_message, 0, 0, sdk.SMTO_ABORTIFHUNG, 1000, &result) == 0 or result > 1)
            return error.FixtureOperationStateUnavailable;
        return result == 1;
    }

    pub fn waitUntilEditableAnyForeground(self: *Runner, timeout_ms: u64) !void {
        const deadline = sdk.GetTickCount64() + timeout_ms;
        while (!(try self.editAllowed())) {
            if (sdk.GetTickCount64() >= deadline) return error.FixtureOperationDidNotFinish;
            sdk.Sleep(20);
        }
    }

    pub fn waitUntilEditable(self: *Runner) !void {
        try self.waitUntilEditableAnyForeground(5000);
        try self.front();
    }

    pub fn recordRestartFailure(self: *Runner) !void {
        try self.front();
        try self.app.post(self.host, host_class, sdk.WM_COMMAND, diagnostics_command, 0);
        _ = try self.readSupportDocument("replacement diagnostics after remapped shortcut failure");
    }

    pub fn paletteReactionButton(self: *Runner, palette: sdk.HWND) !sdk.HWND {
        if (!self.app.owned(palette, palette_class) or sdk.IsWindowVisible(palette) == 0) return error.FixtureWindowOwnership;
        const start = sdk.GetDlgItem(palette, reaction_start_id) orelse return error.FixtureReactionButtonMissing;
        if (driver.windowPid(start) != self.app.pid or sdk.GetParent(start) != palette or sdk.IsWindowEnabled(start) == 0)
            return error.FixtureWindowOwnership;
        return start;
    }

    pub fn pointToButton(self: *Runner, name: []const u8) !void {
        const deadline = sdk.GetTickCount64() + 5000;
        var reported_hit = false;
        while (true) {
            const point = try self.visibleElementCenter(name);
            driver.placePointer(self.browser, self.browser_hwnd, browser_class, point) catch |failure| {
                if (failure != error.FixturePointerTarget or self.progress() == null or sdk.GetTickCount64() >= deadline)
                    return failure;
                if (!reported_hit) {
                    const hit = sdk.GetAncestor(sdk.WindowFromPhysicalPoint(point), sdk.GA_ROOT);
                    try self.record("pointer hit while the reaction overlay is visible", .{
                        .hwnd = driver.number(hit),
                        .pid = driver.windowPid(hit),
                        .text = if (hit == self.progress()) "reaction overlay" else "other target",
                    });
                    reported_hit = true;
                }
                // An interactive overlay can temporarily occupy the page element's position.
                sdk.Sleep(50);
                continue;
            };
            try self.record("verified browser pointer", .{
                .hwnd = driver.number(self.browser_hwnd),
                .pid = self.browser.pid,
                .text = try std.fmt.allocPrint(self.alloc, "{s} at {d},{d}", .{ name, point.x, point.y }),
            });
            return;
        }
    }

    pub fn visibleElementCenter(self: *Runner, name: []const u8) !sdk.POINT {
        return (try self.waitFixtureElement(name, true)).?;
    }

    pub fn waitFixtureElement(self: *Runner, name: []const u8, visible: bool) !?sdk.POINT {
        try self.front();
        try self.record(if (visible) "wait for visible fixture element in UI Automation" else "wait for hidden fixture element in UI Automation", .{ .text = name });
        const client = try self.ensureUiaClient();
        var root = try client.root(driver.number(self.browser_hwnd));
        defer root.deinit();
        const cond = try automation.textCondition(client.automation.get().?, automation.sdk.UIA_NamePropertyId, name);
        defer automation.release(cond);
        // Chromium updates the UIA tree asynchronously after DOM visibility changes.
        const until = sdk.GetTickCount64() + 1500;
        while (sdk.GetTickCount64() < until) {
            try self.front();
            var center: ?sdk.POINT = null;
            if (try automation.objectOrNull(automation.Element, "FindFirst", root.get().?, .{ automation.sdk.TreeScope_Descendants, cond })) |element| {
                defer automation.release(element);
                const bounds = try automation.get(automation.sdk.RECT, "get_CurrentBoundingRectangle", element, .{});
                if (bounds.right > bounds.left and bounds.bottom > bounds.top) {
                    center = .{ .x = @divTrunc(bounds.left + bounds.right, 2), .y = @divTrunc(bounds.top + bounds.bottom, 2) };
                }
            }
            if ((center != null) == visible) return center;
            sdk.Sleep(30);
        }
        return if (visible) error.FixtureElementNotVisibleToAutomation else error.FixtureElementStillVisibleToAutomation;
    }
};
