//! Unified desktop-session unit test suite combining GUI screen tests and interactive App tests
//! into a single binary (`chatpalette-desktop-tests`), eliminating redundant Debug recompilation
//! of `src/desktop/` in `zig build ci` and `zig build test`.
test {
    _ = @import("desktop_host_tests.zig");
    _ = @import("palette_tests.zig");
    _ = @import("management_tests.zig");
    _ = @import("screen_ui_tests.zig");
    _ = @import("app_desktop_lifecycle_tests.zig");
    _ = @import("app_desktop_reaction_tests.zig");
    _ = @import("app_desktop_channel_tests.zig");
}
