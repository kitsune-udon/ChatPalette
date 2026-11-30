//! Repository static source gate orchestrator delegating to modular `tools/source_check/*.zig` checks (v13).
const std = @import("std");
const manifest = @import("manifest.zig");
const common = @import("source_check/common.zig");
const ast_analysis = @import("source_check/ast_analysis.zig");
pub const doc_check = @import("source_check/doc_check.zig");
pub const layer_check = @import("source_check/layer_check.zig");
pub const ui_check = @import("source_check/ui_check.zig");
pub const legacy_check = @import("source_check/legacy_check.zig");

const Ast = common.Ast;
const Diag = common.Diag;
const TokenSpan = common.TokenSpan;
const ModuleKind = layer_check.ModuleKind;
pub const DesktopImportGraph = layer_check.DesktopImportGraph;
pub const WorkerImportGraph = layer_check.WorkerImportGraph;
pub const StorageImportGraph = layer_check.StorageImportGraph;
pub const TestReachabilityGraph = legacy_check.TestReachabilityGraph;
const UiScreenFlags = ui_check.UiScreenFlags;

fn testDeclName(alloc: std.mem.Allocator, tree: Ast, node: Ast.Node.Index) !?[]u8 {
    const name_token = tree.nodeData(node).opt_token_and_node[0].unwrap() orelse return null;
    if (tree.tokenTag(name_token) != .string_literal) return null;
    return std.zig.string_literal.parseAlloc(alloc, tree.tokenSlice(name_token)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidZigSource,
    };
}

pub fn checkZig(alloc: std.mem.Allocator, path: []const u8, content: [:0]const u8, mode: Ast.Mode) !void {
    return checkZigDiag(alloc, path, content, mode, .{}, null, null, null, null, null);
}

pub fn checkZigDiag(
    alloc: std.mem.Allocator,
    path: []const u8,
    content: [:0]const u8,
    mode: Ast.Mode,
    diag: Diag,
    desktop_graph: ?*DesktopImportGraph,
    worker_graph: ?*WorkerImportGraph,
    storage_graph: ?*StorageImportGraph,
    reachability: ?*TestReachabilityGraph,
    graph_alloc: ?std.mem.Allocator,
) !void {
    try common.checkUtf8(diag, path, content);
    var tree = try Ast.parse(alloc, content, mode);
    defer tree.deinit(alloc);
    if (tree.errors.len != 0) {
        var message = std.Io.Writer.Allocating.init(alloc);
        defer message.deinit();
        try tree.renderError(tree.errors[0], &message.writer);
        common.reportAt(diag, tree, path, tree.errors[0].token, message.written());
        return error.InvalidZigSource;
    }
    return checkZigTree(alloc, path, tree, mode, diag, desktop_graph, worker_graph, storage_graph, reachability, graph_alloc);
}

