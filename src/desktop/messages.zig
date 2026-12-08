//! Leaf user-facing message and error formatting helpers shared across Palette library and host workflows.
const std = @import("std");
const windows = @import("desktop_win");
const win = windows.api;
const protocol = @import("worker").protocol;

const allocator = windows.heap;

pub fn settingsReadReason(cause: anyerror) []const u8 {
    return switch (cause) {
        error.UnsupportedJsonVersion => "未対応の設定形式です。対応するChatPaletteで開いてください。",
        error.InvalidPreferences => "共通設定が見つからないか、保存されている設定値が不正です。",
        error.InvalidJson, error.InvalidJsonShape, error.InvalidJsonSize, error.DuplicateJsonField, error.InvalidUtf8 => "設定ファイルの形式または保存されている値が不正です。",
        else => "設定を読み込めませんでした。",
    };
}

pub fn backupFailureReason(cause: anyerror) []const u8 {
    return if (cause == error.FileInUse) "ファイルが使用中です。" else @errorName(cause);
}

pub fn operationFailureReason(cause: anyerror) []const u8 {
    return switch (cause) {
        error.StoreClosed => "設定ファイルが閉じられているため保存できませんでした。",
        error.DatabaseChanged => "他の操作で設定が更新されたため保存できませんでした。やり直してください。",
        error.FileInUse => "設定ファイルが別の処理で使用中です。少し待ってからやり直してください。",
        error.AccessDenied => "ファイルへのアクセス権がないため操作を完了できませんでした。",
        error.DuplicateShortcut => "キーの割当が重複しています。",
        error.InvalidShortcut => "キーの割当が不正です。パレット・リアクション実行・停止にはキーが必要です。",
        error.UnsupportedJsonVersion => "未対応の設定形式です。対応するChatPaletteで開いてください。",
        error.InvalidPreferences => "共通設定が見つからないか、保存されている設定値が不正です。",
        error.InvalidJson, error.InvalidJsonShape, error.InvalidJsonSize, error.DuplicateJsonField, error.InvalidUtf8 => "設定ファイルの形式または内容が不正です。",
        error.FileTooBig => "ファイルサイズが上限を超えています。",
        error.JsonFileDialog => "ファイル選択ダイアログを開けませんでした。",
        error.OutOfMemory => "メモリが不足しているため操作を完了できませんでした。",
        else => "操作を完了できませんでした。",
    };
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

pub fn hookFailureMessage(alloc: std.mem.Allocator, code: ?win.DWORD) ![]u8 {
    const guidance = "ショートカットの入力を監視できませんでした。ChatPaletteを再起動してください。";
    if (code) |reported| return std.fmt.allocPrint(alloc, "{s}\r\nWindows エラー {d}", .{ guidance, reported });
    return alloc.dupe(u8, guidance);
}

pub fn resolveFailureMessage(kind: protocol.ResolveFailureKind) []const u8 {
    return switch (kind) {
        .deadline => "配信者情報の確認が時間内に終わりませんでした。時間をおいてやり直してください。",
        .network => "配信者情報の取得に失敗しました。ネットワーク接続を確認してやり直してください。",
        .metadata => "配信者情報を解釈できませんでした。対応するYouTubeページを開いてやり直してください。",
        .automation => "ブラウザーからページ情報を取得できませんでした。YouTubeのウィンドウを前面にしてやり直してください。",
    };
}

pub fn managementChannelError(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.ChannelLookupDeadline => resolveFailureMessage(.deadline),
        error.ChannelLookupNetwork => resolveFailureMessage(.network),
        error.ChannelLookupMetadata => resolveFailureMessage(.metadata),
        error.ChannelLookupAutomation => resolveFailureMessage(.automation),
        error.ChannelLookupResult => "チャンネルを確認できませんでした。YouTubeの動画を開いてやり直してください。",
        error.ChannelLookupCommunication => "ワーカーと通信できず、チャンネルを確認できませんでした。",
        error.ChannelLookupTimeout => "チャンネル確認の応答が時間内に届きませんでした。",
        error.ChannelLookupStale => "状態が変わったためチャンネル確認を中止しました。やり直してください。",
        else => null,
    };
}

pub fn managementSaveError(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidText => "名前と1行の本文を入力してください。",
        error.DuplicateChannel => "このチャンネルはすでに別の配信者に連携されています。",
        error.ItemMissing, error.ProfileMissing => "対象が見つかりません。選び直してください。",
        error.ChannelChanged => "チャンネルが変わりました。画面を閉じてもう一度開いてください。",
        error.SameProfile => "別の移動先を選んでください。",
        else => "変更を保存できませんでした。",
    };
}

pub fn stateNotice(state: protocol.State) []const u8 {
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
        .ok => "確認できました",
        .focused => "チャット欄へ移動しました",
        .hovered => "表示用UIへマウスを移動しました（表示は未確認）",
        .cleared => "クリアキーを送りました（内容は未取得）",
        .enter_sent => "Enterキーを送りました（送信受理は未確認）",
        .inserted => "弾幕を入力しました",
        .operated => "ボタンを操作しました（受理は未確認）",
        .ready => "操作対象を確認できました",
        .captured => "リアクションボタンを確認できました",
        .menu_closed => "リアクションメニューが見つかりません",
        .not_registered => "操作ボタンが未登録です",
        .unsupported => "操作対象を識別できませんでした",
    };
}

pub const resolve_communication_notice = "ワーカーと通信できず、配信者情報を確認できませんでした。";
pub const slot_video_unverified_notice = "動画を確認できなかったため、弾幕は入力していません。";
pub const slot_channel_unverified_notice = "配信者を確認できなかったため、弾幕は入力していません。";
pub const shortcut_inserted_notice = "弾幕を入力しました。";
pub const shortcut_enter_sent_notice = "チャット欄へEnterキーを送りました（送信受理は未確認）。";
pub const shortcut_cleared_notice = "クリアキーを送りました（内容は未取得）。";
