# C1 報告: 数学ライブラリと ECS(V1 の前半)

担当: Claude サブエージェント(Opus 5.5)
ブランチ: `worktree-agent-ac7a4f446fcbc707d`(基点 `7ac0496`)

## 変更ファイル

| ファイル | 内容 |
|---|---|
| `build.zig` | モジュール配列の `core` の直後に `engine` を 1 行追加。末尾に `bench-ecs` ステップ |
| `src/core/root.zig` | `pub const math` の追加とテスト参照(2 行) |
| `src/core/math/{root,vec,mat,quat,transform,geometry,random}.zig` | 数学ライブラリ |
| `src/core/math/README.md` | 座標規約 |
| `src/engine/root.zig` | engine モジュールのルート |
| `src/engine/ecs/{root,registry,entity,world,query,command_buffer,tests}.zig` | ECS |
| `src/engine/scene/{root,components,scene,tests}.zig` | Transform 階層とシーン |
| `src/engine/bench_ecs.zig` | ベンチ |

`src/rhi/`・`src/rendergraph/`・`src/renderer/`・`src/app/`・`shaders/`・`README.md`・`docs/` には触れていない。

## 検証

| コマンド | 結果 |
|---|---|
| `zig version` | 0.16.0 |
| `zig build` | 成功 |
| `zig build test` | 14/14 ステップ成功、**65/65 テスト成功**(platform 7、core 35(うち数学 13 が新規)、engine 20、rhi 2、app 1) |
| `zig build test -Doptimize=ReleaseSafe` | 65/65 成功 |
| `zig build bench-ecs -Doptimize=ReleaseFast` | 成功(下表) |

## ベンチ(`zig build bench-ecs -Doptimize=ReleaseFast`)

10 万エンティティ(ルート 2 万、1 段目 3 万、2 段目 5 万。親はランダム)の `LocalTransform` → `WorldTransform` 更新。
ウォームアップ 10 回、計測 100 回。6 物理コア / 12 論理コア、非ハイブリッドの CPU。チャンク 830 個、アーキタイプ 4 個。

| 構成 | スレッド | 最小 (ms) | 中央値 (ms) | 平均 (ms) | 速度比 | < 1 ms |
|---|---:|---:|---:|---:|---:|:---:|
| 逐次(スケジューラなし) | 1 | 1.1709 | 1.1811 | 1.1930 | 1.00x | no |
| ワーカー 1 | 1 (+main) | 0.6237 | 0.6314 | 0.6394 | 1.87x | yes |
| 物理コア − 1 | 5 (+main) | 0.2787 | 0.3023 | 0.3072 | 3.91x | yes |
| ワーカー 8 | 8 (+main) | 0.2687 | 0.2840 | 0.2856 | 4.16x | yes |

DESIGN.md §2 の目標「10 万エンティティの Transform 更新 < 1 ms(8 ワーカー)」は、物理コア − 1(5 ワーカー)で 0.30 ms、8 ワーカーで 0.28 ms と満たしている(カリング準備は含まない)。
計測中のアロケーション回数は 0(`CountingAllocator` で確認)、並列結果は逐次結果とチェックサムが一致することを確認している。

## 座標規約の要約(詳細は `src/core/math/README.md`)

- **右手系、+Y 上、−Z 前、+X 右**。glTF 2.0 と同じなので取り込みで軸変換は不要。
- 行列は**列優先**格納(`m[c * 4 + r]`)、列ベクトル(`M * v`)。`a.mul(b)` は b を先に適用。TRS は `T * R * S`。
- クォータニオンは Hamilton(x, y, z, w)。オイラー角は `(pitch, yaw, roll)` を内因性 Y-X-Z(`q = yaw * pitch * roll`)。
- 投影は **Vulkan クリップ空間(Y 下、深度 0..1)に直接写す**。Y 反転は**投影行列に含める**(`m[1][1]` が負)ので、描画側はビューポートを反転しない。巻き方向は保たれ、表面は CCW(`VK_FRONT_FACE_COUNTER_CLOCKWISE`)。
- **Reversed-Z**: near → 1、far → 0。`perspectiveReversedZ`(有限 far)、`perspectiveReversedZInfinite`(無限遠、既定のカメラ用)、`orthographicReversedZ`、`lookAt` / `lookTo`。深度比較は `GREATER_OR_EQUAL`、深度クリアは 0.0。
- 乱数は PCG32。参照実装(seed 42 / stream 54)と `std.Random.Pcg` の既知の列の両方とテストで一致。

