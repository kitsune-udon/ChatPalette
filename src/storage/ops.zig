//! Level 0 algebraic library operation types shared downward by `library.zig` and `delta.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ItemValues = struct { name: []const u8, text: []const u8, slot: u8 = 0 };

pub const ItemCommand = union(enum) {
    add: ItemValues,
    edit: struct { id: []const u8, values: ItemValues },
    delete: []const u8,
    duplicate: []const u8,
    up: []const u8,
    down: []const u8,
    move: struct { id: []const u8, destination: []const u8 },
};

pub const ProfileCommand = union(enum) {
    add: struct { name: []const u8, channel: []const u8 = "" },
    rename: struct { id: []const u8, name: []const u8 },
    bind: struct { id: []const u8, channel: []const u8 },
    unbind: []const u8,
    delete: []const u8,
};

pub const UndoDescription = struct {
    target: ?[]const u8,
    operation: union(enum) {
        item: std.meta.Tag(ItemCommand),
        profile: std.meta.Tag(ProfileCommand),
        assignment,
    },
};

/// Reversible, self-contained library operation driving both in-memory edits and atomic SQLite DML.
pub const LibraryOp = union(enum) {
    edit_text: struct { scope: []const u8, index: usize },
    edit_with_slot: struct { scope: []const u8, index: usize, cleared_index: ?usize = null, restored_index: ?usize = null },
    swap_adjacent: struct { scope: []const u8, index: usize },
    assign_slots: struct { scope: []const u8 },
    edit_profile: struct { index: usize },
    add_profile,
    /// Re-inserts a profile row (empty OR non-empty, including all owned items) at `index`.
    restore_profile: struct { index: usize },
    delete_profile: struct { index: usize },
    /// Inserts an item at `index` (or appends when `index == null`), optionally clearing a prior slot owner at `cleared_index`.
    insert_item: struct { scope: []const u8, index: ?usize = null, cleared_index: ?usize = null },
    delete_item: struct { scope: []const u8, index: usize, restore_slot_index: ?usize = null, restore_slot: u8 = 0 },
    move_item: struct { from_scope: []const u8, from_index: usize, to_scope: []const u8, to_index: ?usize = null },

    pub fn dupe(self: LibraryOp, allocator: Allocator) !LibraryOp {
        return switch (self) {
            .edit_text => |v| .{ .edit_text = .{ .scope = try allocator.dupe(u8, v.scope), .index = v.index } },
            .edit_with_slot => |v| .{ .edit_with_slot = .{
                .scope = try allocator.dupe(u8, v.scope),
                .index = v.index,
                .cleared_index = v.cleared_index,
                .restored_index = v.restored_index,
            } },
            .swap_adjacent => |v| .{ .swap_adjacent = .{ .scope = try allocator.dupe(u8, v.scope), .index = v.index } },
            .assign_slots => |v| .{ .assign_slots = .{ .scope = try allocator.dupe(u8, v.scope) } },
            .edit_profile, .add_profile, .restore_profile, .delete_profile => self,
            .insert_item => |v| .{ .insert_item = .{
                .scope = try allocator.dupe(u8, v.scope),
                .index = v.index,
                .cleared_index = v.cleared_index,
            } },
            .delete_item => |v| .{ .delete_item = .{
                .scope = try allocator.dupe(u8, v.scope),
                .index = v.index,
                .restore_slot_index = v.restore_slot_index,
                .restore_slot = v.restore_slot,
            } },
            .move_item => |v| .{ .move_item = .{
                .from_scope = try allocator.dupe(u8, v.from_scope),
                .from_index = v.from_index,
                .to_scope = try allocator.dupe(u8, v.to_scope),
                .to_index = v.to_index,
            } },
        };
    }
};
