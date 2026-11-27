# T3: Win32 ウィンドウ・入力・時間・ログ(M0 の 3/4)

まず `AGENTS.md`、`docs/DESIGN.md` §3.4・§6、`docs/ENGINE.md` §8 を読むこと。T1・T2 の成果(ビルド構成、`platform/vmem`、`core/memory`)を前提にする。

## やること

1. **`src/platform/time.zig`**: `QueryPerformanceCounter` / `QueryPerformanceFrequency` を `extern` 宣言して使う。`now() -> Ticks`、`ticksToNs` / `ticksToSeconds`、`sleepPrecise(ns)`(`timeBeginPeriod(1)` + 粗い Sleep + 最後はスピン待ちのハイブリッド。`CreateWaitableTimerExW` の高分解能フラグを使える場合は使う)。
2. **`src/platform/window.zig`**: Win32 ウィンドウ。
   - `RegisterClassExW` / `CreateWindowExW` / `PeekMessageW` 等を自分で宣言(`std.os.windows` に頼らない)。DPI 対応(Per-Monitor V2)を有効にする。
   - API: `Window.create(opts)`(タイトル、クライアントサイズ、リサイズ可否)、`pumpEvents()`(1 フレーム分のメッセージ処理)、`shouldClose()`、`clientSize()`、`nativeHandle()`(後で Vulkan のサーフェス作成に使う HWND と HINSTANCE)、`destroy()`。
   - **ヘッドレス**: ウィンドウを作らずに同じループを回せるよう、ウィンドウは任意にする(`app` 側で選べる)。
   - イベント処理中にヒープ確保しない。
3. **`src/platform/input.zig`**: Raw Input(キーボードとマウス)。
   - `RegisterRawInputDevices` で登録、`WM_INPUT` を `GetRawInputData` で読む(バッファは固定長、確保しない)。
   - 1 フレーム分の入力を `InputState`(キーの押下状態・押した瞬間・離した瞬間、マウスの相対移動、ボタン、ホイール)に集約する。`extern struct` で、将来の入力記録・リプレイでそのまま書き出せる形にする。
   - フォーカスを失ったら押下状態をクリアする。
4. **`src/core/log.zig`**: 構造化ログ。
   - レベル(debug / info / warn / err)、スコープ(comptime の enum リテラル)、`key=value` 形式の 1 行出力。
   - 出力先は `src/platform/console.zig`(`GetStdHandle` + `WriteFile` を自分で宣言)。書式化は固定長のスタックバッファで行い、**ヒープ確保しない**。
   - Release ビルドでも warn 以上は残す。
5. `build.zig` の `run` ステップが `zig build run -- <args>` の引数(`b.args`)を実行ファイルへ渡すようにする。引数の解析は `std.process` の 0.16 の API を手元の std ソースで確認して使う(初期化時のみ確保してよい)。
6. `src/app/main.zig` を更新: `--headless` でなければウィンドウを開き、Esc かクローズで終了するループ。ループは素朴でよい(固定タイムステップと計測は T4)。起動・終了をログに出す。
7. テスト: time の単調増加、ログの書式化(バッファへの書き出しを検証)、`InputState` の押した瞬間/離した瞬間の遷移ロジック(Win32 に依存しない純粋関数に分けてテストする)。ウィンドウ生成はテストしなくてよい。

## やらないこと

- 固定タイムステップ、フレーム計測、確保数の検査(T4)
- Vulkan、ImGui、Tracy などの外部ライブラリ
- `docs/` の編集、コミット

## 完了条件

- `zig build`、`zig build test` が成功する
- `zig build run -- --headless` が数フレーム回って正常終了するモード(例: `--frames 10`)を持つこと。ウィンドウありの起動も、起動直後に終了できるオプション(`--frames`)で確認する
