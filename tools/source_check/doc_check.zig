//! Documentation link/heading integrity checks and comptime `spec_constants` SSOT verification.
const std = @import("std");
const manifest = @import("../manifest.zig");
const spec_constants = @import("spec_constants");
const common = @import("common.zig");
const legacy_check = @import("legacy_check.zig");
const Diag = common.Diag;

pub const LinkScope = enum { repo, snapshot, packaged };

fn isExtraSourceFile(path: []const u8) bool {
    for (manifest.extra_source_files) |item| {
        if (std.mem.eql(u8, path, item)) return true;
    }
    return false;
}

fn knownLink(path: []const u8) bool {
    if (std.mem.eql(u8, path, manifest.app_name)) return true;
    for (manifest.packaged_files) |item| {
        if (std.mem.eql(u8, path, item)) return true;
    }
    return false;
}

fn scheme(target: []const u8) bool {
    return std.mem.startsWith(u8, target, "https://") or std.mem.startsWith(u8, target, "http://");
}

const Fence = struct {
    char: u8 = 0,
    len: usize = 0,

    fn isOpen(self: Fence) bool {
        return self.len != 0;
    }
};

fn nextProseLine(lines: *std.mem.SplitIterator(u8, .scalar), fence: *Fence) ?[]const u8 {
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (trimmed.len >= 3 and (trimmed[0] == '`' or trimmed[0] == '~')) {
            const ch = trimmed[0];
            var run: usize = 0;
            while (run < trimmed.len and trimmed[run] == ch) : (run += 1) {}
            if (run >= 3) {
                if (!fence.isOpen()) {
                    // CommonMark: backtick info string may not contain backticks.
                    if (ch != '`' or std.mem.indexOfScalar(u8, trimmed[run..], '`') == null) {
                        fence.* = .{ .char = ch, .len = run };
                        continue;
                    }
                } else if (fence.char == ch and run >= fence.len and std.mem.trim(u8, trimmed[run..], " \t\r").len == 0) {
                    fence.* = .{};
                    continue;
                }
            }
        }
        if (!fence.isOpen()) return line;
    }
    return null;
}

fn isIgnoredHeadingPunctuation(cp: u21) bool {
    return switch (cp) {
        0x30FB, 0x3001, 0x3002, 0xFF08, 0xFF09, 0xFF1A, 0xFF0F => true,
        else => false,
    };
}

fn hasHeading(markdown: []const u8, fragment: []const u8) bool {
    var lines = std.mem.splitScalar(u8, markdown, '\n');
    var fence: Fence = .{};
    while (nextProseLine(&lines, &fence)) |line| {
        const text = std.mem.trimStart(u8, line, "#");
        const markers = line.len - text.len;
        if (markers == 0 or markers > 6 or text.len == 0 or !std.ascii.isWhitespace(text[0])) continue;
        const trimmed = std.mem.trim(u8, text, " \t");
        const view = std.unicode.Utf8View.init(trimmed) catch continue;
        var iter = view.iterator();
        var index: usize = 0;
        var matched = true;
        while (iter.nextCodepointSlice()) |slice| {
            if (slice.len == 1) {
                const slug = if (std.ascii.isWhitespace(slice[0])) '-' else std.ascii.toLower(slice[0]);
                if (!std.ascii.isAlphanumeric(slug) and slug != '-' and slug != '_') continue;
                if (index == fragment.len or slug != fragment[index]) {
                    matched = false;
                    break;
                }
                index += 1;
            } else {
                const cp = std.unicode.utf8Decode(slice) catch {
                    matched = false;
                    break;
                };
                if (isIgnoredHeadingPunctuation(cp)) continue;
                if (index + slice.len > fragment.len or !std.mem.eql(u8, fragment[index .. index + slice.len], slice)) {
                    matched = false;
                    break;
                }
                index += slice.len;
            }
        }
        if (matched and index == fragment.len) return true;
    }
    return false;
}

