#include "internal.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <exception>
#include <memory>
#include <mutex>
#include <new>
#include <unordered_map>
#include <vector>

#if LUMINA_HAS_NCNN && NCNN_VULKAN
#include <command.h>
#include <pipeline.h>
#endif

namespace lumina {

namespace {
inline uint8_t clamp_u8(float v) {
    if (v <= 0.0f) return 0;
    if (v >= 255.0f) return 255;
    return static_cast<uint8_t>(v + 0.5f);
}

// High-craft 5x5 edge-preserving bilateral denoise (radius 2, OpenMP parallel).
// Noticeably cleans sensor noise / JPEG grain on upscaled images while keeping edges intact.
void bilateral_denoise_5x5_pass(
    const uint8_t* src,
    uint8_t* dst,
    int32_t w,
    int32_t h,
    int32_t ch,
    float strength
) {
    const float s = std::clamp(strength, 0.0f, 1.0f);
    // Color sigma scales across RGB Euclidean distance so flat/noisy regions blend cleanly
    // while strong edges (delta > sigma_color) remain sharp.
    const float sigma_color = 20.0f + s * 78.0f;
    const float inv_2sigma2 = 1.0f / (2.0f * sigma_color * sigma_color);
    const int32_t color_ch = std::min(ch, 3);
    static constexpr float kSpatial[5] = {0.35f, 0.78f, 1.0f, 0.78f, 0.35f};

    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < h; ++y) {
        for (int32_t x = 0; x < w; ++x) {
            const uint8_t* center = src + (static_cast<size_t>(y) * w + x) * ch;
            const float c0 = static_cast<float>(center[0]);
            const float c1 = color_ch > 1 ? static_cast<float>(center[1]) : c0;
            const float c2 = color_ch > 2 ? static_cast<float>(center[2]) : c0;
            float acc[3] = {0.0f, 0.0f, 0.0f};
            float wsum = 0.0f;

            for (int32_t dy = -2; dy <= 2; ++dy) {
                const int32_t ny = std::clamp(y + dy, 0, h - 1);
                const float wy = kSpatial[dy + 2];
                const uint8_t* row = src + (static_cast<size_t>(ny) * w) * ch;
                for (int32_t dx = -2; dx <= 2; ++dx) {
                    const int32_t nx = std::clamp(x + dx, 0, w - 1);
                    const uint8_t* p = row + static_cast<size_t>(nx) * ch;
                    const float d0 = static_cast<float>(p[0]) - c0;
                    const float d1 = (color_ch > 1 ? static_cast<float>(p[1]) : static_cast<float>(p[0])) - c1;
                    const float d2 = (color_ch > 2 ? static_cast<float>(p[2]) : static_cast<float>(p[0])) - c2;
                    const float diff2 = d0 * d0 + d1 * d1 + d2 * d2;
                    const float weight = (wy * kSpatial[dx + 2]) * std::exp(-diff2 * inv_2sigma2);
                    acc[0] += p[0] * weight;
                    if (color_ch > 1) acc[1] += p[1] * weight;
                    if (color_ch > 2) acc[2] += p[2] * weight;
                    wsum += weight;
                }
            }

            uint8_t* out = dst + (static_cast<size_t>(y) * w + x) * ch;
            const float inv_w = 1.0f / std::max(wsum, 1e-6f);
            // Smooth perceptual blend curve so 25% is subtle and 100% is unmistakably smooth
            // Limit smoothing on fine ridges at low and moderate settings.
            const float contrast = std::max({std::abs(c0 - acc[0] * inv_w),
                std::abs(c1 - acc[1] * inv_w), std::abs(c2 - acc[2] * inv_w)});
            const float blend = s / (1.f + (1.f - s) * contrast * 0.24f);
            for (int32_t c = 0; c < color_ch; ++c) {
                const float filtered = acc[c] * inv_w;
                out[c] = clamp_u8(center[c] * (1.0f - blend) + filtered * blend);
            }
            if (ch == 4) out[3] = center[3];
        }
    }
}

void fast_denoise(
    const uint8_t* src,
    uint8_t* dst,
    int32_t w,
    int32_t h,
    int32_t ch,
    float strength
) {
    const float s = std::clamp(strength, 0.0f, 1.0f);
    bilateral_denoise_5x5_pass(src, dst, w, h, ch, s);
    // For medium-to-strong denoise (>45%), apply a second 5x5 refinement pass so upscaled
    // 2x/4x grain is visibly cleaned without muddying structural edges.
    if (s > 0.45f) {
        std::vector<uint8_t> tmp(dst, dst + static_cast<size_t>(w) * h * ch);
        bilateral_denoise_5x5_pass(tmp.data(), dst, w, h, ch, (s - 0.35f) / 0.65f);
    }
}

// Separable 5x5 Gaussian Unsharp Mask (USM) sharpening (kernel [1, 4, 6, 4, 1] / 16).
// Produces crisp, clearly visible micro-contrast across upscaled edges with halo clamping.
void fast_usm_sharpen(
    const uint8_t* src,
    uint8_t* dst,
    int32_t w,
    int32_t h,
    int32_t ch,
    float strength, const LuminaPostV2* tuning
) {
    const float s = std::clamp(strength, 0.0f, 1.0f);
    // Effective USM amount: 0% -> 0, 15% -> 0.54 (crisp), 50% -> 1.80 (sharp), 100% -> 3.60 (high clarity)
    const float amount = s * 3.6f;
    const float halo_cap = 35.0f + s * 65.0f;
    const int32_t color_ch = std::min(ch, 3);
    const size_t total = static_cast<size_t>(w) * h * color_ch;
    std::vector<float> tmp_h(total);

    // Horizontal 5-tap Gaussian blur
    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < h; ++y) {
        const uint8_t* row = src + (static_cast<size_t>(y) * w) * ch;
        float* out_row = tmp_h.data() + (static_cast<size_t>(y) * w) * color_ch;
        for (int32_t x = 0; x < w; ++x) {
            const int32_t x0 = std::max(0, x - 2);
            const int32_t x1 = std::max(0, x - 1);
            const int32_t x3 = std::min(w - 1, x + 1);
            const int32_t x4 = std::min(w - 1, x + 2);
            const uint8_t* p0 = row + static_cast<size_t>(x0) * ch;
            const uint8_t* p1 = row + static_cast<size_t>(x1) * ch;
            const uint8_t* p2 = row + static_cast<size_t>(x) * ch;
            const uint8_t* p3 = row + static_cast<size_t>(x3) * ch;
            const uint8_t* p4 = row + static_cast<size_t>(x4) * ch;
            float* o = out_row + static_cast<size_t>(x) * color_ch;
            for (int32_t c = 0; c < color_ch; ++c) {
                o[c] = (p0[c] + 4.0f * p1[c] + 6.0f * p2[c] + 4.0f * p3[c] + p4[c]) * 0.0625f;
            }
        }
    }

    // Vertical 5-tap Gaussian blur + luminance-domain USM & ghost-free 2D clarity/detail/edge
    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < h; ++y) {
        const int32_t y0 = std::max(0, y - 2);
        const int32_t y1 = std::max(0, y - 1);
        const int32_t y3 = std::min(h - 1, y + 1);
        const int32_t y4 = std::min(h - 1, y + 2);
        const int32_t ym4 = std::max(0, y - 4);
        const int32_t yp4 = std::min(h - 1, y + 4);
        const float* r0 = tmp_h.data() + (static_cast<size_t>(y0) * w) * color_ch;
        const float* r1 = tmp_h.data() + (static_cast<size_t>(y1) * w) * color_ch;
        const float* r2 = tmp_h.data() + (static_cast<size_t>(y) * w) * color_ch;
        const float* r3 = tmp_h.data() + (static_cast<size_t>(y3) * w) * color_ch;
        const float* r4 = tmp_h.data() + (static_cast<size_t>(y4) * w) * color_ch;
        const float* rm4 = tmp_h.data() + (static_cast<size_t>(ym4) * w) * color_ch;
        const float* rp4 = tmp_h.data() + (static_cast<size_t>(yp4) * w) * color_ch;
        const uint8_t* src_prev = src + (static_cast<size_t>(y1) * w) * ch;
        const uint8_t* src_row = src + (static_cast<size_t>(y) * w) * ch;
        const uint8_t* src_next = src + (static_cast<size_t>(y3) * w) * ch;
        uint8_t* dst_row = dst + (static_cast<size_t>(y) * w) * ch;

        auto px_luma = [&](const uint8_t* p) -> float {
            if (color_ch < 3) return static_cast<float>(p[0]);
            return 0.2126f * p[0] + 0.7152f * p[1] + 0.0722f * p[2];
        };
        auto f_luma = [&](const float* row_f, int32_t xi) -> float {
            const float* p = row_f + static_cast<size_t>(xi) * color_ch;
            if (color_ch < 3) return p[0];
            return 0.2126f * p[0] + 0.7152f * p[1] + 0.0722f * p[2];
        };

        for (int32_t x = 0; x < w; ++x) {
            const uint8_t* c_px = src_row + static_cast<size_t>(x) * ch;
            uint8_t* out = dst_row + static_cast<size_t>(x) * ch;
            const float c_y = px_luma(c_px);
            const float blur_y =
                (f_luma(r0, x) + 4.0f * f_luma(r1, x) + 6.0f * f_luma(r2, x) +
                 4.0f * f_luma(r3, x) + f_luma(r4, x)) * 0.0625f;
            const float high_y = c_y - blur_y;
            float boost = high_y * amount;

            const int32_t xl = std::max(0, x - 1);
            const int32_t xr = std::min(w - 1, x + 1);
            const float yl = px_luma(src_row + static_cast<size_t>(xl) * ch);
            const float yr = px_luma(src_row + static_cast<size_t>(xr) * ch);
            const float yt = px_luma(src_prev + static_cast<size_t>(x) * ch);
            const float yb = px_luma(src_next + static_cast<size_t>(x) * ch);

            if (tuning) {
                const float near_avg = (yl + yr + yt + yb) * 0.25f;
                const float fine = c_y - near_avg;
                const float edge = std::clamp((std::abs(high_y) - 3.f) * .08f, 0.f, 1.f);
                // Smooth isotropic 2D low-pass over already-Gaussian-blurred `tmp_h`
                // (eliminates the old 4-tap sparse +/-5px cross-ghosting artifact).
                const int32_t xm4 = std::max(0, x - 4);
                const int32_t xp4 = std::min(w - 1, x + 4);
                const float row_top = (f_luma(rm4, xm4) + 2.0f * f_luma(rm4, x) + f_luma(rm4, xp4)) * 0.25f;
                const float row_mid = (f_luma(r2, xm4) + 2.0f * f_luma(r2, x) + f_luma(r2, xp4)) * 0.25f;
                const float row_bot = (f_luma(rp4, xm4) + 2.0f * f_luma(rp4, x) + f_luma(rp4, xp4)) * 0.25f;
                const float wide_y = (row_top + 2.0f * row_mid + row_bot) * 0.25f;

                boost += std::clamp((blur_y - wide_y) * tuning->clarity * 0.55f, -10.f, 10.f)
                    + std::clamp((high_y - std::clamp(high_y, -1.5f, 1.5f)) * tuning->unsharp * 1.65f, -16.f, 16.f)
                    + std::clamp(fine * (tuning->detail * (1.f - edge) +
                        tuning->edge * edge) * 1.45f, -14.f, 14.f);
            }

            // Local neighborhood overshoot-damped halo guard (keeps crispness, kills chalky white/black ringing).
            const float lmin = std::min({c_y, yl, yr, yt, yb});
            const float lmax = std::max({c_y, yl, yr, yt, yb});
            const float max_up = (lmax - c_y) + 7.0f + s * 14.0f;
            const float max_dn = (c_y - lmin) + 7.0f + s * 14.0f;
            const float clamped = std::clamp(boost, -std::min(halo_cap, max_dn), std::min(halo_cap, max_up));
            // Luminance-only delta applied uniformly to RGB -> zero chromatic edge fringing.
            for (int32_t c = 0; c < color_ch; ++c) {
                out[c] = clamp_u8(static_cast<float>(c_px[c]) + clamped);
            }
            if (ch == 4) out[3] = c_px[3];
        }
    }
}