## ECS の構成

- **登録**: `ecs.World(&.{ A, B, ... })` で comptime に型 ID(配列内の位置)、サイズ、アライン、種別(データ / タグ / 共有)を決める。共有コンポーネントは型に `pub const ecs_shared = true;` を書く。サイズ 0 はタグ。
- **エンティティ**: 32bit(index 20 + generation 12、`core.memory.Handle` と同じ分割)。世代 0 は無効、上限に達したスロットは引退させて古いハンドルが蘇らないようにした。
- **チャンク**: 16 KiB 固定。`[ヘッダ 16 B][列ごとのバージョン u32 × 列数][エンティティ ID 配列][列 0][列 1]…`。アーキタイプのチャンクは最後の 1 つ以外すべて満杯(swap-remove)。空いたチャンクはプールに戻す。
- **アーキタイプのキー** = コンポーネントのマスク + 共有コンポーネントの値(バイト列)。付け外しはアーキタイプごとのエッジキャッシュで引く。
- **クエリ**: `world.query(.{ Velocity, ecs.Write(Position) }, .{ .without = .{Frozen}, .with = .{...}, .changed = .{...} })`。`chunk.read(T)` は `[]const T`、`chunk.write(T)` は `[]T` で、`Write` 宣言のない型に `write` を呼ぶとコンパイルエラー。クエリ型は `read_mask` / `write_mask` / `required_mask` / `excluded_mask` を comptime 定数として持つ(後でジョブ依存の自動生成に使う)。`withShared(value)` で共有値を絞り込める。
- **並列クエリ**: `query.parallelEach(scheduler, ctx, func)` がチャンクを `core.jobs.Scheduler.parallelFor` に流す。各チャンクはちょうど 1 スレッドが処理する。
- **コマンドバッファ**: 固定容量のバイト列に `create` / `spawn(値のタプル)` / `destroy` / `add` / `remove` を積み、`world.flush()`(または `applyCommands`)で記録順に適用。記録中は確保しない。生成系はエンティティ ID をその場で予約するので、同じバッファ内で後続のコマンドから参照できる。死んだエンティティへのコマンドは読み飛ばして `stats().skipped_commands` に数える。
- **変更検出**: チャンク × 列ごとに「最後に書かれたフレーム番号」。`write(T)` / `getMut` / 移動・生成で更新。`query.changedSince(frame)` で、`.changed`(省略時はクエリの全データ列)のどれかが `frame` より新しいチャンクだけを返す。

## Transform 階層とシーン

- コンポーネント: `LocalTransform`(`Transform`)、`WorldTransform`(`Mat4`)、`Parent`(子だけが持つ)、`Hierarchy`(先頭の子・前後の兄弟・子の数。**Children 相当**の侵入型リスト)、`Depth`(**共有コンポーネント**)、`DebugName`。
- `Depth` をアーキタイプのキーに入れたので、各チャンクは単一の階層レベルだけを持つ。更新はレベル 0 から順に「そのレベルのチャンク群を並列に処理」し、レベル内では親(1 つ上のレベル、処理済み)の `WorldTransform` を読むだけなので競合しない。これが設計の「深さ順の平坦な配列」に当たる。
- `Scene(&.{ ゲームのコンポーネント })` = ECS ワールド + 階層 + 名前(`findByName`)+ フレーム番号。
- 親の付け替え(`setParent`)と破棄(`destroy(e, .recursive | .detach_children)`、既定は子も破棄)はフレーム中はキューに積み、`scene.applyCommands()` で ECS コマンドの後に記録順で適用する。即時版 `setParentImmediate` / `destroyImmediate` はロード時用。循環する付け替えは `error.HierarchyCycle`。

## テストの内容

