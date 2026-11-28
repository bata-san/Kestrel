#include "kestrel_earcut.h"
#include "earcut.hpp"

#include <array>
#include <vector>

extern "C" uint32_t kestrel_earcut_triangulate(
    const KestrelEarcutPoint* points,
    const uint32_t* ring_offsets,
    const uint32_t* ring_counts,
    uint32_t ring_count,
    uint32_t* out_indices,
    uint32_t out_capacity
) {
    if (!points || !ring_offsets || !ring_counts || ring_count == 0) {
        return 0;
    }

    using Point = std::array<float, 2>;
    std::vector<std::vector<Point>> polygon;
    polygon.reserve(ring_count);

    for (uint32_t r = 0; r < ring_count; ++r) {
        const uint32_t start = ring_offsets[r];
        const uint32_t count = ring_counts[r];
        if (count < 3) continue;
        std::vector<Point> ring;
        ring.reserve(count);
        for (uint32_t i = 0; i < count; ++i) {
            ring.push_back({points[start + i].x, points[start + i].y});
        }
        polygon.push_back(std::move(ring));
    }

    if (polygon.empty()) return 0;

    std::vector<uint32_t> indices = mapbox::earcut<uint32_t>(polygon);
    const uint32_t total = static_cast<uint32_t>(indices.size());
    if (out_indices && out_capacity > 0) {
        const uint32_t copy_count = total < out_capacity ? total : out_capacity;
        for (uint32_t i = 0; i < copy_count; ++i) {
            out_indices[i] = indices[i];
        }
    }
    return total;
}
