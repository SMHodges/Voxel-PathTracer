// native Vulkan 1.3 compute RHI backend using minimal dynamic loader

#include "gpu.h"
#include "vk_min.h"
#include <algorithm>
#include <cstdio>
#include <cstring>

namespace {

static constexpr uint32_t VK_MAX_SETS_PER_FRAME = 256;

VkFormat toVkFormat(TexFormat fmt) {
    switch (fmt) {
    case TexFormat::RGBA8_UNORM: return VK_FORMAT_R8G8B8A8_UNORM;
    case TexFormat::RGBA16F:     return VK_FORMAT_R16G16B16A16_SFLOAT;
    case TexFormat::RG16F:       return VK_FORMAT_R16G16_SFLOAT;
    case TexFormat::R32_UINT:    return VK_FORMAT_R32_UINT;
    case TexFormat::R32F:        return VK_FORMAT_R32_SFLOAT;
    case TexFormat::RGBA32F:     return VK_FORMAT_R32G32B32A32_SFLOAT;
    }
    return VK_FORMAT_R8G8B8A8_UNORM;
}

struct VkBufEntry {
    VkBuffer       buf = VK_NULL_HANDLE;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    uint64_t       size = 0;
    BufferUsage    usage = BufferUsage::Device;
    void*          mapped = nullptr;
    bool           alive = false;
};

struct VkTexEntry {
    VkImage        img = VK_NULL_HANDLE;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    VkImageView    view = VK_NULL_HANDLE;
    uint32_t       w = 0;
    uint32_t       h = 0;
    TexFormat      fmt = TexFormat::RGBA8_UNORM;
    VkImageLayout  layout = VK_IMAGE_LAYOUT_UNDEFINED;
    bool           alive = false;
};

struct VkPipeEntry {
    VkPipeline pipe = VK_NULL_HANDLE;
    bool       alive = false;
};

class VulkanDevice final : public GpuDevice {
public:
    ~VulkanDevice() override { shutdown(); }

    bool init(HWND hwnd, uint32_t width, uint32_t height, const std::string& shaderRoot) override {
        mHwnd = hwnd;
        mWidth = std::max(width, 1u);
        mHeight = std::max(height, 1u);
        mShaderRoot = shaderRoot;

        if (!mVk.loadGlobal()) {
            std::fprintf(stderr, "vk: failed to load vulkan-1.dll\n");
            return false;
        }

        VkApplicationInfo appInfo{};
        appInfo.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
        appInfo.pApplicationName = "VoxelPathTracer";
        appInfo.applicationVersion = 1;
        appInfo.pEngineName = "VoxelPT";
        appInfo.engineVersion = 1;
        appInfo.apiVersion = VK_API_VERSION_1_3;

        const char* instExts[] = { "VK_KHR_surface", "VK_KHR_win32_surface" };
        VkInstanceCreateInfo ici{};
        ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
        ici.pApplicationInfo = &appInfo;
        if (mHwnd) {
            ici.enabledExtensionCount = 2;
            ici.ppEnabledExtensionNames = instExts;
        }
        if (mVk.vkCreateInstance(&ici, nullptr, &mInstance) != VK_SUCCESS) {
            std::fprintf(stderr, "vk: vkCreateInstance failed\n");
            return false;
        }
        if (!mVk.loadInstance(mInstance)) return false;

        if (mHwnd) {
            VkWin32SurfaceCreateInfoKHR sci{};
            sci.sType = VK_STRUCTURE_TYPE_WIN32_SURFACE_CREATE_INFO_KHR;
            sci.hinstance = GetModuleHandleW(nullptr);
            sci.hwnd = mHwnd;
            if (mVk.vkCreateWin32SurfaceKHR(mInstance, &sci, nullptr, &mSurface) != VK_SUCCESS) {
                std::fprintf(stderr, "vk: vkCreateWin32SurfaceKHR failed\n");
                return false;
            }
        }

        if (!pickPhysicalDevice()) {
            std::fprintf(stderr, "vk: no suitable Vulkan 1.3 GPU found\n");
            return false;
        }

        float prio = 1.0f;
        VkDeviceQueueCreateInfo qci{};
        qci.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
        qci.queueFamilyIndex = mQueueFamily;
        qci.queueCount = 1;
        qci.pQueuePriorities = &prio;

        const char* devExts[] = { "VK_KHR_swapchain" };
        VkPhysicalDeviceFeatures feats{};
        VkDeviceCreateInfo dci{};
        dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
        dci.queueCreateInfoCount = 1;
        dci.pQueueCreateInfos = &qci;
        dci.pEnabledFeatures = &feats;
        if (mHwnd) {
            dci.enabledExtensionCount = 1;
            dci.ppEnabledExtensionNames = devExts;
        }
        if (mVk.vkCreateDevice(mPhysDev, &dci, nullptr, &mDevice) != VK_SUCCESS) {
            std::fprintf(stderr, "vk: vkCreateDevice failed\n");
            return false;
        }
        if (!mVk.loadDevice(mDevice)) return false;

        mVk.vkGetDeviceQueue(mDevice, mQueueFamily, 0, &mQueue);

        if (!createDescriptorAndPipelineLayout()) return false;
        if (!createFrameResources()) return false;
        if (!createDummyResources()) return false;
        if (mHwnd && !createSwapchain()) return false;

        // reserve id 0 as invalid
        mBuffers.emplace_back();
        mTextures.emplace_back();
        mPipelines.emplace_back();
        return true;
    }

