/* Kestrel configuration for ufbx, included by ufbx.h through UFBX_CONFIG_HEADER
 * (set in build.zig for both the C build and the Zig translation). */
#ifndef KESTREL_UFBX_CONFIG_H
#define KESTREL_UFBX_CONFIG_H

/* No C runtime: <math.h> and <string.h> functions come from Kestrel as
 * ufbx_sqrt, ufbx_memcpy, ... (src/asset/fbx/libc.zig). */
#define UFBX_NO_LIBC

/* Files are read by Kestrel and passed to ufbx_load_memory. */
#define UFBX_NO_STDIO

/* Every allocation goes through the ufbx_allocator callbacks in ufbx_load_opts
 * (Kestrel arenas). The default allocator always fails. These are defined here
 * instead of UFBX_NO_MALLOC, whose fallback macros do not compile as C in v0.23.1. */
#define UFBX_NO_EXTERNAL_MALLOC
#define ufbx_malloc(size) ((void)(size), (void *)0)
#define ufbx_realloc(ptr, old_size, new_size) ((void)(ptr), (void)(old_size), (void)(new_size), (void *)0)
#define ufbx_free(ptr, old_size) ((void)(ptr), (void)(old_size))

/* Features Kestrel does not use. */
#define UFBX_NO_SUBDIVISION
#define UFBX_NO_TESSELLATION
#define UFBX_NO_GEOMETRY_CACHE
#define UFBX_NO_SCENE_EVALUATION
#define UFBX_NO_SKINNING_EVALUATION
#define UFBX_NO_ANIMATION_BAKING
#define UFBX_NO_FORMAT_OBJ

#endif
