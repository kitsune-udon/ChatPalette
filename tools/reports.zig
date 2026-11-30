//! Shared JSON report schemas, validators, and test-case constants used by both integration
//! test producers and tool-side verifiers (`freeze`, `test_runner`, `sandbox_package`, `sandbox_browser`, `release`).
const std = @import("std");
const files = @import("files.zig");
const manifest = @import("manifest.zig");
const process = @import("process.zig");

pub const browser_case_count: usize = 22;
pub const reaction_timing_case_name = "all reaction intervals and the random choice send exactly ten operations";

pub const StartupExpectedTrial = struct {
    name: []const u8,
    exit_code: u32,
    folder: []const u8,
    must_be_ready: bool = false,
};

pub const startup_trials = [_]StartupExpectedTrial{
    .{ .name = "01-invalid-arguments", .exit_code = 1, .folder = "a" },
    .{ .name = "02-worker-mode", .exit_code = 1, .folder = "a", .must_be_ready = true },
    .{ .name = "03-smoke-a", .exit_code = 0, .folder = "a" },
    .{ .name = "04-smoke-b", .exit_code = 0, .folder = "b" },
    .{ .name = "05-quiet-a", .exit_code = 0, .folder = "a", .must_be_ready = true },
    .{ .name = "06-duplicate-quiet", .exit_code = 0, .folder = "a" },
    .{ .name = "07-recall-palette", .exit_code = 0, .folder = "a" },
    .{ .name = "08-other-quiet-rejected", .exit_code = 1, .folder = "b" },
    .{ .name = "09-other-normal-rejected", .exit_code = 1, .folder = "b" },
    .{ .name = "10-busy-smoke", .exit_code = 1, .folder = "a" },
    .{ .name = "11-other-smoke-rejected", .exit_code = 1, .folder = "b" },
    .{ .name = "12-check-rejection", .exit_code = 1, .folder = "a" },
    .{ .name = "13-quiet-b-after-exit", .exit_code = 0, .folder = "b", .must_be_ready = true },
    .{ .name = "14-other-quiet-reverse", .exit_code = 1, .folder = "a" },
    .{ .name = "15-corrupt-db-smoke", .exit_code = 1, .folder = "b" },
    .{ .name = "16-concurrent-quiet-first", .exit_code = 0, .folder = "a" },
    .{ .name = "17-concurrent-quiet-second", .exit_code = 0, .folder = "a" },
};

pub const StartupTrial = struct {
    name: []const u8,
    folder: []const u8,
    args: []const []const u8 = &.{},
    pid: ?u32 = null,
    exit_code: ?u32 = null,
    timed_out: bool = false,
    elapsed_ms: ?u64 = null,
    stdout_bytes: ?u64 = null,
    stderr_bytes: ?u64 = null,
    ready_ms: ?u64 = null,
    cleanup_error: ?[]const u8 = null,
};

pub const StartupReport = struct {
    pub const Trial = StartupTrial;
    passed: bool,
    failure: ?[]const u8,
    executable_sha256: ?[]const u8,
    database_a_sha256_before: ?[]const u8,
    database_a_sha256_after: ?[]const u8,
    database_b_sha256_before: ?[]const u8,
    database_b_sha256_after: ?[]const u8,
    invalid_database_sha256_before: ?[]const u8,
    invalid_database_sha256_after: ?[]const u8,
    invalid_arguments_leave_no_data: bool,
    worker_leaves_no_data: bool,
    same_folder_recalled_existing_palette: bool,
    rejected_launches_preserved_resident: bool,
    alternate_folder_startup_after_exit: bool,
    explicit_restart_replaced_resident: bool,
    concurrent_launch_kept_one_resident: bool,
    trials: []const StartupTrial,
};

