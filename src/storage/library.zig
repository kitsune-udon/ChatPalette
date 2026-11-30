//! Level 3 library mutation history using RAII `DraftSession`, sealed `PreparedDelta`, and reversible `ops.LibraryOp`.
const std = @import("std");
const spec_constants = @import("spec_constants");
const types = @import("types.zig");
const ops = @import("ops.zig");
const chunked_scope = @import("chunked_scope.zig");
const snapshot_mod = @import("snapshot.zig");

const Allocator = std.mem.Allocator;
const Item = types.Item;
const Profile = types.Profile;
const Snapshot = snapshot_mod.Snapshot;
const DraftSession = Snapshot.DraftSession;
const ChunkedScope = chunked_scope.ChunkedScope;
const ScopeItems = chunked_scope.ScopeItems;
const equal = std.mem.eql;

pub const ItemValues = ops.ItemValues;
pub const ItemCommand = ops.ItemCommand;
pub const ProfileCommand = ops.ProfileCommand;
pub const UndoDescription = ops.UndoDescription;
pub const LibraryOp = ops.LibraryOp;

/// Sealed proof token that can only be constructed inside `library.zig`, guaranteeing that
/// `after` was derived from `before` strictly by applying `op`.
pub const PreparedDelta = struct {
    before: *const Snapshot,
    after: chunked_scope.ChunkedData,
    op: ?LibraryOp,
    seal: *const Seal,

    const Seal = opaque {};
    const seal_token: *const Seal = @ptrCast(&struct {
        var sentinel: u8 = 0;
    }.sentinel);
};

/// Minimal restore payload paired with a reversible `LibraryOp` for undo execution.
const UndoPayload = union(enum) {
    none,
    item: Item,
    edit_restore: struct {
        item: Item,
        restored_slot: u8 = 0,
    },
    move_restore_slot: u8,
    assign_ids: [2][]const u8,
    profile_id: []const u8,
    profile_meta: Profile,
    restore_profile: struct {
        profile: Profile,
        chunked_items: ?*const ChunkedScope = null,
        previous_input_profile_id: []const u8 = "",
        lease: ?Snapshot.LibraryLease = null,
    },
};

const Entry = struct {
    arena: std.heap.ArenaAllocator,
    op: LibraryOp,
    payload: UndoPayload,
    description: UndoDescription,

    fn deinit(self: *Entry) void {
        if (self.payload == .restore_profile) {
            if (self.payload.restore_profile.lease) |lease| lease.release();
        }
        self.arena.deinit();
    }
};

