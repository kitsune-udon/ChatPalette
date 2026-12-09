# UI 設計契約

ChatPalette の画面構造・単方向境界・UI 状態投影・フィードバック優先順位・デザイントークン・機械検査ガードおよび設計改訂手順の単一正本です。システム全体のモジュール DAG や永続化・ロック階層は [architecture.md](architecture.md) を参照してください。

---

## 1. 単方向境界と画面トポロジー（機械照合 SSOT）

UI 層は以下の単方向境界に従います。

```text
App (app_*.zig / main.zig)
  └─▶ WindowsState (app.ui) ─▶ Palette (palette.zig: 単一ファサード・UiTx・投影)
                                  ├─▶ palette_danmaku_tab.zig ─▶ palette_card_renderer.zig / palette_list_interaction.zig
                                  ├─▶ palette_reaction_tab.zig
                                  ├─▶ palette_shortcuts.zig
                                  └─▶ palette_library.zig ─▶ management_editor.zig
                                            │
                                            ▼
                         desktop_core (ui_state / ui_tokens / danmaku_view / library_view / layout)
```

全画面ファイル（`manifest.desktop_screen_files`）は以下の表と `zig build check-arch`（[hygiene_tests.zig](../../tools/hygiene_tests.zig)）で 1 対 1 に照合します。

<!-- ui_screens:start -->
| ファイル | 役割 | 主な下位依存 |
|---|---|---|
| [palette.zig](../../src/desktop/palette.zig) | 薄いウィンドウシェル（タブ切替・共通ヘッダー／バナー／ステータス・`openAndHydrate`・`UiTx` 単一コミット・差分投影） | `palette_*`、`desktop_core`、`window_shell.zig` |
| [palette_danmaku_tab.zig](../../src/desktop/palette_danmaku_tab.zig) | 弾幕タブ（検索デバウンス・対象フィルタ・並び替え・仮想 ListView 同期・プレビュー・レイアウト） | `palette_model.zig`、`palette_card_renderer.zig`、`palette_list_interaction.zig`、`desktop_core.danmaku_view` |
| [palette_card_renderer.zig](../../src/desktop/palette_card_renderer.zig) | 2 行オーナー描画カードの描画とヒットテスト（生 `rgb()` 禁止、全色・寸法を `ui_tokens` から参照） | `palette_model.zig`、`desktop_core.ui_tokens`、`desktop_win` |
| [palette_list_interaction.zig](../../src/desktop/palette_list_interaction.zig) | 仮想リスト・検索欄の Win32 サブクラス（ホバー追跡・クイック入力押下・カーソル・IME 合成・上下キー移動） | `palette_card_renderer.zig`、`desktop_win` |
| [palette_reaction_tab.zig](../../src/desktop/palette_reaction_tab.zig) | リアクションタブ（種類・回数・間隔・実行／停止・標準設定の読込／保存） | `reaction_progress.zig`、`desktop_core`、`host_bridge.zig` |
| [palette_shortcuts.zig](../../src/desktop/palette_shortcuts.zig) | キー設定タブ（ドラフト編集・重複／未設定検証・未保存破棄確認・保存） | `shortcuts.zig`、`desktop_core`、`modal_shell.zig` |
| [palette_library.zig](../../src/desktop/palette_library.zig) | 弾幕／配信者 CRUD・右クリック／割当メニュー・確認ダイアログ・モーダル `Editor` 橋渡し（`open()` 時恒久ホストバインド） | `management_editor.zig`、`modal_shell.zig`、`desktop_core.library_view`、`messages.zig` |
| [management_editor.zig](../../src/desktop/management_editor.zig) | 項目追加／編集／移動・配信者追加／改名／チャンネル連携のモーダルダイアログ殻とライフサイクル | `management_editor_forms.zig`、`window_shell.zig`、`modal_shell.zig`、`storage` |
| [management_editor_forms.zig](../../src/desktop/management_editor_forms.zig) | モーダル編集ダイアログの 4 フォーム生成・選択連動・レイアウト・未保存変更判定 | `window_shell.zig`、`desktop_core`、`storage` |
| [reaction_progress.zig](../../src/desktop/reaction_progress.zig) | リアクション進捗の非アクティブ最前面オーバーレイ（`OverlayProjection` で停止・透過を一元投影） | `window_shell.zig`、`desktop_core`、`shortcuts.zig` |
| [status_tip.zig](../../src/desktop/status_tip.zig) | パレット非表示時のクリック透過トースト通知 | `window_shell.zig`、`desktop_core`、`desktop_win` |
<!-- ui_screens:end -->