pub const WorkerLifecycleReport = struct {
    passed: bool = false,
    failure: ?[]const u8 = null,
    executable_sha256: ?files.HexDigest = null,
    executable_sha256_after: ?files.HexDigest = null,
    acquisition_failures_checked: usize = 0,
    missing_pipe_exit: ?u32 = null,
    missing_event_exit: ?u32 = null,
    startup_failure: ?[]const u8 = null,
    failed_start_sequence: ?u64 = null,
    first_worker_pid: ?u32 = null,
    replacement_worker_pid: ?u32 = null,
    stopped_worker_exit: ?u32 = null,
    restart_cleanup: ?[]const u8 = null,
    oversized_request_cause: ?[]const u8 = null,
    oversized_request_cleanup: ?[]const u8 = null,
    timeout_cause: ?[]const u8 = null,
    timeout_cleanup: ?[]const u8 = null,
    timeout_ms: ?u64 = null,
    timeout_tick_count_ms: ?u64 = null,
    timeout_request_count: ?u64 = null,
    timeout_write_attempted: ?bool = null,
    in_flight_cause: ?[]const u8 = null,
    in_flight_cleanup: ?[]const u8 = null,
    recovery_sequence: ?u64 = null,
    registration_rejected_without_publication: bool = false,
    registration_recovered_on_same_process: bool = false,
    registration_reapplied_after_restart: bool = false,
    no_data_directory: bool = false,
};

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
    previous_worker_exit: u32,
    run: []const BrowserCaseResult,
};

pub const MinimumTrack = struct {
    pub const Size = struct { width: i32, height: i32 };

    window_dpi: u32,
    getminmaxinfo_px: Size,
    constrained_resize_px: Size,

    pub fn passed(self: MinimumTrack) bool {
        return self.window_dpi > 0 and self.getminmaxinfo_px.width > 0 and
            self.getminmaxinfo_px.height > 0 and
            self.getminmaxinfo_px.width == self.constrained_resize_px.width and
            self.getminmaxinfo_px.height == self.constrained_resize_px.height;
    }
};

fn allNestedBooleansTrue(value: anytype) bool {
    const T = @TypeOf(value);
    const info = @typeInfo(T);
    if (info != .@"struct") return true;
    inline for (info.@"struct".fields) |field| {
        if (field.type == bool) {
            if (!@field(value, field.name)) return false;
        } else if (@typeInfo(field.type) == .@"struct") {
            if (!allNestedBooleansTrue(@field(value, field.name))) return false;
        }
    }
    return true;
}

fn setAllNestedBooleans(ptr: anytype, val: bool) void {
    const T = @TypeOf(ptr.*);
    inline for (@typeInfo(T).@"struct".fields) |field| {
        if (field.type == bool) {
            @field(ptr.*, field.name) = val;
        } else if (@typeInfo(field.type) == .@"struct") {
            setAllNestedBooleans(&@field(ptr.*, field.name), val);
        }
    }
}

