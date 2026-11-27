# T10: パイプライン管理・Slang 統合・シェーダのホットリロード(M1c)

まず `AGENTS.md`、`docs/ROADMAP.md`(描画先行。M1c → R0 参照シーンビューア)、`docs/ENGINE.md` §2.5・§4・§8.1・§10 を読むこと。M1a・M1b・M2a(T5〜T9: RHI、TLSF、アップロード、bindless、レンダーグラフ v0)を前提にする。

M1c の完了条件は「シェーダのホットリロードが動く、フレーム中の同期パイプライン生成が 0」。次の R0(Sponza 級の glTF を PBR・HDR・物理ベースの空で描くビューア)で、**シェーダとパイプラインを数十個に増やしても困らない土台**を作るのが目的。

同時に Claude のサブエージェントが `src/asset/`・`src/platform/third_party/stb/`・`tools/`・`assets/` と `build.zig` の `asset` モジュール追加を行っている。**それらには触らない**(`build.zig` は自分の変更だけにとどめ、競合しやすい書き方を避ける)。`src/engine/`・`src/core/math/` も変更しない。

## やること

1. **シェーダの一覧を宣言にする**: いま `build.zig` に直書きしている Slang のコンパイル対象を、`shaders/manifest.zon`(シェーダファイル、エントリポイント、ステージ、特殊化定数の組み合わせ)に移す。`build.zig` はそれを読んで `slangc` → `spirv-val` を回す。
   - **順列の総数を数え、上限(`manifest.zon` に書く。既定 256)を超えたらビルドを失敗**させる。
   - SPIR-V のバージョンと使う拡張を固定する(T0 の Pascal を考え、Vulkan 1.3 相当の SPIR-V 1.6 以下)。
   - **差分ビルド**: Zig のビルドキャッシュに乗る形で、ソース(インクルードを含む)と設定が変わったものだけ再コンパイルする。
2. **リフレクションと構造体の単一ソース**(ENGINE.md §4):
   - **Zig の `extern struct` を正にして、comptime で Slang の構造体宣言を生成する**ビルドステップを作る(例: `src/renderer/gpu_types.zig` → 生成物 `shaders/generated/gpu_types.slang`。生成物はコミットしない)。サイズ・オフセット・アラインが Slang 側(scalar layout)と一致することを、`slangc` のリフレクション JSON と突き合わせてビルド時に検査する。
   - 既存の push constants / インスタンスデータ / graph10 のパラメータをこの仕組みに移す。
3. **パイプライン管理** `src/rhi/pipeline_cache.zig`(または `pipeline.zig` の拡張):
   - パイプラインは**記述(シェーダ、頂点なし前提の状態、フォーマット、動的状態)のハッシュ**で引くハンドルにする。同じ記述は 1 つに集約。
   - **`VkPipelineCache` をディスクに永続化**(`zig-cache` ではなく実行時のキャッシュディレクトリ、例: `%LOCALAPPDATA%/Kestrel/pipeline-cache/`)。ヘッダのベンダー ID・デバイス ID・ドライババージョン・`pipelineCacheUUID` が違えば破棄して作り直す。壊れたファイルでもクラッシュしない。
   - **非同期生成**: 生成は `core.jobs` のジョブで行う。未完成のパイプラインを使う描画は**スキップ**し(代替シェーダは不要)、メトリクスにスキップ数を出す。起動時に manifest の全パイプラインを事前生成するモードを既定にする。
   - **フレーム中の同期生成を検出する**: フレーム区間で `vkCreate*Pipelines` がメインスレッドから呼ばれたら数え、`--check-zero-alloc` と同様の `--check-no-sync-pipeline` で 1 以上ならエラー終了。`smoke` と `smoke-gpu` で有効にする。
4. **ホットリロード**(Debug / 開発ビルドのみ。Shipping では無効にできる形):
   - `src/platform/` に**ディレクトリ監視**(`ReadDirectoryChangesW`)と**子プロセス起動**(`CreateProcessW`、標準出力・標準エラーの取得)を自前で追加する。
   - `shaders/` の変更を検知 → `slangc` で再コンパイル(失敗したらエラーをログに出して古いパイプラインを使い続ける)→ 非同期でパイプライン再生成 → できたら次のフレームから差し替え → 古いパイプラインは延期破棄。
   - `--shader-dir <path>` で読み込み元を変えられるようにする(テスト用)。
5. **デバッグ支援**: `--shader-debug-printf` で `VK_EXT_layer_settings` の debugPrintf を有効にし、シェーダの `printf` がログに出ること。SPIR-V にデバッグ情報を含めるビルドオプション(RenderDoc 用)。
6. **テスト**:
   - 単体: manifest の解析、順列の上限超過の検出、パイプライン記述のハッシュの安定性、キャッシュヘッダの検証(UUID 不一致・切り詰め・ゼロ長で破棄)。
   - **GPU テストにホットリロードを足す**: シェーダを一時ディレクトリへコピーし `--shader-dir` で起動 → ヘッドレスで数フレーム描画 → 三角形の色を書き換え → 再コンパイルと差し替えを待つ(タイムアウトつき)→ 画素が新しい色になったことを確認。わざと壊したシェーダでは古い色のまま動き続け、エラーがログに出ることも確認。
   - 既存のゴールデンハッシュ(三角形・立方体)と graph10 の偏執モード一致が変わらないこと。

## やらないこと

- グラフィックスパイプラインライブラリ / シェーダオブジェクトの採用(計測は M1.5)
- PBR、glTF、空などの R0 の描画(次のタスク)
- `docs/` の編集、コミット

## 完了条件

- `zig build`、`zig build test`、`zig build smoke`、`zig build gpu-test`(ホットリロードを含む)、`zig build smoke-gpu` が通る
- 検証層の error・warning が 0、フレーム中のヒープ確保 0、**フレーム中の同期パイプライン生成 0**
- 報告に、パイプライン数・順列数、起動時の事前生成時間(キャッシュなし / ディスクキャッシュあり)、ホットリロードの所要時間(検知 → 差し替え)、生成した Slang 構造体の例を貼る
