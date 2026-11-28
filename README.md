# Kestrel

Zig 製の極限最適化 3D ゲームエンジンのプロジェクト。M0〜M2c（レンダーグラフのエイリアシング・履歴・非同期コンピュート）、モダン PBR パイプライン（GTAO / ベントノーマル / 3D ボクセル GI / Multi-Scattering PBR / TAA+CAS・FSR・DLAA・XeSS / AgX・Tony McMapface / PBR ブルーム）、および T17〜T22 基盤まで実装済み。

- 言語: Zig 0.18.0-dev を `.zig-version` の版に固定(C23 は連携と退路)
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

## 状態（2026-11-28 時点）

| 項目 | 状態 |
|---|---|
| 設計提案 | ドラフト v0〜v1（2026-11-27） |
| 描画・RHI | M1a〜M1c、M2a〜M2c（自動バリア・VRAM エイリアシング・履歴・非同期コンピュート）、R0〜モダン PBR パイプライン（GTAO + ベントノーマル、6-cone 3D ボクセル GI、Multi-Scattering PBR、16× AF、ボリューメトリックサンシャフト、TAA+CAS / FSR / DLAA / DLSS / XeSS、AgX / AgX Punchy / Tony McMapface / ACES、5-mip Karis ブルーム）まで `main` に統合済み |
| エンジン基盤 | T17（CPU ワイド BVH / BLAS / TLAS）、T18（Tracy）、T19（XInput・アクションマッピング・リプレイ）、T20（Jolt Physics）、T21（Recast/Detour）、T22（クッカー・pak・`kestrel build` 基盤）を統合済み |
| 実機計測 | RTX 5000 Ada（WQHD 1440p）および RTX 2080（1080p）で計測・検証済み（フレーム中確保 0、同期パイプライン生成 0、Vulkan 検証エラー 0） |

### 実機ベンチマーク抜粋（ReleaseFast / 4K テクスチャ / 16× AF）

| GPU / シーン | 解像度・モード | GPU p50 | FPS | 備考 |
|---|---|---:|---:|---|
| **RTX 5000 Ada** — Intel New Sponza + Curtains（5.74M tris） | 2560×1440 Native（DLAA / TAA+CAS） | 6.86 ms | 145.8 | VRAM エイリアシング `-42.1%`（最適化前計測） |
| **RTX 5000 Ada** — Intel New Sponza + Curtains（5.74M tris） | 2560×1440 FSR / XeSS Quality | 4.46 ms | 224.5 | VRAM エイリアシング `-50.2%` |
| **RTX 5000 Ada** — Sponza + Curtains + Ivy（10.81M tris） | 2560×1440 FSR Quality | 6.31 ms | 158.5 | Native DLAA は `7.66 ms`（130.6 FPS） |
| **RTX 5000 Ada** — Animated Knight / PBR Spheres | 2560×1440 Native（DLAA） | 0.83 / 1.51 ms | 1,203 / 664 | 単体モデル検証 |
| **RTX 2080** — Intel New Sponza 中庭（C5 検証） | 1920×1080 Native | 6.43 ms | 155.5 | async × aliasing × paranoid 全 8 条件で検証エラー 0 |

未確認の事項と判断が必要な点は、各文書の末尾と `docs/DESIGN.md` §10 に書いてある。

## ビルドと実行

- [Zig の公式配布ページ](https://ziglang.org/download/)から `.zig-version` と一致する開発版を用意し、`zig version` で確認する。最適化モードは `-Doptimize=debug|safe|fast|small` で指定する。
- Vulkan SDK の `slangc` と `spirv-val` が必要。`VULKAN_SDK` を設定するか、未設定の場合は両ツールを `PATH` に置く。`zig build` でシェーダをコンパイル・検証してビルドし、`zig build test` で単体テストを実行する。
- `zig build smoke` でヘッドレスの 600 フレームを実行し、フレーム中の確保を検査する。計測結果は `zig-out/metrics` に出力する。
- `zig build run` でウィンドウを開く。Esc キーまたはウィンドウを閉じて終了する。`zig build run -- --frames 300 --metrics-out zig-out/metrics-window` で 300 フレームを計測する。
- `zig build gpu-test` でヘッドレスの三角形を描画し、指定画素、全画素の SHA-256、リソースの延期破棄を検証する。ゴールデンハッシュの更新には `zig build gpu-test -Dupdate-golden=true` を使う。
- `zig build smoke-gpu` で三角形・立方体・graph10 を**ヘッドレス**で各 300 フレーム実行し、Vulkan の検証メッセージ、フレーム中の確保、同期パイプライン生成を検査する(ウィンドウは開かない)。結果は `zig-out/metrics-*-headless` と `zig-out/*-headless.png` に出力する。スワップチェーンを含むウィンドウ版は `zig build smoke-window`(ウィンドウが開くので、日常の検証では使わない)。GPU テストと GPU スモークには Vulkan 検証層が必要。
- `zig build run -- --gpu-info zig-out/gpu-info.json` で GPU の機能とティアを出力する。ウィンドウとヘッドレスの両方で `--screenshot PATH` を指定すると終了時に PNG を保存する。
- `--present-mode mailbox|immediate|fifo` でウィンドウの表示モードを選ぶ。既定値と未対応モード指定時のフォールバックは FIFO。
- `--headless` でウィンドウを省略できる。`--sim-hz N` の既定値は 120 Hz。`--fps-cap N` の既定値はウィンドウありで 250、ヘッドレスで 0(無制限)。
- `--metrics-out DIR` を指定すると、終了時に直近 4096 フレームまでの時間を `frametimes.csv` に、時間の集計と実行全体の確保回数を `summary.json` に出力する。フレーム時間にはペーシングの待ち時間を含む。`--check-zero-alloc` を指定すると、フレーム中の確保を検出した時点で非 0 で終了する。
- 主な描画・レンダーグラフ用オプション:
  - `--tone-map agx|agx_punchy|tony|aces`（トーンマッピング切替）
  - `--upscaler off|taa|fsr|dlaa|dlss|xess`（既定 `taa`）、`--upscaler-quality native|quality|balanced|performance`、`--sharpness 0..1`（既定 `0.72`）
  - `--rg-async auto|on|off`（レンダーグラフの非同期コンピュート制御）、`--rg-no-alias`（VRAM エイリアシング無効化）
- self-hosted Windows GPU ランナー向けの Sponza / 多アセット自動検証は `.github/workflows/sponza-test.yml` として `main` に統合済み（GitHub Actions の `workflow_dispatch` から手動実行）。

## 注意

- 設計文書は 2026-11 時点の調査に基づく。Zig の開発版、Vulkan 拡張、各社ドライバの状況は変わるので、実装前に再確認する。
- 参考にした外部実装(SHaRC、RTXGI、NVIDIA Flow、各種 Nanite 系実装など)は、**ライセンスを確認してから**取り込むこと。基本はアルゴリズムを参考に自前実装する方針。
