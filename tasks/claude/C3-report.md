# C3 報告: FBX の読み込み(ufbx)とテクスチャの圧縮(BC7 / BC5)

担当: Claude(Opus 5.5)/ ブランチ `worktree-agent-adcbda1ce31ea87ff`(`59f4eb6` から分岐)/ 2026-11-27

## 結果

- ufbx v0.23.1 を無改変で取り込み、FBX を `asset.gltf.Scene` に変換するローダ(`asset.fbx`)を実装した。拡張子で振り分ける `asset.loadScene` も追加した。
- テクスチャの調理(デコード → 2 枚の合成 → 最大辺の制限 → ミップ → BC7 / BC5 → KTX2 ディスクキャッシュ)を `asset.texture` にまとめ、**glTF ローダと FBX ローダの両方**がこれを使う。既定は `.none`(RGBA8、従来どおり)。
- BC7(モード 6)と BC5 のエンコーダ・デコーダを Zig で自作した(外部コードの取り込みなし)。
- 確認ツール `zig build asset-info` を追加した(FBX / glTF、数・AABB・形式別の枚数と容量・時間内訳・キャッシュ・欠けたテクスチャ、`--materials`、`--bc-quality`)。
- New Sponza(本体 + カーテン)は**欠けたテクスチャ 0**で読めた。BC 圧縮後のテクスチャ総量は **426.7 MiB**(80 画像)、読み込みは初回 29.6 s、キャッシュありで **5.0 s**(ReleaseFast、6 スレッド)。
- `zig build`、`zig build test`(133/135 合格、2 件は `assets/external/` が無いための既存のスキップ。asset は 51 合格 / 2 スキップ)、`zig fmt --check src build.zig` が通る。

## 変更ファイル

| ファイル | 内容 |
|---|---|
| `build.zig` | `addAssetCSources` に `ufbx.c` を追加(`-DUFBX_CONFIG_HEADER`)、`ufbx.h` を同じ設定で `addTranslateC` して `ufbx_c` モジュールとして `asset` に渡す。末尾に `asset-info` ステップ |
| `.gitattributes` | `*.fbx binary` |
| `src/platform/third_party/ufbx/` | `ufbx.c` / `ufbx.h` / `LICENSE`(無改変)、`kestrel_ufbx_config.h`(自作の設定ヘッダ)、`README.md` |
| `src/platform/third_party/libc-shim/README.md` | ufbx はこのシムを使わない旨の注記だけ |
| `src/platform/file.zig` | ディレクトリ列挙 `forEachEntry`(`FindFirstFileExW` / `FindNextFileW`)とテスト。テクスチャ検索ディレクトリの走査に使う |
| `src/asset/root.zig` | `fbx`・`texture` の公開、`SceneOptions` / `sceneFormat` / `loadScene` |
| `src/asset/fbx/parse.zig` | ufbx 呼び出し(アリーナへ向けたアロケータ、軸・単位の設定、エラー文字列) |
| `src/asset/fbx/libc.zig` | `UFBX_NO_LIBC` で ufbx が要求する `ufbx_sqrt` などの数学・文字列関数の export |
| `src/asset/fbx/loader.zig` | FBX ローダ本体 |
| `src/asset/fbx/dump.zig` | `asset-info --dump-fbx` 用のデバッグ出力(ufbx から見えるマテリアルのプロパティ等) |
| `src/asset/fbx/root.zig`、`tests.zig` | 公開 API とテスト |
| `src/asset/texture.zig`、`texture_tests.zig` | テクスチャ調理とキャッシュ、そのテスト |
| `src/asset/image/bc.zig`、`bc_tests.zig` | BC7 モード 6 / BC4 / BC5 のエンコーダ・デコーダ、PSNR、そのテスト |
| `src/asset/image/ktx2.zig` | KTX2 の書き出しと検証付き読み込み(テスト込み) |
| `src/asset/image/root.zig` | `bc` / `ktx2` の公開、`buildMipLevels`(先頭の段を捨てられるミップ生成。`buildMipChain` はこれに委譲)、`levelSize` / `levelsToDrop` / `mipLevelsBytes` |
| `src/asset/gltf/types.zig` | **追加のみ**: `LoadTimings` に `parse_ns` / `image_hash_ns` / `compress_ns` / `cache_read_ns` / `cache_write_ns`、`LoadStats` に `image_source_bytes` / `cache_hits` / `cache_misses` / `cache_rejected` / `missing_textures` |
| `src/asset/gltf/loader.zig` | **追加のみ(API)**: `Options.compress` / `max_texture_size` / `cache_dir`。画像処理を `texture.cook` に置き換え(既定の出力は従来と同じ) |
| `src/asset/asset_info.zig` | 確認ツール |
| `src/asset/testdata/generate.py` | テクスチャ調理テスト用 PNG 3 枚(`gradient_64x40.png`・`rough_8x4.png`・`metal_8x4.png`)の生成を追加。既存フィクスチャは再生成してもバイト一致 |
| `src/asset/testdata/fbx/` | Blender で生成した `scene_cm_zup.fbx`、生成スクリプト `generate.py`、`textures/` の PNG 3 枚(すべて自作) |
| `assets/README.md` | Intel New Sponza の節 |
| `docs/research/licenses.md` | ufbx の行(依頼文で許可された唯一の docs 変更) |
| `tasks/claude/C3-report.md` | 本報告 |

