//! Single source of truth for ChatPalette build tools, libraries, module imports, source inventory, native test registry, and sandbox freeze steps.
const std = @import("std");

pub const app_name = "ChatPalette.exe";
pub const tools_cli_name = "chatpalette-tools.exe";
pub const zig_version = "0.15.2";
pub const zig_compiler_sha256 = "d408dd38eed3e5204af841bcebf70502a4dbbb8399a3a3262be55059370bc018";
pub const legacy_080_zip_sha256 = "7e071f90a371964fe8cdf244d4730eaae9473430caad2392024dded5afd56b19";

pub const desktop_libraries = [_][]const u8{
    "user32",
    "shell32",
    "comctl32",
    "comdlg32",
    "gdi32",
};
pub const worker_libraries = [_][]const u8{
    "user32",
    "ole32",
    "oleaut32",
    "winhttp",
};

fn unionLibraries(comptime a: []const []const u8, comptime b: []const []const u8) []const []const u8 {
    @setEvalBranchQuota(2000);
    var unique: [a.len + b.len][]const u8 = undefined;
    var count: usize = 0;
    for ([_][]const []const u8{ a, b }) |list| {
        for (list) |lib| {
            var seen = false;
            for (unique[0..count]) |existing| {
                if (std.mem.eql(u8, existing, lib)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                unique[count] = lib;
                count += 1;
            }
        }
    }
    const final = unique[0..count].*;
    return &final;
}

pub const app_libraries: []const []const u8 = unionLibraries(&desktop_libraries, &worker_libraries);
pub const tools_libraries = [_][]const u8{
    "user32",
    "version",
    "advapi32",
    "ole32",
};
pub const source_roots = [_][]const u8{ "src", "tools", "tests/integration" };
pub const resource_extensions = [_][]const u8{ ".rc", ".manifest" };
pub const packaged_files = [_][]const u8{
    "CHANGELOG.md",
    "LICENSE",
    "README.md",
    "VERSION",
    "docs/user/guide.md",
    "docs/user/maintenance.md",
    "docs/user/reactions.md",
    "docs/user/reference.md",
};
/// Developer specification documents frozen into `SOURCE-SHA256SUMS` (required by `source-check`
/// SSOT and link validation on frozen snapshots) without adding them to the user release ZIP (`packaged_files`).
pub const extra_source_files = [_][]const u8{
    "docs/developer/architecture.md",
    "docs/developer/UI_UPDATE_20261123.md",
};

pub const build_timeout_ms: u32 = 300_000;
pub const default_test_timeout_ms: u32 = 180_000;
pub const upgrade_rollback_timeout_ms: u32 = 420_000;
pub const sandbox_browser_guest_deadline_ms: u32 = 240_000;
pub const sandbox_transfer_guest_deadline_ms: u32 = 180_000;
pub const sandbox_package_guest_timeout_ms: u32 = 120_000;

pub fn isSourceFile(root: []const u8, basename: []const u8) bool {
    const extension = std.fs.path.extension(basename);
    if (std.mem.eql(u8, extension, ".zig")) return true;
    if (std.mem.eql(u8, root, "src")) {
        for (resource_extensions) |ext| {
            if (std.mem.eql(u8, extension, ext)) return true;
        }
    }
    return false;
}

fn validVersionIdentifiers(list: []const u8, forbid_numeric_leading_zero: bool) bool {
    var parts = std.mem.splitScalar(u8, list, '.');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        var numeric = true;
        for (part) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
            numeric = numeric and std.ascii.isDigit(ch);
        }
        if (forbid_numeric_leading_zero and numeric and part.len > 1 and part[0] == '0') return false;
    }
    return true;
}

pub fn validVersion(version: []const u8) bool {
    // Three ASCII numeric fields, optionally followed by SemVer identifiers.
    const plus = std.mem.indexOfScalar(u8, version, '+') orelse version.len;
    if (plus < version.len and !validVersionIdentifiers(version[plus + 1 ..], false)) return false;
    const dash = std.mem.indexOfScalar(u8, version[0..plus], '-') orelse plus;
    if (dash < plus and !validVersionIdentifiers(version[dash + 1 .. plus], true)) return false;
    var parts = std.mem.splitScalar(u8, version[0..dash], '.');
    for (0..3) |_| {
        const part = parts.next() orelse return false;
        if (part.len == 0 or (part.len > 1 and part[0] == '0')) return false;
        for (part) |ch| if (!std.ascii.isDigit(ch)) return false;
    }
    return parts.next() == null and version.len <= 120;
}

