# C2 報告: glTF 2.0 の読み込みと画像デコード(R0 前半)

担当: Claude(Opus 5.5)/ ブランチ `worktree-agent-aea516494863c3b08`(`fce288b` から分岐)/ 2026-11-27

## 結果

- 新しい層 `asset`(`src/asset/`)を `core` の直後に追加した。`platform` と `core` だけを使う。
- glTF 2.0 ローダ(.gltf / .glb / data: URI)、PNG・JPEG デコード(stb_image)、CPU ミップ生成、MikkTSpace 接線生成、`zig build gltf-info` を実装した。
- 参照アセットの取得スクリプト `tools/fetch-assets.ps1` と `assets/README.md`(ライセンス表)を追加した。**Sponza と DamagedHelmet はライセンス上の理由で既定の取得対象から外した**(後述。計測は手元で実施)。
- `zig build`、`zig build test`(92/92 合格。asset は 25 件)、`zig fmt --check src build.zig` が通る。回帰確認として `zig build smoke` も通した(validation errors=0)。

## 変更ファイル

| ファイル | 内容 |
|---|---|
| `build.zig` | `asset` をモジュール配列の `core` の直後に追加。ループ内で `addAssetCSources` を呼ぶ 1 行。末尾に `gltf-info` ステップと `addAssetCSources`(C の静的ライブラリ) |
| `.gitignore` | `/assets/external/` |
| `src/platform/file.zig`、`src/platform/root.zig` | 読み込み API を追加: `File.openRead` / `size` / `readAll`(Win32 `CreateFileW` / `GetFileSizeEx` / `ReadFile`)とテスト。既存 `writeAll` のローカル変数名だけ変更(新メソッド `size` との名前衝突) |
| `src/platform/third_party/stb/` | `stb_image.h`(無改変)、`LICENSE`、`README.md`、ビルド単位 `stb_image.c` |
| `src/platform/third_party/mikktspace/` | `mikktspace.c` / `.h`(無改変)、`README.md` |
| `src/platform/third_party/libc-shim/` | 自作の最小 libc ヘッダ(`stdlib.h` `string.h` `math.h` `assert.h` `stdio.h` `malloc.h` `kestrel_c.h`)と README |
| `src/asset/root.zig` | 層のルート(`gltf`、`image`) |
| `src/asset/c_alloc.zig` | C ライブラリの `malloc` / `realloc` / `free` / `acos` を、スレッドごとに指定したアリーナへ向ける export |
| `src/asset/image/root.zig`、`tests.zig` | デコード(`probe` / `decodeRgba8`)、ミップ(`mipCount` / `mipChainBytes` / `buildMipChain`)、sRGB 変換表 |
| `src/asset/gltf/root.zig` | 公開 API(`loadFile` / `loadMemory` / 型) |
| `src/asset/gltf/types.zig` | 出力形式(下の申し送り参照) |
| `src/asset/gltf/schema.zig` | `std.json` で読む glTF スキーマの部分集合 |
| `src/asset/gltf/accessor.zig` | アクセサの検証と密配列への展開 |
| `src/asset/gltf/geometry.zig` | トポロジ変換、フラット法線、MikkTSpace 呼び出し、溶接 |
| `src/asset/gltf/loader.zig` | ローダ本体 |
| `src/asset/gltf/tests.zig` | glTF のテスト |
| `src/asset/gltf_info.zig` | 確認ツール |
| `src/asset/testdata/` | 自作のテスト用 glTF / glb / PNG / JPEG と、それらを作る `generate.py`(Pillow 使用。再生成時だけ必要) |
| `tools/fetch-assets.ps1` | 参照アセットの取得(コミット固定 + ファイルごと SHA-256) |
| `assets/README.md` | アセットのライセンス表 |
| `tasks/claude/C2-gltf-images.md`、`tasks/claude/C2-report.md` | 依頼文の写しと本報告 |

`src/rhi/`・`src/rendergraph/`・`src/renderer/`・`src/app/`・`shaders/`・`README.md`・`tests/golden/`・`docs/` は触っていない。

## 実装の要点

### glTF ローダ

