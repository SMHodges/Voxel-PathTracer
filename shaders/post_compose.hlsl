// final HDR composite, ACES filmic tonemap, sRGB output, debug views, NaN audit, and pure-shader HUD

#include "voxel_common.hlsli"

BIND_CBV(FrameCB, gCB);

BIND_UAV_BUF_0(RWByteAddressBuffer, gAllocStateUAV);

BIND_SRV_TEX_0(Texture2D<float4>, gDirectDenoised);
BIND_SRV_TEX_1(Texture2D<float4>, gIndirectDenoised);
BIND_SRV_TEX_2(Texture2D<float4>, gSpecDenoised);
BIND_SRV_TEX_3(Texture2D<float4>, gPosMatCurr);
BIND_SRV_TEX_4(Texture2D<float4>, gNormDepthCurr);
BIND_SRV_TEX_5(Texture2D<float4>, gAlbedoCurr);
BIND_SRV_TEX_6(Texture2D<float4>, gEmissiveVolCurr);
BIND_SRV_TEX_7(Texture2D<float4>, gParticleOverlay);
BIND_SRV_TEX_8(Texture2D<float4>, gBloomTex);

BIND_UAV_TEX_0("rgba8", RWTexture2D<float4>, gDisplayOut);
BIND_SAMPLER_LINEAR(gLinearSamp);

// compact 4x6 bit-packed font table (24 bits per glyph - ultra crisp and fast to compile)
// glyph indices: 0..9 = '0'..'9', 10..35 = 'A'..'Z', 36 = ' ', 37 = '.', 38 = ':', 39 = '/', 40 = '-', 41 = '+'
static const uint kGlyphs[42] = {
    0x699996u, 0x262227u, 0x69124Fu, 0xE1611Eu, 0x99F111u, 0xF8E11Eu, 0x68E996u, 0xF12444u, 0x696996u, 0x697116u, // 0-9
    0x699F99u, 0xE9E99Eu, 0x698896u, 0xE9999Eu, 0xF8E88Fu, 0xF8E888u, 0x698B96u, 0x99F999u, 0x722227u, 0x311196u, // A-J
    0x9ACAA9u, 0x88888Fu, 0x9FF999u, 0x9DDBB9u, 0x699996u, 0xE99E88u, 0x6999A5u, 0xE99EA9u, 0x78611Eu, 0xF44444u, // K-T
    0x999996u, 0x999966u, 0x999FF9u, 0x996699u, 0x996444u, 0xF1248Fu,                                             // U-Z
    0x000000u, 0x000004u, 0x004040u, 0x112244u, 0x000E00u, 0x004E40u                                              // sp . : / - +
};

static const uint CH_SP    = 36u;
static const uint CH_DOT   = 37u;
static const uint CH_COLON = 38u;
static const uint CH_SLASH = 39u;
static const uint CH_DASH  = 40u;
static const uint CH_PLUS  = 41u;

uint chA(uint offset) { return 10u + offset; }

bool sampleGlyph(uint gIdx, int gx, int gy) {
    if (gIdx >= 42u || gx < 0 || gx >= 4 || gy < 0 || gy >= 6) return false;
    uint bits = kGlyphs[gIdx];
    uint bit = uint((5 - gy) * 4 + (3 - gx));
    return ((bits >> bit) & 1u) != 0u;
}

uint digitOf(uint v, uint place) {
    uint d = (v / place) % 10u;
    return d;
}

