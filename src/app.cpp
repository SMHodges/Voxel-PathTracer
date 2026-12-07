// API-agnostic voxel path tracer and simulation orchestrator

#include "app.h"
#include "png_writer.h"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>

namespace {

enum TimestampSlot : uint32_t {
    TS_START      = 0,
    TS_SIM_END    = 1,
    TS_PRI_END    = 2,
    TS_RESTIR_END = 3,
    TS_GI_END     = 4,
    TS_SVGF_END   = 5,
    TS_POST_END   = 6
};

inline uint32_t divUp(uint32_t n, uint32_t d) { return (n + d - 1u) / d; }

inline float halton(uint32_t index, uint32_t base) {
    float f = 1.0f;
    float r = 0.0f;
    while (index > 0u) {
        f /= static_cast<float>(base);
        r += f * static_cast<float>(index % base);
        index /= base;
    }
    return r;
}

inline uint32_t floatToBits(float f) {
    uint32_t u = 0;
    std::memcpy(&u, &f, sizeof(u));
    return u;
}

static constexpr uint32_t kBrushMaterials[] = {
    MAT_WATER, MAT_LAVA, MAT_SAND, MAT_WOOD, MAT_STONE, MAT_TNT, MAT_CRYSTAL, MAT_FIRE, MAT_GLASS, MAT_OBSIDIAN
};

} // namespace

bool VoxelApp::init(const AppConfig& cfg, HWND hwnd) {
    mCfg = cfg;
    mWidth = std::max(cfg.width, 64u);
    mHeight = std::max(cfg.height, 64u);
    mSceneId = cfg.sceneId % 3u;

    mGpu = (cfg.backend == BackendType::Vulkan) ? createVulkanDevice() : createDx12Device();
    if (!mGpu || !mGpu->init(hwnd, mWidth, mHeight, cfg.shaderRoot)) {
        std::fprintf(stderr, "failed to initialize GPU backend\n");
        return false;
    }

    if (!createPipelines()) return false;
    if (!createWorldResources()) return false;
    if (!createScreenResources(mWidth, mHeight)) return false;

    setScene(mSceneId);
    return true;
}

void VoxelApp::shutdown() {
    if (!mGpu) return;
    mGpu->waitIdle();
    destroyScreenResources();
    mGpu->shutdown();
    mGpu.reset();
}

bool VoxelApp::resize(uint32_t width, uint32_t height) {
    if (width < 64u || height < 64u) return true;
    if (width == mWidth && height == mHeight) return true;
    mGpu->waitIdle();
    if (!mGpu->resize(width, height)) return false;
    destroyScreenResources();
    mWidth = width;
    mHeight = height;
    if (!createScreenResources(mWidth, mHeight)) return false;
    mResetHistory = true;
    mCam.snapPrevious(static_cast<float>(mWidth) / static_cast<float>(mHeight));
    return true;
}

bool VoxelApp::createPipelines() {
    auto load = [&](GpuPipeline& p, const char* name) -> bool {
        p = mGpu->createPipeline(name);
        return p.valid();
    };
    return load(mPipeSceneGen,        "scene_gen")
        && load(mPipeBrickAccel,      "brick_accel")
        && load(mPipeSimTools,        "sim_tools")
        && load(mPipeSimBuildActive,  "sim_build_active")
        && load(mPipeSimStep,         "sim_step")
        && load(mPipeSimCollapse,     "sim_collapse")
        && load(mPipeSimParticles,    "sim_particles")
        && load(mPipePtPrimary,       "pt_primary")
        && load(mPipePtVolumetrics,   "pt_volumetrics")
        && load(mPipePtRestirDi,      "pt_restir_di")
        && load(mPipePtRestirSpatial, "pt_restir_spatial")
        && load(mPipePtGiBounce,      "pt_gi_bounce")
        && load(mPipePtSpecular,      "pt_specular")
        && load(mPipeSvgfTemporal,    "svgf_temporal")
        && load(mPipeSvgfAtrous,      "svgf_atrous")
        && load(mPipeParticlesRender, "particles_render")
        && load(mPipePostBloom,       "post_bloom")
        && load(mPipePostCompose,     "post_compose");
}

bool VoxelApp::createWorldResources() {
    mBrickGrid      = mGpu->createBuffer(WORLD_GRID_TOTAL * 4ull, 0, BufferUsage::Device);
    mBrickData      = mGpu->createBuffer(WORLD_MAX_BRICKS * 512ull, 0, BufferUsage::Device);
    mBrickSubMask   = mGpu->createBuffer(WORLD_MAX_BRICKS * 8ull, 0, BufferUsage::Device);
    mMacroGrid      = mGpu->createBuffer(WORLD_MACRO_TOTAL * 8ull, 0, BufferUsage::Device);
    mBrickDirty     = mGpu->createBuffer(WORLD_GRID_TOTAL * 4ull, 0, BufferUsage::Device);
    mAllocState     = mGpu->createBuffer(64ull + WORLD_MAX_BRICKS * 8ull, 0, BufferUsage::Device);
    mActiveBricks   = mGpu->createBuffer((8ull * WORLD_MAX_ACT_PARITY + WORLD_GRID_TOTAL) * 4ull, 0, BufferUsage::Device);
    mIndirectArgs   = mGpu->createBuffer(256ull, 0, BufferUsage::Device);
    mSupportBuf[0]  = mGpu->createBuffer(WORLD_SUP_TOTAL, 0, BufferUsage::Device);
    mSupportBuf[1]  = mGpu->createBuffer(WORLD_SUP_TOTAL, 0, BufferUsage::Device);
    mEmissiveLights = mGpu->createBuffer(WORLD_MAX_LIGHTS * 32ull, 32, BufferUsage::Device);
    mParticles      = mGpu->createBuffer(WORLD_MAX_PARTICLES * 48ull, 48, BufferUsage::Device);
    mBlastQueue     = mGpu->createBuffer(WORLD_MAX_BLASTS * 48ull, 48, BufferUsage::Device);

    for (uint32_t i = 0; i < GPU_FRAME_COUNT; ++i) {
        mFrameCB[i]       = mGpu->createBuffer(sizeof(FrameCBCPU), 0, BufferUsage::Uniform);
        mStateReadback[i] = mGpu->createBuffer(sizeof(AllocStateHeader), 0, BufferUsage::Readback);
        mReadbackReady[i] = false;
    }

    return mBrickGrid.valid() && mBrickData.valid() && mBrickSubMask.valid()
        && mMacroGrid.valid() && mBrickDirty.valid() && mAllocState.valid()
        && mActiveBricks.valid() && mIndirectArgs.valid() && mSupportBuf[0].valid()
        && mSupportBuf[1].valid() && mEmissiveLights.valid() && mParticles.valid()
        && mBlastQueue.valid();
}

