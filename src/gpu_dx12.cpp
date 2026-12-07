// native DirectX 12 compute RHI backend

#include "gpu.h"
#include <d3d12.h>
#include <dxgi1_6.h>
#include <wrl/client.h>
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <fstream>

using Microsoft::WRL::ComPtr;

bool gpuReadBinaryFile(const std::string& path, std::vector<uint8_t>& outBytes) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f) return false;
    std::streamsize sz = f.tellg();
    if (sz <= 0) return false;
    outBytes.resize(static_cast<size_t>(sz));
    f.seekg(0, std::ios::beg);
    return static_cast<bool>(f.read(reinterpret_cast<char*>(outBytes.data()), sz));
}

namespace {

static constexpr uint32_t DX12_SLOTS_PER_DISPATCH = 30;
static constexpr uint32_t DX12_FRAME_DESC_CAP     = 4096;
static constexpr uint32_t DX12_CPU_DESC_CAP       = 2048;
static constexpr uint32_t DX12_SWAP_BUFFERS       = 3;

DXGI_FORMAT toDxgiFormat(TexFormat fmt) {
    switch (fmt) {
    case TexFormat::RGBA8_UNORM: return DXGI_FORMAT_R8G8B8A8_UNORM;
    case TexFormat::RGBA16F:     return DXGI_FORMAT_R16G16B16A16_FLOAT;
    case TexFormat::RG16F:       return DXGI_FORMAT_R16G16_FLOAT;
    case TexFormat::R32_UINT:    return DXGI_FORMAT_R32_UINT;
    case TexFormat::R32F:        return DXGI_FORMAT_R32_FLOAT;
    case TexFormat::RGBA32F:     return DXGI_FORMAT_R32G32B32A32_FLOAT;
    }
    return DXGI_FORMAT_R8G8B8A8_UNORM;
}

struct DxBufEntry {
    ComPtr<ID3D12Resource> res;
    uint64_t               size = 0;
    uint32_t               stride = 0;
    BufferUsage            usage = BufferUsage::Device;
    D3D12_RESOURCE_STATES  state = D3D12_RESOURCE_STATE_COMMON;
    void*                  mapped = nullptr;
    uint32_t               cbvIdx = UINT32_MAX;
    uint32_t               srvIdx = UINT32_MAX;
    uint32_t               uavIdx = UINT32_MAX;
    bool                   alive = false;
};

struct DxTexEntry {
    ComPtr<ID3D12Resource> res;
    uint32_t               w = 0;
    uint32_t               h = 0;
    TexFormat              fmt = TexFormat::RGBA8_UNORM;
    D3D12_RESOURCE_STATES  state = D3D12_RESOURCE_STATE_COMMON;
    uint32_t               srvIdx = UINT32_MAX;
    uint32_t               uavIdx = UINT32_MAX;
    bool                   alive = false;
};

struct DxPipeEntry {
    ComPtr<ID3D12PipelineState> pso;
    bool                        alive = false;
};

class Dx12Device final : public GpuDevice {
public:
    ~Dx12Device() override { shutdown(); }

    bool init(HWND hwnd, uint32_t width, uint32_t height, const std::string& shaderRoot) override {
        mHwnd = hwnd;
        mWidth = std::max(width, 1u);
        mHeight = std::max(height, 1u);
        mShaderRoot = shaderRoot;

        if (FAILED(CreateDXGIFactory2(0, IID_PPV_ARGS(&mFactory)))) {
            std::fprintf(stderr, "dx12: CreateDXGIFactory2 failed\n");
            return false;
        }

        BOOL tearing = FALSE;
        if (SUCCEEDED(mFactory->CheckFeatureSupport(DXGI_FEATURE_PRESENT_ALLOW_TEARING, &tearing, sizeof(tearing)))) {
            mAllowTearing = (tearing == TRUE);
        }

        // pick high-performance hardware adapter
        ComPtr<IDXGIAdapter1> chosen;
        for (UINT i = 0; mFactory->EnumAdapterByGpuPreference(i, DXGI_GPU_PREFERENCE_HIGH_PERFORMANCE, IID_PPV_ARGS(&chosen)) != DXGI_ERROR_NOT_FOUND; ++i) {
            DXGI_ADAPTER_DESC1 desc{};
            chosen->GetDesc1(&desc);
            if (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) {
                chosen.Reset();
                continue;
            }
            if (SUCCEEDED(D3D12CreateDevice(chosen.Get(), D3D_FEATURE_LEVEL_12_0, IID_PPV_ARGS(&mDevice)))) {
                char utf8[256]{};
                WideCharToMultiByte(CP_UTF8, 0, desc.Description, -1, utf8, sizeof(utf8), nullptr, nullptr);
                mAdapterName = utf8;
                break;
            }
            chosen.Reset();
        }
        if (!mDevice) {
            std::fprintf(stderr, "dx12: no suitable hardware adapter found\n");
            return false;
        }

        D3D12_COMMAND_QUEUE_DESC qd{};
        qd.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
        if (FAILED(mDevice->CreateCommandQueue(&qd, IID_PPV_ARGS(&mQueue)))) return false;
        mQueue->GetTimestampFrequency(&mTimestampFreq);

        // create descriptor heaps
        mDescInc = mDevice->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);

        D3D12_DESCRIPTOR_HEAP_DESC cpuHd{};
        cpuHd.Type = D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;
        cpuHd.NumDescriptors = DX12_CPU_DESC_CAP;
        cpuHd.Flags = D3D12_DESCRIPTOR_HEAP_FLAG_NONE;
        if (FAILED(mDevice->CreateDescriptorHeap(&cpuHd, IID_PPV_ARGS(&mCpuHeap)))) return false;

