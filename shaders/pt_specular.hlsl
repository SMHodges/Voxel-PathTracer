// single-loop water/glass reflection & refraction with animated caustics + depth-bilateral volumetric upsample

#include "voxel_trace.hlsli"

BIND_CBV(FrameCB, gCB);

BIND_SRV_BUF_0(ByteAddressBuffer, gMacroGrid);
BIND_SRV_BUF_1(ByteAddressBuffer, gBrickGrid);
BIND_SRV_BUF_2(ByteAddressBuffer, gBrickSubMask);
BIND_SRV_BUF_3(ByteAddressBuffer, gBrickData);
BIND_SRV_BUF_4(StructuredBuffer<EmissiveLight>, gEmissiveLights);

BIND_SRV_TEX_0(Texture2D<float4>, gPosMatCurr);
BIND_SRV_TEX_1(Texture2D<float4>, gNormDepthCurr);
BIND_SRV_TEX_2(Texture2D<float4>, gAlbedoCurr);
BIND_SRV_TEX_3(Texture2D<float4>, gEmissiveVolCurr);
BIND_SRV_TEX_4(Texture2D<float4>, gSpecDirectCurr);
BIND_SRV_TEX_5(Texture2D<float4>, gVolHalfTex);

BIND_UAV_TEX_0("rgba16f", RWTexture2D<float4>, gSpecOut);

float3 decodeFaceNormal(uint packed) {
    uint fid = (packed >> 18) & 7u;
    if (fid == 0u) return float3(1.0, 0.0, 0.0);
    if (fid == 1u) return float3(-1.0, 0.0, 0.0);
    if (fid == 2u) return float3(0.0, 1.0, 0.0);
    if (fid == 3u) return float3(0.0, -1.0, 0.0);
    if (fid == 4u) return float3(0.0, 0.0, 1.0);
    return float3(0.0, 0.0, -1.0);
}

// depth-aware 2x2 bilateral upsample of half-resolution volumetric sun shafts
float3 upsampleVolumetrics(uint2 px, uint2 dims, float depth) {
    uint2 hDims = (dims + 1u) >> 1;
    float2 hf = (float2(px) + 0.5) * 0.5 - 0.5;
    int2 h0 = int2(floor(hf));
    float2 f = frac(hf);
    float bw[4] = { (1.0 - f.x) * (1.0 - f.y), f.x * (1.0 - f.y), (1.0 - f.x) * f.y, f.x * f.y };
    int2 offs[4] = { int2(0, 0), int2(1, 0), int2(0, 1), int2(1, 1) };

    float sigmaD = 2.5 + 0.05 * depth;
    float3 sum = float3(0.0, 0.0, 0.0);
    float wSum = 0.0;
    [unroll]
    for (uint i = 0u; i < 4u; ++i) {
        int2 q = clamp(h0 + offs[i], int2(0, 0), int2(hDims) - 1);
        float4 v = gVolHalfTex.Load(int3(q, 0));
        float wd = exp(-abs(v.a - depth) / sigmaD);
        float w = bw[i] * wd + 1e-4;
        sum += v.rgb * w;
        wSum += w;
    }
    return sum / wSum;
}

