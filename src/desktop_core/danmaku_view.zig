//! Pure, Win32-free state & view-logic model for the Palette Danmaku tab:
//! refresh status flags, selection resolution/stepping, guidance messages, and formatted labels.
const std = @import("std");

pub const ScopeKind = enum(u8) {
    all,
    profile_only,
    shared_only,
};

pub const SelectionIntent = enum(u8) {
    automatic,
    explicit,
    reselect,
};

pub const RefreshFlags = struct {
    saved_pending: bool = false,
    refreshing: bool = false,
    resetting_search: bool = false,
    failed: bool = false,
    scope_failed: bool = false,

    pub fn isBusy(self: RefreshFlags) bool {
        return self.refreshing or self.resetting_search;
    }

    pub fn canInsert(self: RefreshFlags) bool {
        return !self.isBusy() and !self.failed;
    }

    pub fn commandsAvailable(self: RefreshFlags, operations_allowed: bool, items_pending: bool) bool {
        return operations_allowed and !self.isBusy() and !items_pending;
    }

    pub fn clearSnapshot(self: *RefreshFlags) void {
        self.saved_pending = false;
        self.failed = false;
    }

    pub fn deferHidden(self: *RefreshFlags) void {
        self.saved_pending = true;
        self.failed = false;
    }

    pub fn markFailed(self: *RefreshFlags) void {
        self.failed = true;
    }

    pub fn completeRefreshPass(self: *RefreshFlags) bool {
        self.failed = self.scope_failed;
        return !self.failed;
    }
};

pub const SelectionOutcome = struct {
    selection: ?usize,
    next_intent: SelectionIntent,
};

/// Resolves the next list selection after a refresh pass:
/// - retains an explicit selection if the previously selected item is still present;
/// - switches `.explicit` -> `.reselect` (clearing selection) when the user's item disappeared;
/// - defaults to row 0 under `.automatic` when rows exist.
pub fn resolveSelection(retained: ?usize, row_count: usize, intent: SelectionIntent) SelectionOutcome {
    const next_intent: SelectionIntent = if (intent == .explicit and retained == null) .reselect else intent;
    const selection: ?usize = if (row_count > 0)
        retained orelse if (next_intent == .reselect) null else 0
    else
        null;
    return .{
        .selection = selection,
        .next_intent = next_intent,
    };
}

/// Computes the next row index for keyboard stepping (Up/Down/PageUp/PageDown).
pub fn stepSelection(current: ?usize, row_count: usize, delta: i32) ?usize {
    if (row_count == 0) return null;
    const last: i32 = @intCast(row_count - 1);
    const next_i32: i32 = if (current) |cur|
        std.math.clamp(@as(i32, @intCast(cur)) + delta, 0, last)
    else if (delta >= 0)
        0
    else
        last;
    return @intCast(next_i32);
}

pub const refresh_failed_guidance = "弾幕一覧を更新できませんでした。検索し直してください。";
pub const reselect_prompt = "弾幕を選び直してください。";

pub fn resolveGuidance(
    truncated: bool,
    row_count: usize,
    scope: ScopeKind,
    has_profile: bool,
    has_query: bool,
) []const u8 {
    if (truncated) return "先頭500件のみ表示しています。検索や対象フィルタで絞り込めます。";
    if (row_count > 0) return "";
    if (scope == .profile_only and !has_profile)
        return "配信者が選ばれていません。対象フィルタを「すべて」か「共通のみ」に切り替えるか、配信者を選んでください。";
    if (has_query or scope != .all)
        return "条件に一致する弾幕がありません。検索語や対象フィルタを変えるか「＋ 追加…」から追加してください。";
    return "登録済みの弾幕がありません。「＋ 追加…」から追加できます。";
}

pub const SearchHint = struct {
    visible: bool,
    text: []const u8,
};

pub fn formatSearchHint(
    failed: bool,
    row_count: usize,
    intent: SelectionIntent,
    guidance: []const u8,
    buf: []u8,
) SearchHint {
    const is_reselect = !failed and row_count != 0 and intent == .reselect;
    const visible = is_reselect or guidance.len != 0;
    if (!is_reselect) {
        return .{ .visible = visible, .text = guidance };
    }
    if (guidance.len == 0) {
        return .{ .visible = true, .text = reselect_prompt };
    }
    const combined = std.fmt.bufPrint(buf, "{s}\r\n{s}", .{ reselect_prompt, guidance }) catch reselect_prompt;
    return .{ .visible = true, .text = combined };
}

