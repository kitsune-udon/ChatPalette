//! Executable architecture specification and documentation SSOT verification suite.
//! Executed via `zig build check-arch` (zero Win32 libs; also wired into `test-headless` and `ci`).
//! Uses true `std.zig.Ast` node traversal over all repository `.zig` sources (including `build.zig`),
//! DFS cycle detection, `src/win32/` star-topology enforcement, live `std.Thread.Mutex` <-> `architecture.md`
//! lock-table verification, `toolchain.json` validation, and strict code-derived JSON2/UI/module contracts.
const std = @import("std");
const manifest = @import("manifest.zig");
const spec_constants = @import("spec_constants");
const domain = @import("domain");
const desktop_core = @import("desktop_core");
const ui_contract = @import("ui_contract");

const toolchain_json_raw = @embedFile("toolchain_json");

fn isAllowedExternFile(rel_path: []const u8) bool {
    const allowed = [_][]const u8{
        "src/win32/core.zig",
        "src/win32/http.zig",
        "src/win32/ui.zig",
        "src/win32/uia.zig",
        "src/win32/tools.zig",
        "tests/integration/test_win_abi.zig",
    };
    for (allowed) |item| {
        if (std.mem.eql(u8, rel_path, item)) return true;
    }
    return false;
}

fn isAllowedGlobalVarFile(rel_path: []const u8) bool {
    const allowed = [_][]const u8{
        "src/desktop/input.zig",
        "src/desktop/win.zig",
    };
    for (allowed) |item| {
        if (std.mem.eql(u8, rel_path, item)) return true;
    }
    return false;
}

fn isTestOnlySource(basename: []const u8) bool {
    return std.mem.endsWith(u8, basename, "_tests.zig") or
        std.mem.endsWith(u8, basename, "_test.zig") or
        std.mem.eql(u8, basename, "test_support.zig") or
        std.mem.eql(u8, basename, "worker_test_helpers.zig") or
        std.mem.eql(u8, basename, "uia_test_provider.zig");
}

fn containsStr(slice: []const []const u8, needle: []const u8) bool {
    for (slice) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn readFileSentinel(alloc: std.mem.Allocator, dir: std.fs.Dir, path: []const u8, max_bytes: usize) ![:0]u8 {
    var file = try dir.openFile(path, .{});
    defer file.close();
    const stat = try file.stat();
    if (stat.size > max_bytes) return error.FileTooBig;
    const size: usize = @intCast(stat.size);
    const buf = try alloc.allocSentinel(u8, size, 0);
    errdefer alloc.free(buf);
    const got = try file.readAll(buf);
    if (got != size) return error.UnexpectedEndOfFile;
    return buf;
}

const ScanRules = struct {
    allow_extern: bool = true,
    forbid_cimport: bool = false,
    forbid_terminate_thread: bool = false,
    forbid_move_window: bool = false,
    forbid_set_window_pos: bool = false,
    forbid_std_kernel32: bool = false,
    forbid_container_var: bool = false,
    forbid_c_allocator: bool = false,
    forbid_suspend_thread: bool = false,
    forbid_raw_rgb: bool = false,
    forbid_create_window: bool = false,
    forbid_show_or_enable_window: bool = false,
    forbid_deep_palette_access: bool = false,
    forbid_error_name: bool = false,
    out_spec_members: ?*std.StringHashMap(void) = null,
    out_local_imports: ?*std.ArrayList([]u8) = null,
    out_mutexes: ?*std.StringHashMap(void) = null,
};

fn importStringLiteral(ast: *const std.zig.Ast, node: std.zig.Ast.Node.Index) ?[]const u8 {
    var buf: [2]std.zig.Ast.Node.Index = undefined;
    const params = ast.builtinCallParams(&buf, node) orelse return null;
    if (!std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(node)), "@import")) return null;
    if (params.len != 1 or ast.nodeTag(params[0]) != .string_literal) return null;
    const raw = ast.tokenSlice(ast.nodeMainToken(params[0]));
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    return raw[1 .. raw.len - 1];
}

fn resolvesToChain(
    ast: *const std.zig.Ast,
    node: std.zig.Ast.Node.Index,
    chain: []const []const u8,
    aliases: *const std.StringHashMap(std.zig.Ast.Node.Index),
    depth: u8,
) bool {
    if (depth > 8 or chain.len == 0) return false;
    return switch (ast.nodeTag(node)) {
        .identifier => {
            const ident = ast.tokenSlice(ast.nodeMainToken(node));
            if (chain.len == 1 and std.mem.eql(u8, ident, chain[0])) return true;
            if (aliases.get(ident)) |target| {
                return resolvesToChain(ast, target, chain, aliases, depth + 1);
            }
            return false;
        },
        .field_access => {
            if (chain.len < 2) return false;
            const lhs, const field_tok = ast.nodeData(node).node_and_token;
            if (!std.mem.eql(u8, ast.tokenSlice(field_tok), chain[chain.len - 1])) return false;
            return resolvesToChain(ast, lhs, chain[0 .. chain.len - 1], aliases, depth + 1);
        },
        else => false,
    };
}

fn isMutexType(
    ast: *const std.zig.Ast,
    node: std.zig.Ast.Node.Index,
    aliases: *const std.StringHashMap(std.zig.Ast.Node.Index),
    depth: u8,
) bool {
    if (depth > 8) return false;
    return switch (ast.nodeTag(node)) {
        .optional_type => isMutexType(ast, ast.nodeData(node).node, aliases, depth + 1),
        .array_type => isMutexType(ast, ast.nodeData(node).node_and_node[1], aliases, depth + 1),
        .array_type_sentinel => isMutexType(ast, ast.arrayTypeSentinel(node).ast.elem_type, aliases, depth + 1),
        .field_access => resolvesToChain(ast, node, &.{ "std", "Thread", "Mutex" }, aliases, depth),
        .identifier => {
            const ident = ast.tokenSlice(ast.nodeMainToken(node));
            if (aliases.get(ident)) |target| return isMutexType(ast, target, aliases, depth + 1);
            return false;
        },
        else => false,
    };
}

fn isSpecConstantsExpr(
    ast: *const std.zig.Ast,
    node: std.zig.Ast.Node.Index,
    spec_aliases: *const std.StringHashMap(void),
) bool {
    if (importStringLiteral(ast, node)) |target| {
        return std.mem.eql(u8, target, "spec_constants");
    }
    if (ast.nodeTag(node) == .identifier) {
        return spec_aliases.contains(ast.tokenSlice(ast.nodeMainToken(node)));
    }
    return false;
}