pub const History = struct {
    allocator: Allocator,
    entries: [spec_constants.undo_limit]Entry = undefined,
    start: usize = 0,
    length: usize = 0,
    revision: u64 = 0,

    pub fn init(allocator: Allocator) History {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *History) void {
        self.clear();
    }

    pub fn clear(self: *History) void {
        for (0..self.length) |i| self.entries[(self.start + i) % self.entries.len].deinit();
        self.start = 0;
        self.length = 0;
        self.revision +%= 1;
    }

    pub fn latest(self: *const History) ?UndoDescription {
        if (self.length == 0) return null;
        return self.entries[(self.start + self.length - 1) % self.entries.len].description;
    }

    const PendingUndo = struct {
        op: LibraryOp,
        payload: UndoPayload,
        description: UndoDescription,
    };

    fn prepareUndoEntry(self: *History, snapshot: *Snapshot, pending: PendingUndo) !Entry {
        var entry: Entry = .{
            .arena = std.heap.ArenaAllocator.init(self.allocator),
            .op = .add_profile,
            .payload = .none,
            .description = pending.description,
        };
        errdefer entry.deinit();
        const own = entry.arena.allocator();
        if (pending.description.target) |target| entry.description.target = try own.dupe(u8, target);
        entry.op = try pending.op.dupe(own);
        entry.payload = switch (pending.payload) {
            .none => .none,
            .item => |it| .{ .item = try ownedItem(own, it) },
            .edit_restore => |er| .{ .edit_restore = .{
                .item = try ownedItem(own, er.item),
                .restored_slot = er.restored_slot,
            } },
            .move_restore_slot => |slot| .{ .move_restore_slot = slot },
            .assign_ids => |ids| .{ .assign_ids = .{ try own.dupe(u8, ids[0]), try own.dupe(u8, ids[1]) } },
            .profile_id => |id| .{ .profile_id = try own.dupe(u8, id) },
            .profile_meta => |previous| .{ .profile_meta = try ownedProfileMeta(own, previous) },
            .restore_profile => |previous| blk: {
                const src_items: ScopeItems = if (previous.chunked_items) |c| .{ .chunked = c.* } else .{ .flat = previous.profile.items };
                const item_count = src_items.len();
                const small_copy_limit_bytes: usize = 64 * 1024;
                const copy_inline = item_count == 0 or (item_count <= ChunkedScope.chunk_size and inline_ok: {
                    var total_bytes: usize = previous.profile.id.len + previous.profile.name.len + previous.profile.channel.len;
                    var chunks = src_items.chunks();
                    while (chunks.next()) |chunk| {
                        for (chunk) |it| {
                            total_bytes +|= it.id.len +| it.name.len +| it.text.len;
                            if (total_bytes > small_copy_limit_bytes) break :inline_ok false;
                        }
                    }
                    break :inline_ok true;
                });
                if (copy_inline) {
                    var meta = try ownedProfileMeta(own, previous.profile);
                    if (item_count != 0) meta.items = try src_items.copyAllFlat(own);
                    break :blk .{ .restore_profile = .{
                        .profile = meta,
                        .chunked_items = null,
                        .previous_input_profile_id = try own.dupe(u8, previous.previous_input_profile_id),
                        .lease = null,
                    } };
                }
                const lease = try snapshot.retainLibrary();
                errdefer lease.release();
                break :blk .{ .restore_profile = .{
                    .profile = previous.profile,
                    .chunked_items = previous.chunked_items,
                    .previous_input_profile_id = try own.dupe(u8, previous.previous_input_profile_id),
                    .lease = lease,
                } };
            },
        };
        return entry;
    }

    fn commitPrepared(
        self: *History,
        store: anytype,
        session: *DraftSession,
        op: ?LibraryOp,
        pending_undo: ?PendingUndo,
    ) !void {
        // Only profile removal (or untyped fallback) can invalidate `input_profile_id`.
        if ((op == null or op.? == .delete_profile) and
            session.draft.data.preferences.input_profile_id.len != 0 and
            session.draft.data.findProfile(session.draft.data.preferences.input_profile_id) == null)
        {
            session.draft.data.preferences.input_profile_id = "";
        }

        var prepared_entry: ?Entry = if (pending_undo) |pending| try self.prepareUndoEntry(session.source, pending) else null;
        errdefer if (prepared_entry) |*entry| entry.deinit();

        const prepared: PreparedDelta = .{
            .before = session.source,
            .after = session.draft.chunkedData(),
            .op = op,
            .seal = PreparedDelta.seal_token,
        };
        const origin = try store.commitPreparedDelta(prepared);

        // Post-COMMIT phase: strictly infallible (zero allocations, zero errors).
        session.commitInfallible(origin);
        if (prepared_entry) |entry| {
            if (self.length == self.entries.len) {
                self.entries[self.start].deinit();
                self.entries[self.start] = entry;
                self.start = (self.start + 1) % self.entries.len;
            } else {
                self.entries[(self.start + self.length) % self.entries.len] = entry;
                self.length += 1;
            }
            self.revision +%= 1;
        }
        // Best-effort post-commit compaction: never fails an already-committed mutation or wastes work on lock/conflict.
        session.source.compactIfNeeded(self.allocator) catch {};
    }

    /// Returns the resulting item ID, owned by the published snapshot.
    pub fn item(self: *History, store: anytype, snapshot: *Snapshot, scope: []const u8, command: ItemCommand) !?[]const u8 {
        const src_target = try resolveScopeTarget(snapshot, scope);
        const src_scope = scopeItemsForTarget(snapshot, src_target);
        const id_before: []const u8 = switch (command) {
            .add => "",
            .edit => |change| change.id,
            .delete, .duplicate, .up, .down => |id| id,
            .move => |move| move.id,
        };
        const index = if (command == .add) src_scope.len() else src_scope.findId(id_before) orelse return error.ItemMissing;
        const old: ?Item = if (command == .add) null else src_scope.at(index);
        var dest_target: ?ScopeTarget = null;

        switch (command) {
            .add, .edit => {
                const values = if (command == .add) command.add else command.edit.values;
                if (values.slot > types.max_shortcut_slot) return error.InvalidSlot;
                const name = std.mem.trim(u8, values.name, " \t");
                if (old) |previous| {
                    if (equal(u8, previous.name, name) and equal(u8, previous.text, values.text) and previous.slot == values.slot)
                        return previous.id;
                }
            },
            .up, .down => {
                if ((command == .up and index == 0) or (command == .down and index + 1 == src_scope.len()))
                    return null;
            },
            .move => |move| {
                if (equal(u8, scope, move.destination)) return error.SameProfile;
                dest_target = try resolveScopeTarget(snapshot, move.destination);
            },
            .delete, .duplicate => {},
        }

        var session = try DraftSession.begin(self.allocator, snapshot);
        defer session.deinit();
        const owned = session.allocator();

        var selected_index: ?usize = index;
        var selected_target: ScopeTarget = src_target;
        var cleared_index: ?usize = null;
        var src_len_after: usize = src_scope.len();
        var dest_len_after: usize = 0;

        switch (command) {
            .add, .edit => {
                const values = if (command == .add) command.add else command.edit.values;
                const name = std.mem.trim(u8, values.name, " \t");
                const new_id = if (old) |previous| previous.id else try newId(owned);
                const owned_name = if (old != null and equal(u8, old.?.name, name)) old.?.name else try owned.dupe(u8, name);
                const owned_text = if (old != null and equal(u8, old.?.text, values.text)) old.?.text else try owned.dupe(u8, values.text);
                const updated: Item = .{ .id = new_id, .name = owned_name, .text = owned_text, .slot = values.slot };
                if (old != null) {
                    cleared_index = if (values.slot != 0) findOtherSlotInScope(src_scope, index, values.slot) else null;
                    try applyReplaceInScope(owned, snapshot, &session.draft, src_target, src_scope, index, updated, cleared_index);
                } else {
                    cleared_index = if (values.slot != 0) src_scope.findSlot(values.slot) else null;
                    try applyInsertInScope(owned, snapshot, &session.draft, src_target, src_scope, src_scope.len(), updated, cleared_index);
                    src_len_after = src_scope.len() + 1;
                }
            },
            .delete => {
                try applyRemoveInScope(owned, snapshot, &session.draft, src_target, src_scope, index, null, 0);
                src_len_after = src_scope.len() - 1;
                selected_index = if (src_len_after == 0) null else @min(index, src_len_after - 1);
            },
            .duplicate => {
                const new_id = try newId(owned);
                const original = old.?;
                const label = try std.fmt.allocPrint(owned, "{s}（コピー）", .{original.name});
                try applyInsertInScope(owned, snapshot, &session.draft, src_target, src_scope, index + 1, .{ .id = new_id, .name = label, .text = original.text }, null);
                src_len_after = src_scope.len() + 1;
                selected_index = index + 1;
            },
            .up, .down => {
                const low = if (command == .up) index - 1 else index;
                try applySwapInScope(owned, snapshot, &session.draft, src_target, src_scope, low);
                selected_index = if (command == .up) index - 1 else index + 1;
            },
            .move => {
                const target_scope = scopeItemsForTarget(&session.draft, dest_target.?);
                var moved = old.?;
                try applyRemoveInScope(owned, snapshot, &session.draft, src_target, src_scope, index, null, 0);
                src_len_after = src_scope.len() - 1;
                moved.slot = 0;
                try applyInsertInScope(owned, snapshot, &session.draft, dest_target.?, target_scope, target_scope.len(), moved, null);
                selected_target = dest_target.?;
                dest_len_after = target_scope.len() + 1;
                selected_index = dest_len_after - 1;
            },
        }

        var forward_op: LibraryOp = undefined;
        var undo_op: LibraryOp = undefined;
        var undo_payload: UndoPayload = .none;
        switch (command) {
            .edit => |edit_cmd| if (old.?.slot == edit_cmd.values.slot and cleared_index == null) {
                forward_op = .{ .edit_text = .{ .scope = scope, .index = index } };
                undo_op = .{ .edit_text = .{ .scope = scope, .index = index } };
                undo_payload = .{ .item = old.? };
            } else {
                forward_op = .{ .edit_with_slot = .{ .scope = scope, .index = index, .cleared_index = cleared_index } };
                undo_op = .{ .edit_with_slot = .{
                    .scope = scope,
                    .index = index,
                    .cleared_index = null,
                    .restored_index = cleared_index,
                } };
                undo_payload = .{ .edit_restore = .{
                    .item = old.?,
                    .restored_slot = if (cleared_index != null) edit_cmd.values.slot else 0,
                } };
            },
            .add => |add_values| {
                forward_op = .{ .insert_item = .{ .scope = scope, .index = null, .cleared_index = cleared_index } };
                undo_op = .{ .delete_item = .{
                    .scope = scope,
                    .index = index,
                    .restore_slot_index = cleared_index,
                    .restore_slot = if (cleared_index != null) add_values.slot else 0,
                } };
                undo_payload = .none;
            },
            .delete => {
                forward_op = .{ .delete_item = .{ .scope = scope, .index = index } };
                undo_op = .{ .insert_item = .{
                    .scope = scope,
                    .index = if (index == src_len_after) null else index,
                } };
                undo_payload = .{ .item = old.? };
            },
            .duplicate => {
                forward_op = .{ .insert_item = .{ .scope = scope, .index = index + 1 } };
                undo_op = .{ .delete_item = .{ .scope = scope, .index = index + 1 } };
                undo_payload = .none;
            },
            .up, .down => {
                const low = if (command == .up) index - 1 else index;
                forward_op = .{ .swap_adjacent = .{ .scope = scope, .index = low } };
                undo_op = .{ .swap_adjacent = .{ .scope = scope, .index = low } };
                undo_payload = .none;
            },
            .move => |move| {
                forward_op = .{ .move_item = .{ .from_scope = scope, .from_index = index, .to_scope = move.destination } };
                undo_op = .{ .move_item = .{
                    .from_scope = move.destination,
                    .from_index = dest_len_after - 1,
                    .to_scope = scope,
                    .to_index = index,
                } };
                undo_payload = .{ .move_restore_slot = old.?.slot };
            },
        }
        try self.commitPrepared(store, &session, forward_op, .{
            .op = undo_op,
            .payload = undo_payload,
            .description = .{
                .target = switch (src_target) {
                    .shared => null,
                    .profile => |idx| snapshot.data.profiles[idx].name,
                },
                .operation = .{ .item = std.meta.activeTag(command) },
            },
        });
        const idx = selected_index orelse return null;
        const published = scopeItemsForTarget(snapshot, selected_target);
        return published.at(idx).id;
    }

    pub fn profile(self: *History, store: anytype, snapshot: *Snapshot, command: ProfileCommand) !?[]const u8 {
        const view = snapshot.libraryView();
        const existing_index: ?usize = switch (command) {
            .add => null,
            .rename => |rename| view.findProfileIndex(rename.id) orelse return error.ProfileMissing,
            .bind => |bind| view.findProfileIndex(bind.id) orelse return error.ProfileMissing,
            .unbind, .delete => |target| view.findProfileIndex(target) orelse return error.ProfileMissing,
        };
        switch (command) {
            .rename => |rename| {
                const cur = snapshot.data.profiles[existing_index.?];
                if (equal(u8, cur.name, std.mem.trim(u8, rename.name, " \t"))) return cur.id;
            },
            .bind => |bind| {
                if (bind.channel.len == 0) return error.MissingChannel;
                const cur = snapshot.data.profiles[existing_index.?];
                if (equal(u8, cur.channel, bind.channel)) return cur.id;
            },
            .unbind => {
                const cur = snapshot.data.profiles[existing_index.?];
                if (cur.channel.len == 0) return cur.id;
            },
            .add, .delete => {},
        }

        var session = try DraftSession.begin(self.allocator, snapshot);
        defer session.deinit();
        const owned = session.allocator();

        const index = existing_index orelse snapshot.data.profiles.len;
        const id: []const u8 = switch (command) {
            .add => try newId(owned),
            .rename => |rename| rename.id,
            .bind => |bind| bind.id,
            .unbind, .delete => |target| target,
        };
        var undo_op: LibraryOp = undefined;
        var undo_payload: UndoPayload = .none;
        var target_name: []const u8 = undefined;

        switch (command) {
            .add => |add| {
                const trimmed = try owned.dupe(u8, std.mem.trim(u8, add.name, " \t"));
                try session.draft.appendProfile(owned, .{
                    .id = id,
                    .name = trimmed,
                    .channel = try owned.dupe(u8, add.channel),
                });
                undo_op = .{ .delete_profile = .{ .index = index } };
                undo_payload = .{ .profile_id = id };
                target_name = trimmed;
            },
            .delete => {
                const removed = try session.draft.removeProfileAt(owned, index);
                undo_op = .{ .restore_profile = .{ .index = index } };
                undo_payload = .{ .restore_profile = .{
                    .profile = removed.profile,
                    .chunked_items = removed.chunk,
                    .previous_input_profile_id = if (equal(u8, snapshot.data.preferences.input_profile_id, id)) id else "",
                } };
                target_name = removed.profile.name;
            },
            .rename, .bind, .unbind => {
                // Metadata-only edit: keep `session.draft.profile_chunks` shared without cloning.
                const profiles = try mutableDraftProfiles(owned, snapshot, &session.draft);
                const profile_value = &profiles[index];
                var before = profile_value.*;
                before.items = &.{};
                switch (command) {
                    .rename => |rename| profile_value.name = try owned.dupe(u8, std.mem.trim(u8, rename.name, " \t")),
                    .bind => |bind| profile_value.channel = try owned.dupe(u8, bind.channel),
                    .unbind => profile_value.channel = "",
                    else => unreachable,
                }
                undo_op = .{ .edit_profile = .{ .index = index } };
                undo_payload = .{ .profile_meta = before };
                target_name = profile_value.name;
            },
        }
        const forward_op: LibraryOp = switch (command) {
            .rename, .bind, .unbind => .{ .edit_profile = .{ .index = index } },
            .add => .add_profile,
            .delete => .{ .delete_profile = .{ .index = index } },
        };
        try self.commitPrepared(store, &session, forward_op, .{
            .op = undo_op,
            .payload = undo_payload,
            .description = .{
                .target = target_name,
                .operation = .{ .profile = std.meta.activeTag(command) },
            },
        });
        return if (command == .delete) null else snapshot.data.profiles[index].id;
    }

    pub fn assign(self: *History, store: anytype, snapshot: *Snapshot, scope: []const u8, first: []const u8, second: []const u8) !bool {
        if (first.len != 0 and equal(u8, first, second)) return error.DuplicateSlot;
        const src_target = try resolveScopeTarget(snapshot, scope);
        const src_scope = scopeItemsForTarget(snapshot, src_target);
        const scan = try resolveAssignmentIndices(src_scope, first, second);
        if (equal(u8, first, scan.before[0]) and equal(u8, second, scan.before[1])) return false;

        var session = try DraftSession.begin(self.allocator, snapshot);
        defer session.deinit();
        const owned = session.allocator();

        try applyAssignInScope(owned, snapshot, &session.draft, src_target, src_scope, scan.first_index, scan.second_index);
        try self.commitPrepared(store, &session, .{ .assign_slots = .{ .scope = scope } }, .{
            .op = .{ .assign_slots = .{ .scope = scope } },
            .payload = .{ .assign_ids = scan.before },
            .description = .{
                .target = switch (src_target) {
                    .shared => null,
                    .profile => |idx| snapshot.data.profiles[idx].name,
                },
                .operation = .assignment,
            },
        });
        return true;
    }

    pub fn undo(self: *History, store: anytype, snapshot: *Snapshot) !bool {
        if (self.length == 0) return false;
        const entry = &self.entries[(self.start + self.length - 1) % self.entries.len];

        var session = try DraftSession.begin(self.allocator, snapshot);
        defer session.deinit();
        const owned = session.allocator();

        var commit_op: LibraryOp = entry.op;
        switch (entry.op) {
            .edit_text => |edit| {
                const target = try resolveScopeTarget(&session.draft, edit.scope);
                const current = scopeItemsForTarget(&session.draft, target);
                if (edit.index >= current.len()) return error.ItemMissing;
                const old_copy = try ownedItem(owned, entry.payload.item);
                try applyReplaceInScope(owned, snapshot, &session.draft, target, current, edit.index, old_copy, null);
            },
            .edit_with_slot => |edit| {
                const target = try resolveScopeTarget(&session.draft, edit.scope);
                const current = scopeItemsForTarget(&session.draft, target);
                if (edit.index >= current.len()) return error.ItemMissing;
                const er = entry.payload.edit_restore;
                const old_copy = try ownedItem(owned, er.item);
                if (edit.restored_index) |ri| {
                    if (ri >= current.len() or ri == edit.index) return error.ItemMissing;
                    var restored = current.at(ri);
                    restored.slot = er.restored_slot;
                    try applyReplaceTwoInScope(owned, snapshot, &session.draft, target, current, edit.index, old_copy, ri, restored);
                } else {
                    try applyReplaceInScope(owned, snapshot, &session.draft, target, current, edit.index, old_copy, null);
                }
            },
            .insert_item => |ins| {
                const target = try resolveScopeTarget(&session.draft, ins.scope);
                const current = scopeItemsForTarget(&session.draft, target);
                const dest_index = ins.index orelse current.len();
                if (dest_index > current.len()) return error.ItemMissing;
                const old_copy = try ownedItem(owned, entry.payload.item);
                try applyInsertInScope(owned, snapshot, &session.draft, target, current, dest_index, old_copy, null);
            },
            .delete_item => |del| {
                const target = try resolveScopeTarget(&session.draft, del.scope);
                const current = scopeItemsForTarget(&session.draft, target);
                if (del.index >= current.len()) return error.ItemMissing;
                if (del.restore_slot_index) |ri| {
                    if (ri >= current.len() - 1) return error.ItemMissing;
                }
                try applyRemoveInScope(owned, snapshot, &session.draft, target, current, del.index, del.restore_slot_index, del.restore_slot);
            },
            .swap_adjacent => |swap| {
                const target = try resolveScopeTarget(&session.draft, swap.scope);
                const current = scopeItemsForTarget(&session.draft, target);
                if (swap.index + 1 >= current.len()) return error.ItemMissing;
                try applySwapInScope(owned, snapshot, &session.draft, target, current, swap.index);
            },
            .move_item => |move| {
                const from_target = try resolveScopeTarget(&session.draft, move.from_scope);
                const to_target = try resolveScopeTarget(&session.draft, move.to_scope);
                const from_scope = scopeItemsForTarget(&session.draft, from_target);
                const to_scope = scopeItemsForTarget(&session.draft, to_target);
                if (move.from_index >= from_scope.len()) return error.ItemMissing;
                const dest_idx = move.to_index orelse to_scope.len();
                if (dest_idx > to_scope.len()) return error.ItemMissing;
                var moved = from_scope.at(move.from_index);
                moved.slot = entry.payload.move_restore_slot;
                try applyRemoveInScope(owned, snapshot, &session.draft, from_target, from_scope, move.from_index, null, 0);
                try applyInsertInScope(owned, snapshot, &session.draft, to_target, to_scope, dest_idx, moved, null);
            },
            .assign_slots => |assign_op| {
                const target = try resolveScopeTarget(&session.draft, assign_op.scope);
                const src = scopeItemsForTarget(&session.draft, target);
                const ids = entry.payload.assign_ids;
                const scan = try resolveAssignmentIndices(src, ids[0], ids[1]);
                try applyAssignInScope(owned, snapshot, &session.draft, target, src, scan.first_index, scan.second_index);
            },
            .delete_profile => {
                const id = entry.payload.profile_id;
                const idx = session.draft.libraryView().findProfileIndex(id) orelse return error.ProfileMissing;
                _ = try session.draft.removeProfileAt(owned, idx);
                commit_op = .{ .delete_profile = .{ .index = idx } };
            },
            .restore_profile => |rest| {
                if (rest.index > session.draft.data.profiles.len) return error.ProfileMissing;
                const prior = entry.payload.restore_profile;
                var inserted = prior.profile;
                var restored_chunk: ?*const ChunkedScope = null;
                if (prior.lease == null) {
                    inserted = try ownedProfileMeta(owned, prior.profile);
                    if (prior.profile.items.len != 0) {
                        inserted.items = try (ScopeItems{ .flat = prior.profile.items }).copyAllFlat(owned);
                    }
                } else if (session.draft.sharesRetainedOwner(prior.lease.?.owner)) {
                    inserted = prior.profile;
                    restored_chunk = prior.chunked_items;
                } else {
                    const keep_chunked = prior.chunked_items != null and prior.chunked_items.?.chunks.len > 1;
                    if (keep_chunked) {
                        const boxed = try owned.create(ChunkedScope);
                        boxed.* = try prior.chunked_items.?.copyChunked(owned);
                        restored_chunk = boxed;
                        inserted = try ownedProfileMeta(owned, prior.profile);
                    } else {
                        const src_items: ScopeItems = if (prior.chunked_items) |c| .{ .chunked = c.* } else .{ .flat = prior.profile.items };
                        inserted = .{
                            .id = try owned.dupe(u8, prior.profile.id),
                            .name = try owned.dupe(u8, prior.profile.name),
                            .channel = try owned.dupe(u8, prior.profile.channel),
                            .items = try src_items.copyAllFlat(owned),
                        };
                    }
                }
                try session.draft.insertProfileAt(owned, rest.index, inserted, restored_chunk);
                if (prior.previous_input_profile_id.len != 0 and session.draft.data.preferences.input_profile_id.len == 0)
                    session.draft.data.preferences.input_profile_id = try owned.dupe(u8, prior.previous_input_profile_id);
            },
            .edit_profile => {
                const profile_value = entry.payload.profile_meta;
                const index = session.draft.libraryView().findProfileIndex(profile_value.id) orelse return error.ProfileMissing;
                const profiles = try mutableDraftProfiles(owned, snapshot, &session.draft);
                profiles[index].name = try owned.dupe(u8, profile_value.name);
                profiles[index].channel = try owned.dupe(u8, profile_value.channel);
                commit_op = .{ .edit_profile = .{ .index = index } };
            },
            .add_profile => unreachable,
        }
        try self.commitPrepared(store, &session, commit_op, null);
        entry.deinit();
        self.length -= 1;
        self.revision +%= 1;
        return true;
    }
};

