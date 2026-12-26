#include "internal.hpp"

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <exception>
#include <filesystem>
#include <fstream>
#include <new>
#include <unordered_map>
#include <vector>

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <unistd.h>
#endif

namespace lumina {

namespace {
constexpr uint64_t kMaxPipelineCacheBytes = 256ULL * 1024ULL * 1024ULL;
thread_local std::string g_last_error;
std::mutex g_vk_init_mutex;
bool g_vk_initialized = false;
int32_t g_active_engines = 0;
std::filesystem::path g_vk_pipeline_cache_dir;
std::atomic<uint64_t> g_cache_tmp_seq{0};

std::filesystem::path utf8_to_fs_path(const char* utf8) {
    if (!utf8 || utf8[0] == '\0') return {};
#if defined(_WIN32)
    const int needed = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, nullptr, 0);
    if (needed <= 1) return {};
    std::wstring wide(static_cast<size_t>(needed - 1), L'\0');
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, wide.data(), needed) <= 0) {
        return {};
    }
    return std::filesystem::path(wide);
#else
    return std::filesystem::path(utf8);
#endif
}

uint64_t current_process_id() noexcept {
#if defined(_WIN32)
    return static_cast<uint64_t>(GetCurrentProcessId());
#else
    return static_cast<uint64_t>(getpid());
#endif
}

#if LUMINA_HAS_NCNN && NCNN_VULKAN
struct PersistentPipelineCache {
    std::unique_ptr<ncnn::PipelineCache> cache;
    std::string filename;
    std::filesystem::path loaded_path;
    size_t last_saved_size = 0;
    bool disk_eligible = false;
};

std::unordered_map<int32_t, PersistentPipelineCache> g_vk_pipeline_caches;

std::string build_vk_cache_filename(const ncnn::GpuInfo& info) {
    char header[64];
    std::snprintf(
        header,
        sizeof(header),
        "lumina_vkcache_v1_%04x_%04x_%08x_",
        static_cast<unsigned>(info.vendor_id()),
        static_cast<unsigned>(info.device_id()),
        static_cast<unsigned>(info.driver_version())
    );
    std::string out(header);
    const uint8_t* uuid = info.pipeline_cache_uuid();
    static constexpr char kHex[] = "0123456789abcdef";
    for (int i = 0; i < 16; ++i) {
        const uint8_t b = uuid ? uuid[i] : 0;
        out.push_back(kHex[(b >> 4) & 0x0f]);
        out.push_back(kHex[b & 0x0f]);
    }
    out += ".bin";
    return out;
}

// Caller must hold g_vk_init_mutex.
void load_vk_cache_from_disk_locked(PersistentPipelineCache& entry) {
    if (!entry.disk_eligible || !entry.cache || g_vk_pipeline_cache_dir.empty() || entry.filename.empty()) {
        return;
    }
    const std::filesystem::path full_path = g_vk_pipeline_cache_dir / entry.filename;
    std::error_code ec;
    if (!std::filesystem::is_regular_file(full_path, ec) || ec) {
        return;
    }
    const uint64_t file_size = std::filesystem::file_size(full_path, ec);
    if (ec || file_size == 0 || file_size > kMaxPipelineCacheBytes) {
        return;
    }
    std::ifstream ifs(full_path, std::ios::binary);
    if (!ifs.is_open()) return;
    std::vector<unsigned char> data(static_cast<size_t>(file_size));
    ifs.read(reinterpret_cast<char*>(data.data()), static_cast<std::streamsize>(data.size()));
    if (!ifs || static_cast<size_t>(ifs.gcount()) != data.size()) {
        return;
    }
    if (entry.cache->load_cache(data) == 0) {
        entry.loaded_path = full_path;
        entry.last_saved_size = entry.cache->size();
    }
}

