const std = @import("std");
const spec_constants = @import("spec_constants");
const windows = @import("desktop_win");
const win = windows.api;
const diagnostics = @import("diagnostics.zig");
const shortcuts = @import("shortcuts.zig");
const host_bridge = @import("host_bridge.zig");
const viewport = @import("viewport.zig");
const layout_ui = @import("layout.zig");
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;

const allocator = windows.heap;
const ui_contract = @import("ui_contract");
pub const class = ui_contract.reaction_progress_class;
pub const stop_id = ui_contract.reaction_progress_stop_id;
pub const Phase = enum { running, stopping, finished };
pub const kind_labels = [_][]const u8{ "❤️ ハート", "😁 笑顔", "🎉 お祝い", "😲 驚き", "💯 100点", "ランダム（毎回）" };

pub const Reason = enum {
    completed,
    stopped,
    unknown,
    wrong_window,
    changed,
    not_registered,
    menu_closed,
    unsupported,
    unavailable,
    sync_failed,
    save_failed,
    saved,
    saved_sync_failed,
    ready,

    pub fn fromFrameState(state: @import("worker_frame").State) Reason {
        return switch (state) {
            .unknown => .unknown,
            .wrong_window => .wrong_window,
            .changed => .changed,
            .not_registered => .not_registered,
            .menu_closed => .menu_closed,
            .unsupported => .unsupported,
            .unavailable => .unavailable,
            .ready => .ready,
            else => .unavailable,
        };
    }

    pub fn fromReply(state: []const u8) Reason {
        return std.meta.stringToEnum(Reason, state) orelse .unavailable;
    }

    pub fn toDiagnosticState(self: Reason) diagnostics.State {
        return switch (self) {
            .unknown => .unknown,
            .wrong_window => .wrong_window,
            .changed => .changed,
            .not_registered => .not_registered,
            .menu_closed => .menu_closed,
            .unsupported => .unsupported,
            .unavailable => .unavailable,
            .sync_failed => .sync_failed,
            .save_failed => .save_failed,
            .ready => .ready,
            .completed, .stopped, .saved, .saved_sync_failed => .unknown,
        };
    }

    fn message(self: Reason) []const u8 {
        return switch (self) {
            .completed => "リアクションの操作が完了しました。",
            .stopped => "中止しました。",
            .unknown => "操作結果を確認できませんでした。重複防止のため自動再送しません。",
            .wrong_window => "操作先が変わったため中止しました。",
            .changed => "動画またはタブが変わったため中止しました。",
            .not_registered => "このブラウザーのボタン設定が必要です。「ボタン設定・結果…」または「設定・ヘルプ…」から設定できます。",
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
};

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
    detail: ?[]u8 = null,
    stage: enum { queued, finished } = .finished,
    settings: ?struct { kind: u8, standard: bool } = null,

    pub fn init(reason: Reason, counts: ?Counts, detail: []const u8) Result {
        return .{ .reason = reason, .counts = counts, .detail = if (detail.len == 0) null else allocator.dupe(u8, detail) catch null };
    }

    pub fn quickStart(reason: Reason, detail: []const u8) Result {
        var result = init(reason, .{ .completed = 0, .total = 0, .mean_ms = null }, detail);
        result.stage = .queued;
        return result;
    }

    pub fn deinit(self: Result) void {
        if (self.detail) |owned| allocator.free(owned);
    }

    pub fn summary(self: Result, buffer: []u8) []const u8 {
        const reason = self.reason.message();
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

    pub fn document(self: Result, alloc: std.mem.Allocator) ![]u8 {
        var buffer: [600]u8 = undefined;
        return std.fmt.allocPrint(alloc, "{s}\r\n\r\n調査用の詳細\r\n{s}", .{
            self.summary(&buffer), self.detail orelse "調査用の詳細はありません。",
        });
    }
};

pub const Overlay = struct {
    lifecycle: enum { stable, opening, cancelling_open, closing } = .stable,
    window: win.HWND = null,
    host_sink: ?host_bridge.EventSink = null,
    anchor: win.HWND = null,
    shell: WindowShell = .{},
    heading: win.HWND = null,
    summary: win.HWND = null,
    summary_cache: windows.CachedText = .{},
    summary_buf: [600]u8 = undefined,
    hint: win.HWND = null,
    stop: win.HWND = null,
    stop_visible: bool = true,
    passthrough: bool = false,
    last_stop_enabled: ?bool = null,
    last_phase: ?Phase = null,
    last_stop_key: ?shortcuts.Chord = null,
    last_palette_key: ?shortcuts.Chord = null,

    pub fn open(self: *Overlay, host: win.HWND) !void {
        return self.openWithSink(host, self.host_sink, self.anchor);
    }

    pub fn openWithSink(self: *Overlay, host: win.HWND, host_sink: ?host_bridge.EventSink, anchor: win.HWND) !void {
        if (self.window != null) {
            if (host_sink != null) self.host_sink = host_sink;
            if (anchor != null) self.anchor = anchor;
            return;
        }
        if (self.lifecycle != .stable) return error.ReactionProgressBusy;
        if (host == null) return error.CreateReactionProgress;
        self.lifecycle = .opening;
        defer self.lifecycle = .stable;
        if (!windows.registerClass(class, handle)) return error.RegisterReactionProgress;
        const border: win.DWORD = win.WS_BORDER | win.WS_CLIPCHILDREN;
        const saved_anchor = if (anchor != null) anchor else self.anchor;
        const effective_anchor = if (saved_anchor != null and win.IsWindow(saved_anchor) != 0)
            saved_anchor
        else
            win.GetForegroundWindow();
        const monitor = windows.monitorInfo(effective_anchor);
        const initial_dpi = monitor.dpi;
        const init_x = if (monitor.work_area) |area| area.left else initial_dpi.pixels(20);
        const init_y = if (monitor.work_area) |area| area.top else initial_dpi.pixels(20);
        var draft: Overlay = .{
            .host_sink = host_sink,
            .anchor = saved_anchor,
        };
        errdefer draft.close();
        const border_x = win.GetSystemMetricsForDpi(win.SM_CXBORDER, initial_dpi.value) * 2;
        const border_y = win.GetSystemMetricsForDpi(win.SM_CYBORDER, initial_dpi.value) * 2;
        draft.window = win.CreateWindowExW(
            win.WS_EX_NOACTIVATE | win.WS_EX_TOOLWINDOW | win.WS_EX_TOPMOST,
            class,
            windows.wide("リアクションの進捗"),
            windows.ws_popup | border,
            init_x,
            init_y,
            initial_dpi.pixels(400) + border_x,
            initial_dpi.pixels(230) + border_y,
            null,
            null,
            win.GetModuleHandleW(null),
            null,
        ) orelse return error.CreateReactionProgress;
        const actual_dpi = windows.Dpi.forWindow(draft.window);
        draft.shell.dpi = actual_dpi;
        try draft.shell.font.initOrReplace(actual_dpi);
        draft.heading = viewport.createControl(draft.window, "STATIC", "リアクションの進捗", 0, 0) catch return error.CreateReactionProgressControl;
        draft.summary = viewport.createControl(draft.window, "STATIC", "", 0, 0) catch return error.CreateReactionProgressControl;
        draft.hint = viewport.createControl(draft.window, "STATIC", "", 0, 0) catch return error.CreateReactionProgressControl;
        draft.stop = viewport.createControl(draft.window, "BUTTON", "停止", 0, stop_id) catch return error.CreateReactionProgressControl;
        draft.applyFonts();
        const actual_border_x = win.GetSystemMetricsForDpi(win.SM_CXBORDER, actual_dpi.value) * 2;
        const actual_border_y = win.GetSystemMetricsForDpi(win.SM_CYBORDER, actual_dpi.value) * 2;
        const target_w = actual_dpi.pixels(400) + actual_border_x;
        const target_h = @max(actual_dpi.pixels(230), actual_dpi.pixels(draft.requiredHeightDip())) + actual_border_y;
        var cur: win.RECT = undefined;
        if (win.GetWindowRect(draft.window, &cur) == 0 or
            (cur.right - cur.left) != target_w or (cur.bottom - cur.top) != target_h)
        {
            _ = win.SetWindowPos(draft.window, null, 0, 0, target_w, target_h, win.SWP_NOMOVE | win.SWP_NOZORDER | win.SWP_NOACTIVATE);
        }
        draft.resize();
        if (windows.SetWindowSubclass(draft.stop, stopButton, stop_id, @intFromPtr(self)) == 0)
            return error.CreateReactionStopButton;
        if (self.lifecycle == .cancelling_open) return error.ReactionProgressClosed;
        // Native controls dispatch synchronously. Publish all handles together.
        self.* = draft;
        _ = win.SetWindowLongPtrW(self.window, win.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
    }

    fn applyFonts(self: *Overlay) void {
        self.shell.font.applyHierarchy(self.window, &.{self.heading}, &.{self.hint});
    }

    fn applyFontsErased(ctx: *anyopaque) void {
        @as(*Overlay, @ptrCast(@alignCast(ctx))).applyFonts();
    }

    fn resize(self: *Overlay) void {
        if (self.window == null or self.stop == null) return;
        self.shell.arrangeWithCapacity(self.window, 6, self, placeControlsErased);
    }

    fn resizeErased(ctx: *anyopaque) void {
        @as(*Overlay, @ptrCast(@alignCast(ctx))).resize();
    }

    fn requiredHeightDip(self: *Overlay) i32 {
        return self.layoutPass(400, 0, false);
    }

    fn ensureMinimumHeight(self: *Overlay) bool {
        if (self.window == null) return false;
        var bounds: win.RECT = undefined;
        if (win.GetWindowRect(self.window, &bounds) == 0) return false;
        const border_y = win.GetSystemMetricsForDpi(win.SM_CYBORDER, self.shell.dpi.value) * 2;
        const min_h = self.shell.dpi.pixels(self.requiredHeightDip()) + border_y;
        const cur_w = bounds.right - bounds.left;
        const cur_h = bounds.bottom - bounds.top;
        if (cur_h < min_h) {
            return win.SetWindowPos(self.window, null, 0, 0, cur_w, min_h, win.SWP_NOMOVE | win.SWP_NOZORDER | win.SWP_NOACTIVATE) != 0;
        }
        return false;
    }

    fn placeControlsErased(ctx: *anyopaque) void {
        const self: *Overlay = @ptrCast(@alignCast(ctx));
        var client: win.RECT = undefined;
        if (win.GetClientRect(self.window, &client) == 0 or client.right <= 0 or client.bottom <= 0) return;
        _ = self.layoutPass(self.shell.dpi.fittingUnits(client.right), self.shell.dpi.fittingUnits(client.bottom), true);
    }

    fn layoutPass(self: *Overlay, width: i32, height: i32, apply: bool) i32 {
        const Space = layout_ui.Space;
        const m = layout_ui.Metrics.fromFont(self.shell.dpi, self.shell.font.line_height);
        const area = (layout_ui.Rect{ .x = 0, .y = 0, .width = width, .height = height }).inset(Space.md);
        var stack = if (apply) layout_ui.VStack.init(area, Space.sm) else layout_ui.VStack.measure(area.width, Space.sm);
        const heading_rect = stack.row(m.heading);
        if (apply) self.shell.placeRect(self.heading, heading_rect);
        if (stack.optionalBottomRow(self.stop_visible, m.button)) |btn_rect| {
            var actions = layout_ui.HStack.init(btn_rect, Space.sm);
            const stop_rect = actions.fixed(120);
            if (apply) self.shell.placeRect(self.stop, stop_rect);
        }
        const hint_rect = stack.bottomRow(@max(38, m.caption * 2));
        if (apply) self.shell.placeRect(self.hint, hint_rect);
        const summary_rect = stack.fill(92);
        if (apply) self.shell.placeRect(self.summary, summary_rect);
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
        if (!self.setPointerPassthrough(state == .finished)) return false;
        const summary_updated = self.summary_cache.setChecked(&self.summary_buf, self.summary, message) != null;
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
                .finished => std.fmt.comptimePrint("{d}秒後に自動で閉じます。詳しい結果は「ボタン設定・結果…」または「設定・ヘルプ…」から確認できます。", .{spec_constants.reaction_finish_hide_ms / 1000}),
            };
            hint_updated = windows.setTextChecked(self.hint, hint);
            if (hint_updated) {
                self.last_phase = state;
                self.last_stop_key = stop_chord;
                self.last_palette_key = palette_chord;
            }
        }
        const want_enabled = state == .running;
        if (self.last_stop_enabled != want_enabled) {
            self.last_stop_enabled = want_enabled;
            _ = win.EnableWindow(self.stop, @intFromBool(want_enabled));
        }
        const want_stop = state != .finished;
        if (self.stop_visible != want_stop) {
            self.stop_visible = want_stop;
            _ = win.ShowWindow(self.stop, if (want_stop) win.SW_SHOWNA else win.SW_HIDE);
            const resized = if (want_stop) self.ensureMinimumHeight() else false;
            if (!resized) self.resize();
        }
        return summary_updated and hint_updated;
    }

    fn setPointerPassthrough(self: *Overlay, enabled: bool) bool {
        if (self.passthrough == enabled) return true;
        // A layered, transparent window passes mouse input to windows beneath it.
        const flags = win.WS_EX_LAYERED | win.WS_EX_TRANSPARENT;
        const before: u32 = @bitCast(win.GetWindowLongW(self.window, win.GWL_EXSTYLE));
        if (before == 0) return false;
        const after = if (enabled) before | flags else before & ~@as(u32, flags);
        if (after == before) {
            self.passthrough = enabled;
            return true;
        }
        if (win.SetWindowLongW(self.window, win.GWL_EXSTYLE, @bitCast(after)) == 0) return false;
        if (enabled and win.SetLayeredWindowAttributes(self.window, 0, 255, win.LWA_ALPHA) == 0) {
            _ = win.SetWindowLongW(self.window, win.GWL_EXSTYLE, @bitCast(before));
            return false;
        }
        self.passthrough = enabled;
        return true;
    }

    pub fn setAnchor(self: *Overlay, anchor: win.HWND) void {
        self.anchor = anchor;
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
            fn applyFontsErased(raw: *anyopaque) void {
                @as(*@This(), @ptrCast(@alignCast(raw))).overlay.applyFonts();
            }
            fn placeErased(raw: *anyopaque) anyerror!bool {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                return ctx.overlay.positionInArea(ctx.area, true) != 0;
            }
        };
        var ctx: PlaceCtx = .{ .overlay = self, .area = work_area };
        const converged = self.shell.convergeMonitorDpi(self.window, target.dpi, &ctx, PlaceCtx.applyFontsErased, PlaceCtx.placeErased) catch return false;
        if (converged.dpi_changed) {
            WindowShell.finishDpiResize(self.window, had_before, before, self, Overlay.resizeErased, false);
        }
        return converged.placed and win.IsWindowVisible(self.window) != 0;
    }

    fn onDpiChangedErased(ctx: *anyopaque, hwnd: win.HWND, area: ?win.RECT, _: win.LPARAM) void {
        const self: *Overlay = @ptrCast(@alignCast(ctx));
        var before: win.RECT = undefined;
        const had_before = win.GetClientRect(hwnd, &before) != 0;
        _ = self.positionInArea(area, false);
        WindowShell.finishDpiResize(hwnd, had_before, before, self, Overlay.resizeErased, true);
    }

    fn onDestroyErased(ctx: *anyopaque, hwnd: win.HWND) void {
        const self: *Overlay = @ptrCast(@alignCast(ctx));
        if (self.window == hwnd) {
            self.window = null;
            self.shell.deinit();
            self.* = .{};
        }
    }

    const window_hooks: window_shell.WindowHooks = .{
        .ctlColor = overlayCtlColorErased,
        .applyFonts = applyFontsErased,
        .resize = resizeErased,
        .onDpiChanged = onDpiChangedErased,
        .onDestroy = onDestroyErased,
        .use_viewport = false,
    };

    fn positionInArea(self: *Overlay, area: ?win.RECT, show_topmost: bool) win.BOOL {
        const border_x = win.GetSystemMetricsForDpi(win.SM_CXBORDER, self.shell.dpi.value) * 2;
        const border_y = win.GetSystemMetricsForDpi(win.SM_CYBORDER, self.shell.dpi.value) * 2;
        var next_w = self.shell.dpi.pixels(400) + border_x;
        var next_h = self.shell.dpi.pixels(self.requiredHeightDip()) + border_y;
        var position: win.POINT = .{ .x = 0, .y = 0 };
        var flags: win.UINT = if (show_topmost)
            win.SWP_NOACTIVATE | win.SWP_SHOWWINDOW
        else
            win.SWP_NOZORDER | win.SWP_NOACTIVATE;
        if (area) |work| {
            next_w = @max(1, @min(next_w, work.right - work.left));
            next_h = @max(1, @min(next_h, work.bottom - work.top));
            const planned: win.RECT = .{ .left = 0, .top = 0, .right = next_w, .bottom = next_h };
            position = positionInWorkArea(work, planned, self.shell.dpi.pixels(20));
        } else flags |= win.SWP_NOMOVE;
        return win.SetWindowPos(self.window, if (show_topmost) win.HWND_TOPMOST else null, position.x, position.y, next_w, next_h, flags);
    }

    pub fn hide(self: Overlay) void {
        if (self.window != null) _ = win.ShowWindow(self.window, win.SW_HIDE);
    }
};

