const std = @import("std");
const ui_contract = @import("ui_contract");
const windows = @import("desktop_win");
const core = windows.core;
const win = windows.api;
const worker_mod = @import("worker");
const automation = worker_mod.win_api;
const support = @import("tool_support");
const files = support.files;
const process = support.process;
const reports = support.reports;
const toolhelp = core.tools;
const storage = @import("storage");
const harness = @import("harness.zig");
const test_abi = @import("test_win_abi.zig");
const tracing = @import("clean_install_trace.zig");
const Owned = tracing.Owned;
const ManagementId = ui_contract.ManagementId;
const JobPids = test_abi.JobPids;

const allocator = windows.heap;
const executable = support.manifest.app_name;
const item_name = "クリーン展開の合成弾幕🎉";
const item_text = "最初の保存と再起動後の再読を確認";

const Observation = struct {
    role: []const u8,
    pid: u32,
    executable_path: []const u8,
    modules: []const []const u8,
    exit_code: ?u32 = null,
};

const Report = struct {
    passed: bool = false,
    failure: ?[]const u8 = null,
    initial_database_created: bool = false,
    saved_using_management: bool = false,
    restart_used_same_executable: bool = false,
    reopened_saved_item: bool = false,
    worker_reply_state: ?[]const u8 = null,
    desktop_job_total_processes: ?u32 = null,
    desktop_job_active_processes_after_exit: ?u32 = null,
    job_total_processes: ?u32 = null,
    job_active_processes_after_test: ?u32 = null,
    unexpected_module: ?[]const u8 = null,
    module_snapshot_retries: u32 = 0,
    module_snapshot_error: ?u32 = null,
    module_observation_failed_role: ?[]const u8 = null,
    ambient_text_service: ?[]const u8 = null,
    additional_job_processes: []const []const u8 = &.{},
    database_sha256_after_save: ?files.HexDigest = null,
    database_sha256_after_reopen: ?files.HexDigest = null,
};

comptime {
    const SummaryChecks = @FieldType(reports.CleanInstallScenarioSummary, "checks");
    for (@typeInfo(SummaryChecks).@"struct".fields) |field| {
        if (!@hasField(Report, field.name)) {
            @compileError("clean_install_scenario.Report missing required summary field: " ++ field.name);
        }
        if (@FieldType(Report, field.name) != field.type) {
            @compileError("clean_install_scenario.Report field type mismatch for: " ++ field.name);
        }
    }
}

pub fn run(scratch: std.mem.Allocator, installed: []const u8, output: []const u8, expected_sha: []const u8) !void {
    var in_job: win.BOOL = 0;
    if (test_abi.IsProcessInJob(test_abi.GetCurrentProcess(), null, &in_job) == 0 or in_job == 0) return error.ExpectedOwnedTestJob;
    var observations: std.ArrayList(Observation) = .empty;
    var desktop_creations: []const tracing.Creation = &.{};
    var report: Report = .{};
    exercise(scratch, installed, expected_sha, &report, &observations, &desktop_creations) catch |failure| {
        report.failure = @errorName(failure);
    };
    report.passed = report.failure == null;
    try process.saveResult(allocator, output, .{ .passed = report.passed, .checks = report, .processes = observations.items, .desktop_process_creations = desktop_creations });
    if (report.failure != null) return error.ScenarioFailed;
}