pub fn links(
    alloc: std.mem.Allocator,
    project: std.fs.Dir,
    path: []const u8,
    markdown: []const u8,
    doc_cache: ?*const std.StringHashMapUnmanaged([]const u8),
    require_packaged: bool,
) !void {
    return linksDiagWithScope(alloc, project, path, markdown, doc_cache, if (require_packaged) .packaged else .repo, .{});
}

fn checkSingleLinkTarget(
    alloc: std.mem.Allocator,
    project: std.fs.Dir,
    path: []const u8,
    directory: []const u8,
    markdown: []const u8,
    raw_target: []const u8,
    doc_cache: ?*const std.StringHashMapUnmanaged([]const u8),
    scope: LinkScope,
    diag: Diag,
) !void {
    const trimmed_outer = std.mem.trim(u8, raw_target, " \t");
    // Strip optional Markdown link title after whitespace (e.g. `foo.md "title"`).
    const first_tok = if (std.mem.indexOfAny(u8, trimmed_outer, " \t")) |sp| trimmed_outer[0..sp] else trimmed_outer;
    const target = std.mem.trim(u8, first_tok, "<>");
    if (target.len == 0 or scheme(target)) return;
    var parts = std.mem.splitScalar(u8, target, '#');
    const relative = try alloc.dupe(u8, parts.first());
    defer alloc.free(relative);
    const decoded = std.Uri.percentDecodeInPlace(relative);
    // v12: Reject absolute paths and Windows drive-letter paths before path resolution.
    if (decoded.len != 0 and (decoded[0] == '/' or decoded[0] == '\\' or std.fs.path.isAbsolute(decoded) or
        (decoded.len >= 2 and std.ascii.isAlphabetic(decoded[0]) and decoded[1] == ':')))
    {
        diag.print("{s} はリポジトリ外または絶対パスを参照しています {s}\n", .{ path, target });
        return error.DocumentLinkOutsideCandidate;
    }
    const normalized = if (decoded.len == 0)
        try alloc.dupe(u8, path)
    else
        try std.fs.path.resolve(alloc, &.{ directory, decoded });
    defer alloc.free(normalized);
    std.mem.replaceScalar(u8, normalized, '\\', '/');
    // v12: Reject `..` path traversal escaping the repository root.
    if (std.mem.eql(u8, normalized, "..") or std.mem.startsWith(u8, normalized, "../")) {
        diag.print("{s} はリポジトリ外を参照しています {s}\n", .{ path, target });
        return error.DocumentLinkOutsideCandidate;
    }
    switch (scope) {
        .packaged => {
            if (!knownLink(normalized)) {
                diag.print("{s} は同梱されない文書を参照しています {s}\n", .{ path, target });
                return error.DocumentLinkOutsideCandidate;
            }
        },
        .snapshot => {
            if (!std.mem.eql(u8, normalized, manifest.app_name)) {
                if (!legacy_check.snapshottedInput(normalized)) {
                    diag.print("{s} はフリーズスナップショット外のファイルを参照しています {s}\n", .{ path, target });
                    return error.DocumentLinkOutsideCandidate;
                }
                project.access(normalized, .{}) catch {
                    diag.print("{s} の参照先が見つかりません {s}\n", .{ path, target });
                    return error.DocumentLinkMissing;
                };
            }
        },
        .repo => {
            if (!std.mem.eql(u8, normalized, manifest.app_name)) {
                project.access(normalized, .{}) catch {
                    diag.print("{s} の参照先が見つかりません {s}\n", .{ path, target });
                    return error.DocumentLinkMissing;
                };
            }
        },
    }
    const anchor = parts.rest();
    if (anchor.len == 0 or !std.mem.endsWith(u8, normalized, ".md")) return;
    const fragment = try alloc.dupe(u8, anchor);
    defer alloc.free(fragment);
    const same_document = std.mem.eql(u8, path, normalized);
    const cached = if (!same_document) (if (doc_cache) |cache| cache.get(normalized) else null) else null;
    const owned_headings = if (same_document or cached != null) null else try project.readFileAlloc(alloc, normalized, 4 * 1024 * 1024);
    defer if (owned_headings) |buf| alloc.free(buf);
    const headings = if (same_document) markdown else cached orelse owned_headings.?;
    if (!hasHeading(headings, std.Uri.percentDecodeInPlace(fragment))) {
        diag.print("{s} の参照先に見出しがありません {s}\n", .{ path, target });
        return error.DocumentHeadingMissing;
    }
}

