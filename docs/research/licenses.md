# Kestrel — 取り込み候補・参考実装・UI 資産のライセンス調査

調査日: 2026-11-27 / 依頼: G1 / 関連設計: `docs/DESIGN.md` §1.3、`docs/RENDERING.md` §9・§10、`docs/AUTHORING.md` §3.1・§4.3・§7・§8、`README.md`

## 結論(設計への影響)

- **取り込み候補 10 種はすべて商用ゲーム出荷に支障のないパーミッシブ系**: MIT / BSD-3-Clause / Apache-2.0 / Apache-2.0 WITH LLVM-exception / Public Domain(Unlicense or MIT-0) で統一されており、`docs/DESIGN.md` §1.3 の外部 C ライブラリ取り込み方針に問題なし。出荷時は各ライセンスの著作権表示(および Apache-2.0 の `NOTICE` 等)を同梱する。
- **NVIDIA SHaRC と RTXGI はプロプライエタリ(`NVIDIA RTX SDKs LICENSE`)**: OSS ではないため、`docs/RENDERING.md` の方針通り**コードの直接取り込みは避け、論文・公開アルゴリズムを基にした自前実装**に徹するべき。
- **NVIDIA Flow は 2 リポジトリに分かれている**: 旧 `NVIDIAGameWorks/Flow` は `Nvidia Source Code License (1-Way Commercial)` だが、**`NVIDIA-Omniverse/PhysX` 内の `flow/` は `BSD-3-Clause` で公開済み**(`docs/AUTHORING.md` §4.3・§8 の未確認事項が解消)。
- **SDK 系(FSR / XeSS / DLSS)はソースとバイナリで条件が分かれる**: AMD FidelityFX SDK 2.4.0 はソースが MIT・署名済みバイナリはバイナリ専用規約、Intel XeSS はバイナリ専用(`Intel Simplified Software License`)、NVIDIA Streamline はフレームワーク部が MIT・DLSS/DLSS-G バイナリは別配布(`NVIDIA RTX SDKs LICENSE`)。M7+ で任意オプション導入時にバイナリ再配布条件を個別に遵守する必要がある。
- **UI フォント・アイコンと Apple 資産**: Inter / Noto CJK / IBM Plex(`OFL-1.1`)、Lucide(`ISC`)、Phosphor(`MIT`)、Material Symbols(`Apache-2.0`)はいずれも商用同梱可。一方 **SF Pro は Apple San Francisco Font License Agreement (EA1370) §2A・§2B により非 Apple OS での利用およびソフト同梱が明示的に禁止**されており、SF Symbols も Apple プラットフォーム向けアプリ開発限定のため不採用(`docs/AUTHORING.md` §3.1 の方針を一次情報で確定)。

---

## 1. 取り込み候補ライブラリ

全項目とも確認日: 2026-11-27。

