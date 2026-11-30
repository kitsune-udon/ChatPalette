const std = @import("std");
const spec_constants = @import("spec_constants");
const storage = @import("storage");
const win = @import("desktop_win").api;
const allocator = @import("desktop_win").heap;

pub const max_rows = spec_constants.palette_max_rows;
pub const Row = struct { item: storage.Item, profile_id: []const u8 };

pub const PreparedQuery = struct {
    raw: []const u8,
    lower_stack: [128]u8 = undefined,
    lower_heap: std.ArrayList(u8) = .empty,
    lower_len: usize = 0,
    has_space: bool,
    has_ascii_alpha: bool,
    has_s_or_k: bool,
    has_non_ascii_foldable: bool,
    utf16_buf: std.ArrayList(u16) = .empty,
    joined_buf: std.ArrayList(u8) = .empty,
    source_utf16_buf: std.ArrayList(u16) = .empty,

    pub fn init(query: []const u8) PreparedQuery {
        var prepared: PreparedQuery = .{
            .raw = "",
            .has_space = false,
            .has_ascii_alpha = false,
            .has_s_or_k = false,
            .has_non_ascii_foldable = false,
        };
        prepared.reset(query);
        return prepared;
    }

    /// Reuses existing heap buffer capacity (`lower_heap`, `utf16_buf`, `joined_buf`, `source_utf16_buf`) across searches.
    pub fn reset(self: *PreparedQuery, query: []const u8) void {
        self.lower_heap.clearRetainingCapacity();
        self.utf16_buf.clearRetainingCapacity();
        self.lower_len = 0;
        var has_alpha = false;
        var has_sk = false;
        for (query) |b| {
            if (std.ascii.isAlphabetic(b)) {
                has_alpha = true;
                const lo = std.ascii.toLower(b);
                if (lo == 's' or lo == 'k') has_sk = true;
            }
        }
        self.raw = query;
        self.has_space = std.mem.indexOfScalar(u8, query, ' ') != null;
        self.has_ascii_alpha = has_alpha;
        self.has_s_or_k = has_sk;
        self.has_non_ascii_foldable = hasNonAsciiFoldable(query);
        if (self.has_ascii_alpha) {
            if (query.len <= self.lower_stack.len) {
                for (query, 0..) |b, i| self.lower_stack[i] = std.ascii.toLower(b);
                self.lower_len = query.len;
            } else if (self.lower_heap.resize(allocator, query.len)) {
                for (query, 0..) |b, i| self.lower_heap.items[i] = std.ascii.toLower(b);
                self.lower_len = query.len;
            } else |_| {}
        }
    }

    pub fn deinit(self: *PreparedQuery) void {
        self.lower_heap.deinit(allocator);
        self.utf16_buf.deinit(allocator);
        self.joined_buf.deinit(allocator);
        self.source_utf16_buf.deinit(allocator);
    }

    fn loweredNeedle(self: *const PreparedQuery) ?[]const u8 {
        if (self.lower_len == 0) return null;
        if (self.lower_heap.items.len != 0) return self.lower_heap.items;
        return self.lower_stack[0..self.lower_len];
    }

    fn matchesFast(self: *const PreparedQuery, haystack: []const u8) bool {
        if (!self.has_ascii_alpha) return std.mem.indexOf(u8, haystack, self.raw) != null;
        const needle = self.loweredNeedle() orelse return std.ascii.indexOfIgnoreCase(haystack, self.raw) != null;
        if (needle.len > haystack.len) return false;
        const first_lo = needle[0];
        const first_hi = std.ascii.toUpper(first_lo);
        const end = haystack.len - needle.len + 1;
        var i: usize = 0;
        while (i < end) : (i += 1) {
            const b = haystack[i];
            if (b != first_lo and b != first_hi) continue;
            var j: usize = 1;
            while (j < needle.len) : (j += 1) {
                if (std.ascii.toLower(haystack[i + j]) != needle[j]) break;
            }
            if (j == needle.len) return true;
        }
        return false;
    }

    fn matchesBoundaryFast(self: *PreparedQuery, name: []const u8, text: []const u8) bool {
        const span = self.raw.len -| 1;
        if (span == 0) return true;
        const name_tail = name[name.len - @min(name.len, span) ..];
        const text_head = text[0..@min(text.len, span)];
        const window_len = name_tail.len + 1 + text_head.len;
        if (window_len < self.raw.len) return false;
        var stack_window: [256]u8 = undefined;
        if (window_len <= stack_window.len) {
            @memcpy(stack_window[0..name_tail.len], name_tail);
            stack_window[name_tail.len] = ' ';
            @memcpy(stack_window[name_tail.len + 1 .. window_len], text_head);
            return self.matchesFast(stack_window[0..window_len]);
        }
        self.joined_buf.clearRetainingCapacity();
        self.joined_buf.ensureTotalCapacity(allocator, window_len) catch return false;
        self.joined_buf.appendSliceAssumeCapacity(name_tail);
        self.joined_buf.appendAssumeCapacity(' ');
        self.joined_buf.appendSliceAssumeCapacity(text_head);
        return self.matchesFast(self.joined_buf.items);
    }

    pub fn matches(self: *PreparedQuery, item: storage.Item) bool {
        if (self.raw.len == 0) return true;
        if (self.matchesFast(item.name) or self.matchesFast(item.text)) return true;
        if (!self.has_space) {
            if (!self.has_non_ascii_foldable) {
                if (!self.has_s_or_k) return false;
                if (!hasAsciiFoldingNonAscii(item.name) and !hasAsciiFoldingNonAscii(item.text)) return false;
            }
            return self.matchesOrdinal(item.name) or self.matchesOrdinal(item.text);
        }
        if (self.matchesBoundaryFast(item.name, item.text)) return true;
        if (!self.has_non_ascii_foldable) {
            if (!self.has_s_or_k) return false;
            if (!hasAsciiFoldingNonAscii(item.name) and !hasAsciiFoldingNonAscii(item.text)) return false;
        }
        self.joined_buf.clearRetainingCapacity();
        self.joined_buf.ensureTotalCapacity(allocator, item.name.len + 1 + item.text.len) catch return false;
        self.joined_buf.appendSliceAssumeCapacity(item.name);
        self.joined_buf.appendAssumeCapacity(' ');
        self.joined_buf.appendSliceAssumeCapacity(item.text);
        return self.matchesOrdinal(self.joined_buf.items);
    }

    fn targetUtf16(self: *PreparedQuery) ?[]const u16 {
        if (self.utf16_buf.items.len == 0) {
            self.utf16_buf.ensureTotalCapacity(allocator, self.raw.len) catch return null;
            var it = (std.unicode.Utf8View.init(self.raw) catch return null).iterator();
            while (it.nextCodepoint()) |cp| {
                if (cp < 0x10000) {
                    self.utf16_buf.appendAssumeCapacity(@intCast(cp));
                } else {
                    const adjusted = cp - 0x10000;
                    self.utf16_buf.ensureUnusedCapacity(allocator, 2) catch return null;
                    self.utf16_buf.appendAssumeCapacity(@intCast(0xD800 | (adjusted >> 10)));
                    self.utf16_buf.appendAssumeCapacity(@intCast(0xDC00 | (adjusted & 0x3FF)));
                }
            }
        }
        return self.utf16_buf.items;
    }

    fn matchesOrdinal(self: *PreparedQuery, source_utf8: []const u8) bool {
        if (source_utf8.len == 0) return false;
        const target = self.targetUtf16() orelse return false;
        self.source_utf16_buf.clearRetainingCapacity();
        const max_units = source_utf8.len;
        self.source_utf16_buf.ensureTotalCapacity(allocator, max_units) catch return false;
        const written = std.unicode.utf8ToUtf16Le(self.source_utf16_buf.allocatedSlice(), source_utf8) catch return false;
        self.source_utf16_buf.items.len = written;
        return win.FindStringOrdinal(win.FIND_FROMSTART, self.source_utf16_buf.items.ptr, @intCast(written), target.ptr, @intCast(target.len), 1) >= 0;
    }
};