const ScopeTarget = union(enum) {
    shared,
    profile: usize,
};

fn resolveScopeTarget(snap: *const Snapshot, scope: []const u8) !ScopeTarget {
    if (scope.len == 0) return .shared;
    const idx = snap.libraryView().findProfileIndex(scope) orelse return error.ProfileMissing;
    return .{ .profile = idx };
}

fn scopeItemsForTarget(snap: *const Snapshot, target: ScopeTarget) ScopeItems {
    return switch (target) {
        .shared => snap.sharedItems(),
        .profile => |idx| snap.profileItems(idx),
    };
}

fn findOtherSlotInScope(scope_items: ScopeItems, skip_index: usize, slot: u8) ?usize {
    return scope_items.findOtherSlot(skip_index, slot);
}

fn applyReplaceInScope(
    owned: Allocator,
    source: *const Snapshot,
    draft: *Snapshot,
    target: ScopeTarget,
    current: ScopeItems,
    index: usize,
    updated: Item,
    clear_other_idx: ?usize,
) !void {
    if (current == .flat and current.flat.len <= ChunkedScope.chunk_size) {
        const buf = try owned.dupe(Item, current.flat);
        buf[index] = updated;
        if (clear_other_idx) |oi| buf[oi].slot = 0;
        return setDraftScopeFlat(owned, source, draft, target, buf);
    }
    const base = try current.asChunked(owned);
    const next = if (clear_other_idx) |oi|
        try base.replaceAndClearOtherSlot(owned, index, updated, oi)
    else
        try base.replaceAt(owned, index, updated);
    try setDraftScopeTarget(owned, source, draft, target, next);
}