fn recordMutex(
    alloc: std.mem.Allocator,
    mutexes: *std.StringHashMap(void),
    owner: []const u8,
    field_name: []const u8,
) !void {
    const full = if (owner.len != 0)
        try std.fmt.allocPrint(alloc, "{s}.{s}", .{ owner, field_name })
    else
        try alloc.dupe(u8, field_name);
    if (!mutexes.contains(full)) {
        try mutexes.put(full, {});
    } else {
        alloc.free(full);
    }
}

fn scanZigSource(alloc: std.mem.Allocator, source_z: [:0]const u8, rel: []const u8, rules: ScanRules) !void {
    var ast = try std.zig.Ast.parse(alloc, source_z, .zig);
    defer ast.deinit(alloc);
    if (ast.errors.len != 0) {
        std.debug.print("syntax error in {s}\n", .{rel});
        return error.ZigSyntaxError;
    }

    const token_tags = ast.tokens.items(.tag);
    const node_count = ast.nodes.len;

    // Mark every token index that lies inside a `test_decl` AST node.
    const tok_in_test = try alloc.alloc(bool, token_tags.len);
    defer alloc.free(tok_in_test);
    @memset(tok_in_test, false);

    // Global keyword check: `extern` anywhere outside ABI files (covers `extern fn`, `extern struct`, `extern var`).
    if (!rules.allow_extern) {
        for (token_tags) |tag| {
            if (tag == .keyword_extern) {
                std.debug.print("extern outside ABI files in {s}\n", .{rel});
                return error.ExternOutsideAbi;
            }
        }
    }

    for (1..node_count) |raw_idx| {
        const node: std.zig.Ast.Node.Index = @enumFromInt(raw_idx);
        if (ast.nodeTag(node) == .test_decl) {
            const first = ast.firstToken(node);
            const last = ast.lastToken(node);
            @memset(tok_in_test[first .. last + 1], true);
        }
    }

    // Pass 1 (AST declarations): map container nodes to enclosing const names, record const type/module aliases,
    // and collect `spec_constants` import aliases from production scope.
    var container_names: std.AutoHashMap(u32, []const u8) = .init(alloc);
    defer container_names.deinit();
    var const_aliases: std.StringHashMap(std.zig.Ast.Node.Index) = .init(alloc);
    defer const_aliases.deinit();
    var spec_aliases: std.StringHashMap(void) = .init(alloc);
    defer spec_aliases.deinit();

    for (1..node_count) |raw_idx| {
        const node: std.zig.Ast.Node.Index = @enumFromInt(raw_idx);
        const in_test = tok_in_test[ast.nodeMainToken(node)];
        if (in_test) continue;

        if (ast.fullVarDecl(node)) |vd| {
            if (ast.tokenTag(vd.ast.mut_token) == .keyword_const) {
                const name_tok = vd.ast.mut_token + 1;
                if (name_tok < token_tags.len and token_tags[name_tok] == .identifier) {
                    const decl_name = ast.tokenSlice(name_tok);
                    if (vd.ast.init_node.unwrap()) |init_node| {
                        var cbuf: [2]std.zig.Ast.Node.Index = undefined;
                        if (ast.fullContainerDecl(&cbuf, init_node) != null) {
                            try container_names.put(@intFromEnum(init_node), decl_name);
                        }
                        try const_aliases.put(decl_name, init_node);
                        if (importStringLiteral(&ast, init_node)) |target| {
                            if (std.mem.eql(u8, target, "spec_constants")) {
                                try spec_aliases.put(decl_name, {});
                            }
                        }
                    }
                }
            }
        }
    }

    // Pass 2 (AST containers): enforce container-scope `var` prohibition and discover production `std.Thread.Mutex` fields/vars.
    for (0..node_count) |raw_idx| {
        const node: std.zig.Ast.Node.Index = @enumFromInt(raw_idx);
        if (raw_idx != 0 and tok_in_test[ast.nodeMainToken(node)]) continue;

        var cbuf: [2]std.zig.Ast.Node.Index = undefined;
        const container = ast.fullContainerDecl(&cbuf, node) orelse continue;
        const owner_name = container_names.get(@intFromEnum(node)) orelse "";

        for (container.ast.members) |member| {
            if (tok_in_test[ast.nodeMainToken(member)]) continue;

            if (ast.fullVarDecl(member)) |vd| {
                if (ast.tokenTag(vd.ast.mut_token) == .keyword_var) {
                    if (rules.forbid_container_var) {
                        std.debug.print("static container/file-scope var outside whitelist in {s}\n", .{rel});
                        return error.GlobalVarOutsideWhitelist;
                    }
                    if (rules.out_mutexes) |mutexes| {
                        if (vd.ast.type_node.unwrap()) |type_node| {
                            if (isMutexType(&ast, type_node, &const_aliases, 0)) {
                                const name_tok = vd.ast.mut_token + 1;
                                if (name_tok < token_tags.len and token_tags[name_tok] == .identifier) {
                                    try recordMutex(alloc, mutexes, owner_name, ast.tokenSlice(name_tok));
                                }
                            }
                        }
                    }
                }
            } else if (rules.out_mutexes) |mutexes| {
                if (ast.fullContainerField(member)) |cf| {
                    if (!cf.ast.tuple_like) {
                        if (cf.ast.type_expr.unwrap()) |type_expr| {
                            if (isMutexType(&ast, type_expr, &const_aliases, 0)) {
                                try recordMutex(alloc, mutexes, owner_name, ast.tokenSlice(cf.ast.main_token));
                            }
                        }
                    }
                }
            }
        }
    }

    // Pass 3 (AST expressions & calls): enforce API/builtin/import rules and track `spec_constants` references.
    for (1..node_count) |raw_idx| {
        const node: std.zig.Ast.Node.Index = @enumFromInt(raw_idx);
        const tag = ast.nodeTag(node);
        const main_tok = ast.nodeMainToken(node);
        const in_test = tok_in_test[main_tok];

        switch (tag) {
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const builtin_name = ast.tokenSlice(main_tok);
                if (rules.forbid_cimport and std.mem.eql(u8, builtin_name, "@cImport")) {
                    std.debug.print("forbidden @cImport in {s}\n", .{rel});
                    return error.ForbiddenCImport;
                }
                if (!rules.allow_extern and std.mem.eql(u8, builtin_name, "@extern")) {
                    std.debug.print("extern outside ABI files in {s}\n", .{rel});
                    return error.ExternOutsideAbi;
                }
                if (!in_test and rules.forbid_error_name and std.mem.eql(u8, builtin_name, "@errorName")) {
                    std.debug.print("raw @errorName in desktop UI code {s} (format via messages.zig)\n", .{rel});
                    return error.RawErrorNameInDesktopUi;
                }
                if (!in_test) {
                    if (importStringLiteral(&ast, node)) |target| {
                        if (std.mem.endsWith(u8, target, ".zig")) {
                            if (rules.out_local_imports) |imports| {
                                try imports.append(alloc, try alloc.dupe(u8, target));
                            }
                        }
                    }
                }
            },
            .field_access => {
                const lhs, const field_tok = ast.nodeData(node).node_and_token;
                const field_name = ast.tokenSlice(field_tok);

                if (rules.forbid_terminate_thread and std.mem.eql(u8, field_name, "TerminateThread")) {
                    std.debug.print("forbidden TerminateThread in {s}\n", .{rel});
                    return error.ForbiddenTerminateThread;
                }
                if (rules.forbid_suspend_thread and std.mem.eql(u8, field_name, "SuspendThread")) {
                    std.debug.print("forbidden SuspendThread in {s}\n", .{rel});
                    return error.ForbiddenSuspendThread;
                }
                if (!in_test) {
                    if (rules.forbid_move_window and std.mem.eql(u8, field_name, "MoveWindow")) {
                        std.debug.print("MoveWindow outside viewport.zig in {s}\n", .{rel});
                        return error.MoveWindowOutsideViewport;
                    }
                    if (rules.forbid_set_window_pos and std.mem.eql(u8, field_name, "SetWindowPos")) {
                        std.debug.print("SetWindowPos outside src/desktop/{{win,viewport}}.zig in {s}\n", .{rel});
                        return error.SetWindowPosOutsideBoundary;
                    }
                    if (rules.forbid_std_kernel32 and std.mem.eql(u8, field_name, "kernel32") and
                        resolvesToChain(&ast, lhs, &.{ "std", "os", "windows" }, &const_aliases, 0))
                    {
                        std.debug.print("forbidden std.os.windows.kernel32 in {s}\n", .{rel});
                        return error.ForbiddenStdKernel32;
                    }
                    if (rules.forbid_c_allocator and std.mem.eql(u8, field_name, "c_allocator")) {
                        std.debug.print("forbidden c_allocator in {s}\n", .{rel});
                        return error.ForbiddenCAllocator;
                    }
                    if (rules.forbid_raw_rgb and std.mem.eql(u8, field_name, "rgb")) {
                        std.debug.print("raw rgb() color literal outside desktop_core.ui_tokens / win.zig in {s}\n", .{rel});
                        return error.RawRgbOutsideTokens;
                    }
                    if (rules.forbid_create_window and std.mem.eql(u8, field_name, "CreateWindowExW")) {
                        std.debug.print("CreateWindowExW outside src/desktop/{{win,window_shell,main}}.zig in {s}\n", .{rel});
                        return error.CreateWindowExWOutsideBoundary;
                    }
                    if (rules.forbid_show_or_enable_window and
                        (std.mem.eql(u8, field_name, "ShowWindow") or std.mem.eql(u8, field_name, "EnableWindow")))
                    {
                        std.debug.print("direct {s} in desktop screen file {s} (use window_shell/modal_shell helpers)\n", .{ field_name, rel });
                        return error.DirectShowOrEnableInScreen;
                    }
                    if (rules.forbid_deep_palette_access and
                        (std.mem.eql(u8, field_name, "danmaku") or
                            std.mem.eql(u8, field_name, "library") or
                            std.mem.eql(u8, field_name, "reaction") or
                            std.mem.eql(u8, field_name, "shortcuts_tab")))
                    {
                        const lhs_is_palette = switch (ast.nodeTag(lhs)) {
                            .identifier => std.mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(lhs)), "palette"),
                            .field_access => std.mem.eql(u8, ast.tokenSlice(ast.nodeData(lhs).node_and_token[1]), "palette"),
                            else => false,
                        };
                        if (lhs_is_palette) {
                            std.debug.print("deep internal palette.{s} access in {s} (use Palette facade)\n", .{ field_name, rel });
                            return error.DeepPaletteFieldAccess;
                        }
                    }
                    if (rules.out_spec_members) |members| {
                        if (isSpecConstantsExpr(&ast, lhs, &spec_aliases)) {
                            if (!members.contains(field_name)) {
                                const key = try alloc.dupe(u8, field_name);
                                errdefer alloc.free(key);
                                try members.put(key, {});
                            }
                        }
                    }
                }
            },
            .identifier => {
                const ident = ast.tokenSlice(main_tok);
                if (rules.forbid_terminate_thread and std.mem.eql(u8, ident, "TerminateThread")) {
                    std.debug.print("forbidden TerminateThread in {s}\n", .{rel});
                    return error.ForbiddenTerminateThread;
                }
                if (rules.forbid_suspend_thread and std.mem.eql(u8, ident, "SuspendThread")) {
                    std.debug.print("forbidden SuspendThread in {s}\n", .{rel});
                    return error.ForbiddenSuspendThread;
                }
                if (!in_test) {
                    if (rules.forbid_move_window and std.mem.eql(u8, ident, "MoveWindow")) {
                        std.debug.print("MoveWindow outside viewport.zig in {s}\n", .{rel});
                        return error.MoveWindowOutsideViewport;
                    }
                    if (rules.forbid_set_window_pos and std.mem.eql(u8, ident, "SetWindowPos")) {
                        std.debug.print("SetWindowPos outside src/desktop/{{win,viewport}}.zig in {s}\n", .{rel});
                        return error.SetWindowPosOutsideBoundary;
                    }
                    if (rules.forbid_c_allocator and std.mem.eql(u8, ident, "c_allocator")) {
                        std.debug.print("forbidden c_allocator in {s}\n", .{rel});
                        return error.ForbiddenCAllocator;
                    }
                    if (rules.forbid_create_window and std.mem.eql(u8, ident, "CreateWindowExW")) {
                        std.debug.print("CreateWindowExW outside src/desktop/{{win,window_shell,main}}.zig in {s}\n", .{rel});
                        return error.CreateWindowExWOutsideBoundary;
                    }
                    if (rules.forbid_show_or_enable_window and
                        (std.mem.eql(u8, ident, "ShowWindow") or std.mem.eql(u8, ident, "EnableWindow")))
                    {
                        std.debug.print("direct {s} in desktop screen file {s} (use window_shell/modal_shell helpers)\n", .{ ident, rel });
                        return error.DirectShowOrEnableInScreen;
                    }
                }
            },
            else => {},
        }
    }
}