`src/rhi/`・`src/rendergraph/`・`src/renderer/`・`src/app/`・`shaders/`・`README.md`・`tests/golden/`・その他の `docs/` は触っていない。New Sponza の展開物・キャッシュはコミットしていない。

## 取り込んだ C コードとライセンス

| ライブラリ | 版 | ライセンス | 確認 |
|---|---|---|---|
| ufbx | タグ `v0.23.1`(コミット `26a482ae66871d7de36eb722aa060bce95bce274`) | `MIT OR Unlicense`。`LICENSE` の ALTERNATIVE A(MIT、Copyright (c) 2020 Samuli Raivio)と B(Public Domain)。Kestrel は MIT を選ぶ | 取り込んだ `LICENSE` と `ufbx.h` / `ufbx.c` 末尾の表記で一次確認。SHA-256 は `src/platform/third_party/ufbx/README.md` |

BC エンコーダは自作なので外部コードは ufbx だけ。インターネットからの取得は ufbx 公式リポジトリ(タグのファイルとタグの API 情報)だけ。

ufbx の構成(ソースは無改変): `UFBX_NO_LIBC` + `UFBX_NO_STDIO`(ファイル読み込みは Kestrel)、`UFBX_NO_EXTERNAL_MALLOC` と常に失敗する既定アロケータ(確保はすべて `ufbx_load_opts` のアロケータ → Kestrel のアリーナ。v0.23.1 の `UFBX_NO_MALLOC` は C でコンパイルエラーになるため、この形にした)、使わない機能(サブディビジョン、テッセレーション、ジオメトリキャッシュ、シーン評価、スキニング評価、アニメーションベイク、OBJ)の除外。

## 実装の要点

### FBX ローダ(`src/asset/fbx/`)

