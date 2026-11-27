# C5 報告 — レンダーグラフの Vulkan 非同期コンピュート

ベース 1dc4f79 の Claude C5 ワークツリーから未コミット差分 5 ファイルを復元した。取得前後の HEAD、未追跡を含む status、変更ファイルの SHA-256 と、復元直後の各値が一致した。作業ブランチは codex/c5-async-compute。Zig は 0.16.0。

## 実装

| ファイル | 変更 |
|---|---|
| src/rendergraph/root.zig | キュー宣言、スケジュール、所有権移譲、エイリアス配置、JSON ダンプ、CPU モックの注入試験 |
| src/rendergraph/timings.zig | バッチ別タイムスタンプ、キュー別区間とその交差、GPU フレーム時間 |
| src/rhi/root.zig、src/rhi/context.zig | 専用キューの可用性とファミリー番号、最終 graphics 提出に合成するタイムライン待機 |
| src/rhi/caps.zig、src/rhi/device.zig、src/rhi/timestamps.zig | オプションの calibrated timestamps、ファミリー別 timestampValidBits |
| src/renderer/graph10.zig、shaders/graph10.slang | 前フレームの半解像度画像を使う広域 glow と合成 |

- Builder.addPass は graphics。Builder.addAsyncComputePass は compute、転送、間接引数のアクセスを宣言できる。Graph.async_compute は auto / on / off。auto は T0 で無効、専用 compute family がなければ on も graphics へフォールバックする。依存上並行できる graphics パスがない場合や固定バッチ容量に収まらない場合も graphics を使う。
- キュー間の依存は可能な限り早く signal し、最初に必要となるバッチで wait する。全バッチの記録を提出前に済ませる。最後の待機は呼び出し元の graphics コマンドバッファの提出に合成する。呼び出し元の外部待機は最終バッチに適用される。取得したスワップチェーン画像を早いバッチで触る計画は拒否する。
- バッファと画像は既存の EXCLUSIVE を維持した。内容が必要なキュー変更で release/acquire の対とタイムライン待機を使う。CONCURRENT なら所有権のバリアを省けるが、作成時に共有ファミリーを固定する必要があり、依存とレイアウトの同期は残る。一般の資源に共有を広げる性能上の根拠は今回得ていない。内容を捨てる一時資源はキュー変更時に再初期化する。キュー内の順序またはキュー間の wait で全アクセスを順序付けられる場合に限り、同じメモリ範囲を再利用する。
- 履歴は C4 の 2 枚を使う。前フレームの graphics の完了後、prologue で前フレーム画像の所有権を compute に渡し、epilogue で graphics に戻す。初回と履歴無効時は現在の画像を使う。履歴が有効な場合の glow は 1 フレーム前の見え方になる。
- CPU モックでは同時に生きる graphics と compute の資源を検査し、画像とバッファの release/acquire を通した。最終バッチの wait を外すと MissingFrameSemaphore、acquire を外すと MissingOwnershipTransfer。同期スケジュールも同じグラフで検査した。

## ヘッドレス検証

| コマンド | 結果 |
|---|---|
| zig build | 成功 |
| zig build test | 成功。144 成功、既存の 2 スキップ |
| zig fmt --check src build.zig | 成功 |
| zig build smoke | 成功。600 フレーム、フレーム中の確保と同期パイプライン生成 0、同期検証 error / warning 0 |
| zig build smoke-gpu | 成功。triangle、cubes、graph10、spheres 各 300 フレーム、同期検証 error / warning 0 |
| zig build gpu-test | triangle、cubes、graph10、spheres、空の検査は通過。FlightHelmet はアセットがなくスキップ。最終の hot reload が ShaderReloadTimedOut で失敗。C5 未適用の main 8933cf0 でも同じ |
| zig build gpu-test -Dshader-reload=false | 成功。GPU-assisted validation と同期検証を有効にして error / warning 0 |

RTX 2080、ドライバ 621.24、Vulkan SDK 1.4.363。graph10 は 256×256、5 フレーム。各実行に synchronization_validation_enabled と validation_summary errors=0 warnings=0 があり、全組み合わせの RGBA ピクセル SHA-256 は **ef6021c0e424ef56c1043d280be41c01c18f60aa4a2e72240311e9f6ceef67d0** だった。

| キュー | エイリアスあり | エイリアスなし |
|---|---|---|
| async | 通常・偏執とも一致 | 通常・偏執とも一致 |
| sync | 通常・偏執とも一致 | 通常・偏執とも一致 |

