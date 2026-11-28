# Kestrel — エンジン設計(RHI / レンダーグラフ / シェーダ / リソース / 周辺)v0

作成日: 2026-11-27 / 親文書: [DESIGN.md](DESIGN.md)(全体)・[RENDERING.md](RENDERING.md)(描画アルゴリズム)
本書は「それを支えるエンジン基盤」の設計。前提: Zig 0.18.0-dev を `.zig-version` の版に固定、Vulkan 専用、個人開発・AI 全保守、GTX 10 から RTX/RDNA まで動作保証、ネイティブ解像度基準(アップスケール・フレーム生成は任意オプション)、WQHD 120fps 挑戦。

---

## 0. 設計の骨子

1. **RHI は自作する(Vulkan 専用の薄い層)**。バリア/状態追跡は RHI に持たせず、**レンダーグラフが全責任を持つ**。
2. **レンダーグラフは必須の中核**。パス宣言から、バリア・レイアウト遷移・非同期コンピュート・一時リソースのメモリエイリアシング・パスのカリングを自動化する。
3. **バインディングは bindless 前提**。ただし **Pascal はドライバ凍結**のため、`descriptor_heap` は使えない見込み → 「ディスクリプタセット(基準)」と「ディスクリプタヒープ(新ドライバ用)」を**差し替え可能**にする。
4. **シェーダは Slang**。Zig の構造体を**単一の真実**として、シェーダ側の定義を自動生成する(CPU/GPU 不整合を排除)。
5. **AI が保守する前提**: ヘッドレス実行・スクリーンショット・フレームステップ・メトリクス出力を**エンジンの標準機能**にする。人間が見なくても動作を確認できること。

---

## 1. モジュール構成と依存規則

```
tools/      cooker(アセット)/ shaderc / bench / replay
game/       ゲーム DLL(ホットリロード)       ── C ABI(extern struct + 関数テーブル)
engine/     ecs / scene / asset / audio / physics-adapter / debug-server
renderer/   render world / passes(GI, 影, ポスト…)/ material / geometry
rendergraph/ パス宣言 → コンパイル → 実行
rhi/        Vulkan 薄ラッパ(device, memory, binding, pipeline, cmd, sync)
core/       memory(arena/pool/handle)/ math(@Vector)/ jobs / containers / log / profiler
platform/   Win32(→ Linux)/ window / input / time / files / threads / vmem
```

- **依存は下向きのみ**(上位 → 下位)。`build.zig` で各層を独立モジュールとして宣言し、逆向き import をビルドエラーにする。
- **RHI は renderer/engine を知らない**。レンダーグラフは RHI のみに依存。
- ゲーム DLL との境界は **C ABI**(`extern struct`、ハンドル、関数テーブル)。Zig 内部の型を渡さない。
- 外部 C ライブラリ(VMA、miniaudio、Jolt の C ラッパ、Tracy など)は `platform/third_party` に隔離。

---

## 2. RHI(自作)

### 2.1 方針と理由
- **対象 API は Vulkan のみ**。D3D12/Metal の抽象化はしない(抽象化コストと検証対象が増えるため)。代わりに **GPU 機能ティア(T0/T1/T2、RENDERING.md §2)** を抽象化する。
- **既製 RHI を使わない理由**: NVRHI などは**コマンドリスト内で状態追跡とバリア自動配置**を行う設計で、**レンダーグラフ側の全体最適なバリア管理と衝突**する。参考として The Forge / Diligent / NVRHI / sokol があるが、Zig・Vulkan 専用・グラフ駆動・Pascal 凍結ドライバ対応という要件に合わせるなら自作が素直。
- **RHI の責務は「Vulkan を安全に・低オーバーヘッドで呼ぶこと」**。状態追跡・バリア・エイリアシングはグラフ側。

