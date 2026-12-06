const std = @import("std");
const storage = @import("storage");
const shortcuts = @import("shortcuts.zig");
const host_bridge = @import("host_bridge.zig");
const windows = @import("desktop_win");
const viewport = @import("viewport.zig");
const layout_ui = @import("desktop_core").layout;
const window_shell = @import("window_shell.zig");
const WindowShell = window_shell.WindowShell;
const NoticeBanner = window_shell.NoticeBanner;
const win = windows.api;
const allocator = windows.heap;
const wide = windows.wide;

pub const class_name = @import("ui_contract").management_editor_class;

pub const Mode = enum { add_item, edit_item, move_item, add_profile, rename_profile, link_profile };
const ScopeChoice = struct { id: []const u8, name: []const u8 };
pub const ParentRestore = window_shell.ParentRestore;

/// Storage handles shared between `Management` and `Editor`.
pub const StorageContext = struct {
    db: *storage.Store,
    snapshot: *storage.Snapshot,
};

pub const ChannelRequest = struct {
    author: ?[]const u8 = null,
    channel: ?[]const u8 = null,
    target: usize = 0,
    target_pid: u32 = 0,
};

pub const Id = @import("ui_contract").EditorId;

/// Mode-specific controls and metadata represented as a closed tagged union,
/// eliminating 20+ mutually-exclusive nullable fields and unchecked `.?` unwraps.
pub const Form = union(enum) {
    item_form: struct {
        is_edit: bool,
        id: []const u8 = "",
        original_name: []const u8 = "",
        original_text: []const u8 = "",
        original_slot: u8 = 0,
        name_label: win.HWND = null,
        name: win.HWND = null,
        body_label: win.HWND = null,
        text: win.HWND = null,
        choice_label: win.HWND = null,
        choice: win.HWND = null,
    },
    move_item: struct {
        id: []const u8 = "",
        original_name: []const u8 = "",
        scopes: []const ScopeChoice = &.{},
        choice_label: win.HWND = null,
        choice: win.HWND = null,
    },
    profile_name: struct {
        is_rename: bool,
        original_name: []const u8 = "",
        name_label: win.HWND = null,
        name: win.HWND = null,
    },
    link_profile: struct {
        original_name: []const u8 = "",
        channel: []const u8 = "",
        browser_target: usize = 0,
        browser_pid: u32 = 0,
        scopes: []const ScopeChoice = &.{},
        choice_label: win.HWND = null,
        choice: win.HWND = null,
        name_label: win.HWND = null,
        name: win.HWND = null,
        details: win.HWND = null,
    },
};

/// Single tagged action union replacing the 15-method `EditorHost.Ops` VTable between
/// `management_editor.zig` and `management.zig`.
pub const EditorAction = union(enum) {
    is_confirming,
    edit_allowed,
    confirm: struct { owner: win.HWND, message: [:0]const u16, title: [:0]const u16 },
    update_actions,
    show_error: anyerror,
    parent_restore_needed: ParentRestore,
    cancelled: bool,
    focus_returned,
    committed: struct {
        editing_scope: ?[]const u8,
        selection: []const u8,
        preserve_selection_if_same_scope: bool = false,
        return_to_palette: bool,
    },
};

/// Slim non-cyclic bridge breaking `management.zig` <-> `management_editor.zig` without a 15-method VTable.
pub const EditorHost = struct {
    ctx: *anyopaque,
    parent: win.HWND = null,
    storage: ?StorageContext = null,
    host_port: ?host_bridge.HostPort = null,
    dispatch: *const fn (*anyopaque, EditorAction) bool,

    pub fn send(self: EditorHost, action: EditorAction) void {
        _ = self.dispatch(self.ctx, action);
    }

    pub fn query(self: EditorHost, action: EditorAction) bool {
        return self.dispatch(self.ctx, action);
    }
};

pub const OpenEditor = struct {
    host: EditorHost,
    shell: WindowShell = .{},
    arena: std.heap.ArenaAllocator,
    origin: []const u8 = "",
    form: Form,
    heading: win.HWND = null,
    status: win.HWND = null,
    status_banner: NoticeBanner = .{},
    save_button: win.HWND = null,
    cancel_button: win.HWND = null,
    owner: windows.ModalOwner = .{},
    return_to_palette: bool = false,
    host_notified_open: bool = false,

    pub fn nameHwnd(self: *const OpenEditor) win.HWND {
        return switch (self.form) {
            .item_form => |f| f.name,
            .profile_name => |f| f.name,
            .link_profile => |f| f.name,
            .move_item => null,
        };
    }

    pub fn textHwnd(self: *const OpenEditor) win.HWND {
        return switch (self.form) {
            .item_form => |f| f.text,
            else => null,
        };
    }

    pub fn choiceHwnd(self: *const OpenEditor) win.HWND {
        return switch (self.form) {
            .item_form => |f| f.choice,
            .move_item => |f| f.choice,
            .link_profile => |f| f.choice,
            .profile_name => null,
        };
    }

    pub fn detailsHwnd(self: *const OpenEditor) win.HWND {
        return switch (self.form) {
            .link_profile => |f| f.details,
            else => null,
        };
    }
};

