const std = @import("std");
const files = @import("files.zig");
const project_manifest = @import("manifest.zig");
const reports = @import("reports.zig");
const zip = @import("zip.zig");

const max_file_bytes = 256 * 1024 * 1024;
const manifest_limit = 4 * 1024 * 1024;
const app_name = project_manifest.app_name;
const source_roots = project_manifest.source_roots;
const isSourceFile = project_manifest.isSourceFile;
const packaged_files = project_manifest.packaged_files;
const validVersion = project_manifest.validVersion;

fn sourcePaths(alloc: std.mem.Allocator, project: std.fs.Dir) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.append(alloc, "build.zig");
    if (project.access("build.zig.zon", .{})) |_| {
        try paths.append(alloc, "build.zig.zon");
    } else |err| if (err != error.FileNotFound) {
        return err;
    }
    for (packaged_files) |name| try paths.append(alloc, name);
    for (project_manifest.extra_source_files) |name| try paths.append(alloc, name);
    for (source_roots) |root| {
        var dir = try project.openDir(root, .{ .iterate = true, .no_follow = true });
        defer dir.close();
        var walk = try dir.walk(alloc);
        defer walk.deinit();
        while (try walk.next()) |entry| {
            if (entry.kind != .file or !isSourceFile(root, entry.basename)) continue;
            const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, entry.path });
            std.mem.replaceScalar(u8, path, '\\', '/');
            try paths.append(alloc, path);
        }
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return paths.toOwnedSlice(alloc);
}

const NamedDigest = struct { name: []const u8, digest: files.Digest };

fn sourceManifest(alloc: std.mem.Allocator, project: std.fs.Dir, precomputed: []const NamedDigest) ![]u8 {
    const paths = try sourcePaths(alloc, project);
    var result = std.Io.Writer.Allocating.init(alloc);
    for (paths) |path| {
        const sha = frozen: {
            for (precomputed) |item| {
                if (std.mem.eql(u8, path, item.name)) break :frozen item.digest;
            }
            break :frozen try files.readDigest(project, path);
        };
        try zip.writeManifestLine(&result.writer, sha, path);
    }
    return result.toOwnedSlice();
}

pub fn makeCandidate(allocator: std.mem.Allocator, app: []const u8, expected_sha: []const u8, root: []const u8, output: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const expected = files.parseHexDigest(expected_sha) catch return error.InvalidTestedExecutableDigest;
    return package(alloc, app, expected, root, output);
}

