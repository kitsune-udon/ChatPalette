//! Level 3 atomic LibraryDelta SQL execution driven by `ops.LibraryOp` (zero dependency on `library.zig`).
const std = @import("std");
const types = @import("types.zig");
const ops = @import("ops.zig");
const chunked_scope = @import("chunked_scope.zig");
const validator = @import("validator.zig");
const sqlite = @import("sqlite.zig");
const queries = @import("queries.zig");

const fastEql = types.fastEql;
fn eql(comptime T: type, a: []const T, b: []const T) bool {
    return if (T == u8) types.fastEql(a, b) else (a.ptr == b.ptr and a.len == b.len) or std.mem.eql(T, a, b);
}
const ChunkedData = chunked_scope.ChunkedData;
const ScopeItems = chunked_scope.ScopeItems;
const scope_id = types.shared_id;
const max_shortcut_slot = types.max_shortcut_slot;

pub const Context = struct {
    allocator: std.mem.Allocator,
    db: *sqlite.Connection,
    non_library_writes: i64,
    use_savepoint: bool = true,
};

pub fn execute(
    ctx: Context,
    before: ChunkedData,
    after: ChunkedData,
    op: ops.LibraryOp,
    origin: types.LibraryOrigin,
) !?types.LibraryOrigin {
    if (after.preferences.input_profile_id.len != 0 and
        !fastEql(before.preferences.input_profile_id, after.preferences.input_profile_id) and
        (!types.validIdentity(after.preferences.input_profile_id) or types.isReservedScope(after.preferences.input_profile_id)))
        return error.InvalidProfileId;
    if (!types.preferencesMetaEql(before.preferences, after.preferences)) {
        _ = try types.validatePreferences(after.preferences);
    }

    return switch (op) {
        .add_profile => upsertProfile(ctx, before, after, null, origin),
        .edit_profile => |edit| upsertProfile(ctx, before, after, edit.index, origin),
        .restore_profile => |ins| restoreProfile(ctx, before, after, ins.index, origin),
        .delete_profile => |del| deleteProfile(ctx, before, after, del.index, origin),
        .edit_text, .edit_with_slot, .assign_slots, .insert_item, .move_item => upsertItemAndSlots(ctx, before, after, op, origin),
        .delete_item, .swap_adjacent => deleteOrReorderItems(ctx, before, after, op, origin),
    };
}

fn beginDirectMutation(ctx: Context) !void {
    if (ctx.use_savepoint) try ctx.db.runId(.tx_savepoint_direct, &.{});
}

fn finishDirectMutation(
    ctx: Context,
    origin: types.LibraryOrigin,
    expected_writes: i64,
    new_bytes: usize,
) !?types.LibraryOrigin {
    const revision: types.LibraryRevision = .{
        .data_version = origin.revision.data_version,
        .writes = (try ctx.db.totalChanges()) - ctx.non_library_writes,
        .schema = origin.revision.schema,
        .temp_schema = origin.revision.temp_schema,
    };
    const writes = revision.writes - origin.revision.writes;
    if (writes < expected_writes) return error.DatabaseChanged;
    if (writes != expected_writes) {
        // An auxiliary foreign key can change other rows. Preserve the
        // established writer for DB5 databases with those extensions.
        if (ctx.use_savepoint) {
            try ctx.db.runId(.tx_rollback_to_direct, &.{});
            try ctx.db.runId(.tx_release_direct, &.{});
        }
        return null;
    }
    if (ctx.use_savepoint) try ctx.db.runId(.tx_release_direct, &.{});
    return .{
        .connection = origin.connection,
        .revision = revision,
        .text_bytes = new_bytes,
        .prefs_generation = origin.prefs_generation,
    };
}

