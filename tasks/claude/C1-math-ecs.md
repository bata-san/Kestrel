# C1: 数学ライブラリと ECS(V1 の前半)

担当: Claude のサブエージェント(Opus 5.5、effort medium)。**専用の git worktree** で作業する。Codex が同時に `src/rhi/`・`src/rendergraph/`・`src/renderer/`・`src/app/`・`shaders/`・`README.md` を変更しているので、**それらには触らない**。`build.zig` は、下の 1 の追加だけにする。

まず `AGENTS.md`(Zig 0.16 の注意点を含む)、`docs/ROADMAP.md`、`docs/DESIGN.md` §2・§3.2・§3.4・§6(数学の規約)、`docs/ENGINE.md` §1・§6 を読むこと。M0 の成果(`core.memory` のアリーナ・ハンドル・確保数カウンタ)と、ジョブシステム(`core.jobs`: `Scheduler`、`Counter`、`JobDesc`、`parallelFor`)を前提にする。

## やること

1. **層**: `build.zig` のモジュール配列に `engine`(`src/engine/root.zig`)を追加する。位置は **`core` の直後**(`engine` は `platform` と `core` だけに依存する。将来 `renderer` の上に移すが、いまは描画に依存させない)。モジュール配列への 1 行追加以外の `build.zig` の変更はしない。
2. **数学** `src/core/math/`(`@Vector` ベース、C ライク、`extern struct` で GPU に渡せる形):
   - `Vec2` / `Vec3` / `Vec4`、`Mat3` / `Mat4`(列優先。GPU 側と同じ並び)、`Quat`、`Transform`(位置・回転・スケール)、`Aabb`、`Sphere`、`Ray`、`Plane`、`Frustum`(6 平面の抽出とテスト)。
   - **座標規約を最初に決めて `src/core/math/README.md` に書く**: 右手系か左手系か、上方向、前方向、**Reversed-Z の透視投影**(無限遠の far を含む)、正射影、`lookAt`。Vulkan のクリップ空間(Y 下向き、深度 0..1)との対応も書く。
   - 演算: 内積・外積・正規化・線形補間、行列の積・逆行列・転置、クォータニオンの積・slerp・行列との相互変換・オイラー角との相互変換、`Transform` の合成と逆。
   - 決定論的な乱数(PCG32 か xoshiro。シード固定で全プラットフォーム同じ列)。
   - テスト: 恒等式(逆行列 × 元 = 単位、クォータニオンと行列の往復、slerp の端点)、投影行列で near / far が 1 / 0 に写ること(Reversed-Z)、フラスタムの内外判定、乱数の既知の列。
3. **ECS** `src/engine/ecs/`(DESIGN.md §3.2):
   - **アーキタイプ・チャンク方式**: 同じコンポーネント集合のエンティティを約 16 KiB のチャンクに SoA で格納。チャンク先頭にエンティティ ID 配列。チャンクはアリーナ上のプールから取り、フレーム中は新たにヒープ確保しない(チャンクが足りなくなったときの確保は「構造変更の適用時」に限る)。
   - **エンティティ**: 32bit の世代付きハンドル(`core.memory` の Handle と同じ考え方)。破棄済みエンティティへのアクセスを検出する。
   - **コンポーネント登録は comptime**: 型 ID、サイズ、アラインを comptime で決める。コンポーネントは `extern struct` を推奨(ゲーム DLL の C ABI 境界を越えるため)。
   - **クエリ**: `world.query(.{ Position, Velocity }, .{ .without = .{Frozen} })` のような形で、チャンク単位にイテレートする。読み取り専用と書き込みのアクセスを型で区別できるようにする(後でジョブの依存を自動生成するため)。
   - **並列クエリ**: チャンク単位で `core.jobs` の `parallelFor` に流せる API。
   - **構造変更はコマンドバッファ**: 生成・破棄・コンポーネントの付け外しはフレーム中にコマンドバッファへ積み、フェーズ末に一括適用する。イテレーション中に配列は動かない。
   - **タグ**(サイズ 0 のコンポーネント)と、チャンクに 1 つの共有コンポーネントは、アーキタイプのキーに含める。
   - **変更検出**: コンポーネント配列ごとに「最後に書かれたフレーム番号」を持ち、`changedSince(frame)` で絞り込めるようにする(レンダ抽出で使う)。
4. **Transform 階層** `src/engine/scene/`:
   - `LocalTransform`、`WorldTransform`(Mat4)、`Parent`、`Children` 相当。**深さ順(階層レベルごと)の平坦な配列**で更新し、レベル内は並列化できる形にする(DESIGN.md §3.2)。
   - 親の付け替え、親の破棄時の子の扱い(既定は子も破棄。オプションで親から外す)。
   - **シーン(ワールド)**: ECS ワールド + 名前つきエンティティ(デバッグ用)+ フレーム番号。
5. **テスト**(`zig build test` で走ること):
   - ECS: 生成・破棄・世代の検出、コンポーネントの付け外しによるアーキタイプ移動、クエリの結果がブルートフォースと一致(ランダムな操作列を 1 万回、固定シード)、`without` フィルタ、変更検出、コマンドバッファの適用順。
   - **フレーム中のヒープ確保 0**: 生成・破棄・付け外しをコマンドバッファ経由で回すループで、`CountingAllocator` の増分が 0(チャンクプールの容量内であれば)。
   - Transform 階層: 3 段の親子で、親を回すと子のワールド行列が期待どおりになる。付け替え後も正しい。
6. **ベンチ** `zig build bench-ecs`(`build.zig` の末尾に、このステップの定義だけを足してよい): **10 万エンティティ**の `LocalTransform` → `WorldTransform` 更新(階層 3 段程度を混ぜる)を、ワーカー 1 / 物理コア数−1 で計測し、DESIGN.md §2 の目標「10 万エンティティの Transform 更新 < 1 ms(8 ワーカー)」と比べる。ReleaseFast で計測すること。

## やらないこと

- 描画、レンダ抽出(V1 後半で `renderer` とつなぐ)
- プレハブ、シリアライズ(V2)
- `src/rhi/`、`src/rendergraph/`、`src/renderer/`、`src/app/`、`shaders/`、`README.md`、`docs/`(`src/core/math/README.md` を除く)の変更

## 進め方と納品

- 作業はこの worktree のブランチで行い、**区切りごとにコミットしてよい**(プッシュはしない。統合はオーケストレーターが行う)。コミットメッセージの末尾に `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` を付ける。
- 完了時に `zig build`、`zig build test`、`zig build bench-ecs -Doptimize=ReleaseFast` を通し、報告を `tasks/claude/C1-report.md` に保存してコミットする。報告には、変更ファイル一覧、テスト結果、ベンチの表、座標規約の要約、設計から外れた判断を書く。
