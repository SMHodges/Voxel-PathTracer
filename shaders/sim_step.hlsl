// cellular voxel physics dispatched indirectly per 2x2x2 brick parity

#include "voxel_common.hlsli"

PUSH_CONST(gPC);

BIND_CBV(FrameCB, gCB);
BIND_SRV_BUF_0(ByteAddressBuffer, gActiveBricks);

BIND_UAV_BUF_0(RWByteAddressBuffer, gBrickGrid);
BIND_UAV_BUF_1(RWByteAddressBuffer, gBrickData);
BIND_UAV_BUF_2(RWByteAddressBuffer, gBrickSubMask);
BIND_UAV_BUF_3(RWByteAddressBuffer, gMacroGrid);
BIND_UAV_BUF_4(RWByteAddressBuffer, gBrickDirty);
BIND_UAV_BUF_5(RWByteAddressBuffer, gAllocState);
BIND_UAV_BUF_6(RWStructuredBuffer<BlastEvent>, gBlastQueue);
BIND_UAV_BUF_7(RWStructuredBuffer<Particle>, gParticles);

void emitSimParticle(float3 pos, float3 vel, float life, float size, uint voxByte, uint pType, uint seed) {
    uint slot = 0u;
    gAllocState.InterlockedAdd(STATE_PARTICLE_CNT, 1u, slot);
    uint idx = slot % MAX_PARTICLES;
    Particle pt;
    pt.posLife = float4(pos, life);
    pt.velSize = float4(vel, size);
    pt.meta = uint4(voxByte, pType, seed, 0u);
    gParticles[idx] = pt;
}

void moveVoxel(int3 srcP, uint srcNewVal, int3 dstP, uint dstNewVal) {
    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState, srcP, srcNewVal, 5u);
    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState, dstP, dstNewVal, 5u);
}