- 入力: `.gltf`(外部 `.bin`・外部画像、URI はパーセントデコード、基準はファイルのディレクトリ)、`.glb`(JSON + BIN チャンク、画像は bufferView 経由)、`data:...;base64,`(パディングあり/なし)。`loadMemory(base_dir = null)` ではファイル参照を `error.UnsupportedUri` にする。スキーム付き URI と絶対パスは拒否。
- JSON は `std.json.parseFromSliceLeaky`(未知フィールド無視)。
- アクセサ: 6 種の componentType、normalized(i8/i16 は −1 下限でクランプ)、byteStride、sparse(インデックスの昇順・範囲を検査、bufferView なしは 0 埋め)、min/max の要素数検査。範囲外・不整合はすべてエラー(`AccessorOutOfBounds` / `InvalidAccessor` / `InvalidBufferView` / `IndexOutOfRange` など)。**範囲検証は確保の前**に行う。要素数上限 2^28。
- メッシュ: 三角形リスト / ストリップ / ファンを三角形リストに(ストリップは仕様の式どおり巻き方向を保つ)。点・線は警告してスキップ。インデックスなしは連番。法線なしはフラット法線(頂点を展開してから溶接)。
- 接線: TANGENT が無いプリミティブは **MikkTSpace(参照実装そのもの)** で生成。UV はマテリアルの法線マップの texCoord(無ければ 0)。MikkTSpace は非インデックス入力が前提なので、展開 → 生成 → 全属性がビット一致する頂点を溶接して戻す(−0.0 と +0.0 は同一視)。UV が無い場合は法線に直交する任意の単位接線(w = 1)。
- マテリアル: metallic-roughness 一式、normal + scale、occlusion + strength、emissive、alphaMode / alphaCutoff、doubleSided、`KHR_texture_transform`(3x2 行列に変換、texCoord 上書き)、`KHR_materials_emissive_strength`。マテリアル未指定のプリミティブには既定マテリアルを 1 つ追加して指す。
- 色空間: 用途から決める。baseColor・emissive → sRGB、metallicRoughness・occlusion → 線形、normal → 線形(法線用ミップ)。**同じ glTF 画像が別の用途で使われたら、用途ごとに別の出力画像**にする(フィルタが違うため)。どのマテリアルからも参照されない画像はデコードしない(`stats.unused_images`)。
- 拡張: 対応 = `KHR_texture_transform`、`KHR_materials_emissive_strength`、`KHR_lights_punctual`、`KHR_mesh_quantization`。それ以外は `extensionsRequired` にあれば `error.UnsupportedExtension`、`extensionsUsed` だけなら警告ログ。
- シーン: `scene`(無ければ scenes[0]、それも無ければ親を持たないノード全部)から反復 DFS。TRS(四元数は正規化)または matrix。循環・多重親・範囲外は `InvalidNodeHierarchy`。メッシュを持つノードごとに `Instance`(ワールド行列、法線行列 = 上 3x3 の逆転置、行列式が負なら `mirrored`)。カメラ・ライトも同様に平坦化。シーン AABB はプリミティブの局所 AABB をワールド変換して合併。
- メモリ: 結果はすべて呼び出し側の `Arena` に確保し、配列同士はインデックスで参照。作業用に内部で 2 つのアリーナ(仮想 16 GiB を予約、必要分だけコミット)を使い、終了時に解放。**エラー時は出力アリーナを開始時のマークへ戻す**(テストで確認)。
- ログ: `core.log`(scope `gltf`)。単体テスト中は出さない(わざとエラーを起こすテストが多く、出力がノイズになるため)。

### 画像

- stb_image で PNG と JPEG(baseline / progressive)を RGBA8 に。確保は `STBI_MALLOC` 等 → `kestrel_c_*` → 呼び出し側のアリーナ。
- ミップ: 前段のミップから f32 で生成(量子化誤差を積まない)。各軸 2 タップ、奇数サイズは面積重み 3 タップ(非 2 のべき乗対応、平均値を保存)。sRGB は表で線形に戻してフィルタし、最近傍の 8bit sRGB コードへ戻す(256 段すべて往復一致をテスト)。アルファは線形。法線マップは xyz を [−1, 1] に戻して平均し再正規化。
- 並列化: `Options.scheduler` に `core.jobs.Scheduler` を渡すと画像ごとにジョブで並列処理する(依頼外の追加。`gltf-info` は既定で使う)。

## テスト

`zig build test` → `Build Summary: 26/26 steps succeeded; 92/92 tests passed`(asset 25 件、スキップ 0。外部アセットがある環境なので統合テストも実行された。無い環境では 2 件が `SkipZigTest`)。

