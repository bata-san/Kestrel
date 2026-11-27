# Kestrel — 対象 GPU ごとの Vulkan 機能対応状況(特に GTX 10 / Pascal)

調査日: 2026-11-27 / 依頼: G2 / 関連設計: `docs/RENDERING.md` §0.1・§2・§4.1・§10、`docs/ENGINE.md` §2.3・§2.7・§3.6・§12、`docs/DESIGN.md` §10 の 8

## 結論(設計への影響)

- **ティア判定(`docs/RENDERING.md` §2)の前提は崩れない**: `vulkan.gpuinfo.org` の Windows 実機レポートで、GTX 1060 は `mesh_shader` / `ray_query` 非対応(**T0**)、GTX 1660 は `mesh_shader` 対応・`ray_query` 非対応(**T1**)、RTX 2060 / RTX 4070 / RX 6600 / Arc A750 は両方対応(**T2**)と完全に一致した。
- **Pascal(GTX 1060)は最終 R580 ブランチ上で Vulkan 1.4.312 かつ基準機能すべて対応**: `descriptor_indexing`(上限 1M)、`synchronization2`、`dynamicRendering`、`timelineSemaphore`、`bufferDeviceAddress`、`shaderBufferInt64Atomics` すべて対応済み(`docs/RENDERING.md` §0.1・`docs/ENGINE.md` §12 の未確認事項が解消)。ただし R580 で通常更新終了・590 系で非推奨化のため、**Vulkan 1.3 相当で機能凍結する方針自体は引き続き妥当**。
- **`VK_EXT_shader_image_atomic_int64` は Intel Arc A750 で非対応**: GTX 1060〜RX 6600 は対応だが Arc A750 の Windows レポート(`id=53443`)では非対応。微小三角形 SW ラスタで**バッファ版 64bit アトミック(`shaderBufferInt64Atomics`、全 6 GPU 対応)を採用した `docs/RENDERING.md` §4.1 の判断が裏付けられた**。
- **`VK_EXT_descriptor_heap` は Windows ではまだ NVIDIA Turing 以降(GTX 1660 / RTX 2060 / RTX 4070)のみ確認**: GTX 1060・RX 6600(Windows)・Arc A750(Windows)では未露出(AMD 26.6.1 で RDNA3/4 向け追加、Linux Mesa RADV/ANV 26.2 では対応済み)。**`DescriptorSets` を基準にし `DescriptorHeap` を計測後の任意バックエンドとする `docs/ENGINE.md` §2.3 の設計が必須**。
- **専用コンピュートキューファミリーは全 6 GPU に存在**: ただし Arc A750 の専用コンピュートキューは `TRANSFER_BIT` なし(コンピュート専用)、また GTX 1060(Pascal)で非同期コンピュートの実効利得が出るかは M1.5/M2c での実機計測が必要。

---

## 1. 参照した Windows 実機レポート一覧(`vulkan.gpuinfo.org`)

