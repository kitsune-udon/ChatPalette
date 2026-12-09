//! Executable architecture specification and documentation SSOT verification suite.
//! Executed via `zig build check-arch` (zero Win32 libs; also wired into `test-headless` and `ci`).
//! Uses true `std.zig.Ast` node traversal over all repository `.zig` sources (including `build.zig`),
//! DFS cycle detection, `src/win32/` star-topology enforcement, live `OrderedMutex(N)` <-> `architecture.md`
//! lock-table 1-to-1 level verification, `toolchain.json` validation, and strict code-derived JSON2/UI/module contracts.
const std = @import("std");
const manifest = @import("manifest.zig");
const spec_constants = @import("spec_constants");
const domain = @import("domain");
const desktop_core = @import("desktop_core");
const ui_contract = @import("ui_contract");

const toolchain_json_raw = @embedFile("toolchain_json");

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

const MutexKind = union(enum) {
    raw,
    ordered: u8,
};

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
    out_mutexes: ?*std.StringHashMap(MutexKind) = null,
    out_has_test_decl: ?*bool = null,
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

fn isOrderedMutexCallee(
    ast: *const std.zig.Ast,
    node: std.zig.Ast.Node.Index,
    aliases: *const std.StringHashMap(std.zig.Ast.Node.Index),
    depth: u8,
) bool {
    if (depth > 8) return false;
    return switch (ast.nodeTag(node)) {
        .identifier => {
            const ident = ast.tokenSlice(ast.nodeMainToken(node));
            if (aliases.get(ident)) |target| {
                return isOrderedMutexCallee(ast, target, aliases, depth + 1);
            }
            return std.mem.eql(u8, ident, "OrderedMutex");
        },
        .field_access => {
            const field_tok = ast.nodeData(node).node_and_token[1];
            return std.mem.eql(u8, ast.tokenSlice(field_tok), "OrderedMutex");
        },
        else => false,
    };
}

