#ifndef VOXEL_TRACE_HLSLI
#define VOXEL_TRACE_HLSLI

#include "voxel_common.hlsli"

struct VoxelHit {
    bool   hit;
    float  t;
    int3   voxelPos;
    float3 worldPos;
    float3 normal;
    uint   voxelByte;
    uint   steps;
};

// compile-time shift cell jump used ONLY for coarse 32^3 macro and 8^3 brick empty skips
void stepCoarseCell(
    uint shift,
    float3 ro,
    float3 rd,
    float3 invRd,
    int3 stepSign,
    int3 nextEdge,
    inout int3 vp,
    inout float t,
    out int hitAxis)
{
    int3 cellOrigin = (vp >> shift) << shift;
    int3 cellMax = cellOrigin + (int(1u << shift) - 1);
    int3 plane = cellOrigin + (nextEdge << shift);

    float3 tExit = (float3(plane) - ro) * invRd;
    if (tExit.x <= tExit.y && tExit.x <= tExit.z) {
        hitAxis = 0;
        t = max(t, tExit.x);
        vp.x = (stepSign.x > 0) ? plane.x : (plane.x - 1);
        vp.y = clamp(int(floor(ro.y + rd.y * t)), cellOrigin.y, cellMax.y);
        vp.z = clamp(int(floor(ro.z + rd.z * t)), cellOrigin.z, cellMax.z);
    } else if (tExit.y <= tExit.z) {
        hitAxis = 1;
        t = max(t, tExit.y);
        vp.y = (stepSign.y > 0) ? plane.y : (plane.y - 1);
        vp.x = clamp(int(floor(ro.x + rd.x * t)), cellOrigin.x, cellMax.x);
        vp.z = clamp(int(floor(ro.z + rd.z * t)), cellOrigin.z, cellMax.z);
    } else {
        hitAxis = 2;
        t = max(t, tExit.z);
        vp.z = (stepSign.z > 0) ? plane.z : (plane.z - 1);
        vp.x = clamp(int(floor(ro.x + rd.x * t)), cellOrigin.x, cellMax.x);
        vp.y = clamp(int(floor(ro.y + rd.y * t)), cellOrigin.y, cellMax.y);
    }
}

float3 axisNormal(int axis, int3 stepSign) {
    if (axis == 0) return float3(float(-stepSign.x), 0.0, 0.0);
    if (axis == 1) return float3(0.0, float(-stepSign.y), 0.0);
    return float3(0.0, 0.0, float(-stepSign.z));
}

