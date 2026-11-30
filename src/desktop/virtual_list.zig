//! Shared Win32 SysListView32 (LVS_OWNERDATA) helpers for Palette and Management views.
const std = @import("std");
const windows = @import("desktop_win");
const viewport = @import("viewport.zig");
const win = windows.api;
const allocator = windows.heap;

pub const ColumnSpec = struct {
    title: ?[:0]const u16 = null,
    width_px: i32,
};

var listview_controls_ready = std.atomic.Value(bool).init(false);

pub fn ensureListViewControls() bool {
    if (listview_controls_ready.load(.acquire)) return true;
    var controls = windows.INITCOMMONCONTROLSEX{ .dwSize = @sizeOf(windows.INITCOMMONCONTROLSEX), .dwICC = windows.ICC_LISTVIEW_CLASSES };
    if (windows.InitCommonControlsEx(&controls) == 0) return false;
    listview_controls_ready.store(true, .release);
    return true;
}

/// Creates a standard single-selection, owner-data Report SysListView32 with Unicode + double buffering and columns.
pub fn createOwnerDataListView(parent: win.HWND, extra_style: win.DWORD, id: anytype, columns: []const ColumnSpec) !win.HWND {
    const base_style: win.DWORD = win.WS_TABSTOP | win.WS_BORDER | windows.LVS_REPORT | windows.LVS_SINGLESEL | windows.LVS_OWNERDATA | windows.LVS_SHOWSELALWAYS;
    const list = try viewport.createControl(parent, "SysListView32", "", base_style | extra_style, id);
    _ = win.SendMessageW(list, windows.CCM_SETUNICODEFORMAT, 1, 0);
    _ = win.SendMessageW(list, windows.LVM_SETEXTENDEDLISTVIEWSTYLE, 0, windows.LVS_EX_FULLROWSELECT | windows.LVS_EX_DOUBLEBUFFER);
    for (columns, 0..) |col, idx| {
        var lv_col = std.mem.zeroes(windows.LVCOLUMNW);
        lv_col.mask = @as(win.UINT, windows.LVCF_WIDTH) | (if (col.title != null) @as(win.UINT, windows.LVCF_TEXT) else @as(win.UINT, 0));
        lv_col.cx = col.width_px;
        if (col.title) |title| lv_col.pszText = @constCast(title.ptr);
        if (win.SendMessageW(list, windows.LVM_INSERTCOLUMNW, idx, @bitCast(@intFromPtr(&lv_col))) < 0)
            return error.CreateListViewColumn;
    }
    return list;
}

/// Updates the virtual item count on an owner-data ListView.
pub fn syncItemCount(list: win.HWND, count: usize, no_invalidate: bool) bool {
    const flags: win.LPARAM = if (no_invalidate) windows.LVSICF_NOINVALIDATEALL | windows.LVSICF_NOSCROLL else 0;
    return win.SendMessageW(list, windows.LVM_SETITEMCOUNT, count, flags) != 0;
}

pub fn redrawVisible(list: win.HWND, row_count: usize) void {
    if (row_count == 0) {
        _ = win.InvalidateRect(list, null, 0);
        return;
    }
    const top_raw = win.SendMessageW(list, windows.LVM_GETTOPINDEX, 0, 0);
    const per_page_raw = win.SendMessageW(list, windows.LVM_GETCOUNTPERPAGE, 0, 0);
    const top: usize = if (top_raw >= 0) @intCast(top_raw) else 0;
    const per_page: usize = if (per_page_raw > 0) @intCast(per_page_raw) else 32;
    const first = @min(top, row_count - 1);
    const last = @min(first + per_page + 1, row_count - 1);
    _ = win.SendMessageW(list, windows.LVM_REDRAWITEMS, first, @intCast(last));
}

pub fn selectedIndex(list: win.HWND) ?usize {
    const index = win.SendMessageW(list, windows.LVM_GETNEXTITEM, @bitCast(@as(isize, -1)), windows.LVNI_SELECTED);
    return if (index < 0) null else @intCast(index);
}

