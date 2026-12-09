//! Single-JSON storage engine (`data/settings.json`): atomic streaming persistence, flat mutations, and import/export.
const std = @import("std");
const domain = @import("domain");
const types = @import("types.zig");
const validator = @import("validator.zig");
const codec = @import("codec.zig");

const Allocator = std.mem.Allocator;

pub const Action = types.Action;
pub const Item = types.Item;
pub const OwnedId = types.OwnedId;
pub const findItemId = types.findItemId;
pub const findItemSlot = types.findItemSlot;
pub const Profile = types.Profile;
pub const Preferences = types.Preferences;
pub const Registration = types.Registration;
pub const Data = types.Data;
pub const Snapshot = types.Snapshot;
pub const ItemCommand = types.ItemCommand;
pub const ProfileCommand = types.ProfileCommand;
pub const action_count = types.action_count;
pub const default_shortcut_keys = types.default_shortcut_keys;
pub const validatePreferences = types.validatePreferences;
pub const readJsonImport = codec.readFile;
pub const backupForReset = codec.backupForReset;

/// Validates `data` and streams JSON2 atomically to `path` under `FileLock` (for fixtures and test setup).
pub fn writeSeedFile(allocator: Allocator, path: []const u8, data: Data) !void {
    _ = try validator.validate(allocator, data);
    const lock = try codec.FileLock.acquire(allocator, path);
    defer lock.release();
    _ = try codec.writeAtomicJson(allocator, path, data, true);
}

pub const OpenedStore = struct {
    store: Store,
    snapshot: Snapshot,
};