fn extractMarkedTable(doc: []const u8, start_marker: []const u8, end_marker: []const u8, missing_err: anyerror) ![]const u8 {
    const s_idx = std.mem.indexOf(u8, doc, start_marker) orelse return missing_err;
    const e_idx = std.mem.indexOfPos(u8, doc, s_idx + start_marker.len, end_marker) orelse return missing_err;
    return doc[s_idx + start_marker.len .. e_idx];
}

fn countCodeRows(table: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, table, '\n');
    while (lines.next()) |raw| {
        if (std.mem.startsWith(u8, std.mem.trim(u8, raw, " \t\r"), "| `")) count += 1;
    }
    return count;
}

/// Strictly validates the Markdown module DAG table row-by-row:
/// every row's module name and exact backtick-quoted dependency set in column 2 must match `specs` 1-to-1.
fn verifyModuleTable(alloc: std.mem.Allocator, mod_table: []const u8, specs: []const manifest.ModuleSpec) !void {
    var seen_rows = try alloc.alloc(bool, specs.len);
    defer alloc.free(seen_rows);
    @memset(seen_rows, false);

    var lines = std.mem.splitScalar(u8, mod_table, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "| `")) continue;

        var cols = std.mem.splitScalar(u8, line[1..], '|');
        const col_mod = std.mem.trim(u8, cols.next() orelse return error.ModuleTableDocDrift, " \t");
        const col_deps = std.mem.trim(u8, cols.next() orelse return error.ModuleTableDocDrift, " \t");
        if (col_mod.len < 3 or col_mod[0] != '`' or col_mod[col_mod.len - 1] != '`') return error.ModuleTableDocDrift;
        const mod_name = col_mod[1 .. col_mod.len - 1];

        const spec_idx: usize = blk: {
            for (specs, 0..) |s, idx| {
                if (std.mem.eql(u8, @tagName(s.id), mod_name)) break :blk idx;
            }
            return error.ModuleTableDocDrift;
        };
        if (seen_rows[spec_idx]) return error.ModuleTableDocDrift;
        seen_rows[spec_idx] = true;

        var doc_deps: std.ArrayList([]const u8) = .empty;
        defer doc_deps.deinit(alloc);
        var pos: usize = 0;
        while (std.mem.indexOfScalarPos(u8, col_deps, pos, '`')) |open| {
            const close = std.mem.indexOfScalarPos(u8, col_deps, open + 1, '`') orelse return error.ModuleTableDocDrift;
            try doc_deps.append(alloc, col_deps[open + 1 .. close]);
            pos = close + 1;
        }

        const spec = specs[spec_idx];
        if (spec.imports.len == 0) {
            if (doc_deps.items.len != 0 or !std.mem.eql(u8, col_deps, "なし")) {
                return error.ModuleTableDocDrift;
            }
        } else {
            if (doc_deps.items.len != spec.imports.len) return error.ModuleTableDocDrift;
            for (spec.imports) |imp| {
                if (!containsStr(doc_deps.items, @tagName(imp))) return error.ModuleTableDocDrift;
            }
            for (doc_deps.items) |doc_dep| {
                var matched = false;
                for (spec.imports) |imp| {
                    if (std.mem.eql(u8, doc_dep, @tagName(imp))) {
                        matched = true;
                        break;
                    }
                }
                if (!matched) return error.ModuleTableDocDrift;
            }
        }
    }

    for (seen_rows) |seen| {
        if (!seen) return error.ModuleTableDocDrift;
    }
}