fn package(
    alloc: std.mem.Allocator,
    app: []const u8,
    expected: files.Digest,
    root: []const u8,
    output: []const u8,
) !void {
    var project = try std.fs.cwd().openDir(root, .{});
    defer project.close();
    const executable = try std.fs.cwd().readFileAlloc(alloc, app, max_file_bytes);
    const app_sha = files.digest(executable);
    if (!std.mem.eql(u8, &expected, &app_sha)) return error.ExecutableChangedSinceTesting;

    var entries: [packaged_files.len + 2]zip.Entry = undefined;
    var packaged_digests: [packaged_files.len]NamedDigest = undefined;
    entries[0] = .{ .name = app_name, .bytes = executable };
    var version: []const u8 = "";
    for (packaged_files, entries[1 .. 1 + packaged_files.len], &packaged_digests) |name, *entry, *cached| {
        const bytes = try project.readFileAlloc(alloc, name, max_file_bytes);
        entry.* = .{ .name = name, .bytes = bytes };
        cached.* = .{ .name = name, .digest = files.digest(bytes) };
        if (std.mem.eql(u8, name, "VERSION")) version = std.mem.trim(u8, bytes, " \t\r\n");
    }
    if (!validVersion(version)) return error.InvalidReleaseVersion;
    var manifest_builder = std.Io.Writer.Allocating.init(alloc);
    try zip.writeManifestLine(&manifest_builder.writer, app_sha, app_name);
    for (packaged_digests) |item| {
        try zip.writeManifestLine(&manifest_builder.writer, item.digest, item.name);
    }
    const manifest = try manifest_builder.toOwnedSlice();
    entries[entries.len - 1] = .{ .name = zip.manifest_name, .bytes = manifest };
    const sources = try sourceManifest(alloc, project, &packaged_digests);

    const out_path = try files.prepareNewOutputPath(alloc, output);
    const out_absolute = out_path.absolute;
    const stage_path = try files.newDirectory(alloc, out_path.parent, "candidate-");
    errdefer std.debug.print("候補の作業ファイルを保持しました {s}\n", .{stage_path});

    const archive_name = try std.fmt.allocPrint(alloc, "ChatPalette-{s}.zip", .{version});
    const report_name = try std.fmt.allocPrint(alloc, "ChatPalette-{s}.rehearsal.json", .{version});
    {
        var stage = try std.fs.cwd().openDir(stage_path, .{});
        defer stage.close();
        {
            const file = try stage.createFile(archive_name, .{ .exclusive = true });
            defer file.close();
            var buffer: [16 * 1024]u8 = undefined;
            var writer = file.writer(&buffer);
            try zip.create(alloc, &writer.interface, &entries);
            try file.sync();
        }
        const archive_path = try std.fs.path.join(alloc, &.{ stage_path, archive_name });
        const archive = try files.openImmutable(alloc, archive_path);
        defer archive.close(); // Windows requires the child to be closed before renaming the stage.
        const archive_sha = try zip.verify(alloc, archive, manifest);
        try files.writeNew(stage, zip.manifest_name, manifest);
        try files.writeNew(stage, "SOURCE-SHA256SUMS", sources);
        const archive_hex = files.hex(archive_sha);
        const app_hex = files.hex(app_sha);
        const manifest_hex = files.hex(files.digest(manifest));
        const sources_hex = files.hex(files.digest(sources));
        const report = try std.json.Stringify.valueAlloc(alloc, reports.ReleaseValidation{
            .Version = version,
            .Archive = archive_name,
            .ArchiveSHA256 = &archive_hex,
            .ExecutableSHA256 = &app_hex,
            .ArchiveManifestSHA256 = &manifest_hex,
            .SourceManifestSHA256 = &sources_hex,
            .Verification = "Rehearsal",
        }, .{ .whitespace = .indent_2 });
        try files.writeNew(stage, report_name, report);
    }
    try files.publish(alloc, stage_path, out_absolute);
}

const VerifiedArchive = struct {
    file: std.fs.File,
    manifest: []const u8,
    digest: files.Digest,

    fn open(scratch: std.mem.Allocator, archive: []const u8, manifest_path: []const u8) !VerifiedArchive {
        const manifest = try std.fs.cwd().readFileAlloc(scratch, manifest_path, manifest_limit);
        const archive_path = try std.fs.cwd().realpathAlloc(scratch, archive);
        const file = try files.openImmutable(scratch, archive_path);
        errdefer file.close();
        return .{ .file = file, .manifest = manifest, .digest = try zip.verify(scratch, file, manifest) };
    }
};

pub fn verifyCandidate(allocator: std.mem.Allocator, archive: []const u8, manifest_path: []const u8) !files.Digest {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const verified = try VerifiedArchive.open(arena.allocator(), archive, manifest_path);
    defer verified.file.close();
    return verified.digest;
}

/// Verify against the detached manifest before opening any archive path for extraction.
pub fn extractCandidate(allocator: std.mem.Allocator, archive: []const u8, manifest_path: []const u8, output: []const u8) !files.Digest {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const verified = try VerifiedArchive.open(alloc, archive, manifest_path);
    defer verified.file.close();
    try extractVerified(alloc, verified.file, verified.manifest, output);
    return verified.digest;
}

