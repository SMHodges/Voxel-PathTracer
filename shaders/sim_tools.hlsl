// interactive tools (blast, laser cutter, material brush), raypick, TNT explosions, living water emitters

#include "voxel_trace.hlsli"

PUSH_CONST(gPC);

BIND_CBV(FrameCB, gCB);

// SRV views used in mode 0 (raypick)
BIND_SRV_BUF_0(ByteAddressBuffer, gMacroGridSRV);
BIND_SRV_BUF_1(ByteAddressBuffer, gBrickGridSRV);
BIND_SRV_BUF_2(ByteAddressBuffer, gBrickSubMaskSRV);
BIND_SRV_BUF_3(ByteAddressBuffer, gBrickDataSRV);

// UAV views used across modes
BIND_UAV_BUF_0(RWByteAddressBuffer, gBrickGrid);
BIND_UAV_BUF_1(RWByteAddressBuffer, gBrickData);
BIND_UAV_BUF_2(RWByteAddressBuffer, gBrickSubMask);
BIND_UAV_BUF_3(RWByteAddressBuffer, gMacroGrid);
BIND_UAV_BUF_4(RWByteAddressBuffer, gBrickDirty);
BIND_UAV_BUF_5(RWByteAddressBuffer, gAllocState);
BIND_UAV_BUF_6(RWStructuredBuffer<BlastEvent>, gBlastQueue);
BIND_UAV_BUF_7(RWStructuredBuffer<Particle>, gParticles);

void spawnParticle(float3 pos, float3 vel, float life, float size, uint voxByte, uint pType, uint seed) {
    uint slot = 0u;
    gAllocState.InterlockedAdd(STATE_PARTICLE_CNT, 1u, slot);
    uint idx = slot % MAX_PARTICLES;
    Particle pt;
    pt.posLife = float4(pos, life);
    pt.velSize = float4(vel, size);
    pt.meta = uint4(voxByte, pType, seed, 0u);
    gParticles[idx] = pt;
}

// mode 0 - raypick from cursor/center and enqueue active user tool action
void runRaypickAndTool() {
    float2 uv = float2(gCB.cpuAndFrame.z, gCB.cpuAndFrame.w);
    float2 ndc = float2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    float3 rd = normalize(gCB.camForward.xyz + gCB.camRight.xyz * ndc.x + gCB.camUp.xyz * ndc.y);
    float3 ro = gCB.camPos.xyz;

    VoxelHit h = traceVoxelRay(gMacroGridSRV, gBrickGridSRV, gBrickSubMaskSRV, gBrickDataSRV, ro, rd, 600.0, MAT_AIR, 384u);
    if (h.hit) {
        gAllocState.Store(STATE_RAYPICK_X, asuint(h.worldPos.x));
        gAllocState.Store(STATE_RAYPICK_Y, asuint(h.worldPos.y));
        gAllocState.Store(STATE_RAYPICK_Z, asuint(h.worldPos.z));
        gAllocState.Store(STATE_RAYPICK_MAT, voxelMat(h.voxelByte));

        if ((gCB.toolAction.x & 1u) != 0u) {
            uint slot = 0u;
            gAllocState.InterlockedAdd(STATE_BLAST_CNT, 1u, slot);
            if (slot < MAX_BLASTS) {
                uint toolId = gCB.toolAndCam.x;
                float rad = (toolId == 0u) ? asfloat(gCB.toolAction.y)
                          : (toolId == 1u) ? 4.2
                          : max(gCB.cpuAndFrame.y, 2.0);
                float3 targetPos = h.worldPos;
                if (toolId == 2u && gCB.toolAndCam.y != MAT_AIR) {
                    // offset brush slightly outward along surface normal when placing material
                    targetPos = h.worldPos + h.normal * (rad * 0.45);
                }
                BlastEvent ev;
                ev.posRadius = float4(targetPos, rad);
                ev.dirParams = float4(rd, 1.0);
                ev.info = uint4(toolId, packVoxel(gCB.toolAndCam.y, (gCB.dimsAndFrame.z * 5u) & 15u), 0u, 0u);
                gBlastQueue[slot] = ev;
            }
        }
    } else {
        gAllocState.Store(STATE_RAYPICK_MAT, 0u);
    }
}

