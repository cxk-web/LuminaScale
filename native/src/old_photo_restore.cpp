#include "internal.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <exception>
#include <new>
#include <vector>
#if defined(_OPENMP)
#include <omp.h>
#endif

namespace {

inline uint8_t clamp_u8(float v) {
    if (v <= 0.0f) return 0;
    if (v >= 255.0f) return 255;
    return static_cast<uint8_t>(v + 0.5f);
}

// Separable 1D horizontal morphological erosion/dilation
void morph_1d_h(const std::vector<float>& src, int32_t w, int32_t h, int32_t r, bool is_max, std::vector<float>& dst) {
    dst.resize(src.size());
    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < h; ++y) {
        const float* srow = src.data() + static_cast<size_t>(y) * w;
        float* drow = dst.data() + static_cast<size_t>(y) * w;
        for (int32_t x = 0; x < w; ++x) {
            const int32_t x0 = std::max(0, x - r);
            const int32_t x1 = std::min(w - 1, x + r);
            float v = srow[x0];
            if (is_max) {
                for (int32_t k = x0 + 1; k <= x1; ++k) {
                    if (srow[k] > v) v = srow[k];
                }
            } else {
                for (int32_t k = x0 + 1; k <= x1; ++k) {
                    if (srow[k] < v) v = srow[k];
                }
            }
            drow[x] = v;
        }
    }
}

void morph_1d_v(const std::vector<float>& src, int32_t w, int32_t h, int32_t r, bool is_max, std::vector<float>& dst) {
    dst.resize(src.size());
    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < h; ++y) {
        const int32_t y0 = std::max(0, y - r);
        const int32_t y1 = std::min(h - 1, y + r);
        float* drow = dst.data() + static_cast<size_t>(y) * w;
        for (int32_t x = 0; x < w; ++x) {
            float v = src[static_cast<size_t>(y0) * w + x];
            if (is_max) {
                for (int32_t ky = y0 + 1; ky <= y1; ++ky) {
                    const float val = src[static_cast<size_t>(ky) * w + x];
                    if (val > v) v = val;
                }
            } else {
                for (int32_t ky = y0 + 1; ky <= y1; ++ky) {
                    const float val = src[static_cast<size_t>(ky) * w + x];
                    if (val < v) v = val;
                }
            }
            drow[x] = v;
        }
    }
}

int percentile_from_hist(const uint64_t hist[256], uint64_t total, double frac) {
    const uint64_t target = static_cast<uint64_t>(std::llround(static_cast<double>(total) * frac));
    uint64_t acc = 0;
    for (int i = 0; i < 256; ++i) {
        acc += hist[i];
        if (acc >= target) return i;
    }
    return 255;
}

} // namespace

