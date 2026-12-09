const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const shortcuts = @import("shortcuts.zig");
const host_bridge = @import("host_bridge.zig");
const viewport = @import("viewport.zig");
const desktop_core = @import("desktop_core");
const layout_ui = desktop_core.layout;
const ui_state = desktop_core.ui_state;
const ui_tokens = desktop_core.ui_tokens;
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;

const allocator = windows.heap;
const spec_constants = @import("spec_constants");
const ui_contract = @import("ui_contract");
pub const class = ui_contract.reaction_progress_class;
pub const stop_id = ui_contract.reaction_progress_stop_id;
pub const summary_id = ui_contract.reaction_progress_summary_id;
pub const finish_hide_ms: u32 = spec_constants.reaction_finish_hide_ms;
pub const Phase = ui_state.OverlayPhase;
pub const kind_labels = [_][]const u8{ "❤️ ハート", "😁 笑顔", "🎉 お祝い", "😲 驚き", "💯 100点", "ランダム（毎回）" };

pub const Reason = ui_contract.ReactionProgressReason;

pub fn reasonFromFrameState(state: @import("worker").protocol.State) Reason {
    return switch (state) {
        .unknown => .unknown,
        .wrong_window => .wrong_window,
        .changed => .changed,
        .not_registered => .not_registered,
        .menu_closed => .menu_closed,
        .unsupported => .unsupported,
        .unavailable => .unavailable,
        .ready => .ready,
        .cancelled => .stopped,
        else => .unavailable,
    };
}

pub fn reasonToFrameState(reason: Reason) @import("worker").protocol.State {
    return switch (reason) {
        .unknown => .unknown,
        .wrong_window => .wrong_window,
        .changed => .changed,
        .not_registered => .not_registered,
        .menu_closed => .menu_closed,
        .unsupported => .unsupported,
        .unavailable, .sync_failed, .save_failed => .unavailable,
        .ready => .ready,
        .none, .completed, .stopped, .saved, .saved_sync_failed => .unknown,
    };
}

fn reasonMessage(reason: Reason) []const u8 {
    return switch (reason) {
        .none => "",
        .completed => "リアクションの操作が完了しました。",
        .stopped => "中止しました。",
        .unknown => "操作結果を確認できませんでした。重複防止のため自動再送しません。",
        .wrong_window => "操作先が変わったため中止しました。",
        .changed => "動画またはタブが変わったため中止しました。",
        .not_registered => "このブラウザーのボタン設定が必要です。「ボタン設定…」または「設定・ヘルプ…」から設定できます。",
        .menu_closed => "登録したメニューが見つかりません。♡にマウスを重ねて5種類を表示してください。",
        .unsupported => "リアクションボタンを確認できませんでした。♡のメニューを開いてください。",
        .unavailable => "動画またはリアクションボタンを確認できませんでした。",
        .sync_failed => "登録情報をワーカーへ反映できなかったため、操作を中止しました。次回の操作時に再同期します。",
        .save_failed => "登録を保存できませんでした。以前の登録を保持しています。",
        .saved => "リアクションボタンを登録しました。「送らずに確認」で試せます。",
        .saved_sync_failed => "登録を保存しました。次回の操作時にワーカーへ再同期します。",
        .ready => "5種類のリアクションを確認しました。送信はしていません。",
    };
}

pub const Counts = struct {
    completed: u32,
    total: u32,
    mean_ms: ?u64,

    pub fn text(self: Counts, buffer: []u8) ![]const u8 {
        return if (self.mean_ms) |ms|
            std.fmt.bufPrint(buffer, "操作済み {d} / {d} 回（平均開始間隔 {d} ms）", .{ self.completed, self.total, ms })
        else
            std.fmt.bufPrint(buffer, "操作済み {d} / {d} 回", .{ self.completed, self.total });
    }
};

