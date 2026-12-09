# 開発・検証・配布ワークフロー

Windows 11 x64（`x86_64-windows-gnu`、Zig 0.15.2）でのビルド・単体試験・Windows Sandbox E2E・配布パッケージ作成の単一正本です。設計契約・状態所有・ロック階層は [architecture.md](architecture.md) を参照してください。

---

## 1. 環境準備と主要ビルドコマンド

Windows PowerShell 5.1 / PowerShell 7 互換で、リポジトリ直下から実行します。既定の最適化は `ReleaseSafe` です。

```powershell
zig version
# PR 相当のヘッドレス CI ゲート（本体・tools-cli は ReleaseSafe、単体試験と独立試験器検証は Debug）
zig build ci -Doptimize=ReleaseSafe -Dtest-optimize=Debug --summary all

# 対話デスクトップ試験を含む全単体試験（Debug・リーク検出あり）
zig build test -Doptimize=Debug --summary all

# 本体 1 本と検証・配布ツール 4 本（計 5 本）の ReleaseSafe ビルド
zig build install tools -Doptimize=ReleaseSafe
```

| 生成物（`zig-out/bin/`） | 用途 |
|---|---|
| `ChatPalette.exe` | 製品本体（単一 EXE、Windows サブシステム、外部ランタイム DLL なし） |
| `chatpalette-tools.exe` | SHA-256 算出・配布 ZIP 梱包／検証／展開・Windows Sandbox 試験ランナー |
| `chatpalette-browser-fixture.exe` | Chromium CDP を使った 19 シナリオ実ブラウザー統合試験器 |
| `chatpalette-clean-install-test.exe` | 配布 ZIP クリーン展開・保存・再起動・DLL 検証試験器 |
| `chatpalette-ime-input-test.exe` | 対話デスクトップでの日本語 IME 制御検証試験器 |

### 開発ビルドの起動

- **独立した開発用データで試す**: `.\zig-out\bin\ChatPalette.exe` を直接起動します（`zig-out/bin/data/settings.json` を使用）。
- **既存の設定で開発ビルドを起動する**: 稼働中の ChatPalette を終了してから `zig-out/bin/ChatPalette.exe` をリポジトリ直下へコピーします。同じ Windows セッションで常駐できる本体は 1 つです。

---

## 2. 変更箇所の入口と試験の選び方

| 変更したい箇所 | 最初に読む場所 | 推奨試験コマンド |
|---|---|---|
| 設計契約・依存グラフ・文書整合 | [tools/manifest.zig](../../tools/manifest.zig)、[tools/hygiene_tests.zig](../../tools/hygiene_tests.zig) | `zig build check-arch -Doptimize=Debug` |
| 純粋ドメイン・デスクトップ規則・JSON 永続化・ワーカー・ツール | [src/domain/](../../src/domain)、[src/desktop_core/](../../src/desktop_core)、[src/storage/](../../src/storage)、[src/worker/](../../src/worker)、[tools/](../../tools) | `zig build test-headless -Doptimize=Debug` |
| 画面、常駐、キーボード入力、ワーカースレッド管理 | [src/desktop/](../../src/desktop)、[worker_host.zig](../../src/desktop/worker_host.zig)、[tests/desktop/](../../tests/desktop) | `zig build test-desktop -Doptimize=Debug`（全一括は `zig build test`） |
| 入力欄識別・Enter・リアクション全 19 シナリオ | [tests/integration/browser_fixture/](../../tests/integration/browser_fixture) | `chatpalette-tools.exe sandbox-browser` |
| 日本語 IME のオフ制御と維持 | [tests/integration/ime_input_test.zig](../../tests/integration/ime_input_test.zig) | 対話デスクトップで `chatpalette-ime-input-test.exe` |
| 配布 ZIP の初回起動・保存・再起動・単一プロセス・DLL 検査 | [tests/integration/clean_install_scenario.zig](../../tests/integration/clean_install_scenario.zig) | `chatpalette-tools.exe sandbox-package` |

ヘッドレス単体試験（`test-headless`、実 `HWND`/GDI/COM ワーカースレッドなし）と対話デスクトップ単体試験（`test-desktop`、`tests/desktop/` 配下）はコンパイル単位で完全に分離しているため、ランタイムスキップは発生しません。個別試験の絞り込みは `-Dtest-filter="<部分文字列>"` で行えます。

