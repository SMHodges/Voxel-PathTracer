#ifndef VOXEL_COMMON_HLSLI
#define VOXEL_COMMON_HLSLI

#include "common.hlsli"

// brickGrid flag bits in upper 8 bits of each brick entry
static const uint BRICK_POOL_MASK    = 0x00FFFFFFu;
static const uint BRICK_FLAG_OPAQUE  = 1u << 24;
static const uint BRICK_FLAG_TRANS   = 1u << 25;
static const uint BRICK_FLAG_EMISSIVE = 1u << 26;

// brickDirty flags
static const uint DIRTY_SLEEP_MASK   = 0x000000FFu;
static const uint DIRTY_ACCEL_BIT    = 1u << 8;

// byte offsets inside brickAllocState buffer (header = 64 bytes, freeStack at 64, orphanStack after)
static const uint STATE_BUMP_COUNT    = 0u;
static const uint STATE_FREE_TOP      = 4u;
static const uint STATE_ALLOC_COUNT   = 8u;
static const uint STATE_ACTIVE_COUNT  = 12u;
static const uint STATE_EMISSIVE_CNT  = 16u;
static const uint STATE_PARTICLE_CNT  = 20u;
static const uint STATE_BLAST_CNT     = 24u;
static const uint STATE_NAN_CNT       = 28u;
static const uint STATE_RAYPICK_X     = 32u;
static const uint STATE_RAYPICK_Y     = 36u;
static const uint STATE_RAYPICK_Z     = 40u;
static const uint STATE_RAYPICK_MAT   = 44u;
static const uint STATE_COLLAPSE_TRIG = 48u;
static const uint STATE_VOXEL_COUNT   = 52u;
static const uint STATE_ORPHAN_TOP    = 56u;
static const uint STATE_FREE_STACK_OFF   = 64u;
static const uint STATE_ORPHAN_STACK_OFF = 64u + MAX_BRICKS * 4u;

uint packVoxel(uint mat, uint var) {
    return (mat & 0xFu) | ((var & 0xFu) << 4);
}

uint voxelMat(uint v) { return v & 0xFu; }
uint voxelVar(uint v) { return (v >> 4) & 0xFu; }

bool inWorld(int3 p) {
    return all(p >= int3(0, 0, 0)) && all(p < int3(WORLD_X, WORLD_Y, WORLD_Z));
}

uint brickIndex(uint3 bp) {
    return bp.x + bp.y * GRID_X + bp.z * (GRID_X * GRID_Y);
}

uint3 brickCoordFromIndex(uint idx) {
    uint bx = idx & 63u;
    uint by = (idx >> 6) & 31u;
    uint bz = idx >> 11;
    return uint3(bx, by, bz);
}

uint macroIndex(uint3 mp) {
    return mp.x + mp.y * MACRO_X + mp.z * (MACRO_X * MACRO_Y);
}

uint supportIndex(uint3 sp) {
    return sp.x + sp.y * SUP_X + sp.z * (SUP_X * SUP_Y);
}

uint localVoxelIndex(uint3 lv) {
    return lv.x + (lv.y << 3) + (lv.z << 6);
}

uint subBlockBitIndex(uint3 lv) {
    uint3 s = lv >> 1;
    return s.x + (s.y << 2) + (s.z << 4);
}

uint macroBrickBitIndex(uint3 bp) {
    uint3 lb = bp & 3u;
    return lb.x + (lb.y << 2) + (lb.z << 4);
}

bool isMatStructural(uint mat) {
    return mat == MAT_STONE || mat == MAT_BRICK || mat == MAT_MOSS || mat == MAT_WOOD
        || mat == MAT_GLASS || mat == MAT_TNT || mat == MAT_CRYSTAL
        || mat == MAT_OBSIDIAN || mat == MAT_METAL || mat == MAT_FOLIAGE;
}

bool isMatDynamic(uint mat) {
    return mat == MAT_SAND || mat == MAT_RUBBLE || mat == MAT_WATER
        || mat == MAT_LAVA || mat == MAT_FIRE || mat == MAT_TNT;
}

bool isMatEmissive(uint mat) {
    return mat == MAT_LAVA || mat == MAT_FIRE || mat == MAT_CRYSTAL;
}

bool isMatTransmissive(uint mat) {
    return mat == MAT_WATER || mat == MAT_GLASS;
}