extern "C" {

LUMINA_API int32_t lumina_restore_old_photo(
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    float scratch_strength,
    float tone_strength,
    uint8_t* dst_pixels,
    int32_t* out_repaired_pixels
) try {
    if (out_repaired_pixels) *out_repaired_pixels = 0;
    if (!src_pixels || !dst_pixels || width <= 0 || height <= 0 ||
        width > 16384 || height > 16384 || (channels != 3 && channels != 4)) {
        lumina::set_last_error("Invalid arguments to lumina_restore_old_photo");
        return -1;
    }

    const size_t npx = static_cast<size_t>(width) * static_cast<size_t>(height);
    const size_t total_bytes = npx * static_cast<size_t>(channels);
    if (dst_pixels != src_pixels) {
        std::memcpy(dst_pixels, src_pixels, total_bytes);
    }

    const float s_str = std::clamp(scratch_strength, 0.0f, 1.0f);
    const float t_str = std::clamp(tone_strength, 0.0f, 1.0f);
    if (s_str <= 0.005f && t_str <= 0.005f) return 0;

    // -------------------------------------------------------------------------
    // Stage 1: Multi-Scale Directional Morphological Scratch, Crease & Dust Inpainting
    // -------------------------------------------------------------------------
    int32_t repaired_count = 0;
    if (s_str > 0.005f && width >= 16 && height >= 16) {
        std::vector<float> luma(npx);
        std::vector<uint8_t> chroma(npx);

        #pragma omp parallel for schedule(static)
        for (int64_t i = 0; i < static_cast<int64_t>(npx); ++i) {
            const uint8_t* p = dst_pixels + i * channels;
            const int r = p[0], g = p[1], b = p[2];
            luma[static_cast<size_t>(i)] = 0.299f * r + 0.587f * g + 0.114f * b;
            const int mx = std::max(r, std::max(g, b));
            const int mn = std::min(r, std::min(g, b));
            chroma[static_cast<size_t>(i)] = static_cast<uint8_t>(mx - mn);
        }

        // Directional 1D morphological opening (white scratches/dust) & closing (dark cracks)
        // at r=2 (fine dust/scratches <=3px wide) and r=4 (medium creases <=7px wide).
        std::vector<float> tmp, open_h2, open_v2, open_h4, open_v4;
        std::vector<float> close_h2, close_v2, close_h4, close_v4;

        morph_1d_h(luma, width, height, 2, false, tmp);
        morph_1d_h(tmp, width, height, 2, true, open_h2);
        morph_1d_v(luma, width, height, 2, false, tmp);
        morph_1d_v(tmp, width, height, 2, true, open_v2);

        morph_1d_h(luma, width, height, 4, false, tmp);
        morph_1d_h(tmp, width, height, 4, true, open_h4);
        morph_1d_v(luma, width, height, 4, false, tmp);
        morph_1d_v(tmp, width, height, 4, true, open_v4);

        morph_1d_h(luma, width, height, 2, true, tmp);
        morph_1d_h(tmp, width, height, 2, false, close_h2);
        morph_1d_v(luma, width, height, 2, true, tmp);
        morph_1d_v(tmp, width, height, 2, false, close_v2);

        morph_1d_h(luma, width, height, 4, true, tmp);
        morph_1d_h(tmp, width, height, 4, false, close_h4);
        morph_1d_v(luma, width, height, 4, true, tmp);
        morph_1d_v(tmp, width, height, 4, false, close_v4);

        const float thresh_bright = 52.0f - 26.0f * s_str; // 52..26
        const float thresh_dark = 56.0f - 26.0f * s_str;   // 56..30

        std::vector<uint8_t> raw_mask(npx, 0);
        #pragma omp parallel for schedule(static)
        for (int64_t i = 0; i < static_cast<int64_t>(npx); ++i) {
            const size_t idx = static_cast<size_t>(i);
            const float yv = luma[idx];
            const uint8_t ch_spread = chroma[idx];

            const float wth2 = std::max(yv - open_h2[idx], yv - open_v2[idx]);
            const float wth4 = std::max(yv - open_h4[idx], yv - open_v4[idx]);
            const float wth = std::max(wth2, 0.85f * wth4);

            const float bth2 = std::max(close_h2[idx] - yv, close_v2[idx] - yv);
            const float bth4 = std::max(close_h4[idx] - yv, close_v4[idx] - yv);
            const float bth = std::max(bth2, 0.85f * bth4);

            // Real physical scratches/dust/creases are low-chroma bright or dark defects
            if (wth > thresh_bright && yv > 125.0f && ch_spread < 46) {
                raw_mask[idx] = 1;
            } else if (bth > thresh_dark && yv < 115.0f && ch_spread < 36) {
                raw_mask[idx] = 1;
            }
        }

        // Integral image of raw_mask for O(1) 15x15 local density guard:
        // Dense texture (text, leaves, plaid fabric) has high local fill density -> suppress!
        std::vector<int32_t> sat(static_cast<size_t>(width + 1) * (height + 1), 0);
        for (int32_t y = 0; y < height; ++y) {
            int32_t row_sum = 0;
            const uint8_t* mrow = raw_mask.data() + static_cast<size_t>(y) * width;
            int32_t* s_cur = sat.data() + static_cast<size_t>(y + 1) * (width + 1);
            const int32_t* s_prev = sat.data() + static_cast<size_t>(y) * (width + 1);
            for (int32_t x = 0; x < width; ++x) {
                row_sum += mrow[x];
                s_cur[x + 1] = s_prev[x + 1] + row_sum;
            }
        }

        std::vector<uint8_t> clean_mask(npx, 0);
        #pragma omp parallel for schedule(static)
        for (int32_t y = 0; y < height; ++y) {
            const int32_t y0 = std::max(0, y - 7);
            const int32_t y1 = std::min(height - 1, y + 7);
            for (int32_t x = 0; x < width; ++x) {
                const size_t idx = static_cast<size_t>(y) * width + x;
                if (!raw_mask[idx]) continue;
                const int32_t x0 = std::max(0, x - 7);
                const int32_t x1 = std::min(width - 1, x + 7);
                const int32_t area = (x1 - x0 + 1) * (y1 - y0 + 1);
                const int32_t cnt =
                    sat[static_cast<size_t>(y1 + 1) * (width + 1) + (x1 + 1)] -
                    sat[static_cast<size_t>(y0) * (width + 1) + (x1 + 1)] -
                    sat[static_cast<size_t>(y1 + 1) * (width + 1) + x0] +
                    sat[static_cast<size_t>(y0) * (width + 1) + x0];
                // Isolated scratches/dust occupy <=38% of a 15x15 neighborhood
                if (cnt * 100 <= area * 38) {
                    clean_mask[idx] = 1;
                }
            }
        }

        // 1px cross dilation to include anti-aliased scratch halo pixels
        std::vector<uint8_t> mask(npx, 0);
        std::vector<int32_t> mask_coords;
        mask_coords.reserve(npx / 32);
        for (int32_t y = 0; y < height; ++y) {
            for (int32_t x = 0; x < width; ++x) {
                const size_t idx = static_cast<size_t>(y) * width + x;
                bool hit = clean_mask[idx] != 0;
                if (!hit) {
                    if (x > 0 && clean_mask[idx - 1]) hit = true;
                    else if (x + 1 < width && clean_mask[idx + 1]) hit = true;
                    else if (y > 0 && clean_mask[idx - width]) hit = true;
                    else if (y + 1 < height && clean_mask[idx + width]) hit = true;
                }
                if (hit) {
                    mask[idx] = 1;
                    mask_coords.push_back(static_cast<int32_t>(idx));
                }
            }
        }

        // Safety cap: if >12% of the entire photo got flagged, skip inpainting to protect unusual art
        if (!mask_coords.empty() && mask_coords.size() * 100 <= npx * 12) {
            repaired_count = static_cast<int32_t>(mask_coords.size());
            std::vector<float> cur_rgb(npx * 3);
            #pragma omp parallel for schedule(static)
            for (int64_t i = 0; i < static_cast<int64_t>(npx); ++i) {
                const uint8_t* p = dst_pixels + i * channels;
                cur_rgb[static_cast<size_t>(i) * 3 + 0] = static_cast<float>(p[0]);
                cur_rgb[static_cast<size_t>(i) * 3 + 1] = static_cast<float>(p[1]);
                cur_rgb[static_cast<size_t>(i) * 3 + 2] = static_cast<float>(p[2]);
            }

            // Initialize masked pixels from nearest clean neighbors (ring radius 1..6)
            std::vector<float> next_vals(mask_coords.size() * 3);
            #pragma omp parallel for schedule(static)
            for (int64_t k = 0; k < static_cast<int64_t>(mask_coords.size()); ++k) {
                const int32_t idx = mask_coords[static_cast<size_t>(k)];
                const int32_t x = idx % width;
                const int32_t y = idx / width;
                float sr = 0.0f, sg = 0.0f, sb = 0.0f, sw = 0.0f;
                for (int r = 1; r <= 6 && sw < 1.0f; ++r) {
                    for (int dy = -r; dy <= r; ++dy) {
                        const int32_t ny = y + dy;
                        if (ny < 0 || ny >= height) continue;
                        for (int dx = -r; dx <= r; ++dx) {
                            if (std::abs(dx) != r && std::abs(dy) != r) continue;
                            const int32_t nx = x + dx;
                            if (nx < 0 || nx >= width) continue;
                            const size_t nidx = static_cast<size_t>(ny) * width + nx;
                            if (mask[nidx]) continue;
                            const float w = 1.0f / static_cast<float>(dx * dx + dy * dy);
                            sr += cur_rgb[nidx * 3 + 0] * w;
                            sg += cur_rgb[nidx * 3 + 1] * w;
                            sb += cur_rgb[nidx * 3 + 2] * w;
                            sw += w;
                        }
                    }
                }
                if (sw > 0.0f) {
                    next_vals[static_cast<size_t>(k) * 3 + 0] = sr / sw;
                    next_vals[static_cast<size_t>(k) * 3 + 1] = sg / sw;
                    next_vals[static_cast<size_t>(k) * 3 + 2] = sb / sw;
                } else {
                    next_vals[static_cast<size_t>(k) * 3 + 0] = cur_rgb[static_cast<size_t>(idx) * 3 + 0];
                    next_vals[static_cast<size_t>(k) * 3 + 1] = cur_rgb[static_cast<size_t>(idx) * 3 + 1];
                    next_vals[static_cast<size_t>(k) * 3 + 2] = cur_rgb[static_cast<size_t>(idx) * 3 + 2];
                }
            }
            for (size_t k = 0; k < mask_coords.size(); ++k) {
                const size_t idx = static_cast<size_t>(mask_coords[k]);
                cur_rgb[idx * 3 + 0] = next_vals[k * 3 + 0];
                cur_rgb[idx * 3 + 1] = next_vals[k * 3 + 1];
                cur_rgb[idx * 3 + 2] = next_vals[k * 3 + 2];
            }

            // 16 harmonic Jacobi diffusion sweeps strictly over masked pixels (<2ms even at 4K)
            constexpr int kDx[8] = {-1, 1, 0, 0, -1, 1, -1, 1};
            constexpr int kDy[8] = {0, 0, -1, 1, -1, -1, 1, 1};
            constexpr float kW[8] = {4.0f, 4.0f, 4.0f, 4.0f, 1.0f, 1.0f, 1.0f, 1.0f};
            for (int iter = 0; iter < 16; ++iter) {
                #pragma omp parallel for schedule(static)
                for (int64_t k = 0; k < static_cast<int64_t>(mask_coords.size()); ++k) {
                    const int32_t idx = mask_coords[static_cast<size_t>(k)];
                    const int32_t x = idx % width;
                    const int32_t y = idx / width;
                    float sr = 0.0f, sg = 0.0f, sb = 0.0f, sw = 0.0f;
                    for (int n = 0; n < 8; ++n) {
                        const int32_t nx = x + kDx[n];
                        const int32_t ny = y + kDy[n];
                        if (nx < 0 || nx >= width || ny < 0 || ny >= height) continue;
                        const size_t nidx = static_cast<size_t>(ny) * width + nx;
                        // Anchor clean boundary pixels with higher weight
                        const float w = mask[nidx] ? kW[n] : (kW[n] * 2.0f);
                        sr += cur_rgb[nidx * 3 + 0] * w;
                        sg += cur_rgb[nidx * 3 + 1] * w;
                        sb += cur_rgb[nidx * 3 + 2] * w;
                        sw += w;
                    }
                    const float inv = (sw > 0.0f) ? (1.0f / sw) : 1.0f;
                    next_vals[static_cast<size_t>(k) * 3 + 0] = sr * inv;
                    next_vals[static_cast<size_t>(k) * 3 + 1] = sg * inv;
                    next_vals[static_cast<size_t>(k) * 3 + 2] = sb * inv;
                }
                for (size_t k = 0; k < mask_coords.size(); ++k) {
                    const size_t idx = static_cast<size_t>(mask_coords[k]);
                    cur_rgb[idx * 3 + 0] = next_vals[k * 3 + 0];
                    cur_rgb[idx * 3 + 1] = next_vals[k * 3 + 1];
                    cur_rgb[idx * 3 + 2] = next_vals[k * 3 + 2];
                }
            }

            // Write inpainted pixels back smoothly (never touching unmasked pixels or Alpha!)
            const float inv_s = 1.0f - s_str;
            #pragma omp parallel for schedule(static)
            for (int64_t k = 0; k < static_cast<int64_t>(mask_coords.size()); ++k) {
                const size_t idx = static_cast<size_t>(mask_coords[static_cast<size_t>(k)]);
                uint8_t* p = dst_pixels + idx * channels;
                p[0] = clamp_u8(static_cast<float>(p[0]) * inv_s + cur_rgb[idx * 3 + 0] * s_str);
                p[1] = clamp_u8(static_cast<float>(p[1]) * inv_s + cur_rgb[idx * 3 + 1] * s_str);
                p[2] = clamp_u8(static_cast<float>(p[2]) * inv_s + cur_rgb[idx * 3 + 2] * s_str);
            }
        }
    }

    // -------------------------------------------------------------------------
    // Stage 2: Adaptive Faded / Yellowed Old-Photo Tone & White-Balance Revival
    // -------------------------------------------------------------------------
    if (t_str > 0.005f) {
        uint64_t hist_r[256] = {}, hist_g[256] = {}, hist_b[256] = {}, hist_y[256] = {};
        uint64_t chroma_sum = 0;

        for (size_t i = 0; i < npx; ++i) {
            const uint8_t* p = dst_pixels + i * channels;
            const uint8_t r = p[0], g = p[1], b = p[2];
            hist_r[r]++;
            hist_g[g]++;
            hist_b[b]++;
            const int yv = std::clamp((77 * r + 150 * g + 29 * b + 128) >> 8, 0, 255);
            hist_y[yv]++;
            const int mx = std::max<int>(r, std::max<int>(g, b));
            const int mn = std::min<int>(r, std::min<int>(g, b));
            chroma_sum += static_cast<uint64_t>(mx - mn);
        }

        const double mean_chroma = static_cast<double>(chroma_sum) / static_cast<double>(npx);
        const bool is_monochrome = (mean_chroma < 6.5);

        const int y_lo = percentile_from_hist(hist_y, npx, 0.01);
        const int y_hi = percentile_from_hist(hist_y, npx, 0.99);

        if (is_monochrome) {
            // Strictly monochrome B&W old photo: restore faded contrast ONLY, zero color tint!
            if (y_hi > y_lo + 16 && (y_lo > 8 || y_hi < 245)) {
                const float target_lo = 4.0f;
                const float target_hi = 250.0f;
                const float scale = (target_hi - target_lo) / static_cast<float>(y_hi - y_lo);
                uint8_t lut[256];
                for (int v = 0; v < 256; ++v) {
                    const float stretched = std::clamp((static_cast<float>(v - y_lo) * scale) + target_lo, 0.0f, 255.0f);
                    lut[v] = clamp_u8(static_cast<float>(v) * (1.0f - t_str) + stretched * t_str);
                }
                #pragma omp parallel for schedule(static)
                for (int64_t i = 0; i < static_cast<int64_t>(npx); ++i) {
                    uint8_t* p = dst_pixels + i * channels;
                    p[0] = lut[p[0]];
                    p[1] = lut[p[1]];
                    p[2] = lut[p[2]];
                }
            }
        } else {
            // Color old photo: percentile-robust white balance (neutralizes yellowing/sepia cast)
            // + gentle black/white point stretch + subtle chroma revival.
            const int r_lo = percentile_from_hist(hist_r, npx, 0.01);
            const int g_lo = percentile_from_hist(hist_g, npx, 0.01);
            const int b_lo = percentile_from_hist(hist_b, npx, 0.01);
            const int r_hi = percentile_from_hist(hist_r, npx, 0.99);
            const int g_hi = percentile_from_hist(hist_g, npx, 0.99);
            const int b_hi = percentile_from_hist(hist_b, npx, 0.99);

            const float avg_hi = (static_cast<float>(r_hi + g_hi + b_hi)) / 3.0f;
            const float avg_lo = (static_cast<float>(r_lo + g_lo + b_lo)) / 3.0f;
            const float target_lo = std::min(avg_lo, 8.0f);
            const float target_hi = std::max(avg_hi, 244.0f);

            auto make_channel_lut = [&](int clo, int chi, uint8_t lut[256]) {
                const float span = std::max(24.0f, static_cast<float>(chi - clo));
                const float raw_gain = (target_hi - target_lo) / span;
                const float gain = std::clamp(raw_gain, 0.78f, 1.48f);
                for (int v = 0; v < 256; ++v) {
                    const float norm = std::clamp((static_cast<float>(v - clo) * gain) + target_lo, 0.0f, 255.0f);
                    lut[v] = clamp_u8(static_cast<float>(v) * (1.0f - t_str) + norm * t_str);
                }
            };

            uint8_t lut_r[256], lut_g[256], lut_b[256];
            make_channel_lut(r_lo, r_hi, lut_r);
            make_channel_lut(g_lo, g_hi, lut_g);
            make_channel_lut(b_lo, b_hi, lut_b);
            const float sat_boost = 1.0f + 0.14f * t_str;

            #pragma omp parallel for schedule(static)
            for (int64_t i = 0; i < static_cast<int64_t>(npx); ++i) {
                uint8_t* p = dst_pixels + i * channels;
                float r = static_cast<float>(lut_r[p[0]]);
                float g = static_cast<float>(lut_g[p[1]]);
                float b = static_cast<float>(lut_b[p[2]]);
                const float yv = 0.299f * r + 0.587f * g + 0.114f * b;
                r = yv + (r - yv) * sat_boost;
                g = yv + (g - yv) * sat_boost;
                b = yv + (b - yv) * sat_boost;
                p[0] = clamp_u8(r);
                p[1] = clamp_u8(g);
                p[2] = clamp_u8(b);
            }
        }
    }

    if (out_repaired_pixels) *out_repaired_pixels = repaired_count;
    return 0;
} catch (const std::bad_alloc&) {
    lumina::set_last_error("Out of memory in lumina_restore_old_photo");
    return -10;
} catch (const std::exception& e) {
    lumina::set_last_error(e.what());
    return -11;
} catch (...) {
    lumina::set_last_error("Unexpected exception in lumina_restore_old_photo");
    return -11;
}

} // extern "C"