// returns glyph index for line 0..2 of top-left telemetry card at character column c
uint hudTopChar(uint row, uint c, uint allocBricks, uint activeBricks, uint emLights) {
    // row 0: "DX12   1920X1080  FPS:000  MS:00.0" or "VULKAN 1920X1080  FPS:000  MS:00.0"
    if (row == 0u) {
        bool vk = (gCB.sceneAndFlags.w != 0u);
        if (c == 0u) return vk ? chA(21) : chA(3);
        if (c == 1u) return vk ? chA(20) : chA(23);
        if (c == 2u) return vk ? chA(11) : 1u;
        if (c == 3u) return vk ? chA(10) : 2u;
        if (c == 4u) return vk ? chA(0)  : CH_SP;
        if (c == 5u) return vk ? chA(13) : CH_SP;
        if (c == 6u) return CH_SP;

        uint w = gCB.dimsAndFrame.x;
        uint h = gCB.dimsAndFrame.y;
        if (c == 7u)  return (w >= 1000u) ? digitOf(w, 1000u) : CH_SP;
        if (c == 8u)  return digitOf(w, 100u);
        if (c == 9u)  return digitOf(w, 10u);
        if (c == 10u) return digitOf(w, 1u);
        if (c == 11u) return chA(23);
        if (c == 12u) return (h >= 1000u) ? digitOf(h, 1000u) : CH_SP;
        if (c == 13u) return digitOf(h, 100u);
        if (c == 14u) return digitOf(h, 10u);
        if (c == 15u) return digitOf(h, 1u);
        if (c == 16u || c == 17u) return CH_SP;

        uint fps = uint(clamp(round(gCB.gpuTimes1.w), 0.0, 999.0));
        if (c == 18u) return chA(5);
        if (c == 19u) return chA(15);
        if (c == 20u) return chA(18);
        if (c == 21u) return CH_COLON;
        if (c == 22u) return (fps >= 100u) ? digitOf(fps, 100u) : CH_SP;
        if (c == 23u) return (fps >= 10u) ? digitOf(fps, 10u) : CH_SP;
        if (c == 24u) return digitOf(fps, 1u);
        if (c == 25u || c == 26u) return CH_SP;

        uint fms10 = uint(clamp(round(gCB.cpuAndFrame.x * 10.0), 0.0, 999.0));
        if (c == 27u) return chA(12);
        if (c == 28u) return chA(18);
        if (c == 29u) return CH_COLON;
        if (c == 30u) return (fms10 >= 100u) ? digitOf(fms10, 100u) : CH_SP;
        if (c == 31u) return digitOf(fms10, 10u);
        if (c == 32u) return CH_DOT;
        if (c == 33u) return digitOf(fms10, 1u);
        return CH_SP;
    }

    // row 1: "GPU:00.0 S:0.0 P:0.0 R:0.0 G:0.0 D:0.0"
    if (row == 1u) {
        uint tot10 = uint(clamp(round(gCB.gpuTimes1.z * 10.0), 0.0, 999.0));
        uint sim10 = uint(clamp(round(gCB.gpuTimes0.x * 10.0), 0.0, 99.0));
        uint pri10 = uint(clamp(round(gCB.gpuTimes0.y * 10.0), 0.0, 99.0));
        uint rst10 = uint(clamp(round(gCB.gpuTimes0.z * 10.0), 0.0, 99.0));
        uint gi10  = uint(clamp(round(gCB.gpuTimes0.w * 10.0), 0.0, 99.0));
        uint svg10 = uint(clamp(round(gCB.gpuTimes1.x * 10.0), 0.0, 99.0));

        if (c == 0u) return chA(6);
        if (c == 1u) return chA(15);
        if (c == 2u) return chA(20);
        if (c == 3u) return CH_COLON;
        if (c == 4u) return (tot10 >= 100u) ? digitOf(tot10, 100u) : CH_SP;
        if (c == 5u) return digitOf(tot10, 10u);
        if (c == 6u) return CH_DOT;
        if (c == 7u) return digitOf(tot10, 1u);

        if (c == 9u)  return chA(18);
        if (c == 10u) return CH_COLON;
        if (c == 11u) return digitOf(sim10, 10u);
        if (c == 12u) return CH_DOT;
        if (c == 13u) return digitOf(sim10, 1u);

        if (c == 15u) return chA(15);
        if (c == 16u) return CH_COLON;
        if (c == 17u) return digitOf(pri10, 10u);
        if (c == 18u) return CH_DOT;
        if (c == 19u) return digitOf(pri10, 1u);

        if (c == 21u) return chA(17);
        if (c == 22u) return CH_COLON;
        if (c == 23u) return digitOf(rst10, 10u);
        if (c == 24u) return CH_DOT;
        if (c == 25u) return digitOf(rst10, 1u);

        if (c == 27u) return chA(6);
        if (c == 28u) return CH_COLON;
        if (c == 29u) return digitOf(gi10, 10u);
        if (c == 30u) return CH_DOT;
        if (c == 31u) return digitOf(gi10, 1u);

        if (c == 33u) return chA(3);
        if (c == 34u) return CH_COLON;
        if (c == 35u) return digitOf(svg10, 10u);
        if (c == 36u) return CH_DOT;
        if (c == 37u) return digitOf(svg10, 1u);
        return CH_SP;
    }

    // row 2: "BRK:00000 ACT:00000 LGT:0000"
    if (row == 2u) {
        if (c == 0u) return chA(1);
        if (c == 1u) return chA(17);
        if (c == 2u) return chA(10);
        if (c == 3u) return CH_COLON;
        if (c == 4u) return digitOf(allocBricks, 10000u);
        if (c == 5u) return digitOf(allocBricks, 1000u);
        if (c == 6u) return digitOf(allocBricks, 100u);
        if (c == 7u) return digitOf(allocBricks, 10u);
        if (c == 8u) return digitOf(allocBricks, 1u);

        if (c == 10u) return chA(0);
        if (c == 11u) return chA(2);
        if (c == 12u) return chA(19);
        if (c == 13u) return CH_COLON;
        if (c == 14u) return digitOf(activeBricks, 10000u);
        if (c == 15u) return digitOf(activeBricks, 1000u);
        if (c == 16u) return digitOf(activeBricks, 100u);
        if (c == 17u) return digitOf(activeBricks, 10u);
        if (c == 18u) return digitOf(activeBricks, 1u);

        if (c == 20u) return chA(11);
        if (c == 21u) return chA(6);
        if (c == 22u) return chA(19);
        if (c == 23u) return CH_COLON;
        if (c == 24u) return digitOf(emLights, 1000u);
        if (c == 25u) return digitOf(emLights, 100u);
        if (c == 26u) return digitOf(emLights, 10u);
        if (c == 27u) return digitOf(emLights, 1u);
        return CH_SP;
    }
    return CH_SP;
}

