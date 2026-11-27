# C4 報告: レンダーグラフのメモリエイリアシングと履歴リソース(M2b)

## 変更ファイル

| ファイル | 内容 |
|---|---|
| `src/rendergraph/root.zig` | 寿命からの配置(`Placement`)、エイリアスのバリア、`Builder.history`、`Graph.aliasing` の切り替え、JSON ダンプへのエイリアス情報、CPU モック RHI の拡張とテスト |
| `src/rhi/objects.zig` | placed resource(`createAliasHeap` / `destroyAliasHeap` / `createPlacedTexture` / `createPlacedBuffer`)、作らずに要件を問い合わせる `textureRequirements` / `bufferRequirements`、生成情報の検証を `textureInfo` / `bufferInfo` に切り出し |
| `src/rhi/memory/root.zig` | `allocateHeap`(TLSF を使わない専用ブロック)、`placed_block`(解放しない割り当ての印) |
| `src/rhi/root.zig` | 上記の公開と `reportTransientMemory`(ログと `summary.json` への記録) |
| `src/rhi/vk/loader.zig` | `vkGetDeviceImageMemoryRequirements` / `vkGetDeviceBufferMemoryRequirements`(Vulkan 1.3 コア) |
| `src/core/metrics.zig` | `TransientMemory` と、`summary.json` の `rendergraph_memory` 欄 |

`src/app/`・`src/renderer/`(`graph10.zig` も含む)・`shaders/`・`tests/golden/`・`docs/`・`src/asset/` は変更していない。graph10 はそのままで削減が 47% 出たので、一時リソースを足していない。ゴールデンハッシュは変わらない。

## 検証

| コマンド | 結果 |
|---|---|
| `zig build` | 成功 |
| `zig build test` | 成功(rendergraph は 9 テスト。うち 4 つが新規) |
| `zig build smoke` | 成功(600 フレーム、フレーム中の確保 0、検証層 error 0 / warning 0) |
| `zig build smoke-gpu` | 成功(4 シーンとも検証層 error 0 / warning 0。同期検証も有効) |
| `zig build gpu-test` | 成功(triangle・cubes・graph10・spheres・シェーダリロード。GPU-AV 有効で error 0 / warning 0)。FlightHelmet はアセットが無いため、既存の仕組みでスキップされた |
| `zig fmt --check src build.zig` | 差分なし |

### graph10 での描画一致(ヘッドレス、256×256、5 フレーム)

エイリアシングの切り替えを CLI から指定する手段が `src/app/` に無いので、`main.zig` に一時的なパッチ(コミットしていない)を当てて、既存の偏執比較に続けて「エイリアシングなし × 偏執なし / あり」を描き、ハッシュを比べた。

| エイリアシング | 偏執モード | SHA-256 |
|---|---|---|
| あり | なし | `f9b1f8e9a429d3f8e4d32e92650cab72c6f918c7ab67a3c1fc3d335e4f080ae0` |
| あり | あり | 同上 |
| なし | なし | 同上 |
| なし | あり | 同上 |

`--rg-paranoid` を付けて起動した場合も 4 通りすべて同じハッシュ。検証層は error 0 / warning 0。

### VRAM 削減率(一時リソースの合計)

| シーン / 解像度 | 一時リソース | 配置したもの | エイリアスなし | エイリアスあり | 削減率 |
|---|---|---|---|---|---|
| graph10 256×256 | 10 | 10(ヒープ 1) | 1,478,656 B | 786,432 B | **46.8%** |
| graph10 1920×1080 | 10 | 10(ヒープ 1) | 50,872,320 B(48.5 MiB) | 26,542,080 B(25.3 MiB) | **47.8%** |
| spheres 256×256 | 12 | 11(ヒープ 1) | 17,900,544 B | 17,597,440 B | 1.7% |
| cubes 256×256 | 1 | 1 | 262,144 B | 262,144 B | 0% |

バイト数は `vkGetDevice*MemoryRequirements` の要件サイズの合計(エイリアスなし)と、ヒープサイズ + 配置しなかった一時リソースの要件サイズ(エイリアスあり)。spheres は一時リソースの大半が同時に生きている(影・大気 LUT・HDR などが最後まで参照される)ため削減が小さい。

出力先:
- ログ: `level=info scope=rendergraph event=transient_memory aliasing=… resources=… aliased_resources=… heaps=… unaliased_bytes=… aliased_bytes=… allocated_bytes=… reduction_percent=…`(配置し直したときだけ。フレームごとには出ない)
- `--metrics-out` の `summary.json`: `rendergraph_memory` 欄(同じ項目)。エイリアス用ヒープは専用ブロックとして `gpu_memory_heaps` の `allocated_bytes` にも入る。
- `--rg-dump` の JSON: 各リソースに `role` と `alias`(heap / offset / size)、トップレベルに `alias_heaps` と `memory`。

