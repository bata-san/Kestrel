# T14b: T14 の続き — GPU カリング、間接描画、ビジビリティバッファ(M3a-1 の残り)

`tasks/codex/T14-m3a1-meshlets-gpu-culling-visbuffer.md` の**続き**。T14 ではメッシュレット生成(`src/asset/meshlets.zig`)と 32 bit ID(`src/renderer/scene/visibility_id.zig`)までが入った。GPU 経路は、オーケストレーターが変更範囲を狭く指定しすぎたため止まっていた(`drawIndirectCount` の有効化と、レンダーグラフのアクセス種別の追加が範囲外だった)。

**範囲を広げる**: C5(非同期コンピュート)は統合済みで、今は並行して `src/rhi/`・`src/rendergraph/` を触るエージェントはいない。このタスクでは次を変更してよい。

- `src/rhi/` 全般(デバイス機能の有効化と `Caps` への追加、間接描画コマンドなど)
- `src/rendergraph/` のアクセス種別の追加(例: 2 パス目で既存の深度を読み書きする `depth_load`、間接引数の書き込みと読み)と、それに必要な変更。**既存のモックハザードテストを壊さず、追加した種別のテストを足す**こと。C4(エイリアシング・履歴)・C5(非同期コンピュート)の仕組みはそのまま使う
- `src/app/`・`src/renderer/`・`src/asset/`・`shaders/`・`build.zig`・`tests/golden/`

## やること

T14 の「やること」2〜5 と「完了条件」をすべて満たす(2 パス Hi-Z の GPU カリング、`vkCmdDrawIndexedIndirectCount`、影カスケードの視錐台カリング + 間接描画、ビジビリティバッファとマテリアル解決、`--geometry forward|visbuffer`、デバッグ表示とカリング統計、`visbuffer` と `forward` の一致テスト、2 パス目の描画数が減るテスト、New Sponza のジオメトリ時間 ≤ 3 ms の判定)。加えて:

1. **メッシュレットの空間的なまとまり**: T14 の分割は元のインデックス順を連続に切るだけなので、境界球が大きくなりカリングが効きにくい可能性がある。New Sponza で、**meshoptimizer の `meshopt_buildMeshlets`(空間的に近い三角形をまとめる貪欲法)と比べる**: 境界球の平均半径(対象の寸法で正規化)、法線コーンで背面判定できる割合、中庭視点で 1・2 パス目に残るメッシュレット数、ジオメトリの GPU 時間。良い方を既定にする。
   - meshoptimizer を取り込む場合は `src/platform/third_party/meshoptimizer/` に**タグ付きリリース**を無改変で置き、**ソース内の表記でライセンスを一次確認**して README に出典・バージョン・ライセンス・SHA-256 を書く(`docs/research/licenses.md` に 1 行足すのは許可)。M3a-2(クラスタ階層 LOD)では meshoptimizer の簡略化を使う見込みなので、取り込みの手間は無駄にならない。
2. **非同期コンピュート**(C5): Hi-Z の生成やカリングを非同期で走らせて得になるかを、C5 の申し送り(`tasks/claude/C5-report.md`)に従って試し、結果を報告する(得にならなければ graphics のままでよい)。

## やらないこと

- クラスタ階層 LOD(M3a-2)、メッシュシェーダと SW ラスタ(M3b)、仮想シャドウマップ(M5a)、AO(CORTAO は T16)
- `docs/` の編集(licenses.md の 1 行を除く)、コミット
- ウィンドウを開く実行での検証

## 報告

T14 の「報告」の項目に加えて、メッシュレット分割の比較表、追加したアクセス種別とそのテスト、`Caps` に足した機能と非対応 GPU での扱い、非同期コンピュートを試した結果。