/// 3-color DFS cycle detector over local `@import("*.zig")` edges within a single directory.
fn detectCycles(
    alloc: std.mem.Allocator,
    dir_name: []const u8,
    adj: *const std.StringHashMap(std.ArrayList([]u8)),
) !void {
    const Color = enum(u8) { white, gray, black };
    var color: std.StringHashMap(Color) = .init(alloc);
    defer color.deinit();
    var it = adj.keyIterator();
    while (it.next()) |k| try color.put(k.*, .white);

    const Dfs = struct {
        fn visit(
            dn: []const u8,
            g: *const std.StringHashMap(std.ArrayList([]u8)),
            col: *std.StringHashMap(Color),
            node: []const u8,
        ) !void {
            col.getPtr(node).?.* = .gray;
            if (g.get(node)) |edges| {
                for (edges.items) |dep| {
                    const dep_col = col.get(dep) orelse continue;
                    if (dep_col == .gray) {
                        std.debug.print("internal import cycle in {s}: {s} -> {s}\n", .{ dn, node, dep });
                        return error.InternalImportCycle;
                    }
                    if (dep_col == .white) try visit(dn, g, col, dep);
                }
            }
            col.getPtr(node).?.* = .black;
        }
    };

    var keys = adj.keyIterator();
    while (keys.next()) |k| {
        if (color.get(k.*).? == .white) try Dfs.visit(dir_name, adj, &color, k.*);
    }
}