fn applyReplaceTwoInScope(
    owned: Allocator,
    source: *const Snapshot,
    draft: *Snapshot,
    target: ScopeTarget,
    current: ScopeItems,
    index_a: usize,
    updated_a: Item,
    index_b: usize,
    updated_b: Item,
) !void {
    if (current == .flat and current.flat.len <= ChunkedScope.chunk_size) {
        const buf = try owned.dupe(Item, current.flat);
        buf[index_a] = updated_a;
        buf[index_b] = updated_b;
        return setDraftScopeFlat(owned, source, draft, target, buf);
    }
    const base = try current.asChunked(owned);
    const next = try base.replaceTwoAt(owned, index_a, updated_a, index_b, updated_b);
    try setDraftScopeTarget(owned, source, draft, target, next);
}

fn applyInsertInScope(
    owned: Allocator,
    source: *const Snapshot,
    draft: *Snapshot,
    target: ScopeTarget,
    current: ScopeItems,
    index: usize,
    inserted: Item,
    clear_other_idx: ?usize,
) !void {
    if (current == .flat and current.flat.len <= ChunkedScope.chunk_size) {
        const buf = try owned.alloc(Item, current.flat.len + 1);
        @memcpy(buf[0..index], current.flat[0..index]);
        buf[index] = inserted;
        @memcpy(buf[index + 1 ..], current.flat[index..]);
        if (clear_other_idx) |oi| {
            const adj = if (oi >= index) oi + 1 else oi;
            buf[adj].slot = 0;
        }
        return setDraftScopeFlat(owned, source, draft, target, buf);
    }
    const base = try current.asChunked(owned);
    const next = try base.insertAndClearSlot(owned, index, inserted, clear_other_idx);
    try setDraftScopeTarget(owned, source, draft, target, next);
}

