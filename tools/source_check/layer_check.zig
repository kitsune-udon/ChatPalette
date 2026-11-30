//! Layer boundary rules, Desktop/Worker/Storage DAG guards, `src/win32/` leaf boundary,
//! principle-based pure-layer `std` escape ban, internal storage encapsulation, Worker RAII,
//! test-support confinement, and zero-`@cImport` enforcement (v9).
const std = @import("std");
const common = @import("common.zig");
const ast_analysis = @import("ast_analysis.zig");
const Ast = common.Ast;
const Diag = common.Diag;

pub fn isNonHostDesktopModule(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "src/desktop/") and
        !std.mem.eql(u8, path, "src/desktop/main.zig") and
        !std.mem.eql(u8, path, "src/desktop/win.zig") and
        !std.mem.eql(u8, path, "src/desktop/win_abi.zig") and
        !std.mem.eql(u8, path, "src/desktop/window_shell.zig");
}

pub fn isDesktopTestFile(path: []const u8) bool {
    return std.mem.eql(u8, path, "src/desktop/app_tests.zig") or
        std.mem.eql(u8, path, "src/desktop/palette_tests.zig") or
        std.mem.eql(u8, path, "src/desktop/management_tests.zig") or
        std.mem.eql(u8, path, "src/desktop/screen_ui_tests.zig") or
        std.mem.eql(u8, path, "src/desktop/core_tests.zig") or
        std.mem.eql(u8, path, "src/desktop/ui_tests.zig") or
        std.mem.eql(u8, path, "src/desktop/test_support.zig") or
        std.mem.eql(u8, path, "src/desktop/worker_client_test_support.zig");
}

/// v7/v8: All top-level `src/*.zig` files except `src/main.zig` and `src/root.zig` are pure by default.
pub fn isRootPureFile(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, "src/") or !std.mem.endsWith(u8, path, ".zig")) return false;
    if (std.mem.indexOfScalar(u8, path["src/".len..], '/') != null) return false;
    return !std.mem.eql(u8, path, "src/main.zig") and !std.mem.eql(u8, path, "src/root.zig");
}

/// v8: Only preserved `tests/integration/clean_install_scenario.zig` may use `@cImport` anywhere in the repo.
pub fn isAllowedIntegrationCImport(path: []const u8) bool {
    return std.mem.eql(u8, path, "tests/integration/clean_install_scenario.zig");
}

pub const ModuleKind = struct {
    build_graph: bool,
    desktop: bool,
    storage: bool,
    domain: bool,
    worker: bool,
    ipc: bool,
    win32: bool,
    root_pure: bool,
    tools: bool,
    integration: bool,
    src_module: bool,
    win_module: bool,
    check_ui_screen: bool,
    check_desktop_test_guard: bool,
    track_tests: bool,

    pub fn fromPath(path: []const u8, mode: Ast.Mode) ModuleKind {
        const desktop = std.mem.startsWith(u8, path, "src/desktop/");
        const storage = std.mem.startsWith(u8, path, "src/storage/");
        const domain = std.mem.startsWith(u8, path, "src/domain/");
        const worker = std.mem.startsWith(u8, path, "src/worker/");
        const ipc = std.mem.startsWith(u8, path, "src/ipc/");
        const win32 = std.mem.startsWith(u8, path, "src/win32/");
        const root_pure = isRootPureFile(path);
        const tools = std.mem.startsWith(u8, path, "tools/");
        const integration = std.mem.startsWith(u8, path, "tests/integration/");
        const src_module = std.mem.startsWith(u8, path, "src/");
        const win_module = std.mem.eql(u8, path, "src/desktop/win.zig");
        const check_ui_screen = isNonHostDesktopModule(path);
        return .{
            .build_graph = std.fs.path.dirname(path) == null,
            .desktop = desktop,
            .storage = storage,
            .domain = domain,
            .worker = worker,
            .ipc = ipc,
            .win32 = win32,
            .root_pure = root_pure,
            .tools = tools,
            .integration = integration,
            .src_module = src_module,
            .win_module = win_module,
            .check_ui_screen = check_ui_screen,
            .check_desktop_test_guard = src_module and !std.mem.eql(u8, path, "src/desktop/test_mode.zig") and mode == .zig,
            .track_tests = (check_ui_screen or desktop or storage or domain or worker or ipc or win32 or root_pure or win_module) and mode == .zig,
        };
    }
};

pub const Layer = enum { domain, desktop, storage, worker, ipc, win32, root };

const LayerPolicy = struct {
    layer: Layer,
    forbid_desktop: bool = false,
    forbid_worker: bool = false,
    forbid_storage: bool = false,
    forbid_ipc: bool = false,
    forbid_win32: bool = false,
    forbid_entrypoint: bool = true,
    require_self_prefix: ?[]const u8 = null,
    err: anyerror = error.LayerBoundaryViolation,

    fn matchesKind(self: LayerPolicy, kind: ModuleKind) bool {
        return switch (self.layer) {
            .domain => kind.domain,
            .desktop => kind.desktop,
            .storage => kind.storage,
            .worker => kind.worker,
            .ipc => kind.ipc,
            .win32 => kind.win32,
            .root => kind.root_pure,
        };
    }
};

const layer_policies = [_]LayerPolicy{
    .{
        .layer = .domain,
        .forbid_desktop = true,
        .forbid_worker = true,
        .forbid_storage = true,
        .forbid_ipc = true,
        .forbid_win32 = true,
        .require_self_prefix = "src/domain/",
        .err = error.DomainLayerViolation,
    },
    .{ .layer = .desktop, .forbid_worker = true },
    .{ .layer = .storage, .forbid_desktop = true, .forbid_worker = true, .forbid_ipc = true, .forbid_win32 = true },
    .{ .layer = .worker, .forbid_desktop = true, .forbid_storage = true },
    .{ .layer = .ipc, .forbid_desktop = true, .forbid_worker = true, .forbid_storage = true },
    .{
        .layer = .win32,
        .forbid_desktop = true,
        .forbid_worker = true,
        .forbid_storage = true,
        .forbid_ipc = true,
        .require_self_prefix = "src/win32/",
    },
};