pub const TransferChecks = struct {
    pub const ProcessChecks = struct {
        executable_sha256: ?files.HexDigest = null,
        app_process: ?process.Result = null,
        first_app_pid: ?u32 = null,
        shortcut_restart_process: ?process.Result = null,
        shortcut_restart_pid: ?u32 = null,
    };

    pub const ShortcutChecks = struct {
        duplicate_rejected: bool = false,
        required_rejected: bool = false,
        discard_no_preserved_draft: bool = false,
        discard_yes_preserved_database: bool = false,
        chord_captured: bool = false,
        saved_and_reopened: bool = false,
        live_palette_uses_new_key: bool = false,
        rejected_draft_kept_live_key: bool = false,
        restarted_palette_uses_new_key: bool = false,
        keys_after_restart: bool = false,
        db_sha256: ?files.HexDigest = null,
        commit_failure_count: u32 = 0,
        commit_failure_notification: ?[]const u8 = null,
        commit_failure_kept_draft_and_db: bool = false,
        commit_failure_kept_live_key: bool = false,
        commit_retry_saved_retained_draft: bool = false,
        commit_retry_live_key: bool = false,
        equivalent_spelling_preserved: bool = false,
    };

    pub const EditorChecks = struct {
        rejection_preserved_draft: bool = false,
        commit_reloaded_once: bool = false,
        long_text_utf16_units: ?usize = null,
        long_text_reopened: bool = false,
        discard_no_preserved_draft_and_disabled_parent: bool = false,
        discard_yes_restored_parent: bool = false,
        long_change_saved_and_reopened: bool = false,
        undo_restored_long_text: bool = false,
        long_text_reloaded_after_exit: bool = false,
        management_native_typeahead_selected_identity: bool = false,
        link_without_browser_explains_failure: bool = false,
    };

    pub const ViewportChecks = struct {
        narrow_palette_reveals_tab_focus: bool = false,
        narrow_management_scrolls_to_actions: bool = false,
        palette_window_dpi: ?u32 = null,
        palette_minimum_track: ?MinimumTrack = null,
        management_minimum_track: ?MinimumTrack = null,
        shortcut_minimum_track: ?MinimumTrack = null,
        shortcut_wheel_pixels_per_notch: ?i32 = null,
        shortcut_focused_key_field_wheel_scrolled: bool = false,
        shortcut_wheel_reached_save_button: bool = false,
    };

    pub const IoChecks = struct {
        complete_export: bool = false,
        existing_export_refused: bool = false,
        picker_cancel_preserved: bool = false,
        invalid_json_refused: bool = false,
        declined_replacement_preserved: bool = false,
        import_confirmation_rejects_nested_transfer: bool = false,
        undo_remained_enabled_after_decline: ?bool = null,
        import_commit_failure_preserved_state: bool = false,
        import_commit_failure_backup_sha256: ?files.HexDigest = null,
        imported_database_verified: bool = false,
        import_reset_search_and_scope: bool = false,
        search_length_after_import: ?isize = null,
        editing_scope_after_import: ?isize = null,
        selected_row_before_import: ?i32 = null,
        selected_row_after_import: ?i32 = null,
        automatic_backup_verified: bool = false,
        restored_using_import: bool = false,
        source_json_unchanged: bool = false,
        db_before_cancel: ?files.HexDigest = null,
        db_after_cancel: ?files.HexDigest = null,
        export_sha256: ?files.HexDigest = null,
        backup_name: ?[]const u8 = null,
    };

    passed: bool = false,
    failure: ?[]const u8 = null,
    stage: []const u8 = "setup",
    process: ProcessChecks = .{},
    shortcuts: ShortcutChecks = .{},
    editor: EditorChecks = .{},
    viewport: ViewportChecks = .{},
    transfer: IoChecks = .{},

    pub fn allPassed(self: TransferChecks, expected_app: files.HexDigest) bool {
        const sha = self.process.executable_sha256 orelse return false;
        const app_proc = self.process.app_process orelse return false;
        const restart_proc = self.process.shortcut_restart_process orelse return false;
        const palette_track = self.viewport.palette_minimum_track orelse return false;
        const management_track = self.viewport.management_minimum_track orelse return false;
        const shortcut_track = self.viewport.shortcut_minimum_track orelse return false;
        const wheel_px = self.viewport.shortcut_wheel_pixels_per_notch orelse return false;
        const commit_notice = self.shortcuts.commit_failure_notification orelse return false;
        const before_cancel = self.transfer.db_before_cancel orelse return false;
        const after_cancel = self.transfer.db_after_cancel orelse return false;
        const backup = self.transfer.backup_name orelse return false;

        // Recursively reflect over every boolean check field across all sub-structs so newly added flags can never be forgotten.
        if (!allNestedBooleansTrue(self)) return false;
        if (self.failure != null or !std.mem.eql(u8, &sha, &expected_app)) return false;
        if (!app_proc.passed() or !restart_proc.passed()) return false;
        if ((self.process.first_app_pid orelse 0) == 0 or (self.process.shortcut_restart_pid orelse 0) == 0) return false;
        if ((self.viewport.palette_window_dpi orelse 0) == 0 or (self.editor.long_text_utf16_units orelse 0) == 0) return false;
        if (self.shortcuts.db_sha256 == null or self.transfer.import_commit_failure_backup_sha256 == null or self.transfer.export_sha256 == null) return false;
        if (!std.mem.eql(u8, &before_cancel, &after_cancel) or backup.len == 0) return false;
        if (!(self.transfer.undo_remained_enabled_after_decline orelse false)) return false;
        if (!palette_track.passed() or !management_track.passed() or !shortcut_track.passed() or wheel_px <= 0) return false;
        return self.shortcuts.commit_failure_count == 2 and std.mem.eql(u8, commit_notice, "DatabaseLocked");
    }

    pub fn testFixture(hash: files.HexDigest) TransferChecks {
        const ok_proc: process.Result = .{ .exit_code = 0, .timed_out = false, .stderr_bytes = 0, .elapsed_ms = 12 };
        const ok_track: MinimumTrack = .{
            .window_dpi = 96,
            .getminmaxinfo_px = .{ .width = 360, .height = 500 },
            .constrained_resize_px = .{ .width = 360, .height = 500 },
        };
        var full: TransferChecks = .{
            .process = .{
                .executable_sha256 = hash,
                .app_process = ok_proc,
                .first_app_pid = 100,
                .shortcut_restart_process = ok_proc,
                .shortcut_restart_pid = 200,
            },
            .shortcuts = .{
                .db_sha256 = hash,
                .commit_failure_count = 2,
                .commit_failure_notification = "DatabaseLocked",
            },
            .editor = .{
                .long_text_utf16_units = 30000,
            },
            .viewport = .{
                .palette_window_dpi = 96,
                .palette_minimum_track = ok_track,
                .management_minimum_track = ok_track,
                .shortcut_minimum_track = ok_track,
                .shortcut_wheel_pixels_per_notch = 40,
            },
            .transfer = .{
                .undo_remained_enabled_after_decline = true,
                .import_commit_failure_backup_sha256 = hash,
                .db_before_cancel = hash,
                .db_after_cancel = hash,
                .export_sha256 = hash,
                .backup_name = "settings.db.before-import.json",
            },
        };
        setAllNestedBooleans(&full, true);
        return full;
    }
};