pub fn formatCountLabel(count: usize, truncated: bool, buf: []u8) []const u8 {
    return if (truncated)
        std.fmt.bufPrint(buf, "{d}+ 件", .{count}) catch "500+ 件"
    else
        std.fmt.bufPrint(buf, "{d} 件", .{count}) catch "0 件";
}

test "RefreshFlags tracks busy, insertability, and hidden deferral transitions" {
    var rf: RefreshFlags = .{};
    try std.testing.expect(!rf.isBusy());
    try std.testing.expect(rf.canInsert());
    try std.testing.expect(rf.commandsAvailable(true, false));
    try std.testing.expect(!rf.commandsAvailable(true, true));
    try std.testing.expect(!rf.commandsAvailable(false, false));

    rf.refreshing = true;
    try std.testing.expect(rf.isBusy());
    try std.testing.expect(!rf.canInsert());
    rf.refreshing = false;

    rf.markFailed();
    try std.testing.expect(!rf.canInsert());
    rf.deferHidden();
    try std.testing.expect(rf.saved_pending and !rf.failed);
    rf.clearSnapshot();
    try std.testing.expect(!rf.saved_pending and !rf.failed);

    rf.scope_failed = true;
    try std.testing.expect(!rf.completeRefreshPass());
    try std.testing.expect(rf.failed);
    rf.scope_failed = false;
    try std.testing.expect(rf.completeRefreshPass());
    try std.testing.expect(!rf.failed);
}

test "resolveSelection transitions explicit -> reselect when retained item vanishes" {
    const auto_first = resolveSelection(null, 5, .automatic);
    try std.testing.expectEqual(@as(?usize, 0), auto_first.selection);
    try std.testing.expectEqual(SelectionIntent.automatic, auto_first.next_intent);

    const kept = resolveSelection(3, 5, .explicit);
    try std.testing.expectEqual(@as(?usize, 3), kept.selection);
    try std.testing.expectEqual(SelectionIntent.explicit, kept.next_intent);

    const vanished = resolveSelection(null, 5, .explicit);
    try std.testing.expectEqual(@as(?usize, null), vanished.selection);
    try std.testing.expectEqual(SelectionIntent.reselect, vanished.next_intent);

    const empty = resolveSelection(null, 0, .automatic);
    try std.testing.expectEqual(@as(?usize, null), empty.selection);
}

test "stepSelection clamps cleanly within bounds" {
    try std.testing.expectEqual(@as(?usize, null), stepSelection(null, 0, 1));
    try std.testing.expectEqual(@as(?usize, 0), stepSelection(null, 4, 1));
    try std.testing.expectEqual(@as(?usize, 3), stepSelection(null, 4, -1));
    try std.testing.expectEqual(@as(?usize, 3), stepSelection(2, 4, 5));
    try std.testing.expectEqual(@as(?usize, 0), stepSelection(1, 4, -5));
}

test "resolveGuidance and formatSearchHint cover empty, truncated, and reselect states" {
    try std.testing.expectEqualStrings("", resolveGuidance(false, 2, .all, true, false));
    try std.testing.expect(std.mem.indexOf(u8, resolveGuidance(true, 500, .all, true, false), "500") != null);
    try std.testing.expect(std.mem.indexOf(u8, resolveGuidance(false, 0, .profile_only, false, false), "配信者が選ばれていません") != null);
    try std.testing.expect(std.mem.indexOf(u8, resolveGuidance(false, 0, .all, true, true), "条件に一致する") != null);
    try std.testing.expect(std.mem.indexOf(u8, resolveGuidance(false, 0, .all, false, false), "登録済みの弾幕がありません") != null);

    var buf: [512]u8 = undefined;
    const hint_none = formatSearchHint(false, 3, .automatic, "", &buf);
    try std.testing.expect(!hint_none.visible);
    try std.testing.expectEqualStrings("", hint_none.text);

    const hint_reselect = formatSearchHint(false, 3, .reselect, "", &buf);
    try std.testing.expect(hint_reselect.visible);
    try std.testing.expectEqualStrings(reselect_prompt, hint_reselect.text);

    const hint_both = formatSearchHint(false, 500, .reselect, "先頭500件", &buf);
    try std.testing.expect(hint_both.visible);
    try std.testing.expectEqualStrings("弾幕を選び直してください。\r\n先頭500件", hint_both.text);

    const hint_failed = formatSearchHint(true, 3, .reselect, refresh_failed_guidance, &buf);
    try std.testing.expect(hint_failed.visible);
    try std.testing.expectEqualStrings(refresh_failed_guidance, hint_failed.text);
}
