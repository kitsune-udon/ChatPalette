const std = @import("std");
const windows = @import("desktop_win");
const diagnostics = @import("diagnostics.zig");
const host_bridge = @import("host_bridge.zig");
const viewport = @import("viewport.zig");
const layout_ui = @import("layout.zig");
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const NoticeBanner = window_shell.NoticeBanner;
const win = windows.api;
const allocator = windows.heap;

const ui_contract = @import("ui_contract");
pub const class_name = ui_contract.document_class;
pub const cancel_id = ui_contract.document_cancel_id;
pub const copy_id = ui_contract.document_copy_id;
pub const refresh_document_id = ui_contract.document_refresh_id;
pub const document_id = ui_contract.document_edit_id;
pub const modeless_document_property = @import("ui_contract").modeless_document_property;

pub const DiagnosticSource = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque, bool) diagnostics.Snapshot,
};

pub const DiagnosticDocument = struct {
    source: DiagnosticSource,
    version: []const u8,
};

pub const DocumentWindow = struct {
    window: win.HWND = null,
    original_focus: win.HWND = null,
    close_requested: bool = false,
    shell: WindowShell = .{},
    document: win.HWND = null,
    document_ready: bool = false,
    diagnostic: ?DiagnosticDocument = null,
    refresh_document: win.HWND = null,
    document_status: win.HWND = null,
    status_banner: NoticeBanner = .{},
    status_buf: [160]u8 = undefined,
    copy_button: win.HWND = null,
    cancel: win.HWND = null,
    finishing: bool = false,
    nested_loop_sink: ?host_bridge.NestedLoopSink = null,

    fn open(self: *DocumentWindow, parent: win.HWND, title: [:0]const u16, allow_copy: bool) !void {
        if (!windows.registerClass(class_name, handleDocumentWindow)) return error.RegisterSupportDialog;
        const style: win.DWORD = windows.ws_popup | win.WS_CAPTION | win.WS_SYSMENU | win.WS_CLIPCHILDREN;
        self.window = self.shell.createOwnedDialog(
            class_name,
            title,
            style,
            604,
            530,
            parent,
            self,
        ) catch |err| return if (err == error.CreateWindowFailed) error.CreateSupportDialog else err;
        self.document = try viewport.createControl(self.window, "EDIT", "", win.ES_READONLY | win.ES_MULTILINE | win.ES_AUTOVSCROLL | win.WS_BORDER | win.WS_VSCROLL | win.WS_TABSTOP, document_id);
        if (self.diagnostic != null) {
            self.refresh_document = try viewport.createControl(self.window, "BUTTON", "最新の状態に更新", win.WS_TABSTOP, refresh_document_id);
        }
        if (self.diagnostic != null or allow_copy) {
            self.status_banner = .{ .always_visible = self.diagnostic != null };
            self.document_status = if (self.diagnostic == null)
                try viewport.createControlHidden(self.window, "STATIC", "", 0, 0)
            else
                try viewport.createControl(self.window, "STATIC", "", 0, 0);
        }
        if (allow_copy) {
            const label = if (self.diagnostic != null) "表示中の診断情報をコピー" else "表示中の実行結果をコピー";
            self.copy_button = try viewport.createControlUtf8(self.window, "BUTTON", label, win.WS_TABSTOP, copy_id);
            _ = win.EnableWindow(self.copy_button, 0);
        }
        self.cancel = try viewport.createControl(self.window, "BUTTON", "閉じる", win.WS_TABSTOP | win.BS_DEFPUSHBUTTON, cancel_id);
    }

    fn applyFonts(self: *DocumentWindow) void {
        self.shell.font.applyHierarchy(self.window, &.{}, &.{self.document_status});
    }

    fn close(self: *DocumentWindow) void {
        self.shell.closeWindowWithProp(&self.window, modeless_document_property);
    }

    fn paintDocument(self: *DocumentWindow, value: []const u8, enable_copy: bool) !void {
        var stack = std.heap.stackFallback(4096, allocator);
        const scratch = stack.get();
        const text = try std.unicode.utf8ToUtf16LeAllocZ(scratch, value);
        defer scratch.free(text);
        self.document_ready = false;
        if (self.copy_button != null and !enable_copy) _ = win.EnableWindow(self.copy_button, 0);
        // Observe the edit control's acceptance of the new display text.
        if (win.SendMessageW(self.document, win.WM_SETTEXT, 0, @bitCast(@intFromPtr(text.ptr))) <= 0) {
            if (self.copy_button != null) _ = win.EnableWindow(self.copy_button, 0);
            return error.PaintSupportDocument;
        }
        self.document_ready = true;
        if (self.copy_button != null) _ = win.EnableWindow(self.copy_button, @intFromBool(enable_copy));
    }

    fn setDocumentStatus(self: *DocumentWindow, value: []const u8, is_error: bool) void {
        if (self.document_status == null) return;
        if (self.status_banner.setCached(&self.status_buf, self.document_status, value, is_error)) self.resize();
    }

    fn updateDiagnostic(self: *DocumentWindow, force_rehash: bool) !void {
        const config = self.diagnostic orelse return;
        if (self.finishing or self.close_requested) return;
        self.finishing = true;
        defer self.finishing = false;
        var buffer: [2048]u8 = undefined;
        const snapshot = config.source.read(config.source.context, force_rehash);
        try self.paintDocument(try snapshot.format(&buffer, config.version), true);
        self.setDocumentStatus("", false);
    }

    fn updateReactionDocument(self: *DocumentWindow, value: ?[]const u8) !void {
        if (self.finishing or self.close_requested) return;
        self.finishing = true;
        defer self.finishing = false;
        try self.paintDocument(value orelse "まだ実行していません。", value != null);
        self.setDocumentStatus("", false);
        _ = win.ShowWindow(self.copy_button, if (value != null) win.SW_SHOWNOACTIVATE else win.SW_HIDE);
    }

    fn requestClose(self: *DocumentWindow) void {
        if (self.finishing or self.close_requested) return;
        self.finishing = true;
        defer self.finishing = false;
        self.close_requested = true;
        if (win.GetForegroundWindow() == self.window) {
            windows.ModalOwner.restoreFocus(self.window, win.GetWindow(self.window, win.GW_OWNER), self.original_focus);
        }
        _ = win.ShowWindow(self.window, win.SW_HIDE);
    }

    fn placeRect(self: *DocumentWindow, hwnd: win.HWND, rect: layout_ui.Rect) void {
        self.shell.placeRect(hwnd, rect);
    }

    fn resize(self: *DocumentWindow) void {
        if (self.cancel == null) return;
        self.shell.arrangeWithCapacity(self.window, 6, self, placeControlsErased);
    }

    fn measureMinHeightErased(ctx: *anyopaque) i32 {
        const self: *DocumentWindow = @ptrCast(@alignCast(ctx));
        const has_status = self.diagnostic == null and self.document_status != null and self.status_banner.isVisible();
        return self.layoutPass(344, 0, has_status, false);
    }

    fn placeControlsErased(ctx: *anyopaque) void {
        const self: *DocumentWindow = @ptrCast(@alignCast(ctx));
        const has_status = self.diagnostic == null and self.document_status != null and self.status_banner.isVisible();
        const flags: u8 = (@as(u8, @intFromBool(self.diagnostic != null))) |
            (@as(u8, @intFromBool(self.document_status != null)) << 1) |
            (@as(u8, @intFromBool(has_status)) << 2);
        const min_h = self.shell.cachedMinHeightSingle(flags, self, measureMinHeightErased);
        const content = self.shell.viewport.layout(self.window, self.shell.dpi, .{ .width = 344, .height = min_h }, null) orelse return;
        _ = self.layoutPass(self.shell.dpi.fittingUnits(content.width), self.shell.dpi.fittingUnits(content.height), has_status, true);
    }

    fn layoutPass(self: *DocumentWindow, width: i32, height: i32, has_status: bool, apply: bool) i32 {
        const Space = layout_ui.Space;
        const m = layout_ui.Metrics.fromFont(self.shell.dpi, self.shell.font.line_height);
        const area = (layout_ui.Rect{ .x = 0, .y = 0, .width = width, .height = height }).inset(Space.md);
        var stack = if (apply) layout_ui.VStack.init(area, Space.sm) else layout_ui.VStack.measure(area.width, Space.sm);
        {
            var footer_row = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
            const cancel_rect = footer_row.fixedRight(92);
            if (apply) self.placeRect(self.cancel, cancel_rect);
            if (self.copy_button != null) {
                const copy_rect = footer_row.fixed(213);
                if (apply) self.placeRect(self.copy_button, copy_rect);
            }
        }
        if (self.diagnostic != null) {
            var diag_row = layout_ui.HStack.init(stack.bottomRow(@max(m.button, m.caption * 2)), Space.sm);
            const refresh_rect = diag_row.fixed(145).withHeight(m.button);
            const status_rect = diag_row.fill();
            if (apply) {
                self.placeRect(self.refresh_document, refresh_rect);
                self.placeRect(self.document_status, status_rect);
            }
        } else if (self.document_status != null) {
            if (stack.optionalBottomRow(has_status, m.caption)) |status_rect| {
                if (apply) self.placeRect(self.document_status, status_rect);
            }
        }
        const doc_rect = stack.fill(116);
        if (apply) self.placeRect(self.document, doc_rect);
        return stack.requiredHeight(Space.md);
    }

    fn prepare(self: *DocumentWindow, parent: win.HWND) void {
        self.applyFonts();
        WindowShell.fitAndResizeOnce(self.window, parent, self, resizeErased);
    }

    fn show(self: *DocumentWindow, activate: bool) !bool {
        if (self.close_requested) return false;
        _ = win.ShowWindow(self.window, if (activate) win.SW_SHOW else win.SW_SHOWNOACTIVATE);
        if (self.close_requested) return false;
        if (win.IsWindowVisible(self.window) == 0) return error.ShowSupportWindow;
        return true;
    }

    fn focus(self: *DocumentWindow) void {
        windows.bringToForeground(self.window);
        if (win.GetForegroundWindow() == self.window) _ = win.SetFocus(self.document);
    }

    fn requestCloseErased(ctx: *anyopaque) void {
        @as(*DocumentWindow, @ptrCast(@alignCast(ctx))).requestClose();
    }

    fn applyFontsErased(ctx: *anyopaque) void {
        @as(*DocumentWindow, @ptrCast(@alignCast(ctx))).applyFonts();
    }

    fn resizeErased(ctx: *anyopaque) void {
        @as(*DocumentWindow, @ptrCast(@alignCast(ctx))).resize();
    }

    fn filterMessage(self: *DocumentWindow, message: *win.MSG) bool {
        return self.shell.filterMessage(self.window, message, true, self, requestCloseErased, resizeErased);
    }

    fn filterMessageVerified(self: *DocumentWindow, message: *win.MSG) bool {
        return self.shell.filterMessageVerified(self.window, message, true, self, requestCloseErased, resizeErased);
    }

    fn ctlColorErased(ctx: *anyopaque, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) ?win.LRESULT {
        const self: *DocumentWindow = @ptrCast(@alignCast(ctx));
        const alert: []const win.HWND = if (self.status_banner.isAlert() and self.document_status != null) &.{self.document_status} else &.{};
        return windows.handleCtlColorRoles(message, wparam, lparam, .{
            .muted = &.{self.document_status},
            .alert = alert,
            .field = &.{self.document},
        });
    }

    fn onNestedLoopErased(ctx: *anyopaque, entering: bool, is_menu: bool) void {
        const self: *DocumentWindow = @ptrCast(@alignCast(ctx));
        if (self.nested_loop_sink) |sink| sink.notify(entering, is_menu);
    }

    fn onDestroyErased(ctx: *anyopaque, hwnd: win.HWND) void {
        const self: *DocumentWindow = @ptrCast(@alignCast(ctx));
        _ = win.RemovePropW(hwnd, modeless_document_property);
        if (self.window == hwnd) {
            const sink = self.nested_loop_sink;
            self.window = null;
            self.shell.deinit();
            self.* = .{ .nested_loop_sink = sink };
        }
    }

    const window_hooks: window_shell.WindowHooks = .{
        .ctlColor = ctlColorErased,
        .applyFonts = applyFontsErased,
        .resize = resizeErased,
        .onNestedLoop = onNestedLoopErased,
        .onDestroy = onDestroyErased,
    };

    fn handleDocumentWindow(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
        const self = windows.bindWindow(DocumentWindow, hwnd, message, lparam) orelse
            return WindowShell.handleUnboundWindow(hwnd, message, wparam, lparam, true);
        if (self.shell.handleCommon(hwnd, message, wparam, lparam, false, self, &window_hooks)) |result| return result;
        if (message == win.DM_GETDEFID) return windows.defaultButtonResult(cancel_id);
        if (message == win.WM_CLOSE) {
            self.requestClose();
            return 0;
        }
        if (message == win.WM_COMMAND) {
            const command = windows.low(wparam);
            const notification = windows.high(wparam);
            switch (command) {
                cancel_id => if (notification == win.BN_CLICKED) self.requestClose(),
                copy_id => if (notification == win.BN_CLICKED and self.copy_button != null and self.document_ready and !self.finishing and
                    !self.close_requested and win.IsWindowEnabled(self.copy_button) != 0)
                {
                    // Read from the completed edit control. The source is only read on open or refresh.
                    self.finishing = true;
                    defer self.finishing = false;
                    _ = win.SendMessageW(self.document, win.EM_SETSEL, 0, -1);
                    _ = win.SendMessageW(self.document, win.WM_COPY, 0, 0);
                    self.setDocumentStatus("クリップボードにコピーしました。", false);
                },
                refresh_document_id => if (notification == win.BN_CLICKED) self.updateDiagnostic(true) catch
                    self.setDocumentStatus("診断情報を更新できませんでした。", true),
                else => return win.DefWindowProcW(hwnd, message, wparam, lparam),
            }
            return 0;
        }
        return win.DefWindowProcW(hwnd, message, wparam, lparam);
    }
};