Claude の一時的なアプリ内比較ループを取り除いた。比較では一時 CLI パッチで --rg-no-async / --rg-no-alias を切り替え、既存の --rg-paranoid と組み合わせて個別プロセスで起動した。CLI パッチはチェックアウトの外の c5-evidence/graph10-verification-cli.patch に保全し、納品差分から外した。恒久的な切替は Graph.async_compute / Graph.aliasing / Graph.paranoid。画像ゴールデンは更新していない。

## RTX 2080 の実測

1080p、600 フレーム × 各モード 3 回、エイリアスあり、偏執なし。各実行の p50 と p99 の中央値を掲載。GPU 時間は先頭のパスタイムスタンプから最後のタイムスタンプまで。ReleaseFast は Vulkan 検証なし、Debug は同期検証有効。実行順は async、sync、sync、async、async、sync。

| ビルド | モード | GPU フレーム p50 / p99 (ms) | Graphics / compute 区間和 p50 (ms) | 両キューの交差 p50 / p99 (ms) |
|---|---|---:|---:|---:|
| ReleaseFast | async | 0.4314 / 1.1229 | 0.3755 / 0.2329 | 0.2276 / 0.2939 |
| ReleaseFast | sync | 0.3507 / 0.3776 | — | — |
| Debug | async | 0.4770 / 0.7331 | 0.3767 / 0.0423 | 0.0000 / 0.2958 |
| Debug | sync | 0.4142 / 0.4180 | — | — |

| ReleaseFast のパス | Async p50 (ms) | Sync p50 (ms) |
|---|---:|---:|
| Glow source | 0.0186 | 0.0183 |
| Glow downsample 2 | 0.0216 | 0.0062 |
| Glow upsample 2 | 0.0914 | 0.0075 |
| Composite bloom | 0.0434 | 0.0387 |
| Composite glow | 0.0477 | 0.0369 |
| Tone map | 0.0334 | 0.0301 |

- RTX 2080 は graphics family 0、compute-only family 2。両方のタイムスタンプは 64 ビット。定常フレームのグラフダンプは graphics prologue、10 パスの専用 compute バッチ、11 パスの独立 graphics バッチ、2 パスの最終 graphics バッチ。compute は prologue の signal を待ち、最終 graphics は compute の signal を待つ。同期版は graphics の 1 回の提出。
- VK_KHR_calibrated_timestamps を有効化し、2 つのキューの同一デバイス時計の区間を比較した。VK_EXT も選択できる。タイムスタンプがない compute family はパス計測をスキップし、共通時計を保証できない機種ではキューをまたぐフレーム時間と区間の交差を報告しない。区間の交差はパス境界間の計測であり、実行ユニットの同時稼働率は未計測。
- 非同期で GPU フレーム p50 は ReleaseFast で約 23%、Debug で約 15% 悪化。glow の小さなディスパッチの区間が伸びており、4 回の提出、所有権移譲、計算・帯域競合のコストを短い処理が吸収できていない可能性がある。要因別のコストは分離していない。T1/T2 の auto では graph10 の glow が専用キューを使用するため、統合判断にはこの性能結果を含める。
- Claude の旧版で 4K の p50 は async 1.3538 ms、sync 1.2896 ms。こちらでも暫定版の 1080p Debug で p50 の悪化と交差の p50 0 を確認した。前フレーム履歴と提出前記録を取り入れた版で上記の重なりを測定できた。履歴版の 4K は未計測。

ログ、全パスの summary.json、グラフダンプ、比較用 PNG は作業ディレクトリの c5-evidence に保存した。デバイス時計と所有権移譲の根拠は [Vulkan Queries](https://docs.vulkan.org/spec/latest/chapters/queries.html) と [Vulkan Synchronization and Cache Control](https://docs.vulkan.org/spec/latest/chapters/synchronization.html#synchronization-queue-transfers) にある。

## T14b 以降への申し送り

- 独立した仕事を専用 compute の候補にする。現フレームの graphics 出力への依存を足すと compute の開始が遅くなる。T0 と専用キューがないデバイス用に同じパスを graphics でも記録できるようにする。
- 新しい履歴は初回、リサイズ、未提出の後に previous を読まない分岐を用意する。外部待機が必要な入力は最終 graphics バッチの制約を考慮する。
- 実ウィンドウ・present 経路、T0 実機、他ベンダー、異なる timestampValidBits の実機、GPU 上のバッファ所有権往復は未検証。バッファの往復は CPU モックで検査した。
