# 設計と状態の所有

| 調べたいこと | 説明と確認先 |
|---|---|
| キーを押してからブラウザーへ入力されるまで | [弾幕入力の流れ](#弾幕入力の流れ) · [キューの実装と単体試験](../../src/desktop/operations.zig) |
| 停止や対象交替のあとに応答が届いたらどうなるか | [状態を混ぜない](#状態を混ぜない) · [ワーカー通信と資源解放](#ワーカー通信と資源解放) |
| DBに確定した値がいつ画面やキー割当に反映されるか | [永続化の契約](#永続化の契約) · [DBの実装と単体試験](../../src/storage/store.zig) |
| 保存とワーカーへの同期のどちらで登録が止まったか | [登録の検出・確定・同期](#登録の検出確定同期) |
| デスクトップ画面の描画基盤・DPI・レイアウト設計 | [キャッシュと画面更新](#キャッシュと画面更新) · [UI_UPDATE_20261123](UI_UPDATE_20261123.md) |

`ChatPalette.exe` には二つの役割があります。通常の起動では本体が画面、ショートカット、設定DBを管理します。ブラウザーを操作するときは、本体が同じEXEを `-PipeName` 付きの子プロセスとして起動します。子は名前付きパイプで要求を受け取り、動画情報を取得し、WindowsのUI Automationで操作先を調べます。[起動時の振り分け](../../src/main.zig)

### モジュール構成と単方向 DAG

本番 `src/` 全層および非保全のツール・統合テストから `@cImport` を撤廃し、純粋層・OS ABI 層・永続化層・ワーカー層・デスクトップ層を独立した名前付き Zig モジュールとして分離しています。

| 層 / モジュール | 主なファイルと責務 | 境界・依存制約 |
|---|---|---|
| 純粋ドメイン（`domain`） | [ショートカット定義](../../src/domain/shortcuts.zig)（`domain` 直下に統合）・[ブラウザー定義](../../src/domain/browser.zig)・[リアクション定義](../../src/domain/reaction.zig)（`StreamMode`・非自己参照 `CanonicalEmitter`・スワップ再利用バッファによる O(N) 正規化比較）・[JSON厳密検証](../../src/domain/json_check.zig)・[テキスト・トークン規則](../../src/domain/text.zig)・[YouTube 識別・入力規則](../../src/domain/youtube.zig) | OS・Win32・FS・プロセス・時刻・乱数・永続化・UI・IPC を禁止。`std` 許可リスト（`std.crypto` 撤去・`std.testing` は `test {}` 内厳格許可リスト限定・`heap`/`debug`/`Io` 厳格許可リスト含む）＋裸モジュール流出／式レベル `std.<subns>` 流出／ファイル直下 `@This()`／自己 `@import`／ネスト構造体エイリアス／`assign_destructure`／`pub` 再エクスポート禁止（静的検査 v13） |
| 仕様定数・共通プロトコル | [仕様定数](../../src/spec_constants.zig)（`spec_constants`）・[フレーム定義](../../src/worker_frame.zig)（`worker_frame`）・[期限計算](../../src/resolve_deadline.zig)（`resolve_deadline`）・[弾幕入力チャネル](../../src/ipc/input_channel.zig)（`input_channel`） | `doc_check` の `comptime` 全件網羅検証で文書と同期。`resolve_deadline` の `win_abi_core` 参照は `GetTickCount64` のみに限定 |
| 最下位 Win64 ABI（`win_abi_core`） | [win32/core.zig](../../src/win32/core.zig) | ゼロ `@cImport`・全構造体 `comptime` レイアウト検証付き。`src/` 全域の `extern` キーワードおよび `@extern(...)` を 3 つの ABI ファイル（`win32/core.zig`・`desktop/win_abi.zig`・`worker/win_abi.zig`）へ封じ込め、上位層への逆参照を禁止 |
| 永続化（`storage`） | リーフ（`queries.zig` / `recovery.zig` / `types.zig` / `ops.zig`）→ Level 0（`sqlite.zig` / `chunked_scope.zig`）→ Level 1（[validator.zig](../../src/storage/validator.zig) / `snapshot.zig` / `registration.zig`）→ Level 2（[exchange.zig](../../src/storage/exchange.zig)）→ Level 3（`library.zig` / [delta.zig](../../src/storage/delta.zig) / [sync.zig](../../src/storage/sync.zig)）→ Level 4（[store.zig](../../src/storage/store.zig)） | `store.zig` 以外の内部ファイル import を他層から禁止 |
| ワーカー（`worker`） | リーフ（[win_abi.zig](../../src/worker/win_abi.zig)・[wait_budget.zig](../../src/worker/wait_budget.zig)・[fixed_lru.zig](../../src/worker/fixed_lru.zig)・[keyboard.zig](../../src/worker/keyboard.zig)）→ [windows.zig](../../src/worker/windows.zig) → [uia_document.zig](../../src/worker/uia_document.zig) → [uia_address.zig](../../src/worker/uia_address.zig)・[uia_input.zig](../../src/worker/uia_input.zig) → [uia.zig](../../src/worker/uia.zig) → [pages.zig](../../src/worker/pages.zig)・[session.zig](../../src/worker/session.zig)・[metadata.zig](../../src/worker/metadata.zig)・[reactions.zig](../../src/worker/reactions.zig) → [input_ops.zig](../../src/worker/input_ops.zig)・[reaction_ops.zig](../../src/worker/reaction_ops.zig) → [main.zig](../../src/worker/main.zig) | 循環禁止＋推移レベル閉包。本番コードでの生 `release` / 非リテラル `@field` / `windows.zig` 裸モジュール流出（ネスト構造体・`assign_destructure` 含む）を禁止 |
| デスクトップ（`desktop`） | リーフ（[ui_contract.zig](../../src/desktop/ui_contract.zig)・[win_abi.zig](../../src/desktop/win_abi.zig)・[win_ui.zig](../../src/desktop/win_ui.zig)・[worker_channel.zig](../../src/desktop/worker_channel.zig)・[app_job_types.zig](../../src/desktop/app_job_types.zig)・[host_bridge.zig](../../src/desktop/host_bridge.zig)・[interaction_state.zig](../../src/desktop/interaction_state.zig)・[window_shell.zig](../../src/desktop/window_shell.zig)・[virtual_list.zig](../../src/desktop/virtual_list.zig)・[app_tray.zig](../../src/desktop/app_tray.zig)・[app_messages.zig](../../src/desktop/app_messages.zig)・[management_menus.zig](../../src/desktop/management_menus.zig)・[management_editor.zig](../../src/desktop/management_editor.zig)・[palette_model.zig](../../src/desktop/palette_model.zig)・[support_document.zig](../../src/desktop/support_document.zig) 等）→ Level 0（[app_state.zig](../../src/desktop/app_state.zig)）→ Level 1（[app_settings.zig](../../src/desktop/app_settings.zig)）→ Level 2（[app_input.zig](../../src/desktop/app_input.zig)・[app_reactions.zig](../../src/desktop/app_reactions.zig)）→ Level 3（[app_jobs_core.zig](../../src/desktop/app_jobs_core.zig)）→ Level 4（[app_jobs_channel.zig](../../src/desktop/app_jobs_channel.zig)・[app_jobs_input.zig](../../src/desktop/app_jobs_input.zig)・[app_jobs_reaction.zig](../../src/desktop/app_jobs_reaction.zig)）→ Level 5（[app_jobs.zig](../../src/desktop/app_jobs.zig)）→ Level 6（[main.zig](../../src/desktop/main.zig)） | グローバル `App` ポインターを持たず、ロール別 Sink（`PaletteSink` / `ManagementSink` / `EventSink` / `ShortcutSink` / `EditorHost`）で結合。本番 `desktop_module` から `worker_client_test_support` を完全隔離 |
| テスト構成 | [test_support.zig](../../src/desktop/test_support.zig)・[app_tests.zig](../../src/desktop/app_tests.zig)・[core_tests.zig](../../src/desktop/core_tests.zig)・[ui_tests.zig](../../src/desktop/ui_tests.zig)・[screen_ui_tests.zig](../../src/desktop/screen_ui_tests.zig)・[management_tests.zig](../../src/desktop/management_tests.zig)・[palette_tests.zig](../../src/desktop/palette_tests.zig)・独立モジュール直接テスト群（`test-modules`：`spec_constants` / `resolve_deadline` / `worker_frame` / `input_channel` / `worker_keyboard` / `desktop_win` / `worker_client` / `worker_client_test_support`） | `desktop-core-unit`（高速反復用の単体リーフ群）・`desktop-ui-unit`・`app-unit`・`app-desktop-unit`・`test-modules` を分離し、`screen_ui_tests.zig` への画面テスト切り出しと `CHATPALETTE_TEST_SESSION=desktop-only` によりヘッドレス／デスクトップ間の不要な画面テスト混入を排除。全 18 ユニットテストターゲットで `-Dtest-optimize` を適用可能 |

## 状態を混ぜない

| 状態 | 用途・所有者 |
|---|---|
| `Preferences.input_profile_id` | 入力に使う配信者。設定として保存する |
| `Management.editing` | 管理画面が覚える編集対象 |
| `App.target` | 操作先のブラウザーウィンドウ |
| `App.queue` | キー操作と、操作先・動画・フォーカス確認の所有者 |
| `App.reactions`（`Activity` タグ付き共用体・タイマー等） | ボタン登録・送信なしの確認・リアクション送信の排他フェーズ所有者 |
| `App.lifecycle`・`loop_scope` | 終了状態（`Lifecycle`）とモーダル・メニュー等のネストループ（`LoopScope`）の所有者。[状態機械と操作ゲート](../../src/desktop/interaction_state.zig)の `Policy` で全入口の可否を一元判定する |
| `App.ui` | パレット（初回表示時に遅延生成 `ensurePalette()`）・管理画面・文書ビューア・進捗・トースト（`StatusTip`、3500ms 表示）の画面所有 |
| `App.async_worker`・`App.active_job` | 共通核 `WorkerChannel` 上のデスクトップ唯一 Overlapped IPC 実行系と進行中非同期ジョブ（`InputLease` RAII・未完了 `ShortcutJob.command` の `LibraryLease` 自動解放・チャンネル検証保存を含む）の排他・遷移所有者（ツール／統合テスト用の同期 `Client` とは分離） |
| `App.events`・ロール別 Sink | パレット・管理画面・ショートカット設定と本体を結ぶ型付きコールバック境界（`PaletteSink` / `ManagementSink` / `EventSink` / `ShortcutSink`）、および auto-reset カーネルイベント（`wake_event`）付きのコアレス対応メールボックス |
| `App.diag`（`mode`・型付き `state`・`elapsed_ms`・`registration` 等） | 直近のワーカー要求・応答と登録結果。診断画面に表示する |

[本体](../../src/desktop/main.zig) は画面の有効状態に加え、操作の実行時にも所有関係とウィンドウを確認します。本体ウィンドウは `GWLP_USERDATA` でインスタンスを束縛し（グローバル `App` ポインターを持たない）、パレットウィンドウは `--quiet` / `--smoke` 起動時の不要な HWND・GDI 生成を避けるため初回表示時に遅延生成（`ensurePalette()`）します。ショートカット設定ダイアログもネストしたメッセージループを使わない親ロック型モーダルとして `Policy` で一元制御し、自前のモーダルウィンドウは `ChatPalette.ModalDialog` プロパティによる正のモーダル追跡でツールチップや非所有 `StatusTip` と厳密に区別します。低レベルキーボードフック（`WH_KEYBOARD_LL`）内では同期キャンセル（`queue.cancel()`・`job.cancelInput()`）だけを実行し、停止・画面リコール・ボタン同期はすべて `HostEvent` へ遅延投入してフック内での重量 UI 処理とタイムアウト解除を防ぎます。進行中ショートカットの `queue.active` と `command.slot` の `LibraryLease` は `ShortcutJob.deinit()` と完了ヘルパで RAII 管理し、終了時（`isQuitting()` / `WM_ENDSESSION` / `App.deinit()`）や検出失敗経路でもデッドロックやリークを残しません。ワーカー通信は専用の Overlapped IPC スレッドが名前付きパイプを非同期駆動して完了を `EventQueue.pushFromWorker`（アトミック `pending` 判定＋キュー投入＋カーネル `wake_event` 通知、ネストモーダルループ中および `WM_ENTERSIZEMOVE` / `WM_ENTERMENULOOP` 等の Win32 内部ループ捕捉と `enterNestedLoop()` 直前キューのロック下線形化フラッシュ `PostMessageW`、`Management.trackMenu` / `confirmWide` 連動）で単一階層のメインメッセージループ（`MsgWaitForMultipleObjectsEx` が `wake_event` とリアクションタイマーを同時待機）へ通知し、IPC スレッドから UI 状態やタイマーへ直接触れません。終了時は `App.deinit()` でウィンドウ切離しと IPC スレッド回収を `DestroyWindow` より先に完了します。起動時の実行ファイル SHA-256 算出もバックグラウンドスレッド（`AsyncExecutableHash`、完了時は `EventQueue` 経由 `.executable_hash_done` でイベント駆動回収、`WM_ENDSESSION` 時は `CancelIoEx` で早期中断）で非同期化しています。操作ボタン同期は毎メッセージのポーリングではなく状態遷移エッジで駆動し、停止はキューの世代を進めて遅れて届いた応答を破棄します。

## 永続化の契約

本体はEXEの隣にある `data/settings.db` を開きます。`application_id` が `1129335892`、`user_version` が `5` であることを確認してから設定を適用します。JSONのインポートとエクスポートには独立した版番号 `2` を使います。[DBの実装](../../src/storage/store.zig) · [差分更新](../../src/storage/delta.zig) · [同期・検証](../../src/storage/sync.zig) · [JSON交換形式2](#json交換形式2)

WAL形式のDBでは、読み取り専用接続でもSQLiteが空のWALと共有メモリを作る場合があります。復旧時にはDB本体と付随ファイルを扱います。[保守とトラブル対処](../user/maintenance.md)

- 値・件数・識別子・スロット・参照先は共通 `LibraryValidator(ErrorPolicy)`（[validator.zig](../../src/storage/validator.zig)）で一元検証し、RAII トランザクション（`ReadTx` / `WriteTx`）と `TxCoordinator` により一つのトランザクションで保存する（可逆 `LibraryOp` と `opaque {}` 封印 `PreparedDelta` を用いて `delta.execute` は事前条件照合・DML 実行・コミット計画の返却に徹し、`WriteTx.commit()` が唯一の `COMMIT` 点となる）。`saveLibraryDelta` のフォールバック全件検証も `WriteTx.begin` 前へ移動し、書込ロック保持中の HashMap・UTF-8 走査を排除している。内部モジュール群は単方向 DAG（リーフ `queries.zig` / `recovery.zig` / `types.zig` / `ops.zig` → Level 0 `sqlite.zig` / `chunked_scope.zig` → Level 1 `validator.zig` / `snapshot.zig` / `registration.zig` → Level 2 `exchange.zig` → Level 3 `library.zig` / `delta.zig` / `sync.zig` → Level 4 `store.zig`）で構成する。
- DB確定後にライブ状態、比較基準、履歴を公開する。`LibraryHistory.commitPrepared` は 256 件チャンク構造（`ChunkedScope`、O(1) スロット索引 `slot1_index` / `slot2_index`・ID 索引 `findId` 付き）の部分構造共有と事前確保により 1 万件編集でも配列全件コピーを排除し、COMMIT 後の公開を無失敗スワップとして保存失敗では公開しない。共通弾幕スコープは `@shared` で識別し、文字列バッファは参照カウント付き `StringBlob` で共有して設定未変更時の再確保を排除する。編集下書きの復元・所有権管理は `DraftSession` RAII に統一し、画面側の項目参照は `LibraryLease` / `Snapshot` の `itemsFor` / `ScopeItems` に一本化して 257 件超の編集後もフラット配列との不整合を構造的に防ぐ。
- `data_version`を書込ロック内で照合し、別接続による変更を上書きしない。`format_verified_version` キャッシュ・`supports_update_from` キャッシュ・`LibraryOrigin.prefs_generation`（`?u64` による世代追跡、未検証時は `null`）と [SQL クエリ定義](../../src/storage/queries.zig) の `comptime` `StmtId` 固定長プリペアドステートメント配列（トランザクション制御含む・`[:0]const u8` の NUL 終端長渡し）・`sqlite3_total_changes` C API により定常時のオーバーヘッドを抑え、`writePreferences` は同一世代かつショートカット未変更時の 11 連 `UPDATE` を安全に省略する。
- キー割当は検証してDBへ保存した後、一つのキーボードフックで使うテーブルを入れ替える。保存に失敗した場合は従来のテーブルを引き続き使う。
- 順序は間隔を持つ整数で保存する。大量位置更新では非重複の正ランク領域（Disjoint Positive Rank：`max_rank + (i+1) * 1024`）へ直接割り当てる 1 パス方式により `stage_scope_positions_bulk` を省略し、`rowid` 昇順の 250 行 CTE バッチ（`update_item_positions_250`）で更新する（`i64` 上限近傍でのオーバーフロー時のみ負値ステージングへ自動フォールバックし、非バルク再採番でも目標ランクとの重なりを二分探索で検出して安全に負値退避する）。全件同期 `sync.zig` でも最長増加部分列（LIS）による既存ランク維持と 128 件 DELETE / 64 件 UPSERT バッチで SQL 実行回数を削減する。
- 通常の保存はDELETEジャーナル、`synchronous=EXTRA`、外部キー検査を使う。
- 通常の編集・並べ替え・スロット割当・配信者削除/復元（`ON DELETE CASCADE` / `SET NULL` 活用・非空プロファイル復元を含む）・Undo は統一された可逆 `LibraryOp`・`PreparedDelta`（`saveLibraryDelta`）と `SAVEPOINT` フォールバック（`loadSyncState` で DB 読込を共有）で差分適用し、全件書換 `saveLibrary`（`writeLibrary`）は封印型 `ValidatedImport` 経由の JSON 取込置換と異常時フォールバックに限定する。読込は `COUNT(*)` 事前クエリなしの単一パス `readSnapshot` で構築する。

編集下書きとUndoのスナップショットは、共有した値を変更しません。複製は新しいIDを作り、移動・並べ替えはIDを維持します。保存済み行は比較値として保持し、画面の選択値を直接代入しません。IDの大小文字を正規化しません。

保存上限は[利用者リファレンス](../user/reference.md#上限)、型定義と行の検証は [types.zig](../../src/storage/types.zig) · [validator.zig](../../src/storage/validator.zig) を参照してください。

## 弾幕入力の流れ

本体は、押されたキーと現在の配信者から入力する弾幕を決めます。ワーカーはウィンドウ、タブ、入力欄を照合し、対象が一致したらWin32でキーを送ります。検索欄・アドレス欄や識別できない欄への入力は中止します。弾幕入力の直前にIMEをオフにし、入力後もその状態を保ちます。制御文字を含む本文は保存値を保ったまま入力を中止します。[本体の入力処理](../../src/desktop/app_input.zig) · [ワーカーのキー送出処理](../../src/worker/keyboard.zig)

[ショートカットの共通定義](../../src/domain/shortcuts.zig) を、設定画面、DB5、JSON2、起動時のキー割当に使います。重複判定では大文字・小文字と修飾記号の順序を区別せず、保存した文字列はそのまま往復させます。任意の操作を未割当にする場合は、操作名と空文字を保存します。設定保存とJSON取込は、DBの確定後に実行中のキー割当を更新します。

[ショートカットキュー](../../src/desktop/operations.zig) は通常キーを離した順に操作を保持します。フックが捕捉したキーの解放はフックで消費し、押下時のウィンドウが解放時も前面にあるときに操作を受け付けます。キーボードフックのブラウザー判定は 8 スロット LRU キャッシュで高速化しています。同じキーの長押しは一回として処理し、停止は押下時に後続を破棄します。別のウィンドウで新しい操作を受け付けると、前のウィンドウの待機分と確認情報を破棄します。進行中の通信が終わってから、新しい操作を実行します。同じ対象で続く操作の途中に失敗した場合は、その世代の待機分を破棄します。

対象はウィンドウ・動画・セッションで固定します。キー受付時にライブラリの版を記録し、割当を読み込んで入力するまでに変更が入れば中止します。パレットの配信者別の弾幕は、入力前に現在の配信者と動画を確認します。フォーカス確認は一度だけ消費します。フォーカス移動は最大350ms待ち、フォーカス確認は25ms間隔で行い、クリアは同じ入力欄か確認してから削除キーを送ります。

入力欄の確認とキー送出では、`PageToken=bind` と複合原子コマンド（`verify_and_insert`・`verify_and_enter`・`chat_focus_and_clear`）を用い、動画・タブ証明・フォーカス入力欄種別（検索欄やアドレス欄の拒否）・本文および取消イベントの確認・IME オフ・キー送出を 1 回の IPC 往復で原子的・fail-closed に完結させます（自動判別スロットのみ配信者解決＋入力の 2 往復）。細粒度検証では従来通り `verify_input` / `verify_chat` で欄の証明を保持したうえで `chat_clear` / `chat_enter` / `input_insert` を発行します。16 KiB 以下の弾幕本文はバイナリ IPC フレームにインライン同封して共有メモリ生成を省略し、16 KiB を超える場合のみ一時共有メモリ（ワーカーは読み取り専用で開く）へフォールバックします。本体は停止や操作先の交替を受け付けると、ワーカーが送出直前に確認するイベントで許可を取り消します。結果はWindowsへのキー投入までを示し、応答喪失は結果不明として扱います。フォーカスの最終照合からキー投入までは別の処理なので、その間のフォーカス変更には競合の余地があります。[MicrosoftのSendInput仕様](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-sendinput)

## 登録の検出・確定・同期

[リアクション進行制御](../../src/desktop/app_reactions.zig) がジョブを管理し、[ワーカー](../../src/worker/reactions.zig) が登録候補の検出・確認・操作を担当します。ワーカーから返答を受け取った後も、本体はジョブが有効かを確認します。[登録準備の状態](../../src/desktop/reaction_registration.zig) は、DBへの保存が成功してから確定済みに変わります。[準備・送信用タイマー](../../src/desktop/reaction_timer.zig) は、現在のタイマーIDに一致する通知を本体に渡します。

ボタン登録はブラウザー種別ごとに5種類を識別し（選択種別は全6値：未選択＋5種）、正規化水和長で1ブラウザー上限8192バイト・全ブラウザー合計上限24000バイトを検証します。保存前の中止は以前の登録を維持し、保存後の中止は確定済み登録を取り消しません。ワーカー同期に失敗してもDBは保持し、次の操作で再同期します。失敗した送信を自動再実行しません。

送信直前にも動画、ウィンドウ、前面とボタンを確認します。InvokeなどのUIA操作手段を使い、`LegacyIAccessiblePattern`も現行ブラウザーで利用する手段として残しています。「操作済み」はボタン操作の完了数で、サーバーの受理数ではありません。完了進捗オーバーレイは4秒後に自動非表示になります。

## ワーカー通信と資源解放

本体とワーカーはローカルの名前付きパイプで通信します。各フレームは4バイトの長さと、それに続く単一のバイナリ型付きフレーム（マジック `CPB1`・`Mode` / `State` enum・連番・ウィンドウ・フィールド配列・16 KiB 以下のインライン本文）で構成し、`ModeSpec` 単一スキーマ（要求フィールド・応答許可フィールド・タイムアウト・直交ポリシー 4 列挙型 `ForegroundPolicy` / `DocPolicy` / `FocusProofPolicy` / `PageContextPolicy`）から要求エンコーダー（`TypedRequest` comptime 反射）・応答エンコーダー（`formatBinaryReply`）・応答パーサー・タイムアウトを対称に単一生成します。本文の上限は32 KiBです。本体は接続元プロセス、応答の連番、ウィンドウを照合します。入力欄の確認・複合入力（`verify_input`、`verify_chat`、`verify_and_insert`、`verify_and_enter`、`chat_focus_and_clear`）とキーの送出（`input_insert`、`chat_enter`、`chat_clear`）は1要求につき2.5秒、それ以外の要求は8秒でタイムアウトし（動画解決時は応答予備750msを確保して oEmbed を打ち切ります）。[通信クライアント](../../src/desktop/worker_client.zig) · [通信路核](../../src/desktop/worker_channel.zig) · [共通のフレーム定義と要求別の期限](../../src/worker_frame.zig)

デスクトップ本体の `AsyncClient` とテスト専用の同期 `Client`（[テスト用クライアント](../../src/desktop/worker_client_test_support.zig) に分離）は共通核 `WorkerChannel`（[worker_channel.zig](../../src/desktop/worker_channel.zig)、`PipeState` 直和型 `.disconnected` / `.waiting_ready` / `.connected` で接続状態を単一管理）上に実装し、純 Zig `kernel32` 宣言と `FILE_FLAG_OVERLAPPED` 名前付きパイプを専用 IPC スレッドで駆動します。固定バッファ（小応答 512 バイトのインライン `Reply`＋単一 `ReadFile` 先読み `exchangeInto`）のゼロ割当ホットパスと `WaitForMultipleObjects` 待機を用い、起動時の取得失敗4パターンすべてで未完了ハンドルを解放します。進行中の入力リース（`ActiveJob.input_lease`）は `ActiveJob` が単一所有します。ワーカー側は `Worker.init()` 完了後にのみ手動リセット `ready_event` を 1 回通知し（接続確認後に即時クローズ）、全 COM / Win32 参照（UIA 要素・パターン・`Bstr`・`Variant`・非所有 `BorrowedVariant`・`SafeArray`・`WinHttpHandle`）を型付き RAII で管理します。要求実行は 3 フェーズ（①事前ゲート・`permit.live()`・`FocusProof` 事前照合・`validatePageContext` 全モード強制、②遅延 `resolveDocToken` と操作実行、③事後確認とチャットキャッシュ昇格・死 HWND パージ）へ正規化しています。さらに UIA サーバー側フィルタ（`IsEnabled == true && IsOffscreen == false`）、`Document` 配下へ進入しないクローム限定アドレス欄探索、要求単位の `RequestObservation`、`RequestContext.permit` による全 COM 境界の早期取消伝播、2 フェーズ取消対応の `Batch.sendNotifying`（前面喪失と取消を明確分離）、`WaitBudget` による統一期限（コールドドキュメント待機は最大500ms・25ms間隔ポーリング）、宣言的 `CacheKind` テーブル（リアクション候補キャッシュは8スロット、`reaction_capture` 時に `BoundingRectangle` を同時キャッシュ、`PageProof` 退去時に `Registry.evictPage` 連動掃除）、MRU 順走査 `FixedLru`（[fixed_lru.zig](../../src/worker/fixed_lru.zig)）、および `Worker` 所有の `HttpSessions` による `www.youtube.com:443` 接続ハンドル再利用（タイムアウト時の切断マーク付き）を行います。ワーカーのプロセス・パイプ・イベントハンドルは単一の所有者が管理し、終了には作成時のProcessハンドルを使い、再利用されたPIDを終了しません。パイプを閉じて250ms待ち、必要なら終了を要求して2秒待ちます。`WM_ENDSESSION` 時は取消イベント通知と `CancelIoEx` により待機を即座に解除して強制終了・スレッド回収を完了します。終了を確認できなければハンドルを `dying_processes` に保持して失敗を通知し、再試行できる状態を残します（`dying_processes` が空になるまで次ワーカー起動を遮断し、多重ゾンビ化を防止します）。ツール・統合テスト向けの同期 `Client` では閉じた戻り値型（`PumpOutcome`：`continued` / `session_ended` / `quit_posted`）で終了割り込みを明示伝播します。

## キャッシュと画面更新

アドレス欄のキャッシュはUIA要素の所属を再確認し、現在の値を読みます。URLをキャッシュしません。最大16ウィンドウ分を保持します。チャット欄要素（4 スロット）およびリアクション要素も動画・ウィンドウ・providerの変化で無効化し、操作時に再確認します（未フォーカス時は複数チャット欄の曖昧性検査を省略せず fail-closed を維持します）。

画面は部品を準備してから表示します。作業領域へ収まるよう配置し、構築・表示失敗では未公開画面を破棄して所有権を戻します。親の有効状態は実際の状態を記録して復旧し、他の所有者が無効化した画面を有効にしません。

### 描画基盤・DPI・静的検査

| 領域 | 実装と不変条件 | 参照先 |
|---|---|---|
| DPI・描画・共通骨格 | ComCtl32 v6 と Per-Monitor DPI v2 を組み込み、可視 7 トップレベルウィンドウが独立 DPI と共有フォントキャッシュ（11pt / 10pt / 9pt）を所有。非ジェネリック `WindowHooks` VTable・`shell.handleCommon`・`fitAndResizeOnce`・`NoticeBanner`（常時可視フラグ対応）・`presentWindow`・`convergeMonitorDpi`・`closeWindowWithProp`・`arrangeWithCapacity` により `WM_DPICHANGED`・`WM_NCDESTROY`・通知バナー・再配置（`BeginDeferWindowPos`＋`WS_CLIPCHILDREN` / `WS_CLIPSIBLINGS`・`VStack` / `HStack`）を統一。背景は `COLOR_3DFACE`、本文・補足は `COLOR_WINDOWTEXT` / `COLOR_GRAYTEXT`（`text.muted`） | [描画・DPI基盤](../../src/desktop/win.zig)・[共通ウィンドウ骨格](../../src/desktop/window_shell.zig)・[一括配置ビューポート](../../src/desktop/viewport.zig)・[宣言的レイアウト](../../src/desktop/layout.zig)・[UI/UX設計計画](UI_UPDATE_20261123.md) |
| Win32 封じ込めと操作ゲート | 全 Win32 宣言とモーダル系 API ファミリーを純 Zig・ゼロ `@cImport` の [win_abi.zig](../../src/desktop/win_abi.zig)＋[win_ui.zig](../../src/desktop/win_ui.zig) へ封じ込め、`messageBoxW` 呼出はゲート経由に限定。親ウィンドウのモーダルロックは `EnableWindow` 再入前に状態を記録する `ModalOwner.lockInPlace` へ統一し、進行中コマンド所有権は `QueueTicket` RAII、確認ダイアログとネストループは `ModalGuard`、表示文字列整形は UTF-8 安全切り詰め `fmtTruncate` に統一 | [win.zig](../../src/desktop/win.zig)・[interaction_state.zig](../../src/desktop/interaction_state.zig) |
| 静的検査（`source_check` v13） | 兄弟 EXE `chatpalette-source-check.exe`（`win_abi_core` 非依存、1 パス `AstIndex` と共通解析基盤 `ast_analysis.zig`）で `spec_constants` 全件 `comptime` SSOT（プローズ限定・数字境界・未定義参照リンク拒否・絶対パス／`..` 脱出拒否・`extra_source_files` のスナップショット閉包検証）・Desktop/Worker/Storage 推移閉包 DAG・自己 `@import` 禁止・非テストからの同層テストファイル import 禁止・`src/win32/` リーフ境界・`src/` 全域の 3 ABI ファイル限定 `extern` / `@extern(...)` 閉じ込め・`resolve_deadline` `GetTickCount64` 限定・ゼロ `@cImport`（保全済み `clean_install_scenario.zig` 1 箇所のみ）・本番デスクトップへのテスト支援混入禁止・スコープ分離＋ネスト構造体メソッドバイパス封止＋`"desktop: "` 内 `requireHeadless()` 拒否＋`test_mode.zig` 流出封止対応 `DesktopTestGuardMismatch`・純粋層 `std` 厳格許可リスト（`std.crypto` 撤去・`std.testing` は `test {}` 内厳格許可リスト限定）＋ファイル直下 `@This()`／式レベル `std.<subns>` 流出禁止・`src/worker/` 生 `release` / `windows.zig` 流出禁止・`src/desktop/*.zig`（`win_abi.zig` 除く）の動的 `@field` 全域禁止と `O(N)` AST ベース `WS_CHILD => WS_CLIPSIBLINGS`（`@field` 経由含む）・エスケープ付き文字列と括弧／エイリアス経由 `process.run`/`observe*`/`Child.start`/`ManagedChild.start` のレガシー実行系検出・同一モジュール相対 import 限定のテスト到達性（全独立モジュール直接 `b.addTest`＋`test-tools` / `ci-tools` / `check-standalone-tools` 非空虚・`desktop_ui_tests` ビルド段含む `ci` 構造到達性）を機械検証 | [静的検査ツール](../../tools/source_check.zig)・[単一マニフェスト](../../tools/manifest.zig)・[レポート基盤](../../tools/reports.zig) |
| ツール・Sandbox・CI | 軽量ゼロ `@cImport` の `chatpalette-tools` が重量サブコマンドを Job Object 管理下で兄弟 EXE へ委譲し、Sandbox ランナー共通処理（ステージング・ピン検証・`observations_sha256` 封印・`Shell_TrayWnd` 検知＋前面安定化セトル待機・ゲスト異常終了の優先診断）は [sandbox_common.zig](../../tools/sandbox_common.zig) へ集約。`freeze` は `extra_source_files`（`docs/developer/architecture.md`・`docs/developer/UI_UPDATE_20261123.md`）を `SOURCE-SHA256SUMS` へ封印（ZIP 構成は不変）したうえでビルド済み `chatpalette-source-check.exe` をロック実行・記録し、各ランナー終端でハーネス自身の不変性も再検証する。全 `.headless` 単体スイートへ `CHATPALETTE_TEST_SESSION=headless` を明示設定し、`build.zig` の単一 `ci` ステップ（`source-check`・`install`・`ci-tools`・`test-headless`（`test-modules`・`test-tools` 含む）・`desktop_ui_tests` コンパイル検証・`worker-lifecycle`・`check-standalone-tools`）と全 18 ユニットテスト対応 `-Dtest-optimize` オプションを備え、Windows CI は `source-check` をフェイルファスト段として先行実行した上で `-Dskip-source-check=true` 付きで `ci` 本体を実行する | [manifest.zig](../../tools/manifest.zig)・[sandbox_common.zig](../../tools/sandbox_common.zig) |

一覧とドロップダウンの選択はIDで復元します。管理画面とパレットはいずれも共通の [仮想リスト基盤](../../src/desktop/virtual_list.zig)（`SysListView32` / `LVS_OWNERDATA`）を用い、参照カウント付きリース（`LibraryLease`）を共有して未変更時の全件コピーと再描画を避け、表示行のみを `LVN_GETDISPINFOW` で都度描画します（パレットのインクリメンタル検索は `LVN_ODFINDITEMW` に対応、表示行配列・検索キャッシュ・テキストキャッシュは `open()` 時ヒープ確保の `PaletteRows` へ分離して構造体サイズを 2 KiB 以下に抑制、管理画面のスロット所有検索は `ChunkedScope.findSlot` の O(1) 参照に統一、全 6 ブラウザーの登録有無は `RegistrationCache` で `Store.registration_revision`・`Store.isUsable()` 連動キャッシュしパレット表示ごとの無条件無効化を廃止）。パレットは現在スコープが 200 件以下の場合は即時更新し、200 件を超える場合は最後のキー入力から100ms後に検索を更新します。入力対象の配信者の弾幕、共通の弾幕の順に検索し、一致した先頭500件を選択中の表示順に並べます。[パレットの検索と並べ替え](../../src/desktop/palette.zig) · [パレットモデル](../../src/desktop/palette_model.zig) · [検索マッチャー](../../src/desktop/palette_results.zig) · [管理画面の仮想一覧](../../src/desktop/management_list.zig)

## 初期化・バックアップ

新規DBは一時ファイルへ作成し、検証・終了後に正式名へ移します。既存の不正・未対応DBを黙って初期化しません。復旧時は利用者の確認後にDBと付随ファイルを退避します。部分失敗では移動を戻し、戻せない場所とエラーも通知します。[利用者の復旧手順](../user/maintenance.md)を参照してください。

### JSON交換形式2

[JSON入出力](../../src/storage/exchange.zig) はDBと独立した交換形式2を扱います。

| オブジェクト | 必須項目 |
|---|---|
| ルート | `format: "ChatPalette"`、`version: 2`、`profiles`、`sharedItems`、`preferences`、`reactionRegistrations` |
| 配信者 | `id`、`name`、`channel`（未連携は空文字）、順序付きの`items` |
| 弾幕 | `id`、`name`、`text`、整数の`slot`（0・1・2） |
| 共通設定 | `inputProfileId`、整数の`autoMode`（0・1）、`reactionKind`、`reactionCount`、`reactionIntervalMs`、`shortcutKeys` |
| キー | `chat_send`を含む全11操作の文字列。任意操作の未割当は空文字 |
| ボタン登録 | 小文字の`browser`、5種類の`tokens`。各tokenの`name`・`id`・`class`・`type`を検証 |

登録情報の追加項目は保持します。それ以外の未知項目、必須項目の欠落、型違いを拒否します。読込は `Json2Walker`（`std.json.Reader`＋`LibraryValidator` による真の 1 パス・ストリーミング厳密検証、DOM ツリーを構築せず、文字・件数・スロット・重複・32 MiB 上限を即時検証して直接ドメイン型へデシリアライズ）で行い、全階層で大文字小文字を無視した重複キーを拒否し、数値文字列や小数を整数へ変換しません。厳密なUTF-8、正しいサロゲートペア、通常のエスケープ、UTF-8 BOMを受け入れ、不正UTF-8・NUL・単独サロゲートを拒否します。上限は128MiBです。

取り込み前に件数・値・外部キー・ID・スロットを検証し、現在値のJSONバックアップを作ります。検証済みのデータで稼働DBを全件置換し、確定後にキー割当と画面を更新します。成功後はUndoの履歴を消去します。

出力はBOMなしUTF-8の一時JSONへ書き、O(1) メモリのストリーミング照合（`verifyFileMatchesChunked`）で全対象値を検証してから正式名へ移します。既存ファイルを上書きしません。復元時にJSONを`settings.db`へ直接配置しません。
