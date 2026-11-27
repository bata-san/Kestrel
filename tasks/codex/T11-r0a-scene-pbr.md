# T11: 参照シーンビューア前半 — シーンのアップロード、フライカメラ、HDR のフォワード PBR(R0a)

まず `AGENTS.md`(**検証はヘッドレス。ウィンドウを開く実行は検証で走らせない**)、`docs/ROADMAP.md`(描画先行。R0 は「参照シーンのビューア」)、`docs/RENDERING.md` §3・§7、`docs/ENGINE.md` §3・§4・§6、`src/core/math/README.md`(座標規約・Reversed-Z)、`tasks/claude/C2-report.md` の「R0 後半(GPU 側)への申し送り」を読むこと。M1a〜M1c・M2a(RHI、TLSF、アップロード、bindless、レンダーグラフ、パイプライン管理、シェーダのマニフェストと構造体生成、ホットリロード)を前提にする。

R0 は 2 つに分ける。**R0a(このタスク)= シーンを正しく PBR で描く**。R0b(次)= 物理ベースの空と大気、空からの環境光(IBL)、太陽の影、自動露出、ブルーム。

同時に Claude のサブエージェント(C3)が `src/asset/`・`src/platform/third_party/`・`tools/`・`assets/` で、**FBX ローダ(Intel New Sponza 用)と BC7 / BC5 のテクスチャ圧縮**を作っている。**それらには触らない**。シーンはすべて `asset.gltf.Scene`(glTF でも FBX でも同じ型)で受け取る。

## やること

1. **レンダシーン**(`src/renderer/scene/` など): `asset.gltf.Scene` から GPU 用の平坦な表現を作る。
   - 頂点ストリーム(SoA)・インデックス・マテリアル・インスタンス(ワールド行列・法線行列・フラグ)をストレージバッファに置き、BDA で読む。構造体は T10 の仕組み(Zig の `extern struct` → 生成した Slang)で共有する。`Vec3` の配列は std430 の 16 B 刻みに注意(C2 の申し送り)。
   - テクスチャは bindless のテーブルに登録し、glTF のサンプラ状態(フィルタ、ラップ、`use_mips`)を事前定義サンプラに対応づける。**`Image.format`(`rgba8` / `bc7` / `bc5`、`asset.gltf.ImageFormat`)に従ってアップロードする**。BC 形式は `BC7_SRGB_BLOCK` / `BC7_UNORM_BLOCK` / `BC5_UNORM_BLOCK` で作り、ブロック単位のコピー領域を使う(ミップは 4×4 に切り上げて格納、`MipLevel.width/height` はテクセル数)。BC5 の法線は z をシェーダで再構成する。`textureCompressionBC` が無い GPU ではエラーで終了してよい(T0〜T2 の対象 GPU はすべて対応)。
   - **ゲーム側との境界**: レンダラは「レンダシーン(インスタンス・マテリアル・ライト・カメラの平坦な配列)」だけを入力にする。後で ECS(`engine`)から毎フレーム抽出する形に差し替えられるようにし、`asset` からの変換はその 1 つの作り方として分ける。
   - ロードはフレームの外(起動時)。フレーム中のヒープ確保 0 を保つ。
2. **カメラ**:
   - フライカメラ: WASD + QE(上下)、右ドラッグで視点回転、Shift で加速、ホイールで移動速度を変える。`core.math` の `perspectiveReversedZInfinite` と `lookTo`。初期位置はシーン AABB から決める。シーンにカメラがあれば `--camera-index N` で選べる。
   - **ヘッドレス用**: `--camera-eye x,y,z --camera-target x,y,z --camera-fov deg` で固定できる(スクリーンショットとゴールデン用)。