    void shutdown() override {
        if (!mDevice) {
            if (mSurface) mVk.vkDestroySurfaceKHR(mInstance, mSurface, nullptr);
            if (mInstance) mVk.vkDestroyInstance(mInstance, nullptr);
            mVk.unload();
            return;
        }
        waitIdle();

        destroySwapchain();

        for (auto& b : mBuffers) {
            if (b.alive) {
                if (b.mapped) mVk.vkUnmapMemory(mDevice, b.mem);
                mVk.vkDestroyBuffer(mDevice, b.buf, nullptr);
                mVk.vkFreeMemory(mDevice, b.mem, nullptr);
            }
        }
        mBuffers.clear();

        for (auto& t : mTextures) {
            if (t.alive) {
                mVk.vkDestroyImageView(mDevice, t.view, nullptr);
                mVk.vkDestroyImage(mDevice, t.img, nullptr);
                mVk.vkFreeMemory(mDevice, t.mem, nullptr);
            }
        }
        mTextures.clear();

        for (auto& p : mPipelines) {
            if (p.alive) mVk.vkDestroyPipeline(mDevice, p.pipe, nullptr);
        }
        mPipelines.clear();

        destroyDummyResources();

        for (uint32_t i = 0; i < GPU_FRAME_COUNT; ++i) {
            if (mQueryPool[i]) mVk.vkDestroyQueryPool(mDevice, mQueryPool[i], nullptr);
            if (mDescPool[i]) mVk.vkDestroyDescriptorPool(mDevice, mDescPool[i], nullptr);
            if (mFence[i]) mVk.vkDestroyFence(mDevice, mFence[i], nullptr);
            if (mImgAvailSem[i]) mVk.vkDestroySemaphore(mDevice, mImgAvailSem[i], nullptr);
            if (mCmdPool[i]) mVk.vkDestroyCommandPool(mDevice, mCmdPool[i], nullptr);
        }

        if (mPipeLayout) mVk.vkDestroyPipelineLayout(mDevice, mPipeLayout, nullptr);
        if (mSetLayout) mVk.vkDestroyDescriptorSetLayout(mDevice, mSetLayout, nullptr);
        if (mLinearSampler) mVk.vkDestroySampler(mDevice, mLinearSampler, nullptr);

        mVk.vkDestroyDevice(mDevice, nullptr);
        mDevice = nullptr;
        if (mSurface) {
            mVk.vkDestroySurfaceKHR(mInstance, mSurface, nullptr);
            mSurface = VK_NULL_HANDLE;
        }
        if (mInstance) {
            mVk.vkDestroyInstance(mInstance, nullptr);
            mInstance = nullptr;
        }
        mVk.unload();
    }

    bool resize(uint32_t width, uint32_t height) override {
        if (width == 0 || height == 0) return true;
        mWidth = width;
        mHeight = height;
        if (!mSurface) return true;
        waitIdle();
        destroySwapchain();
        return createSwapchain();
    }

    void waitIdle() override {
        if (mDevice) mVk.vkDeviceWaitIdle(mDevice);
    }

    BackendType backendType() const override { return BackendType::Vulkan; }
    const char* backendName() const override { return "VULKAN"; }
    const char* adapterName() const override { return mAdapterName.c_str(); }
    uint32_t    width() const override { return mWidth; }
    uint32_t    height() const override { return mHeight; }