test "single-pass AST hygiene: ABI/API boundaries, static vars, DFS internal DAGs, live Mutexes & spec_constants liveness" {
    const alloc = std.testing.allocator;
    const cwd = std.fs.cwd();

    // Verify root `build.zig` under AST hygiene rules too.
    {
        const build_z = try readFileSentinel(alloc, cwd, "build.zig", 4 * 1024 * 1024);
        defer alloc.free(build_z);
        try scanZigSource(alloc, build_z, "build.zig", .{
            .allow_extern = false,
            .forbid_cimport = true,
            .forbid_container_var = true,
        });
    }

    var referenced_spec: std.StringHashMap(void) = .init(alloc);
    defer {
        var it = referenced_spec.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        referenced_spec.deinit();
    }

    var discovered_mutexes: std.StringHashMap(void) = .init(alloc);
    defer {
        var it = discovered_mutexes.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        discovered_mutexes.deinit();
    }

    var dir_graphs: [manifest.dag_checked_dirs.len]std.StringHashMap(std.ArrayList([]u8)) = undefined;
    for (&dir_graphs) |*g| g.* = .init(alloc);
    defer for (&dir_graphs) |*g| {
        var it = g.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            for (entry.value_ptr.items) |s| alloc.free(s);
            entry.value_ptr.deinit(alloc);
        }
        g.deinit();
    };

    for (manifest.source_roots) |root| {
        var dir = try cwd.openDir(root, .{ .iterate = true, .no_follow = true });
        defer dir.close();
        var walk = try dir.walk(alloc);
        defer walk.deinit();
        while (try walk.next()) |entry| {
            if (entry.kind != .file or !std.mem.eql(u8, std.fs.path.extension(entry.basename), ".zig")) continue;
            const rel = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, entry.path });
            defer alloc.free(rel);
            std.mem.replaceScalar(u8, rel, '\\', '/');
            if (std.mem.eql(u8, rel, "tools/hygiene_tests.zig")) continue;

            const bytes_z = try readFileSentinel(alloc, cwd, rel, 4 * 1024 * 1024);
            defer alloc.free(bytes_z);

            const is_test_src = isTestOnlySource(entry.basename);
            const is_prod_src = std.mem.startsWith(u8, rel, "src/") and !is_test_src;
            const is_prod_desktop = std.mem.startsWith(u8, rel, "src/desktop/") and !is_test_src;
            const is_external_test = std.mem.startsWith(u8, rel, "tests/");
            const is_win32_slice = std.mem.startsWith(u8, rel, "src/win32/") and !std.mem.eql(u8, entry.basename, "core.zig");

            var graph_idx: ?usize = null;
            if (!is_test_src) {
                for (manifest.dag_checked_dirs, 0..) |dag_dir, idx| {
                    const prefix = try std.fmt.allocPrint(alloc, "{s}/", .{dag_dir});
                    defer alloc.free(prefix);
                    if (std.mem.startsWith(u8, rel, prefix) and std.mem.indexOfScalar(u8, rel[prefix.len..], '/') == null) {
                        graph_idx = idx;
                        break;
                    }
                }
            }

            var local_imports: std.ArrayList([]u8) = .empty;
            errdefer {
                for (local_imports.items) |s| alloc.free(s);
                local_imports.deinit(alloc);
            }

            try scanZigSource(alloc, bytes_z, rel, .{
                .allow_extern = isAllowedExternFile(rel),
                .forbid_cimport = true,
                .forbid_terminate_thread = std.mem.startsWith(u8, rel, "src/"),
                .forbid_move_window = is_prod_desktop and !std.mem.eql(u8, rel, "src/desktop/viewport.zig"),
                .forbid_set_window_pos = is_prod_desktop and
                    !std.mem.eql(u8, rel, "src/desktop/win.zig") and
                    !std.mem.eql(u8, rel, "src/desktop/viewport.zig"),
                .forbid_std_kernel32 = std.mem.startsWith(u8, rel, "src/"),
                .forbid_container_var = (is_prod_src or is_external_test) and !isAllowedGlobalVarFile(rel),
                .forbid_c_allocator = std.mem.startsWith(u8, rel, "tools/") and !std.mem.eql(u8, rel, "tools/main.zig"),
                .forbid_suspend_thread = std.mem.eql(u8, rel, "tests/integration/browser_fixture.zig") or
                    std.mem.startsWith(u8, rel, "tests/integration/browser_fixture/"),
                .forbid_raw_rgb = is_prod_desktop and !std.mem.eql(u8, rel, "src/desktop/win.zig"),
                .forbid_create_window = is_prod_desktop and
                    !std.mem.eql(u8, rel, "src/desktop/win.zig") and
                    !std.mem.eql(u8, rel, "src/desktop/window_shell.zig") and
                    !std.mem.eql(u8, rel, "src/desktop/main.zig"),
                .forbid_show_or_enable_window = is_prod_desktop and containsStr(&manifest.desktop_screen_files, entry.basename),
                .forbid_deep_palette_access = is_prod_desktop and
                    (std.mem.startsWith(u8, entry.basename, "app_") or std.mem.eql(u8, entry.basename, "main.zig")),
                .forbid_error_name = is_prod_desktop and
                    !std.mem.eql(u8, entry.basename, "main.zig") and
                    !std.mem.eql(u8, entry.basename, "messages.zig"),
                .out_spec_members = if (is_prod_src and !std.mem.eql(u8, rel, "src/spec_constants.zig")) &referenced_spec else null,
                .out_local_imports = if (graph_idx != null or is_win32_slice) &local_imports else null,
                .out_mutexes = if (is_prod_src) &discovered_mutexes else null,
            });

            // Enforce strict star topology inside src/win32/: domain slices may only import core.zig.
            if (is_win32_slice) {
                for (local_imports.items) |dep| {
                    if (!std.mem.eql(u8, dep, "core.zig")) {
                        std.debug.print("src/win32 slice {s} must not import sibling {s}\n", .{ entry.basename, dep });
                        return error.Win32CrossSliceImport;
                    }
                }
            }

            if (graph_idx) |idx| {
                if (std.mem.eql(u8, manifest.dag_checked_dirs[idx], "src/desktop")) {
                    if (containsStr(&manifest.desktop_screen_files, entry.basename)) {
                        for (local_imports.items) |dep| {
                            if (std.mem.startsWith(u8, dep, "app_") or std.mem.eql(u8, dep, "main.zig")) {
                                std.debug.print("forbidden upward screen import: {s} -> {s}\n", .{ entry.basename, dep });
                                return error.ForbiddenScreenImport;
                            }
                        }
                    }
                    if (containsStr(&manifest.palette_tab_files, entry.basename)) {
                        for (local_imports.items) |dep| {
                            if (containsStr(&manifest.palette_tab_files, dep) or std.mem.eql(u8, dep, "palette.zig")) {
                                std.debug.print("palette tab star-topology violation: {s} -> {s}\n", .{ entry.basename, dep });
                                return error.PaletteCrossTabImport;
                            }
                        }
                    }
                    if (containsStr(&manifest.desktop_leaf_files, entry.basename) and local_imports.items.len != 0) {
                        std.debug.print("leaf file {s} must not import sibling {s}\n", .{ entry.basename, local_imports.items[0] });
                        return error.ForbiddenLeafImport;
                    }
                }
                const key = try alloc.dupe(u8, entry.basename);
                try dir_graphs[idx].put(key, local_imports);
            } else {
                for (local_imports.items) |s| alloc.free(s);
                local_imports.deinit(alloc);
            }
        }
    }

    // 1. Automatic DFS cycle detection across all DAG-checked directories.
    for (manifest.dag_checked_dirs, 0..) |dag_dir, idx| {
        try detectCycles(alloc, dag_dir, &dir_graphs[idx]);
    }

    // 2. Every public spec_constants declaration must be referenced in production `src/`.
    inline for (@typeInfo(spec_constants).@"struct".decls) |decl| {
        if (!referenced_spec.contains(decl.name)) {
            std.debug.print("unused spec_constants declaration in production src/: {s}\n", .{decl.name});
            return error.UnusedSpecConstant;
        }
    }

    // 3. Live `std.Thread.Mutex` declarations in production `src/` must match architecture.md `<!-- locks -->` 1-to-1.
    const arch_bytes = try cwd.readFileAlloc(alloc, "docs/developer/architecture.md", 512 * 1024);
    defer alloc.free(arch_bytes);
    const lock_table = try extractMarkedTable(arch_bytes, "<!-- locks:start -->", "<!-- locks:end -->", error.MissingLockTableMarkers);

    var doc_lock_count: usize = 0;
    var lock_lines = std.mem.splitScalar(u8, lock_table, '\n');
    while (lock_lines.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "| ") or std.mem.startsWith(u8, trimmed, "| 順序") or std.mem.startsWith(u8, trimmed, "|---")) continue;
        const first_tick = std.mem.indexOfScalar(u8, trimmed, '`') orelse continue;
        const second_tick = std.mem.indexOfScalarPos(u8, trimmed, first_tick + 1, '`') orelse continue;
        const lock_name = trimmed[first_tick + 1 .. second_tick];
        doc_lock_count += 1;
        if (!discovered_mutexes.contains(lock_name)) {
            std.debug.print("architecture.md documents mutex not found in production src/: {s}\n", .{lock_name});
            return error.StaleLockInDoc;
        }
    }
    var m_it = discovered_mutexes.keyIterator();
    while (m_it.next()) |k| {
        const needle = try std.fmt.allocPrint(alloc, "`{s}`", .{k.*});
        defer alloc.free(needle);
        if (std.mem.indexOf(u8, lock_table, needle) == null) {
            std.debug.print("production src/ mutex missing from architecture.md lock table: {s}\n", .{k.*});
            return error.UndocumentedMutex;
        }
    }
    try std.testing.expectEqual(discovered_mutexes.count(), doc_lock_count);
}

