# Kestrel

**Zig 製の極限最適化 3D ゲームエンジン。**  
Vulkan 専用の薄い RHI と自動バリア／エイリアシング／非同期コンピュート対応レンダーグラフの上に、モダン PBR 描画パイプラインとゲームエンジン基盤（ECS・ジョブ・物理・ナビゲーション・クッカー）を構築しています。

- **言語 / ツールチェーン**: Zig `0.18.0-dev`（`.zig-version` に厳密固定: `0.18.0-dev.1327+c851a1daa`）。C23 はサードパーティ連携と退路に限定
- **グラフィックス**: Vulkan 1.3+ 専用。ネイティブ解像度基準で素の性能を追求しつつ、TAA+CAS / DLAA / FSR / DLSS / XeSS を任意オプションとして統合
- **対応 GPU**: GTX 10（動作保証・機能凍結）/ GTX 16 / RTX 20 以降 / RDNA2 以降 / Arc
- **性能目標**: RTX 4070 級で WQHD 120fps（挑戦）、GTX 1060 級で 1080p 60fps
- **開発・保守方針**: 個人開発・AI 保守前提。ヘッドレス実行・ゴールデン画像・Vulkan 検証層・フレーム確保 0 検査など、機械的な自己検証基盤を最優先

---

## ドキュメントマップ

ドキュメントはこのリポジトリの Markdown で一本管理しています。目的に応じて以下を参照してください。

| カテゴリ | 文書 | 内容 |
|---|---|---|
| **全体像・進捗** | [docs/OVERVIEW.md](docs/OVERVIEW.md) | 最初に読む 1 本。前提、現行実装、アーキテクチャ、実機計測、ロードマップ要約 |
| | [docs/ROADMAP.md](docs/ROADMAP.md) | 実装順と機能チェックリストの正本（描画先行 R0〜M6 → ゲーム機能 V1〜V3） |
| **設計仕様** | [docs/DESIGN.md](docs/DESIGN.md) | 全体設計（言語選定、メモリ、ECS、ジョブ、フレーム構造、リスク） |
| | [docs/RENDERING.md](docs/RENDERING.md) | 描画設計（現行 PBR パイプラインと将来の T0〜T2 / VSM / GI / 予算設計） |
| | [docs/ENGINE.md](docs/ENGINE.md) | エンジン基盤（RHI、レンダーグラフ、Slang シェーダ、GPU リソース、AI 操作面） |
| | [docs/AUTHORING.md](docs/AUTHORING.md) | 将来構想（シェーダグラフ、流体・FX、ImGui + HIG ウィジェット層） |
| **調査・規約** | [AGENTS.md](AGENTS.md) | AI 開発者向けのツールチェーン固定ルール・Zig 0.18-dev API 注意点・検証手順 |
| | [docs/research/](docs/research/) | GPU 機能調査・ライセンス調査・Zig API メモ・ImGui / Niagara 調査 |

---

## 現在の実装状況（2026-11-29 / `main`）

