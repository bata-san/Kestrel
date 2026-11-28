#include <stddef.h>

/* The asset libraries use a minimal string.h shim. */
int memcmp(const void *left, const void *right, size_t count);

#define XXH_INLINE_ALL
#define XXH_NO_STDLIB
#include "xxhash.h"

struct kestrel_hash_part {
    const unsigned char *bytes;
    size_t len;
};

XXH64_hash_t kestrel_xxh3(const unsigned char *bytes, size_t len, XXH64_hash_t seed)
{
    return XXH3_64bits_withSeed(bytes, len, seed);
}

XXH64_hash_t kestrel_xxh3_parts(const struct kestrel_hash_part *parts, size_t len)
{
    XXH3_state_t state;
    XXH3_INITSTATE(&state);
    XXH3_64bits_reset(&state);
    for (size_t i = 0; i < len; ++i) {
        XXH3_64bits_update(&state, parts[i].bytes, parts[i].len);
    }
    return XXH3_64bits_digest(&state);
}
