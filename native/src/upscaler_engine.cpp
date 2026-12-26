#include "internal.hpp"

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <exception>
#include <new>
#include <cmath>
#include <cstring>
#include <sstream>
#include <vector>
#if defined(_OPENMP)
#include <omp.h>
#endif
#if LUMINA_HAS_NCNN
#include <datareader.h>
#endif
#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#endif

namespace lumina {

namespace {
constexpr float kPi = 3.14159265358979323846f;

inline float lanczos3_weight(float x) {
    x = std::fabs(x);
    if (x < 1e-6f) return 1.0f;
    if (x >= 3.0f) return 0.0f;
    const float pix = kPi * x;
    return (std::sin(pix) / pix) * (std::sin(pix / 3.0f) / (pix / 3.0f));
}

inline uint8_t clamp_u8(float v) {
    if (v <= 0.0f) return 0;
    if (v >= 255.0f) return 255;
    return static_cast<uint8_t>(v + 0.5f);
}
} // namespace

void lanczos3_resize_rgba_or_rgb(
    const uint8_t* src,
    int32_t src_w,
    int32_t src_h,
    int32_t channels,
    uint8_t* dst,
    int32_t dst_w,
    int32_t dst_h
) {
    if (src_w == dst_w && src_h == dst_h) {
        std::memcpy(dst, src, static_cast<size_t>(src_w) * src_h * channels);
        return;
    }

    // Cache-friendly row-major separable Lanczos3 with precomputed filter tables
    // (eliminates column-stride cache misses and inner heap allocations -> 10x-15x faster).
    const float scale_x = static_cast<float>(src_w) / static_cast<float>(dst_w);
    const float filter_scale_x = std::max(1.0f, scale_x);
    const float support_x = 3.0f * filter_scale_x;
    const int32_t max_taps_x = static_cast<int32_t>(std::ceil(2.0f * support_x)) + 2;

    std::vector<int32_t> h_left(static_cast<size_t>(dst_w));
    std::vector<int32_t> h_len(static_cast<size_t>(dst_w));
    std::vector<float> h_weights(static_cast<size_t>(dst_w) * max_taps_x, 0.0f);

    for (int32_t dx = 0; dx < dst_w; ++dx) {
        const float center = (dx + 0.5f) * scale_x - 0.5f;
        const int32_t left = std::max(0, static_cast<int32_t>(std::floor(center - support_x)));
        const int32_t right = std::min(src_w - 1, static_cast<int32_t>(std::ceil(center + support_x)));
        const int32_t len = right - left + 1;
        h_left[static_cast<size_t>(dx)] = left;
        h_len[static_cast<size_t>(dx)] = len;
        float* wrow = h_weights.data() + static_cast<size_t>(dx) * max_taps_x;
        float wsum = 0.0f;
        for (int32_t k = 0; k < len; ++k) {
            const float w = lanczos3_weight((left + k - center) / filter_scale_x);
            wrow[k] = w;
            wsum += w;
        }
        const float inv_wsum = (wsum > 1e-6f) ? (1.0f / wsum) : 1.0f;
        for (int32_t k = 0; k < len; ++k) wrow[k] *= inv_wsum;
    }

    // Reuse thread-local horizontal scratch buffer across frames to eliminate
    // 200-500MB OS page-fault allocation jitter on batch image/video upscaling.
    // Capture raw pointer BEFORE entering OpenMP regions so worker threads share
    // the caller's buffer instead of resolving their own uninitialized TLS vector.
    static thread_local std::vector<float> tmp;
    const size_t needed_tmp = static_cast<size_t>(dst_w) * src_h * channels;
    if (tmp.size() < needed_tmp) {
        tmp.resize(needed_tmp);
    }
    float* const tmp_data = tmp.data();

    // Horizontal pass parallelized over rows (sequential src read + sequential tmp write!)
    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < src_h; ++y) {
        const uint8_t* src_row = src + (static_cast<size_t>(y) * src_w) * channels;
        float* tmp_row = tmp_data + (static_cast<size_t>(y) * dst_w) * channels;
        if (channels == 3) {
            for (int32_t dx = 0; dx < dst_w; ++dx) {
                const int32_t left = h_left[static_cast<size_t>(dx)];
                const int32_t len = h_len[static_cast<size_t>(dx)];
                const float* wrow = h_weights.data() + static_cast<size_t>(dx) * max_taps_x;
                float r = 0.0f, g = 0.0f, b = 0.0f;
                const uint8_t* px = src_row + static_cast<size_t>(left) * 3;
                for (int32_t k = 0; k < len; ++k) {
                    const float w = wrow[k];
                    r += px[0] * w;
                    g += px[1] * w;
                    b += px[2] * w;
                    px += 3;
                }
                float* out = tmp_row + static_cast<size_t>(dx) * 3;
                out[0] = r;
                out[1] = g;
                out[2] = b;
            }
        } else if (channels == 4) {
            for (int32_t dx = 0; dx < dst_w; ++dx) {
                const int32_t left = h_left[static_cast<size_t>(dx)];
                const int32_t len = h_len[static_cast<size_t>(dx)];
                const float* wrow = h_weights.data() + static_cast<size_t>(dx) * max_taps_x;
                float r = 0.0f, g = 0.0f, b = 0.0f, a = 0.0f;
                const uint8_t* px = src_row + static_cast<size_t>(left) * 4;
                for (int32_t k = 0; k < len; ++k) {
                    const float w = wrow[k];
                    r += px[0] * w;
                    g += px[1] * w;
                    b += px[2] * w;
                    a += px[3] * w;
                    px += 4;
                }
                float* out = tmp_row + static_cast<size_t>(dx) * 4;
                out[0] = r;
                out[1] = g;
                out[2] = b;
                out[3] = a;
            }
        } else if (channels == 1) {
            for (int32_t dx = 0; dx < dst_w; ++dx) {
                const int32_t left = h_left[static_cast<size_t>(dx)];
                const int32_t len = h_len[static_cast<size_t>(dx)];
                const float* wrow = h_weights.data() + static_cast<size_t>(dx) * max_taps_x;
                float v = 0.0f;
                const uint8_t* px = src_row + static_cast<size_t>(left);
                for (int32_t k = 0; k < len; ++k) {
                    v += px[k] * wrow[k];
                }
                tmp_row[static_cast<size_t>(dx)] = v;
            }
        } else {
            for (int32_t dx = 0; dx < dst_w; ++dx) {
                const int32_t left = h_left[static_cast<size_t>(dx)];
                const int32_t len = h_len[static_cast<size_t>(dx)];
                const float* wrow = h_weights.data() + static_cast<size_t>(dx) * max_taps_x;
                float* out = tmp_row + static_cast<size_t>(dx) * channels;
                for (int32_t c = 0; c < channels; ++c) out[c] = 0.0f;
                for (int32_t k = 0; k < len; ++k) {
                    const float w = wrow[k];
                    const uint8_t* px = src_row + static_cast<size_t>(left + k) * channels;
                    for (int32_t c = 0; c < channels; ++c) {
                        out[c] += px[c] * w;
                    }
                }
            }
        }
    }

    const float scale_y = static_cast<float>(src_h) / static_cast<float>(dst_h);
    const float filter_scale_y = std::max(1.0f, scale_y);
    const float support_y = 3.0f * filter_scale_y;
    const int32_t max_taps_y = static_cast<int32_t>(std::ceil(2.0f * support_y)) + 2;

    std::vector<int32_t> v_top(static_cast<size_t>(dst_h));
    std::vector<int32_t> v_len(static_cast<size_t>(dst_h));
    std::vector<float> v_weights(static_cast<size_t>(dst_h) * max_taps_y, 0.0f);

    for (int32_t dy = 0; dy < dst_h; ++dy) {
        const float center = (dy + 0.5f) * scale_y - 0.5f;
        const int32_t top = std::max(0, static_cast<int32_t>(std::floor(center - support_y)));
        const int32_t bottom = std::min(src_h - 1, static_cast<int32_t>(std::ceil(center + support_y)));
        const int32_t len = bottom - top + 1;
        v_top[static_cast<size_t>(dy)] = top;
        v_len[static_cast<size_t>(dy)] = len;
        float* wrow = v_weights.data() + static_cast<size_t>(dy) * max_taps_y;
        float wsum = 0.0f;
        for (int32_t k = 0; k < len; ++k) {
            const float w = lanczos3_weight((top + k - center) / filter_scale_y);
            wrow[k] = w;
            wsum += w;
        }
        const float inv_wsum = (wsum > 1e-6f) ? (1.0f / wsum) : 1.0f;
        for (int32_t k = 0; k < len; ++k) wrow[k] *= inv_wsum;
    }

    const size_t row_elems = static_cast<size_t>(dst_w) * channels;
    // Vertical pass: outer tap loop + contiguous inner row FMA loop (auto-vectorizes with AVX2!)
    #pragma omp parallel
    {
        std::vector<float> acc_row(row_elems);
        #pragma omp for schedule(static)
        for (int32_t dy = 0; dy < dst_h; ++dy) {
            const int32_t top = v_top[static_cast<size_t>(dy)];
            const int32_t len = v_len[static_cast<size_t>(dy)];
            const float* wrow = v_weights.data() + static_cast<size_t>(dy) * max_taps_y;
            std::fill(acc_row.begin(), acc_row.end(), 0.0f);
            for (int32_t k = 0; k < len; ++k) {
                const float w = wrow[k];
                const float* src_trow = tmp_data + static_cast<size_t>(top + k) * row_elems;
                for (size_t i = 0; i < row_elems; ++i) {
                    acc_row[i] += src_trow[i] * w;
                }
            }
            uint8_t* dst_row = dst + static_cast<size_t>(dy) * row_elems;
            for (size_t i = 0; i < row_elems; ++i) {
                dst_row[i] = clamp_u8(acc_row[i]);
            }
        }
    }
}

} // namespace lumina

#if LUMINA_HAS_NCNN
static constexpr float kFeatherPi = 3.14159265358979323846f;

// Fast scan for FP16 overflow / NaN / Inf in normalized [0, 1] (or residual [-1, 1]) output tensors.
// Under IEEE-754 /fp:precise, !(v >= -1000 && v <= 1000) catches NaN, ±Inf, and FP16 ±65504 saturation.
static bool has_nonfinite_or_overflow(const ncnn::Mat& mat) noexcept {
    const int plane_n = mat.w * mat.h;
    for (int c = 0; c < mat.c; ++c) {
        const float* p = mat.channel(c);
        for (int i = 0; i < plane_n; ++i) {
            const float v = p[i];
            if (!(v >= -1000.0f && v <= 1000.0f)) {
                return true;
            }
        }
    }
    return false;
}

// Last-resort sanitizer if even FP32 retry is unavailable (e.g. OOM or corrupted weight):
// replaces any non-finite/overflow float with the nearest input pixel value so black/NaN blocks never appear.
static void sanitize_nonfinite_mat(
    ncnn::Mat& mat,
    const uint8_t* patch,
    int32_t in_w,
    int32_t prepad,
    int32_t scale
) noexcept {
    for (int c = 0; c < mat.c; ++c) {
        float* plane = mat.channel(c);
        for (int y = 0; y < mat.h; ++y) {
            const size_t row = static_cast<size_t>(prepad + y / scale) * in_w;
            for (int x = 0; x < mat.w; ++x) {
                float& v = plane[static_cast<size_t>(y) * mat.w + x];
                if (!(v >= -1000.0f && v <= 1000.0f)) {
                    const size_t idx = (row + prepad + x / scale) * 3 + c;
                    v = patch[idx] * (1.0f / 255.0f);
                }
            }
        }
    }
}

enum class UpscalerNetSlot {
    kUpscaler = 0,
    kDemoire = 1,
    kBlendSecondary = 2,
};

static bool read_file_bytes_utf8(const char* path, std::vector<uint8_t>& out) {
    out.clear();
    if (!path || !path[0]) return false;
    FILE* fp = nullptr;
#if defined(_WIN32)
    int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, nullptr, 0);
    if (wlen > 0) {
        std::wstring wpath(static_cast<size_t>(wlen), L'\0');
        MultiByteToWideChar(CP_UTF8, 0, path, -1, wpath.data(), wlen);
        fp = _wfopen(wpath.c_str(), L"rb");
    }
#endif
    if (!fp) fp = std::fopen(path, "rb");
    if (!fp) return false;
    if (std::fseek(fp, 0, SEEK_END) != 0) {
        std::fclose(fp);
        return false;
    }
    const long long sz =
#if defined(_WIN32)
        _ftelli64(fp);
#else
        std::ftell(fp);
#endif
    if (sz <= 0 || sz > 512LL * 1024 * 1024) {
        std::fclose(fp);
        return false;
    }
    std::rewind(fp);
    out.resize(static_cast<size_t>(sz));
    const size_t nread = std::fread(out.data(), 1, out.size(), fp);
    std::fclose(fp);
    return nread == out.size();
}

struct ParamWeightLayer {
    std::string type;
    size_t weight_count = 0;
    int bias_term = 0;
    size_t num_output = 0;
    bool operator==(const ParamWeightLayer& o) const {
        return type == o.type && weight_count == o.weight_count &&
               bias_term == o.bias_term && num_output == o.num_output;
    }
};

