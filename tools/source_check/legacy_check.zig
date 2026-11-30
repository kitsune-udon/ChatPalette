//! Legacy runtime/build dependency guards, snapshot input containment, Win32 manifest, and build.zig test coverage checks.
const std = @import("std");
const project_manifest = @import("../manifest.zig");
const common = @import("common.zig");
const ast_analysis = @import("ast_analysis.zig");
const Ast = common.Ast;
const Diag = common.Diag;
const TokenSpan = common.TokenSpan;

pub fn legacyExtension(extension: []const u8) bool {
    for ([_][]const u8{ ".ahk", ".ps1", ".psm1", ".cmd", ".bat", ".c", ".cc", ".cpp", ".cxx", ".h", ".hh", ".hpp" }) |legacy| {
        if (std.ascii.eqlIgnoreCase(extension, legacy)) return true;
    }
    return false;
}

pub fn legacyInterpreter(path: []const u8) bool {
    const name = std.fs.path.basename(path);
    const extension = std.fs.path.extension(name);
    if (extension.len != 0 and !std.ascii.eqlIgnoreCase(extension, ".exe")) return false;
    for ([_][]const u8{ "cmd", "powershell", "pwsh", "autohotkey", "autohotkey32", "autohotkey64", "autohotkeyux" }) |command| {
        if (std.ascii.eqlIgnoreCase(std.fs.path.stem(name), command)) return true;
    }
    return false;
}

pub fn legacyBuildInput(path: []const u8) bool {
    if (legacyExtension(std.fs.path.extension(path)) or legacyInterpreter(path)) return true;
    var parts = std.mem.splitScalar(u8, path, '/');
    const top = parts.first();
    if (std.ascii.eqlIgnoreCase(top, "tests")) {
        return !std.ascii.eqlIgnoreCase(parts.next() orelse "", "integration");
    }
    for ([_][]const u8{ "legacy", "native", "scripts", "prototype" }) |directory| {
        if (std.ascii.eqlIgnoreCase(top, directory)) return true;
    }
    return false;
}

pub fn snapshottedInput(path: []const u8) bool {
    if (std.mem.eql(u8, path, "build.zig") or std.mem.eql(u8, path, "build.zig.zon")) return true;
    inline for (project_manifest.source_roots) |root| {
        if (std.mem.startsWith(u8, path, root ++ "/") and project_manifest.isSourceFile(root, std.fs.path.basename(path))) return true;
    }
    for (project_manifest.packaged_files) |name| if (std.mem.eql(u8, path, name)) return true;
    for (project_manifest.extra_source_files) |name| if (std.mem.eql(u8, path, name)) return true;
    return false;
}

pub fn checkInput(alloc: std.mem.Allocator, directory: []const u8, input: []const u8, build_graph: bool, comptime kind: enum { import, embed, graph }) !void {
    if (kind == .graph) {
        const raw_ext = std.fs.path.extension(input);
        const maybe_relevant = std.mem.indexOfAny(u8, input, "/\\") != null or
            legacyExtension(raw_ext) or legacyInterpreter(input) or
            std.ascii.eqlIgnoreCase(raw_ext, ".zig") or std.ascii.eqlIgnoreCase(raw_ext, ".rc") or std.ascii.eqlIgnoreCase(raw_ext, ".manifest");
        if (!maybe_relevant) return;
    }
    const path = try std.fs.path.resolve(alloc, &.{ directory, input });
    defer alloc.free(path);
    std.mem.replaceScalar(u8, path, '\\', '/');
    if (build_graph and legacyBuildInput(path)) return error.LegacyBuildDependency;
    switch (kind) {
        .graph => {
            const ext = std.fs.path.extension(path);
            if (!std.ascii.eqlIgnoreCase(ext, ".zig") and !std.ascii.eqlIgnoreCase(ext, ".rc") and !std.ascii.eqlIgnoreCase(ext, ".manifest")) return;
        },
        .import => if (std.mem.indexOfAny(u8, input, "/\\") == null and std.fs.path.extension(input).len == 0) return,
        .embed => {},
    }
    if (!snapshottedInput(path)) return error.SourceInputOutsideSnapshot;
}

fn firstArgument(tree: Ast, initial: Ast.Node.Index) ?Ast.Node.Index {
    const unwrapped = common.unwrapGrouped(tree, initial);
    const argv = if (tree.nodeTag(unwrapped) == .address_of) common.unwrapGrouped(tree, tree.nodeData(unwrapped).node) else unwrapped;
    var buffer: [2]Ast.Node.Index = undefined;
    const list = tree.fullArrayInit(&buffer, argv) orelse return null;
    return if (list.ast.elements.len != 0) list.ast.elements[0] else null;
}

// Detect a PATH lookup when a standard child launch (`std.process.Child.init/start/run` or
// `tools/process.zig` `run`/`observe*`/`SandboxConnector.start`/`ManagedChild.start`, including
// grouped callees and `process.zig` aliases) has a literal argument list.
// Ordinary string values such as the clean-install module audit remain allowed.
pub fn literalChildImage(tree: Ast, node: Ast.Node.Index) ?Ast.Node.Index {
    return literalChildImageWithAliases(tree, node, null);
}

