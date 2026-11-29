# Kestrel — 設計・現状まとめ（概要）

最終更新: 2026-11-29

> **本書が概要の原本（Markdown 一本管理）。**  
> 詳細仕様は [DESIGN.md](DESIGN.md)（全体）、[RENDERING.md](RENDERING.md)（描画）、[ENGINE.md](ENGINE.md)（基盤）、[AUTHORING.md](AUTHORING.md)（将来構想）、実装順は [ROADMAP.md](ROADMAP.md) を参照してください。

Kestrel は Zig 製の 3D ゲームエンジンです。GTX 10 世代から RTX 40/50 世代までを対象とし、**ネイティブ解像度での素の性能**を基準に RTX 4070 級 WQHD 120fps を挑戦目標に置いています。保守は AI が担う前提のため、コードの美しさよりも「AI が機械的に正しさと速さを検証できる基盤」を最優先します。

---

## 1. 確定した前提と方針

| 項目 | 方針 | 状態 |
|---|---|---|
| **言語** | Zig `0.18.0-dev` を `.zig-version`（`0.18.0-dev.1327+c851a1daa`）に固定。C23 はサードパーティ連携と退路に限定 | 確定 |
| **対応 GPU** | GTX 10（動作保証・機能凍結）、GTX 16、RTX 20 以降、RDNA2 以降、Arc | 確定 |
| **解像度方針** | ネイティブ描画を基準に性能を詰める。TAA+CAS / DLAA / FSR / DLSS / XeSS・フレーム生成は任意オプションとして対応 | 確定 |
| **最適化の原則** | 不要な仕事そのものを削る（キャッシュ、カリング、更新頻度分離、解像度非依存化） | 確定 |
| **体制** | 個人開発・AI 全保守（ヘッドレス・ゴールデン画像・Vulkan 検証層・ゼロ確保検査を常設） | 確定 |
| **性能目標** | RTX 4070 級: WQHD 120fps（挑戦）、GTX 1060 級: 1080p 60fps | 仮置き |
| **UI 方針（HIG）** | Apple HIG の精神（直接操作・やり直せる安心）を採り、プロの深さと初心者へのやさしさを両立 | 確定 |

### Zig 運用ルール
- コンパイラは `.zig-version` でコミット単位まで固定し、アップグレードは区切りごとに意図的に行う（`0.16.0` → `0.18.0-dev` 移行済み）。
- `std` 依存はデータ構造・数学程度に絞り、スレッド・I/O・ファイル・Win32 API は `src/platform/` に隔離する。
- ホットパスは `extern struct` / `bitpack struct` 中心の C ライクな書き方を保ち、C23 + clang への退路を維持する。
- API 確認は推測せず、固定版の `std` ソース（`zig env` の `std_dir`）を直接参照する。

---

## 2. 現在の実装状況と実機計測（2026-11-29 / `main`）

M0〜M2c（基盤・RHI・レンダーグラフ）、R0 以降のモダン PBR 描画パイプライン、および T17〜T22 のゲームエンジン基盤が `main` に統合され、実機 GPU で検証されています。

### 稼働中の主要サブシステム
- **RHI / レンダーグラフ（M1a〜M2c / C4・C5 / HW RT）**: Vulkan bindless、HW レイトレーシング（`src/rhi/rt.zig`: BLAS/TLAS 構築 + `VK_KHR_ray_query`）、64 パス / 64 リソース対応レンダーグラフ、自動バリア、VRAM エイリアシング（`-42%〜-50%`）、履歴リソース、専用非同期コンピュートキュー、キュー別 GPU タイムスタンプ、偏執モード検証。
- **現行ハイブリッド PBR 描画パイプライン**:
  - **ハイブリッド反射・Hi-Z**: Hi-Z 深度ピラミッド（`hiz.zig`）＋ HDR ミップチェーン（`hdr_mip.slang`）＋ ハイブリッド鏡面反射（`ssr.zig` / `rt_common.slang`：Hi-Z SSR ＋ 選択的 RTX 反射 ＋ ボクセルフォールバック。`--rt-mode auto|rtx|gtx` で切替）。
  - **光源・影・大気**: CSM ＋ 太陽接触影 ＋ ボリューメトリックサンシャフト ＋ 物理ベース大気。加えて、エミッシブ幾何から最大 128 灯を抽出する `16×4×16` 128bit ビットマスクグリッド（`emissive.zig`：境界シームなし・16 KB L1 常駐）＋ ソフト局所シャドウ。
  - **AO / GI**: GTAO ＋ ワールド空間ベントノーマル ＋ 3×3 Plane-to-Plane エッジ保持デノイザ。ワールド空間 3D ボクセル GI（`128×64×128` mip0 + `64×32×64` mip1、水密重心ボクセル化、境界ゼロ保護付きブランチレス trilinear 6-cone VCT）。
  - **マテリアル・ポスト**: Fdez-Agüera（2019）Multi-Scattering PBR ＋ Burley 拡散 ＋ 16× AF ＋ 物理太陽コースティクス（TLAS mask `0x04`）＋スムーズ法線ガラス屈折＆全反射（TIR）＋ 布地 SSS/Sheen ＋ 石床マイクロラフネス ＋ 暖色太陽光／寒色 GI 対比。5-mip Karis ブルーム、AgX / AgX Punchy / Tony McMapface / ACES、統一テンポラル AA / アップスケール（TAA+CAS・DLAA・FSR・DLSS・XeSS）。
