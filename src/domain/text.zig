const std = @import("std");
const spec_constants = @import("spec_constants");

pub const Token32 = [32]u8;

/// Parses a 32-character ASCII hexadecimal token (case-insensitive).
pub fn hexToken32(value: []const u8) ?Token32 {
    if (value.len != @sizeOf(Token32)) return null;
    for (value) |ch| if (!std.ascii.isHex(ch)) return null;
    return value[0..@sizeOf(Token32)].*;
}

/// Parses a 32-character lowercase ASCII hexadecimal token.
pub fn lowerHexToken32(value: []const u8) ?Token32 {
    if (value.len != @sizeOf(Token32)) return null;
    for (value) |ch| if (!std.ascii.isHex(ch) or std.ascii.isUpper(ch)) return null;
    return value[0..@sizeOf(Token32)].*;
}

/// Checks that a non-empty token contains only ASCII hexadecimal characters.
pub fn isAsciiHex(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

/// Matches a whole ASCII word (bounded by non-word characters) case-insensitively.
pub fn containsWord(haystack: []const u8, word: []const u8) bool {
    if (word.len == 0) return false;
    var offset: usize = 0;
    while (std.ascii.indexOfIgnoreCasePos(haystack, offset, word)) |start| {
        const end = start + word.len;
        if ((start == 0 or !isWordByte(haystack[start - 1])) and (end == haystack.len or !isWordByte(haystack[end]))) return true;
        offset = start + 1;
    }
    return false;
}

fn isWordByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// Returns true if `cp` is a Unicode whitespace code point (ASCII whitespace, U+0085, U+00A0,
/// U+1680, U+2000..U+200A, U+2028, U+2029, U+202F, U+205F, U+3000 full-width space).
pub fn isUnicodeWhitespace(cp: u21) bool {
    return switch (cp) {
        9...13, 32, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

/// Returns true if the slice is empty or begins with a Unicode whitespace code point.
pub fn startsWithUnicodeSpace(value: []const u8) bool {
    if (value.len == 0) return true;
    const len = std.unicode.utf8ByteSequenceLength(value[0]) catch return false;
    if (value.len < len) return false;
    const ch = std.unicode.utf8Decode(value[0..len]) catch return false;
    return isUnicodeWhitespace(ch);
}

pub const max_utf16_units: usize = spec_constants.max_text_bytes / 2;
pub const max_utf8_bytes: usize = max_utf16_units * 3;
pub const max_id_bytes: usize = spec_constants.max_id_bytes;

/// Validates an identifier in a single pass and returns its UTF-16LE byte count when valid.
pub fn validIdentityBytes(value: []const u8) ?usize {
    if (value.len == 0 or value.len > max_id_bytes) return null;
    return validateStorageText(value, false) catch null;
}

/// Returns true when `value` is non-empty, <= `max_id_bytes`, contains no C0/DEL/C1 control chars,
/// and is valid UTF-8 (matching `validateStorageText`'s character-set contract).
pub fn validIdentity(value: []const u8) bool {
    return validIdentityBytes(value) != null;
}

/// Validates a storage/input text field under a single character-set contract (rejecting C0 controls
/// `0x00..0x1F`, DEL `0x7F`, C1 controls `0x80..0x9F`, invalid UTF-8, blank required fields, and
/// >16M UTF-16 code units) in a single SIMD/ASCII-fast pass and returns UTF-16LE byte count.
pub fn validateStorageText(value: []const u8, required: bool) error{ InvalidText, InvalidUtf8, TextTooLong }!usize {
    const Vec = @Vector(16, u8);
    const min_print: Vec = @splat(0x20);
    const del: Vec = @splat(0x7F);
    const sp: Vec = @splat(' ');
    var pos: usize = 0;
    var units: usize = 0;
    var has_non_ws = false;
    var has_control = false;
    while (pos < value.len) {
        if (pos + 16 <= value.len) {
            const chunk: Vec = value[pos..][0..16].*;
            if (@reduce(.And, (chunk >= min_print) & (chunk < del))) {
                if (!has_non_ws and @reduce(.Or, chunk != sp)) has_non_ws = true;
                units += 16;
                if (units > max_utf16_units) return error.TextTooLong;
                pos += 16;
                continue;
            }
        }
        const b = value[pos];
        if (b < 0x80) {
            if (b == 0) return error.InvalidText;
            if (b < 0x20 or b == 0x7F) {
                has_control = true;
                pos += 1;
                continue;
            }
            if (b != ' ') has_non_ws = true;
            units += 1;
            if (units > max_utf16_units) return error.TextTooLong;
            pos += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return error.InvalidUtf8;
        if (pos + seq_len > value.len) return error.InvalidUtf8;
        const cp = std.unicode.utf8Decode(value[pos .. pos + seq_len]) catch return error.InvalidUtf8;
        if (cp >= 0x80 and cp <= 0x9F) {
            has_control = true;
            pos += seq_len;
            continue;
        }
        if (!isUnicodeWhitespace(cp)) has_non_ws = true;
        units += if (cp > 0xFFFF) 2 else 1;
        if (units > max_utf16_units) return error.TextTooLong;
        pos += seq_len;
    }
    if (has_control or (required and !has_non_ws)) return error.InvalidText;
    return units * 2;
}

/// Validates text for literal keyboard injection using the exact same C0/DEL/C1/UTF-8 contract
/// as `validateStorageText`, returning UTF-16 code unit count.
pub fn validateInputTextUnits(value: []const u8) error{ TextContainsEditingKey, InvalidInputPayloadSize }!usize {
    const bytes = validateStorageText(value, false) catch |err| switch (err) {
        error.InvalidText, error.InvalidUtf8 => return error.TextContainsEditingKey,
        error.TextTooLong => return error.InvalidInputPayloadSize,
    };
    return bytes / 2;
}

test "hex token, word boundary, whitespace, and UTF-16 helpers enforce exact domain rules" {
    const t = std.testing;
    try t.expect(hexToken32("0123456789abcdef0123456789ABCDEF") != null);
    try t.expect(hexToken32("bind") == null);
    try t.expect(lowerHexToken32("0123456789abcdef0123456789abcdef") != null);
    try t.expect(lowerHexToken32("0123456789abcdef0123456789ABCDEf") == null);
    try t.expect(isAsciiHex("a1B2"));
    try t.expect(!isAsciiHex(""));
    try t.expect(!isAsciiHex("g1"));
    try t.expect(containsWord("icon yt-btn active", "yt-btn"));
    try t.expect(!containsWord("not_yt-btn", "yt-btn"));
    try t.expect(!containsWord("abc", ""));
    try t.expect(!containsWord("", ""));
    try t.expect(containsWord("xa-a-a", "a-a"));
    try t.expect(!containsWord("x_a-a", "a-a"));
    try t.expect(containsWord("foo-bar-baz", "bar"));
    try t.expect(containsWord("xxa a", "a"));
    try t.expect(startsWithUnicodeSpace(""));
    try t.expect(startsWithUnicodeSpace("　動画"));
    try t.expect(!startsWithUnicodeSpace("動画"));
    try t.expect(validIdentity("item-1"));
    try t.expect(validIdentity("配信者👏"));
    try t.expect(!validIdentity(""));
    try t.expect(!validIdentity("a\x00b"));
    try t.expect(!validIdentity("a\nb"));
    try t.expect(!validIdentity("a\x7fb"));
    try t.expect(!validIdentity("a\u{0085}b"));
    try t.expect(!validIdentity("a\u{009f}b"));
    try t.expect(!validIdentity("a" ** (max_id_bytes + 1)));
    try t.expect(!validIdentity("\xff"));
    try t.expectEqual(@as(usize, 8), try validateStorageText("あ👏a", true));
    try t.expectEqual(@as(usize, 0), try validateStorageText("", false));
    try t.expectEqual(@as(usize, 4), try validateStorageText("  ", false));
    try t.expectError(error.InvalidText, validateStorageText("  ", true));
    try t.expectError(error.InvalidText, validateStorageText("　", true));
    try t.expectError(error.InvalidText, validateStorageText(" \u{00a0}　", true));
    try t.expectEqual(@as(usize, 6), try validateStorageText("あ　い", true));
    try t.expectError(error.InvalidText, validateStorageText(" \t", false));
    try t.expectError(error.InvalidText, validateStorageText("a\x01b", true));
    try t.expectError(error.InvalidText, validateStorageText("a\x7fb", true));
    try t.expectError(error.InvalidText, validateStorageText("a\u{0085}b", true));
    try t.expectError(error.InvalidText, validateStorageText("a\nb", true));
    try t.expectError(error.InvalidText, validateStorageText("a\x00b", true));
    try t.expectError(error.InvalidUtf8, validateStorageText("a\n\xff", true));
    try t.expectError(error.InvalidText, validateStorageText("a\n\x00", true));
    try t.expectError(error.InvalidUtf8, validateStorageText("\xf0\x80\x80\x80", true));
    try t.expectEqual(@as(usize, 4), try validateInputTextUnits("あ👏a"));
    try t.expectError(error.TextContainsEditingKey, validateInputTextUnits("a\tb"));
    try t.expectError(error.TextContainsEditingKey, validateInputTextUnits("a\u{0085}b"));
    try t.expectError(error.TextContainsEditingKey, validateInputTextUnits("\xff"));
}
