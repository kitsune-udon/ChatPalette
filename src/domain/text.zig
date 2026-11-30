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

/// Returns true if the slice is empty or begins with a Unicode whitespace code point.
pub fn startsWithUnicodeSpace(value: []const u8) bool {
    if (value.len == 0) return true;
    const len = std.unicode.utf8ByteSequenceLength(value[0]) catch return false;
    if (value.len < len) return false;
    const ch = std.unicode.utf8Decode(value[0..len]) catch return false;
    return switch (ch) {
        9...13, 32, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

pub const max_utf16_units: usize = spec_constants.max_text_bytes / 2;
pub const max_utf8_bytes: usize = max_utf16_units * 3;

/// Returns true when `value` is non-empty, contains no NUL byte, and is valid UTF-8.
pub fn validIdentity(value: []const u8) bool {
    if (value.len == 0) return false;
    var pos: usize = 0;
    while (pos < value.len) {
        const b = value[pos];
        if (b < 0x80) {
            if (b == 0) return false;
            pos += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return false;
        if (pos + seq_len > value.len) return false;
        _ = std.unicode.utf8Decode(value[pos .. pos + seq_len]) catch return false;
        pos += seq_len;
    }
    return true;
}

/// Validates a storage text field (rejecting NUL, invalid UTF-8, CR/LF, blank required fields,
/// and >16M UTF-16 code units) in a single ASCII-fast pass and returns UTF-16LE byte count.
/// NUL and invalid UTF-8 take precedence over CR/LF so DB loaders can distinguish corrupt bytes
/// (`InvalidDatabase`) from disallowed line breaks (`InvalidText`) without a second scan.
pub fn validateStorageText(value: []const u8, required: bool) error{ InvalidNul, InvalidText, InvalidUtf8, TextTooLong }!usize {
    var pos: usize = 0;
    var units: usize = 0;
    var has_non_ws = false;
    var has_newline = false;
    while (pos < value.len) {
        const b = value[pos];
        if (b < 0x80) {
            if (b == 0) return error.InvalidNul;
            if (b == '\r' or b == '\n') {
                has_newline = true;
                pos += 1;
                continue;
            }
            if (b != ' ' and b != '\t') has_non_ws = true;
            units += 1;
            pos += 1;
            continue;
        }
        has_non_ws = true;
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return error.InvalidUtf8;
        if (pos + seq_len > value.len) return error.InvalidUtf8;
        const cp = std.unicode.utf8Decode(value[pos .. pos + seq_len]) catch return error.InvalidUtf8;
        units += if (cp > 0xFFFF) 2 else 1;
        pos += seq_len;
    }
    if (has_newline or (required and !has_non_ws)) return error.InvalidText;
    if (units > max_utf16_units) return error.TextTooLong;
    return units * 2;
}

/// Validates text for literal keyboard injection (rejecting C0/DEL/C1 controls, invalid UTF-8,
/// and >16M UTF-16 code units) in a single ASCII-fast pass and returns UTF-16 code unit count.
pub fn validateInputTextUnits(value: []const u8) error{ TextContainsEditingKey, InvalidInputPayloadSize }!usize {
    var pos: usize = 0;
    var units: usize = 0;
    while (pos < value.len) {
        const b = value[pos];
        if (b < 0x80) {
            if (b <= 0x1F or b == 0x7F) return error.TextContainsEditingKey;
            units += 1;
            if (units > max_utf16_units) return error.InvalidInputPayloadSize;
            pos += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return error.TextContainsEditingKey;
        if (pos + seq_len > value.len) return error.TextContainsEditingKey;
        const cp = std.unicode.utf8Decode(value[pos .. pos + seq_len]) catch return error.TextContainsEditingKey;
        if (cp >= 0x80 and cp <= 0x9F) return error.TextContainsEditingKey;
        units += if (cp <= 0xFFFF) 1 else 2;
        if (units > max_utf16_units) return error.InvalidInputPayloadSize;
        pos += seq_len;
    }
    return units;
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
    try t.expect(!validIdentity("\xff"));
    try t.expectEqual(@as(usize, 8), try validateStorageText("あ👏a", true));
    try t.expectEqual(@as(usize, 0), try validateStorageText("", false));
    try t.expectEqual(@as(usize, 4), try validateStorageText(" \t", false));
    try t.expectError(error.InvalidText, validateStorageText(" \t", true));
    try t.expectError(error.InvalidText, validateStorageText("a\nb", true));
    try t.expectError(error.InvalidNul, validateStorageText("a\x00b", true));
    try t.expectError(error.InvalidUtf8, validateStorageText("a\n\xff", true));
    try t.expectError(error.InvalidNul, validateStorageText("a\n\x00", true));
    try t.expectError(error.InvalidUtf8, validateStorageText("\xf0\x80\x80\x80", true));
    try t.expectEqual(@as(usize, 4), try validateInputTextUnits("あ👏a"));
    try t.expectError(error.TextContainsEditingKey, validateInputTextUnits("a\tb"));
    try t.expectError(error.TextContainsEditingKey, validateInputTextUnits("a\u{0085}b"));
    try t.expectError(error.TextContainsEditingKey, validateInputTextUnits("\xff"));
}
