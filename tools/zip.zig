const std = @import("std");
const files = @import("files.zig");
const zip = std.zip;

pub const manifest_name = "SHA256SUMS";
const utf8_flag: u16 = 1 << 11;
const zip_version = 20;
const dos_date = 33; // 1980-01-01

pub const Entry = struct {
    name: []const u8,
    bytes: []const u8,
};

const EntryHeader = struct {
    offset: u32,
    size: u32,
    crc: u32,
    name_len: u16,
};

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 512 or !std.unicode.utf8ValidateSlice(name)) return false;
    if (std.mem.indexOfAny(u8, name, "\\:*?\"<>|") != null) return false;
    for (name) |byte| if (byte < 32) return false;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[part.len - 1] == '.' or part[part.len - 1] == ' ') return false;
        const stem = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
        for ([_][]const u8{ "con", "prn", "aux", "nul", "conin$", "conout$" }) |device| {
            if (std.ascii.eqlIgnoreCase(stem, device)) return false;
        }
        if (stem.len == 4 and (std.ascii.startsWithIgnoreCase(stem, "com") or std.ascii.startsWithIgnoreCase(stem, "lpt")) and
            std.ascii.isDigit(stem[3])) return false;
    }
    return true;
}

const AsciiCaseContext = struct {
    pub fn hash(_: AsciiCaseContext, key: []const u8) u32 {
        var h: u32 = 2166136261;
        for (key) |byte| {
            h ^= std.ascii.toLower(byte);
            h *%= 16777619;
        }
        return h;
    }

    pub fn eql(_: AsciiCaseContext, a: []const u8, b: []const u8, _: usize) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

const AsciiCaseSet = std.ArrayHashMapUnmanaged([]const u8, void, AsciiCaseContext, true);

fn checkNames(allocator: std.mem.Allocator, entries: []const Entry) !void {
    if (entries.len >= std.math.maxInt(u16)) return error.TooManyEntries;
    var seen: AsciiCaseSet = .{};
    defer seen.deinit(allocator);
    try seen.ensureTotalCapacity(allocator, entries.len);
    for (entries) |entry| {
        if (!validName(entry.name)) return error.InvalidEntryPath;
        if ((try seen.getOrPut(allocator, entry.name)).found_existing) return error.DuplicateEntry;
    }
}

/// Emit stored ZIP entries with stable timestamps and flat, portable separators.
pub fn create(allocator: std.mem.Allocator, out: *std.Io.Writer, entries: []const Entry) !void {
    try checkNames(allocator, entries);
    const headers = try allocator.alloc(EntryHeader, entries.len);
    defer allocator.free(headers);
    var cursor: u64 = 0;
    for (entries, headers) |entry, *info| {
        info.* = .{
            .offset = std.math.cast(u32, cursor) orelse return error.ZipTooLarge,
            .size = std.math.cast(u32, entry.bytes.len) orelse return error.ZipTooLarge,
            .crc = std.hash.Crc32.hash(entry.bytes),
            .name_len = @intCast(entry.name.len),
        };
        const header: zip.LocalFileHeader = .{
            .signature = zip.local_file_header_sig,
            .version_needed_to_extract = zip_version,
            .flags = @bitCast(utf8_flag),
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = dos_date,
            .crc32 = info.crc,
            .compressed_size = info.size,
            .uncompressed_size = info.size,
            .filename_len = info.name_len,
            .extra_len = 0,
        };
        try out.writeAll(std.mem.asBytes(&header));
        try out.writeAll(entry.name);
        try out.writeAll(entry.bytes);
        cursor += @as(u64, @sizeOf(zip.LocalFileHeader)) + @as(u64, info.name_len) + info.size;
    }
    const central_start = std.math.cast(u32, cursor) orelse return error.ZipTooLarge;
    for (entries, headers) |entry, info| {
        const header: zip.CentralDirectoryFileHeader = .{
            .signature = zip.central_file_header_sig,
            .version_made_by = zip_version,
            .version_needed_to_extract = zip_version,
            .flags = @bitCast(utf8_flag),
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = dos_date,
            .crc32 = info.crc,
            .compressed_size = info.size,
            .uncompressed_size = info.size,
            .filename_len = info.name_len,
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = 0,
            .local_file_header_offset = info.offset,
        };
        try out.writeAll(std.mem.asBytes(&header));
        try out.writeAll(entry.name);
        cursor += @sizeOf(zip.CentralDirectoryFileHeader) + @as(u64, info.name_len);
    }
    const end: zip.EndRecord = .{
        .signature = zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = @intCast(entries.len),
        .record_count_total = @intCast(entries.len),
        .central_directory_size = std.math.cast(u32, cursor - central_start) orelse return error.ZipTooLarge,
        .central_directory_offset = central_start,
        .comment_len = 0,
    };
    try out.writeAll(std.mem.asBytes(&end));
    try out.flush();
}

pub fn writeManifestLine(w: *std.Io.Writer, digest_val: files.Digest, name: []const u8) !void {
    try w.print("{s}  {s}\r\n", .{ files.hex(digest_val), name });
}

pub fn makeManifest(allocator: std.mem.Allocator, entries: []const Entry) ![]u8 {
    try checkNames(allocator, entries);
    var builder = std.Io.Writer.Allocating.init(allocator);
    errdefer builder.deinit();
    for (entries) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, manifest_name)) return error.ReservedEntryName;
        try writeManifestLine(&builder.writer, files.digest(entry.bytes), entry.name);
    }
    return builder.toOwnedSlice();
}