// read single voxel byte from read-only SRV buffers
uint readVoxelSRV(ByteAddressBuffer brickGrid, ByteAddressBuffer brickData, int3 p) {
    if (!inWorld(p)) return 0u;
    uint3 up = uint3(p);
    uint entry = brickGrid.Load(brickIndex(up >> 3) * 4u);
    uint poolPlus1 = entry & BRICK_POOL_MASK;
    if (poolPlus1 == 0u) return 0u;
    uint poolIdx = poolPlus1 - 1u;
    uint li = localVoxelIndex(up & 7u);
    uint word = brickData.Load((poolIdx << 9) + (li & ~3u));
    return (word >> ((li & 3u) * 8u)) & 0xFFu;
}

// read single voxel byte from RW buffers
uint readVoxelUAV(RWByteAddressBuffer brickGrid, RWByteAddressBuffer brickData, int3 p) {
    if (!inWorld(p)) return 0u;
    uint3 up = uint3(p);
    uint entry = brickGrid.Load(brickIndex(up >> 3) * 4u);
    uint poolPlus1 = entry & BRICK_POOL_MASK;
    if (poolPlus1 == 0u) return 0u;
    uint poolIdx = poolPlus1 - 1u;
    uint li = localVoxelIndex(up & 7u);
    uint word = brickData.Load((poolIdx << 9) + (li & ~3u));
    return (word >> ((li & 3u) * 8u)) & 0xFFu;
}

// wait-free pool slot allocation using freeStack first then bump allocator
uint allocBrickSlot(RWByteAddressBuffer allocState) {
    // try popping from free stack cleanly
    for (uint attempt = 0; attempt < 4u; ++attempt) {
        uint top = allocState.Load(STATE_FREE_TOP);
        if (top == 0u) break;
        uint prev = 0u;
        allocState.InterlockedCompareExchange(STATE_FREE_TOP, top, top - 1u, prev);
        if (prev == top) {
            return allocState.Load(STATE_FREE_STACK_OFF + (top - 1u) * 4u);
        }
    }
    uint slot = 0u;
    allocState.InterlockedAdd(STATE_BUMP_COUNT, 1u, slot);
    if (slot >= MAX_BRICKS) {
        allocState.InterlockedAdd(STATE_BUMP_COUNT, 0xFFFFFFFFu);
        return 0xFFFFFFFFu;
    }
    return slot;
}

// ensure brick exists in brickGrid - returns poolIdx or 0xFFFFFFFF on pool full
uint ensureBrick(
    RWByteAddressBuffer brickGrid,
    RWByteAddressBuffer allocState,
    uint3 bp)
{
    uint bIdx = brickIndex(bp);
    uint cur = brickGrid.Load(bIdx * 4u);
    if ((cur & BRICK_POOL_MASK) != 0u) {
        return (cur & BRICK_POOL_MASK) - 1u;
    }
    uint slot = allocBrickSlot(allocState);
    if (slot == 0xFFFFFFFFu) return 0xFFFFFFFFu;

    uint desired = (slot + 1u) | BRICK_FLAG_OPAQUE;
    uint prev = 0u;
    brickGrid.InterlockedCompareExchange(bIdx * 4u, 0u, desired, prev);
    if (prev == 0u) {
        return slot;
    }
    // another thread allocated this brick first - return unused slot to orphan stack
    uint oIdx = 0u;
    allocState.InterlockedAdd(STATE_ORPHAN_TOP, 1u, oIdx);
    if (oIdx < MAX_BRICKS) {
        allocState.Store(STATE_ORPHAN_STACK_OFF + oIdx * 4u, slot);
    }
    return (prev & BRICK_POOL_MASK) - 1u;
}

// atomic byte write into a known allocated brick pool slot
void writeVoxelToPool(RWByteAddressBuffer brickData, uint poolIdx, uint3 lv, uint val) {
    uint li = localVoxelIndex(lv);
    uint byteOff = (poolIdx << 9) + (li & ~3u);
    uint shift = (li & 3u) * 8u;
    uint mask = ~(0xFFu << shift);
    uint ins = (val & 0xFFu) << shift;

    uint cur = brickData.Load(byteOff);
    for (uint iter = 0; iter < 16u; ++iter) {
        uint next = (cur & mask) | ins;
        if (next == cur) break;
        uint prev = 0u;
        brickData.InterlockedCompareExchange(byteOff, cur, next, prev);
        if (prev == cur) break;
        cur = prev;
    }
}

