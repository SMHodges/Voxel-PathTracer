#pragma once

// API-agnostic voxel path tracer and simulation orchestrator

#include "camera.h"
#include "gpu.h"
#include "sim_types.h"
#include <memory>
#include <string>

class VoxelApp {
public:
    bool init(const AppConfig& cfg, HWND hwnd);
    void shutdown();
    bool resize(uint32_t width, uint32_t height);

    void tickAndRender(float dtSec, const InputState& in, bool checkNan = false);

    // interactive controls
    void setScene(uint32_t sceneId);
    void resetScene();
    void cycleDebugView();
    void togglePause();
    void toggleHud();
    void toggleCameraMode();
    void setTool(uint32_t toolId);
    void cycleBrushMaterial(int delta);
    void adjustToolRadius(float delta);
    bool saveScreenshot(const std::string& outPath);

    // automated CLI modes
    int  runBenchmark(uint32_t frames);
    int  runCapture();

    SandboxCamera& camera() { return mCam; }
    const GpuPassTimings& timings() const { return mSmoothedTimings; }
    const AllocStateHeader& stats() const { return mLastStats; }
    const char* backendName() const { return mGpu ? mGpu->backendName() : "NONE"; }
    const char* adapterName() const { return mGpu ? mGpu->adapterName() : "NONE"; }
    uint32_t sceneId() const { return mSceneId; }
    uint32_t toolId() const { return mToolId; }
    uint32_t brushMat() const { return mBrushMat; }
    uint32_t debugView() const { return mDebugView; }
    bool paused() const { return mPaused; }

private:
    bool createWorldResources();
    bool createScreenResources(uint32_t w, uint32_t h);
    void destroyScreenResources();
    bool createPipelines();

    void recordSceneGenerate();
    void recordSimulationPasses(bool fireTool, bool resetBlastOnly);
    void recordCollapseStep();
    void recordRenderPasses();

    std::unique_ptr<GpuDevice> mGpu;
    AppConfig                  mCfg{};
    SandboxCamera              mCam{};
    ScenePreset                mPreset{};

    uint32_t mWidth = 1;
    uint32_t mHeight = 1;
    uint32_t mSceneId = 0;
    uint32_t mDebugView = 0;
    uint32_t mToolId = 0; // 0=blast, 1=laser, 2=brush
    uint32_t mBrushMat = MAT_WATER;
    float    mBlastRadius = 11.5f;
    float    mBrushRadius = 5.0f;
    bool     mPaused = false;
    bool     mShowHud = true;
    bool     mNeedSceneGen = true;
    bool     mResetHistory = true;

    float    mSunAzimuth = 0.58f;
    float    mSunElevation = 0.56f;
    float    mTimeSec = 0.0f;
    uint32_t mFrameIdx = 0;
    uint32_t mSimTick = 0;
    uint32_t mPing = 0;
    float    mPrevJitterX = 0.0f;
    float    mPrevJitterY = 0.0f;

    // structural collapse state machine
    uint32_t mCollapsePhase = 0; // 0=idle, 1=seed, 2..15=relax, 16=fracture
    uint32_t mCollapsePing = 0;

    // telemetry
    GpuPassTimings   mSmoothedTimings{};
    AllocStateHeader mLastStats{};
    float            mSmoothedFrameMs = 16.0f;
    float            mSmoothedFps = 60.0f;

    // GPU pipelines
    GpuPipeline mPipeSceneGen{};
    GpuPipeline mPipeBrickAccel{};
    GpuPipeline mPipeSimTools{};
    GpuPipeline mPipeSimBuildActive{};
    GpuPipeline mPipeSimStep{};
    GpuPipeline mPipeSimCollapse{};
    GpuPipeline mPipeSimParticles{};
    GpuPipeline mPipePtPrimary{};
    GpuPipeline mPipePtVolumetrics{};
    GpuPipeline mPipePtRestirDi{};
    GpuPipeline mPipePtRestirSpatial{};
    GpuPipeline mPipePtGiBounce{};
    GpuPipeline mPipePtSpecular{};
    GpuPipeline mPipeSvgfTemporal{};
    GpuPipeline mPipeSvgfAtrous{};
    GpuPipeline mPipeParticlesRender{};
    GpuPipeline mPipePostBloom{};
    GpuPipeline mPipePostCompose{};

    // persistent world buffers
    GpuBuffer mBrickGrid{};
    GpuBuffer mBrickData{};
    GpuBuffer mBrickSubMask{};
    GpuBuffer mMacroGrid{};
    GpuBuffer mBrickDirty{};
    GpuBuffer mAllocState{};
    GpuBuffer mActiveBricks{};
    GpuBuffer mIndirectArgs{};
    GpuBuffer mSupportBuf[2]{};
    GpuBuffer mEmissiveLights{};
    GpuBuffer mParticles{};
    GpuBuffer mBlastQueue{};
    GpuBuffer mFrameCB[GPU_FRAME_COUNT]{};
    GpuBuffer mStateReadback[GPU_FRAME_COUNT]{};
    bool      mReadbackReady[GPU_FRAME_COUNT]{};

    // resolution-dependent buffers and textures
    GpuBuffer  mReservoir[2]{};
    GpuBuffer  mReservoirTemp{};
    GpuBuffer  mHistMoments[2]{};

    GpuTexture mPosMat[2]{};
    GpuTexture mNormDepth[2]{};
    GpuTexture mAlbedo{};
    GpuTexture mEmissiveVol{};
    GpuTexture mMotion{};
    GpuTexture mVolHalfTex{};
    GpuTexture mBloomHalf{};
    GpuTexture mBloomQuarter{};
    GpuTexture mBloomEighth{};
    GpuTexture mBloomUpQuarter{};
    GpuTexture mBloomFinal{};
    GpuTexture mParticleOverlay{};
    GpuTexture mDirectRaw{};
    GpuTexture mIndirectRaw{};
    GpuTexture mSpecDirect{};
    GpuTexture mSpecRaw{};
    GpuTexture mHistDirect[2]{};
    GpuTexture mHistIndirect[2]{};
    GpuTexture mHistSpec[2]{};
    GpuTexture mAtrousDirect[2]{};
    GpuTexture mAtrousIndirect[2]{};
    GpuTexture mAtrousSpec[2]{};
    GpuTexture mDisplayOut{};
};