const Check = struct {
    digest: files.Digest,
    seen: bool = false,
};

fn addCheck(
    allocator: std.mem.Allocator,
    expected: *std.StringArrayHashMapUnmanaged(Check),
    seen_ci: *AsciiCaseSet,
    name: []const u8,
    digest: files.Digest,
) !void {
    if (!validName(name)) return error.InvalidEntryPath;
    if ((try seen_ci.getOrPut(allocator, name)).found_existing) return error.DuplicateEntry;
    try expected.put(allocator, name, .{ .digest = digest });
}

fn expectedEntries(allocator: std.mem.Allocator, manifest: []const u8) !std.StringArrayHashMapUnmanaged(Check) {
    if (!std.mem.endsWith(u8, manifest, "\r\n")) return error.InvalidManifest;
    var expected: std.StringArrayHashMapUnmanaged(Check) = .{};
    errdefer expected.deinit(allocator);
    var seen_ci: AsciiCaseSet = .{};
    defer seen_ci.deinit(allocator);
    var lines = std.mem.splitSequence(u8, manifest[0 .. manifest.len - 2], "\r\n");
    while (lines.next()) |line| {
        if (line.len < 67 or !std.mem.eql(u8, line[64..66], "  ")) return error.InvalidManifest;
        const digest = files.parseHexDigest(line[0..64]) catch return error.InvalidManifest;
        try addCheck(allocator, &expected, &seen_ci, line[66..], digest);
    }
    try addCheck(allocator, &expected, &seen_ci, manifest_name, files.digest(manifest));
    return expected;
}

const PlannedEntry = struct {
    name: []const u8,
    uncompressed_size: u64,
    crc32: u32,
    expected_digest: files.Digest,
};

fn validateLocalHeader(
    raw_local: *const [@sizeOf(zip.LocalFileHeader)]u8,
    local_name: []const u8,
    expected_name: []const u8,
    expected_size: u64,
    expected_crc: ?u32,
    require_utf8_flag: bool,
) !void {
    const header: zip.LocalFileHeader = std.mem.bytesToValue(zip.LocalFileHeader, raw_local);
    if (!std.mem.eql(u8, &header.signature, &zip.local_file_header_sig) or
        header.compression_method != .store or header.extra_len != 0 or
        (require_utf8_flag and @as(u16, @bitCast(header.flags)) != utf8_flag) or
        header.filename_len != expected_name.len or
        header.compressed_size != expected_size or
        header.uncompressed_size != expected_size or
        (expected_crc != null and header.crc32 != expected_crc.?) or
        !std.mem.eql(u8, expected_name, local_name))
    {
        return error.InconsistentLocalHeader;
    }
}

fn readExact(file: std.fs.File, dest: []u8) !void {
    const read = try file.readAll(dest);
    if (read != dest.len) return error.UnexpectedArchiveData;
}

