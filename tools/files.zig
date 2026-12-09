const std = @import("std");
const windows = std.os.windows;
const abi = @import("win_abi_core");

const digest_len = std.crypto.hash.sha2.Sha256.digest_length;
pub const Digest = [digest_len]u8;
pub const HexDigest = [digest_len * 2]u8;

const MoveFileExW = abi.MoveFileExW;

pub fn queryProcessImageW(allocator: std.mem.Allocator, process: windows.HANDLE) ![:0]u16 {
    var stack_buf: [1024]u16 = undefined;
    var heap_buf: ?[]u16 = null;
    defer if (heap_buf) |buf| allocator.free(buf);
    const wide = (try abi.queryProcessHandleImageNameW(allocator, @ptrCast(process), &stack_buf, &heap_buf)) orelse
        return error.ProcessImagePathUnavailable;
    return allocator.dupeZ(u16, wide);
}

pub fn digest(bytes: []const u8) Digest {
    var value: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &value, .{});
    return value;
}

pub fn hex(bytes: Digest) HexDigest {
    return std.fmt.bytesToHex(bytes, .lower);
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

    /// Opens `path` immutably and cryptographically verifies its SHA-256 digest on the open immutable
    /// handle against `known_digest` (and `expected_size`), eliminating any close-to-reopen TOCTOU gap.
    pub fn openWithKnownDigest(allocator: std.mem.Allocator, path: []const u8, known_digest: Digest, expected_size: u64) !SealedFile {
        const absolute = try std.fs.cwd().realpathAlloc(allocator, path);
        errdefer allocator.free(absolute);
        const handle = try openImmutable(allocator, absolute);
        errdefer handle.close();
        if (try handle.getEndPos() != expected_size) return error.CopiedFileDigestMismatch;
        const actual = try fileDigest(handle);
        if (!std.mem.eql(u8, &actual, &known_digest)) return error.CopiedFileDigestMismatch;
        return .{ .path = absolute, .handle = handle, .digest = known_digest };
    }

    pub const OpenedContent = struct {
        sealed: SealedFile,
        bytes: []u8,
    };

    /// Opens `path` immutably, reads all bytes up to `max_bytes`, and computes SHA-256 in one single pass.
    pub fn openAndRead(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) !OpenedContent {
        const absolute = try std.fs.cwd().realpathAlloc(allocator, path);
        errdefer allocator.free(absolute);
        const handle = try openImmutable(allocator, absolute);
        errdefer handle.close();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var state = std.crypto.hash.sha2.Sha256.init(.{});
        var chunk: [16 * 1024]u8 = undefined;
        while (true) {
            const n = try handle.read(&chunk);
            if (n == 0) break;
            if (out.items.len + n > max_bytes) return error.StreamTooLong;
            state.update(chunk[0..n]);
            try out.appendSlice(allocator, chunk[0..n]);
        }
        return .{
            .sealed = .{ .path = absolute, .handle = handle, .digest = state.finalResult() },
            .bytes = try out.toOwnedSlice(allocator),
        };
    }

    pub fn verifyUnchanged(self: SealedFile, mismatch_err: ?anyerror) !void {
        try self.handle.seekTo(0);
        const after = try fileDigest(self.handle);
        if (!std.mem.eql(u8, &self.digest, &after)) return mismatch_err orelse error.ImmutableFileChanged;
    }

    fn streamCopy(src: std.fs.File, dst_dir: std.fs.Dir, dst_name: []const u8) !u64 {
        const target = try dst_dir.createFile(dst_name, .{ .exclusive = true });
        errdefer dst_dir.deleteFile(dst_name) catch {};
        defer target.close();
        var buffer: [64 * 1024]u8 = undefined;
        var total_bytes: u64 = 0;
        while (true) {
            const n = try src.read(&buffer);
            if (n == 0) break;
            total_bytes += n;
            try target.writeAll(buffer[0..n]);
        }
        try target.sync();
        return total_bytes;
    }

    /// Streams `src_dir/src_name` into `dst_dir/dst_name`, then seals the synced destination
    /// with an immutable `FILE_SHARE_READ` handle and verifies its SHA-256 against `expected` if supplied.
    pub fn copyFromDirSealed(
        allocator: std.mem.Allocator,
        src_dir: std.fs.Dir,
        src_name: []const u8,
        dst_dir: std.fs.Dir,
        dst_dir_path: []const u8,
        dst_name: []const u8,
        expected: ?Digest,
        mismatch_err: anyerror,
    ) !SealedFile {
        const written = blk: {
            const src = try src_dir.openFile(src_name, .{});
            defer src.close();
            break :blk try streamCopy(src, dst_dir, dst_name);
        };
        errdefer dst_dir.deleteFile(dst_name) catch {};
        const dst_full = try std.fs.path.join(allocator, &.{ dst_dir_path, dst_name });
        defer allocator.free(dst_full);
        if (expected) |exp| {
            return SealedFile.openWithKnownDigest(allocator, dst_full, exp, written) catch |err|
                return if (err == error.CopiedFileDigestMismatch) mismatch_err else err;
        }
        return SealedFile.open(allocator, dst_full);
    }

    fn copyToFile(self: SealedFile, dir: std.fs.Dir, name: []const u8) !u64 {
        try self.handle.seekTo(0);
        return streamCopy(self.handle, dir, name);
    }

    pub fn copyVerified(self: SealedFile, dir: std.fs.Dir, name: []const u8, mismatch_err: ?anyerror) !void {
        const written = try self.copyToFile(dir, name);
        errdefer dir.deleteFile(name) catch {};
        const copied = try dir.openFile(name, .{});
        defer copied.close();
        if (try copied.getEndPos() != written) return mismatch_err orelse error.CopiedFileDigestMismatch;
        const actual = try fileDigest(copied);
        if (!std.mem.eql(u8, &actual, &self.digest)) return mismatch_err orelse error.CopiedFileDigestMismatch;
    }

    /// Copies the immutable source into `dir/name` and seals the synced destination with an
    /// immutable `FILE_SHARE_READ` handle cryptographically verified against `self.digest`.
    pub fn copyVerifiedSealed(
        self: SealedFile,
        allocator: std.mem.Allocator,
        dir: std.fs.Dir,
        dir_path: []const u8,
        name: []const u8,
        mismatch_err: ?anyerror,
    ) !SealedFile {
        const written = try self.copyToFile(dir, name);
        errdefer dir.deleteFile(name) catch {};
        const destination = try std.fs.path.join(allocator, &.{ dir_path, name });
        defer allocator.free(destination);
        return SealedFile.openWithKnownDigest(allocator, destination, self.digest, written) catch |err|
            return if (err == error.CopiedFileDigestMismatch) (mismatch_err orelse err) else err;
    }

    pub fn close(self: SealedFile) void {
        self.handle.close();
    }
};