| 名前 | 公式リポジトリ / 配布元 URL | ライセンス名 (SPDX 表記) | 確認したファイル (パス・コミット) | ソース同梱の可否 | 再配布時の義務 | 商用ゲーム出荷で問題になりうる点 | 備考 |
|---|---|---|---|---|---|---|---|
| **Tracy** | https://github.com/wolfpld/tracy | `BSD-3-Clause` | [`LICENSE`](https://github.com/wolfpld/tracy/blob/06d4001e41bc/LICENSE) (`06d4001e41bc`) | 可 | 著作権表示・条項・免責事項の保持、無断での推奨表記禁止 | 特になし(プロファイラ自体は通常開発ビルド向けだが、リリース同梱でも BSD-3 準拠で可) | C API を `src/platform/third_party/` へ隔離予定 |
| **Vulkan Memory Allocator (VMA)** | https://github.com/GPUOpen-LibrariesAndSDKs/VulkanMemoryAllocator | `MIT` | [`LICENSE.txt`](https://github.com/GPUOpen-LibrariesAndSDKs/VulkanMemoryAllocator/blob/0f1a757da579/LICENSE.txt) (`0f1a757da579`) | 可 | 著作権表示と許諾表示の同梱 | なし | ヘッダオンリー C++(C ラッパ経由または C++ コンパイルで取り込み) |
| **volk** | https://github.com/zeux/volk | `MIT` | [`LICENSE.md`](https://github.com/zeux/volk/blob/653b2bfd1142/LICENSE.md) (`653b2bfd1142`) | 可 | 著作権表示と許諾表示の同梱 | なし | Vulkan メタローダ。`vulkan-zig` で自前ディスパッチを組む場合は不要の可能性あり |
| **SPIRV-Reflect** | https://github.com/KhronosGroup/SPIRV-Reflect | `Apache-2.0` | [`LICENSE`](https://github.com/KhronosGroup/SPIRV-Reflect/blob/6002a58dfc83/LICENSE) (`6002a58dfc83`) | 可 | ライセンス全文の同梱、改変時の変更明記、`NOTICE` がある場合は保持 | 特許報復条項あり(一般的な商用ゲーム出荷では通常問題なし) | Slang 側のリフレクションを使う場合は不要になる余地あり |
| **Slang** | https://github.com/shader-slang/slang | `Apache-2.0 WITH LLVM-exception` | [`LICENSE`](https://github.com/shader-slang/slang/blob/77e59ba7c578/LICENSE) (`77e59ba7c578`) | 可 | Apache-2.0 の著作権表示・ライセンス同梱(LLVM 例外により GPLv2 互換性も緩和) | ランタイムコンパイル用に DLL 同梱する場合は、Slang が依存するサードパーティ(SPIRV-Tools 等)の `THIRD-PARTY` 表記も確認が必要 | `AUTHORING.md` §6 でランタイムコンパイル対応を想定 |
| **stb** | https://github.com/nothings/stb | `MIT OR Unlicense` (Public Domain / MIT デュアル) | [`LICENSE`](https://github.com/nothings/stb/blob/6b5799bae8a1/LICENSE) (`6b5799bae8a1`) | 可 | MIT を選ぶ場合は著作権表示・許諾表示。Public Domain(Unlicense)を選ぶ場合は義務なし | なし(日本法等でのパブリックドメイン解釈差を避けるため MIT 選択が無難) | ファイル単位でライセンス注記があるため使用する単一ヘッダ冒頭も確認 |
| **MikkTSpace** | https://github.com/mmikk/MikkTSpace | `Zlib` | `mikktspace.c` / `mikktspace.h` 冒頭の許諾文 (`3e895b49d05e`) | 可 | ソース再配布時は冒頭の通知を保持、改変版はその旨を明記。バイナリ配布での表示は任意 | なし | 2026-11-27 にオーケストレーターが追記(C2 で取り込み、`src/platform/third_party/mikktspace/`) |
| **ufbx** | https://github.com/ufbx/ufbx | `MIT OR Unlicense` (MIT / Public Domain デュアル) | [`LICENSE`](https://github.com/ufbx/ufbx/blob/26a482ae6687/LICENSE) (タグ `v0.23.1`、`26a482ae6687`) | 可 | MIT を選ぶ場合は著作権表示・許諾表示(Copyright (c) 2020 Samuli Raivio)。Unlicense を選ぶ場合は義務なし | なし(stb と同様に MIT 選択が無難) | 2026-11-27 に C3 で追記(FBX ローダ、`src/platform/third_party/ufbx/`) |
| **miniaudio** | https://github.com/mackron/miniaudio | `Unlicense OR MIT-0` (Public Domain / MIT No Attribution デュアル) | [`LICENSE`](https://github.com/mackron/miniaudio/blob/877ea4a7c260/LICENSE) (`877ea4a7c260`) | 可 | `MIT-0` / `Unlicense` いずれも再配布時の帰属表示義務なし | なし | 単一ヘッダ C ライブラリ |
| **Jolt Physics** | https://github.com/jrouwe/JoltPhysics | `MIT` | [`LICENSE`](https://github.com/jrouwe/JoltPhysics/blob/9e53a3f90228/LICENSE) (`9e53a3f90228`) | 可 | 著作権表示と許諾表示の同梱 | なし | C++ 製のため薄い C ラッパ経由で Zig と連携 |
| **Dear ImGui** | https://github.com/ocornut/imgui | `MIT` | [`LICENSE.txt`](https://github.com/ocornut/imgui/blob/0baafdcd3870/LICENSE.txt) (`0baafdcd3870`) | 可 | 著作権表示と許諾表示の同梱 | なし | `docking` ブランチも同一リポジトリ・同一 MIT |
| **vulkan-zig** | https://github.com/Snektron/vulkan-zig | `MIT` | [`LICENSE`](https://github.com/Snektron/vulkan-zig/blob/400ca3cf2fc6/LICENSE) (`400ca3cf2fc6`) | 可 | 著作権表示と許諾表示の同梱 | なし(生成元の `vk.xml` は Khronos の `Apache-2.0` なので `vk.xml` を同梱する場合は Apache-2.0 も表記) | Zig 0.16.0 追従状況は M1 前に別途確認が必要 |

---