| 層 | 実装済み内容 |
|---|---|
| **Platform / Core** | Win32・仮想メモリ予約型アリーナ・世代ハンドル・ワークスティーリングジョブ・数学（Reversed-Z）・フレーム確保 0 検査・Tracy プロファイラ（T18）・XXH3 ハッシュ |
| **RHI / RenderGraph** | Vulkan bindless（`descriptor_indexing`）・HW レイトレーシング（`VK_KHR_acceleration_structure` BLAS/TLAS + `VK_KHR_ray_query`）・自前 TLSF メモリ・Slang リフレクション & ホットリロード（M1c）・64 パス / 64 リソース対応レンダーグラフ・自動バリア・VRAM エイリアシング・履歴リソース・専用非同期コンピュートキュー（M2a〜M2c / C4・C5） |
| **描画パイプライン** | ハイブリッド PBR（`--rt-mode auto\|rtx\|gtx`）・Hi-Z 深度ピラミッド & HDR ミップチェーン・ハイブリッド鏡面反射（Hi-Z SSR + 選択的 RTX 反射 + ボクセルフォールバック）・エミッシブ局所光源（最大 128 灯・`16×4×16` 128bit ビットマスクグリッド + ソフト局所シャドウ）・物理太陽コースティクス（TLAS mask `0x04`）& スムーズ法線ガラス屈折/全反射（TIR）・Fdez-Agüera Multi-Scattering PBR + 16× AF・CSM + 接触影 + ボリューメトリック・GTAO + ベントノーマル + Plane-to-Plane デノイザ・6-cone 3D ボクセル GI（境界ゼロ保護・ブランチレス trilinear）・TAA+CAS / DLAA / FSR / DLSS / XeSS・AgX / AgX Punchy / Tony McMapface / ACES・5-mip Karis ブルーム |
| **アセット・エンジン基盤** | glTF 2.0 / FBX（ufbx・ORCA Bistro 内外装自動合成 & 重複除去）・PNG / JPEG / DDS（BC1〜BC5・RGBA8・BGRA8）・BC7/BC5 圧縮 & KTX2 キャッシュ（XXH3 互換）・スパースアーキタイプ ECS（`world.add`/`world.remove` + SoA `world.query`）・`MeshRenderer` + `WorldTransform` → Vulkan PBR `placements` 毎フレーム GPU 同期・Edit ↔ Play スナップショット復元・`.kestrel` シーン保存／読込・Undo/Redo・GUID アセットレジストリ・C-ABI v2 ホットリロード `kestrel_game.dll`・CPU ワイド BVH / BLAS / TLAS（T17）・XInput & 決定論リプレイ（T19）・Jolt Physics（T20）・Recast/Detour（T21）・クッカー / pak / `kestrel build` 基盤（T22） |
| **エディタ UI** | Clay v0.14（静的アリーナ・フレーム中確保 0 の宣言的 Flexbox レイアウト）＋自作 Vulkan 2D SDF レンダーパス（`ui_sdf` / `ui_blur` / `ui_vector`）・IBM Plex Sans JP TrueType アトラス・40 種 Lucide SVG アイコン（NanoSVG + earcut）・高密度 2 ペインアセットブラウザ（カタログツリー＋サムネイルグリッド） |

---

## 実機ベンチマーク（ReleaseFast / 検証エラー 0 / フレーム中確保 0）

| GPU / シーン | 条件 | GPU p50 | 備考 |
|---|---|---:|---|
| **RTX 2080** — Intel New Sponza（4 視点スイート） | 1920×1080 Native（`c321561` GI/Forward 最適化後） | **13.33 ms** | 最適化前 `15.65 ms` から改善 |
| **RTX 2080** — Intel New Sponza（4 視点スイート） | 2560×1440 Native（`c321561` GI/Forward 最適化後） | **14.77 ms** | 最適化前 `18.74 ms` から改善 |
| **RTX 2080** — Intel New Sponza 中庭（C5 検証） | 1920×1080 Native | **6.43 ms** | async × aliasing × paranoid 全 8 条件で GPU-AV / 同期検証エラー 0 |
| **RTX 5000 Ada** — New Sponza + Curtains（5.74M tris） | 2560×1440 Native（DLAA / TAA+CAS） | **6.86 ms**（145.8 FPS） | 4K テクスチャ・16× AF・VRAM エイリアシング `-42.1%` |
| **RTX 5000 Ada** — New Sponza + Curtains（5.74M tris） | 2560×1440 FSR / XeSS Quality | **4.46 ms**（224.5 FPS） | VRAM エイリアシング `-50.2%` |
| **RTX 5000 Ada** — Sponza + Curtains + Ivy（10.81M tris） | 2560×1440 FSR Quality / DLAA Native | **6.31 / 7.66 ms** | 158.5 / 130.6 FPS |
| **RTX 5000 Ada** — Animated Knight / PBR Spheres | 2560×1440 Native（DLAA） | **0.83 / 1.51 ms** | 1,203 / 664 FPS |

---

## クイックスタート