void wakeBrickAndNeighbors(RWByteAddressBuffer brickDirty, uint3 bp, uint sleepFrames) {
    uint val = sleepFrames | DIRTY_ACCEL_BIT;
    uint prev = 0u;
    brickDirty.InterlockedMax(brickIndex(bp) * 4u, val, prev);
    // wake immediate face neighbors so gravity and fluids cross brick borders seamlessly
    static const int3 offs[6] = {
        int3(-1, 0, 0), int3(1, 0, 0),
        int3(0, -1, 0), int3(0, 1, 0),
        int3(0, 0, -1), int3(0, 0, 1)
    };
    [unroll]
    for (uint i = 0; i < 6u; ++i) {
        int3 nb = int3(bp) + offs[i];
        if (all(nb >= 0) && all(nb < int3(GRID_X, GRID_Y, GRID_Z))) {
            brickDirty.InterlockedMax(brickIndex(uint3(nb)) * 4u, sleepFrames, prev);
        }
    }
}

// full safe voxel write updating brickGrid, sub-mask, macroGrid, and dirty flags
void writeVoxelSafe(
    RWByteAddressBuffer brickGrid,
    RWByteAddressBuffer brickData,
    RWByteAddressBuffer brickSubMask,
    RWByteAddressBuffer macroGrid,
    RWByteAddressBuffer brickDirty,
    RWByteAddressBuffer allocState,
    int3 p,
    uint val,
    uint sleepFrames)
{
    if (!inWorld(p)) return;
    uint3 up = uint3(p);
    uint3 bp = up >> 3;
    uint3 lv = up & 7u;
    uint bIdx = brickIndex(bp);

    if (voxelMat(val) == MAT_AIR) {
        uint cur = brickGrid.Load(bIdx * 4u);
        if ((cur & BRICK_POOL_MASK) == 0u) return;
        uint poolIdx = (cur & BRICK_POOL_MASK) - 1u;
        writeVoxelToPool(brickData, poolIdx, lv, 0u);
        wakeBrickAndNeighbors(brickDirty, bp, sleepFrames);
        return;
    }

    uint poolIdx = ensureBrick(brickGrid, allocState, bp);
    if (poolIdx == 0xFFFFFFFFu) return;

    writeVoxelToPool(brickData, poolIdx, lv, val);

    // immediately set sub-block bit and macro bit so rays see new voxels same frame
    uint sb = subBlockBitIndex(lv);
    uint subOff = poolIdx * 8u + ((sb >> 5) * 4u);
    brickSubMask.InterlockedOr(subOff, 1u << (sb & 31u));

    uint3 mp = bp >> 2;
    uint mb = macroBrickBitIndex(bp);
    uint macOff = macroIndex(mp) * 8u + ((mb >> 5) * 4u);
    macroGrid.InterlockedOr(macOff, 1u << (mb & 31u));

    wakeBrickAndNeighbors(brickDirty, bp, sleepFrames);
}

// PBR material properties derived procedurally per micro-voxel
struct VoxelMat {
    float3 albedo;
    float  roughness;
    float  metallic;
    float3 emissive;
    float  ior;
    float  transmissive;
};