UI 基盤は 4 モジュールに責務分離します。

- [window_shell.zig](../../src/desktop/window_shell.zig): トップレベル／ポップアップ生成（`WS_CLIPCHILDREN` 強制）、DPI／フォント管理、`RoleEntry`、`NoticeBanner`、構造変化時自動再描画付き `arrangeLayout`、ゼロ確保トランザクション `UiTx`、可視／有効ヘルパー。
- [modal_shell.zig](../../src/desktop/modal_shell.zig): 親ロック付きモーダルライフサイクル（`ParentLockedLifecycle`・`ModalDialogShell`・`ParentRestore`）。
- [win.zig](../../src/desktop/win.zig): 全子ウィンドウ生成を `createChildWindowRaw`（`WS_CHILD | WS_CLIPSIBLINGS` 強制）へ集約し、コンボ操作（`addComboWide`・`setComboChoiceIfChanged`・`getComboChoice`）も統一。
- [host_bridge.zig](../../src/desktop/host_bridge.zig): `HostPort`（Command/Query 分離）と再利用可能な `EventPort(Event)` / `ActionPort(Action, Ret)`。

---

## 2. 状態の所有・単方向投影・単一コミット（`UiTx`）

画面の可視性・有効／無効・既定ボタン・グローバルキー捕捉停止・通知配送先・弾幕／ライブラリ判定は、すべて Win32 非依存の `desktop_core` へ純粋関数として集約します。

| 層 | 実装先 | 保証する不変条件 |
|---|---|---|
| パレット投影 | [ui_state.zig](../../src/desktop_core/ui_state.zig) (`derivePaletteProjection`) | 弾幕・リアクション・キー設定の全 3 タブの可視性、ボタン有効状態（保存／破棄含む）、クイック入力可否、`DM_GETDEFID`、`key_capture_suspended` を 1 パスで導出 |
| 弾幕ビュー状態 | [danmaku_view.zig](../../src/desktop_core/danmaku_view.zig) | `RefreshFlags`・`SelectionIntent`・`resolveSelection`・`stepSelection`・`resolveGuidance`・`formatSearchHint`・`formatCountLabel` を純粋関数化 |
| ライブラリ純粋規則 | [library_view.zig](../../src/desktop_core/library_view.zig) | `confirmationName`・`savedViewWarning`・`planSlotAssignment`・`formatLinkProfileSummary` を純粋関数化 |
| 進捗オーバーレイ投影 | [ui_state.zig](../../src/desktop_core/ui_state.zig) (`deriveOverlayProjection`) | `OverlayPhase` から停止ボタンの有効／可視とウィンドウのクリック透過を一意導出 |
| 通知ルーティング | [ui_state.zig](../../src/desktop_core/ui_state.zig) (`routeNotification`) | パレット可視状態と進捗オーバーレイ稼働状態から、パレット下部ステータス更新と `StatusTip` トースト表示を一貫判定 |
| 単一コミット | `WindowShell` / `UiTx`（[palette.zig](../../src/desktop/palette.zig)） | 初回生成（`openAndHydrate`）やネストした状態変更を 1 回の `applyFeedback -> applyProjection -> resize -> syncTabFocus` へ合流 |
| 構造変化再描画・差分配置 | `WindowShell.arrangeLayout` + [viewport.zig](../../src/desktop/viewport.zig) | 未移動コントロールの `DeferWindowPos` スキップ、`SWP_NOCOPYBITS`、構造フラグ変化時の自動全再描画、および `WindowShell.filterMessageForRoot` での統一ホイール転送を基盤に内蔵 |
| 非表示遅延 | `WindowsState` / `projection_sync_pending` / `saved_pending` | App 側のバッチ遅延を `WindowsState` に集約し、パレット非表示中の背景更新は `show()` 境界の `prepareVisible()` で一括反映 |