    GpuBuffer createBuffer(uint64_t sizeBytes, uint32_t /*stride*/, BufferUsage usage) override {
        uint64_t allocSize = std::max<uint64_t>(sizeBytes, 16);
        VkBufferCreateInfo bci{};
        bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bci.size = allocSize;
        bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;

        VkMemoryPropertyFlags memFlags = 0;
        if (usage == BufferUsage::Device) {
            bci.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT
                | VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
            memFlags = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        } else if (usage == BufferUsage::Uniform) {
            bci.usage = VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT;
            memFlags = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        } else if (usage == BufferUsage::Upload) {
            bci.usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
            memFlags = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        } else {
            bci.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
            memFlags = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT | VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
        }

        VkBufEntry e{};
        e.size = allocSize;
        e.usage = usage;
        if (mVk.vkCreateBuffer(mDevice, &bci, nullptr, &e.buf) != VK_SUCCESS) return {};

        VkMemoryRequirements mr{};
        mVk.vkGetBufferMemoryRequirements(mDevice, e.buf, &mr);
        uint32_t mt = findMemoryType(mr.memoryTypeBits, memFlags);
        if (mt == UINT32_MAX && (memFlags & VK_MEMORY_PROPERTY_HOST_CACHED_BIT)) {
            mt = findMemoryType(mr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
        }
        if (mt == UINT32_MAX) {
            mVk.vkDestroyBuffer(mDevice, e.buf, nullptr);
            return {};
        }

        VkMemoryAllocateInfo mai{};
        mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        mai.allocationSize = mr.size;
        mai.memoryTypeIndex = mt;
        if (mVk.vkAllocateMemory(mDevice, &mai, nullptr, &e.mem) != VK_SUCCESS) {
            mVk.vkDestroyBuffer(mDevice, e.buf, nullptr);
            return {};
        }
        mVk.vkBindBufferMemory(mDevice, e.buf, e.mem, 0);

        if (usage != BufferUsage::Device) {
            mVk.vkMapMemory(mDevice, e.mem, 0, VK_WHOLE_SIZE, 0, &e.mapped);
        }

        e.alive = true;
        uint32_t id = static_cast<uint32_t>(mBuffers.size());
        mBuffers.push_back(e);
        return { id };
    }

    void destroyBuffer(GpuBuffer buf) override {
        if (!buf.valid() || buf.id >= mBuffers.size()) return;
        auto& b = mBuffers[buf.id];
        if (!b.alive) return;
        if (b.mapped) mVk.vkUnmapMemory(mDevice, b.mem);
        mVk.vkDestroyBuffer(mDevice, b.buf, nullptr);
        mVk.vkFreeMemory(mDevice, b.mem, nullptr);
        b = {};
    }

    void* mappedPtr(GpuBuffer buf) override {
        if (!buf.valid() || buf.id >= mBuffers.size()) return nullptr;
        return mBuffers[buf.id].mapped;
    }

    GpuTexture createTexture(uint32_t w, uint32_t h, TexFormat fmt) override {
        VkFormat vf = toVkFormat(fmt);
        VkImageCreateInfo ici{};
        ici.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
        ici.imageType = VK_IMAGE_TYPE_2D;
        ici.format = vf;
        ici.extent = { std::max(w, 1u), std::max(h, 1u), 1u };
        ici.mipLevels = 1;
        ici.arrayLayers = 1;
        ici.samples = VK_SAMPLE_COUNT_1_BIT;
        ici.tiling = VK_IMAGE_TILING_OPTIMAL;
        ici.usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT
            | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
        ici.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;

        VkTexEntry e{};
        e.w = w;
        e.h = h;
        e.fmt = fmt;
        e.layout = VK_IMAGE_LAYOUT_UNDEFINED;
        if (mVk.vkCreateImage(mDevice, &ici, nullptr, &e.img) != VK_SUCCESS) return {};

        VkMemoryRequirements mr{};
        mVk.vkGetImageMemoryRequirements(mDevice, e.img, &mr);
        uint32_t mt = findMemoryType(mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        if (mt == UINT32_MAX) {
            mVk.vkDestroyImage(mDevice, e.img, nullptr);
            return {};
        }

        VkMemoryAllocateInfo mai{};
        mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        mai.allocationSize = mr.size;
        mai.memoryTypeIndex = mt;
        if (mVk.vkAllocateMemory(mDevice, &mai, nullptr, &e.mem) != VK_SUCCESS) {
            mVk.vkDestroyImage(mDevice, e.img, nullptr);
            return {};
        }
        mVk.vkBindImageMemory(mDevice, e.img, e.mem, 0);

        VkImageViewCreateInfo ivci{};
        ivci.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        ivci.image = e.img;
        ivci.viewType = VK_IMAGE_VIEW_TYPE_2D;
        ivci.format = vf;
        ivci.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
        if (mVk.vkCreateImageView(mDevice, &ivci, nullptr, &e.view) != VK_SUCCESS) {
            mVk.vkDestroyImage(mDevice, e.img, nullptr);
            mVk.vkFreeMemory(mDevice, e.mem, nullptr);
            return {};
        }

        e.alive = true;
        uint32_t id = static_cast<uint32_t>(mTextures.size());
        mTextures.push_back(e);
        return { id };
    }

    void destroyTexture(GpuTexture tex) override {
        if (!tex.valid() || tex.id >= mTextures.size()) return;
        auto& t = mTextures[tex.id];
        if (!t.alive) return;
        mVk.vkDestroyImageView(mDevice, t.view, nullptr);
        mVk.vkDestroyImage(mDevice, t.img, nullptr);
        mVk.vkFreeMemory(mDevice, t.mem, nullptr);
        t = {};
    }

    GpuPipeline createPipeline(const char* shaderName) override {
        std::string path = mShaderRoot + "/spv/" + shaderName + ".spv";
        std::vector<uint8_t> bytes;
        if (!gpuReadBinaryFile(path, bytes) || (bytes.size() % 4) != 0) {
            std::fprintf(stderr, "vk: failed to read %s\n", path.c_str());
            return {};
        }

        VkShaderModuleCreateInfo smci{};
        smci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        smci.codeSize = bytes.size();
        smci.pCode = reinterpret_cast<const uint32_t*>(bytes.data());

        VkShaderModule mod = VK_NULL_HANDLE;
        if (mVk.vkCreateShaderModule(mDevice, &smci, nullptr, &mod) != VK_SUCCESS) {
            std::fprintf(stderr, "vk: vkCreateShaderModule failed for %s\n", shaderName);
            return {};
        }

        VkComputePipelineCreateInfo cpci{};
        cpci.sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
        cpci.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        cpci.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
        cpci.stage.module = mod;
        cpci.stage.pName = "main";
        cpci.layout = mPipeLayout;

        VkPipeEntry e{};
        VkResult r = mVk.vkCreateComputePipelines(mDevice, VK_NULL_HANDLE, 1, &cpci, nullptr, &e.pipe);
        mVk.vkDestroyShaderModule(mDevice, mod, nullptr);
        if (r != VK_SUCCESS) {
            std::fprintf(stderr, "vk: vkCreateComputePipelines failed for %s\n", shaderName);
            return {};
        }
        e.alive = true;
        uint32_t id = static_cast<uint32_t>(mPipelines.size());
        mPipelines.push_back(e);
        return { id };
    }

    void destroyPipeline(GpuPipeline pipe) override {
        if (!pipe.valid() || pipe.id >= mPipelines.size()) return;
        if (mPipelines[pipe.id].alive) {
            mVk.vkDestroyPipeline(mDevice, mPipelines[pipe.id].pipe, nullptr);
            mPipelines[pipe.id] = {};
        }
    }

    uint32_t beginFrame() override {
        uint32_t fi = mFrameIndex;
        mVk.vkWaitForFences(mDevice, 1, &mFence[fi], VK_TRUE, ~0ULL);
        mVk.vkResetFences(mDevice, 1, &mFence[fi]);

        // resolve timestamps from this slot's previous completed frame
        if (mFrameMaxQuery[fi] > 0) {
            uint64_t tmp[GPU_MAX_TIMESTAMPS]{};
            VkResult qr = mVk.vkGetQueryPoolResults(mDevice, mQueryPool[fi], 0, mFrameMaxQuery[fi],
                sizeof(tmp), tmp, sizeof(uint64_t), VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT);
            if (qr == VK_SUCCESS) {
                std::memcpy(mLastTimestamps, tmp, sizeof(uint64_t) * mFrameMaxQuery[fi]);
                mCompletedFrames++;
            }
        }

        mFrameMaxQuery[fi] = 0;
        mVk.vkResetDescriptorPool(mDevice, mDescPool[fi], 0);
        mVk.vkResetCommandPool(mDevice, mCmdPool[fi], 0);

        VkCommandBufferBeginInfo bi{};
        bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        mVk.vkBeginCommandBuffer(mCmdBuf[fi], &bi);
        mVk.vkCmdResetQueryPool(mCmdBuf[fi], mQueryPool[fi], 0, GPU_MAX_TIMESTAMPS);
        mBoundPipe = VK_NULL_HANDLE;
        return fi;
    }

    void endFrame(GpuTexture presentTex) override {
        uint32_t fi = mFrameIndex;
        VkCommandBuffer cmd = mCmdBuf[fi];

        bool doPresent = false;
        uint32_t imgIdx = 0;
        if (mSwapchain != VK_NULL_HANDLE && presentTex.valid() && presentTex.id < mTextures.size()) {
            VkResult ar = mVk.vkAcquireNextImageKHR(mDevice, mSwapchain, ~0ULL, mImgAvailSem[fi], VK_NULL_HANDLE, &imgIdx);
            if (ar == VK_SUCCESS || ar == VK_SUBOPTIMAL_KHR) {
                doPresent = true;
                auto& src = mTextures[presentTex.id];
                VkImage dstImg = mSwapImages[imgIdx];

                VkImageMemoryBarrier bars[2]{};
                bars[0].sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
                bars[0].srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_SHADER_READ_BIT;
                bars[0].dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
                bars[0].oldLayout = src.layout;
                bars[0].newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
                bars[0].srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
                bars[0].dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
                bars[0].image = src.img;
                bars[0].subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
                src.layout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;

                bars[1].sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
                bars[1].srcAccessMask = 0;
                bars[1].dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
                bars[1].oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
                bars[1].newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
                bars[1].srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
                bars[1].dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
                bars[1].image = dstImg;
                bars[1].subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };

                mVk.vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                    VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, nullptr, 0, nullptr, 2, bars);

                if (mSwapFormat == VK_FORMAT_R8G8B8A8_UNORM && src.w == mSwapExtent.width && src.h == mSwapExtent.height) {
                    VkImageCopy cp{};
                    cp.srcSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 };
                    cp.dstSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 };
                    cp.extent = { src.w, src.h, 1 };
                    mVk.vkCmdCopyImage(cmd, src.img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                        dstImg, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &cp);
                } else {
                    // blit handles BGRA8 swizzle or transient resize mismatch cleanly
                    VkImageBlit bl{};
                    bl.srcSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 };
                    bl.srcOffsets[1] = { static_cast<int32_t>(src.w), static_cast<int32_t>(src.h), 1 };
                    bl.dstSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 };
                    bl.dstOffsets[1] = { static_cast<int32_t>(mSwapExtent.width), static_cast<int32_t>(mSwapExtent.height), 1 };
                    mVk.vkCmdBlitImage(cmd, src.img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                        dstImg, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bl, VK_FILTER_NEAREST);
                }