- **単位と軸**: ufbx の `target_axes = right_handed_y_up`、`target_unit_meters = 1`、`space_conversion = MODIFY_GEOMETRY` でメートル・+Y 上・右手系にする。カメラとライトの向きも ufbx に合わせさせる(`target_camera_axes` / `target_light_axes`)。カメラの near / far は ufbx が単位変換しないので `settings.unit_meters` を掛ける。
- **ピボット(ジオメトリック変換)**: `geometry_transform_handling = PRESERVE` とし、各インスタンスの行列を `ufbx_node.geometry_to_world` にする。メッシュ自体は変換しないので**複数配置でもメッシュを共有**できる(New Sponza はインスタンスなしだが、フィクスチャで確認)。
- **メッシュ**: マテリアルパートごとにプリミティブ、`ufbx_triangulate_face` で三角形化、法線(無ければ ufbx の `generate_missing_normals`、それも無ければフラット)、UV0 / UV1(V を反転して glTF の左上原点へ)、頂点カラー。接線は C2 の MikkTSpace 経路で常に生成(FBX の接線は読まない)、その後に溶接。**メッシュ単位で job に並列化**(New Sponza の頂点処理が 4.3 s → 1.4 s)。
- **マテリアルの対応づけ**(上から優先):
  1. ufbx の PBR マップ(3ds Max Physical Material・Blender など)。シェーダテクスチャ(3ds Max の Normal Bump など)は中のファイルテクスチャを使う。
  2. ufbx が対応づけない **3ds Max USD Preview Surface**(New Sponza 本体の全マテリアル)は `3dsMax|main|diffuseColor(_map)`・`metallic(_map)`・`roughness(_map)`・`normal_map`・`emissiveColor(_map)`・`opacity(_map)`・`opacityThreshold`・`occlusion(_map)` を読む。値はこちらで上書きする。
  3. スロットが空またはファイルが見つからないときは**ファイル名の規則** `<stem>_BaseColor.png` / `_Normal` / `_Roughness` / `_Metalness` / `_Opacity` / `_Emissive` / `_AO` で補う。`<stem>` は同じマテリアルで見つかった他のテクスチャ名から取ったもの、およびマテリアル名(末尾の `_usd` などを除く)。
  - roughness と metalness が両方あれば、詰め合わせ画像 `<roughness の stem><metalness の stem>.png` を探して metallicRoughness に使う(チャンネル配置は下記で確認済み、入れ替え不要)。無ければ 2 枚を合成して G = roughness、B = metalness の 1 枚にする。
  - opacity マップは baseColor の A に合成し、`opacityThreshold > 0` なら `mask`(cutoff = しきい値)、それ以外は `blend`。opacity 値 < 1 も `blend`。
  - emissive が 1 を超える場合は `emissive_factor` を正規化し、超過分を `emissive_strength` に入れる。
- **テクスチャのパス**: FBX 内のパスはファイル名だけを使う。`Options.texture_search_dirs` の各ディレクトリ(と FBX ファイルのディレクトリ)を**再帰的に**(深さ 8 まで)列挙し、小文字化したファイル名 → パスの表を作って引く(大文字小文字を無視)。見つからないものは警告ログを出してスロットを空(= 既定値。白 / 平らな法線)にし、`LoadStats.missing_textures` に名前を残す。
- 同じ画像(パス・合成・用途・ラップが同じ)は 1 枚にまとめる。`Image.source` は FBX ではこの画像の通し番号。
- カメラ・ライト(点・平行・スポット)は glTF と同じ形に平坦化する。FBX のスポットの角度は全角(度)なので半角(ラジアン)にする。面光源などは警告して捨てる。New Sponza にはどちらも無い。

### テクスチャの調理(`src/asset/texture.zig`)

- 入力 `Request` は最大 2 枚のソース(メモリかファイル)とチャンネル選択(`r0`…`a1`・`zero`・`one`)と用途(`srgb_color` / `linear` / `normal`)。
- 2 パスで、どちらも画像ごとに job で並列:
  1. 準備: ソースを読み、128 bit の内容ハッシュ(XxHash3 を 2 つの種で)と寸法を取る。ここで出力の総サイズが決まるので、`Scene.pixels` を一度だけ確保する。
  2. 処理: キャッシュを読み、無ければデコード → 合成 → ミップ → 圧縮 → キャッシュ書き込み。各画像は出力の重ならない範囲に書く。
