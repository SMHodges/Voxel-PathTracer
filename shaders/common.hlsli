#ifndef COMMON_HLSLI
#define COMMON_HLSLI

// world and sparse brickmap dimensions
static const uint WORLD_X = 512u;
static const uint WORLD_Y = 256u;
static const uint WORLD_Z = 512u;

static const uint BRICK_SIZE = 8u;
static const uint BRICK_SHIFT = 3u;
static const uint GRID_X = 64u;
static const uint GRID_Y = 32u;
static const uint GRID_Z = 64u;
static const uint GRID_TOTAL = 131072u;

static const uint MACRO_X = 16u;
static const uint MACRO_Y = 8u;
static const uint MACRO_Z = 16u;
static const uint MACRO_TOTAL = 2048u;

static const uint SUP_X = 128u;
static const uint SUP_Y = 64u;
static const uint SUP_Z = 128u;
static const uint SUP_TOTAL = 1048576u;

static const uint MAX_BRICKS = 98304u;
static const uint MAX_EMISSIVE_LIGHTS = 2048u;
static const uint MAX_PARTICLES = 32768u;
static const uint MAX_BLASTS = 64u;
static const uint MAX_ACTIVE_PER_PARITY = 16384u;

// material IDs stored in low 4 bits of each voxel byte
static const uint MAT_AIR      = 0u;
static const uint MAT_STONE    = 1u;
static const uint MAT_BRICK    = 2u;
static const uint MAT_MOSS     = 3u;
static const uint MAT_WOOD     = 4u;
static const uint MAT_SAND     = 5u;
static const uint MAT_RUBBLE   = 6u;
static const uint MAT_WATER    = 7u;
static const uint MAT_LAVA     = 8u;
static const uint MAT_FIRE     = 9u;
static const uint MAT_GLASS    = 10u;
static const uint MAT_TNT      = 11u;
static const uint MAT_CRYSTAL  = 12u;
static const uint MAT_OBSIDIAN = 13u;
static const uint MAT_METAL    = 14u;
static const uint MAT_FOLIAGE  = 15u;

// shared push constant struct - 128 bytes max across DX12 and Vulkan
struct PushConst {
    uint4 p0;
    uint4 p1;
    uint4 p2;
    uint4 p3;
    uint4 p4;
    uint4 p5;
    uint4 p6;
    uint4 p7;
};

#ifdef __spirv__
#define VK_BIND(b)     [[vk::binding(b, 0)]]
#define VK_IMGFMT(fmt) [[vk::image_format(fmt)]]
#define PUSH_CONST(name) [[vk::push_constant]] PushConst name
#else
#define VK_BIND(b)
#define VK_IMGFMT(fmt)
#define PUSH_CONST(name) ConstantBuffer<PushConst> name : register(b0, space0)
#endif

// deterministic descriptor slot macros matching both DX12 and Vulkan layouts
#define BIND_CBV(type, name) VK_BIND(0) ConstantBuffer<type> name : register(b1, space0)

#define BIND_SRV_BUF_0(type, name) VK_BIND(1)  type name : register(t0, space0)
#define BIND_SRV_BUF_1(type, name) VK_BIND(2)  type name : register(t1, space0)
#define BIND_SRV_BUF_2(type, name) VK_BIND(3)  type name : register(t2, space0)
#define BIND_SRV_BUF_3(type, name) VK_BIND(4)  type name : register(t3, space0)
#define BIND_SRV_BUF_4(type, name) VK_BIND(5)  type name : register(t4, space0)
#define BIND_SRV_BUF_5(type, name) VK_BIND(6)  type name : register(t5, space0)

#define BIND_SRV_TEX_0(type, name) VK_BIND(7)  type name : register(t6, space0)
#define BIND_SRV_TEX_1(type, name) VK_BIND(8)  type name : register(t7, space0)
#define BIND_SRV_TEX_2(type, name) VK_BIND(9)  type name : register(t8, space0)
#define BIND_SRV_TEX_3(type, name) VK_BIND(10) type name : register(t9, space0)
#define BIND_SRV_TEX_4(type, name) VK_BIND(11) type name : register(t10, space0)
#define BIND_SRV_TEX_5(type, name) VK_BIND(12) type name : register(t11, space0)
#define BIND_SRV_TEX_6(type, name) VK_BIND(13) type name : register(t12, space0)
#define BIND_SRV_TEX_7(type, name) VK_BIND(14) type name : register(t13, space0)
#define BIND_SRV_TEX_8(type, name) VK_BIND(15) type name : register(t14, space0)

#define BIND_UAV_BUF_0(type, name) VK_BIND(16) type name : register(u0, space0)
#define BIND_UAV_BUF_1(type, name) VK_BIND(17) type name : register(u1, space0)
#define BIND_UAV_BUF_2(type, name) VK_BIND(18) type name : register(u2, space0)
#define BIND_UAV_BUF_3(type, name) VK_BIND(19) type name : register(u3, space0)
#define BIND_UAV_BUF_4(type, name) VK_BIND(20) type name : register(u4, space0)
#define BIND_UAV_BUF_5(type, name) VK_BIND(21) type name : register(u5, space0)
#define BIND_UAV_BUF_6(type, name) VK_BIND(22) type name : register(u6, space0)
#define BIND_UAV_BUF_7(type, name) VK_BIND(23) type name : register(u7, space0)