| 対象 | 内容 |
|---|---|
| 三角形 1 枚 | `triangle.gltf`: 頂点・インデックス・既定マテリアル・インスタンス・AABB、UV なしの代替接線が法線と直交 |
| インデックスなし・トポロジ | `no_indices.gltf`: 連番、ストリップ・ファンの変換結果と巻き方向、点プリミティブのスキップ |
| sparse | `sparse.gltf`: bufferView ありの置換、bufferView なし(0 埋め)の置換、normalized u8 の色、byteStride |
| 3 段の階層 | `hierarchy.gltf`: TRS / matrix / TRS の合成を `core.math` の期待値と手計算(原点が (−9, 2, 1))の両方で比較。法線行列、ミラー判定、カメラ、スポット・平行光源、シーン AABB |
| data: URI | 全 .gltf フィクスチャがバッファを data: URI で持つ。`tangents.gltf` は画像も data: URI |
| 接線なし | `tangents.gltf`: 生成接線が正規化・法線と直交・w = ±1、平面の四角形で +X(UV の v が −Y なので従接線 −Y)、溶接後 4 頂点。法線なしの非平面パッチはフラット法線で 6 頂点。テクスチャ変換行列 |
| glb | `textured.glb`: bufferView 内の PNG、マテリアル係数、alpha / doubleSided、サンプラ変換、sRGB と線形の振り分け、ミップの配置と色の保存 |
| 外部ファイル | `external.gltf` + `external data.bin` + `external image.png`(パーセントエンコード URI)を `.zig-cache/kestrel-test/` に書き出して `loadFile` |
| 壊れた入力 | 範囲外アクセサ、bufferView がバッファ外、範囲外インデックス、ノード循環、未対応の必須拡張、不正 JSON 3 種、未対応バージョン、存在しないアクセサ・メッシュ・ノード参照、負の count、切り詰めた glb(ヘッダ不整合・BIN 途中切れ・7 バイト刻みの全長)→ すべてエラーで返りクラッシュしない。出力アリーナは元に戻る |
| 画像 | PNG(RGBA / RGB)の厳密一致、JPEG baseline / progressive(4 色の象限、誤差 ±4)、壊れた・切り詰めた入力のエラー、ミップ段数とサイズ(5x3、1x600 など)、奇数幅の平均保存、白黒市松の sRGB ミップが線形平均 0.5(= コード 188、素朴な平均なら 128)、法線ミップの再正規化、sRGB 符号化の往復 |
| 統合(あれば) | BoxTextured(三角形 12、画像 1、ミップ 9)、FlightHelmet(画像なしでジオメトリとマテリアル) |

## gltf-info(ReleaseFast、RTX 2080 機 / 7 スレッド中 6 を使用)

```
> zig build gltf-info -Doptimize=ReleaseFast -- assets/external/Sponza/glTF/Sponza.gltf
file          assets/external/Sponza/glTF/Sponza.gltf (0.16 MiB)
meshes        1
primitives    103 (skipped 0, generated normals 0, generated tangents 1)
vertices      192496
triangles     262267 (instanced 262267)
materials     25
textures      69
images        69 (sRGB 25, linear 44, unused in file 0), mips 751, pixels 362.7 MiB
instances     1
cameras       0
lights        0 (directional 0, point 0, spot 0)
bounds        min (-15.368, -1.012, -9.462) max (14.399, 11.435, 8.843)
output        378.9 MiB in the arena
time (ms)     total 496.1 = json 0.6 + buffers 2.9 + meshes 12.8 + image read 15.4 + images 460.4 + scene 0.0
images (ms)   wall 460.4 on 6 thread(s); CPU sums: decode 830.3, mips 1650.9
  (--single-thread)
time (ms)     total 1488.6 = json 0.5 + buffers 2.6 + meshes 13.7 + image read 18.5 + images 1450.2 + scene 0.0
images (ms)   wall 1450.2 on 1 thread(s); CPU sums: decode 575.1, mips 874.6

> zig build gltf-info -Doptimize=ReleaseFast -- assets/external/DamagedHelmet/glTF-Binary/DamagedHelmet.glb
file          assets/external/DamagedHelmet/glTF-Binary/DamagedHelmet.glb (3.60 MiB)
meshes        1
primitives    1 (skipped 0, generated normals 0, generated tangents 1)
vertices      14556
triangles     15452 (instanced 15452)
materials     1
textures      5
images        5 (sRGB 2, linear 3, unused in file 0), mips 60, pixels 106.7 MiB
instances     1
cameras       0
lights        0 (directional 0, point 0, spot 0)
bounds        min (-0.947, -0.901, -1.187) max (0.942, 0.901, 0.813)
output        107.8 MiB in the arena
time (ms)     total 177.1 = json 0.1 + buffers 1.3 + meshes 14.7 + image read 0.0 + images 160.6 + scene 0.0
images (ms)   wall 160.6 on 6 thread(s); CPU sums: decode 162.4, mips 387.4
  (--single-thread)
time (ms)     total 394.3 = json 0.1 + buffers 1.5 + meshes 17.0 + image read 0.0 + images 375.5 + scene 0.0
images (ms)   wall 375.5 on 1 thread(s); CPU sums: decode 115.6, mips 259.7
```