// single-loop hierarchical Amanatides-Woo DDA (clean single-backedge CFG for both DXIL and SPIR-V)
// non-zero ignoreMat lets refracted rays traverse inside water or glass cleanly
VoxelHit traceVoxelRay(
    ByteAddressBuffer macroGrid,
    ByteAddressBuffer brickGrid,
    ByteAddressBuffer brickSubMask,
    ByteAddressBuffer brickData,
    float3 ro,
    float3 rd,
    float maxDist,
    uint ignoreMat,
    uint maxSteps)
{
    VoxelHit res;
    res.hit = false;
    res.t = maxDist;
    res.voxelPos = int3(0, 0, 0);
    res.worldPos = ro + rd * maxDist;
    res.normal = float3(0.0, 1.0, 0.0);
    res.voxelByte = 0u;
    res.steps = 0u;

    float3 safeRd = float3(
        abs(rd.x) < 1e-7 ? (rd.x < 0.0 ? -1e-7 : 1e-7) : rd.x,
        abs(rd.y) < 1e-7 ? (rd.y < 0.0 ? -1e-7 : 1e-7) : rd.y,
        abs(rd.z) < 1e-7 ? (rd.z < 0.0 ? -1e-7 : 1e-7) : rd.z
    );
    float3 invRd = 1.0 / safeRd;
    float3 tDelta = abs(invRd);
    int3 stepSign = int3(safeRd.x >= 0.0 ? 1 : -1, safeRd.y >= 0.0 ? 1 : -1, safeRd.z >= 0.0 ? 1 : -1);
    int3 nextEdge = int3(safeRd.x >= 0.0 ? 1 : 0, safeRd.y >= 0.0 ? 1 : 0, safeRd.z >= 0.0 ? 1 : 0);

    float3 t0 = (float3(0.0, 0.0, 0.0) - ro) * invRd;
    float3 t1 = (float3(float(WORLD_X), float(WORLD_Y), float(WORLD_Z)) - ro) * invRd;
    float3 tsm = min(t0, t1);
    float3 tbg = max(t0, t1);
    float tEnter = max(max(tsm.x, tsm.y), tsm.z);
    float tEnd = min(min(min(tbg.x, tbg.y), tbg.z), maxDist);
    if (tEnd <= max(tEnter, 0.0)) return res;

    float t = max(tEnter, 0.0);
    int lastAxis = 1;
    if (tEnter > 0.0) {
        if (tsm.x >= tsm.y && tsm.x >= tsm.z) lastAxis = 0;
        else if (tsm.y >= tsm.z) lastAxis = 1;
        else lastAxis = 2;
    }

    int3 vp = clamp(int3(floor(ro + rd * (t + 1e-4))), int3(0, 0, 0), int3(WORLD_X - 1, WORLD_Y - 1, WORLD_Z - 1));

    int3 cachedBp = int3(-1, -1, -1);
    uint poolBase = 0u;
    uint2 subMask = uint2(0u, 0u);
    float3 tMax = float3(0.0, 0.0, 0.0);

    [loop]
    for (uint s = 0u; s < maxSteps; ++s) {
        res.steps = s + 1u;
        if (t >= tEnd || !inWorld(vp)) break;

        uint3 up = uint3(vp);
        int3 bp = vp >> 3;

        if (any(bp != cachedBp)) {
            uint2 mMask = macroGrid.Load2(macroIndex(up >> 5) * 8u);
            if ((mMask.x | mMask.y) == 0u) {
                stepCoarseCell(5u, ro, rd, invRd, stepSign, nextEdge, vp, t, lastAxis);
                continue;
            }
            uint mb = macroBrickBitIndex(uint3(bp));
            uint mWord = (mb < 32u) ? mMask.x : mMask.y;
            if ((mWord & (1u << (mb & 31u))) == 0u) {
                stepCoarseCell(3u, ro, rd, invRd, stepSign, nextEdge, vp, t, lastAxis);
                continue;
            }
            uint entry = brickGrid.Load(brickIndex(uint3(bp)) * 4u);
            uint poolPlus1 = entry & BRICK_POOL_MASK;
            if (poolPlus1 == 0u) {
                stepCoarseCell(3u, ro, rd, invRd, stepSign, nextEdge, vp, t, lastAxis);
                continue;
            }
            cachedBp = bp;
            uint poolIdx = poolPlus1 - 1u;
            poolBase = poolIdx << 9;
            subMask = brickSubMask.Load2(poolIdx * 8u);
            tMax = (float3(vp + nextEdge) - ro) * invRd;
        }

        uint3 lv = up & 7u;
        uint sb = subBlockBitIndex(lv);
        uint sWord = (sb < 32u) ? subMask.x : subMask.y;
        if ((sWord & (1u << (sb & 31u))) != 0u) {
            uint li = localVoxelIndex(lv);
            uint word = brickData.Load(poolBase + (li & ~3u));
            uint vByte = (word >> ((li & 3u) * 8u)) & 0xFFu;
            uint mat = voxelMat(vByte);
            if (mat != MAT_AIR && mat != ignoreMat) {
                res.hit = true;
                res.t = t;
                res.voxelPos = vp;
                res.worldPos = ro + rd * t;
                res.normal = axisNormal(lastAxis, stepSign);
                res.voxelByte = vByte;
                return res;
            }
        }

        // fast incremental 1-voxel Amanatides-Woo step
        if (tMax.x <= tMax.y && tMax.x <= tMax.z) {
            t = tMax.x;
            tMax.x += tDelta.x;
            vp.x += stepSign.x;
            lastAxis = 0;
        } else if (tMax.y <= tMax.z) {
            t = tMax.y;
            tMax.y += tDelta.y;
            vp.y += stepSign.y;
            lastAxis = 1;
        } else {
            t = tMax.z;
            tMax.z += tDelta.z;
            vp.z += stepSign.z;
            lastAxis = 2;
        }
    }
    return res;
}