#define BIND_UAV_TEX_0(fmt, type, name) VK_BIND(24) VK_IMGFMT(fmt) type name : register(u8, space0)
#define BIND_UAV_TEX_1(fmt, type, name) VK_BIND(25) VK_IMGFMT(fmt) type name : register(u9, space0)
#define BIND_UAV_TEX_2(fmt, type, name) VK_BIND(26) VK_IMGFMT(fmt) type name : register(u10, space0)
#define BIND_UAV_TEX_3(fmt, type, name) VK_BIND(27) VK_IMGFMT(fmt) type name : register(u11, space0)
#define BIND_UAV_TEX_4(fmt, type, name) VK_BIND(28) VK_IMGFMT(fmt) type name : register(u12, space0)
#define BIND_UAV_TEX_5(fmt, type, name) VK_BIND(29) VK_IMGFMT(fmt) type name : register(u13, space0)

#define BIND_SAMPLER_LINEAR(name) VK_BIND(30) SamplerState name : register(s0, space0)

// per-frame uniform buffer mirrored in sim_types.h
struct FrameCB {
    float4 camPos;          // xyz = world pos, w = tanHalfFovY
    float4 camRight;        // xyz = right * tanHalfFovX, w = aspect
    float4 camUp;           // xyz = up * tanHalfFovY, w = near
    float4 camForward;      // xyz = forward, w = timeSec

    float4 prevCamPos;      // xyz = prev world pos, w = prevTanHalfFovY
    float4 prevCamRight;    // xyz = prev right unit, w = prevAspect
    float4 prevCamUp;       // xyz = prev up unit, w = dtSec
    float4 prevCamForward;  // xyz = prev forward unit, w = sunIntensity

    float4 sunDir;          // xyz = normalized toward sun, w = sunAngularRadius
    float4 sunColor;        // rgb = sun radiance, w = skyIntensity
    float4 skyZenith;       // rgb = zenith color, w = fogDensity
    float4 skyHorizon;      // rgb = horizon color, w = exposure

    float4 jitterAndPrev;   // xy = curr pixel jitter [-0.5,0.5], zw = prev pixel jitter
    uint4  dimsAndFrame;    // x = width, y = height, z = frameIdx, w = simTick
    uint4  sceneAndFlags;   // x = sceneId (0..2), y = debugView (0..3), z = flags, w = backendId (0=DX12,1=VK)
    uint4  toolAndCam;      // x = toolId (0=blast,1=laser,2=brush), y = brushMat, z = camMode, w = paused

    // HUD telemetry populated from previous frame GPU timestamps
    float4 gpuTimes0;       // x = simMs, y = primaryMs, z = restirMs, w = giMs
    float4 gpuTimes1;       // x = svgfMs, y = postMs, z = totalGpuMs, w = fps
    float4 cpuAndFrame;     // x = frameMs, y = brushRadius, z = cursorX, w = cursorY
    uint4  toolAction;      // x = actionMask (bit0=fire, bit1=raypick), y = blastRadiusBits, z = collapseActive, w = emissiveLightCount
};

// sceneAndFlags.z bits
static const uint FLAG_SHOW_HUD      = 1u << 0;
static const uint FLAG_RESET_HISTORY = 1u << 1;
static const uint FLAG_CAVERN_MODE   = 1u << 2;
static const uint FLAG_CHECK_NAN     = 1u << 3;

// shared GPU structures
struct EmissiveLight {
    float4 posRadius;   // xyz = world center, w = radius
    float4 colorPower;  // rgb = radiance, w = scalar power
};

struct Particle {
    float4 posLife;     // xyz = world pos, w = remaining life sec
    float4 velSize;     // xyz = velocity, w = size
    uint4  meta;        // x = packed voxel byte, y = type (0=debris,1=ember,2=steam), z = seed, w = pad
};

struct BlastEvent {
    float4 posRadius;   // xyz = world pos, w = radius
    float4 dirParams;   // xyz = laser dir (if type==1), w = strength
    uint4  info;        // x = type (0=blast,1=laser,2=brush), y = materialByte, z = pad, w = pad
};

