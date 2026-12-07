// dynamic debris, ember, and steam particle simulation with voxel collision and re-deposition

#include "voxel_common.hlsli"

PUSH_CONST(gPC);

BIND_CBV(FrameCB, gCB);
BIND_UAV_BUF_0(RWByteAddressBuffer, gBrickGrid);
BIND_UAV_BUF_1(RWByteAddressBuffer, gBrickData);
BIND_UAV_BUF_2(RWByteAddressBuffer, gBrickSubMask);
BIND_UAV_BUF_3(RWByteAddressBuffer, gMacroGrid);
BIND_UAV_BUF_4(RWByteAddressBuffer, gBrickDirty);
BIND_UAV_BUF_5(RWByteAddressBuffer, gAllocState);
BIND_UAV_BUF_6(RWStructuredBuffer<Particle>, gParticles);

[numthreads(64, 1, 1)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint idx = dtId.x;
    if (idx >= MAX_PARTICLES) return;

    if (gPC.p0.x == 1u) {
        // full clear on scene reset
        Particle z;
        z.posLife = float4(0.0, 0.0, 0.0, 0.0);
        z.velSize = float4(0.0, 0.0, 0.0, 0.0);
        z.meta = uint4(0u, 0u, 0u, 0u);
        gParticles[idx] = z;
        return;
    }

    Particle pt = gParticles[idx];
    if (pt.posLife.w <= 0.0) return;

    float dt = clamp(gCB.prevCamUp.w, 0.001, 0.04);
    uint pType = pt.meta.y;

    pt.posLife.w -= dt;
    if (pt.posLife.w <= 0.0) {
        gParticles[idx] = pt;
        return;
    }

    float3 pos = pt.posLife.xyz;
    float3 vel = pt.velSize.xyz;

    if (pType == 0u) {
        // heavy rock/rubble debris under gravity
        vel.y -= 42.0 * dt;
        vel *= (1.0 - 0.15 * dt);
    } else if (pType == 1u) {
        // glowing sparks and fire embers
        vel.y -= 10.0 * dt;
        vel *= (1.0 - 0.8 * dt);
    } else {
        // buoyant steam rising gently
        vel.y += 4.5 * dt;
        vel.xz *= (1.0 - 1.2 * dt);
    }

    float3 nextPos = pos + vel * dt;
    int3 np = int3(floor(nextPos));

    if (!inWorld(np)) {
        pt.posLife.w = 0.0;
        gParticles[idx] = pt;
        return;
    }

    uint hitVox = readVoxelUAV(gBrickGrid, gBrickData, np);
    uint hitMat = voxelMat(hitVox);

    if (hitMat != MAT_AIR && hitMat != MAT_FIRE) {
        if (pType == 0u) {
            // bounce if fast, else deposit debris back into voxel world
            if (length(vel) > 12.0 && pt.posLife.w > 0.4) {
                vel = float3(vel.x * 0.45, abs(vel.y) * 0.35, vel.z * 0.45);
                nextPos = pos + vel * dt;
            } else {
                int3 dep = int3(floor(pos));
                if (inWorld(dep) && voxelMat(readVoxelUAV(gBrickGrid, gBrickData, dep)) == MAT_AIR) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        dep, pt.meta.x, 6u);
                }
                pt.posLife.w = 0.0;
            }
        } else if (pType == 1u) {
            // hot ember ignites wood or TNT on contact
            if (hitMat == MAT_WOOD || hitMat == MAT_FOLIAGE) {
                int3 dep = int3(floor(pos));
                if (inWorld(dep) && voxelMat(readVoxelUAV(gBrickGrid, gBrickData, dep)) == MAT_AIR) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        dep, packVoxel(MAT_FIRE, 10u), 6u);
                }
            } else if (hitMat == MAT_TNT) {
                writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                    np, packVoxel(MAT_TNT, 3u), 6u);
            }
            pt.posLife.w = 0.0;
        } else {
            // steam dissipates on ceiling
            pt.posLife.w *= 0.5;
        }
    }

    pt.posLife.xyz = nextPos;
    pt.velSize.xyz = vel;
    gParticles[idx] = pt;
}
