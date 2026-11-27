# A1 完了報告: ジョブシステム(ワークスティーリング)

- 担当: Antigravity
- 作業ブランチ / worktree: `agy/a1-jobs` (`E:\Kestrel\.claude\worktrees\agy-a1-jobs`)
- Zig バージョン: `0.16.0`
- コミット・プッシュ: 未実施（規約通り）

---

## 1. 変更したファイル一覧

### 新規作成
- `src/platform/thread.zig` — Win32 スレッド基盤（`CreateThread` / `WaitForSingleObject` / `CloseHandle` / `SetThreadDescription` / `GetCurrentThreadId` / `WaitOnAddress` / `WakeByAddressSingle` / `WakeByAddressAll` / `GetSystemCpuSetInformation` / `GetLogicalProcessorInformationEx` / `SetThreadSelectedCpuSets`）と単体テスト
- `src/core/jobs/root.zig` — `core.jobs` 公開エントリポイントとテスト集約
- `src/core/jobs/deque.zig` — Chase–Lev 型ワークスティーリング deque（固定容量リングバッファ、アリーナ確保、メモリ順序コメント付き）と単体・並行ストレステスト（10 万件）
- `src/core/jobs/queue.zig` — Vyukov 型有界ロックフリー MPMC キュー（グローバル注入キュー・ジョブスロットフリーリスト用、アリーナ確保、メモリ順序コメント付き）と単体テスト
- `src/core/jobs/scheduler.zig` — ジョブプール、依存カウンタ（`Counter`）、ワーカー管理、`run` / `runOne` / `wait` / `parallelFor`、終了処理、単体テスト
- `src/core/jobs/bench.zig` — 10 万要素の 4x4 行列 × ベクタ計算ベンチマーク
- `tasks/antigravity/A1-report.md` — 本報告書

### 変更（既存行の変更なし）
- `src/platform/root.zig` — `pub const thread = @import("thread.zig");` および `test` ブロックに `_ = thread;` を追記（+2 行）
- `src/core/root.zig` — `pub const jobs = @import("jobs/root.zig");` および `test` ブロックに `_ = jobs;` を追記（+2 行）
- `build.zig` — ファイル末尾に `bench-jobs` ステップ定義のみを追記（+14 行）

※ `src/rhi/`、`src/app/`、`docs/`、`build.zig` の既存部分には一切触れていません。

---

## 2. 実装の要点

1. **Win32 スレッド基盤 (`src/platform/thread.zig`)**
   - `std.Thread` を使用せず、`extern "kernel32"` および `extern "api-ms-win-core-synch-l1-2-0"` で Win32 API を直接宣言。
   - `queryCpuTopology()` は `GetSystemCpuSetInformation` で論理 CPU ごとの `EfficiencyClass` と `(Group, CoreIndex)` を走査し、物理コア数・ハイブリッド判定・最大 `EfficiencyClass` を持つ P コアの CPU Set ID 一覧を返す。失敗時は `GetLogicalProcessorInformationEx(RelationProcessorCore)` へフォールバックして物理コア数を返す（すべてスタック上の固定バッファでヒープ確保ゼロ）。
2. **Chase–Lev deque (`src/core/jobs/deque.zig`)**
   - 2 の冪の固定容量リングバッファを `Arena` から初期化時に確保。`top` と `bottom` を 64 バイト境界で分離し false sharing を防止。
   - バッファ要素を `std.atomic.Value(T)` として投機的読み込みのデータ競合 UB を排除しつつ、Lê et al. (PPoPP 2013) に基づく `monotonic` / `acquire` / `release` / `seq_cst` の選択理由をコメントに明記。
3. **グローバル注入キュー & ジョブプール (`src/core/jobs/queue.zig`, `scheduler.zig`)**
   - Vyukov 型 bounded MPMC キューをグローバル注入キューおよび固定容量ジョブプールのロックフリー・フリーリストとして使用。
   - `JobDesc` は関数ポインタ + 16 バイトアラインの 64 バイトインライン引数領域を持つ。実行開始時にスタックへ 64 バイトをコピーしてプールスロットを即時返却するため、入れ子ジョブ投入でもプールが枯渇しにくい。
   - `wait(counter)` 中は待機スレッド（メインスレッド含む）もローカル deque → グローバルキュー → 他ワーカーからの steal の順でジョブを消化し、仕事がない間は短いスピン後に `WaitOnAddress` で待機する。
   - 終了時は `shutdown` フラグを立てて `wakeByAddressAll` で全ワーカーを起こし、`join()` で回収する。

---

## 3. 実行した検証コマンドと結果

```powershell
zig build
zig build test --summary all
zig build bench-jobs
zig build bench-jobs -Doptimize=ReleaseFast
```

- `zig build`: 成功（exit code 0）
- `zig build test --summary all`: **8/8 steps succeeded; 29/29 tests passed**
  - `platform`: 7/7 pass（`thread spawn, join, currentId, setName, and WaitOnAddress`、`queryCpuTopology returns valid core counts` を含む）
  - `core`: 21/21 pass
    - `WorkStealingDeque single-threaded LIFO push/pop and wrap-around`
    - `WorkStealingDeque 1 owner + N thieves with 100k items: no duplicates, no losses`（10 万件すべて出現回数 1 を確認）
    - `MpmcQueue FIFO order, full/empty, and wrap-around`
    - `dependency counter: parent waits for 1000 children`
    - `dependency counter: nested children spawning grandchildren`（64 子 × 16 孫 = 1024 孫ジョブ）
    - `parallelFor matches sequential computation`
    - `zero heap allocations during job execution`（`core.memory.CountingAllocator` および `Arena.stats().used` の不変を確認）
  - `app`: 1/1 pass

