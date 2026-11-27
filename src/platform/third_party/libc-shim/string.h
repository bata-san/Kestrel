/* Kestrel libc shim. memcpy/memset/memmove resolve to Zig's compiler_rt. */
#ifndef KESTREL_SHIM_STRING_H
#define KESTREL_SHIM_STRING_H

#include <stddef.h>

void *memcpy(void *restrict dest, const void *restrict src, size_t n);
void *memmove(void *dest, const void *src, size_t n);
void *memset(void *dest, int c, size_t n);

#endif