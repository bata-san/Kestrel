#include "physics.h"
#include <Jolt/Jolt.h>
#include <Jolt/RegisterTypes.h>
#include <Jolt/Core/Factory.h>
#include <Jolt/Core/TempAllocator.h>
#include <Jolt/Core/JobSystemSingleThreaded.h>
#include <Jolt/Physics/PhysicsSystem.h>
#include <Jolt/Physics/Body/BodyCreationSettings.h>
#include <Jolt/Physics/Collision/Shape/BoxShape.h>
#include <Jolt/Physics/Collision/Shape/SphereShape.h>
#include <Jolt/Physics/Collision/Shape/CapsuleShape.h>
#include <Jolt/Physics/Collision/RayCast.h>
#include <Jolt/Physics/Collision/CastResult.h>
#include <cmath>

namespace {
using namespace JPH;
class BroadLayers final : public BroadPhaseLayerInterface {
public:
    uint GetNumBroadPhaseLayers() const override { return 2; }
    BroadPhaseLayer GetBroadPhaseLayer(ObjectLayer l) const override { return BroadPhaseLayer(uint8(l != 0)); }
#if defined(JPH_EXTERNAL_PROFILE) || defined(JPH_PROFILE_ENABLED)
    const char *GetBroadPhaseLayerName(BroadPhaseLayer l) const override { return l.GetValue() == 0 ? "Static" : "Moving"; }
#endif
};
class BroadFilter final : public ObjectVsBroadPhaseLayerFilter {
public:
    bool ShouldCollide(ObjectLayer a, BroadPhaseLayer b) const override { return a != 0 || b.GetValue() != 0; }
};
class PairFilter final : public ObjectLayerPairFilter {
public:
    bool ShouldCollide(ObjectLayer a, ObjectLayer b) const override { return a != 0 || b != 0; }
};
Vec3 vec(KestrelVec3 v) { return Vec3(v.x, v.y, v.z); }
KestrelVec3 pod(Vec3Arg v) { return {v.GetX(), v.GetY(), v.GetZ()}; }
Quat quat(KestrelQuat q) { return Quat(q.x, q.y, q.z, q.w); }
bool finite(KestrelVec3 v) { return std::isfinite(v.x) && std::isfinite(v.y) && std::isfinite(v.z); }
bool valid_quat(KestrelQuat q) {
    const float len = q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w;
    return std::isfinite(len) && std::abs(len - 1.0f) < 0.001f;
}
bool active = false;
constexpr uint32_t invalid_id = 0xffffffffu;
}

