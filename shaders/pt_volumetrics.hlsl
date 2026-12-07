// half-resolution volumetric sun shafts storing (scatter.rgb, sampleDepth) for bilateral upsampling

#include "voxel_trace.hlsli"

BIND_CBV(FrameCB, gCB);

BIND_SRV_BUF_0(ByteAddressBuffer, gMacroGrid);
BIND_SRV_BUF_1(ByteAddressBuffer, gBrickGrid);
BIND_SRV_BUF_2(ByteAddressBuffer, gBrickSubMask);
BIND_SRV_BUF_3(ByteAddressBuffer, gBrickData);

BIND_SRV_TEX_0(Texture2D<float4>, gNormDepthCurr);
BIND_UAV_TEX_0("rgba16f", RWTexture2D<float4>, gVolHalfOut);

float ignNoise(uint2 px, uint frameIdx) {
    float2 p = float2(px) + 5.588238 * float(frameIdx & 63u);
    return frac(52.9829189 * frac(dot(p, float2(0.06711056, 0.00583715))));
}

float henyeyGreenstein(float cosTheta, float g) {
    float g2 = g * g;
    float denom = max(1.0 + g2 - 2.0 * g * cosTheta, 0.06);
    return (1.0 - g2) / (12.5663706 * pow(denom, 1.5));
}

[numthreads(8, 8, 1)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint2 hpx = dtId.xy;
    uint2 dims = gCB.dimsAndFrame.xy;
    uint2 hDims = (dims + 1u) >> 1;
    if (hpx.x >= hDims.x || hpx.y >= hDims.y) return;

    // sample center pixel of the 2x2 full-res block
    uint2 fpx = min(hpx * 2u + uint2(gCB.dimsAndFrame.z & 1u, (gCB.dimsAndFrame.z >> 1) & 1u), dims - 1u);
    float hitDist = gNormDepthCurr.Load(int3(fpx, 0)).w;
    float storeDepth = (hitDist > 0.0) ? hitDist : 600.0;

    float fogDens = gCB.skyZenith.w;
    if (fogDens <= 1e-5) {
        gVolHalfOut[hpx] = float4(0.0, 0.0, 0.0, storeDepth);
        return;
    }

    float maxVolT = min(storeDepth, 230.0);
    if (maxVolT <= 4.0) {
        gVolHalfOut[hpx] = float4(0.0, 0.0, 0.0, storeDepth);
        return;
    }

    float2 uv = (float2(fpx) + 0.5) / float2(dims);
    float2 ndc = float2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    float3 ro = gCB.camPos.xyz;
    float3 rd = normalize(gCB.camForward.xyz + gCB.camRight.xyz * ndc.x + gCB.camUp.xyz * ndc.y);

    float cosSun = dot(rd, gCB.sunDir.xyz);
    float phase = lerp(0.11, henyeyGreenstein(cosSun, 0.60), 0.72);
    const uint STEPS = 7u;
    float dt = maxVolT / float(STEPS);
    float jitter = ignNoise(hpx, gCB.dimsAndFrame.z);
    float3 acc = float3(0.0, 0.0, 0.0);

    [loop]
    for (uint i = 0u; i < STEPS; ++i) {
        float sampleT = (float(i) + jitter) * dt;
        float3 sp = ro + rd * sampleT;
        if (!inWorld(int3(floor(sp)))) continue;
        float vis = traceShadowTransmittance(gMacroGrid, gBrickGrid, gBrickSubMask, gBrickData,
            sp, gCB.sunDir.xyz, 250.0, 88u);
        acc += gCB.sunColor.rgb * (vis * phase * fogDens * dt);
    }

    gVolHalfOut[hpx] = float4(sanitizeColor(min(acc, float3(0.95, 0.95, 0.95))), storeDepth);
}
