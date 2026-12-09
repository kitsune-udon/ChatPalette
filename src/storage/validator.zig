//! Single-source structural validation for `Data` (profiles, channels, items, slots, preferences, registrations).
const std = @import("std");
const spec_constants = @import("spec_constants");
const domain = @import("domain");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

comptime {
    std.debug.assert(spec_constants.max_shortcut_slot < 8);
}

pub fn validate(allocator: Allocator, data: types.Data) !types.ByteBudget {
    const budget = try validateLibraryAndPrefs(allocator, data);
    try validateRegistrations(allocator, data.registrations);
    return budget;
}

pub fn validateLibraryAndPrefs(allocator: Allocator, data: types.Data) !types.ByteBudget {
    if (data.profiles.len > types.max_profiles) return error.TooManyProfiles;

    var total_items_est: usize = data.shared_items.len;
    var channel_count_est: usize = 0;
    for (data.profiles) |profile| {
        total_items_est +|= profile.items.len;
        if (profile.channel.len != 0) channel_count_est += 1;
    }
    if (total_items_est > types.max_items) return error.TooManyItems;

    var profiles: std.StringHashMapUnmanaged(void) = .empty;
    defer profiles.deinit(allocator);
    try profiles.ensureTotalCapacity(allocator, @intCast(data.profiles.len));

    var channels: std.StringHashMapUnmanaged(void) = .empty;
    defer channels.deinit(allocator);
    try channels.ensureTotalCapacity(allocator, @intCast(channel_count_est));

    var items: std.StringHashMapUnmanaged(void) = .empty;
    defer items.deinit(allocator);
    try items.ensureTotalCapacity(allocator, @intCast(total_items_est));

    var budget: types.ByteBudget = .{};

    for (data.profiles) |profile| {
        const id_bytes = domain.text.validIdentityBytes(profile.id) orelse return error.InvalidProfileId;
        if (types.isReservedScope(profile.id)) return error.InvalidProfileId;
        if (profiles.fetchPutAssumeCapacity(profile.id, {}) != null) return error.InvalidProfileId;

        try budget.addKnownBytes(id_bytes);
        try budget.addText(profile.name, true);
        try budget.addText(profile.channel, false);

        if (profile.channel.len != 0) {
            if (!domain.youtube.isValidChannelKey(profile.channel)) return error.InvalidChannel;
            if (channels.fetchPutAssumeCapacity(profile.channel, {}) != null) return error.DuplicateChannel;
        }
        try validateItems(profile.items, &items, &budget);
    }

    try validateItems(data.shared_items, &items, &budget);

    _ = try types.validatePreferences(data.preferences);
    if (data.preferences.input_profile_id.len != 0 and !profiles.contains(data.preferences.input_profile_id)) {
        return error.InvalidActiveProfile;
    }

    return budget;
}

fn validateItems(
    list: []const types.Item,
    seen_ids: *std.StringHashMapUnmanaged(void),
    budget: *types.ByteBudget,
) !void {
    var slots: u8 = 0;
    for (list) |item| {
        const id_bytes = domain.text.validIdentityBytes(item.id) orelse return error.InvalidItemId;
        if (seen_ids.fetchPutAssumeCapacity(item.id, {}) != null) return error.InvalidItemId;

        if (!domain.reaction.validSlot(item.slot)) return error.InvalidSlot;
        if (item.slot != 0) {
            const bit = @as(u8, 1) << @as(u3, @intCast(item.slot));
            if ((slots & bit) != 0) return error.DuplicateSlot;
            slots |= bit;
        }

        try budget.addKnownBytes(id_bytes);
        try budget.addText(item.name, true);
        try budget.addText(item.text, true);
    }
}

pub fn validateRegistrations(allocator: Allocator, regs: []const types.Registration) !void {
    var budget: domain.reaction.BudgetTracker = .{};
    defer budget.deinit(allocator);
    for (regs) |reg| {
        const size = try domain.reaction.validateRegistration(reg);
        try budget.add(allocator, reg.browser, size);
    }
}
