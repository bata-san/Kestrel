/* Kestrel libc shim. See kestrel_c.h. */
#ifndef KESTREL_SHIM_STDLIB_H
#define KESTREL_SHIM_STDLIB_H

#include "kestrel_c.h"

#define malloc(size) kestrel_c_malloc(size)
#define realloc(ptr, size) kestrel_c_realloc(ptr, size)
#define free(ptr) kestrel_c_free(ptr)
#define abs(x) __builtin_abs(x)

#endif