fn applyRemoveInScope(
    owned: Allocator,
    source: *const Snapshot,
    draft: *Snapshot,
    target: ScopeTarget,
    current: ScopeItems,
    index: usize,
    restore_slot_idx: ?usize,
    restore_slot: u8,
) !void {
    if (current == .flat and current.flat.len <= ChunkedScope.chunk_size) {
        if (current.flat.len == 1) {
            return setDraftScopeFlat(owned, source, draft, target, &.{});
        }
        const buf = try owned.alloc(Item, current.flat.len - 1);
        @memcpy(buf[0..index], current.flat[0..index]);
        @memcpy(buf[index..], current.flat[index + 1 ..]);
        if (restore_slot_idx) |ri| buf[ri].slot = restore_slot;
        return setDraftScopeFlat(owned, source, draft, target, buf);
    }
    const base = try current.asChunked(owned);
    const next = try base.removeAndRestoreSlot(owned, index, restore_slot_idx, restore_slot);
    try setDraftScopeTarget(owned, source, draft, target, next);
}

fn applySwapInScope(
    owned: Allocator,
    source: *const Snapshot,
    draft: *Snapshot,
    target: ScopeTarget,
    current: ScopeItems,
    low: usize,
) !void {
    if (current == .flat and current.flat.len <= ChunkedScope.chunk_size) {
        const buf = try owned.dupe(Item, current.flat);
        std.mem.swap(Item, &buf[low], &buf[low + 1]);
        return setDraftScopeFlat(owned, source, draft, target, buf);
    }
    var chunked = try current.asChunked(owned);
    chunked = try chunked.swapAdjacent(owned, low);
    try setDraftScopeTarget(owned, source, draft, target, chunked);
}