fn positionInWorkArea(area: win.RECT, bounds: win.RECT, margin: i32) win.POINT {
    return .{
        .x = @min(area.left + margin, @max(area.left, area.right - (bounds.right - bounds.left))),
        .y = @min(area.top + margin, @max(area.top, area.bottom - (bounds.bottom - bounds.top))),
    };
}

fn overlayCtlColorErased(ctx: *anyopaque, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) ?win.LRESULT {
    const overlay: *Overlay = @ptrCast(@alignCast(ctx));
    return windows.handleCtlColorRoles(message, wparam, lparam, .{ .muted = &.{overlay.hint} });
}

fn handle(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
    const ptr: usize = @bitCast(win.GetWindowLongPtrW(hwnd, win.GWLP_USERDATA));
    if (ptr != 0) {
        const overlay: *Overlay = @ptrFromInt(ptr);
        if (overlay.shell.handleCommon(hwnd, message, wparam, lparam, false, overlay, &Overlay.window_hooks)) |result| return result;
    } else {
        return switch (message) {
            win.WM_MOUSEACTIVATE => win.MA_NOACTIVATE,
            win.WM_CLOSE => blk: {
                _ = win.ShowWindow(hwnd, win.SW_HIDE);
                break :blk 0;
            },
            else => WindowShell.handleUnboundWindow(hwnd, message, wparam, lparam, true),
        };
    }
    return switch (message) {
        win.WM_MOUSEACTIVATE => win.MA_NOACTIVATE,
        win.WM_CLOSE => blk: {
            _ = win.ShowWindow(hwnd, win.SW_HIDE);
            break :blk 0;
        },
        else => win.DefWindowProcW(hwnd, message, wparam, lparam),
    };
}

