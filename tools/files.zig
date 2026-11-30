const std = @import("std");
const windows = std.os.windows;
const win32 = @import("win32.zig");

const digest_len = std.crypto.hash.sha2.Sha256.digest_length;
pub const Digest = [digest_len]u8;
pub const HexDigest = [digest_len * 2]u8;

const MoveFileExW = win32.MoveFileExW;
const QueryFullProcessImageNameW = win32.QueryFullProcessImageNameW;

pub fn queryProcessImageW(allocator: std.mem.Allocator, process: windows.HANDLE) ![:0]u16 {
    var stack_buf: [1024]u16 = undefined;
    var length: windows.DWORD = stack_buf.len;
    if (QueryFullProcessImageNameW(process, 0, &stack_buf, &length) != 0) {
        return allocator.dupeZ(u16, stack_buf[0..length]);
    }
    if (windows.GetLastError() != .INSUFFICIENT_BUFFER) return error.ProcessImagePathUnavailable;
    const heap_buf = try allocator.alloc(u16, 32768);
    defer allocator.free(heap_buf);
    length = @intCast(heap_buf.len);
    if (QueryFullProcessImageNameW(process, 0, heap_buf.ptr, &length) == 0) return error.ProcessImagePathUnavailable;
    return allocator.dupeZ(u16, heap_buf[0..length]);
}

pub fn digest(bytes: []const u8) Digest {
    var value: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &value, .{});
    return value;
}

pub fn hex(bytes: Digest) HexDigest {
    return std.fmt.bytesToHex(bytes, .lower);
}

pub fn validHexDigest(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

pub fn parseHexDigest(value: []const u8) !Digest {
    if (value.len != 64) return error.InvalidHexDigest;
    var parsed: Digest = undefined;
    _ = std.fmt.hexToBytes(&parsed, value) catch return error.InvalidHexDigest;
    return parsed;
}

pub const SealedFile = struct {
    path: []const u8,
    handle: std.fs.File,
    digest: Digest,

    pub fn open(allocator: std.mem.Allocator, path: []const u8) !SealedFile {
        const absolute = try std.fs.cwd().realpathAlloc(allocator, path);
        errdefer allocator.free(absolute);
        const handle = try openImmutable(allocator, absolute);
        errdefer handle.close();
        return .{ .path = absolute, .handle = handle, .digest = try fileDigest(handle) };
    }

    pub fn verifyUnchanged(self: SealedFile) !void {
        try self.handle.seekTo(0);
        const after = try fileDigest(self.handle);
        if (!std.mem.eql(u8, &self.digest, &after)) return error.ImmutableFileChanged;
    }

    pub fn verifyUnchangedOr(self: SealedFile, mismatch_err: anyerror) !void {
        self.verifyUnchanged() catch |err|
            return if (err == error.ImmutableFileChanged) mismatch_err else err;
    }

    fn copyToFile(self: SealedFile, dir: std.fs.Dir, name: []const u8) !void {
        const target = try dir.createFile(name, .{ .exclusive = true });
        defer target.close();
        try self.handle.seekTo(0);
        var buffer: [16 * 1024]u8 = undefined;
        while (true) {
            const n = try self.handle.read(&buffer);
            if (n == 0) break;
            try target.writeAll(buffer[0..n]);
        }
        try target.sync();
    }

    pub fn copyVerified(self: SealedFile, dir: std.fs.Dir, name: []const u8) !void {
        try self.copyToFile(dir, name);
        const copied = try readDigest(dir, name);
        if (!std.mem.eql(u8, &copied, &self.digest)) return error.CopiedFileDigestMismatch;
    }

    pub fn copyVerifiedOr(self: SealedFile, dir: std.fs.Dir, name: []const u8, mismatch_err: anyerror) !void {
        self.copyVerified(dir, name) catch |err|
            return if (err == error.CopiedFileDigestMismatch) mismatch_err else err;
    }

    /// Copy the file into `dir/name`, lock the copy read-only, and verify its digest in one pass.
    pub fn copyVerifiedSealed(self: SealedFile, allocator: std.mem.Allocator, dir: std.fs.Dir, dir_path: []const u8, name: []const u8) !SealedFile {
        try self.copyToFile(dir, name);
        const destination = try std.fs.path.join(allocator, &.{ dir_path, name });
        defer allocator.free(destination);
        const sealed = try SealedFile.open(allocator, destination);
        errdefer {
            sealed.close();
            allocator.free(sealed.path);
        }
        if (!std.mem.eql(u8, &sealed.digest, &self.digest)) return error.CopiedFileDigestMismatch;
        return sealed;
    }

    pub fn copyVerifiedSealedOr(
        self: SealedFile,
        allocator: std.mem.Allocator,
        dir: std.fs.Dir,
        dir_path: []const u8,
        name: []const u8,
        mismatch_err: anyerror,
    ) !SealedFile {
        return self.copyVerifiedSealed(allocator, dir, dir_path, name) catch |err|
            return if (err == error.CopiedFileDigestMismatch) mismatch_err else err;
    }

    pub fn close(self: SealedFile) void {
        self.handle.close();
    }
};

/// Recursively copies `source` into `destination`.
/// When non-null, `skip_entry` filters direct children of `source` only (not nested subdirectories).
pub fn copyTree(
    source: std.fs.Dir,
    destination: std.fs.Dir,
    context: anytype,
    comptime skip_entry: ?fn (@TypeOf(context), []const u8) bool,
) !void {
    var iterator = source.iterate();
    while (try iterator.next()) |entry| {
        if (skip_entry) |skip| {
            if (skip(context, entry.name)) continue;
        }
        switch (entry.kind) {
            .file => try source.copyFile(entry.name, destination, entry.name, .{}),
            .directory => {
                var nested = try source.openDir(entry.name, .{ .no_follow = true, .iterate = true });
                defer nested.close();
                try destination.makeDir(entry.name);
                var local = try destination.openDir(entry.name, .{ .no_follow = true });
                defer local.close();
                try copyTree(nested, local, {}, null);
            },
            else => return error.UnexpectedTreeEntry,
        }
    }
}

pub fn fileDigest(file: std.fs.File) !Digest {
    var state = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        const size = try file.read(&buffer);
        if (size == 0) break;
        state.update(buffer[0..size]);
    }
    return state.finalResult();
}

