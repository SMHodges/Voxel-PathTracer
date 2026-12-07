// SVGF edge-stopping a-trous wavelet filter for direct, indirect, and specular irradiance

#include "voxel_common.hlsli"

PUSH_CONST(gPC);

BIND_CBV(FrameCB, gCB);

BIND_SRV_TEX_0(Texture2D<float4>, gDirectIn);
BIND_SRV_TEX_1(Texture2D<float4>, gIndirectIn);
BIND_SRV_TEX_2(Texture2D<float4>, gSpecIn);
BIND_SRV_TEX_3(Texture2D<float4>, gPosMatCurr);
BIND_SRV_TEX_4(Texture2D<float4>, gNormDepthCurr);

BIND_UAV_TEX_0("rgba16f", RWTexture2D<float4>, gDirectOut);
BIND_UAV_TEX_1("rgba16f", RWTexture2D<float4>, gIndirectOut);
BIND_UAV_TEX_2("rgba16f", RWTexture2D<float4>, gSpecOut);

float3 decodeFaceN(uint packed) {
    uint fid = (packed >> 18) & 7u;
    if (fid == 0u) return float3(1.0, 0.0, 0.0);
    if (fid == 1u) return float3(-1.0, 0.0, 0.0);
    if (fid == 2u) return float3(0.0, 1.0, 0.0);
    if (fid == 3u) return float3(0.0, -1.0, 0.0);
    if (fid == 4u) return float3(0.0, 0.0, 1.0);
    return float3(0.0, 0.0, -1.0);
}