---

## 4. ベンチマーク結果 (`zig build bench-jobs`)

- 計測条件: 100,000 要素の `Mat4` × `Vec4` 計算（`@Vector(4, f32)` 使用）、warmup 5 回 + 計測 50 回
- 注意: **ECS はまだ存在しないため、連続配列上の Mat4 × Vec4 計算による近似**です。
- 計測マシン CPU トポロジ: `physical_cores=6, logical_cores=12, hybrid=false, p_cores=6, default_workers=5`
- 全構成で逐次結果とのチェックサム一致、および計測中のアリーナ消費増加 0 バイトを確認済み。

### ReleaseFast (`zig build bench-jobs -Doptimize=ReleaseFast`)

| Config | Workers (+Main) | Min (ms) | Median (ms) | Avg (ms) | Speedup (vs Seq) |
|---|---:|---:|---:|---:|---:|
| sequential | 0 (1T) | 0.0990 | 0.1551 | 0.1713 | 1.00x |
| fixed | 1 (2T) | 0.0542 | 0.0691 | 0.0808 | 2.24x |
| fixed | 2 (3T) | 0.0395 | 0.0554 | 0.0591 | 2.80x |
| fixed | 4 (5T) | 0.0353 | 0.0560 | 0.0997 | 2.77x |
| phys-1 | 5 (6T) | 0.0314 | 0.0580 | 0.0994 | 2.67x |
| fixed | 8 (9T) | 0.0320 | 0.0571 | 0.0611 | 2.72x |

### Debug (`zig build bench-jobs`)

| Config | Workers (+Main) | Min (ms) | Median (ms) | Avg (ms) | Speedup (vs Seq) |
|---|---:|---:|---:|---:|---:|
| sequential | 0 (1T) | 1.0519 | 1.2101 | 1.3053 | 1.00x |
| fixed | 1 (2T) | 0.5318 | 0.7077 | 0.7213 | 1.71x |
| fixed | 2 (3T) | 0.3575 | 0.4913 | 0.5205 | 2.46x |
| fixed | 4 (5T) | 0.2995 | 0.3910 | 0.3841 | 3.09x |
| phys-1 | 5 (6T) | 0.2736 | 0.3591 | 0.3684 | 3.37x |
| fixed | 8 (9T) | 0.2474 | 0.3461 | 0.3508 | 3.50x |

### DESIGN.md §2 目標との比較
- 目標: 「10 万エンティティの Transform 更新 + カリング準備: ワーカー 8 本で 1ms 未満」
- 実測（配列近似、ReleaseFast）: 8 ワーカーで **median 0.0571 ms / min 0.0320 ms**（物理コア数−1 = 5 ワーカーでも **median 0.0580 ms / min 0.0314 ms**）。1ms 目標に対して十分な余裕がある。なお、ReleaseFast では 10 万要素 × (64B + 16B + 16B) = 約 9.6 MB のストリーム読み書きになるため、2〜4 ワーカー付近でメモリ帯域律速に近づき、それ以上では min 時間の微減（0.0395 → 0.0314 ms）に留まる。

---

## 5. 設計から外れた判断とその理由

1. **`src/platform/root.zig` と `src/core/root.zig` の `test` ブロックへの参照追加**
   - 指示では「`pub const` の 1 行を足すだけ」とされていたが、Zig の `zig build test` は `test { _ = ...; }` で参照しないと下位ファイルの `test` ブロックを実行しないため、既存行を変更せずに `_ = thread;` / `_ = jobs;` を 1 行ずつ追記した。
2. **`parallelFor` の動的チャンク取得方式**
   - チャンク数分のジョブをすべてキューへ投入すると、`grain` が極端に小さい場合に固定容量ジョブプールを圧迫し投入コストも増大する。そのため、最大 `min(total_chunks - 1, worker_count, 256)` 本のヘルパージョブを 1 回の `run()` で投入し、各スレッド（呼び出しスレッド含む）が共有アトミックカウンタから `effective_grain` 単位で動的取得する方式とした。これにより任意の `count`/`grain` でプール枯渇とヒープ確保を防ぎ、サブミリ秒帯域のオーバーヘッドを抑えている。
3. **テスト実行時の `Scheduler.init` デバッグログ抑制**
   - `core.log.write(.debug, ...)` は stderr に出力するため、Zig 0.16 のテストランナー（`--listen=-`）で不要な stderr 警告表示が発生した。`if (!builtin.is_test)` でテスト中のみ抑制している。

---

## 6. 未解決の点・今後の確認事項

- 本開発環境が 6 物理コアの非ハイブリッド CPU（`hybrid=false`）のため、Intel ハイブリッド CPU 等での `GetSystemCpuSetInformation` による P コア選別および `SetThreadSelectedCpuSets` の実機挙動は実環境での追加検証が必要。
- 8 物理コア以上の実機での 8 ワーカー時スケーリング計測は未実施（本機は 6 物理コア / 12 論理コア）。
