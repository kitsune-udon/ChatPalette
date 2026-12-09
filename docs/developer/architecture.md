# 設計と状態の所有

`ChatPalette.exe` は単一プロセス（外部実行時 DLL 依存ゼロ、純 Zig + Win32、ゼロ `@cImport`）で動作します。GUI スレッドが画面・ショートカット・単一 JSON 設定（`data/settings.json`）を所有し、専用のバックグラウンド COM/MTA ワーカースレッド（[worker_host.zig](../../src/desktop/worker_host.zig)）が UI Automation（`IUIAutomation2`）と YouTube oEmbed 動画情報取得（[oembed.zig](../../src/worker/oembed.zig)）を実行します。[起動エントリ](../../src/main.zig)

| 層 | 内容と確認先 |
|---|---|
| ① 不変条件と所有権契約 | [不変条件と所有権契約](#1-不変条件と所有権契約) · [manifest.zig](../../tools/manifest.zig) · [store.zig](../../src/storage/store.zig) |
| ② 状態機械・データフロー | [状態機械データフロー](#2-状態機械データフロー) · [interaction_state.zig](../../src/desktop_core/interaction_state.zig) · [input_ops.zig](../../src/worker/input_ops.zig) |
| ③ 検証マッピング | [検証マッピング](#3-検証マッピング) · [workflow.md](workflow.md) · [hygiene_tests.zig](../../tools/hygiene_tests.zig) |
| ④ 仕様定数一覧（機械検証 SSOT） | [仕様定数一覧機械検証-ssot](#4-仕様定数一覧機械検証-ssot) · [spec_constants.zig](../../src/spec_constants.zig) |

## 1. 不変条件と所有権契約

### モジュール単方向 DAG・内部サブレイヤ・Win32 ABI 封じ込め

リポジトリ全域から `@cImport` を排除し、Win32 `extern` 宣言（`@extern`・`extern fn` を含む）は型付き不透明ハンドル（`HWND`・`HFONT`・`HINTERNET` 等）を持つ `src/win32/{core,http,ui,uia,tools}.zig` と統合試験専用の `tests/integration/test_win_abi.zig` の 6 ファイルへ封じ込め、`src/`・`tools/` 内の `std.os.windows.kernel32` 参照を禁止しています。以下のモジュール DAG と `src/{domain,desktop_core,desktop,worker,storage}`・`tools/` 内部の閉路禁止、`src/win32/` のスター依存、および粗粒度境界（[manifest.zig](../../tools/manifest.zig)）は `zig build check-arch`（[hygiene_tests.zig](../../tools/hygiene_tests.zig)）と Zig コンパイラが強制します。

<!-- modules:start -->
| モジュール | 依存モジュール | エントリポイントと責務 |
|---|---|---|
| `spec_constants` | なし | [spec_constants.zig](../../src/spec_constants.zig) — 外部契約・上限・共有タイムアウト予算の単一正本（本番利用を機械検査） |
| `win_abi_core` | なし | [win32/core.zig](../../src/win32/core.zig) — 純 Zig 型付きハンドル Win32 / WinHTTP / UIA / Tools ABI、`comptime` レイアウト検証、およびロック順序検証 `OrderedMutex`（[win32/sync.zig](../../src/win32/sync.zig)） |
| `domain` | `spec_constants` | [domain/root.zig](../../src/domain/root.zig) — OS・FS・時刻・乱数・UI を持たない純粋規則（ショートカット・ブラウザー・リアクション・テキスト・YouTube） |
| `ui_contract` | なし | [ui_contract.zig](../../src/desktop/ui_contract.zig) — ウィンドウクラス名・制御 ID・メッセージ契約 |
| `desktop_core` | `domain` | [desktop_core/root.zig](../../src/desktop_core/root.zig) — 2 軸状態機械 `Policy`、宣言的レイアウト `Placer`、UI トークン（[ui_tokens.zig](../../src/desktop_core/ui_tokens.zig)）、優先順位付きフィードバック・UI 投影（[ui_state.zig](../../src/desktop_core/ui_state.zig)）、弾幕・ライブラリ純粋モデル（[danmaku_view.zig](../../src/desktop_core/danmaku_view.zig)・[library_view.zig](../../src/desktop_core/library_view.zig)） |
| `desktop_win` | `ui_contract`, `win_abi_core` | [win.zig](../../src/desktop/win.zig) — DPI・共有フォント・仮想 ListView ヘルパー・モーダル封じ込め |
| `storage` | `spec_constants`, `domain`, `win_abi_core` | [store.zig](../../src/storage/store.zig) — 単一 JSON（`data/settings.json`、JSON 形式 2）の原子的永続化 |
| `worker` | `spec_constants`, `domain`, `win_abi_core` | [worker/main.zig](../../src/worker/main.zig) — COM/MTA スレッドでの UIA・キー送出・YouTube oEmbed 実行 |
| `desktop` | `spec_constants`, `domain`, `ui_contract`, `desktop_core`, `storage`, `desktop_win`, `worker` | [desktop/main.zig](../../src/desktop/main.zig) — ヒープ所有 `App`、非循環 `app_state`、`WindowShell.host_port` による全画面統合 |
| `tool_support` | `win_abi_core` | [tools/support.zig](../../tools/support.zig) — 配布・検証ツールと統合試験が共有する基盤 |
<!-- modules:end -->

### 状態と資源の所有権

| 状態・資源 | 所有者・不変条件 |
|---|---|
| `App` 実体 | `App.create` でヒープ確保し、`WM_NCDESTROY` までアドレスを不変に保つ。全画面は単一常駐パレット（[palette.zig](../../src/desktop/palette.zig) 内に [palette_library.zig](../../src/desktop/palette_library.zig) と [palette_shortcuts.zig](../../src/desktop/palette_shortcuts.zig) を統合）と単一の `WindowShell.host_port`（Command/Query 分離の `HostCommand` / `HostQuery`、非循環の [messages.zig](../../src/desktop/messages.zig) を葉として分離）および `EventQueue` で `App` と結合し、[management_editor.zig](../../src/desktop/management_editor.zig)（フォーム定義は [management_editor_forms.zig](../../src/desktop/management_editor_forms.zig)）は非循環ポート `EditorHost` 経由で [palette_library.zig](../../src/desktop/palette_library.zig) と通信する。本番 `src/` の静的 `var`（ファイル・コンテナスコープ両方）はホワイトリスト（`input.zig`・`win.zig`・Debug/試験用 TLS の `sync.zig` の 3 ファイル）のみに制限 |
| `App.coordinator` | 終了状態（`Lifecycle`: `.running` / `.quitting` / `.restarting` / `.session_ended`）、単一ポップアップ深さ（`popup_depth`）、および 2 スコープのモーダル専用ネスト状態（`LoopScope`: `app_scope`・`editor_scope` の `modal_dialog` / `confirm_box`）を管理する `InteractionCoordinator`。ブロッカー解除とジョブ完了後の状態再収束は `main.reconcileRuntimeState()`（合流済み `.popup_closed` クリアと `advance_queued` による停止優先保護・再開）に集約し、全入口の可否判定（ショートカット保存・非ショートカットワーカー実行中のパレット拒否・未保存ショートカットの呼び戻し判定を含む）は [interaction_state.zig](../../src/desktop_core/interaction_state.zig) の `Policy` に集約する。ホストの読取専用同期観測契約として `ui_contract.wm_management_edit_allowed`（`app.canEdit()` の 0/1 返却）、`ui_contract.wm_reaction_progress_state`（リアクション進捗フェーズ・回数・終了理由のパック構造体）、および `ui_contract.reaction_progress_summary_id` を公開する（テスト専用コマンドバイパスは持たない） |
| `Preferences.input_profile_id` / `App.detected_profile` | 手動選択は `data/settings.json` へ永続化し、自動検出（`autoMode`）の表示中配信者は `App` が単一所有者として揮発保持する（`Palette` へは更新時に `effectiveProfileId()` を明示渡し、タブ切替でディスクを書き換えない） |
| `App.queue` / `App.target` | キー操作列と操作先ブラウザー・動画・フォーカス証明（型付き `QueueGen` / `ReactionGen` による `QueueTarget` / `ReactionOrigin`）の単一所有者 |
| `App.reactions` | ボタン登録・送信なし確認・リアクション送信の排他フェーズ（`Activity` タグ付き共用体）と単調タイマー（[app_state.zig](../../src/desktop/app_state.zig)）の所有者 |
| `App.async_worker` / `App.active_job` | 単一レーン 2 スレッド構成（専用 COM/MTA ワーカースレッド `ChatPalette.Worker` とウォッチドッグ `ChatPalette.Watchdog`）およびフラットな `ActiveJob` 世代・排他所有者。停止・破棄は単一境界の `WorkerSession` で管理 |
| `SharedHandle` / `HostCore` / `worker.RegSnapshot` | 参照カウント（`retain` / `release`）で所有権を管理し、デタッチ済みワーカーが存在しても UAF を起こさない。`TerminateThread` は本番コードで全面禁止 |

#### ロック階層（取得順序の不変条件）

デッドロックを防ぐため、共有ロックはすべて [sync.zig](../../src/win32/sync.zig) の `OrderedMutex(N)` で宣言し、上位から下位への単方向でのみ取得します。Debug・試験ビルドではスレッドローカルなビットマスクで取得順序・独立葉非ネストを実行時強制し（Release ビルドではゼロコスト）、`hygiene_tests.zig` がコード上のレベル `N` と下表の順序列を 1 対 1 で機械照合します。

<!-- locks:start -->
| 順序 | ロック | 所有者と保護対象 |
|---|---|---|
| 1 | `HostCore.mutex` | [worker_host.zig](../../src/desktop/worker_host.zig) — セッション置換・送信待ち・デタッチ数・終了状態 |
| 2 | `WorkerSession.mutex` | [worker_host.zig](../../src/desktop/worker_host.zig) — 1 セッション内の要求スロットと完了状態 |
| 3 | `CancelSlot.mutex` | [oembed.zig](../../src/worker/oembed.zig) — 実行中非同期 WinHTTP 要求への協調取消シグナル |
| 4 | `AsyncOp.mutex` | [oembed.zig](../../src/worker/oembed.zig) — 非同期 WinHTTP 完了・`HANDLE_CLOSING` 待機状態（`CancelSlot.abort` 経由で `3→4`、または `worker_host.zig` からの `1→3→4` 昇順で取得） |
| 独立葉 | `SharedMetadataCache.mutex` | [oembed.zig](../../src/worker/oembed.zig) — YouTube oEmbed 32 件キャッシュ（他ロックと非ネスト、ロック内で所有権複製） |
| 独立葉 | `EventQueue.mutex` | [host_bridge.zig](../../src/desktop/host_bridge.zig) — ホストイベントキュー（他ロックと非ネスト） |
| 独立葉 | `SharedCache.mutex` | [win.zig](../../src/desktop/win.zig) — DPI 別共有 GDI フォントキャッシュ（他ロックと非ネスト） |
<!-- locks:end -->

### 永続化の契約（JSON 形式 2）

本体は EXE の隣にある `data/settings.json`（JSON 形式 2）を開きます。存在しない場合は空のライブラリと標準設定を作成し、破損や未対応形式では自動初期化せず復旧ダイアログを表示します。[store.zig](../../src/storage/store.zig) · [codec.zig](../../src/storage/codec.zig) · [validator.zig](../../src/storage/validator.zig)

- 単一正本は `Snapshot` のみとし、全更新をロック先取得（`acquireCheckedLock`: `data/settings.json.lock` への `LockFileEx` 排他ロック＋ディスクハッシュ検証）後に `writeAndSwapLocked` 経由の一時ファイル書込（`max_file_bytes` 対称検査含む）＋`FlushFileBuffers`＋原子的置換（`MoveFileExW`）で確定します（読込・インポート置換・リセット退避も同一 `FileLock` を使用）。
- メモリ上の `Snapshot` は GUI スレッド所有の参照カウント付き `ArenaSlab` 2 層（ライブラリ領域 `library_slab` とメタデータ領域 `meta_slab`: `preferences` + `registrations`）を持ち、設定・登録のみの変更時は `library_slab` を、ライブラリのみの変更時は `meta_slab` をそれぞれ O(1) 構造共有します。テキスト量上限は `ByteBudget` 値オブジェクトが識別子（上限 256 バイト、制御文字禁止）を含め UTF-16LE バイト単位で厳密管理し、必須項目では全角スペース等の Unicode 空白のみ文字列も一律拒否します。
- 読込・保存時に 1 パスで SHA-256 を記録し、外部変更を検知した保存・エクスポートは副作用前に `error.DatabaseChanged` で拒否します。
- UI への一覧公開は `library_slab` のみを参照する `Snapshot.LibraryLease` で保持し、スナップショット更新中も表示中スライスを安全に参照します。
- `reactionRegistrations` は固定スキーマ（`{ browser, tokens: [5]Token }`）として 1 パスで検証・保持し、旧版 JSON 2 の省略可能メタデータ（`groupClass`・`groupId`）のみ互換読込時に受理して保存時に正規化破棄し、それ以外の未知フィールドを他セクションと同様に拒否します。デスクトップからワーカーへは再シリアライズせず直接参照カウント付き `worker.RegSnapshot` で渡します。
- エクスポート・インポートも同一の JSON 形式 2 を使用し、インポート時は `data/settings.json.before-import-<hex>.json` へ原子的排他バックアップを作成してから置き換えます。

<!-- json2:start -->
| JSON 2 オブジェクト | 必須項目 |
|---|---|
| ルート | `format: "ChatPalette"`、`version: 2`、`profiles`、`sharedItems`、`preferences`、`reactionRegistrations` |
| 配信者 | `id`、`name`、`channel`（未連携は空文字）、順序付きの `items` |
| 弾幕 | `id`、`name`、`text`、整数の `slot`（0・1・2） |
| 共通設定 | `inputProfileId`、整数の `autoMode`（0・1）、`reactionKind`、`reactionCount`、`reactionIntervalMs`、`shortcutKeys` |
| キー | `chat_send` を含む全 11 操作の文字列（任意操作の未割当は空文字） |
| ボタン登録 | 小文字の `browser`、5 種類の `tokens`（各 token の `name`・`id`・`class`・`type`）。旧版互換の省略可能項目として `groupClass`・`groupId` のみ読込時に受理し保存時に破棄 |
<!-- json2:end -->

## 2. 状態機械・データフロー

### 2 軸インタラクション状態機械

[interaction_state.zig](../../src/desktop_core/interaction_state.zig) は `Lifecycle`（`.running` / `.quitting` / `.restarting` / `.session_ended`）と `LoopScope`（`app_scope`・`editor_scope` の `popup_menu` / `confirm_box` / `modal_dialog` 深さ）の 2 軸を独立管理し、`canEdit`・`shortcutAllowed`・`shortcutDispatch`・`canAdvanceReactionTimer`・`canDrain` 等を純粋関数 `Policy` で判定します。親ウィンドウの有効状態は `ModalOwner.lockInPlace` と `ModalDialogShell` で再入前に記録して復旧します。

### 弾幕入力とショートカットの流れ

1. キーボードフック（[input.zig](../../src/desktop/input.zig)）と [shortcuts.zig](../../src/domain/shortcuts.zig) がロックフリーの `EventQueue.shortcut_ring`（および `WM_HOTKEY` の同期起動）経由でキーイベントを固定長リング `App.queue` へ投入し、物理修飾状態と取消エポックを `SharedHandle`（[protocol.zig](../../src/worker/protocol.zig)）でワーカーと共有します。
2. [app_input.zig](../../src/desktop/app_input.zig) が `verify_and_insert` / `verify_and_enter` / `chat_focus_and_clear` 等の型付き要求をワーカースレッドへ送ります。
3. ワーカーは [input_ops.zig](../../src/worker/input_ops.zig)・[reactions.zig](../../src/worker/reactions.zig) の明示パイプラインに沿って、ブラウザー外枠 BFS（[uia_chrome.zig](../../src/worker/uia_chrome.zig)）、チャット欄解決（[uia_input.zig](../../src/worker/uia_input.zig)）、キー送出（[keyboard.zig](../../src/worker/keyboard.zig)）を実行します。
4. 検索欄・アドレス欄・未識別欄・制御文字を含む本文は入力を中止し、入力直前に IME をオフにして入力後も維持します。

### リアクション登録・確認・送信とワーカー回復

- [app_reaction.zig](../../src/desktop/app_reaction.zig) が `Preparation`（登録・送信なし確認）と連打送信を制御し、[reactions.zig](../../src/worker/reactions.zig)・[uia_core.zig](../../src/worker/uia_core.zig) が 5 種ボタンの検出・検証・クリックを行います。完了進捗オーバーレイは 4 秒後に自動非表示になります。
- ワーカーは単一レーン 2 スレッド構成（`ChatPalette.Worker` + `ChatPalette.Watchdog`）で UIA・キー送出・非同期 WinHTTP oEmbed を直列処理し、応答は値型タグ付き共用体 `ReplyPayload` で直接返します。基本期限は `protocol.Mode.deadlineMsFor` に一元化し、入力系は 2.5 秒・一般要求および自動モードの `verify_and_insert`（oEmbed 解決を伴う場合）は 8 秒とし、終了時キャンセル（`worker_quit_cancel_ms = 250` ms、`@min` で残余延長なし）と `AbortReason`／`WaitBudget.SleepStatus`（局所予算満了と要求締切超過・取消の厳密分離）で進行中ジョブを中断し、`Worker.handle` で一括マッピングします。また OS 副作用確定前に `resolve_existing_doc_token` を完了させることで、成功済み操作の `.unknown` 誤転落を防ぎます。
- UIA COM 呼び出しには `IUIAutomation2`（`ConnectionTimeout` / `TransactionTimeout` = 2 秒）を設定し、`uia_timeout_ms < worker_watchdog_slack_ms`（2.5 秒）を `comptime` で保証することで UIA タイムアウトがウォッチドッグ強制デタッチより先に返るようにしています（同時デタッチ上限 `max_detached_workers = 4`）。
- YouTube oEmbed 取得と 32 件キャッシュ（`oembed_cache_capacity = 32`、[oembed.zig](../../src/worker/oembed.zig)）は `WINHTTP_FLAG_ASYNC` と参照カウント付き `AsyncOp` により分割タイムアウト・有界クローズ待機（`HANDLE_CLOSING`）で実行し、一過性ネットワーク障害はネガティブキャッシュせず、自動モードのチャネル一致確認はキャッシュヒット時ゼロ確保かつ既存の UIA 観測キャッシュを維持して高速処理します。終了時は `worker_shutdown_wait_ms`（1.5 秒）の有界予算でウォッチドッグとワーカーを並列停止します。

### キャッシュ・一覧表示・DPI レイアウト

- アドレス欄キャッシュ（`address_cache_max = 16` ウィンドウ、URL 文字列自体はキャッシュしない）と `PageSessionCache`（`page_session_slots = 4` スロット、[session.zig](../../src/worker/session.zig)）は動画・ウィンドウ・PID・provider の変化で無効化します。
- パレット（[palette.zig](../../src/desktop/palette.zig) をシェルとし、[palette_danmaku_tab.zig](../../src/desktop/palette_danmaku_tab.zig)・[palette_card_renderer.zig](../../src/desktop/palette_card_renderer.zig)・[palette_list_interaction.zig](../../src/desktop/palette_list_interaction.zig)・[palette_reaction_tab.zig](../../src/desktop/palette_reaction_tab.zig)・[palette_shortcuts.zig](../../src/desktop/palette_shortcuts.zig)・[palette_library.zig](../../src/desktop/palette_library.zig)・[palette_model.zig](../../src/desktop/palette_model.zig) へ分離）は 3 タブ（弾幕・リアクション・キー設定）を単一トップレベルウィンドウへ統合し、[ui_state.zig](../../src/desktop_core/ui_state.zig) の `FeedbackState`／`PaletteUiProjection`／`OverlayProjection`／`routeNotification`、[danmaku_view.zig](../../src/desktop_core/danmaku_view.zig)、[ui_tokens.zig](../../src/desktop_core/ui_tokens.zig)、および `UiTx` 単一コミットで状態投影・配色・レイアウトを統一します（詳細は [ui_design.md](ui_design.md)）。仮想リスト（`SysListView32` `LVS_OWNERDATA` + `LVS_OWNERDRAWFIXED` + `LVN_GETDISPINFOW`）と [palette_model.zig](../../src/desktop/palette_model.zig) の 2 バッファ切替（`PaletteRows`）により先頭 500 件を O(1) で切り替えます。
- 全可視トップレベルウィンドウは ComCtl32 v6 + Per-Monitor DPI v2 と共有フォントキャッシュ（11pt / 10pt / 9pt）を用い、[window_shell.zig](../../src/desktop/window_shell.zig)（ウィンドウ骨格・宣言的 `RoleEntry`・`UiTx`・構造変化時自動再描画）、[modal_shell.zig](../../src/desktop/modal_shell.zig)（親ロック付きモーダル制御）、[viewport.zig](../../src/desktop/viewport.zig)、[layout.zig](../../src/desktop_core/layout.zig) の `Placer` で生成・配置・再描画を統一します（`src/desktop/` 本番の `CreateWindowExW` は `win.zig`・`window_shell.zig`・`main.zig`、`MoveWindow` は `viewport.zig`、`SetWindowPos` は `win.zig` へ集約し、画面ファイルでの生 `ShowWindow` / `EnableWindow` を禁止）。

## 3. 検証マッピング

各テストスイートの実行コマンド・環境選択は [workflow.md](workflow.md) を正本とします。ここでは設計上の不変条件との対応だけを示します。

| 検証層 | 保証する性質・主な実装 |
|---|---|
| 単体試験（ヘッドレス + 対話デスクトップ） | 純粋規則・`spec_constants` 制約・JSON2 永続化・ワーカー競合回復・Win32 実ウィンドウをスキップ 0・リーク 0 で検証（詳細は [workflow.md](workflow.md#2-変更箇所の入口と試験の選び方)） |
| 実行可能アーキテクチャ検査（`zig build check-arch` / [hygiene_tests.zig](../../tools/hygiene_tests.zig)） | Win32 非依存の独立ステップ `chatpalette-arch-checks` として `std.zig.Ast` ノード走査で自動検証：`manifest.module_specs` ↔ モジュール DAG 表（行単位依存集合完全一致）、名前付きモジュールの孤立 `test_decl` 検出（`manifest.unit_test_specs` 未登録の防止）、`src/{domain,desktop_core,desktop,worker,storage}`・`tools/` DFS 閉路検出＋`src/win32/` スター依存＋粗粒度境界（[manifest.zig](../../tools/manifest.zig) 一元化ホワイトリスト）、`src/` 全ミューテックスの `OrderedMutex(N)` 必須化 ↔ ロック階層表 1:1 レベル照合、`spec_constants.zig` ↔ 公開定数表、`toolchain.json` ↔ CI・ワークフロー整合、`domain.json2_schema` ↔ JSON 2 必須キー表（行単位照合）、`ui_design.md` の `ui_screens`・`feedback_priority` 表 ↔ `manifest` / `FeedbackState` 1:1 照合、`ui_contract.ui_labels` 全定数 ↔ 利用者文書整合、`reference.md` 上限値（厳密割り切り検証）／選択肢、`windows-ci.yml` キャッシュキー、文書相対リンク実在、`build.zig` 含むゼロ `@cImport`、ABI 外 `extern` 禁止、本番 `TerminateThread`・`std.os.windows.kernel32` 禁止、`CreateWindowExW` / `MoveWindow` / `SetWindowPos` 境界、画面内での生 `ShowWindow` / `EnableWindow` 禁止、App からの深層 `palette.*` 内部参照禁止、UI 通知での生 `@errorName` 露出禁止、静的 `var` ホワイトリスト、`src/desktop/` の生 `rgb()` 禁止・パレットタブおよび補助モジュールのスター型トポロジー、`src/`・`tools/` の `c_allocator` 封じ込め、`browser_fixture` 内 `SuspendThread` 禁止 |
| Sandbox E2E（[sandbox_wsb.zig](../../tools/sandbox_wsb.zig)・[sandbox_browser.zig](../../tools/sandbox_browser.zig)・[sandbox_package.zig](../../tools/sandbox_package.zig)） | オフライン Windows Sandbox 上で 19 シナリオの実ブラウザー操作と配布 ZIP クリーン展開・不要 DLL 非ロード・45 秒上限クリーンアップを検証（手順は [workflow.md](workflow.md#3-配布-zip-と-windows-sandbox-検証リリース手順)） |

## 4. 仕様定数一覧（機械検証 SSOT）

以下は [src/spec_constants.zig](../../src/spec_constants.zig) の外部契約・公開上限・共有タイムアウト予算の全公開定数（名前および評価値）と 1 対 1 で機械照合する構造化テーブルです（[hygiene_tests.zig](../../tools/hygiene_tests.zig) が自動検証）。

<!-- spec_constants:start -->
| 定数と値 | 用途 |
|---|---|
| `json_format_version = 2` | JSON 形式バージョン（`data/settings.json` および交換形式） |
| `worker_input_deadline_ms = 2500` | 入力確認・複合入力要求のタイムアウト（ms） |
| `worker_default_deadline_ms = 8000` | 一般ワーカー要求のタイムアウト（ms） |
| `worker_watchdog_slack_ms = 2500` | 要求期限超過後にウォッチドッグがデタッチするまでの猶予（ms、`uia_timeout_ms` 超を `comptime` 保証） |
| `worker_stop_deadline_ms = 2500` | ワーカー停止要求のウォッチドッグ期限（ms） |
| `worker_shutdown_wait_ms = 1500` | アプリ終了時のワーカースレッド有界待機上限（ms） |
| `worker_quit_cancel_ms = 250` | アプリ終了時の進行中要求キャンセル猶予（ms） |
| `uia_timeout_ms = 2000` | `IUIAutomation2` 接続・トランザクションタイムアウト（ms） |
| `max_detached_workers = 4` | ウォッチドッグによる同時デタッチワーカー数上限 |
| `oembed_cache_capacity = 32` | YouTube oEmbed メモリキャッシュ最大件数 |
| `address_cache_max = 16` | アドレス欄追跡ウィンドウ LRU 上限 |
| `page_session_slots = 4` | ページセッションキャッシュ上限 |
| `reaction_finish_hide_ms = 4000` | 完了進捗オーバーレイ自動非表示までの時間（ms） |
| `palette_max_rows = 500` | パレット最大表示行数 |
| `shortcut_action_count = 11` | ショートカット割当対象操作数 |
| `max_shortcut_slot = 2` | 弾幕スロット番号上限 |
| `reaction_token_count = 5` | ブラウザー別リアクションボタン種別数 |
| `reaction_kind_count = 6` | リアクション種別選択数（5 種＋ランダム） |
| `shared_scope_id = "@shared"` | 共通弾幕スコープ識別子 |
| `max_id_bytes = 256` | 配信者・弾幕 ID の最大 UTF-8 バイト長 |
| `max_profiles = 10000` | 配信者プロファイル最大件数 |
| `max_items = 100000` | 弾幕アイテム総件数上限 |
| `max_text_bytes = 33554432` | ライブラリ総テキストバイト上限（32 MiB） |
| `max_file_bytes = 134217728` | JSON 交換ファイル上限（128 MiB） |
| `max_registration_bytes = 8192` | 1 ブラウザー当たり登録ペイロード上限（バイト） |
| `max_registrations_bytes = 24000` | 全ブラウザー合計登録ペイロード上限（バイト） |
| `max_browser_name_bytes = 64` | ブラウザー名上限（バイト） |
<!-- spec_constants:end -->
