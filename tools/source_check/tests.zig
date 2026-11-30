//! Unit tests for `source_check` v1–v8 guards (extracted from `tools/source_check.zig`).
const std = @import("std");
const spec_constants = @import("spec_constants");
const sc = @import("../source_check.zig");
const doc_check = sc.doc_check;
const legacy_check = sc.legacy_check;
const checkZig = sc.checkZig;
const checkZigDiag = sc.checkZigDiag;
const DesktopImportGraph = sc.DesktopImportGraph;
const WorkerImportGraph = sc.WorkerImportGraph;
const StorageImportGraph = sc.StorageImportGraph;
const TestReachabilityGraph = sc.TestReachabilityGraph;

test "active Zig imports and embedded files stay inside the source snapshot" {
    const alloc = std.testing.allocator;
    try checkZig(alloc, "tools/smoke.zig",
        \\const std = @import("std");
        \\const worker = @import("worker");
        \\const storage = @import("../src/storage/store.zig");
        \\const data = @embedFile("../VERSION");
        \\const legacy_evidence = "tests/test-sandbox.ps1";
    , .zig);
    try checkZig(alloc, "tests/integration/clean_install_scenario.zig",
        \\const version = @cImport({ @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude("windows.h"); });
    , .zig);
    try std.testing.expectError(error.SourceInputOutsideSnapshot, checkZig(alloc, "tools/smoke.zig",
        \\const old = @import("../prototype/zig-worker/main.zig");
    , .zig));
    try std.testing.expectError(error.SourceInputOutsideSnapshot, checkZig(alloc, "src/smoke.zig",
        \\const script = @embedFile("../src/browser/browser_worker.ps1");
    , .zig));
    try std.testing.expectError(error.SourceInputOutsideSnapshot, checkZig(alloc, "src/smoke.zig",
        \\const asset = @embedFile("fixture.html");
    , .zig));
    try std.testing.expectError(error.SourceInputOutsideSnapshot, checkZig(alloc, "tests/integration/probe.zig",
        \\const stale = @import("../.tmp/main.zig");
    , .zig));
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "tools/future.zig",
        \\const argv = .{"C:\\Windows\\System32\\powershell.exe", "-File"};
    , .zig));
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "tools/future.zig",
        \\const argv = .{"C:\\Users\\dev\\AppData\\Local\\Microsoft\\WindowsApps\\pwsh.exe", "-File"};
    , .zig));
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "tools/future.zig",
        \\const argv = .{"C:\\Program Files\\WindowsApps\\Microsoft.PowerShell_7.7.0.0_x64__8wekyb3d8bbwe\\pwsh.exe", "-NoProfile"};
    , .zig));
    try checkZig(alloc, "tools/compare.zig",
        \\const interpreter = "powershell.exe";
    , .zig);
    try checkZig(alloc, "tests/integration/rollback_test.zig",
        \\const interpreter = "AutoHotkey64.exe";
    , .zig);
}

test "the active build and optional package manifest reject legacy source or command paths" {
    const alloc = std.testing.allocator;
    try checkZig(alloc, "build.zig",
        \\const description = "Build tools";
        \\const shape = .{ .source = "tests/integration/browser_fixture.zig" };
        \\const resource = .{ .file = "src/desktop/app.rc" };
        \\const version = @embedFile("VERSION");
    , .zig);
    try std.testing.expectError(error.LegacyBuildDependency, checkZig(alloc, "build.zig",
        \\const bridge = b.path("prototype\\zig-worker\\uia_bridge.c");
    , .zig));
    try std.testing.expectError(error.LegacyBuildDependency, checkZig(alloc, "build.zig",
        \\const child = b.addSystemCommand(&.{"PowerShell.EXE", "-File"});
    , .zig));
    try std.testing.expectError(error.LegacyBuildDependency, checkZig(alloc, "build.zig",
        \\const child = b.addSystemCommand(&.{"pwsh.exe", "-NoProfile"});
    , .zig));
    try std.testing.expectError(error.SourceInputOutsideSnapshot, checkZig(alloc, "build.zig",
        \\const table = .{ .source = "./experimental/main.zig" };
    , .zig));
    try std.testing.expectError(error.LegacyBuildDependency, checkZig(alloc, "build.zig.zon",
        \\.{ .dependencies = .{ .old = .{ .path = "./prototype/zig-worker" } } }
    , .zon));
    try std.testing.expectError(error.LegacyBuildDependency, checkZig(alloc, "build.zig",
        \\const outside = b.path("tests/integration-old/fixture.zig");
    , .zig));
    try std.testing.expectError(error.InvalidZigSource, checkZig(alloc, "build.zig", "const value = ;\n", .zig));
}

test "the source gate rejects constant legacy paths and explicit C registration" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.LegacyBuildDependency, checkZig(alloc, "build.zig",
        \\const command = b.addSystemCommand(&.{ ("power" ++ "shell") ++ ".exe", "-NoProfile" });
    , .zig));
    try std.testing.expectError(error.LegacyBuildDependency, checkZig(alloc, "build.zig",
        \\const name = "bridge" ++ ".c";
    , .zig));
    try std.testing.expectError(error.LegacyBuildDependency, checkZig(alloc, "build.zig",
        \\pub fn build(b: *Build) void {
        \\    b.root_module.addCSourceFiles(.{ .files = source_names });
        \\}
    , .zig));
    try std.testing.expectError(error.SourceInputOutsideSnapshot, checkZig(alloc, "src/main.zig",
        \\const script = @embedFile(("../scripts/" ++ "probe") ++ ".ps1");
    , .zig));
    try checkZig(alloc, "build.zig",
        \\const source = "src/" ++ "powershell.zig";
        \\const version = @embedFile("VER" ++ "SION");
    , .zig);
}

test "the source gate catches a legacy PATH lookup in a direct child launch" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "src/main.zig",
        \\const child = std.process.Child.init(&.{"powershell", "-NoProfile"}, allocator);
    , .zig));
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "src/main.zig",
        \\const child = std.process.Child.run(.{ .allocator = allocator, .argv = &.{("pw" ++ "sh"), "-NoProfile"} });
    , .zig));
    try checkZig(alloc, "src/main.zig",
        \\const expected_absent = "powershell";
        \\const expected_absent_pwsh = "pwsh";
        \\const child = std.process.Child.init(&.{"ChatPalette.exe", "--smoke"}, allocator);
    , .zig);
}

test "release documentation links stay inside the archive" {
    const alloc = std.testing.allocator;
    var root = std.testing.tmpDir(.{});
    defer root.cleanup();
    try root.dir.makePath("docs/user");
    try root.dir.writeFile(.{ .sub_path = "docs/user/reference.md", .data = "# Usage\n## アプリを起動する\n## 登録の検出・確定・同期\n\x60\x60\x60\n## Hidden\n\x60\x60\x60\n~~~\n## TildeHidden\n~~~\n" });
    const guide = "docs/user/guide.md";
    try doc_check.links(alloc, root.dir, guide, "## 0.8.0へ戻す\n[help](reference.md#usage), [日本語](reference.md#%E3%82%A2プリを起動する), [dot](reference.md#登録の検出確定同期), `[ignored](../outside.md)`, [back](#080へ戻す), [home](../../README.md), [file](../../ChatPalette.exe)", null, true);
    try std.testing.expectError(error.DocumentHeadingMissing, doc_check.links(alloc, root.dir, guide, "[bad](reference.md#hidden)", null, true));
    try std.testing.expectError(error.DocumentHeadingMissing, doc_check.links(alloc, root.dir, guide, "[bad](reference.md#tildehidden)", null, true));
    try std.testing.expectError(error.DocumentLinkOutsideCandidate, doc_check.links(alloc, root.dir, guide, "[outside](../index.md)", null, true));
}