/// Compare names and SHA-256 against the original manifest using a single open file.
/// The post-build verifier accepts the canonical stored ZIP layout emitted above.
pub fn verify(allocator: std.mem.Allocator, file: std.fs.File, manifest: []const u8) !files.Digest {
    var expected = try expectedEntries(allocator, manifest);
    defer expected.deinit(allocator);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(&buffer);
    const archive_size = try reader.getSize();
    if (archive_size < @sizeOf(zip.EndRecord)) return error.UnexpectedArchiveData;
    try reader.seekTo(archive_size - @sizeOf(zip.EndRecord));
    const end = try reader.interface.takeStruct(zip.EndRecord, .little);
    if (!std.mem.eql(u8, &end.signature, &zip.end_record_sig) or end.comment_len != 0 or end.need_zip64()) {
        return error.UnexpectedArchiveData;
    }
    var iter = try zip.Iterator.init(&reader);
    if (iter.cd_record_count != expected.count()) return error.WrongEntryCount;
    if (archive_size != iter.cd_zip_offset + iter.cd_size + @sizeOf(zip.EndRecord)) return error.UnexpectedArchiveData;

    const planned = try allocator.alloc(PlannedEntry, expected.count());
    defer allocator.free(planned);
    var count_planned: usize = 0;
    var local_end: u64 = 0;
    while (try iter.next()) |entry| {
        if (entry.compression_method != .store or entry.compressed_size != entry.uncompressed_size or
            @as(u16, @bitCast(entry.flags)) != utf8_flag or entry.file_offset != local_end)
        {
            return error.NonCanonicalEntry;
        }
        var name_buf: [512]u8 = undefined;
        if (entry.filename_len > name_buf.len) return error.InvalidEntryPath;
        const name = name_buf[0..entry.filename_len];
        try reader.seekTo(entry.header_zip_offset + @sizeOf(zip.CentralDirectoryFileHeader));
        try reader.interface.readSliceAll(name);
        const found = expected.getEntry(name) orelse return error.UnexpectedEntry;
        if (found.value_ptr.seen) return error.DuplicateEntry;
        found.value_ptr.seen = true;
        local_end = entry.file_offset + @sizeOf(zip.LocalFileHeader) + @as(u64, entry.filename_len) + entry.uncompressed_size;
        if (local_end > iter.cd_zip_offset) return error.TruncatedEntry;
        planned[count_planned] = .{
            .name = found.key_ptr.*,
            .uncompressed_size = entry.uncompressed_size,
            .crc32 = entry.crc32,
            .expected_digest = found.value_ptr.digest,
        };
        count_planned += 1;
    }
    if (local_end != iter.cd_zip_offset) return error.UnexpectedArchiveData;
    for (expected.values()) |check| {
        if (!check.seen) return error.MissingEntry;
    }

    // Sequential single-pass verification from offset 0 through EndRecord using the single 64 KiB buffer.
    try file.seekTo(0);
    var archive_sha = std.crypto.hash.sha2.Sha256.init(.{});
    for (planned[0..count_planned]) |item| {
        var raw_local_header: [@sizeOf(zip.LocalFileHeader)]u8 = undefined;
        try readExact(file, &raw_local_header);
        var local_name_buf: [512]u8 = undefined;
        const local_name = local_name_buf[0..item.name.len];
        try readExact(file, local_name);
        try validateLocalHeader(&raw_local_header, local_name, item.name, item.uncompressed_size, item.crc32, true);
        archive_sha.update(&raw_local_header);
        archive_sha.update(local_name);

        var sha = std.crypto.hash.sha2.Sha256.init(.{});
        var crc = std.hash.Crc32.init();
        var remaining = item.uncompressed_size;
        while (remaining != 0) {
            const count: usize = @intCast(@min(remaining, buffer.len));
            const data = buffer[0..count];
            try readExact(file, data);
            sha.update(data);
            archive_sha.update(data);
            crc.update(data);
            remaining -= count;
        }
        const actual = sha.finalResult();
        if (!std.mem.eql(u8, &actual, &item.expected_digest) or crc.final() != item.crc32) return error.EntryHashMismatch;
    }
    var tail_remaining = archive_size - iter.cd_zip_offset;
    while (tail_remaining != 0) {
        const count: usize = @intCast(@min(tail_remaining, buffer.len));
        const chunk = buffer[0..count];
        try readExact(file, chunk);
        archive_sha.update(chunk);
        tail_remaining -= count;
    }
    return archive_sha.finalResult();
}

