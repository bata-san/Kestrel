/* Kestrel libc shim: the minimal C runtime surface used by the vendored C
 * libraries. Kestrel does not link a C runtime. Allocation is routed to the
 * Kestrel allocator installed by the Zig caller (src/asset/c_alloc.zig). */
#ifndef KESTREL_C_H
#define KESTREL_C_H

#include <stddef.h>

void *kestrel_c_malloc(size_t size);
void *kestrel_c_realloc(void *ptr, size_t size);
void kestrel_c_free(void *ptr);
double kestrel_c_acos(double x);

#endif