内訳の意味: `buffers` はファイル読み込みと base64 展開、`meshes` はアクセサ展開・接線生成・溶接、`image read` は画像ファイルの読み込みとヘッダ解析、`images` はデコード + ミップの壁時計時間(並列時の CPU 合計は次の行)。
参考: MetalRoughSpheres は 50 万三角形すべてで接線を生成するため `meshes` が 628 ms、FlightHelmet は合計 425 ms、BoxTextured は 1.4 ms。

## 取り込んだ C コード

| ライブラリ | 出典・コミット | ライセンス | 確認方法 |
|---|---|---|---|
| stb_image v2.34 | nothings/stb `6b5799bae8a1fe3792691ef4b72ae26434c3e799` | MIT または Unlicense の選択制 → **MIT を選択** | 同コミットの `LICENSE` とヘッダ末尾を読んだ。`docs/research/licenses.md` の記載(同コミット)とも一致 |
| MikkTSpace | mmikk/MikkTSpace `3e895b49d05ea07e4c2133156cfa94369e19e409` | zlib(Copyright (C) 2011 Morten S. Mikkelsen) | `.c` / `.h` 冒頭の許諾文を読んだ(リポジトリに LICENSE ファイルは無く、GitHub もライセンス未検出) |

どちらも無改変で `src/platform/third_party/` に置き、README にコミットと SHA-256 を書いた。C ランタイムはリンクしない(`libc-shim/` が標準ヘッダを差し替え、`memcpy` 等は Zig の compiler_rt、確保は Kestrel のアリーナ)。

## アセットのライセンス(詳細は `assets/README.md`)

取得元はすべて KhronosGroup/glTF-Sample-Assets `e124e8d8d7330a5372bc2b4d00d39a4a9d7997ea`。ダウンロードしたファイルは GitHub のツリーの blob SHA-1 とも照合した(102 ファイル全一致)。

| アセット | ライセンス | 既定で取得 | 表示 |
|---|---|---|---|
| BoxTextured | CC-BY-4.0(テクスチャの Cesium ロゴは商標で対象外) | する | © 2017 Cesium, CC BY 4.0 |
| MetalRoughSpheres | CC-BY-4.0 | する | © 2017 Analytical Graphics, Inc. (Ed Mackey), CC BY 4.0 |
| FlightHelmet | CC0-1.0 | する(DamagedHelmet の代わりに追加) | 不要 |
| Sponza | LicenseRef-CRYENGINE-Agreement(© 2016 Crytek) | **しない**(`-IncludeRestricted` で取得) | — |
| DamagedHelmet | CC-BY-4.0(ctxwing)**+ CC-BY-NC-4.0**(theblueturtle_、元モデル) | **しない**(同上) | — |

## 設計・依頼から外れた判断