[numthreads(64, 1, 1)]
void main(uint3 gId : SV_GroupID, uint3 gtId : SV_GroupThreadID) {
    uint parity = gPC.p0.x;
    uint bIdx = gActiveBricks.Load((parity * MAX_ACTIVE_PER_PARITY + gId.x) * 4u);
    uint3 bp = brickCoordFromIndex(bIdx);

    uint entry = gBrickGrid.Load(bIdx * 4u);
    if ((entry & BRICK_POOL_MASK) == 0u) return;

    uint tid = gtId.x;
    uint tick = gCB.dimsAndFrame.w;

    // randomize X/Z sweep order every tick so fluids and sand have zero bias
    uint lx = (tid & 7u) ^ ((tick * 3u) & 7u);
    uint lz = (tid >> 3) ^ ((tick * 5u) & 7u);
    int3 baseP = int3(bp << 3);

    static const int3 hDirs[4] = {
        int3(1, 0, 0), int3(-1, 0, 0), int3(0, 0, 1), int3(0, 0, -1)
    };
    static const int3 nDirs[6] = {
        int3(1, 0, 0), int3(-1, 0, 0), int3(0, 1, 0), int3(0, -1, 0), int3(0, 0, 1), int3(0, 0, -1)
    };

    // bottom-to-top pass for gravity, fluids, fire, and TNT fuse
    for (uint ly = 0u; ly < 8u; ++ly) {
        int3 wp = baseP + int3(int(lx), int(ly), int(lz));
        uint v = readVoxelUAV(gBrickGrid, gBrickData, wp);
        uint mat = voxelMat(v);
        if (mat == MAT_AIR || !isMatDynamic(mat)) continue;

        uint var = voxelVar(v);
        uint rng = pcgHash(uint(wp.x) + pcgHash(uint(wp.y) + pcgHash(uint(wp.z) + tick * 1664525u)));
        uint dStart = rng & 3u;

        if (mat == MAT_SAND || mat == MAT_RUBBLE) {
            if (wp.y <= 1) continue;
            int3 downP = wp + int3(0, -1, 0);
            uint dv = readVoxelUAV(gBrickGrid, gBrickData, downP);
            uint dm = voxelMat(dv);
            if (dm == MAT_AIR || dm == MAT_FIRE) {
                moveVoxel(wp, 0u, downP, v);
                continue;
            }
            if (dm == MAT_WATER) {
                moveVoxel(wp, dv, downP, v);
                continue;
            }
            // diagonal slide down for natural repose piles
            for (uint k = 0u; k < 4u; ++k) {
                int3 dp = wp + hDirs[(dStart + k) & 3u] + int3(0, -1, 0);
                if (!inWorld(dp)) continue;
                uint sv = readVoxelUAV(gBrickGrid, gBrickData, dp);
                uint sm = voxelMat(sv);
                if (sm == MAT_AIR || sm == MAT_WATER || sm == MAT_FIRE) {
                    moveVoxel(wp, (sm == MAT_WATER) ? sv : 0u, dp, v);
                    break;
                }
            }
        } else if (mat == MAT_WATER) {
            // check immediate neighbors for lava -> obsidian + steam, or fire -> extinguish
            bool reacted = false;
            [unroll]
            for (uint k = 0u; k < 6u; ++k) {
                int3 np = wp + nDirs[k];
                if (!inWorld(np)) continue;
                uint nv = readVoxelUAV(gBrickGrid, gBrickData, np);
                uint nm = voxelMat(nv);
                if (nm == MAT_LAVA) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        np, packVoxel(MAT_OBSIDIAN, rng & 7u), 5u);
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        wp, 0u, 5u);
                    if (rand01(rng) < 0.35) {
                        emitSimParticle(float3(np) + float3(0.5, 1.2, 0.5),
                            float3(rand01(rng) - 0.5, 1.4 + rand01(rng), rand01(rng) - 0.5) * 6.0,
                            1.4 + rand01(rng), 1.0, packVoxel(MAT_WATER, 0u), 2u, rng);
                    }
                    reacted = true;
                    break;
                } else if (nm == MAT_FIRE) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        np, 0u, 4u);
                }
            }
            if (reacted) continue;
            if (wp.y <= 1) continue;

            int3 downP = wp + int3(0, -1, 0);
            uint dm = voxelMat(readVoxelUAV(gBrickGrid, gBrickData, downP));
            if (dm == MAT_AIR || dm == MAT_FIRE) {
                moveVoxel(wp, 0u, downP, v);
                continue;
            }
            // try diagonal down first
            bool moved = false;
            for (uint k = 0u; k < 4u; ++k) {
                int3 dp = wp + hDirs[(dStart + k) & 3u] + int3(0, -1, 0);
                if (!inWorld(dp)) continue;
                if (voxelMat(readVoxelUAV(gBrickGrid, gBrickData, dp)) == MAT_AIR) {
                    moveVoxel(wp, 0u, dp, v);
                    moved = true;
                    break;
                }
            }
            if (moved) continue;
            // horizontal spread - try up to 2 steps away so pools level out briskly
            for (uint k = 0u; k < 4u; ++k) {
                int3 dir = hDirs[(dStart + k) & 3u];
                int3 hp = wp + dir;
                if (!inWorld(hp)) continue;
                if (voxelMat(readVoxelUAV(gBrickGrid, gBrickData, hp)) == MAT_AIR) {
                    moveVoxel(wp, 0u, hp, v);
                    break;
                }
            }
        } else if (mat == MAT_LAVA) {
            // viscous lava updates slower than water
            if (((tick + rng) & 3u) != 0u) {
                wakeBrickAndNeighbors(gBrickDirty, bp, 3u);
                continue;
            }
            // react with water, ignite wood/foliage, trigger TNT
            bool turnedObs = false;
            [unroll]
            for (uint k = 0u; k < 6u; ++k) {
                int3 np = wp + nDirs[k];
                if (!inWorld(np)) continue;
                uint nm = voxelMat(readVoxelUAV(gBrickGrid, gBrickData, np));
                if (nm == MAT_WATER) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        wp, packVoxel(MAT_OBSIDIAN, rng & 7u), 5u);
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        np, 0u, 5u);
                    turnedObs = true;
                    break;
                } else if ((nm == MAT_WOOD || nm == MAT_FOLIAGE) && rand01(rng) < 0.25) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        np, packVoxel(MAT_FIRE, 12u), 6u);
                } else if (nm == MAT_TNT) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        np, packVoxel(MAT_TNT, 2u), 6u);
                }
            }
            if (turnedObs || wp.y <= 1) continue;

            int3 downP = wp + int3(0, -1, 0);
            if (voxelMat(readVoxelUAV(gBrickGrid, gBrickData, downP)) == MAT_AIR) {
                moveVoxel(wp, 0u, downP, v);
                continue;
            }
            for (uint k = 0u; k < 4u; ++k) {
                int3 hp = wp + hDirs[(dStart + k) & 3u];
                if (!inWorld(hp)) continue;
                if (voxelMat(readVoxelUAV(gBrickGrid, gBrickData, hp)) == MAT_AIR) {
                    moveVoxel(wp, 0u, hp, v);
                    break;
                }
            }
        } else if (mat == MAT_FIRE) {
            // spread fire to wood/foliage and ignite TNT
            bool nearFuel = false;
            [unroll]
            for (uint k = 0u; k < 6u; ++k) {
                int3 np = wp + nDirs[k];
                if (!inWorld(np)) continue;
                uint nm = voxelMat(readVoxelUAV(gBrickGrid, gBrickData, np));
                if (nm == MAT_WOOD || nm == MAT_FOLIAGE) {
                    nearFuel = true;
                    if (rand01(rng) < 0.045) {
                        writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                            np, packVoxel(MAT_FIRE, 13u), 6u);
                        gAllocState.Store(STATE_COLLAPSE_TRIG, 1u);
                    }
                } else if (nm == MAT_TNT) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        np, packVoxel(MAT_TNT, 2u), 6u);
                } else if (nm == MAT_METAL || nm == MAT_LAVA) {
                    // braziers keep fire alive permanently
                    nearFuel = true;
                }
            }

            // rising ember spark
            if (rand01(rng) < 0.015) {
                emitSimParticle(float3(wp) + float3(0.5, 1.0, 0.5),
                    float3((rand01(rng) - 0.5) * 4.0, 5.0 + rand01(rng) * 6.0, (rand01(rng) - 0.5) * 4.0),
                    0.8 + rand01(rng) * 0.9, 0.45, packVoxel(MAT_FIRE, 14u), 1u, rng);
            }

            if (nearFuel) {
                // flicker upward occasionally
                int3 upP = wp + int3(0, 1, 0);
                if (inWorld(upP) && rand01(rng) < 0.25 && voxelMat(readVoxelUAV(gBrickGrid, gBrickData, upP)) == MAT_AIR) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        upP, packVoxel(MAT_FIRE, 4u), 5u);
                }
                wakeBrickAndNeighbors(gBrickDirty, bp, 4u);
            } else {
                // burn out when no fuel nearby
                if (var <= 1u) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState, wp, 0u, 4u);
                } else if ((tick & 1u) == 0u) {
                    writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                        wp, packVoxel(MAT_FIRE, var - 1u), 5u);
                } else {
                    wakeBrickAndNeighbors(gBrickDirty, bp, 4u);
                }
            }
        } else if (mat == MAT_TNT) {
            if (var == 0u) continue; // unarmed TNT stays quiet
            if (var <= 1u) {
                // detonate TNT and push large blast into queue
                writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState, wp, 0u, 6u);
                uint slot = 0u;
                gAllocState.InterlockedAdd(STATE_BLAST_CNT, 1u, slot);
                if (slot < MAX_BLASTS) {
                    BlastEvent ev;
                    ev.posRadius = float4(float3(wp) + 0.5, 14.0);
                    ev.dirParams = float4(0.0, 1.0, 0.0, 1.5);
                    ev.info = uint4(0u, 0u, 0u, 0u);
                    gBlastQueue[slot] = ev;
                }
            } else if ((tick % 3u) == 0u) {
                writeVoxelSafe(gBrickGrid, gBrickData, gBrickSubMask, gMacroGrid, gBrickDirty, gAllocState,
                    wp, packVoxel(MAT_TNT, var - 1u), 6u);
                if (rand01(rng) < 0.25) {
                    emitSimParticle(float3(wp) + float3(0.5, 1.0, 0.5),
                        float3((rand01(rng) - 0.5) * 6.0, 8.0 + rand01(rng) * 5.0, (rand01(rng) - 0.5) * 6.0),
                        0.45, 0.5, packVoxel(MAT_FIRE, 15u), 1u, rng);
                }
            } else {
                wakeBrickAndNeighbors(gBrickDirty, bp, 6u);
            }
        }
    }
}