pub fn literalChildImageWithAliases(
    tree: Ast,
    node: Ast.Node.Index,
    process_aliases: ?*const std.StringHashMapUnmanaged(void),
) ?Ast.Node.Index {
    var call_buffer: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&call_buffer, node) orelse return null;
    if (call.ast.params.len == 0) return null;
    const fn_expr = common.unwrapGrouped(tree, call.ast.fn_expr);
    if (tree.nodeTag(fn_expr) != .field_access) return null;
    const method = tree.nodeData(fn_expr).node_and_token;
    const lhs = common.unwrapGrouped(tree, method[0]);
    const receiver_tok = switch (tree.nodeTag(lhs)) {
        .identifier => tree.nodeMainToken(lhs),
        .field_access => tree.nodeData(lhs).node_and_token[1],
        else => return null,
    };
    var recv_buf: [256]u8 = undefined;
    var op_buf: [256]u8 = undefined;
    var field_buf: [256]u8 = undefined;
    const receiver = common.decodeIdentBuf(&recv_buf, tree.tokenSlice(receiver_tok));
    const operation = common.decodeIdentBuf(&op_buf, tree.tokenSlice(method[1]));
    if (std.mem.eql(u8, receiver, "Child")) {
        if (std.mem.eql(u8, operation, "init"))
            return firstArgument(tree, call.ast.params[0]);
        if (std.mem.eql(u8, operation, "start"))
            return firstArgument(tree, call.ast.params[0]) orelse
                (if (call.ast.params.len >= 2) firstArgument(tree, call.ast.params[1]) else null);
        if (!std.mem.eql(u8, operation, "run")) return null;
        var field_buffer: [2]Ast.Node.Index = undefined;
        const options = tree.fullStructInit(&field_buffer, common.unwrapGrouped(tree, call.ast.params[0])) orelse return null;
        for (options.ast.fields) |field| {
            const value = tree.firstToken(field);
            if (value >= 2 and tree.tokenTag(value - 1) == .equal and
                std.mem.eql(u8, common.decodeIdentBuf(&field_buf, tree.tokenSlice(value - 2)), "argv"))
                return firstArgument(tree, field);
        }
        return null;
    }
    const is_process_receiver = std.mem.eql(u8, receiver, "process") or
        std.mem.eql(u8, receiver, "SandboxConnector") or
        std.mem.eql(u8, receiver, "ManagedChild") or
        (if (process_aliases) |aliases| aliases.contains(receiver) else false);
    if (call.ast.params.len >= 2 and is_process_receiver) {
        if (std.mem.eql(u8, operation, "run") or
            std.mem.eql(u8, operation, "runAppExecutionAlias") or
            std.mem.eql(u8, operation, "runSandboxStart") or
            std.mem.eql(u8, operation, "start") or
            std.mem.startsWith(u8, operation, "observe"))
        {
            return firstArgument(tree, call.ast.params[1]);
        }
    }
    return null;
}

pub fn checkDesktopManifest(alloc: std.mem.Allocator, project: std.fs.Dir, diag: Diag) !void {
    const rc = try project.readFileAlloc(alloc, "src/desktop/app.rc", 64 * 1024);
    defer alloc.free(rc);
    try common.checkUtf8(diag, "src/desktop/app.rc", rc);
    if (std.mem.indexOf(u8, rc, "app.manifest") == null) {
        diag.print("src/desktop/app.rc: DesktopManifestMissing\n", .{});
        return error.DesktopManifestMissing;
    }
    const manifest = try project.readFileAlloc(alloc, "src/desktop/app.manifest", 64 * 1024);
    defer alloc.free(manifest);
    try common.checkUtf8(diag, "src/desktop/app.manifest", manifest);
    if (std.mem.indexOf(u8, manifest, "Microsoft.Windows.Common-Controls") == null or
        std.mem.indexOf(u8, manifest, "PerMonitorV2") == null)
    {
        diag.print("src/desktop/app.manifest: DesktopManifestIncomplete\n", .{});
        return error.DesktopManifestIncomplete;
    }
}

pub fn checkDesktopResourceLink(alloc: std.mem.Allocator, build_source: [:0]const u8, diag: Diag) !void {
    var tree = try Ast.parse(alloc, build_source, .zig);
    defer tree.deinit(alloc);
    if (tree.errors.len != 0) {
        diag.print("build.zig: DesktopResourceNotLinked\n", .{});
        return error.DesktopResourceNotLinked;
    }
    return checkDesktopResourceLinkTree(alloc, tree, diag);
}

pub fn checkDesktopResourceLinkTree(alloc: std.mem.Allocator, tree: Ast, diag: Diag) !void {
    var app_module_span: ?TokenSpan = null;
    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @enumFromInt(index);
        if (tree.nodeTag(node) != .fn_decl) continue;
        const pair = tree.nodeData(node).node_and_node;
        const proto = pair[0];
        const fn_token = tree.nodeMainToken(proto);
        if (fn_token + 1 < tree.tokens.len and std.mem.eql(u8, tree.tokenSlice(fn_token + 1), "createAppModule")) {
            const body = pair[1];
            app_module_span = .{ .first = tree.firstToken(body), .last = tree.lastToken(body) };
            break;
        }
    }
    if (app_module_span) |span| {
        // v13: O(N) scan — collect `addWin32ResourceFile` call spans once, then linearly check string nodes inside them.
        var resource_call_spans: std.ArrayList(TokenSpan) = .empty;
        defer resource_call_spans.deinit(alloc);
        for (0..tree.nodes.len) |index| {
            const node: Ast.Node.Index = @enumFromInt(index);
            if (!ast_analysis.isCallTag(tree.nodeTag(node))) continue;
            const tok = tree.nodeMainToken(node);
            if (tok < span.first or tok > span.last) continue;
            var call_buf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&call_buf, node) orelse continue;
            if (tree.nodeTag(call.ast.fn_expr) != .field_access) continue;
            const method = tree.nodeData(call.ast.fn_expr).node_and_token[1];
            if (!std.mem.eql(u8, tree.tokenSlice(method), "addWin32ResourceFile")) continue;
            try resource_call_spans.append(alloc, .{ .first = tree.firstToken(node), .last = tree.lastToken(node) });
        }
        common.normalizeTokenSpans(&resource_call_spans);
        if (resource_call_spans.items.len != 0) {
            for (0..tree.nodes.len) |index| {
                const sub: Ast.Node.Index = @enumFromInt(index);
                const sub_tag = tree.nodeTag(sub);
                if (sub_tag != .string_literal and sub_tag != .array_cat) continue;
                if (!common.inTokenSpans(resource_call_spans.items, tree.nodeMainToken(sub))) continue;
                if (try common.literalString(alloc, tree, sub)) |text| {
                    defer alloc.free(text);
                    if (std.mem.eql(u8, text, "src/desktop/app.rc")) return;
                }
            }
        }
    }
    diag.print("build.zig: DesktopResourceNotLinked\n", .{});
    return error.DesktopResourceNotLinked;
}

