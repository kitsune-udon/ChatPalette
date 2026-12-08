const std = @import("std");
const manifest = @import("tools/manifest.zig");

const CoreModules = struct {
    modules: std.EnumArray(manifest.ModuleImport, *std.Build.Module),

    fn resolve(self: CoreModules, import_kind: manifest.ModuleImport) *std.Build.Module {
        return self.modules.get(import_kind);
    }

    fn create(
        b: *std.Build,
        target: std.Build.ResolvedTarget,
        opt: std.builtin.OptimizeMode,
    ) CoreModules {
        var result: CoreModules = .{
            .modules = std.EnumArray(manifest.ModuleImport, *std.Build.Module).initUndefined(),
        };
        inline for (manifest.module_specs) |spec| {
            const mod = b.createModule(.{
                .root_source_file = b.path(spec.root_source_file),
                .target = target,
                .optimize = opt,
                .link_libc = spec.link_libc,
            });
            for (spec.imports) |imp| mod.addImport(@tagName(imp), result.modules.get(imp));
            for (spec.libraries) |library| mod.linkSystemLibrary(library, .{});
            result.modules.set(spec.id, mod);
        }
        return result;
    }
};

const UnitTestTarget = struct {
    compile: *std.Build.Step.Compile,
    run: *std.Build.Step.Run,
};

fn addUnitTest(
    b: *std.Build,
    name: []const u8,
    root_module: *std.Build.Module,
    filters: []const []const u8,
) UnitTestTarget {
    const compile = b.addTest(.{ .name = name, .root_module = root_module, .filters = filters });
    const run = b.addRunArtifact(compile);
    return .{ .compile = compile, .run = run };
}

const ModuleConfig = struct {
    root_source_file: []const u8,
    imports: []const manifest.ModuleImport = &.{},
    libraries: []const []const u8 = &.{},
    rc_file: ?[]const u8 = null,
};

fn createConfiguredModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    opt: std.builtin.OptimizeMode,
    mods: CoreModules,
    cfg: ModuleConfig,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(cfg.root_source_file),
        .target = target,
        .optimize = opt,
        .link_libc = true,
    });
    for (cfg.imports) |imp| module.addImport(@tagName(imp), mods.resolve(imp));
    if (cfg.rc_file) |rc| module.addWin32ResourceFile(.{ .file = b.path(rc) });
    for (cfg.libraries) |library| module.linkSystemLibrary(library, .{});
    return module;
}

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu });
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Optimize mode") orelse .ReleaseSafe;
    const test_optimize = b.option(std.builtin.OptimizeMode, "test-optimize", "Optimize mode for unit test targets") orelse optimize;
    const test_filters = b.option([]const []const u8, "test-filter", "Filter unit tests by name substring (repeatable)") orelse &.{};

    const prod = CoreModules.create(b, target, optimize);
    const test_mods = if (test_optimize == optimize) prod else CoreModules.create(b, target, test_optimize);

    const app_module = createConfiguredModule(b, target, optimize, prod, .{
        .root_source_file = "src/main.zig",
        .imports = &.{.desktop},
        .rc_file = "src/desktop/app.rc",
    });
    const app = b.addExecutable(.{ .name = "ChatPalette", .root_module = app_module });
    app.subsystem = .Windows;
    const app_install = b.addInstallArtifact(app, .{});
    b.getInstallStep().dependOn(&app_install.step);

    const tools_cfg: ModuleConfig = .{
        .root_source_file = "tools/main.zig",
        .imports = &.{.win_abi_core},
        .libraries = &manifest.tools_libraries,
        .rc_file = "tools/cli.rc",
    };
    const tools_module = createConfiguredModule(b, target, optimize, prod, tools_cfg);
    const tools = b.addExecutable(.{ .name = "chatpalette-tools", .root_module = tools_module });
    const tools_install = b.addInstallArtifact(tools, .{});
    const tools_cli_step = b.step("tools-cli", "Build only the chatpalette-tools CLI");
    tools_cli_step.dependOn(&tools_install.step);

    const tools_step = b.step("tools", "Build the Zig validation and packaging tools");
    const check_standalone_tools = b.step("check-standalone-tools", "Compile-check all standalone integration test executables");
    tools_step.dependOn(&tools_install.step);

    for (manifest.standalone_tools) |tool| {
        const cfg: ModuleConfig = .{
            .root_source_file = tool.source,
            .imports = tool.imports,
            .libraries = tool.libraries,
            .rc_file = "tools/cli.rc",
        };
        const executable = b.addExecutable(.{ .name = tool.name, .root_module = createConfiguredModule(b, target, optimize, prod, cfg) });
        tools_step.dependOn(&b.addInstallArtifact(executable, .{}).step);
        const check_exe = if (test_optimize == optimize)
            executable
        else
            b.addExecutable(.{ .name = tool.name, .root_module = createConfiguredModule(b, target, test_optimize, test_mods, cfg) });
        check_standalone_tools.dependOn(&check_exe.step);
    }

    const tools_test_module = if (test_optimize == optimize)
        tools_module
    else
        createConfiguredModule(b, target, test_optimize, test_mods, tools_cfg);

    const arch_check_module = b.createModule(.{
        .root_source_file = b.path("tools/hygiene_tests.zig"),
        .target = target,
        .optimize = test_optimize,
        .link_libc = false,
    });
    arch_check_module.addImport("spec_constants", test_mods.resolve(.spec_constants));
    arch_check_module.addImport("domain", test_mods.resolve(.domain));
    arch_check_module.addImport("desktop_core", test_mods.resolve(.desktop_core));
    arch_check_module.addImport("ui_contract", test_mods.resolve(.ui_contract));
    arch_check_module.addAnonymousImport("toolchain_json", .{ .root_source_file = b.path("toolchain.json") });
    const arch_check = addUnitTest(b, "chatpalette-arch-checks", arch_check_module, test_filters);
    const check_arch_step = b.step("check-arch", "Run zero-Win32 executable architecture spec and hygiene checks");
    check_arch_step.dependOn(&arch_check.run.step);

    const test_headless_step = b.step("test-headless", "Run all headless unit test suites (zero HWND/GDI/COM-worker)");
    test_headless_step.dependOn(check_arch_step);

    const test_desktop_step = b.step("test-desktop", "Run desktop-session GUI, GDI, and COM-worker unit tests");

    const test_step = b.step("test", "Run all native tests (headless + desktop) on Windows x64");
    test_step.dependOn(test_headless_step);
    test_step.dependOn(test_desktop_step);

    const ci_step = b.step("ci", "Run full headless CI gate (install, tools-cli, check-arch, headless tests, desktop UI test compile, standalone tools)");
    ci_step.dependOn(&app_install.step);
    ci_step.dependOn(tools_cli_step);
    ci_step.dependOn(test_headless_step);
    ci_step.dependOn(check_standalone_tools);

    inline for (manifest.unit_test_specs) |spec| {
        const root_module: *std.Build.Module = switch (spec.module) {
            .reuse => |mod_id| test_mods.resolve(mod_id),
            .tools_cli => tools_test_module,
            .composite => |cfg| createConfiguredModule(b, target, test_optimize, test_mods, .{
                .root_source_file = cfg.root_source_file,
                .imports = cfg.imports,
                .libraries = cfg.libraries,
            }),
        };
        const unit_target = addUnitTest(b, spec.name, root_module, test_filters);
        switch (spec.group) {
            .headless => test_headless_step.dependOn(&unit_target.run.step),
            .desktop_ui => {
                test_desktop_step.dependOn(&unit_target.run.step);
                ci_step.dependOn(&unit_target.compile.step);
            },
        }
    }
}