---

## 3. フィードバック優先順位（`FeedbackState`）

上部警告バナー（`alert_notice`）と下部ステータス行（`message`）は、[ui_state.zig](../../src/desktop_core/ui_state.zig) の `FeedbackState` が固定容量値型スロット（ヒープ確保なし）で優先順位を単独管理します。パレット操作のエラー・警告（キー設定保存失敗を含む）はモーダル `MessageBoxW` を乱立させず [messages.zig](../../src/desktop/messages.zig) の日本語文言で非モーダル表示します。以下の表は `FeedbackState` 全フィールドと `check-arch` で 1 対 1 に照合します。

<!-- feedback_priority:start -->
| 表示先 | 優先度 | スロット名 | ライフサイクル |
|---|---|---|---|
| 上部警告バナー（`alert_notice`） | 1（最優先） | `parent_restore_fault` | 親ウィンドウ有効化の復旧成功まで保持（保存成功・`WM_CLOSE` でも消えない） |
| 上部警告バナー（`alert_notice`） | 2 | `refresh_warning` | 保存後の一覧再描画失敗を通知し、次回の再描画成功で自動解除 |
| 上部警告バナー（`alert_notice`） | 3 | `operation_error` | 入力・通信・保存失敗。検索変更・保存成功・`WM_CLOSE` で解除 |
| 上部警告バナー（`alert_notice`） | 4 | `validation_alert` | `active_tab == .shortcuts` のときのみ表示（他タブへ移動すると自動非表示） |
| 下部ステータス行（`message`） | 1（優先） | `channel_lookup` | 非同期チャンネル確認中のみ表示。終了すると下位の `status_line` へ復帰 |
| 下部ステータス行（`message`） | 2 | `status_line` | 通常ガイド・完了通知・リアクション進捗 |
<!-- feedback_priority:end -->

---

## 4. トークンとレイアウト不変条件（`ui_tokens`）

全画面の色・ブレークポイント・幅・ドロップダウン高・2 行カード幾何は [ui_tokens.zig](../../src/desktop_core/ui_tokens.zig) を単一正本とし、Win32 非依存のヘッドレス単体試験（`zig build test-headless`）で検証します。

| 対象 | 正本定義 | 不変条件 |
|---|---|---|
| 通常／ハイコントラスト配色 | `ui_tokens.CardPalette` / `resolveCardColors` | `src/desktop/`（`win.zig` 除く）での生 `.rgb(...)` 呼び出しを `check-arch` で禁止。通常／ハイコントラストの配色解決を純粋関数 `resolveCardColors` でヘッドレス検証 |
| パレット・タブ寸法 | `PaletteTokens` / `ShortcutTokens` / `layout.Space` | 最小幅 `344` DIP、コンパクト切替 `535` DIP、初期サイズ `620×680` DIP（全ドロップダウン高も含む） |
| 補助画面寸法 | `OverlayTokens` / `StatusTipTokens` / `EditorTokens` | 進捗オーバーレイ幅 `400` DIP、トースト最大幅 `430` DIP、編集ダイアログ最小幅 `344` DIP |
| 弾幕カード幾何 | `CardTokens` / `computeCardGeometry` | 最小高さ `52` DIP・行間 `2` DIP。右端クイック入力列を常時確保し、ホバー／選択でバッジやショートカットが横にずれない。1 行目は「左寄せ弾幕名 → 直後に配信者／共通バッジ → 右端固定列にキートップ」、2 行目は左端揃え本文 |
| フォーカスと Tab 順 | [palette.zig](../../src/desktop/palette.zig) / [viewport.zig](../../src/desktop/viewport.zig) | 全タブのコントロールを `Palette.window` の直接の子として視覚順に生成し、非表示タブは `SW_HIDE` で Tab 巡回から自動除外 |

---

## 5. 機械検査ガード（`zig build check-arch`）

実際に不具合や設計逸脱を生む構造違反のみを AST 解析と comptime 照合で機械強制します。

