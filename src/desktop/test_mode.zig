const std = @import("std");
const win = @import("desktop_win").api;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Session = enum { all, headless, desktop, desktop_only };

pub fn parseSession(raw: []const u16) Session {
    if (eqlWide(raw, wide("headless"))) return .headless;
    if (eqlWide(raw, wide("desktop"))) return .desktop;
    if (eqlWide(raw, wide("desktop-only"))) return .desktop_only;
    return .all;
}

pub fn current() Session {
    var buffer: [32]u16 = undefined;
    const len = win.GetEnvironmentVariableW(wide("CHATPALETTE_TEST_SESSION"), &buffer, buffer.len);
    if (len == 0 or len >= buffer.len) return .all;
    return parseSession(buffer[0..len]);
}

fn eqlWide(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| if (ca != cb) return false;
    return true;
}

// Keep this guard at the start of each test named "desktop: ...".
pub fn requireDesktop() error{SkipZigTest}!void {
    if (current() == .headless) return error.SkipZigTest;
}

pub fn requireHeadless() error{SkipZigTest}!void {
    if (current() == .desktop_only) return error.SkipZigTest;
}

test "parseSession recognizes headless, desktop, desktop-only, and default all" {
    try requireHeadless();
    try std.testing.expectEqual(Session.headless, parseSession(wide("headless")));
    try std.testing.expectEqual(Session.desktop, parseSession(wide("desktop")));
    try std.testing.expectEqual(Session.desktop_only, parseSession(wide("desktop-only")));
    try std.testing.expectEqual(Session.all, parseSession(wide("")));
    try std.testing.expectEqual(Session.all, parseSession(wide("unknown")));
}