fn exercise(scratch: std.mem.Allocator, installed: []const u8, expected_sha: []const u8, report: *Report, observations: *std.ArrayList(Observation), desktop_creations: *[]const tracing.Creation) !void {
    var directory = try std.fs.cwd().openDir(installed, .{});
    defer directory.close();
    if (!try files.isAbsent(directory, "data")) return error.InstallationNotEmpty;
    const actual_sha = files.hex(try files.readDigest(directory, executable));
    if (!std.mem.eql(u8, &actual_sha, expected_sha)) return error.UnexpectedExecutableHash;
    const exe = try std.fs.path.join(scratch, &.{ installed, executable });
    const exe_w = try std.unicode.utf8ToUtf16LeAllocZ(scratch, exe);
    const title = try harness.hostTitle(scratch, installed);
    const windows_root = try windowsDirectory(scratch);
    // Measure the two real desktop launches in their own nested Job. This
    // excludes processes used by UI Automation and the verification supervisor.
    const desktop_job = core.CreateJobObjectW(null, null) orelse return error.CannotCreateDesktopJob;
    defer _ = core.CloseHandle(desktop_job);
    var trace: tracing.Trace = .{
        .exe = exe_w,
        .command = try std.unicode.utf8ToUtf16LeAllocZ(scratch, try std.fmt.allocPrint(scratch, "\"{s}\"", .{exe})),
        .cwd = try std.unicode.utf8ToUtf16LeAllocZ(scratch, installed),
        .job = desktop_job,
    };
    defer trace.deinit();
    const first = try trace.start();
    const host = try harness.waitWindowWatched(ui_contract.instance_class, title, first.pid, first.handle);
    _ = try harness.waitWindowWatched(ui_contract.palette_class, null, first.pid, first.handle);
    const first_slot = try observe(scratch, observations, report, "first-desktop", first, desktop_job, exe, windows_root);
    const db_path = try std.fs.path.join(scratch, &.{ installed, "data", "settings.json" });
    const created = try directory.statFile("data/settings.json");
    if (created.kind != .file or created.size == 0) return error.InitialDatabaseNotCreated;
    try requireItems(db_path, false);
    report.initial_database_created = true;

    const manager = try harness.management(host, first.pid);
    try harness.click(manager, @intFromEnum(ManagementId.add));
    const editor = try harness.waitWindowWatched(ui_contract.management_editor_class, null, first.pid, first.handle);
    try harness.setText(try harness.control(editor, @intFromEnum(ManagementId.name)), item_name);
    try harness.setText(try harness.control(editor, @intFromEnum(ManagementId.body)), item_text);
    try harness.click(editor, win.IDOK);
    try harness.waitClosedWatched(editor, first.pid, first.handle);
    try countManagementRows(manager, 1);
    try requireItems(db_path, true);
    report.saved_using_management = true;
    report.database_sha256_after_save = files.hex(try files.readDigest(directory, "data/settings.json"));

    try menuExit(manager, first, "アプリを再起動");
    observations.items[first_slot].exit_code = try harness.waitExitCode(first.handle, harness.step_timeout_ms, 0);

    const replacement = try harness.waitWindow(ui_contract.instance_class, title, null);
    const restarted = try openProcess(replacement);
    defer _ = core.CloseHandle(restarted.handle);
    if (first.pid == restarted.pid) return error.RestartReusedOriginalProcess;
    _ = try harness.waitWindowWatched(ui_contract.palette_class, null, restarted.pid, restarted.handle);
    const restarted_slot = try observe(scratch, observations, report, "restarted-desktop", restarted, desktop_job, exe, windows_root);
    report.restart_used_same_executable = true;
    const reopened = try harness.management(replacement, restarted.pid);
    try countManagementRows(reopened, 1);
    try requireItems(db_path, true);
    try menuExit(reopened, restarted, "終了");
    observations.items[restarted_slot].exit_code = try harness.waitExitCode(restarted.handle, harness.step_timeout_ms, 0);
    report.database_sha256_after_reopen = files.hex(try files.readDigest(directory, "data/settings.json"));
    if (!std.mem.eql(u8, &report.database_sha256_after_save.?, &report.database_sha256_after_reopen.?)) return error.ReopenChangedDatabase;
    report.reopened_saved_item = true;

    const desktop_accounting = try waitJobDrain(desktop_job);
    report.desktop_job_total_processes = desktop_accounting.TotalProcesses;
    report.desktop_job_active_processes_after_exit = desktop_accounting.ActiveProcesses;
    const traced = try trace.finish();
    const creations = try scratch.alloc(tracing.Creation, traced.len);
    for (creations, traced) |*output_entry, entry| {
        output_entry.* = .{ .pid = entry.pid, .image = try scratch.dupe(u8, entry.image) };
    }
    desktop_creations.* = creations;
    if (desktop_accounting.TotalProcesses != creations.len or desktop_accounting.ActiveProcesses != 0)
        return error.DesktopJobTraceIncomplete;
    if (creations.len != 2 or creations[0].pid != first.pid or creations[1].pid != restarted.pid)
        return error.UnexpectedDesktopJobProcesses;

    try probeWorker(scratch, report);
    const accounting = try jobAccounting(null);
    report.job_total_processes = accounting.TotalProcesses;
    report.job_active_processes_after_test = accounting.ActiveProcesses;
    report.additional_job_processes = try additionalJobProcesses(scratch);
    if (report.additional_job_processes.len > 1) return error.UnexpectedJobProcesses;
    const console_host = try std.fmt.allocPrint(scratch, "{s}System32\\conhost.exe", .{windows_root});
    for (report.additional_job_processes) |path| {
        if (!std.ascii.eqlIgnoreCase(path, console_host)) return error.UnexpectedJobProcesses;
    }
    // Remaining processes in this outer Job may only be the supervisor and its
    // Windows console host. The nested Job independently counts desktop launches.
    const system_process_count: u32 = @intCast(report.additional_job_processes.len);
    if (accounting.ActiveProcesses != 1 + system_process_count)
        return error.UnexpectedJobProcesses;
}

