#pragma once

#include "lumina_ncnn.h"

#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#if LUMINA_HAS_NCNN
#include <net.h>
#include <gpu.h>
#if NCNN_VULKAN
#include <pipeline.h>
#include <pipelinecache.h>
#endif
#endif

namespace lumina {

void set_last_error(const std::string& msg);
const char* get_last_error();

struct EngineImpl {
    int32_t gpu_index = 0;
    int32_t tile_size = 256;
    bool use_fp16 = true;
    bool vulkan_ready = false;

    int32_t upscaler_native_scale = 0;
    int32_t upscaler_prepad = 0;
    int32_t upscaler_align = 1;
    bool upscaler_residual_nearest = false;
    bool upscaler_loaded = false;
    bool upscaler_forced_fp32 = false;
    int32_t upscaler_tta_mode = 0;
    int32_t upscaler_blend_mode = 0; // 0=none, 1=in-memory weight blend, 2=dual-net output blend
    float upscaler_blend_alpha = 0.0f;
    std::string upscaler_param_path;
    std::string upscaler_bin_path;
    std::vector<uint8_t> upscaler_blended_bin;

    int32_t upscaler_blend_scale = 0;
    int32_t upscaler_blend_prepad = 0;
    int32_t upscaler_blend_align = 1;
    bool upscaler_blend_residual_nearest = false;
    bool upscaler_blend_forced_fp32 = false;
    std::string upscaler_blend_param_path;
    std::string upscaler_blend_bin_path;

    bool demoire_loaded = false;
    bool demoire_forced_fp32 = false;
    std::string demoire_param_path;
    std::string demoire_bin_path;

    std::atomic<int64_t> fp16_nan_fallbacks{0};

    // Optional dynamic ONNX Runtime GPU upscaler session (managed by ort_upscaler.cpp)
    void* ort_state = nullptr;
    void (*ort_state_destroy)(void*) = nullptr;

    bool rife_loaded = false;
    bool face_restorer_loaded = false;
    bool face_restorer_using_vulkan = false;
    float face_fidelity_w = 0.65f;
    float face_loaded_fidelity_w = 0.70f;
    int32_t face_tta_mode = 0;
    float face_grain_match = 0.35f;
    std::string face_enc_param_path;
    std::string face_enc_bin_path;
    std::string face_gen_param_path;
    std::string face_gen_bin_path;
    std::string face_gen_param_template;
    int face_enc_out_idx[6] = {-1, -1, -1, -1, -1, -1};
    int face_gen_in_idx[6] = {-1, -1, -1, -1, -1, -1};
    bool rife_uhd_mode = false;
    bool rife_ensemble = false;
    int32_t rife_align = 32;
    bool rife_uhd_graph_ready = false;
    int rife_uhd_flow0_blob = -1;
    int rife_uhd_flow1_blob = -1;
    int rife_uhd_mask_blob = -1;
    bool rife_uhd_swap_inputs = false;

    // Cross-frame RIFE input cache (eliminates redundant RGB->Mat + pad across pairs & timesteps)
    uint64_t rife_cached_frame_id = 0;
    int32_t rife_cached_w = 0;
    int32_t rife_cached_h = 0;
    bool rife_cached_uhd = false;

    // Cross-frame GPU-resident full-resolution RGBX image cache for Vulkan UHD/Guided Warp+Blend
    uint64_t rife_uhd_vk_frame_id = 0;
    int32_t rife_uhd_vk_w = 0;
    int32_t rife_uhd_vk_h = 0;

    // Cross-frame GPU-resident RIFE input tensor cache (avoids re-uploading in0/in1 per timestep)
    uint64_t rife_vk_in_frame_id = 0;
    int32_t rife_vk_in_pad_w = 0;
    int32_t rife_vk_in_pad_h = 0;