bool VoxelApp::createScreenResources(uint32_t w, uint32_t h) {
    uint64_t pixCount = static_cast<uint64_t>(w) * h;
    mReservoir[0]  = mGpu->createBuffer(pixCount * 16ull, 16, BufferUsage::Device);
    mReservoir[1]  = mGpu->createBuffer(pixCount * 16ull, 16, BufferUsage::Device);
    mReservoirTemp = mGpu->createBuffer(pixCount * 16ull, 16, BufferUsage::Device);
    mHistMoments[0] = mGpu->createBuffer(pixCount * 16ull, 16, BufferUsage::Device);
    mHistMoments[1] = mGpu->createBuffer(pixCount * 16ull, 16, BufferUsage::Device);

    for (uint32_t i = 0; i < 2; ++i) {
        mPosMat[i]         = mGpu->createTexture(w, h, TexFormat::RGBA32F);
        mNormDepth[i]      = mGpu->createTexture(w, h, TexFormat::RGBA16F);
        mHistDirect[i]     = mGpu->createTexture(w, h, TexFormat::RGBA16F);
        mHistIndirect[i]   = mGpu->createTexture(w, h, TexFormat::RGBA16F);
        mHistSpec[i]       = mGpu->createTexture(w, h, TexFormat::RGBA16F);
        mAtrousDirect[i]   = mGpu->createTexture(w, h, TexFormat::RGBA16F);
        mAtrousIndirect[i] = mGpu->createTexture(w, h, TexFormat::RGBA16F);
        mAtrousSpec[i]     = mGpu->createTexture(w, h, TexFormat::RGBA16F);
    }

    mAlbedo          = mGpu->createTexture(w, h, TexFormat::RGBA8_UNORM);
    mEmissiveVol     = mGpu->createTexture(w, h, TexFormat::RGBA16F);
    uint32_t hw = std::max(divUp(w, 2u), 1u);
    uint32_t hh = std::max(divUp(h, 2u), 1u);
    uint32_t qw = std::max(divUp(hw, 2u), 1u);
    uint32_t qh = std::max(divUp(hh, 2u), 1u);
    uint32_t ew = std::max(divUp(qw, 2u), 1u);
    uint32_t eh = std::max(divUp(qh, 2u), 1u);

    mMotion          = mGpu->createTexture(w, h, TexFormat::RG16F);
    mVolHalfTex      = mGpu->createTexture(hw, hh, TexFormat::RGBA16F);
    mBloomHalf       = mGpu->createTexture(hw, hh, TexFormat::RGBA16F);
    mBloomQuarter    = mGpu->createTexture(qw, qh, TexFormat::RGBA16F);
    mBloomEighth     = mGpu->createTexture(ew, eh, TexFormat::RGBA16F);
    mBloomUpQuarter  = mGpu->createTexture(qw, qh, TexFormat::RGBA16F);
    mBloomFinal      = mGpu->createTexture(hw, hh, TexFormat::RGBA16F);
    mParticleOverlay = mGpu->createTexture(w, h, TexFormat::RGBA16F);
    mDirectRaw       = mGpu->createTexture(w, h, TexFormat::RGBA16F);
    mIndirectRaw     = mGpu->createTexture(w, h, TexFormat::RGBA16F);
    mSpecDirect      = mGpu->createTexture(w, h, TexFormat::RGBA16F);
    mSpecRaw         = mGpu->createTexture(w, h, TexFormat::RGBA16F);
    mDisplayOut      = mGpu->createTexture(w, h, TexFormat::RGBA8_UNORM);

    return mDisplayOut.valid() && mPosMat[0].valid() && mReservoir[0].valid();
}

void VoxelApp::destroyScreenResources() {
    mGpu->destroyBuffer(mReservoir[0]);
    mGpu->destroyBuffer(mReservoir[1]);
    mGpu->destroyBuffer(mReservoirTemp);
    mGpu->destroyBuffer(mHistMoments[0]);
    mGpu->destroyBuffer(mHistMoments[1]);

    for (uint32_t i = 0; i < 2; ++i) {
        mGpu->destroyTexture(mPosMat[i]);
        mGpu->destroyTexture(mNormDepth[i]);
        mGpu->destroyTexture(mHistDirect[i]);
        mGpu->destroyTexture(mHistIndirect[i]);
        mGpu->destroyTexture(mHistSpec[i]);
        mGpu->destroyTexture(mAtrousDirect[i]);
        mGpu->destroyTexture(mAtrousIndirect[i]);
        mGpu->destroyTexture(mAtrousSpec[i]);
    }

    mGpu->destroyTexture(mAlbedo);
    mGpu->destroyTexture(mEmissiveVol);
    mGpu->destroyTexture(mMotion);
    mGpu->destroyTexture(mVolHalfTex);
    mGpu->destroyTexture(mBloomHalf);
    mGpu->destroyTexture(mBloomQuarter);
    mGpu->destroyTexture(mBloomEighth);
    mGpu->destroyTexture(mBloomUpQuarter);
    mGpu->destroyTexture(mBloomFinal);
    mGpu->destroyTexture(mParticleOverlay);
    mGpu->destroyTexture(mDirectRaw);
    mGpu->destroyTexture(mIndirectRaw);
    mGpu->destroyTexture(mSpecDirect);
    mGpu->destroyTexture(mSpecRaw);
    mGpu->destroyTexture(mDisplayOut);
}

void VoxelApp::setScene(uint32_t sceneId) {
    mSceneId = sceneId % 3u;
    mPreset = getScenePreset(mSceneId);
    mSunAzimuth = mPreset.sunAzimuth;
    mSunElevation = mPreset.sunElevation;
    mCam.setFromPreset(mPreset, static_cast<float>(mWidth) / static_cast<float>(mHeight));
    mNeedSceneGen = true;
    mResetHistory = true;
    mCollapsePhase = 0;
    mSimTick = 0;
    mLastStats = {};
    for (uint32_t i = 0; i < GPU_FRAME_COUNT; ++i) mReadbackReady[i] = false;
}

void VoxelApp::resetScene() {
    setScene(mSceneId);
}

void VoxelApp::cycleDebugView() { mDebugView = (mDebugView + 1u) % 4u; }
void VoxelApp::togglePause() { mPaused = !mPaused; }
void VoxelApp::toggleHud() { mShowHud = !mShowHud; }
void VoxelApp::toggleCameraMode() { mCam.toggleMode(); }
void VoxelApp::setTool(uint32_t toolId) { mToolId = toolId % 3u; }

void VoxelApp::cycleBrushMaterial(int delta) {
    constexpr int n = static_cast<int>(sizeof(kBrushMaterials) / sizeof(kBrushMaterials[0]));
    int idx = 0;
    for (int i = 0; i < n; ++i) {
        if (kBrushMaterials[i] == mBrushMat) { idx = i; break; }
    }
    idx = (idx + delta + n) % n;
    mBrushMat = kBrushMaterials[idx];
}

void VoxelApp::adjustToolRadius(float delta) {
    if (mToolId == 0u) mBlastRadius = std::clamp(mBlastRadius + delta, 4.0f, 15.0f);
    else mBrushRadius = std::clamp(mBrushRadius + delta, 2.0f, 12.0f);
}