static bool parse_ncnn_param_weight_layers(
    const char* param_path,
    std::vector<ParamWeightLayer>& out_layers
) {
    out_layers.clear();
    std::vector<uint8_t> raw;
    if (!read_file_bytes_utf8(param_path, raw)) return false;
    std::string text(reinterpret_cast<const char*>(raw.data()), raw.size());
    std::istringstream iss(text);
    std::string line;
    int line_idx = 0;
    while (std::getline(iss, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.empty()) continue;
        ++line_idx;
        if (line_idx <= 2) continue; // skip magic + layer/blob counts

        std::istringstream ls(line);
        std::string ltype, lname;
        int bottom_cnt = 0, top_cnt = 0;
        if (!(ls >> ltype >> lname >> bottom_cnt >> top_cnt)) continue;
        std::string skip;
        for (int i = 0; i < bottom_cnt + top_cnt; ++i) {
            if (!(ls >> skip)) return false;
        }

        // Bail out safely if the graph contains weight-bearing layers we do not explicitly unpack
        if (ltype == "Scale" || ltype == "BatchNorm" || ltype == "LayerNorm" ||
            ltype == "GroupNorm" || ltype == "InstanceNorm" || ltype == "Embed" ||
            ltype == "MemoryData" || ltype == "RNN" || ltype == "LSTM" ||
            ltype == "GRU" || ltype == "MultiHeadAttention" || ltype == "Convolution3D" ||
            ltype == "Deconvolution3D" || ltype == "Convolution1D" || ltype == "Deconvolution1D") {
            return false;
        }

        if (ltype == "Convolution" || ltype == "ConvolutionDepthWise" ||
            ltype == "Deconvolution" || ltype == "DeconvolutionDepthWise" ||
            ltype == "InnerProduct") {
            size_t num_out = 0, wsize = 0;
            int bias = 0;
            std::string tok;
            while (ls >> tok) {
                const auto eq = tok.find('=');
                if (eq == std::string::npos) continue;
                const std::string k = tok.substr(0, eq);
                const std::string v = tok.substr(eq + 1);
                if (k == "0") num_out = static_cast<size_t>(std::strtoull(v.c_str(), nullptr, 10));
                else if ((ltype != "InnerProduct" && k == "5") || (ltype == "InnerProduct" && k == "1")) {
                    bias = std::atoi(v.c_str());
                } else if ((ltype != "InnerProduct" && k == "6") || (ltype == "InnerProduct" && k == "2")) {
                    wsize = static_cast<size_t>(std::strtoull(v.c_str(), nullptr, 10));
                }
            }
            if (wsize == 0) return false;
            out_layers.push_back({ltype, wsize, bias, num_out});
        } else if (ltype == "PReLU") {
            size_t num_slope = 1;
            std::string tok;
            while (ls >> tok) {
                const auto eq = tok.find('=');
                if (eq == std::string::npos) continue;
                if (tok.substr(0, eq) == "0") {
                    num_slope = static_cast<size_t>(std::strtoull(tok.substr(eq + 1).c_str(), nullptr, 10));
                }
            }
            out_layers.push_back({ltype, num_slope, 0, 0});
        }
    }
    return !out_layers.empty();
}

static bool try_blend_ncnn_bins_in_memory(
    const char* param_a,
    const char* bin_a,
    const char* param_b,
    const char* bin_b,
    float alpha,
    std::vector<uint8_t>& out_blended_bin
) {
    out_blended_bin.clear();
    std::vector<ParamWeightLayer> layers_a, layers_b;
    if (!parse_ncnn_param_weight_layers(param_a, layers_a) ||
        !parse_ncnn_param_weight_layers(param_b, layers_b)) {
        return false;
    }
    if (layers_a.size() != layers_b.size() || layers_a != layers_b) {
        return false;
    }

    std::vector<uint8_t> raw_a, raw_b;
    if (!read_file_bytes_utf8(bin_a, raw_a) || !read_file_bytes_utf8(bin_b, raw_b)) {
        return false;
    }

    auto read_u32 = [](const std::vector<uint8_t>& buf, size_t& pos, uint32_t& v) -> bool {
        if (pos + 4 > buf.size()) return false;
        std::memcpy(&v, buf.data() + pos, 4);
        pos += 4;
        return true;
    };
    auto append_bytes = [](std::vector<uint8_t>& dst, const void* src, size_t n) {
        const auto* p = reinterpret_cast<const uint8_t*>(src);
        dst.insert(dst.end(), p, p + n);
    };

    const float w_a = 1.0f - alpha;
    const float w_b = alpha;
    constexpr uint32_t kFlagFp32 = 0x00000000u;
    constexpr uint32_t kFlagFp16 = 0x01306B47u;

    size_t pos_a = 0, pos_b = 0;
    out_blended_bin.reserve(std::min(raw_a.size(), raw_b.size()));

    std::vector<float> fa, fb, fout;
    std::vector<uint16_t> fp16_out;

    for (const auto& layer : layers_a) {
        if (layer.type == "PReLU") {
            const size_t nbytes = layer.weight_count * 4;
            if (pos_a + nbytes > raw_a.size() || pos_b + nbytes > raw_b.size()) return false;
            fa.resize(layer.weight_count);
            fb.resize(layer.weight_count);
            fout.resize(layer.weight_count);
            std::memcpy(fa.data(), raw_a.data() + pos_a, nbytes);
            std::memcpy(fb.data(), raw_b.data() + pos_b, nbytes);
            pos_a += nbytes;
            pos_b += nbytes;
            for (size_t i = 0; i < layer.weight_count; ++i) {
                fout[i] = w_a * fa[i] + w_b * fb[i];
            }
            append_bytes(out_blended_bin, fout.data(), nbytes);
            continue;
        }

        uint32_t flag_a = 0, flag_b = 0;
        if (!read_u32(raw_a, pos_a, flag_a) || !read_u32(raw_b, pos_b, flag_b)) return false;
        if ((flag_a != kFlagFp32 && flag_a != kFlagFp16) ||
            (flag_b != kFlagFp32 && flag_b != kFlagFp16)) {
            return false;
        }

        const size_t n = layer.weight_count;
        fa.resize(n);
        fb.resize(n);
        if (flag_a == kFlagFp32) {
            if (pos_a + n * 4 > raw_a.size()) return false;
            std::memcpy(fa.data(), raw_a.data() + pos_a, n * 4);
            pos_a += n * 4;
        } else {
            const size_t nb = n * 2;
            const size_t aligned = (nb + 3) & ~size_t(3);
            if (pos_a + aligned > raw_a.size()) return false;
            const auto* p16 = reinterpret_cast<const uint16_t*>(raw_a.data() + pos_a);
            for (size_t i = 0; i < n; ++i) fa[i] = ncnn::float16_to_float32(p16[i]);
            pos_a += aligned;
        }

        if (flag_b == kFlagFp32) {
            if (pos_b + n * 4 > raw_b.size()) return false;
            std::memcpy(fb.data(), raw_b.data() + pos_b, n * 4);
            pos_b += n * 4;
        } else {
            const size_t nb = n * 2;
            const size_t aligned = (nb + 3) & ~size_t(3);
            if (pos_b + aligned > raw_b.size()) return false;
            const auto* p16 = reinterpret_cast<const uint16_t*>(raw_b.data() + pos_b);
            for (size_t i = 0; i < n; ++i) fb[i] = ncnn::float16_to_float32(p16[i]);
            pos_b += aligned;
        }

        const bool emit_fp16 = (flag_a == kFlagFp16 && flag_b == kFlagFp16);
        const uint32_t out_flag = emit_fp16 ? kFlagFp16 : kFlagFp32;
        append_bytes(out_blended_bin, &out_flag, 4);

        if (emit_fp16) {
            fp16_out.resize(n);
            for (size_t i = 0; i < n; ++i) {
                fp16_out[i] = ncnn::float32_to_float16(w_a * fa[i] + w_b * fb[i]);
            }
            append_bytes(out_blended_bin, fp16_out.data(), n * 2);
            if ((n * 2) & 3) {
                const uint16_t pad = 0;
                append_bytes(out_blended_bin, &pad, 2);
            }
        } else {
            fout.resize(n);
            for (size_t i = 0; i < n; ++i) {
                fout[i] = w_a * fa[i] + w_b * fb[i];
            }
            append_bytes(out_blended_bin, fout.data(), n * 4);
        }

        if (layer.bias_term != 0) {
            const size_t bn = layer.num_output;
            const size_t bbytes = bn * 4;
            if (pos_a + bbytes > raw_a.size() || pos_b + bbytes > raw_b.size()) return false;
            fa.resize(bn);
            fb.resize(bn);
            fout.resize(bn);
            std::memcpy(fa.data(), raw_a.data() + pos_a, bbytes);
            std::memcpy(fb.data(), raw_b.data() + pos_b, bbytes);
            pos_a += bbytes;
            pos_b += bbytes;
            for (size_t i = 0; i < bn; ++i) {
                fout[i] = w_a * fa[i] + w_b * fb[i];
            }
            append_bytes(out_blended_bin, fout.data(), bbytes);
        }
    }

    if (pos_a != raw_a.size() || pos_b != raw_b.size()) {
        out_blended_bin.clear();
        return false;
    }
    return true;
}

static ncnn::Net* ensure_fp32_fallback_net(
    lumina::EngineImpl* impl,
    UpscalerNetSlot slot_kind,
    std::mutex& fp32_mutex
) noexcept {
    try {
        std::lock_guard<std::mutex> lk(fp32_mutex);
        std::unique_ptr<ncnn::Net>* slot = &impl->upscaler_fp32_net;
        const std::string* p_path = &impl->upscaler_param_path;
        const std::string* b_path = &impl->upscaler_bin_path;
        bool use_blended_mem = false;
        if (slot_kind == UpscalerNetSlot::kDemoire) {
            slot = &impl->demoire_fp32_net;
            p_path = &impl->demoire_param_path;
            b_path = &impl->demoire_bin_path;
        } else if (slot_kind == UpscalerNetSlot::kBlendSecondary) {
            slot = &impl->upscaler_blend_fp32_net;
            p_path = &impl->upscaler_blend_param_path;
            b_path = &impl->upscaler_blend_bin_path;
        } else {
            use_blended_mem = (impl->upscaler_blend_mode == 1 && !impl->upscaler_blended_bin.empty());
        }
        if (*slot) return slot->get();
        if (p_path->empty() || (!use_blended_mem && b_path->empty())) return nullptr;

        auto net = std::make_unique<ncnn::Net>();
        impl->configure_net_opt(net.get(), /*allow_coop_matrix=*/false, /*force_fp32=*/true);
        if (net->load_param(p_path->c_str()) != 0) return nullptr;
        if (use_blended_mem) {
            const unsigned char* mem = impl->upscaler_blended_bin.data();
            ncnn::DataReaderFromMemory dr(mem, impl->upscaler_blended_bin.size());
            if (net->load_model(dr) != 0) return nullptr;
        } else {
            if (net->load_model(b_path->c_str()) != 0) return nullptr;
        }
        if (net->input_indexes().empty() || net->output_indexes().empty()) {
            return nullptr;
        }
        *slot = std::move(net);
        return slot->get();
    } catch (...) {
        return nullptr;
    }
}

// Fast separable Lanczos3 per-tile downsampler (pure ASCII).
// Resamples a tile's native-scale patch directly into its disjoint target rectangle
// inside final RGB output, eliminating full-frame 4x intermediate RAM allocations.
static inline double tile_lanczos3_weight(double x) noexcept {
    x = std::abs(x);
    if (x < 1e-8) return 1.0;
    if (x >= 3.0) return 0.0;
    constexpr double kPi = 3.14159265358979323846;
    const double px = kPi * x;
    const double px3 = px / 3.0;
    return (std::sin(px) / px) * (std::sin(px3) / px3);
}

