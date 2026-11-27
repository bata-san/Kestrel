# Kestrel — Dear ImGui の現状と UE Niagara Fluids の仕様調査

調査日: 2026-11-27 / 依頼: G4 / 関連設計: `docs/AUTHORING.md` §3.1・§3.5・§4.1・§4.3・§4.4・§8

## 結論(設計への影響)

- **Dear ImGui は最新 `v1.93.1`(2026-11-26)でもアクセシビリティ・BiDi・シェーピング本体未対応**: `ocornut/imgui` の関連 Issue(`#8022`, `#5833`, `#4122`)は依然 open のまま。一方 **`AccessKit/accesskit-c` (`v0.23.2`, `BSD-3-Clause`)** が C バインディングと Windows UI Automation アダプタ(Win32 直接利用サンプル含む)を活発に保守しており、`docs/AUTHORING.md` §3.5 の「ウィジェット層でシャドウツリーを構築して AccessKit へ渡す」方針はそのまま採用可能。
- **ImGui 1.92+ の動的フォントにより日本語フォント読み込みが大幅簡素化**: `ImGuiBackendFlags_HasTextures` を実装すれば `GetGlyphRangesJapanese()` 等の事前範囲指定は不要・廃止済みで、オンデマンドのアトラス拡張と `style.FontScaleDpi` による動的 HiDPI スケールが使える(`docs/AUTHORING.md` §3.1・§3.4 に合致)。ただし Windows IME の未確定文字列表示・Backspace 挙動の課題(`#5878`, `#3482`)とマルチモニタ異種 DPI の API は依然ベータ扱いのため M9 での実機検証が必須。
- **UE 5.9 の Niagara Fluids は 5 種(2D/3D Gas、2D/3D FLIP、Shallow Water)で Beta 扱い**: 公式ドキュメント自体が「2D はゲーム/リアルタイム向け、3D はヒーローエフェクト・シネマティクス向け、高負荷なため通常は Flipbook Baker でベイク再生を推奨」と明記している。
- **「UE 級以上」(`docs/AUTHORING.md` §4.1)の現実的な定義**: 機能網羅(疎グリッド 3D 気体・浅水・粒子/局所 FLIP・モジュール式 FX グラフ・ベイク再生)で UE に並んだうえで、**疎グリッド + 予算コントローラ連携による 60/120fps 予算内での安定動作**を差別化軸に据える現行設計は妥当。

---

## 1. Dear ImGui の現状(`v1.93.1` / `docking` ブランチ)