/// Updates single-row selection using a caller-observed `current` selection (eliminating duplicate `LVM_GETNEXTITEM`).
pub fn setSingleSelectionFrom(list: win.HWND, current: ?usize, target: ?usize, ensure_visible: bool) void {
    if (current == target) {
        if (ensure_visible) {
            if (target) |idx| _ = win.SendMessageW(list, windows.LVM_ENSUREVISIBLE, idx, 0);
        }
        return;
    }
    var state = std.mem.zeroes(windows.LVITEMW);
    state.stateMask = windows.LVIS_SELECTED | windows.LVIS_FOCUSED;
    if (current) |prev| {
        state.state = 0;
        _ = win.SendMessageW(list, windows.LVM_SETITEMSTATE, prev, @bitCast(@intFromPtr(&state)));
    }
    if (target) |idx| {
        state.state = windows.LVIS_SELECTED | windows.LVIS_FOCUSED;
        _ = win.SendMessageW(list, windows.LVM_SETITEMSTATE, idx, @bitCast(@intFromPtr(&state)));
        if (ensure_visible) _ = win.SendMessageW(list, windows.LVM_ENSUREVISIBLE, idx, 0);
    }
}

/// Updates single-row selection on an LVS_SINGLESEL ListView.
/// Avoids broadcasting LVM_SETITEMSTATE(-1, 0) across all rows when only one row or no row is selected.
pub fn setSingleSelection(list: win.HWND, target: ?usize, ensure_visible: bool) void {
    setSingleSelectionFrom(list, selectedIndex(list), target, ensure_visible);
}

/// Clears selection on all items only if any item is currently selected.
pub fn clearSelection(list: win.HWND) void {
    setSingleSelection(list, null, false);
}

/// Handles LVN_ODFINDITEMW for any virtual ListView, always returning -1 on mismatch
/// (never 0, which ComCtl32 interprets as a match on row 0).
pub fn findItem(
    find: *const windows.NMLVFINDITEMW,
    count: usize,
    ctx: anytype,
    comptime itemText: fn (@TypeOf(ctx), usize) []const u8,
) win.LRESULT {
    const flags = find.lvfi.flags;
    if (count == 0 or find.lvfi.psz == null or flags & (windows.LVFI_PARAM | windows.LVFI_NEARESTXY) != 0) return -1;
    const until: [*:0]const u16 = @ptrCast(find.lvfi.psz);
    var stack = std.heap.stackFallback(256, allocator);
    const scratch = stack.get();
    const query = std.unicode.utf16LeToUtf8Alloc(scratch, std.mem.span(until)) catch return -1;
    defer scratch.free(query);
    if (query.len == 0) return -1;
    const start: usize = @intCast(@max(0, find.iStart));
    const wrap = flags & windows.LVFI_WRAP != 0;
    // Both prefix flags imply a text search even without LVFI_STRING.
    const prefix = flags & (windows.LVFI_PARTIAL | windows.LVFI_SUBSTRING) != 0;
    for (0..count) |offset| {
        var index = start + offset;
        if (index >= count) {
            if (!wrap) break;
            index %= count;
        }
        const candidate = itemText(ctx, index);
        if (if (prefix) std.ascii.startsWithIgnoreCase(candidate, query) else std.ascii.eqlIgnoreCase(candidate, query))
            return @intCast(index);
    }
    return -1;
}

test "virtual_list.findItem matches prefix/exact with wrap and returns -1 on mismatch" {
    try @import("test_mode.zig").requireHeadless();
    const items: []const []const u8 = &.{ "Alpha", "Beta", "Gamma" };
    const getter = struct {
        fn get(slice: []const []const u8, index: usize) []const u8 {
            return slice[index];
        }
    }.get;

    var find = std.mem.zeroes(windows.NMLVFINDITEMW);
    find.iStart = 0;
    find.lvfi.flags = windows.LVFI_STRING | windows.LVFI_PARTIAL | windows.LVFI_WRAP;
    find.lvfi.psz = windows.wide("be").ptr;
    try std.testing.expectEqual(@as(win.LRESULT, 1), findItem(&find, items.len, items, getter));

    find.lvfi.psz = windows.wide("zzz").ptr;
    try std.testing.expectEqual(@as(win.LRESULT, -1), findItem(&find, items.len, items, getter));

    find.iStart = 2;
    find.lvfi.psz = windows.wide("al").ptr;
    try std.testing.expectEqual(@as(win.LRESULT, 0), findItem(&find, items.len, items, getter));

    find.lvfi.flags = windows.LVFI_STRING | windows.LVFI_PARTIAL;
    try std.testing.expectEqual(@as(win.LRESULT, -1), findItem(&find, items.len, items, getter));
}
