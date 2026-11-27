# Gemini web への依頼文

Gemini web(gemini.google.com)はローカルでビルド・実行できないが、Web 検索と GitHub への PR 作成はできる。そこで **設計文書に残っている「未確認事項」の調査** を任せる。成果物は `docs/research/` の新しい Markdown 1 本で、1 依頼 = 1 PR。Codex(実装担当)が触る `src/`・`build.zig` とはファイルが重ならないので、並行して進めてよい。

## 使い方

1. Gemini web で GitHub の `bata-san/Kestrel` を読めるようにする(リポジトリを接続・インポート)。
2. 下の「共通の前置き」と、やらせたい依頼(G1〜G4 のどれか 1 つ)を **続けて 1 つのメッセージに貼る**。
3. PR ができたら、Claude に「Gemini の PR #番号 をレビューして」と頼む。マージ判断は Claude のレビュー後に人間が行う。

優先順: **G3 → G1 → G2 → G4**(G3 は Codex の実装ミスを直接減らすので最優先)。

---

## 共通の前置き(毎回、依頼の前に貼る)

```text
あなたは Kestrel(Zig 0.16.0 製の 3D ゲームエンジン、設計段階)の調査担当です。
リポジトリ: https://github.com/bata-san/Kestrel (main ブランチ)

最初に次を読んでください: AGENTS.md、docs/OVERVIEW.md。依頼に関係する設計文書(docs/*.md)の該当節も読んでください。

ルール:
- 成果物は、依頼で指定された docs/research/ 配下の Markdown ファイル 1 本だけです。他のファイル(docs/*.md の設計文書、src/、build.zig、AGENTS.md など)は一切変更しないでください。
- 日本語で書いてください。固有名詞・API 名・ライセンス名は原文のまま。
- 事実にはすべて出典を付けてください(URL と確認日 2026-11-xx)。一次情報(公式ドキュメント、リポジトリの LICENSE ファイル、リリースノート、仕様、gpuinfo.org などのデータベース)を優先し、ブログや掲示板は補助として「二次情報」と明記してください。
- 確認できなかったことは推測で埋めず、「未確認」と書き、何を見れば確かめられるかを書いてください。記憶に頼った記述は禁止です。
- 文書の先頭に「結論(設計への影響)」を 3〜7 行で書き、どの設計文書のどの節の判断に影響するかを示してください。設計文書自体の修正は提案に留め、ファイルは変更しないでください。
- 作業ブランチは依頼で指定された名前で main から切り、main 向けの PR を 1 つ作ってください。PR の本文には、調べた範囲・確認できなかった点・設計文書への修正提案を箇条書きで書いてください。
```

---

## G3: Zig 0.16.0 の API 変更メモ(実装担当向け)【最優先】

```text
依頼 G3: Zig 0.16.0 の API 変更メモを作ってください。
- ファイル: docs/research/zig-0.16-api-notes.md
- ブランチ: gemini/zig-016-api-notes

目的: 実装担当の AI(Codex)は古い Zig(0.11〜0.14)の API を書きがちです。Kestrel で実際に使う範囲について、0.16.0 での正しい書き方を、古い書き方との対比で示す早見表を作ってください。

対象(この順で):
1. build.zig: b.addExecutable / b.addModule / b.createModule / root_module / addImport / addTest / standardTargetOptions(既定ターゲットと CPU モデルの指定方法)/ addRunArtifact / b.step / addTranslateC(@cImport の代替)
2. std.mem.Allocator の vtable(alloc / resize / remap / free のシグネチャ、Alignment 型)と自作アロケータの書き方
3. std.ArrayList / ArrayListUnmanaged、std.HashMap 系の初期化と append の現行 API
4. std.Io の概要と、std.fs / std.posix / std.os.windows / std.Thread で改名・削除されたもの(Kestrel は I/O とスレッドを自前の platform 層で持つので、「使ってはいけないもの」の一覧として)
5. 言語の変更: @Type の置き換え(@Int / @Struct など)、packed struct の制約、@Vector の実行時インデックス禁止、その他 0.15→0.16 の主要な破壊的変更
6. Windows 向け: extern "kernel32" 関数宣言の書き方、callconv(.winapi) などの呼び出し規約の書き方、WinMain / wWinMain なしでのエントリポイント

各項目に、0.16.0 のリリースノートまたは std ソース(https://github.com/ziglang/zig のタグ 0.16.0)の該当箇所へのリンクを付けてください。std ソースでシグネチャを確認できたものは「std ソースで確認」と明記してください。
```

## G1: 参考実装・取り込み候補ライブラリのライセンス調査