- **最大辺の制限**: 元画像のミップ連鎖を既存のフィルタ(sRGB は線形空間、法線は再正規化)で作り、上の段を捨てる。メモリは段を作るたびに詰めるので元画像 1 枚分 + α で済む。
- **圧縮**: `.bc` のとき、`normal` は BC5、それ以外は BC7(`srgb_color` は `BC7_SRGB`、`linear` は `BC7_UNORM`)。各ミップを圧縮し、4×4 未満の段もブロック単位に切り上げる(端のテクセルを複製)。`MipLevel.width/height` はテクセル数のまま。
- **キャッシュ**: キー = (調理の版、用途、出力形式、チャンネル選択、2 枚目の有無、元寸法、捨てた段数、段数、BC7 の設定、各ソースの内容ハッシュ)のハッシュ。ファイル名はキーの 32 桁 16 進 + `.ktx2`。中身は標準の KTX2(DFD 付き、段は小さい順、16 バイト境界)で、KVD の `KestrelCache` にキーと本体のハッシュを入れる。読み込み時に形式・寸法・段数・キー・本体ハッシュを全部確かめ、合わなければ削除して作り直す(`cache_rejected`)。書き込みは一時ファイル → `platform.file.replace` で、並行実行や中断で壊れた途中ファイルを残さない。

## BC エンコーダの選択と品質・速度

**Zig で自作**した(`src/asset/image/bc.zig`)。

- 理由: 依頼の条件(取得は ufbx と、使うなら BC7 エンコーダの公式リポジトリだけ)の中で、bc7enc / bc7e(ISPC)/ Intel ISPC Texture Compressor はいずれも C++ か ISPC で、Kestrel の「C は `third_party` に隔離、libc 非依存」のビルドに乗せる手間が大きい。モード 6 だけなら数百行で書け、ホットパスを C ライクな Zig(割り当てなし、ブロック単位)で保てる。
- BC7: **モード 6 のみ**(1 サブセット、7 bit RGBA 端点 + p ビット、4 bit インデックス)。主成分軸(べき乗法)で端点の初期値 → p ビット 4 通りそれぞれで量子化 → 軸への射影 + 近傍 3 候補でインデックス → 最小二乗で端点を 2 回まで改善、の最良を採る。アンカー(テクセル 0)の最上位ビットが立てば端点を入れ替える。
- BC5: BC4 × 2(R・G)。最小・最大と内側へのずらし数通りの 8 値モード、0 / 255 を含むブロック用の 6 値モードを比べて最良を採る。
- テスト用のデコーダ(BC7 はモード 6、BC4 / BC5 は D3D 方式の整数丸め)も持つ。

New Sponza の実画像(最大辺 2048 に縮小したミップ 0、`zig build asset-info -Doptimize=ReleaseFast -- … --bc-quality`、1 スレッド):

| 対象 | 形式 | 枚数 | PSNR(ミップ 0、全画素平均) | 最悪の画像 | 速度(1 スレッド) |
|---|---|---|---|---|---|
| 本体 baseColor | BC7 sRGB(RGBA、sRGB 符号値で比較) | 25 | 46.58 dB | 36.47 dB | 4.9 Mtexel/s |
| 本体 metallicRoughness | BC7 線形(RGBA) | 24 | 38.05 dB | 34.26 dB | 5.0 Mtexel/s |
| 本体 法線 | BC5(RG) | 23 | 39.25 dB | 34.39 dB | 7.9 Mtexel/s |
| カーテン baseColor | BC7 sRGB | 4 | 52.03 dB | 50.62 dB | 4.5 Mtexel/s |
| カーテン metallicRoughness | BC7 線形 | 2 | 42.77 dB | 40.54 dB | 4.8 Mtexel/s |
| カーテン 法線 | BC5 | 2 | 33.29 dB | 30.50 dB | 7.4 Mtexel/s |