pub const Session = enum { headless, desktop };

pub const SkipPolicy = enum {
    none,
    desktop_only,
    headless_only,

    pub fn allows(self: SkipPolicy, name: []const u8) bool {
        return switch (self) {
            .none => false,
            .desktop_only => std.mem.indexOf(u8, name, ".test.desktop: ") != null,
            .headless_only => std.mem.indexOf(u8, name, ".test.desktop: ") == null,
        };
    }
};
pub const UnitSkipPolicy = SkipPolicy;

pub const TestKind = enum {
    unit,
    browser,
    ime,
    startup,
    transfer,
    worker_lifecycle,

    pub fn usesApplication(self: TestKind) bool {
        return self == .browser or self == .startup or self == .transfer or self == .worker_lifecycle;
    }

    pub fn observationSubdir(self: TestKind) ?[]const u8 {
        return switch (self) {
            .unit => null,
            .browser => "browser-observations",
            .ime => "ime-observations",
            .startup => "startup-observations",
            .transfer => "transfer-observations",
            .worker_lifecycle => "worker-observations",
        };
    }

    pub fn observationReportName(self: TestKind) ?[]const u8 {
        return switch (self) {
            .unit => null,
            .browser => "browser-observations.json",
            .ime => "ime-observations.json",
            .startup => "startup-observations.json",
            .transfer => "transfer-observations.json",
            .worker_lifecycle => "worker-observations.json",
        };
    }
};

pub const ModuleImport = enum {
    spec_constants,
    win_abi_core,
    domain,
    storage,
    ui_contract,
    worker_frame,
    worker_keyboard,
    worker,
    worker_client,
    worker_client_test_support,
    desktop_win,
    desktop,
    chatpalette,
    tool_support,
};

pub const StandaloneTool = struct {
    name: []const u8,
    source: []const u8,
    imports: []const ModuleImport,
    libraries: []const []const u8,
    ci: bool = false,
    freeze: bool = false,
    win32_resource: bool = false,
};

const default_integration_imports = [_]ModuleImport{
    .desktop_win,
    .storage,
    .ui_contract,
    .tool_support,
};

pub const standalone_tools = [_]StandaloneTool{
    .{
        .name = "chatpalette-source-check",
        .source = "tools/source_check_tool.zig",
        .imports = &.{.spec_constants},
        .libraries = &.{},
        .ci = true,
        .freeze = true,
    },
    .{
        .name = "chatpalette-browser-tool",
        .source = "tools/browser_tool.zig",
        .imports = &.{ .worker, .win_abi_core },
        .libraries = &.{ "user32", "version", "ole32", "oleaut32", "winhttp" },
    },
    .{
        .name = "chatpalette-benchmark-tool",
        .source = "tools/benchmark_tool.zig",
        .imports = &.{ .storage, .win_abi_core },
        .libraries = &.{},
    },
    .{
        .name = "chatpalette-compare-tool",
        .source = "tools/compare_tool.zig",
        .imports = &.{ .worker_client_test_support, .worker_frame, .win_abi_core },
        .libraries = &.{},
    },
    .{
        .name = "chatpalette-benchmark-ui",
        .source = "tools/desktop_benchmark.zig",
        .imports = &.{ .spec_constants, .storage, .desktop, .desktop_win, .tool_support },
        .libraries = &.{ "user32", "gdi32", "comctl32" },
        .win32_resource = true,
    },
    .{
        .name = "chatpalette-startup-test",
        .source = "tests/integration/startup_test.zig",
        .imports = &default_integration_imports,
        .libraries = &.{"user32"},
        .freeze = true,
    },
    .{
        .name = "chatpalette-rollback-test",
        .source = "tests/integration/rollback_test.zig",
        .imports = &default_integration_imports,
        .libraries = &.{"user32"},
    },
    .{
        .name = "chatpalette-clean-install-test",
        .source = "tests/integration/clean_install_test.zig",
        .imports = &.{ .chatpalette, .desktop_win, .storage, .ui_contract, .tool_support },
        .libraries = &.{ "user32", "ole32", "oleaut32" },
    },
    .{
        .name = "chatpalette-transfer-test",
        .source = "tests/integration/transfer_test.zig",
        .imports = &default_integration_imports,
        .libraries = &.{ "user32", "ole32", "oleaut32" },
    },
    .{
        .name = "chatpalette-upgrade-rollback-test",
        .source = "tests/integration/upgrade_rollback_test.zig",
        .imports = &default_integration_imports,
        .libraries = &.{"user32"},
    },
    .{
        .name = "chatpalette-browser-fixture",
        .source = "tests/integration/browser_fixture.zig",
        .imports = &.{
            .desktop_win,
            .worker,
            .worker_keyboard,
            .worker_client_test_support,
            .worker_frame,
            .domain,
            .storage,
            .ui_contract,
            .tool_support,
        },
        .libraries = &.{ "user32", "ole32", "oleaut32", "winhttp", "iphlpapi", "ws2_32" },
    },
    .{
        .name = "chatpalette-worker-lifecycle-test",
        .source = "tests/integration/worker_client_lifecycle_test.zig",
        .imports = &.{ .win_abi_core, .worker_client_test_support, .worker_frame, .tool_support },
        .libraries = &.{},
        .ci = true,
        .freeze = true,
    },
    .{
        .name = "chatpalette-ime-input-test",
        .source = "tests/integration/ime_input_test.zig",
        .imports = &.{ .win_abi_core, .desktop_win, .worker_keyboard, .storage, .ui_contract, .tool_support },
        .libraries = &.{ "user32", "imm32", "ole32", "comctl32", "msctf" },
    },
};