---

## 3. 配布 ZIP と Windows Sandbox 検証（リリース手順）

1. `VERSION` の版番号と `CHANGELOG.md` を確認し、`wsb list` が 0 件であることを確認します。
2. 次の手順で CI・全単体・配布物ビルド・配布 ZIP 照合・Sandbox 2 種を実行します（各試験には新しい出力先を指定してください）。

```powershell
zig build ci -Doptimize=ReleaseSafe -Dtest-optimize=Debug --summary all
zig build test -Doptimize=Debug --summary all
zig build install tools -Doptimize=ReleaseSafe

$bin = '.\zig-out\bin'
$sha = (& "$bin\chatpalette-tools.exe" sha256 "$bin\ChatPalette.exe").Trim()
$version = (Get-Content -Raw VERSION).Trim()
& "$bin\chatpalette-tools.exe" release "$bin\ChatPalette.exe" $sha . ".\dist\candidate-$version"
$zip = ".\dist\candidate-$version\ChatPalette-$version.zip"
$manifest = ".\dist\candidate-$version\SHA256SUMS"
$zipSha = (& "$bin\chatpalette-tools.exe" verify $zip $manifest).Trim()
& "$bin\chatpalette-tools.exe" extract $zip $manifest ".\dist\extracted-$version"
& "$bin\chatpalette-tools.exe" sandbox-browser "$bin\ChatPalette.exe" "$bin\chatpalette-browser-fixture.exe" $browser .\dist\sandbox-browser
& "$bin\chatpalette-tools.exe" sandbox-package $zip $zipSha "$bin\chatpalette-clean-install-test.exe" .\dist\sandbox-package
```

### 配布物の範囲

| 生成物 | 内容 |
|---|---|
| `SOURCE-SHA256SUMS` | `build.zig`、任意の `build.zig.zon`、`src/`・`tools/`・`tests/desktop/`・`tests/integration/` の `.zig`、`src/`・`tools/` の `.rc`/`.manifest`、同梱文書、および `extra_source_files`（`docs/developer/architecture.md`・`docs/developer/ui_design.md`・`toolchain.json`）のハッシュ |
| `ChatPalette-<版>.zip` | `ChatPalette.exe`、`README.md`、`VERSION`、`CHANGELOG.md`、`LICENSE`、`docs/user/` の利用ガイド、`SHA256SUMS` |
| `SHA256SUMS` | ZIP に収めた EXE と文書のハッシュ。`chatpalette-tools.exe verify` が中身を照合して ZIP 全体の SHA-256 を出力 |

### Windows Sandbox 試験の仕様

- **合成ブラウザー試験（`sandbox-browser`）**: オフラインの Windows Sandbox にホストの Chrome・Edge・Brave の `Application` フォルダーを読み取り専用でマウントし、Chromium CDP と合成ページで 19 シナリオを実行します。`results/result.json`（`passed: true`, `fixture.stderr_bytes: 0`, `cleanup_failure: null`）・`results/browser-observations.json`・`session-cleanup.json`（`status: stopped`）を確認します。
- **配布パッケージ試験（`sandbox-package`）**: オフラインの Windows Sandbox 内で候補 ZIP を検証・展開し、初回起動での `data/settings.json` 生成・管理画面での保存・再起動後の復元・単一プロセス動作・不要 DLL（`winsqlite3.dll` 等）の非ロード・終了後の残存プロセスゼロを検証します。
- Sandbox 試験は一度に 1 セッションのみ実行します。成功・失敗のどちらでも自分が起動したセッション ID を照合して 45 秒上限で終了します。仕上げに `wsb list` が 0 件、`git diff --check` が終了コード 0 であることを確認します。

---

## 4. 文字コード・Git・文書規則

- Zig、Markdown、JSON、Git 設定、`LICENSE`、`VERSION` は UTF-8（BOM なし）・LF で保存します（`.editorconfig`・`.gitattributes` 準拠）。
- `zig-out/`・`.zig-cache/`・`dist/`・利用者 `data/` は Git 管理外です。
- 操作手順は [docs/user/](../index.md)、設計契約と状態所有は [architecture.md](architecture.md)、ビルド・検証・配布手順は本書へ記載し、重複記載は行わずリンクで参照します。