[numthreads(8, 8, 1)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint2 px = dtId.xy;
    uint2 dims = gCB.dimsAndFrame.xy;
    if (px.x >= dims.x || px.y >= dims.y) return;

    float4 posMat = gPosMatCurr.Load(int3(px, 0));
    uint packed = asuint(posMat.w);
    int step = int(max(gPC.p0.x, 1u));
    if ((packed & (1u << 16)) != 0u) {
        // softly filter volumetric sky scatter across neighboring sky pixels
        float3 sumS = gSpecIn.Load(int3(px, 0)).rgb;
        float wS = 1.0;
        [unroll]
        for (int ky = -1; ky <= 1; ++ky) {
            [unroll]
            for (int kx = -1; kx <= 1; ++kx) {
                if (kx == 0 && ky == 0) continue;
                int2 q = clamp(int2(px) + int2(kx * step, ky * step), int2(0, 0), int2(dims) - 1);
                if ((asuint(gPosMatCurr.Load(int3(q, 0)).w) & (1u << 16)) != 0u) {
                    sumS += gSpecIn.Load(int3(q, 0)).rgb * 0.5;
                    wS += 0.5;
                }
            }
        }
        gDirectOut[px] = float4(0.0, 0.0, 0.0, 0.0);
        gIndirectOut[px] = float4(0.0, 0.0, 0.0, 0.0);
        gSpecOut[px] = float4(sanitizeColor(sumS / wS), 1.0);
        return;
    }

    float4 dirC = gDirectIn.Load(int3(px, 0));
    float4 indC = gIndirectIn.Load(int3(px, 0));
    float4 spcC = gSpecIn.Load(int3(px, 0));

    uint mat = voxelMat(packed & 0xFFu);
    if (isMatTransmissive(mat)) {
        // mild step-1 denoise on water/glass keeps ripples crisp while removing underwater noise
        if (step <= 2) {
            float3 sumW = spcC.rgb;
            float wW = 1.0;
            float l0 = luminance(spcC.rgb);
            [unroll]
            for (int ky = -1; ky <= 1; ++ky) {
                [unroll]
                for (int kx = -1; kx <= 1; ++kx) {
                    if (kx == 0 && ky == 0) continue;
                    int2 q = clamp(int2(px) + int2(kx * step, ky * step), int2(0, 0), int2(dims) - 1);
                    uint qm = voxelMat(asuint(gPosMatCurr.Load(int3(q, 0)).w) & 0xFFu);
                    if (qm == mat) {
                        float3 qs = gSpecIn.Load(int3(q, 0)).rgb;
                        float wl = exp(-abs(l0 - luminance(qs)) * 1.4) * 0.45;
                        sumW += qs * wl;
                        wW += wl;
                    }
                }
            }
            spcC.rgb = sanitizeColor(sumW / wW);
        }
        gDirectOut[px] = dirC;
        gIndirectOut[px] = indC;
        gSpecOut[px] = spcC;
        return;
    }

    float4 nd0 = gNormDepthCurr.Load(int3(px, 0));
    float3 pos0 = posMat.xyz;
    float3 n0 = nd0.xyz;
    float3 geoN0 = decodeFaceN(packed);
    float d0 = nd0.w;
    float lDir0 = luminance(dirC.rgb);
    float lInd0 = luminance(indC.rgb);

    float sigmaDir = 2.8 * sqrt(max(dirC.a, 1e-4)) + 0.04;
    float sigmaInd = 3.8 * sqrt(max(indC.a, 1e-4)) + 0.08;
    float sigmaPlane = 0.55 + 0.008 * d0;

    static const float kw[3] = { 0.25, 0.5, 0.25 };

    float3 sumDir = dirC.rgb;
    float  sumDirVar = dirC.a;
    float  wDirSum = 1.0;

    float3 sumInd = indC.rgb;
    float  sumIndVar = indC.a;
    float  wIndSum = 1.0;

    float3 sumSpc = spcC.rgb;
    float  wSpcSum = 1.0;

    [unroll]
    for (int ky = -1; ky <= 1; ++ky) {
        [unroll]
        for (int kx = -1; kx <= 1; ++kx) {
            if (kx == 0 && ky == 0) continue;
            int2 q = int2(px) + int2(kx * step, ky * step);
            if (any(q < int2(0, 0)) || any(q >= int2(dims))) continue;

            float4 qPM = gPosMatCurr.Load(int3(q, 0));
            uint qPack = asuint(qPM.w);
            if ((qPack & (1u << 16)) != 0u) continue;
            if (isMatTransmissive(voxelMat(qPack & 0xFFu))) continue;

            float4 qND = gNormDepthCurr.Load(int3(q, 0));
            float nDot = max(0.0, dot(n0, qND.xyz));
            if (nDot < 0.72) continue;
            float wN = pow(nDot, 28.0);

            float planeDist = abs(dot(qPM.xyz - pos0, geoN0));
            float wZ = exp(-planeDist / sigmaPlane);

            float wGeom = kw[kx + 1] * kw[ky + 1] * wN * wZ * 4.0;
            if (wGeom < 1e-4) continue;

            float4 qDir = gDirectIn.Load(int3(q, 0));
            float4 qInd = gIndirectIn.Load(int3(q, 0));
            float4 qSpc = gSpecIn.Load(int3(q, 0));

            float wDir = wGeom * exp(-abs(lDir0 - luminance(qDir.rgb)) / sigmaDir);
            float wInd = wGeom * exp(-abs(lInd0 - luminance(qInd.rgb)) / sigmaInd);
            float wSpc = wGeom * ((step <= 2) ? 0.35 : 0.08);

            sumDir += qDir.rgb * wDir;
            sumDirVar += qDir.a * wDir * wDir;
            wDirSum += wDir;

            sumInd += qInd.rgb * wInd;
            sumIndVar += qInd.a * wInd * wInd;
            wIndSum += wInd;

            sumSpc += qSpc.rgb * wSpc;
            wSpcSum += wSpc;
        }
    }

    float invWD = 1.0 / max(wDirSum, 1e-5);
    float invWI = 1.0 / max(wIndSum, 1e-5);
    float invWS = 1.0 / max(wSpcSum, 1e-5);

    gDirectOut[px] = float4(sanitizeColor(sumDir * invWD), sumDirVar * invWD * invWD);
    gIndirectOut[px] = float4(sanitizeColor(sumInd * invWI), sumIndVar * invWI * invWI);
    gSpecOut[px] = float4(sanitizeColor(sumSpc * invWS), 1.0);
}