static void downsample_tile_lanczos3_rgb(
    const uint8_t* patch_rgb,
    int32_t patch_stride,
    int32_t valid_patch_w,
    int32_t valid_patch_h,
    int32_t patch_off_x,
    int32_t patch_off_y,
    double ratio_x,
    double ratio_y,
    uint8_t* dst_rgb,
    int32_t dst_w,
    int32_t dst_x0,
    int32_t dst_y0,
    int32_t dst_x1,
    int32_t dst_y1
) {
    const int32_t tw = dst_x1 - dst_x0;
    const int32_t th = dst_y1 - dst_y0;
    if (tw <= 0 || th <= 0 || valid_patch_w <= 0 || valid_patch_h <= 0 ||
        patch_stride < valid_patch_w) return;

    const double support_x = 3.0 * ratio_x;
    const double support_y = 3.0 * ratio_y;
    const int32_t max_taps_x = static_cast<int32_t>(std::ceil(support_x * 2.0)) + 2;
    const int32_t max_taps_y = static_cast<int32_t>(std::ceil(support_y * 2.0)) + 2;

    // Precompute horizontal filter taps (clamped strictly to valid_patch_w to exclude alignment padding)
    std::vector<int32_t> hx_start(static_cast<size_t>(tw));
    std::vector<int32_t> hx_count(static_cast<size_t>(tw));
    std::vector<float> hx_weights(static_cast<size_t>(tw) * static_cast<size_t>(max_taps_x));
    for (int32_t i = 0; i < tw; ++i) {
        const double center = (static_cast<double>(dst_x0 + i) + 0.5) * ratio_x - 0.5 - static_cast<double>(patch_off_x);
        const int32_t x_lo = std::max<int32_t>(0, static_cast<int32_t>(std::floor(center - support_x)) + 1);
        const int32_t x_hi = std::min<int32_t>(valid_patch_w - 1, static_cast<int32_t>(std::floor(center + support_x)));
        hx_start[static_cast<size_t>(i)] = x_lo;
        const int32_t cnt = std::max<int32_t>(1, x_hi - x_lo + 1);
        hx_count[static_cast<size_t>(i)] = cnt;
        double sum = 0.0;
        float* wptr = hx_weights.data() + static_cast<size_t>(i) * static_cast<size_t>(max_taps_x);
        for (int32_t k = 0; k < cnt; ++k) {
            const double w = tile_lanczos3_weight((static_cast<double>(x_lo + k) - center) / ratio_x);
            wptr[k] = static_cast<float>(w);
            sum += w;
        }
        const float inv = sum > 1e-8 ? static_cast<float>(1.0 / sum) : 1.0f;
        for (int32_t k = 0; k < cnt; ++k) wptr[k] *= inv;
    }

    // Determine exact vertical valid native row range needed inside patch_rgb
    const double ny_first = (static_cast<double>(dst_y0) + 0.5) * ratio_y - 0.5 - static_cast<double>(patch_off_y);
    const double ny_last = (static_cast<double>(dst_y1 - 1) + 0.5) * ratio_y - 0.5 - static_cast<double>(patch_off_y);
    const int32_t py_min = std::max<int32_t>(0, static_cast<int32_t>(std::floor(ny_first - support_y)) + 1);
    const int32_t py_max = std::min<int32_t>(valid_patch_h - 1, static_cast<int32_t>(std::floor(ny_last + support_y)));
    const int32_t py_span = py_max - py_min + 1;
    if (py_span <= 0) return;

    // Pass 1: horizontal resample into compact tile temp buffer (using patch_stride for row addressing)
    std::vector<float> tmp(static_cast<size_t>(py_span) * static_cast<size_t>(tw) * 3);
    for (int32_t r = 0; r < py_span; ++r) {
        const uint8_t* src_row = patch_rgb + static_cast<size_t>(py_min + r) * static_cast<size_t>(patch_stride) * 3;
        float* tmp_row = tmp.data() + static_cast<size_t>(r) * static_cast<size_t>(tw) * 3;
        for (int32_t i = 0; i < tw; ++i) {
            const int32_t x0 = hx_start[static_cast<size_t>(i)];
            const int32_t cnt = hx_count[static_cast<size_t>(i)];
            const float* wptr = hx_weights.data() + static_cast<size_t>(i) * static_cast<size_t>(max_taps_x);
            float r0 = 0.0f, g0 = 0.0f, b0 = 0.0f;
            for (int32_t k = 0; k < cnt; ++k) {
                const float w = wptr[k];
                const uint8_t* p = src_row + static_cast<size_t>(x0 + k) * 3;
                r0 += static_cast<float>(p[0]) * w;
                g0 += static_cast<float>(p[1]) * w;
                b0 += static_cast<float>(p[2]) * w;
            }
            tmp_row[static_cast<size_t>(i) * 3 + 0] = r0;
            tmp_row[static_cast<size_t>(i) * 3 + 1] = g0;
            tmp_row[static_cast<size_t>(i) * 3 + 2] = b0;
        }
    }

    // Pass 2: vertical resample directly into disjoint destination region
    std::vector<float> vy_weights(static_cast<size_t>(max_taps_y));
    for (int32_t j = 0; j < th; ++j) {
        const double center = (static_cast<double>(dst_y0 + j) + 0.5) * ratio_y - 0.5 - static_cast<double>(patch_off_y);
        const int32_t y_lo = std::max<int32_t>(py_min, static_cast<int32_t>(std::floor(center - support_y)) + 1);
        const int32_t y_hi = std::min<int32_t>(py_max, static_cast<int32_t>(std::floor(center + support_y)));
        const int32_t cnt = std::max<int32_t>(1, y_hi - y_lo + 1);
        double sum = 0.0;
        for (int32_t k = 0; k < cnt; ++k) {
            const double w = tile_lanczos3_weight((static_cast<double>(y_lo + k) - center) / ratio_y);
            vy_weights[static_cast<size_t>(k)] = static_cast<float>(w);
            sum += w;
        }
        const float inv = sum > 1e-8 ? static_cast<float>(1.0 / sum) : 1.0f;
        for (int32_t k = 0; k < cnt; ++k) vy_weights[static_cast<size_t>(k)] *= inv;

        uint8_t* out_row = dst_rgb + (static_cast<size_t>(dst_y0 + j) * static_cast<size_t>(dst_w) + static_cast<size_t>(dst_x0)) * 3;
        for (int32_t i = 0; i < tw; ++i) {
            float r0 = 0.0f, g0 = 0.0f, b0 = 0.0f;
            for (int32_t k = 0; k < cnt; ++k) {
                const float w = vy_weights[static_cast<size_t>(k)];
                const float* tp = tmp.data() + (static_cast<size_t>((y_lo - py_min) + k) * static_cast<size_t>(tw) + static_cast<size_t>(i)) * 3;
                r0 += tp[0] * w;
                g0 += tp[1] * w;
                b0 += tp[2] * w;
            }
            out_row[static_cast<size_t>(i) * 3 + 0] = static_cast<uint8_t>(std::clamp(r0 + 0.5f, 0.0f, 255.0f));
            out_row[static_cast<size_t>(i) * 3 + 1] = static_cast<uint8_t>(std::clamp(g0 + 0.5f, 0.0f, 255.0f));
            out_row[static_cast<size_t>(i) * 3 + 2] = static_cast<uint8_t>(std::clamp(b0 + 0.5f, 0.0f, 255.0f));
        }
    }
}

