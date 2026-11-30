const std = @import("std");
const manifest = @import("tools/manifest.zig");

const CoreModules = struct {
    spec_constants: *std.Build.Module,
    win_abi_core: *std.Build.Module,
    domain: *std.Build.Module,
    ui_contract: *std.Build.Module,
    worker_frame: *std.Build.Module,
    resolve_deadline: *std.Build.Module,
    input_channel: *std.Build.Module,
    desktop_win: *std.Build.Module,
    worker_client: *std.Build.Module,
    worker_client_test_support: *std.Build.Module,
    worker_keyboard: *std.Build.Module,
    storage: *std.Build.Module,
    worker: *std.Build.Module,
    desktop_deps: DesktopImports,
    desktop_module: *std.Build.Module,
    product: *std.Build.Module,
    tool_support: *std.Build.Module,

    fn resolve(self: CoreModules, import_kind: manifest.ModuleImport) *std.Build.Module {
        return switch (import_kind) {
            .spec_constants => self.spec_constants,
            .win_abi_core => self.win_abi_core,
            .domain => self.domain,
            .storage => self.storage,
            .ui_contract => self.ui_contract,
            .worker_frame => self.worker_frame,
            .worker_keyboard => self.worker_keyboard,
            .worker => self.worker,
            .worker_client => self.worker_client,
            .worker_client_test_support => self.worker_client_test_support,
            .desktop_win => self.desktop_win,
            .desktop => self.desktop_module,
            .chatpalette => self.product,
            .tool_support => self.tool_support,
        };
    }

    fn create(
        b: *std.Build,
        target: std.Build.ResolvedTarget,
        opt: std.builtin.OptimizeMode,
        version: *std.Build.Step.Options,
    ) CoreModules {
        const spec_constants = b.createModule(.{
            .root_source_file = b.path("src/spec_constants.zig"),
            .target = target,
            .optimize = opt,
        });
        const win_abi_core = b.createModule(.{
            .root_source_file = b.path("src/win32/core.zig"),
            .target = target,
            .optimize = opt,
        });
        const domain = b.createModule(.{
            .root_source_file = b.path("src/domain/root.zig"),
            .target = target,
            .optimize = opt,
        });
        domain.addImport("spec_constants", spec_constants);

        const ui_contract = b.createModule(.{
            .root_source_file = b.path("src/desktop/ui_contract.zig"),
            .target = target,
            .optimize = opt,
        });
        const worker_frame = b.createModule(.{
            .root_source_file = b.path("src/worker_frame.zig"),
            .target = target,
            .optimize = opt,
        });
        worker_frame.addImport("spec_constants", spec_constants);
        worker_frame.addImport("domain", domain);
        const resolve_deadline = b.createModule(.{
            .root_source_file = b.path("src/resolve_deadline.zig"),
            .target = target,
            .optimize = opt,
        });
        resolve_deadline.addImport("spec_constants", spec_constants);
        resolve_deadline.addImport("win_abi_core", win_abi_core);
        const input_channel = b.createModule(.{
            .root_source_file = b.path("src/ipc/input_channel.zig"),
            .target = target,
            .optimize = opt,
        });
        input_channel.addImport("domain", domain);
        input_channel.addImport("win_abi_core", win_abi_core);

        const desktop_win = b.createModule(.{
            .root_source_file = b.path("src/desktop/win.zig"),
            .target = target,
            .optimize = opt,
            .link_libc = true,
        });
        desktop_win.addImport("spec_constants", spec_constants);
        desktop_win.addImport("ui_contract", ui_contract);
        desktop_win.addImport("win_abi_core", win_abi_core);
        for (manifest.desktop_libraries) |library|
            desktop_win.linkSystemLibrary(library, .{});

        const worker_client = b.createModule(.{
            .root_source_file = b.path("src/desktop/worker_client.zig"),
            .target = target,
            .optimize = opt,
            .link_libc = true,
        });
        worker_client.addImport("spec_constants", spec_constants);
        worker_client.addImport("resolve_deadline", resolve_deadline);
        worker_client.addImport("worker_frame", worker_frame);
        worker_client.addImport("desktop_win", desktop_win);

        const worker_client_test_support = b.createModule(.{
            .root_source_file = b.path("src/desktop/worker_client_test_support.zig"),
            .target = target,
            .optimize = opt,
            .link_libc = true,
        });
        worker_client_test_support.addImport("resolve_deadline", resolve_deadline);
        worker_client_test_support.addImport("worker_frame", worker_frame);
        worker_client_test_support.addImport("worker_client", worker_client);

        const worker_keyboard = b.createModule(.{
            .root_source_file = b.path("src/worker/keyboard.zig"),
            .target = target,
            .optimize = opt,
            .link_libc = true,
        });
        worker_keyboard.addImport("domain", domain);
        worker_keyboard.addImport("input_channel", input_channel);
        worker_keyboard.addImport("win_abi_core", win_abi_core);
        worker_keyboard.linkSystemLibrary("user32", .{});

        const storage = b.createModule(.{
            .root_source_file = b.path("src/storage/store.zig"),
            .target = target,
            .optimize = opt,
            .link_libc = true,
        });
        storage.addImport("spec_constants", spec_constants);
        storage.addImport("domain", domain);

        const worker = b.createModule(.{
            .root_source_file = b.path("src/worker/main.zig"),
            .target = target,
            .optimize = opt,
            .link_libc = true,
        });
        worker.addImport("spec_constants", spec_constants);
        worker.addImport("domain", domain);
        worker.addImport("worker_frame", worker_frame);
        worker.addImport("resolve_deadline", resolve_deadline);
        worker.addImport("input_channel", input_channel);
        worker.addImport("worker_keyboard", worker_keyboard);
        worker.addImport("win_abi_core", win_abi_core);
        for (manifest.worker_libraries) |library|
            worker.linkSystemLibrary(library, .{});

        const desktop_deps: DesktopImports = .{
            .spec_constants = spec_constants,
            .domain = domain,
            .ui_contract = ui_contract,
            .worker_frame = worker_frame,
            .resolve_deadline = resolve_deadline,
            .input_channel = input_channel,
            .storage = storage,
            .desktop_win = desktop_win,
            .worker_client = worker_client,
            .worker_client_test_support = worker_client_test_support,
        };

        const desktop_module = b.createModule(.{
            .root_source_file = b.path("src/desktop/main.zig"),
            .target = target,
            .optimize = opt,
            .link_libc = true,
        });
        desktop_module.addOptions("app_info", version);
        wireDesktopImports(desktop_module, desktop_deps, false);

        const product = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = opt,
            .link_libc = true,
        });
        product.addImport("spec_constants", spec_constants);
        product.addImport("domain", domain);
        product.addImport("ui_contract", ui_contract);
        product.addImport("worker_frame", worker_frame);
        product.addImport("desktop", desktop_module);
        product.addImport("desktop_win", desktop_win);
        product.addImport("worker_client_test_support", worker_client_test_support);
        product.addImport("storage", storage);
        product.addImport("worker", worker);
        product.addImport("worker_keyboard", worker_keyboard);

        const tool_support = b.createModule(.{
            .root_source_file = b.path("tools/support.zig"),
            .target = target,
            .optimize = opt,
            .link_libc = true,
        });
        tool_support.addImport("win_abi_core", win_abi_core);

        return .{
            .spec_constants = spec_constants,
            .win_abi_core = win_abi_core,
            .domain = domain,
            .ui_contract = ui_contract,
            .worker_frame = worker_frame,
            .resolve_deadline = resolve_deadline,
            .input_channel = input_channel,
            .desktop_win = desktop_win,
            .worker_client = worker_client,
            .worker_client_test_support = worker_client_test_support,
            .worker_keyboard = worker_keyboard,
            .storage = storage,
            .worker = worker,
            .desktop_deps = desktop_deps,
            .desktop_module = desktop_module,
            .product = product,
            .tool_support = tool_support,
        };
    }
};

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu });
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Optimize mode") orelse .ReleaseSafe;
    const test_optimize = b.option(std.builtin.OptimizeMode, "test-optimize", "Optimize mode for unit test targets") orelse optimize;
    const skip_source_check = b.option(bool, "skip-source-check", "Skip source-check inside ci when already executed as a separate fail-fast step") orelse false;
    const version = b.addOptions();
    version.addOption([]const u8, "version", std.mem.trim(u8, @embedFile("VERSION"), " \r\n\t"));

    const prod = CoreModules.create(b, target, optimize, version);
    // Reuse the production module graph when `test_optimize == optimize` (zero extra compile cost);
    // construct an isolated `test_optimize` module graph only when `-Dtest-optimize` differs.
    const test_mods = if (test_optimize == optimize) prod else CoreModules.create(b, target, test_optimize, version);

    const app_module = createAppModule(b, target, optimize, prod.desktop_module, prod.worker);
    const app = b.addExecutable(.{ .name = "ChatPalette", .root_module = app_module });
    app.subsystem = .Windows;
    const app_install = b.addInstallArtifact(app, .{});
    b.getInstallStep().dependOn(&app_install.step);

    // Zero-@cImport core tools module: imports only pure spec_constants + win_abi_core (heavy source-check/benchmark/compare/browser run in sibling EXEs).
    const tools_module = createToolsModule(b, target, optimize, prod.spec_constants, prod.win_abi_core);
    const tools = b.addExecutable(.{ .name = "chatpalette-tools", .root_module = tools_module });
    const tools_install = b.addInstallArtifact(tools, .{});
    b.step("tools-cli", "Build only the chatpalette-tools CLI").dependOn(&tools_install.step);

    const tools_step = b.step("tools", "Build the Zig validation and packaging tools");
    const ci_tools_step = b.step("ci-tools", "Build only the validation tools required for headless CI");
    const freeze_tools_step = b.step("freeze-tools", "Build only the validation tools required for release freeze");
    const check_standalone_tools = b.step("check-standalone-tools", "Compile-check all standalone tools and integration test executables");
    tools_step.dependOn(&tools_install.step);
    ci_tools_step.dependOn(&tools_install.step);
    freeze_tools_step.dependOn(&tools_install.step);

    const standalone_tools = manifest.standalone_tools;
    var installs: [standalone_tools.len + manifest.unit_test_artifact_count]*std.Build.Step.InstallArtifact = undefined;
    const source_check_module = b.createModule(.{
        .root_source_file = b.path("tools/source_check_tool.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    var source_check_exe: *std.Build.Step.Compile = undefined;
    var source_check_install: *std.Build.Step.InstallArtifact = undefined;
    var worker_lifecycle_exe: *std.Build.Step.Compile = undefined;
    for (standalone_tools, installs[0..standalone_tools.len]) |tool, *install| {
        const is_source_check = std.mem.eql(u8, tool.name, "chatpalette-source-check");
        const is_worker_lifecycle = std.mem.eql(u8, tool.name, "chatpalette-worker-lifecycle-test");
        const module = if (is_source_check) source_check_module else b.createModule(.{
            .root_source_file = b.path(tool.source),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        for (tool.imports) |imp| {
            module.addImport(@tagName(imp), prod.resolve(imp));
        }
        if (tool.win32_resource) {
            module.addWin32ResourceFile(.{ .file = b.path("src/desktop/app.rc") });
        }
        for (tool.libraries) |library| module.linkSystemLibrary(library, .{});
        const executable = b.addExecutable(.{ .name = tool.name, .root_module = module });
        install.* = b.addInstallArtifact(executable, .{});
        if (is_source_check) {
            source_check_exe = executable;
            source_check_install = install.*;
        }
        if (is_worker_lifecycle) {
            worker_lifecycle_exe = executable;
        }
        tools_step.dependOn(&install.*.step);
        check_standalone_tools.dependOn(&executable.step);
        if (tool.ci) ci_tools_step.dependOn(&install.*.step);
        if (tool.freeze) freeze_tools_step.dependOn(&install.*.step);
    }
    b.step("source-check-tool", "Build only the standalone chatpalette-source-check binary").dependOn(&source_check_install.step);

    const run_source_check = b.addRunArtifact(source_check_exe);
    run_source_check.has_side_effects = true;
    run_source_check.addArgs(&.{b.pathFromRoot(".")});
    b.step("source-check", "Run static source and documentation checks").dependOn(&run_source_check.step);

    const run_worker_lifecycle = b.addRunArtifact(worker_lifecycle_exe);
    run_worker_lifecycle.has_side_effects = true;
    run_worker_lifecycle.addFileArg(app.getEmittedBin());
    _ = run_worker_lifecycle.addOutputDirectoryArg("worker-lifecycle");
    run_worker_lifecycle.addArg("--fresh-in");
    b.step("test-worker-lifecycle", "Run headless worker lifecycle integration test").dependOn(&run_worker_lifecycle.step);

    const domain = test_mods.domain;
    const storage = test_mods.storage;
    const worker = test_mods.worker;
    const spec_constants = test_mods.spec_constants;
    const resolve_deadline = test_mods.resolve_deadline;
    const worker_frame = test_mods.worker_frame;
    const input_channel = test_mods.input_channel;
    const worker_keyboard = test_mods.worker_keyboard;
    const desktop_win = test_mods.desktop_win;
    const worker_client = test_mods.worker_client;
    const worker_client_test_support = test_mods.worker_client_test_support;

    const domain_tests = b.addTest(.{ .name = "chatpalette-domain-tests", .root_module = domain });
    const run_domain_tests = b.addRunArtifact(domain_tests);
    const storage_tests = b.addTest(.{ .name = "chatpalette-storage-tests", .root_module = storage });
    const run_storage_tests = b.addRunArtifact(storage_tests);
    const worker_tests = b.addTest(.{ .name = "chatpalette-worker-tests", .root_module = worker });
    const run_worker_tests = b.addRunArtifact(worker_tests);

    const spec_constants_tests = b.addTest(.{ .name = "chatpalette-spec-constants-tests", .root_module = spec_constants });
    const run_spec_constants_tests = b.addRunArtifact(spec_constants_tests);
    const resolve_deadline_tests = b.addTest(.{ .name = "chatpalette-resolve-deadline-tests", .root_module = resolve_deadline });
    const run_resolve_deadline_tests = b.addRunArtifact(resolve_deadline_tests);
    const worker_frame_tests = b.addTest(.{ .name = "chatpalette-worker-frame-tests", .root_module = worker_frame });
    const run_worker_frame_tests = b.addRunArtifact(worker_frame_tests);
    const input_channel_tests = b.addTest(.{ .name = "chatpalette-input-channel-tests", .root_module = input_channel });
    const run_input_channel_tests = b.addRunArtifact(input_channel_tests);
    const worker_keyboard_tests = b.addTest(.{ .name = "chatpalette-worker-keyboard-tests", .root_module = worker_keyboard });
    const run_worker_keyboard_tests = b.addRunArtifact(worker_keyboard_tests);
    const desktop_win_tests = b.addTest(.{ .name = "chatpalette-desktop-win-tests", .root_module = desktop_win });
    const run_desktop_win_tests = b.addRunArtifact(desktop_win_tests);
    const worker_client_tests = b.addTest(.{ .name = "chatpalette-worker-client-tests", .root_module = worker_client });
    const run_worker_client_tests = b.addRunArtifact(worker_client_tests);
    const worker_client_test_support_tests = b.addTest(.{ .name = "chatpalette-worker-client-test-support-tests", .root_module = worker_client_test_support });
    const run_worker_client_test_support_tests = b.addRunArtifact(worker_client_test_support_tests);

    // Lightweight zero-@cImport desktop-core unit test target for fast headless iteration.
    const desktop_core_module = b.createModule(.{
        .root_source_file = b.path("src/desktop/core_tests.zig"),
        .target = target,
        .optimize = test_optimize,
        .link_libc = true,
    });
    wireDesktopImports(desktop_core_module, test_mods.desktop_deps, false);
    const desktop_core_tests = b.addTest(.{ .name = "chatpalette-desktop-core-tests", .root_module = desktop_core_module });
    const run_desktop_core_tests = b.addRunArtifact(desktop_core_tests);

    // Desktop UI screen test target (Palette, Management, Support, StatusTip, ReactionProgress, ReactionTimer).
    const desktop_ui_module = b.createModule(.{
        .root_source_file = b.path("src/desktop/ui_tests.zig"),
        .target = target,
        .optimize = test_optimize,
        .link_libc = true,
    });
    wireDesktopImports(desktop_ui_module, test_mods.desktop_deps, false);
    const desktop_ui_tests = b.addTest(.{ .name = "chatpalette-desktop-ui-tests", .root_module = desktop_ui_module });
    const run_desktop_ui_tests = b.addRunArtifact(desktop_ui_tests);
    run_desktop_ui_tests.setEnvironmentVariable("CHATPALETTE_TEST_SESSION", "desktop-only");

    // Isolated app test module attaching worker_client_test_support outside production desktop_module.
    const app_test_module = b.createModule(.{
        .root_source_file = b.path("src/desktop/main.zig"),
        .target = target,
        .optimize = test_optimize,
        .link_libc = true,
    });
    app_test_module.addOptions("app_info", version);
    wireDesktopImports(app_test_module, test_mods.desktop_deps, true);
    const app_tests = b.addTest(.{ .name = "chatpalette-app-tests", .root_module = app_test_module });
    const run_app_headless = b.addRunArtifact(app_tests);
    const run_app_desktop = b.addRunArtifact(app_tests);
    run_app_desktop.setEnvironmentVariable("CHATPALETTE_TEST_SESSION", "desktop-only");

    const tools_test_module = if (test_optimize == optimize) tools_module else createToolsModule(b, target, test_optimize, test_mods.spec_constants, test_mods.win_abi_core);
    const tool_tests = b.addTest(.{ .name = "chatpalette-tools-tests", .root_module = tools_test_module });
    const run_tool_tests = b.addRunArtifact(tool_tests);

    const source_check_test_module = if (test_optimize == optimize) source_check_module else blk: {
        const mod = b.createModule(.{
            .root_source_file = b.path("tools/source_check_tool.zig"),
            .target = target,
            .optimize = test_optimize,
            .link_libc = true,
        });
        for (manifest.standalone_tools) |spec| {
            if (std.mem.eql(u8, spec.name, "chatpalette-source-check")) {
                for (spec.imports) |imp|
                    mod.addImport(@tagName(imp), test_mods.resolve(imp));
                for (spec.libraries) |library|
                    mod.linkSystemLibrary(library, .{});
                break;
            }
        }
        break :blk mod;
    };
    const source_check_tests = b.addTest(.{ .name = "chatpalette-source-check-tests", .root_module = source_check_test_module });
    const run_source_check_tests = b.addRunArtifact(source_check_tests);

    const tools_extra_module = b.createModule(.{
        .root_source_file = b.path("tools/tools_extra_tests.zig"),
        .target = target,
        .optimize = test_optimize,
        .link_libc = true,
    });
    for (manifest.tools_extra_imports) |imp|
        tools_extra_module.addImport(@tagName(imp), test_mods.resolve(imp));
    for (manifest.tools_extra_libraries) |library|
        tools_extra_module.linkSystemLibrary(library, .{});
    const tools_extra_tests = b.addTest(.{ .name = "chatpalette-tools-extra-tests", .root_module = tools_extra_module });
    const run_tools_extra_tests = b.addRunArtifact(tools_extra_tests);

    // Zero-@cImport headless integration unit tests (pure-Zig COM/TSF/IMM bindings).
    const integration_unit_module = b.createModule(.{
        .root_source_file = b.path("tests/integration/unit_tests.zig"),
        .target = target,
        .optimize = test_optimize,
        .link_libc = true,
    });
    for (manifest.integration_unit_imports) |imp|
        integration_unit_module.addImport(@tagName(imp), test_mods.resolve(imp));
    for (manifest.integration_unit_libraries) |library|
        integration_unit_module.linkSystemLibrary(library, .{});
    const integration_unit_tests = b.addTest(.{ .name = "chatpalette-integration-unit-tests", .root_module = integration_unit_module });
    const run_integration_unit_tests = b.addRunArtifact(integration_unit_tests);

    // Explicitly isolate every headless unit runner from any ambient `CHATPALETTE_TEST_SESSION=desktop-only`.
    for ([_]*std.Build.Step.Run{
        run_domain_tests,
        run_storage_tests,
        run_worker_tests,
        run_spec_constants_tests,
        run_resolve_deadline_tests,
        run_worker_frame_tests,
        run_input_channel_tests,
        run_worker_keyboard_tests,
        run_desktop_win_tests,
        run_worker_client_tests,
        run_worker_client_test_support_tests,
        run_desktop_core_tests,
        run_app_headless,
        run_tool_tests,
        run_source_check_tests,
        run_tools_extra_tests,
        run_integration_unit_tests,
    }) |headless_run| {
        headless_run.setEnvironmentVariable("CHATPALETTE_TEST_SESSION", "headless");
    }

    const test_modules_step = b.step("test-modules", "Run direct unit tests for independent shared and leaf modules");
    test_modules_step.dependOn(&run_spec_constants_tests.step);
    test_modules_step.dependOn(&run_resolve_deadline_tests.step);
    test_modules_step.dependOn(&run_worker_frame_tests.step);
    test_modules_step.dependOn(&run_input_channel_tests.step);
    test_modules_step.dependOn(&run_worker_keyboard_tests.step);
    test_modules_step.dependOn(&run_desktop_win_tests.step);
    test_modules_step.dependOn(&run_worker_client_tests.step);
    test_modules_step.dependOn(&run_worker_client_test_support_tests.step);

    b.step("test-domain", "Run pure domain unit tests").dependOn(&run_domain_tests.step);
    b.step("test-shortcuts", "Run shortcut unit tests (via domain test suite)").dependOn(&run_domain_tests.step);
    b.step("test-storage", "Run SQLite storage unit tests").dependOn(&run_storage_tests.step);
    b.step("test-worker", "Run headless worker unit tests").dependOn(&run_worker_tests.step);
    b.step("test-desktop-core", "Run lightweight headless desktop-core unit tests").dependOn(&run_desktop_core_tests.step);
    b.step("test-desktop-ui", "Run desktop GUI screen unit tests").dependOn(&run_desktop_ui_tests.step);
    b.step("test-app-headless", "Run app unit tests that do not require a desktop").dependOn(&run_app_headless.step);
    b.step("test-app-desktop", "Run desktop-session app unit tests").dependOn(&run_app_desktop.step);

    const test_tools_step = b.step("test-tools", "Run validation tool and integration fixture unit tests");
    test_tools_step.dependOn(&run_tool_tests.step);
    test_tools_step.dependOn(&run_source_check_tests.step);
    test_tools_step.dependOn(&run_tools_extra_tests.step);
    test_tools_step.dependOn(&run_integration_unit_tests.step);

    const test_headless_step = b.step("test-headless", "Run all headless unit test suites");
    test_headless_step.dependOn(&run_domain_tests.step);
    test_headless_step.dependOn(&run_storage_tests.step);
    test_headless_step.dependOn(&run_worker_tests.step);
    test_headless_step.dependOn(test_modules_step);
    test_headless_step.dependOn(&run_desktop_core_tests.step);
    test_headless_step.dependOn(&run_app_headless.step);
    test_headless_step.dependOn(test_tools_step);

    const test_step = b.step("test", "Run native tests on Windows x64");
    test_step.dependOn(test_headless_step);
    test_step.dependOn(&run_desktop_ui_tests.step);
    test_step.dependOn(&run_app_desktop.step);

    const ci_step = b.step("ci", "Run full headless CI gate (source-check, install, ci-tools, headless tests, desktop UI test compile, worker-lifecycle, standalone tools)");
    if (!skip_source_check) ci_step.dependOn(&run_source_check.step);
    ci_step.dependOn(&app_install.step);
    ci_step.dependOn(ci_tools_step);
    ci_step.dependOn(test_headless_step);
    ci_step.dependOn(&desktop_ui_tests.step);
    ci_step.dependOn(&run_worker_lifecycle.step);
    ci_step.dependOn(check_standalone_tools);

    const freeze_test_artifacts = b.step("freeze-test-artifacts", "Install the native test executables required by freeze");
    const test_artifacts = b.step("test-artifacts", "Install all native test executables");
    test_artifacts.dependOn(freeze_test_artifacts);
    const release_test_exes = [_]*std.Build.Step.Compile{
        app_tests,
        desktop_core_tests,
        desktop_ui_tests,
        desktop_win_tests,
        domain_tests,
        input_channel_tests,
        resolve_deadline_tests,
        spec_constants_tests,
        storage_tests,
        worker_client_test_support_tests,
        worker_client_tests,
        worker_frame_tests,
        worker_keyboard_tests,
        worker_tests,
        tool_tests,
        tools_extra_tests,
        source_check_tests,
        integration_unit_tests,
    };
    comptime {
        if (release_test_exes.len != manifest.unit_test_artifact_count)
            @compileError("release_test_exes count must match manifest.unit_test_artifact_count");
    }
    for (manifest.unit_test_specs) |spec| {
        var matches: usize = 0;
        for (release_test_exes) |exe| {
            if (std.mem.eql(u8, exe.name, spec.name)) matches += 1;
        }
        if (matches != 1) {
            std.debug.panic("release_test_exes mismatch for manifest.unit_test_specs entry '{s}' (matches={d})", .{ spec.name, matches });
        }
    }
    for (installs[standalone_tools.len .. standalone_tools.len + release_test_exes.len], release_test_exes) |*install, executable| {
        install.* = b.addInstallArtifact(executable, .{});
        freeze_test_artifacts.dependOn(&install.*.step);
    }

    addFocusedCheck(b, tools, run_source_check, source_check_install, app_install, &installs);
}

const DesktopImports = struct {
    spec_constants: *std.Build.Module,
    domain: *std.Build.Module,
    ui_contract: *std.Build.Module,
    worker_frame: *std.Build.Module,
    resolve_deadline: *std.Build.Module,
    input_channel: *std.Build.Module,
    storage: *std.Build.Module,
    desktop_win: *std.Build.Module,
    worker_client: *std.Build.Module,
    worker_client_test_support: *std.Build.Module,
};

fn wireDesktopImports(module: *std.Build.Module, deps: DesktopImports, include_test_support: bool) void {
    module.addImport("spec_constants", deps.spec_constants);
    module.addImport("domain", deps.domain);
    module.addImport("ui_contract", deps.ui_contract);
    module.addImport("worker_frame", deps.worker_frame);
    module.addImport("resolve_deadline", deps.resolve_deadline);
    module.addImport("input_channel", deps.input_channel);
    module.addImport("storage", deps.storage);
    module.addImport("desktop_win", deps.desktop_win);
    module.addImport("worker_client", deps.worker_client);
    if (include_test_support) {
        module.addImport("worker_client_test_support", deps.worker_client_test_support);
    }
    for (manifest.desktop_libraries) |library|
        module.linkSystemLibrary(library, .{});
}

fn createToolsModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    spec_constants: *std.Build.Module,
    win_abi_core: *std.Build.Module,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("tools/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("spec_constants", spec_constants);
    module.addImport("win_abi_core", win_abi_core);
    for (manifest.tools_libraries) |library|
        module.linkSystemLibrary(library, .{});
    return module;
}

fn createAppModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    desktop_module: *std.Build.Module,
    worker: *std.Build.Module,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("desktop", desktop_module);
    module.addImport("worker", worker);
    module.addWin32ResourceFile(.{ .file = b.path("src/desktop/app.rc") });
    for (manifest.app_libraries) |library|
        module.linkSystemLibrary(library, .{});
    return module;
}

fn addFocusedCheck(
    b: *std.Build,
    tools: *std.Build.Step.Compile,
    run_source_check: *std.Build.Step.Run,
    source_check_install: *std.Build.Step.InstallArtifact,
    app: *std.Build.Step.InstallArtifact,
    artifacts: []const *std.Build.Step.InstallArtifact,
) void {
    const name = b.option([]const u8, "test-case", "Registered native test for the check step");
    const output = b.option([]const u8, "test-results", "New directory for check results");
    const session = b.option(manifest.Session, "test-session", "Select desktop explicitly for tests that use the current interactive session");
    const browser_exe = b.option([]const u8, "browser-exe", "Path to a browser executable for the browser fixture");
    const legacy_browser_exe = b.option([]const u8, "brave-exe", "Legacy alias for -Dbrowser-exe");
    const check = b.step("check", "Build and run one registered native test with the source check");
    if (name == null or output == null or output.?.len == 0) {
        check.dependOn(&b.addFail("check requires -Dtest-case=<name> and -Dtest-results=<new-dir>").step);
        return;
    }
    const index = manifest.testCaseIndex(name.?) orelse {
        check.dependOn(&b.addFail(b.fmt("Unknown native test '{s}'. See chatpalette-tools test-list.", .{name.?})).step);
        return;
    };
    const selected = manifest.test_cases[index];
    const artifact = for (artifacts) |entry| {
        if (std.mem.eql(u8, entry.dest_sub_path, selected.executable)) break entry;
    } else @panic("A registered native test has no install artifact");

    const run = b.addRunArtifact(tools);
    run.has_side_effects = true;
    run.step.dependOn(&artifact.step);
    run.step.dependOn(&source_check_install.step);
    if (selected.kind.usesApplication()) run.step.dependOn(&app.step);
    if (selected.kind == .browser and session == null) {
        const browser_path = browser_exe orelse legacy_browser_exe orelse {
            check.dependOn(&b.addFail("The browser fixture runs in Windows Sandbox by default. Pass -Dbrowser-exe=<path-to-browser-exe>.").step);
            return;
        };
        run.step.dependOn(&run_source_check.step);
        run.addArgs(&.{
            "sandbox-browser",
            b.getInstallPath(.bin, app.dest_sub_path),
            b.getInstallPath(.bin, artifact.dest_sub_path),
            b.pathFromRoot(browser_path),
            b.pathFromRoot(output.?),
        });
    } else if (selected.kind == .transfer and session == null) {
        if (browser_exe != null or legacy_browser_exe != null) {
            check.dependOn(&b.addFail("-Dbrowser-exe is only valid for browser-fixture, not transfer").step);
            return;
        }
        run.step.dependOn(&run_source_check.step);
        run.addArgs(&.{
            "sandbox-transfer",
            b.getInstallPath(.bin, app.dest_sub_path),
            b.getInstallPath(.bin, artifact.dest_sub_path),
            b.pathFromRoot(output.?),
        });
    } else {
        const required_session = selected.session;
        if ((session orelse .headless) != required_session) {
            check.dependOn(&b.addFail(b.fmt("{s} requires -Dtest-session={s}", .{ selected.name, @tagName(required_session) })).step);
            return;
        }
        run.addArgs(&.{ "test-run", b.pathFromRoot("."), b.getInstallPath(.bin, ""), b.pathFromRoot(output.?), "--name", selected.name, "--session", @tagName(required_session) });
        if (selected.kind == .browser) {
            if (browser_exe orelse legacy_browser_exe) |path| run.addArgs(&.{ "--browser-exe", b.pathFromRoot(path) });
        } else if (browser_exe != null or legacy_browser_exe != null) {
            check.dependOn(&b.addFail(b.fmt("-Dbrowser-exe is only valid for browser-fixture, not {s}", .{selected.name})).step);
            return;
        }
    }
    check.dependOn(&run.step);
}