## 配置アルゴリズム

1. `Graph.compile` のキャッシュミス時に、生きている一時リソース(`Builder.create` で作り、カリング後も使われるもの)ごとに `vkGetDeviceImageMemoryRequirements` / `vkGetDeviceBufferMemoryRequirements` で要件(サイズ・アラインメント・メモリ型ビット・専用確保の要否)を取る。リソースを作らずに聞けるので、配置はコンパイルの一部として CPU だけで完結し、キャッシュヒット時は問い合わせも再計算もしない(テストで確認)。
2. 対象外: エクスポートした一時リソース、専用確保が必須のもの、ホスト可視のバッファ(readback など)、デバイスアドレス付きのバッファ。これらは従来のプール(自前メモリ)に置き、合計バイト数には両方の側で数える。
3. サイズ降順(同サイズは最初の使用が早い順)に並べ、各リソースを「同じ種類(イメージ / バッファ)で、メモリ型ビットの積が 0 にならないヒープ」に入れる(最大 4 ヒープ)。ヒープ内では、寿命が重なる配置済みリソースと範囲が重ならない最小のアラインメント済みオフセットを first-fit で選ぶ(衝突したら相手の末尾へ進め、アラインし直して再確認)。これは ENGINE.md §3.5 の「サイズ降順 + first-fit」の区間彩色そのもの。
4. イメージとバッファを別ヒープにした理由: 線形リソースと最適タイリングのリソースが同じメモリを使わないので、`bufferImageGranularity` を考えなくてよい(既存の TLSF アロケータも同じ方針)。リソース数は最大 32 なので O(n²) で十分速い。
5. 物理リソースの生成は `provision`(フレームの外、キャッシュミス時だけ)。ヒープを `rhi.createAliasHeap` で確保し、各リソースを `createPlacedTexture` / `createPlacedBuffer` で指定オフセットに結びつける。フレーム中の確保は 0 のまま(`--check-zero-alloc` で確認)。形が変わったら配置済みリソース → ヒープの順に遅延破棄する(遅延破棄キューは投入順に破棄する)。

## エイリアスのバリア

- 配置したリソース B の最初のアクセスでは、既存の「最初の遷移」の候補(`initial: true`)を使い、その遷移元の状態を `Placement.before[B]` にする。中身は、B とメモリ範囲が重なる同じヒープの全リソース(B 自身を含む)の、フレーム末の状態(最後の書き込みと読みのステージ・アクセスの和)を合わせたスコープで、レイアウトは `UNDEFINED`(内容は捨てる)。
  - 同じフレームで先にそのメモリを使ったリソースの最後のアクセス → B の最初のアクセス、の実行・メモリ依存になる。
  - 前のフレームの同じメモリへのアクセス(同じキューの前の提出)も同じバリアで覆う。前のフレームで最後に触ったのがどのリソースかに関係なく正しくなるよう、重なる全員を含めた(ステージマスクが少し広がるだけの過同期)。
- バッファも同じ(遷移元スコープ付きのバッファバリア)。
- 最初のアクセスが読みなら、コンパイル時に `error.UninitializedGraphResource`(従来の「書かずに読む」検査をそのまま使う。配置したメモリには他人のデータが入っているため)。
- CPU モック RHI(`MockRhi.checkWith`)は、配置済みリソースの最初の使用時に、範囲が重なり先に使われた全リソースについて、バリアの遷移元がその書き込みスコープと読みのステージを覆い、イメージなら `UNDEFINED` から遷移していることを確かめる。`Placement.before` のスコープを空にすると `error.AliasHazard` で落ちることをテストで確認した(イメージとバッファの両方)。寿命が重なるのに範囲が重なる配置は `error.AliasedLifetimesOverlap` になる。

## 履歴リソースの API

```zig
const h = try builder.history(desc); // rg.History
// h.previous: 前フレームに h.current へ書いた内容。読み取り専用(書く宣言は error.HistoryPreviousIsReadOnly)
// h.current : 今フレームの書き込み先。宣言したフレームでは必ず書く(書かないと error.UninitializedGraphResource)
// h.valid   : previous の内容が有効か
```

- `history` を毎フレーム同じ順で呼ぶ。k 番目の呼び出しが k 番目の履歴(最大 8)を続ける。`Builder.reset` をまたいで追跡状態(記述子のキー、どちらが current か、最後に提出した世代)を持つ。
- 物理リソースは 2 枚。`Graph.submitted()` で、各リソースのフレーム末の状態を物理側へ移し、2 枚を入れ替える。前フレームの書き込み → 今フレームの読み(RAW)と、前フレームの読み → 今フレームの書き込み(WAR)は、既存のプールと同じ「物理リソースの持ち越し状態」から張られる。
- current は自動でエクスポート扱い(同じフレームで誰も読まなくても書くパスはカリングされない)。
- エイリアシングの対象外。graph の形が変わっても、記述子が同じなら 2 枚とも作り直さないので履歴は続く。
- `valid == false` になる場合: 初回フレーム、記述子の変化(リサイズなど。2 枚とも作り直す)、直前のビルドが提出されなかった(世代が 1 つ飛んだ)、`Graph.retire()` の後。このとき previous の内容は未定義で、`UNDEFINED` からの遷移だけが行われる(履歴の previous に限り、未定義の内容を読む遷移を許す)。

