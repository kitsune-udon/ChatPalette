//! Shared JSON report schemas, validators, and test-case constants used by
//! `release`, `sandbox_browser`, `sandbox_package`, and integration tests.
const std = @import("std");
const files = @import("files.zig");
const process = @import("process.zig");

pub const browser_case_count: usize = 19;
pub const reaction_timing_case_name = "all reaction intervals and the random choice send exactly ten operations";

pub const BrowserCaseResult = struct {
    name: []const u8,
    passed: bool,
};

pub const BrowserFixtureReport = struct {
    passed: bool,
    failure: ?[]const u8 = null,
    cleanup_error: ?[]const u8 = null,
    sha256: []const u8,
    browser_exit: u32,
    second_browser_exit: u32,
    app_exit: u32,
    restarted_app_exit: u32,
    run: []const BrowserCaseResult,
};

pub const ImeState = struct {
    foreground: usize,
    focus: usize,
    layout: usize,
    microsoft_ime: bool,
    open: bool,
};

pub const ImeCounts = struct {
    enter_down: u32 = 0,
    enter_up: u32 = 0,
    carriage_or_line_feed: u32 = 0,
    open_status_notifications: u32 = 0,
};

pub const ImeReport = struct {
    passed: bool = false,
    probe: bool = false,
    failure: ?[]const u8 = null,
    restore_failure: ?[]const u8 = null,
    microsoft_ime_enabled: ?bool = null,
    active_before_is_microsoft: ?bool = null,
    original_profile_open: ?bool = null,
    profile_activation_hresult: ?i32 = null,
    owner_pid: ?u32 = null,
    window: ?usize = null,
    edit: ?usize = null,
    before_open: ?ImeState = null,
    closed_baseline: ?ImeState = null,
    opened: ?ImeState = null,
    after_insert: ?ImeState = null,
    expected_text: []const u8 = "",
    actual_text: ?[]const u8 = null,
    actual_utf16: ?[]const u16 = null,
    counts: ImeCounts = .{},
    restored_open: ?bool = null,
    restored_profile: ?bool = null,
    restored_original_open: ?bool = null,
};

pub const CleanInstallReport = struct {
    passed: bool = false,
    archive_sha256: ?files.HexDigest = null,
    expected_archive_sha256: ?files.HexDigest = null,
    executable_sha256: ?files.HexDigest = null,
    version: ?[]const u8 = null,
    scenario_process: ?process.Result = null,
    failure: ?[]const u8 = null,
};

pub const CleanInstallScenarioSummary = struct {
    passed: bool,
    checks: struct {
        initial_database_created: bool = false,
        saved_using_management: bool = false,
        restart_used_same_executable: bool = false,
        reopened_saved_item: bool = false,
    },

    pub fn allPassed(self: CleanInstallScenarioSummary) bool {
        return self.passed and
            self.checks.initial_database_created and
            self.checks.saved_using_management and
            self.checks.restart_used_same_executable and
            self.checks.reopened_saved_item;
    }
};

pub const ReleaseValidation = struct {
    Version: []const u8,
    Archive: []const u8 = "",
    ArchiveSHA256: []const u8,
    ExecutableSHA256: []const u8,
    ArchiveManifestSHA256: []const u8,
    SourceManifestSHA256: []const u8 = "",
    Verification: []const u8 = "",
};

pub fn validateBrowserReport(alloc: std.mem.Allocator, data: []const u8, expected_app: files.HexDigest) !void {
    const parsed = try std.json.parseFromSlice(BrowserFixtureReport, alloc, data, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const info = parsed.value;
    if (!info.passed or info.failure != null or info.cleanup_error != null or
        info.browser_exit != 0 or info.second_browser_exit != 0 or info.app_exit != 0 or
        info.restarted_app_exit != 0 or info.run.len != browser_case_count or
        !std.mem.eql(u8, info.sha256, &expected_app)) return error.BrowserFixtureEvidenceMismatch;
    var names = std.StringHashMap(void).init(alloc);
    defer names.deinit();
    for (info.run) |item| {
        if (!item.passed or item.name.len == 0 or (try names.getOrPut(item.name)).found_existing)
            return error.BrowserFixtureEvidenceMismatch;
    }
    if (!names.contains(reaction_timing_case_name))
        return error.BrowserFixtureEvidenceMismatch;
}

test "validateBrowserReport accepts complete single-process run and rejects non-zero exit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app_sha = files.hex(files.digest("app"));
    var cases: [browser_case_count]BrowserCaseResult = undefined;
    for (&cases, 0..) |*c, i| {
        c.* = .{
            .name = if (i == 0) reaction_timing_case_name else try std.fmt.allocPrint(alloc, "case-{d}", .{i}),
            .passed = true,
        };
    }
    const ok = BrowserFixtureReport{
        .passed = true,
        .sha256 = &app_sha,
        .browser_exit = 0,
        .second_browser_exit = 0,
        .app_exit = 0,
        .restarted_app_exit = 0,
        .run = &cases,
    };
    const ok_json = try std.json.Stringify.valueAlloc(alloc, ok, .{});
    try validateBrowserReport(alloc, ok_json, app_sha);

    var bad = ok;
    bad.restarted_app_exit = 1;
    const bad_json = try std.json.Stringify.valueAlloc(alloc, bad, .{});
    try std.testing.expectError(error.BrowserFixtureEvidenceMismatch, validateBrowserReport(alloc, bad_json, app_sha));
}