void VoxelApp::recordSceneGenerate() {
    uint32_t fi = mFrameIdx % GPU_FRAME_COUNT;
    GpuBuffer cb = mFrameCB[fi];

    // clear world grids and allocator state
    {
        PushConstCPU pc{};
        pc.p0.x = 3u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings b{};
        b.cbv = cb;
        b.uavBuf[0] = mBrickGrid;
        b.uavBuf[1] = mBrickData;
        b.uavBuf[2] = mBrickSubMask;
        b.uavBuf[3] = mMacroGrid;
        b.uavBuf[4] = mBrickDirty;
        b.uavBuf[5] = mAllocState;
        b.uavBuf[6] = mEmissiveLights;
        mGpu->cmdDispatch(mPipeBrickAccel, b, divUp(WORLD_GRID_TOTAL, 64u), 1, 1);
        mGpu->cmdBarrierAll();
    }

    // clear particles
    {
        PushConstCPU pc{};
        pc.p0.x = 1u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings b{};
        b.cbv = cb;
        b.uavBuf[0] = mBrickGrid;
        b.uavBuf[1] = mBrickData;
        b.uavBuf[2] = mBrickSubMask;
        b.uavBuf[3] = mMacroGrid;
        b.uavBuf[4] = mBrickDirty;
        b.uavBuf[5] = mAllocState;
        b.uavBuf[6] = mParticles;
        mGpu->cmdDispatch(mPipeSimParticles, b, divUp(WORLD_MAX_PARTICLES, 64u), 1, 1);
        mGpu->cmdBarrierAll();
    }

    // procedural scene generation (64x32x64 bricks)
    {
        PushConstCPU pc{};
        pc.p0.x = mSceneId;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings b{};
        b.cbv = cb;
        b.uavBuf[0] = mBrickGrid;
        b.uavBuf[1] = mBrickData;
        b.uavBuf[2] = mBrickSubMask;
        b.uavBuf[3] = mMacroGrid;
        b.uavBuf[4] = mBrickDirty;
        b.uavBuf[5] = mAllocState;
        mGpu->cmdDispatch(mPipeSceneGen, b, 64, 32, 64);
        mGpu->cmdBarrierAll();
    }

    // full sub-mask + macroGrid + emissive lights rebuild
    {
        GpuBindings b{};
        b.cbv = cb;
        b.uavBuf[0] = mBrickGrid;
        b.uavBuf[1] = mBrickData;
        b.uavBuf[2] = mBrickSubMask;
        b.uavBuf[3] = mMacroGrid;
        b.uavBuf[4] = mBrickDirty;
        b.uavBuf[5] = mAllocState;
        b.uavBuf[6] = mEmissiveLights;

        PushConstCPU pc{};
        pc.p0 = { 0u, 1u, 0u, 0u };
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        mGpu->cmdDispatch(mPipeBrickAccel, b, WORLD_GRID_TOTAL, 1, 1);
        mGpu->cmdBarrierAll();

        pc.p0 = { 2u, 0u, 0u, 0u };
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        mGpu->cmdDispatch(mPipeBrickAccel, b, 1, 1, 1);
        mGpu->cmdBarrierAll();

        pc.p0 = { 1u, 0u, 0u, 0u };
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        mGpu->cmdDispatch(mPipeBrickAccel, b, WORLD_MACRO_TOTAL, 1, 1);
        mGpu->cmdBarrierAll();
    }

    mNeedSceneGen = false;
}

void VoxelApp::recordCollapseStep() {
    if (mCollapsePhase == 0u) return;
    uint32_t fi = mFrameIdx % GPU_FRAME_COUNT;
    GpuBuffer cb = mFrameCB[fi];

    if (mCollapsePhase == 1u) {
        // seed 128x64x128 support grid from current brickmap
        PushConstCPU pc{};
        pc.p0.x = 0u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings b{};
        b.cbv = cb;
        b.uavBuf[0] = mBrickGrid;
        b.uavBuf[1] = mBrickData;
        b.uavBuf[2] = mBrickSubMask;
        b.uavBuf[3] = mMacroGrid;
        b.uavBuf[4] = mBrickDirty;
        b.uavBuf[5] = mAllocState;
        b.uavBuf[6] = mSupportBuf[0];
        b.uavBuf[7] = mParticles;
        mGpu->cmdDispatch(mPipeSimCollapse, b, 32, 16, 32);
        mGpu->cmdBarrierAll();
        mCollapsePing = 0;
        mCollapsePhase = 2;
        return;
    }

    if (mCollapsePhase >= 2u && mCollapsePhase <= 11u) {
        // 8 relaxation hops per frame over 10 frames = 80-block flood (320 voxels span)
        PushConstCPU pc{};
        pc.p0.x = 1u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        for (uint32_t iter = 0; iter < 8u; ++iter) {
            uint32_t src = mCollapsePing;
            uint32_t dst = 1u - mCollapsePing;
            GpuBindings b{};
            b.cbv = cb;
            b.srvBuf[0] = mSupportBuf[src];
            b.uavBuf[6] = mSupportBuf[dst];
            mGpu->cmdDispatch(mPipeSimCollapse, b, 32, 16, 32);
            mGpu->cmdBarrierAll();
            mCollapsePing = dst;
        }
        mCollapsePhase++;
        return;
    }

    // final phase - convert unsupported structural blocks into falling rubble and debris
    PushConstCPU pc{};
    pc.p0.x = 2u;
    mGpu->cmdPushConstants(&pc, sizeof(pc));
    GpuBindings b{};
    b.cbv = cb;
    b.srvBuf[0] = mSupportBuf[mCollapsePing];
    b.uavBuf[0] = mBrickGrid;
    b.uavBuf[1] = mBrickData;
    b.uavBuf[2] = mBrickSubMask;
    b.uavBuf[3] = mMacroGrid;
    b.uavBuf[4] = mBrickDirty;
    b.uavBuf[5] = mAllocState;
    b.uavBuf[7] = mParticles;
    mGpu->cmdDispatch(mPipeSimCollapse, b, 32, 16, 32);
    mGpu->cmdBarrierAll();
    mCollapsePhase = 0;
}