test "desktop UI architecture guards reject direct MoveWindow and incomplete screen modules" {
    const alloc = std.testing.allocator;
    try checkZig(alloc, "src/desktop/viewport.zig",
        \\const win = struct { pub fn MoveWindow() void {} };
        \\pub fn place() void { win.MoveWindow(); }
    , .zig);
    try std.testing.expectError(error.DirectMoveWindowOutsideViewport, checkZig(alloc, "src/desktop/management.zig",
        \\const layout = @import("layout.zig");
        \\pub fn place(win: anytype, windows: anytype) void {
        \\    _ = .{ layout.VStack, win.WS_CLIPCHILDREN, win.WM_DPICHANGED, windows.handleSysColorChange, windows.handleCtlColorRoles, windows.GuiFont };
        \\    win.MoveWindow();
        \\}
    , .zig));
    try std.testing.expectError(error.DirectMoveWindowOutsideViewport, checkZig(alloc, "src/desktop/management.zig",
        \\extern "user32" fn MoveWindow() callconv(.winapi) void;
        \\pub fn place() void { MoveWindow(); }
    , .zig));
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/new_dialog.zig",
        \\pub fn open(win: anytype) void { _ = .{ win.RegisterClassW, win.WM_DPICHANGED }; }
    , .zig));
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/split_dialog.zig",
        \\pub fn open(win: anytype) void { _ = .{ win.CreateWindowExW, win.WS_OVERLAPPED }; }
    , .zig));
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/new_dialog.zig",
        \\const layout = @import("layout.zig");
        \\pub fn open(win: anytype, windows: anytype) void {
        \\    _ = .{ layout.VStack, windows.registerClass, win.WS_CLIPCHILDREN, win.WS_CHILD, win.WM_DPICHANGED, windows.handleSysColorChange, windows.handleCtlColorRoles, windows.GuiFont };
        \\}
        \\test "dummy" { _ = win.WS_CLIPSIBLINGS; }
    , .zig));
    try checkZig(alloc, "src/desktop/new_dialog.zig",
        \\const layout = @import("layout.zig");
        \\const WindowShell = @import("window_shell.zig").WindowShell;
        \\pub const Screen = struct {
        \\    shell: WindowShell = .{},
        \\    pub fn open(self: *Screen, win: anytype, windows: anytype) void {
        \\        _ = .{ layout.VStack, windows.registerClass, win.WS_CLIPCHILDREN, win.WS_CHILD | win.WS_CLIPSIBLINGS };
        \\        _ = self.shell.handleCommon();
        \\    }
        \\};
    , .zig);
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/manual_dialog.zig",
        \\const layout = @import("layout.zig");
        \\pub fn open(win: anytype, windows: anytype) void {
        \\    _ = .{ layout.VStack, windows.registerClass, win.WS_CLIPCHILDREN, win.WS_CHILD, win.WS_CLIPSIBLINGS, win.WM_DPICHANGED, windows.handleSysColorChange, windows.handleCtlColorRoles, windows.GuiFont };
        \\}
    , .zig));
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/win.zig",
        \\pub fn create(win: anytype) void { _ = win.WS_CHILD; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const win = @cImport(@cInclude("windows.h"));
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const desk = @import("../desktop/win.zig");
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const desk = @import("..\\desktop\\win.zig");
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { _ = std.os.windows; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\extern "user32" fn MessageBeep(u32) callconv(.winapi) i32;
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/desktop/bad_layer.zig",
        \\const w = @import("../worker/main.zig");
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/storage/bad_layer.zig",
        \\const d = @import("../desktop/win.zig");
    , .zig));
    try std.testing.expectError(error.DesktopPageAllocatorForbidden, checkZig(alloc, "src/desktop/helper.zig",
        \\const std = @import("std");
        \\const alloc = std.heap.page_allocator;
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/worker/bad_layer.zig",
        \\const d = @import("../desktop/win.zig");
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/worker/bad_layer.zig",
        \\const s = @import("../storage/store.zig");
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/ipc/bad_layer.zig",
        \\const w = @import("../worker/main.zig");
    , .zig));
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\test "desktop: missing guard" {}
    , .zig));
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\test "missing prefix" { try @import("test_mode.zig").requireDesktop(); }
    , .zig));
    try checkZig(alloc, "src/desktop/helper.zig",
        \\test "desktop: properly guarded" { try @import("test_mode.zig").requireDesktop(); }
    , .zig);
    try checkZig(alloc, "src/desktop/app_jobs.zig",
        \\const state = @import("app_state.zig");
        \\const react = @import("app_reactions.zig");
        \\const inp = @import("app_input.zig");
        \\comptime { _ = .{ state, react, inp }; }
    , .zig);
    try std.testing.expectError(error.DesktopDagViolation, checkZig(alloc, "src/desktop/app_input.zig",
        \\const app = @import("main.zig");
    , .zig));
    try std.testing.expectError(error.DesktopDagViolation, checkZig(alloc, "src/desktop/app_state.zig",
        \\const jobs = @import("app_jobs.zig");
    , .zig));
    try std.testing.expectError(error.DesktopDagViolation, checkZig(alloc, "src/desktop/app_jobs.zig",
        \\const host = @import("main.zig");
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/desktop/bad_layer.zig",
        \\const root = @import("../root.zig");
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/desktop/bad_layer.zig",
        \\const entry = @import("../main.zig");
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/storage/bad_layer.zig",
        \\const ch = @import("../ipc/input_channel.zig");
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/storage/bad_layer.zig",
        \\const root = @import("../root.zig");
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/worker/bad_layer.zig",
        \\const entry = @import("../main.zig");
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/ipc/bad_layer.zig",
        \\const root = @import("../root.zig");
    , .zig));
    var captured = std.Io.Writer.Allocating.init(alloc);
    defer captured.deinit();
    try std.testing.expectError(error.LayerBoundaryViolation, checkZigDiag(alloc, "src/storage/bad_layer.zig",
        \\const ch = @import("../ipc/input_channel.zig");
    , .zig, .{ .writer = &captured.writer }, null, null, null, null, null));
    try std.testing.expect(std.mem.indexOf(u8, captured.written(), "LayerBoundaryViolation") != null);
    try std.testing.expect(std.mem.indexOf(u8, captured.written(), "src/storage/bad_layer.zig") != null);
    try checkZig(alloc, "src/domain/pure.zig",
        \\const r = @import("reaction.zig");
    , .zig);
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const d = @import("../resolve_deadline.zig");
    , .zig));
    var crlf_diag = std.Io.Writer.Allocating.init(alloc);
    defer crlf_diag.deinit();
    try std.testing.expectError(error.ExpectedUtf8LfWithoutBom, checkZigDiag(alloc, "src/domain/crlf.zig", "const x = 1;\r\n", .zig, .{ .writer = &crlf_diag.writer }, null, null, null, null, null));
    try std.testing.expect(std.mem.indexOf(u8, crlf_diag.written(), "src/domain/crlf.zig") != null);
    try legacy_check.checkDesktopResourceLink(alloc,
        \\fn createAppModule(b: anytype, module: anytype) void {
        \\    module.addWin32ResourceFile(.{ .file = b.path("src/desktop/app.rc") });
        \\}
    , .{});
    try std.testing.expectError(error.DesktopResourceNotLinked, legacy_check.checkDesktopResourceLink(alloc,
        \\fn benchmarkModule(b: anytype, module: anytype) void {
        \\    module.addWin32ResourceFile(.{ .file = b.path("src/desktop/app.rc") });
        \\}
        \\fn createAppModule(b: anytype, module: anytype) void { _ = .{ b, module }; }
    , .{}));
    try std.testing.expectError(error.DesktopResourceNotLinked, legacy_check.checkDesktopResourceLink(alloc,
        \\fn createAppModule() void {
        \\    // module.addWin32ResourceFile(.{ .file = b.path("src/desktop/app.rc") });
        \\}
    , .{}));
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/caption_dialog.zig",
        \\pub fn open(win: anytype) void { _ = .{ win.CreateWindowExW, win.WS_CAPTION }; }
    , .zig));
    try std.testing.expectError(error.AttachThreadInputForbidden, checkZig(alloc, "src/desktop/focus.zig",
        \\pub fn steal(win: anytype) void { _ = win.AttachThreadInput(1, 2, 1); }
    , .zig));
    try std.testing.expectError(error.AttachThreadInputForbidden, checkZig(alloc, "src/desktop/focus.zig",
        \\extern "user32" fn AttachThreadInput(u32, u32, i32) callconv(.winapi) i32;
        \\pub fn steal() void { _ = AttachThreadInput(1, 2, 1); }
    , .zig));
    try checkZig(alloc, "src/desktop/win.zig",
        \\pub fn show(api: anytype) void { _ = api.MessageBoxW; _ = api.TrackPopupMenu; _ = api.GetOpenFileNameW; }
    , .zig);
    for ([_][:0]const u8{
        "pub fn ask(win: anytype) void { _ = win.MessageBoxW; }",
        "pub fn ask(win: anytype) void { _ = win.MessageBoxExW; }",
        "pub fn ask(win: anytype) void { _ = win.MessageBoxIndirectW; }",
        "pub fn ask(win: anytype) void { _ = win.TaskDialog; }",
        "pub fn ask(win: anytype) void { _ = win.TaskDialogIndirect; }",
        "pub fn menu(win: anytype) void { _ = win.TrackPopupMenu; }",
        "pub fn menu(win: anytype) void { _ = win.TrackPopupMenuEx; }",
        "pub fn pick(win: anytype) void { _ = win.GetSaveFileNameW; }",
        "pub fn dlg(win: anytype) void { _ = win.DialogBoxW; }",
        "pub fn dlg(win: anytype) void { _ = win.DialogBoxIndirectW; }",
        "extern \"user32\" fn MessageBoxW() callconv(.winapi) c_int;\npub fn ask() void { _ = MessageBoxW(); }",
    }) |snippet| {
        try std.testing.expectError(error.DirectModalApiOutsideWin, checkZig(alloc, "src/desktop/dialog.zig", snippet, .zig));
    }
}

