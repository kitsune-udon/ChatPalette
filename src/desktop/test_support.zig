//! Test-only desktop mock helpers extracted from `host_bridge.zig` so production modules stay lean.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const host_bridge = @import("host_bridge.zig");

pub const ReactionChoice = host_bridge.ReactionChoice;
pub const HostEvent = host_bridge.HostEvent;
pub const PaletteSink = host_bridge.PaletteSink;
pub const ManagementSink = host_bridge.ManagementSink;
pub const EventSink = host_bridge.EventSink;

/// Lightweight mock sink for desktop unit tests covering all three role boundaries.
pub const TestSink = struct {
    insert_count: usize = 0,
    last_insert_index: ?usize = null,
    stop_count: usize = 0,
    manage_count: usize = 0,
    link_count: usize = 0,
    support_count: usize = 0,
    last_support_anchor: win.HWND = null,
    reaction_menu_count: usize = 0,
    last_reaction_menu_anchor: win.HWND = null,
    mode_count: usize = 0,
    last_mode_auto: bool = false,
    profile_count: usize = 0,
    last_profile_index: ?usize = null,
    reaction_count: usize = 0,
    last_reaction: ?ReactionChoice = null,
    last_reaction_save: bool = false,
    changed_count: usize = 0,
    changed_result: bool = true,
    back_count: usize = 0,
    mgmt_support_count: usize = 0,
    last_mgmt_support_anchor: win.HWND = null,
    shortcuts_count: usize = 0,
    edit_allowed_count: usize = 0,
    edit_allowed_result: bool = true,
    lookup_count: usize = 0,
    last_lookup_origin_buf: [256]u8 = undefined,
    last_lookup_origin_len: usize = 0,
    last_lookup_return: bool = false,
    verify_count: usize = 0,
    verify_result: bool = true,
    last_verify_editor: win.HWND = null,
    last_verify_generation: u64 = 0,
    last_verify_target_buf: [256]u8 = undefined,
    last_verify_target_len: usize = 0,
    last_verify_name_buf: [256]u8 = undefined,
    last_verify_name_len: usize = 0,
    post_event_count: usize = 0,
    last_event: ?HostEvent = null,

    pub fn lastLookupOrigin(self: *const TestSink) []const u8 {
        return self.last_lookup_origin_buf[0..self.last_lookup_origin_len];
    }
    pub fn lastVerifyTarget(self: *const TestSink) []const u8 {
        return self.last_verify_target_buf[0..self.last_verify_target_len];
    }
    pub fn lastVerifyName(self: *const TestSink) []const u8 {
        return self.last_verify_name_buf[0..self.last_verify_name_len];
    }

    pub fn paletteSink(self: *TestSink) PaletteSink {
        return .{ .context = self, .vtable = &palette_vtable };
    }
    pub fn managementSink(self: *TestSink) ManagementSink {
        return .{ .context = self, .vtable = &management_vtable };
    }
    pub fn eventSink(self: *TestSink) EventSink {
        return .{ .context = self, .post_event = onPostEvent };
    }

    fn fromCtx(ctx: *anyopaque) *TestSink {
        return @ptrCast(@alignCast(ctx));
    }

    fn onPaletteInsert(ctx: *anyopaque, index: usize) void {
        const self = fromCtx(ctx);
        self.insert_count += 1;
        self.last_insert_index = index;
    }
    fn onPaletteStop(ctx: *anyopaque) void {
        fromCtx(ctx).stop_count += 1;
    }
    fn onPaletteManage(ctx: *anyopaque) void {
        fromCtx(ctx).manage_count += 1;
    }
    fn onPaletteLink(ctx: *anyopaque) void {
        fromCtx(ctx).link_count += 1;
    }
    fn onPaletteSupport(ctx: *anyopaque, anchor: win.HWND) void {
        const self = fromCtx(ctx);
        self.support_count += 1;
        self.last_support_anchor = anchor;
    }
    fn onPaletteReactionMenu(ctx: *anyopaque, anchor: win.HWND) void {
        const self = fromCtx(ctx);
        self.reaction_menu_count += 1;
        self.last_reaction_menu_anchor = anchor;
    }
    fn onPaletteMode(ctx: *anyopaque, automatic: bool) void {
        const self = fromCtx(ctx);
        self.mode_count += 1;
        self.last_mode_auto = automatic;
    }
    fn onPaletteProfile(ctx: *anyopaque, index: usize) void {
        const self = fromCtx(ctx);
        self.profile_count += 1;
        self.last_profile_index = index;
    }
    fn onPaletteReaction(ctx: *anyopaque, choice: ReactionChoice, save_defaults: bool) void {
        const self = fromCtx(ctx);
        self.reaction_count += 1;
        self.last_reaction = choice;
        self.last_reaction_save = save_defaults;
    }
    fn onManagementChanged(ctx: *anyopaque) bool {
        const self = fromCtx(ctx);
        self.changed_count += 1;
        return self.changed_result;
    }
    fn onManagementBack(ctx: *anyopaque) void {
        fromCtx(ctx).back_count += 1;
    }
    fn onManagementSupport(ctx: *anyopaque, anchor: win.HWND) void {
        const self = fromCtx(ctx);
        self.mgmt_support_count += 1;
        self.last_mgmt_support_anchor = anchor;
    }
    fn onManagementShortcuts(ctx: *anyopaque) void {
        fromCtx(ctx).shortcuts_count += 1;
    }
    fn onManagementEditAllowed(ctx: *anyopaque) bool {
        const self = fromCtx(ctx);
        self.edit_allowed_count += 1;
        return self.edit_allowed_result;
    }
    fn onManagementStartChannelLookup(ctx: *anyopaque, origin: []const u8, return_to_palette: bool) void {
        const self = fromCtx(ctx);
        self.lookup_count += 1;
        const n = @min(origin.len, self.last_lookup_origin_buf.len);
        @memcpy(self.last_lookup_origin_buf[0..n], origin[0..n]);
        self.last_lookup_origin_len = n;
        self.last_lookup_return = return_to_palette;
    }
    fn onManagementStartChannelVerify(ctx: *anyopaque, editor_window: win.HWND, editor_generation: u64, target_id: []const u8, display_name: []const u8) bool {
        const self = fromCtx(ctx);
        self.verify_count += 1;
        self.last_verify_editor = editor_window;
        self.last_verify_generation = editor_generation;
        const tn = @min(target_id.len, self.last_verify_target_buf.len);
        @memcpy(self.last_verify_target_buf[0..tn], target_id[0..tn]);
        self.last_verify_target_len = tn;
        const nn = @min(display_name.len, self.last_verify_name_buf.len);
        @memcpy(self.last_verify_name_buf[0..nn], display_name[0..nn]);
        self.last_verify_name_len = nn;
        return self.verify_result;
    }
    fn onPostEvent(ctx: *anyopaque, event: HostEvent) void {
        const self = fromCtx(ctx);
        self.post_event_count += 1;
        self.last_event = event;
    }
    fn onManagementPopupClosed(ctx: *anyopaque) void {
        onPostEvent(ctx, .popup_closed);
    }

    const palette_vtable: PaletteSink.VTable = .{
        .paletteInsert = onPaletteInsert,
        .paletteStop = onPaletteStop,
        .paletteManage = onPaletteManage,
        .paletteLink = onPaletteLink,
        .paletteSupport = onPaletteSupport,
        .paletteReactionMenu = onPaletteReactionMenu,
        .paletteMode = onPaletteMode,
        .paletteProfile = onPaletteProfile,
        .paletteReaction = onPaletteReaction,
        .paletteNestedLoop = noopBoolBool,
    };

    const management_vtable: ManagementSink.VTable = .{
        .managementChanged = onManagementChanged,
        .managementBack = onManagementBack,
        .managementSupport = onManagementSupport,
        .managementShortcuts = onManagementShortcuts,
        .managementEditAllowed = onManagementEditAllowed,
        .managementStartChannelLookup = onManagementStartChannelLookup,
        .managementStartChannelVerify = onManagementStartChannelVerify,
        .managementPopupClosed = onManagementPopupClosed,
        .managementNestedLoop = noopBoolBool,
    };

    fn noop(_: *anyopaque) void {}
    fn noopHwnd(_: *anyopaque, _: win.HWND) void {}
    fn noopBool(_: *anyopaque, _: bool) void {}
    fn noopBoolBool(_: *anyopaque, _: bool, _: bool) void {}
    fn noopUsize(_: *anyopaque, _: usize) void {}
    fn noopReaction(_: *anyopaque, _: ReactionChoice, _: bool) void {}
    fn retFalse(_: *anyopaque) bool {
        return false;
    }
    fn noopLookup(_: *anyopaque, _: []const u8, _: bool) void {}
    fn retFalseVerify(_: *anyopaque, _: win.HWND, _: u64, _: []const u8, _: []const u8) bool {
        return false;
    }

    pub const PaletteOverrides = struct {
        paletteInsert: ?@FieldType(PaletteSink.VTable, "paletteInsert") = null,
        paletteStop: ?@FieldType(PaletteSink.VTable, "paletteStop") = null,
        paletteManage: ?@FieldType(PaletteSink.VTable, "paletteManage") = null,
        paletteLink: ?@FieldType(PaletteSink.VTable, "paletteLink") = null,
        paletteSupport: ?@FieldType(PaletteSink.VTable, "paletteSupport") = null,
        paletteReactionMenu: ?@FieldType(PaletteSink.VTable, "paletteReactionMenu") = null,
        paletteMode: ?@FieldType(PaletteSink.VTable, "paletteMode") = null,
        paletteProfile: ?@FieldType(PaletteSink.VTable, "paletteProfile") = null,
        paletteReaction: ?@FieldType(PaletteSink.VTable, "paletteReaction") = null,
        paletteNestedLoop: ?@FieldType(PaletteSink.VTable, "paletteNestedLoop") = null,
    };

    pub fn paletteVTableWith(overrides: PaletteOverrides) PaletteSink.VTable {
        return .{
            .paletteInsert = overrides.paletteInsert orelse noopUsize,
            .paletteStop = overrides.paletteStop orelse noop,
            .paletteManage = overrides.paletteManage orelse noop,
            .paletteLink = overrides.paletteLink orelse noop,
            .paletteSupport = overrides.paletteSupport orelse noopHwnd,
            .paletteReactionMenu = overrides.paletteReactionMenu orelse noopHwnd,
            .paletteMode = overrides.paletteMode orelse noopBool,
            .paletteProfile = overrides.paletteProfile orelse noopUsize,
            .paletteReaction = overrides.paletteReaction orelse noopReaction,
            .paletteNestedLoop = overrides.paletteNestedLoop orelse noopBoolBool,
        };
    }

    pub const ManagementOverrides = struct {
        managementChanged: ?@FieldType(ManagementSink.VTable, "managementChanged") = null,
        managementBack: ?@FieldType(ManagementSink.VTable, "managementBack") = null,
        managementSupport: ?@FieldType(ManagementSink.VTable, "managementSupport") = null,
        managementShortcuts: ?@FieldType(ManagementSink.VTable, "managementShortcuts") = null,
        managementEditAllowed: ?@FieldType(ManagementSink.VTable, "managementEditAllowed") = null,
        managementStartChannelLookup: ?@FieldType(ManagementSink.VTable, "managementStartChannelLookup") = null,
        managementStartChannelVerify: ?@FieldType(ManagementSink.VTable, "managementStartChannelVerify") = null,
        managementPopupClosed: ?@FieldType(ManagementSink.VTable, "managementPopupClosed") = null,
        managementNestedLoop: ?@FieldType(ManagementSink.VTable, "managementNestedLoop") = null,
    };

    pub fn managementVTableWith(overrides: ManagementOverrides) ManagementSink.VTable {
        return .{
            .managementChanged = overrides.managementChanged orelse retFalse,
            .managementBack = overrides.managementBack orelse noop,
            .managementSupport = overrides.managementSupport orelse noopHwnd,
            .managementShortcuts = overrides.managementShortcuts orelse noop,
            .managementEditAllowed = overrides.managementEditAllowed orelse retFalse,
            .managementStartChannelLookup = overrides.managementStartChannelLookup orelse noopLookup,
            .managementStartChannelVerify = overrides.managementStartChannelVerify orelse retFalseVerify,
            .managementPopupClosed = overrides.managementPopupClosed orelse noop,
            .managementNestedLoop = overrides.managementNestedLoop orelse noopBoolBool,
        };
    }
};