fn computeInsertRank(db: *sqlite.Connection, target_scope: []const u8, existing: ScopeItems, dest_index: usize) !?i64 {
    if (dest_index == existing.len()) {
        const max_pos = try db.scalarIntId(.delta_max_item_pos, &.{.{ .text = target_scope }});
        const rank = max_pos +| types.rank_step;
        return if (rank <= max_pos) null else rank;
    }
    const prev_pos: i64 = if (dest_index == 0) 0 else db.scalarIntId(
        .delta_item_pos,
        &.{ .{ .text = existing.at(dest_index - 1).id }, .{ .text = target_scope } },
    ) catch |err| if (err == error.InvalidDatabase) return error.DatabaseChanged else return err;
    const next_pos = db.scalarIntId(
        .delta_item_pos,
        &.{ .{ .text = existing.at(dest_index).id }, .{ .text = target_scope } },
    ) catch |err| if (err == error.InvalidDatabase) return error.DatabaseChanged else return err;
    if (prev_pos < 0 or next_pos <= prev_pos +| 1) return null;
    const rank = prev_pos + @divFloor(next_pos - prev_pos, 2);
    return if (rank <= prev_pos) null else rank;
}

/// Primitive 1: Insert or update a single profile row in `main.scopes`.
fn upsertProfile(ctx: Context, before: ChunkedData, after: ChunkedData, edit_index: ?usize, origin: types.LibraryOrigin) !?types.LibraryOrigin {
    if (!eql(u8, before.preferences.input_profile_id, after.preferences.input_profile_id)) return null;
    const new_bytes = (try validator.validateProfileDelta(before.profiles, after.profiles, before, after, edit_index, origin.text_bytes)) orelse return null;
    if (edit_index) |index| {
        const old = before.profiles[index];
        const row = after.profiles[index];
        try beginDirectMutation(ctx);
        try ctx.db.runId(.delta_update_scope, &.{
            .{ .text = row.name }, .{ .text = row.channel },
            .{ .text = old.id },   .{ .text = old.name },
            .{ .text = old.channel },
        });
        return finishDirectMutation(ctx, origin, 1, new_bytes);
    }
    const row = after.profiles[before.profiles.len];
    const next_pos: i64 = @intCast(after.profiles.len);
    try beginDirectMutation(ctx);
    try ctx.db.runId(.delta_insert_scope, &.{
        .{ .text = row.id },      .{ .text = row.name },
        .{ .text = row.channel }, .{ .int = next_pos },
    });
    return finishDirectMutation(ctx, origin, 1, new_bytes);
}

/// Primitive 2a: Re-insert a profile row AND all of its owned items at `index` (handles Undo of both empty and non-empty profile deletes).
fn restoreProfile(ctx: Context, before: ChunkedData, after: ChunkedData, index: usize, origin: types.LibraryOrigin) !?types.LibraryOrigin {
    if (after.profiles.len != before.profiles.len + 1 or index > before.profiles.len) return null;
    if (after.profiles.len > types.max_profiles) return error.TooManyProfiles;
    const row = after.profiles[index];
    if (!types.validIdentity(row.id) or types.isReservedScope(row.id)) return error.InvalidProfileId;
    const restore_active = before.preferences.input_profile_id.len == 0 and eql(u8, after.preferences.input_profile_id, row.id);
    if (!eql(u8, before.preferences.input_profile_id, after.preferences.input_profile_id) and !restore_active) return null;
    for (before.profiles) |other| {
        if (eql(u8, other.id, row.id)) return error.InvalidProfileId;
        if (row.channel.len != 0 and eql(u8, other.channel, row.channel)) return error.DuplicateChannel;
    }

    const restored_items = after.profileItems(index);
    if (after.totalItems() > types.max_items) return error.TooManyItems;
    var v = validator.LibraryValidator.init(ctx.allocator);
    defer v.deinit();
    v.text_bytes = origin.text_bytes;
    v.item_count = before.totalItems();
    try v.addProfile(row);
    try v.addScopeItems(restored_items);
    const new_bytes = v.text_bytes;

    const insert_pos: i64 = @intCast(index + 1);
    const trailing: i64 = @intCast(before.profiles.len - index);
    try beginDirectMutation(ctx);
    if (trailing > 0) {
        try ctx.db.runId(.delta_unshift_scopes, &.{.{ .int = insert_pos }});
    }
    try ctx.db.runId(.delta_insert_scope, &.{
        .{ .text = row.id },      .{ .text = row.name },
        .{ .text = row.channel }, .{ .int = insert_pos },
    });
    var rank: i64 = types.rank_step;
    if (restored_items.len() > 0) {
        var batch_vals: [queries.upsert_batch_size * 6]sqlite.Value = undefined;
        var batch_count: usize = 0;
        var batch_stmt: ?sqlite.Statement = null;
        defer if (batch_stmt) |*stmt| stmt.close();
        var single_stmt: ?sqlite.Statement = null;
        defer if (single_stmt) |*stmt| stmt.close();
        var it = restored_items.chunks();
        while (it.next()) |chunk| {
            for (chunk) |item| {
                const off = batch_count * 6;
                batch_vals[off + 0] = .{ .text = item.id };
                batch_vals[off + 1] = .{ .text = row.id };
                batch_vals[off + 2] = .{ .int = rank };
                batch_vals[off + 3] = .{ .text = item.name };
                batch_vals[off + 4] = .{ .text = item.text };
                batch_vals[off + 5] = .{ .int = item.slot };
                batch_count += 1;
                rank += types.rank_step;
                if (batch_count == queries.upsert_batch_size) {
                    if (batch_stmt == null) batch_stmt = try ctx.db.acquireById(.delta_insert_items_batch);
                    const prev_code = ctx.db.last_code;
                    batch_stmt.?.run(&batch_vals) catch |err| {
                        if (err == error.ConstraintViolation) {
                            ctx.db.last_code = prev_code;
                            return error.InvalidItemId;
                        }
                        return err;
                    };
                    batch_count = 0;
                }
            }
        }
        if (batch_count != 0) {
            single_stmt = try ctx.db.acquireById(.delta_insert_item);
            for (0..batch_count) |bi| {
                const off = bi * 6;
                const prev_code = ctx.db.last_code;
                single_stmt.?.run(batch_vals[off .. off + 6]) catch |err| {
                    if (err == error.ConstraintViolation) {
                        ctx.db.last_code = prev_code;
                        return error.InvalidItemId;
                    }
                    return err;
                };
            }
        }
    }
    if (restore_active) {
        try ctx.db.runId(.update_active_scope, &.{.{ .text = row.id }});
    }
    const item_writes: i64 = @intCast(restored_items.len());
    return finishDirectMutation(ctx, origin, trailing + 1 + item_writes + @as(i64, @intFromBool(restore_active)), new_bytes);
}