// mode 1 - apply all queued blasts, laser cuts, and brush strokes (32x32x32 threads)
void runApplyBlasts(uint3 tid) {
    uint count = min(gAllocState.Load(STATE_BLAST_CNT), 16u);
    if (count == 0u) return;

    int3 rel = int3(tid) - int3(16, 16, 16);
    uint rng = pcgHash(tid.x + pcgHash(tid.y + pcgHash(tid.z + gCB.dimsAndFrame.z * 977u)));

    for (uint bi = 0u; bi < count; ++bi) {
        BlastEvent ev = gBlastQueue[bi];
        uint evType = ev.info.x;
        float radius = clamp(ev.posRadius.w, 1.5, 15.5);
        int3 center = int3(floor(ev.posRadius.xyz));
        int3 wp = center + rel;
        if (!inWorld(wp) || wp.y <= 3) continue;

        float3 dVec = float3(wp) + 0.5 - ev.posRadius.xyz;
        float dist = length(dVec);

        if (evType == 0u) {
            // explosive blast crater with noisy fracture rim, TNT chain ignition, and debris launch
            float noise = (valueNoise3D(float3(wp) * 0.25) - 0.5) * 3.2;
            float effR = radius + noise;
            if (dist > effR + 4.0) continue;

            uint cur = readVoxelUAV(gBrickGrid, gBrickData, wp);
            uint mat = voxelMat(cur);
            if (mat == MAT_AIR) continue;

            // obsidian resists outer edge of blasts
            float matResist = (mat == MAT_OBSIDIAN) ? 0.62 : (mat == MAT_METAL ? 0.78 : 1.0);
            float cutR = effR * matResist;

            if (dist < cutR) {
                if (mat == MAT_TNT) {
                    // short chain-reaction fuse based on distance
                    uint fuse = uint(clamp(int(dist * 0.35) + 2, 1, 7));
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        wp, packVoxel(MAT_TNT, fuse), 6u);
                    continue;
                }
                writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                    wp, 0u, 6u);

                if (isMatStructural(mat)) {
                    gAllocState.Store(STATE_COLLAPSE_TRIG, 1u);
                }

                // launch physical debris and glowing fire embers outward
                float pChance = rand01(rng);
                if (pChance < 0.032) {
                    float3 outDir = normalize(dVec + float3(rand01(rng) - 0.5, 0.6 + rand01(rng) * 0.8, rand01(rng) - 0.5));
                    float spd = lerp(38.0, 14.0, saturate(dist / max(cutR, 1.0))) * (0.7 + 0.6 * rand01(rng));
                    bool isEmber = (pChance < 0.011);
                    uint pByte = isEmber ? packVoxel(MAT_FIRE, 12u) : packVoxel((mat == MAT_SAND) ? MAT_SAND : MAT_RUBBLE, voxelVar(cur));
                    spawnParticle(float3(wp) + 0.5, outDir * spd,
                        isEmber ? (0.8 + rand01(rng) * 1.4) : (2.5 + rand01(rng) * 2.5),
                        isEmber ? 0.55 : 0.85, pByte, isEmber ? 1u : 0u, rng);
                }
            } else if (dist < effR + 3.0) {
                // fracture crater rim into loose falling rubble, scorch wood into fire, light TNT
                if (mat == MAT_TNT) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        wp, packVoxel(MAT_TNT, 4u), 6u);
                } else if ((mat == MAT_WOOD || mat == MAT_FOLIAGE) && rand01(rng) < 0.45) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        wp, packVoxel(MAT_FIRE, 12u), 6u);
                } else if ((mat == MAT_STONE || mat == MAT_BRICK || mat == MAT_MOSS) && rand01(rng) < 0.35) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        wp, packVoxel(MAT_RUBBLE, voxelVar(cur)), 6u);
                    gAllocState.Store(STATE_COLLAPSE_TRIG, 1u);
                }
            }
        } else if (evType == 1u) {
            // precision laser cutter carving a clean deep beam slice along view ray
            float3 rayDir = normalize(ev.dirParams.xyz);
            float along = dot(dVec, rayDir);
            if (along < -2.0 || along > 14.0) continue;
            float perp = length(dVec - rayDir * along);
            if (perp > radius) continue;

            uint cur = readVoxelUAV(gBrickGrid, gBrickData, wp);
            uint mat = voxelMat(cur);
            if (mat == MAT_AIR) continue;

            if (mat == MAT_TNT) {
                writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                    wp, packVoxel(MAT_TNT, 1u), 6u);
            } else if (perp < radius - 0.85) {
                writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                    wp, 0u, 6u);
                if (isMatStructural(mat)) gAllocState.Store(STATE_COLLAPSE_TRIG, 1u);
                if (rand01(rng) < 0.08) {
                    float3 sparkVel = -rayDir * 18.0 + float3(rand01(rng) - 0.5, rand01(rng), rand01(rng) - 0.5) * 16.0;
                    spawnParticle(float3(wp) + 0.5, sparkVel, 0.5 + rand01(rng) * 0.7, 0.45,
                        packVoxel(MAT_FIRE, 14u), 1u, rng);
                }
            } else if (mat == MAT_WOOD || mat == MAT_FOLIAGE) {
                writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                    wp, packVoxel(MAT_FIRE, 11u), 6u);
            }
        } else if (evType == 2u) {
            // material brush painting sphere
            if (dist <= radius) {
                uint vByte = ev.info.y;
                uint bMat = voxelMat(vByte);
                uint bVar = (bMat == MAT_FIRE) ? 14u : ((bMat == MAT_TNT) ? 0u : (rng & 15u));
                writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                    wp, packVoxel(bMat, bVar), 6u);
            }
        }
    }
}

