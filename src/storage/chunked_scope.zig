//! Level 1 persistent chunked item scope and chunk-aware library views.
const std = @import("std");
const types = @import("types.zig");

const Item = types.Item;
const Profile = types.Profile;
const Preferences = types.Preferences;
const Registration = types.Registration;
const Data = types.Data;
const fastEql = types.fastEql;
const max_shortcut_slot = types.max_shortcut_slot;

/// Persistent chunked representation of an item scope (~256 items / ~14 KiB per leaf chunk).
/// Mutating one item copies only 1-2 leaf chunks plus the small chunk pointer slice,
/// cutting per-edit allocation on 10,000 items from ~1.12 MiB down to ~15 KiB.
pub const ChunkedScope = struct {
    pub const chunk_size: usize = 256;
    pub const min_chunk_size: usize = 128;
    pub const max_chunk_size: usize = 512;
    pub const no_slot_index: u32 = std.math.maxInt(u32);

    chunks: []const []const Item = &.{},
    offsets: []const usize = &.{},
    len: usize = 0,
    slot_indices: [max_shortcut_slot]u32 = @splat(no_slot_index),
    slot_ambiguous: bool = false,

    pub const Location = struct {
        chunk: usize,
        offset: usize,
    };

    const SlotMeta = struct {
        indices: [max_shortcut_slot]u32,
        ambiguous: bool,
    };

    pub fn slotIndex(self: ChunkedScope, slot_idx: usize) ?usize {
        const raw = self.slot_indices[slot_idx];
        return if (raw == no_slot_index) null else @intCast(raw);
    }

    fn encodeSlotIndex(idx: ?usize) u32 {
        return if (idx) |i| @intCast(i) else no_slot_index;
    }

    fn buildOffsets(allocator: std.mem.Allocator, chunks: []const []const Item) ![]const usize {
        if (chunks.len <= 4) return &.{};
        const out = try allocator.alloc(usize, chunks.len);
        var acc: usize = 0;
        for (chunks, out) |chunk, *dst| {
            dst.* = acc;
            acc += chunk.len;
        }
        return out;
    }

    fn noteSlot(indices: *[max_shortcut_slot]u32, ambiguous: *bool, idx: usize, slot: u8) void {
        if (slot == 0) return;
        if (slot > max_shortcut_slot) {
            ambiguous.* = true;
            return;
        }
        const s = slot - 1;
        if (indices[s] != no_slot_index) {
            ambiguous.* = true;
        } else {
            indices[s] = @intCast(idx);
        }
    }

    fn clearSlotIfOwner(indices: *[max_shortcut_slot]u32, old_slot: u8, owner_idx: usize) void {
        if (old_slot >= 1 and old_slot <= max_shortcut_slot and indices[old_slot - 1] == @as(u32, @intCast(owner_idx))) {
            indices[old_slot - 1] = no_slot_index;
        }
    }

    fn rescanSlotMeta(chunks: []const []const Item) SlotMeta {
        var indices: [max_shortcut_slot]u32 = @splat(no_slot_index);
        var ambiguous = false;
        var base: usize = 0;
        for (chunks) |chunk| {
            for (chunk, base..) |item, idx| {
                if (item.slot != 0) noteSlot(&indices, &ambiguous, idx, item.slot);
            }
            base += chunk.len;
        }
        return .{ .indices = indices, .ambiguous = ambiguous };
    }

    pub fn fromFlat(allocator: std.mem.Allocator, flat: []const Item) !ChunkedScope {
        if (flat.len == 0) return .{};
        const count = (flat.len + chunk_size - 1) / chunk_size;
        const out = try allocator.alloc([]const Item, count);
        const offsets_buf: ?[]usize = if (count > 4) try allocator.alloc(usize, count) else null;
        var slot_indices: [max_shortcut_slot]u32 = @splat(no_slot_index);
        var slot_ambiguous = false;
        var pos: usize = 0;
        for (out, 0..) |*slot, ci| {
            const end = @min(pos + chunk_size, flat.len);
            if (offsets_buf) |buf| buf[ci] = pos;
            slot.* = flat[pos..end];
            for (flat[pos..end], pos..) |item, idx| {
                if (item.slot != 0) noteSlot(&slot_indices, &slot_ambiguous, idx, item.slot);
            }
            pos = end;
        }
        return .{
            .chunks = out,
            .offsets = offsets_buf orelse &.{},
            .len = flat.len,
            .slot_indices = slot_indices,
            .slot_ambiguous = slot_ambiguous,
        };
    }

    pub fn locate(self: ChunkedScope, index: usize) Location {
        if (self.offsets.len == self.chunks.len and self.chunks.len > 4) {
            var lo: usize = 0;
            var hi: usize = self.chunks.len;
            while (lo + 1 < hi) {
                const mid = lo + (hi - lo) / 2;
                if (self.offsets[mid] <= index) {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
            return .{ .chunk = lo, .offset = index - self.offsets[lo] };
        }
        var remaining = index;
        for (self.chunks, 0..) |chunk, ci| {
            if (remaining < chunk.len) return .{ .chunk = ci, .offset = remaining };
            remaining -= chunk.len;
        }
        unreachable;
    }

    pub fn at(self: ChunkedScope, index: usize) Item {
        const loc = self.locate(index);
        return self.chunks[loc.chunk][loc.offset];
    }

    pub fn atPtr(self: ChunkedScope, index: usize) *const Item {
        const loc = self.locate(index);
        return &self.chunks[loc.chunk][loc.offset];
    }

    pub fn findId(self: ChunkedScope, id: []const u8) ?usize {
        var base: usize = 0;
        for (self.chunks) |chunk| {
            for (chunk, 0..) |item, i| {
                if (std.mem.eql(u8, item.id, id)) return base + i;
            }
            base += chunk.len;
        }
        return null;
    }

    pub fn eqlShallow(a: ChunkedScope, b: ChunkedScope) bool {
        if (a.len != b.len or a.chunks.len != b.chunks.len) return false;
        if (a.chunks.ptr == b.chunks.ptr) return true;
        for (a.chunks, b.chunks) |ac, bc| {
            if (ac.ptr != bc.ptr or ac.len != bc.len) return false;
        }
        return true;
    }

    pub fn findSlot(self: ChunkedScope, slot: u8) ?usize {
        if (slot == 0 or slot > max_shortcut_slot) return null;
        if (!self.slot_ambiguous) return self.slotIndex(slot - 1);
        var base: usize = 0;
        for (self.chunks) |chunk| {
            for (chunk, 0..) |item, i| {
                if (item.slot == slot) return base + i;
            }
            base += chunk.len;
        }
        return null;
    }

    pub fn findOtherSlot(self: ChunkedScope, skip_index: usize, slot: u8) ?usize {
        if (slot == 0 or slot > max_shortcut_slot) return null;
        if (!self.slot_ambiguous) {
            const idx = self.slotIndex(slot - 1) orelse return null;
            return if (idx == skip_index) null else idx;
        }
        var base: usize = 0;
        for (self.chunks) |chunk| {
            for (chunk, 0..) |item, i| {
                const idx = base + i;
                if (idx != skip_index and item.slot == slot) return idx;
            }
            base += chunk.len;
        }
        return null;
    }

    const IndexedUpdate = struct {
        index: usize,
        item: Item,
    };

    /// Shared mutation primitive replacing 1 or 2 items in place (cloning at most 2 leaf chunks)
    /// and updating or clearing `slot_ambiguous` consistently.
    fn replaceEntries(self: ChunkedScope, owned: std.mem.Allocator, first: IndexedUpdate, maybe_second: ?IndexedUpdate) !ChunkedScope {
        const loc_a = self.locate(first.index);
        const old_a_slot = self.chunks[loc_a.chunk][loc_a.offset].slot;
        const new_chunks = try owned.dupe([]const Item, self.chunks);
        var old_b_slot: u8 = 0;
        if (maybe_second) |second| {
            std.debug.assert(first.index != second.index);
            const loc_b = self.locate(second.index);
            old_b_slot = self.chunks[loc_b.chunk][loc_b.offset].slot;
            if (loc_a.chunk == loc_b.chunk) {
                const cloned = try owned.dupe(Item, self.chunks[loc_a.chunk]);
                cloned[loc_a.offset] = first.item;
                cloned[loc_b.offset] = second.item;
                new_chunks[loc_a.chunk] = cloned;
            } else {
                const cloned_a = try owned.dupe(Item, self.chunks[loc_a.chunk]);
                cloned_a[loc_a.offset] = first.item;
                const cloned_b = try owned.dupe(Item, self.chunks[loc_b.chunk]);
                cloned_b[loc_b.offset] = second.item;
                new_chunks[loc_a.chunk] = cloned_a;
                new_chunks[loc_b.chunk] = cloned_b;
            }
        } else {
            const cloned = try owned.dupe(Item, self.chunks[loc_a.chunk]);
            cloned[loc_a.offset] = first.item;
            new_chunks[loc_a.chunk] = cloned;
        }
        const meta: SlotMeta = if (self.slot_ambiguous) rescanSlotMeta(new_chunks) else blk: {
            var indices = self.slot_indices;
            var ambiguous = false;
            clearSlotIfOwner(&indices, old_a_slot, first.index);
            if (maybe_second) |second| clearSlotIfOwner(&indices, old_b_slot, second.index);
            if (first.item.slot != 0) noteSlot(&indices, &ambiguous, first.index, first.item.slot);
            if (maybe_second) |second| {
                if (second.item.slot != 0) noteSlot(&indices, &ambiguous, second.index, second.item.slot);
            }
            break :blk .{ .indices = indices, .ambiguous = ambiguous };
        };
        return .{
            .chunks = new_chunks,
            .offsets = self.offsets,
            .len = self.len,
            .slot_indices = meta.indices,
            .slot_ambiguous = meta.ambiguous,
        };
    }

    pub fn replaceAt(self: ChunkedScope, owned: std.mem.Allocator, index: usize, updated: Item) !ChunkedScope {
        return self.replaceEntries(owned, .{ .index = index, .item = updated }, null);
    }

    pub fn replaceAndClearOtherSlot(self: ChunkedScope, owned: std.mem.Allocator, index: usize, updated: Item, other_index: usize) !ChunkedScope {
        var cleared = self.at(other_index);
        cleared.slot = 0;
        return self.replaceEntries(owned, .{ .index = index, .item = updated }, .{ .index = other_index, .item = cleared });
    }

    pub fn replaceTwoAt(
        self: ChunkedScope,
        owned: std.mem.Allocator,
        index_a: usize,
        updated_a: Item,
        index_b: usize,
        updated_b: Item,
    ) !ChunkedScope {
        return self.replaceEntries(owned, .{ .index = index_a, .item = updated_a }, .{ .index = index_b, .item = updated_b });
    }

    pub fn updateSlotAt(self: ChunkedScope, owned: std.mem.Allocator, index: usize, slot: u8) !ChunkedScope {
        const loc = self.locate(index);
        if (self.chunks[loc.chunk][loc.offset].slot == slot) return self;
        var updated = self.chunks[loc.chunk][loc.offset];
        updated.slot = slot;
        return self.replaceAt(owned, index, updated);
    }

    /// Updates slot assignments cleanly: uses an O(1) bounded fast path when `!slot_ambiguous`,
    /// and a direct per-chunk scan (zero fixed-size target buffer) when `slot_ambiguous == true`.
    pub fn applySlotUpdates(self: ChunkedScope, owned: std.mem.Allocator, slot1: ?usize, slot2: ?usize) !ChunkedScope {
        const new_chunks = try owned.dupe([]const Item, self.chunks);
        if (!self.slot_ambiguous) {
            const max_targets = max_shortcut_slot * 2;
            var targets: [max_targets]struct { index: usize, slot: u8 } = undefined;
            var target_len: usize = 0;
            const addTarget = struct {
                fn call(list: *@TypeOf(targets), count: *usize, idx: usize, new_slot: u8) void {
                    for (list[0..count.*]) |*existing| {
                        if (existing.index == idx) {
                            existing.slot = new_slot;
                            return;
                        }
                    }
                    list[count.*] = .{ .index = idx, .slot = new_slot };
                    count.* += 1;
                }
            }.call;

            for (0..max_shortcut_slot) |s| {
                if (self.slotIndex(s)) |old_idx| addTarget(&targets, &target_len, old_idx, 0);
            }
            if (slot1) |idx| addTarget(&targets, &target_len, idx, 1);
            if (slot2) |idx| addTarget(&targets, &target_len, idx, 2);

            var cloned_chunks: [max_targets]struct { ci: usize, buf: []Item } = undefined;
            var cloned_len: usize = 0;
            for (targets[0..target_len]) |t| {
                const loc = self.locate(t.index);
                if (self.chunks[loc.chunk][loc.offset].slot == t.slot) continue;
                const buf: []Item = blk: {
                    for (cloned_chunks[0..cloned_len]) |c| {
                        if (c.ci == loc.chunk) break :blk c.buf;
                    }
                    const duped = try owned.dupe(Item, self.chunks[loc.chunk]);
                    new_chunks[loc.chunk] = duped;
                    cloned_chunks[cloned_len] = .{ .ci = loc.chunk, .buf = duped };
                    cloned_len += 1;
                    break :blk duped;
                };
                buf[loc.offset].slot = t.slot;
            }
        } else {
            var base: usize = 0;
            for (self.chunks, 0..) |chunk, ci| {
                var needs_clone = false;
                for (chunk, 0..) |item, i| {
                    const idx = base + i;
                    const desired: u8 = if (slot1 != null and slot1.? == idx) 1 else if (slot2 != null and slot2.? == idx) 2 else 0;
                    if (item.slot != desired) {
                        needs_clone = true;
                        break;
                    }
                }
                if (needs_clone) {
                    const duped = try owned.dupe(Item, chunk);
                    for (duped, 0..) |*item, i| {
                        const idx = base + i;
                        item.slot = if (slot1 != null and slot1.? == idx) 1 else if (slot2 != null and slot2.? == idx) 2 else 0;
                    }
                    new_chunks[ci] = duped;
                }
                base += chunk.len;
            }
        }
        return .{
            .chunks = new_chunks,
            .offsets = self.offsets,
            .len = self.len,
            .slot_indices = .{ encodeSlotIndex(slot1), encodeSlotIndex(slot2) },
            .slot_ambiguous = false,
        };
    }

    fn slotMetaAfterInsert(self: ChunkedScope, index: usize, slot: u8) SlotMeta {
        if (self.slot_ambiguous) return .{ .indices = self.slot_indices, .ambiguous = true };
        var indices = self.slot_indices;
        var ambiguous = false;
        const idx_u32: u32 = @intCast(index);
        for (&indices) |*entry| {
            if (entry.* != no_slot_index and entry.* >= idx_u32) entry.* += 1;
        }
        if (slot != 0) noteSlot(&indices, &ambiguous, index, slot);
        return .{ .indices = indices, .ambiguous = ambiguous };
    }

    fn slotMetaAfterRemove(self: ChunkedScope, index: usize, new_chunks: []const []const Item) SlotMeta {
        if (self.slot_ambiguous) return rescanSlotMeta(new_chunks);
        var indices = self.slot_indices;
        const idx_u32: u32 = @intCast(index);
        for (&indices) |*entry| {
            if (entry.* == no_slot_index) continue;
            if (entry.* == idx_u32) {
                entry.* = no_slot_index;
            } else if (entry.* > idx_u32) {
                entry.* -= 1;
            }
        }
        return .{ .indices = indices, .ambiguous = false };
    }

    pub fn insertAt(self: ChunkedScope, owned: std.mem.Allocator, index: usize, inserted: Item) !ChunkedScope {
        return self.insertAndClearSlot(owned, index, inserted, null);
    }

    /// Inserts `inserted` at `index` and optionally clears `clear_other_idx`'s slot to 0 (pre-insert index)
    /// in a single chunk allocation pass (avoiding dead intermediate chunks in persistent arenas).
    pub fn insertAndClearSlot(
        self: ChunkedScope,
        owned: std.mem.Allocator,
        index: usize,
        inserted: Item,
        clear_other_idx: ?usize,
    ) !ChunkedScope {
        if (self.chunks.len == 0) {
            const meta = self.slotMetaAfterInsert(index, inserted.slot);
            const single = try owned.alloc(Item, 1);
            single[0] = inserted;
            const out = try owned.alloc([]const Item, 1);
            out[0] = single;
            return .{ .chunks = out, .offsets = &.{}, .len = 1, .slot_indices = meta.indices, .slot_ambiguous = meta.ambiguous };
        }
        const loc: Location = if (index == self.len)
            .{ .chunk = self.chunks.len - 1, .offset = self.chunks[self.chunks.len - 1].len }
        else
            self.locate(index);
        const clear_loc: ?Location = if (clear_other_idx) |ci| blk: {
            const cl = self.locate(ci);
            break :blk if (self.chunks[cl.chunk][cl.offset].slot != 0) cl else null;
        } else null;
        const clear_same_chunk = clear_loc != null and clear_loc.?.chunk == loc.chunk;
        const src = self.chunks[loc.chunk];
        const next_len = src.len + 1;

        var new_chunks: [][]const Item = undefined;
        var offsets: []const usize = undefined;
        var split_extra: usize = 0;

        if (next_len <= max_chunk_size) {
            new_chunks = try owned.dupe([]const Item, self.chunks);
            const buf = try owned.alloc(Item, next_len);
            @memcpy(buf[0..loc.offset], src[0..loc.offset]);
            buf[loc.offset] = inserted;
            @memcpy(buf[loc.offset + 1 ..], src[loc.offset..]);
            if (clear_same_chunk) {
                const co = clear_loc.?.offset;
                buf[if (co >= loc.offset) co + 1 else co].slot = 0;
            }
            new_chunks[loc.chunk] = buf;
            offsets = if (loc.chunk == self.chunks.len - 1) self.offsets else try buildOffsets(owned, new_chunks);
        } else {
            split_extra = 1;
            const left_len = next_len / 2;
            const right_len = next_len - left_len;
            const left = try owned.alloc(Item, left_len);
            const right = try owned.alloc(Item, right_len);
            const clear_adj: ?usize = if (clear_same_chunk) blk: {
                const co = clear_loc.?.offset;
                break :blk if (co >= loc.offset) co + 1 else co;
            } else null;
            for (0..next_len) |i| {
                var value = if (i < loc.offset) src[i] else if (i == loc.offset) inserted else src[i - 1];
                if (clear_adj != null and i == clear_adj.?) value.slot = 0;
                if (i < left_len) left[i] = value else right[i - left_len] = value;
            }
            new_chunks = try owned.alloc([]const Item, self.chunks.len + 1);
            @memcpy(new_chunks[0..loc.chunk], self.chunks[0..loc.chunk]);
            new_chunks[loc.chunk] = left;
            new_chunks[loc.chunk + 1] = right;
            @memcpy(new_chunks[loc.chunk + 2 ..], self.chunks[loc.chunk + 1 ..]);
            offsets = try buildOffsets(owned, new_chunks);
        }

        if (clear_loc) |cl| {
            if (!clear_same_chunk) {
                const target_ci = if (cl.chunk > loc.chunk) cl.chunk + split_extra else cl.chunk;
                const duped = try owned.dupe(Item, new_chunks[target_ci]);
                duped[cl.offset].slot = 0;
                new_chunks[target_ci] = duped;
            }
        }

        const meta = if (clear_loc != null) blk: {
            if (self.slot_ambiguous) break :blk rescanSlotMeta(new_chunks);
            var indices = self.slot_indices;
            const ci = clear_other_idx.?;
            clearSlotIfOwner(&indices, self.chunks[clear_loc.?.chunk][clear_loc.?.offset].slot, ci);
            const idx_u32: u32 = @intCast(index);
            for (&indices) |*entry| {
                if (entry.* != no_slot_index and entry.* >= idx_u32) entry.* += 1;
            }
            var ambiguous = false;
            if (inserted.slot != 0) noteSlot(&indices, &ambiguous, index, inserted.slot);
            break :blk SlotMeta{ .indices = indices, .ambiguous = ambiguous };
        } else self.slotMetaAfterInsert(index, inserted.slot);

        return .{ .chunks = new_chunks, .offsets = offsets, .len = self.len + 1, .slot_indices = meta.indices, .slot_ambiguous = meta.ambiguous };
    }

    pub fn removeAt(self: ChunkedScope, owned: std.mem.Allocator, index: usize) !ChunkedScope {
        return self.removeAndRestoreSlot(owned, index, null, 0);
    }

    /// Removes the item at `index` and optionally restores `restore_slot_idx` (post-remove index)
    /// to `restore_slot` in a single chunk allocation pass.
    pub fn removeAndRestoreSlot(
        self: ChunkedScope,
        owned: std.mem.Allocator,
        index: usize,
        restore_slot_idx: ?usize,
        restore_slot: u8,
    ) !ChunkedScope {
        const loc = self.locate(index);
        const src = self.chunks[loc.chunk];
        var new_chunks: [][]const Item = undefined;
        var offsets: []const usize = undefined;
        var mutated_chunk: ?usize = null;
        if (src.len == 1) {
            if (self.chunks.len == 1) return .{};
            new_chunks = try owned.alloc([]const Item, self.chunks.len - 1);
            @memcpy(new_chunks[0..loc.chunk], self.chunks[0..loc.chunk]);
            @memcpy(new_chunks[loc.chunk..], self.chunks[loc.chunk + 1 ..]);
            offsets = try buildOffsets(owned, new_chunks);
        } else {
            const shrunk_len = src.len - 1;
            if (shrunk_len < min_chunk_size and self.chunks.len > 1 and loc.chunk > 0 and self.chunks[loc.chunk - 1].len + shrunk_len <= max_chunk_size) {
                const prev = self.chunks[loc.chunk - 1];
                const merged = try owned.alloc(Item, prev.len + shrunk_len);
                @memcpy(merged[0..prev.len], prev);
                @memcpy(merged[prev.len .. prev.len + loc.offset], src[0..loc.offset]);
                @memcpy(merged[prev.len + loc.offset ..], src[loc.offset + 1 ..]);
                new_chunks = try owned.alloc([]const Item, self.chunks.len - 1);
                @memcpy(new_chunks[0 .. loc.chunk - 1], self.chunks[0 .. loc.chunk - 1]);
                new_chunks[loc.chunk - 1] = merged;
                @memcpy(new_chunks[loc.chunk..], self.chunks[loc.chunk + 1 ..]);
                offsets = try buildOffsets(owned, new_chunks);
                mutated_chunk = loc.chunk - 1;
            } else if (shrunk_len < min_chunk_size and self.chunks.len > 1 and loc.chunk + 1 < self.chunks.len and shrunk_len + self.chunks[loc.chunk + 1].len <= max_chunk_size) {
                const next = self.chunks[loc.chunk + 1];
                const merged = try owned.alloc(Item, shrunk_len + next.len);
                @memcpy(merged[0..loc.offset], src[0..loc.offset]);
                @memcpy(merged[loc.offset..shrunk_len], src[loc.offset + 1 ..]);
                @memcpy(merged[shrunk_len..], next);
                new_chunks = try owned.alloc([]const Item, self.chunks.len - 1);
                @memcpy(new_chunks[0..loc.chunk], self.chunks[0..loc.chunk]);
                new_chunks[loc.chunk] = merged;
                @memcpy(new_chunks[loc.chunk + 1 ..], self.chunks[loc.chunk + 2 ..]);
                offsets = try buildOffsets(owned, new_chunks);
                mutated_chunk = loc.chunk;
            } else {
                new_chunks = try owned.dupe([]const Item, self.chunks);
                const buf = try owned.alloc(Item, shrunk_len);
                @memcpy(buf[0..loc.offset], src[0..loc.offset]);
                @memcpy(buf[loc.offset..], src[loc.offset + 1 ..]);
                new_chunks[loc.chunk] = buf;
                offsets = if (loc.chunk == self.chunks.len - 1) self.offsets else try buildOffsets(owned, new_chunks);
                mutated_chunk = loc.chunk;
            }
        }
        var result: ChunkedScope = .{
            .chunks = new_chunks,
            .offsets = offsets,
            .len = self.len - 1,
        };
        var restored_old_slot: u8 = 0;
        var slot_restored = false;
        if (restore_slot_idx) |ri| {
            const rloc = result.locate(ri);
            restored_old_slot = new_chunks[rloc.chunk][rloc.offset].slot;
            if (restored_old_slot != restore_slot) {
                if (mutated_chunk != null and mutated_chunk.? == rloc.chunk) {
                    @constCast(new_chunks[rloc.chunk])[rloc.offset].slot = restore_slot;
                } else {
                    const duped = try owned.dupe(Item, new_chunks[rloc.chunk]);
                    duped[rloc.offset].slot = restore_slot;
                    new_chunks[rloc.chunk] = duped;
                }
                slot_restored = true;
            }
        }
        // Compute slot metadata AFTER applying `restore_slot_idx` so `slot_ambiguous` scans `new_chunks` at most once.
        const meta = if (self.slot_ambiguous)
            rescanSlotMeta(new_chunks)
        else blk: {
            var m = self.slotMetaAfterRemove(index, new_chunks);
            if (slot_restored and !m.ambiguous) {
                const ri = restore_slot_idx.?;
                clearSlotIfOwner(&m.indices, restored_old_slot, ri);
                if (restore_slot != 0) noteSlot(&m.indices, &m.ambiguous, ri, restore_slot);
            }
            break :blk m;
        };
        result.slot_indices = meta.indices;
        result.slot_ambiguous = meta.ambiguous;
        return result;
    }

    pub fn swapAdjacent(self: ChunkedScope, owned: std.mem.Allocator, index: usize) !ChunkedScope {
        const first_item = self.at(index);
        const second_item = self.at(index + 1);
        return self.replaceEntries(owned, .{ .index = index, .item = second_item }, .{ .index = index + 1, .item = first_item });
    }

    pub fn copyChunked(self: ChunkedScope, allocator: std.mem.Allocator) !ChunkedScope {
        if (self.chunks.len == 0) return .{};
        const out_chunks = try allocator.alloc([]const Item, self.chunks.len);
        for (self.chunks, out_chunks) |chunk, *dst_chunk| {
            const cloned = try allocator.alloc(Item, chunk.len);
            for (chunk, cloned) |src, *dst| {
                dst.* = try types.copyItemContiguous(allocator, src);
            }
            dst_chunk.* = cloned;
        }
        return .{
            .chunks = out_chunks,
            .offsets = try buildOffsets(allocator, out_chunks),
            .len = self.len,
            .slot_indices = self.slot_indices,
            .slot_ambiguous = self.slot_ambiguous,
        };
    }

    pub fn copyAllFlat(self: ChunkedScope, allocator: std.mem.Allocator) ![]Item {
        const out = try allocator.alloc(Item, self.len);
        var pos: usize = 0;
        for (self.chunks) |chunk| {
            for (chunk) |src| {
                out[pos] = try types.copyItemContiguous(allocator, src);
                pos += 1;
            }
        }
        return out;
    }
};

/// Zero-allocation unified view over either a flat slice or a chunked scope.
pub const ScopeItems = union(enum) {
    flat: []const Item,
    chunked: ChunkedScope,

    pub const empty: ScopeItems = .{ .flat = &.{} };

    pub const ChunkIter = struct {
        scope: ScopeItems,
        chunk_idx: usize = 0,

        pub fn next(self: *ChunkIter) ?[]const Item {
            switch (self.scope) {
                .flat => |slice| {
                    if (self.chunk_idx != 0 or slice.len == 0) return null;
                    self.chunk_idx = 1;
                    return slice;
                },
                .chunked => |c| {
                    if (self.chunk_idx >= c.chunks.len) return null;
                    const out = c.chunks[self.chunk_idx];
                    self.chunk_idx += 1;
                    return out;
                },
            }
        }
    };

    pub fn chunks(self: ScopeItems) ChunkIter {
        return .{ .scope = self };
    }

    pub fn len(self: ScopeItems) usize {
        return switch (self) {
            .flat => |s| s.len,
            .chunked => |c| c.len,
        };
    }

    pub fn at(self: ScopeItems, index: usize) Item {
        return switch (self) {
            .flat => |s| s[index],
            .chunked => |c| c.at(index),
        };
    }

    pub fn atPtr(self: ScopeItems, index: usize) *const Item {
        return switch (self) {
            .flat => |s| &s[index],
            .chunked => |c| c.atPtr(index),
        };
    }

    pub fn findId(self: ScopeItems, id: []const u8) ?usize {
        switch (self) {
            .flat => |s| {
                for (s, 0..) |item, i| if (std.mem.eql(u8, item.id, id)) return i;
                return null;
            },
            .chunked => |c| return c.findId(id),
        }
    }

    pub fn findSlot(self: ScopeItems, slot: u8) ?usize {
        if (slot == 0 or slot > max_shortcut_slot) return null;
        return switch (self) {
            .chunked => |c| c.findSlot(slot),
            .flat => |s| blk: {
                for (s, 0..) |item, i| if (item.slot == slot) break :blk i;
                break :blk null;
            },
        };
    }

    pub fn findOtherSlot(self: ScopeItems, skip_index: usize, slot: u8) ?usize {
        if (slot == 0 or slot > max_shortcut_slot) return null;
        return switch (self) {
            .chunked => |c| c.findOtherSlot(skip_index, slot),
            .flat => |s| blk: {
                for (s, 0..) |item, i| if (i != skip_index and item.slot == slot) break :blk i;
                break :blk null;
            },
        };
    }

    pub fn eqlShallow(a: ScopeItems, b: ScopeItems) bool {
        return switch (a) {
            .flat => |af| switch (b) {
                .flat => |bf| af.ptr == bf.ptr and af.len == bf.len,
                .chunked => |bc| bc.chunks.len == 1 and bc.chunks[0].ptr == af.ptr and bc.chunks[0].len == af.len,
            },
            .chunked => |ac| switch (b) {
                .flat => |bf| ac.chunks.len == 1 and ac.chunks[0].ptr == bf.ptr and ac.chunks[0].len == bf.len,
                .chunked => |bc| ChunkedScope.eqlShallow(ac, bc),
            },
        };
    }

    pub fn eqlItems(a: ScopeItems, b: ScopeItems) bool {
        if (a.len() != b.len()) return false;
        if (eqlShallow(a, b)) return true;
        var ait = a.chunks();
        var bit = b.chunks();
        var a_chunk: []const Item = &.{};
        var b_chunk: []const Item = &.{};
        var ai: usize = 0;
        var bi: usize = 0;
        while (true) {
            if (ai == a_chunk.len) {
                a_chunk = ait.next() orelse return true;
                ai = 0;
            }
            if (bi == b_chunk.len) {
                b_chunk = bit.next() orelse return true;
                bi = 0;
            }
            if (a_chunk.ptr + ai == b_chunk.ptr + bi) {
                const span = @min(a_chunk.len - ai, b_chunk.len - bi);
                ai += span;
                bi += span;
                continue;
            }
            const x = a_chunk[ai];
            const y = b_chunk[bi];
            if (!fastEql(x.id, y.id) or !fastEql(x.name, y.name) or
                !fastEql(x.text, y.text) or x.slot != y.slot) return false;
            ai += 1;
            bi += 1;
        }
    }

    pub fn copyAllFlat(self: ScopeItems, allocator: std.mem.Allocator) ![]Item {
        return switch (self) {
            .flat => |s| types.copyItems(allocator, s),
            .chunked => |c| c.copyAllFlat(allocator),
        };
    }

    pub fn asChunked(self: ScopeItems, allocator: std.mem.Allocator) !ChunkedScope {
        return switch (self) {
            .flat => |s| ChunkedScope.fromFlat(allocator, s),
            .chunked => |c| c,
        };
    }
};

/// Unified read-only view of library profiles and scopes shared across `Snapshot`, `LibraryLease`, and `ChunkedData`.
pub const LibraryView = struct {
    profiles: []const Profile = &.{},
    shared_items: ScopeItems = .empty,
    profile_chunks: []const ?*const ChunkedScope = &.{},

    pub fn findProfileIndex(self: LibraryView, id: []const u8) ?usize {
        for (self.profiles, 0..) |profile, i| {
            if (std.mem.eql(u8, profile.id, id)) return i;
        }
        return null;
    }

    pub fn findProfile(self: LibraryView, id: []const u8) ?*const Profile {
        const i = self.findProfileIndex(id) orelse return null;
        return &self.profiles[i];
    }

    pub fn profileItems(self: LibraryView, index: usize) ScopeItems {
        if (index < self.profile_chunks.len) {
            if (self.profile_chunks[index]) |chunked| return .{ .chunked = chunked.* };
        }
        return .{ .flat = self.profiles[index].items };
    }

    pub fn itemsFor(self: LibraryView, scope_id: []const u8) !ScopeItems {
        if (scope_id.len == 0) return self.shared_items;
        const idx = self.findProfileIndex(scope_id) orelse return error.ProfileMissing;
        return self.profileItems(idx);
    }
};

/// Chunk-aware view of a library dataset used by delta/sync/validation without flat materialization.
pub const ChunkedData = struct {
    preferences: Preferences = .{},
    profiles: []const Profile = &.{},
    shared_items: ScopeItems = .empty,
    profile_chunks: []const ?*const ChunkedScope = &.{},
    registrations: []const Registration = &.{},

    pub fn fromData(data: Data) ChunkedData {
        return .{
            .preferences = data.preferences,
            .profiles = data.profiles,
            .shared_items = .{ .flat = data.shared_items },
            .profile_chunks = &.{},
            .registrations = data.registrations,
        };
    }

    pub fn libraryView(self: ChunkedData) LibraryView {
        return .{
            .profiles = self.profiles,
            .shared_items = self.shared_items,
            .profile_chunks = self.profile_chunks,
        };
    }

    pub fn findProfileIndex(self: ChunkedData, id: []const u8) ?usize {
        return self.libraryView().findProfileIndex(id);
    }

    pub fn profileItems(self: ChunkedData, index: usize) ScopeItems {
        return self.libraryView().profileItems(index);
    }

    pub fn itemsFor(self: ChunkedData, profile_id: []const u8) !ScopeItems {
        return self.libraryView().itemsFor(profile_id);
    }

    pub fn totalItems(self: ChunkedData) usize {
        var total = self.shared_items.len();
        for (0..self.profiles.len) |i| total += self.profileItems(i).len();
        return total;
    }

    pub fn eqlIgnoringRegistrationJson(a: ChunkedData, b: ChunkedData) bool {
        return types.preferencesMetaEql(a.preferences, b.preferences) and
            libraryEql(a, b) and
            types.registrationBrowsersEql(a.registrations, b.registrations);
    }

    pub fn libraryEql(a: ChunkedData, b: ChunkedData) bool {
        const stringEqual = std.mem.eql;
        if (!stringEqual(u8, a.preferences.input_profile_id, b.preferences.input_profile_id) or
            !ScopeItems.eqlItems(a.shared_items, b.shared_items) or a.profiles.len != b.profiles.len) return false;
        for (a.profiles, b.profiles, 0..) |left, right, i| {
            if (!stringEqual(u8, left.id, right.id) or !stringEqual(u8, left.name, right.name) or
                !stringEqual(u8, left.channel, right.channel) or !ScopeItems.eqlItems(a.profileItems(i), b.profileItems(i))) return false;
        }
        return true;
    }
};

test "ChunkedScope.applySlotUpdates handles ambiguous scopes with more than 4 non-zero slots safely" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const total: usize = 600;
    const flat = try alloc.alloc(Item, total);
    for (flat, 0..) |*item, i| {
        item.* = .{
            .id = try std.fmt.allocPrint(alloc, "amb-{d}", .{i}),
            .name = "n",
            .text = "t",
            // 6 items with non-zero slots across 3 chunks -> slot_ambiguous == true.
            .slot = if (i % 100 == 0) @as(u8, @intCast((i / 100) % 2 + 1)) else 0,
        };
    }
    const base = try ChunkedScope.fromFlat(alloc, flat);
    try std.testing.expect(base.slot_ambiguous);
    try std.testing.expectEqual(@as(usize, 0), base.offsets.len); // 3 chunks <= 4 skips offsets allocation.

    const updated = try base.applySlotUpdates(alloc, 10, 550);
    try std.testing.expect(!updated.slot_ambiguous);
    try std.testing.expectEqual(@as(?usize, 10), updated.findSlot(1));
    try std.testing.expectEqual(@as(?usize, 550), updated.findSlot(2));
    for (0..total) |i| {
        const expected: u8 = if (i == 10) 1 else if (i == 550) 2 else 0;
        try std.testing.expectEqual(expected, updated.at(i).slot);
    }
}
