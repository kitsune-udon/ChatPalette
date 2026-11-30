const std = @import("std");
const storage = @import("storage");
const shortcuts = @import("shortcuts.zig");
const host_bridge = @import("host_bridge.zig");
const interaction = @import("interaction_state.zig");
const windows = @import("desktop_win");
const support_document = @import("support_document.zig");
const viewport = @import("viewport.zig");
const layout_ui = @import("layout.zig");
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const NoticeBanner = window_shell.NoticeBanner;
const win = windows.api;
const allocator = windows.heap;
const wide = windows.wide;

pub const class_name = @import("ui_contract").management_editor_class;

pub const Mode = enum { add_item, edit_item, move_item, add_profile, rename_profile, link_profile };
const ScopeChoice = struct { id: []const u8, name: []const u8 };
pub const ParentRestore = struct { parent: win.HWND, generation: u64 };

/// Storage handles shared between `Management` and `Editor`.
pub const StorageContext = struct {
    db: *storage.Store,
    snapshot: *storage.Snapshot,
    history: *storage.LibraryHistory,
};

/// Callback interface implemented by `Management`, eliminating the circular import
/// between `management.zig` and `management_editor.zig`.
/// Read-only state pointers live directly on `EditorHost`; `VTable` carries only behavior callbacks.
pub const EditorHost = struct {
    ctx: *anyopaque,
    storage: StorageContext,
    window_ptr: *const win.HWND,
    host_sink: ?host_bridge.ManagementSink,
    loop_scope: *const interaction.LoopScope,
    editing_ptr: *const ?[]u8,
    selection_ptr: *const ?[]u8,
    vtable: *const VTable,

    pub const VTable = struct {
        editAllowed: *const fn (*anyopaque) bool,
        slotOwner: *const fn (*anyopaque, u8) ?*const storage.Item,
        updateActions: *const fn (*anyopaque) void,
        confirm: *const fn (*anyopaque, win.HWND, [:0]const u16, [:0]const u16) bool,
        showError: *const fn (*anyopaque, anyerror) void,
        noteParentRestoreNeeded: *const fn (*anyopaque, ParentRestore) void,
        onEditorFocusReturned: *const fn (*anyopaque) void,
        onEditorCommitted: *const fn (*anyopaque, ?[]const u8, []const u8, bool) void,
        onEditorCancelled: *const fn (*anyopaque, bool) void,
    };

    fn window(self: EditorHost) win.HWND {
        return self.window_ptr.*;
    }
    fn hostSink(self: EditorHost) ?host_bridge.ManagementSink {
        return self.host_sink;
    }
    fn isConfirming(self: EditorHost) bool {
        return self.loop_scope.isConfirming();
    }
    fn editAllowed(self: EditorHost) bool {
        return self.vtable.editAllowed(self.ctx);
    }
    fn editingId(self: EditorHost) []const u8 {
        return self.editing_ptr.* orelse "";
    }
    fn selection(self: EditorHost) ?[]const u8 {
        return self.selection_ptr.*;
    }
    fn slotOwner(self: EditorHost, slot: u8) ?*const storage.Item {
        return self.vtable.slotOwner(self.ctx, slot);
    }
    fn updateActions(self: EditorHost) void {
        self.vtable.updateActions(self.ctx);
    }
    fn confirm(self: EditorHost, owner: win.HWND, message: [:0]const u16, title: [:0]const u16) bool {
        return self.vtable.confirm(self.ctx, owner, message, title);
    }
    fn showError(self: EditorHost, err: anyerror) void {
        self.vtable.showError(self.ctx, err);
    }
    fn noteParentRestoreNeeded(self: EditorHost, request: ParentRestore) void {
        self.vtable.noteParentRestoreNeeded(self.ctx, request);
    }
    fn onEditorFocusReturned(self: EditorHost) void {
        self.vtable.onEditorFocusReturned(self.ctx);
    }
    fn onEditorCommitted(self: EditorHost, editing_scope: ?[]const u8, sel: []const u8, return_to_palette: bool) void {
        self.vtable.onEditorCommitted(self.ctx, editing_scope, sel, return_to_palette);
    }
    fn onEditorCancelled(self: EditorHost, return_to_palette: bool) void {
        self.vtable.onEditorCancelled(self.ctx, return_to_palette);
    }
};

pub const ChannelRequest = struct {
    failure: ?anyerror = null,
    author: ?[]const u8 = null,
    channel: ?[]const u8 = null,
    target: usize = 0,
    target_pid: u32 = 0,
};

pub const Id = @import("ui_contract").EditorId;

