// build 8-parity active brick lists + dirty-accel list + indirect dispatch args

#include "voxel_common.hlsli"

PUSH_CONST(gPC);

BIND_UAV_BUF_0(RWByteAddressBuffer, gBrickGrid);
BIND_UAV_BUF_1(RWByteAddressBuffer, gBrickDirty);
BIND_UAV_BUF_2(RWByteAddressBuffer, gAllocState);
BIND_UAV_BUF_3(RWByteAddressBuffer, gActiveBricks);
BIND_UAV_BUF_4(RWByteAddressBuffer, gIndirectArgs);

// slot 8 in gIndirectArgs (byte offset 96) holds {dirtyAccelCount, 1, 1}
// dirty accel brick indices are appended after the 8 parity lists in gActiveBricks
static const uint ACCEL_LIST_OFFSET = 8u * MAX_ACTIVE_PER_PARITY;

[numthreads(64, 1, 1)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint mode = gPC.p0.x;
    if (mode == 0u) {
        // clear 8 sim parity indirect args + 1 dirty-accel indirect arg
        if (dtId.x < 9u) {
            gIndirectArgs.Store3(dtId.x * 12u, uint3(0u, 1u, 1u));
        }
        if (dtId.x == 0u) {
            gAllocState.Store(STATE_ACTIVE_COUNT, 0u);
        }
        return;
    }

    uint bIdx = dtId.x;
    if (bIdx >= GRID_TOTAL) return;

    uint dirty = gBrickDirty.Load(bIdx * 4u);
    if (dirty == 0u) return;

    // mode 2 scans only dirty-accel bricks after simulation without touching sleep counters
    if (mode == 2u) {
        if ((dirty & DIRTY_ACCEL_BIT) != 0u) {
            uint aSlot = 0u;
            gIndirectArgs.InterlockedAdd(8u * 12u, 1u, aSlot);
            if (aSlot < GRID_TOTAL) {
                gActiveBricks.Store((ACCEL_LIST_OFFSET + aSlot) * 4u, bIdx);
            }
        }
        return;
    }

    uint sleepCnt = dirty & DIRTY_SLEEP_MASK;
    if (sleepCnt == 0u) return;

    uint entry = gBrickGrid.Load(bIdx * 4u);
    if ((entry & BRICK_POOL_MASK) == 0u) {
        gBrickDirty.Store(bIdx * 4u, dirty & ~DIRTY_SLEEP_MASK);
        return;
    }

    uint3 bp = brickCoordFromIndex(bIdx);
    uint parity = (bp.x & 1u) | ((bp.y & 1u) << 1) | ((bp.z & 1u) << 2);

    uint slot = 0u;
    gIndirectArgs.InterlockedAdd(parity * 12u, 1u, slot);
    if (slot < MAX_ACTIVE_PER_PARITY) {
        gActiveBricks.Store((parity * MAX_ACTIVE_PER_PARITY + slot) * 4u, bIdx);
    }
    gAllocState.InterlockedAdd(STATE_ACTIVE_COUNT, 1u);

    uint nextDirty = (sleepCnt - 1u) | (dirty & DIRTY_ACCEL_BIT);
    gBrickDirty.Store(bIdx * 4u, nextDirty);
}
