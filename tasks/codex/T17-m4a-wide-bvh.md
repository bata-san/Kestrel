# T17: ワイド BVH(ビルド / refit / 走査)と ray query バックエンド(M4a)— PR で納品

**納品方法**: ブランチ `codex/m4a-wide-bvh` を最新の `main` から切り、作業をコミットして **PR を作る**(PR で納品するエージェント向けの例外。AGENTS.md「作業の進め方」)。コミットメッセージに `Co-Authored-By` 行は付けない。PR の本文に日本語の報告を書く(最後の「報告」の項目)。`main` へのマージはしない(オーケストレーターがレビューして手元の GPU で検証してからマージする)。

まず `AGENTS.md`、`docs/ROADMAP.md`(M4a・§4)、`docs/RENDERING.md` §1・§2・§4.2・§4.3・§7・§8(M4a / M4b)、`docs/ENGINE.md` のレンダーグラフと RHI の節、`src/core/math/README.md`(右手系、+Y 上、Reversed-Z)、`tasks/claude/C4-report.md`・`tasks/claude/C5-report.md`(あれば。履歴リソースと非同期コンピュート)を読むこと。

## 背景

RENDERING.md の GI(M5b)・鏡面(M5c)・リファレンスパストレーサ(M4b)は、すべて**同じワイド BVH** の上に載る。T0 / T1(GTX 10 / 16、HW レイトレなし)はコンピュートで BVH を走査し、T2(RTX)は `VK_KHR_ray_query` を使う。M4a の完了条件は「**同一シーンで両バックエンドの結果が一致**」。手元の GPU は RTX 2080(T2)なので、両方を同じ機械で比べられる。

並行して Codex が `src/renderer/`(ビジビリティバッファ、GPU カリング)・`src/rhi/`(間接描画)・`src/rendergraph/`(アクセス種別)・`shaders/` を変更している。**衝突を減らすため、新しいコードは新しいファイル・ディレクトリに置き、既存ファイルの変更は登録・公開に必要な最小限の行にする**。

## やること

1. **CPU 側の BVH(新しいモジュール `src/bvh/`)**:
   - 依存は `std` と `core.math` だけにする(Win32 の platform 層に依存しない。どの OS でも `zig build test-bvh` で単体テストが走るように、`build.zig` に数学だけを公開するモジュールが必要ならそれも足す)。層の順は `core` → `bvh` → `rhi` の位置に入れ、`renderer` から使う。この層の追加はオーケストレーターが許可する(`build.zig` のモジュール構成で依存方向を強制すること)。
   - **ビルド**: 三角形(インスタンス単位の BLAS)とインスタンス(TLAS)の 2 段。BLAS は binned SAH の BVH2 を作り、**8 分木に畳み込む**(Ylitie et al. 2017「Efficient Incoherent Ray Traversal on GPUs Through Compressed Wide BVHs」の CWBVH 方式: 子の AABB を親の基準で 8 bit に量子化した 80 B ノード)。BVH4 との比較もして、T0 で BVH4 の方が速い可能性を報告に書く(既定は 8)。
   - 並列化は、呼び出し側が渡す「並列 for」のコールバックで行う(`core.jobs` は呼び出し側が差し込む。テストは単一スレッドでよい)。ロード時の確保はアリーナ、フレーム中の確保 0。
   - **refit**: 頂点が動いたメッシュ(将来のスキニング)用に、トポロジを保ったまま AABB だけ更新する。TLAS は毎フレーム作り直せる速さにする(インスタンス数 1 万で何 ms かを報告)。
   - **CPU の参照走査**: 最近接ヒットと任意ヒット(影)のレイ判定。三角形との交差は watertight な方式(Woop et al. 2013)。これが GPU 両バックエンドの「正解」になる。
   - New Sponza 級(574 万三角形、448 プリミティブ)でのビルド時間とメモリ量を測る(アセットがある環境だけ。無ければ手続き生成の大きなメッシュで)。
