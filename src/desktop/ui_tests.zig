//! Desktop GUI screen unit test suite (Palette, Management, Support, StatusTip, ReactionProgress, ReactionTimer).
//! Decoupled from `chatpalette-app-tests` so headless CI never compiles or skips 40+ Win32 screen tests.
test {
    _ = @import("palette_tests.zig");
    _ = @import("management_tests.zig");
    _ = @import("screen_ui_tests.zig");
}