### 2.2 オブジェクトモデル
| 種類 | 内容 |
|---|---|
| ハンドル | **32bit(index + generation)**。プール(スラブ)で管理。ポインタを外に出さない |
| Buffer | usage フラグ、サブアロケート可、デバイスアドレス取得 |
| Texture / TextureView | 2D/3D/キューブ/配列、ミップ、フォーマット、サブリソース範囲 |
| Sampler | 事前定義セット(数十個)をグローバルテーブルに |
| Pipeline | Graphics / Compute / (T2) RayTracing。記述子のハッシュでキャッシュ |
| AccelStruct | BLAS/TLAS(T2 のみ。T0/T1 は自前 BVH バッファ) |
| CommandBuffer | スレッド別プールから確保。**フレームごとにプールごとリセット** |
| Queue | graphics / compute(非同期)/ transfer。T0 では非同期コンピュートを既定で無効 |
| Semaphore | **タイムライン**(内部同期)+ スワップチェーン用バイナリ(acquire/present は従来の形式が必要) |
| Swapchain | present モード、HDR 対応は後回し |

- 全リソースに**デバッグ名**。作成時に `Desc` を渡し、ハッシュで重複を排除できるもの(Sampler/Pipeline/Layout)はキャッシュ。
- **延期破棄**: 破棄要求は「タイムライン値付きの墓場リスト」に積み、GPU がその値を通過してから実際に解放(フレーム数でなく値で管理)。

### 2.3 バインディングモデル(bindless 前提・2 バックエンド)
- **グローバルテーブル**: テクスチャ、ストレージバッファ、ストレージイメージ、サンプラー、(T2)アクセラレーション構造。インデックスで参照。
- **per-draw/dispatch データ**: **push constants + バッファデバイスアドレス**(ポインタをシェーダに渡す)。ディスクリプタセットの切り替えを排除。
- **インデックス割り当て**: スロットは自前のフリーリスト(世代付き)。破棄は上記の延期破棄と連動。
- **バックエンドを差し替え可能にする**:
  - **BindingBackend::DescriptorSets(基準)**: `descriptor_indexing`(Vulkan 1.2)の update-after-bind + 部分バインド。**Pascal でも使える基準線**。
  - **BindingBackend::DescriptorHeap(任意)**: `VK_EXT_descriptor_heap`(2026-01 に導入、2026 年末に KHR 化を目指す)。NVIDIA は 595〜610 以降、Mesa(RADV/ANV)は 26.1〜26.2。**Pascal の凍結ドライバには来ない見込み(要確認)**。計測して利得があればティア T1/T2 で使う。
- シェーダ側は `Resource<T>` のようなラッパで**どちらのバックエンドでも同じコード**。

### 2.4 メモリ
- **大きなブロックを確保してサブアロケート**(TLSF 系)。専用確保は巨大リソース/RT 用。
- **v0 は VMA(C)で素早く動かし、RHI インターフェースの裏に隠す**。レンダーグラフのエイリアシングが必要とする「同一メモリへの複数リソース配置」を自前アロケータ側で提供できるようになった時点で置き換える。
- **メモリ予算**: `VK_EXT_memory_budget` を監視、VRAM 逼迫時はストリーミングの解像度/ミップを下げる(3〜4GB 級 GPU を想定)。
- **Resizable BAR** が使える場合は device-local を CPU から直接書く経路を用意。無い場合はステージング。
- アップロード: **リングバッファ + 転送キュー**、完了はタイムライン値で追跡。大きなアセットはチャンクに分割。

### 2.5 パイプライン管理(ヒッチ防止が最優先)
- **フレーム中に同期的なパイプライン生成を行わない**(120fps では 1 回で目立つ)。
- 方針: (1) **事前コンパイル**(ビルド/ロード時に必要な順列を列挙)、(2) 未コンパイルのものは**ジョブで非同期生成し、できるまで該当描画をスキップ/代替**、(3) **`VkPipelineCache` をディスクに永続化**(ドライバ UUID・バージョンで無効化)。
- 動的状態を最大限使う(動的レンダリング、拡張動的状態は Vulkan 1.3 に含まれる)ことで**パイプライン数を減らす**。
- グラフィックスパイプラインライブラリ / シェーダオブジェクト: **採用は計測次第(今回の調査では導入状況を確認できていない)**。Pascal での可否も要確認。
- ビルド時に**シェーダ順列の総数を数え、上限を超えたら失敗**させる。

### 2.6 コマンド記録と提出
- **スレッド別コマンドプール**(フレーム × スレッド)。セカンダリコマンドバッファは使わない(プライマリを並列に記録して順に提出)。
- レンダーグラフがパス群を**ジョブとして並列記録**し、**キューごとに 1〜数回の submit**にまとめる。
- 動的レンダリング(`vkCmdBeginRendering`)のみ。`VkRenderPass`/サブパスは使わない(デスクトップでは利得が薄い)。