> サンプルアセット(glTF-Sample-Assets の各モデル)のライセンスは [`assets/README.md`](../../assets/README.md) にまとめた(2026-11-27、C2)。Sponza(CRYENGINE 契約)と DamagedHelmet(CC-BY-NC 由来)は既定では取得しない。

## 2. 参考実装・アップスケール / FG SDK

全項目とも確認日: 2026-11-27。SDK 系(FSR / XeSS / DLSS)はソースとバイナリで条件を分けて記載。

| 名前 | 公式リポジトリ / 配布元 URL | ライセンス名 (SPDX 表記) | 確認したファイル (パス・コミット) | ソース同梱の可否 | 再配布時の義務 | 商用ゲーム出荷で問題になりうる点 | 備考 |
|---|---|---|---|---|---|---|---|
| **NVIDIA SHaRC** | https://github.com/NVIDIA-RTX/SHARC (旧 `NVIDIAGameWorks/Spatial-Hash-Radiance-Cache` からリダイレクト) | プロプライエタリ (`LicenseRef-NVIDIA-RTX-SDKs`) | [`License.md`](https://github.com/NVIDIA-RTX/SHARC/blob/4e21b585c33c/License.md) (`4e21b585c33c`) | **非推奨**(規約同意が前提) | NVIDIA RTX SDKs LICENSE の条項に従う必要あり | プロプライエタリ規約のため、コードを直接流用すると他社 GPU 展開や再配布条件で制約を受けるリスク | **コードは取り込まず、アルゴリズムのみ参考に自前実装** |
| **NVIDIA RTXGI (v2 / DDGI v1)** | v2: https://github.com/NVIDIA-RTX/RTXGI <br> v1 DDGI: https://github.com/NVIDIAGameWorks/RTXGI-DDGI | プロプライエタリ (`LicenseRef-NVIDIA-RTX-SDKs`) | v2: [`License.md`](https://github.com/NVIDIA-RTX/RTXGI/blob/04372d7f91bb/License.md) (`04372d7f91bb`) <br> v1: [`License.txt`](https://github.com/NVIDIAGameWorks/RTXGI-DDGI/blob/f33e496ca31b/License.txt) (`f33e496ca31b`) | **非推奨**(規約同意が前提) | NVIDIA RTX SDKs LICENSE の条項に従う必要あり | 同上(プロプライエタリ規約) | **コードは取り込まず、DDGI の論文・手法のみ参考に自前実装** |
| **NVIDIA Flow (PhysX 内 GPU コード)** | https://github.com/NVIDIA-Omniverse/PhysX (`flow/` 配下) | `BSD-3-Clause` | [`LICENSE.md`](https://github.com/NVIDIA-Omniverse/PhysX/blob/7d6f6ac8b83e/LICENSE.md) (`7d6f6ac8b83e`、2026-11-18 更新) | 可(BSD-3 準拠) | 著作権表示・条項・免責事項の保持、無断での推奨表記禁止 | 特になし(2025 年 4 月の PhysX/Flow GPU コード公開以降 BSD-3-Clause で利用可能) | 旧リポジトリ `NVIDIAGameWorks/Flow` (`5f7db82d72bb`) は `Nvidia Source Code License (1-Way Commercial)` のままなので**参照元を間違えないこと** |
| **AMD FidelityFX SDK (FSR 2.4.0 "Redstone")** | https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK | **ソース**: `MIT` <br> **署名済みバイナリ(`signedbin` 等)**: AMD 独自バイナリ再配布ライセンス(`LicenseRef-AMD-Binary-Only`) | [`Kits/FidelityFX/docs/license.md`](https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK/blob/7539ae8b6568/Kits/FidelityFX/docs/license.md), [`readme.md`](https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK/blob/7539ae8b6568/readme.md) (`7539ae8b6568`) | **ソース**: 可(`MIT`) <br> **バイナリ**: バイナリ形式のみ再配布可 | **ソース**: MIT 著作権・許諾表示 <br> **バイナリ**: 著作権表示・免責事項の同梱、リバースエンジニアリング・逆コンパイル・逆アセンブル禁止 | FSR 4 (ML) の署名済みバイナリはバイナリ専用規約。なお `readme.md` に「Ray Regeneration / Radiance Cache の Vulkan 未対応」記載あり | FSR 2/3/4 の任意オプション導入時(M7+)に利用ファイルが MIT 側かバイナリ規約側か確認する |
| **Intel XeSS SDK** | https://github.com/intel/xess | **バイナリ・SDK 全体**: `LicenseRef-Intel-Simplified-Software-License` (Version October 2022) | [`LICENSE.txt`](https://github.com/intel/xess/blob/de0fb9c1c510/LICENSE.txt) (`de0fb9c1c510`) | ソース非公開(ヘッダ + バイナリ提供のみ)。改変なしでの再配布可 | 著作権表示と利用条件をソフト・ドキュメントに同梱、Intel 名の無断推奨表記禁止、リバースエンジニアリング・改変禁止 | バイナリ無改変再配布が条件。OSS ソース同梱は不可 | 任意オプション(M7+)で DLL として動的ロードする構成なら整合 |
| **NVIDIA Streamline (DLSS / DLSS-G)** | https://github.com/NVIDIA-RTX/Streamline | **Streamline 本体ソース**: `MIT` <br> **DLSS / DLSS-G バイナリプラグイン**: プロプライエタリ(`LicenseRef-NVIDIA-RTX-SDKs`、GitHub 外で別配布) | [`license.txt`](https://github.com/NVIDIA-RTX/Streamline/blob/625db07d4bca/license.txt), [`README.md`](https://github.com/NVIDIA-RTX/Streamline/blob/625db07d4bca/README.md) (`625db07d4bca`) | **本体ソース**: 可(`MIT`) <br> **DLSS バイナリ**: GitHub に含まれず別途 NVIDIA サイトから取得・規約同意が必要 | **本体**: MIT 表示 <br> **DLSS バイナリ**: NVIDIA 署名済み本番ビルド(`production`)の使用と RTX SDKs LICENSE 遵守 | `sl.dlss_g.dll`(フレーム生成)はソースビルド不可・プリビルド必須。商用出荷時は DLSS SDK 側の最新再配布条項を必ず個別確認すること | `README.md` に「SL 2.7.32 以降はバイナリが GitHub から除外」と明記 |