// Lightweight 8x8 macroblock boundary deblocking filter
void fast_deblock(uint8_t* buf, int32_t w, int32_t h, int32_t ch) {
    const int32_t color_ch = std::min(ch, 3);
    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < h; ++y) {
        for (int32_t x = 8; x < w - 1; x += 8) {
            uint8_t* left = buf + (static_cast<size_t>(y) * w + (x - 1)) * ch;
            uint8_t* right = buf + (static_cast<size_t>(y) * w + x) * ch;
            for (int32_t c = 0; c < color_ch; ++c) {
                const int32_t diff = static_cast<int32_t>(right[c]) - static_cast<int32_t>(left[c]);
                if (std::abs(diff) > 2 && std::abs(diff) < 22) {
                    const int32_t delta = diff / 4;
                    left[c] = clamp_u8(static_cast<float>(left[c] + delta));
                    right[c] = clamp_u8(static_cast<float>(right[c] - delta));
                }
            }
        }
    }
}

} // namespace

void apply_demoire_cpu(
    const uint8_t* src,
    int32_t width,
    int32_t height,
    int32_t channels,
    float strength,
    uint8_t* dst
) {
    const float s = std::clamp(strength, 0.0f, 1.0f);
    const size_t total = static_cast<size_t>(width) * height * channels;
    if (s <= 0.001f) {
        if (src != dst) std::memcpy(dst, src, total);
        return;
    }

    const size_t npx = static_cast<size_t>(width) * height;
    std::vector<float> y_plane(npx);
    std::vector<float> cb_plane(npx);
    std::vector<float> cr_plane(npx);

    // Step 1: Convert RGB -> BT.709 YCbCr (OpenMP multi-core)
    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < height; ++y) {
        const size_t row_off = static_cast<size_t>(y) * width;
        for (int32_t x = 0; x < width; ++x) {
            const uint8_t* p = src + (row_off + x) * channels;
            const float r = static_cast<float>(p[0]);
            const float g = static_cast<float>(p[1]);
            const float b = static_cast<float>(p[2]);
            const float luma = 0.2126f * r + 0.7152f * g + 0.0722f * b;
            y_plane[row_off + x] = luma;
            cb_plane[row_off + x] = (b - luma) * 0.5389f;
            cr_plane[row_off + x] = (r - luma) * 0.6350f;
        }
    }

    // Step 2: 7x7 Luma-Guided Cross-Bilateral Chroma Demoire (kills stocking rainbow
    // magenta/green moire interference while preserving lips/eyes/hair edges!)
    std::vector<float> cb_out(npx);
    std::vector<float> cr_out(npx);
    const float sigma_y_chroma = 14.0f + s * 18.0f;
    const float inv_2sy_c = 1.0f / (2.0f * sigma_y_chroma * sigma_y_chroma);
    const float chroma_blend = std::clamp(0.45f + 0.55f * s, 0.0f, 1.0f);
    static constexpr float kSpatial7[7] = {0.25f, 0.55f, 0.85f, 1.0f, 0.85f, 0.55f, 0.25f};

    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < height; ++y) {
        const size_t row_off = static_cast<size_t>(y) * width;
        for (int32_t x = 0; x < width; ++x) {
            const float cy = y_plane[row_off + x];
            float acc_cb = 0.0f;
            float acc_cr = 0.0f;
            float wsum = 0.0f;
            for (int32_t dy = -3; dy <= 3; ++dy) {
                const int32_t ny = std::clamp(y + dy, 0, height - 1);
                const float wy = kSpatial7[dy + 3];
                const size_t nrow = static_cast<size_t>(ny) * width;
                for (int32_t dx = -3; dx <= 3; ++dx) {
                    const int32_t nx = std::clamp(x + dx, 0, width - 1);
                    const size_t nidx = nrow + nx;
                    const float diff_y = y_plane[nidx] - cy;
                    const float w = (wy * kSpatial7[dx + 3]) * std::exp(-(diff_y * diff_y) * inv_2sy_c);
                    acc_cb += cb_plane[nidx] * w;
                    acc_cr += cr_plane[nidx] * w;
                    wsum += w;
                }
            }
            const float inv_w = 1.0f / std::max(wsum, 1e-6f);
            const float c_cb = cb_plane[row_off + x];
            const float c_cr = cr_plane[row_off + x];
            cb_out[row_off + x] = c_cb + (acc_cb * inv_w - c_cb) * chroma_blend;
            cr_out[row_off + x] = c_cr + (acc_cr * inv_w - c_cr) * chroma_blend;
        }
    }
    // Release input chroma planes early to cut peak memory footprint (~40% lower RAM on 4K/8K)
    std::vector<float>().swap(cb_plane);
    std::vector<float>().swap(cr_plane);

    // Step 3: Periodic Oscillation-Selective Luma Anti-Moire Mask
    // Distinguishes alternating fabric weave ripples (high 2nd-order Laplacian vs 1st-order
    // monotonic gradient) from real sharp edges (eyes, lashes, hair) so real details stay crisp.
    std::vector<float> raw_mask(npx, 0.0f);
    #pragma omp parallel for schedule(static)
    for (int32_t y = 1; y < height - 1; ++y) {
        const size_t r_prev = static_cast<size_t>(y - 1) * width;
        const size_t r_curr = static_cast<size_t>(y) * width;
        const size_t r_next = static_cast<size_t>(y + 1) * width;
        for (int32_t x = 1; x < width - 1; ++x) {
            const float c = y_plane[r_curr + x];
            const float l = y_plane[r_curr + x - 1];
            const float r = y_plane[r_curr + x + 1];
            const float t = y_plane[r_prev + x];
            const float b = y_plane[r_next + x];

            const float osc_h = std::fabs(l - 2.0f * c + r);
            const float osc_v = std::fabs(t - 2.0f * c + b);
            const float osc = osc_h + osc_v;
            const float grad = std::fabs(r - l) + std::fabs(b - t);

            // Periodic moire alternates signs -> osc >> grad; true step edge -> grad >= osc
            const float ratio = osc / (grad + 8.0f);
            const float m_ratio = std::clamp((ratio - 0.80f) / 0.85f, 0.0f, 1.0f);
            const float m_energy = std::clamp((osc - 5.0f) / 14.0f, 0.0f, 1.0f);
            raw_mask[r_curr + x] = m_ratio * m_energy;
        }
    }

    std::vector<float> y_out(y_plane);
    const float sigma_y_luma = 18.0f + s * 28.0f;
    const float inv_2sy_l = 1.0f / (2.0f * sigma_y_luma * sigma_y_luma);
    static constexpr float kSpatial5[5] = {0.35f, 0.78f, 1.0f, 0.78f, 0.35f};

    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < height; ++y) {
        const size_t row_off = static_cast<size_t>(y) * width;
        for (int32_t x = 0; x < width; ++x) {
            // 3x3 smoothed oscillation mask prevents harsh transitions on curved fabric
            float mask_sum = 0.0f;
            for (int32_t dy = -1; dy <= 1; ++dy) {
                const int32_t ny = std::clamp(y + dy, 0, height - 1);
                const size_t nrow = static_cast<size_t>(ny) * width;
                for (int32_t dx = -1; dx <= 1; ++dx) {
                    const int32_t nx = std::clamp(x + dx, 0, width - 1);
                    mask_sum += raw_mask[nrow + nx];
                }
            }
            const float mask = mask_sum * (1.0f / 9.0f);
            if (mask <= 0.02f) continue;

            const float cy = y_plane[row_off + x];
            float acc_y = 0.0f;
            float wsum = 0.0f;
            for (int32_t dy = -2; dy <= 2; ++dy) {
                const int32_t ny = std::clamp(y + dy, 0, height - 1);
                const float wy = kSpatial5[dy + 2];
                const size_t nrow = static_cast<size_t>(ny) * width;
                for (int32_t dx = -2; dx <= 2; ++dx) {
                    const int32_t nx = std::clamp(x + dx, 0, width - 1);
                    const float ny_val = y_plane[nrow + nx];
                    const float diff = ny_val - cy;
                    const float w = (wy * kSpatial5[dx + 2]) * std::exp(-(diff * diff) * inv_2sy_l);
                    acc_y += ny_val * w;
                    wsum += w;
                }
            }
            const float smooth_y = acc_y / std::max(wsum, 1e-6f);
            const float blend = std::clamp(mask * s * 0.78f, 0.0f, 0.82f);
            y_out[row_off + x] = cy + (smooth_y - cy) * blend;
        }
    }

    // Step 4: BT.709 YCbCr -> RGB (preserving alpha)
    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < height; ++y) {
        const size_t row_off = static_cast<size_t>(y) * width;
        for (int32_t x = 0; x < width; ++x) {
            const size_t idx = row_off + x;
            const float luma = y_out[idx];
            const float cb = cb_out[idx];
            const float cr = cr_out[idx];
            const float r = luma + 1.5748f * cr;
            const float g = luma - 0.1873f * cb - 0.4681f * cr;
            const float b = luma + 1.8556f * cb;
            uint8_t* out = dst + idx * channels;
            out[0] = clamp_u8(r);
            out[1] = clamp_u8(g);
            out[2] = clamp_u8(b);
            if (channels == 4) {
                out[3] = src[idx * channels + 3];
            }
        }
    }
}

void apply_postprocess_cpu(
    const uint8_t* src,
    int32_t width,
    int32_t height,
    int32_t channels,
    const LuminaPostProcessParams& params,
    uint8_t* dst, const LuminaPostV2* tuning
) {
    const size_t total = static_cast<size_t>(width) * height * channels;
    std::vector<uint8_t> cur(src, src + total);
    std::vector<uint8_t> next(total);

    if (params.demoire_strength > 0.001f) {
        apply_demoire_cpu(cur.data(), width, height, channels, params.demoire_strength, next.data());
        cur.swap(next);
    }
    if (params.deblock_enabled) {
        fast_deblock(cur.data(), width, height, channels);
    }
    if (params.denoise_strength > 0.001f) {
        fast_denoise(cur.data(), next.data(), width, height, channels, params.denoise_strength);
        cur.swap(next);
    }
    const bool extra = tuning && (tuning->clarity > 0 || tuning->unsharp > 0 ||
        tuning->detail > 0 || tuning->edge > 0);
    if (params.sharpen_strength > 0.001f || extra) {
        fast_usm_sharpen(cur.data(), next.data(), width, height, channels, params.sharpen_strength, extra ? tuning : nullptr);
        cur.swap(next);
    }
    if (params.anti_alias_enabled) {
        bilateral_denoise_5x5_pass(cur.data(), next.data(), width, height, channels, 0.14f);
        cur.swap(next);
    }

    std::memcpy(dst, cur.data(), total);
}