// Shared tiled Vulkan ncnn RGB runner with deep-RRDBNet VRAM cap, OOM backoff ladder,
// raised-cosine feathered overlap blending across tile seams, per-tile Lanczos3 downscaling
// when out_w/out_h < src*scale (including odd-dimension even-rounded targets), and FP32 NaN guard.
static int32_t run_tiled_ncnn_rgb(
    lumina::EngineImpl* impl,
    ncnn::Net* net,
    int32_t scale,
    UpscalerNetSlot slot_kind,
    const uint8_t* rgb_in,
    int32_t src_w,
    int32_t src_h,
    std::vector<uint8_t>& native_out,
    int32_t target_out_w = 0,
    int32_t target_out_h = 0
) {
    if (!net || scale < 1 || scale > 4 || src_w <= 0 || src_h <= 0 ||
        src_w > 16384 || src_h > 16384) {
        lumina::set_last_error("Unsupported scale or dimensions exceed safe allocation bounds");
        return -4;
    }
    const uint64_t full_native_w_u64 = static_cast<uint64_t>(src_w) * static_cast<uint64_t>(scale);
    const uint64_t full_native_h_u64 = static_cast<uint64_t>(src_h) * static_cast<uint64_t>(scale);
    const bool tile_downsample =
        target_out_w > 0 && target_out_h > 0 &&
        static_cast<uint64_t>(target_out_w) < full_native_w_u64 &&
        static_cast<uint64_t>(target_out_h) < full_native_h_u64;
    const uint64_t native_w_u64 = tile_downsample ? static_cast<uint64_t>(target_out_w) : full_native_w_u64;
    const uint64_t native_h_u64 = tile_downsample ? static_cast<uint64_t>(target_out_h) : full_native_h_u64;
    if (native_w_u64 > 32768ULL || native_h_u64 > 32768ULL) {
        lumina::set_last_error("Upscaled output dimensions overflow safe 32K limit");
        return -5;
    }
    const int32_t native_w = static_cast<int32_t>(native_w_u64);
    const int32_t native_h = static_cast<int32_t>(native_h_u64);
    const double ratio_x = static_cast<double>(full_native_w_u64) / static_cast<double>(native_w);
    const double ratio_y = static_cast<double>(full_native_h_u64) / static_cast<double>(native_h);
    native_out.resize(static_cast<size_t>(native_w_u64) * static_cast<size_t>(native_h_u64) * 3);

    if (net->input_indexes().empty() || net->output_indexes().empty()) {
        lumina::set_last_error("Loaded ncnn graph has no input/output blobs");
        return -6;
    }
    const int input_blob = net->input_indexes()[0];
    const int output_blob = net->output_indexes()[0];
    const bool slot_forced_fp32 =
        (slot_kind == UpscalerNetSlot::kDemoire)
            ? impl->demoire_forced_fp32
            : ((slot_kind == UpscalerNetSlot::kBlendSecondary)
                   ? impl->upscaler_blend_forced_fp32
                   : impl->upscaler_forced_fp32);
    const bool already_fp32 = !impl->use_fp16 || slot_forced_fp32;

    // Deep >150-layer RRDBNet models allocate large intermediate pyramids;
    // on 8GB+ FP16 GPUs without RIFE co-loaded, 384px tiles cut tile count & halo
    // overlap by ~50% while the automatic OOM backoff ladder protects lower-VRAM cards.
    const bool is_deep_rrdb = net->layers().size() > 150;
    int32_t start_tile = impl->tile_size;
    const int32_t rrdb_cap = (impl->use_fp16 && impl->tile_size >= 512 && !impl->rife_loaded) ? 384 : 256;
    if (is_deep_rrdb && start_tile > rrdb_cap) start_tile = rrdb_cap;
    if (impl->rife_loaded && is_deep_rrdb && start_tile > 192) start_tile = 192;

    const int32_t slot_prepad =
        (slot_kind == UpscalerNetSlot::kBlendSecondary) ? impl->upscaler_blend_prepad : impl->upscaler_prepad;
    const int32_t slot_align =
        (slot_kind == UpscalerNetSlot::kBlendSecondary) ? impl->upscaler_blend_align : impl->upscaler_align;
    const bool slot_residual_nearest =
        (slot_kind == UpscalerNetSlot::kBlendSecondary)
            ? impl->upscaler_blend_residual_nearest
            : impl->upscaler_residual_nearest;

    const int32_t prepad = scale == 1 ? 0 : slot_prepad;
    const int32_t pad = (scale > 1 && prepad == 0) ? 10 : 16;
    const int32_t align = scale == 1 ? 32 : slot_align;
    const int32_t phase = prepad > 0 ? align : 1;
    const auto padded_extent = [=](int32_t size) {
        const int32_t extent = std::max(size + 2 * prepad, prepad > 0 ? 64 : 1);
        return ((extent + align - 1) / align) * align;
    };
    const float norm_vals[3] = {1.0f / 255.0f, 1.0f / 255.0f, 1.0f / 255.0f};
    const float denorm_vals[3] = {255.0f, 255.0f, 255.0f};

    std::vector<int32_t> tile_ladder;
    tile_ladder.push_back(start_tile);
    for (int32_t candidate : {384, 256, 192, 128, 96, 64}) {
        if (candidate < start_tile) tile_ladder.push_back(candidate);
    }

    int32_t last_err_code = 0;
    struct TileJob {
        int32_t tx, ty, x0, y0, x1, y1, tw, th, in_w, in_h;
    };
    std::mutex fp32_fallback_mutex;

    for (int32_t tile : tile_ladder) {
        std::vector<TileJob> jobs;
        for (int32_t ty = 0; ty < src_h; ty += tile) {
            for (int32_t tx = 0; tx < src_w; tx += tile) {
                const int32_t x0 = std::max(0, tx - pad) / phase * phase;
                const int32_t y0 = std::max(0, ty - pad) / phase * phase;
                const int32_t x1 = std::min(src_w, tx + tile + pad);
                const int32_t y1 = std::min(src_h, ty + tile + pad);
                const int32_t tw = x1 - x0;
                const int32_t th = y1 - y0;
                jobs.push_back({tx, ty, x0, y0, x1, y1, tw, th, padded_extent(tw), padded_extent(th)});
            }
        }

        // Sparse feathered seam-band tables (active only when >=2 tiles exist and not tile-downsampling).
        // Interior pixels (~95%+) still copy directly with memcpy; only narrow 2*f_dst
        // seam strips use raised-cosine weighted blending (saves ~18x RAM vs full float frame).
        const bool use_feather = !tile_downsample && jobs.size() >= 2 && pad >= 4;
        const int32_t feather_src = use_feather
            ? std::clamp(pad == 10 ? 4 : std::min(6, pad / 2), 1, std::max(1, std::min(pad / 2, tile / 4)))
            : 0;
        const int32_t f_dst = feather_src * scale;

        std::vector<float> ramp;
        std::vector<int32_t> row_to_h;
        std::vector<int32_t> row_to_v;
        std::vector<int32_t> col_to_v;
        std::vector<int32_t> v_col_x;
        int32_t h_rows = 0;
        int32_t non_h_rows = 0;
        int32_t v_cols = 0;
        if (use_feather && f_dst > 0) {
            ramp.resize(static_cast<size_t>(2 * f_dst));
            for (int32_t k = 0; k < 2 * f_dst; ++k) {
                const float t = (static_cast<float>(k) + 0.5f) / static_cast<float>(2 * f_dst);
                ramp[static_cast<size_t>(k)] = 0.5f - 0.5f * std::cos(kFeatherPi * t);
            }
            std::vector<uint8_t> row_is_h(static_cast<size_t>(native_h), 0);
            std::vector<uint8_t> col_is_v(static_cast<size_t>(native_w), 0);
            for (int32_t sy_src = tile; sy_src < src_h; sy_src += tile) {
                const int32_t sy = sy_src * scale;
                const int32_t y_lo = std::max(0, sy - f_dst);
                const int32_t y_hi = std::min(native_h, sy + f_dst);
                for (int32_t gy = y_lo; gy < y_hi; ++gy) row_is_h[static_cast<size_t>(gy)] = 1;
            }
            for (int32_t sx_src = tile; sx_src < src_w; sx_src += tile) {
                const int32_t sx = sx_src * scale;
                const int32_t x_lo = std::max(0, sx - f_dst);
                const int32_t x_hi = std::min(native_w, sx + f_dst);
                for (int32_t gx = x_lo; gx < x_hi; ++gx) col_is_v[static_cast<size_t>(gx)] = 1;
            }
            row_to_h.assign(static_cast<size_t>(native_h), -1);
            row_to_v.assign(static_cast<size_t>(native_h), -1);
            col_to_v.assign(static_cast<size_t>(native_w), -1);
            for (int32_t gy = 0; gy < native_h; ++gy) {
                if (row_is_h[static_cast<size_t>(gy)]) {
                    row_to_h[static_cast<size_t>(gy)] = h_rows++;
                } else {
                    row_to_v[static_cast<size_t>(gy)] = non_h_rows++;
                }
            }
            for (int32_t gx = 0; gx < native_w; ++gx) {
                if (col_is_v[static_cast<size_t>(gx)]) {
                    col_to_v[static_cast<size_t>(gx)] = v_cols++;
                    v_col_x.push_back(gx);
                }
            }
        }

        // Use 2 concurrent Vulkan compute workers (matching ALH Pro / realesrgan-ncnn -j 1:2:2)
        // when the GPU exposes >=2 compute queues (e.g. RTX 5060 queueC=2) and >=2 tiles exist.
        // Fall back to 1 worker on OOM before stepping down tile size.
        int max_workers = 1;
#if NCNN_VULKAN && defined(_OPENMP)
        if (impl->vulkan_ready && impl->vkdev &&
            impl->blob_vkallocator2 && impl->staging_vkallocator2 &&
            jobs.size() >= 2 && (!is_deep_rrdb || !impl->rife_loaded)) {
            max_workers = 2;
        }
#endif
        for (int workers = max_workers; workers >= 1; --workers) {
            std::atomic<int32_t> pass_err{0};
            std::string err_msg;
            std::mutex err_mutex;
            std::mutex seam_mutex;
            std::vector<float> h_accum;
            std::vector<float> v_accum;
            if (use_feather && f_dst > 0) {
                if (h_rows > 0) h_accum.assign(static_cast<size_t>(h_rows) * native_w * 4, 0.0f);
                if (non_h_rows > 0 && v_cols > 0) {
                    v_accum.assign(static_cast<size_t>(non_h_rows) * v_cols * 4, 0.0f);
                }
            }

            auto weight_1d = [&](int32_t g, int32_t c0, int32_t c1, bool has_lo, bool has_hi) noexcept -> float {
                float w = 1.0f;
                if (has_lo) {
                    const int32_t k = g - (c0 - f_dst);
                    if (k < 0) return 0.0f;
                    if (k < 2 * f_dst) w *= ramp[static_cast<size_t>(k)];
                }
                if (has_hi) {
                    const int32_t k = (c1 + f_dst - 1) - g;
                    if (k < 0) return 0.0f;
                    if (k < 2 * f_dst) w *= ramp[static_cast<size_t>(k)];
                }
                return w;
            };

            auto run_tile = [&](size_t j_idx, int tid,
                                std::vector<uint8_t>& patch,
                                std::vector<uint8_t>& out_patch,
                                std::vector<float>& wx_buf) noexcept {
                if (pass_err.load(std::memory_order_relaxed) != 0) return;
                try {
                const TileJob& jb = jobs[j_idx];
                const int32_t tx = jb.tx, ty = jb.ty, x0 = jb.x0, y0 = jb.y0;
                const int32_t x1 = jb.x1, y1 = jb.y1;
                const int32_t tw = jb.tw, th = jb.th, in_w = jb.in_w, in_h = jb.in_h;

                patch.resize(static_cast<size_t>(in_w) * in_h * 3);
                for (int32_t py = 0; py < in_h; ++py) {
                    const int32_t sy = y0 + std::clamp(py - prepad, 0, th - 1);
                    const uint8_t* src_row = rgb_in + (static_cast<size_t>(sy) * src_w + x0) * 3;
                    uint8_t* dst_row = patch.data() + static_cast<size_t>(py) * in_w * 3;
                    for (int32_t px = 0; px < prepad; ++px) {
                        std::memcpy(dst_row + px * 3, src_row, 3);
                    }
                    std::memcpy(dst_row + prepad * 3, src_row, static_cast<size_t>(tw) * 3);
                    for (int32_t px = prepad + tw; px < in_w; ++px) {
                        std::memcpy(dst_row + px * 3, src_row + (tw - 1) * 3, 3);
                    }
                }

                ncnn::Mat in_mat = ncnn::Mat::from_pixels(patch.data(), ncnn::Mat::PIXEL_RGB, in_w, in_h);
                if (in_mat.empty() || in_mat.w != in_w || in_mat.h != in_h || in_mat.c != 3) {
                    std::lock_guard<std::mutex> lk(err_mutex);
                    err_msg = "Tile input allocation or shape failure";
                    pass_err.store(-10, std::memory_order_relaxed);
                    return;
                }
                in_mat.substract_mean_normalize(nullptr, norm_vals);

                ncnn::Extractor ex = net->create_extractor();
#if NCNN_VULKAN
                ncnn::VkAllocator* b_alloc = (tid == 1 && impl->blob_vkallocator2)
                    ? impl->blob_vkallocator2 : impl->blob_vkallocator;
                ncnn::VkAllocator* s_alloc = (tid == 1 && impl->staging_vkallocator2)
                    ? impl->staging_vkallocator2 : impl->staging_vkallocator;
                if (b_alloc) {
                    ex.set_blob_vkallocator(b_alloc);
                    ex.set_workspace_vkallocator(b_alloc);
                }
                if (s_alloc) ex.set_staging_vkallocator(s_alloc);
#else
                (void)tid;
#endif
                if (ex.input(input_blob, in_mat) != 0) {
                    std::lock_guard<std::mutex> lk(err_mutex);
                    err_msg = "ncnn extractor input failed";
                    pass_err.store(-7, std::memory_order_relaxed);
                    return;
                }
                ncnn::Mat out_mat;
                if (ex.extract(output_blob, out_mat) != 0) {
                    std::lock_guard<std::mutex> lk(err_mutex);
                    err_msg = "ncnn extractor extract failed (Vulkan VRAM exhausted at tile=" +
                              std::to_string(tile) + ")";
                    pass_err.store(-8, std::memory_order_relaxed);
                    return;
                }
                const int32_t expected_out_w = (in_w - 2 * prepad) * scale;
                const int32_t expected_out_h = (in_h - 2 * prepad) * scale;
                if (out_mat.empty() || out_mat.w != expected_out_w ||
                    out_mat.elempack != 1 || out_mat.elemsize != sizeof(float) ||
                    out_mat.h != expected_out_h || out_mat.c != 3) {
                    std::lock_guard<std::mutex> lk(err_mutex);
                    err_msg = "ncnn output tensor dimensions do not match declared model scale";
                    pass_err.store(-9, std::memory_order_relaxed);
                    return;
                }

                // FP16 NaN / Inf / overflow guard: re-run only the offending tile in FP32
                if (has_nonfinite_or_overflow(out_mat)) {
                    impl->fp16_nan_fallbacks.fetch_add(1, std::memory_order_relaxed);
                    bool recovered = false;
                    if (!already_fp32) {
                        ncnn::Net* fp32_net = ensure_fp32_fallback_net(impl, slot_kind, fp32_fallback_mutex);
                        if (fp32_net) {
                            ncnn::Mat in_fp32 = ncnn::Mat::from_pixels(patch.data(), ncnn::Mat::PIXEL_RGB, in_w, in_h);
                            if (!in_fp32.empty()) {
                                in_fp32.substract_mean_normalize(nullptr, norm_vals);
                                ncnn::Extractor ex32 = fp32_net->create_extractor();
#if NCNN_VULKAN
                                if (b_alloc) {
                                    ex32.set_blob_vkallocator(b_alloc);
                                    ex32.set_workspace_vkallocator(b_alloc);
                                }
                                if (s_alloc) ex32.set_staging_vkallocator(s_alloc);
#endif
                                ncnn::Mat out_fp32;
                                if (ex32.input(fp32_net->input_indexes()[0], in_fp32) == 0 &&
                                    ex32.extract(fp32_net->output_indexes()[0], out_fp32) == 0 &&
                                    !out_fp32.empty() && out_fp32.w == expected_out_w &&
                                    out_fp32.h == expected_out_h && out_fp32.c == 3 &&
                                    out_fp32.elempack == 1 && out_fp32.elemsize == sizeof(float) &&
                                    !has_nonfinite_or_overflow(out_fp32)) {
                                    out_mat = std::move(out_fp32);
                                    recovered = true;
                                }
                            }
                        }
                    }
                    if (!recovered) {
                        sanitize_nonfinite_mat(out_mat, patch.data(), in_w, prepad, scale);
                    }
                }

                if (scale > 1 && slot_residual_nearest) {
                    for (int q = 0; q < 3; ++q) {
                        float* plane = out_mat.channel(q);
                        for (int y = 0; y < expected_out_h; ++y) {
                            const auto row = static_cast<size_t>(prepad + y / scale) * in_w;
                            for (int x = 0; x < expected_out_w; ++x) {
                                const auto i = (row + prepad + x / scale) * 3 + q;
                                *plane = std::clamp(*plane + patch[i] / 255.0f, 0.0f, 1.0f);
                                ++plane;
                            }
                        }
                    }
                }
                out_mat.substract_mean_normalize(nullptr, denorm_vals);

                out_patch.resize(static_cast<size_t>(expected_out_w) * expected_out_h * 3);
                out_mat.to_pixels(out_patch.data(), ncnn::Mat::PIXEL_RGB);

                if (tile_downsample) {
                    const int32_t dst_x0 = static_cast<int32_t>(
                        (static_cast<int64_t>(tx) * native_w) / src_w);
                    const int32_t dst_y0 = static_cast<int32_t>(
                        (static_cast<int64_t>(ty) * native_h) / src_h);
                    const int32_t next_tx = std::min(src_w, tx + tile);
                    const int32_t next_ty = std::min(src_h, ty + tile);
                    const int32_t dst_x1 = static_cast<int32_t>(
                        (static_cast<int64_t>(next_tx) * native_w) / src_w);
                    const int32_t dst_y1 = static_cast<int32_t>(
                        (static_cast<int64_t>(next_ty) * native_h) / src_h);
                    const int32_t valid_patch_w = std::min(expected_out_w, tw * scale);
                    const int32_t valid_patch_h = std::min(expected_out_h, th * scale);
                    downsample_tile_lanczos3_rgb(
                        out_patch.data(),
                        expected_out_w,
                        valid_patch_w,
                        valid_patch_h,
                        x0 * scale,
                        y0 * scale,
                        ratio_x,
                        ratio_y,
                        native_out.data(),
                        native_w,
                        dst_x0,
                        dst_y0,
                        dst_x1,
                        dst_y1
                    );
                } else if (!use_feather || f_dst <= 0) {
                    const int32_t valid_x0 = (tx - x0) * scale;
                    const int32_t valid_y0 = (ty - y0) * scale;
                    const int32_t valid_w = std::min(tile, src_w - tx) * scale;
                    const int32_t valid_h = std::min(tile, src_h - ty) * scale;
                    if (valid_x0 + valid_w > expected_out_w || valid_y0 + valid_h > expected_out_h) {
                        std::lock_guard<std::mutex> lk(err_mutex);
                        err_msg = "Tile core exceeds measured upscaler output";
                        pass_err.store(-9, std::memory_order_relaxed);
                        return;
                    }
                    for (int32_t py = 0; py < valid_h; ++py) {
                        std::memcpy(
                            native_out.data() + (static_cast<size_t>(ty * scale + py) * native_w + tx * scale) * 3,
                            out_patch.data() + (static_cast<size_t>(valid_y0 + py) * expected_out_w + valid_x0) * 3,
                            static_cast<size_t>(valid_w) * 3
                        );
                    }
                } else {
                    const int32_t core_x0 = tx * scale;
                    const int32_t core_y0 = ty * scale;
                    const int32_t core_x1 = std::min(src_w, tx + tile) * scale;
                    const int32_t core_y1 = std::min(src_h, ty + tile) * scale;
                    const bool has_left = (tx > 0);
                    const bool has_right = (tx + tile < src_w);
                    const bool has_top = (ty > 0);
                    const bool has_bottom = (ty + tile < src_h);

                    const int32_t off_x = x0 * scale;
                    const int32_t off_y = y0 * scale;
                    const int32_t blend_x0 = has_left ? std::max(off_x, core_x0 - f_dst) : core_x0;
                    const int32_t blend_x1 = has_right ? std::min(x1 * scale, core_x1 + f_dst) : core_x1;
                    const int32_t blend_y0 = has_top ? std::max(off_y, core_y0 - f_dst) : core_y0;
                    const int32_t blend_y1 = has_bottom ? std::min(y1 * scale, core_y1 + f_dst) : core_y1;

                    if (blend_x0 < off_x || blend_y0 < off_y ||
                        blend_x1 - off_x > expected_out_w || blend_y1 - off_y > expected_out_h) {
                        std::lock_guard<std::mutex> lk(err_mutex);
                        err_msg = "Feathered tile region exceeds measured upscaler output";
                        pass_err.store(-9, std::memory_order_relaxed);
                        return;
                    }

                    const int32_t inner_x0 = has_left ? std::min(core_x1, core_x0 + f_dst) : core_x0;
                    const int32_t inner_x1 = has_right ? std::max(inner_x0, core_x1 - f_dst) : core_x1;
                    const int32_t inner_y0 = has_top ? std::min(core_y1, core_y0 + f_dst) : core_y0;
                    const int32_t inner_y1 = has_bottom ? std::max(inner_y0, core_y1 - f_dst) : core_y1;

                    // Lock-free direct memcpy for disjoint interior pixels
                    if (inner_x1 > inner_x0 && inner_y1 > inner_y0) {
                        const size_t inner_bytes = static_cast<size_t>(inner_x1 - inner_x0) * 3;
                        for (int32_t gy = inner_y0; gy < inner_y1; ++gy) {
                            std::memcpy(
                                native_out.data() + (static_cast<size_t>(gy) * native_w + inner_x0) * 3,
                                out_patch.data() + (static_cast<size_t>(gy - off_y) * expected_out_w + (inner_x0 - off_x)) * 3,
                                inner_bytes
                            );
                        }
                    }

                    // Precompute 1D horizontal feather weights for this tile's blend span
                    const int32_t bw = blend_x1 - blend_x0;
                    wx_buf.resize(static_cast<size_t>(bw));
                    for (int32_t i = 0; i < bw; ++i) {
                        wx_buf[static_cast<size_t>(i)] = weight_1d(blend_x0 + i, core_x0, core_x1, has_left, has_right);
                    }

                    // Accumulate only thin seam bands under mutex (typically <0.05ms per tile)
                    std::lock_guard<std::mutex> seam_lk(seam_mutex);
                    for (int32_t gy = blend_y0; gy < blend_y1; ++gy) {
                        const float wy = weight_1d(gy, core_y0, core_y1, has_top, has_bottom);
                        if (wy <= 0.0f) continue;
                        const uint8_t* prow = out_patch.data() + static_cast<size_t>(gy - off_y) * expected_out_w * 3;
                        const int32_t h_idx = row_to_h[static_cast<size_t>(gy)];
                        if (h_idx >= 0) {
                            float* hrow = h_accum.data() + static_cast<size_t>(h_idx) * native_w * 4;
                            for (int32_t gx = blend_x0; gx < blend_x1; ++gx) {
                                const float w = wy * wx_buf[static_cast<size_t>(gx - blend_x0)];
                                if (w <= 0.0f) continue;
                                const uint8_t* p = prow + static_cast<size_t>(gx - off_x) * 3;
                                float* a = hrow + static_cast<size_t>(gx) * 4;
                                a[0] += static_cast<float>(p[0]) * w;
                                a[1] += static_cast<float>(p[1]) * w;
                                a[2] += static_cast<float>(p[2]) * w;
                                a[3] += w;
                            }
                        } else if (v_cols > 0) {
                            const int32_t v_idx = row_to_v[static_cast<size_t>(gy)];
                            float* vrow = v_accum.data() + static_cast<size_t>(v_idx) * v_cols * 4;
                            const auto accum_range = [&](int32_t rx0, int32_t rx1) {
                                for (int32_t gx = rx0; gx < rx1; ++gx) {
                                    const int32_t vc = col_to_v[static_cast<size_t>(gx)];
                                    if (vc < 0) continue;
                                    const float w = wy * wx_buf[static_cast<size_t>(gx - blend_x0)];
                                    if (w <= 0.0f) continue;
                                    const uint8_t* p = prow + static_cast<size_t>(gx - off_x) * 3;
                                    float* a = vrow + static_cast<size_t>(vc) * 4;
                                    a[0] += static_cast<float>(p[0]) * w;
                                    a[1] += static_cast<float>(p[1]) * w;
                                    a[2] += static_cast<float>(p[2]) * w;
                                    a[3] += w;
                                }
                            };
                            if (inner_x0 > blend_x0) accum_range(blend_x0, inner_x0);
                            if (blend_x1 > inner_x1) accum_range(inner_x1, blend_x1);
                        }
                    }
                }
                } catch (const std::bad_alloc&) {
                    std::lock_guard<std::mutex> lk(err_mutex);
                    err_msg = "Out of memory during tiled Vulkan inference";
                    pass_err.store(-10, std::memory_order_relaxed);
                } catch (const std::exception& e) {
                    std::lock_guard<std::mutex> lk(err_mutex);
                    err_msg = e.what();
                    pass_err.store(-11, std::memory_order_relaxed);
                } catch (...) {
                    std::lock_guard<std::mutex> lk(err_mutex);
                    err_msg = "Unexpected exception during tiled Vulkan inference";
                    pass_err.store(-11, std::memory_order_relaxed);
                }
            };

#if defined(_OPENMP)
            if (workers == 2) {
                #pragma omp parallel num_threads(2)
                {
                    const int tid = omp_get_thread_num();
                    std::vector<uint8_t> patch;
                    std::vector<uint8_t> out_patch;
                    std::vector<float> wx_buf;
                    #pragma omp for schedule(dynamic, 1)
                    for (int64_t j = 0; j < static_cast<int64_t>(jobs.size()); ++j) {
                        run_tile(static_cast<size_t>(j), tid, patch, out_patch, wx_buf);
                    }
                }
            } else
#endif
            {
                std::vector<uint8_t> patch;
                std::vector<uint8_t> out_patch;
                std::vector<float> wx_buf;
                for (size_t j = 0; j < jobs.size(); ++j) {
                    run_tile(j, 0, patch, out_patch, wx_buf);
                    if (pass_err.load(std::memory_order_relaxed) != 0) break;
                }
            }

            const int32_t rc = pass_err.load(std::memory_order_relaxed);
            if (rc == 0) {
                // Finalize normalized feathered seam strips into native_out
                if (use_feather && f_dst > 0) {
                    #pragma omp parallel for schedule(static)
                    for (int32_t gy = 0; gy < native_h; ++gy) {
                        uint8_t* dst_row = native_out.data() + static_cast<size_t>(gy) * native_w * 3;
                        const int32_t h_idx = row_to_h[static_cast<size_t>(gy)];
                        if (h_idx >= 0) {
                            const float* hrow = h_accum.data() + static_cast<size_t>(h_idx) * native_w * 4;
                            for (int32_t gx = 0; gx < native_w; ++gx) {
                                const float* a = hrow + static_cast<size_t>(gx) * 4;
                                if (a[3] > 1e-6f) {
                                    const float inv = 1.0f / a[3];
                                    uint8_t* out = dst_row + static_cast<size_t>(gx) * 3;
                                    out[0] = static_cast<uint8_t>(std::clamp(a[0] * inv + 0.5f, 0.0f, 255.0f));
                                    out[1] = static_cast<uint8_t>(std::clamp(a[1] * inv + 0.5f, 0.0f, 255.0f));
                                    out[2] = static_cast<uint8_t>(std::clamp(a[2] * inv + 0.5f, 0.0f, 255.0f));
                                }
                            }
                        } else if (v_cols > 0) {
                            const int32_t v_idx = row_to_v[static_cast<size_t>(gy)];
                            const float* vrow = v_accum.data() + static_cast<size_t>(v_idx) * v_cols * 4;
                            for (int32_t vc = 0; vc < v_cols; ++vc) {
                                const float* a = vrow + static_cast<size_t>(vc) * 4;
                                if (a[3] > 1e-6f) {
                                    const float inv = 1.0f / a[3];
                                    uint8_t* out = dst_row + static_cast<size_t>(v_col_x[static_cast<size_t>(vc)]) * 3;
                                    out[0] = static_cast<uint8_t>(std::clamp(a[0] * inv + 0.5f, 0.0f, 255.0f));
                                    out[1] = static_cast<uint8_t>(std::clamp(a[1] * inv + 0.5f, 0.0f, 255.0f));
                                    out[2] = static_cast<uint8_t>(std::clamp(a[2] * inv + 0.5f, 0.0f, 255.0f));
                                }
                            }
                        }
                    }
                }
                impl->tile_size = tile;
                return 0;
            }
            if (!err_msg.empty()) lumina::set_last_error(err_msg);
            last_err_code = rc;
            // All Extractor/Mat locals have now unwound; safe to clear Vulkan caches.
            impl->clear_vk_caches();
            if (rc == -9 || rc == -10) return rc;
        }
    }
    return last_err_code != 0 ? last_err_code : -8;
}
#endif

