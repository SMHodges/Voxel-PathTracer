// GPU structural support flood-fill and cascading collapse of severed structures

#include "voxel_common.hlsli"

PUSH_CONST(gPC);

BIND_CBV(FrameCB, gCB);
BIND_SRV_BUF_0(ByteAddressBuffer, gSupportSrc);

BIND_UAV_BUF_0(RWByteAddressBuffer, gBrickGrid);
BIND_UAV_BUF_1(RWByteAddressBuffer, gBrickData);
BIND_UAV_BUF_2(RWByteAddressBuffer, gBrickSubMask);
BIND_UAV_BUF_3(RWByteAddressBuffer, gMacroGrid);
BIND_UAV_BUF_4(RWByteAddressBuffer, gBrickDirty);
BIND_UAV_BUF_5(RWByteAddressBuffer, gAllocState);
BIND_UAV_BUF_6(RWByteAddressBuffer, gSupportDst);
BIND_UAV_BUF_7(RWStructuredBuffer<Particle>, gParticles);

uint readSupByte(ByteAddressBuffer buf, uint idx) {
    uint w = buf.Load((idx & ~3u));
    return (w >> ((idx & 3u) * 8u)) & 0xFFu;
}

void writeSupByte(RWByteAddressBuffer buf, uint idx, uint val) {
    uint off = idx & ~3u;
    uint shift = (idx & 3u) * 8u;
    uint mask = ~(0xFFu << shift);
    uint ins = (val & 0xFFu) << shift;
    uint cur = buf.Load(off);
    for (uint i = 0u; i < 12u; ++i) {
        uint nxt = (cur & mask) | ins;
        if (nxt == cur) break;
        uint prev = 0u;
        buf.InterlockedCompareExchange(off, cur, nxt, prev);
        if (prev == cur) break;
        cur = prev;
    }
}

// mode 0 - seed 128x64x128 support grid (4x4x4 voxel blocks) from brickmap
// bit 7 = has structural material, bits 0..6 = support strength 0..127
void runSeed(uint3 sp) {
    if (sp.x >= SUP_X || sp.y >= SUP_Y || sp.z >= SUP_Z) return;
    uint3 bp = sp >> 1;
    uint entry = gBrickGrid.Load(brickIndex(bp) * 4u);
    uint poolPlus1 = entry & BRICK_POOL_MASK;
    uint outByte = 0u;

    if (poolPlus1 != 0u) {
        uint poolIdx = poolPlus1 - 1u;
        uint3 baseLv = (sp & 1u) * 4u;
        bool hasStruct = false;
        [loop]
        for (uint dz = 0u; dz < 4u && !hasStruct; ++dz) {
            for (uint dy = 0u; dy < 4u && !hasStruct; ++dy) {
                uint li = localVoxelIndex(uint3(baseLv.x, baseLv.y + dy, baseLv.z + dz));
                uint word = gBrickData.Load((poolIdx << 9) + (li & ~3u));
                if (word == 0u) continue;
                [unroll]
                for (uint dx = 0u; dx < 4u; ++dx) {
                    uint mat = voxelMat((word >> (dx * 8u)) & 0xFFu);
                    if (isMatStructural(mat)) {
                        hasStruct = true;
                        break;
                    }
                }
            }
        }
        if (hasStruct) {
            // anchor ground bedrock (y < 24) and upper mountain roof in cavern mode (y >= 160)
            bool cavRoof = ((gCB.sceneAndFlags.z & FLAG_CAVERN_MODE) != 0u) && (sp.y >= 40u);
            uint strength = (sp.y <= 5u || cavRoof) ? 127u : 0u;
            outByte = 0x80u | strength;
        }
    }
    writeSupByte(gSupportDst, supportIndex(sp), outByte);
}

