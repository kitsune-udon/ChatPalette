//! Pure domain layer root — independent Zig module with zero OS/Win32/Storage/Desktop/Worker/IPC dependencies.
pub const browser = @import("browser.zig");
pub const json_check = @import("json_check.zig");
pub const reaction = @import("reaction.zig");
pub const shortcuts = @import("shortcuts.zig");
pub const spec_constants = @import("spec_constants");
pub const text = @import("text.zig");
pub const youtube = @import("youtube.zig");

comptime {
    if (shortcuts.action_count != spec_constants.shortcut_action_count) @compileError("shortcut_action_count mismatch");
    if (reaction.token_count != spec_constants.reaction_token_count) @compileError("reaction_token_count mismatch");
}

test {
    _ = browser;
    _ = json_check;
    _ = reaction;
    _ = shortcuts;
    _ = text;
    _ = youtube;
}
