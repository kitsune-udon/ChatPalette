const std = @import("std");
const ui_contract = @import("ui_contract");
const cdp = @import("cdp.zig");
const driver = @import("win.zig");
const harness = @import("../harness.zig");
const observations = @import("observations.zig");
const fixture_unit = @import("fixture_unit.zig");
const worker = @import("worker");

const w = driver.w;
const win_core = driver.win_core;
const test_abi = driver.test_abi;
const uia = worker.uia_api;
const automation = worker.win_api;
const State = observations.State;
const Observation = observations.Observation;
const Modifiers = observations.Modifiers;
const Case = observations.Case;
const Report = observations.Report;
const allocator = fixture_unit.allocator;

pub const browser_class = driver.wide("Chrome_WidgetWin_1");
pub const database = "data/settings.json";

pub const ReactionMenuPosition = enum(u8) {
    register = 1,
    confirm = 2,

    pub fn label(self: ReactionMenuPosition) []const u8 {
        return switch (self) {
            .register => ui_contract.ui_labels.reaction_menu_register,
            .confirm => ui_contract.ui_labels.reaction_menu_check,
        };
    }
};

fn startBrowser(alloc: std.mem.Allocator, browser_exe: []const u8, directory: []const u8, profile: []const u8, proxy_arg: []const u8) !driver.Child {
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
    if (exit.* != null and !child.running()) {
        child.finishJob() catch |failure| {
            if (report.cleanup_error == null) report.cleanup_error = @errorName(failure);
        };
        return;
    }
    defer child.finishJob() catch |failure| {
        if (report.cleanup_error == null) report.cleanup_error = @errorName(failure);
    };
    exit.* = child.closeGracefully(class) catch |failure| {
        if (report.cleanup_error == null) report.cleanup_error = @errorName(failure);
        return;
    };
    if (exit.*.? != 0 and report.cleanup_error == null) report.cleanup_error = "UnexpectedFixtureProcessExit";
}

fn debuggingPort(alloc: std.mem.Allocator, browser: driver.Child, profile: []const u8) !u16 {
    const path = try std.fs.path.join(alloc, &.{ profile, "DevToolsActivePort" });
    const Ctx = struct {
        browser: driver.Child,
        path: []const u8,
        fn probe(ctx: @This()) !?u16 {
            if (std.fs.cwd().readFileAlloc(allocator, ctx.path, 4096)) |data| {
                defer allocator.free(data);
                if (fixture_unit.parsePort(data)) |port| {
                    if (try driver.ownsLocalListener(ctx.browser, port)) return port;
                } else |_| {}
            } else |failure| switch (failure) {
                error.FileNotFound, error.AccessDenied, error.SharingViolation => {},
                else => return failure,
            }
            return null;
        }
    };
    return harness.pollUntil(
        u16,
        15000,
        harness.default_poll_ms,
        error.FixtureDebuggingPortUnavailable,
        browser.supervised(),
        Ctx{ .browser = browser, .path = path },
        Ctx.probe,
    ) catch |err| switch (err) {
        error.ProductExitedEarly => return error.FixtureDebuggingPortUnavailable,
        else => return err,
    };
}

fn waitPage(browser: driver.Child, hwnd: win_core.HWND, port: u16, attempts: *u32) !cdp.Page {
    const Ctx = struct {
        browser: driver.Child,
        hwnd: win_core.HWND,
        port: u16,
        attempts: *u32,
        fn probe(ctx: @This()) !?cdp.Page {
            if (!ctx.browser.owned(ctx.hwnd, browser_class)) return error.FixtureWindowOwnership;
            if (!try driver.ownsLocalListener(ctx.browser, ctx.port)) return error.FixtureListenerOwnership;
            ctx.attempts.* += 1;
            if (cdp.Page.open(allocator, ctx.port)) |page| return page else |failure| {
                if (failure != error.DevToolsTabPending) return failure;
            }
            return null;
        }
    };
    return harness.pollUntil(
        cdp.Page,
        10000,
        harness.default_poll_ms,
        error.FixtureDevToolsPageTimeout,
        browser.supervised(),
        Ctx{ .browser = browser, .hwnd = hwnd, .port = port, .attempts = attempts },
        Ctx.probe,
    ) catch |err| switch (err) {
        error.ProductExitedEarly => return error.FixtureWindowOwnership,
        else => return err,
    };
}

pub const BrowserSession = struct {
    child: driver.Child,
    hwnd: win_core.HWND,
    page: cdp.Page,

    pub fn open(
        alloc: std.mem.Allocator,
        browser_exe: []const u8,
        directory: []const u8,
        profile: []const u8,
        proxy_arg: []const u8,
        report: *Report,
        exit_slot: *?u32,
        pid_slot: ?*?u32,
        hwnd_slot: ?*?usize,
        attempts_slot: ?*u32,
    ) !BrowserSession {
        const child = try startBrowser(alloc, browser_exe, directory, profile, proxy_arg);
        errdefer {
            closeChild(child, browser_class, exit_slot, report);
            child.deinit();
        }
        if (pid_slot) |slot| slot.* = child.pid;
        const hwnd = try child.waitWindow(browser_class, true, 10000);
        if (hwnd_slot) |slot| slot.* = driver.number(hwnd);
        const port = try debuggingPort(alloc, child, profile);
        var local_attempts: u32 = 0;
        var page = try waitPage(child, hwnd, port, attempts_slot orelse &local_attempts);
        errdefer page.close();
        try page.navigate();
        try child.activate(hwnd, browser_class);
        return .{ .child = child, .hwnd = hwnd, .page = page };
    }

    pub fn close(self: *BrowserSession, exit_slot: *?u32, report: *Report) void {
        self.page.close();
        closeChild(self.child, browser_class, exit_slot, report);
        self.child.deinit();
    }
};

