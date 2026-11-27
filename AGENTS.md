# AGENTS.md — Kestrel で作業する AI エージェント向けの規約

Codex・Gemini・Claude など、このリポジトリでコードや文書を書くエージェントはすべてこれに従う。
設計の正は `docs/`(読む順: OVERVIEW → DESIGN → ENGINE → RENDERING → AUTHORING)。設計と食い違う実装をしたくなったら、実装せずに報告すること。

## ツールチェーン

- **Zig 0.16.0 固定**。`zig version` が `0.16.0` 以外なら作業を止めて報告する。リポジトリ直下の `.zig-version` が正。
- Zig 0.16 は直近で大きな破壊的変更があった(`std.Io` の導入、`std.Thread.Pool` 削除、`std.fs` / `std.posix` / `std.os.windows` の改名・削除、`@Type` → `@Int` / `@Struct` 等、`@cImport` 非推奨 → `b.addTranslateC`)。**記憶にある API を信用せず、手元の std ソースで確かめる**。std の場所は `zig env` の `std_dir`。
- コンパイルエラー駆動で直す。推測で書いた API が通らなければ std ソースを grep する。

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

タスクごとに追加の完了条件がある場合は、そのタスクの指示に従う。通らない状態で「完了」と報告しない。通せなかったら、何が残っているかを具体的に書く。

## 作業の進め方

- 1 タスク = 1 つのまとまった変更。指示された範囲の外のファイル(特に `docs/`)は触らない。設計文書の誤りに気づいたら報告に書く。
- **コミット・プッシュ・ブランチ操作はしない**(オーケストレーター = Claude が差分をレビューしてからコミットする)。ただし Gemini web のように PR で納品するエージェントは、指示されたブランチ名で PR を作ってよい。
- 最後の報告には次を含める: 変更したファイル一覧、実行した検証コマンドとその結果、設計から外れた判断とその理由、未解決の点。

## ディレクトリ

```
build.zig / build.zig.zon / .zig-version
src/platform/   Win32 層(window, input, time, vmem, log 出力先)
src/core/       memory(arena, handle)、log、metrics など
src/app/        実行ファイル(メインループ)。将来 engine/game に分かれる
docs/           設計(人間と AI が読む。実装タスクでは編集しない)
tasks/          エージェントへの依頼文
```