- metallicRoughness の PSNR は RGBA 4 チャンネルの平均。R(0)と A(255)はほぼ誤差が無いので、意味のある G・B だけで測るとおよそ 3 dB 低い(≈ 35 dB)。
- 法線マップは高周波が多く、BC5 でも 33〜39 dB にとどまる。品質を上げるなら BC4 の端点を最小二乗で詰める余地がある。
- 速度は遅め(BC7 で 1 コアあたり約 5 Mtexel/s)。New Sponza の初回調理で圧縮の CPU 時間は合計 83 s(6 スレッドで壁時計の約 2/3)。キャッシュがあれば一度きりなので今回は品質を優先した。速くするなら p ビットを 4 通り全部試すのをやめる、SIMD 化する、など。
- 合成画像でのテスト(`bc_tests.zig`): 64×64 の滑らかな RGBA で BC7 40.8 dB、ノイズ ±12 で 32.8 dB、BC5 は 51.4 dB / 48.3 dB(しきい値はそれぞれ 38 / 30 / 44 / 32 dB)。

## New Sponza の実測

`zig build asset-info -Doptimize=ReleaseFast -- <本体.fbx> <カーテン.fbx> --compress bc --cache-dir E:/KestrelAssets/cache --search-dir …/textures_01 --search-dir …/textures_02 --search-dir …/textures_03 --search-dir …/curtain_textures`(6 スレッド = 5 ワーカー + 呼び出し側)。初回はキャッシュディレクトリを空にしてから実行。

| | 本体 `New_Sponza_001.fbx`(281 MiB) | カーテン `NewSponza_Curtains_FBX.fbx`(369 MiB) |
|---|---|---|
| メッシュ / インスタンス | 115 / 115(複数配置なし) | 17 / 17 |
| プリミティブ | 405 | 43 |
| 頂点(溶接後) | 2,042,675 | 1,060,235 |
| 三角形 | 3,747,022 | 1,997,366 |
| マテリアル | 28 | 4 |
| テクスチャ(= 画像) | 72(sRGB 25、線形 47 = MR 24 + 法線 23) | 8(sRGB 4、線形 4) |
| 欠けたテクスチャ | **なし** | **なし** |
| 圧縮後のテクスチャ容量 | 384.0 MiB(BC7 49 枚 261.3 MiB、BC5 23 枚 122.7 MiB、ミップ込み) | 42.7 MiB(BC7 6 枚 32.0 MiB、BC5 2 枚 10.7 MiB) |
| 参考: 同じ画像を RGBA8(2048、ミップ込み) | 1536.0 MiB | 170.7 MiB |
| 読んだ元画像(PNG) | 1937.3 MiB | 180.9 MiB |
| AABB(m) | (−16.25, −1.13, −9.40) 〜 (20.00, 18.76, 14.36) | (−7.90, 0.00, −3.76) 〜 (8.83, 6.20, 3.67) |
| カメラ / ライト | 0 / 0 | 0 / 0 |
| **初回(キャッシュなし)** | **25.5 s** | **4.0 s**(うち 3 枚は本体と同一内容でキャッシュヒット) |
| **2 回目(キャッシュあり)** | **3.2 s** | **1.8 s** |

合計: 132 メッシュ、448 プリミティブ、5,744,388 三角形、32 マテリアル、80 画像、**圧縮後 426.7 MiB**、読み込み 初回 29.6 s / 2 回目 5.0 s。キャッシュは 77 ファイル・411 MiB(本体とカーテンで同じ内容の画像は共有される)。

時間の内訳(本体、ms):

| | 読み | ufbx 解析 | マテリアル | メッシュ | 画像の準備(読み + ハッシュ) | 画像の処理(壁時計) | 画像 CPU 合計: デコード / ミップ / 圧縮 / キャッシュ読み / 書き |
|---|---|---|---|---|---|---|---|
| 初回 | 80 | 1219 | 2 | 1401 | 440 | 22355 | 30411 / 22038 / 77426 / 10 / 450 |
| 2 回目 | 82 | 1246 | 1 | 1244 | 428 | 143 | 0 / 0 / 0 / 812 / 0 |

