//! Flat storage DTOs, command types, snapshot ownership, and validation primitives.
const std = @import("std");
const spec_constants = @import("spec_constants");
const domain = @import("domain");
const shortcuts = domain.shortcuts;

const Allocator = std.mem.Allocator;

pub const max_profiles = spec_constants.max_profiles;
pub const max_items = spec_constants.max_items;
pub const max_file_bytes = spec_constants.max_file_bytes;
pub const max_text_bytes = spec_constants.max_text_bytes;
pub const shared_id = spec_constants.shared_scope_id;
pub const json_format_version: u32 = spec_constants.json_format_version;

pub const Action = shortcuts.Action;
pub const action_count = shortcuts.action_count;
pub const default_shortcut_keys = shortcuts.default_keys;

pub const Item = struct {
    id: []const u8,
    name: []const u8,
    text: []const u8,
    slot: u8 = 0,

    pub fn eql(a: Item, b: Item) bool {
        return a.slot == b.slot and fastEql(a.id, b.id) and fastEql(a.name, b.name) and fastEql(a.text, b.text);
    }
};

pub fn findItemId(items: []const Item, id: []const u8) ?usize {
    for (items, 0..) |item, i| {
        if (fastEql(item.id, id)) return i;
    }
    return null;
}

pub fn findItemSlot(items: []const Item, slot: u8) ?usize {
    if (slot == 0) return null;
    for (items, 0..) |item, i| {
        if (item.slot == slot) return i;
    }
    return null;
}

pub fn itemsEqlShallow(a: []const Item, b: []const Item) bool {
    return a.ptr == b.ptr and a.len == b.len;
}

pub const Profile = struct {
    id: []const u8,
    name: []const u8,
    channel: []const u8 = "",
    items: []const Item = &.{},
};

pub const Preferences = struct {
    pub const reaction_counts = domain.reaction.counts;
    pub const reaction_intervals = domain.reaction.intervals;

    input_profile_id: []const u8 = "",
    auto_mode: bool = true,
    reaction_kind: u8 = 1,
    reaction_count: u32 = 1,
    reaction_interval_ms: u32 = 200,
    shortcut_keys: shortcuts.Keys = default_shortcut_keys,
};

pub const Registration = domain.reaction.Registration;

pub const OwnedId = struct {
    buf: [spec_constants.max_id_bytes]u8 = undefined,
    len: u16 = 0,

    pub fn fromSlice(value: []const u8) OwnedId {
        std.debug.assert(value.len <= spec_constants.max_id_bytes);
        var out: OwnedId = .{ .len = @intCast(value.len) };
        @memcpy(out.buf[0..value.len], value);
        return out;
    }

    pub fn slice(self: *const OwnedId) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Data = struct {
    profiles: []const Profile = &.{},
    shared_items: []const Item = &.{},
    preferences: Preferences = .{},
    registrations: []const Registration = &.{},

    pub fn findProfile(self: Data, id: []const u8) ?*const Profile {
        for (self.profiles) |*profile| {
            if (fastEql(profile.id, id)) return profile;
        }
        return null;
    }

    pub fn findProfileIndex(self: Data, id: []const u8) ?usize {
        for (self.profiles, 0..) |profile, i| {
            if (fastEql(profile.id, id)) return i;
        }
        return null;
    }

    pub fn itemsFor(self: Data, scope_id: []const u8) ![]const Item {
        if (scope_id.len == 0) return self.shared_items;
        const p = self.findProfile(scope_id) orelse return error.ProfileMissing;
        return p.items;
    }

    pub fn totalItems(self: Data) usize {
        var total = self.shared_items.len;
        for (self.profiles) |p| total += p.items.len;
        return total;
    }

    pub fn hasRegistration(self: Data, browser: []const u8) bool {
        for (self.registrations) |reg| {
            if (std.mem.eql(u8, reg.browser, browser)) return true;
        }
        return false;
    }

    pub fn eql(a: Data, b: Data) bool {
        if (!@import("builtin").is_test) @compileError("test-only");
        if (a.profiles.len != b.profiles.len or a.shared_items.len != b.shared_items.len or
            a.registrations.len != b.registrations.len) return false;
        if (!fastEql(a.preferences.input_profile_id, b.preferences.input_profile_id) or
            a.preferences.auto_mode != b.preferences.auto_mode or
            a.preferences.reaction_kind != b.preferences.reaction_kind or
            a.preferences.reaction_count != b.preferences.reaction_count or
            a.preferences.reaction_interval_ms != b.preferences.reaction_interval_ms) return false;
        for (a.preferences.shortcut_keys, b.preferences.shortcut_keys) |x, y| if (!fastEql(x, y)) return false;
        for (a.shared_items, b.shared_items) |x, y| {
            if (!Item.eql(x, y)) return false;
        }
        for (a.profiles, b.profiles) |pa, pb| {
            if (!fastEql(pa.id, pb.id) or !fastEql(pa.name, pb.name) or !fastEql(pa.channel, pb.channel) or
                pa.items.len != pb.items.len) return false;
            for (pa.items, pb.items) |x, y| {
                if (!Item.eql(x, y)) return false;
            }
        }
        for (a.registrations, b.registrations) |ra, rb| {
            if (!Registration.eql(ra, rb)) return false;
        }
        return true;
    }
};

pub const ItemValues = struct {
    name: []const u8,
    text: []const u8,
    slot: u8 = 0,
};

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

/// GUI-thread non-atomic ref-counted string arena shared across structure-only library mutations
/// (`assignSlots`, `up`, `down`, `move`) so up to 32 MiB of UTF-8 text is never deep-copied.
pub const StringSlab = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    refs: usize = 1,

    pub fn create(allocator: Allocator) !*StringSlab {
        const slab = try allocator.create(StringSlab);
        slab.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
        return slab;
    }

    pub fn retain(self: *StringSlab) void {
        self.refs += 1;
    }

    pub fn release(self: *StringSlab) void {
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        if (self.refs == 0) {
            const alloc = self.allocator;
            self.arena.deinit();
            alloc.destroy(self);
        }
    }
};

