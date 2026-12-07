// ReSTIR DI spatial reuse, shadow verification, and demodulated direct irradiance + direct specular

#include "voxel_trace.hlsli"

BIND_CBV(FrameCB, gCB);

BIND_SRV_BUF_0(ByteAddressBuffer, gMacroGrid);
BIND_SRV_BUF_1(ByteAddressBuffer, gBrickGrid);
BIND_SRV_BUF_2(ByteAddressBuffer, gBrickSubMask);
BIND_SRV_BUF_3(ByteAddressBuffer, gBrickData);
BIND_SRV_BUF_4(StructuredBuffer<EmissiveLight>, gEmissiveLights);
BIND_SRV_BUF_5(StructuredBuffer<uint4>, gReservoirTemp);

BIND_SRV_TEX_0(Texture2D<float4>, gPosMatCurr);
BIND_SRV_TEX_1(Texture2D<float4>, gNormDepthCurr);
BIND_SRV_TEX_2(Texture2D<float4>, gAlbedoCurr);
BIND_SRV_TEX_3(Texture2D<float4>, gEmissiveVolCurr);

BIND_UAV_BUF_0(RWStructuredBuffer<uint4>, gReservoirCurr);
BIND_UAV_TEX_0("rgba16f", RWTexture2D<float4>, gDirectOut);
BIND_UAV_TEX_1("rgba16f", RWTexture2D<float4>, gSpecDirectOut);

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