                VkImageMemoryBarrier pb{};
                pb.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
                pb.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
                pb.dstAccessMask = 0;
                pb.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
                pb.newLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
                pb.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
                pb.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
                pb.image = dstImg;
                pb.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
                mVk.vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT,
                    0, 0, nullptr, 0, nullptr, 1, &pb);
            }
        }

        mVk.vkEndCommandBuffer(cmd);

        VkSubmitInfo si{};
        si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        si.commandBufferCount = 1;
        si.pCommandBuffers = &cmd;
        VkPipelineStageFlags waitStage = VK_PIPELINE_STAGE_TRANSFER_BIT;
        VkSemaphore signalSem = VK_NULL_HANDLE;
        if (doPresent) {
            si.waitSemaphoreCount = 1;
            si.pWaitSemaphores = &mImgAvailSem[fi];
            si.pWaitDstStageMask = &waitStage;
            // per-swapchain-image semaphore avoids semaphore reuse while present is in flight
            signalSem = mRenderDoneSems[imgIdx];
            si.signalSemaphoreCount = 1;
            si.pSignalSemaphores = &signalSem;
        }
        mVk.vkQueueSubmit(mQueue, 1, &si, mFence[fi]);

        if (doPresent) {
            VkPresentInfoKHR pi{};
            pi.sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR;
            pi.waitSemaphoreCount = 1;
            pi.pWaitSemaphores = &signalSem;
            pi.swapchainCount = 1;
            pi.pSwapchains = &mSwapchain;
            pi.pImageIndices = &imgIdx;
            VkResult pr = mVk.vkQueuePresentKHR(mQueue, &pi);
            if (pr == VK_ERROR_OUT_OF_DATE_KHR) {
                resize(mWidth, mHeight);
            }
        }

        mFrameIndex = (mFrameIndex + 1) % GPU_FRAME_COUNT;
    }

    void cmdPushConstants(const void* data, uint32_t sizeBytes) override {
        uint32_t sz = std::min(sizeBytes, 128u);
        if (sz > 0) {
            mVk.vkCmdPushConstants(mCmdBuf[mFrameIndex], mPipeLayout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sz, data);
        }
    }

    void cmdDispatch(GpuPipeline pipe, const GpuBindings& b, uint32_t gx, uint32_t gy, uint32_t gz) override {
        if (gx == 0 || gy == 0 || gz == 0) return;
        prepareDispatch(pipe, b);
        mVk.vkCmdDispatch(mCmdBuf[mFrameIndex], gx, gy, gz);
    }

    void cmdDispatchIndirect(GpuPipeline pipe, const GpuBindings& b, GpuBuffer argBuf, uint64_t offsetBytes) override {
        if (!argBuf.valid() || argBuf.id >= mBuffers.size()) return;
        prepareDispatch(pipe, b);
        mVk.vkCmdDispatchIndirect(mCmdBuf[mFrameIndex], mBuffers[argBuf.id].buf, offsetBytes);
    }

    void cmdBarrierAll() override {
        VkMemoryBarrier mb{};
        mb.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER;
        mb.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_WRITE_BIT;
        mb.dstAccessMask = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT
            | VK_ACCESS_INDIRECT_COMMAND_READ_BIT | VK_ACCESS_TRANSFER_READ_BIT | VK_ACCESS_TRANSFER_WRITE_BIT;
        mVk.vkCmdPipelineBarrier(mCmdBuf[mFrameIndex],
            VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT,
            VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT,
            0, 1, &mb, 0, nullptr, 0, nullptr);
    }

    void cmdCopyBuffer(GpuBuffer dst, uint64_t dstOff, GpuBuffer src, uint64_t srcOff, uint64_t sizeBytes) override {
        if (!dst.valid() || !src.valid() || sizeBytes == 0) return;
        VkBufferCopy cp{ srcOff, dstOff, sizeBytes };
        mVk.vkCmdCopyBuffer(mCmdBuf[mFrameIndex], mBuffers[src.id].buf, mBuffers[dst.id].buf, 1, &cp);
    }

    void cmdTimestamp(uint32_t queryIndex) override {
        if (queryIndex >= GPU_MAX_TIMESTAMPS) return;
        uint32_t fi = mFrameIndex;
        mVk.vkCmdWriteTimestamp(mCmdBuf[fi], VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, mQueryPool[fi], queryIndex);
        mFrameMaxQuery[fi] = std::max(mFrameMaxQuery[fi], queryIndex + 1);
    }

    double getTimestampMs(uint32_t startQuery, uint32_t endQuery) const override {
        if (mCompletedFrames == 0 || mTimestampPeriodNs <= 0.0f) return 0.0;
        if (startQuery >= GPU_MAX_TIMESTAMPS || endQuery >= GPU_MAX_TIMESTAMPS) return 0.0;
        uint64_t t0 = mLastTimestamps[startQuery];
        uint64_t t1 = mLastTimestamps[endQuery];
        if (t1 < t0) return 0.0;
        return static_cast<double>(t1 - t0) * static_cast<double>(mTimestampPeriodNs) * 1e-6;
    }

    uint64_t completedFrames() const override { return mCompletedFrames; }

    bool readbackTextureRGBA8(GpuTexture tex, std::vector<uint8_t>& outRgba, uint32_t& outW, uint32_t& outH) override {
        if (!tex.valid() || tex.id >= mTextures.size()) return false;
        auto& t = mTextures[tex.id];
        if (!t.alive) return false;
        waitIdle();

        outW = t.w;
        outH = t.h;
        uint64_t totalBytes = static_cast<uint64_t>(t.w) * t.h * 4;
        GpuBuffer rb = createBuffer(totalBytes, 0, BufferUsage::Readback);
        if (!rb.valid()) return false;

        mVk.vkResetCommandPool(mDevice, mCmdPool[0], 0);
        VkCommandBufferBeginInfo bi{};
        bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        mVk.vkBeginCommandBuffer(mCmdBuf[0], &bi);

        VkImageMemoryBarrier bar{};
        bar.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
        bar.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_READ_BIT;
        bar.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
        bar.oldLayout = t.layout;
        bar.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
        bar.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
        bar.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
        bar.image = t.img;
        bar.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
        mVk.vkCmdPipelineBarrier(mCmdBuf[0], VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
            0, 0, nullptr, 0, nullptr, 1, &bar);
        t.layout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;

        VkBufferImageCopy bic{};
        bic.imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 };
        bic.imageExtent = { t.w, t.h, 1 };
        mVk.vkCmdCopyImageToBuffer(mCmdBuf[0], t.img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, mBuffers[rb.id].buf, 1, &bic);
        mVk.vkEndCommandBuffer(mCmdBuf[0]);

        VkSubmitInfo si{};
        si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        si.commandBufferCount = 1;
        si.pCommandBuffers = &mCmdBuf[0];
        mVk.vkQueueSubmit(mQueue, 1, &si, VK_NULL_HANDLE);
        waitIdle();

        outRgba.resize(static_cast<size_t>(totalBytes));
        std::memcpy(outRgba.data(), mappedPtr(rb), static_cast<size_t>(totalBytes));
        destroyBuffer(rb);
        return true;
    }

