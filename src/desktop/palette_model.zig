//! Heap-allocated row backing store, shortcut label cache, sorting, and items-signature
//! model extracted from `palette.zig` to keep `Palette` inline size ~2–3 KB instead of ~99 KB.
const std = @import("std");
const storage = @import("storage");
const windows = @import("desktop_win");
const shortcuts = @import("shortcuts.zig");
const results = @import("palette_results.zig");
const allocator = windows.heap;

pub const max_rows = results.max_rows;
pub const Row = results.Row;

pub const SortOrder = enum {
    saved,
    name_text_asc,
    name_text_desc,
    scope_asc,
    key_desc,

    pub fn wideLabel(self: SortOrder) [:0]const u16 {
        return switch (self) {
            .saved => windows.wide("保存順"),
            .name_text_asc => windows.wide("名前・本文 昇順"),
            .name_text_desc => windows.wide("名前・本文 降順"),
            .scope_asc => windows.wide("対象 昇順"),
            .key_desc => windows.wide("キー 降順"),
        };
    }
};

pub const ShortcutLabels = struct {
    storage_buf: [4][32]u8 = undefined,
    lengths: [4]usize = @splat(0),
    raw_fallback: [4][]const u8 = @splat(""),
    wide_buf: [4][40]u16 = undefined,
    wide_lens: [4]usize = @splat(0),
    hash: ?u64 = null,

    pub fn computeHash(preferences: *const storage.Preferences) u64 {
        var sh = std.hash.Wyhash.init(0);
        for ([_]storage.Action{ .shared1, .shared2, .profile1, .profile2 }) |action| {
            sh.update(preferences.shortcut_keys[@intFromEnum(action)]);
            sh.update(&.{0});
        }
        return sh.final();
    }

    /// Ensures labels are up to date for `preferences` and returns the single computed Wyhash.
    pub fn sync(self: *ShortcutLabels, preferences: *const storage.Preferences) u64 {
        const hash = computeHash(preferences);
        if (self.hash != hash) {
            var next: ShortcutLabels = .{ .hash = hash };
            const actions = [_]storage.Action{ .shared1, .shared2, .profile1, .profile2 };
            for (actions, 0..) |action, idx| {
                const key = preferences.shortcut_keys[@intFromEnum(action)];
                const formatted = blk: {
                    const chord = (shortcuts.parse(key) catch {
                        next.raw_fallback[idx] = key;
                        break :blk key;
                    }) orelse continue;
                    const s = shortcuts.label(chord, &next.storage_buf[idx]);
                    next.lengths[idx] = s.len;
                    break :blk s;
                };
                if (formatted.len != 0) {
                    var pos: usize = 0;
                    windows.appendWide(&next.wide_buf[idx], &pos, windows.wide("　["));
                    windows.appendText(&next.wide_buf[idx], &pos, formatted);
                    windows.appendWide(&next.wide_buf[idx], &pos, windows.wide("]"));
                    next.wide_lens[idx] = pos;
                }
            }
            self.* = next;
        }
        return hash;
    }

    pub fn forRow(self: *const ShortcutLabels, row: Row) []const u8 {
        if (row.item.slot == 0 or row.item.slot > 2) return "";
        const base: usize = if (row.profile_id.len == 0) 0 else 2;
        const idx = base + row.item.slot - 1;
        if (self.raw_fallback[idx].len != 0) return self.raw_fallback[idx];
        return self.storage_buf[idx][0..self.lengths[idx]];
    }

    pub fn suffixWideForRow(self: *const ShortcutLabels, row: Row) []const u16 {
        if (row.item.slot == 0 or row.item.slot > 2) return &.{};
        const base: usize = if (row.profile_id.len == 0) 0 else 2;
        const idx = base + row.item.slot - 1;
        return self.wide_buf[idx][0..self.wide_lens[idx]];
    }
};

pub const SortContext = struct {
    order: SortOrder,
    labels: *const ShortcutLabels,

    pub fn lessThan(self: SortContext, lhs: Row, rhs: Row) bool {
        return switch (self.order) {
            .saved, .scope_asc => unreachable,
            .name_text_asc => nameTextOrder(lhs, rhs) == .lt,
            .name_text_desc => nameTextOrder(lhs, rhs) == .gt,
            .key_desc => std.ascii.orderIgnoreCase(self.labels.forRow(lhs), self.labels.forRow(rhs)) == .gt,
        };
    }

    fn nameTextOrder(lhs: Row, rhs: Row) std.math.Order {
        const names = std.ascii.orderIgnoreCase(lhs.item.name, rhs.item.name);
        return if (names == .eq) std.ascii.orderIgnoreCase(lhs.item.text, rhs.item.text) else names;
    }
};

