# A1: ジョブシステム(ワークスティーリング)(M2 の前半)

担当: Antigravity(gemini-4-neon-medium)。作業場所は依頼文で指定された **専用の git worktree**。Codex が同時に `src/rhi/`・`build.zig`・`src/app/` を変更しているので、**それらには触らない**。

まず `AGENTS.md`、`docs/DESIGN.md` §2・§3.3、`docs/ENGINE.md` §1 を読むこと。M0 の成果(`core.memory` のアリーナ、`core.log`、`platform` の Win32 宣言の流儀)を前提にする。

## やること

1. **スレッドの土台** `src/platform/thread.zig`(Win32 を `extern "kernel32"` で自前宣言。`std.Thread` は使わない):
   - `spawn(entry, arg, stack_size)` / `join` / `setName`(`SetThreadDescription`)/ `currentId`。
   - 待機と起床: `WaitOnAddress` / `WakeByAddressSingle` / `WakeByAddressAll`(`synchronization.lib` の API。DLL 名は `api-ms-win-core-synch-l1-2-0` を使う)。
   - CPU トポロジ: `GetSystemCpuSetInformation` で論理 CPU ごとの `EfficiencyClass` とコア ID を取り、物理コア数と P コアの一覧を返す。取れなければ `GetLogicalProcessorInformationEx` で物理コア数だけを返す。
   - スレッドの CPU セット指定: `SetThreadSelectedCpuSets`(P コア優先のため)。
2. **ジョブシステム** `src/core/jobs/`:
   - ワーカー数の既定は「物理コア数 − 1」(メインスレッドも参加する)。ハイブリッド CPU では P コアに割り当てる。
   - **Chase–Lev 型のワークスティーリング deque**(ワーカー別、固定容量のリングバッファ。容量はアリーナから初期化時に確保)と、外から投入するためのグローバル注入キュー(固定容量、MPMC)。メモリ順序(acquire / release / seq_cst)の選択理由をコメントに書く。
   - **ジョブ**: 関数ポインタ + 引数(64 バイト以内のインライン領域)+ 依存カウンタへの参照。ジョブ自体は固定容量のプールから取る。**フレーム中のヒープ確保ゼロ**。
   - **依存**: アトミックなカウンタ。`run(jobs, counter)` で投入、`wait(counter)` で 0 になるまで待つ。待っている間、待つ側のスレッドも他のジョブを実行する(メインスレッドが遊ばない)。
   - **並列 for**: `parallelFor(count, grain, ctx, func)`。粒度の既定値は件数とワーカー数から決める簡単なヒューリスティクス。
   - 終了処理: 全ワーカーを起こして join する。
   - 公開は `src/core/root.zig` に `pub const jobs = @import("jobs/root.zig");` の 1 行、`src/platform/root.zig` に `thread` の 1 行を足すだけにする(他の行は変えない)。
3. **テスト**(`zig build test` で走ること):
   - deque の単体: 1 スレッドでの push/pop、所有者 1 + 盗む側 N スレッドでの重複なし・取りこぼしなし(10 万件程度、ジョブ ID の出現回数がすべて 1)。
   - 依存カウンタ: 親が子 1000 個を待つ、子がさらに孫を投入する入れ子。
   - `parallelFor` の結果が逐次と一致すること。
   - ジョブ実行中のヒープ確保が 0 であること(M0 の `core.memory.CountingAllocator` で確認)。
4. **ベンチ**: `zig build bench-jobs` を追加する(**`build.zig` への追加はこのステップの定義だけ**。ファイル末尾に足し、既存の行は変えない)。10 万要素の配列に対して軽い計算(例: 4x4 行列 × ベクタ)を `parallelFor` で回し、ワーカー数 1 / 2 / 4 / 物理コア数−1 の所要時間とスケーリングを表で出す。DESIGN.md §2 の目標「10 万エンティティの Transform 更新 < 1ms(8 ワーカー)」に対する実測値を報告に書く(ECS はまだ無いので、配列での近似であることを明記)。

## やらないこと

- ECS 本体(後続のタスク)
- `src/rhi/`、`src/app/`、`build.zig` の既存部分、`docs/` の変更
- コミット・プッシュ(Claude がレビューしてから統合する)

## 完了条件

- `zig build`、`zig build test`、`zig build bench-jobs` が通る
- 報告に、変更したファイル一覧、テスト結果、ベンチの表、設計から外れた判断を書く。報告は worktree 直下の `tasks/antigravity/A1-report.md` にも保存する