1. **Sponza と DamagedHelmet を既定の取得対象から外した。** 依頼文の規則「ライセンスが不明・非商用限定のものは取得対象から外して報告する」に従った。DamagedHelmet は元モデルが CC-BY-NC-4.0 の派生物(非商用限定)。Sponza はリポジトリ内のライセンス文が cryengine.com の CRYENGINE 利用規約への参照だけで、その規約は CRYENGINE で作るゲームを前提にしており、他エンジンでの利用可否が書かれていない(不明)。ただしオーケストレーターから両者での計測を求められたため、`-IncludeRestricted` で手元(`assets/external/`、git 管理外)に取得して `gltf-info` を走らせた。**参照シーンとして Sponza を使い続けるか、スクリーンショットを公開してよいかはプロジェクトとして判断が必要。** 代わりに CC0 の FlightHelmet を既定に加えた。CC-BY 系で Sponza 級の建築シーンは同リポジトリに無い。
2. **platform の file 層に読み込み API を足した。** 依頼は「platform の file 層を使う」だが、既存の層には書き込みしか無かったため。
3. **C コードは静的ライブラリにした**(`build.zig` の `addAssetCSources`)。C ソースを `asset` モジュールへ直接足すと、`asset` を import するだけで使わない engine / rhi / renderer / app のテストやバイナリにもオブジェクトがリンクされ、Zig 側の `kestrel_c_*` が解析されないため未定義シンボルになる。アーカイブなら参照時だけ取り込まれる。C には UBSan を掛けない(stb_image が負値シフト等に依存)。
4. **C ランタイムをリンクせず libc シムで済ませた。** `link_libc` を立てると kestrel.exe 全体が mingw CRT を持つことになり、Codex 側に影響するため。
5. **頂点は SoA(ストリームごとの配列)にした。** 理由: (a) 深度・影・BVH・可視性バッファなど位置だけを読むパスが多く、帯域が減る、(b) RENDERING.md の bindless / 頂点プル(バッファ参照)と相性がよい、(c) 後のクッカーで量子化・圧縮をストリーム単位で選べる。全ストリームは同じ長さで、無い属性は既定値(法線 +Z、接線 (1,0,0,1)、UV 0、色 1)を入れてある。
6. 接線は、法線マップの有無に関係なく **TANGENT の無い全プリミティブ** で生成する(レンダラが常に接線を持てるように)。溶接でファイルの頂点順・頂点数は変わる。
7. 画像を用途(sRGB / 線形 / 法線)ごとに別の出力画像として持つ。参照されない画像はデコードしない。
8. 画像の並列処理(`Options.scheduler`)を足した(依頼外。非同期ロードではなく同期の並列化)。
9. UV は 2 組(TEXCOORD_0/1)と COLOR_0 だけを持つ。texCoord が 2 以上を指すスロットは警告して 0 にする。スキン・モーフ・アニメーションは読まない(範囲外)。ソースの無いテクスチャ(例: `KHR_texture_basisu` だけのもの)はスロットを空にして警告。
10. テスト用ファイルは Python(Pillow)の `generate.py` で作り、生成物をコミットした(テスト実行に Python は不要)。ファイル I/O のテストは `.zig-cache/kestrel-test/` に書く(リポジトリ直下で `zig build test` を実行する前提。既存テストと同じ)。

## R0 後半(GPU 側)への申し送り

**データ形式**(`asset.gltf.Scene`、すべて呼び出し側アリーナ内、配列同士はインデックス参照)

- 頂点ストリーム: `positions: []Vec3`(12 B 詰め)、`normals: []Vec3`、`tangents: []Vec4`(w = 従接線の符号。`bitangent = cross(N, T.xyz) * w`)、`texcoords0/1: []Vec2`、`colors: []Vec4`(線形 RGBA)。全ストリームは同じ長さで、同じ頂点番号で引ける。
  - 注意: `Vec3` 配列をそのまま storage buffer に置く場合、std430 の `float3[]` は 16 B 刻みになる。`float[]` で `i * 3` 読みするか、頂点入力で `R32G32B32_SFLOAT` を使うか、アップロード時に詰め替える。
- `indices: []u32` はプリミティブの `vertex_offset` からの相対値(indexed draw の vertexOffset / base vertex にそのまま使う)。三角形リストのみ。
- `Primitive`: `vertex_offset/count`、`index_offset/count`、`material`(常に有効)、局所 `bounds`、`attributes`(ファイル由来か生成かのビット)。`Mesh` は `primitives` の連続範囲。
- `Instance`: メッシュを持つノードごとに 1 つ。`world`(列優先 Mat4、`core.math` 規約)、`normal`(上 3x3 の逆転置を Mat4 に入れたもの)、`mesh`、`node`、`flags`。**`mirrored` が立つインスタンスは巻き方向が逆**なので、前面判定を反転するかカリングを変える。同じメッシュの複数配置はメッシュ番号を共有する(インスタンス描画にまとめられる)。
- `Material`(extern struct、224 B): 係数類 + 5 つの `TextureRef { texture, texcoord, uv_transform[6] }`。`texture == none (0xffffffff)` は未使用。`uv_transform` は列優先 3x2: `uv' = (m0,m1)*u + (m2,m3)*v + (m4,m5)`。GPU に置くときは std430 の配列規則に注意(scalar layout か詰め替え)。`double_sided = 1` はカリング無効、`alpha_mode` は opaque / mask(`alpha_cutoff`)/ blend。
- `Texture { image, sampler }`。`Sampler` は mag / min / mipmap の各フィルタ、`use_mips`(glTF の min filter がミップ無し指定なら 0 → maxLod = 0 に)、wrap U / V。サンプラ未指定は linear / linear / linear / repeat。

