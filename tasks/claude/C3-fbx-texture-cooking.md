# C3: FBX の読み込み(ufbx)とテクスチャの圧縮(BC7 / BC5)

担当: Claude のサブエージェント(Opus 5.5、effort medium)。**専用の git worktree** で作業する。Codex が同時に R0a(T11)で `src/rhi/`・`src/rendergraph/`・`src/renderer/`・`src/app/`・`shaders/`・`README.md`・`tests/golden/` を変更しているので、**それらには触らない**。`build.zig` は、C ソースの追加と確認用ツールのステップだけにする。

まず `AGENTS.md`(Zig 0.16 の注意点、**検証はヘッドレス**)、`docs/ROADMAP.md`(R0)、`tasks/claude/C2-report.md`(asset モジュールの設計と R0 への申し送り)、`src/core/math/README.md`(座標規約: 右手系、+Y 上、−Z 前、メートル)、`assets/README.md`、`docs/research/licenses.md` を読むこと。

## 目的

R0 の参照シーンを **Intel の New Sponza**(ユーザーが FBX とテクスチャを用意済み)にする。そのために次の 2 つを作る。

1. **FBX を直接読む**ローダ(出力は glTF ローダと同じ `asset.gltf.Scene`。レンダラはファイル形式を意識しない)
2. **テクスチャの圧縮とキャッシュ**: New Sponza は 4096² の PNG が 161 枚あり、RGBA8 + ミップで約 13 GiB になる。BC7 / BC5 + 最大辺 2048 で約 0.84 GiB に収める

## 入力ファイル(ユーザー提供、`C:\Users\Kawabata Haruki\Downloads\`)

| zip | 中身 | 扱い |
|---|---|---|
| `New_Sponza_001_fbx.zip` | `New_Sponza_001.fbx`(約 295 MB) | 使う |
| `NewSponza_Curtains_FBX.zip` | `NewSponza_Curtains_FBX.fbx`(約 387 MB) | 使う(カーテンの追加パッケージ) |
| `textures_01.zip`・`textures_02.zip`・`textures_03.zip` | 4096² PNG 149 枚(`<name>_BaseColor`・`_Normal`・`_Roughness`・`_Metalness`・`_Roughness<name>_Metalness` など) | 使う |
| `curtain_textures.zip` | カーテン用 PNG 12 枚 | 使う |
| `New_Sponza_002_maxfile.zip` | 3ds Max の `.max` | **使わない・展開しない**(ユーザー指示) |

