// SVGF temporal accumulation and variance estimation (zero UAV reads for full portability)

#include "voxel_common.hlsli"

PUSH_CONST(gPC);

BIND_CBV(FrameCB, gCB);

BIND_SRV_BUF_0(StructuredBuffer<float4>, gHistMomentsPrev);
BIND_UAV_BUF_0(RWStructuredBuffer<float4>, gHistMomentsCurr);

// mode 0 bindings: t0=directRaw, t1=indirectRaw, t2=posMatCurr, t3=normDepthCurr, t4=posMatPrev, t5=normDepthPrev, t6=histDirectPrev, t7=histIndirectPrev
// mode 1 bindings: t0=specRaw,   t1=histSpecPrev, t2=posMatCurr, t3=normDepthCurr, t4=posMatPrev, t5=normDepthPrev
BIND_SRV_TEX_0(Texture2D<float4>, gTex0);
BIND_SRV_TEX_1(Texture2D<float4>, gTex1);
BIND_SRV_TEX_2(Texture2D<float4>, gPosMatCurr);
BIND_SRV_TEX_3(Texture2D<float4>, gNormDepthCurr);
BIND_SRV_TEX_4(Texture2D<float4>, gPosMatPrev);
BIND_SRV_TEX_5(Texture2D<float4>, gNormDepthPrev);
BIND_SRV_TEX_6(Texture2D<float4>, gHistDirectPrev);
BIND_SRV_TEX_7(Texture2D<float4>, gHistIndirectPrev);

BIND_UAV_TEX_0("rgba16f", RWTexture2D<float4>, gOut0);
BIND_UAV_TEX_1("rgba16f", RWTexture2D<float4>, gOut1);

float3 decodeFaceN(uint packed) {
    uint fid = (packed >> 18) & 7u;
    if (fid == 0u) return float3(1.0, 0.0, 0.0);
    if (fid == 1u) return float3(-1.0, 0.0, 0.0);
    if (fid == 2u) return float3(0.0, 1.0, 0.0);
    if (fid == 3u) return float3(0.0, -1.0, 0.0);
    if (fid == 4u) return float3(0.0, 0.0, 1.0);
    return float3(0.0, 0.0, -1.0);
}

bool computePrevPixel(float3 worldPos, uint2 dims, out float2 outPrevPx) {
    float3 rel = worldPos - gCB.prevCamPos.xyz;
    float pz = dot(rel, gCB.prevCamForward.xyz);
    if (pz <= 0.05) {
        outPrevPx = float2(-10.0, -10.0);
        return false;
    }
    float pxNdc = dot(rel, gCB.prevCamRight.xyz) / (pz * gCB.prevCamPos.w * gCB.prevCamRight.w);
    float pyNdc = dot(rel, gCB.prevCamUp.xyz) / (pz * gCB.prevCamPos.w);
    float2 uv = float2(pxNdc * 0.5 + 0.5, 0.5 - pyNdc * 0.5);
    outPrevPx = uv * float2(dims) - 0.5;
    return all(uv >= float2(0.0, 0.0)) && all(uv <= float2(1.0, 1.0));
}

bool isTapConsistent(int2 tapPx, uint2 dims, float3 pos, float3 normal, float3 geoN, float depth, uint mat) {
    if (any(tapPx < int2(0, 0)) || any(tapPx >= int2(dims))) return false;
    float4 pPM = gPosMatPrev.Load(int3(tapPx, 0));
    uint pPack = asuint(pPM.w);
    if ((pPack & (1u << 16)) != 0u) return false;
    uint pMat = voxelMat(pPack & 0xFFu);
    if (isMatTransmissive(pMat) != isMatTransmissive(mat)) return false;

    float4 pND = gNormDepthPrev.Load(int3(tapPx, 0));
    if (dot(normal, pND.xyz) < 0.88) return false;
    if (abs(dot(pPM.xyz - pos, geoN)) > 1.25) return false;
    if (abs(pND.w - depth) > 0.07 * depth + 1.4) return false;
    return true;
}