// Reporting an exception must not allocate across the FFI boundary.
static void report_ffi_error(const char* message) noexcept {
    try {
        lumina::set_last_error(message);
    } catch (...) {
        // Even the error string can fail to allocate.
    }
}

extern "C" {

LUMINA_API int32_t lumina_load_demoire(
    LuminaEngine* engine,
    const char* param_path,
    const char* bin_path
) try {
    if (!engine || !param_path || !bin_path) {
        lumina::set_last_error("Invalid arguments to lumina_load_demoire");
        return -1;
    }
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);

#if LUMINA_HAS_NCNN
    auto net = std::make_unique<ncnn::Net>();
    impl->configure_net_opt(net.get(), true);

    if (net->load_param(param_path) != 0) {
        lumina::set_last_error(std::string("Failed to load ncnn demoire param: ") + param_path);
        return -2;
    }
    if (net->load_model(bin_path) != 0) {
        lumina::set_last_error(std::string("Failed to load ncnn demoire bin: ") + bin_path);
        return -3;
    }

    impl->demoire_net = std::move(net);
    impl->demoire_fp32_net.reset();
    impl->demoire_param_path = param_path;
    impl->demoire_bin_path = bin_path;
    impl->demoire_forced_fp32 = false;
    impl->texture_width = 0;
#if NCNN_VULKAN
    impl->vk_texture_field.release();
    impl->vk_texture_w = 0;
    impl->vk_texture_h = 0;
#endif
    impl->demoire_loaded = true;
    return 0;
#else
    lumina::set_last_error("Built without ncnn backend");
    impl->demoire_loaded = false;
    return 1;
#endif
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_load_demoire");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_load_demoire");
    return -11;
}

LUMINA_API int32_t lumina_demoire_neural_frame(
    LuminaEngine* engine,
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    uint8_t* dst_pixels
) try {
    if (!engine || !src_pixels || !dst_pixels || width <= 0 || height <= 0 ||
        width > 16384 || height > 16384 || (channels != 3 && channels != 4)) {
        lumina::set_last_error("Invalid arguments to lumina_demoire_neural_frame");
        return -1;
    }
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);

#if LUMINA_HAS_NCNN
    if (!impl->demoire_loaded || !impl->demoire_net) {
        lumina::set_last_error("1x neural demoire model is not loaded");
        return -2;
    }
    try {
        const size_t npx = static_cast<size_t>(width) * height;
        std::vector<uint8_t> rgb_in(npx * 3);
        if (channels == 3) {
            std::memcpy(rgb_in.data(), src_pixels, rgb_in.size());
        } else {
            #pragma omp parallel for schedule(static)
            for (int64_t i = 0; i < static_cast<int64_t>(npx); ++i) {
                rgb_in[i * 3 + 0] = src_pixels[i * 4 + 0];
                rgb_in[i * 3 + 1] = src_pixels[i * 4 + 1];
                rgb_in[i * 3 + 2] = src_pixels[i * 4 + 2];
            }
        }

        std::vector<uint8_t> rgb_out;
        const int32_t rc = run_tiled_ncnn_rgb(
            impl, impl->demoire_net.get(), 1, UpscalerNetSlot::kDemoire, rgb_in.data(), width, height, rgb_out
        );
        if (rc != 0) return rc;

        if (channels == 3) {
            std::memcpy(dst_pixels, rgb_out.data(), rgb_out.size());
        } else {
            #pragma omp parallel for schedule(static)
            for (int64_t i = 0; i < static_cast<int64_t>(npx); ++i) {
                dst_pixels[i * 4 + 0] = rgb_out[i * 3 + 0];
                dst_pixels[i * 4 + 1] = rgb_out[i * 3 + 1];
                dst_pixels[i * 4 + 2] = rgb_out[i * 3 + 2];
                dst_pixels[i * 4 + 3] = src_pixels[i * 4 + 3];
            }
        }
        return 0;
    } catch (...) {
        impl->clear_vk_caches();
        throw;
    }