**色空間と画像**

- すべて RGBA8、行は詰め(幅 × 4 B)、先頭行が画像の上。`color_space == .srgb` は `VK_FORMAT_R8G8B8A8_SRGB`、`.linear` は `R8G8B8A8_UNORM` で作る。sRGB は baseColor と emissive だけ。
- ミップは画像ごとに連続して `pixels` に入り、`mips[first_mip ..][0..mip_count]` の `offset` は `pixels` 先頭からの絶対位置。そのまま `vkCmdCopyBufferToImage` の領域にできる(bufferRowLength = 0)。
- 法線マップは線形、RGB = n * 0.5 + 0.5(z も格納済み、各ミップで再正規化済み)。metallicRoughness は G = roughness、B = metallic、occlusion は R。
- Sponza は 363 MiB の非圧縮テクセルになる。アップロード後はアリーナごと解放してよい(BCn 圧縮は V1 のクッカーで)。

**座標規約**

- glTF と `core.math` は同じ(右手系、+Y 上、−Z 前、CCW が表)ので、軸変換はしていない。UV 原点は左上で、画像も上の行から並ぶので Vulkan では反転不要。
- 行列は列優先、`world = parent * local`。

**カメラ・ライト**

- `Camera`: `world`(カメラはローカル −Z を向く。ビュー行列は `world` の逆)、`yfov`(ラジアン)、`aspect_ratio`(0 ならビューポートから)、`znear`、`zfar`(無限遠は +inf → `Mat4.perspectiveReversedZInfinite`)、正射影は `xmag` / `ymag`。
- `Light`(KHR_lights_punctual): ワールドの `position` / `direction`(正規化済み)、`color`(線形)、`intensity`(平行光源は lux、点・スポットは candela)、`range`(0 = 無限)、スポットの内外コーン角(ラジアン)。
- Sponza も DamagedHelmet もカメラ・ライトを持たないので、R0 のビューアは既定カメラと太陽光を自前で置く必要がある。シーンの `bounds` は初期カメラ位置の決定に使える。

**使い方**

```zig
var arena = try core.memory.Arena.init(8 << 30); // 予約のみ
const scene = try asset.gltf.loadFile(&arena, "assets/external/Sponza/glTF/Sponza.gltf", .{ .scheduler = sched });
// ... GPU へアップロード ...
arena.reset(); // または deinit
```

## 範囲外で気づいたこと(未修正)

- `docs/research/licenses.md` に MikkTSpace(zlib)と、参照アセット(Sponza の CRYENGINE 規約、DamagedHelmet の CC-BY-NC)の記載が無い。ROADMAP / RENDERING が「Sponza 級」を参照シーンにしている点と合わせ、Sponza を使うかの判断を文書に残すべき。
- `docs/ROADMAP.md` では glTF 取り込みと画像が V1 の項目になっているが、本タスクで R0 の前提として実装した。状態欄の更新が必要。
- `AGENTS.md` のディレクトリ一覧に `src/asset/`・`tools/`・`assets/` が無い。
- Zig 0.16 のビルドランナーは、テストが標準エラーに何か書くと、合格していても `failed command: ...` という行を出す(終了コードは 0)。紛らわしいので、ログを出すテストのある層は同様に抑制するか、扱いを決めておくとよい。
- `.gitattributes` は `*.png` と `*.spv` だけを binary 指定している。`.jpg` / `.glb` / `.bin` は自動判定に頼っている(今回のファイルは NUL を含むので binary 扱いになる)。
- 依頼文の写し `tasks/claude/C2-gltf-images.md` には `Co-Authored-By` 行を付ける指示が残っているが、途中でオーケストレーター経由の指示で付けないことになり、このブランチのコミットからは外した。
