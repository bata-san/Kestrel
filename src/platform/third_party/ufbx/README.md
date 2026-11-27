# ufbx

`ufbx.c` / `ufbx.h` / `LICENSE` は ufbx のタグ付きリリース v0.23.1 の無改変コピー。FBX の読み込み
(`src/asset/fbx/`)に使う。単一ファイルの C99 ライブラリで、外部依存は無い。

| 項目 | 値 |
|---|---|
| 出典 | https://github.com/ufbx/ufbx(タグ `v0.23.1`、2026-11-27 取得) |
| コミット | `26a482ae66871d7de36eb722aa060bce95bce274`(タグオブジェクト `35a37776ee1163a74609f4ee75d162b7ada099ac`) |
| ファイル | `ufbx.c`(SHA-256 `4a956c26a708e40d82ecb0aeaee54da709d5ba7c144c9642174970059bda7e1d`)、`ufbx.h`(SHA-256 `f787be529af577efc04f3e3e735844a08556718dbb613d1211c2b313d72895dc`)、`LICENSE`(SHA-256 `0dd48ebadf52273c736256325c8f078c03c8bb4facee22a4122de0ad3f615391`) |
| ライセンス | `MIT OR Unlicense`(LICENSE の ALTERNATIVE A: MIT、Copyright (c) 2020 Samuli Raivio / ALTERNATIVE B: Public Domain)。Kestrel は MIT を選ぶ |
| 義務 | MIT: 著作権表示と許諾表示をソース・バイナリの配布物に含める |

## Kestrel 側の設定(ソースは無改変)

- `kestrel_ufbx_config.h`(Kestrel 作成): `UFBX_CONFIG_HEADER` で読ませる設定ヘッダ。
  `UFBX_NO_LIBC`(libc 非依存)、`UFBX_NO_STDIO`(ファイル I/O は Kestrel が行い `ufbx_load_memory` に渡す)、
  `UFBX_NO_EXTERNAL_MALLOC` と常に失敗する既定アロケータのマクロ(確保はすべて `ufbx_load_opts` の
  アロケータ経由で Kestrel のアリーナへ。v0.23.1 の `UFBX_NO_MALLOC` は C としてコンパイルできないため)、
  使わない機能(サブディビジョン、テッセレーション、ジオメトリキャッシュ、シーン評価、スキニング評価、
  アニメーションベイク、OBJ)の除外。
- `UFBX_NO_LIBC` で必要になる数学関数・文字列関数(`ufbx_sqrt` / `ufbx_strlen` など)は
  `src/asset/fbx/libc.zig` で Zig から export する。
- ビルドは `build.zig` の `addAssetCSources`: `ufbx.c` を静的ライブラリ `kestrel-asset-c` に入れ、
  `ufbx.h` は同じ設定で `addTranslateC` して `ufbx_c` モジュールとして `asset` に渡す。
