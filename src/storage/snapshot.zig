//! Level 2 reference-counted Snapshot ownership, `StringBlob`, `LibraryLease`, `LibraryView`, and RAII `DraftSession`.
const std = @import("std");
const types = @import("types.zig");
const chunked_scope = @import("chunked_scope.zig");

const Item = types.Item;
const Profile = types.Profile;
const Preferences = types.Preferences;
const Registration = types.Registration;
const Data = types.Data;
const LibraryOrigin = types.LibraryOrigin;
const ChunkedScope = chunked_scope.ChunkedScope;
const ScopeItems = chunked_scope.ScopeItems;
const ChunkedData = chunked_scope.ChunkedData;

var next_snapshot_version = std.atomic.Value(u64).init(1);

pub const LibraryView = chunked_scope.LibraryView;

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    data: Data = .{},
    shared_chunks: ?ChunkedScope = null,
    profile_chunks: []const ?*const ChunkedScope = &.{},
    library_origin: ?LibraryOrigin = null,
    retained: ?*LibraryArena = null,
    prefs_blob: ?*StringBlob = null,
    version: u64 = 0,

    /// Reference-counted backing byte buffer for preference strings (`Snapshot.data.preferences` is the single truth).
    pub const StringBlob = struct {
        allocator: std.mem.Allocator,
        references: usize = 1,
        buf: []u8,

        pub fn createForPreferences(allocator: std.mem.Allocator, prefs: Preferences) !struct { blob: *StringBlob, owned_prefs: Preferences } {
            var total: usize = prefs.input_profile_id.len;
            for (prefs.shortcut_keys) |k| total += k.len;
            const buf = try allocator.alloc(u8, total);
            errdefer allocator.free(buf);
            const node = try allocator.create(StringBlob);
            var owned = prefs;
            var pos: usize = 0;
            @memcpy(buf[pos .. pos + prefs.input_profile_id.len], prefs.input_profile_id);
            owned.input_profile_id = buf[pos .. pos + prefs.input_profile_id.len];
            pos += prefs.input_profile_id.len;
            for (prefs.shortcut_keys, &owned.shortcut_keys) |src, *dst| {
                @memcpy(buf[pos .. pos + src.len], src);
                dst.* = buf[pos .. pos + src.len];
                pos += src.len;
            }
            node.* = .{
                .allocator = allocator,
                .references = 1,
                .buf = buf,
            };
            return .{ .blob = node, .owned_prefs = owned };
        }

        pub fn release(self: *StringBlob) void {
            self.references -= 1;
            if (self.references != 0) return;
            const alloc = self.allocator;
            alloc.free(self.buf);
            alloc.destroy(self);
        }
    };

    pub const LibraryArena = struct {
        pub const max_chain_depth = 128;
        const min_chain_bytes: usize = 2 * 1024 * 1024;

        arena: std.heap.ArenaAllocator,
        parent: ?*LibraryArena = null,
        depth: usize = 1,
        base_bytes: usize = 0,
        chain_bytes: usize = 0,
        references: usize = 1,

        fn maxChainBytes(self: *const LibraryArena) usize {
            return @max(min_chain_bytes, self.base_bytes *| 2);
        }

        fn release(self: *LibraryArena) void {
            var current: ?*LibraryArena = self;
            while (current) |node| {
                node.references -= 1;
                if (node.references != 0) return;
                const allocator = node.arena.child_allocator;
                const parent = node.parent;
                node.arena.deinit();
                allocator.destroy(node);
                current = parent;
            }
        }
    };

    pub const LibraryLease = struct {
        owner: *LibraryArena,
        version: u64,
        profiles: []const Profile,
        shared_items_view: ScopeItems,
        profile_chunks: []const ?*const ChunkedScope = &.{},

        pub fn view(self: LibraryLease) LibraryView {
            return .{
                .profiles = self.profiles,
                .shared_items = self.shared_items_view,
                .profile_chunks = self.profile_chunks,
            };
        }

        pub fn findProfile(self: LibraryLease, id: []const u8) ?*const Profile {
            return self.view().findProfile(id);
        }

        pub fn sharedItems(self: LibraryLease) ScopeItems {
            return self.shared_items_view;
        }

        pub fn itemsFor(self: LibraryLease, scope_id: []const u8) !ScopeItems {
            return self.view().itemsFor(scope_id);
        }

        pub fn matches(self: LibraryLease, snapshot: *const Snapshot) bool {
            return self.version == snapshot.version;
        }

        pub fn release(self: LibraryLease) void {
            self.owner.release();
        }
    };

    /// RAII guard for creating and rolling back a structurally-shared draft against `source`.
    pub const DraftSession = struct {
        source: *Snapshot,
        prior_retained: ?*LibraryArena,
        draft: Snapshot,
        committed: bool = false,

        pub fn begin(alloc: std.mem.Allocator, source: *Snapshot) !DraftSession {
            const prior_retained = source.retained;
            errdefer source.restoreSeal(prior_retained);
            const draft = try Snapshot.beginSharedDraft(alloc, source);
            return .{
                .source = source,
                .prior_retained = prior_retained,
                .draft = draft,
            };
        }

        pub fn allocator(self: *DraftSession) std.mem.Allocator {
            return self.draft.arena.allocator();
        }

        pub fn commitInfallible(self: *DraftSession, origin: ?LibraryOrigin) void {
            self.draft.library_origin = origin;
            self.source.deinit();
            self.source.* = self.draft;
            self.draft = undefined;
            self.committed = true;
        }

        pub fn deinit(self: *DraftSession) void {
            if (self.committed) return;
            self.draft.deinit();
            self.source.restoreSeal(self.prior_retained);
            self.committed = true;
        }
    };

    pub fn init(allocator: std.mem.Allocator) Snapshot {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .version = next_snapshot_version.fetchAdd(1, .monotonic),
        };
    }

    pub fn deinit(self: *Snapshot) void {
        if (self.prefs_blob) |blob| blob.release();
        self.arena.deinit();
        if (self.retained) |owner| owner.release();
        self.* = undefined;
    }

    pub fn installPrefs(self: *Snapshot, new_blob: ?*StringBlob, owned_prefs: Preferences) void {
        if (new_blob) |blob| {
            const old = self.prefs_blob;
            self.prefs_blob = blob;
            if (old) |prev| prev.release();
        }
        self.data.preferences = owned_prefs;
    }

    pub fn stringsMatchPreferences(self: *const Snapshot, prefs: Preferences) bool {
        const cur = self.data.preferences;
        if (!std.mem.eql(u8, cur.input_profile_id, prefs.input_profile_id)) return false;
        for (cur.shortcut_keys, prefs.shortcut_keys) |a, b| {
            if (!std.mem.eql(u8, a, b)) return false;
        }
        return true;
    }

    pub fn sharesRetainedOwner(self: *const Snapshot, target: *const LibraryArena) bool {
        var cur = self.retained;
        while (cur) |node| : (cur = node.parent) {
            if (node == target) return true;
        }
        return false;
    }

    pub fn libraryView(self: *const Snapshot) LibraryView {
        return .{
            .profiles = self.data.profiles,
            .shared_items = self.sharedItems(),
            .profile_chunks = self.profile_chunks,
        };
    }

    pub fn sharedItems(self: *const Snapshot) ScopeItems {
        return if (self.shared_chunks) |c| .{ .chunked = c } else .{ .flat = self.data.shared_items };
    }

    pub fn profileItems(self: *const Snapshot, index: usize) ScopeItems {
        if (index < self.profile_chunks.len) {
            if (self.profile_chunks[index]) |c| return .{ .chunked = c.* };
        }
        return .{ .flat = self.data.profiles[index].items };
    }

    pub fn itemsFor(self: *const Snapshot, scope_id: []const u8) !ScopeItems {
        return self.libraryView().itemsFor(scope_id);
    }

    pub fn chunkedData(self: *const Snapshot) ChunkedData {
        return .{
            .preferences = self.data.preferences,
            .profiles = self.data.profiles,
            .shared_items = self.sharedItems(),
            .profile_chunks = self.profile_chunks,
            .registrations = self.data.registrations,
        };
    }

    fn sealIntoRetained(self: *Snapshot) !*LibraryArena {
        const allocator = self.arena.child_allocator;
        const previous = self.retained;
        const delta_bytes = self.arena.queryCapacity();
        if (previous == null or delta_bytes != 0) {
            const node = try allocator.create(LibraryArena);
            node.* = .{
                .arena = self.arena,
                .parent = previous,
                .depth = if (previous) |parent| parent.depth + 1 else 1,
                .base_bytes = if (previous) |parent| parent.base_bytes else delta_bytes,
                .chain_bytes = if (previous) |parent| parent.chain_bytes +| delta_bytes else 0,
                .references = 1,
            };
            self.arena = std.heap.ArenaAllocator.init(allocator);
            self.retained = node;
            return node;
        }
        return previous.?;
    }

    pub fn restoreSeal(self: *Snapshot, prior_retained: ?*LibraryArena) void {
        if (self.retained == prior_retained) return;
        const node = self.retained.?;
        std.debug.assert(node.references == 1 and node.parent == prior_retained);
        self.arena.deinit();
        self.arena = node.arena;
        self.retained = prior_retained;
        self.arena.child_allocator.destroy(node);
    }

    pub fn retainLibrary(self: *Snapshot) !LibraryLease {
        const owner = try self.sealIntoRetained();
        owner.references += 1;
        return .{
            .owner = owner,
            .version = self.version,
            .profiles = self.data.profiles,
            .shared_items_view = self.sharedItems(),
            .profile_chunks = self.profile_chunks,
        };
    }

    pub fn beginSharedDraft(allocator: std.mem.Allocator, previous: *Snapshot) !Snapshot {
        const shared_owner = try previous.sealIntoRetained();
        shared_owner.references += 1;
        var result = Snapshot.init(allocator);
        result.retained = shared_owner;
        if (previous.prefs_blob) |blob| {
            blob.references += 1;
            result.prefs_blob = blob;
        }
        result.data.preferences = previous.data.preferences;
        result.data.profiles = previous.data.profiles;
        result.data.shared_items = previous.data.shared_items;
        result.data.registrations = previous.data.registrations;
        result.shared_chunks = previous.shared_chunks;
        result.profile_chunks = previous.profile_chunks;
        return result;
    }

    pub fn compactIfNeeded(self: *Snapshot, allocator: std.mem.Allocator) !void {
        const owner = self.retained orelse return;
        const next_bytes = owner.chain_bytes +| self.arena.queryCapacity();
        if (owner.depth < LibraryArena.max_chain_depth and next_bytes < owner.maxChainBytes()) return;
        var compacted = try cloneChunked(allocator, self.chunkedData());
        compacted.library_origin = self.library_origin;
        compacted.version = self.version;
        self.deinit();
        self.* = compacted;
    }

    pub fn cloneChunked(allocator: std.mem.Allocator, data: ChunkedData) !Snapshot {
        var result = Snapshot.init(allocator);
        errdefer result.deinit();
        const owned = result.arena.allocator();
        result.data.preferences = data.preferences;
        result.data.preferences.input_profile_id = try owned.dupe(u8, data.preferences.input_profile_id);
        for (&result.data.preferences.shortcut_keys) |*key| key.* = try owned.dupe(u8, key.*);
        const profiles = try owned.alloc(Profile, data.profiles.len);
        var profile_chunks_out: ?[]?*const ChunkedScope = null;
        for (profiles, data.profiles, 0..) |*dst, src, i| {
            const scope_items = data.profileItems(i);
            const keep_chunked = scope_items == .chunked and scope_items.chunked.chunks.len > 1;
            var flat_items: []const Item = &.{};
            if (keep_chunked) {
                const slots = profile_chunks_out orelse blk: {
                    const allocated = try owned.alloc(?*const ChunkedScope, data.profiles.len);
                    @memset(allocated, null);
                    profile_chunks_out = allocated;
                    break :blk allocated;
                };
                const boxed = try owned.create(ChunkedScope);
                boxed.* = try scope_items.chunked.copyChunked(owned);
                slots[i] = boxed;
            } else {
                flat_items = try scope_items.copyAllFlat(owned);
            }
            dst.* = .{
                .id = try owned.dupe(u8, src.id),
                .name = try owned.dupe(u8, src.name),
                .channel = try owned.dupe(u8, src.channel),
                .items = flat_items,
            };
        }
        result.data.profiles = profiles;
        if (profile_chunks_out) |slots| result.profile_chunks = slots;
        if (data.shared_items == .chunked and data.shared_items.chunked.chunks.len > 1) {
            result.shared_chunks = try data.shared_items.chunked.copyChunked(owned);
            result.data.shared_items = &.{};
        } else {
            result.data.shared_items = try data.shared_items.copyAllFlat(owned);
        }
        const registrations = try owned.alloc(Registration, data.registrations.len);
        for (registrations, data.registrations) |*dst, src| dst.* = .{
            .browser = try owned.dupe(u8, src.browser),
            .payload_json = try owned.dupe(u8, src.payload_json),
        };
        result.data.registrations = registrations;
        return result;
    }

    /// Synchronized profile + `profile_chunks` helpers preserving parallel-array invariants.
    pub fn appendProfile(self: *Snapshot, owned: std.mem.Allocator, profile: Profile) !void {
        var profiles: std.ArrayList(Profile) = .empty;
        try profiles.ensureTotalCapacity(owned, self.data.profiles.len + 1);
        profiles.appendSliceAssumeCapacity(self.data.profiles);
        profiles.appendAssumeCapacity(profile);
        self.data.profiles = profiles.items;
        if (self.profile_chunks.len != 0) {
            var slots: std.ArrayList(?*const ChunkedScope) = .empty;
            try slots.ensureTotalCapacity(owned, self.profile_chunks.len + 1);
            slots.appendSliceAssumeCapacity(self.profile_chunks);
            slots.appendAssumeCapacity(null);
            self.profile_chunks = slots.items;
        }
    }

    pub fn removeProfileAt(self: *Snapshot, owned: std.mem.Allocator, index: usize) !struct { profile: Profile, chunk: ?*const ChunkedScope } {
        var profiles: std.ArrayList(Profile) = .empty;
        try profiles.appendSlice(owned, self.data.profiles);
        const removed = profiles.orderedRemove(index);
        self.data.profiles = profiles.items;
        var removed_chunk: ?*const ChunkedScope = null;
        if (self.profile_chunks.len != 0) {
            var slots: std.ArrayList(?*const ChunkedScope) = .empty;
            try slots.appendSlice(owned, self.profile_chunks);
            removed_chunk = slots.orderedRemove(index);
            self.profile_chunks = slots.items;
        }
        return .{ .profile = removed, .chunk = removed_chunk };
    }

    pub fn insertProfileAt(self: *Snapshot, owned: std.mem.Allocator, index: usize, profile: Profile, chunk: ?*const ChunkedScope) !void {
        var profiles: std.ArrayList(Profile) = .empty;
        try profiles.ensureTotalCapacity(owned, self.data.profiles.len + 1);
        profiles.appendSliceAssumeCapacity(self.data.profiles);
        profiles.insertAssumeCapacity(index, profile);
        self.data.profiles = profiles.items;
        if (self.profile_chunks.len != 0) {
            var slots: std.ArrayList(?*const ChunkedScope) = .empty;
            try slots.ensureTotalCapacity(owned, self.profile_chunks.len + 1);
            slots.appendSliceAssumeCapacity(self.profile_chunks);
            slots.insertAssumeCapacity(index, chunk);
            self.profile_chunks = slots.items;
        } else if (chunk) |c| {
            const slots = try owned.alloc(?*const ChunkedScope, profiles.items.len);
            @memset(slots, null);
            slots[index] = c;
            self.profile_chunks = slots;
        }
    }

    pub fn clone(allocator: std.mem.Allocator, data: Data) !Snapshot {
        return cloneChunked(allocator, ChunkedData.fromData(data));
    }
};

test "LibraryLease exposes chunked scopes safely without flat-slice truncation" {
    const alloc = std.testing.allocator;
    var snap = Snapshot.init(alloc);
    defer snap.deinit();
    const owned = snap.arena.allocator();
    const count: usize = 300;
    const flat = try owned.alloc(Item, count);
    for (flat, 0..) |*item, i| {
        item.* = .{
            .id = try std.fmt.allocPrint(owned, "c-{d:0>3}", .{i}),
            .name = try std.fmt.allocPrint(owned, "N{d}", .{i}),
            .text = try std.fmt.allocPrint(owned, "T{d}", .{i}),
            .slot = if (i == 299) 1 else 0,
        };
    }
    const chunked = try (ScopeItems{ .flat = flat }).asChunked(owned);
    snap.shared_chunks = chunked;
    snap.data.shared_items = &.{};
    const lease = try snap.retainLibrary();
    defer lease.release();
    const view = try lease.itemsFor("");
    try std.testing.expectEqual(count, view.len());
    try std.testing.expectEqual(@as(?usize, 299), view.findSlot(1));
    try std.testing.expectEqualStrings("c-299", view.at(299).id);
}