    // Reusable per-engine upscaler scratch buffers (eliminates per-frame 24-96MB malloc/zero jitter)
    std::vector<uint8_t> up_pre_buf;
    struct TextureSample { float luma, correction; };
    std::vector<TextureSample> texture_field;
    int texture_width = 0;
    std::vector<uint8_t> up_stage_buf;
    std::vector<uint8_t> up_rgb_in_buf;
    std::vector<uint8_t> up_demoire_buf;
    std::vector<uint8_t> up_native_out_buf;
    std::vector<uint8_t> up_resized_buf;

#if LUMINA_HAS_NCNN
    std::unique_ptr<ncnn::Net> upscaler_net;
    std::unique_ptr<ncnn::Net> upscaler_fp32_net;
    std::unique_ptr<ncnn::Net> upscaler_blend_net;
    std::unique_ptr<ncnn::Net> upscaler_blend_fp32_net;
    std::unique_ptr<ncnn::Net> demoire_net;
    std::unique_ptr<ncnn::Net> demoire_fp32_net;
    std::unique_ptr<ncnn::Net> rife_net;
    std::unique_ptr<ncnn::Net> face_det_net;
    std::unique_ptr<ncnn::Net> face_enc_net;
    std::unique_ptr<ncnn::Net> face_gen_net;
    ncnn::Mat rife_cached_mat;
    ncnn::Mat rife_t_mat;
    ncnn::Mat rife_t_mat_rev;
    ncnn::Mat rife_t_mat2;
    ncnn::Mat rife_t_mat2_rev;
#if NCNN_VULKAN
    ncnn::VulkanDevice* vkdev = nullptr;
    ncnn::VkAllocator* blob_vkallocator = nullptr;
    ncnn::VkAllocator* staging_vkallocator = nullptr;
    ncnn::VkAllocator* blob_vkallocator2 = nullptr;
    ncnn::VkAllocator* staging_vkallocator2 = nullptr;
    ncnn::PipelineCache* pipeline_cache = nullptr;
    ncnn::Pipeline* rife_uhd_warp_fp16 = nullptr;
    ncnn::Pipeline* rife_uhd_warp_fp32 = nullptr;
    ncnn::Pipeline* rife_ens_avg_fp16 = nullptr;
    ncnn::Pipeline* rife_ens_avg_fp32 = nullptr;
    ncnn::Pipeline* rife_temp_stab_fp16 = nullptr;
    ncnn::Pipeline* rife_temp_stab_fp32 = nullptr;
    ncnn::VkMat vk_texture_field;
    int32_t vk_texture_w = 0;
    int32_t vk_texture_h = 0;
    ncnn::VkMat rife_uhd_vk_img;
    ncnn::VkMat rife_vk_in_cached;
    ncnn::Mat rife_uhd_pack_buf0;
    ncnn::Mat rife_uhd_pack_buf1;
    ncnn::Mat rife_uhd_out_cpu;
    ncnn::Mat rife_uhd_out_cpu2;
#endif
#endif
    std::mutex infer_mutex;

#if LUMINA_HAS_NCNN
    void configure_net_opt(
        ncnn::Net* net,
        bool allow_coop_matrix = true,
        bool force_fp32 = false
    ) const {
        if (!net) return;
        const bool fp16 = use_fp16 && !force_fp32;
#if NCNN_VULKAN
        net->opt.use_vulkan_compute = vulkan_ready;
        if (vulkan_ready) {
            net->set_vulkan_device(gpu_index);
            if (blob_vkallocator) net->opt.blob_vkallocator = blob_vkallocator;
            if (staging_vkallocator) net->opt.staging_vkallocator = staging_vkallocator;
            if (pipeline_cache) net->opt.pipeline_cache = pipeline_cache;
            if (vkdev) {
                net->opt.use_shader_local_memory = true;
                net->opt.use_cooperative_matrix =
                    allow_coop_matrix && fp16 && vkdev->info.support_cooperative_matrix();
            }
        }
#endif
        net->opt.use_fp16_packed = fp16;
        net->opt.use_fp16_storage = fp16;
        net->opt.use_fp16_arithmetic = fp16;
        net->opt.use_int8_storage = false;
        net->opt.use_mapped_model_loading = true;
    }
#endif