- 依頼文の見積もり(161 枚 → 約 0.84 GiB)より小さいのは、マテリアルが参照する画像だけを調理し、roughness / metalness は詰め合わせ画像 1 枚にまとめるため(本体の 149 枚中 72 枚、カーテンの 12 枚中 8 枚)。
- マテリアルの内訳(`--materials`): 本体 28 中 24 が baseColor + MR + 法線、`dirt_decal_usd` は baseColor + 不透明度マスク(`mask`、cutoff 0.1)、`glass`(不透明度 0.05)と `lamp_glass_01_usd`(0.6)は `blend` でテクスチャなし、`light_bulb_usd` は emissive (1, 1, 1)。カーテン 4 は Physical Material(ufbx の PBR マップ)で baseColor + MR + 法線。
- `zig build test` の統合テスト(`fbx/tests.zig`、本体のみ・画像なし・接線なし、Debug)は 14 s 程度で走る。

## roughness / metalness のチャンネル配置(確認結果)

本体の詰め合わせ画像 `<名前>_Roughness<名前>_Metalness.png` **31 枚すべて**について、単独の `_Roughness` / `_Metalness` 画像と全画素を比較した(リポジトリ外のスクリプト、Python `-I`):

- **G = roughness と完全一致**(平均絶対誤差 0.0)
- **B = metalness と完全一致**
- R = 0、A ≈ 255

glTF の規約(G = roughness、B = metallic)と同じなので**入れ替えずにそのまま**使う(ローダは G・B だけを選び、R と A は 1 にする)。なお `ceiling_plaster_02` は `ceiling_plaster_02_Roughnessceiling_plaster_01_Metalness.png` のように別名の metalness と組になっており、ローダはファイル名を FBX が参照する 2 枚の stem から組み立てて探す。

## R0(GPU 側)への申し送り

- **形式の選び方**: `Image.format` と `Image.color_space` で決まる。
  - `rgba8`: `R8G8B8A8_SRGB` / `R8G8B8A8_UNORM`
  - `bc7`: `BC7_SRGB_BLOCK`(color_space = srgb)/ `BC7_UNORM_BLOCK`(linear)
  - `bc5`: 常に `BC5_UNORM_BLOCK`
- **アップロード**: 画像のミップは `Scene.pixels[mip.offset ..][0..mip.size]` に連続して並ぶ。`vkCmdCopyBufferToImage` は段ごとに `bufferOffset = mip.offset`(BC は 16 の倍数に揃っている)、`bufferRowLength = bufferImageHeight = 0`(詰めて格納)、`imageExtent = (mip.width, mip.height, 1)`。`MipLevel.width/height` は**テクセル数**(BC でも 4 の倍数に切り上げない)で、Vulkan では端の段の extent がミップ寸法と一致すればブロック境界でなくてよい。`mip.size` はブロック単位に切り上げた正しいバイト数。`compress = .bc` のときはシーン内の全画像が BC(用途で BC7 / BC5)。
- **法線の z 再構成**: BC5 は R・G だけを持ち、B は 0(A は 1)を返す。シェーダでは `n.xy = tex.rg * 2 - 1; n.z = sqrt(saturate(1 - dot(n.xy, n.xy)))`。B を使わない実装にしておけば RGBA8(`.none`)の法線マップでも同じコードで動く。法線マップは +Y が上(OpenGL / glTF 規約)。New Sponza のマテリアルは `normal_flip_green = 0` なのでそのまま。
- **texture_search_dirs**: FBX は作者の絶対パスを持つので、テクスチャを展開したディレクトリを並べる。サブディレクトリも探す(深さ 8)。FBX ファイルのディレクトリは自動で最後に探す。
  ```zig
  const scene = try asset.loadScene(&arena, "E:/KestrelAssets/IntelSponza/New_Sponza_001_fbx/New_Sponza_001.fbx", .{
      .scheduler = scheduler,
      .compress = .bc,
      .cache_dir = "E:/KestrelAssets/cache",
      .texture_search_dirs = &.{
          "E:/KestrelAssets/IntelSponza/textures_01",
          "E:/KestrelAssets/IntelSponza/textures_02",
          "E:/KestrelAssets/IntelSponza/textures_03",
      },
  });
  ```
  カーテンは `NewSponza_Curtains_FBX.fbx` と `curtain_textures` を同様に。本体とカーテンは別の `Scene` になるので、R0 で 1 つの参照シーンにするなら両方を読んで並べる(座標系はどちらもメートル・Y 上で、そのまま重なる)。
