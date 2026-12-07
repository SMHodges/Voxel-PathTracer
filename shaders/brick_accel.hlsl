// brick acceleration rebuild - tight sub-brick masks, empty reclamation, macroGrid, emissive light list

#include "voxel_common.hlsli"

PUSH_CONST(gPC);

BIND_CBV(FrameCB, gCB);
BIND_SRV_BUF_0(ByteAddressBuffer, gDirtyAccelList);
BIND_UAV_BUF_0(RWByteAddressBuffer, gBrickGrid);
BIND_UAV_BUF_1(RWByteAddressBuffer, gBrickData);
BIND_UAV_BUF_2(RWByteAddressBuffer, gBrickSubMask);
BIND_UAV_BUF_3(RWByteAddressBuffer, gMacroGrid);
BIND_UAV_BUF_4(RWByteAddressBuffer, gBrickDirty);
BIND_UAV_BUF_5(RWByteAddressBuffer, gAllocState);
BIND_UAV_BUF_6(RWStructuredBuffer<EmissiveLight>, gEmissiveLights);

groupshared uint sSubLo;
groupshared uint sSubHi;
groupshared uint sFlags;
groupshared uint sVoxCnt;
groupshared uint sMacroLo;
groupshared uint sMacroHi;
groupshared uint sAllocCnt;
groupshared uint sGroupVoxCnt;

// mode 0 - update dirty bricks (or all bricks when gPC.p0.y == 1)
// dispatch (GRID_TOTAL, 1, 1) with 64 threads/group
void runBrickMaskUpdate(uint bIdx, uint tid, bool fullRebuild) {
    uint dirty = gBrickDirty.Load(bIdx * 4u);
    if (!fullRebuild && (dirty & DIRTY_ACCEL_BIT) == 0u) return;

    uint entry = gBrickGrid.Load(bIdx * 4u);
    uint poolPlus1 = entry & BRICK_POOL_MASK;
    if (poolPlus1 == 0u) {
        if (tid == 0u) {
            gBrickDirty.Store(bIdx * 4u, dirty & ~DIRTY_ACCEL_BIT);
        }
        return;
    }

    if (tid == 0u) {
        sSubLo = 0u;
        sSubHi = 0u;
        sFlags = 0u;
        sVoxCnt = 0u;
    }
    GroupMemoryBarrierWithGroupSync();

    uint poolIdx = poolPlus1 - 1u;
    uint ly = tid & 7u;
    uint lz = tid >> 3;
    uint2 words = gBrickData.Load2((poolIdx << 9) + tid * 8u);

    uint localLo = 0u;
    uint localHi = 0u;
    uint localFlags = 0u;
    uint localCnt = 0u;

    [unroll]
    for (uint lx = 0u; lx < 8u; ++lx) {
        uint w = (lx < 4u) ? words.x : words.y;
        uint v = (w >> ((lx & 3u) * 8u)) & 0xFFu;
        uint mat = voxelMat(v);
        if (mat != MAT_AIR) {
            localCnt++;
            uint sb = subBlockBitIndex(uint3(lx, ly, lz));
            if (sb < 32u) localLo |= (1u << sb);
            else localHi |= (1u << (sb - 32u));

            if (isMatTransmissive(mat)) localFlags |= BRICK_FLAG_TRANS;
            else localFlags |= BRICK_FLAG_OPAQUE;
            if (isMatEmissive(mat)) localFlags |= BRICK_FLAG_EMISSIVE;
        }
    }

    if (localLo != 0u) InterlockedOr(sSubLo, localLo);
    if (localHi != 0u) InterlockedOr(sSubHi, localHi);
    if (localFlags != 0u) InterlockedOr(sFlags, localFlags);
    if (localCnt != 0u) InterlockedAdd(sVoxCnt, localCnt);
    GroupMemoryBarrierWithGroupSync();

    if (tid == 0u) {
        if (sVoxCnt == 0u) {
            // reclaim completely empty brick back to freeStack
            gBrickGrid.Store(bIdx * 4u, 0u);
            gBrickSubMask.Store2(poolIdx * 8u, uint2(0u, 0u));
            uint fIdx = 0u;
            gAllocState.InterlockedAdd(STATE_FREE_TOP, 1u, fIdx);
            if (fIdx < MAX_BRICKS) {
                gAllocState.Store(STATE_FREE_STACK_OFF + fIdx * 4u, poolIdx);
            }
            gBrickDirty.Store(bIdx * 4u, 0u);
        } else {
            gBrickSubMask.Store2(poolIdx * 8u, uint2(sSubLo, sSubHi));
            gBrickGrid.Store(bIdx * 4u, (poolIdx + 1u) | sFlags);
            gBrickDirty.Store(bIdx * 4u, dirty & ~DIRTY_ACCEL_BIT);
        }
    }
}