#if LUMINA_HAS_NCNN && NCNN_VULKAN
namespace {

// Unpack raw tightly-packed RGB24 bytes (uploaded as uint32 words) into packed RGBA8 uint32 on GPU.
static const char kUnpackRgb24ToU32Comp[] = R"GLSL(
#version 450
layout (binding = 0) readonly buffer rgb_blob { uint rgb_words[]; };
layout (binding = 1) writeonly buffer rgba_blob { uint rgba_out[]; };
layout (push_constant) uniform parameter
{
    int w;
    int h;
} p;

uint load_byte(uint byte_idx)
{
    return (rgb_words[byte_idx >> 2u] >> ((byte_idx & 3u) * 8u)) & 255u;
}

void main()
{
    int gx = int(gl_GlobalInvocationID.x);
    int gy = int(gl_GlobalInvocationID.y);
    if (gx >= p.w || gy >= p.h) return;
    uint px = uint(gy) * uint(p.w) + uint(gx);
    uint b = px * 3u;
    uint r = load_byte(b);
    uint g = load_byte(b + 1u);
    uint bl = load_byte(b + 2u);
    rgba_out[px] = r | (g << 8u) | (bl << 16u) | 0xFF000000u;
}
)GLSL";

// Pack packed RGBA8 uint32 back into tightly-packed RGB24 bytes (4 pixels -> 3 uint32 words, zero atomics).
static const char kPackU32ToRgb24Comp[] = R"GLSL(
#version 450
layout (binding = 0) readonly buffer rgba_blob { uint rgba_in[]; };
layout (binding = 1) writeonly buffer rgb_blob { uint rgb_words[]; };
layout (push_constant) uniform parameter
{
    int total_pixels;
    int total_groups;
    int total_words;
} p;

void main()
{
    uint g = uint(gl_GlobalInvocationID.y) * 1024u + uint(gl_GlobalInvocationID.x);
    if (g >= uint(p.total_groups)) return;
    uint base_px = g * 4u;
    uint last_px = uint(p.total_pixels - 1);
    uint u0 = rgba_in[min(base_px, last_px)];
    uint u1 = rgba_in[min(base_px + 1u, last_px)];
    uint u2 = rgba_in[min(base_px + 2u, last_px)];
    uint u3 = rgba_in[min(base_px + 3u, last_px)];

    uint r0 = u0 & 255u, g0 = (u0 >> 8u) & 255u, b0 = (u0 >> 16u) & 255u;
    uint r1 = u1 & 255u, g1 = (u1 >> 8u) & 255u, b1 = (u1 >> 16u) & 255u;
    uint r2 = u2 & 255u, g2 = (u2 >> 8u) & 255u, b2 = (u2 >> 16u) & 255u;
    uint r3 = u3 & 255u, g3 = (u3 >> 8u) & 255u, b3 = (u3 >> 16u) & 255u;

    uint wb = g * 3u;
    if (wb < uint(p.total_words))      rgb_words[wb]      = r0 | (g0 << 8u) | (b0 << 16u) | (r1 << 24u);
    if (wb + 1u < uint(p.total_words)) rgb_words[wb + 1u] = g1 | (b1 << 8u) | (r2 << 16u) | (g2 << 24u);
    if (wb + 2u < uint(p.total_words)) rgb_words[wb + 2u] = b2 | (r3 << 8u) | (g3 << 16u) | (b3 << 24u);
}
)GLSL";

// Lightweight 8x8 macroblock boundary deblocking filter (bit-exact match to CPU fast_deblock).
static const char kDeblockComp[] = R"GLSL(
#version 450
layout (binding = 0) readonly buffer src_blob { uint src_px[]; };
layout (binding = 1) writeonly buffer dst_blob { uint dst_px[]; };
layout (push_constant) uniform parameter
{
    int w;
    int h;
} p;

int deblock_chan(int left_c, int right_c, bool is_left)
{
    int diff = right_c - left_c;
    if (abs(diff) > 2 && abs(diff) < 22)
    {
        int delta = diff / 4;
        return clamp(is_left ? (left_c + delta) : (right_c - delta), 0, 255);
    }
    return is_left ? left_c : right_c;
}

void main()
{
    int gx = int(gl_GlobalInvocationID.x);
    int gy = int(gl_GlobalInvocationID.y);
    if (gx >= p.w || gy >= p.h) return;
    int idx = gy * p.w + gx;
    uint cur = src_px[idx];
    bool is_left = ((gx & 7) == 7) && ((gx + 1) < (p.w - 1));
    bool is_right = (gx >= 8) && ((gx & 7) == 0) && (gx < (p.w - 1));
    if (!is_left && !is_right)
    {
        dst_px[idx] = cur;
        return;
    }
    uint lp = is_left ? cur : src_px[idx - 1];
    uint rp = is_left ? src_px[idx + 1] : cur;
    uint r = uint(deblock_chan(int(lp & 255u), int(rp & 255u), is_left));
    uint g = uint(deblock_chan(int((lp >> 8u) & 255u), int((rp >> 8u) & 255u), is_left));
    uint b = uint(deblock_chan(int((lp >> 16u) & 255u), int((rp >> 16u) & 255u), is_left));
    uint a = cur & 0xFF000000u;
    dst_px[idx] = r | (g << 8u) | (b << 16u) | a;
}
)GLSL";

// 5x5 edge-preserving bilateral denoise (exact match to CPU bilateral_denoise_5x5_pass).
static const char kBilateral5x5Comp[] = R"GLSL(
#version 450
layout (binding = 0) readonly buffer src_blob { uint src_px[]; };
layout (binding = 1) writeonly buffer dst_blob { uint dst_px[]; };
layout (push_constant) uniform parameter
{
    int w;
    int h;
    float strength;
    float inv_2sigma2;
} p;

vec3 unpack_rgb(uint u)
{
    return vec3(float(u & 255u), float((u >> 8u) & 255u), float((u >> 16u) & 255u));
}

void main()
{
    int gx = int(gl_GlobalInvocationID.x);
    int gy = int(gl_GlobalInvocationID.y);
    if (gx >= p.w || gy >= p.h) return;

    const float kSpatial[5] = float[5](0.35, 0.78, 1.0, 0.78, 0.35);
    int cidx = gy * p.w + gx;
    uint cu = src_px[cidx];
    vec3 c = unpack_rgb(cu);
    vec3 acc = vec3(0.0);
    float wsum = 0.0;

    for (int dy = -2; dy <= 2; ++dy)
    {
        int ny = clamp(gy + dy, 0, p.h - 1);
        float wy = kSpatial[dy + 2];
        int row = ny * p.w;
        for (int dx = -2; dx <= 2; ++dx)
        {
            int nx = clamp(gx + dx, 0, p.w - 1);
            vec3 q = unpack_rgb(src_px[row + nx]);
            vec3 d = q - c;
            float diff2 = dot(d, d);
            float w = (wy * kSpatial[dx + 2]) * exp(-diff2 * p.inv_2sigma2);
            acc += q * w;
            wsum += w;
        }
    }

    vec3 filtered = acc / max(wsum, 1e-6);
    vec3 diff = abs(c - filtered);
    float contrast = max(diff.r, max(diff.g, diff.b));
    float s = p.strength;
    float blend = s / (1.0 + (1.0 - s) * contrast * 0.24);
    vec3 res = clamp(floor(mix(c, filtered, blend) + 0.5), 0.0, 255.0);
    dst_px[cidx] = uint(res.r) | (uint(res.g) << 8u) | (uint(res.b) << 16u) | (cu & 0xFF000000u);
}
)GLSL";

// Separable 5-tap horizontal Gaussian blur ([1, 4, 6, 4, 1] / 16) for USM + V2 tuning.
static const char kUsmBlurHComp[] = R"GLSL(
#version 450
layout (binding = 0) readonly buffer src_blob { uint src_px[]; };
layout (binding = 1) writeonly buffer tmp_blob { vec4 tmp_data[]; };
layout (push_constant) uniform parameter
{
    int w;
    int h;
} p;

vec3 unpack_rgb(uint u)
{
    return vec3(float(u & 255u), float((u >> 8u) & 255u), float((u >> 16u) & 255u));
}

void main()
{
    int gx = int(gl_GlobalInvocationID.x);
    int gy = int(gl_GlobalInvocationID.y);
    if (gx >= p.w || gy >= p.h) return;
    int row = gy * p.w;
    vec3 p0 = unpack_rgb(src_px[row + max(0, gx - 2)]);
    vec3 p1 = unpack_rgb(src_px[row + max(0, gx - 1)]);
    vec3 p2 = unpack_rgb(src_px[row + gx]);
    vec3 p3 = unpack_rgb(src_px[row + min(p.w - 1, gx + 1)]);
    vec3 p4 = unpack_rgb(src_px[row + min(p.w - 1, gx + 2)]);
    vec3 b = (p0 + 4.0 * p1 + 6.0 * p2 + 4.0 * p3 + p4) * 0.0625;
    tmp_data[row + gx] = vec4(b, 0.0);
}
)GLSL";

// Separable 5-tap vertical Gaussian blur + USM + V2 Clarity / Unsharp / Detail / Edge.
static const char kUsmFinishVComp[] = R"GLSL(
#version 450
layout (binding = 0) readonly buffer src_blob { uint src_px[]; };
layout (binding = 1) readonly buffer tmp_blob { vec4 tmp_data[]; };
layout (binding = 2) writeonly buffer dst_blob { uint dst_px[]; };
layout (push_constant) uniform parameter
{
    int w;
    int h;
    int has_tuning;
    float amount;
    float halo_cap;
    float clarity;
    float unsharp;
    float detail;
    float edge_w;
} p;

vec3 unpack_rgb(uint u)
{
    return vec3(float(u & 255u), float((u >> 8u) & 255u), float((u >> 16u) & 255u));
}

float rgb_luma(vec3 rgb)
{
    return dot(rgb, vec3(0.2126, 0.7152, 0.0722));
}