pub const TransferReport = struct {
    passed: bool,
    checks: TransferChecks,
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
    checks: struct { diagnostic_clipboard_sha256: ?files.HexDigest },
};

pub const ReleaseValidation = struct {
    Version: []const u8,
    Archive: []const u8 = "",
    ArchiveSHA256: []const u8,
    ExecutableSHA256: []const u8,
    ArchiveManifestSHA256: []const u8,
    SourceManifestSHA256: []const u8 = "",
    Verification: []const u8 = "",
    TestEvidenceManifestSHA256: ?files.HexDigest = null,
};

pub const UpgradeRollbackPhase = enum {
    verify_baseline,
    verify_candidate,
    baseline_registration,
    back_up_baseline,
    candidate_save,
    candidate_restart,
    restore_backup,
    restored_baseline_start,
    verify_preservation,
    cleanup,
    complete,
};

pub const UpgradeRollbackArchive = struct {
    version: ?[]const u8 = null,
    expected_sha256: ?files.HexDigest = null,
    sha256: ?files.HexDigest = null,
    executable_sha256: ?files.HexDigest = null,
};

pub const UpgradeRollbackTrial = struct {
    phase: UpgradeRollbackPhase,
    result: process.Result,
};

pub const UpgradeRollbackReport = struct {
    passed: bool = false,
    phase: UpgradeRollbackPhase = .verify_baseline,
    failure: ?[]const u8 = null,
    baseline: UpgradeRollbackArchive = .{},
    candidate: UpgradeRollbackArchive = .{},
    trials: []const UpgradeRollbackTrial = &.{},
    baseline_database_sha256: ?files.HexDigest = null,
    updated_database_sha256: ?files.HexDigest = null,
    restored_database_sha256: ?files.HexDigest = null,
    original_and_backup_preserved: bool = false,
    updated_data_preserved: bool = false,

    pub fn allPassed(self: UpgradeRollbackReport, expected_baseline: files.HexDigest, expected_candidate: files.HexDigest) bool {
        const base_sha = self.baseline.sha256 orelse return false;
        const base_expected = self.baseline.expected_sha256 orelse return false;
        const base_exe = self.baseline.executable_sha256 orelse return false;
        const cand_sha = self.candidate.sha256 orelse return false;
        const cand_expected = self.candidate.expected_sha256 orelse return false;
        const cand_exe = self.candidate.executable_sha256 orelse return false;
        const base_db = self.baseline_database_sha256 orelse return false;
        const updated_db = self.updated_database_sha256 orelse return false;
        const restored_db = self.restored_database_sha256 orelse return false;
        if (!self.passed or self.phase != .complete or self.failure != null or
            !self.original_and_backup_preserved or !self.updated_data_preserved) return false;
        if (!std.mem.eql(u8, &base_sha, &expected_baseline) or !std.mem.eql(u8, &base_expected, &expected_baseline) or
            !std.mem.eql(u8, &cand_sha, &expected_candidate) or !std.mem.eql(u8, &cand_expected, &expected_candidate) or
            !files.validHexDigest(&base_exe) or !files.validHexDigest(&cand_exe)) return false;
        if (!files.validHexDigest(&base_db) or !files.validHexDigest(&updated_db) or !files.validHexDigest(&restored_db) or
            !std.mem.eql(u8, &base_db, &restored_db) or std.mem.eql(u8, &base_db, &updated_db)) return false;
        const expected_phases = [_]UpgradeRollbackPhase{
            .baseline_registration,
            .candidate_save,
            .candidate_restart,
            .restored_baseline_start,
        };
        if (self.trials.len != expected_phases.len) return false;
        for (self.trials, expected_phases) |trial, expected_phase| {
            if (trial.phase != expected_phase or !trial.result.passed()) return false;
        }
        return true;
    }
};

