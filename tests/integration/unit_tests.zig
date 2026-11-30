//! Zero-`@cImport` headless integration unit test entrypoint (pure-Zig COM/TSF/IMM bindings).
test {
    _ = @import("browser_fixture/fixture_unit.zig");
    _ = @import("browser_fixture/cdp.zig");
    _ = @import("browser_fixture/win.zig");
    _ = @import("ime_profile.zig");
    _ = @import("transfer_test.zig");
}
