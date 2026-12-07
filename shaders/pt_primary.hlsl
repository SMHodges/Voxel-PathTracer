// primary hierarchical DDA trace, micro-bevel normals, voxel contact AO, G-buffer, and motion vectors

#include "voxel_trace.hlsli"

BIND_CBV(FrameCB, gCB);

BIND_SRV_BUF_0(ByteAddressBuffer, gMacroGrid);
BIND_SRV_BUF_1(ByteAddressBuffer, gBrickGrid);
BIND_SRV_BUF_2(ByteAddressBuffer, gBrickSubMask);
BIND_SRV_BUF_3(ByteAddressBuffer, gBrickData);
BIND_SRV_BUF_4(ByteAddressBuffer, gBrickDirty);

BIND_UAV_TEX_0("rgba32f", RWTexture2D<float4>, gPosMatOut);
BIND_UAV_TEX_1("rgba16f", RWTexture2D<float4>, gNormDepthOut);
BIND_UAV_TEX_2("rgba8",   RWTexture2D<float4>, gAlbedoOut);
BIND_UAV_TEX_3("rgba16f", RWTexture2D<float4>, gEmissiveVolOut);
BIND_UAV_TEX_4("rg16f",   RWTexture2D<float2>, gMotionOut);
BIND_UAV_TEX_5("rgba16f", RWTexture2D<float4>, gParticleClearOut);

uint encodeFaceNormalId(float3 n) {
    if (n.x > 0.5) return 0u;
    if (n.x < -0.5) return 1u;
    if (n.y > 0.5) return 2u;
    if (n.y < -0.5) return 3u;
    if (n.z > 0.5) return 4u;
    return 5u;
}

bool isSolidOcc(int3 p) {
    uint m = voxelMat(readVoxelSRV(gBrickGrid, gBrickData, p));
    return (m != MAT_AIR && m != MAT_WATER && m != MAT_GLASS && m != MAT_FIRE);
}

// exact sub-voxel contact crevice occlusion from immediate neighboring voxels on the hit face plane
float evalVoxelContactAO(int3 vp, float3 hitPos, float3 faceN) {
    int3 nInt = int3(round(faceN));
    int3 airP = vp + nInt;
    float3 f = frac(hitPos);

    int3 t1, t2;
    float u, v;
    if (abs(faceN.x) > 0.5) {
        t1 = int3(0, 1, 0); t2 = int3(0, 0, 1);
        u = f.y; v = f.z;
    } else if (abs(faceN.y) > 0.5) {
        t1 = int3(1, 0, 0); t2 = int3(0, 0, 1);
        u = f.x; v = f.z;
    } else {
        t1 = int3(1, 0, 0); t2 = int3(0, 1, 0);
        u = f.x; v = f.y;
    }

    int s1 = (u >= 0.5) ? 1 : -1;
    int s2 = (v >= 0.5) ? 1 : -1;
    float du = abs(u - 0.5) * 2.0; // 0 at center, 1 at edge
    float dv = abs(v - 0.5) * 2.0;

    float occ1 = isSolidOcc(airP + t1 * s1) ? smoothstep(0.05, 1.0, du) : 0.0;
    float occ2 = isSolidOcc(airP + t2 * s2) ? smoothstep(0.05, 1.0, dv) : 0.0;
    float occC = isSolidOcc(airP + t1 * s1 + t2 * s2) ? smoothstep(0.15, 1.0, du * dv) : 0.0;

    float occ = saturate(occ1 * 0.44 + occ2 * 0.44 + occC * 0.24);
    return 1.0 - occ * 0.36;
}