/// Primitive 2b: Delete a profile row (cascading owned items via ON DELETE CASCADE and clearing active_scope via ON DELETE SET NULL).
fn deleteProfile(ctx: Context, before: ChunkedData, after: ChunkedData, index: usize, origin: types.LibraryOrigin) !?types.LibraryOrigin {
    if (after.profiles.len + 1 != before.profiles.len or index >= before.profiles.len) return null;
    const old = before.profiles[index];
    const active_cleared = eql(u8, before.preferences.input_profile_id, old.id) and after.preferences.input_profile_id.len == 0;
    if (!eql(u8, before.preferences.input_profile_id, after.preferences.input_profile_id) and !active_cleared) return null;
    var removed_bytes = try types.profileTextBytes(old.name, old.channel);
    const owned_items = before.profileItems(index);
    const deleted_items: i64 = @intCast(owned_items.len());
    var it = owned_items.chunks();
    while (it.next()) |chunk| {
        for (chunk) |item| removed_bytes += try types.itemTextBytes(item.name, item.text);
    }
    const new_bytes = try validator.validatedTextDelta(origin.text_bytes, removed_bytes, 0);
    const trailing: i64 = @intCast(before.profiles.len - 1 - index);
    // `hasNormalizedScopesCached` guarantees `@shared` is at position 0 and profiles occupy contiguous `1..N`.
    const old_pos: i64 = @intCast(index + 1);
    try beginDirectMutation(ctx);
    try ctx.db.runId(.delta_delete_scope, &.{
        .{ .text = old.id }, .{ .text = old.name }, .{ .text = old.channel },
    });
    if (trailing > 0) {
        try ctx.db.runId(.delta_shift_scopes, &.{.{ .int = old_pos }});
    }
    return finishDirectMutation(ctx, origin, 1 + deleted_items + @as(i64, @intFromBool(active_cleared)) + trailing, new_bytes);
}

