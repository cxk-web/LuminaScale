#include "internal.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdlib>

namespace {

constexpr int kHsBins = 40;   // 12 Hue x 3 Saturation + 4 Achromatic V bins
constexpr int kVBins = 16;    // 16 Value/Luminance bins
constexpr int kGridW = 16;
constexpr int kGridH = 12;
constexpr int kGridCells = kGridW * kGridH;

inline void accumulate_hsv_pixel(
    uint8_t r8,
    uint8_t g8,
    uint8_t b8,
    uint32_t hs_hist[kHsBins],
    uint32_t v_hist[kVBins]
) {
    const int r = static_cast<int>(r8);
    const int g = static_cast<int>(g8);
    const int b = static_cast<int>(b8);
    const int maxc = std::max(r, std::max(g, b));
    const int minc = std::min(r, std::min(g, b));
    const int delta = maxc - minc;

    v_hist[maxc >> 4]++;

    // Low-saturation or near-black pixels have unstable hue -> route to 4 neutral bins
    if (maxc < 16 || delta * 100 < maxc * 12) {
        hs_hist[36 + (maxc >> 6)]++;
        return;
    }

    float h6 = 0.0f;
    const float inv_d = 1.0f / static_cast<float>(delta);
    if (maxc == r) {
        h6 = static_cast<float>(g - b) * inv_d;
        if (h6 < 0.0f) h6 += 6.0f;
    } else if (maxc == g) {
        h6 = 2.0f + static_cast<float>(b - r) * inv_d;
    } else {
        h6 = 4.0f + static_cast<float>(r - g) * inv_d;
    }

    int h_bin = static_cast<int>(h6 * 2.0f);
    if (h_bin < 0) h_bin = 0;
    if (h_bin > 11) h_bin = 11;

    const float sat = static_cast<float>(delta) / static_cast<float>(maxc);
    const int s_bin = (sat < 0.38f) ? 0 : ((sat < 0.70f) ? 1 : 2);
    hs_hist[h_bin * 3 + s_bin]++;
}

template <int N>
float bhattacharyya_distance(
    const uint32_t a[N],
    const uint32_t b[N],
    float inv_total
) {
    double bc = 0.0;
    for (int i = 0; i < N; ++i) {
        const double pa = static_cast<double>(a[i]) * static_cast<double>(inv_total);
        const double pb = static_cast<double>(b[i]) * static_cast<double>(inv_total);
        bc += std::sqrt(pa * pb);
    }
    if (bc >= 1.0) return 0.0f;
    if (bc <= 0.0) return 1.0f;
    return static_cast<float>(std::sqrt(1.0 - bc));
}

struct GridChannelStats {
    float mean = 0.0f;
    float stddev = 0.0f;
};

GridChannelStats inner_grid_stats(const float grid[kGridCells]) {
    constexpr int x0 = 2, x1 = kGridW - 2; // 12 cols
    constexpr int y0 = 1, y1 = kGridH - 1; // 10 rows
    constexpr float inv_n = 1.0f / static_cast<float>((x1 - x0) * (y1 - y0));

    double sum = 0.0;
    for (int y = y0; y < y1; ++y) {
        const int row = y * kGridW;
        for (int x = x0; x < x1; ++x) {
            sum += grid[row + x];
        }
    }
    const double mean = sum * inv_n;

    double var = 0.0;
    for (int y = y0; y < y1; ++y) {
        const int row = y * kGridW;
        for (int x = x0; x < x1; ++x) {
            const double d = static_cast<double>(grid[row + x]) - mean;
            var += d * d;
        }
    }
    return {
        static_cast<float>(mean),
        static_cast<float>(std::sqrt(var * inv_n)),
    };
}

float shifted_zncc_single(
    const float a[kGridCells],
    const float b[kGridCells],
    int dx,
    int dy,
    float* out_std_a,
    float* out_std_b
) {
    constexpr int x0 = 2, x1 = kGridW - 2;
    constexpr int y0 = 1, y1 = kGridH - 1;
    constexpr int count = (x1 - x0) * (y1 - y0);
    constexpr double inv_n = 1.0 / static_cast<double>(count);

    double sum_a = 0.0, sum_b = 0.0;
    for (int y = y0; y < y1; ++y) {
        const int ra = y * kGridW;
        const int rb = (y + dy) * kGridW;
        for (int x = x0; x < x1; ++x) {
            sum_a += a[ra + x];
            sum_b += b[rb + x + dx];
        }
    }
    const double ma = sum_a * inv_n;
    const double mb = sum_b * inv_n;

    double num = 0.0, va = 0.0, vb = 0.0;
    for (int y = y0; y < y1; ++y) {
        const int ra = y * kGridW;
        const int rb = (y + dy) * kGridW;
        for (int x = x0; x < x1; ++x) {
            const double da = static_cast<double>(a[ra + x]) - ma;
            const double db = static_cast<double>(b[rb + x + dx]) - mb;
            num += da * db;
            va += da * da;
            vb += db * db;
        }
    }
    const double sa = std::sqrt(va * inv_n);
    const double sb = std::sqrt(vb * inv_n);
    if (out_std_a) *out_std_a = static_cast<float>(sa);
    if (out_std_b) *out_std_b = static_cast<float>(sb);

    const double denom = std::sqrt(va * vb);
    if (denom < 1e-6) return 0.0f;
    return static_cast<float>(std::clamp(num / denom, -1.0, 1.0));
}

} // namespace