fn parseRefDefinition(line: []const u8) ?struct { id: []const u8, target: []const u8 } {
    const trimmed = std.mem.trimStart(u8, line, " ");
    if (trimmed.len < 4 or trimmed[0] != '[') return null;
    const close = std.mem.indexOfScalar(u8, trimmed[1..], ']') orelse return null;
    const colon_idx = 1 + close + 1;
    if (colon_idx >= trimmed.len or trimmed[colon_idx] != ':') return null;
    const id = std.mem.trim(u8, trimmed[1 .. 1 + close], " \t");
    const target = std.mem.trim(u8, trimmed[colon_idx + 1 ..], " \t\r");
    if (id.len == 0 or target.len == 0) return null;
    return .{ .id = id, .target = target };
}

pub fn linksDiag(
    alloc: std.mem.Allocator,
    project: std.fs.Dir,
    path: []const u8,
    markdown: []const u8,
    doc_cache: ?*const std.StringHashMapUnmanaged([]const u8),
    require_packaged: bool,
    diag: Diag,
) !void {
    return linksDiagWithScope(alloc, project, path, markdown, doc_cache, if (require_packaged) .packaged else .repo, diag);
}

pub fn linksDiagWithScope(
    alloc: std.mem.Allocator,
    project: std.fs.Dir,
    path: []const u8,
    markdown: []const u8,
    doc_cache: ?*const std.StringHashMapUnmanaged([]const u8),
    scope: LinkScope,
    diag: Diag,
) !void {
    const directory = std.fs.path.dirname(path) orelse ".";

    // v7: Pass 1 — collect Markdown reference-style link definitions (`[id]: target`) from prose lines and validate their targets.
    var ref_defs: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer {
        var it = ref_defs.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        ref_defs.deinit(alloc);
    }
    {
        var lines = std.mem.splitScalar(u8, markdown, '\n');
        var fence: Fence = .{};
        while (nextProseLine(&lines, &fence)) |line| {
            if (parseRefDefinition(line)) |def| {
                const lower = try std.ascii.allocLowerString(alloc, def.id);
                const gop = try ref_defs.getOrPut(alloc, lower);
                if (gop.found_existing) {
                    alloc.free(lower);
                } else {
                    gop.value_ptr.* = def.target;
                    try checkSingleLinkTarget(alloc, project, path, directory, markdown, def.target, doc_cache, scope, diag);
                }
            }
        }
    }

    // Pass 2 — validate inline `[text](target)` and reference-style `[text][id]` links on prose lines.
    var lines = std.mem.splitScalar(u8, markdown, '\n');
    var fence: Fence = .{};
    while (nextProseLine(&lines, &fence)) |line| {
        if (parseRefDefinition(line) != null) continue;
        var cursor: usize = 0;
        var code_ticks: usize = 0;
        while (cursor < line.len) {
            if (line[cursor] == '`') {
                var run: usize = 0;
                while (cursor + run < line.len and line[cursor + run] == '`') : (run += 1) {}
                if (code_ticks == 0) {
                    code_ticks = run;
                } else if (run == code_ticks) {
                    code_ticks = 0;
                }
                cursor += run;
                continue;
            }
            if (code_ticks != 0 or cursor + 1 >= line.len or line[cursor] != ']') {
                cursor += 1;
                continue;
            }
            if (line[cursor + 1] == '(') {
                const target_and_tail = line[cursor + 2 ..];
                var depth: usize = 1;
                var end_idx: ?usize = null;
                for (target_and_tail, 0..) |ch, i| {
                    if (ch == '(') {
                        depth += 1;
                    } else if (ch == ')') {
                        depth -= 1;
                        if (depth == 0) {
                            end_idx = i;
                            break;
                        }
                    }
                }
                const end = end_idx orelse break;
                const raw_target = target_and_tail[0..end];
                cursor += 2 + end + 1;
                try checkSingleLinkTarget(alloc, project, path, directory, markdown, raw_target, doc_cache, scope, diag);
                continue;
            }
            if (line[cursor + 1] == '[') {
                const id_and_tail = line[cursor + 2 ..];
                const end = std.mem.indexOfScalar(u8, id_and_tail, ']') orelse {
                    cursor += 2;
                    continue;
                };
                var raw_id = std.mem.trim(u8, id_and_tail[0..end], " \t");
                if (raw_id.len == 0) {
                    // v8: Collapsed reference link `[id][]` uses the preceding `[...]` label as the reference id.
                    if (std.mem.lastIndexOfScalar(u8, line[0..cursor], '[')) |open_idx| {
                        raw_id = std.mem.trim(u8, line[open_idx + 1 .. cursor], " \t");
                    }
                }
                cursor += 2 + end + 1;
                if (raw_id.len == 0) continue;
                const lower = try std.ascii.allocLowerString(alloc, raw_id);
                defer alloc.free(lower);
                if (ref_defs.get(lower)) |target| {
                    try checkSingleLinkTarget(alloc, project, path, directory, markdown, target, doc_cache, scope, diag);
                } else {
                    diag.print("{s} に未定義の参照リンクがあります [{s}]\n", .{ path, raw_id });
                    return error.DocumentLinkMissing;
                }
                continue;
            }
            cursor += 1;
        }
    }
}

