// ReSTIR direct illumination - initial candidate RIS (area sun + emissive lights) and temporal reuse

#include "voxel_trace.hlsli"

BIND_CBV(FrameCB, gCB);

BIND_SRV_BUF_0(ByteAddressBuffer, gMacroGrid);
BIND_SRV_BUF_1(ByteAddressBuffer, gBrickGrid);
BIND_SRV_BUF_2(ByteAddressBuffer, gBrickSubMask);
BIND_SRV_BUF_3(ByteAddressBuffer, gBrickData);
BIND_SRV_BUF_4(StructuredBuffer<EmissiveLight>, gEmissiveLights);
BIND_SRV_BUF_5(StructuredBuffer<uint4>, gReservoirPrev);

BIND_SRV_TEX_0(Texture2D<float4>, gPosMatCurr);
BIND_SRV_TEX_1(Texture2D<float4>, gNormDepthCurr);
BIND_SRV_TEX_2(Texture2D<float4>, gPosMatPrev);
BIND_SRV_TEX_3(Texture2D<float4>, gNormDepthPrev);
BIND_SRV_TEX_4(Texture2D<float2>, gMotionTex);

BIND_UAV_BUF_0(RWStructuredBuffer<uint4>, gReservoirTemp);

static const uint LIGHT_NONE = 0xFFFFFFFFu;
static const uint LIGHT_SUN  = 0xFFFFFFFEu;

float3 decodeFaceNormal(uint packed) {
    uint fid = (packed >> 18) & 7u;
    if (fid == 0u) return float3(1.0, 0.0, 0.0);
    if (fid == 1u) return float3(-1.0, 0.0, 0.0);
    if (fid == 2u) return float3(0.0, 1.0, 0.0);
    if (fid == 3u) return float3(0.0, -1.0, 0.0);
    if (fid == 4u) return float3(0.0, 0.0, 1.0);
    return float3(0.0, 0.0, -1.0);
}

// evaluate unshadowed direct irradiance contribution for sun or emissive brick light
float3 evalLightIrradiance(uint lightId, uint sampleSeed, float3 pos, float3 normal, uint lightCount, out float3 outDir, out float outDist) {
    outDir = gCB.sunDir.xyz;
    outDist = 600.0;
    if (lightId == LIGHT_NONE) return float3(0.0, 0.0, 0.0);

    uint srng = pcgHash(sampleSeed);
    float2 u = rand02(srng);

    if (lightId == LIGHT_SUN) {
        float cosRad = cos(max(gCB.sunDir.w, 0.012));
        outDir = sampleCone(u, gCB.sunDir.xyz, cosRad);
        float ndl = max(0.0, dot(normal, outDir));
        outDist = 600.0;
        return gCB.sunColor.rgb * (ndl * 0.31830988618);
    }

    if (lightId >= lightCount) return float3(0.0, 0.0, 0.0);
    EmissiveLight el = gEmissiveLights[lightId];
    float3 jitterOff = (float3(rand01(srng), rand01(srng), rand01(srng)) - 0.5) * el.posRadius.w;
    float3 toL = (el.posRadius.xyz + jitterOff) - pos;
    float dist2 = max(dot(toL, toL), 4.0);
    outDist = sqrt(dist2);
    outDir = toL / outDist;
    float ndl = max(0.0, dot(normal, outDir));
    if (ndl <= 0.0) return float3(0.0, 0.0, 0.0);

    float area = el.posRadius.w * el.posRadius.w;
    float atten = area / (dist2 + area * 0.5);
    return el.colorPower.rgb * (ndl * atten * 0.55);
}

struct Reservoir {
    uint  lightId;
    float wSum;
    uint  M;
    uint  seed;
    float W;
};

void risUpdate(inout Reservoir r, uint lightId, uint seed, float weight, inout uint rng) {
    r.wSum += weight;
    r.M += 1u;
    if (r.wSum > 0.0 && rand01(rng) * r.wSum < weight) {
        r.lightId = lightId;
        r.seed = seed;
    }
}

