const std = @import("std");
const store = @import("storage");
const files = @import("files.zig");
const manifest = @import("manifest.zig");
const process = @import("process.zig");
const samples = @import("samples.zig");
const Sample = samples.Sample;

const Operation = enum {
    edit,
    edit_direct,
    swap,
    swap_direct,
    undo,
    undo_direct,
    reverse,
    validate,
    load,
};

fn measure(
    backing: std.mem.Allocator,
    alloc: std.mem.Allocator,
    db: *store.Store,
    baseline: store.Data,
    operation: Operation,
    repeats: usize,
) !Sample {
    const original = baseline.shared_items;
    const edited = try alloc.dupe(store.Item, original);
    defer alloc.free(edited);
    const middle = original.len / 2;
    var target = baseline;
    switch (operation) {
        .edit, .edit_direct => edited[middle].text = "edited",
        .swap, .swap_direct, .undo, .undo_direct => if (original.len > 1) {
            const other = middle - 1;
            std.mem.swap(store.Item, &edited[middle], &edited[other]);
        },
        .reverse => std.mem.reverse(store.Item, edited),
        .validate, .load => {},
    }
    if (operation != .undo and operation != .undo_direct) target.shared_items = edited;
    const sample_values = try alloc.alloc(f64, repeats);
    var timer = try std.time.Timer.start();
    for (0..repeats + 1) |iteration| {
        // Restore the precondition outside the timed interval.
        if (operation == .undo) {
            var changed = baseline;
            changed.shared_items = edited;
            try db.saveLibrary(changed);
        } else if (operation != .load and operation != .validate) {
            try db.saveLibrary(baseline);
        }
        var elapsed: f64 = undefined;
        var snapshot: store.Snapshot = undefined;
        switch (operation) {
            .load => {
                timer.reset();
                snapshot = try db.load(backing);
                elapsed = samples.milliseconds(&timer);
            },
            .validate => {
                var iter_arena = std.heap.ArenaAllocator.init(backing);
                defer iter_arena.deinit();
                timer.reset();
                try store.validate(iter_arena.allocator(), target);
                elapsed = samples.milliseconds(&timer);
                if (iteration != 0) sample_values[iteration - 1] = elapsed;
                continue;
            },
            .edit_direct => {
                var current = try db.load(backing);
                defer current.deinit();
                var history = store.LibraryHistory.init(backing);
                defer history.deinit();
                const id = current.data.shared_items[middle].id;
                const name = current.data.shared_items[middle].name;
                const slot = current.data.shared_items[middle].slot;
                timer.reset();
                _ = try history.item(db, &current, "", .{ .edit = .{ .id = id, .values = .{ .name = name, .text = "edited", .slot = slot } } });
                elapsed = samples.milliseconds(&timer);
                snapshot = try db.load(backing);
            },
            .swap_direct => {
                var current = try db.load(backing);
                defer current.deinit();
                var history = store.LibraryHistory.init(backing);
                defer history.deinit();
                const id = current.data.shared_items[middle].id;
                timer.reset();
                if (original.len > 1) _ = try history.item(db, &current, "", .{ .up = id });
                elapsed = samples.milliseconds(&timer);
                snapshot = try db.load(backing);
            },
            .undo_direct => {
                var current = try db.load(backing);
                defer current.deinit();
                var history = store.LibraryHistory.init(backing);
                defer history.deinit();
                if (original.len > 1) _ = try history.item(db, &current, "", .{ .up = current.data.shared_items[middle].id });
                timer.reset();
                if (original.len > 1) _ = try history.undo(db, &current);
                elapsed = samples.milliseconds(&timer);
                snapshot = try db.load(backing);
            },
            else => {
                timer.reset();
                try db.saveLibrary(target);
                elapsed = samples.milliseconds(&timer);
                snapshot = try db.load(backing);
            },
        }
        defer snapshot.deinit();
        if (!target.eql(snapshot.data)) {
            const actual = snapshot.data;
            std.debug.print("合成計測の照合失敗　{d}件 {s} {d}回目　読戻し件数 {d}\n", .{
                original.len, @tagName(operation), iteration + 1, actual.shared_items.len,
            });
            for (target.shared_items[0..@min(target.shared_items.len, actual.shared_items.len)], actual.shared_items[0..@min(target.shared_items.len, actual.shared_items.len)], 0..) |want, observed, row| {
                if (!std.mem.eql(u8, want.id, observed.id) or !std.mem.eql(u8, want.name, observed.name) or
                    !std.mem.eql(u8, want.text, observed.text) or want.slot != observed.slot)
                {
                    std.debug.print("合成データの先頭不一致 行 {d}　弾幕ID {s} / {s}\n", .{ row + 1, want.id, observed.id });
                    break;
                }
            }
            return error.MeasurementChangedData;
        }
        if (iteration != 0) sample_values[iteration - 1] = elapsed;
    }
    return samples.summarize(alloc, original.len, @tagName(operation), sample_values);
}