確認日: 2026-11-27。各 GPU の最新 Windows レポートを一次データベース([Vulkan Hardware Database](https://vulkan.gpuinfo.org/))から取得。

| GPU | アーキテクチャ | レポート ID (URL) | ドライバ版 | Vulkan API |
|---|---|---|---|---|
| **GTX 1060 6GB** | Pascal | [#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249) | `582.78.0.0` (R580 最終系) | `1.4.312` |
| **GTX 1660** | Turing (TU116) | [#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347) | `616.92.0.0` | `1.4.351` |
| **RTX 2060** | Turing | [#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677) | `621.1.0.0` | `1.4.357` |
| **RTX 4070** | Ada Lovelace | [#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674) | `617.42.0.0` | `1.4.351` |
| **RX 6600** | RDNA2 | [#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151) | `2.0.353` | `1.4.315` |
| **Arc A750** | Alchemist (Xe-HPG) | [#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443) | `101.9175` | `1.4.359` |

---

## 2. 機能 × GPU 対応表(Windows)

各セルのリンクは根拠レポート(確認日: 2026-11-27)。

| 機能 / プロパティ | GTX 1060 (Pascal) | GTX 1660 (Turing) | RTX 2060 (Turing) | RTX 4070 (Ada) | RX 6600 (RDNA2) | Arc A750 (Alchemist) |
|---|---|---|---|---|---|---|
| **Vulkan コア版** | **1.4** (`1.4.312`) ([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249)) | **1.4** (`1.4.351`) ([#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | **1.4** (`1.4.357`) ([#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | **1.4** (`1.4.351`) ([#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | **1.4** (`1.4.315`) ([#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151)) | **1.4** (`1.4.359`) ([#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443)) |
| **`descriptorIndexing`** | 対応 ([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249)) | 対応 ([#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | 対応 ([#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | 対応 ([#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | 対応 ([#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151)) | 対応 ([#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443)) |
| **`maxPerStageDescriptorUpdateAfterBind*`** <br> *(SampledImg / SSBO / StorageImg / Samplers)* | 各 **1,048,576** ([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249)) | 各 **1,048,576** ([#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | 各 **1,048,576** ([#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | 各 **1,048,576** ([#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | 各 **4,294,967,295** ([#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151)) | 各 **33,554,432** ([#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443)) |
| **`synchronization2`** | 対応 ([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249)) | 対応 ([#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | 対応 ([#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | 対応 ([#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | 対応 ([#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151)) | 対応 ([#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443)) |
| **`dynamicRendering`** | 対応 ([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249)) | 対応 ([#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | 対応 ([#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | 対応 ([#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | 対応 ([#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151)) | 対応 ([#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443)) |
| **`timelineSemaphore`** | 対応 ([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249)) | 対応 ([#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | 対応 ([#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | 対応 ([#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | 対応 ([#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151)) | 対応 ([#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443)) |
| **`bufferDeviceAddress`** | 対応 ([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249)) | 対応 ([#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | 対応 ([#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | 対応 ([#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | 対応 ([#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151)) | 対応 ([#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443)) |
| **`shaderBufferInt64Atomics`** | 対応 ([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249)) | 対応 ([#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | 対応 ([#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | 対応 ([#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | 対応 ([#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151)) | 対応 ([#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443)) |
| **`VK_EXT_shader_image_atomic_int64`** (`shaderImageInt64Atomics`) | 対応 ([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249)) | 対応 ([#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | 対応 ([#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | 対応 ([#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | 対応 ([#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151)) | **非対応** ([#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443)) |
| **`VK_EXT_mesh_shader`** | **非対応** ([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249)) | 対応 ([#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | 対応 ([#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | 対応 ([#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | 対応 ([#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151)) | 対応 ([#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443)) |
| **`VK_KHR_ray_query`** | **非対応** ([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249)) | **非対応** ([#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | 対応 ([#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | 対応 ([#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | 対応 ([#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151)) | 対応 ([#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443)) |
| **`VK_EXT_descriptor_heap`** (Windows) | **非対応** (0 件) | **対応** (616.92+, [#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | **対応** (621.1+, [#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | **対応** (617.42+, [#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | **非対応** (Windows 0 件 ※下記参照) | **非対応** (Windows 0 件 ※下記参照) |
| **専用コンピュートキュー** (`COMPUTE` 有・`GRAPHICS` 無) | 対応 (QF 2: 8 本, C+T) ([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249)) | 対応 (QF 2: 8 本, C+T) ([#53347](https://vulkan.gpuinfo.org/displayreport.php?id=53347)) | 対応 (QF 2: 8 本, C+T) ([#53677](https://vulkan.gpuinfo.org/displayreport.php?id=53677)) | 対応 (QF 2: 8 本, C+T) ([#53674](https://vulkan.gpuinfo.org/displayreport.php?id=53674)) | 対応 (QF 1: 4 本, C+T) ([#44151](https://vulkan.gpuinfo.org/displayreport.php?id=44151)) | 対応 (QF 1: 4 本, **C のみ/T なし**) ([#53443](https://vulkan.gpuinfo.org/displayreport.php?id=53443)) |

---

## 3. Pascal サポート終了と `VK_EXT_descriptor_heap` のドライバ状況

### 3.1 Pascal (GTX 10) ドライバのサポート終了
- **最終通常ブランチ**: NVIDIA **Release 580 (R580) ブランチ**が Maxwell / Pascal / Volta をサポートする最終通常ドライバブランチであり、590 系で非推奨・打ち切りとなった(二次情報: [TechPowerUp (2025-07-01)](https://www.techpowerup.com/338497/nvidias-v580-driver-branch-ends-support-for-maxwell-pascal-and-volta-gpus)、[TechPowerUp (2025-12-04)](https://www.techpowerup.com/343612/nvidia-deprecates-geforce-gtx-900-series-maxwell-and-gtx-10-series-pascal-with-590-driver)、確認日: 2026-11-27)。
- **実機レポートの裏付け**: `vulkan.gpuinfo.org` の GTX 1060 6GB 最新 Windows レポートも `582.78.0.0`([#53249](https://vulkan.gpuinfo.org/displayreport.php?id=53249))で止まっており、590 以降へ移行した Turing 以降(`616`〜`621` 系)とは完全に分岐している。
- ※補足: NVIDIA 公式サポート FAQ (`nvidia.custhelp.com`) の直接 URL は本環境の検索で取得できなかったため(`未確認`)、正式なセキュリティ更新終了月日の一次確認は NVIDIA 公式サポートページ上で直接参照すること。

### 3.2 `VK_EXT_descriptor_heap` のベンダー別対応状況(2026-11 時点)
- **NVIDIA**: Vulkan Developer Beta `582.30`(Windows, 2026-01-23)で初導入、以降 `596.46` / `597.33` で改善([NVIDIA Vulkan Driver Support](https://developer.nvidia.com/vulkan-driver)、確認日: 2026-11-27)。`vulkan.gpuinfo.org` では Windows の `616`〜`621` 系で **GTX 1660 / RTX 2060 / RTX 4070 すべて露出確認済み**。Pascal(GTX 1060)は 0 件。
- **AMD**: Windows では Adrenalin `25.30.17.02`(2026-01-23 特別版)および **`26.6.1`(2026-06-02)** で `VK_EXT_descriptor_heap` 対応を発表([AMD Vulkan Driver Support](https://www.amd.com/en/resources/support-articles/release-notes/RN-RAD-WIN-VULKAN.html)、確認日: 2026-11-27)。ただし `vulkan.gpuinfo.org` の Windows **RX 6600 (RDNA2)** レポートでは依然 **0 件**(RDNA2 Windows ドライバで未露出。外部検証記録でも RDNA2 Windows 欠落を確認: 二次情報 [NoGraphicsAPI README](https://github.com/sebbbi/NoGraphicsAPI))。さらに 2026-11 時点で DXVK 3.2 が AMD Windows ドライバの互換性問題により同拡張を無効化した報道もあり(二次情報: [VideoCardz (2026-11-27)](https://videocardz.com/newz/dxvk-3-2-brings-smoother-frame-pacing-to-linux-gaming))、Windows での本番採用は慎重な計測が必要。Linux(Mesa RADV 26.2)では既定有効(二次情報: [Phoronix](https://www.phoronix.com/news/RADV-Descriptor-Heap-Default))。
- **Intel**: Linux(Mesa ANV 26.2)では既定有効(二次情報: [Phoronix](https://www.phoronix.com/news/Intel-ANV-Descriptor-Heaps-On))だが、**Windows の Arc A750 レポート(`101.9175`)では未露出(0 件)**。

---

## 4. `RENDERING.md` ティア判定(T0 / T1 / T2)への影響評価

| 確認観点 | 結果 | 設計への影響 |
|---|---|---|
| **T0 (GTX 1060)** | `mesh_shader` 非対応・`ray_query` 非対応・Vulkan 1.4・bindless 1M・`shaderBufferInt64Atomics` 対応 | **前提は崩れない**。Vulkan 1.3 相当凍結で全必須機能が動作。 |
| **T1 (GTX 1660)** | `mesh_shader` 対応・`ray_query` 非対応 | **前提は崩れない**。T1 定義通り。 |
| **T2 (RTX 2060 / 4070 / RX 6600 / Arc A750)** | 全 4 機種で `mesh_shader`・`ray_query` 両対応 | **前提は崩れない**。 |
| **Arc A750 の注意点** | `VK_EXT_shader_image_atomic_int64` 非対応、専用コンピュートキューに `TRANSFER_BIT` なし | SW ラスタはバッファ 64bit アトミック固定を維持。RHI のキュー選定で「コンピュートキューに `TRANSFER_BIT` がある前提」を置かないこと。 |
| **`VK_EXT_descriptor_heap`** | Windows では NVIDIA Turing+ のみ露出、RX 6600/Arc A750(Win)/GTX 1060 は非対応 | `DescriptorSets` 基準 + 任意差し替え(`ENGINE.md` §2.3)を厳守。 |

---

## 未確認事項

- **NVIDIA 公式サポート FAQ (`nvidia.custhelp.com`) 上の Pascal セキュリティ更新終了日の一次確認**: 二次報道(TechPowerUp 等)で R580 最終ブランチ・2025 年 10 月通常終了は確認したが、NVIDIA 公式 FAQ ページの直接 URL は本環境から取得できなかった。公式サポートサイトで直接確認すること。
- **RX 6600 の最新 Adrenalin 26.6.1+ 実機での `VK_EXT_descriptor_heap` 有無**: `vulkan.gpuinfo.org` 上の RX 6600 最新レポートはドライバ `2.0.353`(`#44151`)であり、26.6.1 以降の RDNA2 Windows 実機レポートが登録されていない。RDNA2 実機または今後のデータベース更新で確認が必要。

---

## 設計文書への修正提案(本 PR では設計文書は未変更)

1. **`docs/RENDERING.md` §0.1・§10 / `docs/ENGINE.md` §12**: GTX 1060(R580 最終系)で `Vulkan 1.4`・`descriptor_indexing`(上限 1M)・`synchronization2`・`dynamicRendering`・`shaderBufferInt64Atomics` がすべて対応済みであることを「確認済み」へ更新する(機能凍結方針は維持)。
2. **`docs/RENDERING.md` §4.1**: Intel Arc A750 が `VK_EXT_shader_image_atomic_int64` 非対応である実機根拠を追記し、バッファ 64bit アトミック採用の理由を強化する。
3. **`docs/ENGINE.md` §2.2・§2.3**: (a) 専用コンピュートキュー選択時に `TRANSFER_BIT` を必須にしない(Arc A750 対応)、(b) `VK_EXT_descriptor_heap` は Windows で RX 6600 / Arc A750 未露出かつ AMD Windows 版で互換性課題の報告があるため M8 以降も慎重にオプトイン評価する旨を補足する。