private:
    bool pickPhysicalDevice() {
        uint32_t count = 0;
        mVk.vkEnumeratePhysicalDevices(mInstance, &count, nullptr);
        if (count == 0) return false;
        std::vector<VkPhysicalDevice> devs(count);
        mVk.vkEnumeratePhysicalDevices(mInstance, &count, devs.data());

        int64_t bestScore = -1;
        for (VkPhysicalDevice pd : devs) {
            VkPhysicalDeviceProperties props{};
            mVk.vkGetPhysicalDeviceProperties(pd, &props);
            if (props.apiVersion < VK_API_VERSION_1_3) continue;

            uint32_t qCount = 0;
            mVk.vkGetPhysicalDeviceQueueFamilyProperties(pd, &qCount, nullptr);
            std::vector<VkQueueFamilyProperties> qProps(qCount);
            mVk.vkGetPhysicalDeviceQueueFamilyProperties(pd, &qCount, qProps.data());

            uint32_t foundQ = UINT32_MAX;
            for (uint32_t qi = 0; qi < qCount; ++qi) {
                VkQueueFlags need = VK_QUEUE_COMPUTE_BIT | VK_QUEUE_GRAPHICS_BIT;
                if ((qProps[qi].queueFlags & need) != need) continue;
                if (mSurface != VK_NULL_HANDLE) {
                    VkBool32 sup = VK_FALSE;
                    mVk.vkGetPhysicalDeviceSurfaceSupportKHR(pd, qi, mSurface, &sup);
                    if (!sup) continue;
                }
                foundQ = qi;
                break;
            }
            if (foundQ == UINT32_MAX) continue;

            VkPhysicalDeviceMemoryProperties mp{};
            mVk.vkGetPhysicalDeviceMemoryProperties(pd, &mp);
            uint64_t localBytes = 0;
            for (uint32_t hi = 0; hi < mp.memoryHeapCount; ++hi) {
                if (mp.memoryHeaps[hi].flags & VK_MEMORY_HEAP_DEVICE_LOCAL_BIT) {
                    localBytes += mp.memoryHeaps[hi].size;
                }
            }

            int64_t score = static_cast<int64_t>(localBytes >> 26);
            if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU) score += 100000;
            else if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU) score += 1000;

            if (score > bestScore) {
                bestScore = score;
                mPhysDev = pd;
                mQueueFamily = foundQ;
                mMemProps = mp;
                mTimestampPeriodNs = props.limits.timestampPeriod;
                mAdapterName = props.deviceName;
            }
        }
        return mPhysDev != nullptr;
    }

    uint32_t findMemoryType(uint32_t typeBits, VkMemoryPropertyFlags req) const {
        for (uint32_t i = 0; i < mMemProps.memoryTypeCount; ++i) {
            if ((typeBits & (1u << i)) && ((mMemProps.memoryTypes[i].propertyFlags & req) == req)) {
                return i;
            }
        }
        return UINT32_MAX;
    }

    bool createDescriptorAndPipelineLayout() {
        VkSamplerCreateInfo sci{};
        sci.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
        sci.magFilter = VK_FILTER_LINEAR;
        sci.minFilter = VK_FILTER_LINEAR;
        sci.mipmapMode = VK_SAMPLER_MIPMAP_MODE_LINEAR;
        sci.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        sci.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        sci.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        sci.compareOp = VK_COMPARE_OP_NEVER;
        sci.borderColor = VK_BORDER_COLOR_FLOAT_TRANSPARENT_BLACK;
        if (mVk.vkCreateSampler(mDevice, &sci, nullptr, &mLinearSampler) != VK_SUCCESS) return false;

        VkDescriptorSetLayoutBinding bindings[31]{};
        uint32_t b = 0;
        bindings[b] = { b, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr }; b++;
        for (uint32_t i = 0; i < GPU_SRV_BUF_SLOTS; ++i) {
            bindings[b] = { b, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr }; b++;
        }
        for (uint32_t i = 0; i < GPU_SRV_TEX_SLOTS; ++i) {
            bindings[b] = { b, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr }; b++;
        }
        for (uint32_t i = 0; i < GPU_UAV_BUF_SLOTS; ++i) {
            bindings[b] = { b, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr }; b++;
        }
        for (uint32_t i = 0; i < GPU_UAV_TEX_SLOTS; ++i) {
            bindings[b] = { b, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr }; b++;
        }
        bindings[b] = { b, VK_DESCRIPTOR_TYPE_SAMPLER, 1, VK_SHADER_STAGE_COMPUTE_BIT, &mLinearSampler }; b++;

        VkDescriptorSetLayoutCreateInfo dslci{};
        dslci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
        dslci.bindingCount = b;
        dslci.pBindings = bindings;
        if (mVk.vkCreateDescriptorSetLayout(mDevice, &dslci, nullptr, &mSetLayout) != VK_SUCCESS) return false;

        VkPushConstantRange pcr{ VK_SHADER_STAGE_COMPUTE_BIT, 0, 128 };
        VkPipelineLayoutCreateInfo plci{};
        plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
        plci.setLayoutCount = 1;
        plci.pSetLayouts = &mSetLayout;
        plci.pushConstantRangeCount = 1;
        plci.pPushConstantRanges = &pcr;
        return mVk.vkCreatePipelineLayout(mDevice, &plci, nullptr, &mPipeLayout) == VK_SUCCESS;
    }

    bool createFrameResources() {
        VkDescriptorPoolSize poolSizes[] = {
            { VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, VK_MAX_SETS_PER_FRAME },
            { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, VK_MAX_SETS_PER_FRAME * (GPU_SRV_BUF_SLOTS + GPU_UAV_BUF_SLOTS) },
            { VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,  VK_MAX_SETS_PER_FRAME * GPU_SRV_TEX_SLOTS },
            { VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,  VK_MAX_SETS_PER_FRAME * GPU_UAV_TEX_SLOTS },
            { VK_DESCRIPTOR_TYPE_SAMPLER,        VK_MAX_SETS_PER_FRAME }
        };

        for (uint32_t i = 0; i < GPU_FRAME_COUNT; ++i) {
            VkCommandPoolCreateInfo cpci{};
            cpci.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
            cpci.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
            cpci.queueFamilyIndex = mQueueFamily;
            if (mVk.vkCreateCommandPool(mDevice, &cpci, nullptr, &mCmdPool[i]) != VK_SUCCESS) return false;

            VkCommandBufferAllocateInfo cbai{};
            cbai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
            cbai.commandPool = mCmdPool[i];
            cbai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
            cbai.commandBufferCount = 1;
            if (mVk.vkAllocateCommandBuffers(mDevice, &cbai, &mCmdBuf[i]) != VK_SUCCESS) return false;

            VkFenceCreateInfo fci{ VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, nullptr, VK_FENCE_CREATE_SIGNALED_BIT };
            if (mVk.vkCreateFence(mDevice, &fci, nullptr, &mFence[i]) != VK_SUCCESS) return false;

            VkSemaphoreCreateInfo sci{ VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, nullptr, 0 };
            if (mVk.vkCreateSemaphore(mDevice, &sci, nullptr, &mImgAvailSem[i]) != VK_SUCCESS) return false;

            VkDescriptorPoolCreateInfo dpci{};
            dpci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
            dpci.maxSets = VK_MAX_SETS_PER_FRAME;
            dpci.poolSizeCount = 5;
            dpci.pPoolSizes = poolSizes;
            if (mVk.vkCreateDescriptorPool(mDevice, &dpci, nullptr, &mDescPool[i]) != VK_SUCCESS) return false;

            VkQueryPoolCreateInfo qpci{};
            qpci.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO;
            qpci.queryType = VK_QUERY_TYPE_TIMESTAMP;
            qpci.queryCount = GPU_MAX_TIMESTAMPS;
            if (mVk.vkCreateQueryPool(mDevice, &qpci, nullptr, &mQueryPool[i]) != VK_SUCCESS) return false;
        }
        return true;
    }

    bool createDummyResources() {
        // small dummy buffer for unused uniform or storage slots
        VkBufferCreateInfo bci{};
        bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bci.size = 256;
        bci.usage = VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT | VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
        bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        if (mVk.vkCreateBuffer(mDevice, &bci, nullptr, &mDummyBuf) != VK_SUCCESS) return false;
        VkMemoryRequirements mr{};
        mVk.vkGetBufferMemoryRequirements(mDevice, mDummyBuf, &mr);
        uint32_t mt = findMemoryType(mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        VkMemoryAllocateInfo mai{ VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, nullptr, mr.size, mt };
        if (mVk.vkAllocateMemory(mDevice, &mai, nullptr, &mDummyBufMem) != VK_SUCCESS) return false;
        mVk.vkBindBufferMemory(mDevice, mDummyBuf, mDummyBufMem, 0);

        auto makeDummyImg = [&](VkImage& img, VkDeviceMemory& mem, VkImageView& view) -> bool {
            VkImageCreateInfo ici{};
            ici.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
            ici.imageType = VK_IMAGE_TYPE_2D;
            ici.format = VK_FORMAT_R8G8B8A8_UNORM;
            ici.extent = { 1, 1, 1 };
            ici.mipLevels = 1;
            ici.arrayLayers = 1;
            ici.samples = VK_SAMPLE_COUNT_1_BIT;
            ici.tiling = VK_IMAGE_TILING_OPTIMAL;
            ici.usage = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_STORAGE_BIT;
            ici.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
            if (mVk.vkCreateImage(mDevice, &ici, nullptr, &img) != VK_SUCCESS) return false;
            VkMemoryRequirements imr{};
            mVk.vkGetImageMemoryRequirements(mDevice, img, &imr);
            uint32_t imt = findMemoryType(imr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
            VkMemoryAllocateInfo imai{ VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, nullptr, imr.size, imt };
            if (mVk.vkAllocateMemory(mDevice, &imai, nullptr, &mem) != VK_SUCCESS) return false;
            mVk.vkBindImageMemory(mDevice, img, mem, 0);
            VkImageViewCreateInfo iv{};
            iv.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
            iv.image = img;
            iv.viewType = VK_IMAGE_VIEW_TYPE_2D;
            iv.format = VK_FORMAT_R8G8B8A8_UNORM;
            iv.subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
            return mVk.vkCreateImageView(mDevice, &iv, nullptr, &view) == VK_SUCCESS;
        };

        if (!makeDummyImg(mDummySrvImg, mDummySrvMem, mDummySrvView)) return false;
        if (!makeDummyImg(mDummyUavImg, mDummyUavMem, mDummyUavView)) return false;

        // transition dummy images once into their permanent layouts
        VkCommandBufferBeginInfo bi{ VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, nullptr, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, nullptr };
        mVk.vkBeginCommandBuffer(mCmdBuf[0], &bi);
        VkImageMemoryBarrier bars[2]{};
        bars[0].sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
        bars[0].oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        bars[0].newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        bars[0].srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
        bars[0].dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
        bars[0].image = mDummySrvImg;
        bars[0].subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };

        bars[1].sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
        bars[1].oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        bars[1].newLayout = VK_IMAGE_LAYOUT_GENERAL;
        bars[1].srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
        bars[1].dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
        bars[1].image = mDummyUavImg;
        bars[1].subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };

        mVk.vkCmdPipelineBarrier(mCmdBuf[0], VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            0, 0, nullptr, 0, nullptr, 2, bars);
        mVk.vkEndCommandBuffer(mCmdBuf[0]);

        VkSubmitInfo si{};
        si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        si.commandBufferCount = 1;
        si.pCommandBuffers = &mCmdBuf[0];
        mVk.vkQueueSubmit(mQueue, 1, &si, VK_NULL_HANDLE);
        waitIdle();
        return true;
    }

    void destroyDummyResources() {
        if (mDummyUavView) mVk.vkDestroyImageView(mDevice, mDummyUavView, nullptr);
        if (mDummyUavImg) mVk.vkDestroyImage(mDevice, mDummyUavImg, nullptr);
        if (mDummyUavMem) mVk.vkFreeMemory(mDevice, mDummyUavMem, nullptr);
        if (mDummySrvView) mVk.vkDestroyImageView(mDevice, mDummySrvView, nullptr);
        if (mDummySrvImg) mVk.vkDestroyImage(mDevice, mDummySrvImg, nullptr);
        if (mDummySrvMem) mVk.vkFreeMemory(mDevice, mDummySrvMem, nullptr);
        if (mDummyBuf) mVk.vkDestroyBuffer(mDevice, mDummyBuf, nullptr);
        if (mDummyBufMem) mVk.vkFreeMemory(mDevice, mDummyBufMem, nullptr);
    }

    bool createSwapchain() {
        VkSurfaceCapabilitiesKHR caps{};
        if (mVk.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(mPhysDev, mSurface, &caps) != VK_SUCCESS) return false;

        uint32_t fmtCount = 0;
        mVk.vkGetPhysicalDeviceSurfaceFormatsKHR(mPhysDev, mSurface, &fmtCount, nullptr);
        std::vector<VkSurfaceFormatKHR> fmts(fmtCount);
        mVk.vkGetPhysicalDeviceSurfaceFormatsKHR(mPhysDev, mSurface, &fmtCount, fmts.data());

        VkSurfaceFormatKHR chosen = fmts[0];
        for (auto& f : fmts) {
            if (f.format == VK_FORMAT_R8G8B8A8_UNORM && f.colorSpace == VK_COLOR_SPACE_SRGB_NONLINEAR_KHR) {
                chosen = f;
                break;
            }
            if (f.format == VK_FORMAT_B8G8R8A8_UNORM && f.colorSpace == VK_COLOR_SPACE_SRGB_NONLINEAR_KHR) {
                chosen = f;
            }
        }
        mSwapFormat = chosen.format;

        uint32_t pmCount = 0;
        mVk.vkGetPhysicalDeviceSurfacePresentModesKHR(mPhysDev, mSurface, &pmCount, nullptr);
        std::vector<VkPresentModeKHR> pms(pmCount);
        mVk.vkGetPhysicalDeviceSurfacePresentModesKHR(mPhysDev, mSurface, &pmCount, pms.data());

        VkPresentModeKHR chosenPm = VK_PRESENT_MODE_FIFO_KHR;
        for (auto pm : pms) {
            if (pm == VK_PRESENT_MODE_IMMEDIATE_KHR) { chosenPm = pm; break; }
            if (pm == VK_PRESENT_MODE_MAILBOX_KHR) chosenPm = pm;
        }

        mSwapExtent = caps.currentExtent;
        if (mSwapExtent.width == 0xFFFFFFFFu) {
            mSwapExtent.width = std::clamp(mWidth, caps.minImageExtent.width, caps.maxImageExtent.width);
            mSwapExtent.height = std::clamp(mHeight, caps.minImageExtent.height, caps.maxImageExtent.height);
        }
        if (mSwapExtent.width == 0 || mSwapExtent.height == 0) return true;

        uint32_t imgCount = std::max(caps.minImageCount + 1, 3u);
        if (caps.maxImageCount > 0 && imgCount > caps.maxImageCount) imgCount = caps.maxImageCount;

        VkSwapchainCreateInfoKHR sci{};
        sci.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR;
        sci.surface = mSurface;
        sci.minImageCount = imgCount;
        sci.imageFormat = chosen.format;
        sci.imageColorSpace = chosen.colorSpace;
        sci.imageExtent = mSwapExtent;
        sci.imageArrayLayers = 1;
        sci.imageUsage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
        sci.imageSharingMode = VK_SHARING_MODE_EXCLUSIVE;
        sci.preTransform = caps.currentTransform;
        sci.compositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
        sci.presentMode = chosenPm;
        sci.clipped = VK_TRUE;

        if (mVk.vkCreateSwapchainKHR(mDevice, &sci, nullptr, &mSwapchain) != VK_SUCCESS) return false;

        uint32_t actualCount = 0;
        mVk.vkGetSwapchainImagesKHR(mDevice, mSwapchain, &actualCount, nullptr);
        mSwapImages.resize(actualCount);
        mVk.vkGetSwapchainImagesKHR(mDevice, mSwapchain, &actualCount, mSwapImages.data());

        mRenderDoneSems.resize(actualCount, VK_NULL_HANDLE);
        VkSemaphoreCreateInfo smci{ VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, nullptr, 0 };
        for (uint32_t i = 0; i < actualCount; ++i) {
            if (mVk.vkCreateSemaphore(mDevice, &smci, nullptr, &mRenderDoneSems[i]) != VK_SUCCESS) return false;
        }
        return true;
    }

    void destroySwapchain() {
        for (VkSemaphore s : mRenderDoneSems) {
            if (s) mVk.vkDestroySemaphore(mDevice, s, nullptr);
        }
        mRenderDoneSems.clear();
        mSwapImages.clear();
        if (mSwapchain) {
            mVk.vkDestroySwapchainKHR(mDevice, mSwapchain, nullptr);
            mSwapchain = VK_NULL_HANDLE;
        }
    }

    void prepareDispatch(GpuPipeline pipe, const GpuBindings& b) {
        if (!pipe.valid() || pipe.id >= mPipelines.size()) return;
        uint32_t fi = mFrameIndex;
        VkCommandBuffer cmd = mCmdBuf[fi];

        // transition bound textures into expected compute layouts
        VkImageMemoryBarrier bars[16]{};
        uint32_t nBars = 0;

        auto addTexBar = [&](GpuTexture gt, VkImageLayout target, VkAccessFlags dstAccess) {
            if (!gt.valid() || gt.id >= mTextures.size()) return;
            auto& e = mTextures[gt.id];
            if (!e.alive || e.layout == target) return;
            bars[nBars].sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
            bars[nBars].srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_READ_BIT | VK_ACCESS_TRANSFER_WRITE_BIT;
            bars[nBars].dstAccessMask = dstAccess;
            bars[nBars].oldLayout = e.layout;
            bars[nBars].newLayout = target;
            bars[nBars].srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
            bars[nBars].dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
            bars[nBars].image = e.img;
            bars[nBars].subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
            e.layout = target;
            nBars++;
        };

        for (uint32_t i = 0; i < GPU_SRV_TEX_SLOTS; ++i) {
            addTexBar(b.srvTex[i], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, VK_ACCESS_SHADER_READ_BIT);
        }
        for (uint32_t i = 0; i < GPU_UAV_TEX_SLOTS; ++i) {
            addTexBar(b.uavTex[i], VK_IMAGE_LAYOUT_GENERAL, VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);
        }
        if (nBars > 0) {
            mVk.vkCmdPipelineBarrier(cmd,
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT | VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, 0, 0, nullptr, 0, nullptr, nBars, bars);
        }

        // allocate and write transient descriptor set for this dispatch
        VkDescriptorSet set = VK_NULL_HANDLE;
        VkDescriptorSetAllocateInfo dsai{};
        dsai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
        dsai.descriptorPool = mDescPool[fi];
        dsai.descriptorSetCount = 1;
        dsai.pSetLayouts = &mSetLayout;
        mVk.vkAllocateDescriptorSets(mDevice, &dsai, &set);

        VkDescriptorBufferInfo bufInfos[15]{};
        VkDescriptorImageInfo  imgInfos[15]{};
        VkWriteDescriptorSet   writes[30]{};
        uint32_t w = 0;
        uint32_t bi = 0;
        uint32_t ii = 0;

        auto pushBuf = [&](uint32_t binding, VkDescriptorType dtype, GpuBuffer gb) {
            VkBuffer vkb = (gb.valid() && gb.id < mBuffers.size() && mBuffers[gb.id].alive) ? mBuffers[gb.id].buf : mDummyBuf;
            bufInfos[bi] = { vkb, 0, VK_WHOLE_SIZE };
            writes[w] = { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, set, binding, 0, 1, dtype, nullptr, &bufInfos[bi], nullptr };
            bi++;
            w++;
        };

        auto pushImg = [&](uint32_t binding, VkDescriptorType dtype, GpuTexture gt, VkImageLayout lay, VkImageView dummy) {
            VkImageView iv = (gt.valid() && gt.id < mTextures.size() && mTextures[gt.id].alive) ? mTextures[gt.id].view : dummy;
            imgInfos[ii] = { VK_NULL_HANDLE, iv, lay };
            writes[w] = { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, set, binding, 0, 1, dtype, &imgInfos[ii], nullptr, nullptr };
            ii++;
            w++;
        };

        pushBuf(0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, b.cbv);
        for (uint32_t i = 0; i < GPU_SRV_BUF_SLOTS; ++i) pushBuf(1 + i, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, b.srvBuf[i]);
        for (uint32_t i = 0; i < GPU_SRV_TEX_SLOTS; ++i) pushImg(7 + i, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, b.srvTex[i], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, mDummySrvView);
        for (uint32_t i = 0; i < GPU_UAV_BUF_SLOTS; ++i) pushBuf(16 + i, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, b.uavBuf[i]);
        for (uint32_t i = 0; i < GPU_UAV_TEX_SLOTS; ++i) pushImg(24 + i, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, b.uavTex[i], VK_IMAGE_LAYOUT_GENERAL, mDummyUavView);

        mVk.vkUpdateDescriptorSets(mDevice, w, writes, 0, nullptr);

        VkPipeline vp = mPipelines[pipe.id].pipe;
        if (vp != mBoundPipe) {
            mVk.vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, vp);
            mBoundPipe = vp;
        }
        mVk.vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, mPipeLayout, 0, 1, &set, 0, nullptr);
    }

    VkLoader                         mVk{};
    HWND                             mHwnd = nullptr;
    uint32_t                         mWidth = 1;
    uint32_t                         mHeight = 1;
    std::string                      mShaderRoot;
    std::string                      mAdapterName;

    VkInstance                       mInstance = nullptr;
    VkSurfaceKHR                     mSurface = VK_NULL_HANDLE;
    VkPhysicalDevice                 mPhysDev = nullptr;
    VkPhysicalDeviceMemoryProperties mMemProps{};
    uint32_t                         mQueueFamily = 0;
    float                            mTimestampPeriodNs = 1.0f;

    VkDevice                         mDevice = nullptr;
    VkQueue                          mQueue = nullptr;

    VkSampler                        mLinearSampler = VK_NULL_HANDLE;
    VkDescriptorSetLayout            mSetLayout = VK_NULL_HANDLE;
    VkPipelineLayout                 mPipeLayout = VK_NULL_HANDLE;

    VkBuffer                         mDummyBuf = VK_NULL_HANDLE;
    VkDeviceMemory                   mDummyBufMem = VK_NULL_HANDLE;
    VkImage                          mDummySrvImg = VK_NULL_HANDLE;
    VkDeviceMemory                   mDummySrvMem = VK_NULL_HANDLE;
    VkImageView                      mDummySrvView = VK_NULL_HANDLE;
    VkImage                          mDummyUavImg = VK_NULL_HANDLE;
    VkDeviceMemory                   mDummyUavMem = VK_NULL_HANDLE;
    VkImageView                      mDummyUavView = VK_NULL_HANDLE;

    VkSwapchainKHR                   mSwapchain = VK_NULL_HANDLE;
    VkFormat                         mSwapFormat = VK_FORMAT_R8G8B8A8_UNORM;
    VkExtent2D                       mSwapExtent{};
    std::vector<VkImage>             mSwapImages;
    std::vector<VkSemaphore>         mRenderDoneSems;

    VkCommandPool                    mCmdPool[GPU_FRAME_COUNT]{};
    VkCommandBuffer                  mCmdBuf[GPU_FRAME_COUNT]{};
    VkFence                          mFence[GPU_FRAME_COUNT]{};
    VkSemaphore                      mImgAvailSem[GPU_FRAME_COUNT]{};
    VkDescriptorPool                 mDescPool[GPU_FRAME_COUNT]{};
    VkQueryPool                      mQueryPool[GPU_FRAME_COUNT]{};
    uint32_t                         mFrameMaxQuery[GPU_FRAME_COUNT]{};
    uint64_t                         mLastTimestamps[GPU_MAX_TIMESTAMPS]{};
    uint64_t                         mCompletedFrames = 0;
    uint32_t                         mFrameIndex = 0;
    VkPipeline                       mBoundPipe = VK_NULL_HANDLE;

    std::vector<VkBufEntry>          mBuffers;
    std::vector<VkTexEntry>          mTextures;
    std::vector<VkPipeEntry>         mPipelines;
};

} // namespace

std::unique_ptr<GpuDevice> createVulkanDevice() {
    return std::make_unique<VulkanDevice>();
}