fn dataBench(
    backing: std.mem.Allocator,
    alloc: std.mem.Allocator,
    output: []const u8,
    repeats: usize,
    counts: []const usize,
    load_only: bool,
) ![]const Sample {
    const operations: []const Operation = if (load_only) &.{.load} else &.{ .edit, .edit_direct, .swap, .swap_direct, .undo, .undo_direct, .reverse, .validate };
    const result = try alloc.alloc(Sample, counts.len * operations.len);
    for (counts, 0..) |count, index| {
        var fixture = std.heap.ArenaAllocator.init(backing);
        defer fixture.deinit();
        const scratch = fixture.allocator();
        const path = try std.fs.path.join(scratch, &.{ output, try std.fmt.allocPrint(scratch, "synthetic-{d}.db", .{count}) });
        var db = try store.Store.open(backing, path);
        defer db.close();
        const data = try samples.synthetic(store, scratch, count);
        try db.save(data);
        for (operations, result[index * operations.len ..][0..operations.len]) |operation, *slot| {
            slot.* = try measure(backing, alloc, &db, data, operation, repeats);
        }
    }
    return result;
}

fn startupBench(
    alloc: std.mem.Allocator,
    output: []const u8,
    repeats: usize,
    exe: []const u8,
) ![]const Sample {
    const sealed = try files.SealedFile.open(alloc, exe);
    defer sealed.close();
    const home = try std.fs.path.join(alloc, &.{ output, "runtime" });
    try std.fs.cwd().makeDir(home);
    var runtime = try std.fs.cwd().openDir(home, .{ .no_follow = true });
    defer runtime.close();
    const runtime_app = try sealed.copyVerifiedSealedOr(alloc, runtime, home, manifest.app_name, error.ExecutableChangedDuringTest);
    defer runtime_app.close();
    const warmup_path = try std.fs.path.join(alloc, &.{ output, "warmup" });
    try std.fs.cwd().makeDir(warmup_path);
    var warmup = try std.fs.cwd().openDir(warmup_path, .{ .no_follow = true });
    defer warmup.close();
    if (!(try process.run(alloc, &.{ runtime_app.path, "--smoke" }, home, warmup, 120_000)).passed()) return error.BenchmarkTestFailed;
    const database = "data/settings.db";
    const data_sha = try files.readDigest(runtime, database);
    const measurements = try alloc.alloc(f64, repeats);
    for (measurements, 1..) |*value, i| {
        const path = try std.fs.path.join(alloc, &.{ output, try std.fmt.allocPrint(alloc, "trial-{d}", .{i}) });
        try std.fs.cwd().makeDir(path);
        var trial = try std.fs.cwd().openDir(path, .{ .no_follow = true });
        defer trial.close();
        const result = try process.run(alloc, &.{ runtime_app.path, "--smoke" }, home, trial, 120_000);
        if (!result.passed()) return error.BenchmarkTestFailed;
        if (!std.mem.eql(u8, &data_sha, &(try files.readDigest(runtime, database)))) return error.BenchmarkChangedDatabase;
        value.* = @floatFromInt(result.elapsed_ms);
    }
    try runtime_app.verifyUnchangedOr(error.ExecutableChangedDuringTest);
    const summary = try alloc.alloc(Sample, 1);
    summary[0] = try samples.summarize(alloc, 0, "process_start_to_smoke_exit", measurements);
    return summary;
}

