const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const storage = @import("storage");
const diagnostic = @import("diagnostics.zig");

const allocator = windows.heap;

pub fn settingsReadReason(cause: anyerror) []const u8 {
    return switch (cause) {
        error.UnsupportedDatabaseVersion => "未対応の設定形式です。対応するChatPaletteで開いてください。",
        error.WrongApplication => "ChatPaletteの設定データベースではありません。",
        error.InvalidPreferences => "共通設定が見つからないか、保存されている設定値が不正です。",
        error.InvalidDatabase => "設定データベースの形式または保存されている値が不正です。",
        error.DatabaseLocked => "設定データベースが使用中です。",
        else => "設定を読み込めませんでした。",
    };
}

pub fn backupFailureReason(cause: anyerror) []const u8 {
    return if (cause == error.FileInUse) "ファイルが使用中です。" else @errorName(cause);
}

pub fn reportBackupFailure(source: []const u8, cause: anyerror) void {
    const reason = backupFailureReason(cause);
    const title = windows.wide("設定を退避できませんでした");
    const message = std.fmt.allocPrint(allocator, "{s}\r\n{s}", .{ reason, source }) catch {
        messageBox(null, reason, title, win.MB_ICONERROR);
        return;
    };
    defer allocator.free(message);
    messageBox(null, message, title, win.MB_ICONERROR);
}

pub fn messageBox(parent: win.HWND, value: []const u8, title: [:0]const u16, flags: win.UINT) void {
    var stack = std.heap.stackFallback(1024, allocator);
    const alloc = stack.get();
    const buffer = std.unicode.utf8ToUtf16LeAllocZ(alloc, value) catch return;
    defer alloc.free(buffer);
    _ = windows.messageBoxW(parent, buffer, title, flags);
}

/// Startup-only wide message box wrapper used before the desktop host window exists.
pub fn startupMessageBoxW(parent: win.HWND, message: [:0]const u16, title: [:0]const u16, flags: win.UINT) c_int {
    return windows.messageBoxW(parent, message, title, flags);
}

pub fn hookFailureMessage(alloc: std.mem.Allocator, code: ?win.DWORD) ![]u8 {
    const guidance = "ショートカットの入力を監視できませんでした。ChatPaletteを再起動してください。";
    if (code) |reported| return std.fmt.allocPrint(alloc, "{s}\r\nWindows エラー {d}", .{ guidance, reported });
    return alloc.dupe(u8, guidance);
}

pub fn saveFailureMessage(alloc: std.mem.Allocator, failure: anyerror, codes: storage.FailureCodes) ![]u8 {
    if (codes.rollback == null and codes.close == null) return alloc.dupe(u8, @errorName(failure));
    var message = std.Io.Writer.Allocating.init(alloc);
    errdefer message.deinit();
    try message.writer.print("{s}\r\nSQLite エラー {d}", .{ @errorName(failure), codes.original });
    if (codes.rollback) |code| try message.writer.print("\r\nロールバック エラー {d}", .{code});
    if (codes.close) |code| try message.writer.print("\r\n接続終了 エラー {d}", .{code});
    try message.writer.writeAll("\r\n設定の変更を取り消す処理でエラーが発生しました。ChatPaletteを再起動して設定を確認してください。");
    return message.toOwnedSlice();
}

pub fn formatRollbackNotice(buffer: []u8, codes: storage.FailureCodes) ?[]const u8 {
    const rollback = codes.rollback orelse return null;
    return if (codes.close) |close_code|
        std.fmt.bufPrint(buffer, "保存失敗 ({d})。ロールバック ({d})、接続終了 ({d}) に失敗しました。再起動してください。", .{ codes.original, rollback, close_code }) catch null
    else
        std.fmt.bufPrint(buffer, "保存失敗 ({d})。ロールバック ({d}) に失敗しました。再起動してください。", .{ codes.original, rollback }) catch null;
}

pub fn stateNotice(state: diagnostic.State) []const u8 {
    return switch (state) {
        .unavailable => "動画・入力欄を確認できませんでした。",
        .changed => "動画・タブ・ウィンドウが切り替わりました。",
        .cancelled => "操作を中止しました。",
        .wrong_input => "現在の入力欄を操作できません。",
        .wrong_window => "操作先のブラウザーを最前面にして、やり直してください。",
        .invalid_text => "本文に入力できない制御文字が含まれています。弾幕を編集し、制御文字を取り除いてください。",
        .chat_missing => "入力可能なチャット欄が見つかりません。チャットの表示と入力可能な状態を確認してください。",
        .chat_ambiguous => "チャット入力欄が複数あります。操作する欄をクリックし、手動で入力・編集してください。",
        .focus_failed => "チャット欄へのフォーカス移動を確認できませんでした。入力欄をクリックしてください。",
        .unknown => "操作結果を確認できませんでした。自動では再実行しません。画面で結果を確認してください。",
        .ok,
        .focused,
        .hovered,
        .cleared,
        .enter_sent,
        .inserted,
        .operated,
        .ready,
        .captured,
        .configured,
        .registered,
        .save_failed,
        .sync_failed,
        .menu_closed,
        .not_registered,
        .unsupported,
        => state.label(),
    };
}

pub fn noticeText(state: []const u8) []const u8 {
    return if (std.meta.stringToEnum(diagnostic.State, state)) |known|
        stateNotice(known)
    else
        state;
}

pub const ExecutableStat = struct {
    size: u64,
    mtime: i128,
};