// shared hash and rng utilities
uint pcgHash(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

uint initRng(uint2 px, uint frameIdx, uint salt) {
    return pcgHash(px.x + pcgHash(px.y + pcgHash(frameIdx * 1664525u + salt)));
}

float rand01(inout uint state) {
    state = pcgHash(state);
    return float(state & 0x00FFFFFFu) * (1.0 / 16777216.0);
}

float2 rand02(inout uint state) {
    return float2(rand01(state), rand01(state));
}

float luminance(float3 c) {
    return dot(c, float3(0.2126, 0.7152, 0.0722));
}

float3 sanitizeColor(float3 c) {
    bool3 bad = or(isnan(c), isinf(c));
    c = select(bad, float3(0.0, 0.0, 0.0), c);
    return clamp(c, 0.0, 65000.0);
}

void buildOrthonormalBasis(float3 n, out float3 t, out float3 b) {
    float s = (n.z >= 0.0) ? 1.0 : -1.0;
    float a = -1.0 / (s + n.z);
    float d = n.x * n.y * a;
    t = float3(1.0 + s * n.x * n.x * a, s * d, -s * n.x);
    b = float3(d, s + n.y * n.y * a, -n.y);
}

float3 sampleCosineHemisphere(float2 u, float3 n, out float pdf) {
    float r = sqrt(u.x);
    float phi = 6.28318530718 * u.y;
    float x = r * cos(phi);
    float y = r * sin(phi);
    float z = sqrt(max(0.0, 1.0 - u.x));
    float3 t, b;
    buildOrthonormalBasis(n, t, b);
    pdf = max(z * 0.31830988618, 1e-4);
    return normalize(t * x + b * y + n * z);
}

float3 sampleCone(float2 u, float3 axis, float cosThetaMax) {
    float cosTheta = lerp(cosThetaMax, 1.0, u.x);
    float sinTheta = sqrt(max(0.0, 1.0 - cosTheta * cosTheta));
    float phi = 6.28318530718 * u.y;
    float3 t, b;
    buildOrthonormalBasis(axis, t, b);
    return normalize(t * (cos(phi) * sinTheta) + b * (sin(phi) * sinTheta) + axis * cosTheta);
}

// 3D value noise for procedural scenes and micro-detail
float hash31(int3 p) {
    uint h = pcgHash(uint(p.x) + pcgHash(uint(p.y) + pcgHash(uint(p.z))));
    return float(h & 0x00FFFFFFu) * (1.0 / 16777216.0);
}

float valueNoise3D(float3 p) {
    int3 i = int3(floor(p));
    float3 f = frac(p);
    f = f * f * (3.0 - 2.0 * f);
    float n000 = hash31(i + int3(0, 0, 0));
    float n100 = hash31(i + int3(1, 0, 0));
    float n010 = hash31(i + int3(0, 1, 0));
    float n110 = hash31(i + int3(1, 1, 0));
    float n001 = hash31(i + int3(0, 0, 1));
    float n101 = hash31(i + int3(1, 0, 1));
    float n011 = hash31(i + int3(0, 1, 1));
    float n111 = hash31(i + int3(1, 1, 1));
    float nx00 = lerp(n000, n100, f.x);
    float nx10 = lerp(n010, n110, f.x);
    float nx01 = lerp(n001, n101, f.x);
    float nx11 = lerp(n011, n111, f.x);
    float nxy0 = lerp(nx00, nx10, f.y);
    float nxy1 = lerp(nx01, nx11, f.y);
    return lerp(nxy0, nxy1, f.z);
}

float fbm3D(float3 p) {
    float v = 0.0;
    float a = 0.5;
    for (int i = 0; i < 4; ++i) {
        v += a * valueNoise3D(p);
        p = p * 2.03 + float3(17.1, 31.7, 11.3);
        a *= 0.5;
    }
    return v;
}

// physical sky evaluation shared by primary, GI, and reflections
float3 evalSky(float3 dir, FrameCB cb) {
    float3 d = normalize(dir);
    if ((cb.sceneAndFlags.z & FLAG_CAVERN_MODE) != 0u) {
        // dark cavern ambient with subtle skylight glow upward
        float up = saturate(d.y * 0.5 + 0.5);
        float3 cav = lerp(cb.skyHorizon.rgb, cb.skyZenith.rgb, up * up);
        float sunCos = max(0.0, dot(d, cb.sunDir.xyz));
        float sunDisk = smoothstep(0.996, 0.9992, sunCos);
        return cav * cb.sunColor.w + cb.sunColor.rgb * sunDisk * 3.0;
    }
    float elev = saturate(d.y);
    float horizon = pow(1.0 - elev, 4.0);
    float3 sky = lerp(cb.skyZenith.rgb, cb.skyHorizon.rgb, horizon);
    if (d.y < 0.0) {
        sky = lerp(cb.skyHorizon.rgb, cb.skyHorizon.rgb * 0.18, saturate(-d.y * 4.5));
    }
    float sunCos = max(0.0, dot(d, cb.sunDir.xyz));
    float mie = pow(sunCos, 10.0) * 0.35 + pow(sunCos, 96.0) * 1.4;
    float cosRad = cos(max(cb.sunDir.w, 0.008));
    float sunDisk = smoothstep(cosRad - 0.0008, cosRad + 0.0002, sunCos);
    float3 res = sky * cb.sunColor.w + cb.sunColor.rgb * (mie * 0.25 + sunDisk * 8.0);
    return res;
}

#endif
