//! Pure domain logic (zero OS/Win32/FS/time/UI dependencies).
pub const browser = @import("browser.zig");
pub const reaction = @import("reaction.zig");
pub const shortcuts = @import("shortcuts.zig");
pub const text = @import("text.zig");
pub const youtube = @import("youtube.zig");

pub const json2_schema = @import("json2_schema.zig");

test {
    _ = browser;
    _ = reaction;
    _ = shortcuts;
    _ = text;
    _ = youtube;
}