fn checkZigTree(
    alloc: std.mem.Allocator,
    path: []const u8,
    tree: Ast,
    mode: Ast.Mode,
    diag: Diag,
    desktop_graph: ?*DesktopImportGraph,
    worker_graph: ?*WorkerImportGraph,
    storage_graph: ?*StorageImportGraph,
    reachability: ?*TestReachabilityGraph,
    graph_alloc: ?std.mem.Allocator,
) !void {
    const directory = std.fs.path.dirname(path) orelse ".";
    const kind = ModuleKind.fromPath(path, mode);
    const check_child_siblings = kind.desktop and !std.mem.eql(u8, path, "src/desktop/win_abi.zig");
    var ui_flags: UiScreenFlags = .{};
    var file_has_cimport = false;
    var ast_index = try ast_analysis.AstIndex.init(alloc, tree);
    defer ast_index.deinit(alloc);
    const check_pure = kind.domain or kind.root_pure;
    const pure_err: anyerror = if (kind.domain) error.DomainLayerViolation else error.LayerBoundaryViolation;
    var pure_std_aliases = if (check_pure) try layer_check.collectStdAliases(alloc, tree, &ast_index) else layer_check.PureStdAliases{};
    defer pure_std_aliases.deinit(alloc);
    if (check_pure) {
        try layer_check.checkPureStdEscapes(alloc, tree, &ast_index, path, &pure_std_aliases, pure_err, diag);
        try layer_check.checkResolveDeadlineWinAbiCore(alloc, tree, &ast_index, path, diag);
    }
    var worker_win_aliases = if (kind.worker) try layer_check.collectModuleAliases(alloc, tree, &ast_index, "src/worker/windows.zig", directory, null) else std.StringHashMapUnmanaged(void).empty;
    defer layer_check.deinitOwnedSet(alloc, &worker_win_aliases);
    var process_aliases = if (kind.tools or kind.integration)
        try layer_check.collectModuleAliases(alloc, tree, &ast_index, "tools/process.zig", directory, "process")
    else
        std.StringHashMapUnmanaged(void).empty;
    defer layer_check.deinitOwnedSet(alloc, &process_aliases);
    var test_spans: std.ArrayList(TokenSpan) = .empty;
    defer test_spans.deinit(alloc);
    var desktop_guard = if (kind.check_desktop_test_guard)
        try ui_check.DesktopGuardContext.init(alloc, tree, &ast_index)
    else
        ui_check.DesktopGuardContext{};
    defer if (kind.check_desktop_test_guard) desktop_guard.deinit(alloc);
    const has_any_test = ast_index.test_decls.len != 0;
    if (kind.track_tests or kind.check_desktop_test_guard) {
        for (ast_index.test_decls) |node| {
            try test_spans.append(alloc, .{ .first = tree.firstToken(node), .last = tree.lastToken(node) });
        }
        common.normalizeTokenSpans(&test_spans);
    }
    if (kind.check_desktop_test_guard) {
        try ui_check.checkTestModeEscapes(alloc, tree, &ast_index, path, directory, test_spans.items, diag);
        for (ast_index.test_decls) |node| {
            const test_name = try testDeclName(alloc, tree, node);
            defer if (test_name) |n| alloc.free(n);
            const has_prefix = if (test_name) |n| std.mem.startsWith(u8, n, "desktop: ") else false;
            if (!try desktop_guard.checkTestDecl(alloc, tree, node, has_prefix)) {
                common.reportAt(diag, tree, path, tree.nodeMainToken(node), @errorName(error.DesktopTestGuardMismatch));
                return error.DesktopTestGuardMismatch;
            }
        }
    }
    if (kind.worker) {
        try layer_check.checkWorkerWinEscapes(alloc, tree, &ast_index, path, directory, &worker_win_aliases, test_spans.items, diag);
    }
    if (has_any_test) {
        if (reachability) |graph| try graph.noteTestFile(graph_alloc.?, path);
    }
    const explicit_legacy_test = std.mem.eql(u8, path, "tools/compare.zig") or
        std.mem.eql(u8, path, "tests/integration/rollback_test.zig");
    var fragments = try std.DynamicBitSetUnmanaged.initEmpty(alloc, tree.nodes.len);
    defer fragments.deinit(alloc);
    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @enumFromInt(index);
        switch (tree.nodeTag(node)) {
            .array_cat => {
                const pair = tree.nodeData(node).node_and_node;
                if (common.isLiteralString(tree, pair[0]) and common.isLiteralString(tree, pair[1])) {
                    fragments.set(@intFromEnum(pair[0]));
                    fragments.set(@intFromEnum(pair[1]));
                }
            },
            .grouped_expression => if (common.isLiteralString(tree, node)) {
                fragments.set(@intFromEnum(tree.nodeData(node).node_and_token[0]));
            },
            else => {},
        }
    }
    if (check_child_siblings) {
        try ui_check.checkChildClipSiblings(alloc, tree, &ast_index, path, test_spans.items, diag);
    }
    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @enumFromInt(index);
        const token = tree.nodeMainToken(node);
        const in_test = kind.track_tests and common.inTokenSpans(test_spans.items, token);
        const tag = tree.nodeTag(node);
        if (check_pure and tree.tokenTag(token) == .keyword_asm) {
            common.reportAt(diag, tree, path, token, @errorName(pure_err));
            return pure_err;
        }
        if (kind.desktop) try ui_check.checkDesktopForbiddenApi(alloc, tree, path, node, tag, token, in_test, diag);
        if (!in_test and kind.check_ui_screen) {
            if (tag == .identifier) {
                ui_flags.recordIdentifier(tree.tokenSlice(token), true);
            } else if (tag == .call or tag == .call_one or tag == .call_comma or tag == .call_one_comma) {
                ui_flags.recordCall(tree, node, true);
            } else if (tag == .fn_proto or tag == .fn_proto_simple or tag == .fn_proto_one or tag == .fn_proto_multi) {
                ui_flags.recordFnDecl(tree, node, true);
            }
        }
        if (tag == .field_access) {
            const pair = tree.nodeData(node).node_and_token;
            const method = pair[1];
            const name = tree.tokenSlice(method);
            if (kind.build_graph and (std.mem.eql(u8, name, "addCSourceFile") or std.mem.eql(u8, name, "addCSourceFiles"))) {
                common.reportAt(diag, tree, path, method, @errorName(error.LegacyBuildDependency));
                return error.LegacyBuildDependency;
            }
            if (check_pure) try layer_check.checkPureStdAccess(alloc, tree, path, node, &pure_std_aliases, in_test, pure_err, diag);
            if (kind.worker) try layer_check.checkWorkerRawRelease(alloc, tree, path, directory, node, &worker_win_aliases, in_test, diag);
            if (!in_test) ui_flags.recordField(name, kind.check_ui_screen);
        }
        if (!explicit_legacy_test) {
            const raw_tok = if (tag == .string_literal) tree.tokenSlice(token) else "";
            const check_literal = !fragments.isSet(index) and (kind.build_graph or kind.desktop or tag != .string_literal or
                std.ascii.indexOfIgnoreCase(raw_tok, ".exe") != null or std.mem.indexOfScalar(u8, raw_tok, '\\') != null);
            if (check_literal) if (try common.literalString(alloc, tree, node)) |input| {
                defer alloc.free(input);
                if (kind.desktop) try ui_check.checkDesktopWindowClassLiteral(tree, path, token, input, in_test, diag);
                if (kind.build_graph) {
                    legacy_check.checkInput(alloc, directory, input, true, .graph) catch |err| {
                        common.reportAt(diag, tree, path, token, @errorName(err));
                        return err;
                    };
                } else if (std.ascii.eqlIgnoreCase(std.fs.path.extension(input), ".exe") and legacy_check.legacyInterpreter(input)) {
                    common.reportAt(diag, tree, path, token, @errorName(error.LegacyRuntimeDependency));
                    return error.LegacyRuntimeDependency;
                }
            };
            if (!kind.build_graph) {
                const alias_ptr: ?*const std.StringHashMapUnmanaged(void) = if (kind.tools or kind.integration) &process_aliases else null;
                if (legacy_check.literalChildImageWithAliases(tree, node, alias_ptr)) |image| {
                    const input = (try common.literalString(alloc, tree, image)) orelse continue;
                    defer alloc.free(input);
                    if (legacy_check.legacyInterpreter(input)) {
                        common.reportAt(diag, tree, path, tree.firstToken(image), @errorName(error.LegacyRuntimeDependency));
                        return error.LegacyRuntimeDependency;
                    }
                }
            }
        }
        if (tree.tokenTag(token) == .builtin) {
            const builtin = tree.tokenSlice(token);
            if (check_pure and (std.mem.eql(u8, builtin, "@extern") or std.mem.eql(u8, builtin, "@field"))) {
                common.reportAt(diag, tree, path, token, @errorName(pure_err));
                return pure_err;
            }
            // v11: Confine `@extern(...)` across ALL `src/` files strictly to the 3 ABI files,
            // matching `.keyword_extern` confinement (desktop non-test calls outside win_only are
            // already caught above with the more specific `DirectModalApiOutsideWin`).
            if (kind.src_module and !layer_check.isAllowedSrcExternFile(path) and std.mem.eql(u8, builtin, "@extern")) {
                common.reportAt(diag, tree, path, token, @errorName(error.LayerBoundaryViolation));
                return error.LayerBoundaryViolation;
            }
            if (kind.check_ui_screen and !in_test and std.mem.eql(u8, builtin, "@field")) {
                var fbuf: [2]Ast.Node.Index = undefined;
                if (tree.builtinCallParams(&fbuf, node)) |fargs| {
                    if (fargs.len == 2) {
                        if (try common.literalString(alloc, tree, fargs[1])) |fname| {
                            defer alloc.free(fname);
                            ui_flags.recordField(fname, true);
                        }
                    }
                }
            }
            if (kind.worker and std.mem.eql(u8, builtin, "@field")) {
                try layer_check.checkWorkerFieldRelease(alloc, tree, path, node, token, in_test, diag);
            }
            if (std.mem.eql(u8, builtin, "@cImport")) {
                if (kind.domain) {
                    common.reportAt(diag, tree, path, token, @errorName(error.DomainLayerViolation));
                    return error.DomainLayerViolation;
                }
                if (kind.desktop) {
                    common.reportAt(diag, tree, path, token, @errorName(error.DesktopCImportForbidden));
                    return error.DesktopCImportForbidden;
                }
                if (kind.worker) {
                    common.reportAt(diag, tree, path, token, @errorName(error.WorkerCImportForbidden));
                    return error.WorkerCImportForbidden;
                }
                if (kind.storage) {
                    common.reportAt(diag, tree, path, token, @errorName(error.StorageCImportForbidden));
                    return error.StorageCImportForbidden;
                }
                if (kind.src_module) {
                    common.reportAt(diag, tree, path, token, @errorName(error.LayerBoundaryViolation));
                    return error.LayerBoundaryViolation;
                }
                if (kind.tools) {
                    common.reportAt(diag, tree, path, token, @errorName(error.ToolsCImportForbidden));
                    return error.ToolsCImportForbidden;
                }
                if (kind.integration and !layer_check.isAllowedIntegrationCImport(path)) {
                    common.reportAt(diag, tree, path, token, @errorName(error.IntegrationCImportForbidden));
                    return error.IntegrationCImportForbidden;
                }
                try layer_check.checkCImportHygiene(alloc, tree, path, node, token, kind, diag);
                if (file_has_cimport) {
                    common.reportAt(diag, tree, path, token, @errorName(error.MultipleCImportsInLayer));
                    return error.MultipleCImportsInLayer;
                }
                file_has_cimport = true;
                continue;
            }
            const embeds = std.mem.eql(u8, builtin, "@embedFile");
            if (!embeds and !std.mem.eql(u8, builtin, "@import")) continue;
            var buffer: [2]Ast.Node.Index = undefined;
            const args = tree.builtinCallParams(&buffer, node) orelse continue;
            if (args.len != 1) continue;
            const input_token = tree.firstToken(args[0]);
            const input = (try common.literalString(alloc, tree, args[0])) orelse {
                common.reportAt(diag, tree, path, input_token, @errorName(error.DynamicSourceInputForbidden));
                return error.DynamicSourceInputForbidden;
            };
            defer alloc.free(input);
            if (!embeds) {
                if (reachability) |graph| try graph.addImportEdge(graph_alloc.?, path, directory, input);
                try layer_check.checkImportBoundaries(alloc, tree, path, directory, input, input_token, kind, in_test, diag, desktop_graph, worker_graph, storage_graph, graph_alloc);
            }
            if (kind.check_ui_screen and !in_test and !embeds) {
                const resolved_ui = try std.fs.path.resolve(alloc, &.{ directory, input });
                defer alloc.free(resolved_ui);
                std.mem.replaceScalar(u8, resolved_ui, '\\', '/');
                if (std.mem.eql(u8, resolved_ui, "src/desktop/layout.zig")) ui_flags.has_layout_import = true;
                if (std.mem.eql(u8, resolved_ui, "src/desktop/window_shell.zig")) ui_flags.has_window_shell_import = true;
            }
            const checked = if (embeds)
                legacy_check.checkInput(alloc, directory, input, kind.build_graph, .embed)
            else
                legacy_check.checkInput(alloc, directory, input, kind.build_graph, .import);
            checked catch |err| {
                common.reportAt(diag, tree, path, input_token, @errorName(err));
                return err;
            };
        }
    }
    try ui_flags.validate(path, kind.check_ui_screen, diag);
    // v10: Confine ALL `extern` keywords across `src/` strictly to the 3 ABI files
    // (`src/win32/core.zig`, `src/desktop/win_abi.zig`, `src/worker/win_abi.zig`).
    // Placed after desktop/UI-specific checks so `DirectMoveWindowOutsideViewport` and
    // `UiArchitectureRuleViolation` retain their more specific diagnostics.
    if (kind.src_module and !layer_check.isAllowedSrcExternFile(path)) {
        const extern_err: anyerror = if (check_pure) pure_err else error.LayerBoundaryViolation;
        for (0..tree.tokens.len) |tok_idx| {
            const tok: Ast.TokenIndex = @intCast(tok_idx);
            if (tree.tokenTag(tok) == .keyword_extern) {
                common.reportAt(diag, tree, path, tok, @errorName(extern_err));
                return extern_err;
            }
        }
    }
}