- **エンジン・アセット基盤（T17〜T22 / ECS ランタイム）**: glTF 2.0 / FBX（ufbx・ORCA Bistro 内外装自動合成 & 重複メッシュ除去）、PNG / JPEG / DDS（BC1〜BC5・RGBA8・BGRA8）、BC7/BC5 圧縮 & KTX2 キャッシュ（上流 XXH3 互換）、スパースアーキタイプ ECS（`world.add`/`world.remove` ＋ SoA `world.query`）と `MeshRenderer` → Vulkan PBR `placements` 毎フレーム GPU 同期、Edit ↔ Play スナップショット復元、`.kestrel` シーン保存／読込、Undo/Redo、GUID アセットレジストリ、C-ABI v2 ホットリロード `kestrel_game.dll`、CPU ワイド BVH / BLAS / TLAS（T17）、Tracy（T18）、XInput & 決定論リプレイ（T19）、Jolt Physics（T20）、Recast/Detour（T21）、クッカー / pak / `kestrel build` 基盤（T22）。
- **エディタ UI（`src/ui/`）**: Clay v0.14 宣言的 Flexbox レイアウト（静的アリーナ・フレーム中確保 0）＋自作 Vulkan 2D SDF レンダーパス（`ui_sdf` / `ui_blur` / `ui_vector`）、IBM Plex Sans JP TrueType フォントアトラス、40 種 Lucide SVG アイコン（NanoSVG + earcut）、高密度 2 ペインアセットブラウザ（カタログツリー＋サムネイルグリッド）。

### 実機ベンチマーク抜粋（確保 0・同期パイプライン生成 0・検証エラー 0）

| GPU / シーン | 条件 | GPU p50 | 備考 |
|---|---|---:|---|
| **RTX 2080** — New Sponza（4 視点） | 1080p Native（`c321561` GI/Forward 最適化後） | **13.33 ms** | 最適化前 `15.65 ms` から短縮 |
| **RTX 2080** — New Sponza（4 視点） | 1440p Native（`c321561` GI/Forward 最適化後） | **14.77 ms** | 最適化前 `18.74 ms` から短縮 |
| **RTX 2080** — New Sponza 中庭（C5 検証） | 1080p Native | **6.43 ms** | async × aliasing × paranoid 全 8 条件エラー 0 |
| **RTX 5000 Ada** — Sponza + Curtains（5.74M tris） | 1440p Native（DLAA / TAA+CAS） | **6.86 ms**（145.8 FPS） | 4K テクスチャ・16× AF・エイリアシング `-42.1%` |
| **RTX 5000 Ada** — Sponza + Curtains（5.74M tris） | 1440p FSR / XeSS Quality | **4.46 ms**（224.5 FPS） | エイリアシング `-50.2%` |
| **RTX 5000 Ada** — Sponza + Ivy（10.81M tris） | 1440p FSR Quality / DLAA Native | **6.31 / 7.66 ms** | 158.5 / 130.6 FPS |

---

## 3. レイヤー構成とソースマップ

```mermaid
flowchart TB
    game["game（kestrel_game.dll。C-ABI v2 ホットリロード）"]
    ui["ui（src/ui: Clay v0.14 + Vulkan 2D SDF + NanoSVG）"]
    engine["engine（src/engine: ECS・シーン・入力・Jolt・Recast）"]
    renderer["renderer（src/renderer + shaders: PBR・GTAO・GI・ポスト）"]
    rendergraph["rendergraph（src/rendergraph: 自動バリア・エイリアシング・非同期）"]
    rhi["rhi（src/rhi: Vulkan 薄い層・bindless・TLSF・パイプライン）"]
    core["core（src/core: アリーナ・ハンドル・数学・ジョブ・計測）"]
    platform["platform（src/platform: Win32・スレッド・I/O・C ライブラリ連携）"]
    asset["asset / bvh（src/asset, src/bvh: glTF・FBX・KTX2・クッカー・ワイド BVH）"]
    game --> engine --> renderer --> rendergraph --> rhi --> core --> platform
    ui --> engine
    ui --> renderer
    asset -.-> core
```

依存は下向きのみで、逆向き参照は `build.zig` でビルドエラーにします。シミュレーション（ECS）と描画（レンダワールド）を分離し、フレーム中のヒープ確保はゼロを強制します。