pub const Editor = struct {
    lifecycle: window_shell.ParentLockedLifecycle = .{},
    editor: ?*OpenEditor = null,

    pub fn hwnd(self: *const Editor) win.HWND {
        return self.lifecycle.window;
    }

    pub fn isActive(self: *const Editor) bool {
        return self.lifecycle.isActive();
    }

    pub fn isOpening(self: *const Editor) bool {
        return self.lifecycle.isOpening();
    }

    pub fn isSaving(self: *const Editor) bool {
        return self.lifecycle.isBusy();
    }

    fn beginSaving(self: *Editor) bool {
        return self.lifecycle.beginBusy();
    }

    fn endSaving(self: *Editor, expected_gen: u64) bool {
        return self.lifecycle.endBusy(expected_gen);
    }

    pub fn openEditor(self: *Editor) ?*OpenEditor {
        return self.editor;
    }

    pub fn openEditorConst(self: *const Editor) ?*const OpenEditor {
        return self.editor;
    }

    pub fn setOpeningForTest(self: *Editor, opening: bool) void {
        if (!@import("builtin").is_test) @compileError("test-only");
        if (opening) {
            std.debug.assert(!self.lifecycle.isActive() and self.editor == null);
            _ = self.lifecycle.beginOpen();
        } else {
            if (self.lifecycle.isOpening() and self.editor == null) {
                self.lifecycle.markClosed();
            }
        }
    }

    pub fn enterSavingForTest(self: *Editor) void {
        if (!@import("builtin").is_test) @compileError("test-only");
        std.debug.assert(self.editor != null and self.beginSaving());
    }

    pub fn filterMessageForRoot(self: *Editor, root: win.HWND, message: *win.MSG) bool {
        const ed = self.openEditor() orelse return false;
        return ed.shell.filterMessageForRoot(self.lifecycle.window, root, message, false, self, false, window_shell.thunk0(Editor, Editor.resize));
    }

    fn roleEntries(ed: *const OpenEditor) [3]window_shell.RoleEntry {
        return .{
            .{ .hwnd = ed.heading, .role = .heading },
            .{ .hwnd = ed.detailsHwnd(), .role = .caption_muted },
            .{ .hwnd = ed.status, .role = .caption_alert },
        };
    }

    fn roleEntriesForHooks(self: *const Editor) ?[3]window_shell.RoleEntry {
        const ed = self.openEditorConst() orelse return null;
        return roleEntries(ed);
    }

    pub fn setStatus(self: *Editor, message: []const u8) void {
        const ed = self.openEditor() orelse return;
        if (ed.status == null) return;
        if (ed.status_banner.set(ed.status, message, true)) self.resize();
    }

    pub fn openAt(self: *Editor, host: EditorHost, mode: Mode, initial: ?storage.Item, origin: []const u8) !void {
        return self.openPrepared(host, mode, initial, origin, null, false);
    }

    pub fn openLinkWithCandidate(self: *Editor, host: EditorHost, origin: []const u8, candidate: *const ChannelRequest, return_to_palette: bool) !void {
        return self.openPrepared(host, .link_profile, null, origin, candidate, return_to_palette);
    }

    fn openPrepared(self: *Editor, host: EditorHost, mode: Mode, initial: ?storage.Item, origin: []const u8, pre_resolved: ?*const ChannelRequest, return_to_palette: bool) !void {
        if (self.isOpening()) return;
        if (self.lifecycle.window != null) {
            windows.recallOwnedWindow(self.lifecycle.window);
            return;
        }
        if (host.query(.is_confirming)) {
            windows.recallOwnedWindow(host.parent);
            return;
        }
        const open_gen = self.lifecycle.beginOpen();
        defer {
            if (self.lifecycle.generation == open_gen and self.lifecycle.isOpening()) {
                const cancelled = self.lifecycle.isCancelPending();
                self.lifecycle.cancel_pending = false;
                if (self.editor != null and self.lifecycle.window != null) {
                    if (cancelled) {
                        self.close();
                    } else {
                        _ = self.lifecycle.markOpen(open_gen);
                    }
                } else {
                    self.lifecycle.markClosed();
                }
                if (cancelled or mode == .link_profile) host.send(.update_actions);
            } else if (!self.lifecycle.isActive() and mode == .link_profile) {
                host.send(.update_actions);
            }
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
        const st = host.storage orelse return error.ProfileMissing;
        if (mode == .rename_profile) {
            const profile = st.snapshot.data.findProfile(owned_origin) orelse return error.ProfileMissing;
            owned_name = try owned.dupe(u8, profile.name);
        } else if (mode == .link_profile) {
            const candidate = pre_resolved orelse return error.ChannelMissing;
            if (!host.query(.edit_allowed) or self.lifecycle.generation != open_gen or self.lifecycle.isCancelPending()) return;
            if (owned_origin.len != 0 and st.snapshot.data.findProfile(owned_origin) == null) return error.ProfileMissing;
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
        const parent = host.parent;
        const initial_form: Form = switch (mode) {
            .add_item, .edit_item => .{ .item_form = .{
                .is_edit = mode == .edit_item,
                .id = owned_id,
                .original_name = owned_name,
                .original_text = owned_text,
                .original_slot = original_slot,
            } },
            .move_item => .{ .move_item = .{
                .id = owned_id,
                .original_name = owned_name,
            } },
            .add_profile, .rename_profile => .{ .profile_name = .{
                .is_rename = mode == .rename_profile,
                .original_name = owned_name,
            } },
            .link_profile => .{ .link_profile = .{
                .original_name = owned_name,
                .channel = owned_channel,
                .browser_target = browser_target,
                .browser_pid = browser_pid,
            } },
        };
        // Allocate `OpenEditor` BEFORE creating the HWND so OOM can never leak an unmanaged window.
        const ed_ptr = try allocator.create(OpenEditor);
        var ed_transferred = false;
        errdefer if (!ed_transferred) allocator.destroy(ed_ptr);
        var next_shell: WindowShell = .{ .host_port = host.host_port };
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
        // Infallible ownership handoff immediately after HWND creation.
        const notify_port = next_shell.host_port;
        ed_ptr.* = .{
            .host = host,
            .shell = next_shell,
            .arena = draft_arena,
            .origin = owned_origin,
            .form = initial_form,
            .return_to_palette = return_to_palette,
            .host_notified_open = notify_port != null,
        };
        self.editor = ed_ptr;
        ed_transferred = true;
        next_shell = .{};
        arena_transferred = true;
        self.lifecycle.window = created;
        const editor_window = created;
        errdefer if (self.lifecycle.generation == open_gen and self.lifecycle.window == editor_window) self.close();
        if (notify_port) |port| port.send(.{ .management_editor_state = .{ .open = true, .owner = parent } });
        _ = win.SetPropW(created, windows.modal_dialog_property, created);
        try self.createControls(host);
        if (self.editor == null or !self.lifecycle.isOpening() or self.lifecycle.isCancelPending()) return;
        const ed_before = self.openEditor() orelse return;
        window_shell.applyRoleFonts(ed_before.shell.font, editor_window, &roleEntries(ed_before), true);
        if (!try window_shell.ModalDialogShell.presentLocked(
            &self.lifecycle,
            open_gen,
            .{
                .parent = parent,
                .owner = &ed_before.owner,
                .show_cmd = win.SW_SHOWNORMAL,
                .show_err = error.ShowEditorWindow,
            },
            self,
            Editor.resize,
        )) return;
        const ed_after = self.openEditor() orelse return;
        _ = win.SetFocus(switch (ed_after.form) {
            .move_item => |f| f.choice,
            .link_profile => |f| f.choice,
            .item_form => |f| f.name,
            .profile_name => |f| f.name,
        });
    }

    fn originSlotOwner(st: StorageContext, origin: []const u8, slot: u8) ?storage.Item {
        const rows = st.snapshot.data.itemsFor(origin) catch return null;
        const idx = storage.findItemSlot(rows, slot) orelse return null;
        return rows[idx];
    }

    fn createControls(self: *Editor, host: EditorHost) !void {
        const ed = self.openEditor() orelse return;
        const st = host.storage orelse return error.ProfileMissing;
        const parent = self.lifecycle.window;
        ed.heading = try viewport.createControl(parent, "STATIC", "", win.SS_NOPREFIX, null);
        const profile = st.snapshot.data.findProfile(ed.origin);
        const label = if (profile) |target| target.name else "共通の弾幕";
        var heading_buf: [512]u8 = undefined;
        const heading = switch (ed.form) {
            .item_form => label,
            .move_item => |f| f.original_name,
            .link_profile => |f| windows.fmtTruncate(&heading_buf, "YouTubeのチャンネル：{s}", .{f.original_name}),
            .profile_name => "パレットや管理画面に表示する配信者名を入力してください。",
        };
        windows.setText(ed.heading, heading);
        switch (ed.form) {
            .item_form => |*f| {
                f.name_label = try viewport.createControl(parent, "STATIC", "弾幕名", 0, null);
                f.name = try viewport.createControl(parent, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, Id.name);
                f.body_label = try viewport.createControl(parent, "STATIC", "入力する本文（1行）", 0, null);
                f.text = try viewport.createControl(parent, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, Id.body);
                f.choice_label = try viewport.createControl(parent, "STATIC", "ショートカット枠の割当", 0, null);
                f.choice = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.choice);
                windows.addComboChoice(f.choice, "割当なし") catch return error.ManagementChoices;
                const prefs = st.snapshot.data.preferences;
                var slot_names = [2][]const u8{ "未割当", "未割当" };
                if (originSlotOwner(st, ed.origin, 1)) |owner| slot_names[0] = owner.name;
                if (originSlotOwner(st, ed.origin, 2)) |owner| slot_names[1] = owner.name;
                for (0..2) |i| {
                    var key_buffer: [48]u8 = undefined;
                    var choice_buf: [256]u8 = undefined;
                    const key = shortcuts.slotText(&key_buffer, prefs.shortcut_keys, ed.origin.len != 0, @intCast(i + 1));
                    const choice = windows.fmtTruncate(&choice_buf, "{d}  {s} — {s}", .{ i + 1, key, slot_names[i] });
                    windows.addComboChoice(f.choice, choice) catch return error.ManagementChoices;
                }
                windows.setComboChoice(f.choice, f.original_slot);
                _ = win.SendMessageW(f.name, win.EM_LIMITTEXT, 16 * 1024 * 1024, 0);
                windows.setText(f.name, f.original_name);
                _ = win.SendMessageW(f.text, win.EM_LIMITTEXT, 16 * 1024 * 1024, 0);
                windows.setText(f.text, f.original_text);
            },
            .move_item => |*f| {
                f.choice_label = try viewport.createControl(parent, "STATIC", "移動先の対象を選んでください（移動するとショートカット枠の割当は解除されます）。", 0, null);
                f.choice = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.choice);
                f.scopes = try fillScopes(ed, host, f.choice, false, "");
            },
            .profile_name => |*f| {
                f.name_label = try viewport.createControl(parent, "STATIC", "配信者名", 0, null);
                f.name = try viewport.createControl(parent, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, Id.name);
                _ = win.SendMessageW(f.name, win.EM_LIMITTEXT, 16 * 1024 * 1024, 0);
                windows.setText(f.name, f.original_name);
            },
            .link_profile => |*f| {
                f.choice_label = try viewport.createControl(parent, "STATIC", "このチャンネルで自動選択する配信者", 0, null);
                f.choice = try viewport.createControl(parent, "COMBOBOX", "", win.CBS_DROPDOWNLIST | win.WS_TABSTOP, Id.choice);
                f.scopes = try fillScopes(ed, host, f.choice, true, f.channel);
                f.name_label = try viewport.createControl(parent, "STATIC", "アプリ内で表示する名前", 0, null);
                f.name = try viewport.createControl(parent, "EDIT", "", win.WS_TABSTOP | win.WS_BORDER | win.ES_AUTOHSCROLL, Id.name);
                f.details = try viewport.createControl(parent, "STATIC", "", win.SS_NOPREFIX, null);
                _ = win.SendMessageW(f.name, win.EM_LIMITTEXT, 16 * 1024 * 1024, 0);
                windows.setText(f.name, f.original_name);
            },
        }
        ed.status = try viewport.createControlHidden(parent, "STATIC", "", 0, null);
        ed.status_banner = .{};
        const save_label = switch (ed.form) {
            .link_profile => wide("連携する"),
            .move_item => wide("移動"),
            else => wide("保存"),
        };
        ed.save_button = try viewport.createControlWide(parent, wide("BUTTON"), save_label, win.BS_DEFPUSHBUTTON | win.WS_TABSTOP, Id.confirm);
        if (ed.form == .move_item and ed.form.move_item.scopes.len == 0) {
            _ = win.EnableWindow(ed.save_button, 0);
            _ = ed.status_banner.set(ed.status, "移動先がありません。先に配信者を追加してください。", true);
        }
        ed.cancel_button = try viewport.createControl(parent, "BUTTON", "キャンセル", win.WS_TABSTOP, Id.cancel);
        self.updateChoice();
    }

    fn fillScopes(ed: *OpenEditor, host: EditorHost, choice_hwnd: win.HWND, link: bool, link_channel: []const u8) ![]const ScopeChoice {
        const owned = ed.arena.allocator();
        const st = host.storage orelse return error.ProfileMissing;
        const profiles = st.snapshot.data.profiles;
        const scopes = try owned.alloc(ScopeChoice, profiles.len + 1);
        var count: usize = 0;
        if (link or ed.origin.len != 0) {
            scopes[0] = .{ .id = "", .name = if (link) "新しい配信者を登録" else "共通の弾幕" };
            count = 1;
        }
        var selected: usize = 0;
        for (profiles) |profile| {
            const origin = std.mem.eql(u8, profile.id, ed.origin);
            if (!link and origin) continue;
            if (link and (origin or (ed.origin.len == 0 and std.mem.eql(u8, profile.channel, link_channel)))) selected = count;
            scopes[count] = .{ .id = try owned.dupe(u8, profile.id), .name = try owned.dupe(u8, profile.name) };
            count += 1;
        }
        // Each displayed label and its ID come from the same snapshot.
        windows.fillComboChoices(choice_hwnd, scopes[0..count], null) catch return error.ManagementChoices;
        if (count != 0) windows.setComboChoice(choice_hwnd, selected);
        return scopes[0..count];
    }

    pub fn updateChoice(self: *Editor) void {
        const ed = self.openEditor() orelse return;
        const host = ed.host;
        switch (ed.form) {
            .link_profile => |f| {
                const selected = windows.getComboChoice(f.choice);
                const enable = @intFromBool(selected != null and selected.? == 0);
                _ = win.EnableWindow(f.name, enable);
                _ = win.EnableWindow(f.name_label, enable);
                const index = selected orelse return;
                if (index >= f.scopes.len) return;
                const st = host.storage orelse return;
                const profile = st.snapshot.data.findProfile(f.scopes[index].id);
                const prior = if (profile) |value| value.channel else "";
                var details: [640]u8 = undefined;
                const summary = std.fmt.bufPrint(&details, "{s}\r\n現在：{s}\r\n変更後：{s}\r\n{s}", .{
                    if (index == 0) "新しい配信者を登録します。" else "選んだ配信者の連携を設定します。",
                    if (prior.len == 0) "未連携" else prior,
                    f.channel,
                    if (prior.len != 0 and !std.mem.eql(u8, prior, f.channel))
                        "以前のチャンネルでは自動選択されなくなります。"
                    else
                        "このチャンネルで弾幕を自動選択します。",
                }) catch "このチャンネルで弾幕を自動選択します。";
                windows.setText(f.details, summary);
            },
            .item_form => |f| {
                if (windows.getComboChoice(f.choice)) |slot| {
                    var message: []const u8 = "";
                    if (slot != f.original_slot and slot != 0 and slot <= 2) {
                        if (host.storage) |st| {
                            if (originSlotOwner(st, ed.origin, @intCast(slot)) != null)
                                message = "保存すると、この弾幕にキーを付け替えます。";
                        }
                    }
                    self.setStatus(message);
                }
            },
            .move_item, .profile_name => {},
        }
    }

    pub fn resize(self: *Editor) void {
        const ed = self.openEditor() orelse return;
        if (ed.save_button == null) return;
        const flags: u8 = (@as(u8, @intFromEnum(std.meta.activeTag(ed.form))) << 1) | @as(u8, @intFromBool(ed.status_banner.isVisible()));
        ed.shell.arrangeLayout(self.lifecycle.window, 14, 344, null, flags, ed, layoutPass);
    }

    fn layoutPass(ed: *OpenEditor, width: i32, height: i32, apply: bool) i32 {
        const has_status = ed.status_banner.isVisible();
        const dpi = ed.shell.dpi;
        const Space = layout_ui.Space;
        const m = layout_ui.Metrics.fromFont(dpi, ed.shell.font.line_height);
        const area = (layout_ui.Rect{
            .x = 0,
            .y = 0,
            .width = width,
            .height = height,
        }).inset(Space.md);
        const p = layout_ui.Placer(WindowShell).init(if (apply) &ed.shell else null);
        var stack = p.stack(area, Space.xs);
        p.place(ed.heading, stack.row(m.heading));
        stack.spacer(Space.xs);
        switch (ed.form) {
            .item_form => |f| {
                p.place(f.name_label, stack.row(m.label));
                p.place(f.name, stack.row(m.input));
                stack.spacer(Space.xs);
                p.place(f.body_label, stack.row(m.label));
                p.place(f.text, stack.row(m.input));
                stack.spacer(Space.xs);
                p.place(f.choice_label, stack.row(m.label));
                p.place(f.choice, layout_ui.comboDropdown(stack.row(m.combo), 120));
            },
            .move_item => |f| {
                p.place(f.choice_label, stack.row(@max(38, m.caption * 2)));
                p.place(f.choice, layout_ui.comboDropdown(stack.row(m.combo), 140));
            },
            .profile_name => |f| {
                p.place(f.name_label, stack.row(m.label));
                p.place(f.name, stack.row(m.input));
            },
            .link_profile => |f| {
                p.place(f.choice_label, stack.row(m.label));
                p.place(f.choice, layout_ui.comboDropdown(stack.row(m.combo), 140));
                stack.spacer(Space.xs);
                p.place(f.name_label, stack.row(m.label));
                p.place(f.name, stack.row(m.input));
                stack.spacer(Space.xs);
                p.place(f.details, stack.row(@max(100, m.caption * 5)));
            },
        }
        var actions = layout_ui.HStack.init(stack.bottomRow(m.button), Space.sm);
        p.place(ed.save_button, actions.fixed(112));
        p.place(ed.cancel_button, actions.fixed(112));
        if (stack.optionalBottomRow(has_status, @max(32, m.caption * 2))) |rect| {
            p.place(ed.status, rect);
        }
        return stack.requiredHeight(Space.md);
    }

    fn controlTextDiffers(control_hwnd: win.HWND, expected: []const u8) !bool {
        const raw_len = win.GetWindowTextLengthW(control_hwnd);
        if (raw_len < 0) return true;
        const utf16_len: usize = @intCast(raw_len);
        if (utf16_len == 0) return expected.len != 0;
        // Every UTF-16 unit encodes 1..3 UTF-8 bytes, so out-of-range lengths cannot match.
        if (utf16_len > expected.len or utf16_len * 3 < expected.len) return true;
        var stack = std.heap.stackFallback(512, allocator);
        const alloc = stack.get();
        const value = try windows.text(control_hwnd, alloc);
        defer alloc.free(value);
        return !std.mem.eql(u8, value, expected);
    }

    fn dirty(ed: *const OpenEditor) !bool {
        return switch (ed.form) {
            .item_form => |f| (try controlTextDiffers(f.name, f.original_name)) or
                windows.getComboChoice(f.choice) != f.original_slot or
                (try controlTextDiffers(f.text, f.original_text)),
            .profile_name => |f| controlTextDiffers(f.name, f.original_name),
            .link_profile => |f| controlTextDiffers(f.name, f.original_name),
            .move_item => false,
        };
    }

    pub fn cancel(self: *Editor) void {
        if (self.lifecycle.requestCancelWhileOpening()) return;
        if (!self.lifecycle.isActive()) return;
        const ed = self.openEditor() orelse return;
        const host = ed.host;
        if (host.query(.is_confirming) or (self.isSaving() and ed.form != .link_profile)) return;
        const before_window = self.lifecycle.window;
        const before_generation = self.lifecycle.generation;
        if (dirty(ed) catch true) {
            if (!host.query(.{ .confirm = .{ .owner = before_window, .message = wide("保存せずに閉じますか？"), .title = wide("未保存の変更") } })) return;
        }
        // Re-check liveness after MessageBoxW nested loop (e.g., async save or teardown may have closed the editor).
        const current = self.openEditor() orelse return;
        if (self.lifecycle.window != before_window or self.lifecycle.generation != before_generation) return;
        const return_to_palette = current.return_to_palette;
        self.close();
        host.send(.{ .cancelled = return_to_palette });
    }

    const ClosingState = struct {
        hwnd: win.HWND,
        editor: *OpenEditor,
        generation: u64,
    };

    /// Atomically transitions `Editor` to `.closed` via `ParentLockedLifecycle.markClosed()` (which
    /// clears `window`/`cancel_pending` and advances `generation` so any in-flight async
    /// `link_profile` callback is guaranteed stale) and transfers heap ownership of `*OpenEditor`.
    fn takeClosingState(self: *Editor) ?ClosingState {
        const extracted = self.editor;
        const win_hwnd = self.lifecycle.window;
        self.editor = null;
        self.lifecycle.markClosed();
        const ed = extracted orelse return null;
        return .{
            .hwnd = win_hwnd,
            .editor = ed,
            .generation = self.lifecycle.generation,
        };
    }

    pub fn close(self: *Editor) void {
        const closing = self.takeClosingState() orelse return;
        const ed = closing.editor;
        const port = ed.shell.host_port;
        const notify_closed = ed.host_notified_open;
        defer {
            ed.arena.deinit();
            allocator.destroy(ed);
            if (notify_closed) {
                if (port) |p| p.send(.{ .management_editor_state = .{ .open = false } });
            }
        }
        const outcome = window_shell.ModalDialogShell.closeAndRelease(
            &ed.shell,
            &ed.owner,
            closing.hwnd,
            null,
        );
        const request: ParentRestore = .{ .parent = outcome.parent, .generation = closing.generation };
        // Trust `ModalOwner.releaseAndRestoreFocus`: a successor modal legitimately keeps `parent` disabled.
        if (outcome.had_enabled_parent and !outcome.unlocked) {
            ed.host.send(.{ .parent_restore_needed = request });
            return;
        }
        if (outcome.was_foreground and self.lifecycle.generation == closing.generation and self.lifecycle.window == null and
            outcome.parent == ed.host.parent and win.GetForegroundWindow() == outcome.parent)
        {
            ed.host.send(.focus_returned);
        }
    }

    fn commitAndClose(self: *Editor, host: EditorHost, next_editing: ?[]const u8, item_selection: ?[]const u8, preserve_selection_if_same_scope: bool) void {
        const return_to_palette = if (self.openEditorConst()) |ed| ed.return_to_palette else false;
        // Copy borrowed slices BEFORE self.close() so synchronous SetFocus(list) -> LVN_ITEMCHANGED
        // freeing `Management.selection` cannot cause a use-after-free in `onEditorCommitted`.
        var stack = std.heap.stackFallback(256, allocator);
        const scratch = stack.get();
        const owned_editing: ?[]u8 = if (next_editing) |s| scratch.dupe(u8, s) catch null else null;
        defer if (owned_editing) |buf| scratch.free(buf);
        const owned_selection: ?[]u8 = if (item_selection) |s| scratch.dupe(u8, s) catch null else null;
        defer if (owned_selection) |buf| scratch.free(buf);
        // Never fall back to borrowed slices after `self.close()`, because synchronous focus
        // restoration can free `Management.editing` / `Management.selection`.
        const final_editing: ?[]const u8 = owned_editing;
        const final_selection: []const u8 = owned_selection orelse "";
        self.close();
        host.send(.{ .committed = .{
            .editing_scope = final_editing,
            .selection = final_selection,
            .preserve_selection_if_same_scope = preserve_selection_if_same_scope,
            .return_to_palette = return_to_palette,
        } });
    }

    pub fn save(self: *Editor) !void {
        const ed = self.editor orelse return;
        if (!self.lifecycle.isOpen()) return;
        const host = ed.host;
        if (!host.query(.edit_allowed)) return;
        const request_window = self.lifecycle.window;
        const request_generation = self.lifecycle.generation;
        var async_pending = false;
        var committed = false;
        if (!self.beginSaving()) return;
        defer if (!async_pending) {
            if (self.lifecycle.window == request_window and self.endSaving(request_generation)) {
                if (self.editor) |active_ed| {
                    if (active_ed.save_button != null) _ = win.EnableWindow(active_ed.save_button, 1);
                }
            }
            if (!committed) host.send(.update_actions);
        };
        const st = host.storage orelse return error.ProfileMissing;
        const db = st.db;
        const snap = st.snapshot;
        const origin_copy = try allocator.dupe(u8, ed.origin);
        defer allocator.free(origin_copy);
        var item_selection: ?[]const u8 = null;
        var next_editing: ?[]const u8 = null;
        var committed_item_id: storage.OwnedId = .{};
        var committed_profile_id: storage.OwnedId = .{};
        switch (ed.form) {
            .item_form => |f| {
                const name = try windows.text(f.name, allocator);
                defer allocator.free(name);
                const content = try windows.text(f.text, allocator);
                defer allocator.free(content);
                const selected = windows.getComboChoice(f.choice) orelse return error.InvalidSlot;
                const values: @FieldType(storage.ItemCommand, "add") = .{
                    .name = name,
                    .text = content,
                    .slot = @intCast(selected),
                };
                const value: storage.ItemCommand = if (!f.is_edit) .{ .add = values } else .{ .edit = .{ .id = f.id, .values = values } };
                committed_item_id = try db.applyItem(snap, origin_copy, value);
                item_selection = if (committed_item_id.len != 0) committed_item_id.slice() else null;
                next_editing = origin_copy;
            },
            .move_item => |f| {
                const index = windows.getComboChoice(f.choice) orelse return error.ProfileMissing;
                if (index >= f.scopes.len) return error.ProfileMissing;
                const destination = f.scopes[index].id;
                _ = try db.applyItem(snap, origin_copy, .{ .move = .{ .id = f.id, .destination = destination } });
                const remaining = snap.data.itemsFor(origin_copy) catch &[_]storage.Item{};
                if (remaining.len != 0) item_selection = remaining[0].id;
                next_editing = origin_copy;
            },
            .profile_name => |f| {
                const name = try windows.text(f.name, allocator);
                defer allocator.free(name);
                const value: storage.ProfileCommand = if (!f.is_rename)
                    .{ .add = .{ .name = name } }
                else
                    .{ .rename = .{ .id = origin_copy, .name = name } };
                committed_profile_id = try db.applyProfile(snap, value);
                if (committed_profile_id.len != 0) next_editing = committed_profile_id.slice();
            },
            .link_profile => |f| {
                const index = windows.getComboChoice(f.choice) orelse return error.ProfileMissing;
                if (index >= f.scopes.len) return error.ProfileMissing;
                const name = try windows.text(f.name, allocator);
                defer allocator.free(name);
                const target = try allocator.dupe(u8, f.scopes[index].id);
                defer allocator.free(target);
                const port = ed.shell.host_port orelse return error.ChannelMissing;
                if (ed.save_button != null) _ = win.EnableWindow(ed.save_button, 0);
                async_pending = port.query(.{ .management_start_channel_verify = .{
                    .editor_window = request_window,
                    .editor_generation = request_generation,
                    .target_id = target,
                    .display_name = name,
                } });
                return;
            },
        }
        // Infallible post-commit handoff: origin_copy is stack-deferred, snap.data
        // holds committed IDs, and `state == .saving` guards against re-entrant edits during close().
        committed = true;
        self.commitAndClose(host, next_editing, item_selection, false);
    }

    pub fn finishAsyncLinkSave(
        self: *Editor,
        request_window: win.HWND,
        request_generation: u64,
        target: []const u8,
        display_name: []const u8,
        result: anyerror!*const ChannelRequest,
    ) void {
        const ed = self.editor orelse return;
        if (!self.isSaving() or self.lifecycle.window != request_window or self.lifecycle.generation != request_generation) return;
        const host = ed.host;
        var committed = false;
        defer {
            if (self.lifecycle.window == request_window and self.endSaving(request_generation)) {
                if (self.editor) |active_ed| {
                    if (active_ed.save_button != null) _ = win.EnableWindow(active_ed.save_button, 1);
                }
            }
            if (!committed) host.send(.update_actions);
        }
        const latest = result catch |failure| {
            host.send(.{ .show_error = failure });
            return;
        };
        if (!host.query(.edit_allowed)) return;
        const channel = latest.channel orelse {
            host.send(.{ .show_error = error.ChannelMissing });
            return;
        };
        const link_form = switch (ed.form) {
            .link_profile => |f| f,
            else => return,
        };
        if (latest.target != link_form.browser_target or latest.target_pid != link_form.browser_pid or
            !std.mem.eql(u8, channel, link_form.channel))
        {
            host.send(.{ .show_error = error.ChannelChanged });
            return;
        }
        const value: storage.ProfileCommand = if (target.len == 0)
            .{ .add = .{ .name = display_name, .channel = channel } }
        else
            .{ .bind = .{ .id = target, .channel = channel } };
        const st = host.storage orelse return;
        const id = st.db.applyProfile(st.snapshot, value) catch |failure| {
            host.send(.{ .show_error = failure });
            return;
        };
        const next_editing: ?[]const u8 = if (id.len != 0) id.slice() else null;
        committed = true;
        self.commitAndClose(host, next_editing, null, id.len != 0);
    }
};

