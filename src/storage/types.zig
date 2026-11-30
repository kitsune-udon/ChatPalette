//! Level 0 storage DTOs, preference rules, text byte accounting, and delta diff types.
const std = @import("std");
const spec_constants = @import("spec_constants");
const domain = @import("domain");
const shortcuts = domain.shortcuts;

pub const max_profiles = spec_constants.max_profiles;
pub const max_items = spec_constants.max_items;
pub const max_file_bytes = spec_constants.max_file_bytes;
pub const max_text_bytes = spec_constants.max_text_bytes;
pub const max_registration_bytes = domain.reaction.max_registration_bytes;
pub const max_registrations_bytes = spec_constants.max_registrations_bytes;
pub const max_shortcut_slot = spec_constants.max_shortcut_slot;
pub const shared_id = spec_constants.shared_scope_id;
pub const rank_step: i64 = 1024;
pub const position_batch_size: usize = 250;
pub const hydrated_browser_overhead: usize = domain.reaction.hydrated_browser_overhead;

pub const Action = shortcuts.Action;
pub const action_count = shortcuts.action_count;
pub const default_shortcut_keys = shortcuts.default_keys;

pub const Item = struct {
    id: []const u8,
    name: []const u8,
    text: []const u8,
    slot: u8 = 0,
};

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

pub const Registration = struct {
    browser: []const u8,
    /// A JSON object including its browser, as required by JSON2 and the worker.
    payload_json: []const u8,
};

pub const LibraryRevision = struct {
    data_version: i64,
    writes: i64,
    schema: i64,
    temp_schema: i64,
};

pub const LibraryOrigin = struct {
    connection: u128,
    revision: LibraryRevision,
    text_bytes: usize,
    prefs_generation: ?u64 = null,
};

pub const SlotDiff = struct {
    id: []const u8,
    old_slot: u8,
    new_slot: u8,
};

pub const SlotDiffs = struct {
    items: [4]SlotDiff = undefined,
    len: usize = 0,

    pub fn slice(self: *const SlotDiffs) []const SlotDiff {
        return self.items[0..self.len];
    }
};

pub const Data = struct {
    preferences: Preferences = .{},
    profiles: []const Profile = &.{},
    shared_items: []const Item = &.{},
    registrations: []const Registration = &.{},

    pub fn findProfile(self: Data, id: []const u8) ?*const Profile {
        for (self.profiles) |*profile| {
            if (std.mem.eql(u8, profile.id, id)) return profile;
        }
        return null;
    }

    pub fn itemsFor(self: Data, profile_id: []const u8) ![]const Item {
        if (profile_id.len == 0) return self.shared_items;
        if (self.findProfile(profile_id)) |profile| return profile.items;
        return error.ProfileMissing;
    }

    pub fn eql(a: Data, b: Data) bool {
        if (!eqlIgnoringRegistrationJson(a, b)) return false;
        for (a.registrations, b.registrations) |left, right| {
            if (!std.mem.eql(u8, left.payload_json, right.payload_json)) return false;
        }
        return true;
    }

    pub fn eqlIgnoringRegistrationJson(a: Data, b: Data) bool {
        return preferencesMetaEql(a.preferences, b.preferences) and
            libraryEql(a, b) and
            registrationBrowsersEql(a.registrations, b.registrations);
    }

    pub fn libraryEql(a: Data, b: Data) bool {
        if (!std.mem.eql(u8, a.preferences.input_profile_id, b.preferences.input_profile_id) or
            !flatItemsEql(a.shared_items, b.shared_items) or a.profiles.len != b.profiles.len) return false;
        for (a.profiles, b.profiles) |left, right| {
            if (!std.mem.eql(u8, left.id, right.id) or !std.mem.eql(u8, left.name, right.name) or
                !std.mem.eql(u8, left.channel, right.channel) or !flatItemsEql(left.items, right.items)) return false;
        }
        return true;
    }
};

pub fn shortcutsEql(a: [action_count][]const u8, b: [action_count][]const u8) bool {
    for (a, b) |left, right| {
        if (!fastEql(left, right)) return false;
    }
    return true;
}

pub fn preferencesMetaEql(x: Preferences, y: Preferences) bool {
    if (x.auto_mode != y.auto_mode or
        x.reaction_kind != y.reaction_kind or x.reaction_count != y.reaction_count or
        x.reaction_interval_ms != y.reaction_interval_ms) return false;
    return shortcutsEql(x.shortcut_keys, y.shortcut_keys);
}

pub fn registrationBrowsersEql(a: []const Registration, b: []const Registration) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!fastEql(left.browser, right.browser)) return false;
    }
    return true;
}

fn flatItemsEql(a: []const Item, b: []const Item) bool {
    if (a.len != b.len) return false;
    if (a.ptr == b.ptr) return true;
    for (a, b) |x, y| {
        if (!fastEql(x.id, y.id) or !fastEql(x.name, y.name) or
            !fastEql(x.text, y.text) or x.slot != y.slot) return false;
    }
    return true;
}

pub fn fastEql(a: []const u8, b: []const u8) bool {
    return (a.ptr == b.ptr and a.len == b.len) or std.mem.eql(u8, a, b);
}

pub fn copyItemContiguous(allocator: std.mem.Allocator, src: Item) !Item {
    const total = src.id.len + src.name.len + src.text.len;
    const buf = try allocator.alloc(u8, total);
    @memcpy(buf[0..src.id.len], src.id);
    const name_off = src.id.len;
    @memcpy(buf[name_off .. name_off + src.name.len], src.name);
    const text_off = name_off + src.name.len;
    @memcpy(buf[text_off..], src.text);
    return .{
        .id = buf[0..src.id.len],
        .name = buf[name_off .. name_off + src.name.len],
        .text = buf[text_off..],
        .slot = src.slot,
    };
}

pub fn copyItems(allocator: std.mem.Allocator, items: []const Item) ![]Item {
    const copy = try allocator.alloc(Item, items.len);
    for (copy, items) |*dst, src| dst.* = try copyItemContiguous(allocator, src);
    return copy;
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
    return domain.text.validateStorageText(value, required) catch |err| switch (err) {
        error.InvalidNul => error.InvalidText,
        error.InvalidText => error.InvalidText,
        error.InvalidUtf8 => error.InvalidUtf8,
        error.TextTooLong => error.TextTooLong,
    };
}

pub fn textBytesStrictDb(value: []const u8, required: bool) error{ InvalidDatabase, InvalidText, TextTooLong }!usize {
    return domain.text.validateStorageText(value, required) catch |err| switch (err) {
        error.InvalidNul, error.InvalidUtf8 => error.InvalidDatabase,
        error.InvalidText => error.InvalidText,
        error.TextTooLong => error.TextTooLong,
    };
}

pub fn validIdentity(value: []const u8) bool {
    return domain.text.validIdentity(value);
}

pub fn isReservedScope(id: []const u8) bool {
    return std.ascii.eqlIgnoreCase(shared_id, id);
}

pub fn profileTextBytes(name: []const u8, channel: []const u8) !usize {
    return (try textBytes(name, true)) + (try textBytes(channel, false));
}

pub fn itemTextBytes(name: []const u8, body: []const u8) !usize {
    return (try textBytes(name, true)) + (try textBytes(body, true));
}
