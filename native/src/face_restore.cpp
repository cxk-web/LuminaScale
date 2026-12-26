#include "internal.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <exception>
#include <new>
#include <string>
#include <vector>
#if defined(_OPENMP)
#include <omp.h>
#endif
#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#endif

#if LUMINA_HAS_NCNN
#include <cpu.h>
#endif

namespace {

struct Point2f {
    float x = 0.0f;
    float y = 0.0f;
};

struct FaceDetection {
    float x0 = 0.0f;
    float y0 = 0.0f;
    float x1 = 0.0f;
    float y1 = 0.0f;
    float prob = 0.0f;
    Point2f kps[5];
    float area() const { return std::max(0.0f, x1 - x0) * std::max(0.0f, y1 - y0); }
};

struct Similarity2D {
    // Forward: u = a*x - b*y + tx, v = b*x + a*y + ty
    float a = 1.0f;
    float b = 0.0f;
    float tx = 0.0f;
    float ty = 0.0f;
    bool valid = false;

    inline void forward(float x, float y, float& u, float& v) const {
        u = a * x - b * y + tx;
        v = b * x + a * y + ty;
    }

    inline void inverse(float u, float v, float& x, float& y) const {
        const float inv_det = 1.0f / (a * a + b * b);
        const float du = u - tx;
        const float dv = v - ty;
        x = inv_det * (a * du + b * dv);
        y = inv_det * (-b * du + a * dv);
    }
};

// Standard FFHQ / CodeFormer / GFPGAN 512x512 5-point canonical landmark template
constexpr Point2f kTemplate512[5] = {
    {192.98138f, 239.94708f}, // left eye
    {318.90277f, 240.19360f}, // right eye
    {256.63416f, 314.01935f}, // nose tip
    {201.26117f, 371.41043f}, // left mouth corner
    {313.08905f, 371.15118f}, // right mouth corner
};

Similarity2D estimate_similarity_5pt(const Point2f src[5], const Point2f dst[5]) {
    double mx = 0.0, my = 0.0, mu = 0.0, mv = 0.0;
    for (int i = 0; i < 5; ++i) {
        mx += src[i].x;
        my += src[i].y;
        mu += dst[i].x;
        mv += dst[i].y;
    }
    mx *= 0.2;
    my *= 0.2;
    mu *= 0.2;
    mv *= 0.2;

    double denom = 0.0, num_a = 0.0, num_b = 0.0;
    for (int i = 0; i < 5; ++i) {
        const double dx = src[i].x - mx;
        const double dy = src[i].y - my;
        const double du = dst[i].x - mu;
        const double dv = dst[i].y - mv;
        denom += dx * dx + dy * dy;
        num_a += dx * du + dy * dv;
        num_b += dx * dv - dy * du;
    }

    Similarity2D s;
    if (denom < 1e-6) return s;
    const double a = num_a / denom;
    const double b = num_b / denom;
    if (a * a + b * b < 1e-8) return s;
    s.a = static_cast<float>(a);
    s.b = static_cast<float>(b);
    s.tx = static_cast<float>(mu - (a * mx - b * my));
    s.ty = static_cast<float>(mv - (b * mx + a * my));
    s.valid = true;
    return s;
}

inline float smoothstep(float edge0, float edge1, float x) {
    const float t = std::clamp((x - edge0) / (edge1 - edge0), 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

// 4x4 Catmull-Rom bicubic sampling for crisp eye/iris/eyelash alignment & paste-back
inline void catmull_rom_weights(float t, float w[4]) {
    const float t2 = t * t;
    const float t3 = t2 * t;
    w[0] = -0.5f * t3 + t2 - 0.5f * t;
    w[1] = 1.5f * t3 - 2.5f * t2 + 1.0f;
    w[2] = -1.5f * t3 + 2.0f * t2 + 0.5f * t;
    w[3] = 0.5f * t3 - 0.5f * t2;
}

inline void sample_bicubic_rgb(
    const uint8_t* img,
    int32_t w,
    int32_t h,
    int32_t ch,
    float fx,
    float fy,
    float out_rgb[3]
) {
    fx = std::clamp(fx, 0.0f, static_cast<float>(w - 1));
    fy = std::clamp(fy, 0.0f, static_cast<float>(h - 1));
    const int32_t ix = static_cast<int32_t>(std::floor(fx));
    const int32_t iy = static_cast<int32_t>(std::floor(fy));
    float wx[4], wy[4];
    catmull_rom_weights(fx - static_cast<float>(ix), wx);
    catmull_rom_weights(fy - static_cast<float>(iy), wy);

    int32_t xs[4];
    for (int k = 0; k < 4; ++k) xs[k] = std::clamp(ix + k - 1, 0, w - 1);

    float r = 0.0f, g = 0.0f, b = 0.0f;
    for (int j = 0; j < 4; ++j) {
        const int32_t sy = std::clamp(iy + j - 1, 0, h - 1);
        const uint8_t* row = img + static_cast<size_t>(sy) * w * ch;
        float rr = 0.0f, gg = 0.0f, bb = 0.0f;
        for (int k = 0; k < 4; ++k) {
            const uint8_t* p = row + static_cast<size_t>(xs[k]) * ch;
            rr += p[0] * wx[k];
            gg += p[1] * wx[k];
            bb += p[2] * wx[k];
        }
        r += rr * wy[j];
        g += gg * wy[j];
        b += bb * wy[j];
    }
    out_rgb[0] = std::clamp(r, 0.0f, 255.0f);
    out_rgb[1] = std::clamp(g, 0.0f, 255.0f);
    out_rgb[2] = std::clamp(b, 0.0f, 255.0f);
}

static bool read_text_file_utf8(const char* path, std::string& out) {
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
    if (std::fseek(fp, 0, SEEK_END) != 0) { std::fclose(fp); return false; }
    const long sz = std::ftell(fp);
    if (sz <= 0 || sz > 8 * 1024 * 1024) { std::fclose(fp); return false; }
    std::rewind(fp);
    out.resize(static_cast<size_t>(sz));
    const size_t n = std::fread(out.data(), 1, out.size(), fp);
    std::fclose(fp);
    return n == out.size();
}

// Dynamically patches CodeFormer's 4 CFT (Controllable Feature Transformation) Eltwise
// layers in generator.param (`-23301=2,1.000000e+00,7.000000e-01`) to exact `fidelity_w`.
static std::string patch_codeformer_cft_param(const std::string& tmpl, float fidelity_w) {
    const float w = std::clamp(fidelity_w, 0.0f, 1.0f);
    char repl_buf[64];
    std::snprintf(repl_buf, sizeof(repl_buf), "-23301=2,1.000000e+00,%.6e", static_cast<double>(w));
    const std::string needle = "-23301=2,1.000000e+00,7.000000e-01";
    const std::string repl(repl_buf);
    std::string out = tmpl;
    size_t pos = 0;
    while ((pos = out.find(needle, pos)) != std::string::npos) {
        out.replace(pos, needle.size(), repl);
        pos += repl.size();
    }
    return out;
}

#if LUMINA_HAS_NCNN
static ncnn::Mat scrfd_generate_anchors(int base_size) {
    // InsightFace SCRFD: ratio={1.0}, scales={1.0, 2.0} -> 2 anchors per stride cell
    ncnn::Mat anchors(4, 2);
    const float scales[2] = {1.0f, 2.0f};
    for (int j = 0; j < 2; ++j) {
        const float rs = static_cast<float>(base_size) * scales[j];
        float* row = anchors.row(j);
        row[0] = -rs * 0.5f;
        row[1] = -rs * 0.5f;
        row[2] = rs * 0.5f;
        row[3] = rs * 0.5f;
    }
    return anchors;
}

static void scrfd_generate_proposals(
    const ncnn::Mat& anchors,
    int feat_stride,
    const ncnn::Mat& score_blob,
    const ncnn::Mat& bbox_blob,
    const ncnn::Mat& kps_blob,
    float prob_threshold,
    std::vector<FaceDetection>& proposals
) {
    if (score_blob.empty() || bbox_blob.empty() || kps_blob.empty()) return;
    const int w = score_blob.w;
    const int h = score_blob.h;
    const int num_anchors = anchors.h;

    for (int q = 0; q < num_anchors; ++q) {
        const float* anchor = anchors.row(q);
        const ncnn::Mat score = score_blob.channel(q);
        const ncnn::Mat bbox = bbox_blob.channel_range(q * 4, 4);
        const ncnn::Mat kps = kps_blob.channel_range(q * 10, 10);

        const float anchor_w = anchor[2] - anchor[0];
        const float anchor_h = anchor[3] - anchor[1];
        float anchor_y = anchor[1];

        for (int i = 0; i < h; ++i) {
            float anchor_x = anchor[0];
            for (int j = 0; j < w; ++j) {
                const int idx = i * w + j;
                const float prob = score[idx];
                if (prob >= prob_threshold) {
                    const float cx = anchor_x + anchor_w * 0.5f;
                    const float cy = anchor_y + anchor_h * 0.5f;

                    const float dx = bbox.channel(0)[idx] * feat_stride;
                    const float dy = bbox.channel(1)[idx] * feat_stride;
                    const float dw = bbox.channel(2)[idx] * feat_stride;
                    const float dh = bbox.channel(3)[idx] * feat_stride;

                    FaceDetection det;
                    det.x0 = cx - dx;
                    det.y0 = cy - dy;
                    det.x1 = cx + dw;
                    det.y1 = cy + dh;
                    det.prob = prob;
                    for (int k = 0; k < 5; ++k) {
                        det.kps[k].x = cx + kps.channel(k * 2)[idx] * feat_stride;
                        det.kps[k].y = cy + kps.channel(k * 2 + 1)[idx] * feat_stride;
                    }
                    proposals.push_back(det);
                }
                anchor_x += static_cast<float>(feat_stride);
            }
            anchor_y += static_cast<float>(feat_stride);
        }
    }
}

static std::vector<FaceDetection> scrfd_detect_faces(
    ncnn::Net* det_net,
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    float prob_threshold = 0.45f,
    float nms_threshold = 0.40f
) {
    std::vector<FaceDetection> results;
    if (!det_net || !src_pixels || width <= 0 || height <= 0) return results;

    constexpr int kTargetSize = 640;
    int w = width;
    int h = height;
    float scale = 1.0f;
    if (w > h) {
        scale = static_cast<float>(kTargetSize) / static_cast<float>(w);
        w = kTargetSize;
        h = std::max(1, static_cast<int>(std::round(static_cast<float>(height) * scale)));
    } else {
        scale = static_cast<float>(kTargetSize) / static_cast<float>(h);
        h = kTargetSize;
        w = std::max(1, static_cast<int>(std::round(static_cast<float>(width) * scale)));
    }

    const int pix_type = (channels == 4) ? ncnn::Mat::PIXEL_RGBA2RGB : ncnn::Mat::PIXEL_RGB;
    ncnn::Mat in = ncnn::Mat::from_pixels_resize(src_pixels, pix_type, width, height, w, h);
    if (in.empty()) return results;

    const int wpad = (w + 31) / 32 * 32 - w;
    const int hpad = (h + 31) / 32 * 32 - h;
    ncnn::Mat in_pad;
    ncnn::copy_make_border(
        in, in_pad,
        hpad / 2, hpad - hpad / 2,
        wpad / 2, wpad - wpad / 2,
        ncnn::BORDER_CONSTANT, 0.0f
    );

    const float mean_vals[3] = {127.5f, 127.5f, 127.5f};
    const float norm_vals[3] = {1.0f / 128.0f, 1.0f / 128.0f, 1.0f / 128.0f};
    in_pad.substract_mean_normalize(mean_vals, norm_vals);

    ncnn::Extractor ex = det_net->create_extractor();
    if (ex.input("input.1", in_pad) != 0) return results;

    std::vector<FaceDetection> proposals;
    struct StrideCfg {
        const char* score;
        const char* bbox;
        const char* kps;
        int stride;
        int base_size;
    };
    const StrideCfg cfgs[3] = {
        {"score_8", "bbox_8", "kps_8", 8, 16},
        {"score_16", "bbox_16", "kps_16", 16, 64},
        {"score_32", "bbox_32", "kps_32", 32, 256},
    };
    for (const auto& c : cfgs) {
        ncnn::Mat sb, bb, kb;
        if (ex.extract(c.score, sb) == 0 && ex.extract(c.bbox, bb) == 0 && ex.extract(c.kps, kb) == 0) {
            ncnn::Mat anchors = scrfd_generate_anchors(c.base_size);
            scrfd_generate_proposals(anchors, c.stride, sb, bb, kb, prob_threshold, proposals);
        }
    }

    if (proposals.empty()) return results;

    std::sort(proposals.begin(), proposals.end(), [](const FaceDetection& a, const FaceDetection& b) {
        return a.prob > b.prob;
    });

    std::vector<FaceDetection> picked;
    for (const auto& cand : proposals) {
        bool keep = true;
        const float cand_area = cand.area();
        for (const auto& p : picked) {
            const float ix0 = std::max(cand.x0, p.x0);
            const float iy0 = std::max(cand.y0, p.y0);
            const float ix1 = std::min(cand.x1, p.x1);
            const float iy1 = std::min(cand.y1, p.y1);
            const float inter = std::max(0.0f, ix1 - ix0) * std::max(0.0f, iy1 - iy0);
            const float uni = cand_area + p.area() - inter;
            if (uni > 0.0f && (inter / uni) > nms_threshold) {
                keep = false;
                break;
            }
        }
        if (keep) picked.push_back(cand);
    }

    const float pad_x = static_cast<float>(wpad / 2);
    const float pad_y = static_cast<float>(hpad / 2);
    const float max_x = static_cast<float>(width - 1);
    const float max_y = static_cast<float>(height - 1);

    for (auto& f : picked) {
        f.x0 = std::clamp((f.x0 - pad_x) / scale, 0.0f, max_x);
        f.y0 = std::clamp((f.y0 - pad_y) / scale, 0.0f, max_y);
        f.x1 = std::clamp((f.x1 - pad_x) / scale, 0.0f, max_x);
        f.y1 = std::clamp((f.y1 - pad_y) / scale, 0.0f, max_y);
        for (int k = 0; k < 5; ++k) {
            f.kps[k].x = std::clamp((f.kps[k].x - pad_x) / scale, 0.0f, max_x);
            f.kps[k].y = std::clamp((f.kps[k].y - pad_y) / scale, 0.0f, max_y);
        }
        // Reject degenerate/microscopic false positives (<14px wide or tall)
        if ((f.x1 - f.x0) >= 14.0f && (f.y1 - f.y0) >= 14.0f) {
            results.push_back(f);
        }
    }

    std::sort(results.begin(), results.end(), [](const FaceDetection& a, const FaceDetection& b) {
        return a.area() > b.area();
    });
    if (results.size() > 16) results.resize(16);
    return results;
}

static bool resolve_codeformer_blobs(
    const ncnn::Net* enc_net,
    const ncnn::Net* gen_net,
    int enc_out_idx[6],
    int gen_in_idx[6]
) {
    for (int i = 0; i < 6; ++i) {
        enc_out_idx[i] = -1;
        gen_in_idx[i] = -1;
    }
    const auto& eb = enc_net->blobs();
    for (int i = 0; i < static_cast<int>(eb.size()); ++i) {
        const std::string name = eb[i].name;
        if (name == "enc_feat_32") enc_out_idx[0] = i;
        else if (name == "enc_feat_64") enc_out_idx[1] = i;
        else if (name == "enc_feat_128") enc_out_idx[2] = i;
        else if (name == "enc_feat_256") enc_out_idx[3] = i;
        else if (name == "lq_feat") enc_out_idx[4] = i;
        else if (name == "soft_one_hot") enc_out_idx[5] = i;
    }
    const auto& gb = gen_net->blobs();
    for (int i = 0; i < static_cast<int>(gb.size()); ++i) {
        const std::string name = gb[i].name;
        if (name == "enc_feat_32") gen_in_idx[0] = i;
        else if (name == "enc_feat_64") gen_in_idx[1] = i;
        else if (name == "enc_feat_128") gen_in_idx[2] = i;
        else if (name == "enc_feat_256") gen_in_idx[3] = i;
        else if (name == "style_feat") gen_in_idx[4] = i;
        else if (name == "input") gen_in_idx[5] = i;
    }
    for (int i = 0; i < 6; ++i) {
        if (enc_out_idx[i] < 0 || gen_in_idx[i] < 0) return false;
    }
    return !enc_net->input_indexes().empty() && !gen_net->output_indexes().empty();
}

static bool load_codeformer_generator_only(
    lumina::EngineImpl* impl,
    bool use_vulkan,
    const std::string& param_template,
    const char* gen_param_path,
    const char* gen_bin_path,
    float fidelity_w,
    std::unique_ptr<ncnn::Net>& out_gen
) {
    auto gen = std::make_unique<ncnn::Net>();
    if (use_vulkan && impl->vulkan_ready) {
        impl->configure_net_opt(gen.get(), /*allow_coop_matrix=*/false, /*force_fp32=*/true);
    } else {
        gen->opt = ncnn::Option();
        gen->opt.use_vulkan_compute = false;
        gen->opt.use_fp16_packed = false;
        gen->opt.use_fp16_storage = false;
        gen->opt.use_fp16_arithmetic = false;
        gen->opt.use_bf16_storage = true;
        gen->opt.lightmode = true;
        gen->opt.num_threads = std::max(1, ncnn::get_big_cpu_count());
    }
    if (!param_template.empty()) {
        const std::string patched = patch_codeformer_cft_param(param_template, fidelity_w);
        if (gen->load_param_mem(patched.c_str()) != 0) return false;
    } else {
        if (gen->load_param(gen_param_path) != 0) return false;
    }
    if (gen->load_model(gen_bin_path) != 0) return false;
    out_gen = std::move(gen);
    return true;
}

static bool load_codeformer_pair(
    lumina::EngineImpl* impl,
    bool use_vulkan,
    const char* enc_param,
    const char* enc_bin,
    const char* gen_param,
    const char* gen_bin,
    const std::string& gen_param_template,
    float fidelity_w,
    std::unique_ptr<ncnn::Net>& out_enc,
    std::unique_ptr<ncnn::Net>& out_gen,
    int enc_out_idx[6],
    int gen_in_idx[6]
) {
    auto enc = std::make_unique<ncnn::Net>();
    if (use_vulkan && impl->vulkan_ready) {
        impl->configure_net_opt(enc.get(), /*allow_coop_matrix=*/false, /*force_fp32=*/true);
    } else {
        enc->opt = ncnn::Option();
        enc->opt.use_vulkan_compute = false;
        enc->opt.use_fp16_packed = false;
        enc->opt.use_fp16_storage = false;
        enc->opt.use_fp16_arithmetic = false;
        enc->opt.use_bf16_storage = true;
        enc->opt.lightmode = true;
        enc->opt.num_threads = std::max(1, ncnn::get_big_cpu_count());
    }

    if (enc->load_param(enc_param) != 0 || enc->load_model(enc_bin) != 0) return false;

    std::unique_ptr<ncnn::Net> gen;
    if (!load_codeformer_generator_only(
            impl, use_vulkan, gen_param_template, gen_param, gen_bin, fidelity_w, gen)) {
        return false;
    }
    if (!resolve_codeformer_blobs(enc.get(), gen.get(), enc_out_idx, gen_in_idx)) return false;

    out_enc = std::move(enc);
    out_gen = std::move(gen);
    return true;
}

static bool run_codeformer_512(
    lumina::EngineImpl* impl,
    const uint8_t* aligned_rgb_512,
    std::vector<uint8_t>& restored_rgb_512
) {
    auto execute_once = [&]() -> bool {
        ncnn::Mat in = ncnn::Mat::from_pixels(aligned_rgb_512, ncnn::Mat::PIXEL_RGB, 512, 512);
        if (in.empty()) return false;
        const float mean_vals[3] = {127.5f, 127.5f, 127.5f};
        const float norm_vals[3] = {1.0f / 127.5f, 1.0f / 127.5f, 1.0f / 127.5f};
        in.substract_mean_normalize(mean_vals, norm_vals);

        ncnn::Extractor ex_enc = impl->face_enc_net->create_extractor();
#if NCNN_VULKAN
        if (impl->face_restorer_using_vulkan && impl->blob_vkallocator && impl->staging_vkallocator) {
            ex_enc.set_blob_vkallocator(impl->blob_vkallocator);
            ex_enc.set_workspace_vkallocator(impl->blob_vkallocator);
            ex_enc.set_staging_vkallocator(impl->staging_vkallocator);
        }
#endif
        if (ex_enc.input(impl->face_enc_net->input_indexes()[0], in) != 0) return false;

        ncnn::Mat enc_outs[6];
        for (int i = 0; i < 6; ++i) {
            if (ex_enc.extract(impl->face_enc_out_idx[i], enc_outs[i]) != 0 || enc_outs[i].empty()) {
                return false;
            }
        }

        // Codebook lookup Top-1 hard quantization: soft_one_hot [w=1024, h=256] -> min_encodings [w=1024, h=256]
        const ncnn::Mat& logits = enc_outs[5];
        if (logits.w <= 0 || logits.h <= 0 || logits.elemsize != sizeof(float)) return false;
        ncnn::Mat min_encodings(logits.w, logits.h);
        if (min_encodings.empty()) return false;
        min_encodings.fill(0.0f);
        for (int r = 0; r < logits.h; ++r) {
            const float* row = logits.row(r);
            int best_idx = 0;
            float best_val = row[0];
            if (!std::isfinite(best_val)) return false;
            for (int c = 1; c < logits.w; ++c) {
                if (row[c] > best_val) {
                    best_val = row[c];
                    best_idx = c;
                }
            }
            min_encodings.row(r)[best_idx] = 1.0f;
        }

        ncnn::Extractor ex_gen = impl->face_gen_net->create_extractor();
#if NCNN_VULKAN
        if (impl->face_restorer_using_vulkan && impl->blob_vkallocator && impl->staging_vkallocator) {
            ex_gen.set_blob_vkallocator(impl->blob_vkallocator);
            ex_gen.set_workspace_vkallocator(impl->blob_vkallocator);
            ex_gen.set_staging_vkallocator(impl->staging_vkallocator);
        }
#endif
        for (int i = 0; i < 5; ++i) {
            if (ex_gen.input(impl->face_gen_in_idx[i], enc_outs[i]) != 0) return false;
        }
        if (ex_gen.input(impl->face_gen_in_idx[5], min_encodings) != 0) return false;

        ncnn::Mat out;
        if (ex_gen.extract(impl->face_gen_net->output_indexes()[0], out) != 0) return false;
        if (out.empty() || out.w != 512 || out.h != 512 || out.c != 3 ||
            out.elempack != 1 || out.elemsize != sizeof(float)) {
            return false;
        }

        const float* r_plane = out.channel(0);
        const float* g_plane = out.channel(1);
        const float* b_plane = out.channel(2);
        constexpr int64_t kPx = 512 * 512;

        // Validate finite output (guard against driver Vulkan FP/GroupNorm NaN)
        for (int64_t i = 0; i < kPx; i += 61) {
            if (!std::isfinite(r_plane[i]) || !std::isfinite(g_plane[i]) || !std::isfinite(b_plane[i])) {
                return false;
            }
        }

        restored_rgb_512.resize(static_cast<size_t>(kPx) * 3);
        uint8_t* dst = restored_rgb_512.data();
        #pragma omp parallel for schedule(static)
        for (int64_t i = 0; i < kPx; ++i) {
            const float rf = (std::clamp(r_plane[i], -1.0f, 1.0f) + 1.0f) * 127.5f;
            const float gf = (std::clamp(g_plane[i], -1.0f, 1.0f) + 1.0f) * 127.5f;
            const float bf = (std::clamp(b_plane[i], -1.0f, 1.0f) + 1.0f) * 127.5f;
            dst[i * 3 + 0] = static_cast<uint8_t>(std::clamp(rf + 0.5f, 0.0f, 255.0f));
            dst[i * 3 + 1] = static_cast<uint8_t>(std::clamp(gf + 0.5f, 0.0f, 255.0f));
            dst[i * 3 + 2] = static_cast<uint8_t>(std::clamp(bf + 0.5f, 0.0f, 255.0f));
        }
        return true;
    };

    if (execute_once()) return true;

    // Transparent CPU BF16 fallback if Vulkan GroupNorm/Transformer fails on any GPU driver
    if (impl->face_restorer_using_vulkan) {
        std::unique_ptr<ncnn::Net> enc_cpu, gen_cpu;
        int e_idx[6], g_idx[6];
        if (load_codeformer_pair(
                impl, false,
                impl->face_enc_param_path.c_str(), impl->face_enc_bin_path.c_str(),
                impl->face_gen_param_path.c_str(), impl->face_gen_bin_path.c_str(),
                impl->face_gen_param_template, impl->face_fidelity_w,
                enc_cpu, gen_cpu, e_idx, g_idx)) {
            impl->face_enc_net = std::move(enc_cpu);
            impl->face_gen_net = std::move(gen_cpu);
            std::memcpy(impl->face_enc_out_idx, e_idx, sizeof(e_idx));
            std::memcpy(impl->face_gen_in_idx, g_idx, sizeof(g_idx));
            impl->face_loaded_fidelity_w = impl->face_fidelity_w;
            impl->face_restorer_using_vulkan = false;
            return execute_once();
        }
    }
    return false;
}

static bool run_codeformer_512_with_tta(
    lumina::EngineImpl* impl,
    const uint8_t* aligned_rgb_512,
    std::vector<uint8_t>& restored_rgb_512
) {
    // Hot-reload generator with exact requested neural CFT fidelity_w if changed
    if (std::fabs(impl->face_fidelity_w - impl->face_loaded_fidelity_w) > 0.01f &&
        !impl->face_gen_param_template.empty() && !impl->face_gen_bin_path.empty()) {
        std::unique_ptr<ncnn::Net> new_gen;
        if (load_codeformer_generator_only(
                impl, impl->face_restorer_using_vulkan,
                impl->face_gen_param_template,
                impl->face_gen_param_path.c_str(),
                impl->face_gen_bin_path.c_str(),
                impl->face_fidelity_w,
                new_gen)) {
            int e_idx[6], g_idx[6];
            if (resolve_codeformer_blobs(impl->face_enc_net.get(), new_gen.get(), e_idx, g_idx)) {
                impl->face_gen_net = std::move(new_gen);
                std::memcpy(impl->face_gen_in_idx, g_idx, sizeof(g_idx));
                impl->face_loaded_fidelity_w = impl->face_fidelity_w;
            }
        }
    }

    if (!run_codeformer_512(impl, aligned_rgb_512, restored_rgb_512)) return false;
    if (impl->face_tta_mode <= 0) return true;

    // 2x Horizontal-Flip Face TTA: stabilizes eye, iris, nostril & teeth symmetry
    std::vector<uint8_t> flipped_in(512 * 512 * 3);
    #pragma omp parallel for schedule(static)
    for (int32_t v = 0; v < 512; ++v) {
        const uint8_t* srow = aligned_rgb_512 + static_cast<size_t>(v) * 512 * 3;
        uint8_t* drow = flipped_in.data() + static_cast<size_t>(v) * 512 * 3;
        for (int32_t u = 0; u < 512; ++u) {
            const uint8_t* sp = srow + static_cast<size_t>(511 - u) * 3;
            uint8_t* dp = drow + static_cast<size_t>(u) * 3;
            dp[0] = sp[0]; dp[1] = sp[1]; dp[2] = sp[2];
        }
    }
    std::vector<uint8_t> flipped_out;
    if (!run_codeformer_512(impl, flipped_in.data(), flipped_out)) return true;

    #pragma omp parallel for schedule(static)
    for (int32_t v = 0; v < 512; ++v) {
        uint8_t* dst_row = restored_rgb_512.data() + static_cast<size_t>(v) * 512 * 3;
        const uint8_t* flp_row = flipped_out.data() + static_cast<size_t>(v) * 512 * 3;
        for (int32_t u = 0; u < 512; ++u) {
            uint8_t* dp = dst_row + static_cast<size_t>(u) * 3;
            const uint8_t* fp = flp_row + static_cast<size_t>(511 - u) * 3;
            dp[0] = static_cast<uint8_t>((static_cast<int>(dp[0]) + static_cast<int>(fp[0]) + 1) >> 1);
            dp[1] = static_cast<uint8_t>((static_cast<int>(dp[1]) + static_cast<int>(fp[1]) + 1) >> 1);
            dp[2] = static_cast<uint8_t>((static_cast<int>(dp[2]) + static_cast<int>(fp[2]) + 1) >> 1);
        }
    }
    return true;
}
#endif

} // namespace

extern "C" {

LUMINA_API int32_t lumina_load_face_restorer(
    LuminaEngine* engine,
    const char* det_param,
    const char* det_bin,
    const char* enc_param,
    const char* enc_bin,
    const char* gen_param,
    const char* gen_bin
) try {
    if (!engine || !det_param || !det_bin || !enc_param || !enc_bin || !gen_param || !gen_bin) {
        lumina::set_last_error("Invalid arguments to lumina_load_face_restorer");
        return -1;
    }
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);

#if LUMINA_HAS_NCNN
    auto det = std::make_unique<ncnn::Net>();
    det->opt = ncnn::Option();
    det->opt.use_vulkan_compute = false; // SCRFD 2.5G is ~12ms on CPU with 0 VRAM cost
    det->opt.lightmode = true;
    det->opt.num_threads = std::min(4, std::max(1, ncnn::get_big_cpu_count()));
    if (det->load_param(det_param) != 0 || det->load_model(det_bin) != 0) {
        lumina::set_last_error(std::string("Failed to load SCRFD face detector: ") + det_param);
        return -2;
    }

    std::string gen_param_tmpl;
    read_text_file_utf8(gen_param, gen_param_tmpl);

    std::unique_ptr<ncnn::Net> enc, gen;
    int e_idx[6], g_idx[6];
    bool use_vk = impl->vulkan_ready;
    if (!load_codeformer_pair(
            impl, use_vk, enc_param, enc_bin, gen_param, gen_bin,
            gen_param_tmpl, impl->face_fidelity_w, enc, gen, e_idx, g_idx)) {
        use_vk = false;
        if (!load_codeformer_pair(
                impl, false, enc_param, enc_bin, gen_param, gen_bin,
                gen_param_tmpl, impl->face_fidelity_w, enc, gen, e_idx, g_idx)) {
            lumina::set_last_error(std::string("Failed to load CodeFormer encoder/generator: ") + enc_param);
            return -3;
        }
    }

    impl->face_det_net = std::move(det);
    impl->face_enc_net = std::move(enc);
    impl->face_gen_net = std::move(gen);
    std::memcpy(impl->face_enc_out_idx, e_idx, sizeof(e_idx));
    std::memcpy(impl->face_gen_in_idx, g_idx, sizeof(g_idx));
    impl->face_enc_param_path = enc_param;
    impl->face_enc_bin_path = enc_bin;
    impl->face_gen_param_path = gen_param;
    impl->face_gen_bin_path = gen_bin;
    impl->face_gen_param_template = std::move(gen_param_tmpl);
    impl->face_loaded_fidelity_w = impl->face_fidelity_w;
    impl->face_restorer_using_vulkan = use_vk;
    impl->face_restorer_loaded = true;
    return 0;
#else
    (void)det_param; (void)det_bin; (void)enc_param; (void)enc_bin; (void)gen_param; (void)gen_bin;
    lumina::set_last_error("Built without ncnn backend");
    return -1;
#endif
} catch (const std::bad_alloc&) {
    lumina::set_last_error("Out of memory in lumina_load_face_restorer");
    return -10;
} catch (const std::exception& e) {
    lumina::set_last_error(e.what());
    return -11;
} catch (...) {
    lumina::set_last_error("Unexpected exception in lumina_load_face_restorer");
    return -11;
}

LUMINA_API int32_t lumina_set_face_restore_options(
    LuminaEngine* engine,
    float fidelity_w,
    int32_t face_tta,
    float grain_match
) {
    if (!engine) {
        lumina::set_last_error("Invalid engine pointer in lumina_set_face_restore_options");
        return -1;
    }
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);
    impl->face_fidelity_w = std::clamp(fidelity_w, 0.0f, 1.0f);
    impl->face_tta_mode = (face_tta != 0) ? 1 : 0;
    impl->face_grain_match = std::clamp(grain_match, 0.0f, 1.0f);
    return 0;
}

LUMINA_API int32_t lumina_restore_faces(
    LuminaEngine* engine,
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    float strength,
    uint8_t* dst_pixels,
    int32_t* out_faces
) try {
    if (out_faces) *out_faces = 0;
    if (!engine || !src_pixels || !dst_pixels || width <= 0 || height <= 0 ||
        width > 32768 || height > 32768 || (channels != 3 && channels != 4)) {
        lumina::set_last_error("Invalid arguments to lumina_restore_faces");
        return -1;
    }

    const size_t total_bytes = static_cast<size_t>(width) * height * channels;
    if (dst_pixels != src_pixels) {
        std::memcpy(dst_pixels, src_pixels, total_bytes);
    }

    const float blend_strength = std::clamp(strength, 0.0f, 1.0f);
    if (blend_strength <= 0.005f) return 0;

    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);

#if LUMINA_HAS_NCNN
    if (!impl->face_restorer_loaded || !impl->face_det_net ||
        !impl->face_enc_net || !impl->face_gen_net) {
        lumina::set_last_error("Face restorer models are not loaded");
        return -2;
    }