test "AST scanner synthetic enforcement catches aliased Mutex, extern struct Mutex, nested var, kernel32 chain, module-table tamper & DFS cycles" {
    const alloc = std.testing.allocator;
    var members: std.StringHashMap(void) = .init(alloc);
    defer {
        var it = members.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        members.deinit();
    }
    var mutexes: std.StringHashMap(void) = .init(alloc);
    defer {
        var it = mutexes.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        mutexes.deinit();
    }
    const sample: [:0]const u8 =
        \\const sc = @import("spec_constants");
        \\const Thread = std.Thread;
        \\const AliasedLock = Thread.Mutex;
        \\const Guarded = struct {
        \\    lock: std.Thread.Mutex = .{},
        \\    aliased: AliasedLock = .{},
        \\};
        \\const ExternBox = extern struct {
        \\    ext_lock: std.Thread.Mutex,
        \\};
        \\const CustomObj = struct { kernel32: u32 = 0 };
        \\const custom_obj: CustomObj = .{};
        \\const non_std_ok = custom_obj.kernel32;
        \\const prod_val = sc.live_const + @import("spec_constants").direct_const;
        \\test "inline test only" {
        \\    const Hidden = struct {
        \\        test_lock: AliasedLock = .{},
        \\        var test_only_var: usize = 0;
        \\    };
        \\    _ = Hidden.test_only_var;
        \\    _ = sc.ghost_const;
        \\}
    ;
    try scanZigSource(alloc, sample, "synthetic.zig", .{
        .out_spec_members = &members,
        .out_mutexes = &mutexes,
        .forbid_container_var = true,
        .forbid_std_kernel32 = true,
    });
    try std.testing.expect(members.contains("live_const"));
    try std.testing.expect(members.contains("direct_const"));
    try std.testing.expect(!members.contains("ghost_const"));
    try std.testing.expect(mutexes.contains("Guarded.lock"));
    try std.testing.expect(mutexes.contains("Guarded.aliased"));
    try std.testing.expect(mutexes.contains("ExternBox.ext_lock"));
    try std.testing.expectEqual(@as(usize, 3), mutexes.count());

    try std.testing.expectError(error.GlobalVarOutsideWhitelist, scanZigSource(alloc, "const Box = struct { var hidden: usize = 0; };", "synthetic.zig", .{ .forbid_container_var = true }));
    try std.testing.expectError(error.GlobalVarOutsideWhitelist, scanZigSource(alloc, "fn f() void { const Local = struct { var hidden: usize = 0; }; _ = Local.hidden; }", "synthetic.zig", .{ .forbid_container_var = true }));
    try std.testing.expectError(error.SetWindowPosOutsideBoundary, scanZigSource(alloc, "fn f() void { _ = win.SetWindowPos(null, null, 0, 0, 0, 0, 0); }", "synthetic.zig", .{ .forbid_set_window_pos = true }));
    try std.testing.expectError(error.CreateWindowExWOutsideBoundary, scanZigSource(alloc, "fn f() void { _ = win.CreateWindowExW(0, null, null, 0, 0, 0, 0, 0, null, null, null, null); }", "synthetic.zig", .{ .forbid_create_window = true }));
    try std.testing.expectError(error.DirectShowOrEnableInScreen, scanZigSource(alloc, "fn f() void { _ = win.ShowWindow(null, 0); }", "synthetic.zig", .{ .forbid_show_or_enable_window = true }));
    try std.testing.expectError(error.DirectShowOrEnableInScreen, scanZigSource(alloc, "fn f() void { _ = win.EnableWindow(null, 1); }", "synthetic.zig", .{ .forbid_show_or_enable_window = true }));
    try std.testing.expectError(error.DeepPaletteFieldAccess, scanZigSource(alloc, "fn f(app: anytype) void { _ = app.ui.palette.library.dialog; }", "synthetic.zig", .{ .forbid_deep_palette_access = true }));
    try std.testing.expectError(error.RawErrorNameInDesktopUi, scanZigSource(alloc, "fn f(e: anyerror) []const u8 { return @errorName(e); }", "synthetic.zig", .{ .forbid_error_name = true }));
    try std.testing.expectError(error.ForbiddenStdKernel32, scanZigSource(alloc, "const k = std.os.windows.kernel32;", "synthetic.zig", .{ .forbid_std_kernel32 = true }));
    try std.testing.expectError(error.ForbiddenStdKernel32, scanZigSource(alloc, "const w = std.os.windows; const k = w.kernel32;", "synthetic.zig", .{ .forbid_std_kernel32 = true }));

    // Negative test: tampering with column 2 of the module DAG table must fail strict row verification.
    const fake_specs = [_]manifest.ModuleSpec{
        .{ .id = .spec_constants, .root_source_file = "a.zig" },
        .{ .id = .domain, .root_source_file = "b.zig", .imports = &.{.spec_constants} },
    };
    const valid_table =
        \\| `spec_constants` | なし | a |
        \\| `domain` | `spec_constants` | b |
    ;
    const tampered_table =
        \\| `spec_constants` | なし | a |
        \\| `domain` | なし | b |
    ;
    try verifyModuleTable(alloc, valid_table, &fake_specs);
    try std.testing.expectError(error.ModuleTableDocDrift, verifyModuleTable(alloc, tampered_table, &fake_specs));

    // Synthetic DFS cycle check: a.zig -> b.zig -> a.zig must fail.
    var g: std.StringHashMap(std.ArrayList([]u8)) = .init(alloc);
    defer {
        var it = g.iterator();
        while (it.next()) |e| {
            for (e.value_ptr.items) |s| alloc.free(s);
            e.value_ptr.deinit(alloc);
        }
        g.deinit();
    }
    var a_deps: std.ArrayList([]u8) = .empty;
    try a_deps.append(alloc, try alloc.dupe(u8, "b.zig"));
    try g.put("a.zig", a_deps);
    var b_deps: std.ArrayList([]u8) = .empty;
    try b_deps.append(alloc, try alloc.dupe(u8, "a.zig"));
    try g.put("b.zig", b_deps);
    try std.testing.expectError(error.InternalImportCycle, detectCycles(alloc, "synthetic", &g));
}