/// Primitive 3: Atomic item insert/update/move and shortcut slot reassignment in `main.items`.
fn upsertItemAndSlots(ctx: Context, before: ChunkedData, after: ChunkedData, op: ops.LibraryOp, origin: types.LibraryOrigin) !?types.LibraryOrigin {
    if (!eql(u8, before.preferences.input_profile_id, after.preferences.input_profile_id)) return null;
    switch (op) {
        .edit_text, .edit_with_slot => {
            const scope = if (op == .edit_text) op.edit_text.scope else op.edit_with_slot.scope;
            const index = if (op == .edit_text) op.edit_text.index else op.edit_with_slot.index;
            const cleared_index: ?usize = if (op == .edit_with_slot) op.edit_with_slot.cleared_index else null;
            const restored_index: ?usize = if (op == .edit_with_slot) op.edit_with_slot.restored_index else null;
            if (cleared_index != null and restored_index != null) return null;
            const previous = try before.itemsFor(scope);
            const updated = try after.itemsFor(scope);
            if (previous.len() != updated.len() or index >= previous.len()) return null;
            const old = previous.at(index);
            const row = updated.at(index);
            if (!eql(u8, old.id, row.id)) return null;
            if (op == .edit_text and old.slot != row.slot) return null;
            const new_bytes = try validator.validateItemEditDelta(
                updated,
                old,
                row,
                index,
                origin.text_bytes,
                old.slot != row.slot and row.slot != 0,
            );
            const target_scope = if (scope.len == 0) scope_id else scope;
            var expected_writes: i64 = 1;
            if (cleared_index) |ci| {
                if (row.slot == 0 or ci >= previous.len() or ci == index) return null;
                const prev_ci = previous.at(ci);
                const upd_ci = updated.at(ci);
                if (!eql(u8, prev_ci.id, upd_ci.id) or !eql(u8, prev_ci.name, upd_ci.name) or !eql(u8, prev_ci.text, upd_ci.text) or
                    prev_ci.slot != row.slot or upd_ci.slot != 0)
                    return null;
                expected_writes = 2;
            }
            if (restored_index) |ri| {
                if (ri >= previous.len() or ri == index) return null;
                const prev_ri = previous.at(ri);
                const upd_ri = updated.at(ri);
                if (!eql(u8, prev_ri.id, upd_ri.id) or !eql(u8, prev_ri.name, upd_ri.name) or !eql(u8, prev_ri.text, upd_ri.text) or
                    prev_ri.slot != 0 or upd_ri.slot == 0 or upd_ri.slot > max_shortcut_slot)
                    return null;
                try validator.validateNoDuplicateSlot(updated, ri, upd_ri.slot);
                expected_writes = 2;
            }
            try beginDirectMutation(ctx);
            if (cleared_index) |ci| {
                const prev_ci = previous.at(ci);
                try ctx.db.runId(.delta_clear_item_slot, &.{
                    .{ .text = prev_ci.id }, .{ .text = target_scope }, .{ .int = prev_ci.slot },
                });
            }
            try ctx.db.runId(.delta_update_item, &.{
                .{ .text = row.name }, .{ .text = row.text }, .{ .int = row.slot },
                .{ .text = old.id },   .{ .text = target_scope },
                .{ .text = old.name }, .{ .text = old.text },
                .{ .int = old.slot },
            });
            if (restored_index) |ri| {
                const upd_ri = updated.at(ri);
                try ctx.db.runId(.delta_set_item_slot, &.{
                    .{ .int = upd_ri.slot }, .{ .text = upd_ri.id }, .{ .text = target_scope },
                });
            }
            return finishDirectMutation(ctx, origin, expected_writes, new_bytes);
        },
        .assign_slots => |assign| {
            const previous = try before.itemsFor(assign.scope);
            const updated = try after.itemsFor(assign.scope);
            const diffs = (try validator.validateSlotDelta(previous, updated)) orelse return null;
            const target_scope = if (assign.scope.len == 0) scope_id else assign.scope;
            var expected_writes: i64 = 0;
            try beginDirectMutation(ctx);
            for (diffs.slice()) |diff| {
                if (diff.old_slot != 0) {
                    try ctx.db.runId(.delta_clear_item_slot, &.{
                        .{ .text = diff.id }, .{ .text = target_scope }, .{ .int = diff.old_slot },
                    });
                    expected_writes += 1;
                }
            }
            for (diffs.slice()) |diff| {
                if (diff.new_slot != 0) {
                    try ctx.db.runId(.delta_set_item_slot, &.{
                        .{ .int = diff.new_slot }, .{ .text = diff.id }, .{ .text = target_scope },
                    });
                    expected_writes += 1;
                }
            }
            return finishDirectMutation(ctx, origin, expected_writes, origin.text_bytes);
        },
        .insert_item => |ins| {
            const scope = ins.scope;
            const cleared_index = ins.cleared_index;
            const previous = try before.itemsFor(scope);
            const updated = try after.itemsFor(scope);
            const index = ins.index orelse previous.len();
            if (updated.len() != previous.len() + 1 or index > previous.len()) return null;
            const row = updated.at(index);
            const new_bytes = try validator.validateItemDelta(after, updated, row, index, origin.text_bytes, 0, true);
            var expected_writes: i64 = 1;
            if (cleared_index) |ci| {
                if (row.slot == 0 or ci >= previous.len()) return null;
                const prev_ci = previous.at(ci);
                const upd_ci = updated.at(if (ci >= index) ci + 1 else ci);
                if (!eql(u8, prev_ci.id, upd_ci.id) or !eql(u8, prev_ci.name, upd_ci.name) or !eql(u8, prev_ci.text, upd_ci.text) or
                    prev_ci.slot != row.slot or upd_ci.slot != 0)
                    return null;
                expected_writes = 2;
            }
            const target_scope = if (scope.len == 0) scope_id else scope;
            const rank = (try computeInsertRank(ctx.db, target_scope, previous, index)) orelse return null;

            try beginDirectMutation(ctx);
            if (cleared_index) |ci| {
                const prev_ci = previous.at(ci);
                try ctx.db.runId(.delta_clear_item_slot, &.{
                    .{ .text = prev_ci.id }, .{ .text = target_scope }, .{ .int = prev_ci.slot },
                });
            }
            const prev_code = ctx.db.last_code;
            ctx.db.runId(.delta_insert_item, &.{
                .{ .text = row.id },   .{ .text = target_scope }, .{ .int = rank },
                .{ .text = row.name }, .{ .text = row.text },     .{ .int = row.slot },
            }) catch |err| {
                if (err == error.ConstraintViolation) {
                    ctx.db.last_code = prev_code;
                    return error.InvalidItemId;
                }
                return err;
            };
            return finishDirectMutation(ctx, origin, expected_writes, new_bytes);
        },
        .move_item => |move| {
            if (eql(u8, move.from_scope, move.to_scope)) return null;
            const before_from = try before.itemsFor(move.from_scope);
            const after_from = try after.itemsFor(move.from_scope);
            const before_to = try before.itemsFor(move.to_scope);
            const after_to = try after.itemsFor(move.to_scope);
            const dest_index = move.to_index orelse before_to.len();
            if (after_from.len() + 1 != before_from.len() or move.from_index >= before_from.len() or
                after_to.len() != before_to.len() + 1 or dest_index > before_to.len()) return null;
            const old = before_from.at(move.from_index);
            const moved = after_to.at(dest_index);
            if (!eql(u8, old.id, moved.id) or !eql(u8, old.name, moved.name) or !eql(u8, old.text, moved.text)) return null;
            try validator.validateNoDuplicateSlot(after_to, dest_index, moved.slot);
            const from_scope = if (move.from_scope.len == 0) scope_id else move.from_scope;
            const to_scope = if (move.to_scope.len == 0) scope_id else move.to_scope;
            const rank = (try computeInsertRank(ctx.db, to_scope, before_to, dest_index)) orelse return null;

            try beginDirectMutation(ctx);
            try ctx.db.runId(.delta_move_item, &.{
                .{ .text = to_scope },   .{ .int = rank },
                .{ .int = moved.slot },  .{ .text = old.id },
                .{ .text = from_scope }, .{ .text = old.name },
                .{ .text = old.text },   .{ .int = old.slot },
            });
            return finishDirectMutation(ctx, origin, 1, origin.text_bytes);
        },
        else => unreachable,
    }
}