### 2.7 機能検出とティア
- `Caps` 構造体に機能・制限を一括格納(メッシュシェーダ、ray query、64bit アトミック、descriptor_heap、非同期コンピュート可否、サブグループ幅 など)。
- 起動時に**ティア(T0/T1/T2)と使用バックエンドを決定**し、ログに出力。以降はコンパイル時/特殊化定数で分岐(GPU 内の動的分岐に頼らない)。
- Pascal は **Vulkan 1.3 相当の機能セットだけ**を使う(動作保証の範囲を固定)。

### 2.8 デバッグ・診断
- **自前の検証層**: ハンドルの寿命/二重解放、usage フラグ不一致、未バインドスロットなど、Vulkan Validation が拾いにくい**エンジンレベルの誤用**を Debug で検出。
- Vulkan Validation(GPU-assisted、**同期検証**)を CI で常時有効。
- デバッグマーカー(RenderDoc/PIX)、タイムスタンプクエリ(パス別)、パイプライン統計。
- デバイスロスト時の診断情報(最後のパス名・ベンダー固有のチェックポイント機能は**要確認**)。

### 2.9 Zig 実装の要点
- Vulkan バインディングは **vulkan-zig(`vk.xml` から生成)**を基本に検討。ローダーは `volk` 相当のデバイス別ディスパッチテーブル(関数ポインタ直呼び)にする。
- 記述子は `extern struct`、ビットフラグは `bitpack struct`。**comptime で `Desc` から Vulkan 構造体を生成**。
- 重要: `std` に依存しない(DESIGN.md §1.3)。

---

## 3. レンダーグラフ

参考: Frostbite の FrameGraph(GDC 2017)、**Themaister の Granite のレンダーグラフ**(自動レイアウト遷移、非同期コンピュートの自動利用、「できるだけ早く signal・できるだけ遅く wait」、同一キュー内は `VkEvent`・キュー間は `VkSemaphore`、レンダーターゲットのエイリアシング、履歴リソース)、Unreal の RDG。

### 3.1 要件
| 機能 | 内容 |
|---|---|
| 宣言的パス | パスは読み書きするリソースとアクセス種別を宣言。順序は依存から決まる |
| 自動バリア | sync2 のバリアを**パス境界でまとめて**生成。read-read は統合、不要なバリアは出さない |
| レイアウト遷移 | アクセス種別から自動決定 |
| カリング | 出力に寄与しないパスを実行しない |
| 一時リソース | 寿命区間から**メモリエイリアシング**(同じメモリを時間差で共有) |
| 履歴リソース | 前フレームの出力を読む(TAA を使う場合・キャッシュ・ping-pong) |
| 非同期コンピュート | キュー割り当てと、キュー間同期(タイムライン)を自動化 |
| 並列記録 | 各パスの `execute` をジョブで並列実行 |
| 可視化・検証 | DOT/JSON 出力、パス別 GPU 時間、同期検証、「偏執モード」 |

### 3.2 3 フェーズ
```
build   : 各パスの setup を呼び、リソース仮想ハンドルとアクセスを宣言(単一スレッド、軽量)
compile : カリング → スケジュール(トポロジカル順 + キュー割当)→ 寿命区間 → エイリアシング
          → リソース状態の追跡 → バリア/同期ポイント配置          ← 結果をキャッシュ
execute : バリアを挟みながらパスを並列記録 → キューごとに submit
```
- **コンパイル結果のキャッシュ**: グラフ構造(パス ID・リソース記述・アクセス)の**ハッシュが同じなら再利用**。通常フレームはほぼヒットする(120fps では CPU 時間の削減が重要)。リサイズ/設定変更でのみ再構築。
- 目標(仮置き): キャッシュヒット時のコンパイルコスト ≪ 0.1 ms、未ヒット時でも 0.5 ms 以下。

