//! Pure, Win32-free desktop core module enforced by `build.zig` (zero `win_abi_core` or `desktop_win` imports).
//! Holds pure interaction state policy and layout geometry logic shared across desktop UI and headless tests.
pub const interaction_state = @import("interaction_state.zig");
pub const layout = @import("layout.zig");
pub const ui_tokens = @import("ui_tokens.zig");
pub const ui_state = @import("ui_state.zig");
pub const danmaku_view = @import("danmaku_view.zig");
pub const library_view = @import("library_view.zig");

test {
    _ = interaction_state;
    _ = layout;
    _ = ui_tokens;
    _ = ui_state;
    _ = danmaku_view;
    _ = library_view;
}