pub fn desktopDagLevel(path: []const u8) ?i8 {
    if (!std.mem.startsWith(u8, path, "src/desktop/") or !std.mem.endsWith(u8, path, ".zig")) return null;
    if (std.mem.eql(u8, path, "src/desktop/app_state.zig")) return 0;
    if (std.mem.eql(u8, path, "src/desktop/app_settings.zig")) return 1;
    if (std.mem.eql(u8, path, "src/desktop/app_input.zig") or std.mem.eql(u8, path, "src/desktop/app_reactions.zig")) return 2;
    if (std.mem.eql(u8, path, "src/desktop/app_jobs_core.zig")) return 3;
    if (std.mem.eql(u8, path, "src/desktop/app_jobs_channel.zig") or
        std.mem.eql(u8, path, "src/desktop/app_jobs_input.zig") or
        std.mem.eql(u8, path, "src/desktop/app_jobs_reaction.zig")) return 4;
    if (std.mem.eql(u8, path, "src/desktop/app_jobs.zig")) return 5;
    if (std.mem.eql(u8, path, "src/desktop/main.zig")) return 6;
    if (std.mem.eql(u8, path, "src/desktop/app_tests.zig") or
        std.mem.eql(u8, path, "src/desktop/core_tests.zig") or
        std.mem.eql(u8, path, "src/desktop/ui_tests.zig")) return 7;
    return -1; // Leaf desktop module: must never import level >= 0 and must remain acyclic.
}

pub fn workerDagLevel(path: []const u8) ?i8 {
    if (!std.mem.startsWith(u8, path, "src/worker/") or !std.mem.endsWith(u8, path, ".zig")) return null;
    if (std.mem.eql(u8, path, "src/worker/windows.zig")) return 0;
    if (std.mem.eql(u8, path, "src/worker/uia_document.zig")) return 1;
    if (std.mem.eql(u8, path, "src/worker/uia_address.zig") or
        std.mem.eql(u8, path, "src/worker/uia_input.zig")) return 2;
    if (std.mem.eql(u8, path, "src/worker/uia.zig")) return 3;
    if (std.mem.eql(u8, path, "src/worker/metadata.zig") or
        std.mem.eql(u8, path, "src/worker/pages.zig") or
        std.mem.eql(u8, path, "src/worker/reactions.zig") or
        std.mem.eql(u8, path, "src/worker/session.zig") or
        std.mem.eql(u8, path, "src/worker/uia_test_provider.zig")) return 4;
    if (std.mem.eql(u8, path, "src/worker/input_ops.zig") or
        std.mem.eql(u8, path, "src/worker/reaction_ops.zig")) return 5;
    if (std.mem.eql(u8, path, "src/worker/main.zig")) return 6;
    if (std.mem.eql(u8, path, "src/worker/worker_test.zig") or
        std.mem.eql(u8, path, "src/worker/windows_test.zig")) return 7;
    return -1; // Pure leaf worker module (e.g. win_abi.zig, keyboard.zig, wait_budget.zig, fixed_lru.zig).
}

pub fn storageDagLevel(path: []const u8) ?i8 {
    if (!std.mem.startsWith(u8, path, "src/storage/") or !std.mem.endsWith(u8, path, ".zig")) return null;
    if (std.mem.eql(u8, path, "src/storage/sqlite.zig") or
        std.mem.eql(u8, path, "src/storage/chunked_scope.zig")) return 0;
    if (std.mem.eql(u8, path, "src/storage/validator.zig") or
        std.mem.eql(u8, path, "src/storage/snapshot.zig") or
        std.mem.eql(u8, path, "src/storage/registration.zig")) return 1;
    if (std.mem.eql(u8, path, "src/storage/exchange.zig")) return 2;
    if (std.mem.eql(u8, path, "src/storage/library.zig") or
        std.mem.eql(u8, path, "src/storage/delta.zig") or
        std.mem.eql(u8, path, "src/storage/sync.zig")) return 3;
    if (std.mem.eql(u8, path, "src/storage/store.zig")) return 4;
    if (std.mem.eql(u8, path, "src/storage/store_tests.zig")) return 5;
    return -1; // Leaf storage module (queries.zig, recovery.zig, types.zig, ops.zig).
}