void VoxelApp::recordSimulationPasses(bool fireTool, bool /*resetBlastOnly*/) {
    uint32_t fi = mFrameIdx % GPU_FRAME_COUNT;
    GpuBuffer cb = mFrameCB[fi];

    // raypick + enqueue user blast/laser/brush when triggered
    if (fireTool) {
        PushConstCPU pc{};
        pc.p0.x = 0u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings b{};
        b.cbv = cb;
        b.srvBuf[0] = mMacroGrid;
        b.srvBuf[1] = mBrickGrid;
        b.srvBuf[2] = mBrickSubMask;
        b.srvBuf[3] = mBrickData;
        b.uavBuf[5] = mAllocState;
        b.uavBuf[6] = mBlastQueue;
        mGpu->cmdDispatch(mPipeSimTools, b, 1, 1, 1);
        mGpu->cmdBarrierAll();
    }

    // apply queued blasts (user actions + previous frame TNT detonations)
    {
        GpuBindings b{};
        b.cbv = cb;
        b.uavBuf[0] = mBrickGrid;
        b.uavBuf[1] = mBrickData;
        b.uavBuf[2] = mBrickSubMask;
        b.uavBuf[3] = mMacroGrid;
        b.uavBuf[4] = mBrickDirty;
        b.uavBuf[5] = mAllocState;
        b.uavBuf[6] = mBlastQueue;
        b.uavBuf[7] = mParticles;

        PushConstCPU pc{};
        pc.p0.x = 1u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        mGpu->cmdDispatch(mPipeSimTools, b, 4, 4, 4);
        mGpu->cmdBarrierAll();

        // clear consumed blast queue + maintain living aqueduct/waterfall springs
        pc.p0.x = 2u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        mGpu->cmdDispatch(mPipeSimTools, b, 1, 1, 2);
        mGpu->cmdBarrierAll();
    }

    // always clear indirect dispatch arg counts (including dirty-accel slot 8 for paused tool edits)
    {
        GpuBindings ba{};
        ba.cbv = cb;
        ba.uavBuf[0] = mBrickGrid;
        ba.uavBuf[1] = mBrickDirty;
        ba.uavBuf[2] = mAllocState;
        ba.uavBuf[3] = mActiveBricks;
        ba.uavBuf[4] = mIndirectArgs;
        PushConstCPU pc{};
        pc.p0.x = 0u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        mGpu->cmdDispatch(mPipeSimBuildActive, ba, 1, 1, 1);
        mGpu->cmdBarrierAll();
    }

    if (!mPaused) {
        // build 8-parity active brick lists + indirect dispatch args
        {
            GpuBindings b{};
            b.cbv = cb;
            b.uavBuf[0] = mBrickGrid;
            b.uavBuf[1] = mBrickDirty;
            b.uavBuf[2] = mAllocState;
            b.uavBuf[3] = mActiveBricks;
            b.uavBuf[4] = mIndirectArgs;

            PushConstCPU pc{};
            pc.p0.x = 1u;
            mGpu->cmdPushConstants(&pc, sizeof(pc));
            mGpu->cmdDispatch(mPipeSimBuildActive, b, divUp(WORLD_GRID_TOTAL, 64u), 1, 1);
            mGpu->cmdBarrierAll();
        }

        // indirect cellular physics per randomized 2x2x2 brick parity
        {
            GpuBindings b{};
            b.cbv = cb;
            b.srvBuf[0] = mActiveBricks;
            b.uavBuf[0] = mBrickGrid;
            b.uavBuf[1] = mBrickData;
            b.uavBuf[2] = mBrickSubMask;
            b.uavBuf[3] = mMacroGrid;
            b.uavBuf[4] = mBrickDirty;
            b.uavBuf[5] = mAllocState;
            b.uavBuf[6] = mBlastQueue;
            b.uavBuf[7] = mParticles;

            uint32_t perm = mSimTick & 7u;
            for (uint32_t k = 0u; k < 8u; ++k) {
                uint32_t parity = (k + perm) & 7u;
                PushConstCPU pc{};
                pc.p0.x = parity;
                mGpu->cmdPushConstants(&pc, sizeof(pc));
                mGpu->cmdDispatchIndirect(mPipeSimStep, b, mIndirectArgs, static_cast<uint64_t>(parity) * 12ull);
                mGpu->cmdBarrierAll();
            }
        }

        // debris, ember, and steam particle physics
        {
            PushConstCPU pc{};
            pc.p0.x = 0u;
            mGpu->cmdPushConstants(&pc, sizeof(pc));
            GpuBindings b{};
            b.cbv = cb;
            b.uavBuf[0] = mBrickGrid;
            b.uavBuf[1] = mBrickData;
            b.uavBuf[2] = mBrickSubMask;
            b.uavBuf[3] = mMacroGrid;
            b.uavBuf[4] = mBrickDirty;
            b.uavBuf[5] = mAllocState;
            b.uavBuf[6] = mParticles;
            mGpu->cmdDispatch(mPipeSimParticles, b, divUp(WORLD_MAX_PARTICLES, 64u), 1, 1);
            mGpu->cmdBarrierAll();
        }

        recordCollapseStep();
        mSimTick++;
    }

    // collect only dirty-accel bricks and rebuild sub-masks indirectly (skips 99% clean bricks)
    {
        GpuBindings ba{};
        ba.cbv = cb;
        ba.uavBuf[0] = mBrickGrid;
        ba.uavBuf[1] = mBrickDirty;
        ba.uavBuf[2] = mAllocState;
        ba.uavBuf[3] = mActiveBricks;
        ba.uavBuf[4] = mIndirectArgs;

        PushConstCPU pc{};
        pc.p0.x = 2u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        mGpu->cmdDispatch(mPipeSimBuildActive, ba, divUp(WORLD_GRID_TOTAL, 64u), 1, 1);
        mGpu->cmdBarrierAll();

        GpuBindings b{};
        b.cbv = cb;
        b.srvBuf[0] = mActiveBricks;
        b.uavBuf[0] = mBrickGrid;
        b.uavBuf[1] = mBrickData;
        b.uavBuf[2] = mBrickSubMask;
        b.uavBuf[3] = mMacroGrid;
        b.uavBuf[4] = mBrickDirty;
        b.uavBuf[5] = mAllocState;
        b.uavBuf[6] = mEmissiveLights;

        pc.p0 = { 4u, 0u, 0u, 0u };
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        mGpu->cmdDispatchIndirect(mPipeBrickAccel, b, mIndirectArgs, 8ull * 12ull);
        mGpu->cmdBarrierAll();

        pc.p0 = { 2u, 0u, 0u, 0u };
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        mGpu->cmdDispatch(mPipeBrickAccel, b, 1, 1, 1);
        mGpu->cmdBarrierAll();

        pc.p0 = { 1u, 0u, 0u, 0u };
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        mGpu->cmdDispatch(mPipeBrickAccel, b, WORLD_MACRO_TOTAL, 1, 1);
        mGpu->cmdBarrierAll();
    }
}

