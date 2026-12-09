//! Single source of truth for release pins, named Zig modules, standalone tools, and unit test suites.
const std = @import("std");

// ── Release pins & packaged source inventory ─────────────────────────────────
pub const app_name = "ChatPalette.exe";

pub const Toolchain = struct {
    zig_version: []const u8,
    zig_archive_sha256: []const u8,
    zig_compiler_sha256: []const u8,
};

pub fn isLowerHexSha256(digest: []const u8) bool {
    if (digest.len != 64) return false;
    for (digest) |ch| {
        const ok = (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f');
        if (!ok) return false;
    }
    return true;
}

pub fn validateToolchain(tc: Toolchain) !void {
    if (!validVersion(tc.zig_version)) return error.InvalidToolchainVersion;
    if (!isLowerHexSha256(tc.zig_archive_sha256)) return error.InvalidToolchainDigest;
    if (!isLowerHexSha256(tc.zig_compiler_sha256)) return error.InvalidToolchainDigest;
}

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
pub const tools_libraries = [_][]const u8{
    "user32",
    "version",
    "advapi32",
    "ole32",
};

pub const source_roots = [_][]const u8{ "src", "tools", "tests/desktop", "tests/integration" };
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
pub const extra_source_files = [_][]const u8{
    "docs/developer/architecture.md",
    "docs/developer/ui_design.md",
    "toolchain.json",
};

pub const default_test_timeout_ms: u32 = 180_000;
pub const sandbox_browser_guest_deadline_ms: u32 = 240_000;
pub const sandbox_package_guest_timeout_ms: u32 = 120_000;

pub fn isSourceFile(root: []const u8, basename: []const u8) bool {
    const extension = std.fs.path.extension(basename);
    if (std.mem.eql(u8, extension, ".zig")) return true;
    if (std.mem.eql(u8, root, "src") or std.mem.eql(u8, root, "tools")) {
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

// ── Named Zig modules & standalone test tools ────────────────────────────────
pub const ModuleImport = enum {
    spec_constants,
    win_abi_core,
    domain,
    ui_contract,
    desktop_core,
    desktop_win,
    storage,
    worker,
    desktop,
    tool_support,
};

pub const ModuleSpec = struct {
    id: ModuleImport,
    root_source_file: []const u8,
    imports: []const ModuleImport = &.{},
    libraries: []const []const u8 = &.{},
    link_libc: bool = false,
};

pub const desktop_imports = [_]ModuleImport{
    .spec_constants,
    .domain,
    .ui_contract,
    .desktop_core,
    .storage,
    .desktop_win,
    .worker,
};

/// Topologically ordered named module table driving `build.zig` (enforced by Zig compiler).
pub const module_specs = [_]ModuleSpec{
    .{
        .id = .spec_constants,
        .root_source_file = "src/spec_constants.zig",
    },
    .{
        .id = .win_abi_core,
        .root_source_file = "src/win32/core.zig",
    },
    .{
        .id = .domain,
        .root_source_file = "src/domain/root.zig",
        .imports = &.{.spec_constants},
    },
    .{
        .id = .ui_contract,
        .root_source_file = "src/desktop/ui_contract.zig",
    },
    .{
        .id = .desktop_core,
        .root_source_file = "src/desktop_core/root.zig",
        .imports = &.{.domain},
    },
    .{
        .id = .desktop_win,
        .root_source_file = "src/desktop/win.zig",
        .imports = &.{ .ui_contract, .win_abi_core },
        .libraries = &desktop_libraries,
        .link_libc = true,
    },
    .{
        .id = .storage,
        .root_source_file = "src/storage/store.zig",
        .imports = &.{ .spec_constants, .domain, .win_abi_core },
    },
    .{
        .id = .worker,
        .root_source_file = "src/worker/main.zig",
        .imports = &.{ .spec_constants, .domain, .win_abi_core },
        .libraries = &worker_libraries,
        .link_libc = true,
    },
    .{
        .id = .desktop,
        .root_source_file = "src/desktop/main.zig",
        .imports = &desktop_imports,
        .link_libc = true,
    },
    .{
        .id = .tool_support,
        .root_source_file = "tools/support.zig",
        .imports = &.{.win_abi_core},
    },
};

pub const StandaloneTool = struct {
    name: []const u8,
    source: []const u8,
    imports: []const ModuleImport,
    libraries: []const []const u8,
};

pub const standalone_tools = [_]StandaloneTool{
    .{
        .name = "chatpalette-clean-install-test",
        .source = "tests/integration/clean_install_test.zig",
        .imports = &.{ .win_abi_core, .desktop_win, .storage, .ui_contract, .worker, .tool_support },
        .libraries = &.{},
    },
    .{
        .name = "chatpalette-browser-fixture",
        .source = "tests/integration/browser_fixture.zig",
        .imports = &.{
            .win_abi_core,
            .desktop_win,
            .worker,
            .domain,
            .storage,
            .ui_contract,
            .tool_support,
        },
        .libraries = &.{ "iphlpapi", "ws2_32" },
    },
    .{
        .name = "chatpalette-ime-input-test",
        .source = "tests/integration/ime_input_test.zig",
        .imports = &.{ .win_abi_core, .desktop_win, .worker, .ui_contract, .tool_support },
        .libraries = &.{ "imm32", "msctf" },
    },
};

pub const integration_unit_imports = [_]ModuleImport{
    .win_abi_core,
    .desktop_win,
    .storage,
    .ui_contract,
    .tool_support,
};

pub const integration_unit_libraries = [_][]const u8{
    "winhttp",
    "iphlpapi",
    "ws2_32",
};

// ── Unit test suites (compile-time separated: headless vs desktop_ui) ────────
pub const UnitTestGroup = enum {
    headless,
    desktop_ui,
};

pub const UnitModuleSpec = union(enum) {
    reuse: ModuleImport,
    tools_cli,
    composite: struct {
        root_source_file: []const u8,
        imports: []const ModuleImport,
        libraries: []const []const u8 = &.{},
    },
};

const desktop_ui_test_imports = [_]ModuleImport{
    .desktop,
    .desktop_win,
    .storage,
};

pub const UnitTestSpec = struct {
    name: []const u8,
    group: UnitTestGroup,
    module: UnitModuleSpec,
};

pub const unit_test_specs = [_]UnitTestSpec{
    .{
        .name = "chatpalette-win-abi-tests",
        .group = .headless,
        .module = .{ .reuse = .win_abi_core },
    },
    .{
        .name = "chatpalette-desktop-win-tests",
        .group = .headless,
        .module = .{ .reuse = .desktop_win },
    },
    .{
        .name = "chatpalette-app-tests",
        .group = .headless,
        .module = .{ .reuse = .desktop },
    },
    .{
        .name = "chatpalette-desktop-pure-tests",
        .group = .headless,
        .module = .{ .reuse = .desktop_core },
    },
    .{
        .name = "chatpalette-domain-tests",
        .group = .headless,
        .module = .{ .reuse = .domain },
    },
    .{
        .name = "chatpalette-storage-tests",
        .group = .headless,
        .module = .{ .reuse = .storage },
    },
    .{
        .name = "chatpalette-worker-tests",
        .group = .headless,
        .module = .{ .reuse = .worker },
    },
    .{
        .name = "chatpalette-tools-tests",
        .group = .headless,
        .module = .tools_cli,
    },
    .{
        .name = "chatpalette-integration-unit-tests",
        .group = .headless,
        .module = .{ .composite = .{
            .root_source_file = "tests/integration/unit_tests.zig",
            .imports = &integration_unit_imports,
            .libraries = &integration_unit_libraries,
        } },
    },
    .{
        .name = "chatpalette-desktop-tests",
        .group = .desktop_ui,
        .module = .{ .composite = .{
            .root_source_file = "tests/desktop/desktop_tests.zig",
            .imports = &desktop_ui_test_imports,
        } },
    },
};

/// Coarse-grained architectural boundary rules checked alongside automatic DFS cycle detection in `hygiene_tests.zig`.
/// Screen files must never depend upward on app controllers (`app_*.zig`, `main.zig`), and leaf files have zero sibling imports.
pub const desktop_screen_files = [_][]const u8{
    "palette.zig",
    "palette_danmaku_tab.zig",
    "palette_card_renderer.zig",
    "palette_list_interaction.zig",
    "palette_reaction_tab.zig",
    "palette_library.zig",
    "palette_shortcuts.zig",
    "management_editor.zig",
    "management_editor_forms.zig",
    "reaction_progress.zig",
    "status_tip.zig",
};
/// Palette child tabs and library controller must obey strict star topology:
/// they never import each other and never import upward on `palette.zig`.
pub const palette_tab_files = [_][]const u8{
    "palette_danmaku_tab.zig",
    "palette_reaction_tab.zig",
    "palette_shortcuts.zig",
    "palette_library.zig",
};
/// Helper modules owned by `palette_danmaku_tab.zig`: must not import any tab or `palette.zig`.
pub const palette_danmaku_helper_files = [_][]const u8{
    "palette_card_renderer.zig",
    "palette_list_interaction.zig",
};
pub const desktop_leaf_files = [_][]const u8{
    "messages.zig",
    "ui_contract.zig",
};

/// Centralized boundary whitelists enforced by `tools/hygiene_tests.zig`.
pub const allowed_extern_files = [_][]const u8{
    "src/win32/core.zig",
    "src/win32/http.zig",
    "src/win32/ui.zig",
    "src/win32/uia.zig",
    "src/win32/tools.zig",
    "tests/integration/test_win_abi.zig",
};
pub const allowed_global_var_files = [_][]const u8{
    "src/desktop/input.zig",
    "src/desktop/win.zig",
    "src/win32/sync.zig",
};
pub const allowed_src_c_allocator_files = [_][]const u8{
    "src/desktop/win.zig",
    "src/desktop/worker_host.zig",
    "src/worker/main.zig",
    "src/worker/protocol.zig",
    "src/worker/session.zig",
    "src/worker/windows.zig",
};
pub const allowed_set_window_pos_files = [_][]const u8{
    "src/desktop/win.zig",
};
pub const allowed_move_window_files = [_][]const u8{
    "src/desktop/viewport.zig",
};
pub const allowed_create_window_files = [_][]const u8{
    "src/desktop/win.zig",
    "src/desktop/window_shell.zig",
    "src/desktop/main.zig",
};
pub const allowed_raw_rgb_files = [_][]const u8{
    "src/desktop/win.zig",
};
pub const allowed_error_name_files = [_][]const u8{
    "src/desktop/main.zig",
    "src/desktop/messages.zig",
};
pub const allowed_tools_c_allocator_files = [_][]const u8{
    "tools/main.zig",
};

pub const dag_checked_dirs = [_][]const u8{
    "src/domain",
    "src/desktop_core",
    "src/desktop",
    "src/worker",
    "src/storage",
    "tools",
};

comptime {
    @setEvalBranchQuota(20000);
    var seen = std.EnumArray(ModuleImport, bool).initFill(false);
    for (module_specs) |spec| {
        if (seen.get(spec.id)) @compileError("Duplicate ModuleSpec: " ++ @tagName(spec.id));
        for (spec.imports) |dep| {
            if (!seen.get(dep)) @compileError("ModuleSpec topological violation: " ++ @tagName(spec.id) ++ " -> " ++ @tagName(dep));
        }
        seen.set(spec.id, true);
    }
    for (std.enums.values(ModuleImport)) |id| {
        if (!seen.get(id)) @compileError("Missing ModuleSpec: " ++ @tagName(id));
    }
    for (unit_test_specs, 0..) |a, i| {
        for (unit_test_specs[i + 1 ..]) |b| {
            if (std.mem.eql(u8, a.name, b.name)) @compileError("duplicate unit_test_specs name: " ++ a.name);
        }
    }
    if (sandbox_browser_guest_deadline_ms <= default_test_timeout_ms)
        @compileError("sandbox_browser_guest_deadline_ms must exceed default_test_timeout_ms");
    if (sandbox_package_guest_timeout_ms < 60_000)
        @compileError("sandbox_package_guest_timeout_ms must be at least 60s");
}