pub const Result = struct {
    reason: Reason,
    counts: ?Counts = null,
    stage: enum { queued, finished } = .finished,
    settings: ?struct { kind: u8, standard: bool } = null,

    pub fn init(reason: Reason, counts: ?Counts) Result {
        return .{ .reason = reason, .counts = counts };
    }

    pub fn quickStart(reason: Reason) Result {
        var result = init(reason, .{ .completed = 0, .total = 0, .mean_ms = null });
        result.stage = .queued;
        return result;
    }

    pub fn summary(self: Result, buffer: []u8) []const u8 {
        const reason = reasonMessage(self.reason);
        if (self.stage == .queued)
            return std.fmt.bufPrint(buffer, "{s}\r\nショートカットの開始前に終了しました。操作済み 0 回。", .{reason}) catch reason;
        const counts = self.counts orelse return reason;
        var count_buffer: [120]u8 = undefined;
        const count_text = counts.text(&count_buffer) catch return reason;
        var applied_buffer: [96]u8 = undefined;
        const applied = if (self.settings) |settings| label: {
            if (settings.kind == 0 or settings.kind > kind_labels.len) break :label "";
            break :label std.fmt.bufPrint(&applied_buffer, "適用：{s} / {s}\r\n", .{
                if (settings.standard) "標準設定" else "今回の設定",
                kind_labels[settings.kind - 1],
            }) catch "";
        } else "";
        return std.fmt.bufPrint(buffer, "{s}\r\n{s}{s}\r\nYouTube側で受理された回数は未確認です。", .{ reason, applied, count_text }) catch reason;
    }
};