void VoxelApp::recordRenderPasses() {
    uint32_t fi = mFrameIdx % GPU_FRAME_COUNT;
    GpuBuffer cb = mFrameCB[fi];
    uint32_t curr = mPing;
    uint32_t prev = 1u - mPing;
    uint32_t gx = divUp(mWidth, 8u);
    uint32_t gy = divUp(mHeight, 8u);

    // 1. primary hierarchical DDA + G-buffer + volumetric sun shafts
    {
        GpuBindings b{};
        b.cbv = cb;
        b.srvBuf[0] = mMacroGrid;
        b.srvBuf[1] = mBrickGrid;
        b.srvBuf[2] = mBrickSubMask;
        b.srvBuf[3] = mBrickData;
        b.srvBuf[4] = mBrickDirty;
        b.uavTex[0] = mPosMat[curr];
        b.uavTex[1] = mNormDepth[curr];
        b.uavTex[2] = mAlbedo;
        b.uavTex[3] = mEmissiveVol;
        b.uavTex[4] = mMotion;
        b.uavTex[5] = mParticleOverlay;
        mGpu->cmdDispatch(mPipePtPrimary, b, gx, gy, 1);
        mGpu->cmdBarrierAll();

        // half-res volumetric sun-shaft pass (4x fewer rays, depth-bilateral upsampled in specular)
        uint32_t hw = std::max(divUp(mWidth, 2u), 1u);
        uint32_t hh = std::max(divUp(mHeight, 2u), 1u);
        GpuBindings bv{};
        bv.cbv = cb;
        bv.srvBuf[0] = mMacroGrid;
        bv.srvBuf[1] = mBrickGrid;
        bv.srvBuf[2] = mBrickSubMask;
        bv.srvBuf[3] = mBrickData;
        bv.srvTex[0] = mNormDepth[curr];
        bv.uavTex[0] = mVolHalfTex;
        mGpu->cmdDispatch(mPipePtVolumetrics, bv, divUp(hw, 8u), divUp(hh, 8u), 1);
        mGpu->cmdBarrierAll();
        mGpu->cmdTimestamp(TS_PRI_END);
    }

    // 2. ReSTIR DI initial RIS + temporal reuse, followed by spatial reuse + direct shading
    {
        GpuBindings b{};
        b.cbv = cb;
        b.srvBuf[0] = mMacroGrid;
        b.srvBuf[1] = mBrickGrid;
        b.srvBuf[2] = mBrickSubMask;
        b.srvBuf[3] = mBrickData;
        b.srvBuf[4] = mEmissiveLights;
        b.srvBuf[5] = mReservoir[prev];
        b.srvTex[0] = mPosMat[curr];
        b.srvTex[1] = mNormDepth[curr];
        b.srvTex[2] = mPosMat[prev];
        b.srvTex[3] = mNormDepth[prev];
        b.srvTex[4] = mMotion;
        b.uavBuf[0] = mReservoirTemp;
        mGpu->cmdDispatch(mPipePtRestirDi, b, gx, gy, 1);
        mGpu->cmdBarrierAll();
    }
    {
        GpuBindings b{};
        b.cbv = cb;
        b.srvBuf[0] = mMacroGrid;
        b.srvBuf[1] = mBrickGrid;
        b.srvBuf[2] = mBrickSubMask;
        b.srvBuf[3] = mBrickData;
        b.srvBuf[4] = mEmissiveLights;
        b.srvBuf[5] = mReservoirTemp;
        b.srvTex[0] = mPosMat[curr];
        b.srvTex[1] = mNormDepth[curr];
        b.srvTex[2] = mAlbedo;
        b.srvTex[3] = mEmissiveVol;
        b.uavBuf[0] = mReservoir[curr];
        b.uavTex[0] = mDirectRaw;
        b.uavTex[1] = mSpecDirect;
        mGpu->cmdDispatch(mPipePtRestirSpatial, b, gx, gy, 1);
        mGpu->cmdBarrierAll();
        mGpu->cmdTimestamp(TS_RESTIR_END);
    }

    // 3. checkerboard half-rate infinite-bounce diffuse GI + specular/water/glass pass
    {
        uint32_t giGx = divUp(divUp(mWidth, 2u), 8u);
        GpuBindings b{};
        b.cbv = cb;
        b.srvBuf[0] = mMacroGrid;
        b.srvBuf[1] = mBrickGrid;
        b.srvBuf[2] = mBrickSubMask;
        b.srvBuf[3] = mBrickData;
        b.srvBuf[4] = mEmissiveLights;
        b.srvTex[0] = mPosMat[curr];
        b.srvTex[1] = mNormDepth[curr];
        b.srvTex[2] = mPosMat[prev];
        b.srvTex[3] = mNormDepth[prev];
        b.srvTex[4] = mHistDirect[prev];
        b.srvTex[5] = mHistIndirect[prev];
        b.uavTex[0] = mIndirectRaw;
        mGpu->cmdDispatch(mPipePtGiBounce, b, giGx, gy, 1);

        GpuBindings bs{};
        bs.cbv = cb;
        bs.srvBuf[0] = mMacroGrid;
        bs.srvBuf[1] = mBrickGrid;
        bs.srvBuf[2] = mBrickSubMask;
        bs.srvBuf[3] = mBrickData;
        bs.srvBuf[4] = mEmissiveLights;
        bs.srvTex[0] = mPosMat[curr];
        bs.srvTex[1] = mNormDepth[curr];
        bs.srvTex[2] = mAlbedo;
        bs.srvTex[3] = mEmissiveVol;
        bs.srvTex[4] = mSpecDirect;
        bs.srvTex[5] = mVolHalfTex;
        bs.uavTex[0] = mSpecRaw;
        mGpu->cmdDispatch(mPipePtSpecular, bs, gx, gy, 1);
        mGpu->cmdBarrierAll();
        mGpu->cmdTimestamp(TS_GI_END);
    }

    // 4. SVGF temporal accumulation + 3x edge-stopping a-trous wavelet passes
    {
        PushConstCPU pc{};
        pc.p0.x = 0u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings b{};
        b.cbv = cb;
        b.srvBuf[0] = mHistMoments[prev];
        b.uavBuf[0] = mHistMoments[curr];
        b.srvTex[0] = mDirectRaw;
        b.srvTex[1] = mIndirectRaw;
        b.srvTex[2] = mPosMat[curr];
        b.srvTex[3] = mNormDepth[curr];
        b.srvTex[4] = mPosMat[prev];
        b.srvTex[5] = mNormDepth[prev];
        b.srvTex[6] = mHistDirect[prev];
        b.srvTex[7] = mHistIndirect[prev];
        b.uavTex[0] = mAtrousDirect[0];
        b.uavTex[1] = mAtrousIndirect[0];
        mGpu->cmdDispatch(mPipeSvgfTemporal, b, gx, gy, 1);

        pc.p0.x = 1u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings bs{};
        bs.cbv = cb;
        bs.srvTex[0] = mSpecRaw;
        bs.srvTex[1] = mHistSpec[prev];
        bs.srvTex[2] = mPosMat[curr];
        bs.srvTex[3] = mNormDepth[curr];
        bs.srvTex[4] = mPosMat[prev];
        bs.srvTex[5] = mNormDepth[prev];
        bs.uavTex[0] = mAtrousSpec[0];
        mGpu->cmdDispatch(mPipeSvgfTemporal, bs, gx, gy, 1);
        mGpu->cmdBarrierAll();
    }
    {
        // pass 0 (step=1): atrous[0] -> hist[curr] (feeds clean filtered history to next frame)
        PushConstCPU pc{};
        pc.p0.x = 1u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings b{};
        b.cbv = cb;
        b.srvTex[0] = mAtrousDirect[0];
        b.srvTex[1] = mAtrousIndirect[0];
        b.srvTex[2] = mAtrousSpec[0];
        b.srvTex[3] = mPosMat[curr];
        b.srvTex[4] = mNormDepth[curr];
        b.uavTex[0] = mHistDirect[curr];
        b.uavTex[1] = mHistIndirect[curr];
        b.uavTex[2] = mHistSpec[curr];
        mGpu->cmdDispatch(mPipeSvgfAtrous, b, gx, gy, 1);
        mGpu->cmdBarrierAll();

        // pass 1 (step=2): hist[curr] -> atrous[0]
        pc.p0.x = 2u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        b.srvTex[0] = mHistDirect[curr];
        b.srvTex[1] = mHistIndirect[curr];
        b.srvTex[2] = mHistSpec[curr];
        b.uavTex[0] = mAtrousDirect[0];
        b.uavTex[1] = mAtrousIndirect[0];
        b.uavTex[2] = mAtrousSpec[0];
        mGpu->cmdDispatch(mPipeSvgfAtrous, b, gx, gy, 1);
        mGpu->cmdBarrierAll();

        // pass 2 (step=4): atrous[0] -> atrous[1]
        pc.p0.x = 4u;
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        b.srvTex[0] = mAtrousDirect[0];
        b.srvTex[1] = mAtrousIndirect[0];
        b.srvTex[2] = mAtrousSpec[0];
        b.uavTex[0] = mAtrousDirect[1];
        b.uavTex[1] = mAtrousIndirect[1];
        b.uavTex[2] = mAtrousSpec[1];
        mGpu->cmdDispatch(mPipeSvgfAtrous, b, gx, gy, 1);
        mGpu->cmdBarrierAll();
        mGpu->cmdTimestamp(TS_SVGF_END);
    }

    // 5. dynamic particles + multi-scale Dual-Kawase HDR bloom + AgX composite + HUD
    {
        GpuBindings bp{};
        bp.cbv = cb;
        bp.srvBuf[0] = mParticles;
        bp.srvTex[0] = mNormDepth[curr];
        bp.uavTex[0] = mParticleOverlay;
        mGpu->cmdDispatch(mPipeParticlesRender, bp, divUp(WORLD_MAX_PARTICLES, 64u), 1, 1);
        mGpu->cmdBarrierAll();
    }
    {
        uint32_t hw = std::max(divUp(mWidth, 2u), 1u);
        uint32_t hh = std::max(divUp(mHeight, 2u), 1u);
        uint32_t qw = std::max(divUp(hw, 2u), 1u);
        uint32_t qh = std::max(divUp(hh, 2u), 1u);
        uint32_t ew = std::max(divUp(qw, 2u), 1u);
        uint32_t eh = std::max(divUp(qh, 2u), 1u);

        // extract bright pass at half-res
        PushConstCPU pc{};
        pc.p0 = { 0u, hw, hh, 0u };
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings b0{};
        b0.cbv = cb;
        b0.srvTex[0] = mAtrousDirect[1];
        b0.srvTex[1] = mAtrousIndirect[1];
        b0.srvTex[2] = mAtrousSpec[1];
        b0.srvTex[3] = mPosMat[curr];
        b0.srvTex[4] = mAlbedo;
        b0.srvTex[5] = mEmissiveVol;
        b0.srvTex[6] = mParticleOverlay;
        b0.uavTex[0] = mBloomHalf;
        mGpu->cmdDispatch(mPipePostBloom, b0, divUp(hw, 8u), divUp(hh, 8u), 1);
        mGpu->cmdBarrierAll();

        // downsample half -> quarter -> eighth
        pc.p0 = { 1u, qw, qh, 0u };
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings bd1{};
        bd1.cbv = cb;
        bd1.srvTex[0] = mBloomHalf;
        bd1.uavTex[0] = mBloomQuarter;
        mGpu->cmdDispatch(mPipePostBloom, bd1, divUp(qw, 8u), divUp(qh, 8u), 1);
        mGpu->cmdBarrierAll();

        pc.p0 = { 1u, ew, eh, 0u };
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings bd2{};
        bd2.cbv = cb;
        bd2.srvTex[0] = mBloomQuarter;
        bd2.uavTex[0] = mBloomEighth;
        mGpu->cmdDispatch(mPipePostBloom, bd2, divUp(ew, 8u), divUp(eh, 8u), 1);
        mGpu->cmdBarrierAll();

        // tent upsample eighth -> quarter -> half
        pc.p0 = { 2u, qw, qh, 0u };
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings bu1{};
        bu1.cbv = cb;
        bu1.srvTex[0] = mBloomEighth;
        bu1.srvTex[1] = mBloomQuarter;
        bu1.uavTex[0] = mBloomUpQuarter;
        mGpu->cmdDispatch(mPipePostBloom, bu1, divUp(qw, 8u), divUp(qh, 8u), 1);
        mGpu->cmdBarrierAll();

        pc.p0 = { 2u, hw, hh, 0u };
        mGpu->cmdPushConstants(&pc, sizeof(pc));
        GpuBindings bu2{};
        bu2.cbv = cb;
        bu2.srvTex[0] = mBloomUpQuarter;
        bu2.srvTex[1] = mBloomHalf;
        bu2.uavTex[0] = mBloomFinal;
        mGpu->cmdDispatch(mPipePostBloom, bu2, divUp(hw, 8u), divUp(hh, 8u), 1);
        mGpu->cmdBarrierAll();
    }
    {
        GpuBindings b{};
        b.cbv = cb;
        b.uavBuf[0] = mAllocState;
        b.srvTex[0] = mAtrousDirect[1];
        b.srvTex[1] = mAtrousIndirect[1];
        b.srvTex[2] = mAtrousSpec[1];
        b.srvTex[3] = mPosMat[curr];
        b.srvTex[4] = mNormDepth[curr];
        b.srvTex[5] = mAlbedo;
        b.srvTex[6] = mEmissiveVol;
        b.srvTex[7] = mParticleOverlay;
        b.srvTex[8] = mBloomFinal;
        b.uavTex[0] = mDisplayOut;
        mGpu->cmdDispatch(mPipePostCompose, b, gx, gy, 1);
        mGpu->cmdBarrierAll();
        mGpu->cmdTimestamp(TS_POST_END);
    }
}