pub const Document = struct {
    pub const Content = union(enum) {
        help,
        diagnostic: DiagnosticDocument,
        reaction: ?[]const u8,
    };

    dialog: DocumentWindow = .{},
    opening: bool = false,

    pub fn show(self: *Document, parent: win.HWND, content: Content, activate: bool) !void {
        if (self.opening or self.dialog.finishing) return;
        self.opening = true;
        defer self.opening = false;
        if (self.dialog.window != null and win.GetWindow(self.dialog.window, win.GW_OWNER) == parent) {
            const was_closed = self.dialog.close_requested;
            errdefer if (was_closed) {
                self.dialog.close_requested = true;
            };
            self.dialog.close_requested = false;
            switch (content) {
                .help => {},
                .diagnostic => |diagnostic| {
                    self.dialog.diagnostic = diagnostic;
                    try self.dialog.updateDiagnostic(false);
                },
                .reaction => |value| try self.dialog.updateReactionDocument(value),
            }
            if (was_closed) {
                if (win.GetForegroundWindow() == parent) self.dialog.original_focus = win.GetFocus();
                WindowShell.fitAndResizeOnce(self.dialog.window, parent, &self.dialog, DocumentWindow.resizeErased);
            }
            if (activate and !self.dialog.close_requested) {
                if (was_closed) {
                    if (try self.dialog.show(true)) self.dialog.focus();
                } else {
                    windows.recallOwnedWindow(self.dialog.window);
                }
            } else if (win.IsWindowVisible(self.dialog.window) == 0) {
                _ = try self.dialog.show(false);
            }
            return;
        }
        self.close();
        errdefer self.close();
        switch (content) {
            .help => {
                try self.dialog.open(parent, windows.wide("使い方"), false);
                try self.dialog.paintDocument(help, false);
            },
            .diagnostic => |diagnostic| {
                self.dialog.diagnostic = diagnostic;
                try self.dialog.open(parent, windows.wide("診断情報"), true);
                try self.dialog.updateDiagnostic(false);
            },
            .reaction => |value| {
                try self.dialog.open(parent, windows.wide("リアクションの実行結果"), true);
                try self.dialog.updateReactionDocument(value);
            },
        }
        if (win.SetPropW(self.dialog.window, modeless_document_property, self.dialog.window) == 0)
            return error.MarkModelessDocument;
        self.dialog.prepare(parent);
        if (win.GetForegroundWindow() == parent) self.dialog.original_focus = win.GetFocus();
        if (try self.dialog.show(activate) and activate) self.dialog.focus();
    }

    pub fn close(self: *Document) void {
        const sink = self.dialog.nested_loop_sink;
        self.dialog.close();
        self.dialog = .{ .nested_loop_sink = sink };
    }

    pub fn filterMessage(self: *Document, message: *win.MSG) bool {
        return self.dialog.filterMessage(message);
    }

    pub fn filterMessageVerified(self: *Document, message: *win.MSG) bool {
        return self.dialog.filterMessageVerified(message);
    }
};

const help =
    "【弾幕を入力する】\r\nYouTubeのチャット・コメント欄をクリックしてからパレットを開き、弾幕を選んで Enter またはダブルクリックします。\r\n※ 弾幕は入力欄への挿入のみ行います。送信は YouTube 側で行ってください。\r\n\r\n" ++
    "【弾幕と配信者を管理する】\r\nパレットの「弾幕を管理…」から、弾幕の追加・編集・並べ替え、配信者ごとのチャンネル連携、ショートカット枠の割当ができます。\r\n\r\n" ++
    "【リアクションを連打する】\r\n初めて使うときはパレットの「ボタン設定・結果…」または「設定・ヘルプ…」から5種類のボタンを登録し、「送らずに確認」で動作を確かめます。\r\n開始後に止めたいときは、停止キーまたは進捗画面の「停止」ボタンを押してください。\r\n\r\n" ++
    "【アプリを終了する】\r\n画面の×ボタンを押してもタスクバーの通知領域に常駐します。完全に終了するには「設定・ヘルプ…」または通知領域のメニューから「終了」を選んでください。";