VoxelMat evalMaterial(uint packedByte, int3 vp, float3 hitPos, float3 faceN, float timeSec) {
    uint mat = voxelMat(packedByte);
    uint var = voxelVar(packedByte);
    float h = hash31(vp);
    float vf = float(var) * (1.0 / 15.0);

    VoxelMat m;
    m.albedo = float3(0.5, 0.5, 0.5);
    m.roughness = 0.8;
    m.metallic = 0.0;
    m.emissive = float3(0.0, 0.0, 0.0);
    m.ior = 1.5;
    m.transmissive = 0.0;

    if (mat == MAT_STONE) {
        if (var < 8u) {
            // warm limestone and travertine
            float3 base = lerp(float3(0.46, 0.39, 0.31), float3(0.62, 0.54, 0.43), float(var) / 7.0);
            float grain = 0.88 + 0.24 * valueNoise3D(hitPos * 0.45);
            m.albedo = base * grain * (0.94 + 0.12 * h);
            m.roughness = 0.78 + 0.14 * h;
        } else {
            // dark canyon basalt and cavern slate
            float3 base = lerp(float3(0.09, 0.095, 0.115), float3(0.22, 0.21, 0.24), float(var - 8u) / 7.0);
            float grain = 0.85 + 0.30 * valueNoise3D(hitPos * 0.35);
            m.albedo = base * grain * (0.92 + 0.16 * h);
            m.roughness = 0.72 + 0.18 * h;
        }
    } else if (mat == MAT_BRICK) {
        // dressed masonry with mortar grooves
        int row = vp.y / 3;
        int col = (vp.x + vp.z + (row & 1) * 3) / 6;
        bool mortar = ((vp.y % 3) == 0) || (((vp.x + vp.z + (row & 1) * 3) % 6) == 0);
        float blockTint = hash31(int3(col, row, (vp.x ^ vp.z) >> 3));
        float3 brickCol = (var < 8u)
            ? lerp(float3(0.48, 0.37, 0.27), float3(0.60, 0.48, 0.35), blockTint)
            : lerp(float3(0.32, 0.19, 0.15), float3(0.46, 0.26, 0.19), blockTint);
        m.albedo = mortar ? brickCol * 0.55 : brickCol * (0.93 + 0.14 * h);
        m.roughness = mortar ? 0.92 : (0.72 + 0.14 * h);
    } else if (mat == MAT_MOSS) {
        float3 mossCol = lerp(float3(0.15, 0.29, 0.11), float3(0.28, 0.42, 0.16), vf);
        m.albedo = mossCol * (0.85 + 0.30 * h);
        m.roughness = 0.88;
    } else if (mat == MAT_WOOD) {
        float grain = valueNoise3D(float3(hitPos.x * 0.22, hitPos.y * 0.9, hitPos.z * 0.22));
        float3 woodCol = lerp(float3(0.34, 0.21, 0.11), float3(0.54, 0.35, 0.19), grain * 0.7 + vf * 0.3);
        m.albedo = woodCol * (0.90 + 0.18 * h);
        m.roughness = 0.62 + 0.16 * h;
    } else if (mat == MAT_SAND) {
        float3 sandCol = lerp(float3(0.68, 0.59, 0.42), float3(0.80, 0.70, 0.50), vf);
        m.albedo = sandCol * (0.90 + 0.20 * h);
        m.roughness = 0.86;
    } else if (mat == MAT_RUBBLE) {
        float3 rubCol = lerp(float3(0.32, 0.30, 0.28), float3(0.52, 0.47, 0.41), vf);
        m.albedo = rubCol * (0.86 + 0.28 * h);
        m.roughness = 0.92;
    } else if (mat == MAT_WATER) {
        m.albedo = float3(0.75, 0.92, 0.96);
        m.roughness = 0.03;
        m.ior = 1.333;
        m.transmissive = 1.0;
    } else if (mat == MAT_LAVA) {
        float3 lp = hitPos * 0.11 + float3(timeSec * 0.22, -timeSec * 0.12, timeSec * 0.18);
        float flow = valueNoise3D(lp) * 0.65 + valueNoise3D(lp * 2.15 + float3(7.3, 13.1, 5.7)) * 0.35;
        float crust = smoothstep(0.36, 0.64, flow);
        float pulse = 0.88 + 0.12 * sin(timeSec * 2.4 + flow * 10.0);
        m.albedo = lerp(float3(0.09, 0.03, 0.02), float3(0.05, 0.04, 0.045), crust);
        m.roughness = lerp(0.28, 0.82, crust);
        float hot = saturate(1.0 - flow * 1.45);
        float3 hotCol = lerp(float3(1.0, 0.14, 0.01), float3(1.0, 0.64, 0.08), hot * hot);
        m.emissive = hotCol * lerp(7.5, 0.12, crust) * pulse;
    } else if (mat == MAT_FIRE) {
        float flicker = 0.78 + 0.44 * valueNoise3D(hitPos * 0.55 + float3(0.0, -timeSec * 6.0, 0.0));
        float heat = saturate(vf * 0.7 + 0.3);
        m.albedo = float3(0.05, 0.02, 0.01);
        m.roughness = 0.9;
        m.emissive = lerp(float3(1.0, 0.22, 0.02), float3(1.0, 0.76, 0.22), heat) * (6.5 + 6.5 * heat) * flicker;
    } else if (mat == MAT_GLASS) {
        float3 tint = (var < 5u) ? float3(0.86, 0.95, 0.98)
                    : (var < 10u) ? float3(0.98, 0.84, 0.56)
                    : float3(0.74, 0.88, 0.99);
        m.albedo = tint;
        m.roughness = 0.025;
        m.ior = 1.5;
        m.transmissive = 1.0;
    } else if (mat == MAT_TNT) {
        bool band = ((vp.y & 3) == 1) || ((vp.y & 3) == 2);
        bool top = (abs(faceN.y) > 0.5);
        if (top) {
            m.albedo = float3(0.18, 0.14, 0.11);
        } else if (band) {
            m.albedo = float3(0.86, 0.84, 0.78);
        } else {
            m.albedo = float3(0.78, 0.11, 0.09);
        }
        m.roughness = 0.68;
        if (var > 0u) {
            // lit fuse pulse
            float flash = 0.5 + 0.5 * sin(timeSec * 28.0);
            m.emissive = float3(1.0, 0.55, 0.12) * (4.0 + 10.0 * flash);
        }
    } else if (mat == MAT_CRYSTAL) {
        float3 cCol;
        if (var < 4u)       cCol = float3(0.06, 0.76, 1.00);
        else if (var < 8u)  cCol = float3(0.06, 0.92, 0.44);
        else if (var < 12u) cCol = float3(0.86, 0.14, 1.00);
        else                cCol = float3(1.00, 0.56, 0.08);
        float facet = 0.42 + 0.58 * abs(dot(faceN, normalize(float3(0.35, 0.82, 0.45))));
        float vein = 0.65 + 0.55 * valueNoise3D(hitPos * 0.35);
        float pulse = 0.92 + 0.08 * sin(timeSec * 1.8 + float(var) * 1.3);
        m.albedo = cCol * 0.65;
        m.roughness = 0.10;
        // keep emission saturated below ACES white-clip so crystal facets stay vividly colored
        m.emissive = cCol * (2.6 * facet * vein * pulse);
    } else if (mat == MAT_OBSIDIAN) {
        m.albedo = float3(0.05, 0.04, 0.08) * (0.8 + 0.4 * h);
        m.roughness = 0.14 + 0.08 * h;
        m.metallic = 0.12;
    } else if (mat == MAT_METAL) {
        float3 metCol = (var < 8u) ? float3(0.32, 0.34, 0.37) : float3(0.62, 0.46, 0.26);
        m.albedo = metCol * (0.90 + 0.18 * h);
        m.roughness = 0.28 + 0.14 * h;
        m.metallic = 0.88;
    } else if (mat == MAT_FOLIAGE) {
        float3 leafCol = lerp(float3(0.10, 0.27, 0.08), float3(0.24, 0.45, 0.14), vf);
        m.albedo = leafCol * (0.84 + 0.32 * h);
        m.roughness = 0.82;
    }

    return m;
}

