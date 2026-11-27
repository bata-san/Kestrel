#ifndef KESTREL_JOLT_C_H
#define KESTREL_JOLT_C_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct KestrelPhysics KestrelPhysics;
typedef struct { float x, y, z; } KestrelVec3;
typedef struct { float x, y, z, w; } KestrelQuat;
typedef struct { KestrelVec3 position; KestrelQuat rotation; KestrelVec3 velocity; } KestrelBodyState;
typedef struct {
    KestrelVec3 position;
    KestrelVec3 size;
    KestrelQuat rotation;
    float friction, restitution;
    uint32_t shape, motion, sensor;
} KestrelBodyDesc;
typedef struct { uint32_t body; float fraction; KestrelVec3 point; } KestrelRayHit;
KestrelPhysics *kestrel_physics_create(uint32_t max_bodies);
void kestrel_physics_destroy(KestrelPhysics *);
uint32_t kestrel_physics_add(KestrelPhysics *, const KestrelBodyDesc *);
int kestrel_physics_remove(KestrelPhysics *, uint32_t id);
int kestrel_physics_get(KestrelPhysics *, uint32_t id, KestrelBodyState *);
int kestrel_physics_set(KestrelPhysics *, uint32_t id, const KestrelBodyState *);
int kestrel_physics_step(KestrelPhysics *, float dt);
int kestrel_physics_ray(KestrelPhysics *, KestrelVec3 origin, KestrelVec3 delta, KestrelRayHit *);
#ifdef __cplusplus
}
#endif
#endif