fn finishEditorDestroyed(self: *Editor, win_hwnd: win.HWND) void {
    if (self.lifecycle.window == win_hwnd) {
        const closing = self.takeClosingState() orelse {
            _ = win.RemovePropW(win_hwnd, windows.modal_dialog_property);
            return;
        };
        const ed = closing.editor;
        const port = ed.shell.host_port;
        const notify_closed = ed.host_notified_open;
        defer {
            ed.arena.deinit();
            allocator.destroy(ed);
            if (notify_closed) {
                if (port) |p| p.send(.{ .management_editor_state = .{ .open = false } });
            }
        }
        const parent = ed.owner.parent;
        const had_enabled_parent = ed.owner.was_enabled;
        const restored = window_shell.ModalDialogShell.finishDestroyed(&ed.shell, &ed.owner, win_hwnd, null);
        // Trust `releaseAndRestoreFocus`: a successor modal legitimately keeps `parent` disabled.
        if (had_enabled_parent and !restored) {
            ed.host.send(.{ .parent_restore_needed = .{ .parent = parent, .generation = closing.generation } });
        }
        ed.host.send(.update_actions);
    } else {
        _ = win.RemovePropW(win_hwnd, windows.modal_dialog_property);
    }
}

const editor_window_hooks = window_shell.makeWindowHooks(Editor, .{
    .roleEntries = Editor.roleEntriesForHooks,
    .resize = Editor.resize,
});

