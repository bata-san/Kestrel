/* Kestrel libc shim. */
#ifndef KESTREL_SHIM_MATH_H
#define KESTREL_SHIM_MATH_H

#include "kestrel_c.h"

#define sqrtf(x) __builtin_sqrtf(x)
#define fabsf(x) __builtin_fabsf(x)
#define acos(x) kestrel_c_acos(x)
#define isfinite(x) __builtin_isfinite(x)

/* Provided by Zig's compiler_rt. */
double cos(double x);

#endif