fn stopButton(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, id: win.UINT_PTR, data: win.DWORD_PTR) callconv(.winapi) win.LRESULT {
    switch (message) {
        win.WM_MOUSEACTIVATE => return win.MA_NOACTIVATE,
        win.WM_LBUTTONDOWN, win.BM_CLICK => {
            // The button's default pointer handler can request focus. Stopping never needs focus.
            if (win.IsWindowEnabled(hwnd) != 0 and data != 0) {
                const overlay: *const Overlay = @ptrFromInt(data);
                if (overlay.host_sink) |sink| sink.postEvent(.stop_reaction);
            }
            return 0;
        },
        win.WM_LBUTTONUP, win.WM_LBUTTONDBLCLK => return 0,
        win.WM_NCDESTROY => _ = windows.RemoveWindowSubclass(hwnd, stopButton, id),
        else => {},
    }
    return windows.DefSubclassProc(hwnd, message, wparam, lparam);
}

test "reaction progress positions inside the browser monitor work area" {
    try @import("test_mode.zig").requireHeadless();
    const bounds: win.RECT = .{ .left = 0, .top = 0, .right = 400, .bottom = 228 };
    const area: win.RECT = .{ .left = -1920, .top = -100, .right = 0, .bottom = 900 };
    try std.testing.expectEqual(win.POINT{ .x = -1900, .y = -80 }, positionInWorkArea(area, bounds, 20));
    const tight: win.RECT = .{ .left = 800, .top = 200, .right = 1210, .bottom = 428 };
    try std.testing.expectEqual(win.POINT{ .x = 810, .y = 200 }, positionInWorkArea(tight, bounds, 20));
}