確認日: 2026-11-27。最新リリースは **[v1.93.1](https://github.com/ocornut/imgui/releases/tag/v1.93.1)**(2026-11-26 公開)、`docking` ブランチ最新コミットは [`144727fad6de`](https://github.com/ocornut/imgui/tree/docking)(2026-11-26、master に追従継続中)。

| 観点 | 現行状況(2026-11 時点) | Kestrel への影響と対策 | 出典(確認日: 2026-11-27) |
|---|---|---|---|
| **アクセシビリティ(スクリーンリーダー等)** | **本体は未実装**。機能要望 Issue([#8022](https://github.com/ocornut/imgui/issues/8022), [#5833](https://github.com/ocornut/imgui/issues/5833), [#4122](https://github.com/ocornut/imgui/issues/4122))はすべて open。外部の参考実装として Microsoft の [Xbox GDK Samples](https://github.com/microsoft/Xbox-GDK-Samples) が挙がっている程度 | `AUTHORING.md` §3.5 通り、**Kestrel のウィジェット層で毎フレーム a11y シャドウツリーを構築し、[`AccessKit/accesskit-c`](https://github.com/AccessKit/accesskit-c) (`v0.23.2`, `BSD-3-Clause`)経由で Windows UI Automation へ渡す**設計が現実的。AccessKit は Rust 製コア + `cbindgen` 生成 C ヘッダ + Win32 直接利用サンプルを提供([AccessKit README](https://github.com/AccessKit/accesskit)) | [imgui #8022](https://github.com/ocornut/imgui/issues/8022), [accesskit-c v0.23.2](https://github.com/AccessKit/accesskit-c/releases/tag/0.23.2), [AccessKit/accesskit](https://github.com/AccessKit/accesskit) |
| **日本語・動的フォント** | **v1.92(2025-06)以降で動的フォントシステム導入**。バックエンドが `ImGuiBackendFlags_HasTextures` に対応すれば、**`GetGlyphRangesJapanese()` 等の事前範囲指定は不要・非推奨**。`AddFontFromFileTTF("NotoSansCJKjp-Medium.otf")` のみで必要グリフをオンデマンド生成・アトラス自動拡張 | 自前 Vulkan バックエンドで `ImGuiBackendFlags_HasTextures` を必ず実装する(A0 マイルストーン要件そのまま) | [docs/FONTS.md](https://github.com/ocornut/imgui/blob/master/docs/FONTS.md) |
| **双方向テキスト(BiDi)・複合文字シェーピング** | 本体標準テキスト描画は単純な左→右グリフ配置のままで、RTL/BiDi や複雑なシェーピング(アラビア語・デーヴァナーガリー等)は未対応(FreeType ラスタライズは任意併用可だがレイアウト段階の HarfBuzz/BiDi は本体外) | 初期ターゲットの日本語・英語 UI では致命傷にならないが、多言語(RTL)対応時は HarfBuzz 等の外部シェーパ導入が必要 | [docs/FONTS.md](https://github.com/ocornut/imgui/blob/master/docs/FONTS.md) |
| **日本語 IME 入力** | Win32 バックエンドで IME 位置通知等の基本連携はあるが、**未確定文字列(Marked Text / Composition)のインライン表示([#5878](https://github.com/ocornut/imgui/issues/5878))や Windows 既定 IME での Backspace 処理([#3482](https://github.com/ocornut/imgui/issues/3482))が未解決(open)** | 日本語を一級市民にする要件(`AUTHORING.md` §3.2・§3.4)に対し、Win32 自前バックエンド側で `WM_IME_COMPOSITION` 等の実機検証・回避策が M9/A8 で必須 | [imgui #5878](https://github.com/ocornut/imgui/issues/5878), [imgui #3482](https://github.com/ocornut/imgui/issues/3482) |
| **高 DPI (HiDPI)** | v1.92 以降、`style.FontScaleDpi = your_content_scale;` で全フォントを動的スケール可能。ただし `docs/FONTS.md` に **マルチモニタ異種 DPI 環境向け API はまだ beta(将来変更の可能性あり)** と明記 | 単一モニタ DPI は素直に対応可能。マルチモニタ異種 DPI + マルチビューポートは A0/A8 で実機検証する | [docs/FONTS.md](https://github.com/ocornut/imgui/blob/master/docs/FONTS.md) |
| **マルチビューポート / ドッキング** | `docking` ブランチで継続提供(`master` の v1.93.1 と同期維持)。ウィンドウごとにネイティブウィンドウ + スワップチェーンを要求 | `AUTHORING.md` §6 の「レンダーグラフが複数スワップチェーンを扱える」仕込みをそのまま維持 | [ocornut/imgui (`docking`)](https://github.com/ocornut/imgui/tree/docking) |

---

## 2. Unreal Engine 最新版(UE 5.9)の Niagara Fluids の現状

出典はすべて Epic Games 公式ドキュメント(UE 5.9 時点、確認日: 2026-11-27):
- [Fluid Simulation in Unreal Engine - Overview](https://dev.epicgames.com/documentation/unreal-engine/fluid-simulation-in-unreal-engine---overview)
- [Niagara Fluids in Unreal Engine](https://dev.epicgames.com/documentation/unreal-engine/niagara-fluids-in-unreal-engine)
- [Niagara Fluids Reference in Unreal Engine](https://dev.epicgames.com/documentation/unreal-engine/niagara-fluids-reference-in-unreal-engine)

### 2.1 ステータスと基盤構造
- **提供ステータス**: UE 5.9 時点でも **Beta feature**(公式ドキュメント冒頭に「use caution when shipping with it」と明記)。
- **GPU ベース基盤**: 既存の Niagara エディタ上で、`Grid 2D Collection` / `Grid 3D Collection`(データインターフェース)、`Simulation Stages`(反復回数 `Num Iterations` を指定して圧力解法等を反復)、再利用可能モジュール(上級者は HLSL でアルゴリズム自体を差し替え可能)を組み合わせて構成。
- **衝突オブジェクト**: スタティックメッシュ、Geometry Collections、深度マップを境界条件(マスク＋移動速度による変位)として利用可能。

### 2.2 対応している 5 種類のシミュレータ

| 種類 | 手法・表現 | 描画方式 | 公式ドキュメント上の推奨用途 |
|---|---|---|---|
| **2D Gas** | 2D グリッド(密度・温度・速度)。3D 物体との相互作用やカメラ向き配置も可能 | カメラ向きまたはワールド配置プレーン | **ゲーム・リアルタイム用途向け**(高速) |
| **3D Gas** | 3D グリッド(オイラー法・圧力解法・浮力) | レイマーチング + グリッドへベイクしたセルフシャドウ | **ヒーローエフェクト・シネマティクス向け**(メモリ・GPU コスト高) |
| **2D FLIP** | 3D 粒子をサンプリングし、カメラ整列 2D 領域で圧力解法 + FLIP 更新 | 3D パーティクル描画 | 飛沫(スプラッシュ)向け(水たまり・池には不向き) |
| **Shallow Water (浅水)** | 2D 高さフィールドの浅水方程式(UE 5.6 以降では Water Body River と連携する Shallow Water River アクターも強化。二次情報: [Epic Learning Tutorial](https://dev.epicgames.com/community/learning/tutorials/OZMa/new-in-unreal-engine-5-6-turn-your-water-body-river-into-a-game-ready-niagara-2d-fluid-simulation?locale=ja-jp)) | 水面メッシュの変位(Displacement) | 池・川・船の航跡・物体による波紋 |
| **3D FLIP** | 粒子 + 3D グリッドハイブリッド(非圧縮性圧力解法) | 粒子をグリッドへスプラットし、レイマーチングで水面描画 | 海岸の波・川・複雑な物体相互作用(**計算コストが非常に高い**) |

### 2.3 実行時の性能目安とベイク再生
- **具体的な ms 値の公式目安**: 公式ドキュメント上に解像度/GPU 別の具体的なフレーム時間目安は記載されていない(`未確認`。実測または Unreal Engine の Niagara Fluids サンプルシーンを実機プロファイルして確認する必要がある)。
- **公式の運用指針**:
  - 「**2D はゲーム・リアルタイム向け、3D はヒーローエフェクトやシネマティクス向け**」と明確に分離されている。
  - 「流体シミュレーションは高負荷になりやすく、Windows で GPU クラッシュ(TDR 等)を起こしうるため、**Niagara Flipbook Baker でフリップブックテクスチャへベイクしてマテリアルで再生することを推奨**」と明記されている([Niagara Fluids in Unreal Engine](https://dev.epicgames.com/documentation/unreal-engine/niagara-fluids-in-unreal-engine))。

### 2.4 `AUTHORING.md` の「UE 級以上」定義への示唆
UE 5.9 自身が「3D 気体・3D FLIP はヒーロー/シネマティクス向け、通常ゲームは 2D・浅水・ベイク再生」という現実的な線引きをしている。したがって `docs/AUTHORING.md` §4 の以下の方針は過不足なく整合している。

1. **同等以上とする機能範囲**: モジュール式 GPU FX グラフ、疎グリッド 3D 気体(NVIDIA Flow 型の疎ボクセル化で UE の密グリッドより VRAM・計算を削減)、海 FFT + 2D 浅水 + 粒子液体(MPM/SPH) + 局所ナローバンド FLIP、およびエディタ内ベイク再生。
2. **UE に対する差別化軸**: シーン別 FX 予算と予算コントローラ統合により、**60fps / 120fps のフレーム予算内でヒッチや GPU ハングを起こさず自動で縮退・維持できること**。

---

## 未確認事項

- **UE Niagara Fluids の GPU 別実フレーム時間(ms)**: Epic 公式ドキュメントには具体的な ms ベンチマーク数値がないため、UE 5.x のサンプルプロジェクトを RTX 4070 級 / GTX 1060 級で直接プロファイルする必要がある。
- **`AccessKit/accesskit-c` と Zig 0.16.0 (`b.addTranslateC` / 静的リンク)の結合検証**: `accesskit-c` は Rust でビルドされた静的/動的ライブラリ + `cbindgen` C ヘッダを提供するが、Windows でのビルド・リンク手順およびスクリーンリーダー(NVDA / Narrator)との実機連携は A0/A8 で検証が必要。
- **Dear ImGui v1.93.1 の日本語 IME 実機挙動(Win32 自前バックエンド)**: Issue `#5878`・`#3482` の現状から、Windows 11 + MS-IME での未確定文字列表示と Backspace 挙動は A0/A8 段階で実機テストが必要。

---

## 設計文書への修正提案(本 PR では設計文書は未変更)

1. **`docs/AUTHORING.md` §3.1・§3.5・§8**: Dear ImGui の最新状況を `v1.93.1` 基準に更新し、動的フォントで `GetGlyphRangesJapanese()` が不要になった点と、`AccessKit/accesskit-c` (`v0.23.2`, `BSD-3-Clause`)が Windows UI Automation 対応の C バインディングを提供している点を確認済みとして反映する。あわせて日本語 IME の未確定文字列/Backspace 課題(`#5878`, `#3482`)を M9/A8 の検証項目に明記する。
2. **`docs/AUTHORING.md` §4.1・§8**: UE 5.9 の Niagara Fluids が Beta 扱いで 5 種類(2D/3D Gas、2D/3D FLIP、Shallow Water)を持ち、3D はヒーロー/シネマティクス向け・通常ゲームは 2D/浅水/フリップブックベイク推奨であることを反映し、「UE 級以上」の定義を確定させる。