test "Round 22 blind-spot guards enforce domain test purity, desktop IPC bans, cImport hygiene, storage encapsulation, and build.zig test wiring" {
    const alloc = std.testing.allocator;

    try std.testing.expectError(error.UntestedIndependentModule, legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const domain = b.createModule(.{ .root_source_file = b.path("src/domain/root.zig") });
        \\    _ = domain;
        \\}
    , .{}));
    try std.testing.expectError(error.UntestedIndependentModule, legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const domain = b.createModule(.{ .root_source_file = b.path("src/domain/root.zig") });
        \\    _ = b.addTest(.{ .name = "domain-tests", .root_module = domain });
        \\}
    , .{}));
    try legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const test_step = b.step("test", "Run tests");
        \\    const domain = b.createModule(.{ .root_source_file = b.path("src/domain/root.zig") });
        \\    const domain_tests = b.addTest(.{ .name = "domain-tests", .root_module = domain });
        \\    const run_domain_tests = b.addRunArtifact(domain_tests);
        \\    test_step.dependOn(&run_domain_tests.step);
        \\}
    , .{});

    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\test "sneaky" { _ = std.os.windows; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { _ = std.fs; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { _ = std.Thread; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\extern var secret: u32;
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\pub fn bad() void { _ = @extern(*const fn () callconv(.c) void, .{ .name = "x" }); }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\test "sneaky import" { _ = @import("../desktop/win.zig"); }
    , .zig));

    try std.testing.expectError(error.DesktopPipeNoWaitForbidden, checkZig(alloc, "src/desktop/worker_client.zig",
        \\pub fn bad(win: anytype) void { _ = win.PIPE_NOWAIT; }
    , .zig));
    try std.testing.expectError(error.DesktopSyncWorkerClientForbidden, checkZig(alloc, "src/desktop/app_jobs.zig",
        \\pub fn bad(transport: anytype) void { var c: transport.Client = .{}; _ = c; }
    , .zig));

    try std.testing.expectError(error.DirectModalApiOutsideWin, checkZig(alloc, "src/desktop/dialog.zig",
        \\pub fn bad(win: anytype) void { _ = win.MessageBoxA; }
    , .zig));
    try std.testing.expectError(error.DirectModalApiOutsideWin, checkZig(alloc, "src/desktop/dialog.zig",
        \\pub fn bad(com: anytype) void { _ = com.IFileOpenDialog; }
    , .zig));
    try std.testing.expectError(error.UngatedMessageBoxCall, checkZig(alloc, "src/desktop/palette.zig",
        \\pub fn bad(windows: anytype) void { _ = windows.messageBoxW; }
    , .zig));

    try std.testing.expectError(error.ToolsCImportForbidden, checkZig(alloc, "tools/audio.zig",
        \\const sdk = @cImport({ @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude("windows.h"); });
    , .zig));
    try std.testing.expectError(error.MissingWin32LeanAndMean, checkZig(alloc, "tests/integration/clean_install_scenario.zig",
        \\const sdk = @cImport({ @cInclude("Windows.H"); });
    , .zig));
    try std.testing.expectError(error.MultipleCImportsInLayer, checkZig(alloc, "tests/integration/clean_install_scenario.zig",
        \\const a = @cImport({ @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude("windows.h"); });
        \\const b = @cImport({ @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude("windows.h"); });
    , .zig));

    try std.testing.expectError(error.InternalStorageImportForbidden, checkZig(alloc, "src/desktop/helper.zig",
        \\const sq = @import("../storage/sqlite.zig");
    , .zig));
    try std.testing.expectError(error.InternalStorageImportForbidden, checkZig(alloc, "src/desktop/helper.zig",
        \\const ex = @import("../storage/exchange.zig");
    , .zig));
    try std.testing.expectError(error.InternalStorageImportForbidden, checkZig(alloc, "src/root.zig",
        \\pub const sqlite = @import("storage/sqlite.zig");
    , .zig));

    try std.testing.expectError(error.DesktopDagViolation, checkZig(alloc, "src/desktop/leaf_helper.zig",
        \\const st = @import("app_state.zig");
    , .zig));
    var cycle_graph: DesktopImportGraph = .{};
    defer cycle_graph.deinit(alloc);
    try cycle_graph.addEdge(alloc, "src/desktop/a.zig", "src/desktop/b.zig");
    try cycle_graph.addEdge(alloc, "src/desktop/b.zig", "src/desktop/a.zig");
    try std.testing.expectError(error.DesktopDagViolation, cycle_graph.validate(alloc, .{}));
}

test "doc constant SSOT guard derives expected doc tokens from typed spec_constants and rejects drift" {
    const alloc = std.testing.allocator;
    var docs: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer docs.deinit(alloc);
    try docs.put(alloc, "docs/developer/architecture.md", "`user_version` が `5` であることを確認");

    const rules = [_]doc_check.ConstantSsotRule{
        .{
            .name = "db_schema_version",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("`user_version` が `{d}`", .{spec_constants.db_schema_version}),
        },
    };
    try doc_check.checkDocConstantsSsot(&docs, &rules, .{});
    try docs.put(alloc, "docs/developer/architecture.md", "`user_version` が `6` であることを確認");
    try std.testing.expectError(error.DocConstantSsotMismatch, doc_check.checkDocConstantsSsot(&docs, &rules, .{}));

    try checkZig(alloc, "src/desktop/shell_dialog.zig",
        \\const layout = @import("layout.zig");
        \\const WindowShell = @import("window_shell.zig").WindowShell;
        \\pub const Dialog = struct {
        \\    shell: WindowShell = .{},
        \\    pub fn open(self: *Dialog, win: anytype, windows: anytype, vp: anytype) void {
        \\        _ = .{ layout.VStack, windows.registerClass, win.WS_CLIPCHILDREN, vp.createControl };
        \\        _ = self.shell.handleCommon();
        \\    }
        \\};
    , .zig);
}