pub const Store = struct {
    allocator: Allocator,
    path: []u8,
    usable: bool = true,
    next_version: u64 = 1,
    registration_revision: u64 = 0,
    last_disk: ?codec.DiskStamp = null,

    fn checkDiskUnchanged(self: *const Store) !void {
        const expected = self.last_disk orelse return;
        try codec.verifyFileStamp(self.path, expected);
    }

    fn writeJsonAndTrack(self: *Store, data: Data) !void {
        self.last_disk = try codec.writeAtomicJson(self.allocator, self.path, data, true);
    }

    /// Opens `path` under `FileLock` and returns BOTH the live `Store` and its initial `Snapshot`
    /// in a single disk read (or exclusive atomic creation when the settings file does not yet exist).
    pub fn openAndLoad(allocator: Allocator, path: []const u8) !OpenedStore {
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);

        var store: Store = .{
            .allocator = allocator,
            .path = owned_path,
        };

        const lock = try codec.FileLock.acquire(allocator, path);
        defer lock.release();

        var snap = blk: {
            if (codec.readFileWithHash(allocator, path)) |loaded| {
                store.last_disk = loaded.stamp;
                break :blk loaded.snapshot;
            } else |err| switch (err) {
                error.FileNotFound => {
                    if (codec.writeAtomicJson(allocator, path, .{}, false)) |written_stamp| {
                        store.last_disk = written_stamp;
                        break :blk try Snapshot.clone(allocator, .{});
                    } else |create_err| switch (create_err) {
                        error.PathAlreadyExists => {
                            const loaded = try codec.readFileWithHash(allocator, path);
                            store.last_disk = loaded.stamp;
                            break :blk loaded.snapshot;
                        },
                        else => return create_err,
                    }
                },
                else => return err,
            }
        };
        store.next_version += 1;
        snap.setUniformVersion(store.next_version);
        return .{ .store = store, .snapshot = snap };
    }

    pub fn close(self: *Store) void {
        if (!self.usable and self.path.len == 0) return;
        if (self.path.len != 0) self.allocator.free(self.path);
        self.path = &.{};
        self.usable = false;
    }

    pub fn isUsable(self: *const Store) bool {
        return self.usable;
    }

    pub fn savePreferencesForSnapshot(self: *Store, snapshot: *Snapshot, prefs: Preferences) !void {
        if (!self.usable) return error.StoreClosed;
        _ = try types.validatePreferences(prefs);
        if (prefs.input_profile_id.len != 0 and snapshot.data.findProfile(prefs.input_profile_id) == null) {
            return error.InvalidActiveProfile;
        }
        const lock = try self.acquireCheckedLock();
        defer lock.release();
        const next_version = self.next_version + 1;
        var next_snap = try snapshot.withMetadata(self.allocator, prefs, snapshot.data.registrations, next_version);
        errdefer next_snap.deinit();
        try self.writeAndSwapLocked(snapshot, &next_snap, next_version);
    }

    pub fn applyItem(self: *Store, snapshot: *Snapshot, scope_id: []const u8, cmd: ItemCommand) !OwnedId {
        if (!self.usable) return error.StoreClosed;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const tmp = scratch.allocator();

        const src_scope_idx: ?usize = if (scope_id.len == 0) null else snapshot.data.findProfileIndex(scope_id) orelse return error.ProfileMissing;
        const needs_profile_copy = src_scope_idx != null or (cmd == .move and cmd.move.destination.len != 0);
        const profiles_mut: ?[]Profile = if (needs_profile_copy) try tmp.dupe(Profile, snapshot.data.profiles) else null;
        var shared = snapshot.data.shared_items;
        const src_items: []const Item = if (src_scope_idx) |i| profiles_mut.?[i].items else shared;

        var selected_idx: ?usize = null;
        var next_budget = snapshot.budget;
        switch (cmd) {
            .add => |values| {
                if (snapshot.data.totalItems() >= types.max_items) return error.TooManyItems;
                if (!domain.reaction.validSlot(values.slot)) return error.InvalidSlot;
                const new_id = try generateId(tmp, snapshot.data, false);
                try next_budget.addValidated(new_id);
                try next_budget.addText(values.name, true);
                try next_budget.addText(values.text, true);
                var list = try copyWithClearedSlot(tmp, src_items, values.slot, null);
                try list.append(tmp, .{ .id = new_id, .name = values.name, .text = values.text, .slot = values.slot });
                setScopeItems(&shared, profiles_mut, src_scope_idx, list.items);
                selected_idx = list.items.len - 1;
            },
            .edit => |edit| {
                const idx = findItemId(src_items, edit.id) orelse return error.ItemMissing;
                if (!domain.reaction.validSlot(edit.values.slot)) return error.InvalidSlot;
                const orig = src_items[idx];
                try next_budget.replacePair(orig.name, orig.text, edit.values.name, edit.values.text);
                var list = try copyWithClearedSlot(tmp, src_items, edit.values.slot, idx);
                list.items[idx] = .{ .id = edit.id, .name = edit.values.name, .text = edit.values.text, .slot = edit.values.slot };
                setScopeItems(&shared, profiles_mut, src_scope_idx, list.items);
                selected_idx = idx;
            },
            .delete => |id| {
                const idx = findItemId(src_items, id) orelse return error.ItemMissing;
                const orig = src_items[idx];
                next_budget.removeValidated(orig.id);
                next_budget.removeValidated(orig.name);
                next_budget.removeValidated(orig.text);
                const list = try removeItemAt(tmp, src_items, idx);
                setScopeItems(&shared, profiles_mut, src_scope_idx, list);
                if (list.len != 0) selected_idx = @min(idx, list.len - 1);
            },
            .duplicate => |id| {
                if (snapshot.data.totalItems() >= types.max_items) return error.TooManyItems;
                const idx = findItemId(src_items, id) orelse return error.ItemMissing;
                const orig = src_items[idx];
                const new_id = try generateId(tmp, snapshot.data, false);
                try next_budget.addValidated(new_id);
                try next_budget.addValidated(orig.name);
                try next_budget.addValidated(orig.text);
                var list: std.ArrayList(Item) = .empty;
                try list.ensureTotalCapacity(tmp, src_items.len + 1);
                list.appendSliceAssumeCapacity(src_items[0 .. idx + 1]);
                list.appendAssumeCapacity(.{ .id = new_id, .name = orig.name, .text = orig.text, .slot = 0 });
                list.appendSliceAssumeCapacity(src_items[idx + 1 ..]);
                setScopeItems(&shared, profiles_mut, src_scope_idx, list.items);
                selected_idx = idx + 1;
            },
            .up, .down => |id| {
                const idx = findItemId(src_items, id) orelse return error.ItemMissing;
                const target_idx = if (cmd == .up) blk: {
                    if (idx == 0) return error.CannotMoveItem;
                    break :blk idx - 1;
                } else blk: {
                    if (idx + 1 >= src_items.len) return error.CannotMoveItem;
                    break :blk idx + 1;
                };
                const list = try tmp.dupe(Item, src_items);
                std.mem.swap(Item, &list[idx], &list[target_idx]);
                setScopeItems(&shared, profiles_mut, src_scope_idx, list);
                selected_idx = target_idx;
            },
            .move => |mv| {
                if (types.fastEql(scope_id, mv.destination)) return error.CannotMoveItem;
                const dst_scope_idx: ?usize = if (mv.destination.len == 0) null else snapshot.data.findProfileIndex(mv.destination) orelse return error.ProfileMissing;
                const idx = findItemId(src_items, mv.id) orelse return error.ItemMissing;
                var moved = src_items[idx];
                moved.slot = 0;

                const src_list = try removeItemAt(tmp, src_items, idx);
                setScopeItems(&shared, profiles_mut, src_scope_idx, src_list);

                const dst_items = if (dst_scope_idx) |i| profiles_mut.?[i].items else shared;
                var dst_list: std.ArrayList(Item) = .empty;
                try dst_list.ensureTotalCapacity(tmp, dst_items.len + 1);
                dst_list.appendSliceAssumeCapacity(dst_items);
                dst_list.appendAssumeCapacity(moved);
                setScopeItems(&shared, profiles_mut, dst_scope_idx, dst_list.items);

                if (src_list.len != 0) selected_idx = @min(idx, src_list.len - 1);
            },
        }

        const lock = try self.acquireCheckedLock();
        defer lock.release();
        const next_version = self.next_version + 1;
        const next_profiles = if (profiles_mut) |p| p else snapshot.data.profiles;
        var next_snap = try snapshot.withLibrary(self.allocator, next_profiles, shared, null, next_budget, next_version, false);
        errdefer next_snap.deinit();
        try self.writeAndSwapLocked(snapshot, &next_snap, next_version);
        const out_idx = selected_idx orelse return .{};
        const committed_items = if (src_scope_idx) |i| snapshot.data.profiles[i].items else snapshot.data.shared_items;
        return OwnedId.fromSlice(committed_items[out_idx].id);
    }

    pub fn assignSlots(self: *Store, snapshot: *Snapshot, scope_id: []const u8, slot1_id: ?[]const u8, slot2_id: ?[]const u8) !bool {
        if (!self.usable) return error.StoreClosed;
        if (slot1_id != null and slot2_id != null and types.fastEql(slot1_id.?, slot2_id.?)) return error.DuplicateSlot;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const tmp = scratch.allocator();

        const scope_idx: ?usize = if (scope_id.len == 0) null else snapshot.data.findProfileIndex(scope_id) orelse return error.ProfileMissing;
        const profiles_mut: ?[]Profile = if (scope_idx != null) try tmp.dupe(Profile, snapshot.data.profiles) else null;
        var shared = snapshot.data.shared_items;
        const src_items = if (scope_idx) |i| profiles_mut.?[i].items else shared;

        var found1 = slot1_id == null;
        var found2 = slot2_id == null;
        var changed = false;
        const list = try tmp.dupe(Item, src_items);
        for (list) |*item| {
            var next_slot: u8 = 0;
            if (slot1_id) |id1| if (types.fastEql(item.id, id1)) {
                next_slot = 1;
                found1 = true;
            };
            if (slot2_id) |id2| if (types.fastEql(item.id, id2)) {
                next_slot = 2;
                found2 = true;
            };
            if (item.slot != next_slot) {
                item.slot = next_slot;
                changed = true;
            }
        }
        if (!found1 or !found2) return error.ItemMissing;
        if (!changed) return false;

        setScopeItems(&shared, profiles_mut, scope_idx, list);
        const lock = try self.acquireCheckedLock();
        defer lock.release();
        const next_version = self.next_version + 1;
        var next_snap = try snapshot.withLibrary(
            self.allocator,
            if (profiles_mut) |p| p else snapshot.data.profiles,
            shared,
            null,
            snapshot.budget,
            next_version,
            false,
        );
        errdefer next_snap.deinit();
        try self.writeAndSwapLocked(snapshot, &next_snap, next_version);
        return true;
    }

    pub fn applyProfile(self: *Store, snapshot: *Snapshot, cmd: ProfileCommand) !OwnedId {
        if (!self.usable) return error.StoreClosed;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const tmp = scratch.allocator();

        var profiles: std.ArrayList(Profile) = .empty;
        try profiles.ensureTotalCapacity(tmp, snapshot.data.profiles.len + @as(usize, if (cmd == .add) 1 else 0));
        profiles.appendSliceAssumeCapacity(snapshot.data.profiles);
        var updated_prefs: ?Preferences = null;
        var result_idx: ?usize = null;
        var next_budget = snapshot.budget;

        switch (cmd) {
            .add => |add| {
                if (snapshot.data.profiles.len >= types.max_profiles) return error.TooManyProfiles;
                const new_id = try generateId(tmp, snapshot.data, true);
                try next_budget.addValidated(new_id);
                try next_budget.addText(add.name, true);
                try next_budget.addText(add.channel, false);
                try validateUniqueChannel(snapshot.data.profiles, add.channel, null);
                profiles.appendAssumeCapacity(.{ .id = new_id, .name = add.name, .channel = add.channel, .items = &.{} });
                result_idx = profiles.items.len - 1;
            },
            .rename => |rn| {
                const idx = snapshot.data.findProfileIndex(rn.id) orelse return error.ProfileMissing;
                try next_budget.replaceText(profiles.items[idx].name, rn.name, true);
                profiles.items[idx].name = rn.name;
                result_idx = idx;
            },
            .bind, .unbind => {
                const target_id = if (cmd == .bind) cmd.bind.id else cmd.unbind;
                const channel = if (cmd == .bind) cmd.bind.channel else "";
                const idx = snapshot.data.findProfileIndex(target_id) orelse return error.ProfileMissing;
                try next_budget.replaceText(profiles.items[idx].channel, channel, false);
                try validateUniqueChannel(snapshot.data.profiles, channel, idx);
                profiles.items[idx].channel = channel;
                result_idx = idx;
            },
            .delete => |id| {
                const idx = snapshot.data.findProfileIndex(id) orelse return error.ProfileMissing;
                const removed = profiles.orderedRemove(idx);
                next_budget.removeValidated(removed.id);
                next_budget.removeValidated(removed.name);
                next_budget.removeValidated(removed.channel);
                for (removed.items) |it| {
                    next_budget.removeValidated(it.id);
                    next_budget.removeValidated(it.name);
                    next_budget.removeValidated(it.text);
                }
                if (types.fastEql(snapshot.data.preferences.input_profile_id, id)) {
                    var prefs = snapshot.data.preferences;
                    prefs.input_profile_id = "";
                    updated_prefs = prefs;
                }
                result_idx = null;
            },
        }

        const lock = try self.acquireCheckedLock();
        defer lock.release();
        const next_version = self.next_version + 1;
        var next_snap = try snapshot.withLibrary(
            self.allocator,
            profiles.items,
            snapshot.data.shared_items,
            updated_prefs,
            next_budget,
            next_version,
            true,
        );
        errdefer next_snap.deinit();
        try self.writeAndSwapLocked(snapshot, &next_snap, next_version);
        return if (result_idx) |i| OwnedId.fromSlice(snapshot.data.profiles[i].id) else .{};
    }

    pub fn saveStructuredRegistration(self: *Store, snapshot: *Snapshot, parsed: Registration) !void {
        if (!self.usable) return error.StoreClosed;
        const parsed_size = try domain.reaction.validateRegistration(parsed);

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const tmp = scratch.allocator();

        var budget: domain.reaction.BudgetTracker = .{};
        defer budget.deinit(tmp);
        try budget.add(tmp, parsed.browser, parsed_size);

        var regs: std.ArrayList(Registration) = .empty;
        try regs.ensureTotalCapacity(tmp, snapshot.data.registrations.len + 1);
        var replaced = false;
        for (snapshot.data.registrations) |existing| {
            if (std.mem.eql(u8, existing.browser, parsed.browser)) {
                regs.appendAssumeCapacity(parsed);
                replaced = true;
            } else {
                try budget.add(tmp, existing.browser, domain.reaction.encodedRegistrationSize(existing));
                regs.appendAssumeCapacity(existing);
            }
        }
        if (!replaced) regs.appendAssumeCapacity(parsed);

        const lock = try self.acquireCheckedLock();
        defer lock.release();
        const next_version = self.next_version + 1;
        var next_snap = try snapshot.withMetadata(self.allocator, snapshot.data.preferences, regs.items, next_version);
        errdefer next_snap.deinit();
        try self.writeAndSwapLocked(snapshot, &next_snap, next_version);
        self.registration_revision +%= 1;
    }

    /// Exports the verified on-disk settings JSON as exact raw bytes without creating missing
    /// parent directories or lock files when the backing directory was externally removed.
    pub fn exportJson(self: *Store, dest_path: []const u8) !void {
        if (!self.usable) return error.StoreClosed;
        const lock = codec.FileLock.acquireExisting(self.allocator, self.path) catch |err| switch (err) {
            error.FileNotFound => return error.DatabaseChanged,
            else => return err,
        };
        defer lock.release();
        _ = try codec.copyFileAtomicExclusive(self.allocator, self.path, dest_path, self.last_disk);
    }

    pub fn replaceFromBackupImport(self: *Store, imported: *Snapshot, backup_path: []const u8) !Snapshot {
        if (!self.usable) return error.StoreClosed;
        var val_scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer val_scratch.deinit();
        const validated_budget = try validator.validate(val_scratch.allocator(), imported.data);

        const lock = try self.acquireExistingOrNewLock();
        defer lock.release();

        // Stream-copy existing settings to backup while verifying exact on-disk SHA-256 under the lock.
        _ = try codec.copyFileAtomicExclusive(self.allocator, self.path, backup_path, self.last_disk);
        errdefer codec.deleteFileBestEffort(self.allocator, backup_path);

        // Commit on disk BEFORE mutating `imported` so failure leaves caller's snapshot intact
        // and cleans up the orphaned backup.
        try self.writeJsonAndTrack(imported.data);
        const next_version = self.next_version + 1;
        self.next_version = next_version;
        imported.budget = validated_budget;
        imported.setUniformVersion(next_version);
        const out = imported.*;
        imported.* = .{};
        self.registration_revision +%= 1;
        return out;
    }

    fn acquireExistingOrNewLock(self: *const Store) !codec.FileLock {
        if (self.last_disk != null) {
            return codec.FileLock.acquireExisting(self.allocator, self.path) catch |err| switch (err) {
                error.FileNotFound => return error.DatabaseChanged,
                else => return err,
            };
        }
        return codec.FileLock.acquire(self.allocator, self.path);
    }

    fn acquireCheckedLock(self: *const Store) !codec.FileLock {
        const lock = try self.acquireExistingOrNewLock();
        errdefer lock.release();
        try self.checkDiskUnchanged();
        return lock;
    }

    fn writeAndSwapLocked(self: *Store, snapshot: *Snapshot, next_snap: *Snapshot, next_version: u64) !void {
        try self.writeJsonAndTrack(next_snap.data);
        self.next_version = next_version;
        var prev = snapshot.*;
        snapshot.* = next_snap.*;
        next_snap.* = .{};
        prev.deinit();
    }
};

