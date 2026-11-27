# T5: Vulkan の取り込み・ローダ・デバイス・検証層(M1a の 1/3)

まず `AGENTS.md`、`docs/ENGINE.md` §1・§2(特に §2.1・§2.7・§2.8・§2.9)、`docs/RENDERING.md` §0・§2 を読むこと。M0 の成果(`build.zig` の層構成、`core.memory`、`core.log`、`platform`)を前提にする。

開発機は RTX 2080(T2 相当)、Vulkan SDK は `C:\VulkanSDK\1.4.363.0`(環境変数 `VULKAN_SDK`)。

## 方針(オーケストレーターの決定)

- **バインディングは vulkan-zig を使わない**。SDK の C ヘッダを同梱し、`build.zig` の `b.addTranslateC` で Zig に取り込む(0.16 で `@cImport` は非推奨)。外部からのダウンロードはしない。
- **関数ポインタは自前のローダで解決する**(volk 相当)。`vulkan-1.dll` は `LoadLibraryW` で開き、`vkGetInstanceProcAddr` → インスタンス関数 → `vkGetDeviceProcAddr` でデバイス別のディスパッチテーブルを作る。インポートライブラリへのリンクはしない。
- 要求する API バージョンは **Vulkan 1.3**(GTX 10 の凍結ドライバで使える範囲を基準にするため)。1.4 の機能は使わない。

## やること

1. **ヘッダの同梱**: `C:\VulkanSDK\1.4.363.0\Include\vulkan\` から `vulkan.h`、`vulkan_core.h`、`vk_platform.h`、`vulkan_win32.h`、`Include\vk_video\` 一式を `src/platform/third_party/vulkan-headers/` に、`vulkan/` と `vk_video/` の構成のままコピーする。同じディレクトリに `README.md`(出典、SDK バージョン 1.4.363、ライセンス `Apache-2.0 OR MIT`、各ヘッダの SPDX 行が根拠であること)と、SDK の `Licenses/LICENSE.txt` のうちヘッダに関係する部分、または Apache-2.0 と MIT の全文を置く。
2. **層の追加**: `build.zig` のモジュール配列に `rhi`(`src/rhi/root.zig`)を `core` の上に追加する。translate-C したモジュール(名前は `vulkan_c` など)は `rhi` だけに `addImport` する。`VK_USE_PLATFORM_WIN32_KHR` と `VK_NO_PROTOTYPES` を定義して変換する。
3. **ローダとディスパッチテーブル** `src/rhi/vk/loader.zig`: 使う関数を comptime の一覧(関数名の配列)で宣言し、その一覧から関数ポインタの構造体を生成する(関数を足すときは一覧に 1 行足すだけにする)。グローバル関数、インスタンス関数、デバイス関数の 3 段に分ける。取得に失敗した必須関数はエラーにする。
4. **インスタンス** `src/rhi/instance.zig`:
   - 検証層 `VK_LAYER_KHRONOS_validation` と `VK_EXT_debug_utils` を、ビルドオプション `-Dvk-validation`(Debug では既定 true、それ以外は false)で有効にする。
   - デバッグメッセンジャのコールバックは `core.log` で出力し、**error の件数と warning の件数をアトミックに数える**。件数を取得する API を用意する。
   - 検証層の設定で **同期検証(synchronization validation)を有効**にする(`VK_EXT_layer_settings` を使う。使えない場合は理由をログに出して続行)。
   - サーフェス用拡張(`VK_KHR_surface`、`VK_KHR_win32_surface`)はウィンドウありのときだけ有効にする。
5. **物理デバイスの選択と `Caps`** `src/rhi/caps.zig`:
   - 全物理デバイスを列挙し、`Caps`(`extern struct`)に機能と制限を詰める: API バージョン、ベンダー ID・デバイス ID・ドライバ版・デバイス名、Vulkan 1.2/1.3 の主要機能(`descriptorIndexing` 系と update-after-bind の上限、`timelineSemaphore`、`bufferDeviceAddress`、`synchronization2`、`dynamicRendering`)、`shaderBufferInt64Atomics`、`VK_EXT_shader_image_atomic_int64`、`VK_EXT_mesh_shader`、`VK_KHR_ray_query` と `VK_KHR_acceleration_structure`、`VK_EXT_memory_budget`、`VK_EXT_descriptor_heap` の有無、キューファミリー(graphics / 非同期 compute 専用 / transfer 専用の有無)、サブグループ幅。
   - **ティア判定**: RENDERING.md §2 の基準で T0 / T1 / T2 を決める純粋関数(`Caps` → `Tier`)を書き、単体テストで代表的な GPU の組み合わせ(Pascal 相当、GTX 16 相当、RTX 相当)を検証する。
   - 選択は「必須機能を満たす GPU のうちディスクリートを優先」。必須機能は Vulkan 1.3、`timelineSemaphore`、`synchronization2`、`dynamicRendering`、`descriptorIndexing`(と bindless に必要な update-after-bind)、`bufferDeviceAddress`。満たさなければ、何が足りないかをログに出してエラー。
6. **論理デバイスとキュー** `src/rhi/device.zig`: graphics キュー 1 本(と、あれば非同期 compute と transfer の専用キュー。ただしキューの取得までで、使うのは後のタスク)。上の必須機能を有効にして作る。ティアとデバイス名を起動ログに出す。
7. **デバッグ名**: `setDebugName(object_type, handle, name)` を用意し、作ったインスタンス以外のすべての Vulkan オブジェクト(デバイス、キュー)に名前を付ける。
8. **AI 向けの出力**: `kestrel --gpu-info <path>` で `Caps` と判定したティアを JSON で書き出して終了するモードを足す(M1.5 の実機計測で、各 GPU の機能を機械的に集めるのに使う)。書き出しは `platform/file.zig` を使う。
9. **後片付けと検証の判定**: 終了時にデバイスとインスタンスを破棄し、検証層の error 件数が 1 以上なら非 0 で終了する(`--headless` でも同じ)。

## テスト

- ティア判定の純粋関数(上記)。
- ローダの関数一覧から構造体が生成されること(コンパイルが通れば足りるが、少なくとも 1 つの関数ポインタが非 null になることを、GPU のあるマシンでだけ走るテストで確認してよい)。
- 実 GPU に依存するテストは `zig build test` では走らせず、別ステップ `zig build gpu-test` にする(CI の GPU なし環境で `zig build test` が通るように)。

## やらないこと

- スワップチェーン、コマンドバッファ、描画(T6・T7)
- VMA、Slang の統合(M1b・M1c)
- `docs/` の編集、コミット

## 完了条件

- `zig build`、`zig build test`、`zig build smoke`(M0 のもの)が通る
- `zig build gpu-test` が通る
- `zig build run -- --headless --frames 10` で、デバイスが作られ、ティアがログに出て、検証層の error 0 で終了する
- `zig build run -- --gpu-info zig-out/gpu-info.json` の JSON を報告に貼る