struct KestrelPhysics {
    BroadLayers layers;
    BroadFilter broad;
    PairFilter pairs;
    JPH::TempAllocatorImpl temp{16u * 1024u * 1024u};
    // Serial reference backend until the Kestrel job adapter is implemented.
    JPH::JobSystemSingleThreaded jobs{2048};
    JPH::PhysicsSystem system;
    explicit KestrelPhysics(uint32_t n) { system.Init(n, 0, n * 16, n * 8, layers, broad, pairs); }
};
extern "C" KestrelPhysics *kestrel_physics_create(uint32_t max_bodies) {
    if (active || max_bodies == 0 || max_bodies > 65536) return nullptr;
    JPH::RegisterDefaultAllocator();
    JPH::Factory::sInstance = new JPH::Factory;
    JPH::RegisterTypes();
    active = true;
    return new KestrelPhysics(max_bodies);
}
extern "C" void kestrel_physics_destroy(KestrelPhysics *world) {
    if (!world) return;
    delete world;
    JPH::UnregisterTypes();
    delete JPH::Factory::sInstance;
    JPH::Factory::sInstance = nullptr;
    active = false;
}
extern "C" uint32_t kestrel_physics_add(KestrelPhysics *world, const KestrelBodyDesc *desc) {
    if (!world || !desc || desc->shape > 2 || desc->motion > 2 || desc->sensor > 1 ||
        !finite(desc->position) || !finite(desc->size) || !valid_quat(desc->rotation) ||
        !std::isfinite(desc->friction) || !std::isfinite(desc->restitution) ||
        desc->friction < 0 || desc->restitution < 0 || desc->restitution > 1 ||
        desc->size.x <= 0 || (desc->shape != 1 && desc->size.y <= 0) ||
        (desc->shape == 0 && desc->size.z <= 0)) return invalid_id;
    JPH::RefConst<JPH::Shape> shape;
    switch (desc->shape) {
    case 0: shape = new JPH::BoxShape(vec(desc->size), 0.0f); break;
    case 1: shape = new JPH::SphereShape(desc->size.x); break;
    case 2: shape = new JPH::CapsuleShape(desc->size.y, desc->size.x); break;
    }
    auto motion = desc->motion == 0 ? JPH::EMotionType::Static :
                  desc->motion == 1 ? JPH::EMotionType::Dynamic : JPH::EMotionType::Kinematic;
    JPH::BodyCreationSettings settings(shape.GetPtr(), vec(desc->position), quat(desc->rotation), motion, desc->motion == 0 ? 0 : 1);
    settings.mFriction = desc->friction;
    settings.mRestitution = desc->restitution;
    settings.mIsSensor = desc->sensor != 0;
    const JPH::BodyID id = world->system.GetBodyInterface().CreateAndAddBody(settings,
        desc->motion == 0 ? JPH::EActivation::DontActivate : JPH::EActivation::Activate);
    return id.IsInvalid() ? invalid_id : id.GetIndexAndSequenceNumber();
}
extern "C" int kestrel_physics_remove(KestrelPhysics *world, uint32_t raw) {
    if (!world || raw == invalid_id) return 0;
    auto &b = world->system.GetBodyInterface();
    const JPH::BodyID id(raw);
    if (!b.IsAdded(id)) return 0;
    b.RemoveBody(id);
    b.DestroyBody(id);
    return 1;
}
extern "C" int kestrel_physics_get(KestrelPhysics *world, uint32_t raw, KestrelBodyState *state) {
    if (!world || !state || raw == invalid_id) return 0;
    auto &b = world->system.GetBodyInterface();
    const JPH::BodyID id(raw);
    if (!b.IsAdded(id)) return 0;
    JPH::RVec3 p;
    JPH::Quat r;
    b.GetPositionAndRotation(id, p, r);
    state->position = pod(p);
    state->rotation = {r.GetX(), r.GetY(), r.GetZ(), r.GetW()};
    state->velocity = pod(b.GetLinearVelocity(id));
    return 1;
}
extern "C" int kestrel_physics_set(KestrelPhysics *world, uint32_t raw, const KestrelBodyState *state) {
    if (!world || !state || raw == invalid_id || !finite(state->position) || !finite(state->velocity) || !valid_quat(state->rotation)) return 0;
    auto &b = world->system.GetBodyInterface();
    const JPH::BodyID id(raw);
    if (!b.IsAdded(id)) return 0;
    b.SetPositionAndRotationWhenChanged(id, vec(state->position), quat(state->rotation), JPH::EActivation::Activate);
    if (b.GetMotionType(id) != JPH::EMotionType::Static) b.SetLinearVelocity(id, vec(state->velocity));
    return 1;
}
extern "C" int kestrel_physics_step(KestrelPhysics *world, float dt) {
    if (!world || !std::isfinite(dt) || dt <= 0 || dt > 0.1f) return 0;
    return world->system.Update(dt, 1, &world->temp, &world->jobs) == JPH::EPhysicsUpdateError::None;
}
extern "C" int kestrel_physics_ray(KestrelPhysics *world, KestrelVec3 origin, KestrelVec3 delta, KestrelRayHit *out) {
    if (!world || !out || !finite(origin) || !finite(delta) || vec(delta).LengthSq() <= 0) return 0;
    const JPH::RRayCast ray(vec(origin), vec(delta));
    JPH::RayCastResult hit;
    if (!world->system.GetNarrowPhaseQuery().CastRay(ray, hit)) return 0;
    out->body = hit.mBodyID.GetIndexAndSequenceNumber();
    out->fraction = hit.mFraction;
    out->point = pod(ray.GetPointOnRay(hit.mFraction));
    return 1;
}