/// Read a single stored entry directly from the ZIP archive before extraction.
fn readStoredEntry(allocator: std.mem.Allocator, file: std.fs.File, target_name: []const u8, max_bytes: usize) ![]u8 {
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(&buffer);
    const archive_size = try reader.getSize();
    if (archive_size < @sizeOf(zip.EndRecord)) return error.UnexpectedArchiveData;
    var iter = try zip.Iterator.init(&reader);
    while (try iter.next()) |entry| {
        if (entry.filename_len != target_name.len) continue;
        var name_buf: [512]u8 = undefined;
        if (entry.filename_len > name_buf.len) continue;
        const name = name_buf[0..entry.filename_len];
        try reader.seekTo(entry.header_zip_offset + @sizeOf(zip.CentralDirectoryFileHeader));
        try reader.interface.readSliceAll(name);
        if (!std.mem.eql(u8, name, target_name)) continue;
        if (entry.compression_method != .store or entry.compressed_size != entry.uncompressed_size)
            return error.NonCanonicalEntry;
        if (entry.uncompressed_size > max_bytes) return error.EntryTooLarge;
        try reader.seekTo(entry.file_offset);
        var raw_local: [@sizeOf(zip.LocalFileHeader)]u8 = undefined;
        try reader.interface.readSliceAll(&raw_local);
        var local_name_buf: [512]u8 = undefined;
        const local_name = local_name_buf[0..name.len];
        try reader.interface.readSliceAll(local_name);
        try validateLocalHeader(&raw_local, local_name, name, entry.uncompressed_size, null, false);
        const out = try allocator.alloc(u8, @intCast(entry.uncompressed_size));
        errdefer allocator.free(out);
        try reader.interface.readSliceAll(out);
        if (std.hash.Crc32.hash(out) != entry.crc32) return error.EntryHashMismatch;
        return out;
    }
    return error.MissingEntry;
}

/// Rewinds `archive` to byte 0, extracts all entries into `dest`, and verifies the resulting
/// directory tree against `manifest`.
pub fn extractVerified(allocator: std.mem.Allocator, archive: std.fs.File, dest: std.fs.Dir, manifest: []const u8) !void {
    try archive.seekTo(0);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = archive.reader(&buffer);
    try std.zip.extract(dest, &reader, .{});
    try verifyTree(allocator, dest, manifest);
}

/// Verify the archive manifest and every stored entry BEFORE extracting anything to `dest`,
/// then extract and confirm the on-disk tree matches the verified manifest.
pub fn verifyAndExtract(
    allocator: std.mem.Allocator,
    archive: std.fs.File,
    dest: std.fs.Dir,
    expected_archive_sha256: files.Digest,
    expected_manifest_sha256: ?files.Digest,
) !files.Digest {
    const manifest = try readStoredEntry(allocator, archive, manifest_name, 4 * 1024 * 1024);
    defer allocator.free(manifest);
    if (expected_manifest_sha256) |expected_manifest| {
        const observed_manifest = files.digest(manifest);
        if (!std.mem.eql(u8, &observed_manifest, &expected_manifest)) return error.ArchiveManifestDigestMismatch;
    }
    const observed_archive = try verify(allocator, archive, manifest);
    if (!std.mem.eql(u8, &observed_archive, &expected_archive_sha256)) return error.ArchiveDigestMismatch;
    try extractVerified(allocator, archive, dest, manifest);
    return observed_archive;
}

pub fn verifyTree(allocator: std.mem.Allocator, dir: std.fs.Dir, manifest: []const u8) !void {
    var expected = try expectedEntries(allocator, manifest);
    defer expected.deinit(allocator);
    var walk = try dir.walk(allocator);
    defer walk.deinit();
    var name_buf: [512]u8 = undefined;
    while (try walk.next()) |item| {
        if (item.kind == .directory) continue;
        if (item.kind != .file or item.path.len > name_buf.len) return error.UnexpectedEntry;
        const name = name_buf[0..item.path.len];
        @memcpy(name, item.path);
        std.mem.replaceScalar(u8, name, '\\', '/');
        const result = expected.getPtr(name) orelse return error.UnexpectedEntry;
        if (result.seen) return error.DuplicateEntry;
        const digest = try files.readDigest(item.dir, item.basename);
        if (!std.mem.eql(u8, &digest, &result.digest)) return error.EntryHashMismatch;
        result.seen = true;
    }
    for (expected.values()) |expected_entry| {
        if (!expected_entry.seen) return error.MissingEntry;
    }
}