#else
    (void)impl;
    lumina::set_last_error("Built without ncnn backend");
    return -2;
#endif
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_demoire_neural_frame");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_demoire_neural_frame");
    return -11;
}

LUMINA_API int32_t lumina_load_upscaler(
    LuminaEngine* engine,
    const char* param_path,
    const char* bin_path,
    int32_t native_scale
) try {
    if (!engine || !param_path || !bin_path) {
        lumina::set_last_error("Invalid arguments to lumina_load_upscaler");
        return -1;
    }
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);

#if LUMINA_HAS_NCNN
    auto net = std::make_unique<ncnn::Net>();
    impl->configure_net_opt(net.get(), true);

    if (net->load_param(param_path) != 0) {
        lumina::set_last_error(std::string("Failed to load ncnn param: ") + param_path);
        return -2;
    }
    if (net->load_model(bin_path) != 0) {
        lumina::set_last_error(std::string("Failed to load ncnn bin: ") + bin_path);
        return -3;
    }

    const int32_t scale = native_scale > 0 ? native_scale : 4;
    if (scale > 4 || net->input_indexes().empty() || net->output_indexes().empty()) {
        lumina::set_last_error("Invalid upscaler scale or graph");
        return -4;
    }
    // Probe the loaded graph, independent of its filename. Valid convolutions
    // consume a symmetric input halo. Never accept a fractional or asymmetric crop.
    constexpr int probe_size = 64;
    auto run_probe = [&](ncnn::Net* target_net, ncnn::Mat& out_result) -> int32_t {
        ncnn::Mat probe(probe_size, probe_size, 3);
        if (probe.empty()) {
            lumina::set_last_error("Upscaler probe allocation failed");
            return -10;
        }
        probe.fill(0.5f);
        ncnn::Extractor ex = target_net->create_extractor();
        if (ex.input(target_net->input_indexes()[0], probe) != 0 ||
            ex.extract(target_net->output_indexes()[0], out_result) != 0 || out_result.empty() ||
            out_result.elempack != 1 || out_result.elemsize != sizeof(float) ||
            out_result.c != 3 || out_result.w != out_result.h || out_result.w <= 0) {
            lumina::set_last_error("Upscaler geometry probe failed");
            return -8;
        }
        return 0;
    };

    ncnn::Mat result;
    const int32_t probe_rc = run_probe(net.get(), result);
    if (probe_rc != 0) return probe_rc;

    bool forced_fp32 = false;
    if (has_nonfinite_or_overflow(result)) {
        impl->fp16_nan_fallbacks.fetch_add(1, std::memory_order_relaxed);
        if (impl->use_fp16) {
            auto net32 = std::make_unique<ncnn::Net>();
            impl->configure_net_opt(net32.get(), /*allow_coop_matrix=*/false, /*force_fp32=*/true);
            if (net32->load_param(param_path) == 0 && net32->load_model(bin_path) == 0 &&
                !net32->input_indexes().empty() && !net32->output_indexes().empty()) {
                ncnn::Mat result32;
                if (run_probe(net32.get(), result32) == 0 && !has_nonfinite_or_overflow(result32)) {
                    net = std::move(net32);
                    result = std::move(result32);
                    forced_fp32 = true;
                }
            }
        }
        if (!forced_fp32) {
            lumina::set_last_error("Upscaler probe produced non-finite output even in FP32");
            return -8;
        }
    }

    const int shrink = probe_size * scale - result.w;
    if (shrink < 0 || shrink % (2 * scale) != 0) {
        lumina::set_last_error("Invalid upscaler shrink or declared scale");
        return -9;
    }
    float center_mean = 0.0f;
    for (int q = 0; q < 3; ++q) {
        const float* plane = result.channel(q);
        center_mean += plane[(result.h / 2) * result.w + result.w / 2] / 3.0f;
    }
    impl->upscaler_residual_nearest = scale > 1 && std::abs(center_mean) < 0.1f;
    impl->upscaler_net = std::move(net);
    impl->upscaler_fp32_net.reset();
    impl->upscaler_blend_net.reset();
    impl->upscaler_blend_fp32_net.reset();
    impl->upscaler_blended_bin.clear();
    impl->upscaler_blend_mode = 0;
    impl->upscaler_blend_alpha = 0.0f;
    impl->upscaler_blend_scale = 0;
    impl->upscaler_blend_param_path.clear();
    impl->upscaler_blend_bin_path.clear();
    impl->upscaler_param_path = param_path;
    impl->upscaler_bin_path = bin_path;
    impl->upscaler_forced_fp32 = forced_fp32;
    impl->upscaler_native_scale = scale;
    impl->upscaler_prepad = shrink / (2 * scale);
    // CUNet's second encoder downsamples twice after the first upsample.
    impl->upscaler_align = shrink == 0 ? 1 : (scale == 3 ? 4 : 2);
    impl->texture_width = 0;
#if NCNN_VULKAN
    impl->vk_texture_field.release();
    impl->vk_texture_w = 0;
    impl->vk_texture_h = 0;
#endif
    impl->upscaler_loaded = true;
    return 0;
#else
    (void)native_scale;
    lumina::set_last_error("Built without ncnn backend; using Lanczos3 fallback");
    impl->upscaler_native_scale = native_scale > 0 ? native_scale : 4;
    impl->upscaler_loaded = false;
    return 1;
#endif
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_load_upscaler");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_load_upscaler");
    return -11;
}

LUMINA_API int32_t lumina_set_upscaler_tta(LuminaEngine* engine, int32_t mode) {
    if (!engine) {
        lumina::set_last_error("Invalid engine pointer in lumina_set_upscaler_tta");
        return -1;
    }
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);
    if (mode >= 8) impl->upscaler_tta_mode = 8;
    else if (mode >= 4) impl->upscaler_tta_mode = 4;
    else if (mode >= 2) impl->upscaler_tta_mode = 2;
    else impl->upscaler_tta_mode = 0;
    return 0;
}

LUMINA_API int32_t lumina_load_upscaler_blended(
    LuminaEngine* engine,
    const char* param_a,
    const char* bin_a,
    int32_t scale_a,
    const char* param_b,
    const char* bin_b,
    int32_t scale_b,
    float blend_alpha,
    int32_t* out_blend_mode
) try {
    if (out_blend_mode) *out_blend_mode = 0;
    if (!engine || !param_a || !bin_a || !param_b || !bin_b) {
        lumina::set_last_error("Invalid arguments to lumina_load_upscaler_blended");
        return -1;
    }
    const float alpha = std::clamp(blend_alpha, 0.0f, 1.0f);
    if (alpha <= 0.001f) {
        return lumina_load_upscaler(engine, param_a, bin_a, scale_a);
    }
    if (alpha >= 0.999f) {
        return lumina_load_upscaler(engine, param_b, bin_b, scale_b);
    }

    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);

#if LUMINA_HAS_NCNN
    const int32_t sa = scale_a > 0 ? scale_a : 4;
    const int32_t sb = scale_b > 0 ? scale_b : 4;
    if (sa > 4 || sb > 4) {
        lumina::set_last_error("Invalid upscaler scale in lumina_load_upscaler_blended");
        return -4;
    }

    auto load_and_probe = [&](const char* p_path,
                              const char* b_path,
                              const std::vector<uint8_t>* mem_bin,
                              int32_t scale,
                              std::unique_ptr<ncnn::Net>& out_net,
                              bool& out_forced_fp32,
                              int32_t& out_prepad,
                              int32_t& out_align,
                              bool& out_residual_nearest) -> int32_t {
        auto load_one = [&](bool force_fp32, std::unique_ptr<ncnn::Net>& dst) -> int32_t {
            auto net = std::make_unique<ncnn::Net>();
            impl->configure_net_opt(net.get(), /*allow_coop_matrix=*/!force_fp32, force_fp32);
            if (net->load_param(p_path) != 0) return -2;
            if (mem_bin) {
                const unsigned char* ptr = mem_bin->data();
                ncnn::DataReaderFromMemory dr(ptr, mem_bin->size());
                if (net->load_model(dr) != 0) return -3;
            } else {
                if (net->load_model(b_path) != 0) return -3;
            }
            if (net->input_indexes().empty() || net->output_indexes().empty()) return -4;
            dst = std::move(net);
            return 0;
        };

        constexpr int probe_size = 64;
        auto run_probe = [&](ncnn::Net* target_net, ncnn::Mat& out_result) -> int32_t {
            ncnn::Mat probe(probe_size, probe_size, 3);
            if (probe.empty()) return -10;
            probe.fill(0.5f);
            ncnn::Extractor ex = target_net->create_extractor();
            if (ex.input(target_net->input_indexes()[0], probe) != 0 ||
                ex.extract(target_net->output_indexes()[0], out_result) != 0 || out_result.empty() ||
                out_result.elempack != 1 || out_result.elemsize != sizeof(float) ||
                out_result.c != 3 || out_result.w != out_result.h || out_result.w <= 0) {
                return -8;
            }
            return 0;
        };

        std::unique_ptr<ncnn::Net> net;
        const int32_t lrc = load_one(false, net);
        if (lrc != 0) return lrc;

        ncnn::Mat result;
        const int32_t prc = run_probe(net.get(), result);
        if (prc != 0) return prc;

        bool forced_fp32 = false;
        if (has_nonfinite_or_overflow(result)) {
            impl->fp16_nan_fallbacks.fetch_add(1, std::memory_order_relaxed);
            if (impl->use_fp16) {
                std::unique_ptr<ncnn::Net> net32;
                if (load_one(true, net32) == 0) {
                    ncnn::Mat result32;
                    if (run_probe(net32.get(), result32) == 0 && !has_nonfinite_or_overflow(result32)) {
                        net = std::move(net32);
                        result = std::move(result32);
                        forced_fp32 = true;
                    }
                }
            }
            if (!forced_fp32) return -8;
        }

        const int shrink = probe_size * scale - result.w;
        if (shrink < 0 || shrink % (2 * scale) != 0) return -9;
        float center_mean = 0.0f;
        for (int q = 0; q < 3; ++q) {
            const float* plane = result.channel(q);
            center_mean += plane[(result.h / 2) * result.w + result.w / 2] / 3.0f;
        }
        out_residual_nearest = scale > 1 && std::abs(center_mean) < 0.1f;
        out_prepad = shrink / (2 * scale);
        out_align = shrink == 0 ? 1 : (scale == 3 ? 4 : 2);
        out_forced_fp32 = forced_fp32;
        out_net = std::move(net);
        return 0;
    };

    // Fast path 1: True in-memory weight-space linear interpolation (1x single-pass GPU speed)
    if (sa == sb) {
        std::vector<uint8_t> blended_bin;
        if (try_blend_ncnn_bins_in_memory(param_a, bin_a, param_b, bin_b, alpha, blended_bin)) {
            std::unique_ptr<ncnn::Net> net;
            bool forced_fp32 = false, res_nearest = false;
            int32_t prepad = 0, align = 1;
            const int32_t rc = load_and_probe(
                param_a, nullptr, &blended_bin, sa,
                net, forced_fp32, prepad, align, res_nearest
            );
            if (rc == 0) {
                impl->upscaler_net = std::move(net);
                impl->upscaler_fp32_net.reset();
                impl->upscaler_blend_net.reset();
                impl->upscaler_blend_fp32_net.reset();
                impl->upscaler_blended_bin = std::move(blended_bin);
                impl->upscaler_param_path = param_a;
                impl->upscaler_bin_path = bin_a;
                impl->upscaler_forced_fp32 = forced_fp32;
                impl->upscaler_native_scale = sa;
                impl->upscaler_prepad = prepad;
                impl->upscaler_align = align;
                impl->upscaler_residual_nearest = res_nearest;
                impl->upscaler_blend_mode = 1;
                impl->upscaler_blend_alpha = alpha;
                impl->upscaler_blend_scale = 0;
                impl->upscaler_blend_param_path.clear();
                impl->upscaler_blend_bin_path.clear();
                impl->texture_width = 0;
#if NCNN_VULKAN
                impl->vk_texture_field.release();
                impl->vk_texture_w = 0;
                impl->vk_texture_h = 0;
#endif
                impl->upscaler_loaded = true;
                if (out_blend_mode) *out_blend_mode = 1;
                return 0;
            }
        }
    }

    // Path 2: Cross-architecture / cross-scale dual-model output-space blend
    std::unique_ptr<ncnn::Net> net_a, net_b;
    bool fp32_a = false, fp32_b = false;
    bool res_a = false, res_b = false;
    int32_t prepad_a = 0, align_a = 1, prepad_b = 0, align_b = 1;

    const int32_t rca = load_and_probe(param_a, bin_a, nullptr, sa, net_a, fp32_a, prepad_a, align_a, res_a);
    if (rca != 0) {
        lumina::set_last_error(std::string("Failed to load primary blend model: ") + param_a);
        return rca;
    }
    const int32_t rcb = load_and_probe(param_b, bin_b, nullptr, sb, net_b, fp32_b, prepad_b, align_b, res_b);
    if (rcb != 0) {
        lumina::set_last_error(std::string("Failed to load secondary blend model: ") + param_b);
        return rcb;
    }

    impl->upscaler_net = std::move(net_a);
    impl->upscaler_fp32_net.reset();
    impl->upscaler_blended_bin.clear();
    impl->upscaler_param_path = param_a;
    impl->upscaler_bin_path = bin_a;
    impl->upscaler_forced_fp32 = fp32_a;
    impl->upscaler_native_scale = sa;
    impl->upscaler_prepad = prepad_a;
    impl->upscaler_align = align_a;
    impl->upscaler_residual_nearest = res_a;

    impl->upscaler_blend_net = std::move(net_b);
    impl->upscaler_blend_fp32_net.reset();
    impl->upscaler_blend_param_path = param_b;
    impl->upscaler_blend_bin_path = bin_b;
    impl->upscaler_blend_forced_fp32 = fp32_b;
    impl->upscaler_blend_scale = sb;
    impl->upscaler_blend_prepad = prepad_b;
    impl->upscaler_blend_align = align_b;
    impl->upscaler_blend_residual_nearest = res_b;

    impl->upscaler_blend_mode = 2;
    impl->upscaler_blend_alpha = alpha;
    impl->texture_width = 0;