pub const Overlay = struct {
    const Tokens = ui_tokens.OverlayTokens;
    const width_dip: i32 = Tokens.width;
    const min_height_dip: i32 = Tokens.min_height;

    lifecycle: enum { stable, opening, cancelling_open, closing } = .stable,
    window: win.HWND = null,
    anchor: win.HWND = null,
    summary: win.HWND = null,
    stop: win.HWND = null,
    shell: WindowShell = .{},
    heading: win.HWND = null,
    summary_cache: windows.CachedText = .{},
    hint: win.HWND = null,
    projection: ui_state.OverlayProjection = .{},
    projection_applied: bool = false,
    last_phase: ?Phase = null,
    last_stop_key: ?shortcuts.Chord = null,
    last_palette_key: ?shortcuts.Chord = null,

    pub fn open(self: *Overlay, host: win.HWND) !void {
        return self.openWithPort(host, self.shell.host_port, self.anchor);
    }

    pub fn openWithPort(self: *Overlay, host: win.HWND, host_port: ?host_bridge.HostPort, anchor: win.HWND) !void {
        if (self.window != null) {
            if (host_port != null) self.shell.host_port = host_port;
            if (anchor != null) self.anchor = anchor;
            return;
        }
        if (self.lifecycle != .stable) return error.ReactionProgressBusy;
        if (host == null) return error.CreateReactionProgress;
        self.lifecycle = .opening;
        defer self.lifecycle = .stable;
        if (!windows.registerClass(class, handle)) return error.RegisterReactionProgress;
        const saved_anchor = if (anchor != null) anchor else self.anchor;
        const effective_anchor = if (saved_anchor != null and win.IsWindow(saved_anchor) != 0)
            saved_anchor
        else
            win.GetForegroundWindow();
        const monitor = windows.monitorInfo(effective_anchor);
        const initial_dpi = monitor.dpi;
        const init_x = if (monitor.work_area) |area| area.left else initial_dpi.pixels(Tokens.anchor_margin);
        const init_y = if (monitor.work_area) |area| area.top else initial_dpi.pixels(Tokens.anchor_margin);
        var draft: Overlay = .{
            .anchor = saved_anchor,
            .shell = .{ .host_port = host_port },
        };
        errdefer draft.close();
        const initial_size = outerSize(initial_dpi, min_height_dip);
        draft.window = draft.shell.createPopupWindow(
            win.WS_EX_NOACTIVATE | win.WS_EX_TOOLWINDOW | win.WS_EX_TOPMOST,
            class,
            windows.wide("リアクションの進捗"),
            win.WS_BORDER,
            init_x,
            init_y,
            initial_size.w,
            initial_size.h,
            null,
        ) catch return error.CreateReactionProgress;
        const actual_dpi = windows.Dpi.forWindow(draft.window);
        draft.shell.dpi = actual_dpi;
        try draft.shell.font.initOrReplace(actual_dpi);
        draft.heading = viewport.createControl(draft.window, "STATIC", "リアクションの進捗", 0, 0) catch return error.CreateReactionProgressControl;
        draft.summary = viewport.createControl(draft.window, "STATIC", "", 0, summary_id) catch return error.CreateReactionProgressControl;
        draft.hint = viewport.createControl(draft.window, "STATIC", "", 0, 0) catch return error.CreateReactionProgressControl;
        draft.stop = viewport.createControl(draft.window, "BUTTON", "停止", 0, stop_id) catch return error.CreateReactionProgressControl;
        window_shell.applyRoleFonts(draft.shell.font, draft.window, &draft.roleEntries(), true);
        const target = outerSize(actual_dpi, @max(min_height_dip, draft.requiredHeightDip()));
        var cur: win.RECT = undefined;
        if (win.GetWindowRect(draft.window, &cur) == 0 or
            (cur.right - cur.left) != target.w or (cur.bottom - cur.top) != target.h)
        {
            _ = windows.resizeTopLevelNoActivate(draft.window, target.w, target.h);
        }
        draft.resize();
        if (win.SetWindowSubclass(draft.stop, stopButton, stop_id, @intFromPtr(self)) == 0)
            return error.CreateReactionStopButton;
        if (self.lifecycle == .cancelling_open) return error.ReactionProgressClosed;
        // Native controls dispatch synchronously. Publish all handles together.
        self.* = draft;
        _ = win.SetWindowLongPtrW(self.window, win.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
    }

    fn roleEntries(self: *const Overlay) [2]window_shell.RoleEntry {
        return .{
            .{ .hwnd = self.heading, .role = .heading },
            .{ .hwnd = self.hint, .role = .caption_muted },
        };
    }

    fn resize(self: *Overlay) void {
        if (self.window == null or self.stop == null) return;
        self.shell.arrange(self.window, 6, self, placeControls);
    }

    fn requiredHeightDip(self: *Overlay) i32 {
        return self.layoutPass(width_dip, 0, false);
    }

    /// Outer window size (client DIPs scaled to `dpi` plus both non-client borders) at the fixed overlay width.
    fn outerSize(dpi: windows.Dpi, height_dip: i32) struct { w: i32, h: i32 } {
        return .{
            .w = dpi.pixels(width_dip) + win.GetSystemMetricsForDpi(win.SM_CXBORDER, dpi.value) * 2,
            .h = dpi.pixels(height_dip) + win.GetSystemMetricsForDpi(win.SM_CYBORDER, dpi.value) * 2,
        };
    }

    fn ensureMinimumHeight(self: *Overlay) bool {
        if (self.window == null) return false;
        var bounds: win.RECT = undefined;
        if (win.GetWindowRect(self.window, &bounds) == 0) return false;
        const min_h = outerSize(self.shell.dpi, self.requiredHeightDip()).h;
        const cur_w = bounds.right - bounds.left;
        const cur_h = bounds.bottom - bounds.top;
        if (cur_h < min_h) {
            return windows.resizeTopLevelNoActivate(self.window, cur_w, min_h);
        }
        return false;
    }

    fn placeControls(self: *Overlay) void {
        var client: win.RECT = undefined;
        if (win.GetClientRect(self.window, &client) == 0 or client.right <= 0 or client.bottom <= 0) return;
        _ = self.layoutPass(self.shell.dpi.fittingUnits(client.right), self.shell.dpi.fittingUnits(client.bottom), true);
    }

    fn layoutPass(self: *Overlay, width: i32, height: i32, apply: bool) i32 {
        const Space = layout_ui.Space;
        const m = layout_ui.Metrics.fromFont(self.shell.dpi, self.shell.font.line_height);
        const area = (layout_ui.Rect{ .x = 0, .y = 0, .width = width, .height = height }).inset(Space.md);
        const p = layout_ui.Placer(WindowShell).init(if (apply) &self.shell else null);
        var stack = p.stack(area, Space.sm);
        p.place(self.heading, stack.row(m.heading));
        if (stack.optionalBottomRow(self.projection.stop_visible, m.button)) |btn_rect| {
            var actions = layout_ui.HStack.init(btn_rect, Space.sm);
            p.place(self.stop, actions.fixed(Tokens.stop_button_w));
        }
        p.place(self.hint, stack.bottomRow(@max(Tokens.hint_min_h, m.caption * 2)));
        p.place(self.summary, stack.fill(Tokens.summary_min_h));
        return stack.requiredHeight(Space.md);
    }

    pub fn close(self: *Overlay) void {
        switch (self.lifecycle) {
            .opening => {
                self.lifecycle = .cancelling_open;
                return;
            },
            .cancelling_open, .closing => return,
            .stable => {},
        }
        var window = self.window;
        var shell = self.shell;
        self.* = .{ .lifecycle = .closing };
        defer self.* = .{};
        shell.closeWindow(&window);
    }

    pub fn update(self: *Overlay, message: []const u8, keys: shortcuts.Bindings, state: Phase) bool {
        if (self.window == null) return false;
        const next_proj = ui_state.deriveOverlayProjection(state);
        if (!self.setPointerPassthrough(next_proj.pointer_passthrough)) return false;
        const summary_updated = self.summary_cache.setChecked(self.summary, message) != null;
        const stop_chord = keys[@intFromEnum(shortcuts.Action.stop)];
        const palette_chord = keys[@intFromEnum(shortcuts.Action.palette)];
        const hint_changed = self.last_phase != state or
            (state == .running and (!std.meta.eql(self.last_stop_key, stop_chord) or !std.meta.eql(self.last_palette_key, palette_chord)));
        var hint_updated = true;
        if (hint_changed) {
            var stop_buffer: [30]u8 = undefined;
            var palette_buffer: [30]u8 = undefined;
            var hint_buffer: [240]u8 = undefined;
            const stop = shortcuts.label(stop_chord, &stop_buffer);
            const palette = shortcuts.label(palette_chord, &palette_buffer);
            const hint = switch (state) {
                .running => windows.fmtTruncate(&hint_buffer, "{s} で停止　{s} で進捗を表示", .{ stop, palette }),
                .stopping => "実行中の操作が終わるのを待っています…",
                .finished => std.fmt.comptimePrint("{d}秒後に自動で閉じます。", .{finish_hide_ms / 1000}),
            };
            hint_updated = windows.setTextChecked(self.hint, hint);
            if (hint_updated) {
                self.last_phase = state;
                self.last_stop_key = stop_chord;
                self.last_palette_key = palette_chord;
            }
        }
        const prev_proj = self.projection;
        if (!self.projection_applied or prev_proj.stop_enabled != next_proj.stop_enabled) {
            window_shell.setEnabledIfChanged(self.stop, next_proj.stop_enabled);
        }
        const visibility_changed = prev_proj.stop_visible != next_proj.stop_visible;
        self.projection = next_proj;
        self.projection_applied = true;
        if (visibility_changed) {
            window_shell.setVisibleIfChanged(self.stop, next_proj.stop_visible);
            const resized = if (next_proj.stop_visible) self.ensureMinimumHeight() else false;
            if (!resized) self.resize();
        }
        return summary_updated and hint_updated;
    }

    fn setPointerPassthrough(self: *Overlay, enabled: bool) bool {
        if (self.projection.pointer_passthrough == enabled) return true;
        // A layered, transparent window passes mouse input to windows beneath it.
        const flags = win.WS_EX_LAYERED | win.WS_EX_TRANSPARENT;
        const before: u32 = @bitCast(win.GetWindowLongW(self.window, win.GWL_EXSTYLE));
        if (before == 0) return false;
        const after = if (enabled) before | flags else before & ~@as(u32, flags);
        if (after == before) {
            self.projection.pointer_passthrough = enabled;
            return true;
        }
        if (win.SetWindowLongW(self.window, win.GWL_EXSTYLE, @bitCast(after)) == 0) return false;
        if (enabled and win.SetLayeredWindowAttributes(self.window, 0, 255, win.LWA_ALPHA) == 0) {
            _ = win.SetWindowLongW(self.window, win.GWL_EXSTYLE, @bitCast(before));
            return false;
        }
        self.projection.pointer_passthrough = enabled;
        return true;
    }

    pub fn show(self: *Overlay) void {
        _ = self.showChecked();
    }

    pub fn showChecked(self: *Overlay) bool {
        if (self.window == null) return false;
        const anchor = if (win.IsWindow(self.anchor) != 0) self.anchor else win.GetForegroundWindow();
        const target = windows.monitorInfo(anchor);
        const work_area = target.work_area orelse windows.workArea(self.window);
        var before: win.RECT = undefined;
        const had_before = win.GetClientRect(self.window, &before) != 0;
        const PlaceCtx = struct {
            overlay: *Overlay,
            area: ?win.RECT,
            fn placeErased(raw: *anyopaque) anyerror!bool {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                return ctx.overlay.positionInArea(ctx.area, true) != 0;
            }
        };
        var ctx: PlaceCtx = .{ .overlay = self, .area = work_area };
        const converged = self.shell.convergeMonitorDpi(self.window, target.dpi, self, window_hooks.applyFonts, &ctx, PlaceCtx.placeErased) catch return false;
        if (converged.dpi_changed) {
            WindowShell.finishDpiResize(self.window, had_before, before, self, window_shell.thunk0(Overlay, Overlay.resize), false);
        }
        return converged.placed and win.IsWindowVisible(self.window) != 0;
    }

    fn onDpiChanged(self: *Overlay, hwnd: win.HWND, area: ?win.RECT, _: win.LPARAM) void {
        var before: win.RECT = undefined;
        const had_before = win.GetClientRect(hwnd, &before) != 0;
        _ = self.positionInArea(area, false);
        WindowShell.finishDpiResize(hwnd, had_before, before, self, window_shell.thunk0(Overlay, Overlay.resize), true);
    }

    fn finishDestroyed(self: *Overlay, hwnd: win.HWND) void {
        if (self.window == hwnd) {
            var shell = self.shell;
            self.* = .{};
            shell.deinit();
        }
    }

    const window_hooks = window_shell.makeWindowHooks(Overlay, .{
        .roleEntries = roleEntries,
        .resize = resize,
        .onDpiChanged = onDpiChanged,
        .scrollable = false,
    });

    fn positionInArea(self: *Overlay, area: ?win.RECT, show_topmost: bool) win.BOOL {
        const size = outerSize(self.shell.dpi, self.requiredHeightDip());
        var next_w = size.w;
        var next_h = size.h;
        var position: win.POINT = .{ .x = 0, .y = 0 };
        if (area) |work| {
            next_w = @max(1, @min(next_w, work.right - work.left));
            next_h = @max(1, @min(next_h, work.bottom - work.top));
            const planned: win.RECT = .{ .left = 0, .top = 0, .right = next_w, .bottom = next_h };
            position = positionInWorkArea(work, planned, self.shell.dpi.pixels(Tokens.anchor_margin));
        }
        return @intFromBool(windows.placeTopLevelNoActivate(self.window, position.x, position.y, next_w, next_h, area != null, show_topmost));
    }

    pub fn hide(self: Overlay) void {
        window_shell.hideWindow(self.window);
    }
};

fn positionInWorkArea(area: win.RECT, bounds: win.RECT, margin: i32) win.POINT {
    return .{
        .x = @min(area.left + margin, @max(area.left, area.right - (bounds.right - bounds.left))),
        .y = @min(area.top + margin, @max(area.top, area.bottom - (bounds.bottom - bounds.top))),
    };
}

/// `Overlay` publishes `GWLP_USERDATA` only after construction succeeds, so it keeps a custom prologue
/// instead of `WindowShell.makeWndProc`; activation and close stay non-activating in both states.
fn handle(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
    const ptr: usize = @bitCast(win.GetWindowLongPtrW(hwnd, win.GWLP_USERDATA));
    const bound: ?*Overlay = if (ptr == 0) null else @ptrFromInt(ptr);
    if (bound) |overlay| {
        switch (overlay.shell.handleCommon(hwnd, message, wparam, lparam, false, overlay, &Overlay.window_hooks)) {
            .unhandled => {},
            .handled => |result| return result,
            .destroyed => |result| {
                overlay.finishDestroyed(hwnd);
                return result;
            },
        }
    }
    return switch (message) {
        win.WM_MOUSEACTIVATE => win.MA_NOACTIVATE,
        win.WM_CLOSE => blk: {
            window_shell.hideWindow(hwnd);
            break :blk 0;
        },
        else => if (bound != null)
            win.DefWindowProcW(hwnd, message, wparam, lparam)
        else
            WindowShell.handleUnboundWindow(hwnd, message, wparam, lparam, true),
    };
}

fn stopButton(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, id: win.UINT_PTR, data: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
    switch (message) {
        win.WM_MOUSEACTIVATE => return win.MA_NOACTIVATE,
        win.WM_LBUTTONDOWN, win.BM_CLICK => {
            // The button's default pointer handler can request focus. Stopping never needs focus.
            if (win.IsWindowEnabled(hwnd) != 0 and data != 0) {
                const overlay: *const Overlay = @ptrFromInt(data);
                if (overlay.shell.host_port) |port| port.send(.request_stop_reaction);
            }
            return 0;
        },
        win.WM_LBUTTONUP, win.WM_LBUTTONDBLCLK => return 0,
        win.WM_NCDESTROY => _ = win.RemoveWindowSubclass(hwnd, stopButton, id),
        else => {},
    }
    return win.DefSubclassProc(hwnd, message, wparam, lparam);
}

test "reaction progress positions inside the browser monitor work area" {
    const bounds: win.RECT = .{ .left = 0, .top = 0, .right = 400, .bottom = 228 };
    const area: win.RECT = .{ .left = -1920, .top = -100, .right = 0, .bottom = 900 };
    try std.testing.expectEqual(win.POINT{ .x = -1900, .y = -80 }, positionInWorkArea(area, bounds, 20));
    const tight: win.RECT = .{ .left = 800, .top = 200, .right = 1210, .bottom = 428 };
    try std.testing.expectEqual(win.POINT{ .x = 810, .y = 200 }, positionInWorkArea(tight, bounds, 20));
}

test "reaction results distinguish an unknown operation from a stop" {
    const result = Result.init(.unknown, .{ .completed = 2, .total = 10, .mean_ms = 201 });
    var summary_buf: [600]u8 = undefined;
    const summary = result.summary(&summary_buf);
    try std.testing.expect(std.mem.indexOf(u8, summary, "自動再送しません") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "操作済み 2 / 10 回（平均開始間隔 201 ms）") != null);
    try std.testing.expect(!std.mem.eql(u8, reasonMessage(.stopped), reasonMessage(.unknown)));
    try std.testing.expectEqual(Reason.stopped, reasonFromFrameState(.cancelled));
    var key_buffer: [30]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl+Shift+F12", shortcuts.label(try shortcuts.parse("^+F12"), &key_buffer));
}

test "reaction results show the settings of the job that produced them" {
    const counts: Counts = .{ .completed = 1, .total = 1, .mean_ms = null };
    var palette_job = Result.init(.completed, counts);
    palette_job.settings = .{ .kind = 1, .standard = false };
    var shortcut_job = Result.init(.completed, counts);
    shortcut_job.settings = .{ .kind = 6, .standard = true };

    var buffer: [600]u8 = undefined;
    const current = palette_job.summary(&buffer);
    try std.testing.expect(std.mem.indexOf(u8, current, "適用：今回の設定 / ❤️ ハート") != null);
    try std.testing.expect(std.mem.indexOf(u8, current, "標準設定") == null);
    try std.testing.expect(std.mem.indexOf(u8, shortcut_job.summary(&buffer), "適用：標準設定 / ランダム（毎回）") != null);
}
