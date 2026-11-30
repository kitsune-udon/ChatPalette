//! Lightweight headless desktop-core unit test suite (pure desktop logic without GUI screens).
test {
    _ = @import("test_mode.zig");
    _ = @import("host_bridge.zig");
    _ = @import("interaction_state.zig");
    _ = @import("layout.zig");
    _ = @import("shortcuts.zig");
    _ = @import("shortcut_draft.zig");
    _ = @import("operations.zig");
    _ = @import("palette_results.zig");
    _ = @import("reaction_registration.zig");
    _ = @import("window_shell.zig");
    _ = @import("virtual_list.zig");
    _ = @import("viewport.zig");
    _ = @import("diagnostics.zig");
    _ = @import("profile_choices.zig");
}