test "reaction results distinguish an unknown operation from a stop and preserve details" {
    try @import("test_mode.zig").requireHeadless();
    var detail = "fixture detail".*;
    const result = Result.init(.unknown, .{ .completed = 2, .total = 10, .mean_ms = 201 }, &detail);
    defer result.deinit();
    detail[0] = 'x';
    const document = try result.document(std.testing.allocator);
    defer std.testing.allocator.free(document);
    try std.testing.expect(std.mem.indexOf(u8, document, "自動再送しません") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "操作済み 2 / 10 回（平均開始間隔 201 ms）") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "fixture detail") != null);
    try std.testing.expectEqual(Reason.menu_closed, Reason.fromReply("menu_closed"));
    try std.testing.expect(!std.mem.eql(u8, Reason.stopped.message(), Reason.unknown.message()));
    var key_buffer: [30]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl+Shift+F12", shortcuts.label(try shortcuts.parse("^+F12"), &key_buffer));
}

test "reaction results show the settings of the job that produced them" {
    try @import("test_mode.zig").requireHeadless();
    const counts: Counts = .{ .completed = 1, .total = 1, .mean_ms = null };
    var palette_job = Result.init(.completed, counts, "");
    defer palette_job.deinit();
    palette_job.settings = .{ .kind = 1, .standard = false };
    var shortcut_job = Result.init(.completed, counts, "");
    defer shortcut_job.deinit();
    shortcut_job.settings = .{ .kind = 6, .standard = true };

    var buffer: [600]u8 = undefined;
    const current = palette_job.summary(&buffer);
    try std.testing.expect(std.mem.indexOf(u8, current, "適用：今回の設定 / ❤️ ハート") != null);
    try std.testing.expect(std.mem.indexOf(u8, current, "標準設定") == null);
    try std.testing.expect(std.mem.indexOf(u8, shortcut_job.summary(&buffer), "適用：標準設定 / ランダム（毎回）") != null);
}