- 展開先は **`E:\KestrelAssets\IntelSponza\`**(リポジトリと worktree の外。**コミットしない**)。zip ごとに空のサブディレクトリへ展開し、中のファイルを実行しない。展開前に空き容量を確認し、10 GB 未満なら展開せずに報告する。
- **ライセンス**: Intel Graphics Research Samples のページ(https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-research/samples.html)に「Creative Commons Attribution license」とある(バージョンの記載なし。2026-11-27 に確認)。`assets/README.md` に、アセット名・ライセンス(CC-BY、バージョン未記載)・クレジット(© Intel Corporation)・取得元・ユーザーが手動で入手したこと・展開先を書く。Intel の一般の利用規約(Terms of Use)との関係が明確でない点も注記する。

## やること

1. **ufbx の取り込み** `src/platform/third_party/ufbx/`:
   - 公式リポジトリ(https://github.com/ufbx/ufbx)の**タグ付きリリース**から `ufbx.c` / `ufbx.h` を無改変で取り込む。**ライセンスをソース内の表記で一次確認**し(MIT と Unlicense の選択制のはず)、README にライセンス・出典・コミット・SHA-256 を書く。`docs/research/licenses.md` にも行を足してよい(この 1 ファイルだけは docs の変更を許可する)。
   - C2 と同じく静的ライブラリとしてビルドし、メモリ確保は ufbx のアロケータ設定で Kestrel 側(アリーナ)に向ける。libc が必要な関数は `libc-shim/` を最小限拡張して賄う(ufbx の `UFBX_NO_LIBC` 等の構成があれば使う。std ソースと同様、ufbx のソースで確かめること)。
2. **FBX ローダ** `src/asset/fbx/`:
   - 出力は **`asset.gltf.Scene` と同じ型**(既存の glTF 側の API・型・フィールドは変えない。追加だけ)。`asset.loadScene(path, options)` のような拡張子で振り分ける入口を足してよい。
   - **単位と軸**: ufbx の変換機能で**メートル・Y 上・右手系**に正規化する(3ds Max は cm・Z 上)。ジオメトリック変換(ピボット)も ufbx に解決させる。
   - **メッシュ**: 面ごとのマテリアルでプリミティブに分割、三角形化、法線(無ければ生成)、UV0/UV1、頂点カラー。接線は既存の MikkTSpace 経路で生成(FBX の接線は使わない)。同一メッシュの複数配置はメッシュを共有する。
   - **マテリアル**: ufbx の PBR 対応づけ(3ds Max Physical Material など)で baseColor・metallic・roughness・normal・emissive・opacity を取り出し、glTF と同じ `Material` に詰める。New Sponza のテクスチャは**ファイル名の規則**(`<name>_BaseColor` など)が明確なので、FBX の対応づけが欠けていても規則から補えるようにする。`_Roughness<name>_Metalness` の詰め合わせ画像は、**どのチャンネルが roughness / metalness かを実際の画素(単独の `_Roughness` / `_Metalness` 画像との比較)で確かめてから**、glTF 規約(G = roughness、B = metalness)の metallicRoughness として使う(必要なら入れ替える)。
   - **テクスチャのパス**: FBX 内のパスは作者の PC の絶対パス。`Options.texture_search_dirs` を指定させ、**ファイル名(大文字小文字を無視)で探す**。見つからないものは警告して既定値(白・平らな法線)にする。
   - カメラ・ライトは ufbx が返すものを glTF と同じ形で平坦化(無ければ空でよい)。
3. **テクスチャの圧縮** `src/asset/image/`:
   - **BC7**(baseColor・emissive は sRGB、metallicRoughness・occlusion は線形)と **BC5**(法線マップ。RG に xy、z はシェーダで再構成)。ミップは既存の CPU 生成(sRGB は線形でフィルタ、法線は再正規化)のあとで各段を圧縮する。
   - エンコーダは、ライセンスを確認したうえで既存の実装を取り込むか(例: bc7enc 系、Intel ISPC Texture Compressor など。C/C++ のビルド手間も考える)、Zig で自作する(BC7 はモード 6 を中心にした実装でもよい)。**どれにしたかと理由、品質(元画像に対する PSNR、ミップ 0)と速度を報告**する。
   - 最大辺の制限(`Options.max_texture_size`、既定 2048)。縮小はミップ生成と同じフィルタ。
   - **出力は既存の `Scene.pixels` と `MipLevel`、`Image.format`(`asset.gltf.ImageFormat`: `rgba8` / `bc7` / `bc5`、オーケストレーターが追加済み)に従う**。ブロック圧縮のミップは 4×4 ブロック単位に切り上げて格納し、`MipLevel.width/height` はテクセル数のまま。`Options.compress`(`.none` / `.bc`)で選べ、既定は `.none`(既存の glTF テストと挙動を変えない)。
   - **ディスクキャッシュ**: 圧縮は重いので、`(元ファイルの内容ハッシュ, 用途, 設定)` をキーに結果をキャッシュする(KTX2 形式を推奨。中身を外部ツールで確かめられるため)。場所は `Options.cache_dir`(例: `E:\KestrelAssets\cache\`)。壊れたキャッシュは捨てて作り直す。画像ごとにジョブで並列化。
4. **確認ツール**: `gltf-info` を拡張するか `asset-info` を足し、FBX と glTF の両方で、数・AABB・テクスチャの形式別の枚数と総バイト数・時間内訳(解析 / デコード / ミップ / 圧縮 / キャッシュ読み)を出す。
5. **テスト**(`zig build test`、ネットワークも外部アセットも不要):
   - 小さな FBX フィクスチャ(**Blender をヘッドレス(`blender -b --python`)で動かして生成**。生成スクリプトもコミット。手元に Blender 4.5 がある): 単位と軸の変換(cm・Z 上の立方体がメートル・Y 上になる)、階層とインスタンス、面ごとのマテリアル分割、テクスチャのファイル名検索、壊れた FBX でエラーが返ること。
   - BC7 / BC5: 既知の画像の往復(デコードは自前のテスト用デコーダか、既知の正解ブロック)で PSNR が閾値以上、ミップ段数とブロック切り上げ、キャッシュのヒットと破損時の作り直し。
   - 外部アセット(New Sponza)がある場合だけ走る統合テストは、無ければ `error.SkipZigTest`。
6. **New Sponza で実測**(ReleaseFast): `New_Sponza_001.fbx` とカーテンをそれぞれ読み、メッシュ・プリミティブ・三角形・マテリアル・テクスチャの数、欠けたテクスチャの一覧、**圧縮後の総テクスチャ容量**、初回(キャッシュなし)と 2 回目(キャッシュあり)の読み込み時間を報告する。

## やらないこと

- GPU へのアップロード、描画、シェーダ(R0a で Codex が担当。BC 形式のアップロードも Codex 側)
- 3ds Max ファイル(`.max`)の利用
- `src/rhi/`、`src/rendergraph/`、`src/renderer/`、`src/app/`、`shaders/`、`README.md`、`docs/`(`docs/research/licenses.md` を除く)の変更
- New Sponza のファイル・変換結果・キャッシュのコミット

## 進め方と納品

- 作業はこの worktree のブランチで行い、区切りごとにコミットしてよい(プッシュはしない)。**コミットメッセージに `Co-Authored-By` 行は付けない。**
- 完了時に `zig build`、`zig build test`、`zig fmt --check src build.zig` を通す(GPU を使うステップを走らせる場合はヘッドレスのものだけ)。報告を `tasks/claude/C3-report.md`(日本語)に保存してコミットする。報告には、変更ファイル一覧、テスト結果、取り込んだ C コードとライセンス、BC エンコーダの選択と品質・速度、New Sponza の実測、チャンネル配置の確認結果、R0 の GPU 側への申し送り(BC のアップロード、法線の z 再構成、`texture_search_dirs` と `cache_dir` の指定方法)、設計から外れた判断を書く。