// mode 1 - rebuild 16x8x16 macroGrid, drain orphanStack, gather emissive light list and stats
// dispatch (MACRO_TOTAL, 1, 1) with 64 threads/group
void runMacroAndLights(uint mIdx, uint tid) {
    if (tid == 0u) {
        sMacroLo = 0u;
        sMacroHi = 0u;
        sAllocCnt = 0u;
        sGroupVoxCnt = 0u;
    }
    GroupMemoryBarrierWithGroupSync();

    uint mx = mIdx & 15u;
    uint my = (mIdx >> 4) & 7u;
    uint mz = mIdx >> 7;

    uint lbx = tid & 3u;
    uint lby = (tid >> 2) & 3u;
    uint lbz = (tid >> 4) & 3u;
    uint3 bp = uint3(mx * 4u + lbx, my * 4u + lby, mz * 4u + lbz);
    uint bIdx = brickIndex(bp);

    uint entry = gBrickGrid.Load(bIdx * 4u);
    uint poolPlus1 = entry & BRICK_POOL_MASK;

    if (poolPlus1 != 0u) {
        if (tid < 32u) InterlockedOr(sMacroLo, 1u << tid);
        else InterlockedOr(sMacroHi, 1u << (tid - 32u));
        InterlockedAdd(sAllocCnt, 1u);

        uint poolIdx = poolPlus1 - 1u;
        uint2 sub = gBrickSubMask.Load2(poolIdx * 8u);
        uint approx = (countbits(sub.x) + countbits(sub.y)) * 6u;
        InterlockedAdd(sGroupVoxCnt, approx);

        if ((entry & BRICK_FLAG_EMISSIVE) != 0u) {
            // scan brick for emissive centroid and average radiance
            float3 posSum = float3(0.0, 0.0, 0.0);
            float3 radSum = float3(0.0, 0.0, 0.0);
            uint eCnt = 0u;
            [loop]
            for (uint wIdx = 0u; wIdx < 128u; wIdx += 2u) {
                uint w = gBrickData.Load((poolIdx << 9) + wIdx * 4u);
                if (w == 0u) continue;
                [unroll]
                for (uint c = 0u; c < 4u; ++c) {
                    uint vb = (w >> (c * 8u)) & 0xFFu;
                    uint mat = voxelMat(vb);
                    if (isMatEmissive(mat)) {
                        uint li = wIdx * 4u + c;
                        uint3 lv = uint3(li & 7u, (li >> 3) & 7u, li >> 6);
                        int3 wp = int3(bp * 8u + lv);
                        float3 fwp = float3(wp) + 0.5;
                        VoxelMat vm = evalMaterial(vb, wp, fwp, float3(0.0, 1.0, 0.0), gCB.camForward.w);
                        posSum += fwp;
                        radSum += vm.emissive;
                        eCnt++;
                    }
                }
            }
            if (eCnt > 0u) {
                float3 avgPos = posSum / float(eCnt);
                float3 avgRad = radSum / float(eCnt);
                // boost emissive light flux so crystals and lava cast rich GI without clipping surface albedo
                float3 lightRad = avgRad * 2.2;
                float power = luminance(lightRad) * float(eCnt) * 2.0;
                uint lSlot = 0u;
                gAllocState.InterlockedAdd(STATE_EMISSIVE_CNT, 1u, lSlot);
                if (lSlot < MAX_EMISSIVE_LIGHTS) {
                    EmissiveLight el;
                    el.posRadius = float4(avgPos, clamp(sqrt(float(eCnt)) * 0.95, 1.4, 4.8));
                    el.colorPower = float4(lightRad, power);
                    gEmissiveLights[lSlot] = el;
                }
            }
        }
    }
    GroupMemoryBarrierWithGroupSync();

    if (tid == 0u) {
        gMacroGrid.Store2(mIdx * 8u, uint2(sMacroLo, sMacroHi));
        if (sAllocCnt > 0u) gAllocState.InterlockedAdd(STATE_ALLOC_COUNT, sAllocCnt);
        if (sGroupVoxCnt > 0u) gAllocState.InterlockedAdd(STATE_VOXEL_COUNT, sGroupVoxCnt);
    }

    // group 0 drains any race-orphaned brick pool slots back to freeStack
    if (mIdx == 0u && tid == 0u) {
        uint oTop = gAllocState.Load(STATE_ORPHAN_TOP);
        if (oTop > 0u) {
            uint n = min(oTop, 64u);
            for (uint i = 0u; i < n; ++i) {
                uint slot = gAllocState.Load(STATE_ORPHAN_STACK_OFF + i * 4u);
                uint fIdx = 0u;
                gAllocState.InterlockedAdd(STATE_FREE_TOP, 1u, fIdx);
                if (fIdx < MAX_BRICKS) {
                    gAllocState.Store(STATE_FREE_STACK_OFF + fIdx * 4u, slot);
                }
            }
            gAllocState.Store(STATE_ORPHAN_TOP, 0u);
        }
    }
}

