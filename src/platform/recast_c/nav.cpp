#include "nav.h"
#include <Recast.h>
#include <DetourNavMesh.h>
#include <DetourNavMeshBuilder.h>
#include <DetourNavMeshQuery.h>
#include <DetourAlloc.h>
#include <algorithm>
#include <cmath>
#include <memory>
#include <vector>

static_assert(sizeof(KestrelNavVec3) == 3 * sizeof(float), "Vector ABI");
struct KestrelNav {
    dtNavMesh *mesh = nullptr;
    dtNavMeshQuery *query = nullptr;
    uint32_t polygons = 0;
    ~KestrelNav() { if (query) dtFreeNavMeshQuery(query); if (mesh) dtFreeNavMesh(mesh); }
};
namespace {
bool finite(KestrelNavVec3 v) { return std::isfinite(v.x) && std::isfinite(v.y) && std::isfinite(v.z); }
bool extent_ok(KestrelNavVec3 v) { return finite(v) && v.x > 0 && v.y > 0 && v.z > 0; }
bool config_ok(const KestrelNavConfig &c) {
    return std::isfinite(c.cell_size) && c.cell_size >= 0.01f &&
           std::isfinite(c.cell_height) && c.cell_height >= 0.01f &&
           std::isfinite(c.agent_radius) && c.agent_radius >= 0 && c.agent_radius <= 20 &&
           std::isfinite(c.agent_height) && c.agent_height >= 0.1f && c.agent_height <= 20 &&
           std::isfinite(c.agent_climb) && c.agent_climb >= 0 && c.agent_climb <= c.agent_height &&
           std::isfinite(c.agent_slope) && c.agent_slope >= 0 && c.agent_slope < 90;
}
}
extern "C" KestrelNav *kestrel_nav_build(const KestrelNavVec3 *vertices, int nv, const int *indices, int ni, const KestrelNavConfig *settings) {
    if (!vertices || !indices || !settings || nv < 3 || ni < 3 || ni % 3 != 0 || !config_ok(*settings)) return nullptr;
    for (int i = 0; i < nv; ++i) if (!finite(vertices[i])) return nullptr;
    for (int i = 0; i < ni; ++i) if (indices[i] < 0 || indices[i] >= nv) return nullptr;
    const auto &s = *settings;
    std::vector<float> verts;
    verts.reserve(size_t(nv) * 3);
    for (int i = 0; i < nv; ++i) { verts.push_back(vertices[i].x); verts.push_back(vertices[i].y); verts.push_back(vertices[i].z); }
    rcConfig cfg{};
    cfg.cs = s.cell_size;
    cfg.ch = s.cell_height;
    cfg.walkableSlopeAngle = s.agent_slope;
    cfg.walkableHeight = std::max(3, int(std::ceil(s.agent_height / cfg.ch)));
    cfg.walkableClimb = int(std::floor(s.agent_climb / cfg.ch));
    cfg.walkableRadius = int(std::ceil(s.agent_radius / cfg.cs));
    cfg.maxEdgeLen = int(12 / cfg.cs);
    cfg.maxSimplificationError = 1.3f;
    cfg.minRegionArea = 0;
    cfg.mergeRegionArea = 20;
    cfg.maxVertsPerPoly = 6;
    cfg.detailSampleDist = cfg.cs * 6;
    cfg.detailSampleMaxError = cfg.ch;
    rcCalcBounds(verts.data(), nv, cfg.bmin, cfg.bmax);
    cfg.bmax[1] += s.agent_height + cfg.ch;
    for (int i = 0; i < 3; ++i) {
        if (!std::isfinite(cfg.bmax[i] - cfg.bmin[i]) || (cfg.bmax[i] - cfg.bmin[i]) / (i == 1 ? cfg.ch : cfg.cs) > 2048) return nullptr;
    }
    rcCalcGridSize(cfg.bmin, cfg.bmax, cfg.cs, &cfg.width, &cfg.height);
    if (cfg.width <= 0 || cfg.height <= 0) return nullptr;
    rcContext ctx(false);
    rcHeightfield solid;
    if (!rcCreateHeightfield(&ctx, solid, cfg.width, cfg.height, cfg.bmin, cfg.bmax, cfg.cs, cfg.ch)) return nullptr;
    std::vector<unsigned char> areas(size_t(ni / 3), RC_NULL_AREA);
    rcMarkWalkableTriangles(&ctx, cfg.walkableSlopeAngle, verts.data(), nv, indices, ni / 3, areas.data());
    if (!rcRasterizeTriangles(&ctx, verts.data(), nv, indices, areas.data(), ni / 3, solid, cfg.walkableClimb)) return nullptr;
    rcFilterLowHangingWalkableObstacles(&ctx, cfg.walkableClimb, solid);
    rcFilterLedgeSpans(&ctx, cfg.walkableHeight, cfg.walkableClimb, solid);
    rcFilterWalkableLowHeightSpans(&ctx, cfg.walkableHeight, solid);
    rcCompactHeightfield compact;
    if (!rcBuildCompactHeightfield(&ctx, cfg.walkableHeight, cfg.walkableClimb, solid, compact)) return nullptr;
    if (!rcErodeWalkableArea(&ctx, cfg.walkableRadius, compact)) return nullptr;
    if (!rcBuildDistanceField(&ctx, compact) || !rcBuildRegions(&ctx, compact, 0, cfg.minRegionArea, cfg.mergeRegionArea)) return nullptr;
    rcContourSet contours;
    if (!rcBuildContours(&ctx, compact, cfg.maxSimplificationError, cfg.maxEdgeLen, contours)) return nullptr;
    rcPolyMesh poly;
    if (!rcBuildPolyMesh(&ctx, contours, cfg.maxVertsPerPoly, poly) || poly.npolys == 0) return nullptr;
    rcPolyMeshDetail detail;
    if (!rcBuildPolyMeshDetail(&ctx, poly, compact, cfg.detailSampleDist, cfg.detailSampleMaxError, detail)) return nullptr;
    for (int i = 0; i < poly.npolys; ++i) poly.flags[i] = 1;
    dtNavMeshCreateParams params{};
    params.verts = poly.verts; params.vertCount = poly.nverts; params.polys = poly.polys;
    params.polyAreas = poly.areas; params.polyFlags = poly.flags; params.polyCount = poly.npolys; params.nvp = poly.nvp;
    params.detailMeshes = detail.meshes; params.detailVerts = detail.verts; params.detailVertsCount = detail.nverts;
    params.detailTris = detail.tris; params.detailTriCount = detail.ntris;
    params.walkableHeight = s.agent_height; params.walkableRadius = s.agent_radius; params.walkableClimb = s.agent_climb;
    std::copy(poly.bmin, poly.bmin + 3, params.bmin); std::copy(poly.bmax, poly.bmax + 3, params.bmax);
    params.cs = cfg.cs; params.ch = cfg.ch; params.buildBvTree = true;
    unsigned char *data = nullptr;
    int data_size = 0;
    if (!dtCreateNavMeshData(&params, &data, &data_size)) return nullptr;
    auto nav = std::make_unique<KestrelNav>();
    nav->mesh = dtAllocNavMesh();
    if (!nav->mesh || dtStatusFailed(nav->mesh->init(data, data_size, DT_TILE_FREE_DATA))) {
        dtFree(data);
        return nullptr;
    }
    nav->query = dtAllocNavMeshQuery();
    if (!nav->query || dtStatusFailed(nav->query->init(nav->mesh, 4096))) return nullptr;
    nav->polygons = uint32_t(poly.npolys);
    return nav.release();
}
extern "C" void kestrel_nav_destroy(KestrelNav *nav) { delete nav; }
extern "C" int kestrel_nav_nearest(KestrelNav *nav, KestrelNavVec3 p, KestrelNavVec3 e, KestrelNavVec3 *out) {
    if (!nav || !out || !finite(p) || !extent_ok(e)) return 0;
    const float pos[] = {p.x,p.y,p.z}, ext[] = {e.x,e.y,e.z};
    float hit[3];
    dtPolyRef ref = 0;
    dtQueryFilter filter;
    if (dtStatusFailed(nav->query->findNearestPoly(pos, ext, &filter, &ref, hit)) || !ref) return 0;
    *out = {hit[0],hit[1],hit[2]};
    return 1;
}
extern "C" int kestrel_nav_path(KestrelNav *nav, KestrelNavVec3 start, KestrelNavVec3 end, KestrelNavVec3 e, KestrelNavVec3 *points, int capacity) {
    if (!nav || !points || capacity <= 0 || !finite(start) || !finite(end) || !extent_ok(e)) return -1;
    const float s[] = {start.x,start.y,start.z}, t[] = {end.x,end.y,end.z}, ext[] = {e.x,e.y,e.z};
    float sp[3], tp[3];
    dtPolyRef sr = 0, tr = 0;
    dtQueryFilter filter;
    if (dtStatusFailed(nav->query->findNearestPoly(s, ext, &filter, &sr, sp)) || !sr ||
        dtStatusFailed(nav->query->findNearestPoly(t, ext, &filter, &tr, tp)) || !tr) return 0;
    dtPolyRef polys[512];
    int count = 0;
    const auto status = nav->query->findPath(sr, tr, sp, tp, &filter, polys, &count, 512);
    if (dtStatusFailed(status) || dtStatusDetail(status, DT_BUFFER_TOO_SMALL) || dtStatusDetail(status, DT_OUT_OF_NODES)) return -1;
    if (count <= 0 || polys[count - 1] != tr) return 0;
    float straight[512 * 3];
    int n = 0;
    const auto straight_status = nav->query->findStraightPath(sp, tp, polys, count, straight, nullptr, nullptr, &n, std::min(capacity, 512));
    if (dtStatusFailed(straight_status) || dtStatusDetail(straight_status, DT_BUFFER_TOO_SMALL)) return -1;
    for (int i = 0; i < n; ++i) points[i] = {straight[3*i],straight[3*i+1],straight[3*i+2]};
    return n;
}
extern "C" uint32_t kestrel_nav_polygon_count(KestrelNav *nav) { return nav ? nav->polygons : 0; }