### 3.3 オーサリング API(擬似コード)
```zig
// 擬似コード。型安全にするため comptime でパスの入出力構造体を検査する
const GBufferPass = struct {
    pub const Inputs  = struct { visibility: rg.Read(.sampled_image), scene: rg.Read(.storage_buffer) };
    pub const Outputs = struct { gbuf: rg.Write(.storage_image) };

    pub fn setup(b: *rg.Builder, in: *Inputs, out: *Outputs) void {
        in.visibility = b.read(vis_buffer, .compute_sampled);
        out.gbuf      = b.create(.{ .format = .rgba16f, .extent = b.screen() }, .compute_storage_write);
    }
    pub fn execute(ctx: *rg.Ctx, in: Inputs, out: Outputs) void {
        ctx.dispatch(material_pipeline, groups, .{ .visibility = in.visibility, .gbuf = out.gbuf });
    }
};
```
- **ティアごとのパス構成はグラフ構築時に決める**(例: T0 は別のジオメトリパスを追加)。GPU 内の動的分岐に頼らない。
- `import`(スワップチェーン、永続リソース)と `history` を明示的に区別。

### 3.4 バリアと同期の設計
- **グラフ内部で「リソースごとの状態」を追跡**(最後のアクセス・レイアウト・キュー)。RHI は状態を持たない。
- **バリアはパス境界でバッチ化**(sync2 の `vkCmdPipelineBarrier2` を 1 回にまとめる)。
- **分割バリア(イベント)**は「生産パスと消費パスの間が遠い」場合のみ。**既定はオフ、計測で効果があれば有効化**(複雑さに対して効果が不明なため)。
- **キュー間同期はタイムラインセマフォ**。キュー所有権の移譲は、(a) 非同期用リソースを `CONCURRENT` 共有にする、(b) 明示移譲、のどちらが速いかを**ベンダー別に計測して決める**(未検証)。
- **代替案の評価**: 2026 年の研究(Blade)に「リソースごとの追跡をせず、パス境界のグローバルバリアで済ませる」比較がある。**過同期になる代わりに単純**。本設計の主系は精密追跡だが、**偏執モードやフォールバックとしてグローバルバリア版を持つ**価値はある。
- スワップチェーンの acquire/present は**バイナリセマフォ**(タイムラインが直接使えない)を専用ロジックで扱う。

### 3.5 一時リソースのエイリアシング
- 各一時リソースの**生存区間 [first_use, last_use]** を計算。
- **メモリヒープに区間彩色**(サイズ降順 + first-fit でオフセット割当)。互換条件: メモリタイプ・アライメント・使用フラグ。
- **エイリアス境界にバリア**を入れ、イメージは**初期レイアウト UNDEFINED / クリア**から開始(旧内容を破棄する前提)。
- 永続的に必要なもの(キャッシュ、履歴)は対象外。
- 計測: エイリアシングで **VRAM 使用量が何 % 減ったか**をメトリクスとして出す(3〜4GB 級 GPU での縮退に効く)。

### 3.6 非同期コンピュート
- 既定のキュー割り当て: コンピュート専用パスのうち、**グラフィックス作業と並行できるもの**(BVH 更新、キャッシュ更新、ボリュメトリクスなど)を候補にする。
- **T0(Pascal)は非同期を既定で無効**(利得が小さい/不安定になりうる。計測で決定)。
- クロスキュー同期ポイントは最小化。重なりが得られない(依存が密)場合は同一キューに戻す。

### 3.7 GPU-driven との接続
- **間接引数バッファ・カウントバッファ**をリソースとして扱い、アクセス種別 `indirect_argument` をバリアに反映。
- GPU 上でパスの実行数が決まる場合(カリング後の描画)は、**CPU は最大数だけ記録し GPU が実数を決める**(`DrawIndirectCount`)。

### 3.7.1 予算コントローラとの連携
- 各パスに**ミリ秒予算**を紐づけ、実測(タイムスタンプ)と比較。コントローラが**品質パラメータ(レイ数、更新 Hz、プローブ密度…)**を調整(RENDERING.md §1-5)。
- パラメータはパスの入力定数として渡す(グラフ構造は変えない → キャッシュが効き続ける)。

### 3.8 デバッグ・検証(AI 向け)
1. **グラフのエクスポート**: DOT/JSON(パス、リソース、依存、バリア、エイリアス)。AI が構造を機械的に読める。
2. **偏執モード**: 全パス間に全バリア(全フラッシュ)を入れて描画し、通常描画と**画像差分**を取る。バリア不足のバグを機械的に発見できる。
3. **同期検証(Vulkan Sync Validation)を CI で必須**。
4. **ミニチュア RHI(CPU 上のモック)**でグラフのコンパイル結果をシミュレートし、**ハザード(RAW/WAR/WAW)が出ないか**を単体テストで検査(GPU 不要)。
5. パス別 GPU タイムスタンプを履歴保存(性能バイセクト)。