pub fn standaloneToolExe(comptime name: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(2000);
        for (standalone_tools) |tool| {
            if (std.mem.eql(u8, tool.name, name)) break :blk name ++ ".exe";
        }
        @compileError("Unknown standalone tool in manifest: " ++ name);
    };
}

pub const UnitTestSpec = struct {
    name: []const u8,
};

pub const unit_test_specs = [_]UnitTestSpec{
    .{ .name = "chatpalette-app-tests" },
    .{ .name = "chatpalette-desktop-core-tests" },
    .{ .name = "chatpalette-desktop-ui-tests" },
    .{ .name = "chatpalette-desktop-win-tests" },
    .{ .name = "chatpalette-domain-tests" },
    .{ .name = "chatpalette-input-channel-tests" },
    .{ .name = "chatpalette-integration-unit-tests" },
    .{ .name = "chatpalette-resolve-deadline-tests" },
    .{ .name = "chatpalette-source-check-tests" },
    .{ .name = "chatpalette-spec-constants-tests" },
    .{ .name = "chatpalette-storage-tests" },
    .{ .name = "chatpalette-tools-extra-tests" },
    .{ .name = "chatpalette-tools-tests" },
    .{ .name = "chatpalette-worker-client-test-support-tests" },
    .{ .name = "chatpalette-worker-client-tests" },
    .{ .name = "chatpalette-worker-frame-tests" },
    .{ .name = "chatpalette-worker-keyboard-tests" },
    .{ .name = "chatpalette-worker-tests" },
};

pub fn unitTestExe(comptime name: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(2000);
        for (unit_test_specs) |spec| {
            if (std.mem.eql(u8, spec.name, name)) break :blk name ++ ".exe";
        }
        @compileError("Unknown unit test artifact in manifest: " ++ name);
    };
}

pub const unit_test_artifact_count: usize = unit_test_specs.len;

pub const tools_extra_sources = [_][]const u8{
    "tools/browser_tool.zig",
    "tools/benchmark_tool.zig",
    "tools/compare_tool.zig",
};

fn assertKnownStandaloneSources(comptime sources: []const []const u8) void {
    @setEvalBranchQuota(5000);
    for (sources) |src| {
        var found = false;
        for (standalone_tools) |tool| {
            if (std.mem.eql(u8, tool.source, src)) {
                found = true;
                break;
            }
        }
        if (!found) @compileError("Unknown standalone_tools source in manifest: " ++ src);
    }
}