pub const ExecutableFingerprint = struct {
    digest: [32]u8,
    stat: ExecutableStat,
};

fn openExecutableReadOnly(executable: [:0]const u16) !std.fs.File {
    if (executable.len == 0) return error.FileNotFound;
    const handle = win.CreateFileW(
        executable.ptr,
        win.GENERIC_READ,
        win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE,
        null,
        win.OPEN_EXISTING,
        win.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    const opened = handle orelse return error.OpenExecutableFailed;
    if (opened == win.INVALID_HANDLE_VALUE) return error.OpenExecutableFailed;
    return .{ .handle = opened };
}

fn hashFileSha256(file: std.fs.File) ![32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [16384]u8 = undefined;
    while (true) {
        const n = try file.read(&buffer);
        if (n == 0) break;
        hash.update(buffer[0..n]);
    }
    return hash.finalResult();
}

pub const AsyncExecutableHash = struct {
    pub const NotifyFn = *const fn (*anyopaque) void;

    const State = struct {
        file: std.fs.File,
        cancel: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        digest: ?[32]u8 = null,
        thread: ?std.Thread = null,
        notify_mutex: std.Thread.Mutex = .{},
        notify_ctx: ?*anyopaque = null,
        notify_fn: ?NotifyFn = null,

        fn workerMain(self: *State) void {
            var hash = std.crypto.hash.sha2.Sha256.init(.{});
            var buffer: [16384]u8 = undefined;
            while (!self.cancel.load(.acquire)) {
                const n = self.file.read(&buffer) catch break;
                if (n == 0) {
                    self.digest = hash.finalResult();
                    break;
                }
                hash.update(buffer[0..n]);
            }
            var cb: ?NotifyFn = null;
            var ctx: ?*anyopaque = null;
            {
                self.notify_mutex.lock();
                defer self.notify_mutex.unlock();
                self.done.store(true, .release);
                cb = self.notify_fn;
                ctx = self.notify_ctx;
                self.notify_fn = null;
                self.notify_ctx = null;
            }
            if (cb) |f| f(ctx.?);
        }
    };

    stat: ?ExecutableStat = null,
    digest: ?[32]u8 = null,
    state: ?*State = null,

    pub fn start(executable: [:0]const u16) !AsyncExecutableHash {
        const file = try openExecutableReadOnly(executable);
        errdefer file.close();
        const info = try file.stat();
        const state = try allocator.create(State);
        errdefer allocator.destroy(state);
        state.* = .{ .file = file };
        state.thread = std.Thread.spawn(.{}, State.workerMain, .{state}) catch |err| {
            return err;
        };
        return .{
            .stat = .{ .size = info.size, .mtime = info.mtime },
            .state = state,
        };
    }

    /// Registers a one-shot completion callback (e.g. pushing `.executable_hash_done` onto `EventQueue`).
    /// Fires immediately if hashing already finished before attachment.
    pub fn attachNotifier(self: *AsyncExecutableHash, ctx: *anyopaque, notify_fn: NotifyFn) void {
        const state = self.state orelse return;
        var already_done = false;
        {
            state.notify_mutex.lock();
            defer state.notify_mutex.unlock();
            if (state.done.load(.acquire)) {
                already_done = true;
            } else {
                state.notify_ctx = ctx;
                state.notify_fn = notify_fn;
            }
        }
        if (already_done) notify_fn(ctx);
    }

    pub fn cancel(self: *AsyncExecutableHash) void {
        if (self.state) |state| {
            {
                state.notify_mutex.lock();
                state.notify_fn = null;
                state.notify_ctx = null;
                state.notify_mutex.unlock();
            }
            state.cancel.store(true, .release);
            // File handle stays open until after thread.join(), so CancelIoEx is race-free.
            _ = win.CancelIoEx(state.file.handle, null);
        }
    }

    pub fn waitDigest(self: *AsyncExecutableHash) ?[32]u8 {
        if (self.state) |state| {
            {
                state.notify_mutex.lock();
                state.notify_fn = null;
                state.notify_ctx = null;
                state.notify_mutex.unlock();
            }
            if (state.thread) |thread| {
                thread.join();
                state.thread = null;
            }
            state.file.close();
            self.digest = state.digest;
            allocator.destroy(state);
            self.state = null;
        }
        return self.digest;
    }

    pub fn deinit(self: *AsyncExecutableHash) void {
        if (self.state) |state| {
            self.cancel();
            if (state.thread) |thread| {
                thread.join();
                state.thread = null;
            }
            state.file.close();
            allocator.destroy(state);
            self.state = null;
        }
        self.stat = null;
        self.digest = null;
    }
};

pub fn readExecutableFingerprint(executable: [:0]const u16) !ExecutableFingerprint {
    const file = try openExecutableReadOnly(executable);
    defer file.close();
    const info = try file.stat();
    return .{
        .digest = try hashFileSha256(file),
        .stat = .{ .size = info.size, .mtime = info.mtime },
    };
}

pub fn executableMatchesRunning(executable: [:0]const u16, running_digest: [32]u8, running_stat: ?ExecutableStat, force_rehash: bool) !bool {
    const file = try openExecutableReadOnly(executable);
    defer file.close();
    if (!force_rehash) {
        if (running_stat) |expected| {
            const info = try file.stat();
            if (info.size == expected.size and info.mtime == expected.mtime) return true;
        }
    }
    const on_disk = try hashFileSha256(file);
    return std.mem.eql(u8, &on_disk, &running_digest);
}