2. **GPU のコンピュート走査(T0 / T1 用)** `src/renderer/rt/` と `shaders/rt_*.slang`:
   - BVH のノード・三角形を GPU バッファに置き(BDA)、スタック式の走査(CWBVH の論文の、子を近い順に処理するスタック)を Slang で書く。最近接と任意ヒットの 2 種類。
   - BLAS / TLAS の更新はレンダーグラフのパスとして(C5 の非同期コンピュートに載せられる形で)。
3. **ray query バックエンド(T2 用)**:
   - `VK_KHR_acceleration_structure` と `VK_KHR_ray_query` を、対応 GPU でだけ有効にする(`Caps` に追加。非対応なら自動でコンピュート走査に落ちる)。RHI に加速構造の作成・ビルド・コンパクションを足す(新しいファイル `src/rhi/accel.zig` に。既存ファイルは公開と機能有効化の行だけ)。
   - 同じシェーダコードから、`#if` かインターフェースで 2 つのバックエンドを切り替えられるようにする(`--rt-backend compute|rayquery`)。
4. **一致の検証**(M4a の完了条件):
   - 単体(CPU、どの OS でも): 手続き生成のシーン(球の集まり、薄い板、縮退三角形、インスタンスの回転・拡大)で、BVH 走査と総当たりの結果が完全に一致する。CWBVH の量子化で AABB が元の AABB を必ず含む(保守的)。refit 後も一致する。
   - GPU(ヘッドレス): 同じ 100 万本のレイ(カメラからの一次レイ、ランダムな方向の二次レイ、影レイ)を CPU 参照・コンピュート走査・ray query で撃ち、**ヒットの有無・三角形 ID・距離**を比べる。完全一致しないもの(浮動小数点の差で境界に当たるレイ)の割合と許容条件を決めて報告する。`zig build gpu-test` に組み込み、New Sponza があればそれでも比べる(`-Dsponza-dir`)。
   - デバッグ表示: 一次レイの走査ステップ数のヒートマップと、ヒットした三角形 ID の色分け(両バックエンド)。
5. **性能**: RTX 2080 で、New Sponza の中庭視点の 1920×1080 一次レイと、ランダム方向の二次レイ(10⁵ 本、RENDERING.md §4.2 の想定量)について、コンピュート走査と ray query の時間(Mrays/s)。BVH8 と BVH4 の比較。

## 検証環境について

- **GPU と Windows がある環境(オーナーの PC)**: AGENTS.md の検証をすべて通す(`zig build`、`zig build test`、`zig build smoke`、`zig build smoke-gpu`、`zig build gpu-test`。すべてヘッドレス。ウィンドウを開く実行はしない)。
- **GPU や Windows が無い環境(クラウドなど)**: `zig build test-bvh`(CPU の単体テスト)を必ず通し、Windows 向けのビルドが通ること(`zig build -Dtarget=x86_64-windows-gnu` など)を確かめる。GPU テストは書くが実行できないので、PR の本文に「GPU 未検証」と明記する(オーケストレーターが手元の RTX 2080 で走らせる)。`slangc` が無くシェーダをコンパイルできない場合も同様に明記する。
- Zig は `.zig-version` の版を使う(現在 0.16.0)。違う版しか無い環境では作業を止めて PR の本文に書く。

## やらないこと

- リファレンスパストレーサ本体(M4b)、サーフェスキャッシュと GI(M5b)、SSR(M5c)
- ビジビリティバッファ・カリング・マテリアル解決(並行中の T14b)の変更。既存の描画経路の変更
- `docs/` の編集(`docs/research/licenses.md` に 1 行足すのは許可)。外部ライブラリの取り込み(BVH は自作する。参考実装を読む場合はライセンスを確認し、コードをコピーしない)

## 報告(PR の本文)

AGENTS.md の形式(変更したファイル一覧、実行した検証コマンドとその結果、設計から外れた判断とその理由、未解決の点)に加えて: CWBVH のノード形式と量子化、ビルドの方法と New Sponza(または代わりのシーン)でのビルド時間・メモリ、refit と TLAS の時間、一致検証の方法と結果(不一致の割合と許容条件)、性能表(compute / ray query、BVH8 / BVH4)、検証できなかった項目。
