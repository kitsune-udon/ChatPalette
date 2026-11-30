const std = @import("std");
const transport = @import("worker_client");
const operations = @import("operations.zig");
const diagnostic = @import("diagnostics.zig");
const storage = @import("storage");
const frame = @import("worker_frame");

pub const Preparation = struct {
    mode: transport.Mode,
    target: usize,
    video: operations.VideoId,
    page: operations.PageToken,
    generation: u64,
    due: u64,
    committed: bool = false,
    browser: diagnostic.Browser = .unselected,
    started_at: ?u64 = null,

    pub fn saveCaptured(self: *Preparation, db: *storage.Store, payload: []const u8) !void {
        try db.saveRegistration(payload);
        self.committed = true;
    }

    pub fn retriesState(mode: transport.Mode, state: frame.State) bool {
        return mode == .reaction_capture and (state == .unsupported or state == .wrong_window);
    }
};

test "registration only retries reaction_capture misses" {
    try @import("test_mode.zig").requireHeadless();
    try std.testing.expect(Preparation.retriesState(.reaction_capture, .unsupported));
    try std.testing.expect(Preparation.retriesState(.reaction_capture, .wrong_window));
    try std.testing.expect(!Preparation.retriesState(.reaction_capture, .changed));
    try std.testing.expect(!Preparation.retriesState(.reaction_capture, .captured));
    try std.testing.expect(!Preparation.retriesState(.reaction_check, .unsupported));
    try std.testing.expect(!Preparation.retriesState(.reaction_check, .wrong_window));
}