void VoxelApp::tickAndRender(float dtSec, const InputState& in, bool checkNan) {
    float dt = std::clamp(dtSec, 0.0005f, 0.05f);
    mTimeSec += dt;

    float aspect = static_cast<float>(mWidth) / static_cast<float>(mHeight);
    float fwdIn = (in.moveFwd ? 1.0f : 0.0f) - (in.moveBack ? 1.0f : 0.0f);
    float rightIn = (in.moveRight ? 1.0f : 0.0f) - (in.moveLeft ? 1.0f : 0.0f);
    float upIn = (in.moveUp ? 1.0f : 0.0f) - (in.moveDown ? 1.0f : 0.0f);
    mCam.update(dt, aspect, fwdIn, rightIn, upIn, in.fastMove);

    // live sun angle rotation
    float sunDeltaAz = ((in.sunRight ? 1.0f : 0.0f) - (in.sunLeft ? 1.0f : 0.0f)) * dt * 1.1f;
    float sunDeltaEl = ((in.sunUp ? 1.0f : 0.0f) - (in.sunDown ? 1.0f : 0.0f)) * dt * 0.7f;
    mSunAzimuth += sunDeltaAz;
    mSunElevation = std::clamp(mSunElevation + sunDeltaEl, 0.06f, 1.48f);

    uint32_t fi = mGpu->beginFrame();

    // read back previous frame stats without stalling
    if (mReadbackReady[fi]) {
        const void* ptr = mGpu->mappedPtr(mStateReadback[fi]);
        if (ptr) {
            std::memcpy(&mLastStats, ptr, sizeof(AllocStateHeader));
            if (mLastStats.collapseTrigger != 0u && mCollapsePhase == 0u && !mPaused) {
                mCollapsePhase = 1u;
            }
        }
    }

    // update smoothed GPU hardware timings
    if (mGpu->completedFrames() > 0) {
        double sim  = mGpu->getTimestampMs(TS_START, TS_SIM_END);
        double pri  = mGpu->getTimestampMs(TS_SIM_END, TS_PRI_END);
        double rst  = mGpu->getTimestampMs(TS_PRI_END, TS_RESTIR_END);
        double gi   = mGpu->getTimestampMs(TS_RESTIR_END, TS_GI_END);
        double svgf = mGpu->getTimestampMs(TS_GI_END, TS_SVGF_END);
        double post = mGpu->getTimestampMs(TS_SVGF_END, TS_POST_END);
        double tot  = mGpu->getTimestampMs(TS_START, TS_POST_END);

        constexpr double a = 0.15;
        if (mSmoothedTimings.totalMs <= 0.0) {
            mSmoothedTimings = { sim, pri, rst, gi, svgf, post, tot };
        } else {
            mSmoothedTimings.simMs     = mSmoothedTimings.simMs * (1.0 - a) + sim * a;
            mSmoothedTimings.primaryMs = mSmoothedTimings.primaryMs * (1.0 - a) + pri * a;
            mSmoothedTimings.restirMs  = mSmoothedTimings.restirMs * (1.0 - a) + rst * a;
            mSmoothedTimings.giMs      = mSmoothedTimings.giMs * (1.0 - a) + gi * a;
            mSmoothedTimings.svgfMs    = mSmoothedTimings.svgfMs * (1.0 - a) + svgf * a;
            mSmoothedTimings.postMs    = mSmoothedTimings.postMs * (1.0 - a) + post * a;
            mSmoothedTimings.totalMs   = mSmoothedTimings.totalMs * (1.0 - a) + tot * a;
        }
    }

    float instMs = dt * 1000.0f;
    mSmoothedFrameMs = mSmoothedFrameMs * 0.9f + instMs * 0.1f;
    mSmoothedFps = (mSmoothedFrameMs > 0.05f) ? (1000.0f / mSmoothedFrameMs) : 999.0f;

    // prepare FrameCB
    float tanY = mCam.tanHalfFovY();
    float tanX = tanY * aspect;
    float ce = std::cos(mSunElevation);
    Vec3 sunDir = vnorm({ std::sin(mSunAzimuth) * ce, std::sin(mSunElevation), std::cos(mSunAzimuth) * ce });

    uint32_t jIdx = (mFrameIdx & 15u) + 1u;
    float jx = halton(jIdx, 2u) - 0.5f;
    float jy = halton(jIdx, 3u) - 0.5f;

    uint32_t flags = 0u;
    if (mShowHud) flags |= FLAG_SHOW_HUD;
    if (mResetHistory) flags |= FLAG_RESET_HISTORY;
    if (mPreset.cavernMode) flags |= FLAG_CAVERN_MODE;
    if (checkNan) flags |= FLAG_CHECK_NAN;

    bool fireTool = (mToolId == 0u) ? in.fireJustPressed : in.fireHeld;

    FrameCBCPU cb{};
    cb.camPos         = { mCam.pos.x, mCam.pos.y, mCam.pos.z, tanY };
    cb.camRight       = { mCam.right.x * tanX, mCam.right.y * tanX, mCam.right.z * tanX, aspect };
    cb.camUp          = { mCam.up.x * tanY, mCam.up.y * tanY, mCam.up.z * tanY, 0.1f };
    cb.camForward     = { mCam.forward.x, mCam.forward.y, mCam.forward.z, mTimeSec };

    cb.prevCamPos     = { mCam.prevPos.x, mCam.prevPos.y, mCam.prevPos.z, mCam.prevTanHalfFovY };
    cb.prevCamRight   = { mCam.prevRight.x, mCam.prevRight.y, mCam.prevRight.z, mCam.prevAspect };
    cb.prevCamUp      = { mCam.prevUp.x, mCam.prevUp.y, mCam.prevUp.z, dt };
    cb.prevCamForward = { mCam.prevForward.x, mCam.prevForward.y, mCam.prevForward.z, 1.0f };

    cb.sunDir         = { sunDir.x, sunDir.y, sunDir.z, mPreset.sunRadius };
    cb.sunColor       = { mPreset.sunColor.x, mPreset.sunColor.y, mPreset.sunColor.z, mPreset.skyIntensity };
    cb.skyZenith      = { mPreset.skyZenith.x, mPreset.skyZenith.y, mPreset.skyZenith.z, mPreset.fogDensity };
    cb.skyHorizon     = { mPreset.skyHorizon.x, mPreset.skyHorizon.y, mPreset.skyHorizon.z, mPreset.exposure };

    cb.jitterAndPrev  = { jx, jy, mPrevJitterX, mPrevJitterY };
    cb.dimsAndFrame   = { mWidth, mHeight, mFrameIdx, mSimTick };
    cb.sceneAndFlags  = { mSceneId, mDebugView, flags, static_cast<uint32_t>(mGpu->backendType()) };
    cb.toolAndCam     = { mToolId, mBrushMat, mCam.orbitMode ? 1u : 0u, mPaused ? 1u : 0u };

    cb.gpuTimes0      = {
        static_cast<float>(mSmoothedTimings.simMs),
        static_cast<float>(mSmoothedTimings.primaryMs),
        static_cast<float>(mSmoothedTimings.restirMs),
        static_cast<float>(mSmoothedTimings.giMs)
    };
    cb.gpuTimes1      = {
        static_cast<float>(mSmoothedTimings.svgfMs),
        static_cast<float>(mSmoothedTimings.postMs),
        static_cast<float>(mSmoothedTimings.totalMs),
        mSmoothedFps
    };
    cb.cpuAndFrame    = { mSmoothedFrameMs, mBrushRadius, in.cursorNormX, in.cursorNormY };
    cb.toolAction     = {
        fireTool ? 1u : 0u,
        floatToBits(mBlastRadius),
        mCollapsePhase,
        std::min(mLastStats.emissiveCount, WORLD_MAX_LIGHTS)
    };

    std::memcpy(mGpu->mappedPtr(mFrameCB[fi]), &cb, sizeof(cb));

    mGpu->cmdTimestamp(TS_START);
    if (mNeedSceneGen) {
        recordSceneGenerate();
    }
    recordSimulationPasses(fireTool, false);
    mGpu->cmdTimestamp(TS_SIM_END);
    recordRenderPasses();

    // schedule async 64-byte stats readback for this frame slot
    mGpu->cmdCopyBuffer(mStateReadback[fi], 0, mAllocState, 0, sizeof(AllocStateHeader));
    mReadbackReady[fi] = true;

    mGpu->endFrame(mDisplayOut);

    mPrevJitterX = jx;
    mPrevJitterY = jy;
    mResetHistory = false;
    mPing = 1u - mPing;
    mFrameIdx++;
}