// Caller must hold g_vk_init_mutex and g_active_engines == 0.
void flush_vk_pipeline_caches_locked() {
    if (g_vk_pipeline_cache_dir.empty() || g_vk_pipeline_caches.empty()) {
        return;
    }
    std::error_code ec;
    std::filesystem::create_directories(g_vk_pipeline_cache_dir, ec);
    if (ec) return;

    for (auto& kv : g_vk_pipeline_caches) {
        auto& entry = kv.second;
        if (!entry.disk_eligible || !entry.cache || entry.filename.empty()) continue;

        const std::filesystem::path target_path = g_vk_pipeline_cache_dir / entry.filename;
        const size_t cur_size = entry.cache->size();
        const bool target_exists = std::filesystem::is_regular_file(target_path, ec) && !ec;
        if (cur_size > 0 && cur_size == entry.last_saved_size &&
            entry.loaded_path == target_path && target_exists) {
            continue;
        }

        std::vector<unsigned char> data;
        if (entry.cache->save_cache(data) != 0 || data.empty() || data.size() > kMaxPipelineCacheBytes) {
            continue;
        }
        if (cur_size == 0 && data.size() == entry.last_saved_size &&
            entry.loaded_path == target_path && target_exists) {
            continue;
        }

        const uint64_t seq = g_cache_tmp_seq.fetch_add(1, std::memory_order_relaxed);
        const std::filesystem::path tmp_path = g_vk_pipeline_cache_dir /
            (entry.filename + ".tmp." + std::to_string(current_process_id()) + "." + std::to_string(seq));
        {
            std::ofstream ofs(tmp_path, std::ios::binary | std::ios::trunc);
            if (!ofs.is_open()) continue;
            ofs.write(reinterpret_cast<const char*>(data.data()), static_cast<std::streamsize>(data.size()));
            ofs.flush();
            if (!ofs.good()) {
                ofs.close();
                std::filesystem::remove(tmp_path, ec);
                continue;
            }
        }

        bool moved = false;
#if defined(_WIN32)
        moved = MoveFileExW(
            tmp_path.c_str(),
            target_path.c_str(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH
        ) != 0;
#else
        std::filesystem::rename(tmp_path, target_path, ec);
        moved = !ec;
#endif
        if (moved) {
            entry.loaded_path = target_path;
            entry.last_saved_size = (cur_size > 0) ? cur_size : data.size();
        } else {
            std::filesystem::remove(tmp_path, ec);
        }
    }
}
#endif

// Caller must hold g_vk_init_mutex.
bool ensure_vk_instance_locked() {
#if LUMINA_HAS_NCNN && NCNN_VULKAN
    if (!g_vk_initialized) {
        if (ncnn::create_gpu_instance() == 0) {
            g_vk_initialized = true;
        }
    }
    return g_vk_initialized;
#else
    return false;
#endif
}
} // namespace

void set_last_error(const std::string& msg) {
    g_last_error = msg;
}

const char* get_last_error() {
    return g_last_error.c_str();
}

#if LUMINA_HAS_NCNN && NCNN_VULKAN
bool acquire_shared_vk_device(int32_t& out_gpu_index, ncnn::VulkanDevice*& out_vkdev) {
    std::lock_guard<std::mutex> lock(g_vk_init_mutex);
    if (!ensure_vk_instance_locked()) return false;
    const int gpu_count = ncnn::get_gpu_count();
    if (gpu_count <= 0) return false;
    const int32_t idx = ncnn::get_default_gpu_index();
    if (idx < 0 || idx >= gpu_count) return false;
    ncnn::VulkanDevice* dev = ncnn::get_gpu_device(idx);
    if (!dev) return false;
    ++g_active_engines;
    out_gpu_index = idx;
    out_vkdev = dev;
    return true;
}

void release_shared_vk_device() {
    std::lock_guard<std::mutex> lock(g_vk_init_mutex);
    if (g_active_engines > 0) {
        --g_active_engines;
    }
    if (g_active_engines == 0 && g_vk_initialized) {
        flush_vk_pipeline_caches_locked();
    }
}
#endif

