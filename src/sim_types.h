#pragma once

// CPU mirrors of GPU buffers, constants, and CLI configuration

#include "gpu.h"
#include <cstdint>

struct Float4 { float x, y, z, w; };
struct Uint4  { uint32_t x, y, z, w; };

struct PushConstCPU {
    Uint4 p0{}, p1{}, p2{}, p3{}, p4{}, p5{}, p6{}, p7{};
};
static_assert(sizeof(PushConstCPU) == 128);

struct FrameCBCPU {
    Float4 camPos;
    Float4 camRight;
    Float4 camUp;
    Float4 camForward;

    Float4 prevCamPos;
    Float4 prevCamRight;
    Float4 prevCamUp;
    Float4 prevCamForward;

    Float4 sunDir;
    Float4 sunColor;
    Float4 skyZenith;
    Float4 skyHorizon;

    Float4 jitterAndPrev;
    Uint4  dimsAndFrame;
    Uint4  sceneAndFlags;
    Uint4  toolAndCam;

    Float4 gpuTimes0;
    Float4 gpuTimes1;
    Float4 cpuAndFrame;
    Uint4  toolAction;
};
static_assert(sizeof(FrameCBCPU) == 320);

static constexpr uint32_t WORLD_GRID_TOTAL      = 131072u;
static constexpr uint32_t WORLD_MACRO_TOTAL     = 2048u;
static constexpr uint32_t WORLD_SUP_TOTAL       = 1048576u;
static constexpr uint32_t WORLD_MAX_BRICKS      = 98304u;
static constexpr uint32_t WORLD_MAX_LIGHTS      = 2048u;
static constexpr uint32_t WORLD_MAX_PARTICLES   = 32768u;
static constexpr uint32_t WORLD_MAX_BLASTS      = 64u;
static constexpr uint32_t WORLD_MAX_ACT_PARITY  = 16384u;

static constexpr uint32_t FLAG_SHOW_HUD      = 1u << 0;
static constexpr uint32_t FLAG_RESET_HISTORY = 1u << 1;
static constexpr uint32_t FLAG_CAVERN_MODE   = 1u << 2;
static constexpr uint32_t FLAG_CHECK_NAN     = 1u << 3;

// material IDs matching common.hlsli
static constexpr uint32_t MAT_AIR      = 0u;
static constexpr uint32_t MAT_STONE    = 1u;
static constexpr uint32_t MAT_BRICK    = 2u;
static constexpr uint32_t MAT_MOSS     = 3u;
static constexpr uint32_t MAT_WOOD     = 4u;
static constexpr uint32_t MAT_SAND     = 5u;
static constexpr uint32_t MAT_RUBBLE   = 6u;
static constexpr uint32_t MAT_WATER    = 7u;
static constexpr uint32_t MAT_LAVA     = 8u;
static constexpr uint32_t MAT_FIRE     = 9u;
static constexpr uint32_t MAT_GLASS    = 10u;
static constexpr uint32_t MAT_TNT      = 11u;
static constexpr uint32_t MAT_CRYSTAL  = 12u;
static constexpr uint32_t MAT_OBSIDIAN = 13u;

struct AllocStateHeader {
    uint32_t bumpCount;
    uint32_t freeTop;
    uint32_t allocCount;
    uint32_t activeCount;
    uint32_t emissiveCount;
    uint32_t particleCount;
    uint32_t blastCount;
    uint32_t nanCount;
    float    raypickX;
    float    raypickY;
    float    raypickZ;
    uint32_t raypickMat;
    uint32_t collapseTrigger;
    uint32_t voxelCount;
    uint32_t orphanTop;
    uint32_t pad;
};
static_assert(sizeof(AllocStateHeader) == 64);

struct AppConfig {
    BackendType backend         = BackendType::DX12;
    uint32_t    width           = 1600;
    uint32_t    height          = 900;
    uint32_t    sceneId         = 0;
    uint32_t    benchmarkFrames = 0;
    bool        captureMode     = false;
    bool        headless        = false;
    std::string shaderRoot      = "build";
    std::string renderDir       = "renders";
};

struct InputState {
    bool  moveFwd = false;
    bool  moveBack = false;
    bool  moveLeft = false;
    bool  moveRight = false;
    bool  moveUp = false;
    bool  moveDown = false;
    bool  fastMove = false;
    bool  sunLeft = false;
    bool  sunRight = false;
    bool  sunUp = false;
    bool  sunDown = false;
    bool  fireHeld = false;
    bool  fireJustPressed = false;
    float cursorNormX = 0.5f;
    float cursorNormY = 0.5f;
};

struct GpuPassTimings {
    double simMs = 0.0;
    double primaryMs = 0.0;
    double restirMs = 0.0;
    double giMs = 0.0;
    double svgfMs = 0.0;
    double postMs = 0.0;
    double totalMs = 0.0;
};