fn checkZigFile(
    alloc: std.mem.Allocator,
    dir: std.fs.Dir,
    name: []const u8,
    path: []const u8,
    mode: Ast.Mode,
    diag: Diag,
    desktop_graph: ?*DesktopImportGraph,
    worker_graph: ?*WorkerImportGraph,
    storage_graph: ?*StorageImportGraph,
    reachability: ?*TestReachabilityGraph,
    graph_alloc: ?std.mem.Allocator,
) !void {
    const content = try dir.readFileAllocOptions(alloc, name, 16 * 1024 * 1024, null, .of(u8), 0);
    defer alloc.free(content);
    try checkZigDiag(alloc, path, content, mode, diag, desktop_graph, worker_graph, storage_graph, reachability, graph_alloc);
}

pub fn run(allocator: std.mem.Allocator, root: []const u8) !void {
    return runWithDiagnostics(allocator, root, null);
}

pub fn runWithDiagnostics(allocator: std.mem.Allocator, root: []const u8, diag_writer: ?*std.Io.Writer) !void {
    var doc_arena = std.heap.ArenaAllocator.init(allocator);
    defer doc_arena.deinit();
    const doc_alloc = doc_arena.allocator();
    var file_arena = std.heap.ArenaAllocator.init(allocator);
    defer file_arena.deinit();
    const diag: Diag = .{ .writer = diag_writer };
    var project = try std.fs.cwd().openDir(root, .{});
    defer project.close();
    var doc_cache: std.StringHashMapUnmanaged([]const u8) = .empty;
    try doc_check.checkPackagedDocuments(doc_alloc, project, &doc_cache, diag);
    try doc_check.checkDeveloperDocuments(doc_alloc, project, &doc_cache, diag);
    try doc_check.checkDocConstantsSsot(&doc_cache, &doc_check.constant_ssot_rules, diag);
    try legacy_check.checkDesktopManifest(file_arena.allocator(), project, diag);
    _ = file_arena.reset(.retain_capacity);
    var reachability: TestReachabilityGraph = .{};
    defer reachability.deinit(allocator);
    try checkBuildGraph(&file_arena, project, diag, &reachability, allocator);
    var desktop_graph: DesktopImportGraph = .{};
    defer desktop_graph.deinit(allocator);
    var worker_graph: WorkerImportGraph = .{};
    defer worker_graph.deinit(allocator);
    var storage_graph: StorageImportGraph = .{};
    defer storage_graph.deinit(allocator);
    for (manifest.source_roots) |source_root| try checkSourceTree(allocator, &file_arena, project, source_root, diag, &desktop_graph, &worker_graph, &storage_graph, &reachability);
    try desktop_graph.validate(allocator, diag);
    try worker_graph.validate(allocator, diag);
    try storage_graph.validate(allocator, diag);
    try reachability.validate(allocator, diag);
}

