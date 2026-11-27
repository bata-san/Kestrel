/* Kestrel libc shim. Internal assertions of the vendored libraries are
 * compiled out; their inputs are validated on the Zig side. */
#ifndef KESTREL_SHIM_ASSERT_H
#define KESTREL_SHIM_ASSERT_H

#define assert(x) ((void)0)

#endif