fn unchangedDigest(before: ?[]const u8, after: ?[]const u8) bool {
    const left = before orelse return false;
    const right = after orelse return false;
    return files.validHexDigest(left) and std.mem.eql(u8, left, right);
}

pub fn validateStartup(report: StartupReport, app_sha: files.HexDigest) !void {
    if (!std.mem.eql(u8, report.executable_sha256 orelse "", &app_sha)) return error.StartupTestExecutableMismatch;
    if (!report.passed or report.failure != null or !report.invalid_arguments_leave_no_data or
        !report.worker_leaves_no_data or !report.same_folder_recalled_existing_palette or
        !report.rejected_launches_preserved_resident or !report.alternate_folder_startup_after_exit or
        !report.explicit_restart_replaced_resident or !report.concurrent_launch_kept_one_resident or
        !unchangedDigest(report.database_a_sha256_before, report.database_a_sha256_after) or
        !unchangedDigest(report.database_b_sha256_before, report.database_b_sha256_after) or
        !unchangedDigest(report.invalid_database_sha256_before, report.invalid_database_sha256_after) or
        report.trials.len != startup_trials.len) return error.StartupTestsIncomplete;

    for (report.trials, startup_trials) |trial, expected| {
        if (!std.mem.eql(u8, trial.name, expected.name) or !std.mem.eql(u8, trial.folder, expected.folder) or
            (trial.pid orelse 0) == 0 or (trial.exit_code orelse return error.StartupTestsIncomplete) != expected.exit_code or
            trial.timed_out or trial.cleanup_error != null) return error.StartupTestsIncomplete;
        if (expected.must_be_ready and trial.ready_ms == null) return error.StartupTestsIncomplete;
    }
}

