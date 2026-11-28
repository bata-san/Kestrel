# AGENTS.md — Kestrel で作業する AI エージェント向けの規約

Codex・Gemini・Claude など、このリポジトリでコードや文書を書くエージェントはすべてこれに従う。
設計の正は `docs/`(読む順: OVERVIEW → DESIGN → ENGINE → RENDERING → AUTHORING)。設計と食い違う実装をしたくなったら、実装せずに報告すること。

## ツールチェーン

- **Zig 0.18.0-dev を `.zig-version` の版に固定**。`zig version` がコミット識別子まで一致することを確認する。
- **API は固定版の std ソースで確かめる**。std の場所は `zig env` の `std_dir`。
- コンパイルエラー駆動で直す。推測で書いた API が通らなければ std ソースを grep する。
- Zig 本体の一次ソースは Codeberg(`https://codeberg.org/ziglang/zig`)。
- 0.18-dev で使う API:
  - 最適化モードの型は `std.lang.Optimize`。ビルド引数は `-Doptimize=debug|safe|fast|small`。
  - struct のリフレクションには `field_names`、`field_types`、`field_attrs` を使う。
  - C ヘッダは固定版に含まれる `b.addTranslateC` で変換する。実行ステップへの `--` 以降の引数は `addPassthruArgs()` で渡す。
  - `extern struct` / `extern fn` で使う enum と bitpack 型は、バッキング型を明示する(`enum(u32)`、`bitpack struct(u32)`)。整数との変換には `@backingInt` / `@fromBackingInt` を使う。
  - `@Type` は廃止。`@Int` / `@Struct` / `@Enum` などを使う。`@Vector` は実行時の添字で読めない(配列に変換してから読む)。
  - 同期プリミティブは `std.Thread` から消えた(`std.Io` 側の `Mutex` / `Condition` / `RwLock` / `Semaphore` / `Group` / `Event` / `futexWait` 等で、どれも `Io` を要求する)。Kestrel では使わず、`src/platform/` で自前に持つ。
  - 実行ファイルの `subsystem` は既定(コンソール)のままにする。ログと CI が標準出力を読むため。

## 書き方の規則(設計文書から抜粋)

- **層と依存方向**: `platform` → `core` → `rhi` → `rendergraph` → `renderer` → `engine` → `game` の順に下位。上位は下位だけを import できる。逆向き import は `build.zig` のモジュール構成でビルドエラーになるようにしてある(各層は自分より下位のモジュールしか `addImport` されない)。
- **`std` は データ構造・数学・フォーマット・テスト程度に限る**。スレッド・I/O・ファイル・時間・仮想メモリ・Windows API は `src/platform/` に自前で持つ(`std.Io` / `std.Thread` / `std.os.windows` の変動を局所化するため)。Win32 API は `extern "kernel32"` 等で自分で宣言する。
- **ホットパスは C ライクに書く**: `extern struct`、明示サイズの整数、`std` コンテナ不使用。最悪 C23 + clang へ移植できる形を保つ。
- **フレーム中のヒープ確保ゼロ**。確保はロード時・構造変更時だけ。メモリはアリーナ + ハンドル(32bit: index + generation)。
- ポインタを層の外へ出さない。外へ出す参照はハンドル。
- 外部 C ライブラリは `src/platform/third_party/` に隔離する。**ライセンスを確認するまで取り込まない**(取り込む場合は README にライセンス名と出典を書く)。
- コメントとログメッセージは英語、設計文書と報告は日本語。

## 検証(作業の終わりに必ず通す)

```
zig build            # 全ターゲットのビルド
zig build test       # 単体テスト
```

GPU を使う検証は**ヘッドレス**で行う(`zig build smoke`、`zig build gpu-test`、`zig build smoke-gpu`)。**ウィンドウを開く実行(`zig build run`、`zig build smoke-window`)は検証で走らせない**(開発者の画面にウィンドウが開くため)。ウィンドウでしか確かめられないことは、報告に「未検証」と書く。

タスクごとに追加の完了条件がある場合は、そのタスクの指示に従う。通らない状態で「完了」と報告しない。通せなかったら、何が残っているかを具体的に書く。

## 作業の進め方

- 1 タスク = 1 つのまとまった変更。指示された範囲の外のファイル(特に `docs/`)は触らない。設計文書の誤りに気づいたら報告に書く。
- **コミット・プッシュ・ブランチ操作はしない**(オーケストレーター = Claude が差分をレビューしてからコミットする)。ただし Gemini web のように PR で納品するエージェントは、指示されたブランチ名で PR を作ってよい。
- 最後の報告には次を含める: 変更したファイル一覧、実行した検証コマンドとその結果、設計から外れた判断とその理由、未解決の点。

## ディレクトリ

```
build.zig / build.zig.zon / .zig-version
src/platform/      Win32 層(window, input, time, vmem, file, thread, log 出力先)と third_party/(外部 C コード)
src/core/          memory(arena, handle)、log、metrics、jobs、math
src/asset/         glTF 2.0 の読み込み、画像デコード、CPU ミップ生成(platform と core だけに依存)
src/rhi/           Vulkan RHI(デバイス、メモリ、アップロード、bindless、パイプライン)
src/rendergraph/   レンダーグラフ(rhi だけに依存)
src/renderer/      描画(シーン、パス)
src/engine/        ECS、シーン、Transform 階層
src/app/           実行ファイル(メインループ)
shaders/           Slang シェーダ
tests/golden/      ゴールデン画像のハッシュ
tools/             開発用スクリプト(参照アセットの取得など)
assets/            参照アセットの説明(本体は assets/external/ に取得し、コミットしない)
docs/              設計(人間と AI が読む。実装タスクでは編集しない)
tasks/             エージェントへの依頼文
```