pub const ConstantSsotRule = struct {
    name: []const u8,
    doc_path: []const u8,
    doc_needle: []const u8,
    spec_decls: []const []const u8 = &.{},
};

fn comptimeExpectedDocRules() [43]ConstantSsotRule {
    return .{
        .{
            .name = "db_application_id",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("`application_id` が `{d}`", .{spec_constants.db_application_id}),
            .spec_decls = &.{"db_application_id"},
        },
        .{
            .name = "db_schema_version",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("`user_version` が `{d}`", .{spec_constants.db_schema_version}),
            .spec_decls = &.{"db_schema_version"},
        },
        .{
            .name = "json_format_version",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("`version: {d}`", .{spec_constants.json_format_version}),
            .spec_decls = &.{"json_format_version"},
        },
        .{
            .name = "worker_frame_max_bytes",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("本文の上限は{d} KiB", .{spec_constants.worker_frame_max_bytes / 1024}),
            .spec_decls = &.{"worker_frame_max_bytes"},
        },
        .{
            .name = "inline_payload_max_bytes",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("{d} KiB 以下の弾幕本文", .{spec_constants.inline_payload_max_bytes / 1024}),
            .spec_decls = &.{"inline_payload_max_bytes"},
        },
        .{
            .name = "worker_input_deadline_ms",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("1要求につき{d}.{d}秒", .{ spec_constants.worker_input_deadline_ms / 1000, (spec_constants.worker_input_deadline_ms % 1000) / 100 }),
            .spec_decls = &.{"worker_input_deadline_ms"},
        },
        .{
            .name = "worker_default_deadline_ms",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("それ以外の要求は{d}秒", .{spec_constants.worker_default_deadline_ms / 1000}),
            .spec_decls = &.{"worker_default_deadline_ms"},
        },
        .{
            .name = "resolve_reply_reserve_ms",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("応答予備{d}ms", .{spec_constants.resolve_reply_reserve_ms}),
            .spec_decls = &.{"resolve_reply_reserve_ms"},
        },
        .{
            .name = "worker_close_wait_ms",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("パイプを閉じて{d}ms待ち", .{spec_constants.worker_close_wait_ms}),
            .spec_decls = &.{"worker_close_wait_ms"},
        },
        .{
            .name = "worker_kill_wait_ms",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("終了を要求して{d}秒待ちます", .{spec_constants.worker_kill_wait_ms / 1000}),
            .spec_decls = &.{"worker_kill_wait_ms"},
        },
        .{
            .name = "worker_acquisition_failure_count",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("取得失敗{d}パターン", .{spec_constants.worker_acquisition_failure_count}),
            .spec_decls = &.{"worker_acquisition_failure_count"},
        },
        .{
            .name = "cold_document_wait_and_poll_ms",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("コールドドキュメント待機は最大{d}ms・{d}ms間隔", .{
                spec_constants.cold_document_wait_ms,
                spec_constants.cold_document_poll_ms,
            }),
            .spec_decls = &.{ "cold_document_wait_ms", "cold_document_poll_ms" },
        },
        .{
            .name = "focus_wait_ms_arch",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("最大{d}ms待ち", .{spec_constants.focus_wait_ms}),
            .spec_decls = &.{"focus_wait_ms"},
        },
        .{
            .name = "focus_poll_ms_arch",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("フォーカス確認は{d}ms間隔", .{spec_constants.focus_poll_ms}),
            .spec_decls = &.{"focus_poll_ms"},
        },
        .{
            .name = "focus_wait_ms_ref",
            .doc_path = "docs/user/reference.md",
            .doc_needle = std.fmt.comptimePrint("最大{d}ms待ち", .{spec_constants.focus_wait_ms}),
            .spec_decls = &.{"focus_wait_ms"},
        },
        .{
            .name = "address_cache_max",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("最大{d}ウィンドウ分", .{spec_constants.address_cache_max}),
            .spec_decls = &.{"address_cache_max"},
        },
        .{
            .name = "chat_cache_slots",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("{d} スロット", .{spec_constants.chat_cache_slots}),
            .spec_decls = &.{"chat_cache_slots"},
        },
        .{
            .name = "browser_cache_slots",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("{d} スロット LRU", .{spec_constants.browser_cache_slots}),
            .spec_decls = &.{"browser_cache_slots"},
        },
        .{
            .name = "font_pt_scale",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("{d}pt / {d}pt / {d}pt", .{
                spec_constants.font_heading_pt,
                spec_constants.font_body_pt,
                spec_constants.font_caption_pt,
            }),
            .spec_decls = &.{ "font_heading_pt", "font_body_pt", "font_caption_pt" },
        },
        .{
            .name = "palette_search_debounce_ms",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("{d}ms後に検索を更新", .{spec_constants.palette_search_debounce_ms}),
            .spec_decls = &.{"palette_search_debounce_ms"},
        },
        .{
            .name = "palette_max_rows_arch",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("先頭{d}件", .{spec_constants.palette_max_rows}),
            .spec_decls = &.{"palette_max_rows"},
        },
        .{
            .name = "palette_max_rows_ref",
            .doc_path = "docs/user/reference.md",
            .doc_needle = std.fmt.comptimePrint("先頭{d}件", .{spec_constants.palette_max_rows}),
            .spec_decls = &.{"palette_max_rows"},
        },
        .{
            .name = "palette_max_rows_guide",
            .doc_path = "docs/user/guide.md",
            .doc_needle = std.fmt.comptimePrint("{d}件の上限", .{spec_constants.palette_max_rows}),
            .spec_decls = &.{"palette_max_rows"},
        },
        .{
            .name = "undo_limit_ref",
            .doc_path = "docs/user/reference.md",
            .doc_needle = std.fmt.comptimePrint("Undoは直近{d}件", .{spec_constants.undo_limit}),
            .spec_decls = &.{"undo_limit"},
        },
        .{
            .name = "undo_limit_guide",
            .doc_path = "docs/user/guide.md",
            .doc_needle = std.fmt.comptimePrint("{d}件まで", .{spec_constants.undo_limit}),
            .spec_decls = &.{"undo_limit"},
        },
        .{
            .name = "reaction_start_countdown_ms",
            .doc_path = "docs/user/reactions.md",
            .doc_needle = std.fmt.comptimePrint("「{d}秒後にリアクション開始」", .{spec_constants.reaction_start_countdown_ms / 1000}),
            .spec_decls = &.{"reaction_start_countdown_ms"},
        },
        .{
            .name = "reaction_check_countdown_ms",
            .doc_path = "docs/user/reactions.md",
            .doc_needle = std.fmt.comptimePrint("{d}秒以内に♡のメニューを開き、{d}種類を確認", .{
                spec_constants.reaction_check_countdown_ms / 1000,
                spec_constants.reaction_token_count,
            }),
            .spec_decls = &.{ "reaction_check_countdown_ms", "reaction_token_count" },
        },
        .{
            .name = "status_tip_duration_ms",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("`StatusTip`、{d}ms 表示", .{spec_constants.status_tip_duration_ms}),
            .spec_decls = &.{"status_tip_duration_ms"},
        },
        .{
            .name = "shortcut_action_count",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("全{d}操作", .{spec_constants.shortcut_action_count}),
            .spec_decls = &.{"shortcut_action_count"},
        },
        .{
            .name = "max_shortcut_slot",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("`slot`（0・1・{d}）", .{spec_constants.max_shortcut_slot}),
            .spec_decls = &.{"max_shortcut_slot"},
        },
        .{
            .name = "reaction_token_count_arch",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("ブラウザー種別ごとに{d}種類", .{spec_constants.reaction_token_count}),
            .spec_decls = &.{"reaction_token_count"},
        },
        .{
            .name = "reaction_kind_count_arch",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("選択種別は全{d}値", .{spec_constants.reaction_kind_count}),
            .spec_decls = &.{"reaction_kind_count"},
        },
        .{
            .name = "shared_scope_id_arch",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("`{s}`", .{spec_constants.shared_scope_id}),
            .spec_decls = &.{"shared_scope_id"},
        },
        .{
            .name = "reaction_token_count_user",
            .doc_path = "docs/user/reactions.md",
            .doc_needle = std.fmt.comptimePrint("{d}種類を表示", .{spec_constants.reaction_token_count}),
            .spec_decls = &.{"reaction_token_count"},
        },
        .{
            .name = "max_profiles",
            .doc_path = "docs/user/reference.md",
            .doc_needle = std.fmt.comptimePrint("配信者は{d}万件", .{spec_constants.max_profiles / 10_000}),
            .spec_decls = &.{"max_profiles"},
        },
        .{
            .name = "max_items",
            .doc_path = "docs/user/reference.md",
            .doc_needle = std.fmt.comptimePrint("弾幕は{d}万件", .{spec_constants.max_items / 10_000}),
            .spec_decls = &.{"max_items"},
        },
        .{
            .name = "max_text_bytes",
            .doc_path = "docs/user/reference.md",
            .doc_needle = std.fmt.comptimePrint("UTF-16換算で{d} MiB", .{spec_constants.max_text_bytes / (1024 * 1024)}),
            .spec_decls = &.{"max_text_bytes"},
        },
        .{
            .name = "max_file_bytes_ref",
            .doc_path = "docs/user/reference.md",
            .doc_needle = std.fmt.comptimePrint("それぞれ{d} MiBが上限", .{spec_constants.max_file_bytes / (1024 * 1024)}),
            .spec_decls = &.{"max_file_bytes"},
        },
        .{
            .name = "max_file_bytes_arch",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("上限は{d}MiB", .{spec_constants.max_file_bytes / (1024 * 1024)}),
            .spec_decls = &.{"max_file_bytes"},
        },
        .{
            .name = "max_registration_bytes_arch",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("1ブラウザー上限{d}バイト", .{spec_constants.max_registration_bytes}),
            .spec_decls = &.{"max_registration_bytes"},
        },
        .{
            .name = "max_registrations_bytes_arch",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("合計上限{d}バイト", .{spec_constants.max_registrations_bytes}),
            .spec_decls = &.{"max_registrations_bytes"},
        },
        .{
            .name = "reaction_group_cache_slots_arch",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("リアクション候補キャッシュは{d}スロット", .{spec_constants.reaction_group_cache_slots}),
            .spec_decls = &.{"reaction_group_cache_slots"},
        },
        .{
            .name = "reaction_finish_hide_ms_arch",
            .doc_path = "docs/developer/architecture.md",
            .doc_needle = std.fmt.comptimePrint("完了進捗オーバーレイは{d}秒後に自動非表示", .{spec_constants.reaction_finish_hide_ms / 1000}),
            .spec_decls = &.{"reaction_finish_hide_ms"},
        },
    };
}