pub fn validateStartupBytes(alloc: std.mem.Allocator, data: []const u8, app_sha: files.HexDigest) !void {
    const parsed = try std.json.parseFromSliceLeaky(StartupReport, alloc, data, .{ .ignore_unknown_fields = true });
    try validateStartup(parsed, app_sha);
}

pub fn validateTransferReport(alloc: std.mem.Allocator, data: []const u8, expected_app: files.HexDigest) !void {
    const info = try std.json.parseFromSliceLeaky(TransferReport, alloc, data, .{ .ignore_unknown_fields = true });
    if (!info.passed or !info.checks.allPassed(expected_app))
        return error.TransferEvidenceMismatch;
}

pub fn validateWorkerLifecycle(alloc: std.mem.Allocator, data: []const u8, expected: files.HexDigest, expected_acquisition_failures: usize) !void {
    const observed = try std.json.parseFromSliceLeaky(WorkerLifecycleReport, alloc, data, .{ .ignore_unknown_fields = true });
    const before = observed.executable_sha256 orelse return error.WorkerLifecycleEvidenceMismatch;
    const after = observed.executable_sha256_after orelse return error.WorkerLifecycleEvidenceMismatch;
    const first_pid = observed.first_worker_pid orelse return error.WorkerLifecycleEvidenceMismatch;
    const replacement_pid = observed.replacement_worker_pid orelse return error.WorkerLifecycleEvidenceMismatch;
    if (!observed.passed or observed.failure != null or
        first_pid == 0 or replacement_pid == 0 or first_pid == replacement_pid or
        observed.oversized_request_cause == null or observed.timeout_cause == null or
        observed.in_flight_cause == null or (observed.recovery_sequence orelse 0) == 0 or
        observed.acquisition_failures_checked != expected_acquisition_failures or !observed.no_data_directory or
        !observed.registration_rejected_without_publication or !observed.registration_recovered_on_same_process or
        !observed.registration_reapplied_after_restart or
        !std.mem.eql(u8, &before, &expected) or
        !std.mem.eql(u8, &after, &expected)) return error.WorkerLifecycleEvidenceMismatch;
}