// mode 2 - reset blast queue after consumption and top up living water sources
void runPostBlastAndEmitters(uint3 tid) {
    if (all(tid == uint3(0u, 0u, 0u))) {
        gAllocState.Store(STATE_BLAST_CNT, 0u);
    }
    if (gCB.toolAndCam.w != 0u) return; // paused

    uint sceneId = gCB.sceneAndFlags.x;
    if (sceneId == 0u && tid.x < 7u && tid.y < 3u && tid.z < 6u) {
        // aqueduct spout emitter keeping waterfall continuous into central basin
        int3 wp = int3(253 + int(tid.x), 85 + int(tid.y), 221 + int(tid.z));
        if (voxelMat(readVoxelUAV(gBrickGrid, gBrickData, wp)) == MAT_AIR) {
            writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                wp, packVoxel(MAT_WATER, 12u), 5u);
        }
    } else if (sceneId == 2u && tid.x < 8u && tid.y < 3u && tid.z < 14u) {
        // underground cavern waterfall spring emitter along cliff lip
        int3 wp = int3(153 + int(tid.x), 95 + int(tid.y), 232 + int(tid.z));
        if (voxelMat(readVoxelUAV(gBrickGrid, gBrickData, wp)) == MAT_AIR) {
            writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                wp, packVoxel(MAT_WATER, 12u), 5u);
        }
    }
}

[numthreads(8, 8, 8)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint mode = gPC.p0.x;
    if (mode == 0u) {
        if (all(dtId == uint3(0u, 0u, 0u))) {
            runRaypickAndTool();
        }
    } else if (mode == 1u) {
        if (all(dtId < uint3(32u, 32u, 32u))) {
            runApplyBlasts(dtId);
        }
    } else if (mode == 2u) {
        runPostBlastAndEmitters(dtId);
    }
}