pub fn readDigest(dir: std.fs.Dir, path: []const u8) !Digest {
    const file = try dir.openFile(path, .{});
    defer file.close();
    return fileDigest(file);
}

/// The retained handle denies writes and replacement by another process during examination.
pub fn openImmutable(allocator: std.mem.Allocator, absolute_path: []const u8) !std.fs.File {
    const path = try std.unicode.utf8ToUtf16LeAllocZ(allocator, absolute_path);
    defer allocator.free(path);
    const handle = windows.kernel32.CreateFileW(
        path.ptr,
        windows.GENERIC_READ,
        windows.FILE_SHARE_READ,
        null,
        windows.OPEN_EXISTING,
        windows.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (handle == windows.INVALID_HANDLE_VALUE) return switch (windows.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        .SHARING_VIOLATION => error.InputInUse,
        .ACCESS_DENIED => error.AccessDenied,
        else => error.CouldNotReadImmutableInput,
    };
    return .{ .handle = handle };
}

pub fn printStdout(comptime format: []const u8, args: anytype) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&buffer);
    try stdout.interface.print(format, args);
    try stdout.interface.flush();
}

pub fn writeNew(dir: std.fs.Dir, path: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(path, .{ .exclusive = true });
    defer file.close();
    try file.writeAll(bytes);
    try file.sync();
}

pub fn createSubdir(parent: std.fs.Dir, name: []const u8) !std.fs.Dir {
    try parent.makeDir(name);
    return parent.openDir(name, .{ .iterate = true, .no_follow = true });
}

pub fn isAbsent(dir: std.fs.Dir, name: []const u8) !bool {
    dir.access(name, .{}) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    return false;
}

pub const OutputPath = struct {
    absolute: []u8,
    parent: []const u8,
};