test "verified packed payload detects corruption on the same handle" {
    const alloc = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const payload = [_]Entry{.{ .name = "ChatPalette.exe", .bytes = "known test executable" }};
    const manifest = try makeManifest(alloc, &payload);
    defer alloc.free(manifest);
    const file = try temp.dir.createFile("candidate.zip", .{ .read = true });
    defer file.close();
    var buffer: [2048]u8 = undefined;
    var writer = file.writer(&buffer);
    try create(alloc, &writer.interface, &(payload ++ .{Entry{ .name = manifest_name, .bytes = manifest }}));
    _ = try verify(alloc, file, manifest);
    try file.pwriteAll("X", @sizeOf(zip.LocalFileHeader) + payload[0].name.len);
    try std.testing.expectError(error.EntryHashMismatch, verify(alloc, file, manifest));
}

test "ZIP creation rejects duplicate and escaping paths" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.DuplicateEntry, makeManifest(alloc, &.{
        .{ .name = "docs/LICENSE", .bytes = "one" },
        .{ .name = "docs/license", .bytes = "two" },
    }));
    try std.testing.expectError(error.InvalidEntryPath, makeManifest(alloc, &.{
        .{ .name = "../private", .bytes = "" },
    }));
}

test "verification rejects every legacy package mutation against the pinned manifest" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const readme: Entry = .{ .name = "README.md", .bytes = "known release instructions" };
    const license: Entry = .{ .name = "LICENSE", .bytes = "known license" };
    const substituted: Entry = .{ .name = readme.name, .bytes = "changed instructions" };
    const extra: Entry = .{ .name = "OTHER.txt", .bytes = "extra content" };
    const manifest = try makeManifest(alloc, &.{ readme, license });
    defer alloc.free(manifest);
    const forged_manifest = try makeManifest(alloc, &.{ substituted, license });
    defer alloc.free(forged_manifest);
    const original: Entry = .{ .name = manifest_name, .bytes = manifest };
    const cases = [_]struct { entries: []const Entry, failure: anyerror }{
        .{ .entries = &.{ substituted, license, original }, .failure = error.EntryHashMismatch },
        .{ .entries = &.{ license, original }, .failure = error.WrongEntryCount },
        .{ .entries = &.{ readme, license, extra, original }, .failure = error.WrongEntryCount },
        .{ .entries = &.{ readme, license, .{ .name = manifest_name, .bytes = "incorrect manifest" } }, .failure = error.EntryHashMismatch },
        .{ .entries = &.{ substituted, license, .{ .name = manifest_name, .bytes = forged_manifest } }, .failure = error.EntryHashMismatch },
        .{ .entries = &.{ .{ .name = "readme.md", .bytes = readme.bytes }, license, original }, .failure = error.UnexpectedEntry },
    };
    for (cases) |item| {
        const archive = try temp.dir.createFile("variant.zip", .{ .read = true });
        defer archive.close();
        var buffer: [2048]u8 = undefined;
        var writer = archive.writer(&buffer);
        try create(alloc, &writer.interface, item.entries);
        try testing.expectError(item.failure, verify(alloc, archive, manifest));
    }

    const duplicate = try temp.dir.createFile("duplicate.zip", .{ .read = true, .exclusive = true });
    defer duplicate.close();
    var buffer: [2048]u8 = undefined;
    var writer = duplicate.writer(&buffer);
    try create(alloc, &writer.interface, &.{ readme, extra, original });
    try duplicate.seekTo(0);
    const contents = try duplicate.readToEndAlloc(alloc, buffer.len);
    defer alloc.free(contents);
    const local = std.mem.indexOf(u8, contents, extra.name) orelse return error.MissingFixtureEntry;
    const central = std.mem.indexOfPos(u8, contents, local + extra.name.len, extra.name) orelse return error.MissingFixtureEntry;
    try testing.expectEqual(readme.name.len, extra.name.len);
    try duplicate.pwriteAll(readme.name, local);
    try duplicate.pwriteAll(readme.name, central);
    try testing.expectError(error.DuplicateEntry, verify(alloc, duplicate, manifest));
}

