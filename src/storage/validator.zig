//! Level 1 single-source structural and delta library validator shared by JSON2, DB5 read, and delta writes.
const std = @import("std");
const types = @import("types.zig");
const chunked_scope = @import("chunked_scope.zig");

const Item = types.Item;
const Profile = types.Profile;
const Preferences = types.Preferences;
const Data = types.Data;
const SlotDiffs = types.SlotDiffs;
const ScopeItems = chunked_scope.ScopeItems;
const ChunkedData = chunked_scope.ChunkedData;
const fastEql = types.fastEql;
const max_profiles = types.max_profiles;
const max_items = types.max_items;
const max_text_bytes = types.max_text_bytes;
const max_shortcut_slot = types.max_shortcut_slot;

pub const ErrorPolicy = enum {
    user_input,
    strict_db,
};

pub fn LibraryValidatorWith(comptime policy: ErrorPolicy) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        profiles: std.StringHashMapUnmanaged(usize) = .empty,
        channels: std.StringHashMapUnmanaged(void) = .empty,
        items: std.StringHashMapUnmanaged(void) = .empty,
        item_count: usize = 0,
        text_bytes: usize = 0,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.profiles.deinit(self.allocator);
            self.channels.deinit(self.allocator);
            self.items.deinit(self.allocator);
        }

        fn checkText(raw: []const u8, required: bool) !usize {
            return switch (policy) {
                .user_input => types.textBytes(raw, required),
                .strict_db => types.textBytesStrictDb(raw, required),
            };
        }

        fn checkId(raw: []const u8, empty_err: anyerror) !void {
            switch (policy) {
                .user_input => {
                    if (!types.validIdentity(raw)) return empty_err;
                },
                .strict_db => {
                    if (raw.len == 0) return empty_err;
                    if (!types.validIdentity(raw)) return error.InvalidDatabase;
                },
            }
        }

        fn validateProfilePreInsert(self: *const Self, profile_id: []const u8, name: []const u8, channel: []const u8) !usize {
            if (self.profiles.count() >= max_profiles) return error.TooManyProfiles;
            try checkId(profile_id, error.InvalidProfileId);
            if (types.isReservedScope(profile_id)) return error.InvalidProfileId;
            const add = (try checkText(name, true)) + (try checkText(channel, false));
            if (add > max_text_bytes - self.text_bytes) return error.TotalTextTooLong;
            if (self.profiles.contains(profile_id)) return error.InvalidProfileId;
            if (channel.len != 0 and self.channels.contains(channel)) return error.DuplicateChannel;
            return add;
        }

        pub fn addProfileIndexed(self: *Self, profile_id: []const u8, name: []const u8, channel: []const u8, index: usize) !void {
            const add = try self.validateProfilePreInsert(profile_id, name, channel);
            try self.profiles.ensureUnusedCapacity(self.allocator, 1);
            if (channel.len != 0) try self.channels.ensureUnusedCapacity(self.allocator, 1);
            self.profiles.putAssumeCapacity(profile_id, index);
            if (channel.len != 0) self.channels.putAssumeCapacity(channel, {});
            self.text_bytes += add;
        }

        pub fn addProfile(self: *Self, profile: Profile) !void {
            try self.addProfileIndexed(profile.id, profile.name, profile.channel, self.profiles.count());
        }

        /// Validates profile metadata BEFORE allocating strings into `owned`, preventing malformed
        /// profiles from allocating arena memory or parsing child items before rejection.
        pub fn addProfileToArena(
            self: *Self,
            owned: std.mem.Allocator,
            raw_id: []const u8,
            raw_name: []const u8,
            raw_channel: []const u8,
        ) !Profile {
            const add = try self.validateProfilePreInsert(raw_id, raw_name, raw_channel);
            try self.profiles.ensureUnusedCapacity(self.allocator, 1);
            if (raw_channel.len != 0) try self.channels.ensureUnusedCapacity(self.allocator, 1);
            const total = raw_id.len + raw_name.len + raw_channel.len;
            const buf = try owned.alloc(u8, total);
            @memcpy(buf[0..raw_id.len], raw_id);
            const name_off = raw_id.len;
            @memcpy(buf[name_off .. name_off + raw_name.len], raw_name);
            const ch_off = name_off + raw_name.len;
            @memcpy(buf[ch_off..], raw_channel);
            const id = buf[0..raw_id.len];
            const name = buf[name_off .. name_off + raw_name.len];
            const channel = buf[ch_off..];
            self.profiles.putAssumeCapacity(id, self.profiles.count());
            if (channel.len != 0) self.channels.putAssumeCapacity(channel, {});
            self.text_bytes += add;
            return .{ .id = id, .name = name, .channel = channel };
        }

        const CheckedItemMeta = struct {
            add: usize,
            next_slots: u3,
        };

        fn validateItemPreInsert(
            self: *const Self,
            id: []const u8,
            name: []const u8,
            body: []const u8,
            slot: u8,
            scope_slots: u3,
            check_duplicate_id: bool,
        ) !CheckedItemMeta {
            if (self.item_count >= max_items) return error.TooManyItems;
            try checkId(id, error.InvalidItemId);
            if (check_duplicate_id and self.items.contains(id)) return error.InvalidItemId;
            if (slot > max_shortcut_slot) return error.InvalidSlot;
            var next_slots = scope_slots;
            if (slot != 0) {
                const bit = @as(u3, 1) << @as(u2, @intCast(slot));
                if (next_slots & bit != 0) return error.DuplicateSlot;
                next_slots |= bit;
            }
            const add = (try checkText(name, true)) + (try checkText(body, true));
            if (add > max_text_bytes - self.text_bytes) return error.TotalTextTooLong;
            return .{ .add = add, .next_slots = next_slots };
        }

        pub fn addItemChecked(self: *Self, id: []const u8, name: []const u8, body: []const u8, slot: u8, scope_slots: *u3, check_duplicate_id: bool) !void {
            const meta = try self.validateItemPreInsert(id, name, body, slot, scope_slots.*, check_duplicate_id);
            if (check_duplicate_id) {
                try self.items.ensureUnusedCapacity(self.allocator, 1);
                self.items.putAssumeCapacity(id, {});
            }
            scope_slots.* = meta.next_slots;
            self.item_count += 1;
            self.text_bytes += meta.add;
        }

        pub fn addItem(self: *Self, item: Item, scope_slots: *u3) !void {
            try self.addItemChecked(item.id, item.name, item.text, item.slot, scope_slots, true);
        }

        /// Validates `raw` BEFORE allocating into `owned`, preventing malformed/oversized items
        /// from consuming arena memory before rejection while preserving exact error precedence.
        pub fn addItemToArenaChecked(self: *Self, owned: std.mem.Allocator, raw: Item, scope_slots: *u3, check_duplicate_id: bool) !Item {
            const meta = try self.validateItemPreInsert(raw.id, raw.name, raw.text, raw.slot, scope_slots.*, check_duplicate_id);
            if (check_duplicate_id) try self.items.ensureUnusedCapacity(self.allocator, 1);
            const copied = try types.copyItemContiguous(owned, raw);
            if (check_duplicate_id) self.items.putAssumeCapacity(copied.id, {});
            scope_slots.* = meta.next_slots;
            self.item_count += 1;
            self.text_bytes += meta.add;
            return copied;
        }

        pub fn addItemToArena(self: *Self, owned: std.mem.Allocator, raw: Item, scope_slots: *u3) !Item {
            return self.addItemToArenaChecked(owned, raw, scope_slots, true);
        }

        pub fn addScopeItems(self: *Self, scope_items: ScopeItems) !void {
            const scope_len = scope_items.len();
            if (scope_len > max_items - self.item_count) return error.TooManyItems;
            var slots: u3 = 0;
            var it = scope_items.chunks();
            while (it.next()) |chunk| {
                for (chunk) |item| try self.addItem(item, &slots);
            }
        }

        pub fn finishPreferences(self: *const Self, prefs: Preferences) !usize {
            _ = try types.validatePreferences(prefs);
            return self.finishActiveProfile(prefs);
        }

        pub fn finishActiveProfile(self: *const Self, prefs: Preferences) !usize {
            const active = prefs.input_profile_id;
            if (active.len != 0 and !self.profiles.contains(active)) return error.ProfileMissing;
            return self.text_bytes;
        }

        pub fn validateChunked(self: *Self, data: ChunkedData) !usize {
            _ = try types.validatePreferences(data.preferences);
            if (data.profiles.len > max_profiles) return error.TooManyProfiles;
            const total = data.totalItems();
            if (total > max_items) return error.TooManyItems;
            if (data.profiles.len > 0) try self.profiles.ensureTotalCapacity(self.allocator, @intCast(data.profiles.len));
            if (total > 0) try self.items.ensureTotalCapacity(self.allocator, @intCast(total));
            try self.addScopeItems(data.shared_items);
            for (data.profiles, 0..) |profile, i| {
                try self.addProfile(profile);
                try self.addScopeItems(data.profileItems(i));
            }
            return self.finishActiveProfile(data.preferences);
        }
    };
}