```text
依頼 G1: 取り込み候補と参考実装のライセンスを調べてください。
- ファイル: docs/research/licenses.md
- ブランチ: gemini/license-survey

関係する設計: docs/DESIGN.md §1.3(C ライブラリの取り込み)、docs/RENDERING.md と docs/AUTHORING.md の「未確認事項」、README の「注意」。

対象:
- 取り込み候補: Tracy、Vulkan Memory Allocator (VMA)、volk、SPIRV-Reflect、Slang、stb、miniaudio、Jolt Physics、Dear ImGui、vulkan-zig
- 参考実装(アルゴリズムを参考に自前実装する予定): NVIDIA SHaRC、NVIDIA RTXGI、NVIDIA Flow(公開状況も)、AMD FidelityFX(FSR)、Intel XeSS SDK、NVIDIA Streamline(DLSS)
- UI 用のフォントとアイコン: Inter、Noto Sans JP / Noto Sans CJK、IBM Plex、Lucide、Phosphor Icons、Material Symbols。あわせて SF Pro / SF Symbols を非 Apple 環境で使えない根拠(利用許諾の該当箇所)

表の列: 名前 / 公式リポジトリまたは配布元 URL / ライセンス名(SPDX 表記)/ 確認したファイル(LICENSE のパスやコミット)/ ソース同梱の可否 / 再配布時の義務(著作権表示、NOTICE、ソース開示など)/ 商用ゲームの出荷で問題になりうる点 / 備考。
SDK 系(DLSS / XeSS / FSR)は、ソースのライセンスとバイナリ再配布の条件が別になっていることが多いので分けて書いてください。
```

## G2: GPU 機能の対応状況(特に GTX 10 / Pascal)

```text
依頼 G2: 対象 GPU ごとの Vulkan 機能の対応状況を調べてください。
- ファイル: docs/research/gpu-features.md
- ブランチ: gemini/gpu-feature-survey

関係する設計: docs/RENDERING.md §0.1・§2・§10、docs/ENGINE.md §2.3・§2.7・§12、docs/DESIGN.md §10 の 8。

対象 GPU: GTX 1060(Pascal)、GTX 1660(Turing TU116)、RTX 2060、RTX 4070、RX 6600(RDNA2)、Arc A750。Windows の最新ドライバ(Pascal はサポート終了後の最終ブランチ)を前提にしてください。

対象機能: Vulkan のコアバージョン(1.3 / 1.4 対応の有無)、descriptor_indexing と各種上限(maxPerStageDescriptorUpdateAfterBind* など、bindless に効くもの)、synchronization2、dynamicRendering、timelineSemaphore、bufferDeviceAddress、shaderBufferInt64Atomics、shaderImageInt64Atomics(VK_EXT_shader_image_atomic_int64)、VK_EXT_mesh_shader、VK_KHR_ray_query、VK_EXT_descriptor_heap(必要なドライバ版も)、非同期コンピュート用の専用キューファミリーの有無。

主な情報源は https://vulkan.gpuinfo.org (各 GPU のレポートへのリンクを付ける)と各社のドライバリリースノート。Pascal のドライバサポート終了の時期と最終ブランチ番号も、NVIDIA の公式発表で確認してください。
表は「機能 × GPU」の形にし、セルは 対応 / 非対応 / 未確認 と、根拠レポートへのリンク。最後に、RENDERING.md のティア判定(T0/T1/T2)で前提が崩れる箇所があれば列挙してください。
```

## G4: Dear ImGui のアクセシビリティと UE Niagara Fluids の現状

```text
依頼 G4: UI と FX の前提を確認してください。
- ファイル: docs/research/imgui-niagara-status.md
- ブランチ: gemini/imgui-niagara-status

関係する設計: docs/AUTHORING.md §3.1・§3.5・§4.1・§8。

1. Dear ImGui の現行版(最新リリースと docking ブランチ)について: アクセシビリティ(スクリーンリーダー、AccessKit 等との連携の公式・非公式の取り組み)、双方向テキスト・複合文字(日本語の IME 入力を含む)、高 DPI、マルチビューポートの対応状況。古い README の記述ではなく、最新のリリースノート・Issue・Wiki で確認してください。
2. Unreal Engine の最新版の Niagara Fluids について: 対応している流体の種類(2D/3D の気体、液体、浅水など)、シミュレーション手法、実行時の性能に関する公式の目安、ベイク再生の仕組み。docs/AUTHORING.md の「UE 級以上」の定義を確定するための材料として、公式ドキュメントを中心にまとめてください。
```