pub fn ImportDagGraph(comptime levelFn: fn ([]const u8) ?i8, comptime dag_err: anyerror, comptime label: []const u8) type {
    return struct {
        const Self = @This();
        pub const Edge = struct { from: []u8, to: []u8 };

        edges: std.ArrayList(Edge) = .empty,

        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            for (self.edges.items) |edge| {
                alloc.free(edge.from);
                alloc.free(edge.to);
            }
            self.edges.deinit(alloc);
        }

        pub fn addEdge(self: *Self, alloc: std.mem.Allocator, from: []const u8, to: []const u8) !void {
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

        pub fn validate(self: *const Self, alloc: std.mem.Allocator, diag: Diag) !void {
            var nodes: std.ArrayList([]const u8) = .empty;
            defer nodes.deinit(alloc);
            var node_index = std.StringHashMapUnmanaged(usize).empty;
            defer node_index.deinit(alloc);
            for (self.edges.items) |edge| {
                for ([_][]const u8{ edge.from, edge.to }) |name| {
                    const entry = try node_index.getOrPut(alloc, name);
                    if (!entry.found_existing) {
                        entry.value_ptr.* = nodes.items.len;
                        try nodes.append(alloc, name);
                    }
                }
            }
            const n = nodes.items.len;
            if (n == 0) return;

            var adj = try alloc.alloc(std.ArrayList(usize), n);
            defer {
                for (adj) |*list| list.deinit(alloc);
                alloc.free(adj);
            }
            for (adj) |*list| list.* = .empty;
            for (self.edges.items) |edge| {
                const u = node_index.get(edge.from).?;
                const v = node_index.get(edge.to).?;
                try adj[u].append(alloc, v);
            }

            // 1. Cycle detection via 3-color DFS.
            const Color = enum { white, gray, black };
            const color = try alloc.alloc(Color, n);
            defer alloc.free(color);
            @memset(color, .white);
            const Frame = struct { node: usize, next_edge: usize };
            var stack: std.ArrayList(Frame) = .empty;
            defer stack.deinit(alloc);
            for (0..n) |start| {
                if (color[start] != .white) continue;
                color[start] = .gray;
                try stack.append(alloc, .{ .node = start, .next_edge = 0 });
                while (stack.items.len != 0) {
                    const top = &stack.items[stack.items.len - 1];
                    if (top.next_edge < adj[top.node].items.len) {
                        const next = adj[top.node].items[top.next_edge];
                        top.next_edge += 1;
                        if (color[next] == .gray) {
                            diag.print("{s}: cycle detected between {s} and {s}\n", .{ label, nodes.items[top.node], nodes.items[next] });
                            return dag_err;
                        }
                        if (color[next] == .white) {
                            color[next] = .gray;
                            try stack.append(alloc, .{ .node = next, .next_edge = 0 });
                        }
                    } else {
                        color[top.node] = .black;
                        _ = stack.pop();
                    }
                }
            }

            // 2. Transitive level closure: no node at level L may transitively reach level >= L (for L >= 0) or >= 0 (for leaf L == -1).
            const visited = try alloc.alloc(bool, n);
            defer alloc.free(visited);
            var queue: std.ArrayList(usize) = .empty;
            defer queue.deinit(alloc);
            for (0..n) |start| {
                const src_level = levelFn(nodes.items[start]) orelse continue;
                @memset(visited, false);
                queue.clearRetainingCapacity();
                visited[start] = true;
                try queue.append(alloc, start);
                var head: usize = 0;
                while (head < queue.items.len) : (head += 1) {
                    const u = queue.items[head];
                    for (adj[u].items) |v| {
                        if (visited[v]) continue;
                        visited[v] = true;
                        const dst_level = levelFn(nodes.items[v]) orelse -1;
                        const forbidden = if (src_level < 0) dst_level >= 0 else dst_level >= src_level;
                        if (forbidden) {
                            diag.print("{s}: transitive edge {s} (level {d}) -> {s} (level {d})\n", .{
                                label, nodes.items[start], src_level, nodes.items[v], dst_level,
                            });
                            return dag_err;
                        }
                        try queue.append(alloc, v);
                    }
                }
            }
        }
    };
}

pub const DesktopImportGraph = ImportDagGraph(desktopDagLevel, error.DesktopDagViolation, "DesktopDagViolation");
pub const WorkerImportGraph = ImportDagGraph(workerDagLevel, error.WorkerDagViolation, "WorkerDagViolation");
pub const StorageImportGraph = ImportDagGraph(storageDagLevel, error.StorageDagViolation, "StorageDagViolation");

fn isInternalStorageFile(resolved: []const u8) bool {
    return std.mem.startsWith(u8, resolved, "src/storage/") and !std.mem.eql(u8, resolved, "src/storage/store.zig");
}

/// v13: Default-deny whitelist of pure `std` members allowed in `src/domain/` and root pure files.
/// (`std.crypto` removed; `std.testing` restricted strictly to `in_test == true` with strict member allowlist.)
fn isAllowedPureStdMember(name: []const u8) bool {
    inline for (.{
        "ArrayList",
        "ArrayListUnmanaged",
        "AutoHashMap",
        "AutoHashMapUnmanaged",
        "BoundedArray",
        "BufMap",
        "BufSet",
        "DynamicBitSet",
        "DynamicBitSetUnmanaged",
        "EnumArray",
        "EnumMap",
        "EnumSet",
        "HashMapUnmanaged",
        "Io",
        "MultiArrayList",
        "PriorityQueue",
        "SegmentedList",
        "StaticBitSet",
        "StringHashMap",
        "StringHashMapUnmanaged",
        "Uri",
        "ascii",
        "comptimePrint",
        "debug",
        "enums",
        "fmt",
        "hash",
        "hash_map",
        "heap",
        "json",
        "math",
        "mem",
        "meta",
        "simd",
        "sort",
        "testing",
        "unicode",
    }) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}

fn isImportNamed(alloc: std.mem.Allocator, tree: Ast, initial: Ast.Node.Index, target: []const u8) !bool {
    const node = common.unwrapGrouped(tree, initial);
    const tok = tree.nodeMainToken(node);
    if (tree.tokenTag(tok) != .builtin or !std.mem.eql(u8, tree.tokenSlice(tok), "@import")) return false;
    var buf: [2]Ast.Node.Index = undefined;
    const args = tree.builtinCallParams(&buf, node) orelse return false;
    if (args.len != 1) return false;
    const name = (try common.literalString(alloc, tree, args[0])) orelse return false;
    defer alloc.free(name);
    return std.mem.eql(u8, name, target);
}

fn isImportResolvedTo(alloc: std.mem.Allocator, tree: Ast, initial: Ast.Node.Index, directory: []const u8, target_resolved: []const u8) !bool {
    const node = common.unwrapGrouped(tree, initial);
    const tok = tree.nodeMainToken(node);
    if (tree.tokenTag(tok) != .builtin or !std.mem.eql(u8, tree.tokenSlice(tok), "@import")) return false;
    var buf: [2]Ast.Node.Index = undefined;
    const args = tree.builtinCallParams(&buf, node) orelse return false;
    if (args.len != 1) return false;
    const raw = (try common.literalString(alloc, tree, args[0])) orelse return false;
    defer alloc.free(raw);
    const resolved = try common.resolveRelativeImport(alloc, directory, raw);
    defer alloc.free(resolved);
    return std.mem.eql(u8, resolved, target_resolved);
}

fn isStdImportNode(alloc: std.mem.Allocator, tree: Ast, initial: Ast.Node.Index) !bool {
    return isImportNamed(alloc, tree, initial, "std");
}

pub const PartialStdKind = enum { heap, debug, testing, io_ns };