test "source_check v4-v7 guards enforce root pure policy, worker DAG, domain std aliases, escaped idents, cImport hygiene, and doc boundaries" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/worker_frame.zig",
        \\const c = @cImport({ @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude("windows.h"); });
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/resolve_deadline.zig",
        \\const w = @import("worker/win.zig");
    , .zig));
    try std.testing.expectError(error.WorkerDagViolation, checkZig(alloc, "src/worker/uia.zig",
        \\const p = @import("pages.zig");
    , .zig));
    var wgraph: WorkerImportGraph = .{};
    defer wgraph.deinit(alloc);
    try wgraph.addEdge(alloc, "src/worker/a.zig", "src/worker/b.zig");
    try wgraph.addEdge(alloc, "src/worker/b.zig", "src/worker/a.zig");
    try std.testing.expectError(error.WorkerDagViolation, wgraph.validate(alloc, .{}));

    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const s = @import("std");
        \\pub fn bad() void { _ = s.fs; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\pub fn bad() void { _ = @import("std").time; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { _ = std.crypto.random; }
    , .zig));
    try std.testing.expectError(error.DirectModalApiOutsideWin, checkZig(alloc, "src/desktop/dialog.zig",
        \\pub fn ask(win: anytype) void { _ = win.@"MessageBoxW"; }
    , .zig));
    try std.testing.expectError(error.DirectModalApiOutsideWin, checkZig(alloc, "src/desktop/dialog.zig",
        \\pub fn ask(win: anytype) void { _ = win.@"\x4dessageBoxW"; }
    , .zig));
    try std.testing.expectError(error.DirectModalApiOutsideWin, checkZig(alloc, "src/desktop/dialog.zig",
        \\pub fn ask(win: anytype) void { _ = win.@"\u{4d}essageBoxW"; }
    , .zig));
    try std.testing.expectError(error.DirectModalApiOutsideWin, checkZig(alloc, "src/desktop/dialog.zig",
        \\pub fn ask(win: anytype) void { _ = @field(win, "MessageBoxW"); }
    , .zig));
    try std.testing.expectError(error.DirectModalApiOutsideWin, checkZig(alloc, "src/desktop/dialog.zig",
        \\pub fn ask(win: anytype, comptime name: []const u8) void { _ = @field(win, name); }
    , .zig));
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/ansi_win.zig",
        \\pub fn open(win: anytype) void { _ = .{ win.CreateWindowExA, win.WS_OVERLAPPED }; }
    , .zig));
    try std.testing.expectError(error.DesktopCImportForbidden, checkZig(alloc, "src/desktop/win.zig",
        \\const c = @cImport({ @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude("windows.h"); });
    , .zig));

    // Orphaned test file reachability guard.
    var reach: TestReachabilityGraph = .{};
    defer reach.deinit(alloc);
    try reach.addTestRoot(alloc, "tools/main.zig");
    try reach.addImportEdge(alloc, "tools/main.zig", "tools", "helper.zig");
    try reach.noteTestFile(alloc, "tools/helper.zig");
    try reach.validate(alloc, .{});
    try reach.noteTestFile(alloc, "tools/orphan.zig");
    try std.testing.expectError(error.OrphanedTestFile, reach.validate(alloc, .{}));

    // @cImport hygiene on the sole allowed integration file.
    try std.testing.expectError(error.MissingWin32LeanAndMean, checkZig(alloc, "tests/integration/clean_install_scenario.zig",
        \\const c = @cImport({ @cInclude("windows.h"); @cDefine("WIN32_LEAN_AND_MEAN", "1"); });
    , .zig));
    try std.testing.expectError(error.MissingWin32LeanAndMean, checkZig(alloc, "tests/integration/clean_install_scenario.zig",
        \\const c = @cImport({ @cInclude("win" ++ "dows.h"); });
    , .zig));
    try std.testing.expectError(error.MissingWin32LeanAndMean, checkZig(alloc, "tests/integration/clean_install_scenario.zig",
        \\const c = @cImport({ @cInclude("objbase.h"); });
    , .zig));
    try std.testing.expectError(error.MissingWin32LeanAndMean, checkZig(alloc, "tests/integration/clean_install_scenario.zig",
        \\const c = @cImport({ @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cUndef("WIN32_LEAN_AND_MEAN"); @cInclude("windows.h"); });
    , .zig));
    try std.testing.expectError(error.MissingWin32LeanAndMean, checkZig(alloc, "tests/integration/clean_install_scenario.zig",
        \\const c = @cImport({ if (false) @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude("windows.h"); });
    , .zig));
    try std.testing.expectError(error.MissingWin32LeanAndMean, checkZig(alloc, "tests/integration/clean_install_scenario.zig",
        \\const c = @cImport({ while (false) @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude("windows.h"); });
    , .zig));
    try std.testing.expectError(error.MissingWin32LeanAndMean, checkZig(alloc, "tests/integration/clean_install_scenario.zig",
        \\const c = @cImport({ switch (false) { true => @cDefine("WIN32_LEAN_AND_MEAN", "1"), false => {} } @cInclude("windows.h"); });
    , .zig));
    try std.testing.expectError(error.DynamicSourceInputForbidden, checkZig(alloc, "tests/integration/clean_install_scenario.zig",
        \\const hdr = "windows.h";
        \\const c = @cImport({ @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude(hdr); });
    , .zig));

    // Worker RAII guard (symmetric exclusion of windows.zig / worker_test.zig / uia_test_provider.zig).
    try std.testing.expectError(error.RawWorkerReleaseForbidden, checkZig(alloc, "src/worker/pages.zig",
        \\pub fn bad(win: anytype, elem: anytype) void { win.release(elem); }
    , .zig));
    try std.testing.expectError(error.RawWorkerReleaseForbidden, checkZig(alloc, "src/worker/reactions.zig",
        \\pub fn bad(elem: anytype) void { _ = elem.lpVtbl.*.Release.?(elem); }
    , .zig));
    try std.testing.expectError(error.RawWorkerReleaseForbidden, checkZig(alloc, "src/worker/pages.zig",
        \\const w = @import("./windows.zig");
        \\pub fn bad(elem: anytype) void { w.release(elem); }
    , .zig));
    try std.testing.expectError(error.RawWorkerReleaseForbidden, checkZig(alloc, "src/worker/pages.zig",
        \\pub fn bad(elem: anytype, comptime m: []const u8) void { _ = @field(elem, m); }
    , .zig));
    try checkZig(alloc, "src/worker/windows.zig",
        \\pub fn ok(elem: anytype) void { _ = elem.lpVtbl.*.Release.?(elem); }
    , .zig);
    try checkZig(alloc, "src/worker/uia_test_provider.zig",
        \\pub fn ok(elem: anytype) void { _ = elem.lpVtbl.*.Release.?(elem); }
    , .zig);

    // Pure-layer transitive aliases and permitted std.Io.Writer + resolve_deadline.zig.
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const s1 = (@import("st" ++ "d"));
        \\const s2 = s1;
        \\pub fn bad() void { _ = s2.fs; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { _ = std.heap.c_allocator; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\const h = std.heap;
        \\pub fn bad() void { _ = h.page_allocator; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\const t = std.testing;
        \\test "io" { var d = t.tmpDir(.{}); d.cleanup(); }
    , .zig));
    try checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn ok(w: *std.Io.Writer) !void { try w.writeAll("ok"); }
    , .zig);
    try checkZig(alloc, "src/resolve_deadline.zig",
        \\const core = @import("win_abi_core");
        \\pub fn now() u64 { return core.GetTickCount64(); }
    , .zig);

    // UI check: fake WindowShell, hardcoded class literals, DesktopTestGuardMismatch.
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/fake_shell.zig",
        \\const layout = @import("layout.zig");
        \\const WindowShell = struct { pub fn handleCommon(_: *@This()) void {} };
        \\pub const Screen = struct {
        \\    shell: WindowShell = .{},
        \\    pub fn open(self: *Screen, win: anytype, windows: anytype) void {
        \\        _ = .{ layout.VStack, windows.registerClass, win.WS_CLIPCHILDREN };
        \\        self.shell.handleCommon();
        \\    }
        \\};
    , .zig));
    try std.testing.expectError(error.HardcodedWindowClassLiteral, checkZig(alloc, "src/desktop/palette.zig",
        \\pub const cls = "chatpalette.Custom";
    , .zig));
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\test "desktop: swallowed" { tm.requireDesktop() catch {}; }
    , .zig));
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\test "desktop: dead branch" { if (false) try tm.requireDesktop(); }
    , .zig));
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\test "desktop: shadowed" {
        \\    const tm = struct { pub fn requireDesktop() !void {} };
        \\    try tm.requireDesktop();
        \\}
    , .zig));

    // Doc check numeric boundaries & prose-only SSOT.
    var docs: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer docs.deinit(alloc);
    const sec_rule = [_]doc_check.ConstantSsotRule{
        .{ .name = "sec", .doc_path = "docs/developer/architecture.md", .doc_needle = "8秒" },
    };
    try docs.put(alloc, "docs/developer/architecture.md", "待機は1.8秒です");
    try std.testing.expectError(error.DocConstantSsotMismatch, doc_check.checkDocConstantsSsot(&docs, &sec_rule, .{}));
    try docs.put(alloc, "docs/developer/architecture.md", "```\n8秒\n```\n");
    try std.testing.expectError(error.DocConstantSsotMismatch, doc_check.checkDocConstantsSsot(&docs, &sec_rule, .{}));
}

test "source_check v8 guards close bare std escapes, zero src/non-preserved cImport, storage/win32 boundaries, test_support confinement, desktop guard order, and markdown refs" {
    const alloc = std.testing.allocator;

    // 1. Principle-based bare-module `std` escape ban (struct init, call arg, tuple, block, if, orelse).
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\fn id(comptime x: anytype) @TypeOf(x) { return x; }
        \\pub fn bad() void { _ = id(std).fs; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { const box = .{ .s = std }; _ = box.s.fs; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { const opt: ?type = null; const s = opt orelse std; _ = s; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\pub fn bad() void { const box = .{ @import("std") }; _ = box; }
    , .zig));

    // 2. Zero @cImport across ALL of src/ (including worker, storage, win32, main) and non-preserved integration tests (including ime_input_test.zig).
    try std.testing.expectError(error.WorkerCImportForbidden, checkZig(alloc, "src/worker/windows.zig",
        \\const sdk = @cImport({ @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude("windows.h"); });
    , .zig));
    try std.testing.expectError(error.StorageCImportForbidden, checkZig(alloc, "src/storage/sqlite.zig",
        \\const sq = @cImport({ @cInclude("sqlite3.h"); });
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/win32/core.zig",
        \\const w = @cImport({ @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude("windows.h"); });
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/main.zig",
        \\const w = @cImport({ @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude("windows.h"); });
    , .zig));
    try std.testing.expectError(error.IntegrationCImportForbidden, checkZig(alloc, "tests/integration/ime_input_test.zig",
        \\const tsf = @cImport({ @cDefine("WIN32_LEAN_AND_MEAN", "1"); @cInclude("windows.h"); });
    , .zig));

    // 3. src/win32/ leaf boundary and src/storage/ internal DAG.
    try checkZig(alloc, "src/win32/core.zig",
        \\const std = @import("std");
        \\pub const DWORD = u32;
    , .zig);
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/win32/core.zig",
        \\const d = @import("../domain/root.zig");
    , .zig));
    try std.testing.expectError(error.StorageDagViolation, checkZig(alloc, "src/storage/types.zig",
        \\const s = @import("snapshot.zig");
    , .zig));
    try std.testing.expectError(error.StorageDagViolation, checkZig(alloc, "src/storage/snapshot.zig",
        \\const l = @import("library.zig");
    , .zig));
    var sgraph: StorageImportGraph = .{};
    defer sgraph.deinit(alloc);
    try sgraph.addEdge(alloc, "src/storage/a.zig", "src/storage/b.zig");
    try sgraph.addEdge(alloc, "src/storage/b.zig", "src/storage/a.zig");
    try std.testing.expectError(error.StorageDagViolation, sgraph.validate(alloc, .{}));

    // 4. Production desktop cannot import worker_client_test_support or test_support.
    try std.testing.expectError(error.TestSupportImportInProduction, checkZig(alloc, "src/desktop/main.zig",
        \\const ts = @import("worker_client_test_support");
    , .zig));
    try std.testing.expectError(error.TestSupportImportInProduction, checkZig(alloc, "src/desktop/palette.zig",
        \\const ts = @import("test_support.zig");
    , .zig));
    try checkZig(alloc, "src/desktop/app_tests.zig",
        \\const ts = @import("worker_client_test_support");
        \\const s = @import("test_support.zig");
        \\comptime { _ = .{ ts, s }; }
    , .zig);

    // 5. DesktopTestGuardMismatch v8: first-statement enforcement, forward top-level alias, and nested local-alias scan on non-desktop tests.
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\test "desktop: late guard" {
        \\    var x: u32 = 1;
        \\    x += 1;
        \\    try tm.requireDesktop();
        \\}
    , .zig));
    try checkZig(alloc, "src/desktop/helper.zig",
        \\const req = tm.requireDesktop;
        \\const tm = @import("test_mode.zig");
        \\test "desktop: forward alias first stmt" {
        \\    try req();
        \\}
    , .zig);
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\test "sneaky non-desktop nested local alias" {
        \\    if (true) {
        \\        const tm = @import("test_mode.zig");
        \\        try tm.requireDesktop();
        \\    }
        \\}
    , .zig));

    // 6. UiScreenFlags catches direct extern CreateWindowExW declaration.
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/raw_win.zig",
        \\extern "user32" fn CreateWindowExW() callconv(.winapi) ?*anyopaque;
        \\pub fn open(win: anytype) void { _ = .{ CreateWindowExW, win.WS_OVERLAPPED }; }
    , .zig));

    // 7. Markdown collapsed reference link `[id][]` and balanced parentheses URL `[text](file_(1).md)`.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.makePath("docs/user");
        try tmp.dir.writeFile(.{ .sub_path = "docs/user/reference.md", .data = "# Ref\n## Good\n" });
        try doc_check.links(alloc, tmp.dir, "docs/user/guide.md", "See [ref][].\n\n[ref]: reference.md#good\n", null, true);
        try std.testing.expectError(error.DocumentHeadingMissing, doc_check.links(alloc, tmp.dir, "docs/user/guide.md", "See [bad][].\n\n[bad]: reference.md#missing\n", null, true));
        try tmp.dir.makePath("docs/developer");
        try tmp.dir.writeFile(.{ .sub_path = "docs/developer/note_(1).md", .data = "# Title\n" });
        try doc_check.links(alloc, tmp.dir, "docs/developer/guide.md", "[note](note_(1).md#title)", null, false);
        try std.testing.expectError(error.DocumentLinkMissing, doc_check.links(alloc, tmp.dir, "docs/developer/guide.md", "[bad](missing_(1).md)", null, false));
    }

    // 8. legacy_check v9: chained `b.step("test", ...).dependOn(...)` requires direct `b.addTest` (no `addImport` test credit).
    try legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const desk = b.createModule(.{ .root_source_file = b.path("src/desktop/main.zig") });
        \\    const dt = b.addTest(.{ .name = "d", .root_module = desk });
        \\    const run = b.addRunArtifact(dt);
        \\    b.step("test", "Run").dependOn(&run.step);
        \\}
    , .{});
    // Importing a leaf module via `addImport` does NOT satisfy `b.addTest` coverage in Zig 0.15.
    try std.testing.expectError(error.UntestedIndependentModule, legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const frame = b.createModule(.{ .root_source_file = b.path("src/worker_frame.zig") });
        \\    const desk = b.createModule(.{ .root_source_file = b.path("src/desktop/main.zig") });
        \\    desk.addImport("worker_frame", frame);
        \\    const dt = b.addTest(.{ .name = "d", .root_module = desk });
        \\    const run = b.addRunArtifact(dt);
        \\    b.step("test", "Run").dependOn(&run.step);
        \\}
    , .{}));
}