pub const LibraryValidator = LibraryValidatorWith(.user_input);

pub fn validate(allocator: std.mem.Allocator, data: Data) !void {
    _ = try validatedTextBytes(allocator, data);
}

pub fn validatedTextBytes(allocator: std.mem.Allocator, data: Data) !usize {
    return validatedTextBytesChunked(allocator, ChunkedData.fromData(data));
}

pub fn validatedTextBytesChunked(allocator: std.mem.Allocator, data: ChunkedData) !usize {
    var validator = LibraryValidator.init(allocator);
    defer validator.deinit();
    return validator.validateChunked(data);
}

pub fn validatedTextDelta(origin_bytes: usize, removed_bytes: usize, added_bytes: usize) !usize {
    if (removed_bytes > origin_bytes) return error.DatabaseChanged;
    const base = origin_bytes - removed_bytes;
    if (added_bytes > max_text_bytes - base) return error.TotalTextTooLong;
    return base + added_bytes;
}

pub fn validateNoDuplicateSlot(items: ScopeItems, skip_index: usize, slot: u8) !void {
    if (slot > max_shortcut_slot) return error.InvalidSlot;
    if (slot == 0) return;
    if (items.findOtherSlot(skip_index, slot) != null) return error.DuplicateSlot;
}

pub fn validateProfileDelta(
    before_profiles: []const Profile,
    after_profiles: []const Profile,
    before_data: ChunkedData,
    after_data: ChunkedData,
    edit_index: ?usize,
    origin_bytes: usize,
) !?usize {
    if (edit_index) |index| {
        if (before_profiles.len != after_profiles.len or index >= before_profiles.len) return null;
        const old = before_profiles[index];
        const row = after_profiles[index];
        if (!std.mem.eql(u8, old.id, row.id) or before_data.profileItems(index).len() != after_data.profileItems(index).len()) return null;
        const name_same = fastEql(old.name, row.name);
        const channel_same = fastEql(old.channel, row.channel);
        const removed_bytes = (if (name_same) 0 else try types.textBytes(old.name, true)) +
            (if (channel_same) 0 else try types.textBytes(old.channel, false));
        const added_bytes = (if (name_same) 0 else try types.textBytes(row.name, true)) +
            (if (channel_same) 0 else try types.textBytes(row.channel, false));
        const new_bytes = try validatedTextDelta(origin_bytes, removed_bytes, added_bytes);
        if (!channel_same and row.channel.len != 0) {
            for (after_profiles, 0..) |other, i| {
                if (i != index and std.mem.eql(u8, other.channel, row.channel)) return error.DuplicateChannel;
            }
        }
        return new_bytes;
    }
    if (after_profiles.len != before_profiles.len + 1) return null;
    if (after_profiles.len > max_profiles) return error.TooManyProfiles;
    const row = after_profiles[before_profiles.len];
    if (!types.validIdentity(row.id) or types.isReservedScope(row.id) or after_data.profileItems(before_profiles.len).len() != 0) return error.InvalidProfileId;
    const new_bytes = try validatedTextDelta(origin_bytes, 0, try types.profileTextBytes(row.name, row.channel));
    for (before_profiles) |other| {
        if (std.mem.eql(u8, other.id, row.id)) return error.InvalidProfileId;
        if (row.channel.len != 0 and std.mem.eql(u8, other.channel, row.channel)) return error.DuplicateChannel;
    }
    return new_bytes;
}