fn jobAccounting(job: win.HANDLE) !core.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION {
    var accounting: core.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = undefined;
    if (core.QueryInformationJobObject(job, core.JobObjectBasicAccountingInformation, &accounting, @sizeOf(@TypeOf(accounting)), null) == 0)
        return error.MissingJobAccounting;
    return accounting;
}

fn waitJobDrain(job: win.HANDLE) !core.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION {
    const Ctx = struct {
        job: win.HANDLE,
        fn probe(ctx: @This()) !?core.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION {
            const acc = try jobAccounting(ctx.job);
            return if (acc.ActiveProcesses == 0) acc else null;
        }
    };
    return harness.pollUntil(
        core.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION,
        2000,
        harness.default_poll_ms,
        error.DesktopJobTraceIncomplete,
        null,
        Ctx{ .job = job },
        Ctx.probe,
    ) catch |err| switch (err) {
        error.DesktopJobTraceIncomplete => return jobAccounting(job),
        else => return err,
    };
}

fn requireItems(db_path: []const u8, expected: bool) !void {
    // Load through the production JSON2 storage decoder for durable verification.
    var opened = try storage.Store.openAndLoad(allocator, db_path);
    defer opened.store.close();
    defer opened.snapshot.deinit();
    const rows = opened.snapshot.data.shared_items;
    if (opened.snapshot.data.profiles.len != 0 or opened.snapshot.data.registrations.len != 0) return error.UnexpectedInitialData;
    if (rows.len != @intFromBool(expected)) return error.UnexpectedItemCount;
    if (expected and (!std.mem.eql(u8, rows[0].name, item_name) or !std.mem.eql(u8, rows[0].text, item_text)))
        return error.SavedItemMismatch;
}

fn openProcess(window: win.HWND) !Owned {
    const pid = harness.windowPid(window);
    if (pid == 0) return error.MissingWindowProcess;
    const handle = core.OpenProcess(core.PROCESS_QUERY_LIMITED_INFORMATION | core.SYNCHRONIZE, 0, pid) orelse return error.CannotOpenProductProcess;
    errdefer _ = core.CloseHandle(handle);
    if (harness.windowPid(window) != pid) return error.ProductWindowOwnerChanged;
    return .{ .handle = handle, .pid = pid };
}

fn observe(scratch: std.mem.Allocator, observations: *std.ArrayList(Observation), report: *Report, role: []const u8, owned: Owned, job: win.HANDLE, path: []const u8, windows_root: []const u8) !usize {
    const pids = try jobPids(job);
    if (std.mem.indexOfScalar(usize, pids.pids[0..pids.len], owned.pid) == null) return error.ForeignProductProcess;
    const image = try harness.processImage(scratch, owned.handle);
    if (!std.ascii.eqlIgnoreCase(image, path)) return error.UnexpectedProductImage;
    const dlls = modules(scratch, owned, report) catch |failure| {
        report.module_observation_failed_role = role;
        return failure;
    };
    try observations.append(scratch, .{ .role = role, .pid = owned.pid, .executable_path = image, .modules = dlls });
    for (dlls) |module| {
        if (std.ascii.eqlIgnoreCase(module, image)) continue;
        if (try isHostTextService(scratch, module)) {
            report.ambient_text_service = module;
            continue;
        }
        if (!std.ascii.startsWithIgnoreCase(module, windows_root) or
            !std.ascii.eqlIgnoreCase(std.fs.path.extension(module), ".dll") or
            std.ascii.indexOfIgnoreCase(module, "winsqlite3") != null or
            std.ascii.indexOfIgnoreCase(module, "powershell") != null or
            std.ascii.indexOfIgnoreCase(module, "pwsh") != null or
            std.ascii.indexOfIgnoreCase(module, "autohotkey") != null)
        {
            report.unexpected_module = module;
            return error.UnexpectedDependencyModule;
        }
    }
    return observations.items.len - 1;
}

