//! Aggregated headless unit test root for sibling standalone tools (`browser`, `benchmark`, `compare`).
//! Ensures `tools/browser.zig` (4 tests), `tools/benchmark.zig`, and `tools/compare.zig` always run in `test-tools` / CI / `freeze`.
test {
    _ = @import("browser_tool.zig");
    _ = @import("benchmark_tool.zig");
    _ = @import("compare_tool.zig");
}