#if NCNN_VULKAN
    impl->vk_texture_field.release();
    impl->vk_texture_w = 0;
    impl->vk_texture_h = 0;
#endif
    impl->upscaler_loaded = true;
    if (out_blend_mode) *out_blend_mode = 2;
    return 0;
#else
    (void)scale_a; (void)scale_b;
    lumina::set_last_error("Built without ncnn backend");
    return 1;
#endif
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_load_upscaler_blended");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_load_upscaler_blended");
    return -11;
}

// Recover signed luminance detail missing from the SR result. Only the
// cleaned source may guide reconstruction; never restore pre-filter moire.
static void restore_texture(lumina::EngineImpl& engine, const uint8_t* src,
    int w, int h, uint8_t* dst, int dw, int dh, int ch, const LuminaPostV2& cfg) {
    const float ai = std::clamp(cfg.reconstruction, 0.f, 1.f);
    const float keep = std::clamp(cfg.texture, 0.f, 1.f);
    if (!std::isfinite(ai) || !std::isfinite(keep) || (ai >= 1.f && keep <= 0.f)) {
        engine.texture_width = 0;
        return;
    }
    const size_t count = static_cast<size_t>(w) * h;
    auto& field = engine.texture_field;
    const bool reuse = cfg.temporal && engine.texture_width == w && field.size() == count;
    const bool pair = dw % w == 0 && dh % h == 0 && dw / w % 2 == 0 && dh / h % 2 == 0;
    field.resize(count);
    engine.texture_width = cfg.temporal ? w : 0;
    const auto luma = [](const uint8_t* p) {
        return (54 * p[0] + 183 * p[1] + 19 * p[2]) * (1.f / 256.f);
    };
    const auto sample = [&](int x, int y) {
        return luma(src + (static_cast<size_t>(std::clamp(y, 0, h - 1)) * w +
            std::clamp(x, 0, w - 1)) * 3);
    };
    #pragma omp parallel for schedule(static)
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < w; ++x) {
            const size_t i = static_cast<size_t>(y) * w + x;
            const float center = sample(x, y);
            const float fine = center - .25f * (sample(x-1,y) + sample(x+1,y) +
                sample(x,y-1) + sample(x,y+1));
            const float mid = center - .25f * (sample(x-2,y) + sample(x+2,y) +
                sample(x,y-2) + sample(x,y+2));
            const int xx = static_cast<int>((2LL*x+1)*dw/(2*w));
            const int yy = static_cast<int>((2LL*y+1)*dh/(2*h));
            const auto* q = dst + (static_cast<size_t>(yy) * dw + xx) * ch;
            // Average the center samples for even scales to avoid a half-pixel bias.
            const float estimate = pair ? .25f * (luma(q) + luma(q - ch) +
                luma(q - dw * ch) + luma(q - (dw + 1) * ch)) : luma(q);
            const float delta = center - estimate;
            const float band = .7f * fine + .3f * mid;
            const float mask = std::clamp((std::abs(band)-1.5f)*.25f,0.f,1.f) *
                std::clamp((64.f-std::abs(fine))/32.f,0.f,1.f);
            // Restore only missing frequencies. If the model already sharpened
            // this band, adding it a second time would create ringing.
            const float residual = band * delta > 0.f
                ? std::copysign(std::min(std::abs(delta) * 1.65f,
                    .65f * std::abs(band) + .85f * std::abs(delta)), delta)
                : 0.f;
            float correction = mask * std::clamp(residual, -18.f, 18.f);
            // Stabilize static detail only; reject changes in both signal and residual.
            if (reuse && std::abs(center-field[i].luma) < 3.f &&
                std::abs(correction-field[i].correction) < 4.f) {
                correction += .4f * (field[i].correction - correction);
            }
            field[i] = {center, correction};
        }
    }
    struct Tap { int lo, hi; float t; };
    const auto tap = [](int x, int n, int target) {
        const float p = std::clamp((static_cast<float>(x)+.5f)*static_cast<float>(n) /
            static_cast<float>(target)-.5f,0.f,static_cast<float>(n-1));
        const int left = static_cast<int>(p);
        return Tap{left,std::min(left+1,n-1),p-static_cast<float>(left)};
    };
    std::vector<Tap> xt(dw);
    for (int x=0; x<dw; ++x) xt[x]=tap(x,w,dw);
    const bool blend_ai = ai < 0.9999f;
    #pragma omp parallel for schedule(static)
    for (int y=0; y<dh; ++y) {
        const auto v=tap(y,h,dh);
        const float vt = v.t;
        const size_t row_lo = static_cast<size_t>(v.lo) * w;
        const size_t row_hi = static_cast<size_t>(v.hi) * w;
        const auto* f_lo = field.data() + row_lo;
        const auto* f_hi = field.data() + row_hi;
        const uint8_t* s_lo = src + row_lo * 3;
        const uint8_t* s_hi = src + row_hi * 3;
        uint8_t* dst_row = dst + static_cast<size_t>(y) * dw * ch;
        for (int x=0; x<dw; ++x) {
            const auto u = xt[x];
            const int ulo = u.lo, uhi = u.hi;
            const float ut = u.t;
            const float top_c = f_lo[ulo].correction + (f_lo[uhi].correction - f_lo[ulo].correction) * ut;
            const float bot_c = f_hi[ulo].correction + (f_hi[uhi].correction - f_hi[ulo].correction) * ut;
            const float add = keep * (top_c + (bot_c - top_c) * vt);
            uint8_t* out = dst_row + static_cast<size_t>(x) * ch;
            if (blend_ai) {
                const uint8_t* p0 = s_lo + ulo * 3;
                const uint8_t* p1 = s_lo + uhi * 3;
                const uint8_t* p2 = s_hi + ulo * 3;
                const uint8_t* p3 = s_hi + uhi * 3;
                const float t0 = p0[0] + (p1[0] - p0[0]) * ut;
                const float b0 = p2[0] + (p3[0] - p2[0]) * ut;
                const float base0 = t0 + (b0 - t0) * vt;
                const float t1 = p0[1] + (p1[1] - p0[1]) * ut;
                const float b1 = p2[1] + (p3[1] - p2[1]) * ut;
                const float base1 = t1 + (b1 - t1) * vt;
                const float t2 = p0[2] + (p1[2] - p0[2]) * ut;
                const float b2 = p2[2] + (p3[2] - p2[2]) * ut;
                const float base2 = t2 + (b2 - t2) * vt;
                out[0] = static_cast<uint8_t>(std::clamp(base0 + (out[0] - base0) * ai + add + .5f, 0.f, 255.f));
                out[1] = static_cast<uint8_t>(std::clamp(base1 + (out[1] - base1) * ai + add + .5f, 0.f, 255.f));
                out[2] = static_cast<uint8_t>(std::clamp(base2 + (out[2] - base2) * ai + add + .5f, 0.f, 255.f));
            } else {
                out[0] = static_cast<uint8_t>(std::clamp(out[0] + add + .5f, 0.f, 255.f));
                out[1] = static_cast<uint8_t>(std::clamp(out[1] + add + .5f, 0.f, 255.f));
                out[2] = static_cast<uint8_t>(std::clamp(out[2] + add + .5f, 0.f, 255.f));
            }
        }
    }
}

#if LUMINA_HAS_NCNN
static void apply_d4_forward_rgb(
    const uint8_t* src,
    int32_t w,
    int32_t h,
    int32_t k,
    std::vector<uint8_t>& dst,
    int32_t& out_w,
    int32_t& out_h
) {
    out_w = (k < 4) ? w : h;
    out_h = (k < 4) ? h : w;
    dst.resize(static_cast<size_t>(out_w) * out_h * 3);
    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < out_h; ++y) {
        uint8_t* drow = dst.data() + static_cast<size_t>(y) * out_w * 3;
        for (int32_t x = 0; x < out_w; ++x) {
            int32_t sx = x, sy = y;
            switch (k) {
                case 0: sx = x; sy = y; break;
                case 1: sx = w - 1 - x; sy = y; break;
                case 2: sx = x; sy = h - 1 - y; break;
                case 3: sx = w - 1 - x; sy = h - 1 - y; break;
                case 4: sx = y; sy = x; break;
                case 5: sx = y; sy = h - 1 - x; break;
                case 6: sx = w - 1 - y; sy = x; break;
                default: sx = w - 1 - y; sy = h - 1 - x; break;
            }
            const uint8_t* s = src + (static_cast<size_t>(sy) * w + sx) * 3;
            uint8_t* d = drow + static_cast<size_t>(x) * 3;
            d[0] = s[0];
            d[1] = s[1];
            d[2] = s[2];
        }
    }
}

static void accumulate_d4_inverse_rgb(
    const uint8_t* pass_out,
    int32_t pw,
    int32_t k,
    std::vector<uint16_t>& accum,
    int32_t orig_w,
    int32_t orig_h
) {
    #pragma omp parallel for schedule(static)
    for (int32_t oy = 0; oy < orig_h; ++oy) {
        uint16_t* arow = accum.data() + static_cast<size_t>(oy) * orig_w * 3;
        for (int32_t ox = 0; ox < orig_w; ++ox) {
            int32_t px = ox, py = oy;
            switch (k) {
                case 0: px = ox; py = oy; break;
                case 1: px = orig_w - 1 - ox; py = oy; break;
                case 2: px = ox; py = orig_h - 1 - oy; break;
                case 3: px = orig_w - 1 - ox; py = orig_h - 1 - oy; break;
                case 4: px = oy; py = ox; break;
                case 5: px = orig_h - 1 - oy; py = ox; break;
                case 6: px = oy; py = orig_w - 1 - ox; break;
                default: px = orig_h - 1 - oy; py = orig_w - 1 - ox; break;
            }
            const uint8_t* s = pass_out + (static_cast<size_t>(py) * pw + px) * 3;
            uint16_t* a = arow + static_cast<size_t>(ox) * 3;
            a[0] = static_cast<uint16_t>(a[0] + s[0]);
            a[1] = static_cast<uint16_t>(a[1] + s[1]);
            a[2] = static_cast<uint16_t>(a[2] + s[2]);
        }
    }
}

static int32_t run_upscaler_single_orientation_rgb(
    lumina::EngineImpl* impl,
    const uint8_t* rgb_in,
    int32_t src_w,
    int32_t src_h,
    std::vector<uint8_t>& native_out
) {
    const int32_t scale = impl->upscaler_native_scale;
    const int32_t rc_a = run_tiled_ncnn_rgb(
        impl, impl->upscaler_net.get(), scale, UpscalerNetSlot::kUpscaler,
        rgb_in, src_w, src_h, native_out
    );
    if (rc_a != 0) return rc_a;

    if (impl->upscaler_blend_mode == 2 && impl->upscaler_blend_net) {
        std::vector<uint8_t> out_b;
        const int32_t scale_b = impl->upscaler_blend_scale;
        const int32_t rc_b = run_tiled_ncnn_rgb(
            impl, impl->upscaler_blend_net.get(), scale_b, UpscalerNetSlot::kBlendSecondary,
            rgb_in, src_w, src_h, out_b
        );
        if (rc_b != 0) return rc_b;

        const int32_t nw = src_w * scale;
        const int32_t nh = src_h * scale;
        const uint8_t* b_ptr = out_b.data();
        std::vector<uint8_t> b_resized;
        if (scale_b != scale) {
            b_resized.resize(static_cast<size_t>(nw) * nh * 3);
            lumina::lanczos3_resize_rgba_or_rgb(
                out_b.data(), src_w * scale_b, src_h * scale_b, 3,
                b_resized.data(), nw, nh
            );
            b_ptr = b_resized.data();
        }
        const float alpha = std::clamp(impl->upscaler_blend_alpha, 0.0f, 1.0f);
        const float inv_alpha = 1.0f - alpha;
        const int64_t total = static_cast<int64_t>(native_out.size());
        uint8_t* dst = native_out.data();
        #pragma omp parallel for schedule(static)
        for (int64_t i = 0; i < total; ++i) {
            const float v = inv_alpha * static_cast<float>(dst[i]) + alpha * static_cast<float>(b_ptr[i]);
            dst[i] = static_cast<uint8_t>(std::clamp(v + 0.5f, 0.0f, 255.0f));
        }
    }
    return 0;
}