float3 evalLightIrr(uint lightId, uint sampleSeed, float3 pos, float3 normal, uint lightCount, out float3 outDir, out float outDist) {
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

// compact GGX specular lobe for crisp metallic and glossy direct highlights
float3 evalGGXSpec(float3 n, float3 v, float3 l, float3 f0, float rough) {
    float ndl = max(dot(n, l), 0.0);
    float ndv = max(dot(n, v), 1e-4);
    if (ndl <= 0.0) return float3(0.0, 0.0, 0.0);
    float3 h = normalize(v + l);
    float ndh = max(dot(n, h), 0.0);
    float vdh = max(dot(v, h), 0.0);

    float a = max(rough * rough, 0.02);
    float a2 = a * a;
    float dDen = ndh * ndh * (a2 - 1.0) + 1.0;
    float D = a2 / max(3.14159265 * dDen * dDen, 1e-5);
    float k = (rough + 1.0);
    k = (k * k) * 0.125;
    float gV = ndv / (ndv * (1.0 - k) + k);
    float gL = ndl / (ndl * (1.0 - k) + k);
    float3 F = f0 + (1.0 - f0) * pow(1.0 - vdh, 5.0);
    return (D * gV * gL * F) / max(4.0 * ndv * ndl, 1e-4);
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
        gReservoirCurr[pIdx] = uint4(LIGHT_NONE, 0u, 0u, 0u);
        gDirectOut[px] = float4(0.0, 0.0, 0.0, 0.0);
        gSpecDirectOut[px] = float4(0.0, 0.0, 0.0, 0.0);
        return;
    }

    uint mat = voxelMat(packed & 0xFFu);
    if (isMatTransmissive(mat)) {
        gReservoirCurr[pIdx] = uint4(LIGHT_NONE, 0u, 0u, 0u);
        gDirectOut[px] = float4(0.0, 0.0, 0.0, 0.0);
        gSpecDirectOut[px] = float4(0.0, 0.0, 0.0, 0.0);
        return;
    }

    float4 normDepth = gNormDepthCurr.Load(int3(px, 0));
    float4 albRough = gAlbedoCurr.Load(int3(px, 0));
    float metallic = gEmissiveVolCurr.Load(int3(px, 0)).a;
    float3 pos = posMat.xyz;
    float3 normal = normDepth.xyz;
    float3 geoN = decodeFaceNormal(packed);
    uint lightCount = min(gCB.toolAction.w, MAX_EMISSIVE_LIGHTS);
    uint rng = initRng(px, gCB.dimsAndFrame.z, 307u);

    uint4 selfRaw = gReservoirTemp[pIdx];
    uint  bestLid = selfRaw.x;
    float selfW = asfloat(selfRaw.y);
    uint  totalM = selfRaw.z;
    uint  bestSeed = selfRaw.w;
    bool  fromNeighbor = false;

    float3 tmpDir;
    float tmpDist;
    float pHatSelf = (bestLid != LIGHT_NONE) ? luminance(evalLightIrr(bestLid, bestSeed, pos, normal, lightCount, tmpDir, tmpDist)) : 0.0;
    float wSum = pHatSelf * selfW * float(totalM);

    // spatial reuse across 3 rotating disk neighbors
    const uint SPATIAL_TAPS = 3u;
    float baseAng = rand01(rng) * 6.2831853;
    for (uint s = 0u; s < SPATIAL_TAPS; ++s) {
        float ang = baseAng + float(s) * 2.0943951;
        float rad = lerp(4.0, 16.0, rand01(rng));
        int2 npx = int2(px) + int2(round(float2(cos(ang), sin(ang)) * rad));
        if (any(npx < int2(0, 0)) || any(npx >= int2(dims))) continue;

        float4 nPM = gPosMatCurr.Load(int3(npx, 0));
        uint nPack = asuint(nPM.w);
        if ((nPack & (1u << 16)) != 0u) continue;
        float4 nND = gNormDepthCurr.Load(int3(npx, 0));
        if (dot(normal, nND.xyz) < 0.84) continue;
        if (abs(dot(nPM.xyz - pos, geoN)) > 1.0) continue;
        if (abs(nND.w - normDepth.w) > 0.06 * normDepth.w + 1.2) continue;

        uint4 nr = gReservoirTemp[uint(npx.y) * dims.x + uint(npx.x)];
        uint nLid = nr.x;
        float nW = asfloat(nr.y);
        uint nM = min(nr.z, 12u);
        uint nSeed = nr.w;
        if (nLid == LIGHT_NONE || nW <= 0.0 || nM == 0u) continue;

        float pHatN = luminance(evalLightIrr(nLid, nSeed, pos, normal, lightCount, tmpDir, tmpDist));
        float w = pHatN * nW * float(nM);
        wSum += w;
        totalM += nM;
        if (wSum > 0.0 && rand01(rng) * wSum < w) {
            bestLid = nLid;
            bestSeed = nSeed;
            fromNeighbor = true;
        }
    }

    float finalW = 0.0;
    float3 directIrr = float3(0.0, 0.0, 0.0);
    float3 specRad = float3(0.0, 0.0, 0.0);

    if (bestLid != LIGHT_NONE && totalM > 0u) {
        float3 lDir;
        float lDist;
        float3 irr = evalLightIrr(bestLid, bestSeed, pos, normal, lightCount, lDir, lDist);
        float pHat = luminance(irr);
        if (pHat > 1e-6) {
            finalW = clamp(wSum / (float(totalM) * pHat), 0.0, 24.0);
            float vis = 1.0;
            // skip redundant shadow ray if neighbor picked the exact same light already verified in temporal pass
            bool needShadow = fromNeighbor && (bestLid != selfRaw.x || selfW <= 0.0);
            if (needShadow) {
                float3 origin = pos + geoN * 0.06;
                vis = traceShadowTransmittance(gMacroGrid, gBrickGrid, gBrickSubMask, gBrickData, origin, lDir, max(lDist - 1.2, 0.1), 120u);
            }
            if (vis > 0.0) {
                directIrr = irr * (finalW * vis);
                float3 viewDir = normalize(gCB.camPos.xyz - pos);
                float3 f0 = lerp(float3(0.04, 0.04, 0.04), albRough.rgb, metallic);
                float3 brdfSpec = evalGGXSpec(normal, viewDir, lDir, f0, albRough.a);
                // undo 1/pi factor embedded in irr when multiplying by GGX specular and clamp grazing spikes
                specRad = min(brdfSpec * (irr * 3.14159265) * (finalW * vis), float3(6.0, 6.0, 6.0));
            } else {
                finalW = 0.0;
            }
        }
    }

    gReservoirCurr[pIdx] = uint4(bestLid, asuint(finalW), min(totalM, 20u), bestSeed);
    gDirectOut[px] = float4(sanitizeColor(directIrr), 1.0);
    gSpecDirectOut[px] = float4(sanitizeColor(specRad), 1.0);
}