/// Resolves the live editor shell, treating stale `GWLP_USERDATA` (`lifecycle.window != hwnd`) as unbound.
fn liveEditorShell(self: *Editor, win_hwnd: win.HWND) ?*WindowShell {
    if (self.lifecycle.window != win_hwnd) return null;
    const ed = self.openEditor() orelse return null;
    return &ed.shell;
}

pub const procedure = window_shell.makeWndProc(Editor, &editor_window_hooks, .{
    .track_minimum = false,
    .unbound_ctl_color = true,
    .shell = liveEditorShell,
    .destroyed = finishEditorDestroyed,
}, onEditorMessage);

fn onEditorMessage(self: *Editor, win_hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) win.LRESULT {
    switch (message) {
        win.DM_GETDEFID => return windows.defaultButtonResult(@intFromEnum(Id.confirm)),
        win.WM_CLOSE => self.cancel(),
        win.WM_COMMAND => {
            const id = windows.low(wparam);
            const command_code = windows.high(wparam);
            if (id == @intFromEnum(Id.cancel) and command_code == win.BN_CLICKED) self.cancel();
            if (id == @intFromEnum(Id.confirm) and command_code == win.BN_CLICKED) self.save() catch |err| {
                if (self.openEditorConst()) |active| active.host.send(.{ .show_error = err });
            };
            if (id == @intFromEnum(Id.choice) and command_code == win.CBN_SELCHANGE) self.updateChoice();
        },
        else => return win.DefWindowProcW(win_hwnd, message, wparam, lparam),
    }
    return 0;
}