fn collectLibrariesForSources(comptime sources: []const []const u8) []const []const u8 {
    @setEvalBranchQuota(5000);
    assertKnownStandaloneSources(sources);
    var unique: [32][]const u8 = undefined;
    var count: usize = 0;
    for (standalone_tools) |tool| {
        var included = false;
        for (sources) |src| {
            if (std.mem.eql(u8, tool.source, src)) {
                included = true;
                break;
            }
        }
        if (!included) continue;
        for (tool.libraries) |lib| {
            var seen = false;
            for (unique[0..count]) |existing| {
                if (std.mem.eql(u8, existing, lib)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                unique[count] = lib;
                count += 1;
            }
        }
    }
    const final = unique[0..count].*;
    return &final;
}

pub fn collectImportsForSources(comptime sources: []const []const u8) []const ModuleImport {
    @setEvalBranchQuota(5000);
    assertKnownStandaloneSources(sources);
    var unique: [std.meta.fields(ModuleImport).len]ModuleImport = undefined;
    var count: usize = 0;
    for (standalone_tools) |tool| {
        var included = false;
        for (sources) |src| {
            if (std.mem.eql(u8, tool.source, src)) {
                included = true;
                break;
            }
        }
        if (!included) continue;
        for (tool.imports) |imp| {
            var seen = false;
            for (unique[0..count]) |existing| {
                if (existing == imp) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                unique[count] = imp;
                count += 1;
            }
        }
    }
    const final = unique[0..count].*;
    return &final;
}

/// Deduplicated union of module imports required by `tools/tools_extra_tests.zig`.
pub const tools_extra_imports: []const ModuleImport = collectImportsForSources(&tools_extra_sources);

/// Deduplicated union of system libraries required by `tools/tools_extra_tests.zig`.
pub const tools_extra_libraries: []const []const u8 = collectLibrariesForSources(&tools_extra_sources);

/// Minimal module imports required by zero-@cImport `tests/integration/unit_tests.zig`
/// (avoids pulling `worker`, `worker_keyboard`, `domain`, etc. from full `browser_fixture.zig`).
pub const integration_unit_imports = [_]ModuleImport{
    .desktop_win,
    .storage,
    .ui_contract,
    .tool_support,
};

/// Minimal system libraries required by zero-@cImport `tests/integration/unit_tests.zig`.
pub const integration_unit_libraries = [_][]const u8{
    "user32",
    "ole32",
    "oleaut32",
    "winhttp",
    "iphlpapi",
    "ws2_32",
};

pub const TestCase = struct {
    name: []const u8,
    session: Session,
    executable: []const u8,
    kind: TestKind,
    timeout_ms: u32,
    session_env: ?[]const u8 = null,
    skip_policy: UnitSkipPolicy = .none,
};

pub const test_cases = [_]TestCase{
    .{ .name = "app-desktop-unit", .session = .desktop, .executable = unitTestExe("chatpalette-app-tests"), .kind = .unit, .timeout_ms = default_test_timeout_ms, .session_env = "desktop-only", .skip_policy = .headless_only },
    .{ .name = "app-unit", .session = .headless, .executable = unitTestExe("chatpalette-app-tests"), .kind = .unit, .timeout_ms = default_test_timeout_ms, .session_env = "headless", .skip_policy = .desktop_only },
    .{ .name = "browser-fixture", .session = .desktop, .executable = standaloneToolExe("chatpalette-browser-fixture"), .kind = .browser, .timeout_ms = default_test_timeout_ms },
    .{ .name = "desktop-core-unit", .session = .headless, .executable = unitTestExe("chatpalette-desktop-core-tests"), .kind = .unit, .timeout_ms = 60_000, .session_env = "headless" },
    .{ .name = "desktop-ui-unit", .session = .desktop, .executable = unitTestExe("chatpalette-desktop-ui-tests"), .kind = .unit, .timeout_ms = default_test_timeout_ms, .session_env = "desktop-only", .skip_policy = .headless_only },
    .{ .name = "desktop-win-unit", .session = .headless, .executable = unitTestExe("chatpalette-desktop-win-tests"), .kind = .unit, .timeout_ms = 30_000, .session_env = "headless" },
    .{ .name = "domain-unit", .session = .headless, .executable = unitTestExe("chatpalette-domain-tests"), .kind = .unit, .timeout_ms = 30_000, .session_env = "headless" },
    .{ .name = "ime-input", .session = .desktop, .executable = standaloneToolExe("chatpalette-ime-input-test"), .kind = .ime, .timeout_ms = 30_000 },
    .{ .name = "input-channel-unit", .session = .headless, .executable = unitTestExe("chatpalette-input-channel-tests"), .kind = .unit, .timeout_ms = 30_000, .session_env = "headless" },
    .{ .name = "integration-unit", .session = .headless, .executable = unitTestExe("chatpalette-integration-unit-tests"), .kind = .unit, .timeout_ms = 60_000, .session_env = "headless" },
    .{ .name = "resolve-deadline-unit", .session = .headless, .executable = unitTestExe("chatpalette-resolve-deadline-tests"), .kind = .unit, .timeout_ms = 30_000, .session_env = "headless" },
    .{ .name = "source-check-unit", .session = .headless, .executable = unitTestExe("chatpalette-source-check-tests"), .kind = .unit, .timeout_ms = 60_000, .session_env = "headless" },
    .{ .name = "spec-constants-unit", .session = .headless, .executable = unitTestExe("chatpalette-spec-constants-tests"), .kind = .unit, .timeout_ms = 30_000, .session_env = "headless" },
    .{ .name = "startup", .session = .desktop, .executable = standaloneToolExe("chatpalette-startup-test"), .kind = .startup, .timeout_ms = default_test_timeout_ms },
    .{ .name = "storage-unit", .session = .headless, .executable = unitTestExe("chatpalette-storage-tests"), .kind = .unit, .timeout_ms = 60_000, .session_env = "headless" },
    .{ .name = "tools-extra-unit", .session = .headless, .executable = unitTestExe("chatpalette-tools-extra-tests"), .kind = .unit, .timeout_ms = default_test_timeout_ms, .session_env = "headless" },
    .{ .name = "tools-unit", .session = .headless, .executable = unitTestExe("chatpalette-tools-tests"), .kind = .unit, .timeout_ms = default_test_timeout_ms, .session_env = "headless" },
    .{ .name = "transfer", .session = .desktop, .executable = standaloneToolExe("chatpalette-transfer-test"), .kind = .transfer, .timeout_ms = 120_000 },
    .{ .name = "worker-client-test-support-unit", .session = .headless, .executable = unitTestExe("chatpalette-worker-client-test-support-tests"), .kind = .unit, .timeout_ms = 30_000, .session_env = "headless" },
    .{ .name = "worker-client-unit", .session = .headless, .executable = unitTestExe("chatpalette-worker-client-tests"), .kind = .unit, .timeout_ms = 30_000, .session_env = "headless" },
    .{ .name = "worker-frame-unit", .session = .headless, .executable = unitTestExe("chatpalette-worker-frame-tests"), .kind = .unit, .timeout_ms = 30_000, .session_env = "headless" },
    .{ .name = "worker-keyboard-unit", .session = .headless, .executable = unitTestExe("chatpalette-worker-keyboard-tests"), .kind = .unit, .timeout_ms = 30_000, .session_env = "headless" },
    .{ .name = "worker-lifecycle", .session = .headless, .executable = standaloneToolExe("chatpalette-worker-lifecycle-test"), .kind = .worker_lifecycle, .timeout_ms = 60_000 },
    .{ .name = "worker-unit", .session = .headless, .executable = unitTestExe("chatpalette-worker-tests"), .kind = .unit, .timeout_ms = 60_000, .session_env = "headless" },
};

pub const FreezeHostUnitId = enum {
    domain,
    storage,
    worker_unit,
    desktop_core,
    app_headless,
    spec_constants,
    resolve_deadline,
    worker_frame,
    input_channel,
    worker_keyboard,
    desktop_win,
    worker_client,
    worker_client_test_support,
    tools,
    tools_extra,
    source_check,
    integration,
};

pub const FreezeHostUnitSuite = struct {
    id: FreezeHostUnitId,
    step_name: []const u8,
    case_name: []const u8,
    executable: []const u8,
    session_env: ?[]const u8 = null,
    skip_policy: SkipPolicy = .none,
};

fn freezeHostUnit(comptime id: FreezeHostUnitId, comptime step_name: []const u8, comptime case_name: []const u8) FreezeHostUnitSuite {
    const tc = comptime testCaseByName(case_name);
    if (tc.session != .headless or tc.kind != .unit) @compileError("freezeHostUnit requires a headless unit TestCase: " ++ case_name);
    return .{
        .id = id,
        .step_name = step_name,
        .case_name = case_name,
        .executable = tc.executable,
        .session_env = tc.session_env,
        .skip_policy = tc.skip_policy,
    };
}

pub const freeze_host_unit_suites = [_]FreezeHostUnitSuite{
    freezeHostUnit(.domain, "unit-domain", "domain-unit"),
    freezeHostUnit(.storage, "unit-storage", "storage-unit"),
    freezeHostUnit(.worker_unit, "unit-worker", "worker-unit"),
    freezeHostUnit(.desktop_core, "unit-desktop-core", "desktop-core-unit"),
    freezeHostUnit(.app_headless, "unit-app-headless", "app-unit"),
    freezeHostUnit(.spec_constants, "unit-spec-constants", "spec-constants-unit"),
    freezeHostUnit(.resolve_deadline, "unit-resolve-deadline", "resolve-deadline-unit"),
    freezeHostUnit(.worker_frame, "unit-worker-frame", "worker-frame-unit"),
    freezeHostUnit(.input_channel, "unit-input-channel", "input-channel-unit"),
    freezeHostUnit(.worker_keyboard, "unit-worker-keyboard", "worker-keyboard-unit"),
    freezeHostUnit(.desktop_win, "unit-desktop-win", "desktop-win-unit"),
    freezeHostUnit(.worker_client, "unit-worker-client", "worker-client-unit"),
    freezeHostUnit(.worker_client_test_support, "unit-worker-client-test-support", "worker-client-test-support-unit"),
    freezeHostUnit(.tools, "unit-tools", "tools-unit"),
    freezeHostUnit(.tools_extra, "unit-tools-extra", "tools-extra-unit"),
    freezeHostUnit(.source_check, "unit-source-check", "source-check-unit"),
    freezeHostUnit(.integration, "unit-integration", "integration-unit"),
};

pub fn testCaseIndex(name: []const u8) ?usize {
    const canonical = if (std.mem.eql(u8, name, "brave-fixture"))
        "browser-fixture"
    else if (std.mem.eql(u8, name, "shortcut-unit"))
        "domain-unit"
    else
        name;
    for (test_cases, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.name, canonical)) return index;
    }
    return null;
}

