# C5: レンダーグラフの非同期コンピュートとキュー間同期(M2c)

担当: Claude のサブエージェント(Opus 5.5、effort medium)。**専用の git worktree** で作業する。Codex が同時に T14(メッシュレット、GPU カリング、ビジビリティバッファ)で `src/app/`・`src/renderer/`・`src/asset/`・`shaders/`・`tests/golden/`・`build.zig`・`src/rhi/commands.zig` を変更しているので、**それらには触らない**(`src/renderer/graph10.zig` だけは変更してよい)。

まず `AGENTS.md`(Zig 0.16 の注意点、**検証はヘッドレス**)、`docs/ENGINE.md` §3.6(非同期コンピュート)・§10・未確認事項、`docs/RENDERING.md` §0・§2(ティアと T0 の扱い)、`tasks/claude/C4-report.md`(エイリアシングと履歴リソース)を読むこと。現状は `src/rendergraph/root.zig`(単一キューで記録)、`src/rhi/device.zig`(graphics / compute 専用 / transfer 専用のキューを作成済み)、`src/rhi/context.zig`、`src/rhi/upload.zig`(転送キューの所有権移譲の実装例)。

## やること

1. **パスのキュー指定**: パス宣言で「非同期コンピュートで走らせてよい」を指定できるようにする(既定は graphics)。ティア(`Caps`)が非同期コンピュートを持たない、または無効設定のときは graphics に落とす。**T0 では既定で無効**(設計どおり)。
2. **スケジュール**: 依存関係から、非同期パスを graphics と並べて走らせる区間を決める。キュー間の依存は**タイムラインセマフォ**で張る(「できるだけ早く signal、できるだけ遅く wait」)。1 フレームのサブミット回数を抑える(キューごとに数回まで)。
3. **キュー間のリソース**: 
   - バッファと画像の**キューファミリ所有権の移譲**(release / acquire の対)を自動で入れる。`VK_SHARING_MODE_CONCURRENT` で済ませる選択肢と比べ、どちらにしたかと理由を報告に書く。
   - エイリアシング(C4)と組み合わせたとき、別キューで同時に生きるリソースが同じメモリに置かれないこと(寿命の判定をキューをまたいで正しくする)。
   - 履歴リソースのキューまたぎ(前フレームを compute で読む場合)。
4. **CPU モック RHI のハザード検査の拡張**: キューごとの実行順、セマフォの signal / wait、所有権移譲を模擬し、わざとセマフォや移譲を外すと検出できること。
5. **計測**: `graph10`(このタスクで変更してよい)に非同期で走らせて意味のあるコンピュートパスを用意し、非同期あり / なしの GPU 時間(フレーム全体と各パス)を比べる。重なりが起きていることをタイムスタンプで示す(キューごとのタイムスタンプの区間)。**悪化しないこと**が完了条件。RTX 2080 での結果を報告する。同じ GPU で Codex も GPU テストを回すので、時間は複数回測って中央値を取り、他のプロセスの影響が疑われる外れ値は測り直す。
6. **切り替え**: 非同期コンピュートの有効・無効(偏執モードとの組み合わせで、描画結果が一致することの確認に使う)。

## やらないこと

- `src/app/`・`src/renderer/`(`graph10.zig` を除く)・`src/asset/`・`shaders/` のうち graph10 用以外・`tests/golden/`・`src/rhi/commands.zig`・`docs/` の変更
- ウィンドウを開く実行

graph10 用のシェーダを足す必要があれば `shaders/graph10*.slang` とマニフェストの graph10 の行だけ変更してよい(T14 と衝突しないよう最小限に)。

## 進め方と納品

- 作業はこの worktree のブランチで行い、区切りごとにコミットしてよい(プッシュはしない)。**コミットメッセージに `Co-Authored-By` 行は付けない。**
- 完了時に `zig build`、`zig build test`、`zig build smoke`、`zig build smoke-gpu`、`zig build gpu-test`、`zig fmt --check src build.zig` を通す(GPU のステップはヘッドレスのものだけ)。検証層(同期検証を含む)の error・warning 0。
- 報告を `tasks/claude/C5-report.md`(日本語)に保存してコミットする。報告には、変更ファイル一覧、テスト結果、パスのキュー指定の API、スケジュールと同期の張り方、所有権移譲の方式と理由、graph10 での非同期あり / なしの時間と重なりの証拠、設計から外れた判断、レンダラ側(T14 以降)で非同期コンピュートを使うときの申し送りを書く。