pub const constant_ssot_rules = comptimeExpectedDocRules();

// v8: Compile-time exhaustiveness guard ensuring every public constant in `src/spec_constants.zig`
// is bound to at least one SSOT documentation rule in `constant_ssot_rules`.
comptime {
    @setEvalBranchQuota(20000);
    for (@typeInfo(spec_constants).@"struct".decls) |decl| {
        var covered = false;
        for (constant_ssot_rules) |rule| {
            for (rule.spec_decls) |name| {
                if (std.mem.eql(u8, name, decl.name)) {
                    covered = true;
                    break;
                }
            }
            if (covered) break;
        }
        if (!covered) @compileError("spec_constants." ++ decl.name ++ " is missing a doc SSOT rule in doc_check.zig");
    }
}

/// v7: Rejects both preceding digit/decimal-point (e.g. `"1.8秒"` cannot match `"8秒"`)
/// and trailing digit when `needle` ends with an ASCII digit.
fn containsWithNumericBoundary(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    const starts_digit = std.ascii.isDigit(needle[0]);
    const ends_digit = std.ascii.isDigit(needle[needle.len - 1]);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, needle)) |idx| {
        const left_ok = !starts_digit or idx == 0 or (!std.ascii.isDigit(haystack[idx - 1]) and haystack[idx - 1] != '.');
        const end = idx + needle.len;
        const right_ok = !ends_digit or end >= haystack.len or !std.ascii.isDigit(haystack[end]);
        if (left_ok and right_ok) return true;
        pos = idx + 1;
    }
    return false;
}