pub fn run(allocator: std.mem.Allocator, mode: []const u8, output: []const u8, raw_repeats: []const u8, data: []const []const u8) !void {
    const repeats = try std.fmt.parseUnsigned(usize, raw_repeats, 10);
    if (repeats < 1 or repeats > 100) return error.InvalidBenchmarkRepeats;
    const startup = std.mem.eql(u8, mode, "startup");
    const load_only = std.mem.eql(u8, mode, "load");
    if (startup) {
        if (data.len != 1) return error.InvalidArguments;
    } else if (!load_only and !std.mem.eql(u8, mode, "storage")) {
        return error.InvalidArguments;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const counts: []const usize = if (startup) &.{} else try samples.parseCounts(alloc, data);
    const prepared = try files.prepareNewOutputPath(alloc, output);
    try std.fs.cwd().makeDir(prepared.absolute);
    const absolute = try std.fs.cwd().realpathAlloc(alloc, prepared.absolute);
    const summary = if (startup)
        try startupBench(alloc, absolute, repeats, data[0])
    else
        try dataBench(allocator, alloc, absolute, repeats, counts, load_only);
    const report = try samples.formatMeasurementsJson(alloc, mode, repeats, summary);
    var directory = try std.fs.cwd().openDir(absolute, .{ .no_follow = true });
    defer directory.close();
    try files.writeNew(directory, samples.measurement_file, report);
}

const MeasuredEntry = struct {
    items: usize,
    operation: []const u8,
    median_ms: f64,
};

const MeasuredReport = struct {
    mode: []const u8,
    measurements: []const MeasuredEntry,
};

fn findMedian(report: MeasuredReport, items: usize, operation: []const u8) !f64 {
    for (report.measurements) |entry| {
        if (entry.items == items and std.mem.eql(u8, entry.operation, operation)) {
            if (!std.math.isFinite(entry.median_ms) or entry.median_ms < 0) return error.InvalidBenchmarkMeasurement;
            return entry.median_ms;
        }
    }
    return error.MissingBenchmarkMeasurement;
}

pub fn checkBudgetJson(
    allocator: std.mem.Allocator,
    load_json: []const u8,
    storage_json: []const u8,
    startup_json: []const u8,
    ui_json: []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const load_report = try std.json.parseFromSliceLeaky(MeasuredReport, alloc, load_json, opts);
    const storage_report = try std.json.parseFromSliceLeaky(MeasuredReport, alloc, storage_json, opts);
    const startup_report = try std.json.parseFromSliceLeaky(MeasuredReport, alloc, startup_json, opts);
    const ui_report = try std.json.parseFromSliceLeaky(MeasuredReport, alloc, ui_json, opts);

    if (!std.mem.eql(u8, load_report.mode, "load") or
        !std.mem.eql(u8, storage_report.mode, "storage") or
        !std.mem.eql(u8, startup_report.mode, "startup") or
        !std.mem.eql(u8, ui_report.mode, "desktop-controls"))
        return error.InvalidBenchmarkMode;

    // Load budgets (2-3x headroom above healthy baseline to catch structural O(N^2) regressions without host jitter).
    if (try findMedian(load_report, 1000, "load") > 10.0) return error.BenchmarkBudgetExceeded;
    if (try findMedian(load_report, 10000, "load") > 30.0) return error.BenchmarkBudgetExceeded;

    // Storage 10k budgets: enforce both absolute ceiling and structural speedup of DirectMutation over full rewrite.
    const edit = try findMedian(storage_report, 10000, "edit");
    const edit_direct = try findMedian(storage_report, 10000, "edit_direct");
    const swap = try findMedian(storage_report, 10000, "swap");
    const swap_direct = try findMedian(storage_report, 10000, "swap_direct");
    const undo = try findMedian(storage_report, 10000, "undo");
    const undo_direct = try findMedian(storage_report, 10000, "undo_direct");
    const validate = try findMedian(storage_report, 10000, "validate");
    if (edit_direct > 15.0 or swap_direct > 15.0 or undo_direct > 15.0 or validate > 15.0)
        return error.BenchmarkBudgetExceeded;
    if (edit_direct * 1.5 >= edit or swap_direct * 1.5 >= swap or undo_direct * 1.5 >= undo)
        return error.DirectMutationSpeedupLost;

    // Startup budget (--smoke median).
    if (try findMedian(startup_report, 0, "process_start_to_smoke_exit") > 250.0)
        return error.BenchmarkBudgetExceeded;

    // Desktop UI 10k budgets.
    if (try findMedian(ui_report, 10000, "management_update") > 25.0 or
        try findMedian(ui_report, 10000, "palette_list") > 35.0 or
        try findMedian(ui_report, 10000, "palette_search") > 35.0)
        return error.BenchmarkBudgetExceeded;
}

pub fn checkBudget(
    allocator: std.mem.Allocator,
    load_path: []const u8,
    storage_path: []const u8,
    startup_path: []const u8,
    ui_path: []const u8,
) !void {
    const cwd = std.fs.cwd();
    const limit = 4 * 1024 * 1024;
    const load_json = try cwd.readFileAlloc(allocator, load_path, limit);
    defer allocator.free(load_json);
    const storage_json = try cwd.readFileAlloc(allocator, storage_path, limit);
    defer allocator.free(storage_json);
    const startup_json = try cwd.readFileAlloc(allocator, startup_path, limit);
    defer allocator.free(startup_json);
    const ui_json = try cwd.readFileAlloc(allocator, ui_path, limit);
    defer allocator.free(ui_json);
    try checkBudgetJson(allocator, load_json, storage_json, startup_json, ui_json);
}

test "benchmark checkBudgetJson accepts healthy baselines and rejects structural regressions" {
    const alloc = std.testing.allocator;
    const ok_load =
        \\{"mode":"load","measurements":[{"items":1000,"operation":"load","median_ms":0.98},{"items":10000,"operation":"load","median_ms":8.5}]}
    ;
    const ok_storage =
        \\{"mode":"storage","measurements":[
        \\{"items":10000,"operation":"edit","median_ms":13.4},{"items":10000,"operation":"edit_direct","median_ms":4.8},
        \\{"items":10000,"operation":"swap","median_ms":14.1},{"items":10000,"operation":"swap_direct","median_ms":5.2},
        \\{"items":10000,"operation":"undo","median_ms":14.2},{"items":10000,"operation":"undo_direct","median_ms":5.3},
        \\{"items":10000,"operation":"validate","median_ms":3.1}]}
    ;
    const ok_startup =
        \\{"mode":"startup","measurements":[{"items":0,"operation":"process_start_to_smoke_exit","median_ms":103}]}
    ;
    const ok_ui =
        \\{"mode":"desktop-controls","measurements":[
        \\{"items":10000,"operation":"management_update","median_ms":8.7},
        \\{"items":10000,"operation":"palette_list","median_ms":11.5},
        \\{"items":10000,"operation":"palette_search","median_ms":13.1}]}
    ;
    try checkBudgetJson(alloc, ok_load, ok_storage, ok_startup, ok_ui);

    const direct_lost =
        \\{"mode":"storage","measurements":[
        \\{"items":10000,"operation":"edit","median_ms":13.4},{"items":10000,"operation":"edit_direct","median_ms":12.5},
        \\{"items":10000,"operation":"swap","median_ms":14.1},{"items":10000,"operation":"swap_direct","median_ms":5.2},
        \\{"items":10000,"operation":"undo","median_ms":14.2},{"items":10000,"operation":"undo_direct","median_ms":5.3},
        \\{"items":10000,"operation":"validate","median_ms":3.1}]}
    ;
    try std.testing.expectError(error.DirectMutationSpeedupLost, checkBudgetJson(alloc, ok_load, direct_lost, ok_startup, ok_ui));

    const slow_search =
        \\{"mode":"desktop-controls","measurements":[
        \\{"items":10000,"operation":"management_update","median_ms":8.7},
        \\{"items":10000,"operation":"palette_list","median_ms":11.5},
        \\{"items":10000,"operation":"palette_search","median_ms":42.0}]}
    ;
    try std.testing.expectError(error.BenchmarkBudgetExceeded, checkBudgetJson(alloc, ok_load, ok_storage, ok_startup, slow_search));

    const missing_op =
        \\{"mode":"load","measurements":[{"items":1000,"operation":"load","median_ms":0.98}]}
    ;
    try std.testing.expectError(error.MissingBenchmarkMeasurement, checkBudgetJson(alloc, missing_op, ok_storage, ok_startup, ok_ui));
}