- 数学: ベクトル基本演算、行列の逆 × 元 = 単位(一般 / アフィン / 投影)、クォータニオン ↔ 行列 ↔ オイラー角の往復(ジンバルロック含む)、slerp の端点と中点(最短弧)、Reversed-Z で near → 1 / far → 0(有限・無限遠・正射影)、`lookAt`、AABB / 球 / レイ / 平面、フラスタムの内外判定(無限遠 far を含む)、PCG32 の既知の列。
- ECS: 生成・破棄・世代の検出、付け外しによるアーキタイプ移動とデータ保持、共有コンポーネントによる分割と `withShared`、`without` / `with` フィルタと読み書きマスク、変更検出、コマンドバッファの適用順(add→remove、remove→add、destroy 後の add は読み飛ばし、容量超過はエラー)、**コマンドバッファ経由の生成・破棄・付け外しを 200 フレーム回して `CountingAllocator` の増分 0**、並列クエリ、**固定シードのランダム操作 1 万回(即時と遅延を混在)をブルートフォースのモデルと比較**。
- シーン: 3 段の親子で親を回したときの子のワールド行列(行列の積と一致)、付け替え後の位置と深さ、部分木の付け替えで子孫全体の深さが更新されること、再帰破棄と切り離し破棄、遅延操作の適用、名前検索、並列更新が逐次更新とビット単位で一致。

## 設計・指示から外れた判断とその理由

1. **World はアリーナではなく `std.mem.Allocator` を受け取る**。エンジンではアリーナの `allocator()` を渡す想定。テストで `CountingAllocator` を挟んで「フレーム中の確保 0」を数え、`std.testing.allocator` でリークも検出できるようにするため。確保するのは初期化時と構造変更の適用時(新アーキタイプ、チャンクリストの拡張、プールが空のときの新チャンク)だけで、`reserve_chunks` 個のチャンクを初期化時に確保しておく。
2. **チャンク先頭は「16 B ヘッダ + 列バージョン」→ エンティティ ID 配列**の順。指示は「先頭にエンティティ ID 配列」だが、要素数とバージョンをチャンク内に置くと別表が不要になるため。
3. **Children 相当は可変長配列ではなく侵入型リスト(`Hierarchy`)**。フレーム中・構造変更時の可変長確保を避けるため。全ノードが常に持つので、子の追加で親のアーキタイプは変わらない。
4. **`detach_children` で外した子のローカル Transform はそのまま**(ワールド座標は変わりうる)。TRS への分解を伴う補正は、必要になったら追加する。
5. **`Transform.mul` は非一様スケール + 回転のときシアーを表せない近似**(TRS の限界)。`WorldTransform` は `Mat4` の積で計算しているので階層更新には影響しない。
6. **`engine` を `core` の直後に置いた結果、`build.zig` のループにより `rhi` と `app` からも `engine` を import できる状態になる**。指示どおりの配置だが、層の検査としては一時的に緩い。`renderer` の上に移すときに解消される。
7. コマンドバッファの記録は 1 バッファ 1 スレッド。並列ジョブからは「ジョブごとに別バッファ」を使う(ID の予約だけはスピンロックでスレッド安全にしてある)。
8. 変更検出の粒度はエンティティ単位ではなく**チャンク × 列**。`write(T)` を呼んだ時点で(実際に値を変えたかに関係なく)更新済みとみなす。

## 描画側(Codex の作業)に関係する点

投影行列が Y 反転を含むので、**ビューポートは正の高さのまま**、`frontFace = COUNTER_CLOCKWISE`、Reversed-Z なので **深度比較 `GREATER_OR_EQUAL`・深度クリア 0.0** にそろえる必要がある。M1b 以降のカメラを入れるときに確認してほしい。

## 未解決・気づいた点

- `core.jobs` の既存テスト `dependency counter: nested children spawning grandchildren` が、エンジンのテストを並行コンパイル中の 1 回だけ `attempt to unwrap error: Full` で落ちた。その後の `zig build test` 6 回と単体実行 30 回では再現しない。スタックからは、`scheduler.zig` でジョブスロットを空きキューに返す `free_slots.enqueue(...) catch unreachable`(237 行または 442 行)が `error.Full` を受けたと読める。空きキューの容量はジョブプールと同じなので論理的には満杯にならないはずで、競合時に `MpmcQueue.enqueue` が誤って `Full` を返している疑いがある。A1 の範囲なので手を入れていない。
- ECS の「システム登録」と、クエリの読み書きマスクからのジョブ依存の自動生成は未実装(V1 後半のゲーム DLL・システム登録で使う前提で、マスクだけを用意した)。
