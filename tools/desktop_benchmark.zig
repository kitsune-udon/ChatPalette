const std = @import("std");
const spec_constants = @import("spec_constants");
const storage = @import("storage");
const desktop = @import("desktop");
const palette = desktop.exports.palette;
const management = desktop.exports.management;
const windows = @import("desktop_win");
const samples = @import("samples.zig");
const files = @import("tool_support").files;
const win = windows.api;

fn repaint(hwnd: win.HWND) !void {
    if (win.RedrawWindow(hwnd, null, null, win.RDW_INVALIDATE | win.RDW_ALLCHILDREN | win.RDW_UPDATENOW) == 0) {
        return error.CouldNotRepaintBenchmarkWindow;
    }
}

fn arrange(hwnd: win.HWND) !void {
    // Measure synchronous paint without moving the foreground or sending keyboard input.
    _ = win.ShowWindow(hwnd, win.SW_SHOWNOACTIVATE);
    if (win.IsWindowVisible(hwnd) == 0) return error.BenchmarkWindowNotVisible;
    try repaint(hwnd);
}

const Operation = enum { management_first, management_update, palette_list, palette_search };

fn measure(
    alloc: std.mem.Allocator,
    panel: *palette.Palette,
    manager: *management.Management,
    connection: *storage.Store,
    snapshot: *storage.Snapshot,
    history: *storage.LibraryHistory,
    operation: Operation,
    repeats: usize,
) !samples.Sample {
    const shared = snapshot.sharedItems();
    const count = shared.len();
    const count_expected: usize = if (operation == .palette_search) blk: {
        var num: usize = 0;
        var it = shared.chunks();
        while (it.next()) |chunk| {
            for (chunk) |item| {
                if (std.mem.indexOf(u8, item.text, "body 9") != null) num += 1;
            }
        }
        break :blk @min(num, spec_constants.palette_max_rows);
    } else @min(count, spec_constants.palette_max_rows);
    const readings = try alloc.alloc(f64, repeats);
    var timer = try std.time.Timer.start();
    for (0..repeats + 1) |iteration| {
        var elapsed: f64 = undefined;
        switch (operation) {
            .management_first => {
                manager.close();
                timer.reset();
                try manager.open(panel.window, connection, snapshot, history);
                try arrange(manager.window);
                elapsed = samples.milliseconds(&timer);
            },
            .management_update => {
                // Mutate one item outside the timed interval so manager.refresh() exercises
                // real PublishedList rebuilding and LVM_SETITEMCOUNT rather than a pointer no-op.
                if (count > 0) {
                    const first = snapshot.sharedItems().at(0);
                    const next_text = if (iteration % 2 == 0) "body 0 updated-a" else "body 0 updated-b";
                    _ = try history.item(connection, snapshot, "", .{
                        .edit = .{
                            .id = first.id,
                            .values = .{ .name = first.name, .text = next_text, .slot = first.slot },
                        },
                    });
                    panel.refreshSnapshot(snapshot);
                }
                timer.reset();
                manager.refresh();
                try repaint(manager.window);
                elapsed = samples.milliseconds(&timer);
            },
            .palette_list, .palette_search => {
                windows.setText(panel.search, if (operation == .palette_search) "body 9" else "");
                timer.reset();
                panel.refreshItems();
                try repaint(panel.window);
                elapsed = samples.milliseconds(&timer);
            },
        }
        switch (operation) {
            .management_first, .management_update => {
                const items = win.SendMessageW(manager.list, windows.LVM_GETITEMCOUNT, 0, 0);
                if (items < 0 or count != @as(usize, @intCast(items))) return error.WrongManagementCount;
            },
            .palette_list, .palette_search => {
                if (panel.count != count_expected) return error.WrongPaletteCount;
                const actual = win.SendMessageW(panel.list, windows.LVM_GETITEMCOUNT, 0, 0);
                if (actual < 0 or count_expected != @as(usize, @intCast(actual))) return error.WrongPaletteCount;
            },
        }
        if (iteration != 0) readings[iteration - 1] = elapsed;
    }
    return samples.summarize(alloc, count, @tagName(operation), readings);
}

pub fn main() !void {
    try windows.enableSystemDpi();
    const allocator = std.heap.c_allocator;
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    if (args.len < 3) return error.ExpectedOutputDirectoryAndRepeats;
    const repeats = try std.fmt.parseUnsigned(usize, args[2], 10);
    if (repeats < 1 or repeats > 100) return error.InvalidBenchmarkRepeats;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const counts = try samples.parseCounts(alloc, args[3..]);
    const prepared = try files.prepareNewOutputPath(alloc, args[1]);
    try std.fs.cwd().makeDir(prepared.absolute);
    var output = try std.fs.cwd().openDir(prepared.absolute, .{ .no_follow = true });
    defer output.close();
    const path = try std.fs.cwd().realpathAlloc(alloc, prepared.absolute);
    const db_path = try std.fs.path.join(alloc, &.{ path, "settings.db" });
    var connection = try storage.Store.open(allocator, db_path);
    defer connection.close();

    var timer = try std.time.Timer.start();
    var panel: palette.Palette = .{};
    try panel.open(null);
    defer panel.close();
    try arrange(panel.window);
    const initial = samples.milliseconds(&timer);
    const operations = [_]Operation{ .management_first, .management_update, .palette_list, .palette_search };
    const result = try alloc.alloc(samples.Sample, 1 + counts.len * operations.len);
    const cold = try alloc.dupe(f64, &.{initial});
    result[0] = try samples.summarize(alloc, 0, "palette_create_and_show", cold);

    for (counts, 0..) |count, index| {
        var fixture = std.heap.ArenaAllocator.init(allocator);
        defer fixture.deinit();
        try connection.save(try samples.synthetic(storage, fixture.allocator(), count));
        var snapshot = try connection.load(allocator);
        defer snapshot.deinit();
        defer panel.refresh(.{});
        panel.refreshSnapshot(&snapshot);
        var history = storage.LibraryHistory.init(allocator);
        defer history.deinit();
        var manager: management.Management = .{};
        defer manager.close();
        for (operations, result[1 + index * operations.len ..][0..operations.len]) |operation, *entry| {
            entry.* = try measure(alloc, &panel, &manager, &connection, &snapshot, &history, operation, repeats);
        }
    }
    const report = try samples.formatMeasurementsJson(alloc, "desktop-controls", repeats, result);
    try files.writeNew(output, samples.measurement_file, report);
}