test "readStoredEntry, verifyAndExtract, and verifyTree reject tampered archives before extracting" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();

    const payload = [_]Entry{
        .{ .name = "ChatPalette.exe", .bytes = "verified executable bytes" },
        .{ .name = "docs/user/guide.md", .bytes = "# Guide\n" },
    };
    const manifest = try makeManifest(alloc, &payload);
    defer alloc.free(manifest);
    const all_entries = payload ++ .{Entry{ .name = manifest_name, .bytes = manifest }};

    const archive = try temp.dir.createFile("good.zip", .{ .read = true, .exclusive = true });
    defer archive.close();
    {
        var buf: [2048]u8 = undefined;
        var writer = archive.writer(&buf);
        try create(alloc, &writer.interface, &all_entries);
    }
    try archive.seekTo(0);
    const expected_sha = try files.fileDigest(archive);
    const expected_manifest_sha = files.digest(manifest);

    // readStoredEntry finds existing entries and rejects missing ones.
    const read_manifest = try readStoredEntry(alloc, archive, manifest_name, 4096);
    defer alloc.free(read_manifest);
    try testing.expectEqualStrings(manifest, read_manifest);
    try testing.expectError(error.MissingEntry, readStoredEntry(alloc, archive, "missing.txt", 4096));

    // Archive or manifest digest mismatch must reject BEFORE extracting anything to dest.
    try temp.dir.makeDir("bad-dest");
    var bad_dest = try temp.dir.openDir("bad-dest", .{ .iterate = true });
    defer bad_dest.close();
    const wrong_sha = files.digest("different");
    try testing.expectError(error.ArchiveDigestMismatch, verifyAndExtract(alloc, archive, bad_dest, wrong_sha, expected_manifest_sha));
    try testing.expectError(error.ArchiveManifestDigestMismatch, verifyAndExtract(alloc, archive, bad_dest, expected_sha, wrong_sha));
    var bad_iter = bad_dest.iterate();
    try testing.expect((try bad_iter.next()) == null);

    // Corrupted archive payload must also reject BEFORE extracting anything to dest.
    try temp.dir.copyFile("good.zip", temp.dir, "corrupt.zip", .{});
    const corrupt = try temp.dir.openFile("corrupt.zip", .{ .mode = .read_write });
    defer corrupt.close();
    try corrupt.pwriteAll("X", @sizeOf(zip.LocalFileHeader) + payload[0].name.len);
    const corrupt_sha = try files.fileDigest(corrupt);
    try testing.expectError(error.EntryHashMismatch, verifyAndExtract(alloc, corrupt, bad_dest, corrupt_sha, expected_manifest_sha));
    var bad_iter2 = bad_dest.iterate();
    try testing.expect((try bad_iter2.next()) == null);

    // Valid archive extracts cleanly and passes verifyTree.
    try temp.dir.makeDir("good-dest");
    var good_dest = try temp.dir.openDir("good-dest", .{ .iterate = true });
    defer good_dest.close();
    const verified = try verifyAndExtract(alloc, archive, good_dest, expected_sha, expected_manifest_sha);
    try testing.expectEqual(expected_sha, verified);
    try verifyTree(alloc, good_dest, manifest);

    // verifyTree catches extra, modified, and missing files.
    try files.writeNew(good_dest, "extra.txt", "unexpected");
    try testing.expectError(error.UnexpectedEntry, verifyTree(alloc, good_dest, manifest));
    try good_dest.deleteFile("extra.txt");

    {
        const edited = try good_dest.openFile("ChatPalette.exe", .{ .mode = .write_only });
        defer edited.close();
        try edited.writeAll("tampered");
    }
    try testing.expectError(error.EntryHashMismatch, verifyTree(alloc, good_dest, manifest));

    try good_dest.deleteFile("ChatPalette.exe");
    try testing.expectError(error.MissingEntry, verifyTree(alloc, good_dest, manifest));
}