fn extractVerified(alloc: std.mem.Allocator, file: std.fs.File, manifest: []const u8, output: []const u8) !void {
    const out_path = try files.prepareNewOutputPath(alloc, output);
    const out_absolute = out_path.absolute;
    const stage_path = try files.newDirectory(alloc, out_path.parent, "extracted-");
    errdefer std.debug.print("展開検証の作業ファイルを保持しました {s}\n", .{stage_path});
    {
        var directory = try std.fs.cwd().openDir(stage_path, .{ .iterate = true, .no_follow = true });
        defer directory.close();
        var read_buffer: [8192]u8 = undefined;
        var reader = file.reader(&read_buffer);
        try std.zip.extract(directory, &reader, .{});
        try zip.verifyTree(alloc, directory, manifest);
    }
    try files.publish(alloc, stage_path, out_absolute);
}

test "archive validation holds the same immutable Windows handle for verification and hashing" {
    const alloc = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const entries = [_]zip.Entry{.{ .name = "README.md", .bytes = "verified release instructions" }};
    const manifest = try zip.makeManifest(alloc, &entries);
    defer alloc.free(manifest);
    {
        const file = try temporary.dir.createFile("owned.zip", .{ .exclusive = true });
        defer file.close();
        var buffer: [2048]u8 = undefined;
        var writer = file.writer(&buffer);
        try zip.create(alloc, &writer.interface, &(entries ++ .{zip.Entry{ .name = zip.manifest_name, .bytes = manifest }}));
    }
    const original = try files.readDigest(temporary.dir, "owned.zip");
    const archive = try temporary.dir.realpathAlloc(alloc, "owned.zip");
    defer alloc.free(archive);
    const replacement = try std.mem.concat(alloc, u8, &.{ archive, ".original" });
    defer alloc.free(replacement);
    {
        const file = try files.openImmutable(alloc, archive);
        defer file.close();
        if (temporary.dir.createFile("owned.zip", .{ .truncate = true })) |writer| {
            writer.close();
            return error.ImmutableArchiveWasWritable;
        } else |_| {}
        if (files.publishWithPolicy(alloc, archive, replacement, .immediate)) |_| {
            return error.ImmutableArchiveWasMovable;
        } else |_| {}
        try std.testing.expectEqual(original, try zip.verify(alloc, file, manifest));
    }
    try files.publish(alloc, archive, replacement);
    const writer = try temporary.dir.openFile("owned.zip.original", .{ .mode = .write_only });
    writer.close();
    try std.testing.expectEqual(original, try files.readDigest(temporary.dir, "owned.zip.original"));
}

test "SemVer only permits portable archive names" {
    for ([_][]const u8{ "0.8.0", "1.0.0-rc.1", "1.0.0+007", "1.0.0-rc.0+20261118" }) |value| {
        try std.testing.expect(validVersion(value));
    }
    for ([_][]const u8{ "1.02.0", "1.0", "1.0.0-01", "1.0.0+", "1.0.0-rc..1", "1.0.0+../data" }) |value| {
        try std.testing.expect(!validVersion(value));
    }
}