pub const EditorLifecycle = enum {
    idle,
    opening,
    opening_cancel_pending,
    saving,

    pub fn isOpening(self: EditorLifecycle) bool {
        return self == .opening or self == .opening_cancel_pending;
    }

    pub fn isSaving(self: EditorLifecycle) bool {
        return self == .saving;
    }
};

pub const Editor = struct {
    host: ?EditorHost = null,
    lifecycle: EditorLifecycle = .idle,
    generation: u64 = 0,
    window: win.HWND = null,
    shell: WindowShell = .{},
    mode: Mode = .add_item,
    arena: std.heap.ArenaAllocator = undefined,
    arena_initialized: bool = false,
    origin: []const u8 = "",
    id: []const u8 = "",
    original_name: []const u8 = "",
    original_text: []const u8 = "",
    original_slot: u8 = 0,
    channel: []const u8 = "",
    browser_target: usize = 0,
    browser_pid: u32 = 0,
    scopes: []const ScopeChoice = &.{},
    name: win.HWND = null,
    text: win.HWND = null,
    choice: win.HWND = null,
    name_label: win.HWND = null,
    choice_label: win.HWND = null,
    body_label: win.HWND = null,
    heading: win.HWND = null,
    details: win.HWND = null,
    status: win.HWND = null,
    status_banner: NoticeBanner = .{},
    status_buf: [256]u8 = undefined,
    save_button: win.HWND = null,
    cancel_button: win.HWND = null,
    owner: windows.ModalOwner = .{},
    return_to_palette: bool = false,

    pub fn isOpening(self: *const Editor) bool {
        return self.lifecycle.isOpening();
    }

    pub fn isSaving(self: *const Editor) bool {
        return self.lifecycle.isSaving();
    }

    fn resetWindowState(self: *Editor) void {
        const preserved_lifecycle = self.lifecycle;
        const preserved_host = if (preserved_lifecycle != .idle) self.host else null;
        const preserved_generation = self.generation;
        self.* = .{
            .host = preserved_host,
            .lifecycle = preserved_lifecycle,
            .generation = preserved_generation,
        };
    }

    fn applyFonts(self: *Editor) void {
        self.shell.font.applyHierarchy(self.window, &.{self.heading}, &.{ self.status, self.details });
    }

    fn applyFontsErased(ctx: *anyopaque) void {
        @as(*Editor, @ptrCast(@alignCast(ctx))).applyFonts();
    }

    pub fn setStatus(self: *Editor, message: []const u8) void {
        if (self.status == null) return;
        if (self.status_banner.setCached(&self.status_buf, self.status, message, true)) self.resize();
    }

    pub fn openAt(self: *Editor, host: EditorHost, mode: Mode, initial: ?storage.Item, origin: []const u8) !void {
        return self.openPrepared(host, mode, initial, origin, null, false);
    }

    pub fn openLinkWithCandidate(self: *Editor, host: EditorHost, origin: []const u8, candidate: *const ChannelRequest, return_to_palette: bool) !void {
        return self.openPrepared(host, .link_profile, null, origin, candidate, return_to_palette);
    }

    fn openPrepared(self: *Editor, host: EditorHost, mode: Mode, initial: ?storage.Item, origin: []const u8, pre_resolved: ?*const ChannelRequest, return_to_palette: bool) !void {
        if (self.lifecycle.isOpening()) return;
        if (self.window != null) {
            windows.recallOwnedWindow(self.window);
            return;
        }
        if (host.isConfirming()) {
            windows.recallOwnedWindow(host.window());
            return;
        }
        self.host = host;
        self.lifecycle = .opening;
        defer {
            const cancelled = self.lifecycle == .opening_cancel_pending;
            self.lifecycle = .idle;
            if (cancelled) self.close();
            if (cancelled or mode == .link_profile) host.updateActions();
        }
        var draft_arena = std.heap.ArenaAllocator.init(allocator);
        var arena_transferred = false;
        defer if (!arena_transferred) draft_arena.deinit();
        const owned = draft_arena.allocator();

        const owned_origin = try owned.dupe(u8, origin);
        var owned_id: []const u8 = "";
        var owned_name: []const u8 = "";
        var owned_text: []const u8 = "";
        var original_slot: u8 = 0;
        var owned_channel: []const u8 = "";
        var browser_target: usize = 0;
        var browser_pid: u32 = 0;

        if (initial) |item| {
            owned_id = try owned.dupe(u8, item.id);
            owned_name = try owned.dupe(u8, item.name);
            owned_text = try owned.dupe(u8, item.text);
            original_slot = item.slot;
        }
        if (mode == .rename_profile) {
            const profile = host.storage.snapshot.data.findProfile(owned_origin) orelse return error.ProfileMissing;
            owned_name = try owned.dupe(u8, profile.name);
        } else if (mode == .link_profile) {
            const owner = host.window();
            const generation = self.generation;
            const candidate = pre_resolved orelse return error.ChannelMissing;
            if (!host.editAllowed() or host.window() != owner or self.generation != generation or self.lifecycle == .opening_cancel_pending) return;
            if (owned_origin.len != 0 and host.storage.snapshot.data.findProfile(owned_origin) == null) return error.ProfileMissing;
            const channel = candidate.channel orelse return error.ChannelMissing;
            owned_channel = try owned.dupe(u8, channel);
            const author = candidate.author orelse "";
            owned_name = try owned.dupe(u8, if (author.len != 0) author else channel);
            browser_target = candidate.target;
            browser_pid = candidate.target_pid;
        }
        const title: [:0]const u16 = switch (mode) {
            .add_item => wide("弾幕を追加"),
            .edit_item => wide("弾幕を編集"),
            .move_item => wide("弾幕の移動先"),
            .add_profile => wide("配信者を追加"),
            .rename_profile => wide("配信者名を変更"),
            .link_profile => wide("このチャンネルと連携"),
        };
        const styles: win.DWORD = win.WS_OVERLAPPED | win.WS_CAPTION | win.WS_SYSMENU | win.WS_CLIPCHILDREN;
        const height: i32 = switch (mode) {
            .add_item, .edit_item => 356,
            .link_profile => 392,
            else => 284,
        };
        const parent = host.window();
        var next_shell: WindowShell = .{};
        errdefer next_shell.deinit();
        const created = next_shell.createOwnedDialog(
            class_name,
            title,
            styles,
            500,
            height,
            parent,
            self,
        ) catch |err| return if (err == error.CreateWindowFailed) error.CreateEditorWindow else err;
        _ = win.SetPropW(created, windows.modal_dialog_property, created);
        self.resetWindowState();
        self.window = created;
        self.shell = next_shell;
        next_shell = .{};
        self.mode = mode;
        self.arena = draft_arena;
        self.arena_initialized = true;
        arena_transferred = true;
        self.origin = owned_origin;
        self.id = owned_id;
        self.original_name = owned_name;
        self.original_text = owned_text;
        self.original_slot = original_slot;
        self.channel = owned_channel;
        self.browser_target = browser_target;
        self.browser_pid = browser_pid;
        self.return_to_palette = return_to_palette;
        self.generation +%= 1;
        const generation = self.generation;
        const editor_window = created;
        errdefer if (self.generation == generation and self.window == editor_window) self.close();
        try self.createControls(host);
        if (self.lifecycle == .opening_cancel_pending) return;
        self.applyFonts();
        WindowShell.fitAndResizeOnce(self.window, parent, self, resizeErased);
        if (self.generation != generation or self.window != editor_window) return;
        self.owner.lockInPlace(parent);
        if (self.generation != generation or self.window != editor_window) return;
        _ = win.ShowWindow(editor_window, win.SW_SHOWNORMAL);
        if (self.generation != generation or self.window != editor_window) return;
        if (win.IsWindowVisible(editor_window) == 0) return error.ShowEditorWindow;
        windows.bringToForeground(editor_window);
        if (self.generation != generation or self.window != editor_window) return;
        _ = win.SetFocus(switch (mode) {
            .move_item, .link_profile => self.choice,
            else => self.name,
        });
    }

    fn createControls(self: *Editor, host: EditorHost) !void {
        const parent = self.window;
        self.heading = try viewport.createControl(parent, "STATIC", "", win.SS_NOPREFIX, null);
        const profile = host.storage.snapshot.data.findProfile(self.origin);
        const label = if (profile) |target| target.name else "共通の弾幕";
        const heading = switch (self.mode) {
            .add_item, .edit_item => label,
            .move_item => self.original_name,
            .link_profile => try std.fmt.allocPrint(self.arena.allocator(), "YouTubeのチャンネル：{s}", .{self.original_name}),
            else => "パレットや管理画面に表示する配信者名を入力してください。",
        };
        windows.setText(self.heading, heading);
        switch (self.mode) {
            .add_item, .edit_item => {
                self.name_label = try viewport.createControl(parent, "STATIC", "弾幕名", 0, null);
                self.name = try viewport.createControl(parent, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, Id.name);
                self.body_label = try viewport.createControl(parent, "STATIC", "入力する本文（1行）", 0, null);
                self.text = try viewport.createControl(parent, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, Id.body);
                self.choice_label = try viewport.createControl(parent, "STATIC", "ショートカット枠の割当", 0, null);
                self.choice = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.choice);
                windows.addComboChoice(self.choice, "割当なし") catch return error.ManagementChoices;
                const prefs = host.storage.snapshot.data.preferences;
                var slot_names = [2][]const u8{ "未割当", "未割当" };
                if (host.slotOwner(1)) |owner| slot_names[0] = owner.name;
                if (host.slotOwner(2)) |owner| slot_names[1] = owner.name;
                for (0..2) |i| {
                    var key_buffer: [48]u8 = undefined;
                    const key = shortcuts.slotText(&key_buffer, prefs.shortcut_keys, self.origin.len != 0, @intCast(i + 1));
                    const choice = try std.fmt.allocPrint(self.arena.allocator(), "{d}  {s} — {s}", .{ i + 1, key, slot_names[i] });
                    windows.addComboChoice(self.choice, choice) catch return error.ManagementChoices;
                }
                windows.setComboChoice(self.choice, self.original_slot);
            },
            .move_item => {
                self.choice_label = try viewport.createControl(parent, "STATIC", "移動先の対象を選んでください（移動するとショートカット枠の割当は解除されます）。", 0, null);
                self.choice = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.choice);
                try self.fillScopes(host);
            },
            .add_profile, .rename_profile => {
                self.name_label = try viewport.createControl(parent, "STATIC", "配信者名", 0, null);
                self.name = try viewport.createControl(parent, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, Id.name);
            },
            .link_profile => {
                self.choice_label = try viewport.createControl(parent, "STATIC", "このチャンネルで自動選択する配信者", 0, null);
                self.choice = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.choice);
                try self.fillScopes(host);
                self.name_label = try viewport.createControl(parent, "STATIC", "アプリ内で表示する名前", 0, null);
                self.name = try viewport.createControl(parent, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, Id.name);
                self.details = try viewport.createControl(parent, "STATIC", "", win.SS_NOPREFIX, null);
            },
        }
        if (self.name != null) {
            _ = win.SendMessageW(self.name, win.EM_LIMITTEXT, 16 * 1024 * 1024, 0);
            windows.setText(self.name, self.original_name);
        }
        if (self.text != null) {
            _ = win.SendMessageW(self.text, win.EM_LIMITTEXT, 16 * 1024 * 1024, 0);
            windows.setText(self.text, self.original_text);
        }
        self.status = try viewport.createControlHidden(parent, "STATIC", "", 0, null);
        self.status_banner = .{};
        const save_label = switch (self.mode) {
            .link_profile => wide("連携する"),
            .move_item => wide("移動"),
            else => wide("保存"),
        };
        self.save_button = try viewport.createControlWide(parent, wide("BUTTON"), save_label, win.BS_DEFPUSHBUTTON | win.WS_TABSTOP, Id.confirm);
        if (self.mode == .move_item and self.scopes.len == 0) {
            _ = win.EnableWindow(self.save_button, 0);
            _ = self.status_banner.setCached(&self.status_buf, self.status, "移動先がありません。先に配信者を追加してください。", true);
        }
        self.cancel_button = try viewport.createControl(parent, "BUTTON", "キャンセル", win.WS_TABSTOP, Id.cancel);
        self.updateChoice();
    }

    fn fillScopes(self: *Editor, host: EditorHost) !void {
        const owned = self.arena.allocator();
        const profiles = host.storage.snapshot.data.profiles;
        const scopes = try owned.alloc(ScopeChoice, profiles.len + 1);
        const link = self.mode == .link_profile;
        var count: usize = 0;
        if (link or self.origin.len != 0) {
            scopes[0] = .{ .id = "", .name = if (link) "新しい配信者を登録" else "共通の弾幕" };
            count = 1;
        }
        var selected: usize = 0;
        for (profiles) |profile| {
            const origin = std.mem.eql(u8, profile.id, self.origin);
            if (!link and origin) continue;
            if (link and (origin or (self.origin.len == 0 and std.mem.eql(u8, profile.channel, self.channel)))) selected = count;
            scopes[count] = .{ .id = try owned.dupe(u8, profile.id), .name = try owned.dupe(u8, profile.name) };
            count += 1;
        }
        // Each displayed label and its ID come from the same snapshot.
        windows.fillComboChoices(self.choice, scopes[0..count], null) catch return error.ManagementChoices;
        self.scopes = scopes[0..count];
        if (count != 0) windows.setComboChoice(self.choice, selected);
    }

    pub fn updateChoice(self: *Editor) void {
        const host = self.host orelse return;
        const selected = if (self.choice != null) windows.getComboChoice(self.choice) else null;
        if (self.mode == .link_profile) {
            const enable = @intFromBool(selected != null and selected.? == 0);
            _ = win.EnableWindow(self.name, enable);
            _ = win.EnableWindow(self.name_label, enable);
            const index = selected orelse return;
            if (index >= self.scopes.len) return;
            const profile = host.storage.snapshot.data.findProfile(self.scopes[index].id);
            const prior = if (profile) |value| value.channel else "";
            var details: [640]u8 = undefined;
            const summary = std.fmt.bufPrint(&details, "{s}\r\n現在：{s}\r\n変更後：{s}\r\n{s}", .{
                if (index == 0) "新しい配信者を登録します。" else "選んだ配信者の連携を設定します。",
                if (prior.len == 0) "未連携" else prior,
                self.channel,
                if (prior.len != 0 and !std.mem.eql(u8, prior, self.channel))
                    "以前のチャンネルでは自動選択されなくなります。"
                else
                    "このチャンネルで弾幕を自動選択します。",
            }) catch "このチャンネルで弾幕を自動選択します。";
            windows.setText(self.details, summary);
        } else if (self.mode == .add_item or self.mode == .edit_item) {
            if (selected) |slot| {
                var message: []const u8 = "";
                if (slot != self.original_slot and slot != 0 and slot <= 2) {
                    if (host.slotOwner(@intCast(slot)) != null) message = "保存すると、この弾幕にキーを付け替えます。";
                }
                self.setStatus(message);
            }
        }
    }

    pub fn resize(self: *Editor) void {
        if (self.save_button == null) return;
        self.shell.arrangeWithCapacity(self.window, 14, self, placeErased);
    }

    pub fn resizeErased(ctx: *anyopaque) void {
        @as(*Editor, @ptrCast(@alignCast(ctx))).resize();
    }

    fn measureMinHeightErased(ctx: *anyopaque) i32 {
        const self: *Editor = @ptrCast(@alignCast(ctx));
        return self.layoutPass(344, 0, self.status_banner.isVisible(), false);
    }

    fn placeErased(ctx: *anyopaque) void {
        const self: *Editor = @ptrCast(@alignCast(ctx));
        const dpi = self.shell.dpi;
        const visible = self.status_banner.isVisible();
        const flags: u8 = (@as(u8, @intFromEnum(self.mode)) << 1) | @as(u8, @intFromBool(visible));
        const height = self.shell.cachedMinHeightSingle(flags, self, measureMinHeightErased);
        const content = self.shell.viewport.layout(self.window, dpi, .{ .width = 344, .height = height }, null) orelse return;
        _ = self.layoutPass(dpi.fittingUnits(content.width), dpi.fittingUnits(content.height), visible, true);
    }

    fn layoutPass(self: *Editor, width: i32, height: i32, has_status: bool, apply: bool) i32 {
        const dpi = self.shell.dpi;
        const Space = layout_ui.Space;
        const m = layout_ui.Metrics.fromFont(dpi, self.shell.font.line_height);
        const area = (layout_ui.Rect{
            .x = 0,
            .y = 0,
            .width = width,
            .height = height,
        }).inset(Space.md);
        var stack = if (apply) layout_ui.VStack.init(area, Space.xs) else layout_ui.VStack.measure(area.width, Space.xs);
        const heading_rect = stack.row(m.heading);
        if (apply) self.shell.placeRect(self.heading, heading_rect);
        stack.spacer(Space.xs);
        switch (self.mode) {
            .add_item, .edit_item => {
                const name_label_rect = stack.row(m.label);
                const name_rect = stack.row(m.input);
                stack.spacer(Space.xs);
                const body_label_rect = stack.row(m.label);
                const text_rect = stack.row(m.input);
                stack.spacer(Space.xs);
                const choice_label_rect = stack.row(m.label);
                const choice_rect = layout_ui.comboDropdown(stack.row(m.combo), 120);
                if (apply) {
                    self.shell.placeRect(self.name_label, name_label_rect);
                    self.shell.placeRect(self.name, name_rect);
                    self.shell.placeRect(self.body_label, body_label_rect);
                    self.shell.placeRect(self.text, text_rect);
                    self.shell.placeRect(self.choice_label, choice_label_rect);
                    self.shell.placeRect(self.choice, choice_rect);
                }
            },
            .move_item => {
                const label_rect = stack.row(@max(38, m.caption * 2));
                const choice_rect = layout_ui.comboDropdown(stack.row(m.combo), 140);
                if (apply) {
                    self.shell.placeRect(self.choice_label, label_rect);
                    self.shell.placeRect(self.choice, choice_rect);
                }
            },
            .add_profile, .rename_profile => {
                const label_rect = stack.row(m.label);
                const name_rect = stack.row(m.input);
                if (apply) {
                    self.shell.placeRect(self.name_label, label_rect);
                    self.shell.placeRect(self.name, name_rect);
                }
            },
            .link_profile => {
                const choice_label_rect = stack.row(m.label);
                const choice_rect = layout_ui.comboDropdown(stack.row(m.combo), 140);
                stack.spacer(Space.xs);
                const name_label_rect = stack.row(m.label);
                const name_rect = stack.row(m.input);
                stack.spacer(Space.xs);
                const details_rect = stack.row(@max(100, m.caption * 5));
                if (apply) {
                    self.shell.placeRect(self.choice_label, choice_label_rect);
                    self.shell.placeRect(self.choice, choice_rect);
                    self.shell.placeRect(self.name_label, name_label_rect);
                    self.shell.placeRect(self.name, name_rect);
                    self.shell.placeRect(self.details, details_rect);
                }
            },
        }
        var actions = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
        const save_rect = actions.fixed(112);
        const cancel_rect = actions.fixed(112);
        if (apply) {
            self.shell.placeRect(self.save_button, save_rect);
            self.shell.placeRect(self.cancel_button, cancel_rect);
        }
        if (stack.optionalBottomRow(has_status, @max(32, m.caption * 2))) |rect| {
            if (apply) self.shell.placeRect(self.status, rect);
        }
        return stack.requiredHeight(Space.md);
    }

    fn controlTextDiffers(hwnd: win.HWND, expected: []const u8) !bool {
        const raw_len = win.GetWindowTextLengthW(hwnd);
        if (raw_len < 0) return true;
        const utf16_len: usize = @intCast(raw_len);
        if (utf16_len == 0) return expected.len != 0;
        // Every UTF-16 unit encodes 1..3 UTF-8 bytes, so out-of-range lengths cannot match.
        if (utf16_len > expected.len or utf16_len * 3 < expected.len) return true;
        var stack = std.heap.stackFallback(512, allocator);
        const alloc = stack.get();
        const value = try windows.text(hwnd, alloc);
        defer alloc.free(value);
        return !std.mem.eql(u8, value, expected);
    }

    fn dirty(self: *const Editor) !bool {
        if (self.name == null) return false;
        if (try controlTextDiffers(self.name, self.original_name)) return true;
        if (self.text == null) return false;
        if (windows.getComboChoice(self.choice) != self.original_slot) return true;
        return controlTextDiffers(self.text, self.original_text);
    }

    pub fn cancel(self: *Editor) void {
        if (self.lifecycle.isOpening()) {
            self.lifecycle = .opening_cancel_pending;
            return;
        }
        const host = self.host orelse return;
        if (host.isConfirming() or (self.lifecycle == .saving and self.mode != .link_profile)) return;
        const before_window = self.window;
        const before_generation = self.generation;
        if (self.dirty() catch true) {
            if (!host.confirm(self.window, wide("保存せずに閉じますか？"), wide("未保存の変更"))) return;
        }
        // Re-check liveness after MessageBoxW nested loop (e.g., async save or teardown may have closed the editor).
        if (self.window == null or self.window != before_window or self.generation != before_generation) return;
        const return_to_palette = self.return_to_palette;
        if (self.lifecycle == .saving) {
            self.generation +%= 1;
            self.lifecycle = .idle;
        }
        self.close();
        host.onEditorCancelled(return_to_palette);
    }

    const ClosingState = struct {
        host: ?EditorHost,
        shell: WindowShell,
        arena: std.heap.ArenaAllocator,
        had_arena: bool,
        owner: windows.ModalOwner,
        generation: u64,
    };

    fn takeClosingState(self: *Editor) ClosingState {
        const state: ClosingState = .{
            .host = self.host,
            .shell = self.shell,
            .arena = self.arena,
            .had_arena = self.arena_initialized,
            .owner = self.owner,
            .generation = self.generation,
        };
        self.resetWindowState();
        return state;
    }

    pub fn close(self: *Editor) void {
        const editor = self.window orelse return;
        var closing = self.takeClosingState();
        defer if (closing.had_arena) closing.arena.deinit();
        const was_foreground = win.GetForegroundWindow() == editor;
        const parent = closing.owner.parent;
        const had_enabled_parent = closing.owner.was_enabled;
        const unlocked = closing.owner.releaseAndRestoreFocus(editor, support_document.modeless_document_property, null);
        var closing_hwnd: win.HWND = editor;
        closing.shell.closeWindowWithProp(&closing_hwnd, windows.modal_dialog_property);
        if (closing.host) |h| {
            const request: ParentRestore = .{ .parent = parent, .generation = closing.generation };
            // Trust `ModalOwner.releaseAndRestoreFocus`: a successor modal legitimately keeps `parent` disabled.
            if (had_enabled_parent and !unlocked) {
                h.noteParentRestoreNeeded(request);
                return;
            }
            if (was_foreground and self.generation == closing.generation and self.window == null and
                parent == h.window() and win.GetForegroundWindow() == parent)
            {
                h.onEditorFocusReturned();
            }
        }
    }

    fn commitAndClose(self: *Editor, host: EditorHost, next_editing: ?[]const u8, item_selection: ?[]const u8) void {
        const return_to_palette = self.return_to_palette;
        self.close();
        self.lifecycle = .idle;
        host.onEditorCommitted(next_editing, item_selection orelse "", return_to_palette);
    }

    pub fn save(self: *Editor) !void {
        const host = self.host orelse return;
        if (self.lifecycle != .idle or !host.editAllowed()) return;
        const mode = self.mode;
        var async_pending = false;
        var committed = false;
        self.lifecycle = .saving;
        defer if (!async_pending) {
            self.lifecycle = .idle;
            if (self.save_button != null) _ = win.EnableWindow(self.save_button, 1);
            if (!committed) host.updateActions();
        };
        const request_window = self.window;
        const request_generation = self.generation;
        const name = if (self.name != null) try windows.text(self.name, allocator) else null;
        defer if (name) |value| allocator.free(value);
        const content = if (self.text != null) try windows.text(self.text, allocator) else null;
        defer if (content) |value| allocator.free(value);
        const selected = if (self.choice != null) windows.getComboChoice(self.choice) else null;
        const db = host.storage.db;
        const snap = host.storage.snapshot;
        const hist = host.storage.history;
        const origin_copy = try allocator.dupe(u8, self.origin);
        defer allocator.free(origin_copy);
        var item_selection: ?[]const u8 = null;
        var next_editing: ?[]const u8 = null;
        switch (mode) {
            .add_item, .edit_item => {
                const values: @FieldType(storage.ItemCommand, "add") = .{
                    .name = name.?,
                    .text = content.?,
                    .slot = @intCast(selected orelse return error.InvalidSlot),
                };
                const value: storage.ItemCommand = if (mode == .add_item) .{ .add = values } else .{ .edit = .{ .id = self.id, .values = values } };
                item_selection = try hist.item(db, snap, origin_copy, value);
                next_editing = origin_copy;
            },
            .move_item => {
                const index = selected orelse return error.ProfileMissing;
                if (index >= self.scopes.len) return error.ProfileMissing;
                const destination = self.scopes[index].id;
                _ = try hist.item(db, snap, origin_copy, .{ .move = .{ .id = self.id, .destination = destination } });
                const remaining = snap.itemsFor(origin_copy) catch storage.ScopeItems.empty;
                if (remaining.len() != 0) item_selection = remaining.at(0).id;
                next_editing = origin_copy;
            },
            .add_profile, .rename_profile => {
                const value: storage.ProfileCommand = if (mode == .add_profile)
                    .{ .add = .{ .name = name.? } }
                else
                    .{ .rename = .{ .id = origin_copy, .name = name.? } };
                const id = try hist.profile(db, snap, value);
                if (id) |profile_id| next_editing = profile_id;
            },
            .link_profile => {
                const index = selected orelse return error.ProfileMissing;
                if (index >= self.scopes.len) return error.ProfileMissing;
                const target = try allocator.dupe(u8, self.scopes[index].id);
                defer allocator.free(target);
                const sink = host.hostSink() orelse return error.ChannelMissing;
                if (self.save_button != null) _ = win.EnableWindow(self.save_button, 0);
                async_pending = sink.managementStartChannelVerify(request_window, request_generation, target, name.?);
                return;
            },
        }
        // Infallible post-commit handoff: origin_copy is stack-deferred, snap.data
        // holds committed IDs, and host.selection is guarded by self.lifecycle == .saving during close().
        committed = true;
        self.commitAndClose(host, next_editing, item_selection);
    }

    pub fn finishAsyncLinkSave(
        self: *Editor,
        request_window: win.HWND,
        request_generation: u64,
        target: []const u8,
        display_name: []const u8,
        result: anyerror!*const ChannelRequest,
    ) void {
        const host = self.host orelse return;
        if (self.window != request_window or self.generation != request_generation or self.lifecycle != .saving) return;
        var committed = false;
        defer {
            self.lifecycle = .idle;
            if (self.save_button != null and self.window == request_window and self.generation == request_generation)
                _ = win.EnableWindow(self.save_button, 1);
            if (!committed) host.updateActions();
        }
        const latest = result catch |failure| {
            if (failure == error.ChannelLookupStale) {
                self.setStatus("");
                return;
            }
            host.showError(failure);
            return;
        };
        if (!host.editAllowed()) return;
        const channel = latest.channel orelse {
            host.showError(error.ChannelMissing);
            return;
        };
        if (latest.target != self.browser_target or latest.target_pid != self.browser_pid or
            !std.mem.eql(u8, channel, self.channel))
        {
            host.showError(error.ChannelChanged);
            return;
        }
        const value: storage.ProfileCommand = if (target.len == 0)
            .{ .add = .{ .name = display_name, .channel = channel } }
        else
            .{ .bind = .{ .id = target, .channel = channel } };
        const id = host.storage.history.profile(host.storage.db, host.storage.snapshot, value) catch |failure| {
            host.showError(failure);
            return;
        };
        var item_selection: ?[]const u8 = null;
        var next_editing: ?[]const u8 = null;
        if (id) |profile_id| {
            if (std.mem.eql(u8, host.editingId(), profile_id)) item_selection = host.selection();
            next_editing = profile_id;
        }
        committed = true;
        self.commitAndClose(host, next_editing, item_selection);
    }
};

