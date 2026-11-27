/* Kestrel libc shim. Included by clang's mm_malloc.h on Windows; defining
 * _mm_malloc there skips its CRT-based helpers, which nothing here uses. */
#ifndef KESTREL_SHIM_MALLOC_H
#define KESTREL_SHIM_MALLOC_H

#define _mm_malloc _mm_malloc

#endif