    ~EngineImpl() {
        if (ort_state && ort_state_destroy) {
            ort_state_destroy(ort_state);
            ort_state = nullptr;
            ort_state_destroy = nullptr;
        }
#if LUMINA_HAS_NCNN
        // Destroy ALL nets and custom Vulkan pipelines BEFORE reclaiming allocators/cache
        upscaler_net.reset();
        upscaler_fp32_net.reset();
        upscaler_blend_net.reset();
        upscaler_blend_fp32_net.reset();
        demoire_net.reset();
        demoire_fp32_net.reset();
        rife_net.reset();
        face_det_net.reset();
        face_enc_net.reset();
        face_gen_net.reset();
#if NCNN_VULKAN
        vk_texture_field.release();
        vk_texture_w = 0;
        vk_texture_h = 0;
        rife_uhd_vk_img.release();
        rife_vk_in_cached.release();
        rife_uhd_pack_buf0.release();
        rife_uhd_pack_buf1.release();
        rife_uhd_out_cpu.release();
        rife_uhd_out_cpu2.release();
        delete rife_uhd_warp_fp16;
        rife_uhd_warp_fp16 = nullptr;
        delete rife_uhd_warp_fp32;
        rife_uhd_warp_fp32 = nullptr;
        delete rife_ens_avg_fp16;
        rife_ens_avg_fp16 = nullptr;
        delete rife_ens_avg_fp32;
        rife_ens_avg_fp32 = nullptr;
        delete rife_temp_stab_fp16;
        rife_temp_stab_fp16 = nullptr;
        delete rife_temp_stab_fp32;
        rife_temp_stab_fp32 = nullptr;
        // Borrowed from process-wide g_vk_pipeline_caches (destroyed in lumina_release_gpu)
        pipeline_cache = nullptr;
        if (vkdev) {
            if (blob_vkallocator) {
                blob_vkallocator->clear();
                vkdev->reclaim_blob_allocator(blob_vkallocator);
                blob_vkallocator = nullptr;
            }
            if (staging_vkallocator) {
                staging_vkallocator->clear();
                vkdev->reclaim_staging_allocator(staging_vkallocator);
                staging_vkallocator = nullptr;
            }
            if (blob_vkallocator2) {
                blob_vkallocator2->clear();
                vkdev->reclaim_blob_allocator(blob_vkallocator2);
                blob_vkallocator2 = nullptr;
            }
            if (staging_vkallocator2) {
                staging_vkallocator2->clear();
                vkdev->reclaim_staging_allocator(staging_vkallocator2);
                staging_vkallocator2 = nullptr;
            }
        }
#endif
#endif
    }

    void clear_vk_caches() {
#if LUMINA_HAS_NCNN && NCNN_VULKAN
        vk_texture_field.release();
        vk_texture_w = 0;
        vk_texture_h = 0;
        rife_uhd_vk_img.release();
        rife_uhd_vk_frame_id = 0;
        rife_vk_in_cached.release();
        rife_vk_in_frame_id = 0;
        if (blob_vkallocator) blob_vkallocator->clear();
        if (staging_vkallocator) staging_vkallocator->clear();
        if (blob_vkallocator2) blob_vkallocator2->clear();
        if (staging_vkallocator2) staging_vkallocator2->clear();
#endif
    }
};

// High-quality Lanczos3 resize (used for exact x4 -> x3 downscale and fallback)
void lanczos3_resize_rgba_or_rgb(
    const uint8_t* src,
    int32_t src_w,
    int32_t src_h,
    int32_t channels,
    uint8_t* dst,
    int32_t dst_w,
    int32_t dst_h
);

// Zero-weight pre-SR stocking/fabric demoire (BT.709 YCbCr chroma cross-bilateral +
// oscillation-selective luma anti-aliasing, OpenMP parallel).
void apply_demoire_cpu(
    const uint8_t* src,
    int32_t width,
    int32_t height,
    int32_t channels,
    float strength,
    uint8_t* dst
);

// Fast lightweight post-processing (USM sharpen, edge-preserving denoise, deblock, edge AA)
void apply_postprocess_cpu(
    const uint8_t* src,
    int32_t width,
    int32_t height,
    int32_t channels,
    const LuminaPostProcessParams& params,
    uint8_t* dst, const LuminaPostV2* tuning = nullptr
);

#if LUMINA_HAS_NCNN && NCNN_VULKAN
// Shared Vulkan device guard for standalone GPU postprocess / NV12 calls.
// Prevents lumina_release_gpu() from tearing down Vulkan while a GPU compute job is in flight.
bool acquire_shared_vk_device(int32_t& out_gpu_index, ncnn::VulkanDevice*& out_vkdev);
void release_shared_vk_device();

// Called by lumina_release_gpu() while holding g_vk_init_mutex (g_active_engines == 0)
// BEFORE destroy_gpu_instance() to cleanly destroy shared postprocess pipelines & allocators.
void release_postprocess_vk_resources_locked();

// Fused Vulkan GPU restore_texture + V2 post-processing directly inside an active EngineImpl.
// Returns true if executed on GPU; false triggers transparent CPU OpenMP fallback.
bool run_engine_restore_and_postprocess_vk(
    EngineImpl& engine,
    const uint8_t* clean_src_rgb,
    int32_t src_w,
    int32_t src_h,
    const uint8_t* sr_pixels,
    int32_t dst_w,
    int32_t dst_h,
    int32_t channels,
    bool run_restore_texture,
    const LuminaPostProcessParams* post_after,
    const LuminaPostV2* tuning,
    uint8_t* dst_pixels
);
#endif

} // namespace lumina