pub fn validateItemDelta(
    after: ChunkedData,
    items: ScopeItems,
    row: Item,
    skip_index: usize,
    origin_bytes: usize,
    removed_bytes: usize,
    check_total_count: bool,
) !usize {
    if (!types.validIdentity(row.id)) return error.InvalidItemId;
    if (row.slot > max_shortcut_slot) return error.InvalidSlot;
    try validateNoDuplicateSlot(items, skip_index, row.slot);
    if (check_total_count) {
        if (after.totalItems() > max_items) return error.TooManyItems;
    }
    return validatedTextDelta(origin_bytes, removed_bytes, try types.itemTextBytes(row.name, row.text));
}

pub fn validateItemEditDelta(
    items: ScopeItems,
    old: Item,
    row: Item,
    skip_index: usize,
    origin_bytes: usize,
    check_slot_duplicate: bool,
) !usize {
    if (!types.validIdentity(row.id)) return error.InvalidItemId;
    if (row.slot > max_shortcut_slot) return error.InvalidSlot;
    if (check_slot_duplicate) try validateNoDuplicateSlot(items, skip_index, row.slot);
    const name_same = fastEql(old.name, row.name);
    const text_same = fastEql(old.text, row.text);
    if (name_same and text_same) return origin_bytes;
    const removed_bytes = (if (name_same) 0 else try types.textBytes(old.name, true)) +
        (if (text_same) 0 else try types.textBytes(old.text, true));
    const added_bytes = (if (name_same) 0 else try types.textBytes(row.name, true)) +
        (if (text_same) 0 else try types.textBytes(row.text, true));
    return validatedTextDelta(origin_bytes, removed_bytes, added_bytes);
}