---

## 3. UI 用フォント・アイコン

全項目とも確認日: 2026-11-27。

| 名前 | 公式リポジトリ / 配布元 URL | ライセンス名 (SPDX 表記) | 確認したファイル (パス・コミット) | ソース/資産同梱の可否 | 再配布時の義務 | 商用ゲーム出荷で問題になりうる点 | 備考 |
|---|---|---|---|---|---|---|---|
| **Inter** | https://github.com/rsms/inter | `OFL-1.1` | [`LICENSE.txt`](https://github.com/rsms/inter/blob/353b61b9f443/LICENSE.txt) (`353b61b9f443`) | 可 | 著作権表示と OFL-1.1 全文の同梱、フォント単体販売の禁止、改変再配布時は OFL-1.1 継承 | なし(ソフトへのバンドル・埋め込みは OFL-1.1 で明示的に許可) | 欧文 UI フォントの第一候補 |
| **Noto Sans JP / Noto Sans CJK** | https://github.com/notofonts/noto-cjk | `OFL-1.1` | [`Sans/LICENSE`](https://github.com/notofonts/noto-cjk/blob/f8d157532fbf/Sans/LICENSE) (`f8d157532fbf`) | 可 | 著作権表示と OFL-1.1 全文の同梱、単体販売禁止 | ファイルサイズが大きいためサブセット化または動的グリフ読み込みの検討が必要(ライセンス上の問題はなし) | 日本語 UI フォント候補 |
| **IBM Plex** | https://github.com/IBM/plex | `OFL-1.1` (Reserved Font Name: `"Plex"`) | [`LICENSE.txt`](https://github.com/IBM/plex/blob/ba3013d72a84/LICENSE.txt) (`ba3013d72a84`) | 可 | 著作権表示と OFL-1.1 全文の同梱、改変版で予約名 `"Plex"` を使わないこと | 未改変の同梱なら問題なし | 欧文・等幅(IBM Plex Mono)・日本語(IBM Plex Sans JP)の統一感が高い |
| **Lucide** | https://github.com/lucide-icons/lucide | `ISC` (一部 Feather Icons 由来の MIT を含む旨の注記あり) | [`LICENSE`](https://github.com/lucide-icons/lucide/blob/1188e0d2ff88/LICENSE) (`1188e0d2ff88`) | 可 | 著作権表示と許諾表示の同梱 | なし | 軽量・シンプルなベクタアイコン |
| **Phosphor Icons** | https://github.com/phosphor-icons/core | `MIT` | [`LICENSE`](https://github.com/phosphor-icons/core/blob/2b75f3ad12b4/LICENSE) (`2b75f3ad12b4`) | 可 | 著作権表示と許諾表示の同梱 | なし | 6 ウェイト(Thin〜Fill)あり、エディタ UI 向き |
| **Material Symbols** | https://github.com/google/material-design-icons | `Apache-2.0` | [`LICENSE`](https://github.com/google/material-design-icons/blob/10ecc1479061/LICENSE) (`10ecc1479061`) | 可 | Apache-2.0 ライセンス全文の同梱 | なし | 可変フォント(opsz/wght/FILL)としても利用可能 |