static int32_t choose_tile_size(uint64_t vram_bytes) {
    constexpr uint64_t GB = 1024ULL * 1024ULL * 1024ULL;
#if defined(__ANDROID__)
    // Mobile unified memory: conservative tiles prevent Adreno/Mali Vulkan OOM kills.
    if (vram_bytes >= 6 * GB) return 192;
    if (vram_bytes >= 3 * GB) return 128;
    return 96;
#else
    if (vram_bytes >= 7 * GB) return 512;
    if (vram_bytes >= 4 * GB) return 256;
    if (vram_bytes >= 2 * GB) return 192;
    return 128;
#endif
}

#if LUMINA_HAS_NCNN && NCNN_VULKAN
static uint64_t query_vk_device_local_vram(const ncnn::GpuInfo& info) {
    const auto& mem = info.physicalDeviceMemoryProperties();
    uint64_t total = 0;
    for (uint32_t i = 0; i < mem.memoryHeapCount && i < VK_MAX_MEMORY_HEAPS; ++i) {
        if ((mem.memoryHeaps[i].flags & VK_MEMORY_HEAP_DEVICE_LOCAL_BIT) != 0) {
            total += static_cast<uint64_t>(mem.memoryHeaps[i].size);
        }
    }
    if (total > 0) return total;
    constexpr uint64_t GB = 1024ULL * 1024ULL * 1024ULL;
    if (info.type() == 0) return 8ULL * GB;
    if (info.type() == 1) return 2ULL * GB;
    return 4ULL * GB;
}
#endif

} // namespace lumina

// Reporting an exception must not allocate across the FFI boundary.
static void report_ffi_error(const char* message) noexcept {
    try {
        lumina::set_last_error(message);
    } catch (...) {
        // Even the error string can fail to allocate.
    }
}

extern "C" {

LUMINA_API const char* lumina_last_error(void) try {
    return lumina::get_last_error();
} catch (const std::bad_alloc&) {
    return "Cannot retrieve native error";
} catch (const std::exception&) {
    return "Cannot retrieve native error";
} catch (...) {
    return "Cannot retrieve native error";
}

LUMINA_API int32_t lumina_get_gpu_count(void) try {
#if LUMINA_HAS_NCNN && NCNN_VULKAN
    std::lock_guard<std::mutex> lock(lumina::g_vk_init_mutex);
    if (!lumina::ensure_vk_instance_locked()) return 0;
    return ncnn::get_gpu_count();
#else
    return 0;
#endif
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_get_gpu_count");
    return 0;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return 0;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_get_gpu_count");
    return 0;
}

LUMINA_API int32_t lumina_probe_gpu_detail(int32_t index, LuminaGpuDetail* out_detail) try {
    if (!out_detail) {
        lumina::set_last_error("out_detail is null");
        return -1;
    }
    std::memset(out_detail, 0, sizeof(LuminaGpuDetail));

#if LUMINA_HAS_NCNN && NCNN_VULKAN
    std::lock_guard<std::mutex> lock(lumina::g_vk_init_mutex);
    if (!lumina::ensure_vk_instance_locked()) {
        lumina::set_last_error("Vulkan initialization failed");
        return -3;
    }
    const int gpu_count = ncnn::get_gpu_count();
    if (index < 0 || index >= gpu_count) {
        lumina::set_last_error("gpu index out of range");
        return -2;
    }
    const int best_idx = ncnn::get_default_gpu_index();
    const ncnn::GpuInfo& info = ncnn::get_gpu_info(index);
    const uint64_t vram = lumina::query_vk_device_local_vram(info);

    out_detail->gpu_index = index;
    std::strncpy(out_detail->gpu_name, info.device_name(), sizeof(out_detail->gpu_name) - 1);
    out_detail->vram_bytes = vram;
    out_detail->device_type = info.type();
    out_detail->is_recommended = (index == best_idx) ? 1 : 0;
    out_detail->recommended_tile_size = lumina::choose_tile_size(vram);
    out_detail->support_fp16 = (info.support_fp16_storage() || info.support_fp16_arithmetic()) ? 1 : 0;
    out_detail->support_int8 = info.support_int8_storage() ? 1 : 0;
    out_detail->support_coop_matrix = info.support_cooperative_matrix() ? 1 : 0;
    out_detail->api_version = info.api_version();
    out_detail->rough_score = info.rough_score();
    return 0;
#else
    (void)index;
    lumina::set_last_error("ncnn Vulkan not enabled");
    return -3;
#endif
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_probe_gpu_detail");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_probe_gpu_detail");
    return -11;
}