test "candidate packaging requires tested bytes and excludes the user's data" {
    const alloc = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const absolute = try temporary.dir.realpathAlloc(alloc, ".");
    defer alloc.free(absolute);
    try temporary.dir.makePath("docs/user");
    try temporary.dir.makePath("docs/developer");
    try temporary.dir.makeDir("src");
    try temporary.dir.makeDir("tools");
    try temporary.dir.makePath("tests/desktop");
    try temporary.dir.makePath("tests/integration");
    try temporary.dir.makePath("tests/.tmp");
    try temporary.dir.makeDir("data");
    try files.writeNew(temporary.dir, "data/settings.db", "private");
    try files.writeNew(temporary.dir, "src/main.zig", "pub fn main() void {}");
    try files.writeNew(temporary.dir, "src/app.rc", "1 24 \"app.manifest\"\n");
    try files.writeNew(temporary.dir, "src/app.manifest", "<assembly/>\n");
    try files.writeNew(temporary.dir, "tools/main.zig", "pub fn main() void {}");
    try files.writeNew(temporary.dir, "tests/desktop/desktop_tests.zig", "test {}\n");
    try files.writeNew(temporary.dir, "tests/integration/startup_test.zig", "pub fn main() void {}");
    try files.writeNew(temporary.dir, "tests/.tmp/old.zig", "old test output");
    try files.writeNew(temporary.dir, "tests/unregistered.zig", "outside integration sources");
    try files.writeNew(temporary.dir, "build.zig", "");
    try files.writeNew(temporary.dir, "Fixture.exe", "fixture bytes");
    for (packaged_files) |name| {
        try files.writeNew(temporary.dir, name, if (std.mem.eql(u8, name, "VERSION")) "1.0.0-rc.1\n" else "provided");
    }
    for (project_manifest.extra_source_files) |name| {
        try files.writeNew(temporary.dir, name, "# architecture spec\n");
    }
    const app = try std.fs.path.join(alloc, &.{ absolute, "Fixture.exe" });
    defer alloc.free(app);
    const candidate = try std.fs.path.join(alloc, &.{ absolute, "candidate" });
    defer alloc.free(candidate);
    const bad = files.hex(files.digest("different executable"));
    try std.testing.expectError(error.ExecutableChangedSinceTesting, makeCandidate(alloc, app, &bad, absolute, candidate));
    try std.testing.expectError(error.FileNotFound, temporary.dir.access("candidate", .{}));
    const trusted = files.hex(files.digest("fixture bytes"));
    try makeCandidate(alloc, app, &trusted, absolute, candidate);
    try std.testing.expectError(error.OutputExists, makeCandidate(alloc, app, &trusted, absolute, candidate));
    try std.testing.expectError(error.FileNotFound, temporary.dir.access("candidate/ChatPalette-1.0.0-rc.1.validation.json", .{}));
    const rehearsal = try temporary.dir.readFileAlloc(alloc, "candidate/ChatPalette-1.0.0-rc.1.rehearsal.json", 4096);
    defer alloc.free(rehearsal);
    try std.testing.expect(std.mem.indexOf(u8, rehearsal, "\"Verification\": \"Rehearsal\"") != null);

    const manifest = try std.fs.path.join(alloc, &.{ candidate, zip.manifest_name });
    defer alloc.free(manifest);
    const archive = try std.fs.path.join(alloc, &.{ candidate, "ChatPalette-1.0.0-rc.1.zip" });
    defer alloc.free(archive);
    const clean = try std.fs.path.join(alloc, &.{ absolute, "clean" });
    defer alloc.free(clean);
    const verified = try verifyCandidate(alloc, archive, manifest);
    const extracted = try extractCandidate(alloc, archive, manifest, clean);
    try std.testing.expectEqual(verified, extracted);
    try std.testing.expectError(error.FileNotFound, temporary.dir.access("clean/data/settings.db", .{}));
    // Extra source files (e.g. `docs/developer/architecture.md`) are frozen in SOURCE-SHA256SUMS, never shipped in user ZIP.
    try std.testing.expectError(error.FileNotFound, temporary.dir.access("clean/docs/developer/architecture.md", .{}));
    const copied = try temporary.dir.readFileAlloc(alloc, "clean/ChatPalette.exe", 100);
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("fixture bytes", copied);

    const sources_manifest = try temporary.dir.readFileAlloc(alloc, "candidate/SOURCE-SHA256SUMS", 64 * 1024);
    defer alloc.free(sources_manifest);
    try std.testing.expect(std.mem.indexOf(u8, sources_manifest, "src/main.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, sources_manifest, "docs/developer/architecture.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, sources_manifest, "data/settings.db") == null);
    try std.testing.expect(std.mem.indexOf(u8, sources_manifest, "tests/.tmp/old.zig") == null);
    try std.testing.expect(std.mem.indexOf(u8, sources_manifest, "tests/unregistered.zig") == null);
}