pub const PureStdAliases = struct {
    std_names: std.StringHashMapUnmanaged(void) = .empty,
    partial: std.StringHashMapUnmanaged(PartialStdKind) = .empty,

    pub fn deinit(self: *PureStdAliases, alloc: std.mem.Allocator) void {
        ast_analysis.deinitOwnedSet(alloc, &self.std_names);
        ast_analysis.deinitOwnedMap(PartialStdKind, alloc, &self.partial);
    }
};

const ModuleMatchCtx = struct {
    target: []const u8,
    directory: ?[]const u8,
};

fn matchModuleImport(alloc: std.mem.Allocator, tree: Ast, init_node: Ast.Node.Index, raw_ctx: ?*const anyopaque) anyerror!bool {
    const ctx: *const ModuleMatchCtx = @ptrCast(@alignCast(raw_ctx.?));
    if (ctx.directory) |dir| return isImportResolvedTo(alloc, tree, init_node, dir, ctx.target);
    return isImportNamed(alloc, tree, init_node, ctx.target);
}

pub fn collectModuleAliases(
    alloc: std.mem.Allocator,
    tree: Ast,
    ast_index: *const ast_analysis.AstIndex,
    target: []const u8,
    directory: ?[]const u8,
    seed: ?[]const u8,
) !std.StringHashMapUnmanaged(void) {
    const ctx: ModuleMatchCtx = .{ .target = target, .directory = directory };
    return ast_analysis.collectAliasesFromVarDecls(alloc, tree, ast_index.var_decls, &.{}, seed, &ctx, matchModuleImport, null);
}

pub fn deinitOwnedSet(alloc: std.mem.Allocator, map: *std.StringHashMapUnmanaged(void)) void {
    ast_analysis.deinitOwnedSet(alloc, map);
}

fn partialKindForField(field: []const u8) ?PartialStdKind {
    if (std.mem.eql(u8, field, "heap")) return .heap;
    if (std.mem.eql(u8, field, "debug")) return .debug;
    if (std.mem.eql(u8, field, "testing")) return .testing;
    if (std.mem.eql(u8, field, "Io")) return .io_ns;
    return null;
}

pub fn collectStdAliases(alloc: std.mem.Allocator, tree: Ast, ast_index: *const ast_analysis.AstIndex) !PureStdAliases {
    var result: PureStdAliases = .{};
    errdefer result.deinit(alloc);
    result.std_names = try collectModuleAliases(alloc, tree, ast_index, "std", null, "std");

    var links: std.ArrayList(ast_analysis.AliasLink) = .empty;
    defer ast_analysis.deinitAliasLinks(alloc, &links);
    for (ast_index.var_decls) |entry| {
        const decl = tree.fullVarDecl(entry.node) orelse continue;
        const init_raw = decl.ast.init_node.unwrap() orelse continue;
        const name_tok = decl.ast.mut_token + 1;
        if (name_tok >= tree.tokens.len or tree.tokenTag(name_tok) != .identifier) continue;
        var name_buf: [256]u8 = undefined;
        const var_name = common.decodeIdentBuf(&name_buf, tree.tokenSlice(name_tok));
        const init_node = common.unwrapGrouped(tree, init_raw);
        if (tree.nodeTag(init_node) == .field_access) {
            const pair = tree.nodeData(init_node).node_and_token;
            var field_buf: [256]u8 = undefined;
            const field = common.decodeIdentBuf(&field_buf, tree.tokenSlice(pair[1]));
            const base = common.unwrapGrouped(tree, pair[0]);
            var base_buf: [256]u8 = undefined;
            const base_is_std = (try isStdImportNode(alloc, tree, base)) or
                (tree.nodeTag(base) == .identifier and result.std_names.contains(common.decodeIdentBuf(&base_buf, tree.tokenSlice(tree.nodeMainToken(base)))));
            if (base_is_std) {
                if (partialKindForField(field)) |k| try ast_analysis.putOwnedValue(PartialStdKind, alloc, &result.partial, var_name, k);
            }
        } else if (tree.nodeTag(init_node) == .identifier) {
            var src_buf: [256]u8 = undefined;
            const src_name = common.decodeIdentBuf(&src_buf, tree.tokenSlice(tree.nodeMainToken(init_node)));
            try ast_analysis.appendAliasLink(alloc, &links, var_name, src_name);
        }
    }
    try ast_analysis.propagateValueMap(PartialStdKind, alloc, &result.partial, links.items);
    return result;
}

/// v10: Only the 3 dedicated Win32 ABI files may declare `extern` bindings or ABI structs inside `src/`.
pub fn isAllowedSrcExternFile(path: []const u8) bool {
    return std.mem.eql(u8, path, "src/win32/core.zig") or
        std.mem.eql(u8, path, "src/desktop/win_abi.zig") or
        std.mem.eql(u8, path, "src/worker/win_abi.zig");
}

fn isPartialStdName(ctx: ?*const anyopaque, name: []const u8) bool {
    const partial: *const std.StringHashMapUnmanaged(PartialStdKind) = @ptrCast(@alignCast(ctx.?));
    return partial.contains(name);
}

fn isRestrictedStdMemberAlias(field: []const u8) bool {
    return partialKindForField(field) != null;
}

/// v13: Delegates to `ast_analysis.checkModuleEscapes` reusing `AstIndex`.
pub fn checkPureStdEscapes(
    alloc: std.mem.Allocator,
    tree: Ast,
    ast_index: *const ast_analysis.AstIndex,
    path: []const u8,
    std_aliases: *const PureStdAliases,
    violation_err: anyerror,
    diag: Diag,
) !void {
    return ast_analysis.checkModuleEscapes(alloc, tree, path, .{
        .target = "std",
        .primary_names = &std_aliases.std_names,
        .is_secondary_name = isPartialStdName,
        .secondary_ctx = &std_aliases.partial,
        .is_restricted_member_alias = isRestrictedStdMemberAlias,
        .ast_index = ast_index,
        .violation_err = violation_err,
    }, diag);
}

