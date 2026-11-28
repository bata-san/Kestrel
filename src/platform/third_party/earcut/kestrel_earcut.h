#ifndef KESTREL_EARCUT_H
#define KESTREL_EARCUT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct KestrelEarcutPoint {
    float x;
    float y;
} KestrelEarcutPoint;

// Triangulates a polygon described by `ring_count` contiguous rings in `points`
// (ring 0 = outer boundary, rings 1..N-1 = holes). Writes triangle vertex indices
// into `out_indices` up to `out_capacity` and returns the total index count
// produced (0 on empty/degenerate input).
uint32_t kestrel_earcut_triangulate(
    const KestrelEarcutPoint* points,
    const uint32_t* ring_offsets,
    const uint32_t* ring_counts,
    uint32_t ring_count,
    uint32_t* out_indices,
    uint32_t out_capacity
);

#ifdef __cplusplus
}
#endif

#endif // KESTREL_EARCUT_H