// single-loop incremental shadow transmittance DDA (optimal CFG on both DXIL and SPIR-V)
float traceShadowTransmittance(
    ByteAddressBuffer macroGrid,
    ByteAddressBuffer brickGrid,
    ByteAddressBuffer brickSubMask,
    ByteAddressBuffer brickData,
    float3 ro,
    float3 rd,
    float maxDist,
    uint maxSteps)
{
    float3 safeRd = float3(
        abs(rd.x) < 1e-7 ? (rd.x < 0.0 ? -1e-7 : 1e-7) : rd.x,
        abs(rd.y) < 1e-7 ? (rd.y < 0.0 ? -1e-7 : 1e-7) : rd.y,
        abs(rd.z) < 1e-7 ? (rd.z < 0.0 ? -1e-7 : 1e-7) : rd.z
    );
    float3 invRd = 1.0 / safeRd;
    float3 tDelta = abs(invRd);
    int3 stepSign = int3(safeRd.x >= 0.0 ? 1 : -1, safeRd.y >= 0.0 ? 1 : -1, safeRd.z >= 0.0 ? 1 : -1);
    int3 nextEdge = int3(safeRd.x >= 0.0 ? 1 : 0, safeRd.y >= 0.0 ? 1 : 0, safeRd.z >= 0.0 ? 1 : 0);

    float3 t0 = (float3(0.0, 0.0, 0.0) - ro) * invRd;
    float3 t1 = (float3(float(WORLD_X), float(WORLD_Y), float(WORLD_Z)) - ro) * invRd;
    float3 tsm = min(t0, t1);
    float3 tbg = max(t0, t1);
    float tEnter = max(max(tsm.x, tsm.y), tsm.z);
    float tEnd = min(min(min(tbg.x, tbg.y), tbg.z), maxDist);
    if (tEnd <= max(tEnter, 0.0)) return 1.0;

    float t = max(tEnter, 0.0);
    int3 vp = clamp(int3(floor(ro + rd * (t + 1e-4))), int3(0, 0, 0), int3(WORLD_X - 1, WORLD_Y - 1, WORLD_Z - 1));

    int3 cachedBp = int3(-1, -1, -1);
    uint poolBase = 0u;
    uint2 subMask = uint2(0u, 0u);
    float3 tMax = float3(0.0, 0.0, 0.0);
    float trans = 1.0;
    uint lastTransMat = 0u;
    int dummyAxis = 0;

    [loop]
    for (uint s = 0u; s < maxSteps; ++s) {
        if (t >= tEnd || !inWorld(vp)) break;

        uint3 up = uint3(vp);
        int3 bp = vp >> 3;

        if (any(bp != cachedBp)) {
            uint2 mMask = macroGrid.Load2(macroIndex(up >> 5) * 8u);
            if ((mMask.x | mMask.y) == 0u) {
                stepCoarseCell(5u, ro, rd, invRd, stepSign, nextEdge, vp, t, dummyAxis);
                continue;
            }
            uint mb = macroBrickBitIndex(uint3(bp));
            uint mWord = (mb < 32u) ? mMask.x : mMask.y;
            if ((mWord & (1u << (mb & 31u))) == 0u) {
                stepCoarseCell(3u, ro, rd, invRd, stepSign, nextEdge, vp, t, dummyAxis);
                continue;
            }
            uint entry = brickGrid.Load(brickIndex(uint3(bp)) * 4u);
            uint poolPlus1 = entry & BRICK_POOL_MASK;
            if (poolPlus1 == 0u) {
                stepCoarseCell(3u, ro, rd, invRd, stepSign, nextEdge, vp, t, dummyAxis);
                continue;
            }
            cachedBp = bp;
            uint poolIdx = poolPlus1 - 1u;
            poolBase = poolIdx << 9;
            subMask = brickSubMask.Load2(poolIdx * 8u);
            tMax = (float3(vp + nextEdge) - ro) * invRd;
        }

        uint3 lv = up & 7u;
        uint sb = subBlockBitIndex(lv);
        uint sWord = (sb < 32u) ? subMask.x : subMask.y;
        if ((sWord & (1u << (sb & 31u))) != 0u) {
            uint li = localVoxelIndex(lv);
            uint word = brickData.Load(poolBase + (li & ~3u));
            uint mat = voxelMat((word >> ((li & 3u) * 8u)) & 0xFFu);
            if (mat != MAT_AIR) {
                if (mat == MAT_GLASS || mat == MAT_WATER) {
                    if (mat != lastTransMat) {
                        trans *= (mat == MAT_GLASS) ? 0.72 : 0.58;
                        lastTransMat = mat;
                    }
                } else {
                    return 0.0;
                }
            }
        }

        if (tMax.x <= tMax.y && tMax.x <= tMax.z) {
            t = tMax.x;
            tMax.x += tDelta.x;
            vp.x += stepSign.x;
        } else if (tMax.y <= tMax.z) {
            t = tMax.y;
            tMax.y += tDelta.y;
            vp.y += stepSign.y;
        } else {
            t = tMax.z;
            tMax.z += tDelta.z;
            vp.z += stepSign.z;
        }
    }
    return trans;
}

#endif
