#ifndef KESTREL_RECAST_C_H
#define KESTREL_RECAST_C_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct KestrelNav KestrelNav;
typedef struct { float x, y, z; } KestrelNavVec3;
typedef struct {
    float cell_size, cell_height, agent_radius, agent_height, agent_climb, agent_slope;
} KestrelNavConfig;
KestrelNav *kestrel_nav_build(const KestrelNavVec3 *vertices, int vertex_count, const int *indices, int index_count, const KestrelNavConfig *);
void kestrel_nav_destroy(KestrelNav *);
int kestrel_nav_nearest(KestrelNav *, KestrelNavVec3 point, KestrelNavVec3 extent, KestrelNavVec3 *out);
int kestrel_nav_path(KestrelNav *, KestrelNavVec3 start, KestrelNavVec3 end, KestrelNavVec3 extent, KestrelNavVec3 *points, int capacity);
uint32_t kestrel_nav_polygon_count(KestrelNav *);
#ifdef __cplusplus
}
#endif
#endif
