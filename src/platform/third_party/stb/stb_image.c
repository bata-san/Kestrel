/* Kestrel build unit for stb_image (PNG and JPEG only, decode from memory). */
#include "kestrel_c.h"

#define STBI_MALLOC(size) kestrel_c_malloc(size)
#define STBI_REALLOC(ptr, size) kestrel_c_realloc(ptr, size)
#define STBI_FREE(ptr) kestrel_c_free(ptr)
#define STBI_ASSERT(x) ((void)0)
#define STBI_NO_STDIO
#define STBI_ONLY_PNG
#define STBI_ONLY_JPEG
#define STBI_NO_LINEAR
#define STBI_NO_HDR
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"