LUMINA_API int32_t lumina_probe_gpu(LuminaGpuInfo* out_info) try {
    if (!out_info) {
        lumina::set_last_error("out_info is null");
        return -1;
    }
    std::memset(out_info, 0, sizeof(LuminaGpuInfo));

#if LUMINA_HAS_NCNN && NCNN_VULKAN
    std::lock_guard<std::mutex> lock(lumina::g_vk_init_mutex);
    if (lumina::ensure_vk_instance_locked()) {
        const int gpu_count = ncnn::get_gpu_count();
        const int best_idx = gpu_count > 0 ? ncnn::get_default_gpu_index() : -1;
        if (best_idx >= 0 && best_idx < gpu_count) {
            const ncnn::GpuInfo& info = ncnn::get_gpu_info(best_idx);
            const uint64_t vram = lumina::query_vk_device_local_vram(info);
            out_info->gpu_index = best_idx;
            std::strncpy(out_info->gpu_name, info.device_name(), sizeof(out_info->gpu_name) - 1);
            out_info->vulkan_available = 1;
            out_info->vram_bytes = vram;
            out_info->recommended_tile_size = lumina::choose_tile_size(vram);
            return 0;
        }
    }
#endif

    out_info->gpu_index = -1;
    std::strncpy(out_info->gpu_name, "CPU Fallback (ncnn SIMD)", sizeof(out_info->gpu_name) - 1);
    out_info->vram_bytes = 0;
    out_info->vulkan_available = 0;
    out_info->recommended_tile_size = 128;
    return 0;
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_probe_gpu");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_probe_gpu");
    return -11;
}

LUMINA_API LuminaEngine* lumina_engine_create(int32_t gpu_index, int32_t tile_size, int32_t use_fp16) try {
    // Lock BEFORE constructing impl so any exception unwinds ~EngineImpl() while still
    // holding g_vk_init_mutex (prevents concurrent lumina_release_gpu() teardown race).
    std::lock_guard<std::mutex> lock(lumina::g_vk_init_mutex);
    auto impl = std::make_unique<lumina::EngineImpl>();
    impl->gpu_index = gpu_index;
    impl->tile_size = std::clamp(tile_size > 0 ? tile_size : 256, 64, 512);
    impl->use_fp16 = (use_fp16 != 0);

#if LUMINA_HAS_NCNN && NCNN_VULKAN
    if (gpu_index >= 0 && lumina::ensure_vk_instance_locked()) {
        const int gpu_count = ncnn::get_gpu_count();
        if (gpu_index < gpu_count) {
            ncnn::VulkanDevice* dev = ncnn::get_gpu_device(gpu_index);
            if (dev) {
                ncnn::VkAllocator* blob_alloc = dev->acquire_blob_allocator();
                ncnn::VkAllocator* staging_alloc = dev->acquire_staging_allocator();
                if (blob_alloc && staging_alloc) {
                    impl->vkdev = dev;
                    impl->blob_vkallocator = blob_alloc;
                    impl->staging_vkallocator = staging_alloc;
                    impl->vulkan_ready = true;
                    if (dev->info.compute_queue_count() >= 2) {
                        impl->blob_vkallocator2 = dev->acquire_blob_allocator();
                        impl->staging_vkallocator2 = dev->acquire_staging_allocator();
                    }
                    auto& cache_slot = lumina::g_vk_pipeline_caches[gpu_index];
                    if (!cache_slot.cache) {
                        cache_slot.cache = std::make_unique<ncnn::PipelineCache>(impl->vkdev);
                        cache_slot.disk_eligible = !impl->vkdev->info.bug_corrupted_online_pipeline_cache();
                        cache_slot.filename = lumina::build_vk_cache_filename(impl->vkdev->info);
                        cache_slot.loaded_path.clear();
                        cache_slot.last_saved_size = 0;
                        lumina::load_vk_cache_from_disk_locked(cache_slot);
                    } else if (cache_slot.loaded_path.empty() && !lumina::g_vk_pipeline_cache_dir.empty()) {
                        lumina::load_vk_cache_from_disk_locked(cache_slot);
                    }
                    impl->pipeline_cache = cache_slot.cache.get();
                } else {
                    if (blob_alloc) dev->reclaim_blob_allocator(blob_alloc);
                    if (staging_alloc) dev->reclaim_staging_allocator(staging_alloc);
                }
            }
        }
    }
    if (!impl->vulkan_ready) {
        impl->use_fp16 = false; // Conservative FP32 on CPU fallback
    }
#endif
    ++lumina::g_active_engines;
    return reinterpret_cast<LuminaEngine*>(impl.release());
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_engine_create");
    return nullptr;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return nullptr;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_engine_create");
    return nullptr;
}