// bottom-left status strip: "SCN:1 COURTYARD  TOOL:BLAST  VIEW:PT   FLY"
uint hudBotChar(uint c) {
    uint scn = gCB.sceneAndFlags.x;
    uint dbg = gCB.sceneAndFlags.y;
    uint tool = gCB.toolAndCam.x;
    uint camM = gCB.toolAndCam.z;
    uint paused = gCB.toolAndCam.w;

    if (c == 0u) return chA(18);
    if (c == 1u) return chA(2);
    if (c == 2u) return chA(13);
    if (c == 3u) return CH_COLON;
    if (c == 4u) return scn + 1u;
    if (c == 5u) return CH_SP;

    // scene label cols 6..14
    if (c >= 6u && c <= 14u) {
        uint k = c - 6u;
        if (scn == 0u) {
            static const uint s0[9] = { 12u, 24u, 30u, 27u, 29u, 34u, 10u, 27u, 13u }; // COURTYARD
            return s0[k];
        } else if (scn == 1u) {
            static const uint s1[9] = { 21u, 10u, 31u, 10u, 36u, 11u, 27u, 13u, 16u }; // LAVA BRDG
            return s1[k];
        } else {
            static const uint s2[9] = { 12u, 10u, 31u, 14u, 27u, 23u, 36u, 36u, 36u }; // CAVERN
            return s2[k];
        }
    }

    // tool label cols 17..26
    if (c == 17u) return chA(19);
    if (c == 18u) return CH_COLON;
    if (c >= 19u && c <= 23u) {
        uint k = c - 19u;
        if (tool == 0u) {
            static const uint t0[5] = { 11u, 21u, 10u, 28u, 29u }; // BLAST
            return t0[k];
        } else if (tool == 1u) {
            static const uint t1[5] = { 21u, 10u, 28u, 14u, 27u }; // LASER
            return t1[k];
        } else {
            static const uint t2[5] = { 11u, 27u, 30u, 28u, 17u }; // BRUSH
            return t2[k];
        }
    }

    // view label cols 26..32
    if (c == 26u) return chA(21);
    if (c == 27u) return CH_COLON;
    if (c >= 28u && c <= 32u) {
        uint k = c - 28u;
        if (dbg == 0u) {
            static const uint v0[5] = { 25u, 29u, 36u, 36u, 36u }; // PT
            return v0[k];
        } else if (dbg == 1u) {
            static const uint v1[5] = { 16u, 18u, 36u, 36u, 36u }; // GI
            return v1[k];
        } else if (dbg == 2u) {
            static const uint v2[5] = { 10u, 21u, 11u, 41u, 23u }; // ALB+N
            return v2[k];
        } else {
            static const uint v3[5] = { 28u, 29u, 14u, 25u, 28u }; // STEPS
            return v3[k];
        }
    }

    // cam mode + paused indicator cols 34..41
    if (c == 34u) return (camM == 0u) ? chA(5)  : chA(14);
    if (c == 35u) return (camM == 0u) ? chA(11) : chA(17);
    if (c == 36u) return (camM == 0u) ? chA(24) : chA(1);
    if (paused != 0u) {
        if (c == 38u) return chA(15);
        if (c == 39u) return chA(0);
        if (c == 40u) return chA(20);
        if (c == 41u) return chA(18);
    }
    return CH_SP;
}

