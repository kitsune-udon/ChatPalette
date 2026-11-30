const std = @import("std");

pub const Browser = enum {
    unselected,
    chrome,
    msedge,
    firefox,
    brave,
    opera,
    vivaldi,

    pub fn fromName(name: ?[]const u8) Browser {
        return std.meta.stringToEnum(Browser, name orelse return .unselected) orelse .unselected;
    }

    pub fn label(self: Browser) []const u8 {
        return switch (self) {
            .unselected => "未選択",
            .chrome => "Chrome",
            .msedge => "Edge",
            .firefox => "Firefox",
            .brave => "Brave",
            .opera => "Opera",
            .vivaldi => "Vivaldi",
        };
    }
};

pub fn supported(name: []const u8) ?[]const u8 {
    for (std.meta.tags(Browser)) |browser| {
        if (browser == .unselected) continue;
        const canonical = @tagName(browser);
        if (std.ascii.eqlIgnoreCase(name, canonical)) return canonical;
    }
    return null;
}

pub fn validName(value: []const u8) bool {
    if (value.len == 0 or value.len > 64 or !std.ascii.isLower(value[0])) return false;
    for (value[1..]) |ch| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_' or ch == '-')) return false;
    }
    return true;
}

test "browser domain validates stems and labels" {
    for ([_][]const u8{ "chrome", "msedge", "firefox", "brave", "opera", "vivaldi" }) |name| {
        try std.testing.expectEqualStrings(name, supported(name).?);
        try std.testing.expect(validName(name));
    }
    try std.testing.expectEqualStrings("msedge", supported("MSEdge").?);
    try std.testing.expectEqualStrings("Edge", Browser.fromName("msedge").label());
    try std.testing.expect(supported("chromedriver") == null);
    try std.testing.expect(supported("explorer") == null);
    try std.testing.expect(!validName("Chrome"));
    try std.testing.expect(!validName(""));
}