        D3D12_DESCRIPTOR_HEAP_DESC gpuHd{};
        gpuHd.Type = D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;
        gpuHd.NumDescriptors = DX12_FRAME_DESC_CAP * GPU_FRAME_COUNT;
        gpuHd.Flags = D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE;
        if (FAILED(mDevice->CreateDescriptorHeap(&gpuHd, IID_PPV_ARGS(&mGpuHeap)))) return false;

        if (!createNullDescriptors()) return false;
        if (!createRootSigAndCmdSig()) return false;

        // command allocators and list
        for (uint32_t i = 0; i < GPU_FRAME_COUNT; ++i) {
            if (FAILED(mDevice->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, IID_PPV_ARGS(&mCmdAlloc[i])))) return false;
        }
        if (FAILED(mDevice->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, mCmdAlloc[0].Get(), nullptr, IID_PPV_ARGS(&mCmdList)))) return false;
        mCmdList->Close();

        // synchronization fence
        if (FAILED(mDevice->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&mFence)))) return false;
        mFenceEvent = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!mFenceEvent) return false;

        // GPU timestamp query heap + readback buffer
        D3D12_QUERY_HEAP_DESC qhd{};
        qhd.Type = D3D12_QUERY_HEAP_TYPE_TIMESTAMP;
        qhd.Count = GPU_MAX_TIMESTAMPS * GPU_FRAME_COUNT;
        if (FAILED(mDevice->CreateQueryHeap(&qhd, IID_PPV_ARGS(&mQueryHeap)))) return false;

        D3D12_HEAP_PROPERTIES rbHp{ D3D12_HEAP_TYPE_READBACK };
        D3D12_RESOURCE_DESC rbRd{};
        rbRd.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
        rbRd.Width = sizeof(uint64_t) * GPU_MAX_TIMESTAMPS * GPU_FRAME_COUNT;
        rbRd.Height = 1;
        rbRd.DepthOrArraySize = 1;
        rbRd.MipLevels = 1;
        rbRd.SampleDesc.Count = 1;
        rbRd.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
        if (FAILED(mDevice->CreateCommittedResource(&rbHp, D3D12_HEAP_FLAG_NONE, &rbRd,
            D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&mTimestampReadback)))) return false;
        mTimestampReadback->Map(0, nullptr, reinterpret_cast<void**>(&mTimestampPtr));

        if (mHwnd) {
            if (!createSwapchain()) return false;
        }

        // reserve id 0 as invalid
        mBuffers.emplace_back();
        mTextures.emplace_back();
        mPipelines.emplace_back();
        return true;
    }

    void shutdown() override {
        if (!mDevice) return;
        waitIdle();
        if (mTimestampReadback && mTimestampPtr) {
            mTimestampReadback->Unmap(0, nullptr);
            mTimestampPtr = nullptr;
        }
        for (auto& b : mBuffers) {
            if (b.alive && b.mapped) {
                b.res->Unmap(0, nullptr);
                b.mapped = nullptr;
            }
        }
        mBuffers.clear();
        mTextures.clear();
        mPipelines.clear();
        for (auto& bb : mBackBuffers) bb.Reset();
        mSwapChain.Reset();
        mTimestampReadback.Reset();
        mQueryHeap.Reset();
        mNullCbvRes.Reset();
        mCmdList.Reset();
        for (auto& a : mCmdAlloc) a.Reset();
        mCmdSig.Reset();
        mRootSig.Reset();
        mGpuHeap.Reset();
        mCpuHeap.Reset();
        mFence.Reset();
        if (mFenceEvent) {
            CloseHandle(mFenceEvent);
            mFenceEvent = nullptr;
        }
        mQueue.Reset();
        mDevice.Reset();
        mFactory.Reset();
    }

    bool resize(uint32_t width, uint32_t height) override {
        if (width == 0 || height == 0) return true;
        mWidth = width;
        mHeight = height;
        if (!mSwapChain) return true;
        waitIdle();
        for (auto& bb : mBackBuffers) bb.Reset();
        UINT flags = mAllowTearing ? DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING : 0;
        HRESULT hr = mSwapChain->ResizeBuffers(DX12_SWAP_BUFFERS, mWidth, mHeight, DXGI_FORMAT_R8G8B8A8_UNORM, flags);
        if (FAILED(hr)) return false;
        for (uint32_t i = 0; i < DX12_SWAP_BUFFERS; ++i) {
            if (FAILED(mSwapChain->GetBuffer(i, IID_PPV_ARGS(&mBackBuffers[i])))) return false;
        }
        return true;
    }

    void waitIdle() override {
        if (!mQueue || !mFence) return;
        uint64_t val = ++mNextFenceVal;
        if (SUCCEEDED(mQueue->Signal(mFence.Get(), val))) {
            if (mFence->GetCompletedValue() < val) {
                mFence->SetEventOnCompletion(val, mFenceEvent);
                WaitForSingleObject(mFenceEvent, INFINITE);
            }
        }
    }

    BackendType backendType() const override { return BackendType::DX12; }
    const char* backendName() const override { return "DX12"; }
    const char* adapterName() const override { return mAdapterName.c_str(); }
    uint32_t    width() const override { return mWidth; }
    uint32_t    height() const override { return mHeight; }

    GpuBuffer createBuffer(uint64_t sizeBytes, uint32_t stride, BufferUsage usage) override {
        uint64_t allocSize = std::max<uint64_t>(sizeBytes, 16);
        if (usage == BufferUsage::Uniform) {
            allocSize = (allocSize + 255ull) & ~255ull;
        }

        D3D12_HEAP_PROPERTIES hp{};
        D3D12_RESOURCE_STATES initState = D3D12_RESOURCE_STATE_COMMON;
        D3D12_RESOURCE_FLAGS  flags = D3D12_RESOURCE_FLAG_NONE;
        if (usage == BufferUsage::Device) {
            hp.Type = D3D12_HEAP_TYPE_DEFAULT;
            flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
            initState = D3D12_RESOURCE_STATE_COMMON;
        } else if (usage == BufferUsage::Upload || usage == BufferUsage::Uniform) {
            hp.Type = D3D12_HEAP_TYPE_UPLOAD;
            initState = D3D12_RESOURCE_STATE_GENERIC_READ;
        } else {
            hp.Type = D3D12_HEAP_TYPE_READBACK;
            initState = D3D12_RESOURCE_STATE_COPY_DEST;
        }

        D3D12_RESOURCE_DESC rd{};
        rd.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
        rd.Width = allocSize;
        rd.Height = 1;
        rd.DepthOrArraySize = 1;
        rd.MipLevels = 1;
        rd.SampleDesc.Count = 1;
        rd.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
        rd.Flags = flags;

        DxBufEntry e{};
        e.size = allocSize;
        e.stride = stride;
        e.usage = usage;
        e.state = initState;
        if (FAILED(mDevice->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &rd, initState, nullptr, IID_PPV_ARGS(&e.res)))) {
            return {};
        }

        if (usage == BufferUsage::Upload || usage == BufferUsage::Uniform) {
            D3D12_RANGE empty{ 0, 0 };
            e.res->Map(0, &empty, &e.mapped);
        } else if (usage == BufferUsage::Readback) {
            e.res->Map(0, nullptr, &e.mapped);
        }

        if (usage == BufferUsage::Uniform) {
            e.cbvIdx = allocCpuDesc();
            D3D12_CONSTANT_BUFFER_VIEW_DESC cv{};
            cv.BufferLocation = e.res->GetGPUVirtualAddress();
            cv.SizeInBytes = static_cast<UINT>(allocSize);
            mDevice->CreateConstantBufferView(&cv, cpuHandle(e.cbvIdx));
        }

        if (usage == BufferUsage::Device || usage == BufferUsage::Upload) {
            e.srvIdx = allocCpuDesc();
            D3D12_SHADER_RESOURCE_VIEW_DESC sv{};
            sv.ViewDimension = D3D12_SRV_DIMENSION_BUFFER;
            sv.Shader4ComponentMapping = D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING;
            if (stride == 0) {
                sv.Format = DXGI_FORMAT_R32_TYPELESS;
                sv.Buffer.NumElements = static_cast<UINT>(allocSize / 4);
                sv.Buffer.Flags = D3D12_BUFFER_SRV_FLAG_RAW;
            } else {
                sv.Format = DXGI_FORMAT_UNKNOWN;
                sv.Buffer.NumElements = static_cast<UINT>(allocSize / stride);
                sv.Buffer.StructureByteStride = stride;
            }
            mDevice->CreateShaderResourceView(e.res.Get(), &sv, cpuHandle(e.srvIdx));
        }

        if (usage == BufferUsage::Device) {
            e.uavIdx = allocCpuDesc();
            D3D12_UNORDERED_ACCESS_VIEW_DESC uv{};
            uv.ViewDimension = D3D12_UAV_DIMENSION_BUFFER;
            if (stride == 0) {
                uv.Format = DXGI_FORMAT_R32_TYPELESS;
                uv.Buffer.NumElements = static_cast<UINT>(allocSize / 4);
                uv.Buffer.Flags = D3D12_BUFFER_UAV_FLAG_RAW;
            } else {
                uv.Format = DXGI_FORMAT_UNKNOWN;
                uv.Buffer.NumElements = static_cast<UINT>(allocSize / stride);
                uv.Buffer.StructureByteStride = stride;
            }
            mDevice->CreateUnorderedAccessView(e.res.Get(), nullptr, &uv, cpuHandle(e.uavIdx));
        }

        e.alive = true;
        uint32_t id = static_cast<uint32_t>(mBuffers.size());
        mBuffers.push_back(std::move(e));
        return { id };
    }

    void destroyBuffer(GpuBuffer buf) override {
        if (!buf.valid() || buf.id >= mBuffers.size()) return;
        auto& b = mBuffers[buf.id];
        if (!b.alive) return;
        if (b.mapped && b.res) {
            b.res->Unmap(0, nullptr);
            b.mapped = nullptr;
        }
        b.res.Reset();
        b.alive = false;
    }

    void* mappedPtr(GpuBuffer buf) override {
        if (!buf.valid() || buf.id >= mBuffers.size()) return nullptr;
        return mBuffers[buf.id].mapped;
    }

    GpuTexture createTexture(uint32_t w, uint32_t h, TexFormat fmt) override {
        DXGI_FORMAT df = toDxgiFormat(fmt);
        D3D12_HEAP_PROPERTIES hp{ D3D12_HEAP_TYPE_DEFAULT };
        D3D12_RESOURCE_DESC rd{};
        rd.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
        rd.Width = std::max(w, 1u);
        rd.Height = std::max(h, 1u);
        rd.DepthOrArraySize = 1;
        rd.MipLevels = 1;
        rd.Format = df;
        rd.SampleDesc.Count = 1;
        rd.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;

        DxTexEntry e{};
        e.w = w;
        e.h = h;
        e.fmt = fmt;
        e.state = D3D12_RESOURCE_STATE_COMMON;
        if (FAILED(mDevice->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &rd, e.state, nullptr, IID_PPV_ARGS(&e.res)))) {
            return {};
        }

        e.srvIdx = allocCpuDesc();
        D3D12_SHADER_RESOURCE_VIEW_DESC sv{};
        sv.Format = df;
        sv.ViewDimension = D3D12_SRV_DIMENSION_TEXTURE2D;
        sv.Shader4ComponentMapping = D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING;
        sv.Texture2D.MipLevels = 1;
        mDevice->CreateShaderResourceView(e.res.Get(), &sv, cpuHandle(e.srvIdx));

        e.uavIdx = allocCpuDesc();
        D3D12_UNORDERED_ACCESS_VIEW_DESC uv{};
        uv.Format = df;
        uv.ViewDimension = D3D12_UAV_DIMENSION_TEXTURE2D;
        mDevice->CreateUnorderedAccessView(e.res.Get(), nullptr, &uv, cpuHandle(e.uavIdx));

        e.alive = true;
        uint32_t id = static_cast<uint32_t>(mTextures.size());
        mTextures.push_back(std::move(e));
        return { id };
    }

    void destroyTexture(GpuTexture tex) override {
        if (!tex.valid() || tex.id >= mTextures.size()) return;
        auto& t = mTextures[tex.id];
        if (!t.alive) return;
        t.res.Reset();
        t.alive = false;
    }

    GpuPipeline createPipeline(const char* shaderName) override {
        std::string path = mShaderRoot + "/dxil/" + shaderName + ".dxil";
        std::vector<uint8_t> bytes;
        if (!gpuReadBinaryFile(path, bytes)) {
            std::fprintf(stderr, "dx12: failed to read %s\n", path.c_str());
            return {};
        }

        D3D12_COMPUTE_PIPELINE_STATE_DESC pd{};
        pd.pRootSignature = mRootSig.Get();
        pd.CS = { bytes.data(), bytes.size() };

        DxPipeEntry e{};
        if (FAILED(mDevice->CreateComputePipelineState(&pd, IID_PPV_ARGS(&e.pso)))) {
            std::fprintf(stderr, "dx12: CreateComputePipelineState failed for %s\n", shaderName);
            return {};
        }
        e.alive = true;
        uint32_t id = static_cast<uint32_t>(mPipelines.size());
        mPipelines.push_back(std::move(e));
        return { id };
    }

    void destroyPipeline(GpuPipeline pipe) override {
        if (!pipe.valid() || pipe.id >= mPipelines.size()) return;
        mPipelines[pipe.id].pso.Reset();
        mPipelines[pipe.id].alive = false;
    }

    uint32_t beginFrame() override {
        uint32_t fi = mFrameIndex;
        if (mFrameFenceVals[fi] != 0 && mFence->GetCompletedValue() < mFrameFenceVals[fi]) {
            mFence->SetEventOnCompletion(mFrameFenceVals[fi], mFenceEvent);
            WaitForSingleObject(mFenceEvent, INFINITE);
        }

        // read timestamps from this frame slot's previous execution
        if (mFrameMaxQuery[fi] > 0 && mTimestampPtr) {
            const uint64_t* src = mTimestampPtr + fi * GPU_MAX_TIMESTAMPS;
            std::memcpy(mLastTimestamps, src, sizeof(uint64_t) * GPU_MAX_TIMESTAMPS);
            mCompletedFrames++;
        }

        mFrameMaxQuery[fi] = 0;
        mFrameDescOffset = fi * DX12_FRAME_DESC_CAP;
        mFrameDescEnd = mFrameDescOffset + DX12_FRAME_DESC_CAP;

        mCmdAlloc[fi]->Reset();
        mCmdList->Reset(mCmdAlloc[fi].Get(), nullptr);

        ID3D12DescriptorHeap* heaps[] = { mGpuHeap.Get() };
        mCmdList->SetDescriptorHeaps(1, heaps);
        mCmdList->SetComputeRootSignature(mRootSig.Get());
        mBoundPso = nullptr;
        return fi;
    }

    void endFrame(GpuTexture presentTex) override {
        uint32_t fi = mFrameIndex;

        if (mFrameMaxQuery[fi] > 0) {
            uint32_t base = fi * GPU_MAX_TIMESTAMPS;
            mCmdList->ResolveQueryData(mQueryHeap.Get(), D3D12_QUERY_TYPE_TIMESTAMP,
                base, mFrameMaxQuery[fi], mTimestampReadback.Get(), base * sizeof(uint64_t));
        }

        if (mSwapChain && presentTex.valid() && presentTex.id < mTextures.size()) {
            auto& src = mTextures[presentTex.id];
            UINT bbIdx = mSwapChain->GetCurrentBackBufferIndex();
            ID3D12Resource* bb = mBackBuffers[bbIdx].Get();
            D3D12_RESOURCE_DESC bbDesc = bb->GetDesc();

            if (src.alive && src.w == bbDesc.Width && src.h == bbDesc.Height) {
                D3D12_RESOURCE_BARRIER bars[2]{};
                UINT n = 0;
                if (src.state != D3D12_RESOURCE_STATE_COPY_SOURCE) {
                    bars[n].Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
                    bars[n].Transition = { src.res.Get(), D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, src.state, D3D12_RESOURCE_STATE_COPY_SOURCE };
                    src.state = D3D12_RESOURCE_STATE_COPY_SOURCE;
                    n++;
                }
                bars[n].Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
                bars[n].Transition = { bb, D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, D3D12_RESOURCE_STATE_PRESENT, D3D12_RESOURCE_STATE_COPY_DEST };
                n++;
                mCmdList->ResourceBarrier(n, bars);

                mCmdList->CopyResource(bb, src.res.Get());

                D3D12_RESOURCE_BARRIER pb{};
                pb.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
                pb.Transition = { bb, D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_PRESENT };
                mCmdList->ResourceBarrier(1, &pb);
            }
        }

        mCmdList->Close();
        ID3D12CommandList* lists[] = { mCmdList.Get() };
        mQueue->ExecuteCommandLists(1, lists);

        if (mSwapChain) {
            UINT pFlags = mAllowTearing ? DXGI_PRESENT_ALLOW_TEARING : 0;
            mSwapChain->Present(0, pFlags);
        }

        uint64_t val = ++mNextFenceVal;
        mQueue->Signal(mFence.Get(), val);
        mFrameFenceVals[fi] = val;
        mFrameIndex = (mFrameIndex + 1) % GPU_FRAME_COUNT;
    }

    void cmdPushConstants(const void* data, uint32_t sizeBytes) override {
        uint32_t count = std::min(sizeBytes / 4u, 32u);
        if (count > 0) {
            mCmdList->SetComputeRoot32BitConstants(0, count, data, 0);
        }
    }

    void cmdDispatch(GpuPipeline pipe, const GpuBindings& b, uint32_t gx, uint32_t gy, uint32_t gz) override {
        if (gx == 0 || gy == 0 || gz == 0) return;
        prepareDispatch(pipe, b, {});
        mCmdList->Dispatch(gx, gy, gz);
    }

    void cmdDispatchIndirect(GpuPipeline pipe, const GpuBindings& b, GpuBuffer argBuf, uint64_t offsetBytes) override {
        if (!argBuf.valid() || argBuf.id >= mBuffers.size()) return;
        prepareDispatch(pipe, b, argBuf);
        mCmdList->ExecuteIndirect(mCmdSig.Get(), 1, mBuffers[argBuf.id].res.Get(), offsetBytes, nullptr, 0);
    }

    void cmdBarrierAll() override {
        D3D12_RESOURCE_BARRIER uav{};
        uav.Type = D3D12_RESOURCE_BARRIER_TYPE_UAV;
        uav.UAV.pResource = nullptr;
        mCmdList->ResourceBarrier(1, &uav);
    }

    void cmdCopyBuffer(GpuBuffer dst, uint64_t dstOff, GpuBuffer src, uint64_t srcOff, uint64_t sizeBytes) override {
        if (!dst.valid() || !src.valid() || sizeBytes == 0) return;
        auto& db = mBuffers[dst.id];
        auto& sb = mBuffers[src.id];
        D3D12_RESOURCE_BARRIER bars[2]{};
        UINT n = 0;
        if (db.usage == BufferUsage::Device && db.state != D3D12_RESOURCE_STATE_COPY_DEST) {
            bars[n].Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
            bars[n].Transition = { db.res.Get(), D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, db.state, D3D12_RESOURCE_STATE_COPY_DEST };
            db.state = D3D12_RESOURCE_STATE_COPY_DEST;
            n++;
        }
        if (sb.usage == BufferUsage::Device && sb.state != D3D12_RESOURCE_STATE_COPY_SOURCE) {
            bars[n].Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
            bars[n].Transition = { sb.res.Get(), D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, sb.state, D3D12_RESOURCE_STATE_COPY_SOURCE };
            sb.state = D3D12_RESOURCE_STATE_COPY_SOURCE;
            n++;
        }
        if (n > 0) mCmdList->ResourceBarrier(n, bars);
        mCmdList->CopyBufferRegion(db.res.Get(), dstOff, sb.res.Get(), srcOff, sizeBytes);
    }

    void cmdTimestamp(uint32_t queryIndex) override {
        if (queryIndex >= GPU_MAX_TIMESTAMPS) return;
        uint32_t fi = mFrameIndex;
        mCmdList->EndQuery(mQueryHeap.Get(), D3D12_QUERY_TYPE_TIMESTAMP, fi * GPU_MAX_TIMESTAMPS + queryIndex);
        mFrameMaxQuery[fi] = std::max(mFrameMaxQuery[fi], queryIndex + 1);
    }

    double getTimestampMs(uint32_t startQuery, uint32_t endQuery) const override {
        if (mCompletedFrames == 0 || mTimestampFreq == 0) return 0.0;
        if (startQuery >= GPU_MAX_TIMESTAMPS || endQuery >= GPU_MAX_TIMESTAMPS) return 0.0;
        uint64_t t0 = mLastTimestamps[startQuery];
        uint64_t t1 = mLastTimestamps[endQuery];
        if (t1 < t0) return 0.0;
        return 1000.0 * static_cast<double>(t1 - t0) / static_cast<double>(mTimestampFreq);
    }

    uint64_t completedFrames() const override { return mCompletedFrames; }

    bool readbackTextureRGBA8(GpuTexture tex, std::vector<uint8_t>& outRgba, uint32_t& outW, uint32_t& outH) override {
        if (!tex.valid() || tex.id >= mTextures.size()) return false;
        auto& t = mTextures[tex.id];
        if (!t.alive) return false;
        waitIdle();

        outW = t.w;
        outH = t.h;
        uint32_t rowBytes = t.w * 4;
        uint32_t rowPitch = (rowBytes + D3D12_TEXTURE_DATA_PITCH_ALIGNMENT - 1) & ~(D3D12_TEXTURE_DATA_PITCH_ALIGNMENT - 1);
        uint64_t totalBytes = static_cast<uint64_t>(rowPitch) * t.h;

        D3D12_HEAP_PROPERTIES hp{ D3D12_HEAP_TYPE_READBACK };
        D3D12_RESOURCE_DESC rd{};
        rd.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
        rd.Width = totalBytes;
        rd.Height = 1;
        rd.DepthOrArraySize = 1;
        rd.MipLevels = 1;
        rd.SampleDesc.Count = 1;
        rd.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;

        ComPtr<ID3D12Resource> rb;
        if (FAILED(mDevice->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &rd,
            D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&rb)))) return false;

        mCmdAlloc[0]->Reset();
        mCmdList->Reset(mCmdAlloc[0].Get(), nullptr);

        if (t.state != D3D12_RESOURCE_STATE_COPY_SOURCE) {
            D3D12_RESOURCE_BARRIER b{};
            b.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
            b.Transition = { t.res.Get(), D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, t.state, D3D12_RESOURCE_STATE_COPY_SOURCE };
            mCmdList->ResourceBarrier(1, &b);
            t.state = D3D12_RESOURCE_STATE_COPY_SOURCE;
        }

        D3D12_TEXTURE_COPY_LOCATION srcLoc{};
        srcLoc.pResource = t.res.Get();
        srcLoc.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
        srcLoc.SubresourceIndex = 0;

        D3D12_TEXTURE_COPY_LOCATION dstLoc{};
        dstLoc.pResource = rb.Get();
        dstLoc.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
        dstLoc.PlacedFootprint.Offset = 0;
        dstLoc.PlacedFootprint.Footprint.Format = toDxgiFormat(t.fmt);
        dstLoc.PlacedFootprint.Footprint.Width = t.w;
        dstLoc.PlacedFootprint.Footprint.Height = t.h;
        dstLoc.PlacedFootprint.Footprint.Depth = 1;
        dstLoc.PlacedFootprint.Footprint.RowPitch = rowPitch;

        mCmdList->CopyTextureRegion(&dstLoc, 0, 0, 0, &srcLoc, nullptr);
        mCmdList->Close();

        ID3D12CommandList* lists[] = { mCmdList.Get() };
        mQueue->ExecuteCommandLists(1, lists);
        waitIdle();

        uint8_t* ptr = nullptr;
        if (FAILED(rb->Map(0, nullptr, reinterpret_cast<void**>(&ptr)))) return false;
        outRgba.resize(static_cast<size_t>(rowBytes) * t.h);
        for (uint32_t y = 0; y < t.h; ++y) {
            std::memcpy(outRgba.data() + static_cast<size_t>(y) * rowBytes, ptr + static_cast<size_t>(y) * rowPitch, rowBytes);
        }
        rb->Unmap(0, nullptr);
        return true;
    }