[numthreads(8, 8, 1)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint2 px = dtId.xy;
    uint2 dims = gCB.dimsAndFrame.xy;
    if (px.x >= dims.x || px.y >= dims.y) return;

    uint mode = gPC.p0.x;
    uint pIdx = px.y * dims.x + px.x;

    float4 posMat = gPosMatCurr.Load(int3(px, 0));
    uint packed = asuint(posMat.w);
    bool isSky = ((packed & (1u << 16)) != 0u);
    if (isSky) {
        if (mode == 0u) {
            gOut0[px] = float4(0.0, 0.0, 0.0, 0.0);
            gOut1[px] = float4(0.0, 0.0, 0.0, 0.0);
            gHistMomentsCurr[pIdx] = float4(0.0, 0.0, 0.0, 0.0);
        } else {
            // temporally accumulate volumetric sun shafts on sky pixels
            float3 curSpec = gTex0.Load(int3(px, 0)).rgb;
            float3 outSpec = curSpec;
            if ((gCB.sceneAndFlags.z & FLAG_RESET_HISTORY) == 0u) {
                float2 prevPosF;
                if (computePrevPixel(posMat.xyz, dims, prevPosF)) {
                    int2 q = clamp(int2(round(prevPosF)), int2(0, 0), int2(dims) - 1);
                    uint qPack = asuint(gPosMatPrev.Load(int3(q, 0)).w);
                    if ((qPack & (1u << 16)) != 0u) {
                        outSpec = lerp(gTex1.Load(int3(q, 0)).rgb, curSpec, 0.10);
                    }
                }
            }
            gOut0[px] = float4(sanitizeColor(outSpec), 1.0);
        }
        return;
    }

    float4 normDepth = gNormDepthCurr.Load(int3(px, 0));
    float3 pos = posMat.xyz;
    float3 normal = normDepth.xyz;
    float3 geoN = decodeFaceN(packed);
    float depth = normDepth.w;
    uint mat = voxelMat(packed & 0xFFu);
    bool activeBrick = ((packed & (1u << 17)) != 0u);
    bool resetHist = ((gCB.sceneAndFlags.z & FLAG_RESET_HISTORY) != 0u);

    float2 prevPosF;
    bool validProj = !resetHist && computePrevPixel(pos, dims, prevPosF);
    int2 p00 = int2(floor(prevPosF));
    float2 f = frac(prevPosF);

    float w00 = (1.0 - f.x) * (1.0 - f.y);
    float w10 = f.x * (1.0 - f.y);
    float w01 = (1.0 - f.x) * f.y;
    float w11 = f.x * f.y;

    int2 taps[4] = { p00, p00 + int2(1, 0), p00 + int2(0, 1), p00 + int2(1, 1) };
    float tw[4]  = { w00, w10, w01, w11 };

    if (mode == 0u) {
        float3 curDir = gTex0.Load(int3(px, 0)).rgb;

        // checkerboard GI reconstruction for pixels not traced on this frame parity
        bool giTraced = (((px.x ^ px.y ^ gCB.dimsAndFrame.z) & 1u) == 0u);
        float3 curInd;
        if (giTraced) {
            curInd = gTex1.Load(int3(px, 0)).rgb;
        } else {
            // gather edge-aware average of the 4 orthogonal traced checkerboard neighbors
            static const int2 cOffs[4] = { int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
            float3 sumN = float3(0.0, 0.0, 0.0);
            float wN = 0.0;
            [unroll]
            for (uint ci = 0u; ci < 4u; ++ci) {
                int2 q = clamp(int2(px) + cOffs[ci], int2(0, 0), int2(dims) - 1);
                float4 qND = gNormDepthCurr.Load(int3(q, 0));
                if (qND.w < 0.0) continue;
                float nMatch = pow(max(0.0, dot(normal, qND.xyz)), 16.0);
                float dMatch = exp(-abs(qND.w - depth) / (0.8 + 0.04 * depth));
                float w = nMatch * dMatch + 1e-4;
                sumN += gTex1.Load(int3(q, 0)).rgb * w;
                wN += w;
            }
            curInd = (wN > 1e-3) ? (sumN / wN) : float3(0.0, 0.0, 0.0);
        }

        // 3x3 neighborhood moments for disocclusion fallback and soft clamp
        float3 indMean = float3(0.0, 0.0, 0.0);
        float3 indM2 = float3(0.0, 0.0, 0.0);
        float3 dirMean = float3(0.0, 0.0, 0.0);
        float3 dirM2 = float3(0.0, 0.0, 0.0);
        float nWeight = 0.0;
        [unroll]
        for (int oy = -1; oy <= 1; ++oy) {
            [unroll]
            for (int ox = -1; ox <= 1; ++ox) {
                int2 q = clamp(int2(px) + int2(ox, oy), int2(0, 0), int2(dims) - 1);
                float4 qND = gNormDepthCurr.Load(int3(q, 0));
                if (qND.w < 0.0 || dot(normal, qND.xyz) < 0.85 || abs(qND.w - depth) > 0.08 * depth + 1.5) continue;
                float3 d = gTex0.Load(int3(q, 0)).rgb;
                dirMean += d; dirM2 += d * d;
                // accumulate indirect variance from traced checkerboard pixels only
                if ((((uint(q.x) ^ uint(q.y) ^ gCB.dimsAndFrame.z) & 1u) == 0u)) {
                    float3 g = gTex1.Load(int3(q, 0)).rgb;
                    indMean += g; indM2 += g * g;
                }
                nWeight += 1.0;
            }
        }
        float invNW = 1.0 / max(nWeight, 1.0);
        dirMean *= invNW; dirM2 = max(dirM2 * invNW - dirMean * dirMean, float3(0.0, 0.0, 0.0));
        float invIndW = 2.0 / max(nWeight, 1.0);
        indMean *= invIndW; indM2 = max(indM2 * invIndW - indMean * indMean, float3(0.0, 0.0, 0.0));

        float3 histDir = float3(0.0, 0.0, 0.0);
        float3 histInd = float3(0.0, 0.0, 0.0);
        float4 histMom = float4(0.0, 0.0, 0.0, 0.0);
        float wSum = 0.0;

        if (validProj) {
            [unroll]
            for (uint i = 0u; i < 4u; ++i) {
                if (isTapConsistent(taps[i], dims, pos, normal, geoN, depth, mat)) {
                    float w = tw[i];
                    histDir += gHistDirectPrev.Load(int3(taps[i], 0)).rgb * w;
                    histInd += gHistIndirectPrev.Load(int3(taps[i], 0)).rgb * w;
                    histMom += gHistMomentsPrev[uint(taps[i].y) * dims.x + uint(taps[i].x)] * w;
                    wSum += w;
                }
            }
        }

        float3 outDir = curDir;
        float3 outInd = curInd;
        float dirVar = max(luminance(dirM2), 0.02);
        float indVar = max(luminance(indM2), 0.04);
        float4 outMom;

        float lDir = luminance(curDir);
        float lInd = luminance(curInd);

        if (wSum > 0.05) {
            float invW = 1.0 / wSum;
            histDir *= invW;
            histInd *= invW;
            histMom *= invW;

            // limit history length on active simulation bricks to prevent ghosting
            float maxHist = activeBrick ? 6.0 : 28.0;
            float histLen = min(histMom.w + 1.0, maxHist);
            float alpha = max(1.0 / histLen, activeBrick ? 0.16 : 0.045);

            // gentle variance-box clamp on direct history so moving shadows stay responsive
            float3 dirStd = sqrt(dirM2) * 3.5 + 0.15;
            histDir = clamp(histDir, max(dirMean - dirStd, float3(0.0, 0.0, 0.0)), dirMean + dirStd);

            outDir = lerp(histDir, curDir, alpha);
            float indAlpha = giTraced ? alpha : (alpha * 0.35);
            outInd = lerp(histInd, curInd, indAlpha);

            float m1Dir = lerp(histMom.x, lDir, alpha);
            float m2Dir = lerp(histMom.y, lDir * lDir, alpha);
            float m1Ind = lerp(histMom.z, lInd, alpha);
            outMom = float4(m1Dir, m2Dir, m1Ind, histLen);

            if (histLen >= 4.0) {
                dirVar = max(m2Dir - m1Dir * m1Dir, 0.0);
                indVar = max(abs(lInd - m1Ind) * abs(lInd - m1Ind), luminance(indM2) * 0.45);
            } else {
                // boost spatial filter variance immediately after disocclusion
                dirVar = max(luminance(dirM2) * 1.6, 0.05);
                indVar = max(luminance(indM2) * 2.0, 0.10);
            }
        } else {
            outMom = float4(lDir, lDir * lDir, lInd, 1.0);
            dirVar = max(luminance(dirM2) * 2.0, 0.08);
            indVar = max(luminance(indM2) * 2.5, 0.15);
        }

        gOut0[px] = float4(sanitizeColor(outDir), clamp(dirVar, 0.0, 100.0));
        gOut1[px] = float4(sanitizeColor(outInd), clamp(indVar, 0.0, 100.0));
        gHistMomentsCurr[pIdx] = outMom;
    } else {
        // mode 1 - temporal filter for specular, water, and glass reflections/refractions
        float3 curSpec = gTex0.Load(int3(px, 0)).rgb;
        float3 histSpec = float3(0.0, 0.0, 0.0);
        float wSum = 0.0;

        if (validProj) {
            [unroll]
            for (uint i = 0u; i < 4u; ++i) {
                if (isTapConsistent(taps[i], dims, pos, normal, geoN, depth, mat)) {
                    float w = tw[i];
                    histSpec += gTex1.Load(int3(taps[i], 0)).rgb * w;
                    wSum += w;
                }
            }
        }

        float3 outSpec = curSpec;
        if (wSum > 0.05) {
            histSpec /= wSum;
            float alpha = isMatTransmissive(mat) ? 0.14 : (activeBrick ? 0.18 : 0.10);
            outSpec = lerp(histSpec, curSpec, alpha);
        }
        gOut0[px] = float4(sanitizeColor(outSpec), 1.0);
    }
}