// ultra-fast noise-free material lookup for secondary GI bounces (slims DXIL registers)
void evalBounceMaterial(uint packedByte, float timeSec, out float3 outAlbedo, out float3 outEmissive) {
    uint mat = voxelMat(packedByte);
    uint var = voxelVar(packedByte);
    float vf = float(var) * (1.0 / 15.0);
    outEmissive = float3(0.0, 0.0, 0.0);

    if (mat == MAT_STONE) {
        outAlbedo = (var < 8u)
            ? lerp(float3(0.48, 0.40, 0.31), float3(0.64, 0.55, 0.44), float(var) / 7.0)
            : lerp(float3(0.11, 0.11, 0.14), float3(0.24, 0.23, 0.26), float(var - 8u) / 7.0);
    } else if (mat == MAT_BRICK) {
        outAlbedo = (var < 8u) ? float3(0.52, 0.41, 0.30) : float3(0.38, 0.21, 0.16);
    } else if (mat == MAT_MOSS) {
        outAlbedo = lerp(float3(0.15, 0.30, 0.11), float3(0.28, 0.44, 0.16), vf);
    } else if (mat == MAT_WOOD) {
        outAlbedo = lerp(float3(0.36, 0.22, 0.11), float3(0.55, 0.36, 0.19), vf);
    } else if (mat == MAT_SAND) {
        outAlbedo = float3(0.74, 0.64, 0.45);
    } else if (mat == MAT_RUBBLE) {
        outAlbedo = float3(0.42, 0.39, 0.35);
    } else if (mat == MAT_WATER) {
        outAlbedo = float3(0.55, 0.80, 0.88);
    } else if (mat == MAT_LAVA) {
        outAlbedo = float3(0.08, 0.03, 0.02);
        outEmissive = float3(1.0, 0.30, 0.03) * (5.2 + 0.6 * sin(timeSec * 2.4));
    } else if (mat == MAT_FIRE) {
        outAlbedo = float3(0.05, 0.02, 0.01);
        outEmissive = float3(1.0, 0.50, 0.10) * 9.0;
    } else if (mat == MAT_GLASS) {
        outAlbedo = float3(0.84, 0.92, 0.96);
    } else if (mat == MAT_TNT) {
        outAlbedo = float3(0.72, 0.16, 0.12);
        if (var > 0u) outEmissive = float3(1.0, 0.55, 0.12) * 6.0;
    } else if (mat == MAT_CRYSTAL) {
        float3 cCol = (var < 4u) ? float3(0.06, 0.78, 1.00)
                    : (var < 8u) ? float3(0.06, 0.94, 0.46)
                    : (var < 12u) ? float3(0.88, 0.16, 1.00)
                    : float3(1.00, 0.58, 0.10);
        outAlbedo = cCol * 0.65;
        outEmissive = cCol * 3.4;
    } else if (mat == MAT_OBSIDIAN) {
        outAlbedo = float3(0.06, 0.05, 0.09);
    } else if (mat == MAT_METAL) {
        outAlbedo = (var < 8u) ? float3(0.32, 0.34, 0.38) : float3(0.62, 0.46, 0.26);
    } else {
        outAlbedo = float3(0.16, 0.36, 0.10);
    }
}

