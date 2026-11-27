# T1: ビルドの骨組みと層の依存規則(M0 の 1/4)

まず `AGENTS.md` と `docs/OVERVIEW.md`、`docs/ENGINE.md` §1、`docs/DESIGN.md` §1.3 を読むこと。

## やること

1. `.zig-version` を作る(中身は `0.16.0` の 1 行)。
2. `build.zig` と `build.zig.zon` を作る。
   - `build.zig` の先頭で `@import("builtin").zig_version` を見て 0.16.0 以外ならコンパイルエラー(`@compileError`)にする。
   - 既定ターゲットは `x86_64-windows`、CPU は `x86_64_v3` をベースライン(`b.standardTargetOptions` の既定値として与える。ユーザーが `-Dtarget` で上書きできること)。
   - 層を Zig モジュールとして宣言する: `platform`(`src/platform/root.zig`)、`core`(`src/core/root.zig`、`platform` を import 可)。上位層(rhi 以降)はまだ作らない。
   - **依存規則をビルド構成で強制する**: 層を下から順に並べた配列(またはそれに相当する仕組み)を持ち、各層には自分より下位の層だけを `addImport` する。上位の層を import するとコンパイルエラーになる。将来 `rhi` などを足すときに 1 行追加で済む形にし、コメントで規則を説明する。
   - 実行ファイル `kestrel`(`src/app/main.zig`。`core` と `platform` を import)。`zig build run` で実行できる。
   - `zig build test` で全モジュール(platform、core、app)の単体テストを走らせる。
3. `src/platform/root.zig`、`src/core/root.zig`、`src/app/main.zig` の最小実装。main は何もせず正常終了でよい(後続タスクでメインループを入れる)。各モジュールに自明なテストを 1 つ入れて、テストが実際に走ることを確認する。
4. 依存規則が効いていることを確かめる: 一時的に `src/platform/root.zig` から `@import("core")` を書いてビルドが失敗することを確認し、**確認したら元に戻す**。結果を報告に書く。

## やらないこと

- Win32 API、アリーナ、ログなどの実装(T2〜T4 で行う)
- 外部ライブラリの取り込み
- `docs/` の編集、コミット

## 完了条件

- `zig build`、`zig build test`、`zig build run` が成功する
- 逆向き import がビルドエラーになることを確認済み
