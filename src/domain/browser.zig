const std = @import("std");
const spec_constants = @import("spec_constants");

const supported_names = [_][]const u8{
    "chrome",
    "msedge",
    "firefox",
    "brave",
    "opera",
    "vivaldi",
};

pub fn supported(name: []const u8) ?[]const u8 {
    for (supported_names) |canonical| {
        if (std.ascii.eqlIgnoreCase(name, canonical)) return canonical;
    }
    return null;
}

pub fn validName(value: []const u8) bool {
    if (value.len == 0 or value.len > spec_constants.max_browser_name_bytes or !std.ascii.isLower(value[0])) return false;
    for (value[1..]) |ch| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_' or ch == '-')) return false;
    }
    return true;
}

/// Extracts and lowercases the validated ASCII executable stem from a UTF-16 full path
/// (e.g. `C:\Program Files\...\brave.exe` -> `"brave"`) with zero heap allocation.
/// When `require_exe` is true, rejects paths not ending in `.exe` (case-insensitive).
pub fn fromExecutablePathUtf16(
    path: []const u16,
    out: *[spec_constants.max_browser_name_bytes]u8,
    require_exe: bool,
) ?[]const u8 {
    const start = if (std.mem.lastIndexOfScalar(u16, path, '\\')) |index| index + 1 else 0;
    const base = path[start..];
    const stem_wide = if (std.mem.lastIndexOfScalar(u16, base, '.')) |dot| blk: {
        const ext = base[dot + 1 ..];
        if (require_exe) {
            if (ext.len != 3 or
                std.ascii.toLower(@intCast(ext[0] & 0xFF)) != 'e' or ext[0] > 0x7F or
                std.ascii.toLower(@intCast(ext[1] & 0xFF)) != 'x' or ext[1] > 0x7F or
                std.ascii.toLower(@intCast(ext[2] & 0xFF)) != 'e' or ext[2] > 0x7F)
                return null;
        }
        break :blk base[0..dot];
    } else if (require_exe)
        return null
    else
        base;
    if (stem_wide.len == 0 or stem_wide.len > out.len) return null;
    for (stem_wide, 0..) |code, i| {
        if (code > 0x7F) return null;
        out[i] = std.ascii.toLower(@intCast(code));
    }
    const stem = out[0..stem_wide.len];
    if (!validName(stem)) return null;
    return stem;
}

pub fn supportedFromExecutablePathUtf16(path: []const u16) ?[]const u8 {
    var buf: [spec_constants.max_browser_name_bytes]u8 = undefined;
    const stem = fromExecutablePathUtf16(path, &buf, true) orelse return null;
    return supported(stem);
}

test "browser domain validates stems and paths" {
    for ([_][]const u8{ "chrome", "msedge", "firefox", "brave", "opera", "vivaldi" }) |name| {
        try std.testing.expectEqualStrings(name, supported(name).?);
        try std.testing.expect(validName(name));
    }
    try std.testing.expectEqualStrings("msedge", supported("MSEdge").?);
    try std.testing.expect(supported("chromedriver") == null);
    try std.testing.expect(supported("explorer") == null);
    try std.testing.expect(!validName("Chrome"));
    try std.testing.expect(!validName(""));

    const brave_path = std.unicode.utf8ToUtf16LeStringLiteral("C:\\Program Files\\BraveSoftware\\Brave-Browser\\Application\\Brave.EXE");
    try std.testing.expectEqualStrings("brave", supportedFromExecutablePathUtf16(brave_path).?);
    const non_exe = std.unicode.utf8ToUtf16LeStringLiteral("C:\\Temp\\brave.bat");
    try std.testing.expect(supportedFromExecutablePathUtf16(non_exe) == null);
    var stem_buf: [spec_constants.max_browser_name_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("brave", fromExecutablePathUtf16(non_exe, &stem_buf, false).?);
}
