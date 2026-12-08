//! Pure, Win32-free library CRUD & modal editor helpers:
//! single-line confirmation name sanitization, saved-view warning resolution,
//! 2-slot shortcut reassignment planning, and channel-link summary formatting.
const std = @import("std");

pub fn confirmationName(name: []const u8, buffer: []u8) []const u8 {
    if (buffer.len <= "…".len) return "";
    var codepoints = (std.unicode.Utf8View.init(name) catch return "（表示できない名前）").iterator();
    var end: usize = 0;
    for (0..(buffer.len - "…".len) / 4) |_| {
        const part = codepoints.nextCodepointSlice() orelse return buffer[0..end];
        const point = std.unicode.utf8Decode(part) catch unreachable;
        if (point < 0x20 or point == 0x7f or point == 0x85 or point == 0x2028 or point == 0x2029) {
            buffer[end] = ' ';
            end += 1;
        } else {
            @memcpy(buffer[end..][0..part.len], part);
            end += part.len;
        }
    }
    if (codepoints.nextCodepointSlice() != null) {
        @memcpy(buffer[end..][0.."…".len], "…");
        end += "…".len;
    }
    return buffer[0..end];
}

pub fn savedViewWarning(palette_failed: bool) ?[]const u8 {
    if (palette_failed) return "保存済みです。パレットを更新できませんでした。パレットを開き直してください。";
    return null;
}

pub const SlotAssignmentPlan = struct {
    slot1: ?[]const u8,
    slot2: ?[]const u8,
};

/// Computes the next `(slot1, slot2)` item IDs when assigning `item_id` (currently on `item_slot`)
/// to `choice` (`1` = slot 1, `2` = slot 2, `3` = unassign).
pub fn planSlotAssignment(
    current_slot1_id: ?[]const u8,
    current_slot2_id: ?[]const u8,
    item_id: []const u8,
    item_slot: u8,
    choice: usize,
) SlotAssignmentPlan {
    var ids: [2]?[]const u8 = .{
        if (item_slot == 1) null else current_slot1_id,
        if (item_slot == 2) null else current_slot2_id,
    };
    if (choice >= 1 and choice <= 2) {
        ids[choice - 1] = item_id;
    }
    return .{ .slot1 = ids[0], .slot2 = ids[1] };
}

/// Formats the channel-link editor's preview summary for either creating a new profile
/// (`is_new_profile == true`) or binding an existing profile (`prior_channel`).
pub fn formatLinkProfileSummary(
    is_new_profile: bool,
    prior_channel: []const u8,
    next_channel: []const u8,
    buf: []u8,
) []const u8 {
    return std.fmt.bufPrint(buf, "{s}\r\n現在：{s}\r\n変更後：{s}\r\n{s}", .{
        if (is_new_profile) "新しい配信者を登録します。" else "選んだ配信者の連携を設定します。",
        if (prior_channel.len == 0) "未連携" else prior_channel,
        next_channel,
        if (prior_channel.len != 0 and !std.mem.eql(u8, prior_channel, next_channel))
            "以前のチャンネルでは自動選択されなくなります。"
        else
            "このチャンネルで弾幕を自動選択します。",
    }) catch "このチャンネルで弾幕を自動選択します。";
}

test "confirmationName sanitizes control characters and truncates safely on UTF-8 boundaries" {
    var buffer: [323]u8 = undefined;
    try std.testing.expectEqualStrings("一 二 三", confirmationName("一\n二\u{2028}三", &buffer));
    try std.testing.expectEqualStrings("👏" ** 80 ++ "…", confirmationName("👏" ** 81, &buffer));
    try std.testing.expectEqualStrings("（表示できない名前）", confirmationName(&.{ 0xff, 0xfe }, &buffer));
}

test "planSlotAssignment moves, replaces, and unassigns slots cleanly" {
    const moved = planSlotAssignment("a", "b", "a", 1, 2);
    try std.testing.expectEqual(@as(?[]const u8, null), moved.slot1);
    try std.testing.expectEqualStrings("a", moved.slot2.?);

    const assigned = planSlotAssignment("a", null, "c", 0, 2);
    try std.testing.expectEqualStrings("a", assigned.slot1.?);
    try std.testing.expectEqualStrings("c", assigned.slot2.?);

    const unassigned = planSlotAssignment("a", "b", "b", 2, 3);
    try std.testing.expectEqualStrings("a", unassigned.slot1.?);
    try std.testing.expectEqual(@as(?[]const u8, null), unassigned.slot2);
}

test "formatLinkProfileSummary warns when overwriting a different channel binding" {
    var buf: [640]u8 = undefined;
    const new_prof = formatLinkProfileSummary(true, "", "/@new", &buf);
    try std.testing.expect(std.mem.indexOf(u8, new_prof, "新しい配信者を登録します。") != null);
    try std.testing.expect(std.mem.indexOf(u8, new_prof, "現在：未連携") != null);

    const rebind = formatLinkProfileSummary(false, "/@old", "/@new", &buf);
    try std.testing.expect(std.mem.indexOf(u8, rebind, "以前のチャンネルでは自動選択されなくなります。") != null);
}