pub const ItemsSignature = struct {
    snapshot_version: u64,
    profile_hash: u64,
    shortcut_hash: u64,
    sort_order: SortOrder,

    pub fn compute(snapshot_version: u64, profile: ?*const storage.Profile, shortcut_hash: u64, sort_order: SortOrder) ItemsSignature {
        var ph = std.hash.Wyhash.init(0);
        if (profile) |p| {
            ph.update(p.id);
            ph.update(&.{0});
            ph.update(p.name);
        }
        return .{
            .snapshot_version = snapshot_version,
            .profile_hash = ph.final(),
            .shortcut_hash = shortcut_hash,
            .sort_order = sort_order,
        };
    }
};

/// Heap-allocated backing storage for Palette's double-buffered virtual rows (~75 KB),
/// reusable query scratch buffers, and cached control texts, keeping `Palette` itself
/// compact (~1 KB) inline inside `App` until the palette is actually opened.
/// Published row slices are kept alive by `Palette.published_lease` (no duplicate ID copies).
pub const PaletteRows = struct {
    rows_buf: [2][max_rows]Row = undefined,
    active_buf: u1 = 0,
    published_count: usize = 0,
    shortcut_labels: ShortcutLabels = .{},
    query_cache: results.PreparedQuery = results.PreparedQuery.init(""),
    last_preview: windows.CachedText = .{},
    last_preview_buf: [1024]u8 = undefined,
    last_input_context: windows.CachedText = .{},
    last_input_context_buf: [256]u8 = undefined,
    last_registration: windows.CachedText = .{},
    last_registration_buf: [256]u8 = undefined,
    last_message: windows.CachedText = .{},
    last_message_buf: [256]u8 = undefined,
    last_search_hint: windows.CachedText = .{},
    last_search_hint_buf: [512]u8 = undefined,
    input_notice_buf: [256]u8 = undefined,
    reaction_notice_buf: [256]u8 = undefined,
    settings_notice_buf: [256]u8 = undefined,
    published_profile_name: []const u8 = "",
    published_profile_name_w: [128]u16 = undefined,
    published_profile_name_w_len: usize = 0,
    published_profile_name_wide_ok: bool = false,

    pub fn create() !*PaletteRows {
        const self = try allocator.create(PaletteRows);
        self.* = .{};
        return self;
    }

    pub fn destroy(self: *PaletteRows) void {
        self.query_cache.deinit();
        allocator.destroy(self);
    }

    pub fn nextStagingBuf(self: *PaletteRows) struct { idx: u1, buf: *[max_rows]Row } {
        const idx: u1 = self.active_buf ^ 1;
        return .{ .idx = idx, .buf = &self.rows_buf[idx] };
    }

    pub fn publish(
        self: *PaletteRows,
        next_rows_idx: u1,
        next_count: usize,
        profile_name: []const u8,
    ) []const Row {
        self.active_buf = next_rows_idx;
        self.published_count = next_count;
        self.published_profile_name = profile_name;
        if (std.unicode.utf8ToUtf16Le(&self.published_profile_name_w, self.published_profile_name)) |wlen| {
            self.published_profile_name_w_len = wlen;
            self.published_profile_name_wide_ok = true;
        } else |_| {
            self.published_profile_name_w_len = 0;
            self.published_profile_name_wide_ok = false;
        }
        return self.rows_buf[next_rows_idx][0..next_count];
    }

    pub fn publishedRowCount(self: *const PaletteRows) usize {
        return self.published_count;
    }

    /// Returns the ID of row `index` from the last published generation (safe while `published_lease` is held).
    pub fn publishedIdAt(self: *const PaletteRows, index: usize) ?[]const u8 {
        if (index >= self.published_count) return null;
        return self.rows_buf[self.active_buf][index].item.id;
    }

    pub fn findPublishedId(self: *const PaletteRows, id: []const u8) ?usize {
        for (self.rows_buf[self.active_buf][0..self.published_count], 0..) |row, i| {
            if (std.mem.eql(u8, row.item.id, id)) return i;
        }
        return null;
    }
};