/// Blind-spot guard #1: every independent `src/` module created via `createModule` in `build.zig`
/// (other than the `src/root.zig` re-export facade) must reach `test_step` via `addTest` -> `addRunArtifact`
/// -> `test_step.dependOn` (directly, or as a pure leaf imported into a tested `domain` module).
pub fn checkIndependentModulesTested(alloc: std.mem.Allocator, build_source: [:0]const u8, diag: Diag) !void {
    var tree = try Ast.parse(alloc, build_source, .zig);
    defer tree.deinit(alloc);
    if (tree.errors.len != 0) return error.InvalidZigSource;
    return checkIndependentModulesTestedTree(alloc, tree, diag, null, null);
}

/// v9: Tracks all `build.zig` `addTest` roots, `src/` module roots, same-module relative `.zig`
/// `@import` edges, and files containing `test` blocks so no module or test file can become orphaned.
/// Named-module `addImport` edges are intentionally excluded because Zig 0.15 `b.addTest` only executes
/// tests inside files belonging to the target `root_module`.
pub const TestReachabilityGraph = struct {
    pub const Edge = struct { from: []u8, to: []u8 };

    add_test_roots: std.ArrayList([]u8) = .empty,
    src_module_roots: std.ArrayList([]u8) = .empty,
    test_files: std.ArrayList([]u8) = .empty,
    edges: std.ArrayList(Edge) = .empty,

    pub fn deinit(self: *TestReachabilityGraph, alloc: std.mem.Allocator) void {
        for (self.add_test_roots.items) |p| alloc.free(p);
        self.add_test_roots.deinit(alloc);
        for (self.src_module_roots.items) |p| alloc.free(p);
        self.src_module_roots.deinit(alloc);
        for (self.test_files.items) |p| alloc.free(p);
        self.test_files.deinit(alloc);
        for (self.edges.items) |edge| {
            alloc.free(edge.from);
            alloc.free(edge.to);
        }
        self.edges.deinit(alloc);
    }

    pub fn addTestRoot(self: *TestReachabilityGraph, alloc: std.mem.Allocator, path: []const u8) !void {
        for (self.add_test_roots.items) |existing| {
            if (std.mem.eql(u8, existing, path)) return;
        }
        try self.add_test_roots.append(alloc, try alloc.dupe(u8, path));
    }

    pub fn registerSrcModuleRoot(self: *TestReachabilityGraph, alloc: std.mem.Allocator, path: []const u8) !void {
        for (self.src_module_roots.items) |existing| {
            if (std.mem.eql(u8, existing, path)) return;
        }
        try self.src_module_roots.append(alloc, try alloc.dupe(u8, path));
    }

    pub fn noteTestFile(self: *TestReachabilityGraph, alloc: std.mem.Allocator, path: []const u8) !void {
        for (self.test_files.items) |existing| {
            if (std.mem.eql(u8, existing, path)) return;
        }
        try self.test_files.append(alloc, try alloc.dupe(u8, path));
    }

    /// Only records same-module relative `.zig` import edges (never crosses named-module `addImport` boundaries).
    pub fn addImportEdge(self: *TestReachabilityGraph, alloc: std.mem.Allocator, from: []const u8, directory: []const u8, raw_input: []const u8) !void {
        if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(raw_input), ".zig")) return;
        const resolved = try common.resolveRelativeImport(alloc, directory, raw_input);
        defer alloc.free(resolved);
        try self.addResolvedEdge(alloc, from, resolved);
    }

    fn addResolvedEdge(self: *TestReachabilityGraph, alloc: std.mem.Allocator, from: []const u8, to: []const u8) !void {
        if (std.mem.eql(u8, from, to)) return;
        for (self.edges.items) |edge| {
            if (std.mem.eql(u8, edge.from, from) and std.mem.eql(u8, edge.to, to)) return;
        }
        const from_copy = try alloc.dupe(u8, from);
        errdefer alloc.free(from_copy);
        const to_copy = try alloc.dupe(u8, to);
        errdefer alloc.free(to_copy);
        try self.edges.append(alloc, .{ .from = from_copy, .to = to_copy });
    }

    /// v9: O(V+E) same-module relative-import reachability via `ast_analysis.bfsReachable`.
    /// Also checks that every `src/` module owning any `.zig` file with `test` blocks has a direct `b.addTest`.
    pub fn validate(self: *const TestReachabilityGraph, alloc: std.mem.Allocator, diag: Diag) !void {
        var adj: ast_analysis.StringAdj = .empty;
        defer ast_analysis.deinitStringAdj(alloc, &adj);
        for (self.edges.items) |edge| {
            try ast_analysis.addAdjEdge(alloc, &adj, edge.from, edge.to);
        }

        var test_file_set = std.StringHashMapUnmanaged(void).empty;
        defer test_file_set.deinit(alloc);
        for (self.test_files.items) |f| try test_file_set.put(alloc, f, {});

        var direct_roots = std.StringHashMapUnmanaged(void).empty;
        defer direct_roots.deinit(alloc);
        for (self.add_test_roots.items) |r| try direct_roots.put(alloc, r, {});

        for (self.src_module_roots.items) |mod_root| {
            if (direct_roots.contains(mod_root)) continue;
            var mod_files = try ast_analysis.bfsReachable(alloc, &adj, &.{mod_root});
            defer mod_files.deinit(alloc);
            var it = mod_files.keyIterator();
            while (it.next()) |file| {
                if (test_file_set.contains(file.*)) {
                    diag.print("build.zig: UntestedIndependentModule {s} (owns test file {s} without direct b.addTest)\n", .{ mod_root, file.* });
                    return error.UntestedIndependentModule;
                }
            }
        }

        var seeds: std.ArrayList([]const u8) = .empty;
        defer seeds.deinit(alloc);
        for (self.add_test_roots.items) |r| try seeds.append(alloc, r);
        var reachable = try ast_analysis.bfsReachable(alloc, &adj, seeds.items);
        defer reachable.deinit(alloc);

        for (self.test_files.items) |file| {
            if (!reachable.contains(file)) {
                diag.print("{s}: OrphanedTestFile (not same-module reachable from any build.zig addTest root)\n", .{file});
                return error.OrphanedTestFile;
            }
        }
    }
};