/// Resolves `output` relative to cwd, rejects an already-existing target with `error.OutputExists`,
/// ensures its parent directory exists, and returns the owned `absolute` path and borrowed `parent` slice.
pub fn prepareNewOutputPath(allocator: std.mem.Allocator, output: []const u8) !OutputPath {
    const cwd_path = try std.process.getCwdAlloc(allocator);
    defer allocator.free(cwd_path);
    const absolute = try std.fs.path.resolve(allocator, &.{ cwd_path, output });
    errdefer allocator.free(absolute);
    if (std.fs.cwd().access(absolute, .{})) |_| {
        return error.OutputExists;
    } else |err| if (err != error.FileNotFound) {
        return err;
    }
    const parent = std.fs.path.dirname(absolute) orelse return error.InvalidOutputDirectory;
    try std.fs.cwd().makePath(parent);
    return .{ .absolute = absolute, .parent = parent };
}

pub fn newDirectory(allocator: std.mem.Allocator, parent: []const u8, prefix: []const u8) ![]u8 {
    var random: [16]u8 = undefined;
    std.crypto.random.bytes(&random);
    const encoded = std.fmt.bytesToHex(random, .lower);
    const name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, encoded });
    defer allocator.free(name);
    const path = try std.fs.path.join(allocator, &.{ parent, name });
    errdefer allocator.free(path);
    try std.fs.cwd().makeDir(path);
    return path;
}

/// Windows refuses to replace an existing destination when MOVEFILE_REPLACE_EXISTING is absent.
pub fn publish(allocator: std.mem.Allocator, source: []const u8, destination: []const u8) !void {
    const source_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, source);
    defer allocator.free(source_w);
    const destination_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, destination);
    defer allocator.free(destination_w);
    for (0..5) |attempt| {
        if (MoveFileExW(source_w.ptr, destination_w.ptr, windows.MOVEFILE_WRITE_THROUGH) != 0) return;
        const cause = windows.GetLastError();
        switch (cause) {
            .ALREADY_EXISTS, .FILE_EXISTS => return error.OutputExists,
            .SHARING_VIOLATION, .ACCESS_DENIED => {
                // Windows can briefly hold a newly created executable for scanning.
                if (std.fs.cwd().access(destination, .{})) |_| {
                    return error.OutputExists;
                } else |_| {}
                if (attempt < 4) {
                    std.Thread.sleep(50 * std.time.ns_per_ms);
                    continue;
                }
            },
            else => {},
        }
        std.debug.print("MoveFileExW {d}\n", .{@intFromEnum(cause)});
        return error.PublishFailed;
    }
    unreachable;
}

test "hex digest helpers validate and parse 64-char hex strings" {
    const t = std.testing;
    const sample = digest("chatpalette");
    const encoded = hex(sample);
    try t.expect(validHexDigest(&encoded));
    try t.expect(!validHexDigest(encoded[0..63]));
    try t.expect(!validHexDigest("z" ** 64));
    const parsed = try parseHexDigest(&encoded);
    try t.expectEqualSlices(u8, &sample, &parsed);
    try t.expectError(error.InvalidHexDigest, parseHexDigest("not-a-digest"));
}

test "prepareNewOutputPath and SealedFile error-mapping helpers work cleanly" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(t.allocator, ".");
    defer t.allocator.free(root);

    const out_target = try std.fs.path.join(t.allocator, &.{ root, "nested", "result" });
    defer t.allocator.free(out_target);
    const prepared = try prepareNewOutputPath(t.allocator, out_target);
    defer t.allocator.free(prepared.absolute);
    try t.expectEqualStrings(out_target, prepared.absolute);
    try tmp.dir.access("nested", .{});

    try writeNew(tmp.dir, "existing.txt", "locked");
    const existing_path = try std.fs.path.join(t.allocator, &.{ root, "existing.txt" });
    defer t.allocator.free(existing_path);
    try t.expectError(error.OutputExists, prepareNewOutputPath(t.allocator, existing_path));

    const sealed = try SealedFile.open(t.allocator, existing_path);
    defer {
        sealed.close();
        t.allocator.free(sealed.path);
    }
    try sealed.verifyUnchangedOr(error.CustomMismatch);
    try sealed.copyVerifiedOr(tmp.dir, "copy1.txt", error.CustomMismatch);
    const copy2 = try sealed.copyVerifiedSealedOr(t.allocator, tmp.dir, root, "copy2.txt", error.CustomMismatch);
    defer {
        copy2.close();
        t.allocator.free(copy2.path);
    }
    try t.expectEqual(sealed.digest, copy2.digest);
}