bool VoxelApp::saveScreenshot(const std::string& outPath) {
    std::filesystem::path p(outPath);
    if (p.has_parent_path()) {
        std::error_code ec;
        std::filesystem::create_directories(p.parent_path(), ec);
    }
    std::vector<uint8_t> rgba;
    uint32_t w = 0, h = 0;
    if (!mGpu->readbackTextureRGBA8(mDisplayOut, rgba, w, h)) return false;
    return writePngFromRGBA8(outPath, w, h, rgba.data());
}

int VoxelApp::runBenchmark(uint32_t frames) {
    frames = std::max(frames, 10u);
    std::printf("[%s] benchmark start | adapter: %s | %ux%u | scene %u | %u frames\n",
        mGpu->backendName(), mGpu->adapterName(), mWidth, mHeight, mSceneId + 1u, frames);

    InputState idle{};
    // warm up temporal buffers and GPU clocks
    for (uint32_t i = 0; i < 24u; ++i) {
        tickAndRender(1.0f / 60.0f, idle, false);
    }

    GpuPassTimings sum{};
    double minTot = 1e9, maxTot = 0.0;
    uint32_t sampleCnt = 0;

    auto t0 = std::chrono::high_resolution_clock::now();
    for (uint32_t i = 0; i < frames; ++i) {
        tickAndRender(1.0f / 60.0f, idle, true);
        if (mGpu->completedFrames() > 2u) {
            double sim  = mGpu->getTimestampMs(TS_START, TS_SIM_END);
            double pri  = mGpu->getTimestampMs(TS_SIM_END, TS_PRI_END);
            double rst  = mGpu->getTimestampMs(TS_PRI_END, TS_RESTIR_END);
            double gi   = mGpu->getTimestampMs(TS_RESTIR_END, TS_GI_END);
            double svgf = mGpu->getTimestampMs(TS_GI_END, TS_SVGF_END);
            double post = mGpu->getTimestampMs(TS_SVGF_END, TS_POST_END);
            double tot  = mGpu->getTimestampMs(TS_START, TS_POST_END);
            sum.simMs     += sim;
            sum.primaryMs += pri;
            sum.restirMs  += rst;
            sum.giMs      += gi;
            sum.svgfMs    += svgf;
            sum.postMs    += post;
            sum.totalMs   += tot;
            minTot = std::min(minTot, tot);
            maxTot = std::max(maxTot, tot);
            sampleCnt++;
        }
    }
    mGpu->waitIdle();
    auto t1 = std::chrono::high_resolution_clock::now();
    double wallMs = std::chrono::duration<double, std::milli>(t1 - t0).count() / static_cast<double>(frames);

    // read latest stats from last written frame slot
    uint32_t lastSlot = (mFrameIdx - 1u) % GPU_FRAME_COUNT;
    AllocStateHeader st{};
    if (const void* ptr = mGpu->mappedPtr(mStateReadback[lastSlot])) {
        std::memcpy(&st, ptr, sizeof(st));
    }

    double inv = (sampleCnt > 0u) ? (1.0 / static_cast<double>(sampleCnt)) : 1.0;
    double avgTot = sum.totalMs * inv;
    double gpuFps = (avgTot > 1e-4) ? (1000.0 / avgTot) : 0.0;

    std::printf("  GPU pass breakdown (avg over %u frames):\n", sampleCnt);
    std::printf("    sim + accel : %6.3f ms\n", sum.simMs * inv);
    std::printf("    primary+vol : %6.3f ms\n", sum.primaryMs * inv);
    std::printf("    ReSTIR DI   : %6.3f ms\n", sum.restirMs * inv);
    std::printf("    GI + refr   : %6.3f ms\n", sum.giMs * inv);
    std::printf("    SVGF denoise: %6.3f ms\n", sum.svgfMs * inv);
    std::printf("    post + HUD  : %6.3f ms\n", sum.postMs * inv);
    std::printf("    total GPU   : %6.3f ms (min %.3f, max %.3f, %.1f GPU FPS, wall %.3f ms)\n",
        avgTot, minTot, maxTot, gpuFps, wallMs);
    std::printf("  world stats   : allocBricks=%u activeBricks=%u emissiveLights=%u approxVoxels=%u NaNs=%u\n",
        st.allocCount, st.activeCount, st.emissiveCount, st.voxelCount, st.nanCount);

    return (st.nanCount == 0u) ? 0 : 2;
}