test "source_check v9 guards enforce direct module tests, ci structure, pure-layer strict allowlists, worker win escapes, helper desktop guards, WS_CLIPSIBLINGS, and undefined ref links" {
    const alloc = std.testing.allocator;

    // 1. TestReachabilityGraph does NOT traverse named-module imports and rejects src/ modules owning tests without direct b.addTest.
    {
        var graph: TestReachabilityGraph = .{};
        defer graph.deinit(alloc);
        try graph.addTestRoot(alloc, "src/desktop/main.zig");
        try graph.registerSrcModuleRoot(alloc, "src/worker_frame.zig");
        try graph.addImportEdge(alloc, "src/desktop/main.zig", "src/desktop", "worker_frame");
        try graph.noteTestFile(alloc, "src/worker_frame.zig");
        try std.testing.expectError(error.UntestedIndependentModule, graph.validate(alloc, .{}));
    }

    // 2. Structural `ci` reachability without hardcoded variable names (rejects missing source-check / test-headless).
    try std.testing.expectError(error.UntestedIndependentModule, legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const sc_mod = b.createModule(.{ .root_source_file = b.path("tools/source_check_tool.zig") });
        \\    const gate_bin = b.addExecutable(.{ .name = "sc", .root_module = sc_mod });
        \\    const run_gate = b.addRunArtifact(gate_bin);
        \\    const desk = b.createModule(.{ .root_source_file = b.path("src/desktop/main.zig") });
        \\    const dt = b.addTest(.{ .name = "d", .root_module = desk });
        \\    const run_dt = b.addRunArtifact(dt);
        \\    const test_step = b.step("test", "Run");
        \\    test_step.dependOn(&run_dt.step);
        \\    const ci_step = b.step("ci", "CI");
        \\    ci_step.dependOn(&run_dt.step);
        \\    _ = run_gate;
        \\}
    , .{}));

    // 3. Pure layer strict allowlists (`std.heap`, `std.debug`, `std.Io`), partial escapes, and `pub` re-exports.
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { _ = std.heap.raw_c_allocator; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { std.debug.print("hi\n", .{}); }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\pub const s = @import("std");
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub const h = std.heap;
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\const h = std.heap;
        \\pub fn bad() void { const box = .{h}; _ = box; }
    , .zig));
    try checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn ok(a: std.mem.Allocator) void {
        \\    std.debug.assert(true);
        \\    var arena = std.heap.ArenaAllocator.init(a);
        \\    arena.deinit();
        \\}
    , .zig);

    // 4. `resolve_deadline.zig` allows only `win_abi_core.GetTickCount64` and bans raw extern or other members.
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/resolve_deadline.zig",
        \\const core = @import("win_abi_core");
        \\pub fn bad() void { _ = core.CloseHandle; }
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/resolve_deadline.zig",
        \\extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    , .zig));

    // 5. Worker `windows.zig` bare escape ban (struct field / argument / pub re-export).
    try std.testing.expectError(error.RawWorkerReleaseForbidden, checkZig(alloc, "src/worker/pages.zig",
        \\const win = @import("windows.zig");
        \\pub fn bad() void { const box = .{ .w = win }; _ = box; }
    , .zig));
    try std.testing.expectError(error.RawWorkerReleaseForbidden, checkZig(alloc, "src/worker/pages.zig",
        \\pub const leaked_win = @import("windows.zig");
    , .zig));

    // 6. Desktop test guard catches helper-function indirection and forward local aliases in non-desktop tests.
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\fn gate() !void { try tm.requireDesktop(); }
        \\test "hidden helper guard" { try gate(); }
    , .zig));
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\test "forward local alias" {
        \\    const tm = @import("test_mode.zig");
        \\    const alias = tm;
        \\    try alias.requireDesktop();
        \\}
    , .zig));

    // 7. `WS_CHILD` without `WS_CLIPSIBLINGS` banned across all `src/desktop/*.zig` (including `main.zig`).
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/main.zig",
        \\pub fn bad(win: anytype) u32 { return win.WS_CHILD | win.WS_VISIBLE; }
    , .zig));

    // 8. Undefined Markdown reference links `[text][missing]` and `[missing][]` rejected.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try std.testing.expectError(error.DocumentLinkMissing, doc_check.links(alloc, tmp.dir, "docs/developer/guide.md", "See [broken][missing].\n", null, false));
        try std.testing.expectError(error.DocumentLinkMissing, doc_check.links(alloc, tmp.dir, "docs/developer/guide.md", "See [missing][].\n", null, false));
    }
}

