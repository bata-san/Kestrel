# Kestrel

Zig 製の極限最適化 3D ゲームエンジンのプロジェクト。現在は M0 の基盤を実装済み。

- 言語: Zig 0.16.0 固定(C23 は連携と退路)
- 対応 GPU: GTX 10(動作保証・機能凍結)/ GTX 16 / RTX 20 以降 / RDNA2 以降 / Arc
- 描画: Vulkan のみ。まずはアップスケール・フレーム生成に頼らずネイティブ解像度で高性能を目指し、DLSS / FSR / XeSS・フレーム生成は任意オプション(既定オフ)として対応
- 目標(仮置き): RTX 4070 級で WQHD 120fps(挑戦)、GTX 1060 級で 1080p 60fps
- 体制: 個人開発。保守は AI が担当する前提(可読性より、AI が自力で検証できることを優先)

## 設計ドキュメント

| 文書 | 内容 |
|---|---|
| [docs/OVERVIEW.md](docs/OVERVIEW.md) | 設計の要約(最初に読む 1 本。前提、言語、アーキテクチャ、描画、基盤、ロードマップ、リスク) |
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
| 実装 | M0 の基盤を実装済み(Win32 ウィンドウ・入力、アリーナ、固定タイムステップ、フレーム計測、確保ゼロの検査) |
| 実機計測 | 未実施。フレーム予算はすべて机上の目標値 |

未確認の事項と判断が必要な点は、各文書の末尾と `docs/DESIGN.md` §10 に書いてある。

## ビルドと実行

- `zig build` でビルドし、`zig build test` で単体テストを実行する。
- `zig build smoke` でヘッドレスの 600 フレームを実行し、フレーム中の確保を検査する。計測結果は `zig-out/metrics` に出力する。
- `zig build run` でウィンドウを開く。Esc キーまたはウィンドウを閉じて終了する。`zig build run -- --frames 300 --metrics-out zig-out/metrics-window` で 300 フレームを計測する。
- `--headless` でウィンドウを省略できる。`--sim-hz N` の既定値は 120 Hz。`--fps-cap N` の既定値はウィンドウありで 250、ヘッドレスで 0(無制限)。
- `--metrics-out DIR` を指定すると、終了時に直近 4096 フレームまでの時間を `frametimes.csv` に、時間の集計と実行全体の確保回数を `summary.json` に出力する。フレーム時間にはペーシングの待ち時間を含む。`--check-zero-alloc` を指定すると、フレーム中の確保を検出した時点で非 0 で終了する。

## 注意

- 設計文書は 2026-11 時点の調査に基づく。Zig 0.16、Vulkan 拡張、各社ドライバの状況は変わるので、実装前に再確認する。
- 参考にした外部実装(SHaRC、RTXGI、NVIDIA Flow、各種 Nanite 系実装など)は、**ライセンスを確認してから**取り込むこと。基本はアルゴリズムを参考に自前実装する方針。
