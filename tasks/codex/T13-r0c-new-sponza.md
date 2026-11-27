# T13: R0 の仕上げ — Intel New Sponza を参照シーンにする、空の帯状ムラを直す(R0c)

まず `AGENTS.md`(**検証はヘッドレス。ウィンドウを開く実行は検証で走らせない**)、`docs/ROADMAP.md`(R0)、`docs/RENDERING.md` §6・§7、`tasks/claude/C3-report.md`(特に「R0(GPU 側)への申し送り」)を読むこと。T11(R0a)と T12(R0b: 空・大気、IBL、カスケード影、自動露出、ブルーム)を前提にする。

C3 で `asset.loadScene`(拡張子で glTF / FBX を振り分け)、BC7 / BC5 の圧縮、KTX2 のディスクキャッシュ、`texture_search_dirs` が入った。R0 の参照シーンを New Sponza にして、描画を「見て美しい」水準に仕上げる。

## 0. 先に直すこと: 空に帯状のムラ(段)が見える

T12 のスクリーンショット `zig-out/t12/spheres-day.png`・`spheres-evening.png` で、空に横方向の帯が見える。夕方は等高線のような波状の帯がはっきり出る。

- オーケストレーターの確認(2026-11-27): 昼の画像の x = 200 の列を上から 6 px おきに読むと、R が `106, 106, 106, 108, 108, 109, 109, 109, 110, 110, 112, …` と、平らな区間のあとに 2 段まとめて上がる。トーンマップ後のディザ(`pbr_post.slang`)は入っているので、8 bit 量子化だけでは説明できない。空そのもの(スカイビュー LUT の解像度・パラメータ化・補間、空を描くパス、ブルームの合成など)に段がある疑い。
- **原因を特定して直す**(推測で終わらせない。デバッグ表示や LUT の中身の読み戻しで、どこで段ができるかを示す)。
- **回帰テストを足す**(ヘッドレス): 空だけが写る構図(昼 45°・夕方 5°)を描き、列ごとの輝度の行方向の変化に段(周囲の傾きから外れた跳び)が無いことを数値で確かめる。**修正前のコードで落ちることを確認してから**直すこと。閾値と判定方法は報告に書く。

## やること

1. **New Sponza を読む**(`src/app/`):
   - `--model PATH` を複数回指定できるようにし、全部を 1 つのレンダシーンに並べる(本体とカーテンは同じ座標系でそのまま重なる)。読み込みは `asset.loadScene`。
   - `--texture-dir DIR`(複数可)を `texture_search_dirs` に、`--asset-cache DIR` を `cache_dir` に、`--compress bc|none`(既定 `none`。既存の glTF テストの挙動を変えない)と `--texture-max-size N`(既定 2048)を渡す。テクスチャの調理は `core.jobs` のスケジューラで並列に。
   - 起動時のログに、読み込みの時間内訳(解析・テクスチャ・GPU アップロード)と、GPU メモリの使用量(バッファ・画像の別)を出す。
2. **New Sponza で正しく見えること**(ヘッドレスのスクリーンショットで確かめる):
   - BC7 sRGB / BC7 線形 / BC5 の各形式が正しく描けていること(`--debug-view` の baseColor・法線・roughness・metallic でも撮って確かめる)。
   - alpha mask(`dirt_decal_usd`、cutoff 0.1)、半透明(`glass`・`lamp_glass_01_usd`)、両面(カーテン)。
   - 太陽の影: 中庭に差し込む日差しで回廊・柱の影が出ること。カスケードの範囲(現在 80 m)とバイアスを、Sponza の寸法で影の欠け(peter-panning)や縞(acne)が出ないように調整する。
   - 自動露出: 明るい中庭と暗い回廊の両方で破綻しないこと。
   - 電球(`light_bulb_usd`、C3 の報告では emissive 1)は、昼の露出で見えなくてよいが、`--exposure-compensation` を上げた暗い構図で光って見えること。強さを変えるなら根拠を報告に書く。
3. **固定の視点セット**: Sponza 用のカメラ位置を数か所(中庭の全景、回廊の奥行き、カーテンの寄り、上から見下ろし)決め、`--camera-eye/--camera-target/--camera-fov` で再現できるように報告とビルドステップに書く。
4. **ビルドステップ**: `zig build gpu-test -Dsponza-dir=<dir>`(または同等)で、ディレクトリがあれば New Sponza の読み込みとスクリーンショットを走らせ、無ければスキップする。New Sponza の画像は**ゴールデンにしない**(アセットがリポジトリに無いため)。検証層 error・warning 0、フレーム中のヒープ確保 0、同期パイプライン生成 0 は確かめる。
5. **性能の計測**: 1920×1080 ヘッドレスで、中庭の全景の視点のパス別 GPU 時間(p50 / p99)。New Sponza は 574 万三角形・448 プリミティブあるので、深度プリパスと影 4 段の負担を必ず数字で出す。**16.6 ms を超えるなら**、どのパスが重いかと、M3(ビジビリティバッファ、カリング)を待たずに打てる軽い対策(例: カスケードごとの視錐台カリングを CPU で、影の更新頻度)を入れて、前後の数字を報告する。

## やらないこと

- `src/asset/`・`src/platform/third_party/`・`tools/`・`assets/` の変更(必要な不具合を見つけたら報告に書く)、`docs/` の編集、コミット
- New Sponza のファイル・キャッシュ・スクリーンショットのコミット(`zig-out/` と `E:\KestrelAssets\` に置くだけ)
- 仮想シャドウマップ(M5a)、GI(M5b)、SSR(M5c)、AA(M6)、間接描画とクラスタ(M3)
- ウィンドウを開く実行での検証

## アセットの場所(この PC)

- 本体: `E:/KestrelAssets/IntelSponza/New_Sponza_001_fbx/New_Sponza_001.fbx`、テクスチャ: `E:/KestrelAssets/IntelSponza/textures_01`・`textures_02`・`textures_03`
- カーテン: `E:/KestrelAssets/IntelSponza/NewSponza_Curtains_FBX/NewSponza_Curtains_FBX.fbx`、テクスチャ: `E:/KestrelAssets/IntelSponza/curtain_textures`
- キャッシュ: `E:/KestrelAssets/cache`(C3 で調理済み。キャッシュがあれば読み込みは約 5 s)
- 正確なパスは `E:/KestrelAssets/IntelSponza/` を列挙して確かめること。3ds Max のファイル(`.max`)は使わない。

## 完了条件

- `zig build`、`zig build test`、`zig build smoke`、`zig build gpu-test`(New Sponza のディレクトリ指定あり・なしの両方)、`zig build smoke-gpu`(ヘッドレス)が通る
- 既存のゴールデン(三角形・立方体・材質球)と graph10 の偏執モード一致が変わらないこと。空の修正で材質球の見た目が変わるならハッシュを更新してよい(理由を報告に書く)
- 検証層の error・warning 0、フレーム中のヒープ確保 0、フレーム中の同期パイプライン生成 0
- 報告に: 0 の原因と修正・回帰テストの判定方法と修正前に落ちた結果、New Sponza のスクリーンショット(視点ごと、昼と夕方、デバッグ表示)、読み込み時間の内訳と GPU メモリ使用量、パス別 GPU 時間、調整した値(カスケード範囲・バイアス・電球)とその根拠