テスト: 入れ替え(前フレームの current が今フレームの previous)、初回・提出されなかったフレーム・サイズ変更での無効、前フレームの書き込みを読むバリアを外すと `ReadAfterWrite` で落ちること、current を書かないとエラー。

## 切り替え

`Graph.aliasing: bool = true`。`false` にすると次の `provision` で配置を使わずプールに戻る(配置計算は行うので、削減できたはずの値はメトリクスに出る)。`Graph.paranoid` と独立に組み合わせられる。プールは、今の形で使わなくなったエントリを `provision` で解放するようにした(以前は再利用されるまで残っていた)。切り替えで VRAM の差が実際に出るようにするため。

## 設計から外れた判断・制約

1. **アプリ側の配線をしていない**: `--rg-no-alias` のような CLI フラグと、gpu-test の「エイリアシングなし」比較は `src/app/` の変更が要るため入れていない(上記の 4 通り比較は一時パッチで確認)。T13 の統合後に、`main.zig` の graph10 の偏執比較の後へ次を足すことを提案する:
   ```zig
   for ([_]bool{ false, true }) |paranoid| {
       var extra = try headless.Offscreen.init(opts.extent);
       defer extra.retire() catch {};
       graph.graph.paranoid = paranoid;
       graph.graph.aliasing = false;
       for (0..drawn) |_| try extra.draw(&pass, &graph);
       try extra.readback(other, paranoid);
       if (!std.mem.eql(u8, pixels, other)) return error.AliasingImageMismatch;
   }
   graph.graph.aliasing = true;
   ```
   と、`--rg-no-alias` で `graph.graph.aliasing = false` にするオプション。
2. **メトリクスの経路**: `summary.json` は `renderer.Stats` を経由せず、`core.metrics` のモジュール変数 `transient_memory` に `rhi.reportTransientMemory` が書き、`writeOutput` が `rendergraph_memory` として出す。`src/renderer/`・`src/app/` を触れないことと、rendergraph が rhi にしか依存できないことによる。複数のグラフがある場合は「一時リソースを持つ最後に配置し直したグラフ」の値になる(一時リソースの無い補助グラフ、例: ヘッドレスの読み戻し、は記録しない)。
3. 無効な履歴をクリアしない(読む側が `valid` で分岐する前提)。クリアするには転送用途の追加とクリアコマンドが要り、深度形式も扱う必要があるため見送った。
4. エクスポートした一時リソースは配置しない(フレーム外へ内容を渡すため、後のリソースに上書きされると困る)。

## レンダラ側(T13 以降)への申し送り

- 一時リソースは「最初のアクセスは書き込み」が必須(読みから始めるとコンパイルエラー)。`color_load` のように前の内容を読むアクセスで始めない。クリアしたいなら `color_output`(レンダリング開始時のクリア)で書く。
- 寿命は実行順の最初と最後の使用で決まるので、大きな一時リソースは使い終わったらそれ以上宣言しないほど共有されやすい。同じパスで読みと書きがある 2 つは重ならない。
- 一時リソースをフレームをまたいで残したいときは `create` を使わず `history`(または永続リソースを `import`)。
- `history` は毎フレーム同じ順で呼ぶ。`valid == false` のときは previous の値を使わない(未定義で NaN もありうるので、掛け算で 0 にせず `select` で捨てる)。TAA や自動露出の順応値はこのフラグをプッシュ定数で渡す。
- 履歴の current は宣言したフレームで必ず書く。条件によって書かないなら、そのフレームでは `history` を呼ばない(次のフレームは `valid == false` になる)。
- ホスト可視バッファ・デバイスアドレス付きバッファは配置されない(プールに入る)。
- バリアやエイリアスを疑うときは `Graph.aliasing = false` と `Graph.paranoid = true` を組み合わせて切り分ける。`--rg-dump` の `alias` 欄で配置を確認できる。

## 未解決の点

- FlightHelmet のテストはアセットが無く、この環境では走っていない(gpu-test の既存のスキップ)。
- ウィンドウ経路(スワップチェーン)は検証していない(規約により `smoke-window` は走らせていない)。ウィンドウ経路もグラフの使い方は同じ。
- アプリ側の配線(上記 1)は未実施。