pub const ItemRows = struct {
    rows: [max_rows]Row = undefined,
    count: usize = 0,

    pub fn collectPrepared(self: *ItemRows, items: []const storage.Item, profile_id: []const u8, prepared: *PreparedQuery) bool {
        return self.collectPreparedScope(.{ .flat = items }, profile_id, prepared);
    }

    pub fn collectPreparedInto(rows: []Row, count: *usize, items: storage.ScopeItems, profile_id: []const u8, prepared: *PreparedQuery) bool {
        var it = items.chunks();
        while (it.next()) |chunk| {
            for (chunk) |item| {
                if (!prepared.matches(item)) continue;
                if (count.* == rows.len) return true;
                rows[count.*] = .{ .item = item, .profile_id = profile_id };
                count.* += 1;
            }
        }
        return false;
    }

    pub fn collectPreparedScope(self: *ItemRows, items: storage.ScopeItems, profile_id: []const u8, prepared: *PreparedQuery) bool {
        return collectPreparedInto(&self.rows, &self.count, items, profile_id, prepared);
    }
};

fn matchesQuery(query: []const u8, item: storage.Item) bool {
    var prepared = PreparedQuery.init(query);
    defer prepared.deinit();
    return prepared.matches(item);
}

/// Only two non-ASCII codepoints in all of Unicode fold to ASCII letters under ordinal case
/// folding: U+017F (LATIN SMALL LETTER LONG S -> 's') and U+212A (KELVIN SIGN -> 'k').
/// Pure-ASCII queries can skip Win32 `FindStringOrdinal` unless one of these two appears.
fn hasAsciiFoldingNonAscii(value: []const u8) bool {
    var i: usize = 0;
    while (i < value.len) {
        const b = value[i];
        if (b < 0x80) {
            i += 1;
            continue;
        }
        if (b == 0xC5 and i + 1 < value.len and value[i + 1] == 0xBF) return true; // U+017F
        if (b == 0xE2 and i + 2 < value.len and value[i + 1] == 0x84 and value[i + 2] == 0xAA) return true; // U+212A
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return true;
        if (i + seq_len > value.len) return true;
        i += seq_len;
    }
    return false;
}