private:
    uint32_t allocCpuDesc() {
        return mCpuDescCursor++;
    }

    D3D12_CPU_DESCRIPTOR_HANDLE cpuHandle(uint32_t idx) const {
        D3D12_CPU_DESCRIPTOR_HANDLE h = mCpuHeap->GetCPUDescriptorHandleForHeapStart();
        h.ptr += static_cast<SIZE_T>(idx) * mDescInc;
        return h;
    }

    bool createNullDescriptors() {
        // small zeroed dummy buffer for null CBV slot
        D3D12_HEAP_PROPERTIES hp{ D3D12_HEAP_TYPE_UPLOAD };
        D3D12_RESOURCE_DESC rd{};
        rd.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
        rd.Width = 256;
        rd.Height = 1;
        rd.DepthOrArraySize = 1;
        rd.MipLevels = 1;
        rd.SampleDesc.Count = 1;
        rd.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
        if (FAILED(mDevice->CreateCommittedResource(&hp, D3D12_HEAP_FLAG_NONE, &rd,
            D3D12_RESOURCE_STATE_GENERIC_READ, nullptr, IID_PPV_ARGS(&mNullCbvRes)))) return false;
        void* p = nullptr;
        D3D12_RANGE r{ 0, 0 };
        if (SUCCEEDED(mNullCbvRes->Map(0, &r, &p))) {
            std::memset(p, 0, 256);
            mNullCbvRes->Unmap(0, nullptr);
        }

        mNullCbvIdx = allocCpuDesc();
        D3D12_CONSTANT_BUFFER_VIEW_DESC cv{ mNullCbvRes->GetGPUVirtualAddress(), 256 };
        mDevice->CreateConstantBufferView(&cv, cpuHandle(mNullCbvIdx));

        mNullSrvBufIdx = allocCpuDesc();
        D3D12_SHADER_RESOURCE_VIEW_DESC sb{};
        sb.Format = DXGI_FORMAT_R32_TYPELESS;
        sb.ViewDimension = D3D12_SRV_DIMENSION_BUFFER;
        sb.Shader4ComponentMapping = D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING;
        sb.Buffer.NumElements = 1;
        sb.Buffer.Flags = D3D12_BUFFER_SRV_FLAG_RAW;
        mDevice->CreateShaderResourceView(nullptr, &sb, cpuHandle(mNullSrvBufIdx));

        mNullSrvTexIdx = allocCpuDesc();
        D3D12_SHADER_RESOURCE_VIEW_DESC st{};
        st.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        st.ViewDimension = D3D12_SRV_DIMENSION_TEXTURE2D;
        st.Shader4ComponentMapping = D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING;
        st.Texture2D.MipLevels = 1;
        mDevice->CreateShaderResourceView(nullptr, &st, cpuHandle(mNullSrvTexIdx));

        mNullUavBufIdx = allocCpuDesc();
        D3D12_UNORDERED_ACCESS_VIEW_DESC ub{};
        ub.Format = DXGI_FORMAT_R32_TYPELESS;
        ub.ViewDimension = D3D12_UAV_DIMENSION_BUFFER;
        ub.Buffer.NumElements = 1;
        ub.Buffer.Flags = D3D12_BUFFER_UAV_FLAG_RAW;
        mDevice->CreateUnorderedAccessView(nullptr, nullptr, &ub, cpuHandle(mNullUavBufIdx));

        mNullUavTexIdx = allocCpuDesc();
        D3D12_UNORDERED_ACCESS_VIEW_DESC ut{};
        ut.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        ut.ViewDimension = D3D12_UAV_DIMENSION_TEXTURE2D;
        mDevice->CreateUnorderedAccessView(nullptr, nullptr, &ut, cpuHandle(mNullUavTexIdx));
        return true;
    }

    bool createRootSigAndCmdSig() {
        D3D12_DESCRIPTOR_RANGE ranges[3]{};
        ranges[0].RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_CBV;
        ranges[0].NumDescriptors = 1;
        ranges[0].BaseShaderRegister = 1;
        ranges[0].OffsetInDescriptorsFromTableStart = 0;

        ranges[1].RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_SRV;
        ranges[1].NumDescriptors = GPU_SRV_BUF_SLOTS + GPU_SRV_TEX_SLOTS;
        ranges[1].BaseShaderRegister = 0;
        ranges[1].OffsetInDescriptorsFromTableStart = 1;

        ranges[2].RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_UAV;
        ranges[2].NumDescriptors = GPU_UAV_BUF_SLOTS + GPU_UAV_TEX_SLOTS;
        ranges[2].BaseShaderRegister = 0;
        ranges[2].OffsetInDescriptorsFromTableStart = 1 + GPU_SRV_BUF_SLOTS + GPU_SRV_TEX_SLOTS;

        D3D12_ROOT_PARAMETER params[2]{};
        params[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
        params[0].Constants.ShaderRegister = 0;
        params[0].Constants.RegisterSpace = 0;
        params[0].Constants.Num32BitValues = 32;
        params[0].ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;

        params[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
        params[1].DescriptorTable.NumDescriptorRanges = 3;
        params[1].DescriptorTable.pDescriptorRanges = ranges;
        params[1].ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;

        D3D12_STATIC_SAMPLER_DESC samp{};
        samp.Filter = D3D12_FILTER_MIN_MAG_MIP_LINEAR;
        samp.AddressU = D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
        samp.AddressV = D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
        samp.AddressW = D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
        samp.ComparisonFunc = D3D12_COMPARISON_FUNC_NEVER;
        samp.MaxLOD = D3D12_FLOAT32_MAX;
        samp.ShaderRegister = 0;
        samp.RegisterSpace = 0;
        samp.ShaderVisibility = D3D12_SHADER_VISIBILITY_ALL;

        D3D12_ROOT_SIGNATURE_DESC rsd{};
        rsd.NumParameters = 2;
        rsd.pParameters = params;
        rsd.NumStaticSamplers = 1;
        rsd.pStaticSamplers = &samp;

        ComPtr<ID3DBlob> sigBlob, errBlob;
        if (FAILED(D3D12SerializeRootSignature(&rsd, D3D_ROOT_SIGNATURE_VERSION_1, &sigBlob, &errBlob))) {
            return false;
        }
        if (FAILED(mDevice->CreateRootSignature(0, sigBlob->GetBufferPointer(), sigBlob->GetBufferSize(), IID_PPV_ARGS(&mRootSig)))) {
            return false;
        }

        D3D12_INDIRECT_ARGUMENT_DESC iad{};
        iad.Type = D3D12_INDIRECT_ARGUMENT_TYPE_DISPATCH;
        D3D12_COMMAND_SIGNATURE_DESC csd{};
        csd.ByteStride = sizeof(uint32_t) * 3;
        csd.NumArgumentDescs = 1;
        csd.pArgumentDescs = &iad;
        return SUCCEEDED(mDevice->CreateCommandSignature(&csd, nullptr, IID_PPV_ARGS(&mCmdSig)));
    }

    bool createSwapchain() {
        DXGI_SWAP_CHAIN_DESC1 sd{};
        sd.Width = mWidth;
        sd.Height = mHeight;
        sd.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        sd.SampleDesc.Count = 1;
        sd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        sd.BufferCount = DX12_SWAP_BUFFERS;
        sd.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
        sd.Flags = mAllowTearing ? DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING : 0;

        ComPtr<IDXGISwapChain1> sc1;
        if (FAILED(mFactory->CreateSwapChainForHwnd(mQueue.Get(), mHwnd, &sd, nullptr, nullptr, &sc1))) return false;
        mFactory->MakeWindowAssociation(mHwnd, DXGI_MWA_NO_ALT_ENTER);
        if (FAILED(sc1.As(&mSwapChain))) return false;

        for (uint32_t i = 0; i < DX12_SWAP_BUFFERS; ++i) {
            if (FAILED(mSwapChain->GetBuffer(i, IID_PPV_ARGS(&mBackBuffers[i])))) return false;
        }
        return true;
    }

    void prepareDispatch(GpuPipeline pipe, const GpuBindings& b, GpuBuffer indirectArgBuf) {
        if (!pipe.valid() || pipe.id >= mPipelines.size()) return;
        ID3D12PipelineState* pso = mPipelines[pipe.id].pso.Get();
        if (pso != mBoundPso) {
            mCmdList->SetPipelineState(pso);
            mBoundPso = pso;
        }

        // batch all required resource transitions
        D3D12_RESOURCE_BARRIER bars[32]{};
        UINT nBars = 0;

        auto addBufBar = [&](GpuBuffer gb, D3D12_RESOURCE_STATES target) {
            if (!gb.valid() || gb.id >= mBuffers.size()) return;
            auto& e = mBuffers[gb.id];
            if (!e.alive || e.usage != BufferUsage::Device) return;
            if (e.state != target) {
                bars[nBars].Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
                bars[nBars].Transition = { e.res.Get(), D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, e.state, target };
                e.state = target;
                nBars++;
            }
        };

        auto addTexBar = [&](GpuTexture gt, D3D12_RESOURCE_STATES target) {
            if (!gt.valid() || gt.id >= mTextures.size()) return;
            auto& e = mTextures[gt.id];
            if (!e.alive) return;
            if (e.state != target) {
                bars[nBars].Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
                bars[nBars].Transition = { e.res.Get(), D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, e.state, target };
                e.state = target;
                nBars++;
            }
        };

        for (uint32_t i = 0; i < GPU_SRV_BUF_SLOTS; ++i) addBufBar(b.srvBuf[i], D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE);
        for (uint32_t i = 0; i < GPU_UAV_BUF_SLOTS; ++i) addBufBar(b.uavBuf[i], D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
        for (uint32_t i = 0; i < GPU_SRV_TEX_SLOTS; ++i) addTexBar(b.srvTex[i], D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE);
        for (uint32_t i = 0; i < GPU_UAV_TEX_SLOTS; ++i) addTexBar(b.uavTex[i], D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
        if (indirectArgBuf.valid()) addBufBar(indirectArgBuf, D3D12_RESOURCE_STATE_INDIRECT_ARGUMENT);

        if (nBars > 0) mCmdList->ResourceBarrier(nBars, bars);

        // populate contiguous 29-slot table in shader-visible heap
        if (mFrameDescOffset + DX12_SLOTS_PER_DISPATCH > mFrameDescEnd) {
            mFrameDescOffset = mFrameIndex * DX12_FRAME_DESC_CAP;
        }
        uint32_t base = mFrameDescOffset;
        mFrameDescOffset += DX12_SLOTS_PER_DISPATCH;

        D3D12_CPU_DESCRIPTOR_HANDLE srcHandles[DX12_SLOTS_PER_DISPATCH]{};
        UINT srcSizes[DX12_SLOTS_PER_DISPATCH]{};
        for (uint32_t i = 0; i < DX12_SLOTS_PER_DISPATCH; ++i) srcSizes[i] = 1;

        uint32_t s = 0;
        srcHandles[s++] = (b.cbv.valid() && mBuffers[b.cbv.id].cbvIdx != UINT32_MAX)
            ? cpuHandle(mBuffers[b.cbv.id].cbvIdx) : cpuHandle(mNullCbvIdx);

        for (uint32_t i = 0; i < GPU_SRV_BUF_SLOTS; ++i) {
            uint32_t id = b.srvBuf[i].id;
            srcHandles[s++] = (id != 0 && id < mBuffers.size() && mBuffers[id].srvIdx != UINT32_MAX)
                ? cpuHandle(mBuffers[id].srvIdx) : cpuHandle(mNullSrvBufIdx);
        }
        for (uint32_t i = 0; i < GPU_SRV_TEX_SLOTS; ++i) {
            uint32_t id = b.srvTex[i].id;
            srcHandles[s++] = (id != 0 && id < mTextures.size() && mTextures[id].srvIdx != UINT32_MAX)
                ? cpuHandle(mTextures[id].srvIdx) : cpuHandle(mNullSrvTexIdx);
        }
        for (uint32_t i = 0; i < GPU_UAV_BUF_SLOTS; ++i) {
            uint32_t id = b.uavBuf[i].id;
            srcHandles[s++] = (id != 0 && id < mBuffers.size() && mBuffers[id].uavIdx != UINT32_MAX)
                ? cpuHandle(mBuffers[id].uavIdx) : cpuHandle(mNullUavBufIdx);
        }
        for (uint32_t i = 0; i < GPU_UAV_TEX_SLOTS; ++i) {
            uint32_t id = b.uavTex[i].id;
            srcHandles[s++] = (id != 0 && id < mTextures.size() && mTextures[id].uavIdx != UINT32_MAX)
                ? cpuHandle(mTextures[id].uavIdx) : cpuHandle(mNullUavTexIdx);
        }

        D3D12_CPU_DESCRIPTOR_HANDLE dstCpu = mGpuHeap->GetCPUDescriptorHandleForHeapStart();
        dstCpu.ptr += static_cast<SIZE_T>(base) * mDescInc;
        UINT dstSize = DX12_SLOTS_PER_DISPATCH;
        mDevice->CopyDescriptors(1, &dstCpu, &dstSize, DX12_SLOTS_PER_DISPATCH, srcHandles, srcSizes, D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);

        D3D12_GPU_DESCRIPTOR_HANDLE dstGpu = mGpuHeap->GetGPUDescriptorHandleForHeapStart();
        dstGpu.ptr += static_cast<UINT64>(base) * mDescInc;
        mCmdList->SetComputeRootDescriptorTable(1, dstGpu);
    }

    HWND                              mHwnd = nullptr;
    uint32_t                          mWidth = 1;
    uint32_t                          mHeight = 1;
    std::string                       mShaderRoot;
    std::string                       mAdapterName;
    bool                              mAllowTearing = false;

    ComPtr<IDXGIFactory6>             mFactory;
    ComPtr<ID3D12Device>              mDevice;
    ComPtr<ID3D12CommandQueue>        mQueue;
    ComPtr<IDXGISwapChain3>           mSwapChain;
    ComPtr<ID3D12Resource>            mBackBuffers[DX12_SWAP_BUFFERS];

    ComPtr<ID3D12RootSignature>       mRootSig;
    ComPtr<ID3D12CommandSignature>    mCmdSig;
    ComPtr<ID3D12DescriptorHeap>      mCpuHeap;
    ComPtr<ID3D12DescriptorHeap>      mGpuHeap;
    UINT                              mDescInc = 0;
    uint32_t                          mCpuDescCursor = 0;
    uint32_t                          mFrameDescOffset = 0;
    uint32_t                          mFrameDescEnd = 0;

    ComPtr<ID3D12Resource>            mNullCbvRes;
    uint32_t                          mNullCbvIdx = 0;
    uint32_t                          mNullSrvBufIdx = 0;
    uint32_t                          mNullSrvTexIdx = 0;
    uint32_t                          mNullUavBufIdx = 0;
    uint32_t                          mNullUavTexIdx = 0;

    ComPtr<ID3D12CommandAllocator>    mCmdAlloc[GPU_FRAME_COUNT];
    ComPtr<ID3D12GraphicsCommandList> mCmdList;
    ID3D12PipelineState*              mBoundPso = nullptr;

    ComPtr<ID3D12Fence>               mFence;
    HANDLE                            mFenceEvent = nullptr;
    uint64_t                          mNextFenceVal = 0;
    uint64_t                          mFrameFenceVals[GPU_FRAME_COUNT]{};
    uint32_t                          mFrameIndex = 0;

    ComPtr<ID3D12QueryHeap>           mQueryHeap;
    ComPtr<ID3D12Resource>            mTimestampReadback;
    uint64_t*                         mTimestampPtr = nullptr;
    uint64_t                          mTimestampFreq = 1;
    uint32_t                          mFrameMaxQuery[GPU_FRAME_COUNT]{};
    uint64_t                          mLastTimestamps[GPU_MAX_TIMESTAMPS]{};
    uint64_t                          mCompletedFrames = 0;

    std::vector<DxBufEntry>           mBuffers;
    std::vector<DxTexEntry>           mTextures;
    std::vector<DxPipeEntry>          mPipelines;
};

} // namespace

std::unique_ptr<GpuDevice> createDx12Device() {
    return std::make_unique<Dx12Device>();
}