fn editorCtlColorErased(ctx: *anyopaque, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) ?win.LRESULT {
    const self: *Editor = @ptrCast(@alignCast(ctx));
    return windows.handleCtlColorRoles(message, wparam, lparam, .{
        .muted = &.{self.details},
        .alert = &.{self.status},
    });
}

fn editorOnNestedLoopErased(ctx: *anyopaque, entering: bool, is_menu: bool) void {
    const self: *Editor = @ptrCast(@alignCast(ctx));
    if (self.host) |h| {
        if (h.hostSink()) |sink| sink.managementNestedLoop(entering, is_menu);
    }
}

fn editorOnDestroyErased(ctx: *anyopaque, hwnd: win.HWND) void {
    const self: *Editor = @ptrCast(@alignCast(ctx));
    _ = win.RemovePropW(hwnd, windows.modal_dialog_property);
    if (self.window == hwnd) {
        var closing = self.takeClosingState();
        const parent = closing.owner.parent;
        const had_enabled_parent = closing.owner.was_enabled;
        const restored = closing.owner.releaseAndRestoreFocus(hwnd, support_document.modeless_document_property, null);
        closing.shell.deinit();
        if (closing.had_arena) closing.arena.deinit();
        if (closing.host) |h| {
            // Trust `releaseAndRestoreFocus`: a successor modal legitimately keeps `parent` disabled.
            if (had_enabled_parent and !restored) {
                h.noteParentRestoreNeeded(.{ .parent = parent, .generation = closing.generation });
            }
            h.updateActions();
        }
    }
}