// single-shadow-call RIS NEE for secondary reflection/refraction vertices
float3 evalSecondaryNEE(float3 pos, float3 normal, uint lightCount, inout uint rng) {
    float wSum = 0.0;
    float bestPHat = 0.0;
    float3 bestIrr = float3(0.0, 0.0, 0.0);
    float3 bestDir = float3(0.0, 1.0, 0.0);
    float bestDist = 0.0;
    bool found = false;

    if (gCB.sunDir.y > 0.01 && luminance(gCB.sunColor.rgb) > 1e-3) {
        float ndl = max(0.0, dot(normal, gCB.sunDir.xyz));
        if (ndl > 0.0) {
            float3 irr = gCB.sunColor.rgb * (ndl * 0.31830988618);
            float pHat = luminance(irr);
            wSum += pHat;
            bestPHat = pHat; bestIrr = irr; bestDir = gCB.sunDir.xyz; bestDist = 240.0;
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
    float W = min(wSum / bestPHat, 14.0);
    return min(bestIrr * (W * vis), float3(6.0, 6.0, 6.0));
}

[numthreads(8, 8, 1)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint2 px = dtId.xy;
    uint2 dims = gCB.dimsAndFrame.xy;
    if (px.x >= dims.x || px.y >= dims.y) return;

    float4 posMat = gPosMatCurr.Load(int3(px, 0));
    float4 normDepth = gNormDepthCurr.Load(int3(px, 0));
    uint packed = asuint(posMat.w);
    bool isSky = ((packed & (1u << 16)) != 0u);
    float depth = isSky ? 600.0 : normDepth.w;

    float3 volScatter = upsampleVolumetrics(px, dims, depth);

    if (isSky) {
        gSpecOut[px] = float4(sanitizeColor(volScatter), 1.0);
        return;
    }

    uint mat = voxelMat(packed & 0xFFu);
    float4 albRough = gAlbedoCurr.Load(int3(px, 0));
    float metallic = gEmissiveVolCurr.Load(int3(px, 0)).a;
    float rough = albRough.a;
    float3 directSpec = gSpecDirectCurr.Load(int3(px, 0)).rgb;
    bool isTrans = isMatTransmissive(mat);

    // fast early exit for ~90% rough diffuse pixels
    if (!isTrans && rough >= 0.36 && metallic <= 0.25) {
        gSpecOut[px] = float4(sanitizeColor(directSpec + volScatter), 1.0);
        return;
    }

    float3 pos = posMat.xyz;
    float3 normal = normDepth.xyz;
    float3 geoN = decodeFaceNormal(packed);
    uint lightCount = min(gCB.toolAction.w, MAX_EMISSIVE_LIGHTS);
    uint rng = initRng(px, gCB.dimsAndFrame.z, 521u);
    float3 viewDir = normalize(pos - gCB.camPos.xyz);

    float3 reflCol = float3(0.0, 0.0, 0.0);
    float3 refrCol = float3(0.0, 0.0, 0.0);
    float  refrTravel = 26.0;

    uint rayCount = isTrans ? 2u : 1u;
    [loop]
    for (uint r = 0u; r < rayCount; ++r) {
        float3 rRo;
        float3 rRd;
        float  rMaxD;
        uint   rIgnore = MAT_AIR;
        uint   rSteps;

        if (isTrans && r == 1u) {
            float ior = (mat == MAT_WATER) ? 1.333 : 1.5;
            rRd = refract(viewDir, normal, 1.0 / ior);
            if (dot(rRd, rRd) < 1e-4) rRd = reflect(viewDir, normal);
            else rRd = normalize(rRd);
            rRo = pos - geoN * 0.08;
            rMaxD = 150.0;
            rIgnore = mat;
            rSteps = 110u;
        } else {
            float3 refl = reflect(viewDir, normal);
            if (!isTrans) {
                float3 t, b;
                buildOrthonormalBasis(refl, t, b);
                float2 u = rand02(rng);
                float cone = rough * rough * 0.50;
                refl = normalize(refl + (t * (u.x - 0.5) + b * (u.y - 0.5)) * cone);
            }
            if (dot(refl, geoN) < 0.02) refl = normalize(refl + geoN * 0.12);
            rRo = pos + geoN * 0.08;
            rRd = refl;
            rMaxD = isTrans ? 260.0 : 145.0;
            rSteps = isTrans ? 128u : 88u;
        }

        VoxelHit h = traceVoxelRay(gMacroGrid, gBrickGrid, gBrickSubMask, gBrickData, rRo, rRd, rMaxD, rIgnore, rSteps);
        float3 col;
        if (!h.hit) {
            col = min(evalSky(rRd, gCB), float3(4.5, 4.5, 4.5));
        } else {
            float3 hAlb, hEm;
            evalBounceMaterial(h.voxelByte, gCB.camForward.w, hAlb, hEm);
            float3 direct = evalSecondaryNEE(h.worldPos, h.normal, lightCount, rng);
            // animated sunlit and crystal caustics shimmering on underwater basin floor
            if (isTrans && r == 1u && mat == MAT_WATER && h.normal.y > 0.5) {
                float caust = evalWaterCaustics(h.worldPos, gCB.camForward.w);
                direct *= (1.0 + caust * 1.45);
            }
            float3 skyAmb = evalSky(h.normal, gCB) * 0.18;
            float3 minCav = ((gCB.sceneAndFlags.z & FLAG_CAVERN_MODE) != 0u) ? float3(0.045, 0.085, 0.10) : float3(0.0, 0.0, 0.0);
            col = min(hEm, float3(5.0, 5.0, 5.0)) + hAlb * (direct + skyAmb + minCav);
        }

        if (r == 0u) {
            reflCol = col;
        } else {
            refrCol = col;
            refrTravel = h.hit ? h.t : 26.0;
        }
    }

    if (isTrans) {
        float f0 = (mat == MAT_WATER) ? 0.028 : 0.045;
        float cosI = saturate(dot(-viewDir, normal));
        float fresnel = f0 + (1.0 - f0) * pow(1.0 - cosI, 5.0);

        float3 sigma = (mat == MAT_WATER) ? float3(0.044, 0.013, 0.009) : (float3(1.0, 1.0, 1.0) - albRough.rgb) * 0.16;
        float3 trans = exp(-sigma * min(refrTravel, 60.0));
        float3 waterScatter = (mat == MAT_WATER) ? (float3(0.035, 0.12, 0.15) * (1.0 - trans)) : float3(0.0, 0.0, 0.0);
        refrCol = refrCol * trans + waterScatter;

        float3 combined = lerp(refrCol, reflCol, saturate(fresnel * 1.40 + 0.06)) + volScatter;
        gSpecOut[px] = float4(sanitizeColor(combined), 1.0);
    } else {
        float3 f0 = lerp(float3(0.04, 0.04, 0.04), albRough.rgb, metallic);
        float cosV = saturate(dot(-viewDir, normal));
        float3 F = f0 + (1.0 - f0) * pow(1.0 - cosV, 5.0);
        float3 totalSpec = directSpec + volScatter + reflCol * F * (1.0 - rough * 0.65);
        gSpecOut[px] = float4(sanitizeColor(totalSpec), 1.0);
    }
}