/// v7: Matches SSOT rules only against Markdown prose lines (excluding fenced code blocks).
fn containsInProseWithNumericBoundary(markdown: []const u8, needle: []const u8) bool {
    var lines = std.mem.splitScalar(u8, markdown, '\n');
    var fence: Fence = .{};
    while (nextProseLine(&lines, &fence)) |line| {
        if (containsWithNumericBoundary(line, needle)) return true;
    }
    return false;
}

pub fn checkDocConstantsSsot(
    doc_cache: *const std.StringHashMapUnmanaged([]const u8),
    rules: []const ConstantSsotRule,
    diag: Diag,
) !void {
    for (rules) |rule| {
        const doc_bytes = doc_cache.get(rule.doc_path) orelse {
            diag.print("{s}: DocConstantSsotMismatch ({s} doc missing)\n", .{ rule.doc_path, rule.name });
            return error.DocConstantSsotMismatch;
        };
        if (!containsInProseWithNumericBoundary(doc_bytes, rule.doc_needle)) {
            diag.print("{s}: DocConstantSsotMismatch ({s} expected doc token '{s}')\n", .{ rule.doc_path, rule.name, rule.doc_needle });
            return error.DocConstantSsotMismatch;
        }
    }
}

fn loadMarkdownDir(
    alloc: std.mem.Allocator,
    project: std.fs.Dir,
    subdir: []const u8,
    doc_cache: *std.StringHashMapUnmanaged([]const u8),
    paths: *std.ArrayList([]const u8),
    diag: Diag,
) !void {
    var dir = project.openDir(subdir, .{ .iterate = true, .no_follow = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close();
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next()) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".md")) continue;
        const rel = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ subdir, entry.path });
        errdefer alloc.free(rel);
        std.mem.replaceScalar(u8, rel, '\\', '/');
        const bytes = try entry.dir.readFileAlloc(alloc, entry.basename, 4 * 1024 * 1024);
        errdefer alloc.free(bytes);
        try common.checkUtf8(diag, rel, bytes);
        try doc_cache.put(alloc, rel, bytes);
        try paths.append(alloc, rel);
    }
}