pub fn testCaseByName(comptime name: []const u8) TestCase {
    @setEvalBranchQuota(2000);
    comptime {
        for (test_cases) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        @compileError("Unknown test case in manifest: " ++ name);
    }
}

pub const SandboxFreezeStep = struct {
    name: []const u8,
    image: []const u8,
    details: ?[]const u8,
    timeout_ms: u32,
    session_env: ?[]const u8 = null,
    skip_policy: SkipPolicy = .none,
};

pub const sandbox_freeze_steps = [_]SandboxFreezeStep{
    .{
        .name = "unit-app",
        .image = testCaseByName("app-desktop-unit").executable,
        .details = null,
        .timeout_ms = testCaseByName("app-desktop-unit").timeout_ms,
        .session_env = "desktop-only",
        .skip_policy = .headless_only,
    },
    .{
        .name = "unit-desktop-ui",
        .image = testCaseByName("desktop-ui-unit").executable,
        .details = null,
        .timeout_ms = testCaseByName("desktop-ui-unit").timeout_ms,
        .session_env = "desktop-only",
        .skip_policy = .headless_only,
    },
    .{
        .name = "startup",
        .image = testCaseByName("startup").executable,
        .details = "startup-result",
        .timeout_ms = testCaseByName("startup").timeout_ms,
    },
    .{
        .name = "worker-lifecycle",
        .image = testCaseByName("worker-lifecycle").executable,
        .details = "worker-result",
        .timeout_ms = testCaseByName("worker-lifecycle").timeout_ms,
    },
};

pub const sandbox_freeze_timeout_ms: u32 = blk: {
    var total: u32 = 0;
    for (sandbox_freeze_steps) |step| total += step.timeout_ms;
    break :blk total;
};

test "manifest keeps standalone tools, test cases, freeze suites, and sandbox freeze steps consistent" {
    for (sandbox_freeze_steps) |step| {
        var found = false;
        for (test_cases) |entry| {
            if (std.mem.eql(u8, entry.executable, step.image)) {
                found = true;
                try std.testing.expectEqual(entry.timeout_ms, step.timeout_ms);
            }
        }
        try std.testing.expect(found);
    }
    try std.testing.expectEqual(@as(usize, 13), standalone_tools.len);
    try std.testing.expectEqual(@as(usize, 24), test_cases.len);
    try std.testing.expectEqual(@as(usize, 18), unit_test_artifact_count);
    try std.testing.expectEqual(@as(usize, std.meta.fields(FreezeHostUnitId).len), freeze_host_unit_suites.len);
    try std.testing.expectEqual(@as(u32, 600_000), sandbox_freeze_timeout_ms);
    try std.testing.expectEqual(@as(usize, 8), app_libraries.len);
}