### 前提環境
1. **Zig**: [Zig 公式配布ページ](https://ziglang.org/download/) から `.zig-version`（`0.18.0-dev.1327+c851a1daa`）と一致するビルドを用意し、`zig version` で確認する。
2. **Vulkan SDK**: `slangc` と `spirv-val` が必要（`VULKAN_SDK` を設定するか `PATH` に通す）。GPU テストには Vulkan 検証層が必要。

### ビルド・検証コマンド

```bash
# シェーダコンパイル・SPIR-V 検証・本体ビルド（-Doptimize=debug|safe|fast|small）
zig build -Doptimize=fast

# 単体テスト
zig build test

# ヘッドレス 600 フレームのゼロ確保検査（結果は zig-out/metrics）
zig build smoke

# ゴールデン画像・延期破棄の GPU 検証（更新時は -Dupdate-golden=true）
zig build gpu-test

# 三角形・立方体・graph10 のヘッドレス GPU スモーク（ウィンドウは開かない）
zig build smoke-gpu

# ウィンドウ実行（Esc または閉じるボタンで終了）
zig build run
```

### 主な CLI オプション

| オプション | 説明 |
|---|---|
| `--headless` / `--width W --height H` / `--frames N` | ヘッドレス実行・解像度・フレーム数指定 |
| `--scene triangle\|cubes\|graph10\|spheres\|model` | 描画シーン選択（`--model PATH` は複数指定可） |
| `--rt-mode auto\|rtx\|gtx` | ハイブリッド RT 経路切替（既定 `auto`：RTX HW レイクエリ / GTX Hi-Z + ボクセル） |
| `--tone-map agx\|agx_punchy\|tony\|aces` | トーンマッピング切替 |
| `--upscaler off\|taa\|fsr\|dlaa\|dlss\|xess` | AA / アップスケール切替（既定 `taa`） |
| `--upscaler-quality native\|quality\|balanced\|performance` / `--sharpness 0..1` | 品質プリセット・RCAS 強度（既定 `0.72`） |
| `--rg-async auto\|on\|off` / `--rg-no-alias` / `--rg-paranoid` | レンダーグラフの非同期コンピュート・エイリアシング・偏執検証制御 |
| `--metrics-out DIR` / `--screenshot PATH` / `--gpu-info PATH` | 計測（`frametimes.csv`・`summary.json`）・PNG 出力・GPU 機能出力 |
| `--check-zero-alloc` / `--check-no-sync-pipeline` | フレーム中確保・同期パイプライン生成の厳格チェック |
| `--present-mode mailbox\|immediate\|fifo` / `--sim-hz N` / `--fps-cap N` | 表示モード（既定 `fifo`）・シミュレーション Hz（既定 120）・FPS 上限 |

### ガラス材質

glTF / GLB では `KHR_materials_transmission.transmissionFactor`（0〜1）、`pbrMetallicRoughness.roughnessFactor`（0〜1）、`KHR_materials_ior.ior`（既定 1.5）を設定します。ガラスの `metallicFactor` は 0 です。薄板は厚み 0、閉じた立体は `KHR_materials_volume` で厚みと吸収を指定します。透過と厚みのテクスチャにも対応しています。光学的な透過率と、ベースカラーのアルファが表す被覆率は独立に設定できます。

FBX はエクスポーターが出力した PBR 透過率・粗さ・IOR を読み込みます。既存の FBX は、隣に `model.fbx.materials.json` を置いて読み込み値を指定できます。薄板の透過色は任意の `tint`（線形 RGB、各成分 0〜1）で指定できます。材質番号は `zig build asset-info -- model.fbx --dump-fbx`、読み込み後の値は `zig build asset-info -- model.fbx --no-images --materials` で確認できます。

```json
[
  { "material": 0, "transmission": 1.0, "roughness": 0.12, "ior": 1.5 },
  { "material": 1, "transmission": 0.9, "roughness": 0.25, "ior": 1.45, "thickness": 0.025 }
]
```

### Self-Hosted GPU CI
この PC の Windows ランナーでは、Actions の **Kestrel Windows GPU** からブランチと検証項目を選んで手動実行できます。項目は Bistro の RTX・非 RT 描画、GPU テスト、GPU スモークテストです。Bistro のスクリーンショットと計測結果は実行結果から取得できます。

Windows GPU ランナー向けの Sponza・多アセット検証ワークフローは `.github/workflows/sponza-test.yml` として `main` に統合済みです（GitHub Actions の `workflow_dispatch` から手動実行）。

---

## 注意事項
- 設計文書は 2026-11 時点の調査に基づきます。Zig 開発版・Vulkan 拡張・ドライバ仕様は変動するため、変更時は固定版の `std` ソースおよび一次資料で確認してください。
- 外部アルゴリズム・ライブラリを取り込む際は事前にライセンスを確認し、`src/platform/third_party/<名前>/README.md` に出典・バージョン・ライセンスを記録します。
