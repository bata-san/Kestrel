# libc-shim

Kestrel が自前で書いた最小の C ランタイム面(ライセンス: Kestrel 本体と同じ)。
Kestrel は C ランタイムをリンクしないので、取り込んだ C ライブラリ(`../stb/`、`../mikktspace/`)が
`#include` する標準ヘッダをここで差し替える。

| ヘッダ | 中身 |
|---|---|
| `stdlib.h` | `malloc` / `realloc` / `free` を `kestrel_c_*` に向けるマクロ、`abs` |
| `string.h` | `memcpy` / `memmove` / `memset` の宣言(実体は Zig の compiler_rt) |
| `math.h` | `sqrtf` / `fabsf`(clang 組み込み)、`acos`(`kestrel_c_acos`) |
| `assert.h` | `assert` を空にする |
| `stdio.h` | 空 |
| `kestrel_c.h` | 上の関数の宣言。実装は `src/asset/c_alloc.zig` |

`stddef.h`・`stdint.h`・`limits.h`・`float.h`・`stdarg.h`・`emmintrin.h` はコンパイラ(clang)同梱のものを使う。