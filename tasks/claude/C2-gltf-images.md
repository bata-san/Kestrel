# C2: glTF 2.0 の読み込みと画像デコード(R0 の前半)

担当: Claude のサブエージェント(Opus 5.5、effort medium)。**専用の git worktree** で作業する。Codex が同時に `src/rhi/`・`src/rendergraph/`・`src/renderer/`・`src/app/`・`shaders/`・`README.md`・`tests/golden/` を変更しているので、**それらには触らない**。`build.zig` は、下の 1 と 6 の追加(と、必要なら 3 の C ソースの追加)だけにする。

まず `AGENTS.md`(Zig 0.16 の注意点)、`docs/ROADMAP.md`(描画先行。R0 は「参照シーンのビューア」)、`docs/RENDERING.md` §2、`docs/research/licenses.md`、`docs/research/zig-0.16-api-notes.md`、`src/core/math/README.md`(座標規約: 右手系、+Y 上、−Z 前。glTF と同じ)を読むこと。`core.memory`(アリーナ、ハンドル、`CountingAllocator`)と `core.math` を前提にする。

## 目的

R0 で Codex が Sponza 級の glTF シーンを GPU に載せて描くための、**CPU 側の読み込み層**を作る。出力は GPU に依存しない平坦なデータで、レンダラはそれをそのままアップロードできること。

## やること

1. **層**: `build.zig` のモジュール配列に `asset`(`src/asset/root.zig`)を **`core` の直後**(`engine` より前)に追加する。`asset` は `platform` と `core` だけを使う(`engine` や描画には依存しない)。
2. **glTF 2.0 ローダ** `src/asset/gltf/`:
   - `.gltf`(JSON + 外部 `.bin` + 外部画像)と `.glb`、`data:` URI(base64)に対応する。JSON の解析には `std.json` を使ってよい(フォーマット扱い)。ファイルの読み込みは `platform` の file 層を使う。
   - **アクセサ**: すべての componentType、normalized、byteStride、sparse、min/max。範囲外参照やサイズ不一致は**エラーを返す**(パニックしない)。
   - **メッシュ**: プリミティブごとに position / normal / tangent / texcoord0・1 / color0 と u32 インデックスを平坦な配列(SoA か、GPU 向けのインタリーブか。どちらにしたかと理由を報告)で出す。インデックスなしは連番を生成。三角形リスト以外(strip / fan)は三角形リストに変換。法線が無ければフラット法線、**接線が無ければ MikkTSpace 互換で生成**(`mikktspace.c` は zlib ライセンス。取り込むならライセンスを一次確認して `src/platform/third_party/` に隔離。自前実装でもよい)。
   - **マテリアル**: metallic-roughness PBR(baseColor、metallic、roughness、normal + scale、occlusion + strength、emissive)、alphaMode / alphaCutoff、doubleSided、`KHR_texture_transform`、`KHR_materials_emissive_strength`。テクスチャはイメージとサンプラの組で、**色空間(sRGB か線形か)を用途から決めて持つ**(baseColor・emissive は sRGB、それ以外は線形)。未対応の拡張は `extensionsRequired` にあればエラー、`extensionsUsed` だけなら警告ログで続行。
   - **シーン**: ノード階層(TRS または matrix)を、`core.math` で**ワールド行列まで解決した平坦なインスタンス列**(メッシュ番号 + ワールド行列 + 法線行列)にする。カメラと `KHR_lights_punctual`(平行・点・スポット)も同様に平坦化する。シーンの AABB も出す。
   - メモリ: 読み込み用のアリーナに確保し、結果はインデックスで参照する(ポインタを層の外へ出さない)。読み込み時の確保は自由だが、**解放はアリーナごと**。
3. **画像デコード** `src/asset/image/`:
   - PNG と JPEG(baseline と progressive)を RGBA8 にデコードする。**stb_image(MIT を選択。`docs/research/licenses.md` で可と確認済み)を `src/platform/third_party/stb/` に置いて C としてコンパイルしてよい**。その場合は同じディレクトリの README にライセンス名・出典・コミットを書き、メモリ確保は `STBI_MALLOC` 等で Kestrel 側のアロケータに向ける。自前実装でもよい(その場合は理由を報告)。
   - **ミップ生成**(CPU): sRGB テクスチャは線形に戻してからフィルタし、sRGB に戻す。法線マップは再正規化する。非 2 のべき乗サイズにも対応する。
   - BCn 圧縮はやらない(V1 のクッカーで行う)。
4. **参照アセットの取得** `tools/fetch-assets.ps1`:
   - KhronosGroup の glTF-Sample-Assets から、**Sponza**、**DamagedHelmet**、**MetalRoughSpheres**、**BoxTextured** 程度を、**固定したコミット SHA** の URL で取得し、ファイルごとの SHA-256 を検証する。保存先は `assets/external/`(`.gitignore` に追加)。**リポジトリには入れない**。
   - **各アセットのライセンスを、そのアセットのディレクトリにある LICENSE / README / metadata で一次確認**し、`assets/README.md` に、アセット名・ライセンス・著作者表示・取得元の表を書く。CC-BY 系なら必要な表示も書く。ライセンスが不明・非商用限定のものは取得対象から外して報告する。
5. **テスト**(`zig build test` で走ること。ネットワークも外部アセットも不要):
   - 手書きの小さな glTF / glb を `src/asset/testdata/` に置く(自作なのでライセンス問題なし): 三角形 1 枚、インデックスなし、sparse アクセサ、ノード階層 3 段(ワールド行列の期待値と比較)、`data:` URI、接線なし(生成された接線が直交・正規化されている)、壊れた入力(範囲外アクセサ、切り詰めた glb、不正な JSON)で**エラーが返りクラッシュしない**こと。
   - 画像: 小さな PNG / JPEG(テスト内で生成するか、自作のバイト列)のデコード結果、ミップ段数とサイズ、sRGB ミップの平均値が線形空間で正しいこと。
   - 外部アセットがある場合だけ走る統合テストは、無ければスキップ(`error.SkipZigTest`)。
6. **確認用ツール** `zig build gltf-info -- <path>`(`build.zig` の末尾に、このステップの定義だけを足してよい): メッシュ・プリミティブ・頂点・三角形・マテリアル・テクスチャ・インスタンス・ライトの数、シーン AABB、読み込み時間(JSON 解析 / バッファ / 画像デコード / ミップ生成の内訳)を出す。**ReleaseFast で Sponza と DamagedHelmet を読んだ結果**を報告に貼る。

## やらないこと

- GPU へのアップロード、描画、シェーダ(R0 後半で Codex が行う)
- クッカー、独自のランタイム形式、BCn 圧縮、非同期ロード(V1 以降)
- `src/rhi/`、`src/rendergraph/`、`src/renderer/`、`src/app/`、`shaders/`、`README.md`、`docs/` の変更

## 進め方と納品

- 作業はこの worktree のブランチで行い、**区切りごとにコミットしてよい**(プッシュはしない。統合はオーケストレーターが行う)。コミットメッセージの末尾に `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` を付ける。
- 完了時に `zig build`、`zig build test`、`zig fmt --check src build.zig` を通し、報告を `tasks/claude/C2-report.md` に保存してコミットする。報告には、変更ファイル一覧、テスト結果、`gltf-info` の出力(Sponza・DamagedHelmet)、取り込んだ C コードとライセンス、アセットのライセンス表、設計から外れた判断、R0 後半(GPU 側)への申し送り(データ形式、色空間、座標規約、インスタンスの持ち方)を書く。