| ガード | 対象 | 違反時のエラー |
|---|---|---|
| ウィンドウ生成 API 封じ込め | `src/desktop/` 本番コード（`win.zig`・`window_shell.zig`・`main.zig` 除く） | `CreateWindowExWOutsideBoundary` |
| 画面内での生 `ShowWindow` / `EnableWindow` 禁止 | `manifest.desktop_screen_files`（11 ファイル） | `DirectShowOrEnableInScreen` |
| 配置 API 封じ込め | `MoveWindow` → `viewport.zig`、`SetWindowPos` → `win.zig` | `MoveWindowOutsideViewport` / `SetWindowPosOutsideBoundary` |
| App からの深層パレット内部参照禁止 | `src/desktop/{app_*,main}.zig` 本番コード | `DeepPaletteFieldAccess` |
| UI 通知への生 `@errorName` 露出禁止 | `src/desktop/` 本番コード（`main.zig`・`messages.zig` 除く） | `RawErrorNameInDesktopUi` |
| 生色リテラル禁止 | `src/desktop/` 本番コード（`win.zig` 除く） | `RawRgbOutsideTokens` |
| パレットタブのスター型トポロジー | `manifest.palette_tab_files`（4 ファイル）および `manifest.palette_danmaku_helper_files`（2 ファイル） | `PaletteCrossTabImport` |
| 画面からの上位依存禁止 | `manifest.desktop_screen_files`（11 ファイル） | `ForbiddenScreenImport` |
| UI 設計契約の機械照合 | `ui_design.md` の `ui_screens`・`feedback_priority` 表 ↔ `manifest` / `FeedbackState` | `UiDesignDocDrift` |
| UI 文言と利用者文書の一致 | `ui_contract.ui_labels` ↔ `docs/user/*.md` | `UiLabelDocDrift` |

---

## 6. 設計改訂プロトコル（Evolvability）と複雑度予算

設計自体を肥大化させず、安全に改善し続けるための手順と上限を定めます。

### 変更レシピ

1. **パレットに新しいタブを追加する**: `ui_state.ActiveTab` と `PaletteUiProjection` に最小項目を追加 → `src/desktop/palette_<name>_tab.zig` を作成し `tools/manifest.zig` の `desktop_screen_files` と `palette_tab_files` に登録 → `ui_design.md` の `ui_screens` 表を更新（未更新なら `check-arch` が検出） → `palette.zig` へ接続。
2. **新しい独立画面・オーバーレイを追加する**: `window_shell.createTopLevel` / `createPopupWindow` / `createOwnedDialog` のいずれかを使用 → `desktop_core.ui_tokens` に寸法トークンを追加 → `manifest.desktop_screen_files` と `ui_design.md` の `ui_screens` 表に登録。
3. **色・余白・カード寸法を調整する**: `src/desktop_core/ui_tokens.zig` のみを編集し、`zig build test-headless` で幾何不変条件（非重なり・最小幅）を確認。
4. **機械検査ガードを追加・廃止する**: 実際に再発し得る構造違反に限り `tools/hygiene_tests.zig` へ合成ネガティブテスト付きで追加し、役割を終えたガードは文書と同時に削除する。

### 複雑度予算・収束基準（設計凍結ルール）

- **収束宣言**: 単方向境界・単一コミット `UiTx`・純粋投影（`ui_state` / `danmaku_view` / `library_view`）・トークン単一正本（`ui_tokens`）・機械照合（現行 10 ガード）の 5 要素が揃った状態を完成形とする。新しい機能要件なしに抽象層や静的ガードを増やさない。
- **値型・純粋関数に留める**: 仮想 DOM・動的ウィジェット木・汎用 Observer フレームワーク・コントロール単位の OOP ラッパーは導入しない。状態投影は `std.meta.eql` 可能な平坦構造体とゼロ確保純粋関数に保つ。
- **変更時の引き算ルール**: 変更はまず既存モデルへの最小追加で済ませ、新たな構造やヘルパーを導入する際は対応する旧機構・重複コード・不要な公開 API を同一変更で削除して総複雑度を純減させる。