pub fn validateSlotDelta(previous: ScopeItems, updated: ScopeItems) !?SlotDiffs {
    if (previous.len() != updated.len()) return null;
    var out: SlotDiffs = .{};
    var slots: u3 = 0;
    var pit = previous.chunks();
    var uit = updated.chunks();
    var p_chunk: []const Item = &.{};
    var u_chunk: []const Item = &.{};
    var pi: usize = 0;
    var ui: usize = 0;
    var global_index: usize = 0;
    const fast_slots: ?[max_shortcut_slot]u32 = if (updated == .chunked and !updated.chunked.slot_ambiguous)
        updated.chunked.slot_indices
    else
        null;
    while (true) {
        if (pi == p_chunk.len) {
            p_chunk = pit.next() orelse break;
            pi = 0;
        }
        if (ui == u_chunk.len) {
            u_chunk = uit.next() orelse break;
            ui = 0;
        }
        if (p_chunk.ptr + pi == u_chunk.ptr + ui) {
            const span = @min(p_chunk.len - pi, u_chunk.len - ui);
            const span_end = global_index + span;
            if (fast_slots) |idx_pair| {
                for (idx_pair) |raw_idx| {
                    if (raw_idx == chunked_scope.ChunkedScope.no_slot_index) continue;
                    const idx: usize = @intCast(raw_idx);
                    if (idx >= global_index and idx < span_end) {
                        const row = p_chunk[pi + (idx - global_index)];
                        if (row.slot > max_shortcut_slot) return error.InvalidSlot;
                        if (row.slot != 0) {
                            const bit = @as(u3, 1) << @intCast(row.slot);
                            if ((slots & bit) != 0) return error.DuplicateSlot;
                            slots |= bit;
                        }
                    }
                }
            } else {
                for (p_chunk[pi .. pi + span]) |row| {
                    if (row.slot > max_shortcut_slot) return error.InvalidSlot;
                    if (row.slot != 0) {
                        const bit = @as(u3, 1) << @intCast(row.slot);
                        if ((slots & bit) != 0) return error.DuplicateSlot;
                        slots |= bit;
                    }
                }
            }
            global_index = span_end;
            pi += span;
            ui += span;
            continue;
        }
        const old = p_chunk[pi];
        const row = u_chunk[ui];
        pi += 1;
        ui += 1;
        global_index += 1;
        if (!fastEql(old.id, row.id) or !fastEql(old.name, row.name) or !fastEql(old.text, row.text))
            return null;
        if (row.slot > max_shortcut_slot) return error.InvalidSlot;
        if (row.slot != 0) {
            const bit = @as(u3, 1) << @intCast(row.slot);
            if ((slots & bit) != 0) return error.DuplicateSlot;
            slots |= bit;
        }
        if (old.slot == row.slot) continue;
        if (out.len == out.items.len) return null;
        out.items[out.len] = .{ .id = old.id, .old_slot = old.slot, .new_slot = row.slot };
        out.len += 1;
    }
    if (out.len == 0) return null;
    return out;
}