fn isAllowedPureHeapMember(name: []const u8) bool {
    inline for (.{
        "ArenaAllocator",
        "FixedBufferAllocator",
        "StackFallbackAllocator",
        "stackFallback",
        "MemoryPool",
        "MemoryPoolAligned",
        "MemoryPoolExtra",
        "ThreadSafeAllocator",
        "BufAllocator",
    }) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}

fn isAllowedPureDebugMember(name: []const u8) bool {
    return std.mem.eql(u8, name, "assert") or std.mem.eql(u8, name, "panic");
}

fn isAllowedPureIoMember(name: []const u8) bool {
    inline for (.{ "Writer", "Reader", "Limit", "FixedBufferStream" }) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}

fn isAllowedPureTestingMember(name: []const u8) bool {
    inline for (.{
        "allocator",
        "failing_allocator",
        "FailingAllocator",
        "checkAllAllocationFailures",
        "expect",
        "expectEqual",
        "expectEqualSlices",
        "expectEqualStrings",
        "expectEqualDeep",
        "expectError",
        "expectFmt",
        "expectApproxEqAbs",
        "expectApproxEqRel",
        "refAllDecls",
        "refAllDeclsRecursive",
    }) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}

pub fn checkPureStdAccess(
    alloc: std.mem.Allocator,
    tree: Ast,
    path: []const u8,
    node: Ast.Node.Index,
    std_aliases: *const PureStdAliases,
    in_test: bool,
    violation_err: anyerror,
    diag: Diag,
) !void {
    const pair = tree.nodeData(node).node_and_token;
    const method = pair[1];
    var name_buf: [256]u8 = undefined;
    const name = common.decodeIdentBuf(&name_buf, tree.tokenSlice(method));
    const lhs = common.unwrapGrouped(tree, pair[0]);
    const lhs_tag = tree.nodeTag(lhs);
    const lhs_is_inline_std = try isStdImportNode(alloc, tree, lhs);

    var lhs_buf: [256]u8 = undefined;
    const lhs_name = common.extractReceiver(&lhs_buf, tree, lhs);
    const partial_kind: ?PartialStdKind = if (lhs_tag == .identifier) std_aliases.partial.get(lhs_name) else null;

    // 1. Direct `std.<member>` or `@import("std").<member>`: default-deny allowlist; `std.testing` restricted to `in_test`.
    if (lhs_is_inline_std or (lhs_tag == .identifier and std_aliases.std_names.contains(lhs_name))) {
        if (!isAllowedPureStdMember(name) or (!in_test and std.mem.eql(u8, name, "testing"))) {
            common.reportAt(diag, tree, path, method, @errorName(violation_err));
            return violation_err;
        }
    }

    // 2. v13: Strict allowlists for `std` sub-namespaces (`heap`, `debug`, `Io`, `testing`).
    var lhs_std_subns: ?PartialStdKind = partial_kind;
    if (lhs_std_subns == null and lhs_tag == .field_access) {
        const lhs_pair = tree.nodeData(lhs).node_and_token;
        const lhs_base = common.unwrapGrouped(tree, lhs_pair[0]);
        var base_buf: [256]u8 = undefined;
        const base_is_std = (try isStdImportNode(alloc, tree, lhs_base)) or
            (tree.nodeTag(lhs_base) == .identifier and std_aliases.std_names.contains(common.decodeIdentBuf(&base_buf, tree.tokenSlice(tree.nodeMainToken(lhs_base)))));
        if (base_is_std) {
            lhs_std_subns = partialKindForField(lhs_name);
        }
    }
    const is_heap_ns = lhs_std_subns == .heap;
    const is_debug_ns = lhs_std_subns == .debug;
    const is_io_ns = lhs_std_subns == .io_ns;
    const is_testing_ns = lhs_std_subns == .testing;
    if ((is_heap_ns and !isAllowedPureHeapMember(name)) or
        (is_debug_ns and !isAllowedPureDebugMember(name)) or
        (is_io_ns and !isAllowedPureIoMember(name)) or
        (is_testing_ns and (!in_test or !isAllowedPureTestingMember(name))))
    {
        common.reportAt(diag, tree, path, method, @errorName(violation_err));
        return violation_err;
    }
}

/// v13: Restricts `src/resolve_deadline.zig`'s `win_abi_core` dependency strictly to `GetTickCount64`.
pub fn checkResolveDeadlineWinAbiCore(
    alloc: std.mem.Allocator,
    tree: Ast,
    ast_index: *const ast_analysis.AstIndex,
    path: []const u8,
    diag: Diag,
) !void {
    if (!std.mem.eql(u8, path, "src/resolve_deadline.zig")) return;
    var aliases = try collectModuleAliases(alloc, tree, ast_index, "win_abi_core", null, null);
    defer deinitOwnedSet(alloc, &aliases);
    return ast_analysis.checkModuleEscapes(alloc, tree, path, .{
        .target = "win_abi_core",
        .primary_names = &aliases,
        .only_allowed_member = "GetTickCount64",
        .ast_index = ast_index,
        .violation_err = error.LayerBoundaryViolation,
    }, diag);
}

fn isWorkerReleaseExempt(path: []const u8) bool {
    return std.mem.eql(u8, path, "src/worker/windows.zig") or
        std.mem.eql(u8, path, "src/worker/worker_test.zig") or
        std.mem.eql(u8, path, "src/worker/windows_test.zig") or
        std.mem.eql(u8, path, "src/worker/uia_test_provider.zig");
}

/// v13: Delegates to shared `ast_analysis.checkModuleEscapes` reusing `AstIndex`.
pub fn checkWorkerWinEscapes(
    alloc: std.mem.Allocator,
    tree: Ast,
    ast_index: *const ast_analysis.AstIndex,
    path: []const u8,
    directory: []const u8,
    win_aliases: *const std.StringHashMapUnmanaged(void),
    test_spans: []const common.TokenSpan,
    diag: Diag,
) !void {
    if (isWorkerReleaseExempt(path)) return;
    return ast_analysis.checkModuleEscapes(alloc, tree, path, .{
        .target = "src/worker/windows.zig",
        .directory = directory,
        .primary_names = win_aliases,
        .allow_root_pub_decl = if (std.mem.eql(u8, path, "src/worker/main.zig")) "win_api" else null,
        .ignore_spans = test_spans,
        .ast_index = ast_index,
        .violation_err = error.RawWorkerReleaseForbidden,
    }, diag);
}