[numthreads(8, 8, 1)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint2 px = dtId.xy;
    uint2 dims = gCB.dimsAndFrame.xy;
    if (px.x >= dims.x || px.y >= dims.y) return;

    uint pIdx = px.y * dims.x + px.x;
    float4 posMat = gPosMatCurr.Load(int3(px, 0));
    uint packed = asuint(posMat.w);
    if ((packed & (1u << 16)) != 0u) {
        gReservoirTemp[pIdx] = uint4(LIGHT_NONE, 0u, 0u, 0u);
        return;
    }

    float4 normDepth = gNormDepthCurr.Load(int3(px, 0));
    float3 pos = posMat.xyz;
    float3 normal = normDepth.xyz;
    float3 geoN = decodeFaceNormal(packed);
    uint mat = voxelMat(packed & 0xFFu);
    if (isMatTransmissive(mat)) {
        gReservoirTemp[pIdx] = uint4(LIGHT_NONE, 0u, 0u, 0u);
        return;
    }

    uint lightCount = min(gCB.toolAction.w, MAX_EMISSIVE_LIGHTS);
    uint rng = initRng(px, gCB.dimsAndFrame.z, 203u);

    Reservoir r;
    r.lightId = LIGHT_NONE;
    r.wSum = 0.0;
    r.M = 0u;
    r.seed = 0u;
    r.W = 0.0;

    // candidate 0 - soft area sun (always evaluated with pdf = 1 when sun is above horizon)
    if (gCB.sunDir.y > 0.01 && luminance(gCB.sunColor.rgb) > 1e-3) {
        uint sSeed = pcgHash(rng);
        float3 lDir;
        float lDist;
        float3 irr = evalLightIrradiance(LIGHT_SUN, sSeed, pos, normal, lightCount, lDir, lDist);
        float pHat = luminance(irr);
        if (pHat > 0.0) {
            risUpdate(r, LIGHT_SUN, sSeed, pHat, rng);
        }
    }

    // candidates 1..5 - importance-sampled dynamic emissive brick lights
    if (lightCount > 0u) {
        const uint EM_CANDS = 5u;
        float invSourcePdf = float(lightCount) / float(EM_CANDS);
        for (uint c = 0u; c < EM_CANDS; ++c) {
            uint lid = pcgHash(rng) % lightCount;
            rng = pcgHash(rng + 17u);
            uint sSeed = pcgHash(rng + 31u);
            float3 lDir;
            float lDist;
            float3 irr = evalLightIrradiance(lid, sSeed, pos, normal, lightCount, lDir, lDist);
            float pHat = luminance(irr);
            if (pHat > 0.0) {
                risUpdate(r, lid, sSeed, pHat * invSourcePdf, rng);
            }
        }
    }

    // evaluate visibility for initial RIS winner
    if (r.lightId != LIGHT_NONE) {
        float3 lDir;
        float lDist;
        float3 irr = evalLightIrradiance(r.lightId, r.seed, pos, normal, lightCount, lDir, lDist);
        float pHat = luminance(irr);
        if (pHat > 1e-6) {
            float3 origin = pos + geoN * 0.06;
            float maxT = max(lDist - 1.2, 0.1);
            float vis = traceShadowTransmittance(gMacroGrid, gBrickGrid, gBrickSubMask, gBrickData, origin, lDir, maxT, 140u);
            r.W = (vis > 0.0) ? (r.wSum / (max(float(r.M), 1.0) * pHat)) * vis : 0.0;
        }
    }

    // temporal reservoir reuse from previous frame
    if ((gCB.sceneAndFlags.z & FLAG_RESET_HISTORY) == 0u) {
        float2 motion = gMotionTex.Load(int3(px, 0));
        float2 prevUv = (float2(px) + 0.5) / float2(dims) + motion;
        int2 prevPx = int2(floor(prevUv * float2(dims)));
        if (all(prevPx >= int2(0, 0)) && all(prevPx < int2(dims))) {
            float4 prevPM = gPosMatPrev.Load(int3(prevPx, 0));
            uint prevPack = asuint(prevPM.w);
            if ((prevPack & (1u << 16)) == 0u) {
                float4 prevND = gNormDepthPrev.Load(int3(prevPx, 0));
                float nDot = dot(normal, prevND.xyz);
                float planeD = abs(dot(prevPM.xyz - pos, geoN));
                if (nDot > 0.84 && planeD < 1.30 && abs(prevND.w - normDepth.w) < 0.08 * normDepth.w + 1.5) {
                    uint4 prRaw = gReservoirPrev[uint(prevPx.y) * dims.x + uint(prevPx.x)];
                    uint pLid = prRaw.x;
                    float pW = asfloat(prRaw.y);
                    uint pM = min(prRaw.z, 18u);
                    uint pSeed = prRaw.w;

                    if (pLid != LIGHT_NONE && pW > 0.0 && pM > 0u) {
                        Reservoir comb;
                        comb.lightId = LIGHT_NONE;
                        comb.wSum = 0.0;
                        comb.M = 0u;
                        comb.seed = 0u;
                        comb.W = 0.0;

                        float3 d0, d1;
                        float dist0, dist1;
                        float pHatCurr = (r.lightId != LIGHT_NONE) ? luminance(evalLightIrradiance(r.lightId, r.seed, pos, normal, lightCount, d0, dist0)) : 0.0;
                        float pHatPrev = luminance(evalLightIrradiance(pLid, pSeed, pos, normal, lightCount, d1, dist1));

                        risUpdate(comb, r.lightId, r.seed, pHatCurr * r.W * float(r.M), rng);
                        risUpdate(comb, pLid, pSeed, pHatPrev * pW * float(pM), rng);
                        comb.M = r.M + pM;

                        if (comb.lightId != LIGHT_NONE) {
                            float3 df;
                            float distf;
                            float pHatFinal = luminance(evalLightIrradiance(comb.lightId, comb.seed, pos, normal, lightCount, df, distf));
                            comb.W = (pHatFinal > 1e-6) ? (comb.wSum / (float(comb.M) * pHatFinal)) : 0.0;
                        }
                        r = comb;
                    }
                }
            }
        }
    }

    r.W = clamp(r.W, 0.0, 24.0);
    gReservoirTemp[pIdx] = uint4(r.lightId, asuint(r.W), min(r.M, 20u), r.seed);
}