void main()
{
    int gx = int(gl_GlobalInvocationID.x);
    int gy = int(gl_GlobalInvocationID.y);
    if (gx >= p.w || gy >= p.h) return;

    int y0 = max(0, gy - 2);
    int y1 = max(0, gy - 1);
    int y3 = min(p.h - 1, gy + 1);
    int y4 = min(p.h - 1, gy + 2);
    vec3 blur = (tmp_data[y0 * p.w + gx].rgb
        + 4.0 * tmp_data[y1 * p.w + gx].rgb
        + 6.0 * tmp_data[gy * p.w + gx].rgb
        + 4.0 * tmp_data[y3 * p.w + gx].rgb
        + tmp_data[y4 * p.w + gx].rgb) * 0.0625;

    int idx = gy * p.w + gx;
    uint cu = src_px[idx];
    vec3 c = unpack_rgb(cu);
    float c_y = rgb_luma(c);
    float blur_y = rgb_luma(blur);
    float high_y = c_y - blur_y;
    float boost = high_y * p.amount;

    int left = max(gx - 1, 0);
    int right = min(gx + 1, p.w - 1);
    float yl = rgb_luma(unpack_rgb(src_px[gy * p.w + left]));
    float yr = rgb_luma(unpack_rgb(src_px[gy * p.w + right]));
    float yt = rgb_luma(unpack_rgb(src_px[y1 * p.w + gx]));
    float yb = rgb_luma(unpack_rgb(src_px[y3 * p.w + gx]));

    if (p.has_tuning != 0)
    {
        float near_avg = (yl + yr + yt + yb) * 0.25;
        float fine = c_y - near_avg;
        float edge = clamp((abs(high_y) - 3.0) * 0.08, 0.0, 1.0);

        int xm4 = max(0, gx - 4);
        int xp4 = min(p.w - 1, gx + 4);
        int ym4 = max(0, gy - 4);
        int yp4 = min(p.h - 1, gy + 4);
        float row_top = (rgb_luma(tmp_data[ym4 * p.w + xm4].rgb)
            + 2.0 * rgb_luma(tmp_data[ym4 * p.w + gx].rgb)
            + rgb_luma(tmp_data[ym4 * p.w + xp4].rgb)) * 0.25;
        float row_mid = (rgb_luma(tmp_data[gy * p.w + xm4].rgb)
            + 2.0 * rgb_luma(tmp_data[gy * p.w + gx].rgb)
            + rgb_luma(tmp_data[gy * p.w + xp4].rgb)) * 0.25;
        float row_bot = (rgb_luma(tmp_data[yp4 * p.w + xm4].rgb)
            + 2.0 * rgb_luma(tmp_data[yp4 * p.w + gx].rgb)
            + rgb_luma(tmp_data[yp4 * p.w + xp4].rgb)) * 0.25;
        float wide_y = (row_top + 2.0 * row_mid + row_bot) * 0.25;

        boost += clamp((blur_y - wide_y) * p.clarity * 0.55, -10.0, 10.0)
            + clamp((high_y - clamp(high_y, -1.5, 1.5)) * p.unsharp * 1.65, -16.0, 16.0)
            + clamp(fine * (p.detail * (1.0 - edge) + p.edge_w * edge) * 1.45, -14.0, 14.0);
    }

    float lmin = min(c_y, min(min(yl, yr), min(yt, yb)));
    float lmax = max(c_y, max(max(yl, yr), max(yt, yb)));
    float s = clamp(p.amount / 3.6, 0.0, 1.0);
    float max_up = (lmax - c_y) + 7.0 + s * 14.0;
    float max_dn = (c_y - lmin) + 7.0 + s * 14.0;
    float delta = clamp(boost, -min(p.halo_cap, max_dn), min(p.halo_cap, max_up));
    vec3 res = clamp(floor(c + vec3(delta) + 0.5), 0.0, 255.0);
    dst_px[idx] = uint(res.r) | (uint(res.g) << 8u) | (uint(res.b) << 16u) | (cu & 0xFF000000u);
}
)GLSL";

// Bit-exact BT.601 / BT.709 / BT.2020 studio-swing RGBA8 uint32 -> NV12 (4 bytes/uint32, zero atomics).
static const char kRgbU32ToNv12Comp[] = R"GLSL(
#version 450
layout (binding = 0) readonly buffer rgba_blob { uint rgba_in[]; };
layout (binding = 1) writeonly buffer nv12_blob { uint nv12_out[]; };
layout (push_constant) uniform parameter
{
    int w;
    int h;
    int y_words;
    int total_words;
    int uv_pairs_total;
    int color_matrix;
} p;

void matrix_coeffs(out ivec3 cy, out ivec3 cu, out ivec3 cv)
{
    if (p.color_matrix == 1)
    {
        cy = ivec3(47, 157, 16);
        cu = ivec3(-26, -86, 112);
        cv = ivec3(112, -102, -10);
    }
    else if (p.color_matrix == 2)
    {
        cy = ivec3(58, 149, 13);
        cu = ivec3(-31, -81, 112);
        cv = ivec3(112, -103, -9);
    }
    else
    {
        cy = ivec3(66, 129, 25);
        cu = ivec3(-38, -74, 112);
        cv = ivec3(112, -94, -18);
    }
}

uint luma_u8(uint px, ivec3 cy)
{
    int r = int(px & 255u);
    int g = int((px >> 8u) & 255u);
    int b = int((px >> 16u) & 255u);
    return uint(clamp(((cy.x * r + cy.y * g + cy.z * b + 128) >> 8) + 16, 16, 235));
}

uint uv_pair_u16(uint pair_idx, ivec3 cu, ivec3 cv)
{
    uint half_w = uint(p.w >> 1);
    uint ux = pair_idx % half_w;
    uint uy = pair_idx / half_w;
    uint row0 = (uy * 2u) * uint(p.w) + (ux * 2u);
    uint row1 = row0 + uint(p.w);
    uint p00 = rgba_in[row0];
    uint p01 = rgba_in[row0 + 1u];
    uint p10 = rgba_in[row1];
    uint p11 = rgba_in[row1 + 1u];

    int r = (int(p00 & 255u) + int(p01 & 255u) + int(p10 & 255u) + int(p11 & 255u) + 2) >> 2;
    int g = (int((p00 >> 8u) & 255u) + int((p01 >> 8u) & 255u) + int((p10 >> 8u) & 255u) + int((p11 >> 8u) & 255u) + 2) >> 2;
    int b = (int((p00 >> 16u) & 255u) + int((p01 >> 16u) & 255u) + int((p10 >> 16u) & 255u) + int((p11 >> 16u) & 255u) + 2) >> 2;

    int cb = clamp(((cu.x * r + cu.y * g + cu.z * b + 128) >> 8) + 128, 16, 240);
    int cr = clamp(((cv.x * r + cv.y * g + cv.z * b + 128) >> 8) + 128, 16, 240);
    return uint(cb) | (uint(cr) << 8u);
}

void main()
{
    uint word_idx = uint(gl_GlobalInvocationID.y) * 1024u + uint(gl_GlobalInvocationID.x);
    if (word_idx >= uint(p.total_words)) return;

    ivec3 cy, cu, cv;
    matrix_coeffs(cy, cu, cv);

    if (word_idx < uint(p.y_words))
    {
        uint base = word_idx * 4u;
        uint y0 = luma_u8(rgba_in[base], cy);
        uint y1 = luma_u8(rgba_in[base + 1u], cy);
        uint y2 = luma_u8(rgba_in[base + 2u], cy);
        uint y3 = luma_u8(rgba_in[base + 3u], cy);
        nv12_out[word_idx] = y0 | (y1 << 8u) | (y2 << 16u) | (y3 << 24u);
    }
    else
    {
        uint pair0 = (word_idx - uint(p.y_words)) * 2u;
        uint lo16 = (pair0 < uint(p.uv_pairs_total)) ? uv_pair_u16(pair0, cu, cv) : 0u;
        uint hi16 = (pair0 + 1u < uint(p.uv_pairs_total)) ? uv_pair_u16(pair0 + 1u, cu, cv) : 0u;
        nv12_out[word_idx] = lo16 | (hi16 << 16u);
    }
}
)GLSL";

// Bit-exact BT.601 / BT.709 / BT.2020 studio-swing RGBA8 uint32 -> 10-bit P010LE (2 uint16/uint32, zero atomics).
static const char kRgbU32ToP010Comp[] = R"GLSL(
#version 450
layout (binding = 0) readonly buffer rgba_blob { uint rgba_in[]; };
layout (binding = 1) writeonly buffer p010_blob { uint p010_out[]; };
layout (push_constant) uniform parameter
{
    int w;
    int h;
    int y_words;
    int total_words;
    int color_matrix;
} p;

void matrix_coeffs(out ivec3 cy, out ivec3 cu, out ivec3 cv)
{
    if (p.color_matrix == 1)
    {
        cy = ivec3(47, 157, 16);
        cu = ivec3(-26, -86, 112);
        cv = ivec3(112, -102, -10);
    }
    else if (p.color_matrix == 2)
    {
        cy = ivec3(58, 149, 13);
        cu = ivec3(-31, -81, 112);
        cv = ivec3(112, -103, -9);
    }
    else
    {
        cy = ivec3(66, 129, 25);
        cu = ivec3(-38, -74, 112);
        cv = ivec3(112, -94, -18);
    }
}

uint luma_p010(uint px, ivec3 cy)
{
    int r = int(px & 255u);
    int g = int((px >> 8u) & 255u);
    int b = int((px >> 16u) & 255u);
    int y10 = clamp(((cy.x * r + cy.y * g + cy.z * b + 32) >> 6) + 64, 64, 940);
    return uint(y10) << 6u;
}

void main()
{
    uint word_idx = uint(gl_GlobalInvocationID.y) * 1024u + uint(gl_GlobalInvocationID.x);
    if (word_idx >= uint(p.total_words)) return;

    ivec3 cy, cu, cv;
    matrix_coeffs(cy, cu, cv);

    if (word_idx < uint(p.y_words))
    {
        uint base = word_idx * 2u;
        uint y0 = luma_p010(rgba_in[base], cy);
        uint y1 = luma_p010(rgba_in[base + 1u], cy);
        p010_out[word_idx] = y0 | (y1 << 16u);
    }
    else
    {
        uint pair_idx = word_idx - uint(p.y_words);
        uint half_w = uint(p.w >> 1);
        uint ux = pair_idx % half_w;
        uint uy = pair_idx / half_w;
        uint row0 = (uy * 2u) * uint(p.w) + (ux * 2u);
        uint row1 = row0 + uint(p.w);
        uint p00 = rgba_in[row0];
        uint p01 = rgba_in[row0 + 1u];
        uint p10 = rgba_in[row1];
        uint p11 = rgba_in[row1 + 1u];

        // Retain full 10-bit sum precision from 2x2 block (0..1020) without dropping low 2 bits
        int r_sum = int(p00 & 255u) + int(p01 & 255u) + int(p10 & 255u) + int(p11 & 255u);
        int g_sum = int((p00 >> 8u) & 255u) + int((p01 >> 8u) & 255u) + int((p10 >> 8u) & 255u) + int((p11 >> 8u) & 255u);
        int b_sum = int((p00 >> 16u) & 255u) + int((p01 >> 16u) & 255u) + int((p10 >> 16u) & 255u) + int((p11 >> 16u) & 255u);

        int cb10 = clamp(((cu.x * r_sum + cu.y * g_sum + cu.z * b_sum + 128) >> 8) + 512, 64, 960);
        int cr10 = clamp(((cv.x * r_sum + cv.y * g_sum + cv.z * b_sum + 128) >> 8) + 512, 64, 960);
        uint cb_u16 = uint(cb10) << 6u;
        uint cr_u16 = uint(cr10) << 6u;
        p010_out[word_idx] = cb_u16 | (cr_u16 << 16u);
    }
}
)GLSL";

// Stage 1 of Vulkan restore_texture: computes low-res signed luminance correction field
// with GPU-resident temporal stabilization across video frames.
static const char kRestoreTexFieldComp[] = R"GLSL(
#version 450
layout (binding = 0) readonly buffer src_blob { uint src_px[]; };
layout (binding = 1) readonly buffer sr_blob { uint sr_px[]; };
layout (binding = 2) readonly buffer prev_blob { vec2 prev_field[]; };
layout (binding = 3) writeonly buffer curr_blob { vec2 curr_field[]; };
layout (push_constant) uniform parameter
{
    int w;
    int h;
    int dw;
    int dh;
    int pair_flag;
    int reuse_flag;
} p;