pub fn fileDigest(file: std.fs.File) !Digest {
    var state = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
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

/// Converts a Windows path to a NUL-terminated UTF-16LE extended-length path (`\\?\...`
/// or `\\?\UNC\...`) via the shared `win_abi_core.toExtendedWinPathW` helper.
pub const toExtendedWinPathW = abi.toExtendedWinPathW;

/// The retained handle denies writes and replacement by another process during examination.
pub fn openImmutable(allocator: std.mem.Allocator, absolute_path: []const u8) !std.fs.File {
    const path = try toExtendedWinPathW(allocator, absolute_path);
    defer allocator.free(path);
    const handle = abi.CreateFileW(
        path.ptr,
        abi.GENERIC_READ,
        abi.FILE_SHARE_READ,
        null,
        abi.OPEN_EXISTING,
        abi.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (handle == abi.INVALID_HANDLE_VALUE) return switch (abi.GetLastError()) {
        abi.ERROR_FILE_NOT_FOUND, abi.ERROR_PATH_NOT_FOUND => error.FileNotFound,
        abi.ERROR_SHARING_VIOLATION => error.InputInUse,
        abi.ERROR_ACCESS_DENIED => error.AccessDenied,
        else => error.CouldNotReadImmutableInput,
    };
    return .{ .handle = @ptrCast(handle.?) };
}

pub fn printStdout(comptime format: []const u8, args: anytype) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&buffer);
    try stdout.interface.print(format, args);
    try stdout.interface.flush();
}