---

## 4. シェーダシステム

- **言語は Slang**(Khronos の管理下、SPIR-V を出力、HLSL 互換入力も可。SPIR-V バックエンドは 1.3 以降で安定との記載)。ジェネリクス/モジュールで順列を整理。
- **ティア切替・追跡バックエンド切替**(RENDERING.md §2)は Slang のジェネリクス/特殊化で実現。**実用性は M1 で検証**(今回の調査では詳細未確認)。
- **CPU/GPU 構造体の単一ソース**: Zig の `extern struct` から **comptime で Slang の構造体宣言を生成**(ビルド時ステップ)。逆方向(Slang からリフレクションで Zig を生成)も検討するが、Zig 側を正にする方が型安全。
- **オフラインコンパイル**(クッカーと同じビルドに統合)→ SPIR-V + リフレクション情報。
  - Pascal のため**使用する SPIR-V バージョン/拡張を固定**(`spirv-val` で CI 検証)。
- **順列管理**: 特殊化定数 + 明示的なバリアント数の上限。上限超過はビルド失敗。
- **ホットリロード**: ファイル監視 → 再コンパイル → 非同期パイプライン再生成 → 次フレームで差し替え。
- **シェーダキャッシュ**: ソース + 設定のハッシュ。差分ビルド。
- **デバッグ**: NaN/Inf 検出パス(Debug)、printf デバッグ(`debugPrintf`)、RenderDoc 用のデバッグ情報。

---

## 5. GPU リソース管理

| 領域 | 方針 |
|---|---|
| ジオメトリ | **巨大な頂点/インデックスバッファ**にサブアロケート。クラスタ(メッシュレット)単位のメタデータバッファ |
| テクスチャ | BCn(クッカー出力)、ミップ単位ストリーミング、優先度付き、bindless テーブルに登録 |
| マテリアル | **GPU 上の構造体バッファ(SoA)**。インデックスで参照。画素あたり上限(RENDERING.md §6.1)をクッカーで検査 |
| インスタンス/トランスフォーム | 永続 GPU シーンバッファ + **変更範囲のみアップロード** |
| ライト | クラスタ/タイル用バッファ |
| 一時リソース | レンダーグラフのエイリアス領域 |
| 履歴/キャッシュ | 永続(プローブ、サーフェスキャッシュ、シャドウページ) |
| 破棄 | 延期破棄(タイムライン値) |
| 予算 | VRAM 予算監視、逼迫時にストリーミング品質を下げる |

---

## 6. レンダワールド(シミュレーションと描画の分離)

- **シミュレーション用 ECS ワールド**と**描画用レンダワールド**を分離。シムは描画の都合を知らない。
- **抽出(extract)**: シムの変更を**レンダ用 SoA 配列にコピー**(アリーナ上の POD、2〜3 面のバッファ)。変更検出ビット(ダーティ)を使い、**変わったものだけ**を GPU シーンバッファへ転送。
- 描画が使うのはレンダワールドのみ。これで**シム(60Hz or 120Hz)と描画(120fps)を独立**に回せる(補間付き)。
- レンダ抽出は 1 ms 未満を目標(DESIGN.md §3.4)。

---

## 7. アセットシステム(エンジン側の要点)

- **GUID 付きハンドル**でアセットを参照。依存グラフを持つ(メッシュ → マテリアル → テクスチャ)。
- **クッカー**: 入力のコンテンツハッシュで増分ビルド。出力は **mmap 可能なバイナリ**(パース不要)。
- **ロード**: IO スレッド(非同期 I/O)→ ジョブで展開 → 転送キューでアップロード → 完了通知。**ワーカースレッドをブロックしない**。
- **ホットリロード**: 差し替え時は延期破棄と連動。参照側はハンドル経由なので安全。
- アセットのクッカー検査: マテリアルの画素コスト上限、テクスチャ/メッシュのバジェット、LOD の欠落など。

---

## 8. エンジン周辺