/// Conservatively reports whether `value` contains any non-ASCII codepoint that may
/// participate in Unicode ordinal case folding (excludes CJK, Hiragana, Katakana, Hangul,
/// Emoji, general punctuation, non-letterlike symbols, fullwidth symbols/digits, and halfwidth kana).
fn hasNonAsciiFoldable(value: []const u8) bool {
    var i: usize = 0;
    while (i < value.len) {
        const b = value[i];
        if (b < 0x80) {
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return true;
        if (i + seq_len > value.len) return true;
        const cp = std.unicode.utf8Decode(value[i .. i + seq_len]) catch return true;
        i += seq_len;
        const non_folding = (cp >= 0x2000 and cp <= 0x20FF) or
            (cp >= 0x2190 and cp <= 0x24B5) or
            (cp >= 0x24EA and cp <= 0x27BF) or
            (cp >= 0x3000 and cp <= 0x9FFF) or
            (cp >= 0xAC00 and cp <= 0xD7AF) or
            (cp >= 0xF900 and cp <= 0xFAFF) or
            (cp >= 0xFF00 and cp <= 0xFF20) or
            (cp >= 0xFF3B and cp <= 0xFF40) or
            (cp >= 0xFF5B and cp <= 0xFFEF) or
            (cp >= 0x1F000 and cp <= 0x1FFFF);
        if (!non_folding) return true;
    }
    return false;
}

test "palette matches across name and text and folds Unicode case" {
    try @import("test_mode.zig").requireHeadless();
    const item = storage.Item{ .id = "1", .name = "Ä弾幕", .text = "日本語 😀", .slot = 0 };
    try std.testing.expect(matchesQuery("ä弾幕 日", item));
    try std.testing.expect(matchesQuery("日本語", item));
    try std.testing.expect(matchesQuery("😀", item));
    try std.testing.expect(!matchesQuery("別", item));
    const fullwidth = storage.Item{ .id = "2", .name = "ＡＢＣ", .text = "hello", .slot = 0 };
    try std.testing.expect(matchesQuery("ａｂｃ", fullwidth));
    try std.testing.expect(matchesQuery("HELLO", fullwidth));
}

test "palette skips ordinal folding for non-folding symbols while preserving foldable codepoints" {
    try @import("test_mode.zig").requireHeadless();
    try std.testing.expect(!hasNonAsciiFoldable("ASCII 123"));
    try std.testing.expect(!hasNonAsciiFoldable("♡★♪…！？０１２３ｶﾀｶﾅ 日本語 😀"));
    try std.testing.expect(hasNonAsciiFoldable("ＡＢＣ"));
    try std.testing.expect(hasNonAsciiFoldable("ａｂｃ"));
    try std.testing.expect(hasNonAsciiFoldable("Ä"));
    try std.testing.expect(hasNonAsciiFoldable("\u{212A}")); // Kelvin sign
    try std.testing.expect(hasNonAsciiFoldable("\u{24B6}")); // Circled Latin Capital Letter A
    try std.testing.expect(hasNonAsciiFoldable("\u{24E9}")); // Circled Latin Small Letter Z
    const symbol_item = storage.Item{ .id = "3", .name = "♡★♪弾幕！", .text = "１２３ｶﾀｶﾅ…", .slot = 0 };
    try std.testing.expect(matchesQuery("♡★", symbol_item));
    try std.testing.expect(!matchesQuery("別の記号", symbol_item));

    // Non-foldable queries (CJK / digits / emoji) must short-circuit without allocating UTF-16 even on foldable items.
    const foldable_item = storage.Item{ .id = "4", .name = "Ä弾幕 \u{212A}", .text = "ＡＢＣ", .slot = 0 };
    var cjk_query = PreparedQuery.init("存在しない");
    defer cjk_query.deinit();
    try std.testing.expect(!cjk_query.matches(foldable_item));
    try std.testing.expectEqual(@as(usize, 0), cjk_query.utf16_buf.items.len);
    // Pure-ASCII query without 's'/'k' skips Win32 FindStringOrdinal even on items containing U+212A / U+017F.
    const latin_fullwidth_item = storage.Item{ .id = "5", .name = "Ä弾幕", .text = "ＡＢＣ", .slot = 0 };
    var fast_ascii = PreparedQuery.init("zzz");
    defer fast_ascii.deinit();
    try std.testing.expect(!fast_ascii.matches(latin_fullwidth_item));
    try std.testing.expect(!fast_ascii.matches(foldable_item));
    try std.testing.expectEqual(@as(usize, 0), fast_ascii.utf16_buf.items.len);
    // ASCII query containing 'k'/'s' still falls back to FindStringOrdinal when the item contains U+212A / U+017F.
    var ascii_query = PreparedQuery.init("kkk");
    defer ascii_query.deinit();
    try std.testing.expect(!ascii_query.matches(foldable_item));
    try std.testing.expect(ascii_query.utf16_buf.items.len != 0);
    const long_s_item = storage.Item{ .id = "6", .name = "test \u{017F}", .text = "", .slot = 0 };
    try std.testing.expect(matchesQuery("s", long_s_item));
    try std.testing.expect(matchesQuery("\u{212A}", foldable_item));
}

test "V30-14C PreparedQuery reset retains lower_heap and utf16_buf capacity" {
    try @import("test_mode.zig").requireHeadless();
    const long_query = "K" ** 300;
    const foldable_item = storage.Item{ .id = "cap", .name = "Ä弾幕 \u{212A}", .text = "ＡＢＣ", .slot = 0 };
    var q = PreparedQuery.init(long_query);
    defer q.deinit();
    try std.testing.expect(!q.matches(foldable_item));
    const lower_cap = q.lower_heap.capacity;
    const utf16_cap = q.utf16_buf.capacity;
    try std.testing.expect(lower_cap >= 300);
    try std.testing.expect(utf16_cap > 0);
    q.reset("short");
    try std.testing.expectEqual(lower_cap, q.lower_heap.capacity);
    try std.testing.expectEqual(utf16_cap, q.utf16_buf.capacity);
    try std.testing.expectEqual(@as(usize, 0), q.lower_heap.items.len);
    try std.testing.expectEqual(@as(usize, 0), q.utf16_buf.items.len);
}