float luma_of(uint u)
{
    float r = float(u & 255u);
    float g = float((u >> 8u) & 255u);
    float b = float((u >> 16u) & 255u);
    return (54.0 * r + 183.0 * g + 19.0 * b) * (1.0 / 256.0);
}

float sample_src_luma(int x, int y)
{
    int cx = clamp(x, 0, p.w - 1);
    int cy = clamp(y, 0, p.h - 1);
    return luma_of(src_px[cy * p.w + cx]);
}

void main()
{
    int gx = int(gl_GlobalInvocationID.x);
    int gy = int(gl_GlobalInvocationID.y);
    if (gx >= p.w || gy >= p.h) return;

    float center = sample_src_luma(gx, gy);
    float fine = center - 0.25 * (sample_src_luma(gx - 1, gy) + sample_src_luma(gx + 1, gy)
        + sample_src_luma(gx, gy - 1) + sample_src_luma(gx, gy + 1));
    float mid = center - 0.25 * (sample_src_luma(gx - 2, gy) + sample_src_luma(gx + 2, gy)
        + sample_src_luma(gx, gy - 2) + sample_src_luma(gx, gy + 2));

    uint xx = ((2u * uint(gx) + 1u) * uint(p.dw)) / (2u * uint(p.w));
    uint yy = ((2u * uint(gy) + 1u) * uint(p.dh)) / (2u * uint(p.h));
    uint qidx = yy * uint(p.dw) + xx;
    float estimate;
    if (p.pair_flag != 0)
    {
        estimate = 0.25 * (luma_of(sr_px[qidx])
            + luma_of(sr_px[qidx - 1u])
            + luma_of(sr_px[qidx - uint(p.dw)])
            + luma_of(sr_px[qidx - uint(p.dw) - 1u]));
    }
    else
    {
        estimate = luma_of(sr_px[qidx]);
    }

    float delta = center - estimate;
    float band = 0.7 * fine + 0.3 * mid;
    float mask = clamp((abs(band) - 1.5) * 0.25, 0.0, 1.0)
        * clamp((64.0 - abs(fine)) / 32.0, 0.0, 1.0);
    float mag = min(abs(delta) * 1.65, 0.65 * abs(band) + 0.85 * abs(delta));
    float residual = (band * delta > 0.0) ? ((delta >= 0.0) ? mag : -mag) : 0.0;
    float correction = mask * clamp(residual, -18.0, 18.0);

    int idx = gy * p.w + gx;
    if (p.reuse_flag != 0)
    {
        vec2 prev = prev_field[idx];
        if (abs(center - prev.x) < 3.0 && abs(correction - prev.y) < 4.0)
        {
            correction += 0.4 * (prev.y - correction);
        }
    }
    curr_field[idx] = vec2(center, correction);
}
)GLSL";

// Stage 2 of Vulkan restore_texture: bilinearly upsamples correction & source base onto high-res SR frame.
static const char kRestoreTexApplyComp[] = R"GLSL(
#version 450
layout (binding = 0) readonly buffer src_blob { uint src_px[]; };
layout (binding = 1) readonly buffer sr_blob { uint sr_px[]; };
layout (binding = 2) readonly buffer field_blob { vec2 field_data[]; };
layout (binding = 3) writeonly buffer dst_blob { uint dst_px[]; };
layout (push_constant) uniform parameter
{
    int w;
    int h;
    int dw;
    int dh;
    float ai;
    float keep;
    int blend_ai;
} p;

vec3 unpack_rgb(uint u)
{
    return vec3(float(u & 255u), float((u >> 8u) & 255u), float((u >> 16u) & 255u));
}

void main()
{
    int gx = int(gl_GlobalInvocationID.x);
    int gy = int(gl_GlobalInvocationID.y);
    if (gx >= p.dw || gy >= p.dh) return;

    float px = clamp((float(gx) + 0.5) * float(p.w) / float(p.dw) - 0.5, 0.0, float(p.w - 1));
    float py = clamp((float(gy) + 0.5) * float(p.h) / float(p.dh) - 0.5, 0.0, float(p.h - 1));
    int ulo = int(px);
    int uhi = min(ulo + 1, p.w - 1);
    float ut = px - float(ulo);
    int vlo = int(py);
    int vhi = min(vlo + 1, p.h - 1);
    float vt = py - float(vlo);

    int row_lo = vlo * p.w;
    int row_hi = vhi * p.w;
    float top_c = mix(field_data[row_lo + ulo].y, field_data[row_lo + uhi].y, ut);
    float bot_c = mix(field_data[row_hi + ulo].y, field_data[row_hi + uhi].y, ut);
    float add = p.keep * mix(top_c, bot_c, vt);

    int idx = gy * p.dw + gx;
    uint cu = sr_px[idx];
    vec3 sr = unpack_rgb(cu);
    vec3 res;
    if (p.blend_ai != 0)
    {
        vec3 p0 = unpack_rgb(src_px[row_lo + ulo]);
        vec3 p1 = unpack_rgb(src_px[row_lo + uhi]);
        vec3 p2 = unpack_rgb(src_px[row_hi + ulo]);
        vec3 p3 = unpack_rgb(src_px[row_hi + uhi]);
        vec3 base = mix(mix(p0, p1, ut), mix(p2, p3, ut), vt);
        res = clamp(floor(base + (sr - base) * p.ai + add + 0.5), 0.0, 255.0);
    }
    else
    {
        res = clamp(floor(sr + add + 0.5), 0.0, 255.0);
    }
    dst_px[idx] = uint(res.r) | (uint(res.g) << 8u) | (uint(res.b) << 16u) | (cu & 0xFF000000u);
}
)GLSL";

struct VkPostPipelines {
    ncnn::VulkanDevice* vkdev = nullptr;
    ncnn::VkAllocator* shared_blob_alloc = nullptr;
    ncnn::VkAllocator* shared_staging_alloc = nullptr;
    ncnn::Pipeline* unpack_rgb24 = nullptr;
    ncnn::Pipeline* pack_rgb24 = nullptr;
    ncnn::Pipeline* deblock = nullptr;
    ncnn::Pipeline* bilateral = nullptr;
    ncnn::Pipeline* usm_h = nullptr;
    ncnn::Pipeline* usm_v = nullptr;
    ncnn::Pipeline* rgb_to_nv12 = nullptr;
    ncnn::Pipeline* rgb_to_p010 = nullptr;
    ncnn::Pipeline* restore_field = nullptr;
    ncnn::Pipeline* restore_apply = nullptr;
    bool ready = false;
    std::mutex exec_mutex;

    ~VkPostPipelines() {
        delete unpack_rgb24;
        delete pack_rgb24;
        delete deblock;
        delete bilateral;
        delete usm_h;
        delete usm_v;
        delete rgb_to_nv12;
        delete rgb_to_p010;
        delete restore_field;
        delete restore_apply;
        if (vkdev) {
            if (shared_blob_alloc) {
                shared_blob_alloc->clear();
                vkdev->reclaim_blob_allocator(shared_blob_alloc);
            }
            if (shared_staging_alloc) {
                shared_staging_alloc->clear();
                vkdev->reclaim_staging_allocator(shared_staging_alloc);
            }
        }
    }
};

std::mutex g_post_vk_map_mutex;
std::unordered_map<ncnn::VulkanDevice*, std::unique_ptr<VkPostPipelines>> g_post_vk_map;

ncnn::Pipeline* compile_post_pipeline(
    const ncnn::VulkanDevice* vkdev,
    const char* src,
    size_t len,
    int lx,
    int ly
) {
    ncnn::Option opt;
    opt.use_vulkan_compute = true;
    opt.use_fp16_packed = false;
    opt.use_fp16_storage = false;
    opt.use_fp16_arithmetic = false;
    opt.use_packing_layout = false;
    std::vector<uint32_t> spirv;
    if (ncnn::compile_spirv_module(src, static_cast<int>(len), opt, spirv) != 0 || spirv.empty()) {
        return nullptr;
    }
    auto* pipe = new ncnn::Pipeline(vkdev);
    pipe->set_local_size_xyz(lx, ly, 1);
    std::vector<ncnn::vk_specialization_type> specs;
    if (pipe->create(spirv.data(), spirv.size() * 4, specs) != 0) {
        delete pipe;
        return nullptr;
    }
    return pipe;
}

VkPostPipelines* get_or_create_post_pipelines(ncnn::VulkanDevice* vkdev) {
    if (!vkdev) return nullptr;
    std::lock_guard<std::mutex> lock(g_post_vk_map_mutex);
    auto& slot = g_post_vk_map[vkdev];
    if (slot) return slot->ready ? slot.get() : nullptr;

    auto p = std::make_unique<VkPostPipelines>();
    p->vkdev = vkdev;
    p->shared_blob_alloc = vkdev->acquire_blob_allocator();
    p->shared_staging_alloc = vkdev->acquire_staging_allocator();
    p->unpack_rgb24 = compile_post_pipeline(vkdev, kUnpackRgb24ToU32Comp, sizeof(kUnpackRgb24ToU32Comp) - 1, 8, 8);
    p->pack_rgb24 = compile_post_pipeline(vkdev, kPackU32ToRgb24Comp, sizeof(kPackU32ToRgb24Comp) - 1, 16, 4);
    p->deblock = compile_post_pipeline(vkdev, kDeblockComp, sizeof(kDeblockComp) - 1, 8, 8);
    p->bilateral = compile_post_pipeline(vkdev, kBilateral5x5Comp, sizeof(kBilateral5x5Comp) - 1, 8, 8);
    p->usm_h = compile_post_pipeline(vkdev, kUsmBlurHComp, sizeof(kUsmBlurHComp) - 1, 8, 8);
    p->usm_v = compile_post_pipeline(vkdev, kUsmFinishVComp, sizeof(kUsmFinishVComp) - 1, 8, 8);
    p->rgb_to_nv12 = compile_post_pipeline(vkdev, kRgbU32ToNv12Comp, sizeof(kRgbU32ToNv12Comp) - 1, 16, 4);
    p->rgb_to_p010 = compile_post_pipeline(vkdev, kRgbU32ToP010Comp, sizeof(kRgbU32ToP010Comp) - 1, 16, 4);
    p->restore_field = compile_post_pipeline(vkdev, kRestoreTexFieldComp, sizeof(kRestoreTexFieldComp) - 1, 8, 8);
    p->restore_apply = compile_post_pipeline(vkdev, kRestoreTexApplyComp, sizeof(kRestoreTexApplyComp) - 1, 8, 8);

    p->ready = (p->shared_blob_alloc && p->shared_staging_alloc &&
                p->unpack_rgb24 && p->pack_rgb24 && p->deblock && p->bilateral &&
                p->usm_h && p->usm_v && p->rgb_to_nv12 && p->rgb_to_p010 &&
                p->restore_field && p->restore_apply);
    VkPostPipelines* ret = p->ready ? p.get() : nullptr;
    slot = std::move(p);
    return ret;
}

ncnn::Option make_raw_vk_opt(ncnn::VkAllocator* b_alloc, ncnn::VkAllocator* s_alloc) {
    ncnn::Option opt;
    opt.use_vulkan_compute = true;
    opt.use_fp16_packed = false;
    opt.use_fp16_storage = false;
    opt.use_fp16_arithmetic = false;
    opt.use_packing_layout = false;
    opt.blob_vkallocator = b_alloc;
    opt.workspace_vkallocator = b_alloc;
    opt.staging_vkallocator = s_alloc;
    return opt;
}