### SF Pro / SF Symbols を非 Apple 環境で使えない根拠(一次情報)

1. **SF Pro (San Francisco Font)** — 出典: [Fonts - Apple Developer](https://developer.apple.com/fonts/) ページ内の `LICENSE AGREEMENT FOR THE APPLE SAN FRANCISCO FONT` (`EA1370`, 確認日: 2026-11-27):
   - **Section 2A (Limited License)**: 利用目的は Apple の OS(iOS / OS X / tvOS)上で動作するソフトウェアの UI モックアップ作成のみに限定され、登録済み Apple Developer のみが使用可能。
   - **Section 2B (Other Use Restrictions)**: **非 Apple OS 上で動作するソフトウェア製品の UI モックアップ作成のためのインストール・使用・実行を明示的に禁止**し、さらに **いかなるソフトウェアプログラムや製品へのフォント埋め込み(embed)および無許可再配布も禁止**している。
   - → Windows / Linux 向けの Kestrel に同梱・使用することは明確にライセンス違反となる。
2. **SF Symbols** — 出典: [SF Symbols | Apple Developer Documentation (HIG)](https://developer.apple.com/design/human-interface-guidelines/sf-symbols)、[Apple Developer Program License Agreement](https://developer.apple.com/support/terms/apple-developer-program-license-agreement/) および Apple Developer Forums 上の規約引用(二次情報: [Apple Developer Forums](https://developer.apple.com/forums/tags/sf-symbols?page=5&sortBy=activity&sortOrder=DESC)、確認日: 2026-11-27):
   - SF Symbols は Xcode / Apple SDKs ライセンス契約上の「system-provided images」として扱われ、**Apple ブランド製品上で動作するアプリ開発用途のみ**に限定される(アプリアイコン・ロゴ・商標用途も禁止)。
   - → Windows / Linux 向けの Kestrel への同梱・再利用は不可。
   - ※補足: SF Symbols アプリ同梱の最新 EULA 全文(`.dmg` 内)自体は本環境から直接開いていないため、細部条文の最新文言は macOS 上の SF Symbols インストーラ内規約で確認する必要がある(`未確認`)。

---

## 未確認事項

- **`NVIDIA RTX SDKs LICENSE` の個別条項詳細**(SHaRC / RTXGI / DLSS バイナリの再配布条件・非 NVIDIA GPU での制限の有無): `NVIDIA-RTX/SHARC/License.md` は 27KB あり冒頭部分のみ確認した。M7+ で DLSS バイナリを実際に同梱する段階で、`License.md` 全文と NVIDIA Developer ポータル上の最新 DLSS EULA を精読する必要がある。
- **SF Symbols 最新版のインストーラ内 EULA 全文**: 上記の通り公式 HIG ページとフォーラム引用から非 Apple 環境での利用不可は確認したが、最新版 `.dmg` に同梱される EULA の条文番号までは未確認(macOS 上で SF Symbols インストーラを開いて確認可能)。
- **`Slang` ランタイム同梱時のサードパーティ依存ライセンス一覧**: Slang 本体(`Apache-2.0 WITH LLVM-exception`)は確認済みだが、`shader-slang/slang` が同梱・リンクする外部ライブラリの `THIRD-PARTY` 表記は M1c 統合前に確認が必要。

---

## 設計文書への修正提案(本 PR では設計文書は未変更)

1. **`docs/AUTHORING.md` §4.3・§8**: NVIDIA Flow の GPU コードが `NVIDIA-Omniverse/PhysX` の `flow/` 配下で `BSD-3-Clause` 公開されていることを確認済みとして更新し、旧 `NVIDIAGameWorks/Flow`(`Nvidia Source Code License`)と混同しないよう注記する。
2. **`docs/AUTHORING.md` §3.1**: SF Pro / SF Symbols を使わない根拠を「未確認」から「Apple San Francisco Font License Agreement (EA1370) §2A・§2B により非 Apple OS 利用およびソフト同梱が明示禁止」へ更新する。
3. **`docs/RENDERING.md` §9・§10**: SHaRC / RTXGI がプロプライエタリ(`NVIDIA RTX SDKs LICENSE`)であることを明記し、「参考実装のコードは取り込まず自前実装のみ」の方針を確定させる。また M7+ の任意オプション(FSR / XeSS / DLSS)はバイナリ再配布規約がソースと別である旨を補足する。