/// v8: Symmetric worker RAII guard banning raw `win.release(...)`, aliased/relative `@import("./windows.zig").release(...)`,
/// raw COM `*.Release(...)`, and `@field(..., "Release"|"release"|dynamic)` outside `windows.zig` / `worker_test.zig` / `uia_test_provider.zig`.
pub fn checkWorkerRawRelease(
    alloc: std.mem.Allocator,
    tree: Ast,
    path: []const u8,
    directory: []const u8,
    node: Ast.Node.Index,
    win_aliases: *const std.StringHashMapUnmanaged(void),
    in_test: bool,
    diag: Diag,
) !void {
    if (in_test or isWorkerReleaseExempt(path)) return;
    const pair = tree.nodeData(node).node_and_token;
    const method = pair[1];
    var name_buf: [256]u8 = undefined;
    const name = common.decodeIdentBuf(&name_buf, tree.tokenSlice(method));
    if (std.mem.eql(u8, name, "Release")) {
        common.reportAt(diag, tree, path, method, @errorName(error.RawWorkerReleaseForbidden));
        return error.RawWorkerReleaseForbidden;
    }
    if (std.mem.eql(u8, name, "release")) {
        const lhs = common.unwrapGrouped(tree, pair[0]);
        if (try isImportResolvedTo(alloc, tree, lhs, directory, "src/worker/windows.zig")) {
            common.reportAt(diag, tree, path, method, @errorName(error.RawWorkerReleaseForbidden));
            return error.RawWorkerReleaseForbidden;
        }
        var recv_buf: [256]u8 = undefined;
        const receiver = common.extractReceiver(&recv_buf, tree, lhs);
        if (std.mem.eql(u8, receiver, "win") or std.mem.eql(u8, receiver, "windows") or win_aliases.contains(receiver)) {
            common.reportAt(diag, tree, path, method, @errorName(error.RawWorkerReleaseForbidden));
            return error.RawWorkerReleaseForbidden;
        }
    }
}

pub fn checkWorkerFieldRelease(
    alloc: std.mem.Allocator,
    tree: Ast,
    path: []const u8,
    node: Ast.Node.Index,
    token: Ast.TokenIndex,
    in_test: bool,
    diag: Diag,
) !void {
    if (in_test or isWorkerReleaseExempt(path)) return;
    var buf: [2]Ast.Node.Index = undefined;
    const args = tree.builtinCallParams(&buf, node) orelse return;
    if (args.len != 2) return;
    const field_name = (try common.literalString(alloc, tree, args[1])) orelse {
        common.reportAt(diag, tree, path, token, @errorName(error.RawWorkerReleaseForbidden));
        return error.RawWorkerReleaseForbidden;
    };
    defer alloc.free(field_name);
    if (std.mem.eql(u8, field_name, "Release") or std.mem.eql(u8, field_name, "release")) {
        common.reportAt(diag, tree, path, token, @errorName(error.RawWorkerReleaseForbidden));
        return error.RawWorkerReleaseForbidden;
    }
}

fn isAllowedDomainImport(normalized_import: []const u8, resolved_import: []const u8, is_zig_file_import: bool) bool {
    if (is_zig_file_import) return std.mem.startsWith(u8, resolved_import, "src/domain/");
    return std.mem.eql(u8, normalized_import, "std") or
        std.mem.eql(u8, normalized_import, "builtin") or
        std.mem.eql(u8, normalized_import, "spec_constants");
}

fn isAllowedWin32Import(normalized_import: []const u8, resolved_import: []const u8, is_zig_file_import: bool) bool {
    if (is_zig_file_import) return std.mem.startsWith(u8, resolved_import, "src/win32/");
    return std.mem.eql(u8, normalized_import, "std") or std.mem.eql(u8, normalized_import, "builtin");
}

fn isAllowedRootPureImport(path: []const u8, normalized_import: []const u8) bool {
    if (std.mem.eql(u8, path, "src/resolve_deadline.zig") and std.mem.eql(u8, normalized_import, "win_abi_core"))
        return true;
    return std.mem.eql(u8, normalized_import, "std") or
        std.mem.eql(u8, normalized_import, "builtin") or
        std.mem.eql(u8, normalized_import, "spec_constants") or
        std.mem.eql(u8, normalized_import, "domain") or
        std.mem.eql(u8, normalized_import, "resolve_deadline") or
        std.mem.eql(u8, normalized_import, "worker_frame");
}

fn isTestOnlySameLayerTarget(resolved: []const u8) bool {
    return std.mem.endsWith(u8, resolved, "_tests.zig") or
        std.mem.endsWith(u8, resolved, "_test.zig") or
        std.mem.endsWith(u8, resolved, "/uia_test_provider.zig") or
        std.mem.endsWith(u8, resolved, "/worker_client_test_support.zig") or
        std.mem.endsWith(u8, resolved, "/test_support.zig");
}