[numthreads(64, 1, 1)]
void main(uint3 gId : SV_GroupID, uint3 gtId : SV_GroupThreadID) {
    uint mode = gPC.p0.x;
    if (mode == 0u) {
        if (gId.x < GRID_TOTAL) {
            runBrickMaskUpdate(gId.x, gtId.x, gPC.p0.y != 0u);
        }
    } else if (mode == 4u) {
        // indirect dirty-only brick mask update
        uint bIdx = gDirtyAccelList.Load((8u * MAX_ACTIVE_PER_PARITY + gId.x) * 4u);
        if (bIdx < GRID_TOTAL) {
            runBrickMaskUpdate(bIdx, gtId.x, false);
        }
    } else if (mode == 1u) {
        if (gId.x < MACRO_TOTAL) {
            runMacroAndLights(gId.x, gtId.x);
        }
    } else if (mode == 2u) {
        // zero per-frame stat accumulators before mode 1
        if (gId.x == 0u && gtId.x == 0u) {
            gAllocState.Store(STATE_ALLOC_COUNT, 0u);
            gAllocState.Store(STATE_EMISSIVE_CNT, 0u);
            gAllocState.Store(STATE_VOXEL_COUNT, 0u);
        }
    } else if (mode == 3u) {
        // full world reset before scene_gen
        uint idx = gId.x * 64u + gtId.x;
        if (idx == 0u) {
            for (uint k = 0u; k < 16u; ++k) gAllocState.Store(k * 4u, 0u);
        }
        if (idx < GRID_TOTAL) {
            gBrickGrid.Store(idx * 4u, 0u);
            gBrickDirty.Store(idx * 4u, 0u);
        }
        if (idx < MACRO_TOTAL) {
            gMacroGrid.Store2(idx * 8u, uint2(0u, 0u));
        }
        if (idx < MAX_BRICKS) {
            gBrickSubMask.Store2(idx * 8u, uint2(0u, 0u));
        }
    }
}