fn applyAssignInScope(
    owned: Allocator,
    source: *const Snapshot,
    draft: *Snapshot,
    target: ScopeTarget,
    current: ScopeItems,
    slot1: ?usize,
    slot2: ?usize,
) !void {
    if (current == .flat and current.flat.len <= ChunkedScope.chunk_size) {
        const buf = try owned.dupe(Item, current.flat);
        for (buf, 0..) |*it, i| {
            it.slot = if (slot1 != null and slot1.? == i) 1 else if (slot2 != null and slot2.? == i) 2 else 0;
        }
        return setDraftScopeFlat(owned, source, draft, target, buf);
    }
    const base = try current.asChunked(owned);
    const updated = try base.applySlotUpdates(owned, slot1, slot2);
    try setDraftScopeTarget(owned, source, draft, target, updated);
}

fn mutableDraftProfiles(owned: Allocator, source: *const Snapshot, draft: *Snapshot) ![]Profile {
    if (draft.data.profiles.ptr == source.data.profiles.ptr) {
        draft.data.profiles = try owned.dupe(Profile, source.data.profiles);
    }
    return @constCast(draft.data.profiles);
}

fn setDraftScopeFlat(owned: Allocator, source: *const Snapshot, draft: *Snapshot, target: ScopeTarget, flat: []const Item) !void {
    switch (target) {
        .shared => {
            draft.shared_chunks = null;
            draft.data.shared_items = flat;
        },
        .profile => |index| {
            const profiles = try mutableDraftProfiles(owned, source, draft);
            profiles[index].items = flat;
            if (draft.profile_chunks.len > index and draft.profile_chunks[index] != null) {
                const slots = if (draft.profile_chunks.ptr == source.profile_chunks.ptr)
                    try owned.dupe(?*const ChunkedScope, source.profile_chunks)
                else
                    @constCast(draft.profile_chunks);
                slots[index] = null;
                draft.profile_chunks = slots;
            }
        },
    }
}

