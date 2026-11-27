# libc-shim

Kestrel が自前で書いた最小の C ランタイム面(ライセンス: Kestrel 本体と同じ)。
Kestrel は C ランタイムをリンクしないので、取り込んだ C ライブラリ(`../stb/`、`../mikktspace/`)が
`#include` する標準ヘッダをここで差し替える。

| ヘッダ | 中身 |
|---|---|
| `stdlib.h` | `malloc` / `realloc` / `free` を `kestrel_c_*` に向けるマクロ、`abs` |
| `string.h` | `memcpy` / `memmove` / `memset` の宣言(実体は Zig の compiler_rt) |
| `math.h` | `sqrtf` / `fabsf` / `isfinite`(clang 組み込み)、`acos`(`kestrel_c_acos`)、`cos`(compiler_rt) |
| `malloc.h` | clang の `mm_malloc.h` が Windows で読む。`_mm_malloc` を定義済みにして CRT 依存の補助関数を外す |
| `assert.h` | `assert` を空にする |
| `stdio.h` | 空 |
| `kestrel_c.h` | 上の関数の宣言。実装は `src/asset/c_alloc.zig` |

`stddef.h`・`stdint.h`・`limits.h`・`float.h`・`stdarg.h`・`emmintrin.h` はコンパイラ(clang)同梱のものを使う。

ビルドは `build.zig` の `addAssetCSources`: 2 つの C ファイルを静的ライブラリ `kestrel-asset-c` にして `asset` モジュールへリンクする。
静的ライブラリにしているのは、`asset` を import するだけで使わないモジュール(engine など)では
`kestrel_c_*`(Zig 側の export)が解析されず、オブジェクトを直接リンクすると未定義シンボルになるため。
アーカイブなら参照されたときだけ取り込まれる。

`../ufbx/` はこのシムを使わない。ufbx 自身の `UFBX_NO_LIBC` 設定で標準ヘッダを読まず、必要な関数
(`ufbx_sqrt` など)は `src/asset/fbx/libc.zig` が export する(`../ufbx/README.md`)。