pub fn validateBrowserReport(alloc: std.mem.Allocator, data: []const u8, expected_app: files.HexDigest) !void {
    const info = try std.json.parseFromSliceLeaky(BrowserFixtureReport, alloc, data, .{ .ignore_unknown_fields = true });
    if (!info.passed or info.failure != null or info.cleanup_error != null or
        info.browser_exit != 0 or info.second_browser_exit != 0 or info.app_exit != 0 or
        info.restarted_app_exit != 0 or info.previous_worker_exit != 1 or info.run.len != browser_case_count or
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

pub fn validateImeReport(alloc: std.mem.Allocator, data: []const u8) !void {
    const info = try std.json.parseFromSliceLeaky(ImeReport, alloc, data, .{ .ignore_unknown_fields = true });
    const opened = info.opened orelse return error.ImeEvidenceMismatch;
    const after_insert = info.after_insert orelse return error.ImeEvidenceMismatch;
    const actual_text = info.actual_text orelse return error.ImeEvidenceMismatch;
    if (!info.passed or info.probe or info.failure != null or info.restore_failure != null or
        !opened.microsoft_ime or !opened.open or
        !after_insert.microsoft_ime or after_insert.open or
        info.expected_text.len == 0 or !std.mem.eql(u8, actual_text, info.expected_text) or
        info.counts.enter_down != 0 or info.counts.enter_up != 0 or info.counts.carriage_or_line_feed != 0 or
        !(info.restored_open orelse false) or !(info.restored_profile orelse false) or !(info.restored_original_open orelse false))
        return error.ImeEvidenceMismatch;
}

pub const SkipPolicy = manifest.SkipPolicy;

// This is the Zig 0.15.2 terminal runner's non-TTY format. Keep the raw log for audit.
pub fn unitTestNames(alloc: std.mem.Allocator, log: []const u8) ![]const []const u8 {
    return unitTestNamesWithPolicy(alloc, log, .none);
}

pub fn unitTestNamesWithPolicy(alloc: std.mem.Allocator, log: []const u8, policy: SkipPolicy) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(alloc);
    var unique: std.StringHashMapUnmanaged(void) = .empty;
    defer unique.deinit(alloc);
    var total: usize = 0;
    var skipped: usize = 0;
    var summary = false;
    var awaiting_ok = false;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (summary) return error.InvalidUnitTestLog;
        if (std.mem.startsWith(u8, line, "All ") and std.mem.endsWith(u8, line, " tests passed.")) {
            const count = std.fmt.parseInt(usize, line["All ".len .. line.len - " tests passed.".len], 10) catch
                return error.InvalidUnitTestLog;
            if (awaiting_ok or skipped != 0 or count == 0 or count != names.items.len or count != total)
                return error.InvalidUnitTestLog;
            summary = true;
            continue;
        }
        if (policy != .none and std.mem.endsWith(u8, line, " skipped; 0 failed.")) {
            const mid = std.mem.indexOf(u8, line, " passed; ") orelse return error.InvalidUnitTestLog;
            const passed_count = std.fmt.parseInt(usize, line[0..mid], 10) catch return error.InvalidUnitTestLog;
            const skipped_part = line[mid + " passed; ".len .. line.len - " skipped; 0 failed.".len];
            const skipped_count = std.fmt.parseInt(usize, skipped_part, 10) catch return error.InvalidUnitTestLog;
            if (awaiting_ok or passed_count == 0 or skipped_count == 0 or
                passed_count != names.items.len or skipped_count != skipped or passed_count + skipped_count != total)
                return error.InvalidUnitTestLog;
            summary = true;
            continue;
        }
        if (awaiting_ok) {
            if (std.mem.eql(u8, line, "OK")) awaiting_ok = false;
            continue;
        }
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse return error.InvalidUnitTestLog;
        const slash = std.mem.indexOfScalar(u8, line[0..space], '/') orelse return error.InvalidUnitTestLog;
        const number = std.fmt.parseInt(usize, line[0..slash], 10) catch return error.InvalidUnitTestLog;
        const size = std.fmt.parseInt(usize, line[slash + 1 .. space], 10) catch return error.InvalidUnitTestLog;
        if (total == 0) total = size;
        if (size != total or number != names.items.len + skipped + 1 or number > total) return error.InvalidUnitTestLog;
        const printed = line[space + 1 ..];
        const separator = std.mem.indexOf(u8, printed, "...") orelse return error.InvalidUnitTestLog;
        const name = printed[0..separator];
        const tail = printed[separator + 3 ..];
        if (name.len == 0 or std.mem.startsWith(u8, tail, "FAIL"))
            return error.InvalidUnitTestLog;
        const key = try unique.getOrPut(alloc, name);
        if (key.found_existing) return error.InvalidUnitTestLog;
        if (std.mem.eql(u8, tail, "SKIP")) {
            if (!policy.allows(name)) return error.InvalidUnitTestLog;
            skipped += 1;
            continue;
        }
        if (std.mem.startsWith(u8, tail, "SKIP")) return error.InvalidUnitTestLog;
        try names.append(alloc, name);
        awaiting_ok = !std.mem.eql(u8, tail, "OK");
    }
    if (!summary) return error.InvalidUnitTestLog;
    return names.toOwnedSlice(alloc);
}

