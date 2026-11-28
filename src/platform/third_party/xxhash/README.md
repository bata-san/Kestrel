# xxHash

xxHash v0.8.3 の `xxhash.h` と `LICENSE` を無改変で同梱する。Zig 0.18-dev で遅くなったテクスチャキャッシュの XXH3 計算を置き換える。

- 出典 [Cyan4973/xxHash v0.8.3](https://github.com/Cyan4973/xxHash/releases/tag/v0.8.3)
- コミット `e626a72bc2321cd320e953a0ccf1584cad60f363`
- ライセンス BSD-2-Clause。バイナリ配布時は `LICENSE` の表示を含める。
- `xxhash.h` の SHA-256 `17973c0dc49d9854ca26caa191f0e12f7a424b68858d9a78de3860d959d85e4b`

`kestrel_xxhash.c` から XXH3 の 64-bit API を使用する。テクスチャキャッシュのキーとチェックサムは従来と同じシードとバイト列で計算する。