// Upload RGB24 or RGBA8 host pixels into a GPU-resident RGBA8 uint32 VkMat (w x h).
// For 4-byte-aligned RGB24 (e.g. 720p/1080p/4K), uploads raw bytes with ZERO CPU pack loop!
bool record_upload_pixels_to_u32(
    const VkPostPipelines* pipes,
    ncnn::VkCompute& cmd,
    const ncnn::Option& raw_opt,
    const uint8_t* pixels,
    int32_t w,
    int32_t h,
    int32_t channels,
    std::vector<uint32_t>& pad_scratch,
    ncnn::VkMat& vk_u32_out
) {
    const size_t npx = static_cast<size_t>(w) * h;
    if (channels == 4) {
        ncnn::Mat cpu_wrap(w, h, const_cast<void*>(static_cast<const void*>(pixels)), static_cast<size_t>(4u), 1);
        cmd.record_clone(cpu_wrap, vk_u32_out, raw_opt);
        return !vk_u32_out.empty();
    }
    const size_t raw_bytes = npx * 3;
    const int32_t words = static_cast<int32_t>((raw_bytes + 3) / 4);
    const void* src_words_ptr = pixels;
    if ((raw_bytes & 3u) != 0) {
        pad_scratch.assign(static_cast<size_t>(words), 0u);
        std::memcpy(pad_scratch.data(), pixels, raw_bytes);
        src_words_ptr = pad_scratch.data();
    }
    ncnn::Mat cpu_words(words, const_cast<void*>(src_words_ptr), static_cast<size_t>(4u), 1);
    ncnn::VkMat vk_words;
    cmd.record_clone(cpu_words, vk_words, raw_opt);
    vk_u32_out.create(w, h, static_cast<size_t>(4u), 1, raw_opt.blob_vkallocator);
    if (vk_words.empty() || vk_u32_out.empty()) return false;

    std::vector<ncnn::VkMat> bindings(2);
    bindings[0] = vk_words;
    bindings[1] = vk_u32_out;
    std::vector<ncnn::vk_constant_type> cs(2);
    cs[0].i = w;
    cs[1].i = h;
    cmd.record_pipeline(pipes->unpack_rgb24, bindings, cs, vk_u32_out);
    return true;
}

// Record all active V2 post-processing passes into `cmd`, operating in-place via ping-pong VkMats.
bool record_postprocess_passes(
    const VkPostPipelines* pipes,
    ncnn::VkCompute& cmd,
    ncnn::VkAllocator* b_alloc,
    int32_t w,
    int32_t h,
    const LuminaPostProcessParams& params,
    const LuminaPostV2* tuning,
    ncnn::VkMat& vk_cur
) {
    ncnn::VkMat vk_tmp;
    auto ensure_tmp = [&]() -> bool {
        if (vk_tmp.empty()) {
            vk_tmp.create(w, h, static_cast<size_t>(4u), 1, b_alloc);
        }
        return !vk_tmp.empty();
    };

    if (params.deblock_enabled) {
        if (!ensure_tmp()) return false;
        std::vector<ncnn::VkMat> bs = {vk_cur, vk_tmp};
        std::vector<ncnn::vk_constant_type> cs(2);
        cs[0].i = w;
        cs[1].i = h;
        cmd.record_pipeline(pipes->deblock, bs, cs, vk_tmp);
        std::swap(vk_cur, vk_tmp);
    }

    auto record_bilateral = [&](float strength) -> bool {
        if (!ensure_tmp()) return false;
        const float s = std::clamp(strength, 0.0f, 1.0f);
        const float sigma = 20.0f + s * 78.0f;
        const float inv_2s2 = 1.0f / (2.0f * sigma * sigma);
        std::vector<ncnn::VkMat> bs = {vk_cur, vk_tmp};
        std::vector<ncnn::vk_constant_type> cs(4);
        cs[0].i = w;
        cs[1].i = h;
        cs[2].f = s;
        cs[3].f = inv_2s2;
        cmd.record_pipeline(pipes->bilateral, bs, cs, vk_tmp);
        std::swap(vk_cur, vk_tmp);
        return true;
    };

    if (params.denoise_strength > 0.001f) {
        const float s = std::clamp(params.denoise_strength, 0.0f, 1.0f);
        if (!record_bilateral(s)) return false;
        if (s > 0.45f) {
            if (!record_bilateral((s - 0.35f) / 0.65f)) return false;
        }
    }

    const bool extra = tuning && (tuning->clarity > 0.0f || tuning->unsharp > 0.0f ||
        tuning->detail > 0.0f || tuning->edge > 0.0f);
    if (params.sharpen_strength > 0.001f || extra) {
        if (!ensure_tmp()) return false;
        ncnn::VkMat vk_blur_h(w, h, static_cast<size_t>(16u), 1, b_alloc);
        if (vk_blur_h.empty()) return false;

        std::vector<ncnn::VkMat> bs_h = {vk_cur, vk_blur_h};
        std::vector<ncnn::vk_constant_type> cs_h(2);
        cs_h[0].i = w;
        cs_h[1].i = h;
        cmd.record_pipeline(pipes->usm_h, bs_h, cs_h, vk_blur_h);

        const float s = std::clamp(params.sharpen_strength, 0.0f, 1.0f);
        std::vector<ncnn::VkMat> bs_v = {vk_cur, vk_blur_h, vk_tmp};
        std::vector<ncnn::vk_constant_type> cs_v(9);
        cs_v[0].i = w;
        cs_v[1].i = h;
        cs_v[2].i = extra ? 1 : 0;
        cs_v[3].f = s * 3.6f;
        cs_v[4].f = 35.0f + s * 65.0f;
        cs_v[5].f = extra ? tuning->clarity : 0.0f;
        cs_v[6].f = extra ? tuning->unsharp : 0.0f;
        cs_v[7].f = extra ? tuning->detail : 0.0f;
        cs_v[8].f = extra ? tuning->edge : 0.0f;
        cmd.record_pipeline(pipes->usm_v, bs_v, cs_v, vk_tmp);
        std::swap(vk_cur, vk_tmp);
    }

    if (params.anti_alias_enabled) {
        if (!record_bilateral(0.14f)) return false;
    }
    return true;
}

bool record_download_u32_to_pixels(
    const VkPostPipelines* pipes,
    ncnn::VkCompute& cmd,
    const ncnn::Option& raw_opt,
    const ncnn::VkMat& vk_cur,
    int32_t w,
    int32_t h,
    int32_t channels,
    ncnn::Mat& cpu_out
) {
    if (channels == 4) {
        cmd.record_clone(vk_cur, cpu_out, raw_opt);
        return true;
    }
    const int32_t total_px = w * h;
    const int32_t total_groups = (total_px + 3) / 4;
    const int32_t total_words = (total_px * 3 + 3) / 4;
    ncnn::VkMat vk_rgb_words(total_words, static_cast<size_t>(4u), 1, raw_opt.blob_vkallocator);
    if (vk_rgb_words.empty()) return false;

    std::vector<ncnn::VkMat> bs = {vk_cur, vk_rgb_words};
    std::vector<ncnn::vk_constant_type> cs(3);
    cs[0].i = total_px;
    cs[1].i = total_groups;
    cs[2].i = total_words;
    ncnn::VkMat disp;
    disp.w = 1024;
    disp.h = (total_groups + 1023) / 1024;
    disp.c = 1;
    cmd.record_pipeline(pipes->pack_rgb24, bs, cs, disp);
    cmd.record_clone(vk_rgb_words, cpu_out, raw_opt);
    return true;
}

bool record_u32_to_yuv(
    const VkPostPipelines* pipes,
    ncnn::VkCompute& cmd,
    const ncnn::Option& raw_opt,
    const ncnn::VkMat& vk_cur,
    int32_t w,
    int32_t h,
    int32_t color_matrix,
    bool output_10bit,
    ncnn::Mat& cpu_yuv
) {
    if (output_10bit) {
        const int32_t y_words = (w * h) >> 1;
        const int32_t uv_words = (w * h) >> 2;
        const int32_t total_words = y_words + uv_words;
        ncnn::VkMat vk_p010(total_words, static_cast<size_t>(4u), 1, raw_opt.blob_vkallocator);
        if (vk_p010.empty()) return false;
        std::vector<ncnn::VkMat> bs = {vk_cur, vk_p010};
        std::vector<ncnn::vk_constant_type> cs(5);
        cs[0].i = w;
        cs[1].i = h;
        cs[2].i = y_words;
        cs[3].i = total_words;
        cs[4].i = color_matrix;
        ncnn::VkMat disp;
        disp.w = 1024;
        disp.h = (total_words + 1023) / 1024;
        disp.c = 1;
        cmd.record_pipeline(pipes->rgb_to_p010, bs, cs, disp);
        cmd.record_clone(vk_p010, cpu_yuv, raw_opt);
        return true;
    }
    const int32_t y_words = (w * h) >> 2;
    const int32_t uv_pairs_total = (w >> 1) * (h >> 1);
    const int32_t total_bytes = (w * h * 3) >> 1;
    const int32_t total_words = (total_bytes + 3) >> 2;
    ncnn::VkMat vk_nv12(total_words, static_cast<size_t>(4u), 1, raw_opt.blob_vkallocator);
    if (vk_nv12.empty()) return false;

    std::vector<ncnn::VkMat> bs = {vk_cur, vk_nv12};
    std::vector<ncnn::vk_constant_type> cs(6);
    cs[0].i = w;
    cs[1].i = h;
    cs[2].i = y_words;
    cs[3].i = total_words;
    cs[4].i = uv_pairs_total;
    cs[5].i = color_matrix;
    ncnn::VkMat disp;
    disp.w = 1024;
    disp.h = (total_words + 1023) / 1024;
    disp.c = 1;
    cmd.record_pipeline(pipes->rgb_to_nv12, bs, cs, disp);
    cmd.record_clone(vk_nv12, cpu_yuv, raw_opt);
    return true;
}