/// Primitive 4: Delete an item or swap two adjacent item positions in `main.items`.
fn deleteOrReorderItems(ctx: Context, before: ChunkedData, after: ChunkedData, op: ops.LibraryOp, origin: types.LibraryOrigin) !?types.LibraryOrigin {
    if (!eql(u8, before.preferences.input_profile_id, after.preferences.input_profile_id)) return null;
    switch (op) {
        .delete_item => |del| {
            const previous = try before.itemsFor(del.scope);
            const updated = try after.itemsFor(del.scope);
            if (updated.len() + 1 != previous.len() or del.index >= previous.len()) return null;
            const old = previous.at(del.index);
            const new_bytes = try validator.validatedTextDelta(origin.text_bytes, try types.itemTextBytes(old.name, old.text), 0);
            const target_scope = if (del.scope.len == 0) scope_id else del.scope;
            var expected_writes: i64 = 1;
            if (del.restore_slot_index) |ri| {
                if (ri >= updated.len() or del.restore_slot == 0 or del.restore_slot > max_shortcut_slot) return null;
                const prev_ri = if (ri < del.index) ri else ri + 1;
                const prev_item = previous.at(prev_ri);
                const upd_item = updated.at(ri);
                if (!eql(u8, prev_item.id, upd_item.id) or !eql(u8, prev_item.name, upd_item.name) or !eql(u8, prev_item.text, upd_item.text) or
                    prev_item.slot != 0 or upd_item.slot != del.restore_slot)
                    return null;
                try validator.validateNoDuplicateSlot(updated, ri, del.restore_slot);
                expected_writes = 2;
            }

            try beginDirectMutation(ctx);
            try ctx.db.runId(.delta_delete_item, &.{
                .{ .text = old.id },   .{ .text = target_scope },
                .{ .text = old.name }, .{ .text = old.text },
                .{ .int = old.slot },
            });
            if (del.restore_slot_index) |ri| {
                try ctx.db.runId(.delta_set_item_slot, &.{
                    .{ .int = del.restore_slot }, .{ .text = updated.at(ri).id }, .{ .text = target_scope },
                });
            }
            return finishDirectMutation(ctx, origin, expected_writes, new_bytes);
        },
        .swap_adjacent => |swap| {
            const previous = try before.itemsFor(swap.scope);
            const updated = try after.itemsFor(swap.scope);
            if (previous.len() != updated.len() or swap.index + 1 >= previous.len()) return null;
            const first = previous.at(swap.index);
            const second = previous.at(swap.index + 1);
            const new_first = updated.at(swap.index);
            const new_second = updated.at(swap.index + 1);
            // Verify full item identity and fields (not just id) so mutated payloads cannot slip past direct swap.
            if (!eql(u8, new_first.id, second.id) or !eql(u8, new_first.name, second.name) or
                !eql(u8, new_first.text, second.text) or new_first.slot != second.slot or
                !eql(u8, new_second.id, first.id) or !eql(u8, new_second.name, first.name) or
                !eql(u8, new_second.text, first.text) or new_second.slot != first.slot)
                return null;
            const target_scope = if (swap.scope.len == 0) scope_id else swap.scope;
            const pos_a = ctx.db.scalarIntId(.delta_item_pos, &.{ .{ .text = first.id }, .{ .text = target_scope } }) catch |err|
                if (err == error.InvalidDatabase) return error.DatabaseChanged else return err;
            const pos_b = ctx.db.scalarIntId(.delta_item_pos, &.{ .{ .text = second.id }, .{ .text = target_scope } }) catch |err|
                if (err == error.InvalidDatabase) return error.DatabaseChanged else return err;
            if (pos_a <= 0 or pos_b <= pos_a) return null;

            try beginDirectMutation(ctx);
            try ctx.db.runId(.delta_swap_stage, &.{ .{ .text = first.id }, .{ .text = target_scope }, .{ .int = pos_a } });
            try ctx.db.runId(.delta_swap_move, &.{ .{ .int = pos_a }, .{ .text = second.id }, .{ .text = target_scope }, .{ .int = pos_b } });
            try ctx.db.runId(.delta_swap_finish, &.{ .{ .int = pos_b }, .{ .text = first.id }, .{ .text = target_scope } });
            return finishDirectMutation(ctx, origin, 3, origin.text_bytes);
        },
        else => unreachable,
    }
}