### 8.1 AI が保守するための操作面(重要)
- **ヘッドレス実行**(ウィンドウ無しで描画してスクリーンショットを出力)と**オフスクリーンのみの GPU テスト**。
- **デバッグサーバ**(ローカル、JSON-RPC 等): フレームのステップ実行、スクリーンショット取得、パラメータ変更、メトリクス取得、グラフ/キャッシュのダンプ、プロファイル取得。AI がエンジンを外から操作できる。
- **決定論リプレイ**: 入力ログ + シード + 固定タイムステップ。差異をフレーム単位でハッシュ比較。
- **メトリクスの機械可読出力**(パス別 ms、VRAM、バリア数、エイリアシング率、ヒープ確保数、キャッシュ占有率)。CI が閾値で判定。

### 8.2 その他
| 領域 | 方針 |
|---|---|
| ログ/アサート | 構造化ログ。Release でも GPU 関連のアサートは残す(デバイスロスト時のダンプ用) |
| クラッシュ/デバイスロスト | 状態ダンプ(最後のパス・グラフ・メトリクス)を出力。可能なら復帰 |
| リフレクション/シリアライズ | Zig の comptime で自動生成(エディタ/セーブ/ネットワークに共通利用) |
| 入力 | Raw Input、固定レートで集約、記録可能 |
| オーディオ | v0 は miniaudio。ミキサーは後で自前 |
| 物理 | Jolt(C ラッパ)。ECS との同期は固定タイムステップ |
| エディタ | 後回し。まず ImGui インスペクタ + デバッグサーバ。本格的なエディタ(シェーダグラフ、FX、HIG 準拠の UI)は M9 以降で、設計は [AUTHORING.md](AUTHORING.md)。**今のうちに仕込むこと(ImGui の早期統合、デザイントークン、コマンド/トランザクション経由の編集とプロパティ・メタデータ、複数スワップチェーン、永続/履歴リソース、ランタイムのシェーダコンパイル)は AUTHORING.md §6** |
| 設定 | 実行時設定は構造体 + 永続化。品質パラメータは予算コントローラが管理 |

---

## 9. テスト戦略(層別)

| 層 | テスト |
|---|---|
| core(メモリ/ジョブ/ECS) | 単体 + ベンチ(ヒープ確保数、スケーリング) |
| RHI | ヘッドレス Vulkan。**ソフトウェア実装(lavapipe など)での CI は候補**(Windows での可否は未確認)+ 実機 CI |
| レンダーグラフ | **CPU モック RHI でハザード検査**(GPU 不要)、アーカイブ化したグラフの回帰テスト |
| シェーダ | コンパイル検査(`spirv-val`)、順列数の上限、リファレンスとの数値比較 |
| 描画 | ゴールデン画像(ティア別)、偏執モードとの差分、リファレンスパストレーサとの誤差(RENDERING.md §7) |
| 性能 | パス別 ms の予算超過で失敗、p99 フレーム時間 |
| 実機 | **GTX 1060 級(必須)/ GTX 16 / RTX 4070 級 / Radeon / Arc** |

---

## 10. マイルストーン(DESIGN.md §8 に挿入)

| M | 内容 | 完了条件 |
|---|---|---|
| M1a | RHI コア: デバイス/キュー/コマンド/タイムライン/スワップチェーン/ハンドル/延期破棄/デバッグ名 | 三角形が出る、validation 0、ヘッドレス描画が動く |
| M1b | メモリ(VMA 経由)・アップロードリング・bindless(DescriptorSets)・push constants/BDA | テクスチャ付きメッシュ 1 万個を bindless で描画 |
| M1c | パイプライン管理(非同期生成・ディスクキャッシュ・順列上限)+ Slang 統合 + 構造体の自動生成 | シェーダのホットリロード、フレーム中の同期生成が 0 |
| M2a | **レンダーグラフ v0**: 宣言・コンパイル・自動バリア・レイアウト遷移・カリング | 10 パスで手書きバリアなし、同期検証 0 |
| M2b | **エイリアシング + 履歴リソース + コンパイルキャッシュ + 偏執モード** | VRAM 削減率のメトリクス、偏執差分が 0 |
| M2c | **非同期コンピュート + タイムライン同期**(T1/T2 で、T0 は無効) | 重なりが計測でき、悪化しない |
| M2d | CPU モック RHI でのハザード検査テスト | グラフ回帰テストが CI で動く |
| M3 以降 | RENDERING.md の M3a〜 に接続(クラスタ描画など) | |
| M8 | DescriptorHeap バックエンドの評価・導入 | 計測で利得があるティアのみ |
| M9 | デバッグサーバ・ImGui インスペクタ・簡易エディタ | AI が外部から操作・検証できる |