// mode 1 - single relaxation hop from gSupportSrc -> gSupportDst
void runRelax(uint3 sp) {
    if (sp.x >= SUP_X || sp.y >= SUP_Y || sp.z >= SUP_Z) return;
    uint idx = supportIndex(sp);
    uint cur = readSupByte(gSupportSrc, idx);
    if ((cur & 0x80u) == 0u) {
        writeSupByte(gSupportDst, idx, 0u);
        return;
    }

    uint best = cur & 0x7Fu;
    if (sp.y > 0u) {
        uint b = readSupByte(gSupportSrc, supportIndex(sp - uint3(0u, 1u, 0u))) & 0x7Fu;
        if (b > 1u) best = max(best, b - 1u);
    }
    if (sp.y + 1u < SUP_Y) {
        uint u = readSupByte(gSupportSrc, supportIndex(sp + uint3(0u, 1u, 0u))) & 0x7Fu;
        if (u > 8u) best = max(best, u - 8u);
    }
    if (sp.x > 0u) {
        uint n = readSupByte(gSupportSrc, supportIndex(sp - uint3(1u, 0u, 0u))) & 0x7Fu;
        if (n > 3u) best = max(best, n - 3u);
    }
    if (sp.x + 1u < SUP_X) {
        uint n = readSupByte(gSupportSrc, supportIndex(sp + uint3(1u, 0u, 0u))) & 0x7Fu;
        if (n > 3u) best = max(best, n - 3u);
    }
    if (sp.z > 0u) {
        uint n = readSupByte(gSupportSrc, supportIndex(sp - uint3(0u, 0u, 1u))) & 0x7Fu;
        if (n > 3u) best = max(best, n - 3u);
    }
    if (sp.z + 1u < SUP_Z) {
        uint n = readSupByte(gSupportSrc, supportIndex(sp + uint3(0u, 0u, 1u))) & 0x7Fu;
        if (n > 3u) best = max(best, n - 3u);
    }
    writeSupByte(gSupportDst, idx, 0x80u | best);
}

// mode 2 - convert unsupported structural blocks into falling rubble and debris particles
void runFracture(uint3 sp) {
    if (sp.x >= SUP_X || sp.y >= SUP_Y || sp.z >= SUP_Z) return;
    uint cur = readSupByte(gSupportSrc, supportIndex(sp));
    if (cur != 0x80u) return; // either empty or supported (strength > 0)

    uint3 bp = sp >> 1;
    uint entry = gBrickGrid.Load(brickIndex(bp) * 4u);
    uint poolPlus1 = entry & BRICK_POOL_MASK;
    if (poolPlus1 == 0u) return;
    uint poolIdx = poolPlus1 - 1u;

    uint3 baseLv = (sp & 1u) * 4u;
    int3 baseWp = int3(bp * 8u + baseLv);
    uint rng = pcgHash(sp.x + pcgHash(sp.y + pcgHash(sp.z + gCB.dimsAndFrame.z * 733u)));

    for (uint dz = 0u; dz < 4u; ++dz) {
        for (uint dy = 0u; dy < 4u; ++dy) {
            for (uint dx = 0u; dx < 4u; ++dx) {
                uint3 lv = baseLv + uint3(dx, dy, dz);
                uint li = localVoxelIndex(lv);
                uint word = gBrickData.Load((poolIdx << 9) + (li & ~3u));
                uint vb = (word >> ((li & 3u) * 8u)) & 0xFFu;
                uint mat = voxelMat(vb);
                if (!isMatStructural(mat)) continue;

                int3 wp = baseWp + int3(int(dx), int(dy), int(dz));
                if (rand01(rng) < 0.06) {
                    // launch chunk as dynamic falling debris particle
                    writeVoxelToPool(gBrickData, poolIdx, lv, 0u);
                    uint slot = 0u;
                    gAllocState.InterlockedAdd(STATE_PARTICLE_CNT, 1u, slot);
                    Particle pt;
                    pt.posLife = float4(float3(wp) + 0.5, 3.0 + rand01(rng) * 2.0);
                    pt.velSize = float4((rand01(rng) - 0.5) * 9.0, -2.0 - rand01(rng) * 6.0, (rand01(rng) - 0.5) * 9.0, 0.9);
                    pt.meta = uint4(packVoxel(MAT_RUBBLE, voxelVar(vb)), 0u, rng, 0u);
                    gParticles[slot % MAX_PARTICLES] = pt;
                } else {
                    writeVoxelToPool(gBrickData, poolIdx, lv, packVoxel(MAT_RUBBLE, voxelVar(vb)));
                }
            }
        }
    }
    wakeBrickAndNeighbors(gBrickDirty, bp, 6u);
}

[numthreads(4, 4, 4)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint mode = gPC.p0.x;
    if (mode == 0u) {
        if (all(dtId == uint3(0u, 0u, 0u))) {
            gAllocState.Store(STATE_COLLAPSE_TRIG, 0u);
        }
        runSeed(dtId);
    } else if (mode == 1u) {
        runRelax(dtId);
    } else if (mode == 2u) {
        runFracture(dtId);
    }
}