pub fn checkDeveloperDocuments(alloc: std.mem.Allocator, project: std.fs.Dir, doc_cache: *std.StringHashMapUnmanaged([]const u8), diag: Diag) !void {
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(alloc);
    if (project.readFileAlloc(alloc, "docs/index.md", 4 * 1024 * 1024)) |bytes| {
        errdefer alloc.free(bytes);
        try common.checkUtf8(diag, "docs/index.md", bytes);
        const key = try alloc.dupe(u8, "docs/index.md");
        errdefer alloc.free(key);
        try doc_cache.put(alloc, key, bytes);
        try paths.append(alloc, key);
    } else |err| {
        if (err != error.FileNotFound) return err;
    }
    try loadMarkdownDir(alloc, project, "docs/developer", doc_cache, &paths, diag);
    try loadMarkdownDir(alloc, project, "docs/history", doc_cache, &paths, diag);
    for (paths.items) |path| {
        const scope: LinkScope = if (isExtraSourceFile(path)) .snapshot else .repo;
        if (doc_cache.get(path)) |bytes| try linksDiagWithScope(alloc, project, path, bytes, doc_cache, scope, diag);
    }
}

pub fn checkPackagedDocuments(alloc: std.mem.Allocator, project: std.fs.Dir, doc_cache: *std.StringHashMapUnmanaged([]const u8), diag: Diag) !void {
    var checked_version = false;
    for (manifest.packaged_files) |path| {
        const bytes = try project.readFileAlloc(alloc, path, 4 * 1024 * 1024);
        errdefer alloc.free(bytes);
        try common.checkUtf8(diag, path, bytes);
        if (std.mem.eql(u8, path, "VERSION")) {
            if (!manifest.validVersion(std.mem.trim(u8, bytes, " \t\n"))) {
                diag.print("VERSION: InvalidReleaseVersion\n", .{});
                return error.InvalidReleaseVersion;
            }
            checked_version = true;
            alloc.free(bytes);
        } else if (std.mem.endsWith(u8, path, ".md")) {
            const key = try alloc.dupe(u8, path);
            errdefer alloc.free(key);
            try doc_cache.put(alloc, key, bytes);
        } else {
            alloc.free(bytes);
        }
    }
    if (!checked_version) {
        const version = try project.readFileAlloc(alloc, "VERSION", 1024);
        defer alloc.free(version);
        try common.checkUtf8(diag, "VERSION", version);
        if (!manifest.validVersion(std.mem.trim(u8, version, " \t\n"))) {
            diag.print("VERSION: InvalidReleaseVersion\n", .{});
            return error.InvalidReleaseVersion;
        }
    }
    for (manifest.packaged_files) |path| {
        if (doc_cache.get(path)) |bytes| try linksDiag(alloc, project, path, bytes, doc_cache, true, diag);
    }
    var user_docs = project.openDir("docs/user", .{ .iterate = true, .no_follow = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer user_docs.close();
    var walker = try user_docs.walk(alloc);
    defer walker.deinit();
    while (try walker.next()) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".md")) continue;
        const rel = try std.fmt.allocPrint(alloc, "docs/user/{s}", .{entry.path});
        defer alloc.free(rel);
        std.mem.replaceScalar(u8, rel, '\\', '/');
        if (!doc_cache.contains(rel)) {
            diag.print("{s}: docs/user markdown file missing from release.packaged_files\n", .{rel});
            return error.UnpackagedUserDocument;
        }
    }
}
