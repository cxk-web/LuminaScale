#include "internal.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>

namespace lumina {

namespace {
std::mutex g_sem_mutex;
#if LUMINA_HAS_NCNN
std::unique_ptr<ncnn::Net> g_sem_net;
std::string g_sem_loaded_key;
int g_sem_input_blob = -1;
int g_sem_output_blob = -1;
#endif
} // namespace

} // namespace lumina

static void report_sem_error(const char* message) noexcept {
    try {
        lumina::set_last_error(message);
    } catch (...) {
    }
}

extern "C" {

LUMINA_API int32_t lumina_semantic_load(
    const char* param_path,
    const char* bin_path
) try {
    if (!param_path || !bin_path || param_path[0] == '\0' || bin_path[0] == '\0') {
        lumina::set_last_error("Invalid arguments to lumina_semantic_load");
        return -1;
    }
#if LUMINA_HAS_NCNN
    std::lock_guard<std::mutex> lock(lumina::g_sem_mutex);
    const std::string key = std::string(param_path) + "|" + std::string(bin_path);
    if (lumina::g_sem_net && lumina::g_sem_loaded_key == key) {
        return 0;
    }

    auto net = std::make_unique<ncnn::Net>();
    // Always run the lightweight semantic encoder on CPU SIMD (AVX2 + FP16) so
    // it consumes 0 GPU VRAM and never contends with active Vulkan SR/RIFE jobs.
    net->opt.use_vulkan_compute = false;
    net->opt.num_threads = 4;
    net->opt.use_fp16_packed = true;
    net->opt.use_fp16_storage = true;
    net->opt.use_fp16_arithmetic = false; // FP32 accumulation on CPU preserves exact CLIP cosine parity
    net->opt.use_packing_layout = true;
    net->opt.use_mapped_model_loading = true;

    if (net->load_param(param_path) != 0) {
        lumina::set_last_error(std::string("Failed to load semantic param: ") + param_path);
        return -2;
    }
    if (net->load_model(bin_path) != 0) {
        lumina::set_last_error(std::string("Failed to load semantic bin: ") + bin_path);
        return -3;
    }
    if (net->input_indexes().empty() || net->output_indexes().empty()) {
        lumina::set_last_error("Loaded semantic ncnn graph has no input/output blobs");
        return -4;
    }

    lumina::g_sem_input_blob = net->input_indexes()[0];
    lumina::g_sem_output_blob = net->output_indexes()[0];
    lumina::g_sem_net = std::move(net);
    lumina::g_sem_loaded_key = key;
    return 0;
#else
    (void)param_path;
    (void)bin_path;
    lumina::set_last_error("Built without ncnn backend");
    return -5;
#endif
} catch (const std::bad_alloc&) {
    report_sem_error("Out of memory in lumina_semantic_load");
    return -10;
} catch (const std::exception& e) {
    report_sem_error(e.what());
    return -11;
} catch (...) {
    report_sem_error("Unexpected exception in lumina_semantic_load");
    return -11;
}

LUMINA_API int32_t lumina_semantic_encode_rgb256(
    const uint8_t* rgb256,
    int32_t width,
    int32_t height,
    float* out_embedding,
    int32_t max_dim
) try {
    if (!rgb256 || !out_embedding || width <= 0 || height <= 0 || max_dim <= 0) {
        lumina::set_last_error("Invalid arguments to lumina_semantic_encode_rgb256");
        return -1;
    }
#if LUMINA_HAS_NCNN
    std::lock_guard<std::mutex> lock(lumina::g_sem_mutex);
    if (!lumina::g_sem_net || lumina::g_sem_input_blob < 0 || lumina::g_sem_output_blob < 0) {
        lumina::set_last_error("Semantic vision encoder is not loaded");
        return -2;
    }

    ncnn::Mat in_mat = (width == 256 && height == 256)
        ? ncnn::Mat::from_pixels(rgb256, ncnn::Mat::PIXEL_RGB, width, height)
        : ncnn::Mat::from_pixels_resize(rgb256, ncnn::Mat::PIXEL_RGB, width, height, 256, 256);
    if (in_mat.empty()) {
        lumina::set_last_error("Semantic input Mat allocation failed");
        return -3;
    }
    // MobileCLIP2-S0 preprocessor_config: mean=[0,0,0], std=[1,1,1] => scale by 1/255.0
    static constexpr float norm_vals[3] = {1.0f / 255.0f, 1.0f / 255.0f, 1.0f / 255.0f};
    in_mat.substract_mean_normalize(nullptr, norm_vals);

    ncnn::Extractor ex = lumina::g_sem_net->create_extractor();
    if (ex.input(lumina::g_sem_input_blob, in_mat) != 0) {
        lumina::set_last_error("Semantic extractor input failed");
        return -4;
    }
    ncnn::Mat out_mat;
    if (ex.extract(lumina::g_sem_output_blob, out_mat) != 0 || out_mat.empty()) {
        lumina::set_last_error("Semantic extractor extract failed");
        return -5;
    }

    // Flatten output tensor cleanly and L2-normalize.
    const int32_t dim = static_cast<int32_t>(out_mat.total());
    if (dim <= 0 || dim > max_dim) {
        lumina::set_last_error("Semantic embedding dimension out of buffer bounds");
        return -6;
    }
    double norm_sq = 0.0;
    int32_t idx = 0;
    for (int c = 0; c < out_mat.c; ++c) {
        const float* ptr = out_mat.channel(c);
        const int plane_n = out_mat.w * out_mat.h;
        for (int i = 0; i < plane_n; ++i) {
            const float v = ptr[i];
            out_embedding[idx++] = v;
            norm_sq += static_cast<double>(v) * static_cast<double>(v);
        }
    }
    const double inv_norm = norm_sq > 1e-12 ? (1.0 / std::sqrt(norm_sq)) : 0.0;
    for (int32_t i = 0; i < dim; ++i) {
        out_embedding[i] = static_cast<float>(out_embedding[i] * inv_norm);
    }
    return dim;
#else
    (void)rgb256;
    (void)width;
    (void)height;
    (void)out_embedding;
    (void)max_dim;
    lumina::set_last_error("Built without ncnn backend");
    return -5;
#endif
} catch (const std::bad_alloc&) {
    report_sem_error("Out of memory in lumina_semantic_encode_rgb256");
    return -10;
} catch (const std::exception& e) {
    report_sem_error(e.what());
    return -11;
} catch (...) {
    report_sem_error("Unexpected exception in lumina_semantic_encode_rgb256");
    return -11;
}

LUMINA_API void lumina_semantic_unload(void) try {
#if LUMINA_HAS_NCNN
    std::lock_guard<std::mutex> lock(lumina::g_sem_mutex);
    lumina::g_sem_net.reset();
    lumina::g_sem_loaded_key.clear();
    lumina::g_sem_input_blob = -1;
    lumina::g_sem_output_blob = -1;
#endif
} catch (...) {
}

} // extern "C"