pub fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn require(ok: bool) !void {
    if (!ok) return error.FixtureObservationMismatch;
}

pub fn waitDocument(browser: driver.Child, hwnd: win_core.HWND, page: *cdp.Page) !void {
    var poll = std.heap.ArenaAllocator.init(allocator);
    defer poll.deinit();
    const Ctx = struct {
        browser: driver.Child,
        hwnd: win_core.HWND,
        page: *cdp.Page,
        poll: *std.heap.ArenaAllocator,
        fn probe(ctx: @This()) !?void {
            try ctx.browser.foreground(ctx.hwnd, browser_class);
            _ = ctx.poll.reset(.retain_capacity);
            const value = try ctx.page.evaluate(ctx.poll.allocator(), "location.href === '" ++ cdp.fixture_url ++ "' && window.fixture?.identity === 'chatpalette-zig-offline-1'");
            if (value == .bool and value.bool) return {};
            return null;
        }
    };
    return harness.pollUntil(
        void,
        6000,
        harness.default_poll_ms,
        error.BrowserFixtureDocumentMissing,
        browser.supervised(),
        Ctx{ .browser = browser, .hwnd = hwnd, .page = page, .poll = &poll },
        Ctx.probe,
    ) catch |err| switch (err) {
        error.ProductExitedEarly => return error.FixtureWindowOwnership,
        else => return err,
    };
}