fn setDraftScopeTarget(owned: Allocator, source: *const Snapshot, draft: *Snapshot, target: ScopeTarget, chunked: ChunkedScope) !void {
    if (chunked.chunks.len <= 1) {
        return setDraftScopeFlat(owned, source, draft, target, if (chunked.chunks.len == 1) chunked.chunks[0] else &.{});
    }
    const index = switch (target) {
        .shared => {
            draft.shared_chunks = chunked;
            draft.data.shared_items = &.{};
            return;
        },
        .profile => |idx| idx,
    };
    if (draft.data.profiles[index].items.len != 0) {
        const profiles = try mutableDraftProfiles(owned, source, draft);
        profiles[index].items = &.{};
    }
    const profile_len = draft.data.profiles.len;
    const slots: []?*const ChunkedScope = if (draft.profile_chunks.len == profile_len) blk: {
        if (draft.profile_chunks.ptr == source.profile_chunks.ptr) {
            break :blk try owned.dupe(?*const ChunkedScope, source.profile_chunks);
        }
        break :blk @constCast(draft.profile_chunks);
    } else blk: {
        const allocated = try owned.alloc(?*const ChunkedScope, profile_len);
        @memset(allocated, null);
        @memcpy(allocated[0..draft.profile_chunks.len], draft.profile_chunks);
        break :blk allocated;
    };
    const boxed = try owned.create(ChunkedScope);
    boxed.* = chunked;
    slots[index] = boxed;
    draft.profile_chunks = slots;
}