int VoxelApp::runCapture() {
    std::string prefix = (mGpu->backendType() == BackendType::Vulkan) ? "vk" : "dx12";
    std::string dir = mCfg.renderDir;
    std::error_code ec;
    std::filesystem::create_directories(dir, ec);

    InputState idle{};
    auto settle = [&](uint32_t n) {
        for (uint32_t i = 0; i < n; ++i) tickAndRender(1.0f / 60.0f, idle, true);
    };

    auto cap = [&](const std::string& name) -> bool {
        std::string full = dir + "/" + prefix + "_" + name + ".png";
        bool ok = saveScreenshot(full);
        std::printf("[%s] capture %s -> %s\n", mGpu->backendName(), full.c_str(), ok ? "OK" : "FAIL");
        return ok;
    };

    mShowHud = true;
    mPaused = false;

    // 1. scene 1 - sunlit stone courtyard
    setScene(0);
    mDebugView = 0;
    settle(40);
    if (!cap("scene1_courtyard")) return 1;

    // debug view 2 - albedo + world normals split
    mDebugView = 2;
    settle(2);
    if (!cap("debug_albedo_normals")) return 1;

    // debug view 3 - ray steps heatmap + active bricks
    mDebugView = 3;
    settle(2);
    if (!cap("debug_steps_active")) return 1;

    // 2. scene 2 - lava canyon bridge and watchtower
    setScene(1);
    mDebugView = 0;
    settle(40);
    if (!cap("scene2_lava_bridge")) return 1;

    // action capture - detonate pier TNT + central bridge span for dramatic collapse into lava
    mToolId = 0;
    mBlastRadius = 15.0f;
    InputState fire1{};
    fire1.cursorNormX = 0.37f;
    fire1.cursorNormY = 0.67f;
    fire1.fireJustPressed = true;
    tickAndRender(1.0f / 60.0f, fire1, true);
    settle(4);
    InputState fire2{};
    fire2.cursorNormX = 0.50f;
    fire2.cursorNormY = 0.55f;
    fire2.fireJustPressed = true;
    tickAndRender(1.0f / 60.0f, fire2, true);
    settle(4);
    InputState fire3{};
    fire3.cursorNormX = 0.60f;
    fire3.cursorNormY = 0.63f;
    fire3.fireJustPressed = true;
    tickAndRender(1.0f / 60.0f, fire3, true);
    settle(54);
    if (!cap("scene2_destruction")) return 1;

    // 3. scene 3 - underground crystal cavern
    setScene(2);
    mDebugView = 0;
    settle(40);
    if (!cap("scene3_crystal_cavern")) return 1;

    // debug view 1 - indirect GI bounce showcase in crystal cavern
    mDebugView = 1;
    settle(2);
    if (!cap("debug_indirect_gi")) return 1;

    return 0;
}
