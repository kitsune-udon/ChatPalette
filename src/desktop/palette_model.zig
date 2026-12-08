//! Palette row model: simple Unicode substring filtering, sorting, shortcut label cache, and row storage.
const std = @import("std");
const spec_constants = @import("spec_constants");
const storage = @import("storage");
const windows = @import("desktop_win");
const win = windows.api;
const shortcuts = @import("shortcuts.zig");
const allocator = windows.heap;

pub const max_rows = spec_constants.palette_max_rows;
pub const Row = struct { item: storage.Item, profile_id: []const u8 };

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

pub const ScopeFilter = enum {
    all,
    profile_only,
    shared_only,

    pub fn wideLabel(self: ScopeFilter) [:0]const u16 {
        return switch (self) {
            .all => windows.wide("すべて"),
            .profile_only => windows.wide("配信者のみ"),
            .shared_only => windows.wide("共通のみ"),
        };
    }
};

/// Returns `true` only when `query` contains non-ASCII Unicode codepoints that participate
/// in case folding (or malformed UTF-8). Pure Japanese (Hiragana/Katakana/Kanji), Emoji,
/// ASCII, and CJK/fullwidth punctuation queries skip UTF-16 conversion and `FindStringOrdinal`.
pub fn queryNeedsUnicodeCaseFold(query: []const u8) bool {
    var i: usize = 0;
    while (i < query.len) {
        if (query[i] < 0x80) {
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(query[i]) catch return true;
        if (i + seq_len > query.len) return true;
        const cp = std.unicode.utf8Decode(query[i .. i + seq_len]) catch return true;
        i += seq_len;
        if (codepointHasUnicodeCaseFold(cp)) return true;
    }
    return false;
}

fn codepointHasUnicodeCaseFold(cp: u21) bool {
    return (cp >= 0x00C0 and cp <= 0x024F) or // Latin-1 Supplement letters & Latin Extended-A/B
        (cp >= 0x0370 and cp <= 0x058F) or // Greek, Coptic, Cyrillic, Armenian
        (cp >= 0x10A0 and cp <= 0x10FF) or // Georgian
        (cp >= 0x1C80 and cp <= 0x1CBF) or // Cyrillic Ext-C, Georgian Extended
        (cp >= 0x1E00 and cp <= 0x1FFF) or // Latin Extended Additional, Greek Extended
        (cp >= 0x2100 and cp <= 0x218F) or // Letterlike Symbols, Number Forms
        (cp >= 0x24B6 and cp <= 0x24E9) or // Enclosed Alphanumerics (circled Latin)
        (cp >= 0x2C00 and cp <= 0x2D2F) or // Glagolitic, Latin Ext-C, Coptic, Georgian Supp
        (cp >= 0xA640 and cp <= 0xA7FF) or // Cyrillic Ext-B, Latin Ext-D
        (cp >= 0xAB30 and cp <= 0xABBF) or // Latin Ext-E, Cherokee
        (cp >= 0xFF21 and cp <= 0xFF3A) or // Fullwidth Latin A-Z
        (cp >= 0xFF41 and cp <= 0xFF5A) or // Fullwidth Latin a-z
        (cp >= 0x10400 and cp <= 0x1044F) or // Deseret
        (cp >= 0x104B0 and cp <= 0x104FF) or // Osage
        (cp >= 0x10C80 and cp <= 0x10CFF) or // Old Hungarian
        (cp >= 0x118A0 and cp <= 0x118DF) or // Warang Citi
        (cp >= 0x16E40 and cp <= 0x16E7F) or // Medefaidrin
        (cp >= 0x1E900 and cp <= 0x1E95F); // Adlam
}

fn containsOrdinal(haystack_utf8: []const u8, needle_w: []const u16, scratch: *std.ArrayList(u16)) bool {
    if (haystack_utf8.len == 0) return false;
    scratch.clearRetainingCapacity();
    scratch.ensureTotalCapacity(allocator, haystack_utf8.len) catch return false;
    const written = std.unicode.utf8ToUtf16Le(scratch.allocatedSlice(), haystack_utf8) catch return false;
    scratch.items.len = written;
    return win.FindStringOrdinal(win.FIND_FROMSTART, scratch.items.ptr, @intCast(written), needle_w.ptr, @intCast(needle_w.len), 1) >= 0;
}

pub const QueryPlan = struct {
    query: []const u8,
    needle_w: []const u16,
    needs_unicode_fold: bool,
    has_space: bool,

    pub fn init(query: []const u8, needle_w: []const u16) QueryPlan {
        return .{
            .query = query,
            .needle_w = needle_w,
            .needs_unicode_fold = queryNeedsUnicodeCaseFold(query),
            .has_space = std.mem.indexOfScalar(u8, query, ' ') != null,
        };
    }

    pub fn matches(self: QueryPlan, item: storage.Item, scratch_w: *std.ArrayList(u16), scratch_u8: *std.ArrayList(u8)) bool {
        if (self.query.len == 0) return true;
        if (std.ascii.indexOfIgnoreCase(item.name, self.query) != null or std.ascii.indexOfIgnoreCase(item.text, self.query) != null) return true;
        if (self.needs_unicode_fold) {
            if (self.needle_w.len == 0) return false;
            if (containsOrdinal(item.name, self.needle_w, scratch_w) or containsOrdinal(item.text, self.needle_w, scratch_w)) return true;
        }
        if (!self.has_space) return false;
        scratch_u8.clearRetainingCapacity();
        scratch_u8.ensureTotalCapacity(allocator, item.name.len + 1 + item.text.len) catch return false;
        scratch_u8.appendSliceAssumeCapacity(item.name);
        scratch_u8.appendAssumeCapacity(' ');
        scratch_u8.appendSliceAssumeCapacity(item.text);
        if (!self.needs_unicode_fold) return std.ascii.indexOfIgnoreCase(scratch_u8.items, self.query) != null;
        return containsOrdinal(scratch_u8.items, self.needle_w, scratch_w);
    }
};

pub fn matchesQuery(query: []const u8, item: storage.Item, needle_w: []const u16, scratch_w: *std.ArrayList(u16), scratch_u8: *std.ArrayList(u8)) bool {
    return QueryPlan.init(query, needle_w).matches(item, scratch_w, scratch_u8);
}

pub fn collectMatching(
    rows: []Row,
    count: *usize,
    items: []const storage.Item,
    profile_id: []const u8,
    plan: QueryPlan,
    scratch_w: *std.ArrayList(u16),
    scratch_u8: *std.ArrayList(u8),
) bool {
    for (items) |item| {
        if (!plan.matches(item, scratch_w, scratch_u8)) continue;
        if (count.* == rows.len) return true;
        rows[count.*] = .{ .item = item, .profile_id = profile_id };
        count.* += 1;
    }
    return false;
}

pub const ShortcutLabels = struct {
    storage_buf: [4][32]u8 = undefined,
    lengths: [4]usize = @splat(0),
    raw_fallback: [4][]const u8 = @splat(""),
    wide_buf: [4][48]u16 = undefined,
    wide_lens: [4]usize = @splat(0),
    wide_text_lens: [4]usize = @splat(0),
    hash: ?u64 = null,

    pub fn computeHash(preferences: *const storage.Preferences) u64 {
        var sh = std.hash.Wyhash.init(0);
        for ([_]storage.Action{ .shared1, .shared2, .profile1, .profile2 }) |action| {
            sh.update(preferences.shortcut_keys[@intFromEnum(action)]);
            sh.update(&.{0});
        }
        return sh.final();
    }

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
                    if (chord.key == .escape) {
                        next.raw_fallback[idx] = key;
                        break :blk key;
                    }
                    const s = shortcuts.label(chord, &next.storage_buf[idx]);
                    next.lengths[idx] = s.len;
                    break :blk s;
                };
                if (formatted.len != 0) {
                    var pos: usize = 0;
                    windows.appendWide(&next.wide_buf[idx], &pos, windows.wide("　["));
                    const text_start = pos;
                    windows.appendText(&next.wide_buf[idx], &pos, formatted);
                    next.wide_text_lens[idx] = pos - text_start;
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

    pub fn slotWide(self: *const ShortcutLabels, is_profile: bool, slot: u8) []const u16 {
        if (slot == 0 or slot > 2) return &.{};
        const base: usize = if (is_profile) 2 else 0;
        const idx = base + slot - 1;
        if (self.wide_text_lens[idx] != 0) return self.wide_buf[idx][2 .. 2 + self.wide_text_lens[idx]];
        return windows.wide("無効");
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
    scope_filter: ScopeFilter = .all,

    pub fn compute(snapshot_version: u64, profile: ?*const storage.Profile, shortcut_hash: u64, sort_order: SortOrder, scope_filter: ScopeFilter) ItemsSignature {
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
            .scope_filter = scope_filter,
        };
    }
};

pub const ListPosition = struct {
    top: usize = 0,
    id_buf: [64]u8 = undefined,
    id_len: usize = 0,
    id_heap: ?[]u8 = null,

    pub fn slice(self: *const ListPosition) ?[]const u8 {
        if (self.id_heap) |heap_id| return heap_id;
        return if (self.id_len != 0) self.id_buf[0..self.id_len] else null;
    }

    pub fn deinit(self: *ListPosition) void {
        if (self.id_heap) |heap_id| {
            allocator.free(heap_id);
            self.id_heap = null;
        }
    }
};

pub const PaletteRows = struct {
    /// Double-buffered row storage: `stagingRows()` builds/sorts into `rows_bufs[1 - active_buf]`
    /// while `rows_bufs[active_buf][0..published_count]` remains intact for `LVN_GETDISPINFOW`
    /// and failure rollback until `publish()` atomically flips `active_buf`.
    rows_bufs: [2][max_rows]Row = undefined,
    active_buf: u1 = 0,
    published_count: usize = 0,
    published_lease: ?storage.Snapshot.LibraryLease = null,
    shortcut_labels: ShortcutLabels = .{},
    search_text: std.ArrayListUnmanaged(u8) = .empty,
    search_dirty: bool = true,
    search_needle_w: std.ArrayListUnmanaged(u16) = .empty,
    search_scratch_w: std.ArrayListUnmanaged(u16) = .empty,
    search_scratch_u8: std.ArrayListUnmanaged(u8) = .empty,
    deferred_list_position: ?ListPosition = null,

    pub fn create() !*PaletteRows {
        const self = try allocator.create(PaletteRows);
        self.* = .{};
        return self;
    }

    pub fn destroy(self: *PaletteRows) void {
        self.clearPublished();
        if (self.deferred_list_position) |*pos| pos.deinit();
        self.deferred_list_position = null;
        self.search_text.deinit(allocator);
        self.search_needle_w.deinit(allocator);
        self.search_scratch_w.deinit(allocator);
        self.search_scratch_u8.deinit(allocator);
        allocator.destroy(self);
    }

    pub fn takeDeferredListPosition(self: *PaletteRows) ?ListPosition {
        const pos = self.deferred_list_position orelse return null;
        self.deferred_list_position = null;
        return pos;
    }

    pub fn markSearchDirty(self: *PaletteRows) void {
        self.search_dirty = true;
    }

    pub fn clearSearchText(self: *PaletteRows) void {
        self.search_text.clearRetainingCapacity();
        self.search_dirty = false;
    }

    pub fn readSearchText(self: *PaletteRows, search_hwnd: win.HWND) ![]const u8 {
        if (!self.search_dirty) return self.search_text.items;
        var stack = std.heap.stackFallback(512, allocator);
        const scratch = stack.get();
        const raw = try windows.text(search_hwnd, scratch);
        defer scratch.free(raw);
        self.search_text.clearRetainingCapacity();
        try self.search_text.appendSlice(allocator, raw);
        self.search_dirty = false;
        return self.search_text.items;
    }

    pub fn stagingRows(self: *PaletteRows) *[max_rows]Row {
        return &self.rows_bufs[1 - self.active_buf];
    }

    pub fn publish(self: *PaletteRows, count: usize, next_lease: ?storage.Snapshot.LibraryLease) []const Row {
        if (self.published_lease) |old_lease| old_lease.release();
        self.active_buf ^= 1;
        self.published_lease = next_lease;
        self.published_count = count;
        return self.rows_bufs[self.active_buf][0..count];
    }

    pub fn clearPublished(self: *PaletteRows) void {
        if (self.published_lease) |old_lease| {
            old_lease.release();
            self.published_lease = null;
        }
        self.published_count = 0;
    }

    pub fn publishedRowCount(self: *const PaletteRows) usize {
        return self.published_count;
    }

    pub fn publishedIdAt(self: *const PaletteRows, index: usize) ?[]const u8 {
        if (index >= self.published_count) return null;
        return self.rows_bufs[self.active_buf][index].item.id;
    }

    pub fn findPublishedId(self: *const PaletteRows, id: []const u8) ?usize {
        for (self.rows_bufs[self.active_buf][0..self.published_count], 0..) |row, i| {
            if (std.mem.eql(u8, row.item.id, id)) return i;
        }
        return null;
    }
};

test "queryNeedsUnicodeCaseFold skips UTF-16 fold for Japanese, Emoji, and ASCII queries" {
    const t = std.testing;
    try t.expect(!queryNeedsUnicodeCaseFold(""));
    try t.expect(!queryNeedsUnicodeCaseFold("hello world 123"));
    try t.expect(!queryNeedsUnicodeCaseFold("日本語 ひらがな カタカナ 漢字"));
    try t.expect(!queryNeedsUnicodeCaseFold("弾幕 😀 123 ABC"));
    try t.expect(!queryNeedsUnicodeCaseFold("！？「」（）　１２３"));
    try t.expect(queryNeedsUnicodeCaseFold("ä弾幕"));
    try t.expect(queryNeedsUnicodeCaseFold("ａｂｃ"));
    try t.expect(queryNeedsUnicodeCaseFold("ＡＢＣ"));
    try t.expect(queryNeedsUnicodeCaseFold("Ω"));
    try t.expect(queryNeedsUnicodeCaseFold("Д"));
}

test "palette matches across name and text and folds Unicode case" {
    var needle_w: std.ArrayList(u16) = .empty;
    defer needle_w.deinit(allocator);
    var scratch_w: std.ArrayList(u16) = .empty;
    defer scratch_w.deinit(allocator);
    var scratch_u8: std.ArrayList(u8) = .empty;
    defer scratch_u8.deinit(allocator);

    const check = struct {
        fn run(q: []const u8, item: storage.Item, nw: *std.ArrayList(u16), sw: *std.ArrayList(u16), su: *std.ArrayList(u8)) bool {
            nw.clearRetainingCapacity();
            nw.ensureTotalCapacity(allocator, q.len) catch return false;
            const n = std.unicode.utf8ToUtf16Le(nw.allocatedSlice(), q) catch return false;
            nw.items.len = n;
            return matchesQuery(q, item, nw.items, sw, su);
        }
    }.run;

    const item = storage.Item{ .id = "1", .name = "Ä弾幕", .text = "日本語 😀", .slot = 0 };
    try std.testing.expect(check("ä弾幕 日", item, &needle_w, &scratch_w, &scratch_u8));
    try std.testing.expect(check("日本語", item, &needle_w, &scratch_w, &scratch_u8));
    try std.testing.expect(check("😀", item, &needle_w, &scratch_w, &scratch_u8));
    try std.testing.expect(!check("別", item, &needle_w, &scratch_w, &scratch_u8));
    const fullwidth = storage.Item{ .id = "2", .name = "ＡＢＣ", .text = "hello", .slot = 0 };
    try std.testing.expect(check("ａｂｃ", fullwidth, &needle_w, &scratch_w, &scratch_u8));
    try std.testing.expect(check("HELLO", fullwidth, &needle_w, &scratch_w, &scratch_u8));
}

pub const ProfileChoices = struct {
    arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(windows.heap),
    ids: []const []const u8 = &.{},
    names: []const []const u8 = &.{},
    profiles_version: ?u64 = null,

    pub fn clear(self: *ProfileChoices) void {
        _ = self.arena.reset(.free_all);
        self.ids = &.{};
        self.names = &.{};
        self.profiles_version = null;
    }

    /// Synchronize a Win32 ComboBox keyed on `snapshot.profiles_version`, copying only lightweight
    /// `(id, name)` strings into our own arena so `LibraryArena` compaction is never pinned by ComboBoxes.
    pub fn syncComboSnapshot(
        self: *ProfileChoices,
        box: windows.api.HWND,
        first_label: []const u8,
        snapshot: *storage.Snapshot,
        force_rebuild: bool,
    ) !void {
        const profiles = snapshot.data.profiles;
        const snapshot_version = snapshot.profiles_rev;
        if (!force_rebuild and self.profiles_version == snapshot_version) return;
        const names_match = !force_rebuild and self.sameNames(profiles);
        if (!names_match) {
            self.clear();
            try windows.fillComboChoices(box, profiles, first_label);
        }
        try self.publishChecked(profiles, names_match);
        self.profiles_version = snapshot_version;
    }

    fn publishChecked(self: *ProfileChoices, profiles: []const storage.Profile, names_match: bool) !void {
        if (names_match and self.sameIds(profiles)) return;
        self.clear();
        errdefer self.clear();
        const memory = self.arena.allocator();
        const ids = try memory.alloc([]const u8, profiles.len + 1);
        const names = try memory.alloc([]const u8, profiles.len);
        ids[0] = "";
        for (profiles, ids[1..], names) |profile, *id, *name| {
            id.* = try memory.dupe(u8, profile.id);
            name.* = try memory.dupe(u8, profile.name);
        }
        self.ids = ids;
        self.names = names;
    }

    fn sameIds(self: *const ProfileChoices, profiles: []const storage.Profile) bool {
        if (self.ids.len != profiles.len + 1) return false;
        for (profiles, self.ids[1..]) |profile, id| {
            if (!std.mem.eql(u8, profile.id, id)) return false;
        }
        return true;
    }

    fn sameNames(self: *const ProfileChoices, profiles: []const storage.Profile) bool {
        if (self.ids.len == 0 or self.names.len != profiles.len) return false;
        for (profiles, self.names) |profile, name| {
            if (!std.mem.eql(u8, profile.name, name)) return false;
        }
        return true;
    }

    pub fn resolve(self: *const ProfileChoices, data: storage.Data, index: usize) ?[]const u8 {
        if (index >= self.ids.len) return null;
        const id = self.ids[index];
        return if (id.len == 0 or data.findProfile(id) != null) id else null;
    }
};

test "a displayed choice retains its exact ID across reorder and deletion" {
    var choices: ProfileChoices = .{};
    defer choices.clear();
    const first: storage.Profile = .{ .id = "scope-A", .name = "First" };
    const second: storage.Profile = .{ .id = "scope-a", .name = "Second" };
    try choices.publishChecked(&.{ first, second }, false);

    const reordered: storage.Data = .{ .profiles = &.{ second, first } };
    try std.testing.expectEqualStrings("scope-A", choices.resolve(reordered, 1).?);
    try std.testing.expectEqualStrings("scope-a", choices.resolve(reordered, 2).?);
    try std.testing.expectEqualStrings("", choices.resolve(reordered, 0).?);

    const after_delete: storage.Data = .{ .profiles = &.{second} };
    try std.testing.expect(choices.resolve(after_delete, 1) == null);
    try std.testing.expect(choices.resolve(after_delete, std.math.maxInt(usize)) == null);
    choices.clear();
    try std.testing.expect(choices.resolve(after_delete, 0) == null);
}