test "documentation SSOT: toolchain.json, strict module DAG, spec_constants, JSON2 schema, UI labels, reference limits, CI cache & doc links" {
    const alloc = std.testing.allocator;
    const cwd = std.fs.cwd();

    // 0. toolchain.json is valid strict JSON and synced with CI workflow and workflow.md.
    const parsed_tc = try std.json.parseFromSlice(manifest.Toolchain, alloc, toolchain_json_raw, .{ .ignore_unknown_fields = false });
    defer parsed_tc.deinit();
    try manifest.validateToolchain(parsed_tc.value);

    const workflow_doc = try cwd.readFileAlloc(alloc, "docs/developer/workflow.md", 256 * 1024);
    defer alloc.free(workflow_doc);
    const zig_ver_needle = try std.fmt.allocPrint(alloc, "Zig {s}", .{parsed_tc.value.zig_version});
    defer alloc.free(zig_ver_needle);
    try std.testing.expect(std.mem.indexOf(u8, workflow_doc, zig_ver_needle) != null);

    const arch = try cwd.readFileAlloc(alloc, "docs/developer/architecture.md", 512 * 1024);
    defer alloc.free(arch);

    // 1. Module DAG table matches manifest.module_specs strictly row-by-row.
    const mod_table = try extractMarkedTable(arch, "<!-- modules:start -->", "<!-- modules:end -->", error.MissingModuleTableMarkers);
    try verifyModuleTable(alloc, mod_table, &manifest.module_specs);
    try std.testing.expectEqual(manifest.module_specs.len, countCodeRows(mod_table));

    // 2. spec_constants table matches src/spec_constants.zig 1-to-1 (name + evaluated value).
    const sc_table = try extractMarkedTable(arch, "<!-- spec_constants:start -->", "<!-- spec_constants:end -->", error.MissingSpecConstantsMarkers);
    const sc_decls = @typeInfo(spec_constants).@"struct".decls;
    inline for (sc_decls) |decl| {
        const val = @field(spec_constants, decl.name);
        const expected = switch (@typeInfo(@TypeOf(val))) {
            .int, .comptime_int => try std.fmt.allocPrint(alloc, "`{s} = {d}`", .{ decl.name, val }),
            .pointer => try std.fmt.allocPrint(alloc, "`{s} = \"{s}\"`", .{ decl.name, val }),
            else => @compileError("unsupported spec_constants type: " ++ decl.name),
        };
        defer alloc.free(expected);
        if (std.mem.indexOf(u8, sc_table, expected) == null) {
            std.debug.print("spec_constants mismatch in architecture.md: expected {s}\n", .{expected});
            return error.SpecConstantsDocDrift;
        }
    }
    try std.testing.expectEqual(sc_decls.len, countCodeRows(sc_table));

    // 3. Code-derived JSON2 schema keys (domain.json2_schema) all appear with exact boundaries inside architecture.md's JSON2 table.
    const json2_table = try extractMarkedTable(arch, "<!-- json2:start -->", "<!-- json2:end -->", error.MissingJson2TableMarkers);
    const key_groups = .{
        domain.json2_schema.root_keys,
        domain.json2_schema.pref_keys,
        domain.json2_schema.profile_keys,
        domain.json2_schema.item_keys,
        domain.json2_schema.reg_keys,
        domain.json2_schema.token_keys,
    };
    inline for (key_groups) |group| {
        for (group) |k| {
            const exact = try std.fmt.allocPrint(alloc, "`{s}`", .{k});
            defer alloc.free(exact);
            const with_val = try std.fmt.allocPrint(alloc, "`{s}: ", .{k});
            defer alloc.free(with_val);
            if (std.mem.indexOf(u8, json2_table, exact) == null and std.mem.indexOf(u8, json2_table, with_val) == null) {
                std.debug.print("JSON2 key missing from architecture.md table: {s}\n", .{k});
                return error.Json2DocDrift;
            }
        }
    }

    // 4. Every ui_contract.ui_labels constant appears in user docs, and removed legacy labels stay absent.
    const guide_doc = try cwd.readFileAlloc(alloc, "docs/user/guide.md", 256 * 1024);
    defer alloc.free(guide_doc);
    const maint_doc = try cwd.readFileAlloc(alloc, "docs/user/maintenance.md", 256 * 1024);
    defer alloc.free(maint_doc);
    const reactions_doc = try cwd.readFileAlloc(alloc, "docs/user/reactions.md", 256 * 1024);
    defer alloc.free(reactions_doc);
    const ref_doc = try cwd.readFileAlloc(alloc, "docs/user/reference.md", 256 * 1024);
    defer alloc.free(ref_doc);

    const user_docs = [_][]const u8{ guide_doc, maint_doc, reactions_doc, ref_doc };
    inline for (@typeInfo(ui_contract.ui_labels).@"struct".decls) |decl| {
        const label: []const u8 = @field(ui_contract.ui_labels, decl.name);
        var found = false;
        for (user_docs) |doc| {
            if (std.mem.indexOf(u8, doc, label) != null) {
                found = true;
                break;
            }
        }
        if (!found) {
            std.debug.print("ui_contract.ui_labels.{s} ({s}) missing from docs/user/*.md\n", .{ decl.name, label });
            return error.UiLabelDocDrift;
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, reactions_doc, "ボタン設定・結果…") == null);
    try std.testing.expect(std.mem.indexOf(u8, reactions_doc, "リアクションの実行結果") == null);

    // 5. User reference.md reaction choices and storage/display limits match domain.reaction & spec_constants.
    {
        var counts_buf: std.Io.Writer.Allocating = .init(alloc);
        defer counts_buf.deinit();
        for (domain.reaction.counts, 0..) |cnt, idx| {
            if (idx > 0) try counts_buf.writer.writeAll("・");
            try counts_buf.writer.print("{d}", .{cnt});
        }
        try counts_buf.writer.writeAll("回");
        try std.testing.expect(std.mem.indexOf(u8, ref_doc, counts_buf.written()) != null);

        var intervals_buf: std.Io.Writer.Allocating = .init(alloc);
        defer intervals_buf.deinit();
        for (domain.reaction.intervals, 0..) |ms, idx| {
            if (idx > 0) try intervals_buf.writer.writeAll("・");
            if (ms == 0) {
                try intervals_buf.writer.writeAll("待機なし");
            } else {
                try intervals_buf.writer.print("{d}", .{ms});
            }
        }
        try intervals_buf.writer.writeAll("ms");
        try std.testing.expect(std.mem.indexOf(u8, ref_doc, intervals_buf.written()) != null);

        const max_profiles_s = try std.fmt.allocPrint(alloc, "{d}万件", .{spec_constants.max_profiles / 10_000});
        defer alloc.free(max_profiles_s);
        const max_items_s = try std.fmt.allocPrint(alloc, "{d}万件", .{spec_constants.max_items / 10_000});
        defer alloc.free(max_items_s);
        const max_text_s = try std.fmt.allocPrint(alloc, "{d} MiB", .{spec_constants.max_text_bytes / (1024 * 1024)});
        defer alloc.free(max_text_s);
        const max_file_s = try std.fmt.allocPrint(alloc, "{d} MiB", .{spec_constants.max_file_bytes / (1024 * 1024)});
        defer alloc.free(max_file_s);
        const max_rows_s = try std.fmt.allocPrint(alloc, "{d}件", .{spec_constants.palette_max_rows});
        defer alloc.free(max_rows_s);
        for ([_][]const u8{ max_profiles_s, max_items_s, max_text_s, max_file_s, max_rows_s }) |tok| {
            try std.testing.expect(std.mem.indexOf(u8, ref_doc, tok) != null);
        }
    }

    // 6. Windows CI reads toolchain.json via ConvertFrom-Json and caches all source roots + toolchain.json.
    const ci_yml = try cwd.readFileAlloc(alloc, ".github/workflows/windows-ci.yml", 256 * 1024);
    defer alloc.free(ci_yml);
    try std.testing.expect(std.mem.indexOf(u8, ci_yml, "ConvertFrom-Json") != null);
    try std.testing.expect(std.mem.indexOf(u8, ci_yml, "'toolchain.json'") != null);
    try std.testing.expect(std.mem.indexOf(u8, ci_yml, "Get-Content -Raw -LiteralPath 'tools/manifest.zig'") == null);
    for (manifest.source_roots) |root| {
        const pat = try std.fmt.allocPrint(alloc, "{s}/**/*.zig", .{root});
        defer alloc.free(pat);
        try std.testing.expect(std.mem.indexOf(u8, ci_yml, pat) != null);
    }

    // 7. UI design contract (docs/developer/ui_design.md) structured tables match manifest.desktop_screen_files
    //    and desktop_core.ui_state.FeedbackState fields 1-to-1.
    {
        const ui_doc = try cwd.readFileAlloc(alloc, "docs/developer/ui_design.md", 256 * 1024);
        defer alloc.free(ui_doc);

        const screens_table = try extractMarkedTable(ui_doc, "<!-- ui_screens:start -->", "<!-- ui_screens:end -->", error.MissingUiScreensMarkers);
        var screen_row_count: usize = 0;
        var screen_lines = std.mem.splitScalar(u8, screens_table, '\n');
        while (screen_lines.next()) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, trimmed, "| [")) screen_row_count += 1;
        }
        for (manifest.desktop_screen_files) |screen_file| {
            const needle = try std.fmt.allocPrint(alloc, "[{s}](../../src/desktop/{s})", .{ screen_file, screen_file });
            defer alloc.free(needle);
            if (std.mem.indexOf(u8, screens_table, needle) == null) {
                std.debug.print("ui_design.md ui_screens table missing {s}\n", .{screen_file});
                return error.UiDesignDocDrift;
            }
        }
        try std.testing.expectEqual(manifest.desktop_screen_files.len, screen_row_count);

        const fb_table = try extractMarkedTable(ui_doc, "<!-- feedback_priority:start -->", "<!-- feedback_priority:end -->", error.MissingFeedbackPriorityMarkers);
        const fb_fields = @typeInfo(desktop_core.ui_state.FeedbackState).@"struct".fields;
        var fb_row_count: usize = 0;
        var fb_lines = std.mem.splitScalar(u8, fb_table, '\n');
        while (fb_lines.next()) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r");
            if (!std.mem.startsWith(u8, trimmed, "| ") or std.mem.startsWith(u8, trimmed, "| 表示先") or std.mem.startsWith(u8, trimmed, "|---")) continue;
            fb_row_count += 1;
        }
        inline for (fb_fields) |field| {
            const needle = try std.fmt.allocPrint(alloc, "`{s}`", .{field.name});
            defer alloc.free(needle);
            if (std.mem.indexOf(u8, fb_table, needle) == null) {
                std.debug.print("ui_design.md feedback_priority table missing FeedbackState.{s}\n", .{field.name});
                return error.UiDesignDocDrift;
            }
        }
        try std.testing.expectEqual(fb_fields.len, fb_row_count);
    }

    // 8. All relative Markdown links in README.md and docs/**/*.md point to existing files/directories.
    var md_files: std.ArrayList([]u8) = .empty;
    defer {
        for (md_files.items) |p| alloc.free(p);
        md_files.deinit(alloc);
    }
    try md_files.append(alloc, try alloc.dupe(u8, "README.md"));
    var docs_dir = try cwd.openDir("docs", .{ .iterate = true, .no_follow = true });
    defer docs_dir.close();
    var walk = try docs_dir.walk(alloc);
    defer walk.deinit();
    while (try walk.next()) |entry| {
        if (entry.kind == .file and std.mem.eql(u8, std.fs.path.extension(entry.basename), ".md")) {
            const rel = try std.fmt.allocPrint(alloc, "docs/{s}", .{entry.path});
            std.mem.replaceScalar(u8, rel, '\\', '/');
            try md_files.append(alloc, rel);
        }
    }
    for (md_files.items) |md_path| {
        const content = try cwd.readFileAlloc(alloc, md_path, 512 * 1024);
        defer alloc.free(content);
        const base_dir = std.fs.path.dirname(md_path) orelse ".";
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, content, pos, "](")) |open_idx| {
            const url_start = open_idx + 2;
            const url_end = std.mem.indexOfScalarPos(u8, content, url_start, ')') orelse break;
            pos = url_end + 1;
            const target = content[url_start..url_end];
            if (target.len == 0 or target[0] == '#' or std.mem.startsWith(u8, target, "http://") or std.mem.startsWith(u8, target, "https://")) continue;
            const path_only = if (std.mem.indexOfScalar(u8, target, '#')) |hash| target[0..hash] else target;
            if (path_only.len == 0) continue;
            const resolved = try std.fs.path.resolve(alloc, &.{ base_dir, path_only });
            defer alloc.free(resolved);
            cwd.access(resolved, .{}) catch {
                std.debug.print("broken relative link in {s}: {s} -> {s}\n", .{ md_path, target, resolved });
                return error.BrokenDocLink;
            };
        }
    }
}