// Standalone Vulkan postprocess runner (acquires shared Vulkan device safely).
bool apply_postprocess_vk_standalone(
    const uint8_t* src,
    int32_t width,
    int32_t height,
    int32_t channels,
    const LuminaPostProcessParams& params,
    uint8_t* dst,
    const LuminaPostV2* tuning
) {
    const bool has_gpu_ops = params.deblock_enabled != 0 ||
        params.denoise_strength > 0.001f ||
        params.sharpen_strength > 0.001f ||
        params.anti_alias_enabled != 0 ||
        (tuning && (tuning->clarity > 0.0f || tuning->unsharp > 0.0f ||
                    tuning->detail > 0.0f || tuning->edge > 0.0f));
    const size_t total = static_cast<size_t>(width) * height * channels;
    if (!has_gpu_ops && params.demoire_strength <= 0.001f) {
        if (src != dst) std::memcpy(dst, src, total);
        return true;
    }

    std::vector<uint8_t> demoire_buf;
    const uint8_t* input_ptr = src;
    if (params.demoire_strength > 0.001f) {
        demoire_buf.resize(total);
        apply_demoire_cpu(src, width, height, channels, params.demoire_strength, demoire_buf.data());
        input_ptr = demoire_buf.data();
        if (!has_gpu_ops) {
            std::memcpy(dst, input_ptr, total);
            return true;
        }
    }

    int32_t gpu_idx = -1;
    ncnn::VulkanDevice* vkdev = nullptr;
    if (!acquire_shared_vk_device(gpu_idx, vkdev)) return false;
    struct ReleaseGuard { ~ReleaseGuard() { release_shared_vk_device(); } } guard;

    VkPostPipelines* pipes = get_or_create_post_pipelines(vkdev);
    if (!pipes) return false;

    std::lock_guard<std::mutex> exec_lk(pipes->exec_mutex);
    const ncnn::Option raw_opt = make_raw_vk_opt(pipes->shared_blob_alloc, pipes->shared_staging_alloc);
    ncnn::VkCompute cmd(vkdev);
    std::vector<uint32_t> pad_scratch;
    ncnn::VkMat vk_cur;
    ncnn::Mat cpu_out;
    if (!record_upload_pixels_to_u32(pipes, cmd, raw_opt, input_ptr, width, height, channels, pad_scratch, vk_cur) ||
        !record_postprocess_passes(pipes, cmd, pipes->shared_blob_alloc, width, height, params, tuning, vk_cur) ||
        !record_download_u32_to_pixels(pipes, cmd, raw_opt, vk_cur, width, height, channels, cpu_out) ||
        cmd.submit_and_wait() != 0 || cpu_out.empty()) {
        return false;
    }
    std::memcpy(dst, cpu_out.data, total);
    return true;
}

bool rgb24_to_yuv_vk_standalone(
    const uint8_t* rgb24,
    int32_t width,
    int32_t height,
    const LuminaPostV2* post_v2,
    int32_t color_matrix,
    bool output_10bit,
    uint8_t* yuv_dst
) {
    int32_t gpu_idx = -1;
    ncnn::VulkanDevice* vkdev = nullptr;
    if (!acquire_shared_vk_device(gpu_idx, vkdev)) return false;
    struct ReleaseGuard { ~ReleaseGuard() { release_shared_vk_device(); } } guard;

    VkPostPipelines* pipes = get_or_create_post_pipelines(vkdev);
    if (!pipes) return false;

    const uint8_t* input_ptr = rgb24;
    std::vector<uint8_t> demoire_buf;
    if (post_v2 && post_v2->base.demoire_strength > 0.001f) {
        demoire_buf.resize(static_cast<size_t>(width) * height * 3);
        apply_demoire_cpu(rgb24, width, height, 3, post_v2->base.demoire_strength, demoire_buf.data());
        input_ptr = demoire_buf.data();
    }

    std::lock_guard<std::mutex> exec_lk(pipes->exec_mutex);
    const ncnn::Option raw_opt = make_raw_vk_opt(pipes->shared_blob_alloc, pipes->shared_staging_alloc);
    ncnn::VkCompute cmd(vkdev);
    std::vector<uint32_t> pad_scratch;
    ncnn::VkMat vk_cur;
    ncnn::Mat cpu_yuv;
    if (!record_upload_pixels_to_u32(pipes, cmd, raw_opt, input_ptr, width, height, 3, pad_scratch, vk_cur)) {
        return false;
    }
    if (post_v2) {
        if (!record_postprocess_passes(pipes, cmd, pipes->shared_blob_alloc, width, height, post_v2->base, post_v2, vk_cur)) {
            return false;
        }
    }
    if (!record_u32_to_yuv(pipes, cmd, raw_opt, vk_cur, width, height, color_matrix, output_10bit, cpu_yuv) ||
        cmd.submit_and_wait() != 0 || cpu_yuv.empty()) {
        return false;
    }
    const size_t yuv_bytes = output_10bit
        ? (static_cast<size_t>(width) * height * 3)
        : (static_cast<size_t>(width) * height * 3 / 2);
    std::memcpy(yuv_dst, cpu_yuv.data, yuv_bytes);
    return true;
}

} // namespace

void release_postprocess_vk_resources_locked() {
    std::lock_guard<std::mutex> lock(g_post_vk_map_mutex);
    g_post_vk_map.clear();
}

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
) {
    if (!engine.vulkan_ready || !engine.vkdev || !engine.blob_vkallocator || !engine.staging_vkallocator) {
        return false;
    }
    VkPostPipelines* pipes = get_or_create_post_pipelines(engine.vkdev);
    if (!pipes) return false;

    const bool do_restore = run_restore_texture && tuning && clean_src_rgb != nullptr &&
        std::isfinite(tuning->reconstruction) && std::isfinite(tuning->texture) &&
        !(std::clamp(tuning->reconstruction, 0.f, 1.f) >= 1.f && std::clamp(tuning->texture, 0.f, 1.f) <= 0.f);
    const bool do_post = post_after && (
        post_after->denoise_strength > 0.001f ||
        post_after->sharpen_strength > 0.001f ||
        post_after->deblock_enabled != 0 ||
        post_after->anti_alias_enabled != 0 ||
        (tuning && (tuning->clarity > 0.0f || tuning->unsharp > 0.0f ||
                    tuning->detail > 0.0f || tuning->edge > 0.0f))
    );
    if (!do_restore && !do_post) {
        if (run_restore_texture) {
            engine.vk_texture_field.release();
            engine.vk_texture_w = 0;
            engine.vk_texture_h = 0;
        }
        if (sr_pixels != dst_pixels) {
            std::memcpy(dst_pixels, sr_pixels, static_cast<size_t>(dst_w) * dst_h * channels);
        }
        return true;
    }

    const ncnn::Option raw_opt = make_raw_vk_opt(engine.blob_vkallocator, engine.staging_vkallocator);
    ncnn::VkCompute cmd(engine.vkdev);
    std::vector<uint32_t> pad_sr;
    std::vector<uint32_t> pad_src;
    ncnn::VkMat vk_cur;
    if (!record_upload_pixels_to_u32(pipes, cmd, raw_opt, sr_pixels, dst_w, dst_h, channels, pad_sr, vk_cur)) {
        return false;
    }

    ncnn::VkMat vk_curr_field;
    bool keep_temporal_field = false;
    if (do_restore) {
        ncnn::VkMat vk_src_u32;
        if (!record_upload_pixels_to_u32(pipes, cmd, raw_opt, clean_src_rgb, src_w, src_h, 3, pad_src, vk_src_u32)) {
            return false;
        }
        const bool reuse = tuning->temporal != 0 &&
            !engine.vk_texture_field.empty() &&
            engine.vk_texture_w == src_w &&
            engine.vk_texture_h == src_h;
        ncnn::VkMat vk_prev_field = reuse
            ? engine.vk_texture_field
            : ncnn::VkMat(1, 1, static_cast<size_t>(8u), 1, engine.blob_vkallocator);
        vk_curr_field.create(src_w, src_h, static_cast<size_t>(8u), 1, engine.blob_vkallocator);
        ncnn::VkMat vk_restored(dst_w, dst_h, static_cast<size_t>(4u), 1, engine.blob_vkallocator);
        if (vk_prev_field.empty() || vk_curr_field.empty() || vk_restored.empty()) {
            return false;
        }

        const bool pair = (dst_w % src_w == 0) && (dst_h % src_h == 0) &&
            ((dst_w / src_w) % 2 == 0) && ((dst_h / src_h) % 2 == 0);
        std::vector<ncnn::VkMat> bs_f = {vk_src_u32, vk_cur, vk_prev_field, vk_curr_field};
        std::vector<ncnn::vk_constant_type> cs_f(6);
        cs_f[0].i = src_w;
        cs_f[1].i = src_h;
        cs_f[2].i = dst_w;
        cs_f[3].i = dst_h;
        cs_f[4].i = pair ? 1 : 0;
        cs_f[5].i = reuse ? 1 : 0;
        cmd.record_pipeline(pipes->restore_field, bs_f, cs_f, vk_curr_field);

        const float ai = std::clamp(tuning->reconstruction, 0.0f, 1.0f);
        const float keep = std::clamp(tuning->texture, 0.0f, 1.0f);
        std::vector<ncnn::VkMat> bs_a = {vk_src_u32, vk_cur, vk_curr_field, vk_restored};
        std::vector<ncnn::vk_constant_type> cs_a(7);
        cs_a[0].i = src_w;
        cs_a[1].i = src_h;
        cs_a[2].i = dst_w;
        cs_a[3].i = dst_h;
        cs_a[4].f = ai;
        cs_a[5].f = keep;
        cs_a[6].i = (ai < 0.9999f) ? 1 : 0;
        cmd.record_pipeline(pipes->restore_apply, bs_a, cs_a, vk_restored);
        vk_cur = vk_restored;
        keep_temporal_field = (tuning->temporal != 0);
    }

    if (do_post) {
        if (!record_postprocess_passes(pipes, cmd, engine.blob_vkallocator, dst_w, dst_h, *post_after, tuning, vk_cur)) {
            return false;
        }
    }

    ncnn::Mat cpu_out;
    if (!record_download_u32_to_pixels(pipes, cmd, raw_opt, vk_cur, dst_w, dst_h, channels, cpu_out) ||
        cmd.submit_and_wait() != 0 || cpu_out.empty()) {
        return false;
    }

    if (keep_temporal_field) {
        engine.vk_texture_field = vk_curr_field;
        engine.vk_texture_w = src_w;
        engine.vk_texture_h = src_h;
    } else if (run_restore_texture) {
        engine.vk_texture_field.release();
        engine.vk_texture_w = 0;
        engine.vk_texture_h = 0;
    }
    engine.texture_width = 0;
    std::memcpy(dst_pixels, cpu_out.data, static_cast<size_t>(dst_w) * dst_h * channels);
    return true;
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

LUMINA_API int32_t lumina_demoire_frame(
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    float strength,
    uint8_t* dst_pixels
) try {
    if (!src_pixels || !dst_pixels || width <= 0 || height <= 0 ||
        width > 16384 || height > 16384 || (channels != 3 && channels != 4)) {
        lumina::set_last_error("Invalid arguments or dimensions out of safe bounds in lumina_demoire_frame");
        return -1;
    }
    const uint64_t pixels = static_cast<uint64_t>(width) * static_cast<uint64_t>(height);
    if (pixels > 67108864ULL) {
        lumina::set_last_error("Image exceeds 64MP demoire memory budget");
        return -2;
    }
    lumina::apply_demoire_cpu(src_pixels, width, height, channels, strength, dst_pixels);
    return 0;
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_demoire_frame");
    return -3;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -4;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_demoire_frame");
    return -4;
}

static int32_t lumina_postprocess_frame_impl(
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    const LuminaPostProcessParams* params,
    uint8_t* dst_pixels,
    const LuminaPostV2* tuning) noexcept try {
    if (!src_pixels || !dst_pixels || !params || width <= 0 || height <= 0 ||
        width > 16384 || height > 16384 || (channels != 3 && channels != 4)) {
        lumina::set_last_error("Invalid arguments or dimensions out of safe bounds in lumina_postprocess_frame");
        return -1;
    }
    const uint64_t pixels = static_cast<uint64_t>(width) * static_cast<uint64_t>(height);
    if (pixels > 134217728ULL) { // 128 MP memory safety cap
        lumina::set_last_error("Image exceeds 128MP postprocess memory budget");
        return -2;
    }
#if LUMINA_HAS_NCNN && NCNN_VULKAN
    if (lumina::apply_postprocess_vk_standalone(src_pixels, width, height, channels, *params, dst_pixels, tuning)) {
        return 0;
    }
#endif
    lumina::apply_postprocess_cpu(src_pixels, width, height, channels, *params, dst_pixels, tuning);
    return 0;
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_postprocess_frame");
    return -3;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -4;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_postprocess_frame");
    return -4;
}

static void rgb24_to_yuv_cpu(
    const uint8_t* rgb24,
    int32_t width,
    int32_t height,
    int32_t color_matrix,
    bool output_10bit,
    uint8_t* yuv_dst
) {
    int cy0 = 66, cy1 = 129, cy2 = 25;
    int cu0 = -38, cu1 = -74, cu2 = 112;
    int cv0 = 112, cv1 = -94, cv2 = -18;
    if (color_matrix == 1) {
        cy0 = 47; cy1 = 157; cy2 = 16;
        cu0 = -26; cu1 = -86; cu2 = 112;
        cv0 = 112; cv1 = -102; cv2 = -10;
    } else if (color_matrix == 2) {
        cy0 = 58; cy1 = 149; cy2 = 13;
        cu0 = -31; cu1 = -81; cu2 = 112;
        cv0 = 112; cv1 = -103; cv2 = -9;
    }

    const size_t w = static_cast<size_t>(width);
    const size_t h = static_cast<size_t>(height);

    if (output_10bit) {
        auto* y_plane = reinterpret_cast<uint16_t*>(yuv_dst);
        auto* uv_plane = reinterpret_cast<uint16_t*>(yuv_dst + w * h * 2);

        #pragma omp parallel for schedule(static)
        for (int32_t y = 0; y < height; y += 2) {
            const uint8_t* row0 = rgb24 + static_cast<size_t>(y) * w * 3;
            const uint8_t* row1 = rgb24 + static_cast<size_t>(y + 1) * w * 3;
            uint16_t* y0_out = y_plane + static_cast<size_t>(y) * w;
            uint16_t* y1_out = y_plane + static_cast<size_t>(y + 1) * w;
            uint16_t* uv_out = uv_plane + static_cast<size_t>(y >> 1) * w;

            for (int32_t x = 0; x < width; x += 2) {
                const uint8_t* p00 = row0 + static_cast<size_t>(x) * 3;
                const uint8_t* p01 = p00 + 3;
                const uint8_t* p10 = row1 + static_cast<size_t>(x) * 3;
                const uint8_t* p11 = p10 + 3;

                const int r00 = p00[0], g00 = p00[1], b00 = p00[2];
                const int r01 = p01[0], g01 = p01[1], b01 = p01[2];
                const int r10 = p10[0], g10 = p10[1], b10 = p10[2];
                const int r11 = p11[0], g11 = p11[1], b11 = p11[2];

                y0_out[x]     = static_cast<uint16_t>(std::clamp(((cy0 * r00 + cy1 * g00 + cy2 * b00 + 32) >> 6) + 64, 64, 940) << 6);
                y0_out[x + 1] = static_cast<uint16_t>(std::clamp(((cy0 * r01 + cy1 * g01 + cy2 * b01 + 32) >> 6) + 64, 64, 940) << 6);
                y1_out[x]     = static_cast<uint16_t>(std::clamp(((cy0 * r10 + cy1 * g10 + cy2 * b10 + 32) >> 6) + 64, 64, 940) << 6);
                y1_out[x + 1] = static_cast<uint16_t>(std::clamp(((cy0 * r11 + cy1 * g11 + cy2 * b11 + 32) >> 6) + 64, 64, 940) << 6);

                const int r_sum = r00 + r01 + r10 + r11;
                const int g_sum = g00 + g01 + g10 + g11;
                const int b_sum = b00 + b01 + b10 + b11;

                const int cb10 = std::clamp(((cu0 * r_sum + cu1 * g_sum + cu2 * b_sum + 128) >> 8) + 512, 64, 960);
                const int cr10 = std::clamp(((cv0 * r_sum + cv1 * g_sum + cv2 * b_sum + 128) >> 8) + 512, 64, 960);
                uv_out[x]     = static_cast<uint16_t>(cb10 << 6);
                uv_out[x + 1] = static_cast<uint16_t>(cr10 << 6);
            }
        }
        return;
    }

    uint8_t* y_plane = yuv_dst;
    uint8_t* uv_plane = yuv_dst + w * h;

    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < height; y += 2) {
        const uint8_t* row0 = rgb24 + static_cast<size_t>(y) * w * 3;
        const uint8_t* row1 = rgb24 + static_cast<size_t>(y + 1) * w * 3;
        uint8_t* y0_out = y_plane + static_cast<size_t>(y) * w;
        uint8_t* y1_out = y_plane + static_cast<size_t>(y + 1) * w;
        uint8_t* uv_out = uv_plane + static_cast<size_t>(y >> 1) * w;

        for (int32_t x = 0; x < width; x += 2) {
            const uint8_t* p00 = row0 + static_cast<size_t>(x) * 3;
            const uint8_t* p01 = p00 + 3;
            const uint8_t* p10 = row1 + static_cast<size_t>(x) * 3;
            const uint8_t* p11 = p10 + 3;

            const int r00 = p00[0], g00 = p00[1], b00 = p00[2];
            const int r01 = p01[0], g01 = p01[1], b01 = p01[2];
            const int r10 = p10[0], g10 = p10[1], b10 = p10[2];
            const int r11 = p11[0], g11 = p11[1], b11 = p11[2];

            y0_out[x]     = static_cast<uint8_t>(std::clamp(((cy0 * r00 + cy1 * g00 + cy2 * b00 + 128) >> 8) + 16, 16, 235));
            y0_out[x + 1] = static_cast<uint8_t>(std::clamp(((cy0 * r01 + cy1 * g01 + cy2 * b01 + 128) >> 8) + 16, 16, 235));
            y1_out[x]     = static_cast<uint8_t>(std::clamp(((cy0 * r10 + cy1 * g10 + cy2 * b10 + 128) >> 8) + 16, 16, 235));
            y1_out[x + 1] = static_cast<uint8_t>(std::clamp(((cy0 * r11 + cy1 * g11 + cy2 * b11 + 128) >> 8) + 16, 16, 235));

            const int r = (r00 + r01 + r10 + r11 + 2) >> 2;
            const int g = (g00 + g01 + g10 + g11 + 2) >> 2;
            const int b = (b00 + b01 + b10 + b11 + 2) >> 2;

            const int cb = ((cu0 * r + cu1 * g + cu2 * b + 128) >> 8) + 128;
            const int cr = ((cv0 * r + cv1 * g + cv2 * b + 128) >> 8) + 128;
            uv_out[x]     = static_cast<uint8_t>(std::clamp(cb, 16, 240));
            uv_out[x + 1] = static_cast<uint8_t>(std::clamp(cr, 16, 240));
        }
    }
}