const editor_window_hooks: window_shell.WindowHooks = .{
    .ctlColor = editorCtlColorErased,
    .applyFonts = Editor.applyFontsErased,
    .resize = Editor.resizeErased,
    .onNestedLoop = editorOnNestedLoopErased,
    .onDestroy = editorOnDestroyErased,
};

pub fn procedure(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
    const self = windows.bindWindow(Editor, hwnd, message, lparam) orelse
        return WindowShell.handleUnboundWindow(hwnd, message, wparam, lparam, true);
    if (self.window != hwnd)
        return WindowShell.handleUnboundWindow(hwnd, message, wparam, lparam, true);
    if (self.shell.handleCommon(hwnd, message, wparam, lparam, false, self, &editor_window_hooks)) |result| return result;
    switch (message) {
        win.DM_GETDEFID => return windows.defaultButtonResult(@intFromEnum(Id.confirm)),
        win.WM_CLOSE => self.cancel(),
        win.WM_COMMAND => {
            const id = windows.low(wparam);
            const command_code = windows.high(wparam);
            if (id == @intFromEnum(Id.cancel) and command_code == win.BN_CLICKED) self.cancel();
            if (id == @intFromEnum(Id.confirm) and command_code == win.BN_CLICKED) self.save() catch |err| {
                if (self.host) |h| h.showError(err);
            };
            if (id == @intFromEnum(Id.choice) and command_code == win.CBN_SELCHANGE) self.updateChoice();
        },
        else => return win.DefWindowProcW(hwnd, message, wparam, lparam),
    }
    return 0;
}
