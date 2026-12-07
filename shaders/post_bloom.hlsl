// multi-scale Dual-Kawase HDR bloom (extract 1/2 -> downsample 1/4, 1/8 -> tent upsample 1/4, 1/2)

#include "voxel_common.hlsli"

PUSH_CONST(gPC);

BIND_CBV(FrameCB, gCB);

// mode 0 uses SRV 0..6 for HDR bright extract - modes 1 and 2 use SRV 0 (src) and SRV 1 (add)
BIND_SRV_TEX_0(Texture2D<float4>, gTex0);
BIND_SRV_TEX_1(Texture2D<float4>, gTex1);
BIND_SRV_TEX_2(Texture2D<float4>, gTex2);
BIND_SRV_TEX_3(Texture2D<float4>, gTex3);
BIND_SRV_TEX_4(Texture2D<float4>, gTex4);
BIND_SRV_TEX_5(Texture2D<float4>, gTex5);
BIND_SRV_TEX_6(Texture2D<float4>, gTex6);

BIND_UAV_TEX_0("rgba16f", RWTexture2D<float4>, gOutTex);
BIND_SAMPLER_LINEAR(gLinearSamp);

float3 softBloomThreshold(float3 c, float thresh, float knee) {
    float br = max(c.r, max(c.g, c.b));
    float soft = clamp(br - thresh + knee, 0.0, 2.0 * knee);
    soft = (soft * soft) / max(4.0 * knee, 1e-4);
    float contrib = max(soft, br - thresh) / max(br, 1e-4);
    return min(c * contrib, float3(10.0, 10.0, 10.0));
}

float3 reconstructHdr(int2 px) {
    float4 pm = gTex3.Load(int3(px, 0));
    uint packed = asuint(pm.w);
    bool isSky = ((packed & (1u << 16)) != 0u);
    uint mat = voxelMat(packed & 0xFFu);
    float3 dirIrr = gTex0.Load(int3(px, 0)).rgb;
    float3 indIrr = gTex1.Load(int3(px, 0)).rgb;
    float3 spcRad = gTex2.Load(int3(px, 0)).rgb;
    float4 albR   = gTex4.Load(int3(px, 0));
    float4 emVol  = gTex5.Load(int3(px, 0));
    float4 part   = gTex6.Load(int3(px, 0));

    float3 hdr;
    if (isSky) hdr = emVol.rgb * 0.25 + spcRad; // avoid over-blooming daytime sky dome
    else if (isMatTransmissive(mat)) hdr = spcRad + emVol.rgb;
    else hdr = albR.rgb * (1.0 - emVol.a * 0.85) * (dirIrr + indIrr) + spcRad + emVol.rgb;

    if (part.a > 0.001) hdr = hdr * (1.0 - saturate(part.a)) + part.rgb;
    return sanitizeColor(hdr);
}

[numthreads(8, 8, 1)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint mode = gPC.p0.x;
    uint2 dstDims = gPC.p0.yz;
    uint2 px = dtId.xy;
    if (px.x >= dstDims.x || px.y >= dstDims.y) return;

    if (mode == 0u) {
        // half-res bright-pass extract from full-res denoised HDR channels
        int2 fullMax = int2(gCB.dimsAndFrame.xy) - 1;
        int2 b = int2(px * 2u);
        float3 c0 = reconstructHdr(clamp(b, int2(0, 0), fullMax));
        float3 c1 = reconstructHdr(clamp(b + int2(1, 0), int2(0, 0), fullMax));
        float3 c2 = reconstructHdr(clamp(b + int2(0, 1), int2(0, 0), fullMax));
        float3 c3 = reconstructHdr(clamp(b + int2(1, 1), int2(0, 0), fullMax));
        float3 avg = (c0 + c1 + c2 + c3) * 0.25;
        float3 bright = softBloomThreshold(avg * gCB.skyHorizon.w, 1.15, 0.55);
        gOutTex[px] = float4(sanitizeColor(bright), 1.0);
        return;
    }

    float2 invDst = 1.0 / float2(dstDims);
    float2 uv = (float2(px) + 0.5) * invDst;

    if (mode == 1u) {
        // Dual-Kawase 5-tap downsample blur
        float2 off = invDst * 0.85;
        float3 s = gTex0.SampleLevel(gLinearSamp, uv, 0.0).rgb * 0.5;
        s += gTex0.SampleLevel(gLinearSamp, uv + float2(-off.x, -off.y), 0.0).rgb * 0.125;
        s += gTex0.SampleLevel(gLinearSamp, uv + float2( off.x, -off.y), 0.0).rgb * 0.125;
        s += gTex0.SampleLevel(gLinearSamp, uv + float2(-off.x,  off.y), 0.0).rgb * 0.125;
        s += gTex0.SampleLevel(gLinearSamp, uv + float2( off.x,  off.y), 0.0).rgb * 0.125;
        gOutTex[px] = float4(sanitizeColor(s), 1.0);
        return;
    }

    // mode 2 - Dual-Kawase 9-tap tent upsample + additive combine with finer mip
    float2 off = invDst * 1.35;
    float3 up = gTex0.SampleLevel(gLinearSamp, uv, 0.0).rgb * 0.25;
    up += (gTex0.SampleLevel(gLinearSamp, uv + float2(-off.x, 0.0), 0.0).rgb
        +  gTex0.SampleLevel(gLinearSamp, uv + float2( off.x, 0.0), 0.0).rgb
        +  gTex0.SampleLevel(gLinearSamp, uv + float2(0.0, -off.y), 0.0).rgb
        +  gTex0.SampleLevel(gLinearSamp, uv + float2(0.0,  off.y), 0.0).rgb) * 0.125;
    up += (gTex0.SampleLevel(gLinearSamp, uv + float2(-off.x, -off.y), 0.0).rgb
        +  gTex0.SampleLevel(gLinearSamp, uv + float2( off.x, -off.y), 0.0).rgb
        +  gTex0.SampleLevel(gLinearSamp, uv + float2(-off.x,  off.y), 0.0).rgb
        +  gTex0.SampleLevel(gLinearSamp, uv + float2( off.x,  off.y), 0.0).rgb) * 0.0625;

    float3 finer = gTex1.SampleLevel(gLinearSamp, uv, 0.0).rgb;
    gOutTex[px] = float4(sanitizeColor(finer * 0.65 + up * 0.65), 1.0);
}