// AgX-inspired filmic tonemapper preserving vivid crystal and lava chroma into highlights
float3 agxFilmicTonemap(float3 col) {
    // inset matrix gently rotates primaries for clean highlight rolloff
    const float3x3 agxMat = float3x3(
        0.84247906, 0.07843360, 0.07922375,
        0.04232824, 0.87846864, 0.07916613,
        0.04237565, 0.07843360, 0.87914297
    );
    const float3x3 agxInv = float3x3(
         1.19687900, -0.09802088, -0.09902974,
        -0.05289685,  1.15190313, -0.09896118,
        -0.05297163, -0.09804345,  1.15107367
    );

    float3 v = max(mul(agxMat, max(col, 0.0)), 1e-6);
    float3 logV = clamp((log2(v) + 12.47393) / 16.5, 0.0, 1.0);
    // smooth S-curve polynomial fit
    float3 x2 = logV * logV;
    float3 x4 = x2 * x2;
    float3 poly = 15.5 * x4 * x2 - 40.14 * x4 * logV + 31.96 * x4 - 6.868 * x2 * logV + 0.4298 * x2 + 0.1191 * logV - 0.00232;
    float3 outC = saturate(mul(agxInv, saturate(poly)));
    // clean filmic black toe + rich contrast + subtle chroma preservation
    outC = saturate((outC - 0.018) / 0.982);
    outC = pow(outC, 1.08);
    float l = luminance(outC);
    outC = saturate(lerp(float3(l, l, l), outC, 1.18));
    return pow(outC, 2.2); // back to linear before exact sRGB transfer
}

float3 linearToSrgb(float3 c) {
    float3 lo = c * 12.92;
    float3 hi = 1.055 * pow(max(c, 0.0), 1.0 / 2.4) - 0.055;
    return select(c <= 0.0031308, lo, hi);
}

float3 heatmapColor(float t) {
    t = saturate(t);
    float3 c0 = float3(0.06, 0.04, 0.18);
    float3 c1 = float3(0.45, 0.10, 0.45);
    float3 c2 = float3(0.92, 0.35, 0.12);
    float3 c3 = float3(0.99, 0.92, 0.35);
    if (t < 0.33) return lerp(c0, c1, t * 3.0);
    if (t < 0.66) return lerp(c1, c2, (t - 0.33) * 3.0);
    return lerp(c2, c3, (t - 0.66) * 3.0);
}