[numthreads(8, 8, 1)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint2 px = dtId.xy;
    uint2 dims = gCB.dimsAndFrame.xy;
    if (px.x >= dims.x || px.y >= dims.y) return;

    gParticleClearOut[px] = float4(0.0, 0.0, 0.0, 0.0);

    float2 fDims = float2(dims);
    float2 jitter = gCB.jitterAndPrev.xy;
    float2 uv = (float2(px) + 0.5 + jitter) / fDims;
    float2 ndc = float2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);

    float3 ro = gCB.camPos.xyz;
    float3 rd = normalize(gCB.camForward.xyz + gCB.camRight.xyz * ndc.x + gCB.camUp.xyz * ndc.y);

    VoxelHit h = traceVoxelRay(gMacroGrid, gBrickGrid, gBrickSubMask, gBrickData, ro, rd, 720.0, MAT_AIR, 380u);

    if (!h.hit) {
        float3 skyCol = evalSky(rd, gCB);
        uint packed = (min(h.steps, 255u) << 8) | (1u << 16);
        gPosMatOut[px] = float4(ro + rd * 600.0, asfloat(packed));
        gNormDepthOut[px] = float4(-rd, -1.0);
        gAlbedoOut[px] = float4(0.0, 0.0, 0.0, 1.0);
        gEmissiveVolOut[px] = float4(sanitizeColor(skyCol), 0.0);

        float pz = dot(rd, gCB.prevCamForward.xyz);
        float2 motion = float2(0.0, 0.0);
        if (pz > 1e-4) {
            float pxNdc = dot(rd, gCB.prevCamRight.xyz) / (pz * gCB.prevCamPos.w * gCB.prevCamRight.w);
            float pyNdc = dot(rd, gCB.prevCamUp.xyz) / (pz * gCB.prevCamPos.w);
            float2 prevUv = float2(pxNdc * 0.5 + 0.5, 0.5 - pyNdc * 0.5);
            float2 currUvNoJit = (float2(px) + 0.5) / fDims;
            motion = prevUv - currUvNoJit;
        }
        gMotionOut[px] = motion;
        return;
    }

    uint mat = voxelMat(h.voxelByte);
    VoxelMat vm = evalMaterial(h.voxelByte, h.voxelPos, h.worldPos, h.normal, gCB.camForward.w);
    float3 shadeN = computeMicroShadingNormal(h.voxelByte, h.worldPos, h.normal, gCB.camForward.w);

    // crisp contact crevice AO for opaque non-emissive surfaces
    float ao = (!isMatTransmissive(mat) && !isMatEmissive(mat)) ? evalVoxelContactAO(h.voxelPos, h.worldPos, h.normal) : 1.0;

    // wet cavern stone sheen near water level catches colored crystal and lava reflections
    if ((gCB.sceneAndFlags.z & FLAG_CAVERN_MODE) != 0u && (mat == MAT_STONE || mat == MAT_MOSS) && h.worldPos.y < 52.0) {
        float wet = saturate((52.0 - h.worldPos.y) / 28.0);
        vm.roughness = lerp(vm.roughness, 0.24, wet * 0.78);
    }

    uint3 bp = uint3(h.voxelPos) >> 3;
    uint dirty = gBrickDirty.Load(brickIndex(bp) * 4u);
    uint isActive = ((dirty & DIRTY_SLEEP_MASK) != 0u) ? 1u : 0u;
    uint faceId = encodeFaceNormalId(h.normal);
    uint packed = (h.voxelByte & 0xFFu) | (min(h.steps, 255u) << 8) | (isActive << 17) | (faceId << 18);

    float3 prevRel = h.worldPos - gCB.prevCamPos.xyz;
    float pz = dot(prevRel, gCB.prevCamForward.xyz);
    float2 motion = float2(10.0, 10.0);
    if (pz > 0.05) {
        float pxNdc = dot(prevRel, gCB.prevCamRight.xyz) / (pz * gCB.prevCamPos.w * gCB.prevCamRight.w);
        float pyNdc = dot(prevRel, gCB.prevCamUp.xyz) / (pz * gCB.prevCamPos.w);
        float2 prevUv = float2(pxNdc * 0.5 + 0.5, 0.5 - pyNdc * 0.5);
        float2 currUvNoJit = (float2(px) + 0.5) / fDims;
        motion = prevUv - currUvNoJit;
    }

    gPosMatOut[px] = float4(h.worldPos, asfloat(packed));
    gNormDepthOut[px] = float4(shadeN, h.t);
    gAlbedoOut[px] = float4(saturate(vm.albedo * ao), saturate(vm.roughness));
    gEmissiveVolOut[px] = float4(sanitizeColor(vm.emissive), saturate(vm.metallic));
    gMotionOut[px] = motion;
}