/// GUI-thread non-atomic ref-counted library slab holding `[]Profile`/`[]Item` slice headers
/// and retaining the immutable `*StringSlab` that backs their UTF-8 string payloads.
pub const LibrarySlab = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    strings: *StringSlab,
    refs: usize = 1,

    pub fn createWithStrings(allocator: Allocator, strings: *StringSlab) !*LibrarySlab {
        const slab = try allocator.create(LibrarySlab);
        strings.retain();
        slab.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .strings = strings,
        };
        return slab;
    }

    pub fn createFresh(allocator: Allocator) !*LibrarySlab {
        const strings = try StringSlab.create(allocator);
        errdefer strings.release();
        const slab = try allocator.create(LibrarySlab);
        slab.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .strings = strings,
        };
        return slab;
    }

    pub fn retain(self: *LibrarySlab) void {
        self.refs += 1;
    }

    pub fn release(self: *LibrarySlab) void {
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        if (self.refs == 0) {
            const alloc = self.allocator;
            self.strings.release();
            self.arena.deinit();
            alloc.destroy(self);
        }
    }
};

/// Enforces the UTF-16LE byte budget (`max_text_bytes`) as a value object so additions,
/// replacements, and removals always use the exact same unit (`textBytes`).
pub const ByteBudget = struct {
    bytes: usize = 0,

    pub fn addText(self: *ByteBudget, value: []const u8, require_non_empty: bool) !void {
        const added = try textBytes(value, require_non_empty);
        if (added > max_text_bytes - self.bytes) return error.TotalTextTooLong;
        self.bytes += added;
    }

    pub fn addValidated(self: *ByteBudget, value: []const u8) error{TotalTextTooLong}!void {
        const added = textBytesValidated(value);
        if (added > max_text_bytes - self.bytes) return error.TotalTextTooLong;
        self.bytes += added;
    }

    pub fn removeValidated(self: *ByteBudget, value: []const u8) void {
        self.bytes -|= textBytesValidated(value);
    }

    pub fn replaceText(self: *ByteBudget, old_value: []const u8, new_value: []const u8, require_non_empty: bool) !void {
        const added = try textBytes(new_value, require_non_empty);
        const base = self.bytes -| textBytesValidated(old_value);
        if (added > max_text_bytes - base) return error.TotalTextTooLong;
        self.bytes = base + added;
    }

    pub fn replacePair(self: *ByteBudget, old_a: []const u8, old_b: []const u8, new_a: []const u8, new_b: []const u8) !void {
        const added = (try textBytes(new_a, true)) + (try textBytes(new_b, true));
        const base = self.bytes -| (textBytesValidated(old_a) + textBytesValidated(old_b));
        if (added > max_text_bytes - base) return error.TotalTextTooLong;
        self.bytes = base + added;
    }

    pub fn compute(data: Data) !ByteBudget {
        var budget: ByteBudget = .{};
        for (data.profiles) |profile| {
            try budget.addValidated(profile.id);
            try budget.addText(profile.name, true);
            try budget.addText(profile.channel, false);
            for (profile.items) |item| {
                try budget.addValidated(item.id);
                try budget.addText(item.name, true);
                try budget.addText(item.text, true);
            }
        }
        for (data.shared_items) |item| {
            try budget.addValidated(item.id);
            try budget.addText(item.name, true);
            try budget.addText(item.text, true);
        }
        return budget;
    }
};