pub fn checkImportBoundaries(
    alloc: std.mem.Allocator,
    tree: Ast,
    path: []const u8,
    directory: []const u8,
    input: []const u8,
    input_token: Ast.TokenIndex,
    kind: ModuleKind,
    in_test: bool,
    diag: Diag,
    desktop_graph: ?*DesktopImportGraph,
    worker_graph: ?*WorkerImportGraph,
    storage_graph: ?*StorageImportGraph,
    graph_alloc: ?std.mem.Allocator,
) !void {
    const normalized_import = try alloc.dupe(u8, input);
    defer alloc.free(normalized_import);
    std.mem.replaceScalar(u8, normalized_import, '\\', '/');
    const resolved_import = try common.resolveRelativeImport(alloc, directory, input);
    defer alloc.free(resolved_import);
    const imports_entrypoint = std.mem.eql(u8, resolved_import, "src/root.zig") or
        std.mem.eql(u8, resolved_import, "src/main.zig") or
        std.mem.eql(u8, std.fs.path.basename(normalized_import), "root.zig") or
        std.mem.eql(u8, normalized_import, "chatpalette");
    const imports_desktop = std.mem.indexOf(u8, normalized_import, "desktop/") != null or
        std.mem.startsWith(u8, resolved_import, "src/desktop/") or
        std.mem.eql(u8, normalized_import, "ui_contract") or
        std.mem.eql(u8, normalized_import, "desktop") or
        std.mem.eql(u8, normalized_import, "desktop_win") or
        std.mem.eql(u8, normalized_import, "worker_client") or
        std.mem.eql(u8, normalized_import, "worker_client_test_support");
    const imports_worker = std.mem.indexOf(u8, normalized_import, "worker/") != null or
        std.mem.startsWith(u8, resolved_import, "src/worker/") or
        std.mem.eql(u8, normalized_import, "worker") or
        std.mem.eql(u8, normalized_import, "worker_keyboard");
    const imports_storage = std.mem.indexOf(u8, normalized_import, "storage/") != null or
        std.mem.startsWith(u8, resolved_import, "src/storage/") or
        std.mem.eql(u8, normalized_import, "storage");
    const imports_ipc = std.mem.indexOf(u8, normalized_import, "ipc/") != null or
        std.mem.startsWith(u8, resolved_import, "src/ipc/") or
        std.mem.eql(u8, normalized_import, "input_channel");
    const imports_win32 = std.mem.indexOf(u8, normalized_import, "win32/") != null or
        std.mem.startsWith(u8, resolved_import, "src/win32/") or
        std.mem.eql(u8, normalized_import, "win_abi_core");
    const is_zig_file_import = std.ascii.eqlIgnoreCase(std.fs.path.extension(normalized_import), ".zig");

    // v12: Ban self-`@import` across all layers (blocks `@import("pure.zig").std.fs.cwd()` escape).
    if (is_zig_file_import and std.mem.eql(u8, resolved_import, path)) {
        const self_err: anyerror = if (kind.domain)
            error.DomainLayerViolation
        else if (kind.worker)
            error.WorkerDagViolation
        else if (kind.desktop)
            error.DesktopDagViolation
        else if (kind.storage)
            error.StorageDagViolation
        else
            error.LayerBoundaryViolation;
        common.reportAt(diag, tree, path, input_token, @errorName(self_err));
        return self_err;
    }

    if (kind.domain) {
        if (!isAllowedDomainImport(normalized_import, resolved_import, is_zig_file_import)) {
            common.reportAt(diag, tree, path, input_token, @errorName(error.DomainLayerViolation));
            return error.DomainLayerViolation;
        }
    }
    if (kind.win32) {
        if (!isAllowedWin32Import(normalized_import, resolved_import, is_zig_file_import)) {
            common.reportAt(diag, tree, path, input_token, @errorName(error.LayerBoundaryViolation));
            return error.LayerBoundaryViolation;
        }
    }
    if (kind.root_pure) {
        if (!isAllowedRootPureImport(path, normalized_import)) {
            common.reportAt(diag, tree, path, input_token, @errorName(error.LayerBoundaryViolation));
            return error.LayerBoundaryViolation;
        }
    }

    for (layer_policies) |policy| {
        if (!policy.matchesKind(kind)) continue;
        const outside_self = if (policy.require_self_prefix) |prefix|
            (is_zig_file_import and !std.mem.startsWith(u8, resolved_import, prefix))
        else
            false;
        const violated = outside_self or
            (policy.forbid_desktop and imports_desktop) or
            (policy.forbid_worker and imports_worker) or
            (policy.forbid_storage and imports_storage) or
            (policy.forbid_ipc and imports_ipc) or
            (policy.forbid_win32 and imports_win32) or
            (policy.forbid_entrypoint and imports_entrypoint);
        if (violated) {
            common.reportAt(diag, tree, path, input_token, @errorName(policy.err));
            return policy.err;
        }
    }

    // All internal storage files except store.zig are encapsulated unconditionally (including in test blocks).
    if (!kind.storage and isInternalStorageFile(resolved_import)) {
        common.reportAt(diag, tree, path, input_token, @errorName(error.InternalStorageImportForbidden));
        return error.InternalStorageImportForbidden;
    }

    // Map named layer-internal modules into their canonical file path for DAG & cycle checks.
    const dag_target: []const u8 = if (std.mem.eql(u8, normalized_import, "desktop"))
        "src/desktop/main.zig"
    else if (std.mem.eql(u8, normalized_import, "desktop_win"))
        "src/desktop/win.zig"
    else if (std.mem.eql(u8, normalized_import, "ui_contract"))
        "src/desktop/ui_contract.zig"
    else if (std.mem.eql(u8, normalized_import, "worker_client"))
        "src/desktop/worker_client.zig"
    else if (std.mem.eql(u8, normalized_import, "worker_client_test_support"))
        "src/desktop/worker_client_test_support.zig"
    else if (std.mem.eql(u8, normalized_import, "worker"))
        "src/worker/main.zig"
    else if (std.mem.eql(u8, normalized_import, "worker_keyboard"))
        "src/worker/keyboard.zig"
    else if (std.mem.eql(u8, normalized_import, "storage"))
        "src/storage/store.zig"
    else
        resolved_import;

    // v12: Production `src/` code (outside test blocks and dedicated test files) must never import
    // test-only or test-support files from any layer (preserving `src/root.zig`'s test-facade
    // re-export of `worker_client_test_support` for `clean_install_scenario.zig`).
    const preserved_root_test_facade = std.mem.eql(u8, path, "src/root.zig") and
        std.mem.eql(u8, dag_target, "src/desktop/worker_client_test_support.zig");
    if (kind.src_module and !in_test and !isDesktopTestFile(path) and !isTestOnlySameLayerTarget(path) and
        !preserved_root_test_facade and isTestOnlySameLayerTarget(dag_target))
    {
        common.reportAt(diag, tree, path, input_token, @errorName(error.TestSupportImportInProduction));
        return error.TestSupportImportInProduction;
    }

    const exempt_test_target = in_test and isTestOnlySameLayerTarget(dag_target);

    if (!exempt_test_target) {
        if (desktopDagLevel(path)) |src_level| {
            if (desktopDagLevel(dag_target)) |dst_level| {
                const direct_violation = !std.mem.eql(u8, path, dag_target) and
                    (if (src_level < 0) dst_level >= 0 else dst_level >= src_level);
                if (direct_violation) {
                    common.reportAt(diag, tree, path, input_token, @errorName(error.DesktopDagViolation));
                    return error.DesktopDagViolation;
                }
                if (desktop_graph) |graph| {
                    try graph.addEdge(graph_alloc.?, path, dag_target);
                }
            }
        }

        if (workerDagLevel(path)) |src_level| {
            if (workerDagLevel(dag_target)) |dst_level| {
                const direct_violation = !std.mem.eql(u8, path, dag_target) and
                    (if (src_level < 0) dst_level >= 0 else dst_level >= src_level);
                if (direct_violation) {
                    common.reportAt(diag, tree, path, input_token, @errorName(error.WorkerDagViolation));
                    return error.WorkerDagViolation;
                }
                if (worker_graph) |graph| {
                    try graph.addEdge(graph_alloc.?, path, dag_target);
                }
            }
        }

        if (storageDagLevel(path)) |src_level| {
            if (storageDagLevel(dag_target)) |dst_level| {
                const direct_violation = !std.mem.eql(u8, path, dag_target) and
                    (if (src_level < 0) dst_level >= 0 else dst_level >= src_level);
                if (direct_violation) {
                    common.reportAt(diag, tree, path, input_token, @errorName(error.StorageDagViolation));
                    return error.StorageDagViolation;
                }
                if (storage_graph) |graph| {
                    try graph.addEdge(graph_alloc.?, path, dag_target);
                }
            }
        }
    }
}

