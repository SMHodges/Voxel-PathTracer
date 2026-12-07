#pragma once

// thin API-agnostic compute RHI shared across DX12 and Vulkan backends

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

static constexpr uint32_t GPU_FRAME_COUNT    = 2;
static constexpr uint32_t GPU_MAX_TIMESTAMPS = 32;
static constexpr uint32_t GPU_SRV_BUF_SLOTS  = 6;
static constexpr uint32_t GPU_SRV_TEX_SLOTS  = 9;
static constexpr uint32_t GPU_UAV_BUF_SLOTS  = 8;
static constexpr uint32_t GPU_UAV_TEX_SLOTS  = 6;

enum class BackendType : uint32_t {
    DX12   = 0,
    Vulkan = 1
};

enum class TexFormat : uint32_t {
    RGBA8_UNORM = 0,
    RGBA16F     = 1,
    RG16F       = 2,
    R32_UINT    = 3,
    R32F        = 4,
    RGBA32F     = 5
};

enum class BufferUsage : uint32_t {
    Device   = 0,
    Upload   = 1,
    Readback = 2,
    Uniform  = 3
};

struct GpuBuffer {
    uint32_t id = 0;
    bool valid() const { return id != 0; }
};

struct GpuTexture {
    uint32_t id = 0;
    bool valid() const { return id != 0; }
};

struct GpuPipeline {
    uint32_t id = 0;
    bool valid() const { return id != 0; }
};

struct GpuBindings {
    GpuBuffer  cbv{};
    GpuBuffer  srvBuf[GPU_SRV_BUF_SLOTS]{};
    GpuTexture srvTex[GPU_SRV_TEX_SLOTS]{};
    GpuBuffer  uavBuf[GPU_UAV_BUF_SLOTS]{};
    GpuTexture uavTex[GPU_UAV_TEX_SLOTS]{};
};

class GpuDevice {
public:
    virtual ~GpuDevice() = default;

    virtual bool init(HWND hwnd, uint32_t width, uint32_t height, const std::string& shaderRoot) = 0;
    virtual void shutdown() = 0;
    virtual bool resize(uint32_t width, uint32_t height) = 0;
    virtual void waitIdle() = 0;

    virtual BackendType backendType() const = 0;
    virtual const char* backendName() const = 0;
    virtual const char* adapterName() const = 0;
    virtual uint32_t    width() const = 0;
    virtual uint32_t    height() const = 0;

    virtual GpuBuffer   createBuffer(uint64_t sizeBytes, uint32_t stride, BufferUsage usage) = 0;
    virtual void        destroyBuffer(GpuBuffer buf) = 0;
    virtual void*       mappedPtr(GpuBuffer buf) = 0;

    virtual GpuTexture  createTexture(uint32_t w, uint32_t h, TexFormat fmt) = 0;
    virtual void        destroyTexture(GpuTexture tex) = 0;

    virtual GpuPipeline createPipeline(const char* shaderName) = 0;
    virtual void        destroyPipeline(GpuPipeline pipe) = 0;

    virtual uint32_t    beginFrame() = 0;
    virtual void        endFrame(GpuTexture presentTex) = 0;

    virtual void        cmdPushConstants(const void* data, uint32_t sizeBytes) = 0;
    virtual void        cmdDispatch(GpuPipeline pipe, const GpuBindings& b, uint32_t gx, uint32_t gy, uint32_t gz) = 0;
    virtual void        cmdDispatchIndirect(GpuPipeline pipe, const GpuBindings& b, GpuBuffer argBuf, uint64_t offsetBytes) = 0;
    virtual void        cmdBarrierAll() = 0;
    virtual void        cmdCopyBuffer(GpuBuffer dst, uint64_t dstOff, GpuBuffer src, uint64_t srcOff, uint64_t sizeBytes) = 0;
    virtual void        cmdTimestamp(uint32_t queryIndex) = 0;

    virtual double      getTimestampMs(uint32_t startQuery, uint32_t endQuery) const = 0;
    virtual uint64_t    completedFrames() const = 0;

    // synchronous readback helper for lossless PNG capture
    virtual bool        readbackTextureRGBA8(GpuTexture tex, std::vector<uint8_t>& outRgba, uint32_t& outW, uint32_t& outH) = 0;
};

std::unique_ptr<GpuDevice> createDx12Device();
std::unique_ptr<GpuDevice> createVulkanDevice();

// shared utility to load compiled shader bytecode from disk
bool gpuReadBinaryFile(const std::string& path, std::vector<uint8_t>& outBytes);