pub const Want = union(enum) {
    active: []const u8,
    chat: []const u8,
    event: []const u8,
    enter,
    reactions: usize,
    tab_chat,

    pub fn matches(self: Want, state: State) bool {
        return switch (self) {
            .active => |value| equal(state.active, value),
            .chat => |value| equal(state.chat, value),
            .event => |value| state.count(value) > 0,
            .enter => state.count("Enter") > 0,
            .reactions => |value| state.reactions.len >= value,
            .tab_chat => state.visible and state.focused and equal(state.active, "input") and equal(state.url, cdp.fixture_url),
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
    browser_hwnd: win_core.HWND,
    app: driver.Child,
    host: win_core.HWND,
    page: *cdp.Page,
    started: u64,
    keyboard: driver.Keyboard = .{},
    uia_client: ?uia.UiaCore = null,
    current: ?*Case = null,

    pub fn deinit(self: *Runner) void {
        if (self.uia_client) |*client| {
            client.deinit();
            self.uia_client = null;
        }
    }

    pub fn pollApp(self: *Runner, comptime T: type, timeout_ms: u64, interval_ms: u32, timeout_err: anyerror, ctx: anytype, comptime probe: fn (@TypeOf(ctx)) anyerror!?T) !T {
        return harness.pollUntil(T, timeout_ms, interval_ms, timeout_err, self.app.supervised(), ctx, probe) catch |err| switch (err) {
            error.ProductExitedEarly => return error.FixtureAppExited,
            else => return err,
        };
    }

    pub fn pollBrowser(self: *Runner, comptime T: type, timeout_ms: u64, interval_ms: u32, timeout_err: anyerror, ctx: anytype, comptime probe: fn (@TypeOf(ctx)) anyerror!?T) !T {
        return harness.pollUntil(T, timeout_ms, interval_ms, timeout_err, self.browser.supervised(), ctx, probe) catch |err| switch (err) {
            error.ProductExitedEarly => return error.FixtureWindowOwnership,
            else => return err,
        };
    }

    pub fn waitWindowHidden(self: *Runner, hwnd: win_core.HWND, class: []const u16, destroy: bool, timeout_ms: u64, timeout_err: anyerror) !void {
        const Ctx = struct {
            app: driver.Child,
            hwnd: win_core.HWND,
            class: []const u16,
            destroy: bool,
            fn probe(ctx: @This()) !?void {
                const open = ctx.app.owned(ctx.hwnd, ctx.class) and (ctx.destroy or win_core.IsWindowVisible(ctx.hwnd) != 0);
                return if (!open) {} else null;
            }
        };
        try self.pollApp(void, timeout_ms, harness.default_poll_ms, timeout_err, Ctx{
            .app = self.app,
            .hwnd = hwnd,
            .class = class,
            .destroy = destroy,
        }, Ctx.probe);
    }

    pub fn waitProgressHidden(self: *Runner, timeout_ms: u64) !void {
        try self.pollApp(void, timeout_ms, harness.default_poll_ms, error.FixtureProgressDidNotHide, self, struct {
            fn probe(runner: *Runner) !?void {
                return if (runner.progress() == null) {} else null;
            }
        }.probe);
    }

    pub fn ensureUiaClient(self: *Runner) !*uia.UiaCore {
        if (self.uia_client == null) self.uia_client = try uia.UiaCore.init();
        return &self.uia_client.?;
    }

    pub fn record(self: *Runner, label: []const u8, detail: Observation) !void {
        const current_case = self.current orelse return;
        var data = detail;
        data.at_ms = win_core.GetTickCount64() - self.started;
        data.label = label;
        data.foreground = driver.number(win_core.GetForegroundWindow());
        try current_case.observations.append(self.alloc, data);
    }

    fn isOwnedBrowserChild(self: *const Runner, hwnd: win_core.HWND) bool {
        return hwnd != null and driver.windowPid(hwnd) == self.browser.pid and
            w.GetAncestor(hwnd, test_abi.GA_ROOTOWNER) == self.browser_hwnd;
    }

    fn recordUnexpectedForeground(self: *Runner, hwnd: win_core.HWND) !void {
        const pid = driver.windowPid(hwnd);
        const title: ?[]const u8 = if (pid == self.browser.pid) driver.text(self.alloc, self.browser, hwnd) catch null else null;
        try self.record("unexpected foreground window", .{ .hwnd = driver.number(hwnd), .pid = pid, .text = title orelse driver.processName(self.alloc, pid) });
    }

    /// Reclaims browser foreground strictly at an inter-scenario idle boundary when an external
    /// Windows Sandbox logon task (e.g. `rgnupdt.exe`) or residual app window holds focus between
    /// cases. Active scenarios continue to enforce `front()` strictly and fail with `FixtureForegroundChanged`.
    pub fn ensureIdleBoundaryForeground(self: *Runner) !void {
        if (!self.app.running()) return error.FixtureAppExited;
        if (!self.browser.owned(self.browser_hwnd, browser_class)) return error.FixtureWindowOwnership;
        const active = win_core.GetForegroundWindow();
        if (active == self.browser_hwnd or self.isOwnedBrowserChild(active)) return;
        const pid = driver.windowPid(active);
        try self.record("foreground reclaimed at idle boundary", .{
            .hwnd = driver.number(active),
            .pid = pid,
            .text = driver.processName(self.alloc, pid),
        });
        try self.browser.activate(self.browser_hwnd, browser_class);
        try self.front();
    }

    pub fn front(self: *Runner) !void {
        if (!self.app.running()) return error.FixtureAppExited;
        if (!self.browser.owned(self.browser_hwnd, browser_class)) return error.FixtureWindowOwnership;
        const first_active = win_core.GetForegroundWindow();
        if (first_active == self.browser_hwnd) return;
        const transient_null = first_active == null;
        if (transient_null or self.isOwnedBrowserChild(first_active)) {
            const probe = struct {
                fn run(runner: *Runner) !?win_core.HWND {
                    const active = win_core.GetForegroundWindow();
                    if (active == runner.browser_hwnd) return active;
                    if (active == null) return null;
                    if (!runner.isOwnedBrowserChild(active)) return error.FixtureForegroundChanged;
                    return null;
                }
            }.run;
            if (self.pollApp(win_core.HWND, 200, 10, error.FixtureForegroundChanged, self, probe)) |active| {
                try self.browser.foreground(active, browser_class);
                const label = if (transient_null)
                    "transient null foreground returned to the browser"
                else
                    "owned browser child returned focus to the browser";
                return self.record(label, .{ .hwnd = driver.number(first_active), .pid = self.browser.pid });
            } else |err| switch (err) {
                error.FixtureForegroundChanged => {},
                else => return err,
            }
        }
        try self.recordUnexpectedForeground(win_core.GetForegroundWindow());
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
        var poll = std.heap.ArenaAllocator.init(allocator);
        defer poll.deinit();
        const Ctx = struct {
            runner: *Runner,
            page: *cdp.Page,
            poll: *std.heap.ArenaAllocator,
            fn probe(ctx: @This()) !?void {
                try ctx.runner.front();
                _ = ctx.poll.reset(.retain_capacity);
                const shown = try ctx.page.evaluate(ctx.poll.allocator(), "document.visibilityState === 'visible' && location.href === '" ++ cdp.fixture_url ++ "'");
                return if (shown == .bool and shown.bool) {} else null;
            }
        };
        try self.pollBrowser(void, 3500, 25, error.FixtureTabNotSelected, Ctx{
            .runner = self,
            .page = page,
            .poll = &poll,
        }, Ctx.probe);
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

    pub fn observeOther(self: *Runner, other: driver.Child, window: win_core.HWND, page: *cdp.Page, label: []const u8) !State {
        if (!other.owned(window, browser_class)) return error.FixtureWindowOwnership;
        const value = try page.evaluate(self.alloc, "window.fixture.state()");
        const state = try std.json.parseFromValueLeaky(State, self.alloc, value, .{});
        try self.record(label, .{ .pid = other.pid, .hwnd = driver.number(window), .state = state });
        return state;
    }

    pub fn waitPageState(self: *Runner, page: *cdp.Page, want: Want, label: []const u8, timeout_ms: u64, timeout_err: anyerror) !State {
        var poll_arena = std.heap.ArenaAllocator.init(allocator);
        defer poll_arena.deinit();
        const Ctx = struct {
            runner: *Runner,
            page: *cdp.Page,
            want: Want,
            label: []const u8,
            poll: *std.heap.ArenaAllocator,
            fn probe(ctx: @This()) !?State {
                try ctx.runner.front();
                _ = ctx.poll.reset(.retain_capacity);
                const poll_alloc = ctx.poll.allocator();
                if (!ctx.runner.browser.owned(ctx.runner.browser_hwnd, browser_class)) return error.FixtureWindowOwnership;
                const raw = try ctx.page.evaluate(poll_alloc, "window.fixture.state()");
                const state = try std.json.parseFromValueLeaky(State, poll_alloc, raw, .{});
                if (ctx.want.matches(state)) {
                    const owned = try std.json.parseFromValueLeaky(State, ctx.runner.alloc, raw, .{ .allocate = .alloc_always });
                    try ctx.runner.record(ctx.label, .{ .pid = ctx.runner.browser.pid, .hwnd = driver.number(ctx.runner.browser_hwnd), .state = owned });
                    return owned;
                }
                return null;
            }
        };
        return self.pollApp(State, timeout_ms, 25, timeout_err, Ctx{
            .runner = self,
            .page = page,
            .want = want,
            .label = label,
            .poll = &poll_arena,
        }, Ctx.probe) catch |err| {
            if (err == timeout_err and timeout_err == error.BrowserFixtureStateTimeout) {
                _ = self.observe(label, false) catch {};
            }
            return err;
        };
    }

    pub fn waitState(self: *Runner, want: Want, label: []const u8, timeout: u32) !State {
        return self.waitPageState(self.page, want, label, timeout, error.BrowserFixtureStateTimeout);
    }

    pub fn assertStoppedReactions(
        self: *Runner,
        snap: ui_contract.ReactionProgressSnapshot,
        min_count: usize,
        sleep_ms: u32,
        stopped_label: []const u8,
        after_label: []const u8,
    ) !State {
        const stopped = try self.observe(stopped_label, false);
        try require(stopped.reactions.len >= min_count and stopped.reactions.len < 10);
        try require(snap.reason == .stopped and snap.completed == stopped.reactions.len and snap.total == 10);
        win_core.Sleep(sleep_ms);
        const after_stop = try self.observe(after_label, false);
        try require(after_stop.reactions.len == stopped.reactions.len);
        return after_stop;
    }

    pub fn keys(self: *Runner, keys_requested: []const i16) !void {
        try self.front();
        try self.record("browser keys", .{ .keys = try self.alloc.dupe(i16, keys_requested), .pid = self.browser.pid, .hwnd = driver.number(self.browser_hwnd) });
        try self.keyboard.send(self.browser, self.browser_hwnd, browser_class, keys_requested);
    }

    pub fn modifiers(self: *Runner, label: []const u8) !Modifiers {
        try self.front();
        const state: Modifiers = .{
            .ctrl = win_core.GetAsyncKeyState(win_core.VK_CONTROL) < 0,
            .alt = win_core.GetAsyncKeyState(win_core.VK_MENU) < 0,
            .left_ctrl = win_core.GetAsyncKeyState(win_core.VK_LCONTROL) < 0,
            .left_alt = win_core.GetAsyncKeyState(win_core.VK_LMENU) < 0,
        };
        try self.record(label, .{ .modifiers = state });
        return state;
    }

    pub fn chord(self: *Runner, key: i16) !void {
        try self.chordWith(key, @intCast(win_core.VK_LMENU));
    }

    pub fn chordWith(self: *Runner, key: i16, modifier: i16) !void {
        const lctrl: i16 = @intCast(win_core.VK_LCONTROL);
        try self.keys(&.{ lctrl, modifier, key, -key, -modifier, -lctrl });
    }

    pub fn returnFromOwnedUi(self: *Runner) !void {
        const probe = struct {
            fn run(runner: *Runner) !?void {
                const foreground = win_core.GetForegroundWindow();
                if (foreground == runner.browser_hwnd or driver.windowPid(foreground) == runner.app.pid) return {};
                if (foreground != null and !runner.isOwnedBrowserChild(foreground)) return error.FixtureForegroundChanged;
                return null;
            }
        }.run;
        self.pollApp(void, 200, 10, error.FixtureForegroundChanged, self, probe) catch |err| switch (err) {
            error.FixtureForegroundChanged => {
                try self.recordUnexpectedForeground(win_core.GetForegroundWindow());
                return err;
            },
            else => return err,
        };
        try self.browser.activate(self.browser_hwnd, browser_class);
        try self.front();
    }

    pub fn foregroundPalette(self: *Runner, palette: win_core.HWND) !void {
        if (win_core.GetForegroundWindow() != palette) {
            try self.front();
            try self.record("isolated palette activation fallback", .{ .pid = self.app.pid, .hwnd = driver.number(palette) });
            try self.app.activate(palette, ui_contract.palette_class);
        }
        try self.app.foreground(palette, ui_contract.palette_class);
    }

    pub fn closePalette(self: *Runner, palette: win_core.HWND) !void {
        try self.closeOwnedDialog(palette, ui_contract.palette_class, .hide, 1500, error.PaletteDidNotClose);
    }

    pub fn paletteMenuByLabel(self: *Runner, button_id: c_int, label: []const u8) !void {
        try self.chord('Q');
        const palette = self.app.waitWindow(ui_contract.palette_class, true, 1200) catch retry: {
            try self.front();
            try self.record("isolated host menu-open fallback", .{ .pid = self.app.pid, .hwnd = driver.number(self.host) });
            try self.app.post(self.host, ui_contract.instance_class, ui_contract.wm_tray, 0, w.WM_LBUTTONDBLCLK);
            break :retry try self.app.waitWindow(ui_contract.palette_class, true, 3500);
        };
        try self.foregroundPalette(palette);
        if (button_id == @intFromEnum(ui_contract.PaletteId.reaction_menu)) {
            const rx_tab = w.GetDlgItem(palette, @intFromEnum(ui_contract.PaletteId.tab_reaction));
            if (driver.windowPid(rx_tab) != self.app.pid or w.GetAncestor(rx_tab, w.GA_ROOT) != palette) return error.FixtureWindowOwnership;
            try self.app.post(rx_tab, driver.wide("Button"), w.BM_CLICK, 0, 0);
        }
        const button = w.GetDlgItem(palette, button_id);
        if (driver.windowPid(button) != self.app.pid or w.GetAncestor(button, w.GA_ROOT) != palette) return error.FixtureWindowOwnership;
        try self.app.post(button, driver.wide("Button"), w.BM_CLICK, 0, 0);
        const MenuCtx = struct {
            app: driver.Child,
            palette: win_core.HWND,
            fn probe(ctx: @This()) !?win_core.HWND {
                if (!driver.supportMenuTracked(ctx.app, ctx.palette, ui_contract.palette_class)) return null;
                if (ctx.app.window(driver.wide("#32768"), true)) |found| return found;
                return null;
            }
        };
        const popup = try self.pollApp(win_core.HWND, 4500, harness.default_poll_ms, error.FixtureMenuNotOwned, MenuCtx{
            .app = self.app,
            .palette = palette,
        }, MenuCtx.probe);
        const client = try self.ensureUiaClient();
        const uia_auto = client.automation.get().?;
        var condition = try automation.textCondition(uia_auto, automation.sdk.UIA_NamePropertyId, label);
        defer condition.deinit();
        const InvokeCtx = struct {
            app: driver.Child,
            palette: win_core.HWND,
            popup: win_core.HWND,
            uia: *automation.Automation,
            cond: *automation.Condition,
            fn probe(ctx: @This()) !?void {
                if (!driver.supportMenuTracked(ctx.app, ctx.palette, ui_contract.palette_class)) return error.FixtureMenuNotOwned;
                var root = automation.object(automation.Element, "ElementFromHandle", ctx.uia, .{@as(automation.sdk.UIA_HWND, @ptrFromInt(driver.number(ctx.popup)))}) catch return null;
                defer root.deinit();
                var item = automation.objectOrNull(automation.Element, "FindFirst", root.get().?, .{ automation.sdk.TreeScope_Descendants, ctx.cond }) catch return null;
                defer item.deinit();
                const el = item.get() orelse return null;
                var invoker = (try automation.invoker(el)) orelse return null;
                defer invoker.deinit();
                try invoker.operate();
                return {};
            }
        };
        try self.record(if (button_id == @intFromEnum(ui_contract.PaletteId.reaction_menu)) "verified reaction menu item invoke" else "verified support menu item invoke", .{
            .pid = self.app.pid,
            .hwnd = driver.number(palette),
            .text = label,
        });
        try self.pollApp(void, 3000, harness.default_poll_ms, error.FixtureMenuPosition, InvokeCtx{
            .app = self.app,
            .palette = palette,
            .popup = popup,
            .uia = uia_auto,
            .cond = condition.get().?,
        }, InvokeCtx.probe);
    }

    pub fn reactionMenu(self: *Runner, position: ReactionMenuPosition) !void {
        try self.paletteMenuByLabel(@intFromEnum(ui_contract.PaletteId.reaction_menu), position.label());
    }

    pub fn progress(self: *Runner) win_core.HWND {
        return self.app.window(ui_contract.reaction_progress_class, true);
    }

    pub fn waitStatusTip(self: *Runner, expected: []const u8) !void {
        var last_buf: ?[]u8 = null;
        defer if (last_buf) |buf| allocator.free(buf);
        var poll = std.heap.ArenaAllocator.init(allocator);
        defer poll.deinit();
        const Ctx = struct {
            runner: *Runner,
            expected: []const u8,
            last_buf: *?[]u8,
            poll: *std.heap.ArenaAllocator,
            fn probe(ctx: @This()) !?void {
                try ctx.runner.front();
                if (ctx.runner.app.window(ui_contract.status_tip_class, true)) |tip| {
                    _ = ctx.poll.reset(.retain_capacity);
                    const value = driver.text(ctx.poll.allocator(), ctx.runner.app, tip) catch |err| switch (err) {
                        // StatusTip destroys its HWND after 3.5s; retry if a prior toast closed mid-read.
                        error.FixtureWindowOwnership, error.FixtureWindowText => return null,
                        else => return err,
                    };
                    if (std.mem.startsWith(u8, value, ctx.expected)) {
                        try ctx.runner.record("owned status tip", .{ .text = try ctx.runner.alloc.dupe(u8, value), .pid = ctx.runner.app.pid, .hwnd = driver.number(tip) });
                        return {};
                    }
                    if (ctx.last_buf.*) |buf| allocator.free(buf);
                    ctx.last_buf.* = try allocator.dupe(u8, value);
                }
                return null;
            }
        };
        return self.pollApp(void, 3500, 25, error.FixtureStatusTipTimeout, Ctx{
            .runner = self,
            .expected = expected,
            .last_buf = &last_buf,
            .poll = &poll,
        }, Ctx.probe) catch |err| switch (err) {
            error.FixtureStatusTipTimeout => {
                const recorded_last: ?[]const u8 = if (last_buf) |buf| try self.alloc.dupe(u8, buf) else null;
                try self.record("status tip timeout", .{ .text = recorded_last, .hwnd = driver.number(self.app.window(ui_contract.palette_class, true)) });
                return err;
            },
            else => return err,
        };
    }

    pub fn closeOwnedDialog(self: *Runner, dialog: win_core.HWND, class: []const u16, closure: enum { hide, destroy }, timeout_ms: u64, timeout_err: anyerror) !void {
        if (driver.windowPid(win_core.GetForegroundWindow()) == self.app.pid) try self.returnFromOwnedUi();
        try self.app.post(dialog, class, w.WM_CLOSE, 0, 0);
        try self.waitWindowHidden(dialog, class, closure == .destroy, timeout_ms, timeout_err);
        try self.front();
    }

    pub fn progressTextWith(self: *Runner, alloc: std.mem.Allocator, overlay: win_core.HWND) ![]const u8 {
        if (!self.app.owned(overlay, ui_contract.reaction_progress_class)) return error.FixtureWindowOwnership;
        const summary = w.GetDlgItem(overlay, ui_contract.reaction_progress_summary_id);
        if (summary == null) return error.FixtureProgressSummary;
        return driver.text(alloc, self.app, summary);
    }

    pub fn progressText(self: *Runner, overlay: win_core.HWND) ![]const u8 {
        return self.progressTextWith(self.alloc, overlay);
    }

    pub fn reactionProgressState(self: *Runner) !ui_contract.ReactionProgressSnapshot {
        if (!self.app.owned(self.host, ui_contract.instance_class)) return error.FixtureWindowOwnership;
        var result: w.DWORD_PTR = 0;
        if (w.SendMessageTimeoutW(self.host, ui_contract.wm_reaction_progress_state, 0, 0, w.SMTO_ABORTIFHUNG, 1000, &result) == 0)
            return error.FixtureOperationStateUnavailable;
        return ui_contract.ReactionProgressSnapshot.unpack(result) orelse error.FixtureOperationStateUnavailable;
    }

    pub fn waitReactionPhase(self: *Runner, expected: ui_contract.ReactionProgressPhase, label: []const u8, timeout: u32) !ui_contract.ReactionProgressSnapshot {
        const Ctx = struct {
            runner: *Runner,
            expected: ui_contract.ReactionProgressPhase,
            label: []const u8,
            fn probe(ctx: @This()) !?ui_contract.ReactionProgressSnapshot {
                const snap = try ctx.runner.reactionProgressState();
                if (snap.phase == ctx.expected) {
                    const overlay = ctx.runner.progress() orelse return null;
                    try ctx.runner.front();
                    const text = ctx.runner.progressText(overlay) catch null;
                    try ctx.runner.record(ctx.label, .{ .text = text, .hwnd = driver.number(overlay), .pid = ctx.runner.app.pid });
                    return snap;
                }
                return null;
            }
        };
        return self.pollApp(ui_contract.ReactionProgressSnapshot, timeout, 25, error.FixtureProgressTimeout, Ctx{
            .runner = self,
            .expected = expected,
            .label = label,
        }, Ctx.probe) catch |err| switch (err) {
            error.FixtureProgressTimeout => {
                if (self.progress()) |hwnd| try self.record("last progress", .{ .text = self.progressText(hwnd) catch null, .hwnd = driver.number(hwnd), .pid = self.app.pid });
                return err;
            },
            else => return err,
        };
    }

    pub const FinishedReaction = struct {
        snapshot: ui_contract.ReactionProgressSnapshot,
        text: []const u8,
    };

    pub fn waitReactionFinished(self: *Runner, expected_reason: ui_contract.ReactionProgressReason, label: []const u8, timeout: u32) !FinishedReaction {
        const Ctx = struct {
            runner: *Runner,
            expected_reason: ui_contract.ReactionProgressReason,
            label: []const u8,
            fn probe(ctx: @This()) !?FinishedReaction {
                const snap = try ctx.runner.reactionProgressState();
                if ((snap.phase == .finished or snap.phase == .idle) and snap.reason == ctx.expected_reason) {
                    try ctx.runner.front();
                    const overlay = ctx.runner.progress();
                    const text = if (overlay) |hwnd| (try ctx.runner.progressText(hwnd)) else "";
                    try ctx.runner.record(ctx.label, .{ .text = text, .hwnd = driver.number(overlay), .pid = ctx.runner.app.pid });
                    return .{ .snapshot = snap, .text = text };
                }
                return null;
            }
        };
        return self.pollApp(FinishedReaction, timeout, 25, error.FixtureProgressTimeout, Ctx{
            .runner = self,
            .expected_reason = expected_reason,
            .label = label,
        }, Ctx.probe) catch |err| switch (err) {
            error.FixtureProgressTimeout => {
                if (self.progress()) |hwnd| try self.record("last progress", .{ .text = self.progressText(hwnd) catch null, .hwnd = driver.number(hwnd), .pid = self.app.pid });
                return err;
            },
            else => return err,
        };
    }

    pub fn waitPriorReaction(self: *Runner) !void {
        const Ctx = struct {
            runner: *Runner,
            fn probe(ctx: @This()) !?void {
                try ctx.runner.front();
                const snap = try ctx.runner.reactionProgressState();
                if (snap.phase == .idle or snap.phase == .finished) {
                    if (snap.phase == .finished) {
                        const overlay = ctx.runner.app.window(ui_contract.reaction_progress_class, false);
                        const summary = if (overlay) |hwnd| ctx.runner.progressText(hwnd) catch null else null;
                        try ctx.runner.record("prior reaction reached a terminal state before event reset", .{ .text = summary, .hwnd = driver.number(overlay), .pid = ctx.runner.app.pid });
                    }
                    return {};
                }
                return null;
            }
        };
        try self.pollApp(void, 11000, 25, error.PriorReactionDidNotFinish, Ctx{ .runner = self }, Ctx.probe);
    }

    /// Queries the real client-coordinate center of `item_index` in a cross-process ListView
    /// via UI Automation `get_CurrentBoundingRectangle` (zero cross-process memory injection).
    pub fn listViewItemCenter(self: *Runner, list: win_core.HWND, item_index: usize) !win_core.POINT {
        const dpi = test_abi.SetThreadDpiAwarenessContext(w.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse return error.FixtureDpiContext;
        defer _ = test_abi.SetThreadDpiAwarenessContext(dpi);
        const client = try self.ensureUiaClient();
        var list_el = try client.root(driver.number(list));
        defer list_el.deinit();
        var cond = try automation.integerCondition(client.automation.get().?, automation.sdk.UIA_ControlTypePropertyId, automation.sdk.UIA_ListItemControlTypeId);
        defer cond.deinit();
        const Ctx = struct {
            list: win_core.HWND,
            list_el: *automation.Element,
            cond: *automation.Condition,
            item_index: usize,
            fn probe(ctx: @This()) !?win_core.POINT {
                var items = try automation.objectOrNull(automation.Elements, "FindAll", ctx.list_el, .{ automation.sdk.TreeScope_Children, ctx.cond });
                defer items.deinit();
                const arr = items.get() orelse return null;
                const count = try automation.get(c_int, "get_Length", arr, .{});
                if (count < 0 or ctx.item_index >= @as(usize, @intCast(count))) return null;
                var item = try automation.objectOrNull(automation.Element, "GetElement", arr, .{@as(c_int, @intCast(ctx.item_index))});
                defer item.deinit();
                const el = item.get() orelse return null;
                const bounds = try automation.get(automation.sdk.RECT, "get_CurrentBoundingRectangle", el, .{});
                if (bounds.right <= bounds.left or bounds.bottom <= bounds.top) return null;
                var pt: win_core.POINT = .{
                    .x = @divTrunc(bounds.left + bounds.right, 2),
                    .y = @divTrunc(bounds.top + bounds.bottom, 2),
                };
                _ = w.MapWindowPoints(null, ctx.list, &pt, 1);
                if (pt.x < 0 or pt.y < 0) return null;
                return pt;
            }
        };
        return self.pollApp(win_core.POINT, 1500, 25, error.FixtureListViewRectUnavailable, Ctx{
            .list = list,
            .list_el = list_el.get().?,
            .cond = cond.get().?,
            .item_index = item_index,
        }, Ctx.probe);
    }

    pub fn editAllowed(self: *Runner) !bool {
        if (!self.app.owned(self.host, ui_contract.instance_class)) return error.FixtureWindowOwnership;
        var result: w.DWORD_PTR = 0;
        if (w.SendMessageTimeoutW(self.host, ui_contract.wm_management_edit_allowed, 0, 0, w.SMTO_ABORTIFHUNG, 1000, &result) == 0 or result > 1)
            return error.FixtureOperationStateUnavailable;
        return result == 1;
    }

    pub fn waitUntilEditableAnyForeground(self: *Runner, timeout_ms: u64) !void {
        try self.pollApp(void, timeout_ms, harness.default_poll_ms, error.FixtureOperationDidNotFinish, self, struct {
            fn probe(runner: *Runner) !?void {
                return if (try runner.editAllowed()) {} else null;
            }
        }.probe);
    }

    pub fn waitUntilEditable(self: *Runner) !void {
        try self.waitUntilEditableAnyForeground(5000);
        try self.front();
    }

    pub fn recordRestartFailure(self: *Runner) !void {
        try self.front();
        try self.record("replacement failure after remapped shortcut", .{ .pid = self.app.pid });
    }

    pub fn paletteReactionButton(self: *Runner, palette: win_core.HWND) !win_core.HWND {
        if (!self.app.owned(palette, ui_contract.palette_class) or win_core.IsWindowVisible(palette) == 0) return error.FixtureWindowOwnership;
        const start = w.GetDlgItem(palette, @intFromEnum(ui_contract.PaletteId.start)) orelse return error.FixtureReactionButtonMissing;
        if (driver.windowPid(start) != self.app.pid or w.GetParent(start) != palette or w.IsWindowEnabled(start) == 0)
            return error.FixtureWindowOwnership;
        return start;
    }

    pub fn pointToButton(self: *Runner, name: []const u8) !void {
        var reported_hit = false;
        const Ctx = struct {
            runner: *Runner,
            name: []const u8,
            reported_hit: *bool,
            fn probe(ctx: @This()) !?void {
                const point = try ctx.runner.visibleElementCenter(ctx.name);
                driver.placePointer(ctx.runner.browser, ctx.runner.browser_hwnd, browser_class, point) catch |failure| {
                    if (failure != error.FixturePointerTarget or ctx.runner.progress() == null)
                        return failure;
                    if (!ctx.reported_hit.*) {
                        const hit = w.GetAncestor(test_abi.WindowFromPhysicalPoint(point), w.GA_ROOT);
                        try ctx.runner.record("pointer hit while the reaction overlay is visible", .{
                            .hwnd = driver.number(hit),
                            .pid = driver.windowPid(hit),
                            .text = if (hit == ctx.runner.progress()) "reaction overlay" else "other target",
                        });
                        ctx.reported_hit.* = true;
                    }
                    // An interactive overlay can temporarily occupy the page element's position.
                    return null;
                };
                try ctx.runner.record("verified browser pointer", .{
                    .hwnd = driver.number(ctx.runner.browser_hwnd),
                    .pid = ctx.runner.browser.pid,
                    .text = try std.fmt.allocPrint(ctx.runner.alloc, "{s} at {d},{d}", .{ ctx.name, point.x, point.y }),
                });
                return {};
            }
        };
        try self.pollApp(void, 5000, 25, error.FixturePointerTarget, Ctx{
            .runner = self,
            .name = name,
            .reported_hit = &reported_hit,
        }, Ctx.probe);
    }

    pub fn visibleElementCenter(self: *Runner, name: []const u8) !win_core.POINT {
        return (try self.waitFixtureElement(name, true)).?;
    }

    pub fn waitFixtureElement(self: *Runner, name: []const u8, visible: bool) !?win_core.POINT {
        try self.front();
        try self.record(if (visible) "wait for visible fixture element in UI Automation" else "wait for hidden fixture element in UI Automation", .{ .text = name });
        const client = try self.ensureUiaClient();
        var root = try client.root(driver.number(self.browser_hwnd));
        defer root.deinit();
        var cond = try automation.textCondition(client.automation.get().?, automation.sdk.UIA_NamePropertyId, name);
        defer cond.deinit();
        // Chromium updates the UIA tree asynchronously after DOM visibility changes.
        const Ctx = struct {
            runner: *Runner,
            root_el: *automation.Element,
            cond: *automation.Condition,
            visible: bool,
            fn probe(ctx: @This()) !??win_core.POINT {
                try ctx.runner.front();
                var center: ?win_core.POINT = null;
                var found = try automation.objectOrNull(automation.Element, "FindFirst", ctx.root_el, .{ automation.sdk.TreeScope_Descendants, ctx.cond });
                defer found.deinit();
                if (found.get()) |element| {
                    const bounds = try automation.get(automation.sdk.RECT, "get_CurrentBoundingRectangle", element, .{});
                    if (bounds.right > bounds.left and bounds.bottom > bounds.top) {
                        center = .{ .x = @divTrunc(bounds.left + bounds.right, 2), .y = @divTrunc(bounds.top + bounds.bottom, 2) };
                    }
                }
                if ((center != null) == ctx.visible) return center;
                return null;
            }
        };
        const timeout_err: anyerror = if (visible) error.FixtureElementNotVisibleToAutomation else error.FixtureElementStillVisibleToAutomation;
        return self.pollBrowser(?win_core.POINT, 1500, 25, timeout_err, Ctx{
            .runner = self,
            .root_el = root.get().?,
            .cond = cond.get().?,
            .visible = visible,
        }, Ctx.probe);
    }
};