- **cache_dir**: 無ければ親ディレクトリごと作る。`null` ならキャッシュしない。キーは元画像の内容のハッシュなので、元ファイルが変われば自動で作り直し、壊れたファイルは捨てて作り直す。同じ内容の画像はシーンをまたいで共有される。キャッシュがあっても元 PNG は毎回読んでハッシュする(本体で約 0.43 s)。
- `--max-size`(`Options.max_texture_size`)既定 2048、`0` で無制限。`asset-info --materials` でマテリアルごとのスロットと係数を確認できる。

## テスト

`zig build test`: 133 合格 / 2 スキップ(既存の glTF 参照アセット 2 件。`assets/external/` が worktree に無いため)。asset は 51 合格。追加分:

- `image/bc_tests.zig`: BC7 モード 6 の既知ブロック(エンコーダと独立に 128 bit を組み立てて復号を検証)、BC4 の 8 値・6 値パレットの既知値、単色ブロックの誤差 ≤ 1、合成画像の BC7 / BC5 往復 PSNR、0 / 255 を含む BC4、端数ブロック(5×3 など)の切り上げと端の画素。
- `image/ktx2.zig`: 書き出し → 読み込みの往復、DFD の値、整列、切り詰めの検出。
- `texture_tests.zig`: 用途ごとの形式(BC7 sRGB / BC5 / BC7 線形)、64×40 のミップ 7 段とブロック切り上げ(2×1・1×1 も 16 バイト)、最大辺の制限で上の段を捨てる、2 枚の合成と欠けた 2 枚目、キャッシュのミス → ヒット(出力が完全一致)→ 破損(1 バイト反転)と切り詰めを検出して作り直し → 再びヒット、設定が違えば別エントリ、デコードできない入力はエラー。
- `fbx/tests.zig`(Blender 4.5 をヘッドレスで動かして作った `scene_cm_zup.fbx`、cm・Z 上): cm・Z 上 → m・Y 上(位置・寸法・法線)、回転した親の下の 2 インスタンスがメッシュを共有し正しい位置に来る、3 マテリアルの立方体が 3 プリミティブ(18 / 12 / 6 インデックス)に分かれる、別ディレクトリ・別の大文字小文字で参照されたテクスチャがファイル名で見つかる、命名規則による補完、見つからないテクスチャの報告、メモリからの読み込みでは指定ディレクトリだけを探す、BC 圧縮、壊れた / 途中で切れた FBX がエラーになり出力アリーナを汚さない、無いファイルは `FileNotFound`。
- New Sponza の統合テスト: `E:/KestrelAssets/IntelSponza`(`KESTREL_SPONZA_DIR` で変更可)に無ければ `error.SkipZigTest`。この環境では実行されて合格(インスタンス 115、マテリアル 28、三角形 3,747,022、欠けたテクスチャ 0、寸法)。
- `platform/file.zig`: ディレクトリ列挙のテスト。
- フィクスチャの生成: `blender -b --factory-startup --python src/asset/testdata/fbx/generate.py`(PNG も同じスクリプトが書く)、`python src/asset/testdata/generate.py`(Pillow)。

`zig build`、`zig fmt --check src build.zig` も通過。`zig build gltf-info` / `asset-info` を glTF のフィクスチャで動かし、glTF 側も `.none` で従来どおり、`.bc` で BC7 / BC5 になることを確認した。

## 設計・依頼から外れた判断