DESIGN.md の M0(基盤)→ M1a〜c → M2a〜d → M2(ジョブ+ECS)…の並びになる。ジョブシステムと ECS は RHI/グラフと独立に進められる。

---

## 11. リスク

| リスク | 対策 |
|---|---|
| RHI + グラフの実装量が大きい | 段階的(M1a→M2d)。VMA を暫定採用。偏執モード/モックで安全網を先に作る |
| バリア/同期のバグ(特にエイリアシング・非同期) | 同期検証の常時有効化、偏執モード差分、モックのハザード検査 |
| Pascal の挙動差(凍結ドライバ) | T0 を Vulkan 1.3 相当に固定し実機 CI、回避策は T0 に閉じ込める |
| ディスクリプタヒープ導入の不確実性 | 基準を DescriptorSets にし、ヒープは計測後の任意最適化 |
| パイプラインのヒッチ | 事前コンパイル + 非同期生成 + ディスクキャッシュ。フレーム中の同期生成を CI で検出 |
| Slang の運用(ジェネリクスで追跡バックエンド切替) | M1c で小規模に検証してから全面採用 |
| AI の Zig/Vulkan 知識の古さ | ドキュメント・std ソース・Vulkan 仕様/サンプルの要約をリポジトリに同梱 |

## 12. 未確認事項
- `VK_EXT_shader_object` / グラフィックスパイプラインライブラリの導入状況と Pascal での可否。
- Pascal 凍結ドライバでの `descriptor_indexing` / sync2 / 動的レンダリング / 64bit アトミックの実挙動(M1.5 で実機確認)。
- 非同期コンピュートの利得(ベンダー別、特に Pascal/Turing)と所有権移譲の方式。
- Slang のジェネリクス/モジュールを Zig ビルドに統合する実運用。
- lavapipe 等のソフトウェア Vulkan による CI の Windows での実用性。
- デバイスロスト診断のベンダー固有機能(チェックポイント等)の対応状況。

## 出典
- Themaister「Render graphs and Vulkan — a deep dive」: https://themaister.net/blog/2017/08/15/render-graphs-and-vulkan-a-deep-dive/
- Granite(レンダーグラフ実装): https://github.com/themaister/granite
- Blender の Vulkan バリア管理: https://developer.blender.org/docs/features/gpu/vulkan/barrier_management/
- Godot の Rendering Acyclic Graph: https://godotengine.org/article/rendering-acyclic-graph/
- Blade(グローバルパスバリア比較、2026): https://huggingface.co/papers/2607.26506.md
- VK_EXT_descriptor_heap(提案): https://docs.vulkan.org/features/latest/features/proposals/VK_EXT_descriptor_heap.html
- NVIDIA の descriptor heap 対応: https://developer.nvidia.com/blog/streamlining-resource-binding-with-end-to-end-support-for-vulkan-descriptor-heaps/
- Vulkan 1.4.340(descriptor heap 導入): https://phoronix.com/news/vulkan-1.4.340-descriptor-heap
- RADV の descriptor heap: https://phoronix.com/news/RADV-Descriptor-Heap-Default
- Synchronization 2 と timeline semaphore(Vulkan チュートリアル): https://docs.vulkan.org/tutorial/latest/Synchronization/introduction.html
- Vulkan 同期検証: https://www.khronos.org/developers/linkto/ensure-correct-vulkan-synchronization-by-using-synchronization-validation
- NVRHI の解説: https://developer.nvidia.com/blog/writing-portable-rendering-code-with-nvrhi
- NVRHI プログラミングガイド: https://github.com/NVIDIAGameWorks/nvrhi/blob/main/doc/ProgrammingGuide.md
- 低レベルグラフィックスライブラリ比較(The Forge / Diligent / sokol): https://dev.to/funatsufumiya/comparison-of-c-low-level-graphics-cross-platform-frameworks-and-libraries-58e5
- Slang と Vulkan: https://docs.vulkan.org/guide/latest/slang.html