test "V38 22A-1: Editor.close unwinds active nested menu loop after takeClosingState clears Editor.state" {
    const t = std.testing;
    const Tracker = struct {
        menu_depth: i32 = 0,
        nested_depth: i32 = 0,

        fn dispatch(ctx: *anyopaque, cmd: host_bridge.HostCommand) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (cmd) {
                .nested_loop => |entering| {
                    const delta: i32 = if (entering) 1 else -1;
                    self.nested_depth += delta;
                    self.menu_depth += delta;
                },
                else => {},
            }
        }
    };
    var tracker: Tracker = .{};
    const host_port: host_bridge.HostPort = .{ .context = &tracker, .command_fn = Tracker.dispatch };
    const noop = struct {
        fn call(_: *anyopaque, _: EditorAction) bool {
            return false;
        }
    }.call;

    const ed_ptr = try allocator.create(OpenEditor);
    ed_ptr.* = .{
        .host = .{ .ctx = &tracker, .host_port = host_port, .dispatch = noop },
        .shell = .{ .host_port = host_port },
        .arena = std.heap.ArenaAllocator.init(t.allocator),
        .origin = "",
        .form = .{ .item_form = .{ .is_edit = false } },
    };
    var editor: Editor = .{
        .lifecycle = .{ .phase = .open, .generation = 1 },
        .editor = ed_ptr,
    };
    // Simulate WM_ENTERMENULOOP entering on the editor's WindowShell.
    const ed = editor.openEditor().?;
    try t.expect(ed.shell.handleCommon(null, win.WM_ENTERMENULOOP, 0, 0, false, &editor, &editor_window_hooks) == .unhandled);
    try t.expectEqual(@as(i32, 1), tracker.menu_depth);
    try t.expectEqual(@as(i32, 1), tracker.nested_depth);

    // Programmatic Editor.close() transitions self.state = .closed FIRST, then unwinds shell nested loops.
    editor.close();
    try t.expectEqual(@as(i32, 0), tracker.menu_depth);
    try t.expectEqual(@as(i32, 0), tracker.nested_depth);
    try t.expect(!editor.isActive());
}