test "source_check v10 guards close nested-struct escapes, src-wide extern confinement, per-expr WS_CHILD, ci vacuity, and escaped literals" {
    const alloc = std.testing.allocator;

    // 1. Nested-struct `.field_access` RHS aliases & `@This()` & `assign_destructure` blocked across all 3 guards.
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const S = struct { const s = @import("std"); };
        \\pub fn bad() void { _ = S.s.fs.cwd(); }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\const S = struct { const h = std.heap; };
        \\pub fn bad() void { _ = S.h.page_allocator; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { _ = std.zig; }
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/resolve_deadline.zig",
        \\const S = struct { const w = @import("win_abi_core"); };
        \\pub fn bad() void { _ = S.w.CloseHandle; }
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/resolve_deadline.zig",
        \\const core = @import("win_abi_core");
        \\pub fn bad() void { const c, const b = .{ core, 2 }; _ = .{ c, b }; }
    , .zig));
    try std.testing.expectError(error.RawWorkerReleaseForbidden, checkZig(alloc, "src/worker/pages.zig",
        \\const win = @import("windows.zig");
        \\const S = struct { const w = win; };
        \\pub fn bad(p: anytype) void { const x = S.w; x.release(p); }
    , .zig));
    try std.testing.expectError(error.RawWorkerReleaseForbidden, checkZig(alloc, "src/worker/pages.zig",
        \\const win = @import("windows.zig");
        \\pub fn bad() void { const w, const b = .{ win, 2 }; _ = .{ w, b }; }
    , .zig));
    // Preserved `src/worker/main.zig` root `pub const win_api = win;` remains allowed.
    try checkZig(alloc, "src/worker/main.zig",
        \\const win = @import("windows.zig");
        \\pub const win_api = win;
    , .zig);

    // 2. `src/`-wide `extern` confinement to the 3 ABI files only.
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/desktop/win.zig",
        \\pub extern "user32" fn MessageBeep(u32) callconv(.winapi) i32;
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/storage/store.zig",
        \\extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
    , .zig));
    try checkZig(alloc, "src/desktop/win_abi.zig",
        \\pub extern "user32" fn MessageBeep(u32) callconv(.winapi) i32;
    , .zig);

    // 3. DesktopGuardContext scans nested structs/functions and matches `.field_access` helper calls.
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const Helper = struct {
        \\    const tm = @import("test_mode.zig");
        \\    fn gate() !void { try tm.requireDesktop(); }
        \\};
        \\test "hidden nested helper" { try Helper.gate(); }
    , .zig));

    // 4. Per-expression `WS_CHILD => WS_CLIPSIBLINGS`: unrelated `WS_CLIPSIBLINGS` in another statement cannot mask a missing one.
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/main.zig",
        \\pub fn bad(win: anytype) u32 {
        \\    const ok_style = win.WS_CHILD | win.WS_CLIPSIBLINGS;
        \\    const bad_style = win.WS_CHILD | win.WS_VISIBLE;
        \\    return ok_style | bad_style;
        \\}
    , .zig));
    try checkZig(alloc, "src/desktop/main.zig",
        \\pub fn ok(win: anytype) u32 {
        \\    return @as(u32, win.WS_CHILD | win.WS_CLIPSIBLINGS) | win.WS_VISIBLE;
        \\}
    , .zig);

    // 5. Non-vacuous `ci` reachability: rejects empty source_check / worker_lifecycle / missing ci-tools / empty test-headless.
    try std.testing.expectError(error.UntestedIndependentModule, legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const domain = b.createModule(.{ .root_source_file = b.path("src/domain/root.zig") });
        \\    const dt = b.addTest(.{ .name = "d", .root_module = domain });
        \\    const run_dt = b.addRunArtifact(dt);
        \\    const th = b.step("test-headless", "H");
        \\    th.dependOn(&run_dt.step);
        \\    const test_step = b.step("test", "T");
        \\    test_step.dependOn(th);
        \\    const ci_step = b.step("ci", "CI");
        \\    ci_step.dependOn(th);
        \\}
    , .{}));

    // 6. Escaped `.exe` string literal and `process.run` / `process.observe` legacy interpreter detection.
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "tools/foo.zig",
        \\pub const bad = "powershell\x2eexe";
    , .zig));
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "tools/foo.zig",
        \\pub fn bad(alloc: anytype, process: anytype) !void {
        \\    _ = try process.run(alloc, &.{ "powershell", "-Command", "1" }, null, 1000);
        \\}
    , .zig));
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "tools/foo.zig",
        \\pub fn bad(alloc: anytype, process: anytype, dir: anytype) void {
        \\    _ = process.observe(alloc, &.{ "cmd", "/c", "echo" }, ".", dir, 1000);
        \\}
    , .zig));
}

test "source_check v11 guards close @extern, pure expression escapes, WS_CHILD AST bypasses, @field UI flags, DesktopGuardContext, ManagedChild, and nested pub win_api" {
    const alloc = std.testing.allocator;

    // 1. `@extern(...)` confined across ALL `src/` files strictly to the 3 ABI files.
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/worker/pages.zig",
        \\pub fn bad() *const fn () callconv(.winapi) void {
        \\    return @extern(*const fn () callconv(.winapi) void, .{ .name = "Sleep", .library_name = "kernel32" });
        \\}
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/storage/store.zig",
        \\pub fn bad() *const fn () callconv(.winapi) void {
        \\    return @extern(*const fn () callconv(.winapi) void, .{ .name = "Sleep", .library_name = "kernel32" });
        \\}
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/desktop/win.zig",
        \\pub fn bad() *const fn () callconv(.winapi) void {
        \\    return @extern(*const fn () callconv(.winapi) void, .{ .name = "MessageBeep", .library_name = "user32" });
        \\}
    , .zig));
    try std.testing.expectError(error.LayerBoundaryViolation, checkZig(alloc, "src/desktop/palette.zig",
        \\test "extern in test" {
        \\    _ = @extern(*const fn () callconv(.winapi) void, .{ .name = "Sleep", .library_name = "kernel32" });
        \\}
    , .zig));
    try checkZig(alloc, "src/desktop/win_abi.zig",
        \\pub fn ok() *const fn () callconv(.winapi) void {
        \\    return @extern(*const fn () callconv(.winapi) void, .{ .name = "MessageBeep", .library_name = "user32" });
        \\}
    , .zig);

    // 2. Pure-layer restricted `std.<subns>` expression escapes blocked, while user struct fields pass without false positives.
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\fn h() type { return std.heap; }
        \\pub fn bad() void { _ = h().page_allocator; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { const box = .{std.debug}; box[0].print("x\n", .{}); }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { _ = (if (true) std.testing else unreachable).tmpDir(.{}); }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { comptime var d: type = undefined; d = std.debug; _ = d; }
    , .zig));
    // Regression: user struct fields named `debug` / `heap` / `Io` must NOT trigger false positives.
    try checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\const DebugCfg = struct { enabled: bool };
        \\const HeapCfg = struct { limit: usize };
        \\const Cfg = struct { debug: DebugCfg, heap: HeapCfg };
        \\pub fn ok(self: Cfg) bool {
        \\    std.debug.assert(self.heap.limit > 0);
        \\    return self.debug.enabled;
        \\}
    , .zig);

    // 3. `WS_CHILD => WS_CLIPSIBLINGS` O(N) AST check blocks conditional, bit-masked, and call-wrapped bypasses.
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/main.zig",
        \\pub fn bad(win: anytype) u32 {
        \\    return win.WS_CHILD | (if (false) win.WS_CLIPSIBLINGS else 0);
        \\}
    , .zig));
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/main.zig",
        \\pub fn bad(win: anytype) u32 {
        \\    return win.WS_CHILD | (win.WS_CLIPSIBLINGS & 0);
        \\}
    , .zig));
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/main.zig",
        \\fn make(x: u32) u32 { return x; }
        \\pub fn bad(win: anytype) u32 {
        \\    return make(win.WS_CHILD) | make(win.WS_CLIPSIBLINGS);
        \\}
    , .zig));
    try checkZig(alloc, "src/desktop/main.zig",
        \\pub fn ok(win: anytype) u32 {
        \\    return @as(u32, win.WS_CHILD) | (win.WS_CLIPSIBLINGS | win.WS_VISIBLE);
        \\}
    , .zig);

    // 4. `@field(win, "RegisterClassW")` feeds `UiScreenFlags` and requires full UI architecture contract.
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/raw_screen.zig",
        \\pub fn bad(win: anytype) void {
        \\    _ = @field(win, "RegisterClassW");
        \\}
    , .zig));

    // 5. `DesktopGuardContext` catches nested-struct `S.tm.requireDesktop()` and `@field`, while isolating local scopes.
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const S = struct { const tm = @import("test_mode.zig"); };
        \\test "hidden nested struct tm" { try S.tm.requireDesktop(); }
    , .zig));
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\test "hidden field requireDesktop" {
        \\    try @field(@import("test_mode.zig"), "requireDesktop")();
        \\}
    , .zig));
    try checkZig(alloc, "src/desktop/helper.zig",
        \\fn other() void {}
        \\test "desktop: scoped alias" {
        \\    const tm = @import("test_mode.zig");
        \\    const r = tm.requireDesktop;
        \\    try r();
        \\}
        \\test "headless unrelated local r" {
        \\    const r = other;
        \\    r();
        \\}
    , .zig);

    // 6. `ManagedChild.start` and `@"..."`-escaped identifiers caught by `literalChildImage`.
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "tools/foo.zig",
        \\pub fn bad(alloc: anytype, ManagedChild: anytype) !void {
        \\    _ = try ManagedChild.start(alloc, &.{ "powershell", "-NoProfile" }, ".", .{});
        \\}
    , .zig));
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "tools/foo.zig",
        \\pub fn bad(alloc: anytype, ManagedChild: anytype) !void {
        \\    _ = try ManagedChild.@"start"(alloc, &.{ "cmd", "/c", "echo" }, ".", .{});
        \\}
    , .zig));

    // 7. `allow_root_pub_decl` (`win_api`) is rejected inside a nested struct in `src/worker/main.zig`.
    try std.testing.expectError(error.RawWorkerReleaseForbidden, checkZig(alloc, "src/worker/main.zig",
        \\const win = @import("windows.zig");
        \\const Nested = struct { pub const win_api = win; };
        \\pub fn leak() type { return Nested.win_api; }
    , .zig));

    // 8. `ci` structural reachability requires `test-tools`.
    try std.testing.expectError(error.UntestedIndependentModule, legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const sc_mod = b.createModule(.{ .root_source_file = b.path("tools/source_check_tool.zig") });
        \\    const sc_bin = b.addExecutable(.{ .name = "sc", .root_module = sc_mod });
        \\    const run_sc = b.addRunArtifact(sc_bin);
        \\    const wl_mod = b.createModule(.{ .root_source_file = b.path("tests/integration/worker_client_lifecycle_test.zig") });
        \\    const wl_bin = b.addExecutable(.{ .name = "wl", .root_module = wl_mod });
        \\    const run_wl = b.addRunArtifact(wl_bin);
        \\    const domain = b.createModule(.{ .root_source_file = b.path("src/domain/root.zig") });
        \\    const dt = b.addTest(.{ .name = "d", .root_module = domain });
        \\    const run_dt = b.addRunArtifact(dt);
        \\    const th = b.step("test-headless", "H");
        \\    th.dependOn(&run_dt.step);
        \\    const cst = b.step("check-standalone-tools", "S");
        \\    const cit = b.step("ci-tools", "CT");
        \\    const test_step = b.step("test", "T");
        \\    test_step.dependOn(th);
        \\    const ci_step = b.step("ci", "CI");
        \\    ci_step.dependOn(&run_sc.step);
        \\    ci_step.dependOn(&run_wl.step);
        \\    ci_step.dependOn(th);
        \\    ci_step.dependOn(cst);
        \\    ci_step.dependOn(cit);
        \\}
    , .{}));
}