pub const Snapshot = struct {
    /// Narrow read-only lease over library items (`profiles` + `shared_items`) only;
    /// `preferences` and `registrations` are intentionally absent to prevent stale-metadata reads.
    pub const LibraryLease = struct {
        slab: ?*LibrarySlab = null,
        profiles: []const Profile = &.{},
        shared_items: []const Item = &.{},
        items_rev: u64 = 0,

        pub fn retain(self: LibraryLease) LibraryLease {
            if (self.slab) |s| s.retain();
            return self;
        }

        pub fn release(self: LibraryLease) void {
            if (self.slab) |s| s.release();
        }

        pub fn matches(self: LibraryLease, snap: *const Snapshot) bool {
            return self.slab != null and self.slab == snap.library_slab and self.items_rev == snap.items_rev;
        }

        pub fn findProfile(self: LibraryLease, id: []const u8) ?*const Profile {
            for (self.profiles) |*profile| {
                if (fastEql(profile.id, id)) return profile;
            }
            return null;
        }

        pub fn itemsFor(self: LibraryLease, scope_id: []const u8) ![]const Item {
            if (scope_id.len == 0) return self.shared_items;
            const p = self.findProfile(scope_id) orelse return error.ProfileMissing;
            return p.items;
        }

        pub fn sharedItems(self: LibraryLease) []const Item {
            return self.shared_items;
        }
    };

    library_slab: ?*LibrarySlab = null,
    meta_arena: ?std.heap.ArenaAllocator = null,
    data: Data = .{},
    version: u64 = 0,
    items_rev: u64 = 0,
    profiles_rev: u64 = 0,
    budget: ByteBudget = .{},

    /// Non-store synthetic versions set bit 62 (62-bit CSPRNG entropy) so they never collide with `Store.next_version` (1..)
    /// and require no process-global mutable state.
    pub fn nextSyntheticVersion() u64 {
        return std.crypto.random.int(u64) | (@as(u64, 1) << 62);
    }

    pub fn init() Snapshot {
        const v = nextSyntheticVersion();
        return .{ .version = v, .items_rev = v, .profiles_rev = v };
    }

    pub fn setUniformVersion(self: *Snapshot, v: u64) void {
        self.version = v;
        self.items_rev = v;
        self.profiles_rev = v;
    }

    pub fn fromParts(
        slab: *LibrarySlab,
        meta_arena: std.heap.ArenaAllocator,
        data: Data,
        version: u64,
        budget: ByteBudget,
    ) Snapshot {
        return .{
            .library_slab = slab,
            .meta_arena = meta_arena,
            .data = data,
            .version = version,
            .items_rev = version,
            .profiles_rev = version,
            .budget = budget,
        };
    }

    pub fn clone(allocator: Allocator, src: Data) !Snapshot {
        const budget = try ByteBudget.compute(src);
        const slab = try LibrarySlab.createFresh(allocator);
        errdefer slab.release();
        const copied_profiles = try cloneProfiles(slab.arena.allocator(), slab.strings.arena.allocator(), src.profiles);
        const copied_shared = try cloneItems(slab.arena.allocator(), slab.strings.arena.allocator(), src.shared_items);

        var meta = std.heap.ArenaAllocator.init(allocator);
        errdefer meta.deinit();
        const meta_alloc = meta.allocator();
        const copied_prefs = try clonePreferences(meta_alloc, src.preferences);
        const copied_regs = try cloneRegistrations(meta_alloc, src.registrations);
        return fromParts(slab, meta, .{
            .profiles = copied_profiles,
            .shared_items = copied_shared,
            .preferences = copied_prefs,
            .registrations = copied_regs,
        }, nextSyntheticVersion(), budget);
    }

    /// Clones `preferences` and `registrations` into a fresh value-owned `meta_arena` while
    /// structurally sharing the large `library_slab` (`profiles` + `shared_items`) in O(1).
    pub fn withMetadata(
        self: *const Snapshot,
        allocator: Allocator,
        next_prefs: Preferences,
        next_regs: []const Registration,
        next_version: u64,
    ) !Snapshot {
        var meta = std.heap.ArenaAllocator.init(allocator);
        errdefer meta.deinit();
        const meta_alloc = meta.allocator();
        const copied_prefs = try clonePreferences(meta_alloc, next_prefs);
        const copied_regs = try cloneRegistrations(meta_alloc, next_regs);
        if (self.library_slab) |s| s.retain();
        return .{
            .library_slab = self.library_slab,
            .meta_arena = meta,
            .data = .{
                .profiles = self.data.profiles,
                .shared_items = self.data.shared_items,
                .preferences = copied_prefs,
                .registrations = copied_regs,
            },
            .version = next_version,
            .items_rev = self.items_rev,
            .profiles_rev = self.profiles_rev,
            .budget = self.budget,
        };
    }

    /// Rebuilds library slice headers and strings into a fresh `LibrarySlab` + `StringSlab`
    /// (compacting removed strings) and copies metadata into a fresh `meta_arena`.
    pub fn withLibrary(
        self: *const Snapshot,
        allocator: Allocator,
        next_profiles: []const Profile,
        next_shared: []const Item,
        updated_prefs: ?Preferences,
        next_budget: ByteBudget,
        next_version: u64,
        bump_profiles: bool,
    ) !Snapshot {
        const slab = try LibrarySlab.createFresh(allocator);
        errdefer slab.release();
        const copied_profiles = try cloneProfiles(slab.arena.allocator(), slab.strings.arena.allocator(), next_profiles);
        const copied_shared = try cloneItems(slab.arena.allocator(), slab.strings.arena.allocator(), next_shared);
        return self.finishLibraryUpdate(allocator, slab, copied_profiles, copied_shared, updated_prefs, next_budget, next_version, bump_profiles);
    }

    /// Structure-only library update (`assignSlots`, `up`, `down`, `move`): retains the existing
    /// `StringSlab` in O(1) and allocates only the updated `[]Profile`/`[]Item` slice headers.
    pub fn withLibraryReuseStrings(
        self: *const Snapshot,
        allocator: Allocator,
        next_profiles: []const Profile,
        next_shared: []const Item,
        next_version: u64,
    ) !Snapshot {
        const prev_slab = self.library_slab orelse {
            return self.withLibrary(allocator, next_profiles, next_shared, null, self.budget, next_version, false);
        };
        const slab = try LibrarySlab.createWithStrings(allocator, prev_slab.strings);
        errdefer slab.release();
        const slice_alloc = slab.arena.allocator();
        const copied_profiles = try cloneProfileSlicesOnly(slice_alloc, next_profiles);
        const copied_shared = try slice_alloc.dupe(Item, next_shared);
        return self.finishLibraryUpdate(allocator, slab, copied_profiles, copied_shared, null, self.budget, next_version, false);
    }

    fn finishLibraryUpdate(
        self: *const Snapshot,
        allocator: Allocator,
        slab: *LibrarySlab,
        copied_profiles: []const Profile,
        copied_shared: []const Item,
        updated_prefs: ?Preferences,
        next_budget: ByteBudget,
        next_version: u64,
        bump_profiles: bool,
    ) !Snapshot {
        var meta = std.heap.ArenaAllocator.init(allocator);
        errdefer meta.deinit();
        const meta_alloc = meta.allocator();
        const copied_prefs = try clonePreferences(meta_alloc, updated_prefs orelse self.data.preferences);
        const copied_regs = try cloneRegistrations(meta_alloc, self.data.registrations);
        return .{
            .library_slab = slab,
            .meta_arena = meta,
            .data = .{
                .profiles = copied_profiles,
                .shared_items = copied_shared,
                .preferences = copied_prefs,
                .registrations = copied_regs,
            },
            .version = next_version,
            .items_rev = next_version,
            .profiles_rev = if (bump_profiles) next_version else self.profiles_rev,
            .budget = next_budget,
        };
    }

    pub fn deinit(self: *Snapshot) void {
        if (self.library_slab) |s| {
            s.release();
            self.library_slab = null;
        }
        if (self.meta_arena) |*m| {
            m.deinit();
            self.meta_arena = null;
        }
        self.data = .{};
    }

    pub fn acquireLease(self: *const Snapshot) LibraryLease {
        if (self.library_slab) |s| s.retain();
        return .{
            .slab = self.library_slab,
            .profiles = self.data.profiles,
            .shared_items = self.data.shared_items,
            .items_rev = self.items_rev,
        };
    }
};