// micro-voxel bevel + procedural surface relief normal for crisp edge glints
float3 computeMicroShadingNormal(uint packedByte, float3 hitPos, float3 faceN, float timeSec) {
    uint mat = voxelMat(packedByte);
    if (mat == MAT_WATER) {
        if (abs(faceN.y) > 0.5) {
            float w1 = sin(hitPos.x * 1.10 + timeSec * 2.6) * cos(hitPos.z * 0.92 - timeSec * 2.1);
            float w2 = sin((hitPos.x - hitPos.z) * 1.75 + timeSec * 3.5);
            float w3 = cos((hitPos.x * 0.7 + hitPos.z * 1.4) * 2.3 - timeSec * 4.1);
            return normalize(faceN + float3(w1 * 0.042 + w2 * 0.022 + w3 * 0.014, 0.0, w1 * 0.034 - w2 * 0.022 + w3 * 0.012));
        }
        float wf = sin(hitPos.y * 1.35 + timeSec * 9.0) * 0.06 + cos(hitPos.x * 2.1 + hitPos.z * 2.1) * 0.03;
        return normalize(faceN + float3(0.0, wf, 0.0));
    }

    // analytic micro-bevel along voxel edges so every micro-voxel catches crisp rim glints
    float3 f = frac(hitPos) - 0.5;
    float3 absF = abs(f);
    float3 tang = (float3(1.0, 1.0, 1.0) - abs(faceN));
    float3 bevel = sign(f) * smoothstep(0.38, 0.50, absF) * tang;
    float bevelAmt = (mat == MAT_GLASS || mat == MAT_CRYSTAL) ? 0.14
                   : (mat == MAT_METAL || mat == MAT_OBSIDIAN) ? 0.22 : 0.18;

    // fast analytic procedural relief (avoids 32 hash31 calls per primary pixel)
    float3 bump = float3(0.0, 0.0, 0.0);
    if (mat == MAT_STONE || mat == MAT_BRICK || mat == MAT_RUBBLE || mat == MAT_LAVA) {
        float3 s = sin(hitPos * 5.2 + cos(hitPos.yzx * 4.3));
        float strength = (mat == MAT_LAVA) ? 0.16 : 0.075;
        bump = s * tang * strength;
    } else if (mat == MAT_WOOD) {
        float g = sin(hitPos.y * 5.2 + cos(hitPos.x * 2.1 + hitPos.z * 2.1) * 1.6) * 0.065;
        bump = float3(g, g * 0.4, -g) * tang;
    }

    return normalize(faceN + bevel * bevelAmt + bump);
}

// animated underwater caustics pattern projected onto sunlit pool and cavern floors
float evalWaterCaustics(float3 pos, float timeSec) {
    float2 p = pos.xz * 0.24;
    float c1 = sin(p.x * 2.1 + timeSec * 1.7 + cos(p.y * 1.9 - timeSec * 1.3));
    float c2 = cos(p.y * 2.4 - timeSec * 1.9 + sin(p.x * 2.2 + timeSec * 1.5));
    float c3 = sin((p.x + p.y) * 1.7 - timeSec * 2.2);
    float v = abs(c1 + c2 + c3 * 0.5);
    return pow(saturate(1.0 - v * 0.55), 3.2);
}

// subtle animated ripple normal for water surfaces
float3 perturbWaterNormal(float3 n, float3 pos, float timeSec) {
    return computeMicroShadingNormal(packVoxel(MAT_WATER, 0u), pos, n, timeSec);
}

#endif
