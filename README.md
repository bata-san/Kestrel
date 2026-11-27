# Kestrel

Zig 製の極限最適化 3D ゲームエンジンのプロジェクト。現在は M1a まで実装済み。

- 言語: Zig 0.16.0 固定(C23 は連携と退路)
- 対応 GPU: GTX 10(動作保証・機能凍結)/ GTX 16 / RTX 20 以降 / RDNA2 以降 / Arc
- 描画: Vulkan のみ。まずはアップスケール・フレーム生成に頼らずネイティブ解像度で高性能を目指し、DLSS / FSR / XeSS・フレーム生成は任意オプション(既定オフ)として対応
- 目標(仮置き): RTX 4070 級で WQHD 120fps(挑戦)、GTX 1060 級で 1080p 60fps
- 体制: 個人開発。保守は AI が担当する前提(可読性より、AI が自力で検証できることを優先)

## 設計ドキュメント

| 文書 | 内容 |
|---|---|
| [docs/OVERVIEW.md](docs/OVERVIEW.md) | 設計の要約(最初に読む 1 本。前提、言語、アーキテクチャ、描画、基盤、ロードマップ、リスク) |
| [docs/ROADMAP.md](docs/ROADMAP.md) | 実装順の正本: 描画先行(R0 参照シーンビューア → M3〜M6)、その後ゲームエンジン機能とビルド機能(V1〜V3) |
| [docs/DESIGN.md](docs/DESIGN.md) | 全体設計: 言語選定、メモリ、ECS、ジョブ、フレーム構造、ロードマップ、確認事項 |
| [docs/RENDERING.md](docs/RENDERING.md) | 描画設計: ティア構成(T0/T1/T2)、GI、影、負荷を削る原則、フレーム予算、検証基盤 |
| [docs/ENGINE.md](docs/ENGINE.md) | エンジン基盤: RHI 自作、レンダーグラフ、シェーダ(Slang)、GPU リソース、AI 向け操作面 |
| [docs/AUTHORING.md](docs/AUTHORING.md) | 将来構想: アーティスト向けシェーダグラフ、流体と FX、ImGui UI(HIG の精神で、プロの深さとやさしさを両立) |

読む順番は OVERVIEW → DESIGN → RENDERING → ENGINE → AUTHORING。

**ドキュメントは Markdown(このリポジトリ)で一本管理する。** Claude の Doc に作った要約は閲覧用の写しで、原本は `docs/OVERVIEW.md`。変更はここにだけ入れる。

## 状態

| 項目 | 状態 |
|---|---|
| 設計提案 | ドラフト v0〜v1(2026-11-27) |
| 実装 | M1a 完了。Vulkan でウィンドウとヘッドレスの両方に三角形を描画し、PNG 出力と GPU 検証に対応 |
| 実機計測 | 未実施。フレーム予算はすべて机上の目標値 |

未確認の事項と判断が必要な点は、各文書の末尾と `docs/DESIGN.md` §10 に書いてある。

## ビルドと実行

- Vulkan SDK の `slangc` と `spirv-val` が必要。`VULKAN_SDK` を設定するか、未設定の場合は両ツールを `PATH` に置く。`zig build` でシェーダをコンパイル・検証してビルドし、`zig build test` で単体テストを実行する。
- `zig build smoke` でヘッドレスの 600 フレームを実行し、フレーム中の確保を検査する。計測結果は `zig-out/metrics` に出力する。
- `zig build run` でウィンドウを開く。Esc キーまたはウィンドウを閉じて終了する。`zig build run -- --frames 300 --metrics-out zig-out/metrics-window` で 300 フレームを計測する。
- `zig build gpu-test` でヘッドレスの三角形を描画し、指定画素、全画素の SHA-256、リソースの延期破棄を検証する。ゴールデンハッシュの更新には `zig build gpu-test -Dupdate-golden=true` を使う。
- `zig build smoke-gpu` で三角形・立方体・graph10 を**ヘッドレス**で各 300 フレーム実行し、Vulkan の検証メッセージ、フレーム中の確保、同期パイプライン生成を検査する(ウィンドウは開かない)。結果は `zig-out/metrics-*-headless` と `zig-out/*-headless.png` に出力する。スワップチェーンを含むウィンドウ版は `zig build smoke-window`(ウィンドウが開くので、日常の検証では使わない)。GPU テストと GPU スモークには Vulkan 検証層が必要。
- `zig build run -- --gpu-info zig-out/gpu-info.json` で GPU の機能とティアを出力する。ウィンドウとヘッドレスの両方で `--screenshot PATH` を指定すると終了時に PNG を保存する。
- `--present-mode mailbox|immediate|fifo` でウィンドウの表示モードを選ぶ。既定値と未対応モード指定時のフォールバックは FIFO。
- `--headless` でウィンドウを省略できる。`--sim-hz N` の既定値は 120 Hz。`--fps-cap N` の既定値はウィンドウありで 250、ヘッドレスで 0(無制限)。
- `--metrics-out DIR` を指定すると、終了時に直近 4096 フレームまでの時間を `frametimes.csv` に、時間の集計と実行全体の確保回数を `summary.json` に出力する。フレーム時間にはペーシングの待ち時間を含む。`--check-zero-alloc` を指定すると、フレーム中の確保を検出した時点で非 0 で終了する。

## 注意

- 設計文書は 2026-11 時点の調査に基づく。Zig 0.16、Vulkan 拡張、各社ドライバの状況は変わるので、実装前に再確認する。
- 参考にした外部実装(SHaRC、RTXGI、NVIDIA Flow、各種 Nanite 系実装など)は、**ライセンスを確認してから**取り込むこと。基本はアルゴリズムを参考に自前実装する方針。