fn cloneItem(string_alloc: Allocator, src: Item) !Item {
    return .{
        .id = try string_alloc.dupe(u8, src.id),
        .name = try string_alloc.dupe(u8, src.name),
        .text = try string_alloc.dupe(u8, src.text),
        .slot = src.slot,
    };
}

fn cloneItems(slice_alloc: Allocator, string_alloc: Allocator, items: []const Item) ![]Item {
    const out = try slice_alloc.alloc(Item, items.len);
    for (out, items) |*dst, src| dst.* = try cloneItem(string_alloc, src);
    return out;
}

fn clonePreferences(allocator: Allocator, src: Preferences) !Preferences {
    var out = src;
    out.input_profile_id = try allocator.dupe(u8, src.input_profile_id);
    for (&out.shortcut_keys, src.shortcut_keys) |*dst, k| dst.* = try allocator.dupe(u8, k);
    return out;
}

fn cloneRegistrations(allocator: Allocator, src: []const Registration) ![]Registration {
    const out = try allocator.alloc(Registration, src.len);
    for (out, src) |*dst, r| dst.* = try r.dupe(allocator);
    return out;
}

fn cloneProfiles(slice_alloc: Allocator, string_alloc: Allocator, src: []const Profile) ![]Profile {
    const profiles = try slice_alloc.alloc(Profile, src.len);
    for (profiles, src) |*dst, p| {
        dst.* = .{
            .id = try string_alloc.dupe(u8, p.id),
            .name = try string_alloc.dupe(u8, p.name),
            .channel = try string_alloc.dupe(u8, p.channel),
            .items = try cloneItems(slice_alloc, string_alloc, p.items),
        };
    }
    return profiles;
}

