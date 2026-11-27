# stb_image

`stb_image.h` は nothings/stb の無改変コピー(v2.34)。

| 項目 | 値 |
|---|---|
| 出典 | https://github.com/nothings/stb |
| コミット | `6b5799bae8a1fe3792691ef4b72ae26434c3e799` |
| ファイル | `stb_image.h`(SHA-256 `dfc2aadda6295f67f677587773f25e5bf8c8ad427ed0db7c518525c91e72e020`) |
| ライセンス | MIT または Unlicense(パブリックドメイン)の選択制。**Kestrel は MIT を選択**(`docs/research/licenses.md`)。全文は `LICENSE`(同コミットの `LICENSE`)と `stb_image.h` 末尾 |
| 義務 | 著作権表示(Copyright (c) 2017 Sean Barrett)と MIT 許諾表示を配布物に含める |

`stb_image.c` は Kestrel 側のビルド単位。PNG と JPEG(baseline / progressive)だけを有効にし、
`STBI_NO_STDIO` でメモリからだけ読む。メモリ確保は `STBI_MALLOC` / `STBI_REALLOC` / `STBI_FREE` で
`kestrel_c_*`(`src/asset/c_alloc.zig`、呼び出し側のアリーナ)へ向ける。標準ヘッダは `../libc-shim/` が差し替える。