# T15: Zig 0.16.0 → 0.18.0-dev への移行

ユーザーの決定(2026-11-28): Kestrel は Zig 0.16.0 固定をやめ、**0.18.0-dev(master)**に移る。最新の安定版は 0.17.1 なので、0.16 → 0.17 → 0.18-dev の 2 段の破壊的変更をまとめて受けることになる。

**使うビルドは `.zig-version` に書いた正確な版**(オーケストレーターが取得して `E:\KestrelAssets\toolchain\` に置き、`zig version` がその文字列を返す状態にしてから、このタスクを渡す)。`zig version` が `.zig-version` と一致しなければ作業を止めて報告する。

まず `AGENTS.md`(**検証はヘッドレス**)と、0.17.0 のリリースノート(https://ziglang.org/download/0.17.0/release-notes.html)を読むこと。0.17 → 0.18-dev の変更はリリースノートが無いので、**手元の std ソース(`zig env` の `std_dir`)と、Codeberg の master の差分**(https://codeberg.org/ziglang/zig)で確かめる。記憶にある API を信用しない。

## やること

1. **ビルドを通す**: `build.zig` / `build.zig.zon`(`minimum_zig_version`、版の検査)と全ソースを新しいコンパイラに合わせる。コンパイルエラー駆動で直し、推測で書いた API が通らなければ std ソースを grep する。
   - 層と依存方向、「`std` はデータ構造・数学・フォーマット・テスト程度」「スレッド・I/O・ファイル・時間・Win32 は `src/platform/` に自前」の方針は変えない。**std の新しい API が便利でも、Io / Thread / OS まわりは platform 層の自前実装のまま**にする。
   - C のサードパーティ(stb_image、MikkTSpace、ufbx、libc-shim)と `addTranslateC` まわりの変更にも追従する。サードパーティのソースは改変しない。
2. **回避策の見直し**:
   - T12 で入れた回避策(`src/renderer/shader_build.zig`: 継承した非同期の stderr パイプへの `std.debug.print` が `STATUS_PENDING` で panic するので、`platform.console.write` で書く)が、新しい std でも必要かを確かめる。直っていても、platform 経由のままでよい(報告に結果を書く)。
   - `build.zig` のコメントにある「Zig 0.16 で MinGW ヘッダの CRT インライン関数を変換できない」件が、新しい版で解消したか確かめる。
   - コード中の `0.16` に依存した記述(コメント、版の検査)を更新する。
3. **挙動が変わらないことの確認**:
   - 既存のゴールデン(三角形・立方体・材質球)、graph10 の偏執モード一致、レンダーグラフのモックテスト、MPMC キュー・TLSF のストレステストが**移行前と同じ結果**になること。ゴールデンのハッシュは**変えてはいけない**(変わったら原因を突き止める。コンパイラの浮動小数点の扱いの変化など、理由が説明できて正しいと判断できる場合だけ、根拠を報告に書いて更新してよい)。
   - ReleaseFast・ReleaseSafe・Debug の 3 つで `zig build test` を通す(誤コンパイルの検出のため)。
4. **性能の確認**: New Sponza の中庭の全景(T13 の視点)、1920×1080 のパス別 GPU 時間と、読み込み時間(キャッシュあり)を移行前後で比べる。CPU 側(ロード、ジョブ)の時間が大きく悪化していないこと。

## やらないこと

- 機能の追加、リファクタリング(移行に必要な最小限の変更だけ)
- `docs/` と `AGENTS.md` の編集(版の記述はオーケストレーターが更新する。必要な書き換えは報告に列挙する)、コミット
- ウィンドウを開く実行での検証

## 完了条件

- `zig build`、`zig build test`(Debug / ReleaseSafe / ReleaseFast)、`zig build smoke`、`zig build smoke-gpu`、`zig build gpu-test`(**5 回連続**、`-Dsponza-dir=E:/KestrelAssets/IntelSponza` ありを 1 回含む)、`zig fmt --check src build.zig` が通る
- 検証層の error・warning 0、フレーム中のヒープ確保 0、フレーム中の同期パイプライン生成 0、ゴールデンが移行前と一致
- 報告に: 破壊的変更ごとの対応一覧(何が変わり、どう直したか、std ソースのどこで確かめたか)、回避策の見直し結果、移行前後の性能比較、`AGENTS.md`・`docs/` で書き換えが必要な箇所の一覧、AGENTS.md に足すべき「0.18-dev で間違えやすい点」