fn cloneProfileSlicesOnly(slice_alloc: Allocator, src: []const Profile) ![]Profile {
    const profiles = try slice_alloc.alloc(Profile, src.len);
    for (profiles, src) |*dst, p| {
        dst.* = .{
            .id = p.id,
            .name = p.name,
            .channel = p.channel,
            .items = try slice_alloc.dupe(Item, p.items),
        };
    }
    return profiles;
}

pub fn fastEql(a: []const u8, b: []const u8) bool {
    return (a.ptr == b.ptr and a.len == b.len) or std.mem.eql(u8, a, b);
}

pub fn validatePreferences(prefs: Preferences) !shortcuts.Bindings {
    if (!domain.reaction.validKind(prefs.reaction_kind) or
        std.mem.indexOfScalar(u32, &Preferences.reaction_counts, prefs.reaction_count) == null or
        std.mem.indexOfScalar(u32, &Preferences.reaction_intervals, prefs.reaction_interval_ms) == null)
        return error.InvalidPreferences;
    if (prefs.input_profile_id.len != 0 and (!validIdentity(prefs.input_profile_id) or isReservedScope(prefs.input_profile_id)))
        return error.InvalidProfileId;
    return shortcuts.validate(prefs.shortcut_keys);
}

pub fn textBytes(value: []const u8, required: bool) error{ InvalidText, InvalidUtf8, TextTooLong }!usize {
    return domain.text.validateStorageText(value, required);
}

pub fn textBytesValidated(value: []const u8) usize {
    return domain.text.validateStorageText(value, false) catch 0;
}

pub fn validIdentity(value: []const u8) bool {
    return domain.text.validIdentity(value);
}

pub fn isReservedScope(id: []const u8) bool {
    return std.ascii.eqlIgnoreCase(shared_id, id);
}
