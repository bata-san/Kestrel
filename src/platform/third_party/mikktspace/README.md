# MikkTSpace

`mikktspace.c` / `mikktspace.h` は mmikk/MikkTSpace の無改変コピー。glTF の接線が無いプリミティブで、
glTF 仕様が推奨する MikkTSpace 接線を生成するのに使う(`src/asset/gltf/geometry.zig`)。

| 項目 | 値 |
|---|---|
| 出典 | https://github.com/mmikk/MikkTSpace |
| コミット | `3e895b49d05ea07e4c2133156cfa94369e19e409` |
| ファイル | `mikktspace.c`(SHA-256 `de87e74107df766ce68108801262bd8d53899414236b59810509a8fc2a51e288`)、`mikktspace.h`(SHA-256 `17fc433894f24c73753d548086cc4d8c5c0379f4a6edfb98b5da243e4f0bc3d0`) |
| ライセンス | zlib(各ファイル冒頭の許諾文。Copyright (C) 2011 by Morten S. Mikkelsen)。リポジトリに LICENSE ファイルは無く、ヘッダの文面が正 |
| 義務 | ソースを再配布する場合は冒頭の通知を残す。改変版はその旨を明記する。バイナリ配布での表示は任意(推奨) |

`malloc` / `free` / `assert` / `acos` などは `../libc-shim/` のマクロで Kestrel 側に向ける(ソースは無改変)。