---

## 4. 描画設計: 現行パイプライン vs 将来アーキテクチャ（M3〜M6）

現行 `main` はフォワード PBR + 3D ボクセル GI で実機検証を回しつつ、M3〜M6 で以下の「負荷を画素数から切り離す」次世代構成へ移行する設計です（詳細: [RENDERING.md](RENDERING.md)）。

| 領域 | 現行 `main`（稼働中） | 将来アーキテクチャ（M3〜M6 計画） |
|---|---|---|
| **ジオメトリ** | フォワード描画 + 深度プリパス | クラスタ階層 LOD + 2 パス Hi-Z カリング + ビジビリティバッファ（T1+ メッシュシェーダ / 微小三角形 SW ラスタ） |
| **影** | カスケードシャドウマップ（CSM）+ 接触影 | キャッシュ式仮想シャドウマップ（VSM、ダーティページのみ更新） |
| **GI / AO / 鏡面** | GTAO + ベントノーマル + 3D ボクセル GI + Hi-Z SSR / 選択的 RTX 反射 + エミッシブ 128 灯グリッド | サーフェスキャッシュ + ワールド空間プローブ GI + スクリーンスペース接触 GI + 統合鏡面 |
| **追跡バックエンド** | CPU ワイド BVH（T17）+ Vulkan HW BLAS/TLAS & `ray_query`（`--rt-mode auto\|rtx\|gtx`）稼働中 | T0/T1: 自前 GPU SW BVH、T2: HW ray query による GI 統一バックエンド |
| **AA / アップスケール** | TAA+CAS / DLAA / FSR / DLSS / XeSS | ビジビリティバッファ カバレッジ AA + 任意オプションのアップスケール |

### 将来構成（M3〜M6）のパス別 GPU 目標予算（ms / RTX 4070 級 WQHD）

| パス | 60fps 版 | 120fps 版 |
|---|---:|---:|
| BVH 更新 | 0.8 | 0.4 |
| ジオメトリ | 2.0 | 1.4 |
| マテリアル | 1.8 | 1.2 |
| 影 | 1.2 | 0.8 |
| GI | 3.0 | 1.5 |
| 鏡面 | 2.0 | 0.9 |
| ボリューム・半透明 | 1.5 | 0.7 |
| ポスト・AA | 1.2 | 0.6 |
| **合計** | **13.5** | **7.5** |

---

## 5. ロードマップ要約と次の一手

実装順の正本は [ROADMAP.md](ROADMAP.md) です。

```mermaid
flowchart LR
    Done["M0〜M2c・R0・M1.5 ✅<br/>基盤・RHI・グラフ・モダン PBR<br/>T17〜T22 基盤"] --> M3["M3a/b（次）<br/>クラスタ LOD・GPU カリング<br/>ビジビリティバッファ"]
    M3 --> M4["M4a/b<br/>GPU BVH・ray query<br/>リファレンスパストレーサ"]
    M4 --> M5["M5a〜c<br/>VSM・サーフェスキャッシュ GI<br/>鏡面・ボリュメトリクス"]
    M5 --> M6["M6<br/>予算コントローラ<br/>R120 実測判定"]
    M6 --> V["V1〜V3<br/>ゲーム DLL・音声・UI<br/>エディタ・kestrel build 完成"]
    V -.-> A["オーサリング A0〜A9<br/>シェーダグラフ・流体 FX・HIG UI"]
```

### 次の優先ステップ
1. **M3a（`T14b`）**: メッシュレット・2 パス Hi-Z GPU カリング・ビジビリティバッファの GPU 経路実装。
2. **M4b**: リファレンスパストレーサと自動画像差分評価基盤の構築。
3. **M5a**: キャッシュ式仮想シャドウマップ（VSM）への移行。
4. **V1 接続**: 先行実装済みの ECS・入力・クッカー基盤をゲーム DLL（C ABI）と `samples/sandbox` に接続。

---

## 6. リスクと未確認事項

| リスク | 対策 |
|---|---|
| Zig 開発版の破壊的変更・不具合 | `.zig-version` で版固定、`std` 依存を局所化、Debug/Safe/Fast の回帰比較、DLL ホットリロード |
| GTX 1060 級（T0）での SW 追跡負荷 | レイ数・更新頻度・プローブ密度を予算で動的制御（解像度は維持）、検証済みドライバ固定 |
| WQHD 120fps の実測未達 | 60fps 高品質を標準とし、120fps は縮退プリセット＋任意アップスケールで達成 |
| バリア・非同期同期バグ | Vulkan 同期検証・GPU-AV・偏執モード・モック RHI ハザード検査を常時実行 |

**残っている主な実機未確認事項**:
- GTX 1060（Pascal / T0）実機でのフレーム時間と Vulkan 1.3 機能挙動
- 非同期コンピュート（C5）の AMD / Intel GPU での重なり特性