pub fn validateSandbox(alloc: std.mem.Allocator, bytes: []const u8, expected: files.HexDigest) !void {
    const Report = struct {
        passed: bool,
        result: ?process.Result,
        input_matches: bool,
        executable_sha256: ?[]const u8,
        failure: ?[]const u8,
    };
    const report = try std.json.parseFromSliceLeaky(Report, alloc, bytes, .{ .ignore_unknown_fields = true });
    if (!std.mem.eql(u8, report.executable_sha256 orelse "", &expected)) return error.SandboxTestExecutableMismatch;
    if (!report.input_matches or !report.passed or report.failure != null or
        !(report.result orelse return error.SandboxTestsIncomplete).passed()) return error.SandboxTestsIncomplete;
}

test "Zig release test evidence requires every named test and its all-pass summary" {
    const alloc = std.testing.allocator;
    const names = try unitTestNames(alloc, "1/2 main.test_0...OK\r\n2/2 unit.test.example...[test] log\r\nmore text\r\nOK\r\nAll 2 tests passed.\r\n");
    defer alloc.free(names);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("unit.test.example", names[1]);
    for ([_][]const u8{
        "All 0 tests passed.\n",
        "1/1 main.test_0...SKIP\nAll 1 tests passed.\n",
        "1/2 main.test_0...OK\nAll 1 tests passed.\n",
        "1/1 main.test_0...\nAll 1 tests passed.\n",
        "1/1 main.test_0...OK\nAll 1 tests passed.\n1 tests leaked memory.\n",
        "1/2 main.test_0...OK\n2/2 main.test_0...OK\nAll 2 tests passed.\n",
    }) |invalid| try std.testing.expectError(error.InvalidUnitTestLog, unitTestNames(alloc, invalid));

    const headless = try unitTestNamesWithPolicy(
        alloc,
        "1/2 main.test.headless...OK\n2/2 desktop.main.test.desktop: ui...SKIP\n1 passed; 1 skipped; 0 failed.\n",
        .desktop_only,
    );
    defer alloc.free(headless);
    try std.testing.expectEqual(@as(usize, 1), headless.len);
    try std.testing.expectEqualStrings("main.test.headless", headless[0]);
    try std.testing.expectError(
        error.InvalidUnitTestLog,
        unitTestNamesWithPolicy(alloc, "1/2 main.test.headless...SKIP\n2/2 desktop.main.test.desktop: ui...OK\n1 passed; 1 skipped; 0 failed.\n", .desktop_only),
    );
    try std.testing.expectError(
        error.InvalidUnitTestLog,
        unitTestNamesWithPolicy(alloc, "1/2 main.test.headless...OK\n2/2 desktop.main.test.desktop: ui...SKIP\n1 passed; 1 skipped; 1 failed.\n", .desktop_only),
    );
}

test "TransferChecks.allPassed reflects over every nested boolean field" {
    const app_sha: files.HexDigest = @splat('a');
    const full = TransferChecks.testFixture(app_sha);
    try std.testing.expect(full.allPassed(app_sha));

    inline for (@typeInfo(TransferChecks).@"struct".fields) |field| {
        if (field.type == bool) {
            var broken = full;
            @field(broken, field.name) = false;
            try std.testing.expect(!broken.allPassed(app_sha));
        } else if (@typeInfo(field.type) == .@"struct") {
            inline for (@typeInfo(field.type).@"struct".fields) |sub| {
                if (sub.type == bool) {
                    var broken = full;
                    @field(@field(broken, field.name), sub.name) = false;
                    try std.testing.expect(!broken.allPassed(app_sha));
                }
            }
        }
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const valid_json = try std.json.Stringify.valueAlloc(alloc, TransferReport{ .passed = true, .checks = full }, .{});
    try validateTransferReport(alloc, valid_json, app_sha);
    const failed_json = try std.json.Stringify.valueAlloc(alloc, TransferReport{ .passed = false, .checks = full }, .{});
    try std.testing.expectError(error.TransferEvidenceMismatch, validateTransferReport(alloc, failed_json, app_sha));
}
