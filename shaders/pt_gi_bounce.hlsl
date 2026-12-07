// checkerboard half-rate diffuse GI with screen-space infinite-bounce radiance feedback

#include "voxel_trace.hlsli"

BIND_CBV(FrameCB, gCB);

BIND_SRV_BUF_0(ByteAddressBuffer, gMacroGrid);
BIND_SRV_BUF_1(ByteAddressBuffer, gBrickGrid);
BIND_SRV_BUF_2(ByteAddressBuffer, gBrickSubMask);
BIND_SRV_BUF_3(ByteAddressBuffer, gBrickData);
BIND_SRV_BUF_4(StructuredBuffer<EmissiveLight>, gEmissiveLights);

BIND_SRV_TEX_0(Texture2D<float4>, gPosMatCurr);
BIND_SRV_TEX_1(Texture2D<float4>, gNormDepthCurr);
BIND_SRV_TEX_2(Texture2D<float4>, gPosMatPrev);
BIND_SRV_TEX_3(Texture2D<float4>, gNormDepthPrev);
BIND_SRV_TEX_4(Texture2D<float4>, gHistDirectPrev);
BIND_SRV_TEX_5(Texture2D<float4>, gHistIndirectPrev);

BIND_UAV_TEX_0("rgba16f", RWTexture2D<float4>, gIndirectOut);

float3 decodeFaceNormal(uint packed) {
    uint fid = (packed >> 18) & 7u;
    if (fid == 0u) return float3(1.0, 0.0, 0.0);
    if (fid == 1u) return float3(-1.0, 0.0, 0.0);
    if (fid == 2u) return float3(0.0, 1.0, 0.0);
    if (fid == 3u) return float3(0.0, -1.0, 0.0);
    if (fid == 4u) return float3(0.0, 0.0, 1.0);
    return float3(0.0, 0.0, -1.0);
}

// query previous frame's denoised direct + indirect irradiance for free infinite-bounce GI
bool sampleScreenSpaceRadiance(float3 worldPos, float3 hitN, uint2 dims, out float3 outIrr) {
    outIrr = float3(0.0, 0.0, 0.0);
    if ((gCB.sceneAndFlags.z & FLAG_RESET_HISTORY) != 0u) return false;

    float3 rel = worldPos - gCB.prevCamPos.xyz;
    float pz = dot(rel, gCB.prevCamForward.xyz);
    if (pz <= 0.5) return false;

    float pxNdc = dot(rel, gCB.prevCamRight.xyz) / (pz * gCB.prevCamPos.w * gCB.prevCamRight.w);
    float pyNdc = dot(rel, gCB.prevCamUp.xyz) / (pz * gCB.prevCamPos.w);
    float2 uv = float2(pxNdc * 0.5 + 0.5, 0.5 - pyNdc * 0.5);
    if (any(uv < float2(0.01, 0.01)) || any(uv > float2(0.99, 0.99))) return false;

    int2 q = int2(uv * float2(dims));
    float4 prevPM = gPosMatPrev.Load(int3(q, 0));
    uint pPack = asuint(prevPM.w);
    if ((pPack & (1u << 16)) != 0u) return false;

    float3 diff = prevPM.xyz - worldPos;
    if (dot(diff, diff) > 4.5) return false;

    float4 prevND = gNormDepthPrev.Load(int3(q, 0));
    if (dot(hitN, prevND.xyz) < 0.80) return false;

    float3 dIrr = gHistDirectPrev.Load(int3(q, 0)).rgb;
    float3 iIrr = gHistIndirectPrev.Load(int3(q, 0)).rgb;
    outIrr = dIrr + iIrr;
    return true;
}