static int32_t run_upscaler_with_tta_rgb(
    lumina::EngineImpl* impl,
    const uint8_t* rgb_in,
    int32_t src_w,
    int32_t src_h,
    std::vector<uint8_t>& native_out
) {
    const int32_t passes = (impl->upscaler_tta_mode >= 8) ? 8
                         : (impl->upscaler_tta_mode >= 4) ? 4
                         : (impl->upscaler_tta_mode >= 2) ? 2 : 1;
    if (passes <= 1) {
        return run_upscaler_single_orientation_rgb(impl, rgb_in, src_w, src_h, native_out);
    }

    const int32_t scale = impl->upscaler_native_scale;
    const int32_t orig_w = src_w * scale;
    const int32_t orig_h = src_h * scale;
    const size_t total = static_cast<size_t>(orig_w) * orig_h * 3;
    std::vector<uint16_t> accum(total, 0);
    std::vector<uint8_t> tta_in;
    std::vector<uint8_t> tta_out;

    for (int32_t k = 0; k < passes; ++k) {
        const uint8_t* cur_in = rgb_in;
        int32_t cw = src_w, ch = src_h;
        if (k > 0) {
            apply_d4_forward_rgb(rgb_in, src_w, src_h, k, tta_in, cw, ch);
            cur_in = tta_in.data();
        }
        const int32_t rc = run_upscaler_single_orientation_rgb(impl, cur_in, cw, ch, tta_out);
        if (rc != 0) return rc;
        accumulate_d4_inverse_rgb(tta_out.data(), cw * scale, k, accum, orig_w, orig_h);
    }

    native_out.resize(total);
    const uint32_t half = static_cast<uint32_t>(passes / 2);
    const uint32_t div = static_cast<uint32_t>(passes);
    #pragma omp parallel for schedule(static)
    for (int64_t i = 0; i < static_cast<int64_t>(total); ++i) {
        native_out[static_cast<size_t>(i)] = static_cast<uint8_t>(
            std::min<uint32_t>(255u, (static_cast<uint32_t>(accum[static_cast<size_t>(i)]) + half) / div)
        );
    }
    return 0;
}
#endif

static int32_t lumina_upscale_frame_impl(
    LuminaEngine* engine,
    const uint8_t* src_pixels,
    int32_t src_w,
    int32_t src_h,
    int32_t channels,
    int32_t target_scale,
    const LuminaPostProcessParams* post_params,
    uint8_t* dst_pixels,
    int32_t dst_w,
    int32_t dst_h,
    const LuminaPostV2* tuning) noexcept try {
    if (!engine || !src_pixels || !dst_pixels || src_w <= 0 || src_h <= 0 ||
        src_w > 16384 || src_h > 16384 || dst_w <= 0 || dst_h <= 0 ||
        dst_w > 32768 || dst_h > 32768 || (channels != 3 && channels != 4)) {
        lumina::set_last_error("Invalid arguments or dimensions out of safe bounds in lumina_upscale_frame");
        return -1;
    }

    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);

    try {
    // Stage 0 (Pre-SR Zero-Weight Stocking/Fabric Demoire):
    // MUST execute BEFORE AI super-resolution so periodic moire ripples are never baked in!
    const float pre_demoire = post_params ? std::clamp(post_params->demoire_strength, 0.0f, 1.0f) : 0.0f;
    const uint8_t* clean_src = src_pixels;
    if (pre_demoire > 0.001f) {
        impl->up_pre_buf.resize(static_cast<size_t>(src_w) * src_h * channels);
        lumina::apply_demoire_cpu(src_pixels, src_w, src_h, channels, pre_demoire, impl->up_pre_buf.data());
        clean_src = impl->up_pre_buf.data();
    }

    LuminaPostProcessParams post_after = {};
    if (post_params) {
        post_after = *post_params;
        post_after.demoire_strength = 0.0f; // already applied pre-SR; never double-filter
    }

    uint8_t* upscale_target = dst_pixels;
    bool need_post = post_params && (
        post_after.denoise_strength > 0.001f ||
        post_after.sharpen_strength > 0.001f ||
        post_after.deblock_enabled != 0 ||
        post_after.anti_alias_enabled != 0 || (tuning && (tuning->clarity > 0 || tuning->unsharp > 0 || tuning->detail > 0 || tuning->edge > 0))
    );

    if (need_post) {
        impl->up_stage_buf.resize(static_cast<size_t>(dst_w) * dst_h * channels);
        upscale_target = impl->up_stage_buf.data();
    }

#if LUMINA_HAS_NCNN
    if ((impl->upscaler_loaded && impl->upscaler_net && target_scale > 1) ||
        (impl->demoire_loaded && impl->demoire_net)) {
        // Extract RGB slice for ncnn inference (reusing engine buffer to eliminate per-frame malloc/zero)
        const int64_t npx = static_cast<int64_t>(src_w) * src_h;
        auto& rgb_in = impl->up_rgb_in_buf;
        rgb_in.resize(static_cast<size_t>(npx) * 3);
        int alpha_and = 255, alpha_or = 0;
        if (channels == 3) {
            std::memcpy(rgb_in.data(), clean_src, rgb_in.size());
        } else {
            #pragma omp parallel for schedule(static) reduction(&:alpha_and) reduction(|:alpha_or)
            for (int64_t i = 0; i < npx; ++i) {
                alpha_and &= clean_src[i * 4 + 3];
                alpha_or |= clean_src[i * 4 + 3];
                rgb_in[i * 3 + 0] = clean_src[i * 4 + 0];
                rgb_in[i * 3 + 1] = clean_src[i * 4 + 1];
                rgb_in[i * 3 + 2] = clean_src[i * 4 + 2];
            }
        }

        // Stage 1 (Optional 1x Neural Pre-SR Demoire - e.g., ESDNet / 1x Fatality)
        if (impl->demoire_loaded && impl->demoire_net) {
            auto& demoired_rgb = impl->up_demoire_buf;
            const int32_t dm_rc = run_tiled_ncnn_rgb(
                impl, impl->demoire_net.get(), 1, UpscalerNetSlot::kDemoire, rgb_in.data(), src_w, src_h, demoired_rgb
            );
            if (dm_rc != 0) return dm_rc;
            rgb_in.swap(demoired_rgb);
        }

        // Stage 2 (Neural Super-Resolution with optional TTA & weight/dual blending, or 1x pass-through)
        auto& native_out = impl->up_native_out_buf;
        int32_t native_w = src_w;
        int32_t native_h = src_h;
        if (impl->upscaler_loaded && impl->upscaler_net && target_scale > 1) {
            const int32_t scale = impl->upscaler_native_scale;
            const bool can_tile_downsample =
                (dst_w > 0 && dst_h > 0) &&
                (dst_w < src_w * scale && dst_h < src_h * scale) &&
                (static_cast<double>(src_w * scale) / static_cast<double>(dst_w) <= 2.5) &&
                (static_cast<double>(src_h * scale) / static_cast<double>(dst_h) <= 2.5) &&
                (impl->upscaler_tta_mode <= 1) &&
                !(impl->upscaler_blend_mode == 2 && impl->upscaler_blend_net);
            if (can_tile_downsample) {
                const int32_t up_rc = run_tiled_ncnn_rgb(
                    impl, impl->upscaler_net.get(), scale, UpscalerNetSlot::kUpscaler,
                    rgb_in.data(), src_w, src_h, native_out, dst_w, dst_h
                );
                if (up_rc != 0) return up_rc;
                native_w = dst_w;
                native_h = dst_h;
            } else {
                const int32_t up_rc = run_upscaler_with_tta_rgb(
                    impl, rgb_in.data(), src_w, src_h, native_out
                );
                if (up_rc != 0) return up_rc;
                native_w = src_w * scale;
                native_h = src_h * scale;
            }
        } else {
            native_out.swap(rgb_in);
        }

        // Handle native_scale != target_scale (e.g., native x4 -> exact x2/x3 via Lanczos3)
        if (native_w == dst_w && native_h == dst_h && channels == 3) {
            std::memcpy(upscale_target, native_out.data(), native_out.size());
        } else if (channels == 3) {
            // Write Lanczos3 directly into upscale_target (eliminates extra dst_w*dst_h*3 copy!)
            lumina::lanczos3_resize_rgba_or_rgb(
                native_out.data(), native_w, native_h, 3,
                upscale_target, dst_w, dst_h
            );
        } else {
            const uint8_t* rgb = native_out.data();
            const size_t pixels = static_cast<size_t>(dst_w) * dst_h;
            if (native_w != dst_w || native_h != dst_h) {
                auto& resized_rgb = impl->up_resized_buf;
                resized_rgb.resize(pixels * 3);
                lumina::lanczos3_resize_rgba_or_rgb(
                    rgb, native_w, native_h, 3, resized_rgb.data(), dst_w, dst_h);
                rgb = resized_rgb.data();
            }
            // Bitwise AND equals OR only when all alpha values are identical.
            // Constant planes survive normalized Lanczos filtering unchanged.
            std::vector<uint8_t> dst_alpha;
            if (alpha_and != alpha_or) {
                std::vector<uint8_t> src_alpha(static_cast<size_t>(npx));
                dst_alpha.resize(pixels);
                for (size_t i = 0; i < src_alpha.size(); ++i) src_alpha[i] = clean_src[i * 4 + 3];
                lumina::lanczos3_resize_rgba_or_rgb(src_alpha.data(), src_w, src_h, 1, dst_alpha.data(), dst_w, dst_h);
            }
            const auto* alpha = dst_alpha.empty() ? nullptr : dst_alpha.data();
            #pragma omp parallel for schedule(static)
            for (int64_t i = 0; i < static_cast<int64_t>(pixels); ++i) {
                upscale_target[i * 4 + 0] = rgb[i * 3 + 0];
                upscale_target[i * 4 + 1] = rgb[i * 3 + 1];
                upscale_target[i * 4 + 2] = rgb[i * 3 + 2];
                upscale_target[i * 4 + 3] = alpha ? alpha[i] : static_cast<uint8_t>(alpha_and);
            }
        }

        const bool run_restore = tuning != nullptr && target_scale > 1 &&
            impl->upscaler_loaded && impl->upscaler_net;
        bool gpu_done = false;
#if NCNN_VULKAN
        if (impl->vulkan_ready && (run_restore || need_post)) {
            gpu_done = lumina::run_engine_restore_and_postprocess_vk(
                *impl,
                run_restore ? rgb_in.data() : nullptr,
                src_w,
                src_h,
                upscale_target,
                dst_w,
                dst_h,
                channels,
                run_restore,
                need_post ? &post_after : nullptr,
                tuning,
                dst_pixels
            );
        }
#endif
        if (!gpu_done) {
            if (run_restore) {
                restore_texture(*impl, rgb_in.data(), src_w, src_h, upscale_target,
                    dst_w, dst_h, channels, *tuning);
            }
            if (need_post) {
                lumina::apply_postprocess_cpu(upscale_target, dst_w, dst_h, channels, post_after, dst_pixels, tuning);
            }
        }
        return 0;
    }
#endif

    // Clean high-quality Lanczos3 fallback (used for x1 enhance-only or before model download)
    lumina::lanczos3_resize_rgba_or_rgb(clean_src, src_w, src_h, channels, upscale_target, dst_w, dst_h);
    if (need_post) {
        bool gpu_done = false;
#if LUMINA_HAS_NCNN && NCNN_VULKAN
        if (impl->vulkan_ready) {
            gpu_done = lumina::run_engine_restore_and_postprocess_vk(
                *impl, nullptr, 0, 0, upscale_target, dst_w, dst_h, channels,
                false, &post_after, tuning, dst_pixels);
        }
#endif
        if (!gpu_done) {
            lumina::apply_postprocess_cpu(upscale_target, dst_w, dst_h, channels, post_after, dst_pixels, tuning);
        }
    }
    return 0;
    } catch (...) {
        impl->clear_vk_caches();
        throw;
    }
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_upscale_frame");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_upscale_frame");
    return -11;
}


LUMINA_API int32_t lumina_upscale_frame(
    LuminaEngine* engine,
    const uint8_t* src_pixels,
    int32_t src_w,
    int32_t src_h,
    int32_t channels,
    int32_t target_scale,
    const LuminaPostProcessParams* post_params,
    uint8_t* dst_pixels,
    int32_t dst_w,
    int32_t dst_h
) {
    return lumina_upscale_frame_impl(engine, src_pixels, src_w, src_h, channels, target_scale, post_params, dst_pixels, dst_w, dst_h, nullptr);
}

LUMINA_API int32_t lumina_upscale_frame_v2(
    LuminaEngine* engine,
    const uint8_t* src_pixels,
    int32_t src_w,
    int32_t src_h,
    int32_t channels,
    int32_t target_scale,
    const LuminaPostV2* v2,
    uint8_t* dst_pixels,
    int32_t dst_w,
    int32_t dst_h
) {
    return lumina_upscale_frame_impl(engine, src_pixels, src_w, src_h, channels, target_scale, v2 ? &v2->base : nullptr, dst_pixels, dst_w, dst_h, v2);
}

} // extern "C"
