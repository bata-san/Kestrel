# T2: 仮想メモリ・アリーナ・ハンドル(M0 の 2/4)

まず `AGENTS.md`、`docs/DESIGN.md` §3.1、`docs/ENGINE.md` §1 を読むこと。T1 で作ったビルド構成(`build.zig`、層の依存規則)を前提にする。

## やること

1. **`src/platform/vmem.zig`**: 仮想メモリの予約・確定・解放。
   - Win32 の `VirtualAlloc` / `VirtualFree` / `GetSystemInfo` を `extern "kernel32"` で自分で宣言する(`std.os.windows` に頼らない)。
   - API: `pageSize()`、`allocationGranularity()`、`reserve(size)`、`commit(ptr, size)`、`decommit(ptr, size)`、`release(ptr)`。失敗は Zig のエラーで返す。
   - Windows 以外のターゲットでは `@compileError` ではなく、未実装であることが分かるエラーを返す形でよい(Linux は後で足す)。
2. **`src/core/memory/arena.zig`**: 仮想メモリ予約型アリーナ。
   - 初期化時に大きな範囲(例: 既定 1 GiB、引数で指定)を予約し、使った分だけ commit する(commit 単位は 64 KiB など、定数で持つ)。**確保済みのポインタは決して動かない**。
   - `alloc(size, alignment)`、型付きの `create(T)` / `allocSlice(T, n)`、`mark()` / `resetTo(mark)`、`reset()`(全解放。commit は保持し、任意で decommit)。
   - 使用量・commit 量・ピーク使用量を返す統計関数。
   - `std.mem.Allocator` インターフェースも提供する(ロード時に std のデータ構造を使う場合のため)。`free` は no-op、`resize` は末尾の確保に限って伸縮可。
   - 予約サイズを超えたら `error.OutOfMemory`。
3. **`src/core/memory/handle.zig`**: 世代付きハンドルとプール。
   - `Handle(comptime Tag: type)` は 32bit の `extern struct`(index と generation を詰める。ビット配分は自分で決めてコメントに根拠を書く。例: index 20bit / generation 12bit)。無効値 `.none` を持つ。型 Tag が違うハンドルは互いに代入できない。
   - `HandlePool(comptime T: type)`: 容量固定(初期化時にアリーナから配列を確保。以後確保しない)、フリーリスト、`add(value) -> Handle`、`get(handle) -> ?*T`、`remove(handle)`、`isValid(handle)`。解放時に generation を進め、古いハンドルは `get` で null になる。generation が一周したスロットの扱い(引退させる等)を決めてコメントに書く。
4. `src/core/root.zig` から `memory` 名前空間として公開する。
5. テスト(`zig build test` で走ること):
   - アリーナ: commit 単位をまたぐ確保、アラインメント、`mark` / `resetTo`、予約超過で OutOfMemory、確保後にポインタが不変であること、Allocator インターフェース経由で `std.ArrayList` 等が動くこと(0.16 の ArrayList API は手元の std ソースで確認すること)。
   - ハンドル: 追加・取得・削除、削除後の古いハンドルが無効になること、容量いっぱいでのエラー、別 Tag の型安全(コンパイルが通らないことはテストできないので、コメントで説明すればよい)。

## やらないこと

- Win32 ウィンドウ・入力・ログ(T3)、メインループ(T4)
- `docs/` の編集、コミット

## 完了条件

- `zig build`、`zig build test` が成功する
- 上のテストがすべて入っていて通る