test "source_check v12 guards close self-import, file-root @This, test_mode escapes, desktop-wide dynamic @field, @field WS_CHILD, doc traversal/snapshot, ci ui_tests, and aliased process calls" {
    const alloc = std.testing.allocator;

    // 1. Self-@import banned across layers (blocks `@import("pure.zig").std.fs.cwd()`).
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() void { _ = @import("pure.zig").std.fs.cwd(); }
    , .zig));
    try std.testing.expectError(error.WorkerDagViolation, checkZig(alloc, "src/worker/pages.zig",
        \\const self_mod = @import("pages.zig");
        \\pub fn bad() void { _ = self_mod; }
    , .zig));
    try std.testing.expectError(error.DesktopDagViolation, checkZig(alloc, "src/desktop/palette.zig",
        \\const self_mod = @import("palette.zig");
        \\pub fn bad() void { _ = self_mod; }
    , .zig));
    try std.testing.expectError(error.StorageDagViolation, checkZig(alloc, "src/storage/types.zig",
        \\const self_mod = @import("types.zig");
        \\pub fn bad() void { _ = self_mod; }
    , .zig));

    // 2. File-root `@This()` banned in restricted module escape guards, while nested struct `@This()` remains valid.
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\fn root() type { return @This(); }
        \\pub fn bad() void { _ = root().std.fs; }
    , .zig));
    try checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub const Box = struct {
        \\    value: u32,
        \\    pub fn init(v: u32) @This() { return .{ .value = v }; }
        \\};
    , .zig);

    // 3. Generalized non-test import ban of same-layer test files across `src/`.
    try std.testing.expectError(error.TestSupportImportInProduction, checkZig(alloc, "src/storage/store.zig",
        \\const t = @import("store_tests.zig");
        \\pub fn bad() void { _ = t; }
    , .zig));
    try std.testing.expectError(error.TestSupportImportInProduction, checkZig(alloc, "src/worker/pages.zig",
        \\const t = @import("worker_test.zig");
        \\pub fn bad() void { _ = t; }
    , .zig));

    // 4. `test_mode.zig` escapes blocked + receiverless `fake.req()` rejected + `other.setup()` non-false-positive.
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\pub const leaked = @import("test_mode.zig");
    , .zig));
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\test "hidden tuple escape" {
        \\    const box = .{tm};
        \\    try box[0].requireDesktop();
        \\}
    , .zig));
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\test "hidden @call" {
        \\    try @call(.auto, tm.requireDesktop, .{});
        \\}
    , .zig));
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\const req = tm.requireDesktop;
        \\const fake = struct { pub fn req() !void {} };
        \\test "desktop: fake method shadow" {
        \\    try fake.req();
        \\}
    , .zig));
    try checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\fn setup() !void { try tm.requireDesktop(); }
        \\const other = struct { pub fn setup() void {} };
        \\test "desktop: direct guard" { try tm.requireDesktop(); }
        \\test "headless unrelated method setup" { other.setup(); }
    , .zig);

    // 5. Dynamic `@field` banned across ALL `src/desktop/*.zig` (including `win.zig` and `test {}`), except `win_abi.zig`.
    try std.testing.expectError(error.DirectModalApiOutsideWin, checkZig(alloc, "src/desktop/win.zig",
        \\pub fn bad(obj: anytype, comptime name: []const u8) void { _ = @field(obj, name); }
    , .zig));
    try std.testing.expectError(error.DirectModalApiOutsideWin, checkZig(alloc, "src/desktop/helper.zig",
        \\test "dynamic field in test" {
        \\    const name = "x";
        \\    const S = struct { x: u32 = 1 };
        \\    _ = @field(S{}, name);
        \\}
    , .zig));
    try checkZig(alloc, "src/desktop/win_abi.zig",
        \\pub fn ok(obj: anytype, comptime name: []const u8) void { _ = @field(obj, name); }
    , .zig);

    // 6. `@field(win, "WS_CHILD")` without `WS_CLIPSIBLINGS` caught by `checkChildClipSiblings`.
    try std.testing.expectError(error.UiArchitectureRuleViolation, checkZig(alloc, "src/desktop/main.zig",
        \\pub fn bad(win: anytype) u32 { return @field(win, "WS_CHILD") | win.WS_VISIBLE; }
    , .zig));
    try checkZig(alloc, "src/desktop/main.zig",
        \\pub fn ok(win: anytype) u32 { return @field(win, "WS_CHILD") | @field(win, "WS_CLIPSIBLINGS"); }
    , .zig);

    // 7. Markdown link scope: `.snapshot` rejects links outside snapshot; absolute paths and `../` repo escapes rejected.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.makePath("docs/developer");
        try tmp.dir.writeFile(.{ .sub_path = "docs/developer/guide.md", .data = "# Guide\n" });
        try tmp.dir.writeFile(.{ .sub_path = "docs/developer/UI_UPDATE_20261123.md", .data = "# UI\n" });
        try doc_check.linksDiagWithScope(alloc, tmp.dir, "docs/developer/architecture.md", "[ui](UI_UPDATE_20261123.md)", null, .snapshot, .{});
        try std.testing.expectError(error.DocumentLinkOutsideCandidate, doc_check.linksDiagWithScope(alloc, tmp.dir, "docs/developer/architecture.md", "[guide](guide.md)", null, .snapshot, .{}));
        try std.testing.expectError(error.DocumentLinkOutsideCandidate, doc_check.linksDiagWithScope(alloc, tmp.dir, "docs/developer/architecture.md", "[escape](../../../etc/passwd)", null, .repo, .{}));
        try std.testing.expectError(error.DocumentLinkOutsideCandidate, doc_check.linksDiagWithScope(alloc, tmp.dir, "docs/developer/architecture.md", "[abs](C:/Windows/win.ini)", null, .repo, .{}));
        try std.testing.expectError(error.DocumentLinkOutsideCandidate, doc_check.linksDiagWithScope(alloc, tmp.dir, "docs/developer/architecture.md", "[root](/etc/passwd)", null, .repo, .{}));
    }

    // 8. `legacy_check`: `.root_module = mods.domain` field access, non-vacuous `test-tools`, and `desktop_ui_tests` compile gate in `ci`.
    try legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const domain = b.createModule(.{ .root_source_file = b.path("src/domain/root.zig") });
        \\    const dt = b.addTest(.{ .name = "d", .root_module = mods.domain });
        \\    const run_dt = b.addRunArtifact(dt);
        \\    b.step("test", "T").dependOn(&run_dt.step);
        \\    _ = domain;
        \\}
    , .{});
    // Missing `desktop_ui_tests` compile step in `ci` is rejected.
    try std.testing.expectError(error.UntestedIndependentModule, legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const sc_mod = b.createModule(.{ .root_source_file = b.path("tools/source_check_tool.zig") });
        \\    const sc_bin = b.addExecutable(.{ .name = "sc", .root_module = sc_mod });
        \\    const run_sc = b.addRunArtifact(sc_bin);
        \\    const wl_mod = b.createModule(.{ .root_source_file = b.path("tests/integration/worker_client_lifecycle_test.zig") });
        \\    const wl_bin = b.addExecutable(.{ .name = "wl", .root_module = wl_mod });
        \\    const run_wl = b.addRunArtifact(wl_bin);
        \\    const domain = b.createModule(.{ .root_source_file = b.path("src/domain/root.zig") });
        \\    const dt = b.addTest(.{ .name = "d", .root_module = domain });
        \\    const run_dt = b.addRunArtifact(dt);
        \\    const ui_mod = b.createModule(.{ .root_source_file = b.path("src/desktop/ui_tests.zig") });
        \\    const ui_t = b.addTest(.{ .name = "ui", .root_module = ui_mod });
        \\    const run_ui = b.addRunArtifact(ui_t);
        \\    const tt_mod = b.createModule(.{ .root_source_file = b.path("tools/main.zig") });
        \\    const tt = b.addTest(.{ .name = "tt", .root_module = tt_mod });
        \\    const run_tt = b.addRunArtifact(tt);
        \\    const test_tools = b.step("test-tools", "TT");
        \\    test_tools.dependOn(&run_tt.step);
        \\    const th = b.step("test-headless", "H");
        \\    th.dependOn(&run_dt.step);
        \\    th.dependOn(test_tools);
        \\    const cst = b.step("check-standalone-tools", "S");
        \\    cst.dependOn(&sc_bin.step);
        \\    const cit = b.step("ci-tools", "CT");
        \\    const sc_install = b.addInstallArtifact(sc_bin, .{});
        \\    cit.dependOn(&sc_install.step);
        \\    const test_step = b.step("test", "T");
        \\    test_step.dependOn(th);
        \\    test_step.dependOn(&run_ui.step);
        \\    const ci_step = b.step("ci", "CI");
        \\    ci_step.dependOn(&run_sc.step);
        \\    ci_step.dependOn(&run_wl.step);
        \\    ci_step.dependOn(th);
        \\    ci_step.dependOn(cst);
        \\    ci_step.dependOn(cit);
        \\}
    , .{}));
    // Vacuous `test-tools` (defined and attached to `ci`, but runs zero test artifacts) is rejected.
    try std.testing.expectError(error.UntestedIndependentModule, legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const sc_mod = b.createModule(.{ .root_source_file = b.path("tools/source_check_tool.zig") });
        \\    const sc_bin = b.addExecutable(.{ .name = "sc", .root_module = sc_mod });
        \\    const run_sc = b.addRunArtifact(sc_bin);
        \\    const wl_mod = b.createModule(.{ .root_source_file = b.path("tests/integration/worker_client_lifecycle_test.zig") });
        \\    const wl_bin = b.addExecutable(.{ .name = "wl", .root_module = wl_mod });
        \\    const run_wl = b.addRunArtifact(wl_bin);
        \\    const domain = b.createModule(.{ .root_source_file = b.path("src/domain/root.zig") });
        \\    const dt = b.addTest(.{ .name = "d", .root_module = domain });
        \\    const run_dt = b.addRunArtifact(dt);
        \\    const test_tools = b.step("test-tools", "TT");
        \\    const th = b.step("test-headless", "H");
        \\    th.dependOn(&run_dt.step);
        \\    th.dependOn(test_tools);
        \\    const cst = b.step("check-standalone-tools", "S");
        \\    cst.dependOn(&sc_bin.step);
        \\    const cit = b.step("ci-tools", "CT");
        \\    const sc_install = b.addInstallArtifact(sc_bin, .{});
        \\    cit.dependOn(&sc_install.step);
        \\    const test_step = b.step("test", "T");
        \\    test_step.dependOn(th);
        \\    const ci_step = b.step("ci", "CI");
        \\    ci_step.dependOn(&run_sc.step);
        \\    ci_step.dependOn(&run_wl.step);
        \\    ci_step.dependOn(th);
        \\    ci_step.dependOn(cst);
        \\    ci_step.dependOn(cit);
        \\}
    , .{}));

    // 9. Grouped `(process.run)`, `Child.start`, and aliased `process.zig` legacy runtime detection.
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "tools/foo.zig",
        \\pub fn bad(alloc: anytype, process: anytype) !void {
        \\    _ = try (process.run)(alloc, &.{ "powershell", "-NoProfile" }, null, 1000);
        \\}
    , .zig));
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "tools/foo.zig",
        \\const p = @import("process.zig");
        \\pub fn bad(alloc: anytype) !void {
        \\    _ = try p.run(alloc, &.{ "pwsh", "-NoProfile" }, null, 1000);
        \\}
    , .zig));
    try std.testing.expectError(error.LegacyRuntimeDependency, checkZig(alloc, "tools/foo.zig",
        \\pub fn bad(alloc: anytype, Child: anytype) !void {
        \\    _ = try Child.start(alloc, &.{ "cmd", "/c", "echo" }, ".", .{});
        \\}
    , .zig));
}