fn jobPids(job: win.HANDLE) !JobPids {
    var ids = std.mem.zeroes(JobPids);
    if (core.QueryInformationJobObject(job, test_abi.JobObjectBasicProcessIdList, &ids, @sizeOf(JobPids), null) == 0 or ids.len > ids.pids.len)
        return error.CannotReadJobProcessIds;
    return ids;
}

fn additionalJobProcesses(scratch: std.mem.Allocator) ![]const []const u8 {
    const pids = try jobPids(null);
    const self_pid = core.GetCurrentProcessId();
    var result: std.ArrayList([]const u8) = .empty;
    for (pids.pids[0..pids.len]) |pid| {
        if (pid == self_pid) continue;
        const handle = core.OpenProcess(core.PROCESS_QUERY_LIMITED_INFORMATION, 0, @intCast(pid)) orelse return error.CannotReadAdditionalJobProcess;
        defer _ = core.CloseHandle(handle);
        try result.append(scratch, try harness.processImage(scratch, handle));
    }
    return result.items;
}

fn isHostTextService(scratch: std.mem.Allocator, module: []const u8) !bool {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(module), "GoogleIMEJaTIP64.dll")) return false;
    // Native edit controls can load the host's registered Japanese input service.
    // Guest evidence records whether this development-host component was present.
    const program_files = std.process.getEnvVarOwned(scratch, "ProgramFiles(x86)") catch |err| switch (err) {
        error.EnvironmentVariableNotFound => return false,
        else => return err,
    };
    const installed = try std.fs.path.join(scratch, &.{ program_files, "Google", "Google Japanese Input", "GoogleIMEJaTIP64.dll" });
    return std.ascii.eqlIgnoreCase(module, installed);
}