// fallback single-shadow-call RIS NEE for off-screen bounce vertices
float3 evalOffscreenBounceNEE(float3 pos, float3 normal, uint lightCount, inout uint rng) {
    float wSum = 0.0;
    float bestPHat = 0.0;
    float3 bestIrr = float3(0.0, 0.0, 0.0);
    float3 bestDir = float3(0.0, 1.0, 0.0);
    float bestDist = 0.0;
    bool found = false;

    if (gCB.sunDir.y > 0.01 && luminance(gCB.sunColor.rgb) > 1e-3) {
        float3 sDir = sampleCone(rand02(rng), gCB.sunDir.xyz, cos(max(gCB.sunDir.w, 0.015)));
        float ndl = max(0.0, dot(normal, sDir));
        if (ndl > 0.0) {
            float3 irr = gCB.sunColor.rgb * (ndl * 0.31830988618);
            float pHat = luminance(irr);
            wSum += pHat;
            bestPHat = pHat; bestIrr = irr; bestDir = sDir; bestDist = 240.0;
            found = true;
        }
    }

    if (lightCount > 0u) {
        const uint CANDS = 4u;
        float invPdf = float(lightCount) / float(CANDS);
        [loop]
        for (uint c = 0u; c < CANDS; ++c) {
            uint lid = pcgHash(rng) % lightCount;
            rng = pcgHash(rng + 29u);
            EmissiveLight el = gEmissiveLights[lid];
            float3 toL = el.posRadius.xyz - pos;
            float dist2 = max(dot(toL, toL), 9.0);
            float dist = sqrt(dist2);
            float3 lDir = toL / dist;
            float ndl = max(0.0, dot(normal, lDir));
            if (ndl <= 0.0) continue;

            float area = el.posRadius.w * el.posRadius.w;
            float atten = area / (dist2 + area * 0.6);
            float3 irr = el.colorPower.rgb * (ndl * atten * 0.50);
            float pHat = luminance(irr);
            float w = pHat * invPdf;
            wSum += w;
            if (wSum > 0.0 && rand01(rng) * wSum < w) {
                bestPHat = pHat; bestIrr = irr; bestDir = lDir; bestDist = max(dist - 1.5, 0.1);
                found = true;
            }
        }
    }

    if (!found || bestPHat <= 1e-5) return float3(0.0, 0.0, 0.0);
    float vis = traceShadowTransmittance(gMacroGrid, gBrickGrid, gBrickSubMask, gBrickData,
        pos + normal * 0.08, bestDir, bestDist, 88u);
    if (vis <= 0.0) return float3(0.0, 0.0, 0.0);
    float W = min(wSum / bestPHat, 16.0);
    return min(bestIrr * (W * vis), float3(12.0, 12.0, 12.0));
}

// dispatched at half-width (divUp((w+1)/2, 8), divUp(h, 8)) for 100% full-warp efficiency
[numthreads(8, 8, 1)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint2 dims = gCB.dimsAndFrame.xy;
    uint y = dtId.y;
    uint x = dtId.x * 2u + ((y ^ gCB.dimsAndFrame.z) & 1u);
    if (x >= dims.x || y >= dims.y) return;

    uint2 px = uint2(x, y);
    float4 posMat = gPosMatCurr.Load(int3(px, 0));
    uint packed = asuint(posMat.w);
    uint mat = voxelMat(packed & 0xFFu);
    if ((packed & (1u << 16)) != 0u || isMatTransmissive(mat)) {
        gIndirectOut[px] = float4(0.0, 0.0, 0.0, 0.0);
        return;
    }

    float4 normDepth = gNormDepthCurr.Load(int3(px, 0));
    float3 pos = posMat.xyz;
    float3 normal = normDepth.xyz;
    float3 geoN = decodeFaceNormal(packed);
    uint lightCount = min(gCB.toolAction.w, MAX_EMISSIVE_LIGHTS);
    uint rng = initRng(px, gCB.dimsAndFrame.z, 409u);

    float pdf1;
    float3 rd1 = sampleCosineHemisphere(rand02(rng), normal, pdf1);
    if (dot(rd1, geoN) < 0.01) rd1 = sampleCosineHemisphere(rand02(rng), geoN, pdf1);
    float3 ro1 = pos + geoN * 0.07;

    VoxelHit h = traceVoxelRay(gMacroGrid, gBrickGrid, gBrickSubMask, gBrickData, ro1, rd1, 165.0, MAT_AIR, 96u);
    float3 indirectIrr;

    if (!h.hit) {
        indirectIrr = evalSky(rd1, gCB);
    } else {
        float3 hitAlb, hitEm;
        evalBounceMaterial(h.voxelByte, gCB.camForward.w, hitAlb, hitEm);
        indirectIrr = min(hitEm * 1.65, float3(12.0, 12.0, 12.0));

        // infinite multi-bounce GI via cached previous-frame denoised irradiance when on-screen
        float3 ssIrr;
        if (sampleScreenSpaceRadiance(h.worldPos, h.normal, dims, ssIrr)) {
            indirectIrr += hitAlb * ssIrr;
        } else {
            float3 nee = evalOffscreenBounceNEE(h.worldPos, h.normal, lightCount, rng);
            float3 skyAmb = evalSky(h.normal, gCB) * 0.16;
            indirectIrr += hitAlb * (nee + skyAmb);
        }
    }

    float lum = luminance(indirectIrr);
    if (lum > 14.0) indirectIrr *= (14.0 / lum);
    gIndirectOut[px] = float4(sanitizeColor(indirectIrr), 1.0);
}
