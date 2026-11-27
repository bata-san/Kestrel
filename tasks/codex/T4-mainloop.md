# T4: メインループ・確保ゼロの検査・フレーム計測(M0 の 4/4)

まず `AGENTS.md`、`docs/DESIGN.md` §2・§3.4・§7・§8(M0 の完了条件)、`docs/ENGINE.md` §8.1 を読むこと。T1〜T3 の成果を前提にする。

M0 の完了条件は「空ループで 0 alloc/frame、フレーム時間グラフが取れる」。これを**機械的に判定できる形**で満たすのがこのタスク。

## やること

1. **確保数カウンタ** `src/core/memory/counting.zig`: 任意の `std.mem.Allocator` を包み、alloc / resize / remap / free の回数とバイト数を数える。スレッドセーフ(アトミック)にする。
2. **フレーム計測** `src/core/metrics.zig`:
   - 直近 N フレーム(既定 4096)のフレーム時間をリングバッファ(初期化時に確保、以後確保しない)に記録。
   - 集計: 平均、p50、p95、p99、最大、フレーム数。
   - 出力: `--metrics-out <dir>` で指定したディレクトリに `frametimes.csv`(frame, ms の 2 列)と `summary.json`(集計値、フレームあたりのヒープ確保回数の最大値と合計、ビルドモード、ヘッドレスかどうか)を書く。ファイル書き出しは `src/platform/file.zig`(`CreateFileW` / `WriteFile` を自分で宣言)を作って使う。書き出しは終了時に 1 回だけ。
3. **プロファイラのフック** `src/core/profiler.zig`: `zone(name)` / `frameMark()` の API だけを用意し、中身は no-op(ビルドオプション `-Dtracy=true` で将来 Tracy に差し替える前提のスイッチを置く。Tracy 本体はまだ取り込まない)。メインループに計装しておく。
4. **メインループ** `src/app/main.zig`:
   - 固定タイムステップのシミュレーション(既定 120 Hz、引数で変更可)+ 描画側の補間係数(alpha)を計算する骨組み。描画はまだ無いので空でよい。spiral of death 対策(1 フレームのステップ数上限)を入れる。
   - メモリ: 永続アリーナとフレームアリーナ(毎フレーム `reset`)を T2 のアリーナで作る。std の Allocator が必要な箇所はすべて確保数カウンタ経由にする。
   - **初期化完了後の各フレームで、確保数カウンタの増分を記録**する。`--check-zero-alloc` を付けると、1 回でもフレーム中の確保があればログに出して非 0 で終了する。
   - フレームペーシング: `--fps-cap <n>`(0 = 無制限)を T3 の `sleepPrecise` で実装。
   - 引数: `--headless`、`--frames <n>`、`--metrics-out <dir>`、`--check-zero-alloc`、`--sim-hz <n>`、`--fps-cap <n>`。引数解析で確保するなら初期化時だけにする。
5. **ビルドステップ** `zig build smoke`: ヘッドレスで 600 フレーム、`--check-zero-alloc --metrics-out zig-out/metrics` を付けて実行し、失敗したらビルド失敗。`zig build test` とは別ステップにする。
6. テスト: 確保数カウンタが数えること、metrics のパーセンタイル計算(既知の入力で検証)、固定タイムステップのアキュムレータ計算(純粋関数に分けて検証)。
7. `README.md` の「状態」表の「実装」行と、`zig build` / `zig build test` / `zig build smoke` / `zig build run` の使い方を README に短く追記する(README のみ編集可。`docs/` は触らない)。

## やらないこと

- Vulkan、Tracy 本体、ImGui の取り込み
- `docs/` の編集、コミット

## 完了条件

- `zig build`、`zig build test`、`zig build smoke` が成功する
- `zig-out/metrics/summary.json` にフレームあたり確保回数 0 が記録されている
- ウィンドウありで `zig build run -- --frames 300 --metrics-out zig-out/metrics-window` も正常終了する
- 報告に summary.json の中身(p50 / p99 / 最大 ms と確保数)を貼る