[numthreads(8, 8, 1)]
void main(uint3 dtId : SV_DispatchThreadID) {
    uint2 px = dtId.xy;
    uint2 dims = gCB.dimsAndFrame.xy;
    if (px.x >= dims.x || px.y >= dims.y) return;

    float4 posMat = gPosMatCurr.Load(int3(px, 0));
    float4 normDepth = gNormDepthCurr.Load(int3(px, 0));
    float4 albRough = gAlbedoCurr.Load(int3(px, 0));
    float4 emVol = gEmissiveVolCurr.Load(int3(px, 0));
    float3 dirIrr = gDirectDenoised.Load(int3(px, 0)).rgb;
    float3 indIrr = gIndirectDenoised.Load(int3(px, 0)).rgb;
    float3 specRad = gSpecDenoised.Load(int3(px, 0)).rgb;
    float4 part = gParticleOverlay.Load(int3(px, 0));

    uint packed = asuint(posMat.w);
    bool isSky = ((packed & (1u << 16)) != 0u);
    uint mat = voxelMat(packed & 0xFFu);
    uint steps = (packed >> 8) & 0xFFu;
    bool isActiveBrick = ((packed & (1u << 17)) != 0u);

    float3 hdr;
    if (isSky) {
        hdr = emVol.rgb + specRad;
    } else if (isMatTransmissive(mat)) {
        hdr = specRad + emVol.rgb;
    } else {
        float metallic = emVol.a;
        float3 diffAlb = albRough.rgb * (1.0 - metallic * 0.85);
        hdr = diffAlb * (dirIrr + indIrr) + specRad + emVol.rgb;
    }

    // composite dynamic debris/ember/steam particles in HDR before tonemapping
    if (part.a > 0.001) {
        hdr = hdr * (1.0 - saturate(part.a)) + part.rgb;
    }

    // hardware NaN / Inf audit across entire frame when benchmark flag is enabled
    if ((gCB.sceneAndFlags.z & FLAG_CHECK_NAN) != 0u) {
        bool bad = any(or(isnan(hdr), isinf(hdr)));
        if (bad) {
            gAllocStateUAV.InterlockedAdd(STATE_NAN_CNT, 1u);
        }
    }

    hdr = sanitizeColor(hdr);
    uint dbg = gCB.sceneAndFlags.y;
    float3 srgb;

    if (dbg == 0u) {
        // subtle distance aerial perspective + optical HDR bloom + AgX filmic + sRGB
        float2 uv = (float2(px) + 0.5) / float2(dims);
        if (!isSky && normDepth.w > 32.0) {
            float fogT = 1.0 - exp(-max(normDepth.w - 32.0, 0.0) * (gCB.skyZenith.w * 0.55));
            float3 fogCol = ((gCB.sceneAndFlags.z & FLAG_CAVERN_MODE) != 0u)
                ? float3(0.015, 0.038, 0.055)
                : (gCB.skyHorizon.rgb * gCB.sunColor.w * 0.45);
            hdr = lerp(hdr, fogCol, saturate(fogT * 0.34));
        }

        float3 bloom = gBloomTex.SampleLevel(gLinearSamp, uv, 0.0).rgb;
        float2 uvc = uv - 0.5;
        float vig = 1.0 - dot(uvc, uvc) * 0.22;
        float3 graded = (hdr * (gCB.skyHorizon.w * 1.14) + bloom * 0.28) * vig;
        srgb = linearToSrgb(agxFilmicTonemap(graded));
    } else if (dbg == 1u) {
        // indirect GI debug view
        float3 gi = isSky ? float3(0.02, 0.02, 0.03) : indIrr;
        srgb = linearToSrgb(agxFilmicTonemap(gi * gCB.skyHorizon.w * 1.45));
    } else if (dbg == 2u) {
        // split albedo (left) and world normal (right) debug view
        if (px.x == dims.x / 2u) {
            srgb = float3(1.0, 0.92, 0.35);
        } else if (px.x < dims.x / 2u) {
            srgb = isSky ? float3(0.06, 0.08, 0.12) : linearToSrgb(saturate(albRough.rgb));
        } else {
            srgb = isSky ? float3(0.06, 0.08, 0.12) : saturate(normDepth.xyz * 0.5 + 0.5);
        }
    } else {
        // ray traversal steps heatmap + active simulation brick overlay
        float3 heat = heatmapColor(float(steps) / 110.0);
        if (!isSky && isActiveBrick) {
            // subtle cyan edge-tinted highlight for active simulation bricks
            int3 vp = int3(floor(posMat.xyz - normDepth.xyz * 0.01));
            int3 lv = vp & 7;
            bool brickEdge = (lv.x == 0 || lv.y == 0 || lv.z == 0);
            heat = lerp(heat, float3(0.15, 0.98, 1.0), brickEdge ? 0.85 : 0.32);
        }
        srgb = heat;
    }

    // pure-shader HUD overlay
    if ((gCB.sceneAndFlags.z & FLAG_SHOW_HUD) != 0u) {
        const int scale = 2; // 8x12 px per 4x6 character cell
        const int cellW = 5 * scale;
        const int cellH = 8 * scale;

        // top-left telemetry card
        const int cardX0 = 14;
        const int cardY0 = 14;
        const int cardX1 = cardX0 + 39 * cellW + 14;
        const int cardY1 = cardY0 + 3 * cellH + 10;

        int ipx = int(px.x);
        int ipy = int(px.y);

        if (ipx >= cardX0 && ipx <= cardX1 && ipy >= cardY0 && ipy <= cardY1) {
            bool border = (ipx == cardX0 || ipx == cardX1 || ipy == cardY0 || ipy == cardY1);
            bool accent = (ipx >= cardX0 && ipx <= cardX0 + 3);
            srgb = lerp(srgb, float3(0.04, 0.05, 0.07), 0.78);
            if (border) srgb = float3(0.24, 0.30, 0.38);
            if (accent) srgb = (gCB.sceneAndFlags.w == 0u) ? float3(0.22, 0.85, 0.52) : float3(0.95, 0.36, 0.24);

            int lx = ipx - (cardX0 + 10);
            int ly = ipy - (cardY0 + 7);
            if (lx >= 0 && ly >= 0) {
                int col = lx / cellW;
                int row = ly / cellH;
                int gx = (lx % cellW) / scale;
                int gy = (ly % cellH) / scale;
                if (row >= 0 && row < 3 && col >= 0 && col < 38 && gx < 4 && gy < 6) {
                    uint allocB = gAllocStateUAV.Load(STATE_ALLOC_COUNT);
                    uint actB   = gAllocStateUAV.Load(STATE_ACTIVE_COUNT);
                    uint emL    = min(gAllocStateUAV.Load(STATE_EMISSIVE_CNT), MAX_EMISSIVE_LIGHTS);
                    uint g = hudTopChar(uint(row), uint(col), allocB, actB, emL);
                    if (sampleGlyph(g, gx, gy)) {
                        float3 txtCol = (row == 0 && col < 6)
                            ? ((gCB.sceneAndFlags.w == 0u) ? float3(0.45, 0.98, 0.68) : float3(1.0, 0.52, 0.38))
                            : float3(0.93, 0.95, 0.98);
                        srgb = txtCol;
                    }
                }
            }
        }

        // bottom-left status strip (single crisp row)
        int botY1 = int(dims.y) - 14;
        int botY0 = botY1 - (6 * scale + 12);
        int botX0 = 14;
        int botX1 = botX0 + 43 * cellW + 14;
        if (ipx >= botX0 && ipx <= botX1 && ipy >= botY0 && ipy <= botY1) {
            bool border = (ipx == botX0 || ipx == botX1 || ipy == botY0 || ipy == botY1);
            srgb = lerp(srgb, float3(0.04, 0.05, 0.07), 0.76);
            if (border) srgb = float3(0.24, 0.30, 0.38);

            int lx = ipx - (botX0 + 8);
            int ly = ipy - (botY0 + 6);
            if (lx >= 0 && ly >= 0 && ly < 6 * scale) {
                int col = lx / cellW;
                int gx = (lx % cellW) / scale;
                int gy = ly / scale;
                if (col >= 0 && col < 42 && gx < 4 && gy < 6) {
                    uint g = hudBotChar(uint(col));
                    if (sampleGlyph(g, gx, gy)) {
                        srgb = (col >= 38) ? float3(1.0, 0.78, 0.25) : float3(0.92, 0.95, 0.98);
                    }
                }
            }
        }

        // subtle center crosshair reticle
        int2 ctr = int2(dims / 2u);
        int2 d = abs(int2(px) - ctr);
        if ((d.x == 0 && d.y >= 4 && d.y <= 9) || (d.y == 0 && d.x >= 4 && d.x <= 9)) {
            srgb = lerp(srgb, float3(1.0, 1.0, 1.0), 0.75);
        }
    }

    gDisplayOut[px] = float4(saturate(srgb), 1.0);
}
