# T7: スワップチェーンと三角形(Slang のシェーダ)(M1a の 3/3)

まず `AGENTS.md`、`docs/ENGINE.md` §2.2・§2.5・§2.6・§4・§8.1、`docs/RENDERING.md` §7 を読むこと。T5・T6 の成果(デバイス、ハンドル、タイムライン同期、延期破棄、ヘッドレス描画、PNG 出力)を前提にする。

M1a の完了条件は「三角形が出る、validation 0、ヘッドレス描画が動く」。これを**機械的に判定できる形**で満たすのがこのタスク。

## やること

1. **シェーダ(Slang)**: `shaders/triangle.slang` に頂点・フラグメントのエントリポイントを書く(頂点はシェーダ内の定数配列から `SV_VertexID` で取り出す。頂点バッファは使わない)。
   - ビルド時に `slangc`(`$VULKAN_SDK\Bin\slangc.exe`。環境変数が無ければ PATH)で SPIR-V にコンパイルする `build.zig` のステップを作り、生成物を `@embedFile` できるモジュールとして `rhi` より上の層(後述の `renderer`)に渡す。`slangc` の引数は `-target spirv -profile spirv_1_5`(Vulkan 1.3 で使える範囲)を基本に、エントリポイントごとに出力する。
   - 生成した SPIR-V を `spirv-val`(SDK の Bin)で検証するビルドステップも足し、`zig build` の一部として走らせる。失敗したらビルド失敗。
   - SDK が無い環境のために、`-Dshaders=prebuilt` のような逃げ道は**作らない**(今は開発機だけを前提にする)。代わりに SDK が見つからないときのエラーメッセージを分かりやすくする。
2. **パイプライン**: `rhi` に最小のグラフィックスパイプライン作成を足す(動的レンダリング用の `VkPipelineRenderingCreateInfo`、ビューポートとシザーは動的状態)。パイプラインの生成は**初期化時だけ**で、フレーム中に生成しない。パイプラインキャッシュの永続化と非同期生成は M1c なので、ここではやらない。
3. **層**: `build.zig` のモジュール配列に `renderer`(`src/renderer/root.zig`)を `rhi` の上に追加し、三角形を描くパスはそこに置く(`rhi` は描画内容を知らない)。`rendergraph` 層はまだ作らない(M2)。依存規則が崩れないこと。
4. **スワップチェーン** `src/rhi/swapchain.zig`:
   - Win32 サーフェス(T3 の `nativeHandle()` から)、フォーマットは `B8G8R8A8_SRGB` を優先、present モードは既定 FIFO、`--present-mode mailbox|immediate|fifo` で切り替え可。
   - acquire / present はバイナリセマフォ(スワップチェーンの画像ごとに present 用のセマフォを持ち、フレームごとに acquire 用を持つ。検証層が指摘するセマフォの再利用の問題を起こさない形にする)。submit はタイムラインとバイナリを混ぜて待つ/signal する。
   - リサイズ・最小化・`VK_ERROR_OUT_OF_DATE_KHR` / `VK_SUBOPTIMAL_KHR` で作り直す。最小化中は描画をスキップする。古いスワップチェーンは延期破棄に積む。
5. **描画**: ウィンドウありでは三角形をスワップチェーンに描いて表示、`--headless` では T6 のオフスクリーンに同じパスで描く。どちらでも `--screenshot` が使える(ウィンドウありの場合はスワップチェーン画像を読み戻す。`TRANSFER_SRC` の usage を付ける)。
6. **ゴールデン画像のテスト**(`zig build gpu-test` に追加): ヘッドレスで 256×256 に三角形を描いて読み戻し、(a) 三角形の内側の既知の点が期待色、(b) 外側の既知の点がクリア色、(c) 画素全体のハッシュが `tests/golden/triangle_256.hash` と一致、を確認する。ハッシュは初回に生成してファイルに保存し、以後はそれと比較する(更新は `-Dupdate-golden=true` のときだけ)。
7. **スモーク**: `zig build smoke-gpu` を追加する。ウィンドウありで 300 フレーム、`--check-zero-alloc --metrics-out zig-out/metrics-gpu --screenshot zig-out/triangle.png` を付けて実行し、検証層の error が 1 件でもあれば失敗。ヘッドレスでも同じものを 1 回走らせる。
8. `README.md` の「ビルドと実行」に `gpu-test`、`smoke-gpu`、`--gpu-info`、`--screenshot`、`--present-mode` を短く追記し、「状態」表の「実装」行を M1a 完了に更新する(README のみ編集可。`docs/` は触らない)。

## やらないこと

- VMA、bindless、アップロードリング(M1b)
- パイプラインキャッシュ、Slang のリフレクションと構造体の自動生成、シェーダのホットリロード(M1c)
- レンダーグラフ(M2)、ImGui
- `docs/` の編集、コミット

## 完了条件

- `zig build`(SPIR-V の検証を含む)、`zig build test`、`zig build smoke`、`zig build gpu-test`、`zig build smoke-gpu` がすべて通る
- 検証層(同期検証を含む)の error・warning が 0
- ウィンドウありで 300 フレームの p50 / p99 フレーム時間とフレームあたりの確保回数(0 であること)を報告に貼る
- `zig-out/triangle.png` に三角形が写っていること(報告に、三角形の内側と外側の画素値を書く)
