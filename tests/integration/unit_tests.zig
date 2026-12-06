//! Zero-`@cImport` headless integration unit test entrypoint.
test {
    _ = @import("browser_fixture/fixture_unit.zig");
    _ = @import("browser_fixture/cdp.zig");
    _ = @import("browser_fixture/win.zig");
    _ = @import("ime_profile.zig");
    _ = @import("harness.zig");
}