fn isNonWindowsCStdHeader(header: []const u8) bool {
    inline for (.{
        "stdint.h",
        "stddef.h",
        "stdbool.h",
        "limits.h",
        "string.h",
        "stdlib.h",
        "stdio.h",
        "ctype.h",
        "errno.h",
        "math.h",
        "inttypes.h",
        "stdarg.h",
        "float.h",
        "time.h",
        "sqlite3.h",
    }) |hdr| {
        if (std.ascii.eqlIgnoreCase(header, hdr)) return true;
    }
    return false;
}

/// v7/v8: AST-based `@cImport` hygiene check with C-std/SQLite header whitelist, non-literal rejection,
/// and full control-flow (`if`/`while`/`for`/`switch`) guard.
pub fn checkCImportHygiene(
    alloc: std.mem.Allocator,
    tree: Ast,
    path: []const u8,
    node: Ast.Node.Index,
    token: Ast.TokenIndex,
    kind: ModuleKind,
    diag: Diag,
) !void {
    if (!kind.src_module and !kind.tools and !kind.integration) return;
    const first = tree.firstToken(node);
    const last = tree.lastToken(node);
    var control_spans: std.ArrayList(common.TokenSpan) = .empty;
    defer control_spans.deinit(alloc);
    for (0..tree.nodes.len) |idx| {
        const sub: Ast.Node.Index = @enumFromInt(idx);
        const sub_tok = tree.nodeMainToken(sub);
        if (sub_tok < first or sub_tok > last) continue;
        switch (tree.nodeTag(sub)) {
            .@"if", .if_simple, .@"while", .while_simple, .while_cont, .@"for", .for_simple, .@"switch", .switch_comma => {
                try control_spans.append(alloc, .{ .first = tree.firstToken(sub), .last = tree.lastToken(sub) });
            },
            else => {},
        }
    }
    common.normalizeTokenSpans(&control_spans);
    var first_win_include: ?Ast.TokenIndex = null;
    var lean_define_tok: ?Ast.TokenIndex = null;
    for (0..tree.nodes.len) |idx| {
        const sub: Ast.Node.Index = @enumFromInt(idx);
        const sub_tok = tree.nodeMainToken(sub);
        if (sub_tok < first or sub_tok > last) continue;
        if (tree.tokenTag(sub_tok) != .builtin) continue;
        const b = tree.tokenSlice(sub_tok);
        const is_define = std.mem.eql(u8, b, "@cDefine");
        const is_undef = std.mem.eql(u8, b, "@cUndef");
        const is_include = std.mem.eql(u8, b, "@cInclude");
        if (!is_define and !is_undef and !is_include) continue;
        var buf: [2]Ast.Node.Index = undefined;
        const args = tree.builtinCallParams(&buf, sub) orelse continue;
        if (args.len == 0) continue;
        const arg0 = (try common.literalString(alloc, tree, args[0])) orelse {
            common.reportAt(diag, tree, path, sub_tok, @errorName(error.DynamicSourceInputForbidden));
            return error.DynamicSourceInputForbidden;
        };
        defer alloc.free(arg0);
        if (is_undef) {
            if (std.mem.eql(u8, arg0, "WIN32_LEAN_AND_MEAN")) {
                common.reportAt(diag, tree, path, sub_tok, @errorName(error.MissingWin32LeanAndMean));
                return error.MissingWin32LeanAndMean;
            }
        } else if (is_define) {
            if (std.mem.eql(u8, arg0, "WIN32_LEAN_AND_MEAN") and !common.inTokenSpans(control_spans.items, sub_tok)) {
                if (lean_define_tok == null or sub_tok < lean_define_tok.?) lean_define_tok = sub_tok;
            }
        } else if (is_include) {
            if (!isNonWindowsCStdHeader(arg0)) {
                if (first_win_include == null or sub_tok < first_win_include.?) first_win_include = sub_tok;
            }
        }
    }
    if (first_win_include) |inc_tok| {
        if (lean_define_tok == null or lean_define_tok.? > inc_tok) {
            common.reportAt(diag, tree, path, token, @errorName(error.MissingWin32LeanAndMean));
            return error.MissingWin32LeanAndMean;
        }
    }
}