fn validateUniqueChannel(profiles: []const Profile, channel: []const u8, skip_idx: ?usize) !void {
    if (channel.len == 0) return;
    if (!domain.youtube.isValidChannelKey(channel)) return error.InvalidChannel;
    for (profiles, 0..) |existing, j| {
        if (skip_idx != null and j == skip_idx.?) continue;
        if (types.fastEql(existing.channel, channel)) return error.DuplicateChannel;
    }
}

fn removeItemAt(allocator: Allocator, items: []const Item, idx: usize) ![]Item {
    const out = try allocator.alloc(Item, items.len - 1);
    @memcpy(out[0..idx], items[0..idx]);
    @memcpy(out[idx..], items[idx + 1 ..]);
    return out;
}

fn setScopeItems(shared: *[]const Item, profiles: ?[]Profile, scope_idx: ?usize, next_items: []const Item) void {
    if (scope_idx) |i| {
        profiles.?[i].items = next_items;
    } else {
        shared.* = next_items;
    }
}

fn copyWithClearedSlot(allocator: Allocator, items: []const Item, slot: u8, skip_idx: ?usize) !std.ArrayList(Item) {
    var out: std.ArrayList(Item) = .empty;
    try out.ensureTotalCapacity(allocator, items.len + 1);
    for (items, 0..) |item, i| {
        var copy = item;
        if (slot != 0 and (skip_idx == null or skip_idx.? != i) and copy.slot == slot) {
            copy.slot = 0;
        }
        out.appendAssumeCapacity(copy);
    }
    return out;
}

fn generateId(allocator: Allocator, data: Data, for_profile: bool) ![]const u8 {
    var random: [16]u8 = undefined;
    while (true) {
        std.crypto.random.bytes(&random);
        const encoded = std.fmt.bytesToHex(random, .lower);
        const exists = if (for_profile)
            data.findProfile(&encoded) != null
        else
            itemIdExists(data, &encoded);
        if (!exists) return allocator.dupe(u8, &encoded);
    }
}

fn itemIdExists(data: Data, id: []const u8) bool {
    if (findItemId(data.shared_items, id) != null) return true;
    for (data.profiles) |profile| {
        if (findItemId(profile.items, id) != null) return true;
    }
    return false;
}

test {
    _ = types;
    _ = validator;
    _ = codec;
    _ = @import("store_tests.zig");
}