test "source_check v13 guards close nested Fixture.setup test_mode bypass, desktop requireHeadless dead tests, pure std.crypto/std.testing leaks, and vacuous ci-tools/check-standalone-tools" {
    const alloc = std.testing.allocator;

    // 1. Nested struct method `Fixture.setup()` calling `test_mode.requireDesktop()` is rejected.
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\const Fixture = struct {
        \\    fn setup() !void { try tm.requireDesktop(); }
        \\};
        \\test "hidden nested fixture" { try Fixture.setup(); }
    , .zig));

    // 2. `"desktop: "` test calling `requireHeadless()` (dead test) is rejected.
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\test "desktop: contradicts guard" { try tm.requireHeadless(); }
    , .zig));
    try std.testing.expectError(error.DesktopTestGuardMismatch, checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\test "desktop: both guards" {
        \\    try tm.requireDesktop();
        \\    try tm.requireHeadless();
        \\}
    , .zig));
    try checkZig(alloc, "src/desktop/helper.zig",
        \\const tm = @import("test_mode.zig");
        \\test "headless only" { try tm.requireHeadless(); }
    , .zig);

    // 3. `std.crypto` removed from pure layer allowlist.
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad(x: []const u8) [32]u8 {
        \\    var out: [32]u8 = undefined;
        \\    std.crypto.hash.sha2.Sha256.hash(x, &out, .{});
        \\    return out;
        \\}
    , .zig));

    // 4. `std.testing` forbidden outside `test {}` in pure layer, and allowlisted inside `test {}`.
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\pub fn bad() std.mem.Allocator { return std.testing.allocator; }
    , .zig));
    try std.testing.expectError(error.DomainLayerViolation, checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\test "tmpDir forbidden in pure layer" {
        \\    var tmp = std.testing.tmpDir(.{});
        \\    tmp.cleanup();
        \\}
    , .zig));
    try checkZig(alloc, "src/domain/pure.zig",
        \\const std = @import("std");
        \\test "expect and allocator allowed in pure test" {
        \\    const buf = try std.testing.allocator.alloc(u8, 4);
        \\    defer std.testing.allocator.free(buf);
        \\    try std.testing.expectEqual(@as(usize, 4), buf.len);
        \\}
    , .zig);

    // 5. Vacuous `check-standalone-tools` and vacuous `ci-tools` are rejected.
    try std.testing.expectError(error.UntestedIndependentModule, legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const sc_mod = b.createModule(.{ .root_source_file = b.path("tools/source_check_tool.zig") });
        \\    const sc_bin = b.addExecutable(.{ .name = "sc", .root_module = sc_mod });
        \\    const sc_install = b.addInstallArtifact(sc_bin, .{});
        \\    const run_sc = b.addRunArtifact(sc_bin);
        \\    const wl_mod = b.createModule(.{ .root_source_file = b.path("tests/integration/worker_client_lifecycle_test.zig") });
        \\    const wl_bin = b.addExecutable(.{ .name = "wl", .root_module = wl_mod });
        \\    const run_wl = b.addRunArtifact(wl_bin);
        \\    const domain = b.createModule(.{ .root_source_file = b.path("src/domain/root.zig") });
        \\    const dt = b.addTest(.{ .name = "d", .root_module = domain });
        \\    const run_dt = b.addRunArtifact(dt);
        \\    const tt_mod = b.createModule(.{ .root_source_file = b.path("tools/main.zig") });
        \\    const tt = b.addTest(.{ .name = "tt", .root_module = tt_mod });
        \\    const run_tt = b.addRunArtifact(tt);
        \\    const test_tools = b.step("test-tools", "TT");
        \\    test_tools.dependOn(&run_tt.step);
        \\    const th = b.step("test-headless", "H");
        \\    th.dependOn(&run_dt.step);
        \\    th.dependOn(test_tools);
        \\    const cst = b.step("check-standalone-tools", "S");
        \\    const cit = b.step("ci-tools", "CT");
        \\    cit.dependOn(&sc_install.step);
        \\    const test_step = b.step("test", "T");
        \\    test_step.dependOn(th);
        \\    const ci_step = b.step("ci", "CI");
        \\    ci_step.dependOn(&run_sc.step);
        \\    ci_step.dependOn(&run_wl.step);
        \\    ci_step.dependOn(th);
        \\    ci_step.dependOn(cst);
        \\    ci_step.dependOn(cit);
        \\}
    , .{}));
    try std.testing.expectError(error.UntestedIndependentModule, legacy_check.checkIndependentModulesTested(alloc,
        \\pub fn build(b: anytype) void {
        \\    const sc_mod = b.createModule(.{ .root_source_file = b.path("tools/source_check_tool.zig") });
        \\    const sc_bin = b.addExecutable(.{ .name = "sc", .root_module = sc_mod });
        \\    const run_sc = b.addRunArtifact(sc_bin);
        \\    const wl_mod = b.createModule(.{ .root_source_file = b.path("tests/integration/worker_client_lifecycle_test.zig") });
        \\    const wl_bin = b.addExecutable(.{ .name = "wl", .root_module = wl_mod });
        \\    const run_wl = b.addRunArtifact(wl_bin);
        \\    const domain = b.createModule(.{ .root_source_file = b.path("src/domain/root.zig") });
        \\    const dt = b.addTest(.{ .name = "d", .root_module = domain });
        \\    const run_dt = b.addRunArtifact(dt);
        \\    const tt_mod = b.createModule(.{ .root_source_file = b.path("tools/main.zig") });
        \\    const tt = b.addTest(.{ .name = "tt", .root_module = tt_mod });
        \\    const run_tt = b.addRunArtifact(tt);
        \\    const test_tools = b.step("test-tools", "TT");
        \\    test_tools.dependOn(&run_tt.step);
        \\    const th = b.step("test-headless", "H");
        \\    th.dependOn(&run_dt.step);
        \\    th.dependOn(test_tools);
        \\    const cst = b.step("check-standalone-tools", "S");
        \\    cst.dependOn(&sc_bin.step);
        \\    const cit = b.step("ci-tools", "CT");
        \\    const test_step = b.step("test", "T");
        \\    test_step.dependOn(th);
        \\    const ci_step = b.step("ci", "CI");
        \\    ci_step.dependOn(&run_sc.step);
        \\    ci_step.dependOn(&run_wl.step);
        \\    ci_step.dependOn(th);
        \\    ci_step.dependOn(cst);
        \\    ci_step.dependOn(cit);
        \\}
    , .{}));
}