fn modules(scratch: std.mem.Allocator, owned: Owned, report: *Report) ![]const []const u8 {
    const deadline = win.GetTickCount64() + 1500;
    var retry = false;
    const snapshot = while (true) {
        switch (core.WaitForSingleObject(owned.handle, 0)) {
            core.WAIT_TIMEOUT => {},
            core.WAIT_OBJECT_0 => return error.ProductExitedBeforeModuleSnapshot,
            core.WAIT_FAILED => {
                report.module_snapshot_error = win.GetLastError();
                return error.CannotConfirmProductBeforeModuleSnapshot;
            },
            else => return error.CannotConfirmProductBeforeModuleSnapshot,
        }
        if (retry) {
            if (win.GetTickCount64() >= deadline) {
                report.module_snapshot_error = toolhelp.ERROR_BAD_LENGTH;
                return error.CannotEnumerateProductModules;
            }
            report.module_snapshot_retries += 1;
        }
        const current = toolhelp.CreateToolhelp32Snapshot(test_abi.TH32CS_SNAPMODULE | test_abi.TH32CS_SNAPMODULE32, owned.pid);
        if (current != null and @intFromPtr(current) != std.math.maxInt(usize)) break current;
        const failure = win.GetLastError();
        // The module list can change while the restarted process loads its UI.
        if (failure != toolhelp.ERROR_BAD_LENGTH or win.GetTickCount64() >= deadline) {
            report.module_snapshot_error = failure;
            return error.CannotEnumerateProductModules;
        }
        retry = true;
        core.Sleep(25);
    };
    defer _ = core.CloseHandle(snapshot);
    var entry = std.mem.zeroes(test_abi.MODULEENTRY32W);
    entry.dwSize = @sizeOf(@TypeOf(entry));
    var result: std.ArrayList([]const u8) = .empty;
    var more = test_abi.Module32FirstW(snapshot, &entry);
    while (more != 0) : (more = test_abi.Module32NextW(snapshot, &entry)) {
        const len = std.mem.indexOfScalar(u16, &entry.szExePath, 0) orelse entry.szExePath.len;
        try result.append(scratch, try std.unicode.utf16LeToUtf8Alloc(scratch, entry.szExePath[0..len]));
    }
    const enumeration_error = win.GetLastError();
    if (enumeration_error != toolhelp.ERROR_NO_MORE_FILES or result.items.len < 2) {
        report.module_snapshot_error = enumeration_error;
        return error.ProductModuleEnumerationIncomplete;
    }
    std.mem.sort([]const u8, result.items, {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.less);
    return result.items;
}

fn windowsDirectory(scratch: std.mem.Allocator) ![]const u8 {
    const buffer = try scratch.alloc(u16, 32768);
    defer scratch.free(buffer);
    const length = test_abi.GetWindowsDirectoryW(buffer.ptr, @intCast(buffer.len));
    if (length == 0 or length >= buffer.len) return error.WindowsDirectoryUnavailable;
    const path = try std.unicode.utf16LeToUtf8Alloc(scratch, buffer[0..length]);
    return try std.fmt.allocPrint(scratch, "{s}\\", .{path});
}

fn probeWorker(scratch: std.mem.Allocator, report: *Report) !void {
    var w = try worker_mod.Worker.init();
    defer w.deinit();
    var response = try w.handle(scratch, scratch, .{ .hwnd = 0, .op = .browser_context }, null, null, null);
    defer response.deinit();
    if (!response.isState(.unavailable) or response.video().len != 0) return error.UnexpectedWorkerResponse;
    report.worker_reply_state = "unavailable";
}

fn countManagementRows(manager: win.HWND, expected: win.LRESULT) !void {
    if ((try harness.message(try harness.control(manager, @intFromEnum(ManagementId.list)), win.LVM_GETITEMCOUNT, 0, 0)) != expected) return error.UnexpectedManagementRowCount;
}

const MenuAction = struct {
    manager: win.HWND,
    pid: u32,
    label: []const u8,
    failed: std.atomic.Value(bool) = .init(false),
    result: anyerror!void = error.MenuNotInvoked,

    fn run(self: *MenuAction) void {
        self.result = self.invoke();
        if (self.result) |_| {} else |_| self.failed.store(true, .release);
    }

    fn invoke(self: MenuAction) !void {
        var uia_core = try worker_mod.uia_api.UiaCore.init();
        defer uia_core.deinit();
        const uia = uia_core.automation.get().?;
        var condition = try automation.textCondition(uia, automation.sdk.UIA_NamePropertyId, self.label);
        defer condition.deinit();
        var attempt: usize = 0;
        var last_err: anyerror = error.MenuItemNotInvokable;
        while (attempt < 3) : (attempt += 1) {
            if (harness.windowPid(self.manager) != self.pid) return error.CannotOpenProductMenu;
            try harness.activateOwnedWindow(self.manager, self.pid, 2000);
            const support_btn = try harness.control(self.manager, @intFromEnum(ManagementId.support));
            if (harness.windowPid(support_btn) != self.pid or win.PostMessageW(support_btn, win.BM_CLICK, 0, 0) == 0)
                return error.CannotOpenProductMenu;
            const popup = harness.waitWindow(windows.wide("#32768"), null, self.pid) catch |err| {
                last_err = err;
                if (attempt + 1 < 3) std.Thread.sleep(harness.default_poll_ms * std.time.ns_per_ms);
                continue;
            };
            var inner: usize = 0;
            while (inner < 2) : (inner += 1) {
                if (tryInvokePopupItem(uia, popup, condition.get().?)) {
                    return;
                } else |err| {
                    last_err = err;
                    if (inner + 1 < 2) std.Thread.sleep(harness.default_poll_ms * std.time.ns_per_ms);
                }
            }
            if (harness.windowPid(popup) == self.pid) {
                _ = win.PostMessageW(popup, win.WM_CANCELMODE, 0, 0);
            }
            if (attempt + 1 < 3) std.Thread.sleep(harness.default_poll_ms * std.time.ns_per_ms);
        }
        return last_err;
    }

    fn tryInvokePopupItem(uia: *automation.Automation, popup: win.HWND, condition: *automation.Condition) !void {
        var root = try automation.object(automation.Element, "ElementFromHandle", uia, .{@as(automation.sdk.UIA_HWND, @ptrFromInt(windows.number(popup)))});
        defer root.deinit();
        var item = try automation.object(automation.Element, "FindFirst", root.get().?, .{ automation.sdk.TreeScope_Descendants, condition });
        defer item.deinit();
        var pattern = (try automation.invoker(item.get().?)) orelse return error.MenuItemNotInvokable;
        defer pattern.deinit();
        try pattern.operate();
    }
};

fn menuExit(manager: win.HWND, instance: Owned, label: []const u8) !void {
    var action: MenuAction = .{ .manager = manager, .pid = instance.pid, .label = label };
    const thread = try std.Thread.spawn(.{}, MenuAction.run, .{&action});
    const exited = harness.SupervisedProcess.init(instance.pid, instance.handle).waitExitOrAbort(harness.step_timeout_ms, harness.default_poll_ms, &action.failed);
    thread.join();
    try action.result;
    if (!exited) return error.MenuDidNotExitProduct;
}