- **libc**: 依頼文は「`libc-shim/` を最小限拡張」だったが、ufbx 自身の `UFBX_NO_LIBC` 構成を使い、必要な関数は `src/asset/fbx/libc.zig` から export した(ufbx は `ufbx_` 接頭辞の関数を要求するため、標準ヘッダのシムでは賄えない)。`libc-shim/` 自体は変更していない(README に注記のみ)。
- **`src/platform/file.zig` の拡張**: テクスチャ検索のためにディレクトリ列挙を足した(Win32 は platform 層に置く規則に従った)。
- **3ds Max USD Preview Surface のプロパティを直接読む**: ufbx の PBR 対応づけは New Sponza 本体のマテリアル(USD Preview Surface)を扱わないため。ファイル名規則は補完として使う(本体では全スロットがプロパティから解決し、規則の出番は無かった)。
- **`light_bulb_usd` の emissive**: FBX 標準プロパティ側(ufbx の `emission_color`)は 3.142 だが、USD Preview Surface 側は `emissiveColor = (1, 1, 1)`。作者が設定した値として後者を優先した(`emissive_strength = 1`)。電球を光らせる強さは R0 で調整が要るかもしれない。
- **調理の共通化**: BC 圧縮とキャッシュを FBX 専用にせず、glTF ローダの画像処理も `texture.cook` に置き換えた。glTF の既定出力(`.none`)は変わらず、既存テストもそのまま通る。
- **`Image.source`**: FBX には glTF の画像番号が無いので、ローダ内でまとめた画像の通し番号を入れる。
- **BC7 はモード 6 のみ**(依頼文で許容)。
- **テストの PSNR しきい値**: 合成画像の BC7(滑らか)は 38 dB にした(モード 6 は 1 本の直線で 4 チャンネルを近似するため、R・G が独立に変わるグラデーションでは 40.8 dB 程度)。

## 範囲外で気づいたこと(未対応)

- **初回調理の CPU 時間の大半はデコードとミップ**: stb_image の 4096² PNG デコードが 1 枚あたり約 0.4 s、ミップは 4096² から float で全段作ってから上を捨てるため 22 s(CPU 合計)。先に 2048 へ縮小してから残りを作る、デコーダを速いものにする、で初回は大きく縮む。
- **2 回目の読み込みの大半は ufbx の解析(1.2 s)とメッシュ処理(1.2 s)**: メッシュ(MikkTSpace + 溶接)の結果もキャッシュすれば 1 s 未満にできる見込み。元 PNG の読み + ハッシュ(0.43 s)は、ファイルの更新時刻・サイズでの事前判定で省ける。
- **`zig build`(既定ステップ)は `gltf-info` / `asset-info` をビルドしない**ため、テストから参照されないコード(ローダ本体など)のコンパイルエラーを `zig build` / `zig build test` が見逃しうる。今回は `asset-info` を明示的にビルドして確認した。ツールを既定のビルドに含めるか、テストから入口を参照しておくとよい。
- **Zig 0.16 のテストランナー**: テスト内で `std.debug.print` すると、全テスト合格でも `zig build test` のステップが失敗扱いになった(診断用に一時的に入れて気づいた。今は入っていない)。
- New Sponza の FBX は Roughness / Metalness を別ファイルで参照しているが、同じ内容の詰め合わせ画像も同梱されている。単独の Roughness / Metalness 画像(本体で 60 枚強)は Kestrel では読まない。
- カメラ・ライトの変換は New Sponza にもフィクスチャにも該当データが無いので、実データでは未確認(Blender の FBX 出力にカメラ・ライトを足せばテストできる)。
- KTX2 のキャッシュは標準形式で書いているが、外部ツール(`ktx info` など)での確認はしていない(追加のダウンロードが許可範囲外のため)。自前のパーサでのみ検証した。
- Intel New Sponza のライセンスは CC-BY(版の記載なし)で、Intel の一般の利用規約との関係が不明。`assets/README.md` に注記した。