const AssignmentResolution = struct {
    before: [2][]const u8,
    first_index: ?usize,
    second_index: ?usize,
};

/// Resolves current slot holders in O(1) via `slot_indices` (when chunked) and locates up to 2 target IDs in at most one pass.
fn resolveAssignmentIndices(scope_items: ScopeItems, first: []const u8, second: []const u8) !AssignmentResolution {
    var before: [2][]const u8 = .{ "", "" };
    if (scope_items == .chunked and !scope_items.chunked.slot_ambiguous) {
        const c = scope_items.chunked;
        const s0 = c.slotIndex(0);
        const s1 = c.slotIndex(1);
        if (s0) |idx| before[0] = c.at(idx).id;
        if (s1) |idx| before[1] = c.at(idx).id;
        if (first.len == 0 and second.len == 0) {
            return .{ .before = before, .first_index = null, .second_index = null };
        }
        var first_index: ?usize = if (first.len == 0) null else if (s0) |idx|
            if (equal(u8, before[0], first)) idx else null
        else
            null;
        var second_index: ?usize = if (second.len == 0) null else if (s1) |idx|
            if (equal(u8, before[1], second)) idx else null
        else
            null;
        // Fast check against swapped slot holders before falling back to scanning chunks.
        if (first.len != 0 and first_index == null) {
            if (s1) |idx| if (equal(u8, before[1], first)) {
                first_index = idx;
            };
        }
        if (second.len != 0 and second_index == null) {
            if (s0) |idx| if (equal(u8, before[0], second)) {
                second_index = idx;
            };
        }
        const need_first = first.len != 0 and first_index == null;
        const need_second = second.len != 0 and second_index == null;
        if (need_first or need_second) {
            var base: usize = 0;
            for (c.chunks) |chunk| {
                for (chunk, base..) |candidate, idx| {
                    if (need_first and first_index == null and equal(u8, candidate.id, first)) first_index = idx;
                    if (need_second and second_index == null and equal(u8, candidate.id, second)) second_index = idx;
                    if ((!need_first or first_index != null) and (!need_second or second_index != null)) break;
                }
                if ((!need_first or first_index != null) and (!need_second or second_index != null)) break;
                base += chunk.len;
            }
        }
        if ((first.len != 0 and first_index == null) or (second.len != 0 and second_index == null))
            return error.ItemMissing;
        return .{ .before = before, .first_index = first_index, .second_index = second_index };
    }

    var first_index: ?usize = null;
    var second_index: ?usize = null;
    var base: usize = 0;
    var it = scope_items.chunks();
    while (it.next()) |chunk| {
        for (chunk, base..) |candidate, idx| {
            if (candidate.slot != 0 and candidate.slot <= types.max_shortcut_slot) before[candidate.slot - 1] = candidate.id;
            if (first.len != 0 and equal(u8, candidate.id, first)) first_index = idx;
            if (second.len != 0 and equal(u8, candidate.id, second)) second_index = idx;
        }
        base += chunk.len;
    }
    if ((first.len != 0 and first_index == null) or (second.len != 0 and second_index == null))
        return error.ItemMissing;
    return .{ .before = before, .first_index = first_index, .second_index = second_index };
}

fn ownedItem(allocator: Allocator, previous: Item) !Item {
    return types.copyItemContiguous(allocator, previous);
}

fn ownedProfileMeta(allocator: Allocator, previous: Profile) !Profile {
    return .{
        .id = try allocator.dupe(u8, previous.id),
        .name = try allocator.dupe(u8, previous.name),
        .channel = try allocator.dupe(u8, previous.channel),
        .items = &.{},
    };
}

fn newId(allocator: Allocator) ![]u8 {
    var nonce: [16]u8 = undefined;
    std.crypto.random.bytes(&nonce);
    nonce[6] = (nonce[6] & 0x0f) | 0x40;
    nonce[8] = (nonce[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(nonce, .upper);
    return std.fmt.allocPrint(allocator, "{{{s}-{s}-{s}-{s}-{s}}}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
}