fn checkBuildGraph(
    file_arena: *std.heap.ArenaAllocator,
    project: std.fs.Dir,
    diag: Diag,
    reachability: *TestReachabilityGraph,
    graph_alloc: std.mem.Allocator,
) !void {
    {
        const alloc = file_arena.allocator();
        const build_source = try project.readFileAllocOptions(alloc, "build.zig", 16 * 1024 * 1024, null, .of(u8), 0);
        try common.checkUtf8(diag, "build.zig", build_source);
        var tree = try Ast.parse(alloc, build_source, .zig);
        defer tree.deinit(alloc);
        if (tree.errors.len != 0) {
            var message = std.Io.Writer.Allocating.init(alloc);
            defer message.deinit();
            try tree.renderError(tree.errors[0], &message.writer);
            common.reportAt(diag, tree, "build.zig", tree.errors[0].token, message.written());
            return error.InvalidZigSource;
        }
        try legacy_check.checkDesktopResourceLinkTree(alloc, tree, diag);
        try legacy_check.checkIndependentModulesTestedTree(alloc, tree, diag, reachability, graph_alloc);
        try checkZigTree(alloc, "build.zig", tree, .zig, diag, null, null, null, null, null);
    }
    _ = file_arena.reset(.retain_capacity);
    checkZigFile(file_arena.allocator(), project, "build.zig.zon", "build.zig.zon", .zon, diag, null, null, null, null, null) catch |err| {
        if (err != error.FileNotFound) return err;
    };
    _ = file_arena.reset(.retain_capacity);
}