pub fn writeNew(dir: std.fs.Dir, path: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(path, .{ .exclusive = true });
    errdefer dir.deleteFile(path) catch {};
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

/// Resolves `output` relative to cwd and rejects an already-existing target with `error.OutputExists`
/// WITHOUT creating any parent directories on disk.
pub fn resolveNewOutputPath(allocator: std.mem.Allocator, output: []const u8) !OutputPath {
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
    return .{ .absolute = absolute, .parent = parent };
}

/// Resolves `output` relative to cwd, rejects an already-existing target with `error.OutputExists`,
/// ensures its parent directory exists, and returns the owned `absolute` path and borrowed `parent` slice.
pub fn prepareNewOutputPath(allocator: std.mem.Allocator, output: []const u8) !OutputPath {
    const out = try resolveNewOutputPath(allocator, output);
    errdefer allocator.free(out.absolute);
    try std.fs.cwd().makePath(out.parent);
    return out;
}

pub const RetryPolicy = struct {
    max_attempts: usize,
    delay_ms: u32,

    /// Production Windows Defender scan / handle-close retry window (40 × 50ms = 2s).
    pub const default_defender: RetryPolicy = .{ .max_attempts = 40, .delay_ms = 50 };
    /// Deterministic single-attempt policy for negative unit tests (zero sleep).
    pub const immediate: RetryPolicy = .{ .max_attempts = 1, .delay_ms = 0 };
};

pub fn newDirectory(allocator: std.mem.Allocator, parent: []const u8, prefix: []const u8) ![]u8 {
    // 8-byte CSPRNG (16 lowercase hex chars) saves 16 chars of MAX_PATH headroom while
    // `makeDir` fails exclusively on collision.
    var random: [8]u8 = undefined;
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
    return publishWithPolicy(allocator, source, destination, .default_defender);
}

pub fn publishWithPolicy(allocator: std.mem.Allocator, source: []const u8, destination: []const u8, policy: RetryPolicy) !void {
    const source_w = try toExtendedWinPathW(allocator, source);
    defer allocator.free(source_w);
    const destination_w = try toExtendedWinPathW(allocator, destination);
    defer allocator.free(destination_w);
    const attempts = @max(@as(usize, 1), policy.max_attempts);
    for (0..attempts) |attempt| {
        if (MoveFileExW(source_w.ptr, destination_w.ptr, abi.MOVEFILE_WRITE_THROUGH) != 0) return;
        const cause = abi.GetLastError();
        switch (cause) {
            abi.ERROR_ALREADY_EXISTS, abi.ERROR_FILE_EXISTS => return error.OutputExists,
            abi.ERROR_SHARING_VIOLATION, abi.ERROR_ACCESS_DENIED => {
                // Windows Defender can briefly hold a newly created executable for scanning (up to ~2s).
                if (std.fs.cwd().access(destination, .{})) |_| {
                    return error.OutputExists;
                } else |_| {}
                if (attempt + 1 < attempts) {
                    if (policy.delay_ms != 0) std.Thread.sleep(@as(u64, policy.delay_ms) * std.time.ns_per_ms);
                    continue;
                }
            },
            else => {},
        }
        std.debug.print("MoveFileExW {d}\n", .{cause});
        return error.PublishFailed;
    }
    unreachable;
}

test "hex digest helpers parse 64-char hex strings" {
    const t = std.testing;
    const sample = digest("chatpalette");
    const encoded = hex(sample);
    const parsed = try parseHexDigest(&encoded);
    try t.expectEqualSlices(u8, &sample, &parsed);
    try t.expectError(error.InvalidHexDigest, parseHexDigest(encoded[0..63]));
    try t.expectError(error.InvalidHexDigest, parseHexDigest("z" ** 64));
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
    try sealed.verifyUnchanged(error.CustomMismatch);
    try sealed.copyVerified(tmp.dir, "copy1.txt", error.CustomMismatch);
    const copy2 = try sealed.copyVerifiedSealed(t.allocator, tmp.dir, root, "copy2.txt", error.CustomMismatch);
    defer {
        copy2.close();
        t.allocator.free(copy2.path);
    }
    try t.expectEqual(sealed.digest, copy2.digest);

    // If SealedFile.copyVerified fails with digest mismatch, errdefer closes and removes the partial file.
    var mismatched = sealed;
    mismatched.digest[0] ^= 0xff;
    try t.expectError(error.CopiedFileDigestMismatch, mismatched.copyVerified(tmp.dir, "partial.txt", null));
    try t.expectError(error.FileNotFound, tmp.dir.access("partial.txt", .{}));

    // openWithKnownDigest must reject same-size content with a different SHA-256 (zero TOCTOU trust).
    try t.expectError(error.CopiedFileDigestMismatch, SealedFile.openWithKnownDigest(t.allocator, existing_path, mismatched.digest, "locked".len));
}