fn mutexTypeKind(
    ast: *const std.zig.Ast,
    node: std.zig.Ast.Node.Index,
    aliases: *const std.StringHashMap(std.zig.Ast.Node.Index),
    depth: u8,
) ?MutexKind {
    if (depth > 8) return null;
    return switch (ast.nodeTag(node)) {
        .optional_type => mutexTypeKind(ast, ast.nodeData(node).node, aliases, depth + 1),
        .array_type => mutexTypeKind(ast, ast.nodeData(node).node_and_node[1], aliases, depth + 1),
        .array_type_sentinel => mutexTypeKind(ast, ast.arrayTypeSentinel(node).ast.elem_type, aliases, depth + 1),
        .field_access => if (resolvesToChain(ast, node, &.{ "std", "Thread", "Mutex" }, aliases, depth)) .raw else null,
        .call_one, .call_one_comma, .call, .call_comma => {
            var cbuf: [1]std.zig.Ast.Node.Index = undefined;
            const call = ast.fullCall(&cbuf, node) orelse return null;
            if (!isOrderedMutexCallee(ast, call.ast.fn_expr, aliases, depth + 1)) return null;
            if (call.ast.params.len != 1 or ast.nodeTag(call.ast.params[0]) != .number_literal) return null;
            const raw_num = ast.tokenSlice(ast.nodeMainToken(call.ast.params[0]));
            const level = std.fmt.parseInt(u8, raw_num, 10) catch return null;
            return .{ .ordered = level };
        },
        .identifier => {
            const ident = ast.tokenSlice(ast.nodeMainToken(node));
            if (aliases.get(ident)) |target| return mutexTypeKind(ast, target, aliases, depth + 1);
            return null;
        },
        else => null,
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
    mutexes: *std.StringHashMap(MutexKind),
    rel: []const u8,
    owner: []const u8,
    field_name: []const u8,
    kind: MutexKind,
) !void {
    const full = if (owner.len != 0)
        try std.fmt.allocPrint(alloc, "{s}.{s}", .{ owner, field_name })
    else
        try alloc.dupe(u8, field_name);
    if (mutexes.contains(full)) {
        std.debug.print("duplicate mutex declaration name '{s}' in {s}\n", .{ full, rel });
        alloc.free(full);
        return error.DuplicateMutexName;
    }
    try mutexes.put(full, kind);
}

fn checkForbiddenSymbol(rules: ScanRules, rel: []const u8, in_test: bool, sym: []const u8) !void {
    if (rules.forbid_terminate_thread and std.mem.eql(u8, sym, "TerminateThread")) {
        std.debug.print("forbidden TerminateThread in {s}\n", .{rel});
        return error.ForbiddenTerminateThread;
    }
    if (rules.forbid_suspend_thread and std.mem.eql(u8, sym, "SuspendThread")) {
        std.debug.print("forbidden SuspendThread in {s}\n", .{rel});
        return error.ForbiddenSuspendThread;
    }
    if (in_test) return;
    if (rules.forbid_move_window and std.mem.eql(u8, sym, "MoveWindow")) {
        std.debug.print("MoveWindow outside viewport.zig in {s}\n", .{rel});
        return error.MoveWindowOutsideViewport;
    }
    if (rules.forbid_set_window_pos and std.mem.eql(u8, sym, "SetWindowPos")) {
        std.debug.print("SetWindowPos outside src/desktop/win.zig in {s}\n", .{rel});
        return error.SetWindowPosOutsideBoundary;
    }
    if (rules.forbid_c_allocator and std.mem.eql(u8, sym, "c_allocator")) {
        std.debug.print("forbidden c_allocator in {s}\n", .{rel});
        return error.ForbiddenCAllocator;
    }
    if (rules.forbid_create_window and std.mem.eql(u8, sym, "CreateWindowExW")) {
        std.debug.print("CreateWindowExW outside src/desktop/{{win,window_shell,main}}.zig in {s}\n", .{rel});
        return error.CreateWindowExWOutsideBoundary;
    }
    if (rules.forbid_show_or_enable_window and
        (std.mem.eql(u8, sym, "ShowWindow") or std.mem.eql(u8, sym, "EnableWindow")))
    {
        std.debug.print("direct {s} in desktop screen file {s} (use window_shell/modal_shell helpers)\n", .{ sym, rel });
        return error.DirectShowOrEnableInScreen;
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
            if (rules.out_has_test_decl) |flag| flag.* = true;
            const first = ast.firstToken(node);
            const last = ast.lastToken(node);
            @memset(tok_in_test[first .. last + 1], true);
        }
    }

    // Pass 1 (AST declarations):
    // - Map container nodes to their enclosing const names across production scope.
    // - Record `const_aliases` and `spec_aliases` ONLY from file-root declarations (`ast.rootDecls()`)
    //   so function-local `const` shadowing can never blind file-level type/module resolution.
    var container_names: std.AutoHashMap(u32, []const u8) = .init(alloc);
    defer container_names.deinit();
    var const_aliases: std.StringHashMap(std.zig.Ast.Node.Index) = .init(alloc);
    defer const_aliases.deinit();
    var spec_aliases: std.StringHashMap(void) = .init(alloc);
    defer spec_aliases.deinit();

    for (1..node_count) |raw_idx| {
        const node: std.zig.Ast.Node.Index = @enumFromInt(raw_idx);
        if (tok_in_test[ast.nodeMainToken(node)]) continue;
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
                    }
                }
            }
        }
    }
    for (ast.rootDecls()) |root_decl| {
        if (tok_in_test[ast.nodeMainToken(root_decl)]) continue;
        if (ast.fullVarDecl(root_decl)) |vd| {
            if (ast.tokenTag(vd.ast.mut_token) == .keyword_const) {
                const name_tok = vd.ast.mut_token + 1;
                if (name_tok < token_tags.len and token_tags[name_tok] == .identifier) {
                    const decl_name = ast.tokenSlice(name_tok);
                    if (vd.ast.init_node.unwrap()) |init_node| {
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

    // Pass 2 (AST containers): enforce container-scope `var` prohibition and discover production mutex fields/vars
    // (including inferred-type `var m = std.Thread.Mutex{}` / `OrderedMutex(N){}`).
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
                        const detected_kind: ?MutexKind = if (vd.ast.type_node.unwrap()) |type_node|
                            mutexTypeKind(&ast, type_node, &const_aliases, 0)
                        else if (vd.ast.init_node.unwrap()) |init_node| blk: {
                            var sbuf: [2]std.zig.Ast.Node.Index = undefined;
                            if (ast.fullStructInit(&sbuf, init_node)) |si| {
                                if (si.ast.type_expr.unwrap()) |type_expr| {
                                    break :blk mutexTypeKind(&ast, type_expr, &const_aliases, 0);
                                }
                            }
                            break :blk null;
                        } else null;
                        if (detected_kind) |kind| {
                            const name_tok = vd.ast.mut_token + 1;
                            if (name_tok < token_tags.len and token_tags[name_tok] == .identifier) {
                                try recordMutex(alloc, mutexes, rel, owner_name, ast.tokenSlice(name_tok), kind);
                            }
                        }
                    }
                }
            } else if (rules.out_mutexes) |mutexes| {
                if (ast.fullContainerField(member)) |cf| {
                    if (!cf.ast.tuple_like) {
                        if (cf.ast.type_expr.unwrap()) |type_expr| {
                            if (mutexTypeKind(&ast, type_expr, &const_aliases, 0)) |kind| {
                                try recordMutex(alloc, mutexes, rel, owner_name, ast.tokenSlice(cf.ast.main_token), kind);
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
                try checkForbiddenSymbol(rules, rel, in_test, field_name);
                if (!in_test) {
                    if (rules.forbid_std_kernel32 and std.mem.eql(u8, field_name, "kernel32") and
                        resolvesToChain(&ast, lhs, &.{ "std", "os", "windows" }, &const_aliases, 0))
                    {
                        std.debug.print("forbidden std.os.windows.kernel32 in {s}\n", .{rel});
                        return error.ForbiddenStdKernel32;
                    }
                    if (rules.forbid_raw_rgb and std.mem.eql(u8, field_name, "rgb")) {
                        std.debug.print("raw rgb() color literal outside desktop_core.ui_tokens / win.zig in {s}\n", .{rel});
                        return error.RawRgbOutsideTokens;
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
                try checkForbiddenSymbol(rules, rel, in_test, ast.tokenSlice(main_tok));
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

/// Strictly validates the Markdown lock hierarchy table row-by-row against discovered production mutexes.
/// Every production mutex must use `OrderedMutex(N)` and match column 1 (`1`..`7` or `独立葉` -> `0`) 1-to-1.
fn verifyLockTable(
    alloc: std.mem.Allocator,
    lock_table: []const u8,
    discovered: *const std.StringHashMap(MutexKind),
) !void {
    var seen_doc: std.StringHashMap(void) = .init(alloc);
    defer seen_doc.deinit();

    var lock_lines = std.mem.splitScalar(u8, lock_table, '\n');
    while (lock_lines.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "| ") or std.mem.startsWith(u8, trimmed, "| 順序") or std.mem.startsWith(u8, trimmed, "|---")) continue;

        var cols = std.mem.splitScalar(u8, trimmed[1..], '|');
        const col_order = std.mem.trim(u8, cols.next() orelse return error.LockTableDocDrift, " \t");
        const col_lock = std.mem.trim(u8, cols.next() orelse return error.LockTableDocDrift, " \t");
        if (col_lock.len < 3 or col_lock[0] != '`' or col_lock[col_lock.len - 1] != '`') return error.LockTableDocDrift;
        const lock_name = col_lock[1 .. col_lock.len - 1];

        const expected_level: u8 = if (std.mem.eql(u8, col_order, "独立葉"))
            0
        else blk: {
            const parsed = std.fmt.parseInt(u8, col_order, 10) catch return error.LockTableDocDrift;
            if (parsed == 0 or parsed > 7) return error.LockTableDocDrift;
            break :blk parsed;
        };

        if (seen_doc.contains(lock_name)) return error.LockTableDocDrift;
        try seen_doc.put(lock_name, {});

        const kind = discovered.get(lock_name) orelse {
            std.debug.print("architecture.md documents mutex not found in production src/: {s}\n", .{lock_name});
            return error.StaleLockInDoc;
        };
        switch (kind) {
            .raw => {
                std.debug.print("production src/ mutex must use OrderedMutex(N): {s}\n", .{lock_name});
                return error.UnorderedMutexInProd;
            },
            .ordered => |actual_level| {
                if (actual_level != expected_level) {
                    std.debug.print("lock level mismatch for {s}: code=OrderedMutex({d}) doc={d}\n", .{ lock_name, actual_level, expected_level });
                    return error.LockOrderMismatch;
                }
            },
        }
    }

    var it = discovered.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == .raw) {
            std.debug.print("production src/ mutex must use OrderedMutex(N): {s}\n", .{entry.key_ptr.*});
            return error.UnorderedMutexInProd;
        }
        if (!seen_doc.contains(entry.key_ptr.*)) {
            std.debug.print("production src/ mutex missing from architecture.md lock table: {s}\n", .{entry.key_ptr.*});
            return error.UndocumentedMutex;
        }
    }
    try std.testing.expectEqual(discovered.count(), seen_doc.count());
}

/// Strictly validates the JSON 2 table row-by-row so each object's keys appear in that exact row.
fn verifyJson2Table(alloc: std.mem.Allocator, json2_table: []const u8) !void {
    const RowSpec = struct {
        label: []const u8,
        keys: []const []const u8,
    };
    const row_specs = [_]RowSpec{
        .{ .label = "ルート", .keys = &domain.json2_schema.root_keys },
        .{ .label = "配信者", .keys = &domain.json2_schema.profile_keys },
        .{ .label = "弾幕", .keys = &domain.json2_schema.item_keys },
        .{ .label = "共通設定", .keys = &domain.json2_schema.pref_keys },
        .{ .label = "ボタン登録", .keys = &domain.json2_schema.reg_keys },
        .{ .label = "ボタン登録", .keys = &domain.json2_schema.token_keys },
    };

    var rows: std.StringHashMap([]const u8) = .init(alloc);
    defer rows.deinit();
    var lines = std.mem.splitScalar(u8, json2_table, '\n');
    while (lines.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "| ") or std.mem.startsWith(u8, trimmed, "| JSON 2") or std.mem.startsWith(u8, trimmed, "|---")) continue;
        var cols = std.mem.splitScalar(u8, trimmed[1..], '|');
        const label = std.mem.trim(u8, cols.next() orelse return error.Json2DocDrift, " \t");
        const body = std.mem.trim(u8, cols.next() orelse return error.Json2DocDrift, " \t");
        try rows.put(label, body);
    }

    for (row_specs) |spec| {
        const body = rows.get(spec.label) orelse {
            std.debug.print("JSON2 row missing from architecture.md table: {s}\n", .{spec.label});
            return error.Json2DocDrift;
        };
        for (spec.keys) |k| {
            const exact = try std.fmt.allocPrint(alloc, "`{s}`", .{k});
            defer alloc.free(exact);
            const with_val = try std.fmt.allocPrint(alloc, "`{s}: ", .{k});
            defer alloc.free(with_val);
            if (std.mem.indexOf(u8, body, exact) == null and std.mem.indexOf(u8, body, with_val) == null) {
                std.debug.print("JSON2 key missing from row '{s}' in architecture.md: {s}\n", .{ spec.label, k });
                return error.Json2DocDrift;
            }
        }
    }
    const keys_row = rows.get("キー") orelse return error.Json2DocDrift;
    const action_count_str = try std.fmt.allocPrint(alloc, "{d}", .{spec_constants.shortcut_action_count});
    defer alloc.free(action_count_str);
    if (std.mem.indexOf(u8, keys_row, "`chat_send`") == null or std.mem.indexOf(u8, keys_row, action_count_str) == null) {
        return error.Json2DocDrift;
    }
    // Reject undocumented or stray extra rows in the JSON 2 object table.
    if (rows.count() != 6) return error.Json2DocDrift;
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

fn owningNamedModule(rel: []const u8) ?manifest.ModuleImport {
    inline for (manifest.module_specs) |spec| {
        if (std.mem.eql(u8, rel, spec.root_source_file)) return spec.id;
    }
    if (std.mem.startsWith(u8, rel, "src/win32/")) return .win_abi_core;
    if (std.mem.startsWith(u8, rel, "src/domain/")) return .domain;
    if (std.mem.startsWith(u8, rel, "src/desktop_core/")) return .desktop_core;
    if (std.mem.startsWith(u8, rel, "src/storage/")) return .storage;
    if (std.mem.startsWith(u8, rel, "src/worker/")) return .worker;
    if (std.mem.startsWith(u8, rel, "src/desktop/")) return .desktop;
    return null;
}

fn namedModuleHasUnitTest(mod: manifest.ModuleImport) bool {
    inline for (manifest.unit_test_specs) |spec| {
        switch (spec.module) {
            .reuse => |id| if (id == mod) return true,
            .tools_cli => if (mod == .tool_support) return true,
            .composite => {},
        }
    }
    return false;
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

    var discovered_mutexes: std.StringHashMap(MutexKind) = .init(alloc);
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
                    if (rel.len > dag_dir.len and std.mem.startsWith(u8, rel, dag_dir) and rel[dag_dir.len] == '/') {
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

            const is_prod_tools = std.mem.startsWith(u8, rel, "tools/") and !is_test_src;
            var has_test_decl = false;
            try scanZigSource(alloc, bytes_z, rel, .{
                .allow_extern = containsStr(&manifest.allowed_extern_files, rel),
                .forbid_cimport = true,
                .forbid_terminate_thread = std.mem.startsWith(u8, rel, "src/"),
                .forbid_move_window = is_prod_desktop and !containsStr(&manifest.allowed_move_window_files, rel),
                .forbid_set_window_pos = is_prod_desktop and !containsStr(&manifest.allowed_set_window_pos_files, rel),
                .forbid_std_kernel32 = std.mem.startsWith(u8, rel, "src/") or std.mem.startsWith(u8, rel, "tools/"),
                .forbid_container_var = (is_prod_src or is_prod_tools or is_external_test) and !containsStr(&manifest.allowed_global_var_files, rel),
                .forbid_c_allocator = (std.mem.startsWith(u8, rel, "tools/") and !containsStr(&manifest.allowed_tools_c_allocator_files, rel)) or
                    (is_prod_src and !containsStr(&manifest.allowed_src_c_allocator_files, rel)),
                .forbid_suspend_thread = std.mem.eql(u8, rel, "tests/integration/browser_fixture.zig") or
                    std.mem.startsWith(u8, rel, "tests/integration/browser_fixture/"),
                .forbid_raw_rgb = is_prod_desktop and !containsStr(&manifest.allowed_raw_rgb_files, rel),
                .forbid_create_window = is_prod_desktop and !containsStr(&manifest.allowed_create_window_files, rel),
                .forbid_show_or_enable_window = is_prod_desktop and containsStr(&manifest.desktop_screen_files, entry.basename),
                .forbid_deep_palette_access = is_prod_desktop and
                    (std.mem.startsWith(u8, entry.basename, "app_") or std.mem.eql(u8, entry.basename, "main.zig")),
                .forbid_error_name = is_prod_desktop and !containsStr(&manifest.allowed_error_name_files, rel),
                .out_spec_members = if (is_prod_src and !std.mem.eql(u8, rel, "src/spec_constants.zig")) &referenced_spec else null,
                .out_local_imports = if (graph_idx != null or is_win32_slice) &local_imports else null,
                .out_mutexes = if (is_prod_src and !std.mem.eql(u8, rel, "src/win32/sync.zig")) &discovered_mutexes else null,
                .out_has_test_decl = &has_test_decl,
            });
            if (has_test_decl) {
                if (owningNamedModule(rel)) |mod| {
                    if (!namedModuleHasUnitTest(mod)) {
                        std.debug.print("orphaned test_decl in {s}: named module '{s}' is missing from manifest.unit_test_specs\n", .{ rel, @tagName(mod) });
                        return error.OrphanedModuleTests;
                    }
                }
            }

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
                    if (containsStr(&manifest.palette_tab_files, entry.basename) or
                        containsStr(&manifest.palette_danmaku_helper_files, entry.basename))
                    {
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
                const dag_rel = rel[manifest.dag_checked_dirs[idx].len + 1 ..];
                const key = try alloc.dupe(u8, dag_rel);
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

    // 3. Live `OrderedMutex(N)` declarations in production `src/` must match architecture.md `<!-- locks -->` 1-to-1 (name + level).
    const arch_bytes = try cwd.readFileAlloc(alloc, "docs/developer/architecture.md", 512 * 1024);
    defer alloc.free(arch_bytes);
    const lock_table = try extractMarkedTable(arch_bytes, "<!-- locks:start -->", "<!-- locks:end -->", error.MissingLockTableMarkers);
    try verifyLockTable(alloc, lock_table, &discovered_mutexes);
}

test "AST scanner synthetic enforcement catches OrderedMutex, raw Mutex, nested var, kernel32 chain, lock/module/json2 table tamper & DFS cycles" {
    const alloc = std.testing.allocator;
    var members: std.StringHashMap(void) = .init(alloc);
    defer {
        var it = members.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        members.deinit();
    }
    var mutexes: std.StringHashMap(MutexKind) = .init(alloc);
    defer {
        var it = mutexes.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        mutexes.deinit();
    }
    const sample: [:0]const u8 =
        \\const sc = @import("spec_constants");
        \\const Thread = std.Thread;
        \\const AliasedLock = Thread.Mutex;
        \\const OrderedMutex = core.sync.OrderedMutex;
        \\const Guarded = struct {
        \\    lock: std.Thread.Mutex = .{},
        \\    aliased: AliasedLock = .{},
        \\    ordered: OrderedMutex(2) = .{},
        \\    qualified: core.sync.OrderedMutex(0) = .{},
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
    try std.testing.expectEqual(@as(?MutexKind, .raw), mutexes.get("Guarded.lock"));
    try std.testing.expectEqual(@as(?MutexKind, .raw), mutexes.get("Guarded.aliased"));
    try std.testing.expectEqual(@as(?MutexKind, .{ .ordered = 2 }), mutexes.get("Guarded.ordered"));
    try std.testing.expectEqual(@as(?MutexKind, .{ .ordered = 0 }), mutexes.get("Guarded.qualified"));
    try std.testing.expectEqual(@as(?MutexKind, .raw), mutexes.get("ExternBox.ext_lock"));
    try std.testing.expectEqual(@as(usize, 5), mutexes.count());

    // Function-local `const` shadowing must NOT blind file-level alias resolution, and inferred-type
    // `var m = std.Thread.Mutex{}` must be caught (with duplicate mutex names rejected).
    {
        var inferred: std.StringHashMap(MutexKind) = .init(alloc);
        defer {
            var it = inferred.keyIterator();
            while (it.next()) |k| alloc.free(k.*);
            inferred.deinit();
        }
        const shadowed_src: [:0]const u8 =
            \\const M = std.Thread.Mutex;
            \\fn decoy() void { const M = u32; _ = M; }
            \\var inferred_m = M{};
        ;
        try scanZigSource(alloc, shadowed_src, "synthetic.zig", .{ .out_mutexes = &inferred });
        try std.testing.expectEqual(@as(?MutexKind, .raw), inferred.get("inferred_m"));
        try std.testing.expectError(
            error.DuplicateMutexName,
            scanZigSource(alloc, "var inferred_m = std.Thread.Mutex{};", "synthetic2.zig", .{ .out_mutexes = &inferred }),
        );
    }

    // Negative tests for lock-table level & raw-mutex verification.
    var ordered_only: std.StringHashMap(MutexKind) = .init(alloc);
    defer ordered_only.deinit();
    try ordered_only.put("A.m", .{ .ordered = 2 });
    try ordered_only.put("B.m", .{ .ordered = 0 });
    try verifyLockTable(alloc, "| 順序 | ロック | 説明 |\n|---|---|---|\n| 2 | `A.m` | a |\n| 独立葉 | `B.m` | b |\n", &ordered_only);
    try std.testing.expectError(error.LockOrderMismatch, verifyLockTable(alloc, "| 順序 | ロック | 説明 |\n|---|---|---|\n| 1 | `A.m` | a |\n| 独立葉 | `B.m` | b |\n", &ordered_only));
    try ordered_only.put("C.raw", .raw);
    try std.testing.expectError(error.UnorderedMutexInProd, verifyLockTable(alloc, "| 順序 | ロック | 説明 |\n|---|---|---|\n| 2 | `A.m` | a |\n| 独立葉 | `B.m` | b |\n| 3 | `C.raw` | c |\n", &ordered_only));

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

    // Negative test: dropping `id` from `弾幕` row fails even though `id` exists in `配信者` row.
    const tampered_json2 =
        \\| JSON 2 オブジェクト | 必須項目 |
        \\|---|---|
        \\| ルート | `format: "ChatPalette"`、`version: 2`、`profiles`、`sharedItems`、`preferences`、`reactionRegistrations` |
        \\| 配信者 | `id`、`name`、`channel`、`items` |
        \\| 弾幕 | `name`、`text`、`slot` |
        \\| 共通設定 | `inputProfileId`、`autoMode`、`reactionKind`、`reactionCount`、`reactionIntervalMs`、`shortcutKeys` |
        \\| キー | `chat_send` を含む全 11 操作 |
        \\| ボタン登録 | `browser`、`tokens`、`name`、`id`、`class`、`type`、`groupClass`、`groupId` |
    ;
    try std.testing.expectError(error.Json2DocDrift, verifyJson2Table(alloc, tampered_json2));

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
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cwd = std.fs.cwd();

    // 0. toolchain.json is valid strict JSON and synced with CI workflow and workflow.md.
    const parsed_tc = try std.json.parseFromSlice(manifest.Toolchain, alloc, toolchain_json_raw, .{ .ignore_unknown_fields = false });
    try manifest.validateToolchain(parsed_tc.value);

    const workflow_doc = try cwd.readFileAlloc(alloc, "docs/developer/workflow.md", 256 * 1024);
    const zig_ver_needle = try std.fmt.allocPrint(alloc, "Zig {s}", .{parsed_tc.value.zig_version});
    try std.testing.expect(std.mem.indexOf(u8, workflow_doc, zig_ver_needle) != null);

    const arch = try cwd.readFileAlloc(alloc, "docs/developer/architecture.md", 512 * 1024);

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
        if (std.mem.indexOf(u8, sc_table, expected) == null) {
            std.debug.print("spec_constants mismatch in architecture.md: expected {s}\n", .{expected});
            return error.SpecConstantsDocDrift;
        }
    }
    try std.testing.expectEqual(sc_decls.len, countCodeRows(sc_table));

    // 3. Code-derived JSON2 schema keys (domain.json2_schema) match architecture.md's JSON2 table row-by-row.
    const json2_table = try extractMarkedTable(arch, "<!-- json2:start -->", "<!-- json2:end -->", error.MissingJson2TableMarkers);
    try verifyJson2Table(alloc, json2_table);

    // 4. Every ui_contract.ui_labels constant appears in user docs.
    const guide_doc = try cwd.readFileAlloc(alloc, "docs/user/guide.md", 256 * 1024);
    const maint_doc = try cwd.readFileAlloc(alloc, "docs/user/maintenance.md", 256 * 1024);
    const reactions_doc = try cwd.readFileAlloc(alloc, "docs/user/reactions.md", 256 * 1024);
    const ref_doc = try cwd.readFileAlloc(alloc, "docs/user/reference.md", 256 * 1024);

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

    // 5. User reference.md reaction choices and storage/display limits match domain.reaction & spec_constants.
    {
        var counts_buf: std.Io.Writer.Allocating = .init(alloc);
        for (domain.reaction.counts, 0..) |cnt, idx| {
            if (idx > 0) try counts_buf.writer.writeAll("・");
            try counts_buf.writer.print("{d}", .{cnt});
        }
        try counts_buf.writer.writeAll("回");
        try std.testing.expect(std.mem.indexOf(u8, ref_doc, counts_buf.written()) != null);

        var intervals_buf: std.Io.Writer.Allocating = .init(alloc);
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

        try std.testing.expectEqual(@as(usize, 0), spec_constants.max_profiles % 10_000);
        try std.testing.expectEqual(@as(usize, 0), spec_constants.max_items % 10_000);
        try std.testing.expectEqual(@as(usize, 0), spec_constants.max_text_bytes % (1024 * 1024));
        try std.testing.expectEqual(@as(usize, 0), spec_constants.max_file_bytes % (1024 * 1024));
        for ([_][]const u8{
            try std.fmt.allocPrint(alloc, "{d}万件", .{spec_constants.max_profiles / 10_000}),
            try std.fmt.allocPrint(alloc, "{d}万件", .{spec_constants.max_items / 10_000}),
            try std.fmt.allocPrint(alloc, "{d} MiB", .{spec_constants.max_text_bytes / (1024 * 1024)}),
            try std.fmt.allocPrint(alloc, "{d} MiB", .{spec_constants.max_file_bytes / (1024 * 1024)}),
            try std.fmt.allocPrint(alloc, "{d}件", .{spec_constants.palette_max_rows}),
        }) |tok| {
            try std.testing.expect(std.mem.indexOf(u8, ref_doc, tok) != null);
        }
    }

    // 6. Windows CI reads toolchain.json via ConvertFrom-Json and caches all source roots + toolchain.json.
    const ci_yml = try cwd.readFileAlloc(alloc, ".github/workflows/windows-ci.yml", 256 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, ci_yml, "ConvertFrom-Json") != null);
    try std.testing.expect(std.mem.indexOf(u8, ci_yml, "'toolchain.json'") != null);
    for (manifest.source_roots) |root| {
        const pat = try std.fmt.allocPrint(alloc, "{s}/**/*.zig", .{root});
        try std.testing.expect(std.mem.indexOf(u8, ci_yml, pat) != null);
    }

    // 7. UI design contract (docs/developer/ui_design.md) structured tables match manifest.desktop_screen_files
    //    and desktop_core.ui_state.FeedbackState fields 1-to-1.
    {
        const ui_doc = try cwd.readFileAlloc(alloc, "docs/developer/ui_design.md", 256 * 1024);

        const screens_table = try extractMarkedTable(ui_doc, "<!-- ui_screens:start -->", "<!-- ui_screens:end -->", error.MissingUiScreensMarkers);
        var screen_row_count: usize = 0;
        var screen_lines = std.mem.splitScalar(u8, screens_table, '\n');
        while (screen_lines.next()) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, trimmed, "| [")) screen_row_count += 1;
        }
        for (manifest.desktop_screen_files) |screen_file| {
            const needle = try std.fmt.allocPrint(alloc, "[{s}](../../src/desktop/{s})", .{ screen_file, screen_file });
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
            if (std.mem.indexOf(u8, fb_table, needle) == null) {
                std.debug.print("ui_design.md feedback_priority table missing FeedbackState.{s}\n", .{field.name});
                return error.UiDesignDocDrift;
            }
        }
        try std.testing.expectEqual(fb_fields.len, fb_row_count);
    }

    // 8. All relative Markdown links in README.md and docs/**/*.md point to existing files/directories
    //    (skipping fenced code blocks and inline code spans).
    var md_files: std.ArrayList([]const u8) = .empty;
    try md_files.append(alloc, "README.md");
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
        const base_dir = std.fs.path.dirname(md_path) orelse ".";
        var in_fence = false;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw_line| {
            const trimmed = std.mem.trimLeft(u8, raw_line, " \t");
            if (std.mem.startsWith(u8, trimmed, "```")) {
                in_fence = !in_fence;
                continue;
            }
            if (in_fence) continue;
            var in_code = false;
            var pos: usize = 0;
            while (pos < raw_line.len) {
                if (raw_line[pos] == '`') {
                    in_code = !in_code;
                    pos += 1;
                    continue;
                }
                if (!in_code and pos + 1 < raw_line.len and raw_line[pos] == ']' and raw_line[pos + 1] == '(') {
                    const url_start = pos + 2;
                    const url_end = std.mem.indexOfScalarPos(u8, raw_line, url_start, ')') orelse break;
                    pos = url_end + 1;
                    const target = raw_line[url_start..url_end];
                    if (target.len == 0 or target[0] == '#' or std.mem.startsWith(u8, target, "http://") or std.mem.startsWith(u8, target, "https://")) continue;
                    const path_only = if (std.mem.indexOfScalar(u8, target, '#')) |hash| target[0..hash] else target;
                    if (path_only.len == 0) continue;
                    const resolved = try std.fs.path.resolve(alloc, &.{ base_dir, path_only });
                    cwd.access(resolved, .{}) catch {
                        std.debug.print("broken relative link in {s}: {s} -> {s}\n", .{ md_path, target, resolved });
                        return error.BrokenDocLink;
                    };
                    continue;
                }
                pos += 1;
            }
        }
    }
}