fn stepCallLiteralName(tree: Ast, node: Ast.Node.Index) ?[]const u8 {
    var call_buf: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&call_buf, common.unwrapGrouped(tree, node)) orelse return null;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const pair = tree.nodeData(call.ast.fn_expr).node_and_token;
    if (!std.mem.eql(u8, tree.tokenSlice(pair[1]), "step") or call.ast.params.len == 0) return null;
    const arg0 = common.unwrapGrouped(tree, call.ast.params[0]);
    if (tree.nodeTag(arg0) != .string_literal) return null;
    const raw = tree.tokenSlice(tree.nodeMainToken(arg0));
    return if (raw.len >= 2) raw[1 .. raw.len - 1] else null;
}

pub fn checkIndependentModulesTestedTree(
    alloc: std.mem.Allocator,
    tree: Ast,
    diag: Diag,
    reachability: ?*TestReachabilityGraph,
    graph_alloc: ?std.mem.Allocator,
) !void {
    var module_vars = std.StringHashMapUnmanaged([]const u8).empty;
    defer module_vars.deinit(alloc);
    var all_module_vars = std.StringHashMapUnmanaged([]const u8).empty;
    defer all_module_vars.deinit(alloc);
    // Maps addTest var name -> root_module var name & whether `.filters` restricts execution.
    const TestCompileInfo = struct { mod_var: []const u8, has_filters: bool };
    var test_compile_vars = std.StringHashMapUnmanaged(TestCompileInfo).empty;
    defer test_compile_vars.deinit(alloc);
    // Maps addExecutable var name -> root_module var name (when directly constructed).
    var exe_mod_vars = std.StringHashMapUnmanaged([]const u8).empty;
    defer exe_mod_vars.deinit(alloc);
    // Tracks all executable compile steps and install-artifact steps for non-vacuous CI step verification (v13).
    var exe_compile_vars = std.StringHashMapUnmanaged(void).empty;
    defer exe_compile_vars.deinit(alloc);
    var install_artifact_vars = std.StringHashMapUnmanaged(void).empty;
    defer install_artifact_vars.deinit(alloc);
    // Maps addRunArtifact var name -> compile artifact var name.
    var run_artifact_vars = std.StringHashMapUnmanaged([]const u8).empty;
    defer run_artifact_vars.deinit(alloc);
    // Variable alias links (`const dst = src;` or `const dst = container.src;`) for rename resilience (v13).
    const VarAlias = struct { dst: []const u8, src: []const u8 };
    var var_aliases: std.ArrayList(VarAlias) = .empty;
    defer var_aliases.deinit(alloc);
    // Directed `parent.dependOn(child)` edges for multi-hop reachability.
    var depend_adj: ast_analysis.StringAdj = .empty;
    defer ast_analysis.deinitStringAdj(alloc, &depend_adj);
    // Named `b.step("<name>", ...)` -> variable name (or chained sentinel `__step_<name>__`).
    var step_vars = std.StringHashMapUnmanaged([]const u8).empty;
    defer step_vars.deinit(alloc);
    var chained_steps = std.StringHashMapUnmanaged(void).empty;
    defer chained_steps.deinit(alloc);
    // Track source-check / worker-lifecycle run steps structurally (via root_module source or step name).
    var source_check_run_vars: std.ArrayList([]const u8) = .empty;
    defer source_check_run_vars.deinit(alloc);
    var worker_lifecycle_run_vars: std.ArrayList([]const u8) = .empty;
    defer worker_lifecycle_run_vars.deinit(alloc);
    // Also detect loop-assigned exe vars from manifest.standalone_tools (`is_source_check`, `is_worker_lifecycle`).
    var loop_source_check_exe_var: ?[]const u8 = null;
    var loop_worker_lifecycle_exe_var: ?[]const u8 = null;

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @enumFromInt(index);
        const tag = tree.nodeTag(node);
        if (ast_analysis.isVarDeclTag(tag)) {
            const decl = tree.fullVarDecl(node) orelse continue;
            const init_node = decl.ast.init_node.unwrap() orelse continue;
            const name_tok = decl.ast.mut_token + 1;
            if (name_tok >= tree.tokens.len or tree.tokenTag(name_tok) != .identifier) continue;
            const var_name = tree.tokenSlice(name_tok);
            const unwrapped_init = common.unwrapGrouped(tree, init_node);
            if (tree.nodeTag(unwrapped_init) == .identifier) {
                try var_aliases.append(alloc, .{ .dst = var_name, .src = tree.tokenSlice(tree.nodeMainToken(unwrapped_init)) });
            } else if (tree.nodeTag(unwrapped_init) == .field_access) {
                const fpair = tree.nodeData(unwrapped_init).node_and_token;
                try var_aliases.append(alloc, .{ .dst = var_name, .src = tree.tokenSlice(fpair[1]) });
            }
            const span: TokenSpan = .{ .first = tree.firstToken(init_node), .last = tree.lastToken(init_node) };
            var is_create_module = false;
            var is_add_test = false;
            var is_add_exe = false;
            var is_add_install = false;
            var has_filters = false;
            var is_add_run = false;
            var is_step_call = false;
            var src_path: ?[]const u8 = null;
            var root_mod_var: ?[]const u8 = null;
            var run_arg_var: ?[]const u8 = null;
            var step_literal: ?[]const u8 = null;
            var tok = span.first;
            while (tok <= span.last and tok < tree.tokens.len) : (tok += 1) {
                if (tree.tokenTag(tok) == .identifier) {
                    const s = tree.tokenSlice(tok);
                    if (std.mem.eql(u8, s, "createModule") or std.mem.eql(u8, s, "createAppModule") or std.mem.eql(u8, s, "createToolsModule")) is_create_module = true;
                    if (std.mem.eql(u8, s, "addTest")) is_add_test = true;
                    if (std.mem.eql(u8, s, "addExecutable")) is_add_exe = true;
                    if (std.mem.eql(u8, s, "addInstallArtifact")) is_add_install = true;
                    if (std.mem.eql(u8, s, "filters") and tok + 1 <= span.last and tree.tokenTag(tok + 1) == .equal) {
                        has_filters = true;
                    }
                    if (std.mem.eql(u8, s, "addRunArtifact")) {
                        is_add_run = true;
                        if (tok + 2 <= span.last and tree.tokenTag(tok + 1) == .l_paren and tree.tokenTag(tok + 2) == .identifier) {
                            run_arg_var = tree.tokenSlice(tok + 2);
                        }
                    }
                    if (std.mem.eql(u8, s, "step") and tok + 2 <= span.last and tree.tokenTag(tok + 1) == .l_paren and tree.tokenTag(tok + 2) == .string_literal) {
                        is_step_call = true;
                        step_literal = tree.tokenSlice(tok + 2);
                    }
                    if (std.mem.eql(u8, s, "root_module") and tok + 2 <= span.last and tree.tokenTag(tok + 1) == .equal and tree.tokenTag(tok + 2) == .identifier) {
                        var cursor = tok + 2;
                        while (cursor + 2 <= span.last and tree.tokenTag(cursor + 1) == .period and tree.tokenTag(cursor + 2) == .identifier) {
                            cursor += 2;
                        }
                        root_mod_var = tree.tokenSlice(cursor);
                    }
                } else if (tree.tokenTag(tok) == .string_literal and src_path == null) {
                    const raw = tree.tokenSlice(tok);
                    if (raw.len >= 6 and std.mem.endsWith(u8, raw, ".zig\"")) {
                        src_path = raw[1 .. raw.len - 1];
                    }
                }
            }
            if (is_create_module) {
                if (src_path) |p| {
                    try all_module_vars.put(alloc, var_name, p);
                    if (std.mem.startsWith(u8, p, "src/") and !std.mem.eql(u8, p, "src/root.zig")) {
                        try module_vars.put(alloc, var_name, p);
                    }
                } else if (std.mem.eql(u8, var_name, "app_module")) {
                    try all_module_vars.put(alloc, var_name, "src/main.zig");
                    try module_vars.put(alloc, var_name, "src/main.zig");
                } else if (std.mem.eql(u8, var_name, "tools_module") or std.mem.eql(u8, var_name, "tools_test_module")) {
                    try all_module_vars.put(alloc, var_name, "tools/main.zig");
                }
            }
            if (is_add_test) {
                if (root_mod_var) |mod_var| try test_compile_vars.put(alloc, var_name, .{ .mod_var = mod_var, .has_filters = has_filters });
            }
            if (is_add_exe) {
                try exe_compile_vars.put(alloc, var_name, {});
                if (root_mod_var) |mod_var| try exe_mod_vars.put(alloc, var_name, mod_var);
            }
            if (is_add_install) {
                try install_artifact_vars.put(alloc, var_name, {});
            }
            if (is_add_run) {
                if (run_arg_var) |arg_var| {
                    try run_artifact_vars.put(alloc, var_name, arg_var);
                }
            }
            if (is_step_call) {
                if (step_literal) |lit| {
                    if (lit.len >= 2) try step_vars.put(alloc, lit[1 .. lit.len - 1], var_name);
                }
            }
        } else if (tag == .assign) {
            // Track pointer-deref assignments such as `install.* = b.addInstallArtifact(executable, .{});`.
            const pair = tree.nodeData(node).node_and_node;
            const lhs_span: TokenSpan = .{ .first = tree.firstToken(pair[0]), .last = tree.lastToken(pair[0]) };
            const rhs_span: TokenSpan = .{ .first = tree.firstToken(pair[1]), .last = tree.lastToken(pair[1]) };
            if (lhs_span.first < tree.tokens.len and tree.tokenTag(lhs_span.first) == .identifier) {
                const lhs_name = tree.tokenSlice(lhs_span.first);
                var tok = rhs_span.first;
                while (tok <= rhs_span.last and tok < tree.tokens.len) : (tok += 1) {
                    if (tree.tokenTag(tok) == .identifier and std.mem.eql(u8, tree.tokenSlice(tok), "addInstallArtifact")) {
                        try install_artifact_vars.put(alloc, lhs_name, {});
                        break;
                    }
                }
            }
        } else if (tag == .@"if" or tag == .if_simple) {
            // Detect manifest-loop bindings: `if (is_source_check) { <exe_var> = executable; ... }`
            const full_if = tree.fullIf(node) orelse continue;
            const cond = common.unwrapGrouped(tree, full_if.ast.cond_expr);
            if (tree.nodeTag(cond) != .identifier) continue;
            const cond_name = tree.tokenSlice(tree.nodeMainToken(cond));
            const is_sc = std.mem.eql(u8, cond_name, "is_source_check");
            const is_wl = std.mem.eql(u8, cond_name, "is_worker_lifecycle");
            if (!is_sc and !is_wl) continue;
            const then_span: TokenSpan = .{ .first = tree.firstToken(full_if.ast.then_expr), .last = tree.lastToken(full_if.ast.then_expr) };
            var tok = then_span.first;
            while (tok + 2 <= then_span.last and tok + 2 < tree.tokens.len) : (tok += 1) {
                if (tree.tokenTag(tok) == .identifier and tree.tokenTag(tok + 1) == .equal and
                    tree.tokenTag(tok + 2) == .identifier and std.mem.eql(u8, tree.tokenSlice(tok + 2), "executable"))
                {
                    if (is_sc) loop_source_check_exe_var = tree.tokenSlice(tok);
                    if (is_wl) loop_worker_lifecycle_exe_var = tree.tokenSlice(tok);
                }
            }
        } else if (ast_analysis.isCallTag(tag)) {
            var call_buf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&call_buf, node) orelse continue;
            if (tree.nodeTag(call.ast.fn_expr) != .field_access) continue;
            const pair = tree.nodeData(call.ast.fn_expr).node_and_token;
            const method = tree.tokenSlice(pair[1]);
            const receiver: []const u8 = if (tree.nodeTag(pair[0]) == .identifier)
                tree.tokenSlice(tree.nodeMainToken(pair[0]))
            else if (stepCallLiteralName(tree, pair[0])) |step_name| blk: {
                try chained_steps.put(alloc, step_name, {});
                break :blk if (std.mem.eql(u8, step_name, "test"))
                    "__step_test__"
                else if (std.mem.eql(u8, step_name, "ci"))
                    "__step_ci__"
                else if (std.mem.eql(u8, step_name, "source-check"))
                    "__step_source_check__"
                else if (std.mem.eql(u8, step_name, "test-worker-lifecycle"))
                    "__step_worker_lifecycle__"
                else
                    "";
            } else "";
            if (std.mem.eql(u8, method, "dependOn") and receiver.len != 0 and call.ast.params.len == 1) {
                const span: TokenSpan = .{ .first = tree.firstToken(call.ast.params[0]), .last = tree.lastToken(call.ast.params[0]) };
                var found_step_field = false;
                var tok = span.first;
                while (tok + 2 <= span.last and tok + 2 < tree.tokens.len) : (tok += 1) {
                    if (tree.tokenTag(tok) == .identifier and tree.tokenTag(tok + 1) == .period and
                        tree.tokenTag(tok + 2) == .identifier and std.mem.eql(u8, tree.tokenSlice(tok + 2), "step"))
                    {
                        try ast_analysis.addAdjEdge(alloc, &depend_adj, receiver, tree.tokenSlice(tok));
                        found_step_field = true;
                    } else if (tok + 4 <= span.last and tok + 4 < tree.tokens.len and
                        tree.tokenTag(tok) == .identifier and tree.tokenTag(tok + 1) == .period and
                        tree.tokenTag(tok + 2) == .asterisk and tree.tokenTag(tok + 3) == .period and
                        tree.tokenTag(tok + 4) == .identifier and std.mem.eql(u8, tree.tokenSlice(tok + 4), "step"))
                    {
                        try ast_analysis.addAdjEdge(alloc, &depend_adj, receiver, tree.tokenSlice(tok));
                        found_step_field = true;
                    }
                }
                if (!found_step_field and tree.nodeTag(call.ast.params[0]) == .identifier) {
                    try ast_analysis.addAdjEdge(alloc, &depend_adj, receiver, tree.tokenSlice(tree.nodeMainToken(call.ast.params[0])));
                }
            }
        }
    }

    // v13: Propagate variable aliases (`const a = b;` / `const a = mods.b;`) across module/exe/install/test/run maps.
    {
        var changed = true;
        while (changed) {
            changed = false;
            for (var_aliases.items) |alias| {
                if (all_module_vars.get(alias.src)) |p| {
                    if (!all_module_vars.contains(alias.dst)) {
                        try all_module_vars.put(alloc, alias.dst, p);
                        changed = true;
                    }
                }
                if (module_vars.get(alias.src)) |p| {
                    if (!module_vars.contains(alias.dst)) {
                        try module_vars.put(alloc, alias.dst, p);
                        changed = true;
                    }
                }
                if (exe_mod_vars.get(alias.src)) |m| {
                    if (!exe_mod_vars.contains(alias.dst)) {
                        try exe_mod_vars.put(alloc, alias.dst, m);
                        changed = true;
                    }
                }
                if (exe_compile_vars.contains(alias.src) and !exe_compile_vars.contains(alias.dst)) {
                    try exe_compile_vars.put(alloc, alias.dst, {});
                    changed = true;
                }
                if (install_artifact_vars.contains(alias.src) and !install_artifact_vars.contains(alias.dst)) {
                    try install_artifact_vars.put(alloc, alias.dst, {});
                    changed = true;
                }
                if (test_compile_vars.get(alias.src)) |ti| {
                    if (!test_compile_vars.contains(alias.dst)) {
                        try test_compile_vars.put(alloc, alias.dst, ti);
                        changed = true;
                    }
                }
                if (run_artifact_vars.get(alias.src)) |rv| {
                    if (!run_artifact_vars.contains(alias.dst)) {
                        try run_artifact_vars.put(alloc, alias.dst, rv);
                        changed = true;
                    }
                }
            }
        }
    }

    // Identify source-check and worker-lifecycle run steps structurally (by root_module source or manifest-loop exe binding).
    var run_scan = run_artifact_vars.iterator();
    while (run_scan.next()) |entry| {
        const run_var = entry.key_ptr.*;
        const exe_var = entry.value_ptr.*;
        const exe_root = if (exe_mod_vars.get(exe_var)) |mv| all_module_vars.get(mv) else null;
        if ((exe_root != null and std.mem.eql(u8, exe_root.?, "tools/source_check_tool.zig")) or
            (loop_source_check_exe_var != null and std.mem.eql(u8, exe_var, loop_source_check_exe_var.?)))
        {
            try source_check_run_vars.append(alloc, run_var);
        }
        if ((exe_root != null and std.mem.eql(u8, exe_root.?, "tests/integration/worker_client_lifecycle_test.zig")) or
            (loop_worker_lifecycle_exe_var != null and std.mem.eql(u8, exe_var, loop_worker_lifecycle_exe_var.?)))
        {
            try worker_lifecycle_run_vars.append(alloc, run_var);
        }
    }

    var test_seeds: std.ArrayList([]const u8) = .empty;
    defer test_seeds.deinit(alloc);
    try test_seeds.append(alloc, step_vars.get("test") orelse "test_step");
    if (chained_steps.contains("test")) try test_seeds.append(alloc, "__step_test__");
    var reachable_steps = try ast_analysis.bfsReachable(alloc, &depend_adj, test_seeds.items);
    defer reachable_steps.deinit(alloc);

    // v10: When `b.step("ci", ...)` exists in `build.zig`, verify non-vacuously that `ci` structurally reaches
    // source-check, worker-lifecycle, test-headless (covering all headless tested src modules), ci-tools, and check-standalone-tools.
    var tested_vars = std.StringHashMapUnmanaged(void).empty;
    defer tested_vars.deinit(alloc);
    var run_it = reachable_steps.keyIterator();
    while (run_it.next()) |run_var| {
        const test_var = run_artifact_vars.get(run_var.*) orelse continue;
        const test_info = test_compile_vars.get(test_var) orelse continue;
        if (test_info.has_filters) continue;
        try tested_vars.put(alloc, test_info.mod_var, {});
        if (reachability) |graph| {
            if (all_module_vars.get(test_info.mod_var)) |root_path| {
                try graph.addTestRoot(graph_alloc.?, root_path);
            }
        }
    }

    var tested_paths = std.StringHashMapUnmanaged(void).empty;
    defer tested_paths.deinit(alloc);
    var all_tested_paths = std.StringHashMapUnmanaged(void).empty;
    defer all_tested_paths.deinit(alloc);
    var tested_it = tested_vars.keyIterator();
    while (tested_it.next()) |var_name| {
        if (all_module_vars.get(var_name.*)) |src_path| {
            try all_tested_paths.put(alloc, src_path, {});
        }
        if (module_vars.get(var_name.*)) |src_path| {
            try tested_paths.put(alloc, src_path, {});
        }
    }

    if (step_vars.get("ci") != null or chained_steps.contains("ci")) {
        var ci_seeds: std.ArrayList([]const u8) = .empty;
        defer ci_seeds.deinit(alloc);
        if (step_vars.get("ci")) |cv| try ci_seeds.append(alloc, cv);
        if (chained_steps.contains("ci")) try ci_seeds.append(alloc, "__step_ci__");
        var ci_reachable = try ast_analysis.bfsReachable(alloc, &depend_adj, ci_seeds.items);
        defer ci_reachable.deinit(alloc);

        if (source_check_run_vars.items.len == 0) {
            diag.print("build.zig: CiStepMissingSourceCheck (no source-check run step found)\n", .{});
            return error.UntestedIndependentModule;
        }
        for (source_check_run_vars.items) |sc_var| {
            if (!ci_reachable.contains(sc_var)) {
                diag.print("build.zig: CiStepMissingSourceCheck ({s})\n", .{sc_var});
                return error.UntestedIndependentModule;
            }
        }
        if (worker_lifecycle_run_vars.items.len == 0) {
            diag.print("build.zig: CiStepMissingWorkerLifecycle (no worker-lifecycle run step found)\n", .{});
            return error.UntestedIndependentModule;
        }
        for (worker_lifecycle_run_vars.items) |wl_var| {
            if (!ci_reachable.contains(wl_var)) {
                diag.print("build.zig: CiStepMissingWorkerLifecycle ({s})\n", .{wl_var});
                return error.UntestedIndependentModule;
            }
        }
        const th_var = step_vars.get("test-headless") orelse {
            diag.print("build.zig: CiStepMissingTestHeadless (step not defined)\n", .{});
            return error.UntestedIndependentModule;
        };
        if (!ci_reachable.contains(th_var)) {
            diag.print("build.zig: CiStepMissingTestHeadless ({s})\n", .{th_var});
            return error.UntestedIndependentModule;
        }
        const cst_var = step_vars.get("check-standalone-tools") orelse {
            diag.print("build.zig: CiStepMissingStandaloneTools (step not defined)\n", .{});
            return error.UntestedIndependentModule;
        };
        if (!ci_reachable.contains(cst_var)) {
            diag.print("build.zig: CiStepMissingStandaloneTools ({s})\n", .{cst_var});
            return error.UntestedIndependentModule;
        }
        const cit_var = step_vars.get("ci-tools") orelse {
            diag.print("build.zig: CiStepMissingCiTools (step not defined)\n", .{});
            return error.UntestedIndependentModule;
        };
        if (!ci_reachable.contains(cit_var)) {
            diag.print("build.zig: CiStepMissingCiTools ({s})\n", .{cit_var});
            return error.UntestedIndependentModule;
        }
        const tt_var = step_vars.get("test-tools") orelse {
            diag.print("build.zig: CiStepMissingTestTools (step not defined)\n", .{});
            return error.UntestedIndependentModule;
        };
        if (!ci_reachable.contains(tt_var)) {
            diag.print("build.zig: CiStepMissingTestTools ({s})\n", .{tt_var});
            return error.UntestedIndependentModule;
        }

        // v13: Verify `check-standalone-tools` and `ci-tools` are non-vacuous (reach at least one executable/install step).
        {
            var cst_reachable = try ast_analysis.bfsReachable(alloc, &depend_adj, &.{cst_var});
            defer cst_reachable.deinit(alloc);
            var cst_has_target = false;
            var cst_it = cst_reachable.keyIterator();
            while (cst_it.next()) |k| {
                if (exe_compile_vars.contains(k.*) or install_artifact_vars.contains(k.*)) {
                    cst_has_target = true;
                    break;
                }
            }
            if (!cst_has_target) {
                diag.print("build.zig: StandaloneToolsStepVacuous ({s})\n", .{cst_var});
                return error.UntestedIndependentModule;
            }

            var cit_reachable = try ast_analysis.bfsReachable(alloc, &depend_adj, &.{cit_var});
            defer cit_reachable.deinit(alloc);
            var cit_has_target = false;
            var cit_it = cit_reachable.keyIterator();
            while (cit_it.next()) |k| {
                if (install_artifact_vars.contains(k.*) or exe_compile_vars.contains(k.*)) {
                    cit_has_target = true;
                    break;
                }
            }
            if (!cit_has_target) {
                diag.print("build.zig: CiToolsStepVacuous ({s})\n", .{cit_var});
                return error.UntestedIndependentModule;
            }
        }

        // v12: Verify `test-tools` is non-vacuous (reaches at least one unfiltered test module).
        var tt_reachable = try ast_analysis.bfsReachable(alloc, &depend_adj, &.{tt_var});
        defer tt_reachable.deinit(alloc);
        var tt_count: usize = 0;
        var tt_it = tt_reachable.keyIterator();
        while (tt_it.next()) |run_var| {
            const test_var = run_artifact_vars.get(run_var.*) orelse continue;
            const test_info = test_compile_vars.get(test_var) orelse continue;
            if (!test_info.has_filters and all_module_vars.contains(test_info.mod_var)) tt_count += 1;
        }
        if (tt_count == 0) {
            diag.print("build.zig: TestToolsReachesNoModules ({s})\n", .{tt_var});
            return error.UntestedIndependentModule;
        }

        // v12: Verify `test-headless` reaches every headless tested module across `all_module_vars`
        // (including `tools/` and `tests/integration/` unit suites, not only `src/`).
        var headless_reachable = try ast_analysis.bfsReachable(alloc, &depend_adj, &.{th_var});
        defer headless_reachable.deinit(alloc);
        var headless_tested_paths = std.StringHashMapUnmanaged(void).empty;
        defer headless_tested_paths.deinit(alloc);
        var h_it = headless_reachable.keyIterator();
        while (h_it.next()) |run_var| {
            const test_var = run_artifact_vars.get(run_var.*) orelse continue;
            const test_info = test_compile_vars.get(test_var) orelse continue;
            if (test_info.has_filters) continue;
            if (all_module_vars.get(test_info.mod_var)) |src_path| {
                try headless_tested_paths.put(alloc, src_path, {});
            }
        }
        if (headless_tested_paths.count() == 0) {
            diag.print("build.zig: TestHeadlessReachesNoModules\n", .{});
            return error.UntestedIndependentModule;
        }
        var tp_it = all_tested_paths.keyIterator();
        while (tp_it.next()) |src_path| {
            if (std.mem.eql(u8, src_path.*, "src/desktop/ui_tests.zig")) continue;
            if (!headless_tested_paths.contains(src_path.*)) {
                diag.print("build.zig: TestHeadlessMissingModule ({s})\n", .{src_path.*});
                return error.UntestedIndependentModule;
            }
        }

        // v12: Verify non-headless `src/` UI tests (`src/desktop/ui_tests.zig`) are at least compile-checked by `ci`.
        var ui_compile_it = test_compile_vars.iterator();
        while (ui_compile_it.next()) |entry| {
            const test_var = entry.key_ptr.*;
            const mod_path = all_module_vars.get(entry.value_ptr.mod_var) orelse continue;
            if (!std.mem.eql(u8, mod_path, "src/desktop/ui_tests.zig")) continue;
            if (!ci_reachable.contains(test_var)) {
                diag.print("build.zig: CiStepMissingUiTestCompile ({s})\n", .{test_var});
                return error.UntestedIndependentModule;
            }
        }
    }

    var it = module_vars.iterator();
    while (it.next()) |entry| {
        const src_path = entry.value_ptr.*;
        if (tested_paths.contains(src_path)) continue;
        if (std.mem.eql(u8, src_path, "src/main.zig") and
            tested_paths.contains("src/desktop/main.zig") and
            tested_paths.contains("src/worker/main.zig")) continue;
        if (reachability) |graph| {
            // Defer testless leaf check to `reachability.validate()`, which rejects any module whose owned files contain a `test` block.
            try graph.registerSrcModuleRoot(graph_alloc.?, src_path);
            continue;
        }
        diag.print("build.zig: UntestedIndependentModule {s} ({s})\n", .{ entry.key_ptr.*, src_path });
        return error.UntestedIndependentModule;
    }
}