LUMINA_API int32_t lumina_rgb24_to_yuv(
    const uint8_t* rgb24,
    int32_t width,
    int32_t height,
    int32_t color_matrix,
    int32_t output_10bit,
    uint8_t* yuv_dst
) try {
    if (!rgb24 || !yuv_dst || width <= 0 || height <= 0 ||
        (width & 1) != 0 || (height & 1) != 0 ||
        width > 16384 || height > 16384) {
        lumina::set_last_error("Invalid arguments or odd dimensions in lumina_rgb24_to_yuv");
        return -1;
    }
    const int32_t matrix = (color_matrix >= 0 && color_matrix <= 2) ? color_matrix : 0;
    rgb24_to_yuv_cpu(rgb24, width, height, matrix, output_10bit != 0, yuv_dst);
    return 0;
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_rgb24_to_yuv");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_rgb24_to_yuv");
    return -11;
}

LUMINA_API int32_t lumina_rgb24_to_nv12(
    const uint8_t* rgb24,
    int32_t width,
    int32_t height,
    uint8_t* nv12_dst
) {
    return lumina_rgb24_to_yuv(rgb24, width, height, 0, 0, nv12_dst);
}


LUMINA_API int32_t lumina_postprocess_frame(
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    const LuminaPostProcessParams* params,
    uint8_t* dst_pixels
) {
    return lumina_postprocess_frame_impl(src_pixels, width, height, channels, params, dst_pixels, nullptr);
}

LUMINA_API int32_t lumina_postprocess_frame_v2(
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    const LuminaPostV2* v2,
    uint8_t* dst_pixels
) {
    return lumina_postprocess_frame_impl(src_pixels, width, height, channels, v2 ? &v2->base : nullptr, dst_pixels, v2);
}

LUMINA_API int32_t lumina_postprocess_to_yuv_v2(
    const uint8_t* rgb24_src,
    int32_t width,
    int32_t height,
    const LuminaPostV2* params,
    int32_t color_matrix,
    int32_t output_10bit,
    uint8_t* yuv_dst
) try {
    if (!rgb24_src || !yuv_dst || width <= 0 || height <= 0 ||
        (width & 1) != 0 || (height & 1) != 0 ||
        width > 16384 || height > 16384) {
        lumina::set_last_error("Invalid arguments or odd dimensions in lumina_postprocess_to_yuv_v2");
        return -1;
    }
    const uint64_t pixels = static_cast<uint64_t>(width) * static_cast<uint64_t>(height);
    if (pixels > 134217728ULL) {
        lumina::set_last_error("Image exceeds 128MP postprocess+yuv memory budget");
        return -2;
    }
    const int32_t matrix = (color_matrix >= 0 && color_matrix <= 2) ? color_matrix : 0;
    const bool ten_bit = (output_10bit != 0);
    const bool has_gpu_post = params && (
        params->base.deblock_enabled != 0 ||
        params->base.denoise_strength > 0.001f ||
        params->base.sharpen_strength > 0.001f ||
        params->base.anti_alias_enabled != 0 ||
        params->clarity > 0.0f || params->unsharp > 0.0f ||
        params->detail > 0.0f || params->edge > 0.0f
    );
    if (!has_gpu_post && (!params || params->base.demoire_strength <= 0.001f)) {
        return lumina_rgb24_to_yuv(rgb24_src, width, height, matrix, output_10bit, yuv_dst);
    }
#if LUMINA_HAS_NCNN && NCNN_VULKAN
    if (has_gpu_post && lumina::rgb24_to_yuv_vk_standalone(rgb24_src, width, height, params, matrix, ten_bit, yuv_dst)) {
        return 0;
    }
#endif
    if (params) {
        std::vector<uint8_t> tmp(static_cast<size_t>(width) * height * 3);
        lumina::apply_postprocess_cpu(rgb24_src, width, height, 3, params->base, tmp.data(), params);
        return lumina_rgb24_to_yuv(tmp.data(), width, height, matrix, output_10bit, yuv_dst);
    }
    return lumina_rgb24_to_yuv(rgb24_src, width, height, matrix, output_10bit, yuv_dst);
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_postprocess_to_yuv_v2");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_postprocess_to_yuv_v2");
    return -11;
}

LUMINA_API int32_t lumina_postprocess_to_nv12_v2(
    const uint8_t* rgb24_src,
    int32_t width,
    int32_t height,
    const LuminaPostV2* params,
    uint8_t* nv12_dst
) {
    return lumina_postprocess_to_yuv_v2(rgb24_src, width, height, params, 0, 0, nv12_dst);
}

} // extern "C"