    const auto faces = scrfd_detect_faces(
        impl->face_det_net.get(), dst_pixels, width, height, channels
    );
    if (faces.empty()) {
        if (out_faces) *out_faces = 0;
        return 0;
    }

    std::vector<uint8_t> aligned_512(512 * 512 * 3);
    std::vector<uint8_t> restored_512;
    int32_t restored_count = 0;

    for (const auto& face : faces) {
        const Similarity2D sim = estimate_similarity_5pt(face.kps, kTemplate512);
        if (!sim.valid) continue;

        // 1. Warp detected face into canonical 512x512 RGB canvas using Catmull-Rom bicubic
        #pragma omp parallel for schedule(static)
        for (int32_t v = 0; v < 512; ++v) {
            uint8_t* row = aligned_512.data() + static_cast<size_t>(v) * 512 * 3;
            for (int32_t u = 0; u < 512; ++u) {
                float sx = 0.0f, sy = 0.0f;
                sim.inverse(static_cast<float>(u), static_cast<float>(v), sx, sy);
                float rgb[3];
                sample_bicubic_rgb(dst_pixels, width, height, channels, sx, sy, rgb);
                row[u * 3 + 0] = static_cast<uint8_t>(std::clamp(rgb[0] + 0.5f, 0.0f, 255.0f));
                row[u * 3 + 1] = static_cast<uint8_t>(std::clamp(rgb[1] + 0.5f, 0.0f, 255.0f));
                row[u * 3 + 2] = static_cast<uint8_t>(std::clamp(rgb[2] + 0.5f, 0.0f, 255.0f));
            }
        }

        // 2. Run CodeFormer 512x512 restoration (with dynamic neural CFT w & optional 2x Face TTA)
        if (!run_codeformer_512_with_tta(impl, aligned_512.data(), restored_512)) {
            lumina::set_last_error("CodeFormer inference failed on aligned face");
            return -5;
        }

        // 3. Reinhard YCbCr Mean + Clamped-Contrast Alignment + Film-Grain Texture Match
        //    Matches shadow depth, color grading, and natural film/skin grain (eliminates wax look).
        constexpr int c0 = 120, c1 = 392;
        constexpr double inv_core = 1.0 / static_cast<double>((c1 - c0) * (c1 - c0));
        double oy_m = 0.0, ry_m = 0.0, ocb_m = 0.0, rcb_m = 0.0, ocr_m = 0.0, rcr_m = 0.0;
        for (int v = c0; v < c1; ++v) {
            for (int u = c0; u < c1; ++u) {
                const size_t idx = (static_cast<size_t>(v) * 512 + u) * 3;
                const double or_ = aligned_512[idx], og = aligned_512[idx + 1], ob = aligned_512[idx + 2];
                const double rr = restored_512[idx], rg = restored_512[idx + 1], rb = restored_512[idx + 2];
                const double oy = 0.299 * or_ + 0.587 * og + 0.114 * ob;
                const double ry = 0.299 * rr + 0.587 * rg + 0.114 * rb;
                oy_m += oy; ry_m += ry;
                ocb_m += (ob - oy); rcb_m += (rb - ry);
                ocr_m += (or_ - oy); rcr_m += (rr - ry);
            }
        }
        oy_m *= inv_core; ry_m *= inv_core;
        ocb_m *= inv_core; rcb_m *= inv_core;
        ocr_m *= inv_core; rcr_m *= inv_core;

        double oy_var = 0.0, ry_var = 0.0;
        for (int v = c0; v < c1; ++v) {
            for (int u = c0; u < c1; ++u) {
                const size_t idx = (static_cast<size_t>(v) * 512 + u) * 3;
                const double oy = 0.299 * aligned_512[idx] + 0.587 * aligned_512[idx + 1] + 0.114 * aligned_512[idx + 2];
                const double ry = 0.299 * restored_512[idx] + 0.587 * restored_512[idx + 1] + 0.114 * restored_512[idx + 2];
                const double dy0 = oy - oy_m, dy1 = ry - ry_m;
                oy_var += dy0 * dy0;
                ry_var += dy1 * dy1;
            }
        }
        const float oy_std = static_cast<float>(std::sqrt(oy_var * inv_core));
        const float ry_std = static_cast<float>(std::sqrt(ry_var * inv_core));
        const float y_gain = (ry_std > 8.0f)
            ? std::clamp(1.0f + ((oy_std / ry_std) - 1.0f) * 0.35f, 0.85f, 1.18f)
            : 1.0f;
        const float y_shift = std::clamp(static_cast<float>(oy_m - ry_m) * 0.45f, -20.0f, 20.0f);
        const float cb_shift = std::clamp(static_cast<float>(ocb_m - rcb_m) * 0.55f, -18.0f, 18.0f);
        const float cr_shift = std::clamp(static_cast<float>(ocr_m - rcr_m) * 0.55f, -18.0f, 18.0f);
        const float grain_k = impl->face_grain_match * 0.45f;

        // Pre-apply tone alignment + natural film-grain micro-texture match onto restored_512
        #pragma omp parallel for schedule(static)
        for (int32_t v = 0; v < 512; ++v) {
            const int32_t vm = std::max(0, v - 1);
            const int32_t vp = std::min(511, v + 1);
            for (int32_t u = 0; u < 512; ++u) {
                const size_t idx = (static_cast<size_t>(v) * 512 + u) * 3;
                const float rr = static_cast<float>(restored_512[idx + 0]);
                const float rg = static_cast<float>(restored_512[idx + 1]);
                const float rb = static_cast<float>(restored_512[idx + 2]);
                const float ry = 0.299f * rr + 0.587f * rg + 0.114f * rb;
                const float rcb = rb - ry;
                const float rcr = rr - ry;

                // Subtle high-pass grain residual from original aligned face (clamped +-10 gray)
                float grain = 0.0f;
                if (grain_k > 0.005f) {
                    const int32_t um = std::max(0, u - 1);
                    const int32_t up = std::min(511, u + 1);
                    auto luma_at = [&](int32_t uu, int32_t vv) -> float {
                        const uint8_t* p = aligned_512.data() + (static_cast<size_t>(vv) * 512 + uu) * 3;
                        return 0.299f * p[0] + 0.587f * p[1] + 0.114f * p[2];
                    };
                    const float yc = luma_at(u, v);
                    const float yavg = 0.25f * (luma_at(um, v) + luma_at(up, v) + luma_at(u, vm) + luma_at(u, vp));
                    grain = std::clamp(yc - yavg, -10.0f, 10.0f) * grain_k;
                }

                const float ny = static_cast<float>(ry_m) + (ry - static_cast<float>(ry_m)) * y_gain + y_shift + grain;
                const float ncb = rcb + cb_shift;
                const float ncr = rcr + cr_shift;
                const float out_r = ny + ncr;
                const float out_b = ny + ncb;
                const float out_g = (ny - 0.299f * out_r - 0.114f * out_b) * (1.0f / 0.587f);

                restored_512[idx + 0] = static_cast<uint8_t>(std::clamp(out_r + 0.5f, 0.0f, 255.0f));
                restored_512[idx + 1] = static_cast<uint8_t>(std::clamp(out_g + 0.5f, 0.0f, 255.0f));
                restored_512[idx + 2] = static_cast<uint8_t>(std::clamp(out_b + 0.5f, 0.0f, 255.0f));
            }
        }

        // 4. Catmull-Rom bicubic inverse warp + soft elliptical/border feathered paste-back (preserves alpha)
        const float corners_u[4] = {0.0f, 511.0f, 0.0f, 511.0f};
        const float corners_v[4] = {0.0f, 0.0f, 511.0f, 511.0f};
        float min_x = static_cast<float>(width - 1), min_y = static_cast<float>(height - 1);
        float max_x = 0.0f, max_y = 0.0f;
        for (int k = 0; k < 4; ++k) {
            float cx = 0.0f, cy = 0.0f;
            sim.inverse(corners_u[k], corners_v[k], cx, cy);
            min_x = std::min(min_x, cx);
            min_y = std::min(min_y, cy);
            max_x = std::max(max_x, cx);
            max_y = std::max(max_y, cy);
        }
        const int32_t bx0 = std::clamp(static_cast<int32_t>(std::floor(min_x)), 0, width - 1);
        const int32_t by0 = std::clamp(static_cast<int32_t>(std::floor(min_y)), 0, height - 1);
        const int32_t bx1 = std::clamp(static_cast<int32_t>(std::ceil(max_x)), 0, width - 1);
        const int32_t by1 = std::clamp(static_cast<int32_t>(std::ceil(max_y)), 0, height - 1);

        #pragma omp parallel for schedule(static)
        for (int32_t y = by0; y <= by1; ++y) {
            uint8_t* drow = dst_pixels + static_cast<size_t>(y) * width * channels;
            for (int32_t x = bx0; x <= bx1; ++x) {
                float u = 0.0f, v = 0.0f;
                sim.forward(static_cast<float>(x), static_cast<float>(y), u, v);
                if (u < 0.0f || u > 511.0f || v < 0.0f || v > 511.0f) continue;

                // Border feather (zero hard square edge) x soft elliptical face envelope
                const float border_u = std::min(smoothstep(24.0f, 92.0f, u), smoothstep(24.0f, 92.0f, 511.0f - u));
                const float border_v = std::min(smoothstep(24.0f, 92.0f, v), smoothstep(24.0f, 92.0f, 511.0f - v));
                const float ex = (u - 256.0f) / 226.0f;
                const float ey = (v - 262.0f) / 236.0f;
                const float er = std::sqrt(ex * ex + ey * ey);
                const float ellip = 1.0f - smoothstep(0.68f, 1.00f, er);
                const float mask = border_u * border_v * ellip * blend_strength;
                if (mask <= 0.002f) continue;

                float rest_rgb[3];
                sample_bicubic_rgb(restored_512.data(), 512, 512, 3, u, v, rest_rgb);
                uint8_t* px = drow + static_cast<size_t>(x) * channels;
                const float inv_m = 1.0f - mask;
                for (int c = 0; c < 3; ++c) {
                    const float blended = static_cast<float>(px[c]) * inv_m + rest_rgb[c] * mask;
                    px[c] = static_cast<uint8_t>(std::clamp(blended + 0.5f, 0.0f, 255.0f));
                }
            }
        }
        ++restored_count;
    }

    if (out_faces) *out_faces = restored_count;
    return 0;
#else
    (void)strength;
    lumina::set_last_error("Built without ncnn backend");
    return -1;
#endif
} catch (const std::bad_alloc&) {
    lumina::set_last_error("Out of memory in lumina_restore_faces");
    return -10;
} catch (const std::exception& e) {
    lumina::set_last_error(e.what());
    return -11;
} catch (...) {
    lumina::set_last_error("Unexpected exception in lumina_restore_faces");
    return -11;
}

} // extern "C"