LUMINA_API void lumina_engine_destroy(LuminaEngine* engine) try {
    if (!engine) return;
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    // Destroy nets and reclaim allocators while g_active_engines > 0 so
    // lumina_release_gpu() cannot tear down Vulkan underneath this engine.
    delete impl;
    std::lock_guard<std::mutex> lock(lumina::g_vk_init_mutex);
    if (lumina::g_active_engines > 0) {
        --lumina::g_active_engines;
    }
#if LUMINA_HAS_NCNN && NCNN_VULKAN
    if (lumina::g_active_engines == 0 && lumina::g_vk_initialized) {
        lumina::flush_vk_pipeline_caches_locked();
    }
#endif
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_engine_destroy");
    return;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_engine_destroy");
    return;
}

LUMINA_API int32_t lumina_release_gpu(void) try {
#if LUMINA_HAS_NCNN && NCNN_VULKAN
    std::lock_guard<std::mutex> lock(lumina::g_vk_init_mutex);
    if (lumina::g_active_engines > 0) {
        return 1;
    }
    if (lumina::g_vk_initialized) {
        lumina::release_postprocess_vk_resources_locked();
        lumina::flush_vk_pipeline_caches_locked();
        lumina::g_vk_pipeline_caches.clear();
        ncnn::destroy_gpu_instance();
        lumina::g_vk_initialized = false;
    }
    return 0;
#else
    return 0;
#endif
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_release_gpu");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_release_gpu");
    return -11;
}

LUMINA_API int32_t lumina_set_pipeline_cache_dir(const char* utf8_dir) try {
    std::lock_guard<std::mutex> lock(lumina::g_vk_init_mutex);
    if (!utf8_dir || utf8_dir[0] == '\0') {
        lumina::g_vk_pipeline_cache_dir.clear();
        return 0;
    }
    const std::filesystem::path dir = lumina::utf8_to_fs_path(utf8_dir);
    if (dir.empty()) {
        lumina::set_last_error("Invalid UTF-8 path in lumina_set_pipeline_cache_dir");
        return -1;
    }
    lumina::g_vk_pipeline_cache_dir = dir;
#if LUMINA_HAS_NCNN && NCNN_VULKAN
    if (lumina::g_active_engines == 0 && lumina::g_vk_initialized) {
        for (auto& kv : lumina::g_vk_pipeline_caches) {
            if (kv.second.loaded_path.empty()) {
                lumina::load_vk_cache_from_disk_locked(kv.second);
            }
        }
    }
#endif
    return 0;
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_set_pipeline_cache_dir");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_set_pipeline_cache_dir");
    return -11;
}

LUMINA_API int64_t lumina_get_fp16_fallback_count(LuminaEngine* engine) try {
    if (!engine) return -1;
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    return impl->fp16_nan_fallbacks.load(std::memory_order_relaxed);
} catch (...) {
    return -1;
}

} // extern "C"
