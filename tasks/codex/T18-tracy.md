# T18: Tracy プロファイラの統合(CPU・ジョブ・GPU・メモリ)— PR で納品

**ブランチ `codex/tracy`。`tasks/codex/PR-RULES.md` に従う。**

まず `AGENTS.md`、`tasks/codex/PR-RULES.md`、`docs/DESIGN.md`(計測ファースト、Tracy を最初から)、`docs/ROADMAP.md` §4・§4.1、`src/core/profiler.zig`(Tracy 用に予約された空の API と `build_options.tracy`)、`src/core/jobs/`、`src/rendergraph/timings.zig`(GPU タイムスタンプ)を読むこと。

## やること

1. **Tracy クライアントの取り込み**: https://github.com/wolfpld/tracy の**タグ付きリリース**から、クライアント(`public/TracyClient.cpp` と必要なヘッダ)だけを `src/platform/third_party/tracy/` に無改変で置く。ライセンス(BSD-3 のはず)をソースで一次確認して README に書く。サーバ(GUI)は取り込まない。README に、対応するサーバの版と入手先を書く。
2. **ビルドオプション** `-Dtracy=true`(既定 false)。false のときは C++ をビルドせず、`core.profiler` は今のまま空の inline 関数になって**コストがゼロ**であること(リリース版に何も残らないことを、シンボルかサイズで確かめる)。true のときは `TracyClient.cpp` を静的ライブラリにし、C API(`TracyC.h`)を Zig から呼ぶ。`TRACY_ON_DEMAND` を既定にする(サーバが繋がるまで記録しない)。
3. **`core.profiler` の実装**(API は Zig の慣用に沿って、ホットパスで使える形に):
   - CPU ゾーン(`zone("name")` → `end()`)、フレームの区切り、名前付きのプロット(数値の時系列)、メッセージ。ゾーン名は comptime 文字列で、ソース位置は静的に持つ(実行時の確保なし)。
   - **スレッド名**: `src/platform/thread.zig` のスレッド生成と `core.jobs` のワーカーに名前を付ける。
   - **ジョブのタイムライン**: `core.jobs` の各ジョブの実行をゾーンにする(ジョブ名を渡せる API を足してよい)。
   - **メモリ**: アリーナの確保・リセットと、`src/rhi/memory/` の GPU 確保・解放を Tracy のメモリイベント(名前付きプール)で記録する。
   - **GPU ゾーン**: レンダーグラフのパスごとの GPU 時間を Tracy の GPU ゾーン(Vulkan のコンテキスト)として送る。既存の `rendergraph/timings.zig` のタイムスタンプを使い回し、二重に問い合わせない。キャリブレーション(CPU と GPU の時刻の対応)は `VK_EXT_calibrated_timestamps` があれば使う。
4. **計装**: メインループ(入力・更新・レンダーグラフのコンパイル・記録・サブミット・提示)、アセットの読み込み(解析・デコード・ミップ・圧縮・キャッシュ)、パイプラインの非同期生成、シェーダのホットリロード。数は多すぎず、1 フレームのゾーン数が数百以内。
5. **テストと確認**:
   - `-Dtracy=false` で既存のテスト・ゴールデン・性能が変わらない(`zig build test`、`zig build gpu-test`、smoke の時間)。
   - `-Dtracy=true` でもビルドとヘッドレスの実行が通り、フレーム中のヒープ確保 0 の検査に引っかからない(Tracy 内部の確保は検査の対象外にする必要があれば、理由を書いてそうする)。
   - サーバに繋いでの見た目の確認はオーナーが行う。PR の本文に、繋ぎ方(`zig build run -Dtracy=true` とサーバの起動手順)と、何が見えるはずかを書く。ヘッドレスで、Tracy のキャプチャを CLI(`tracy-capture`)で保存できるならそれも試す(できなければ未検証と書く)。

## やらないこと

- 既存の計測(`--metrics-out` の summary.json、GPU タイムスタンプ)の置き換え(並存させる)
- `docs/` の編集、ウィンドウを開く実行

## 報告の追加項目

取り込んだ Tracy の版とライセンス、`-Dtracy=false` でコストがゼロであることの確かめ方と結果、計装した場所の一覧、GPU ゾーンの実装方法、サーバへの繋ぎ方。