3. **描画パス**(すべてレンダーグラフ上):
   - **深度プリパス**(opaque と alpha mask。mask は discard)→ **フォワードの不透明パス**(深度 EQUAL、HDR の `R16G16B16A16_SFLOAT`)→ **半透明パス**(alpha blend、インスタンス単位で奥から手前にソート)→ **トーンマップ** → 出力(スワップチェーン / ヘッドレスの読み戻し)。
   - `mirrored` フラグのインスタンスは前面の巻き方向を反転する。`double_sided` はカリング無効。動的状態でまとめ、パイプライン数を増やしすぎない(T10 の順列上限に収める)。
   - ドローはプリミティブ単位の `vkCmdDrawIndexed`(push constants でインスタンス番号とマテリアル番号)でよい(間接描画は M3)。
4. **シェーディング**(Slang):
   - Cook-Torrance: GGX 分布、高さ相関 Smith の可視項、Schlick の Fresnel、拡散は Lambert。**多重散乱のエネルギー補償**(DFG の LUT を起動時にコンピュートで作る)。
   - baseColor・metallicRoughness(G = roughness、B = metallic)・法線マップ(MikkTSpace の規約: 頂点で補間した接線と符号から従接線を作る)・occlusion(環境光にだけ掛ける)・emissive(`emissive_strength` を含む)・alpha mask・`KHR_texture_transform`・頂点カラー。
   - **ライト**: 平行光(太陽。シーンに無ければ既定の 1 灯、照度は lux)、`KHR_lights_punctual` の点・スポット(光度は candela、glTF 仕様の距離減衰と `range` の窓関数)。数十灯までは全ライトのループでよい(クラスタは後)。
   - **環境光は仮置き**: 半球の定数(空色と地面色)× occlusion。R0b で空からの IBL に置き換える。
   - **露出とトーンマップ**: 物理カメラの EV100(手動。キーで上下、`--ev100` で指定)→ **AgX**(既定)と ACES の切り替え → sRGB 出力、バンディング防止のディザ。
5. **デバッグ表示**: baseColor・法線(ワールド)・roughness・metallic・occlusion・emissive・ライティングのみ・UV、をキーと `--debug-view <name>` で切り替え。デバッグ描画(線分のリスト: AABB、ライトの位置と向き、座標軸)のパスを 1 つ用意する(テキストは後)。
6. **GPU タイムスタンプ**: パスごとの GPU 時間をタイムスタンプクエリで取り、`--metrics-out` の `summary.json` にパス別の p50 / p99(ms)を出す(以降の全フェーズの性能評価の土台)。
7. **テスト用シーンとゴールデン**(すべてヘッドレス):
   - **手続き生成の材質球グリッド**(`--scene spheres`: roughness × metallic の 7×7、白い床、太陽 1 灯)。外部アセット不要。256×256 のゴールデンハッシュを `tests/golden/` に置き、`gpu-test` で比較する。
   - **FlightHelmet**(CC0、`tools/fetch-assets.ps1` で取得): `--scene model --model <path>` で読み、ヘッドレスでスクリーンショットを撮る GPU テスト。アセットが無ければスキップ。
   - 既存のゴールデン(三角形・立方体)と graph10 の偏執モード一致が変わらないこと。

## やらないこと

- 空・大気、IBL、影、自動露出、ブルームの調整(R0b)
- 間接描画、カリング、クラスタ(M3)、AA(M6)
- `src/asset/`・`src/platform/third_party/`・`tools/`・`assets/` の変更(C3 が担当)、`docs/` の編集、コミット
- **ウィンドウを開く実行での検証**(フライカメラの操作はユーザーが後で確かめる。報告に「未検証」と書く)

## 完了条件

- `zig build`、`zig build test`、`zig build smoke`、`zig build gpu-test`(材質球のゴールデン、FlightHelmet があればそのスクリーンショット)、`zig build smoke-gpu`(ヘッドレス。材質球シーンを追加)が通る
- 検証層の error・warning が 0、フレーム中のヒープ確保 0、フレーム中の同期パイプライン生成 0
- 報告に、材質球と FlightHelmet のスクリーンショット(`zig-out/` のパス)、1920×1080 ヘッドレスでのパス別 GPU 時間、デバッグ表示の一覧、BC 形式アップロードの単体テストの内容を書く