extern "C" {

LUMINA_API int32_t lumina_analyze_scene_transition(
    const uint8_t* prev_rgb,
    const uint8_t* curr_rgb,
    int32_t width,
    int32_t height,
    float threshold,
    LuminaSceneMetrics* out_metrics
) {
    if (!prev_rgb || !curr_rgb || !out_metrics || width <= 0 || height <= 0) {
        lumina::set_last_error("Invalid arguments to lumina_analyze_scene_transition");
        return -1;
    }

    const float thresh = std::clamp(threshold, 0.05f, 0.95f);

    // Uniform spatial grid sampling up to 192x108 (20,736 pixels): ~0.08ms even at 4K.
    const int sw = std::min(width, 192);
    const int sh = std::min(height, 108);
    const int total_samples = sw * sh;
    const float inv_samples = 1.0f / static_cast<float>(total_samples);

    uint32_t hs_a[kHsBins] = {};
    uint32_t hs_b[kHsBins] = {};
    uint32_t v_a[kVBins] = {};
    uint32_t v_b[kVBins] = {};

    float gy_a[kGridCells] = {};
    float gy_b[kGridCells] = {};
    float gcb_a[kGridCells] = {};
    float gcb_b[kGridCells] = {};
    float gcr_a[kGridCells] = {};
    float gcr_b[kGridCells] = {};
    uint32_t grid_cnt[kGridCells] = {};

    uint64_t l1_sum = 0;
    int32_t max_local_delta = 0;

    for (int sy = 0; sy < sh; ++sy) {
        const int y = (sy * height + (sh >> 1)) / sh;
        const int py = std::min(y, height - 1);
        const int gy = (sy * kGridH) / sh;
        const int g_row = gy * kGridW;
        const size_t row_off = static_cast<size_t>(py) * static_cast<size_t>(width) * 3;
        const uint8_t* row_a = prev_rgb + row_off;
        const uint8_t* row_b = curr_rgb + row_off;

        for (int sx = 0; sx < sw; ++sx) {
            const int x = (sx * width + (sw >> 1)) / sw;
            const int px = std::min(x, width - 1);
            const size_t off = static_cast<size_t>(px) * 3;

            const uint8_t ra = row_a[off];
            const uint8_t ga = row_a[off + 1];
            const uint8_t ba = row_a[off + 2];
            const uint8_t rb = row_b[off];
            const uint8_t gb = row_b[off + 1];
            const uint8_t bb = row_b[off + 2];

            const int dr = std::abs(static_cast<int>(ra) - static_cast<int>(rb));
            const int dg = std::abs(static_cast<int>(ga) - static_cast<int>(gb));
            const int db = std::abs(static_cast<int>(ba) - static_cast<int>(bb));
            l1_sum += static_cast<uint64_t>(dr + dg + db);
            const int px_max = std::max(dr, std::max(dg, db));
            if (px_max > max_local_delta) max_local_delta = px_max;

            accumulate_hsv_pixel(ra, ga, ba, hs_a, v_a);
            accumulate_hsv_pixel(rb, gb, bb, hs_b, v_b);

            const int cell = g_row + (sx * kGridW) / sw;
            const float ya = 0.299f * ra + 0.587f * ga + 0.114f * ba;
            const float yb = 0.299f * rb + 0.587f * gb + 0.114f * bb;
            gy_a[cell] += ya;
            gy_b[cell] += yb;
            gcb_a[cell] += static_cast<float>(ba) - ya;
            gcb_b[cell] += static_cast<float>(bb) - yb;
            gcr_a[cell] += static_cast<float>(ra) - ya;
            gcr_b[cell] += static_cast<float>(rb) - yb;
            grid_cnt[cell]++;
        }
    }

    const float mean_l1 = static_cast<float>(
        static_cast<double>(l1_sum) / (static_cast<double>(total_samples) * 3.0)
    );

    // Secondary coprime stride scan ONLY for static-pair candidates so tiny moving
    // subtitles/cursors/blinks are never falsely classified as static pairs, while
    // bounding memory traffic to <=65K samples (<0.4ms even on 4K static frames).
    if (mean_l1 < 0.75f && max_local_delta < 8) {
        const size_t total_pixels =
            static_cast<size_t>(width) * static_cast<size_t>(height);
        size_t stride_px = std::max<size_t>(17, total_pixels / 65536);
        // Ensure stride is coprime to 2, 3, 5 so columns stagger cleanly across HD/4K widths
        while ((stride_px % 2 == 0) || (stride_px % 3 == 0) || (stride_px % 5 == 0)) {
            ++stride_px;
        }
        const size_t stride_bytes = stride_px * 3;
        const size_t total_bytes = total_pixels * 3;
        for (size_t i = 0; i + 2 < total_bytes; i += stride_bytes) {
            const int dr = std::abs(static_cast<int>(prev_rgb[i]) - static_cast<int>(curr_rgb[i]));
            const int dg = std::abs(static_cast<int>(prev_rgb[i + 1]) - static_cast<int>(curr_rgb[i + 1]));
            const int db = std::abs(static_cast<int>(prev_rgb[i + 2]) - static_cast<int>(curr_rgb[i + 2]));
            const int px_max = std::max(dr, std::max(dg, db));
            if (px_max > max_local_delta) {
                max_local_delta = px_max;
                if (max_local_delta >= 8) break;
            }
        }
    }

    for (int i = 0; i < kGridCells; ++i) {
        if (grid_cnt[i] > 0) {
            const float inv = 1.0f / static_cast<float>(grid_cnt[i]);
            gy_a[i] *= inv;
            gy_b[i] *= inv;
            gcb_a[i] *= inv;
            gcb_b[i] *= inv;
            gcr_a[i] *= inv;
            gcr_b[i] *= inv;
        }
    }

    // 1. HSV color histogram distance (chromatic HS weighted higher for flash invariance)
    const float hs_bhatt = bhattacharyya_distance<kHsBins>(hs_a, hs_b, inv_samples);
    const float v_bhatt = bhattacharyya_distance<kVBins>(v_a, v_b, inv_samples);
    const float hsv_hist_diff = std::clamp(0.72f * hs_bhatt + 0.28f * v_bhatt, 0.0f, 1.0f);

    // 2. Shift-tolerant YCbCr 16x12 structural dissimilarity (invariant to flash & fast pan)
    const auto y_sa = inner_grid_stats(gy_a);
    const auto y_sb = inner_grid_stats(gy_b);
    const auto cb_sa = inner_grid_stats(gcb_a);
    const auto cb_sb = inner_grid_stats(gcb_b);
    const auto cr_sa = inner_grid_stats(gcr_a);
    const auto cr_sb = inner_grid_stats(gcr_b);

    const float struct_sig_a = std::max(y_sa.stddev, std::max(cb_sa.stddev, cr_sa.stddev));
    const float struct_sig_b = std::max(y_sb.stddev, std::max(cb_sb.stddev, cr_sb.stddev));
    const bool both_flat = (struct_sig_a < 2.5f && struct_sig_b < 2.5f);
    const bool one_flat = (!both_flat) &&
        (std::min(struct_sig_a, struct_sig_b) < 2.5f &&
         std::max(struct_sig_a, struct_sig_b) >= 8.0f);

    float struct_diff = 0.0f;
    if (both_flat) {
        struct_diff = std::clamp(mean_l1 / 85.0f, 0.0f, 1.0f);
    } else if (one_flat) {
        const float max_s = std::max(struct_sig_a, struct_sig_b);
        const float min_s = std::min(struct_sig_a, struct_sig_b);
        struct_diff = std::clamp((max_s - min_s) / 40.0f, 0.45f, 1.0f);
    } else {
        // Search 15 coarse shifts (dx in [-2..2], dy in [-1..1], up to +-12.5% pan/frame)
        float best_corr = -1.0f;
        const bool use_y = (y_sa.stddev >= 2.5f && y_sb.stddev >= 2.5f);
        const bool use_cb = (cb_sa.stddev >= 3.0f && cb_sb.stddev >= 3.0f);
        const bool use_cr = (cr_sa.stddev >= 3.0f && cr_sb.stddev >= 3.0f);

        for (int dy = -1; dy <= 1; ++dy) {
            for (int dx = -2; dx <= 2; ++dx) {
                float w_sum = 0.0f;
                float c_sum = 0.0f;
                if (use_y) {
                    c_sum += 0.70f * shifted_zncc_single(gy_a, gy_b, dx, dy, nullptr, nullptr);
                    w_sum += 0.70f;
                }
                if (use_cb) {
                    c_sum += 0.15f * shifted_zncc_single(gcb_a, gcb_b, dx, dy, nullptr, nullptr);
                    w_sum += 0.15f;
                }
                if (use_cr) {
                    c_sum += 0.15f * shifted_zncc_single(gcr_a, gcr_b, dx, dy, nullptr, nullptr);
                    w_sum += 0.15f;
                }
                const float corr = (w_sum > 0.0f) ? (c_sum / w_sum) : 0.0f;
                if (corr > best_corr) best_corr = corr;
            }
        }
        struct_diff = std::clamp(1.0f - std::max(0.0f, best_corr), 0.0f, 1.0f);
    }

    // 3. Calibrated fusion: resistant to exposure flash & fast pan, sharp on hard cuts
    const float l1_gate = std::clamp((mean_l1 - 4.0f) / 14.0f, 0.0f, 1.0f);
    const float raw_score = 0.45f * hsv_hist_diff + 0.55f * struct_diff;

    // When non-flat spatial YCbCr structure is strongly preserved (best_corr > 0.78),
    // large HSV/V shifts come from camera flash/exposure/strobe on the SAME shot
    // (clipped highlights desaturate into white bins), so smoothly dampen by struct_diff.
    float flash_damp = 1.0f;
    if (!both_flat && struct_diff < 0.22f) {
        flash_damp = std::clamp(0.30f + 3.18f * struct_diff, 0.30f, 1.0f);
    }

    float combined = raw_score * flash_damp * l1_gate;
    if (both_flat && hs_bhatt > 0.50f && mean_l1 > 18.0f) {
        combined = std::max(combined, hs_bhatt * 0.85f);
    }
    combined = std::clamp(combined, 0.0f, 1.0f);

    const int32_t is_cut = (combined >= thresh) ? 1 : 0;
    const int32_t is_static = (!is_cut && mean_l1 < 0.75f && max_local_delta < 8) ? 1 : 0;
    const int32_t is_dup =
        (!is_cut && mean_l1 < 2.0f && hsv_hist_diff < 0.12f && struct_diff < 0.12f) ? 1 : 0;

    out_metrics->mean_l1 = mean_l1;
    out_metrics->hsv_hist_diff = hsv_hist_diff;
    out_metrics->struct_diff = struct_diff;
    out_metrics->combined_score = combined;
    out_metrics->max_local_delta = max_local_delta;
    out_metrics->is_scene_cut = is_cut;
    out_metrics->is_static_pair = is_static;
    out_metrics->is_duplicate = is_dup;
    return 0;
}

} // extern "C"