fn checkSourceTree(
    walk_alloc: std.mem.Allocator,
    file_arena: *std.heap.ArenaAllocator,
    project: std.fs.Dir,
    source_root: []const u8,
    diag: Diag,
    desktop_graph: ?*DesktopImportGraph,
    worker_graph: ?*WorkerImportGraph,
    storage_graph: ?*StorageImportGraph,
    reachability: ?*TestReachabilityGraph,
) !void {
    var dir = try project.openDir(source_root, .{ .iterate = true, .no_follow = true });
    defer dir.close();
    var walk = try dir.walk(walk_alloc);
    defer walk.deinit();
    while (try walk.next()) |entry| {
        if (entry.kind == .directory) continue;
        if (entry.kind != .file) return error.UnexpectedNativeSource;
        const alloc = file_arena.allocator();
        defer _ = file_arena.reset(.retain_capacity);
        const extension = std.fs.path.extension(entry.basename);
        if (std.mem.eql(u8, extension, ".zig")) {
            const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ source_root, entry.path });
            std.mem.replaceScalar(u8, path, '\\', '/');
            try checkZigFile(alloc, entry.dir, entry.basename, path, .zig, diag, desktop_graph, worker_graph, storage_graph, reachability, walk_alloc);
        } else if (manifest.isSourceFile(source_root, entry.basename)) {
            const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ source_root, entry.path });
            std.mem.replaceScalar(u8, path, '\\', '/');
            if (std.mem.eql(u8, path, "src/desktop/app.rc") or std.mem.eql(u8, path, "src/desktop/app.manifest")) continue;
            const bytes = try entry.dir.readFileAlloc(alloc, entry.basename, 1024 * 1024);
            try common.checkUtf8(diag, path, bytes);
        } else if (legacy_check.legacyExtension(extension)) {
            diag.print("{s}/{s}\n", .{ source_root, entry.path });
            return error.LegacyExecutableSource;
        } else {
            diag.print("{s}/{s}\n", .{ source_root, entry.path });
            return error.UnexpectedNativeSource;
        }
    }
}

test {
    _ = @import("source_check/tests.zig");
}
