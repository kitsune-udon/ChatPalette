//! Pure, Win32-free desktop core module enforced by `build.zig` (zero `win_abi_core` or `desktop_win` imports).
//! Holds pure interaction state policy and layout geometry logic shared across desktop UI and headless tests.
pub const interaction_state = @import("interaction_state.zig");
pub const layout = @import("layout.zig");

test {
    _ = interaction_state;
    _ = layout;
}
