# T22: クッカー、pak、プロジェクト形式、`kestrel new` / `kestrel build`(V1 のビルド機能)— PR で納品

**ブランチ `codex/cooker-kestrel-build`。`tasks/codex/PR-RULES.md` に従う。**

まず `AGENTS.md`、`tasks/codex/PR-RULES.md`、`docs/ROADMAP.md` §1(アセットとビルド機能の行)・§2(V1)・**§3(ビルド機能の仕様)**、`docs/ENGINE.md` のアセットの節、`tasks/claude/C2-report.md`・`tasks/claude/C3-report.md`(glTF・FBX の読み込み、BC7 / BC5、KTX2 キャッシュ)、`src/asset/` を読むこと。

並行して別の作業が `src/asset/`(メッシュレット)と `src/renderer/` を変更している。**既存の読み込み API は変えず、クッカーは新しいディレクトリに置く**。

## やること

1. **プロジェクト形式** `project.zon`: 名前、バージョン、起動シーン、ゲームコードの場所(V1 の別タスクで使う。今は省略可)、アセットのディレクトリ、アイコン、クックの設定(テクスチャの最大辺、圧縮、ナビメッシュなどの拡張用の欄)。スキーマを Zig の型で定義し、読み込みでエラーの位置を示す。
2. **`kestrel` コマンド**(`src/tools/kestrel/`、新しい実行ファイル):
   - `kestrel new <dir>`: ひな形(`project.zon`、`assets/` に小さなサンプル(既存のテスト用 glTF をコピー)、`README.md`)を作る。
   - `kestrel cook <project>`: アセットをクック。
   - `kestrel build <project> [--config development|shipping] [--out <dir>] [--zip]`: ROADMAP §3 の手順。ゲームコードのビルドは、まだゲーム DLL が無いので「エンジンの実行ファイルを配布物にコピーし、起動シーンを pak から読む」までを作る(ゲーム DLL が入ったら差し込める形に)。
3. **クッカー** `src/asset/cook/`:
   - 入力(glTF・FBX・画像)を、**実行時にほぼ加工せずに使える形**に変える: メッシュ(頂点ストリームとインデックス、マテリアル、ノード階層)、テクスチャ(BC7 / BC5 + ミップ、C3 の圧縮を使う)。
   - **増分**: 入力ファイルの内容ハッシュ + クック設定 + クッカーの版をキーにし、同じなら作り直さない。依存関係(glTF → 参照する画像)を追跡する。
   - **GUID**: アセットごとに安定した ID(パスからではなく、初回に生成して `.meta` 相当のファイルに保存するか、内容とパスの組から決める。方式と理由を書く)。実行時の参照はハンドル。
4. **pak 形式**:
   - 目次つき、アセットごとのオフセット・サイズ・ハッシュ、全体のヘッダに版番号。**メモリマップでそのまま読める**(`src/platform/` にファイルのメモリマップを足す。Win32 の宣言は自前)。整列(GPU アップロードに都合のよい 16 B 以上)。
   - 起動時の整合性検査(目次のハッシュ、`--verify-pak` で全アセットのハッシュ)。
   - **実行時の読み込み**: `src/app/` に `--pak <path> --scene <name>` を足し、pak からシーンを読んで描画できること(今の `asset.loadScene` の経路と同じ `Scene` を作る。既存ファイルの変更は最小限)。
5. **配布フォルダ**: `<Game>.exe`、`<Game>.pak`、**サードパーティのライセンス表示**(`src/platform/third_party/*/README.md` と LICENSE を自動で集めて 1 つのテキストに)、必要なら zip。Vulkan SDK・Zig・検証層に依存しないこと(Shipping では検証層を有効にしない)。
6. **テスト**(Win32 を引き込まないものは `zig build test-cook` で):
   - クックの往復: glTF → クック → pak → 読み込みの `Scene` が、直接読み込んだ `Scene` と一致(頂点・インデックス・マテリアル・テクスチャのバイト列)。
   - 増分: 2 回目のクックで何も作り直さない、画像 1 枚を変えるとそれと依存先だけ作り直す、設定を変えると作り直す。
   - pak: 壊れた目次・切り詰め・版違いを検出、`--verify-pak` が 1 バイトの改ざんを見つける。
   - `kestrel new` → `kestrel build` → 配布フォルダの exe をヘッドレスで数フレーム起動してスクリーンショット(`zig build package-test`、ROADMAP §3 の検証)。
   - New Sponza があれば(`-Dsponza-dir`)、クック時間(初回・2 回目)と pak のサイズ、pak からの起動時間を `asset.loadScene` 直読みと比べる。

## やらないこと

- ゲーム DLL とホットリロード(V1・V2 の別タスク)、非同期ロード(V2)、音声・フォントのクック(V2)
- `docs/` の編集、ウィンドウを開く実行

## 報告の追加項目

`project.zon` のスキーマ、pak の形式(図か表)、GUID の方式、増分の判定方法、`kestrel` のコマンド一覧と使い方、New Sponza でのクック時間と起動時間の比較。
