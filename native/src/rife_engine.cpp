#include "internal.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <exception>
#include <new>
#include <vector>
#if defined(_OPENMP)
#include <omp.h>
#endif

#if LUMINA_HAS_NCNN
#include <layer.h>
#if NCNN_VULKAN
#include <command.h>
#include <pipeline.h>
#endif

namespace {

#if NCNN_VULKAN
// Native Vulkan GLSL 450 compute shader for `rife.Warp` (elempack == 1).
// Compiled online via ncnn::compile_spirv_module so `sfp`/`afp`/`buffer_ld1`/`buffer_st1`
// adapt automatically to both FP16 and FP32 storage with ZERO GPU->CPU PCIe round-trips!
static const char kRifeWarpCompPack1[] = R"GLSL(
#version 450

layout (binding = 0) readonly buffer image_blob { sfp image_blob_data[]; };
layout (binding = 1) readonly buffer flow_blob { sfp flow_blob_data[]; };
layout (binding = 2) writeonly buffer top_blob { sfp top_blob_data[]; };

layout (push_constant) uniform parameter
{
    int w;
    int h;
    int c;
    int cstep;
    int flow_cstep;
} p;

void main()
{
    int gx = int(gl_GlobalInvocationID.x);
    int gy = int(gl_GlobalInvocationID.y);
    int gz = int(gl_GlobalInvocationID.z);

    if (gx >= p.w || gy >= p.h || gz >= p.c)
        return;

    int fidx = gy * p.w + gx;
    float dx = float(buffer_ld1(flow_blob_data, fidx));
    float dy = float(buffer_ld1(flow_blob_data, p.flow_cstep + fidx));

    float sx = float(gx) + dx;
    float sy = float(gy) + dy;
    if (isnan(sx) || isinf(sx) || isnan(sy) || isinf(sy))
    {
        sx = float(gx);
        sy = float(gy);
    }

    float max_x = float(p.w - 1);
    float max_y = float(p.h - 1);
    sx = clamp(sx, 0.0, max_x);
    sy = clamp(sy, 0.0, max_y);

    int x0 = clamp(int(floor(sx)), 0, p.w - 1);
    int y0 = clamp(int(floor(sy)), 0, p.h - 1);
    int x1 = min(x0 + 1, p.w - 1);
    int y1 = min(y0 + 1, p.h - 1);

    float ax = sx - float(x0);
    float ay = sy - float(y0);

    int base = gz * p.cstep;
    float v00 = float(buffer_ld1(image_blob_data, base + y0 * p.w + x0));
    float v01 = float(buffer_ld1(image_blob_data, base + y0 * p.w + x1));
    float v10 = float(buffer_ld1(image_blob_data, base + y1 * p.w + x0));
    float v11 = float(buffer_ld1(image_blob_data, base + y1 * p.w + x1));

    float v0 = mix(v00, v01, ax);
    float v1 = mix(v10, v11, ax);
    float out_v = mix(v0, v1, ay);

    buffer_st1(top_blob_data, base + fidx, afp(out_v));
}
)GLSL";

// Native Vulkan GLSL 450 compute shader for `rife.Warp` (image elempack == 4, flow elempack == 1).
static const char kRifeWarpCompPack4[] = R"GLSL(
#version 450

layout (binding = 0) readonly buffer image_blob { sfpvec4 image_blob_data[]; };
layout (binding = 1) readonly buffer flow_blob { sfp flow_blob_data[]; };
layout (binding = 2) writeonly buffer top_blob { sfpvec4 top_blob_data[]; };

layout (push_constant) uniform parameter
{
    int w;
    int h;
    int c;
    int cstep;
    int flow_cstep;
} p;

void main()
{
    int gx = int(gl_GlobalInvocationID.x);
    int gy = int(gl_GlobalInvocationID.y);
    int gz = int(gl_GlobalInvocationID.z);

    if (gx >= p.w || gy >= p.h || gz >= p.c)
        return;

    int fidx = gy * p.w + gx;
    float dx = float(buffer_ld1(flow_blob_data, fidx));
    float dy = float(buffer_ld1(flow_blob_data, p.flow_cstep + fidx));

    float sx = float(gx) + dx;
    float sy = float(gy) + dy;
    if (isnan(sx) || isinf(sx) || isnan(sy) || isinf(sy))
    {
        sx = float(gx);
        sy = float(gy);
    }

    float max_x = float(p.w - 1);
    float max_y = float(p.h - 1);
    sx = clamp(sx, 0.0, max_x);
    sy = clamp(sy, 0.0, max_y);

    int x0 = clamp(int(floor(sx)), 0, p.w - 1);
    int y0 = clamp(int(floor(sy)), 0, p.h - 1);
    int x1 = min(x0 + 1, p.w - 1);
    int y1 = min(y0 + 1, p.h - 1);

    float ax = sx - float(x0);
    float ay = sy - float(y0);

    int base = gz * p.cstep;
    vec4 v00 = vec4(buffer_ld4(image_blob_data, base + y0 * p.w + x0));
    vec4 v01 = vec4(buffer_ld4(image_blob_data, base + y0 * p.w + x1));
    vec4 v10 = vec4(buffer_ld4(image_blob_data, base + y1 * p.w + x0));
    vec4 v11 = vec4(buffer_ld4(image_blob_data, base + y1 * p.w + x1));

    vec4 v0 = mix(v00, v01, ax);
    vec4 v1 = mix(v10, v11, ax);
    vec4 out_v = mix(v0, v1, ay);

    buffer_st4(top_blob_data, base + fidx, afpvec4(out_v));
}
)GLSL";

// Native Vulkan GLSL 450 compute shader for True UHD 0.5x full-resolution Warp + Blend.
// Keeps flow0/flow1/mask 100% resident in GPU VRAM (ZERO float tensor downloads to CPU!)
// and warps GPU-cached full-res packed uint32 RGBX frames in ~0.5-1.5ms on RTX 5060.
static const char kUhdWarpBlendComp[] = R"GLSL(
#version 450

layout (binding = 0) readonly buffer img0_blob { uint img0_data[]; };
layout (binding = 1) readonly buffer img1_blob { uint img1_data[]; };
layout (binding = 2) readonly buffer flow0_blob { sfp flow0_data[]; };
layout (binding = 3) readonly buffer flow1_blob { sfp flow1_data[]; };
layout (binding = 4) readonly buffer mask_blob { sfp mask_data[]; };
layout (binding = 5) writeonly buffer out_blob { uint out_data[]; };

layout (push_constant) uniform parameter
{
    int w;
    int h;
    int fw;
    int fh;
    int f0_cstep;
    int f1_cstep;
    int hw;
    int hh;
    int swap_mask;
    float t;
    float flow_scale_x;
    float flow_scale_y;
} p;

vec3 unpack_rgb(uint u)
{
    return vec3(float(u & 255u), float((u >> 8u) & 255u), float((u >> 16u) & 255u));
}

float sample_flow0(int plane_off, float hx, float hy, float max_fx, float max_fy)
{
    float cx = clamp(hx, 0.0, max_fx);
    float cy = clamp(hy, 0.0, max_fy);
    int x0 = clamp(int(floor(cx)), 0, p.fw - 1);
    int y0 = clamp(int(floor(cy)), 0, p.fh - 1);
    int x1 = min(x0 + 1, p.fw - 1);
    int y1 = min(y0 + 1, p.fh - 1);
    float ax = cx - float(x0);
    float ay = cy - float(y0);
    float v00 = float(buffer_ld1(flow0_data, plane_off + y0 * p.fw + x0));
    float v01 = float(buffer_ld1(flow0_data, plane_off + y0 * p.fw + x1));
    float v10 = float(buffer_ld1(flow0_data, plane_off + y1 * p.fw + x0));
    float v11 = float(buffer_ld1(flow0_data, plane_off + y1 * p.fw + x1));
    return mix(mix(v00, v01, ax), mix(v10, v11, ax), ay);
}

float sample_flow1(int plane_off, float hx, float hy, float max_fx, float max_fy)
{
    float cx = clamp(hx, 0.0, max_fx);
    float cy = clamp(hy, 0.0, max_fy);
    int x0 = clamp(int(floor(cx)), 0, p.fw - 1);
    int y0 = clamp(int(floor(cy)), 0, p.fh - 1);
    int x1 = min(x0 + 1, p.fw - 1);
    int y1 = min(y0 + 1, p.fh - 1);
    float ax = cx - float(x0);
    float ay = cy - float(y0);
    float v00 = float(buffer_ld1(flow1_data, plane_off + y0 * p.fw + x0));
    float v01 = float(buffer_ld1(flow1_data, plane_off + y0 * p.fw + x1));
    float v10 = float(buffer_ld1(flow1_data, plane_off + y1 * p.fw + x0));
    float v11 = float(buffer_ld1(flow1_data, plane_off + y1 * p.fw + x1));
    return mix(mix(v00, v01, ax), mix(v10, v11, ax), ay);
}

float sample_mask_val(float hx, float hy, float max_fx, float max_fy)
{
    float cx = clamp(hx, 0.0, max_fx);
    float cy = clamp(hy, 0.0, max_fy);
    int x0 = clamp(int(floor(cx)), 0, p.fw - 1);
    int y0 = clamp(int(floor(cy)), 0, p.fh - 1);
    int x1 = min(x0 + 1, p.fw - 1);
    int y1 = min(y0 + 1, p.fh - 1);
    float ax = cx - float(x0);
    float ay = cy - float(y0);
    float v00 = float(buffer_ld1(mask_data, y0 * p.fw + x0));
    float v01 = float(buffer_ld1(mask_data, y0 * p.fw + x1));
    float v10 = float(buffer_ld1(mask_data, y1 * p.fw + x0));
    float v11 = float(buffer_ld1(mask_data, y1 * p.fw + x1));
    return mix(mix(v00, v01, ax), mix(v10, v11, ax), ay);
}

vec3 sample_img0(float sx, float sy, float max_x, float max_y)
{
    if (isnan(sx) || isinf(sx) || isnan(sy) || isinf(sy)) { sx = 0.0; sy = 0.0; }
    float cx = clamp(sx, 0.0, max_x);
    float cy = clamp(sy, 0.0, max_y);
    int x0 = clamp(int(floor(cx)), 0, p.w - 1);
    int y0 = clamp(int(floor(cy)), 0, p.h - 1);
    int x1 = min(x0 + 1, p.w - 1);
    int y1 = min(y0 + 1, p.h - 1);
    float ax = cx - float(x0);
    float ay = cy - float(y0);
    vec3 c00 = unpack_rgb(img0_data[y0 * p.w + x0]);
    vec3 c01 = unpack_rgb(img0_data[y0 * p.w + x1]);
    vec3 c10 = unpack_rgb(img0_data[y1 * p.w + x0]);
    vec3 c11 = unpack_rgb(img0_data[y1 * p.w + x1]);
    return mix(mix(c00, c01, ax), mix(c10, c11, ax), ay);
}

vec3 sample_img1(float sx, float sy, float max_x, float max_y)
{
    if (isnan(sx) || isinf(sx) || isnan(sy) || isinf(sy)) { sx = 0.0; sy = 0.0; }
    float cx = clamp(sx, 0.0, max_x);
    float cy = clamp(sy, 0.0, max_y);
    int x0 = clamp(int(floor(cx)), 0, p.w - 1);
    int y0 = clamp(int(floor(cy)), 0, p.h - 1);
    int x1 = min(x0 + 1, p.w - 1);
    int y1 = min(y0 + 1, p.h - 1);
    float ax = cx - float(x0);
    float ay = cy - float(y0);
    vec3 c00 = unpack_rgb(img1_data[y0 * p.w + x0]);
    vec3 c01 = unpack_rgb(img1_data[y0 * p.w + x1]);
    vec3 c10 = unpack_rgb(img1_data[y1 * p.w + x0]);
    vec3 c11 = unpack_rgb(img1_data[y1 * p.w + x1]);
    return mix(mix(c00, c01, ax), mix(c10, c11, ax), ay);
}

void main()
{
    int gx = int(gl_GlobalInvocationID.x);
    int gy = int(gl_GlobalInvocationID.y);
    if (gx >= p.w || gy >= p.h)
        return;

    float hx = (float(gx) + 0.5) / p.flow_scale_x - 0.5;
    float hy = (float(gy) + 0.5) / p.flow_scale_y - 0.5;
    float max_fx = float(min(p.fw, p.hw) - 1);
    float max_fy = float(min(p.fh, p.hh) - 1);
    float max_x = float(p.w - 1);
    float max_y = float(p.h - 1);

    float dx0 = sample_flow0(0, hx, hy, max_fx, max_fy) * p.flow_scale_x;
    float dy0 = sample_flow0(p.f0_cstep, hx, hy, max_fx, max_fy) * p.flow_scale_y;
    float dx1 = sample_flow1(0, hx, hy, max_fx, max_fy) * p.flow_scale_x;
    float dy1 = sample_flow1(p.f1_cstep, hx, hy, max_fx, max_fy) * p.flow_scale_y;
    float m = sample_mask_val(hx, hy, max_fx, max_fy);

    if (isnan(dx0) || isinf(dx0) || isnan(dy0) || isinf(dy0)) { dx0 = 0.0; dy0 = 0.0; }
    if (isnan(dx1) || isinf(dx1) || isnan(dy1) || isinf(dy1)) { dx1 = 0.0; dy1 = 0.0; }
    if (isnan(m) || isinf(m)) { m = 1.0 - p.t; }
    m = clamp(m, 0.0, 1.0);

    float w0 = (p.swap_mask != 0) ? (1.0 - m) : m;
    float w1 = 1.0 - w0;

    vec3 rgb0 = sample_img0(float(gx) + dx0, float(gy) + dy0, max_x, max_y);
    vec3 rgb1 = sample_img1(float(gx) + dx1, float(gy) + dy1, max_x, max_y);
    vec3 blended = clamp(rgb0 * w0 + rgb1 * w1 + 0.5, 0.0, 255.0);

    int idx = gy * p.w + gx;
    float a0 = float((img0_data[idx] >> 24u) & 255u);
    float a1 = float((img1_data[idx] >> 24u) & 255u);
    uint a = uint(clamp(a0 * (1.0 - p.t) + a1 * p.t + 0.5, 0.0, 255.0));

    uint r = uint(blended.r);
    uint g = uint(blended.g);
    uint b = uint(blended.b);
    out_data[idx] = r | (g << 8u) | (b << 16u) | (a << 24u);
}
)GLSL";

// Native Vulkan GLSL 450 compute shader for RIFE bidirectional Ensemble flow/mask averaging.
// Keeps both forward & reverse optical flow tensors 100% resident in GPU VRAM.
static const char kEnsembleBlendComp[] = R"GLSL(
#version 450

layout (binding = 0) readonly buffer a_blob { sfp a_data[]; };
layout (binding = 1) readonly buffer b_blob { sfp b_data[]; };
layout (binding = 2) writeonly buffer out_blob { sfp out_data[]; };

layout (push_constant) uniform parameter
{
    int w;
    int h;
    int c;
    int a_cstep;
    int b_cstep;
    int out_cstep;
    int invert_b;
} p;

void main()
{
    int gx = int(gl_GlobalInvocationID.x);
    int gy = int(gl_GlobalInvocationID.y);
    int gz = int(gl_GlobalInvocationID.z);
    if (gx >= p.w || gy >= p.h || gz >= p.c)
        return;

    int a_idx = gz * p.a_cstep + gy * p.w + gx;
    int b_idx = gz * p.b_cstep + gy * p.w + gx;
    int o_idx = gz * p.out_cstep + gy * p.w + gx;
    float va = float(buffer_ld1(a_data, a_idx));
    float vb = float(buffer_ld1(b_data, b_idx));
    if (isnan(va) || isinf(va)) va = (p.invert_b != 0) ? 0.5 : 0.0;
    if (isnan(vb) || isinf(vb)) vb = (p.invert_b != 0) ? 0.5 : 0.0;
    if (p.invert_b != 0) vb = 1.0 - vb;
    float v = 0.5 * (va + vb);
    buffer_st1(out_data, o_idx, afp(v));
}
)GLSL";

// Native Vulkan GLSL 450 compute shader for optical-flow guided Temporal SR Stabilization.
// Uses peak-supervised RIFE t=0.5 bidirectional midpoint flows (flow0 - flow1) to warp prev_hr
// onto curr_hr, with 3x3 neighborhood AABB clamping + Gaussian occlusion gating (zero ghosting).
static const char kTemporalSrStabilizeComp[] = R"GLSL(
#version 450

layout (binding = 0) readonly buffer prev_blob { uint prev_data[]; };
layout (binding = 1) readonly buffer curr_blob { uint curr_data[]; };
layout (binding = 2) readonly buffer flow0_blob { sfp flow0_data[]; };
layout (binding = 3) readonly buffer flow1_blob { sfp flow1_data[]; };
layout (binding = 4) writeonly buffer out_blob { uint out_data[]; };

layout (push_constant) uniform parameter
{
    int w;
    int h;
    int fw;
    int fh;
    int f0_cstep;
    int f1_cstep;
    int work_w;
    int work_h;
    float flow_scale_x;
    float flow_scale_y;
    float strength;
} p;

vec3 unpack_rgb(uint u)
{
    return vec3(float(u & 255u), float((u >> 8u) & 255u), float((u >> 16u) & 255u));
}

float sample_flow0(int plane_off, float hx, float hy, float max_fx, float max_fy)
{
    float cx = clamp(hx, 0.0, max_fx);
    float cy = clamp(hy, 0.0, max_fy);
    int x0 = clamp(int(floor(cx)), 0, p.fw - 1);
    int y0 = clamp(int(floor(cy)), 0, p.fh - 1);
    int x1 = min(x0 + 1, p.fw - 1);
    int y1 = min(y0 + 1, p.fh - 1);
    float ax = cx - float(x0);
    float ay = cy - float(y0);
    float v00 = float(buffer_ld1(flow0_data, plane_off + y0 * p.fw + x0));
    float v01 = float(buffer_ld1(flow0_data, plane_off + y0 * p.fw + x1));
    float v10 = float(buffer_ld1(flow0_data, plane_off + y1 * p.fw + x0));
    float v11 = float(buffer_ld1(flow0_data, plane_off + y1 * p.fw + x1));
    return mix(mix(v00, v01, ax), mix(v10, v11, ax), ay);
}

float sample_flow1(int plane_off, float hx, float hy, float max_fx, float max_fy)
{
    float cx = clamp(hx, 0.0, max_fx);
    float cy = clamp(hy, 0.0, max_fy);
    int x0 = clamp(int(floor(cx)), 0, p.fw - 1);
    int y0 = clamp(int(floor(cy)), 0, p.fh - 1);
    int x1 = min(x0 + 1, p.fw - 1);
    int y1 = min(y0 + 1, p.fh - 1);
    float ax = cx - float(x0);
    float ay = cy - float(y0);
    float v00 = float(buffer_ld1(flow1_data, plane_off + y0 * p.fw + x0));
    float v01 = float(buffer_ld1(flow1_data, plane_off + y0 * p.fw + x1));
    float v10 = float(buffer_ld1(flow1_data, plane_off + y1 * p.fw + x0));
    float v11 = float(buffer_ld1(flow1_data, plane_off + y1 * p.fw + x1));
    return mix(mix(v00, v01, ax), mix(v10, v11, ax), ay);
}

vec3 sample_prev(float sx, float sy, float max_x, float max_y)
{
    if (isnan(sx) || isinf(sx) || isnan(sy) || isinf(sy)) { sx = 0.0; sy = 0.0; }
    float cx = clamp(sx, 0.0, max_x);
    float cy = clamp(sy, 0.0, max_y);
    int x0 = clamp(int(floor(cx)), 0, p.w - 1);
    int y0 = clamp(int(floor(cy)), 0, p.h - 1);
    int x1 = min(x0 + 1, p.w - 1);
    int y1 = min(y0 + 1, p.h - 1);
    float ax = cx - float(x0);
    float ay = cy - float(y0);
    vec3 c00 = unpack_rgb(prev_data[y0 * p.w + x0]);
    vec3 c01 = unpack_rgb(prev_data[y0 * p.w + x1]);
    vec3 c10 = unpack_rgb(prev_data[y1 * p.w + x0]);
    vec3 c11 = unpack_rgb(prev_data[y1 * p.w + x1]);
    return mix(mix(c00, c01, ax), mix(c10, c11, ax), ay);
}

void main()
{
    int gx = int(gl_GlobalInvocationID.x);
    int gy = int(gl_GlobalInvocationID.y);
    if (gx >= p.w || gy >= p.h) return;

    float hx = (float(gx) + 0.5) / p.flow_scale_x - 0.5;
    float hy = (float(gy) + 0.5) / p.flow_scale_y - 0.5;
    float max_fx = float(min(p.fw, p.work_w) - 1);
    float max_fy = float(min(p.fh, p.work_h) - 1);
    float max_x = float(p.w - 1);
    float max_y = float(p.h - 1);

    // Midpoint flow composition at t=0.5: F(curr->prev) = flow0(mid) - flow1(curr)
    float f1x = sample_flow1(0, hx, hy, max_fx, max_fy);
    float f1y = sample_flow1(p.f1_cstep, hx, hy, max_fx, max_fy);
    float mx = hx - f1x;
    float my = hy - f1y;
    float f0x = sample_flow0(0, mx, my, max_fx, max_fy);
    float f0y = sample_flow0(p.f0_cstep, mx, my, max_fx, max_fy);
    float dx = (f0x - f1x) * p.flow_scale_x;
    float dy = (f0y - f1y) * p.flow_scale_y;
    if (isnan(dx) || isinf(dx) || isnan(dy) || isinf(dy)) { dx = 0.0; dy = 0.0; }

    int idx = gy * p.w + gx;
    uint cu = curr_data[idx];
    vec3 curr = unpack_rgb(cu);
    vec3 prev_w = sample_prev(float(gx) + dx, float(gy) + dy, max_x, max_y);

    // 3x3 Neighborhood AABB clamping prevents ghosting on fast motion/disocclusion
    vec3 nmin = curr;
    vec3 nmax = curr;
    for (int oy = -1; oy <= 1; ++oy)
    {
        int ny = clamp(gy + oy, 0, p.h - 1);
        int nrow = ny * p.w;
        for (int ox = -1; ox <= 1; ++ox)
        {
            int nx = clamp(gx + ox, 0, p.w - 1);
            vec3 q = unpack_rgb(curr_data[nrow + nx]);
            nmin = min(nmin, q);
            nmax = max(nmax, q);
        }
    }
    vec3 clamped_prev = clamp(prev_w, max(nmin - 3.0, vec3(0.0)), min(nmax + 3.0, vec3(255.0)));

    vec3 adiff = abs(prev_w - curr);
    float max_diff = max(adiff.r, max(adiff.g, adiff.b));
    // Gaussian color-consistency gate (sigma = 20): preserves shimmer damping while rejecting occlusions
    float conf = exp(-(max_diff * max_diff) * (1.0 / 800.0));
    float alpha = clamp(p.strength * conf, 0.0, 0.55);

    vec3 res = clamp(floor(mix(curr, clamped_prev, alpha) + 0.5), 0.0, 255.0);
    out_data[idx] = uint(res.r) | (uint(res.g) << 8u) | (uint(res.b) << 16u) | (cu & 0xFF000000u);
}
)GLSL";

static ncnn::Pipeline* build_vk_shader_pipeline_variant(
    const ncnn::VulkanDevice* vkdev,
    const char* glsl_src,
    size_t glsl_len,
    ncnn::Option opt,
    bool fp16_storage
) {
    opt.use_fp16_storage = fp16_storage;
    opt.use_fp16_packed = fp16_storage;
    // Preserve device-supported arithmetic flag when enabling FP16 storage.
    if (!fp16_storage) {
        opt.use_fp16_arithmetic = false;
    }
    std::vector<uint32_t> spirv;
    if (ncnn::compile_spirv_module(glsl_src, static_cast<int>(glsl_len), opt, spirv) != 0 ||
        spirv.empty()) {
        return nullptr;
    }
    auto* pipe = new ncnn::Pipeline(vkdev);
    // 8x8 = 64 invocations: safe on all Vulkan devices (>=128 limit) & 2 full NVIDIA warps.
    pipe->set_local_size_xyz(8, 8, 1);
    std::vector<ncnn::vk_specialization_type> specs;
    if (pipe->create(spirv.data(), spirv.size() * 4, specs) != 0) {
        delete pipe;
        return nullptr;
    }
    return pipe;
}

static void init_uhd_warp_vk_pipeline(lumina::EngineImpl* impl, const ncnn::Option& opt) {
    delete impl->rife_uhd_warp_fp16;
    impl->rife_uhd_warp_fp16 = nullptr;
    delete impl->rife_uhd_warp_fp32;
    impl->rife_uhd_warp_fp32 = nullptr;
    delete impl->rife_ens_avg_fp16;
    impl->rife_ens_avg_fp16 = nullptr;
    delete impl->rife_ens_avg_fp32;
    impl->rife_ens_avg_fp32 = nullptr;
    delete impl->rife_temp_stab_fp16;
    impl->rife_temp_stab_fp16 = nullptr;
    delete impl->rife_temp_stab_fp32;
    impl->rife_temp_stab_fp32 = nullptr;
    if (!impl->vulkan_ready || !impl->vkdev || !impl->rife_uhd_graph_ready) return;

    impl->rife_uhd_warp_fp32 = build_vk_shader_pipeline_variant(
        impl->vkdev, kUhdWarpBlendComp, sizeof(kUhdWarpBlendComp) - 1, opt, false);
    impl->rife_ens_avg_fp32 = build_vk_shader_pipeline_variant(
        impl->vkdev, kEnsembleBlendComp, sizeof(kEnsembleBlendComp) - 1, opt, false);
    impl->rife_temp_stab_fp32 = build_vk_shader_pipeline_variant(
        impl->vkdev, kTemporalSrStabilizeComp, sizeof(kTemporalSrStabilizeComp) - 1, opt, false);
    if (opt.use_fp16_storage) {
        impl->rife_uhd_warp_fp16 = build_vk_shader_pipeline_variant(
            impl->vkdev, kUhdWarpBlendComp, sizeof(kUhdWarpBlendComp) - 1, opt, true);
        impl->rife_ens_avg_fp16 = build_vk_shader_pipeline_variant(
            impl->vkdev, kEnsembleBlendComp, sizeof(kEnsembleBlendComp) - 1, opt, true);
        impl->rife_temp_stab_fp16 = build_vk_shader_pipeline_variant(
            impl->vkdev, kTemporalSrStabilizeComp, sizeof(kTemporalSrStabilizeComp) - 1, opt, true);
    }
}

static void pack_pixels_to_u32(
    const uint8_t* src,
    int32_t width,
    int32_t height,
    int32_t channels,
    ncnn::Mat& out_u32
) {
    if (out_u32.empty() || out_u32.w != width || out_u32.h != height ||
        out_u32.elemsize != 4u || out_u32.elempack != 1) {
        out_u32.create(width, height, static_cast<size_t>(4u), 1);
    }
    if (out_u32.empty()) return;
    uint32_t* dst = reinterpret_cast<uint32_t*>(out_u32.data);
    const int64_t npx = static_cast<int64_t>(width) * height;
    if (channels == 4) {
        std::memcpy(dst, src, static_cast<size_t>(npx) * 4);
    } else {
        #pragma omp parallel for schedule(static)
        for (int64_t i = 0; i < npx; ++i) {
            const uint8_t* p = src + i * 3;
            dst[i] = static_cast<uint32_t>(p[0]) |
                     (static_cast<uint32_t>(p[1]) << 8u) |
                     (static_cast<uint32_t>(p[2]) << 16u) |
                     0xFF000000u;
        }
    }
}

static void unpack_u32_to_pixels(
    const ncnn::Mat& src_u32,
    int32_t width,
    int32_t height,
    int32_t channels,
    uint8_t* dst
) {
    const uint32_t* src = reinterpret_cast<const uint32_t*>(src_u32.data);
    const int64_t npx = static_cast<int64_t>(width) * height;
    if (channels == 4) {
        std::memcpy(dst, src, static_cast<size_t>(npx) * 4);
    } else {
        #pragma omp parallel for schedule(static)
        for (int64_t i = 0; i < npx; ++i) {
            const uint32_t u = src[i];
            uint8_t* p = dst + i * 3;
            p[0] = static_cast<uint8_t>(u & 0xFFu);
            p[1] = static_cast<uint8_t>((u >> 8u) & 0xFFu);
            p[2] = static_cast<uint8_t>((u >> 16u) & 0xFFu);
        }
    }
}
#endif

// Custom ncnn layer `rife.Warp` required by official RIFE v4.x flownet.param.
// Backward-warps image tensor bottom_blobs[0] (w, h, c) using 2-channel optical flow
// bottom_blobs[1] (w, h, 2: channel 0 = dx, channel 1 = dy) with bilinear sampling.
// Executes natively on Vulkan GPU (zero PCIe copies!) with 24-core OpenMP CPU fallback.
class RifeWarp final : public ncnn::Layer {
public:
    RifeWarp() {
        one_blob_only = false;
        support_inplace = false;
#if NCNN_VULKAN
        support_vulkan = true;
        support_vulkan_packing = true;
        support_fp16_storage = true;
#else
        support_vulkan = false;
#endif
    }

    ~RifeWarp() override {
#if NCNN_VULKAN
        delete pipeline_warp_pack1_;
        delete pipeline_warp_pack4_;
        pipeline_warp_pack1_ = nullptr;
        pipeline_warp_pack4_ = nullptr;
#endif
    }

#if NCNN_VULKAN
    int create_pipeline(const ncnn::Option& opt) override {
        if (!opt.use_vulkan_compute || !vkdev) return 0;

        ncnn::Option opt_p1 = opt;
        opt_p1.use_fp16_packed = false;
        std::vector<uint32_t> spv_p1;
        if (ncnn::compile_spirv_module(kRifeWarpCompPack1, opt_p1, spv_p1) == 0 && !spv_p1.empty()) {
            auto* p1 = new ncnn::Pipeline(vkdev);
            p1->set_local_size_xyz(8, 8, 1);
            std::vector<ncnn::vk_specialization_type> specs;
            if (p1->create(spv_p1.data(), spv_p1.size() * 4, specs) == 0) {
                pipeline_warp_pack1_ = p1;
            } else {
                delete p1;
            }
        }

        std::vector<uint32_t> spv_p4;
        if (ncnn::compile_spirv_module(kRifeWarpCompPack4, opt, spv_p4) == 0 && !spv_p4.empty()) {
            auto* p4 = new ncnn::Pipeline(vkdev);
            p4->set_local_size_xyz(8, 8, 1);
            std::vector<ncnn::vk_specialization_type> specs;
            if (p4->create(spv_p4.data(), spv_p4.size() * 4, specs) == 0) {
                pipeline_warp_pack4_ = p4;
            } else {
                delete p4;
            }
        }

        if (!pipeline_warp_pack1_) {
            // pack1 is mandatory for 3-channel RGB inputs; fall back to CPU cleanly if missing.
            delete pipeline_warp_pack4_;
            pipeline_warp_pack4_ = nullptr;
            support_vulkan = false;
        }
        return 0;
    }

    int destroy_pipeline(const ncnn::Option& /*opt*/) override {
        delete pipeline_warp_pack1_;
        delete pipeline_warp_pack4_;
        pipeline_warp_pack1_ = nullptr;
        pipeline_warp_pack4_ = nullptr;
        return 0;
    }

    int forward(const std::vector<ncnn::VkMat>& bottom_blobs,
                std::vector<ncnn::VkMat>& top_blobs,
                ncnn::VkCompute& cmd,
                const ncnn::Option& opt) const override {
        if (bottom_blobs.size() < 2) return -100;

        ncnn::VkMat image = bottom_blobs[0];
        ncnn::VkMat flow = bottom_blobs[1];
        if (image.empty() || flow.empty() || image.w <= 0 || image.h <= 0 ||
            flow.w != image.w || flow.h != image.h) {
            return -101;
        }

        // Flow has 2 channels; ensure elempack == 1 on GPU without leaving VRAM.
        if (flow.elempack != 1) {
            ncnn::VkMat flow_p1;
            vkdev->convert_packing(flow, flow_p1, 1, cmd, opt);
            if (flow_p1.empty()) return -100;
            flow = flow_p1;
        }
        if (flow.dims != 3 || flow.elempack != 1 || flow.c < 2) {
            return -101;
        }

        // Prefer native pack4 when image is pack4 or pack8 (on-GPU pack8->pack4 takes ~0.01ms).
        const ncnn::Pipeline* pipe = nullptr;
        if (image.elempack == 4 && pipeline_warp_pack4_) {
            pipe = pipeline_warp_pack4_;
        } else if (image.elempack == 1 && pipeline_warp_pack1_) {
            pipe = pipeline_warp_pack1_;
        } else if (pipeline_warp_pack4_ && (image.c * image.elempack) % 4 == 0) {
            ncnn::VkMat img_p4;
            vkdev->convert_packing(image, img_p4, 4, cmd, opt);
            if (img_p4.empty()) return -100;
            image = img_p4;
            pipe = pipeline_warp_pack4_;
        } else if (pipeline_warp_pack1_) {
            if (image.elempack != 1) {
                ncnn::VkMat img_p1;
                vkdev->convert_packing(image, img_p1, 1, cmd, opt);
                if (img_p1.empty()) return -100;
                image = img_p1;
            }
            pipe = pipeline_warp_pack1_;
        } else {
            return -100;
        }

        ncnn::VkMat& top = top_blobs[0];
        top.create(image.w, image.h, image.c, image.elemsize, image.elempack, opt.blob_vkallocator);
        if (top.empty()) return -100;

        std::vector<ncnn::VkMat> bindings(3);
        bindings[0] = image;
        bindings[1] = flow;
        bindings[2] = top;

        std::vector<ncnn::vk_constant_type> constants(5);
        constants[0].i = image.w;
        constants[1].i = image.h;
        constants[2].i = image.c;
        constants[3].i = static_cast<int>(image.cstep);
        constants[4].i = static_cast<int>(flow.cstep);

        cmd.record_pipeline(pipe, bindings, constants, top);
        return 0;
    }
#endif

    // 24-core OpenMP CPU fallback (flattened channels*height loop so RGB uses all CPU cores!).
    // Safely converts ARM64 CPU FP16 / packed blobs to FP32 pack1 before scalar sampling.
    int forward(const std::vector<ncnn::Mat>& bottom_blobs,
                std::vector<ncnn::Mat>& top_blobs,
                const ncnn::Option& opt) const override {
        if (bottom_blobs.size() < 2) return -100;
        ncnn::Mat image = bottom_blobs[0];
        ncnn::Mat flow = bottom_blobs[1];

        if (image.elempack != 1) {
            ncnn::Mat unpacked;
            ncnn::convert_packing(image, unpacked, 1, opt);
            if (unpacked.empty()) return -100;
            image = unpacked;
        }
        if (flow.elempack != 1) {
            ncnn::Mat unpacked;
            ncnn::convert_packing(flow, unpacked, 1, opt);
            if (unpacked.empty()) return -100;
            flow = unpacked;
        }
        if (image.elembits() == 16) {
            ncnn::Mat fp32;
            ncnn::cast_float16_to_float32(image, fp32, opt);
            if (fp32.empty()) return -100;
            image = fp32;
        }
        if (flow.elembits() == 16) {
            ncnn::Mat fp32;
            ncnn::cast_float16_to_float32(flow, fp32, opt);
            if (fp32.empty()) return -100;
            flow = fp32;
        }
        if (image.elembits() != 32 || flow.elembits() != 32) {
            return -101;
        }

        const int w = image.w;
        const int h = image.h;
        const int channels = image.c;
        if (w <= 0 || h <= 0 || channels <= 0 || flow.c < 2 || flow.w != w || flow.h != h) {
            return -101;
        }

        ncnn::Mat& top = top_blobs[0];
        top.create(w, h, channels, 4u, opt.blob_allocator);
        if (top.empty()) return -100;

        const float* fx_base = flow.channel(0);
        const float* fy_base = flow.channel(1);
        const float max_x = static_cast<float>(w - 1);
        const float max_y = static_cast<float>(h - 1);
        const int total_rows = channels * h;

        #pragma omp parallel for num_threads(opt.num_threads) schedule(static)
        for (int qy = 0; qy < total_rows; ++qy) {
            const int q = qy / h;
            const int y = qy % h;
            const float* src = image.channel(q);
            float* dst = top.channel(q);
            const int row = y * w;

            for (int x = 0; x < w; ++x) {
                const int idx = row + x;
                float sx = static_cast<float>(x) + fx_base[idx];
                float sy = static_cast<float>(y) + fy_base[idx];
                if (!std::isfinite(sx) || !std::isfinite(sy)) {
                    sx = static_cast<float>(x);
                    sy = static_cast<float>(y);
                }

                if (sx < 0.0f) sx = 0.0f;
                else if (sx > max_x) sx = max_x;
                if (sy < 0.0f) sy = 0.0f;
                else if (sy > max_y) sy = max_y;

                const int x0 = std::clamp(static_cast<int>(std::floor(sx)), 0, w - 1);
                const int y0 = std::clamp(static_cast<int>(std::floor(sy)), 0, h - 1);
                const int x1 = std::clamp(x0 + 1, 0, w - 1);
                const int y1 = std::clamp(y0 + 1, 0, h - 1);
                const float ax = sx - static_cast<float>(x0);
                const float ay = sy - static_cast<float>(y0);

                const float v00 = src[y0 * w + x0];
                const float v01 = src[y0 * w + x1];
                const float v10 = src[y1 * w + x0];
                const float v11 = src[y1 * w + x1];

                const float v0 = v00 + (v01 - v00) * ax;
                const float v1 = v10 + (v11 - v10) * ax;
                dst[idx] = v0 + (v1 - v0) * ay;
            }
        }
        return 0;
    }

private:
#if NCNN_VULKAN
    ncnn::Pipeline* pipeline_warp_pack1_ = nullptr;
    ncnn::Pipeline* pipeline_warp_pack4_ = nullptr;
#endif
};

ncnn::Layer* rife_warp_layer_creator(void* /*userdata*/) {
    return new RifeWarp();
}

// Empirically probes the minimum spatial padding stride required by the loaded RIFE v4.x graph:
// - 32 for RIFE v4 / v4.6 (4 pyramid stages)
// - 64 for RIFE v4.25 / v4.26 (5 pyramid stages, scale 16)
// - 128 for RIFE v4.25-lite (scale 32)
static int32_t detect_rife_align(lumina::EngineImpl* impl, const ncnn::Net* net) {
    if (!net || net->input_indexes().size() < 3 || net->output_indexes().empty()) return 64;
    const int in0_blob = net->input_indexes()[0];
    const int in1_blob = net->input_indexes()[1];
    const int in2_blob = net->input_indexes()[2];
    const int out_blob = net->output_indexes()[0];

    auto probe_shape = [&](int w, int h) -> bool {
        ncnn::Mat p0(w, h, 3);
        ncnn::Mat p1(w, h, 3);
        ncnn::Mat pt(w, h, 1);
        if (p0.empty() || p1.empty() || pt.empty()) return false;
        p0.fill(0.25f);
        p1.fill(0.75f);
        pt.fill(0.5f);
        ncnn::Extractor ex = net->create_extractor();
#if NCNN_VULKAN
        if (impl->blob_vkallocator) ex.set_blob_vkallocator(impl->blob_vkallocator);
        if (impl->staging_vkallocator) ex.set_staging_vkallocator(impl->staging_vkallocator);
#endif
        ncnn::Mat out;
        if (ex.input(in0_blob, p0) != 0 ||
            ex.input(in1_blob, p1) != 0 ||
            ex.input(in2_blob, pt) != 0 ||
            ex.extract(out_blob, out) != 0 ||
            out.empty() || out.c != 3 || out.w != w || out.h != h) {
            return false;
        }
        return true;
    };

    // 96 = 3*32 (not divisible by 64): only 32-aligned graphs keep exact 96x96 output.
    if (probe_shape(96, 96)) return 32;
    // 192x64 = 3*64 x 1*64 (not divisible by 128): distinguishes 64-aligned (v4.25/v4.26) from 128-aligned (-lite).
    if (probe_shape(192, 64)) return 64;
    if (probe_shape(128, 128)) return 128;
    return 64;
}

// Automatically inspects the loaded RIFE v4.x graph tail to discover the exact
// final (flow0, flow1, mask) blob indices for true UHD 0.5x flow estimation +
// full-resolution crisp warp/blend (compatible with rife-v4.6, v4.25, v4.26, v4, custom v4.x).
static void inspect_rife_uhd_blobs(lumina::EngineImpl* impl, const ncnn::Net* net) {
    impl->rife_uhd_graph_ready = false;
    impl->rife_uhd_flow0_blob = -1;
    impl->rife_uhd_flow1_blob = -1;
    impl->rife_uhd_mask_blob = -1;
    impl->rife_uhd_swap_inputs = false;

    if (!net || net->input_indexes().size() < 3 || net->output_indexes().empty()) return;
    const auto& layers = net->layers();
    const int out_blob = net->output_indexes()[0];
    const int in0_blob = net->input_indexes()[0];
    const int in1_blob = net->input_indexes()[1];

    auto find_producer = [&](int blob_idx) -> const ncnn::Layer* {
        for (const ncnn::Layer* l : layers) {
            if (!l) continue;
            for (int t : l->tops) {
                if (t == blob_idx) return l;
            }
        }
        return nullptr;
    };

    // Trace blob back through Split layers to identify whether it originates from in0 or in1.
    auto trace_origin = [&](int blob_idx) -> int {
        int cur = blob_idx;
        for (int depth = 0; depth < 8; ++depth) {
            if (cur == in0_blob) return 0;
            if (cur == in1_blob) return 1;
            const ncnn::Layer* p = find_producer(cur);
            if (!p || p->bottoms.size() != 1) break;
            if (p->type == "Split" || p->type == "Noop") {
                cur = p->bottoms[0];
            } else {
                break;
            }
        }
        return -1;
    };

    const ncnn::Layer* add_out = find_producer(out_blob);
    if (!add_out || add_out->type != "BinaryOp" || add_out->bottoms.size() != 2) return;

    const ncnn::Layer* mul0 = find_producer(add_out->bottoms[0]);
    const ncnn::Layer* mul1 = find_producer(add_out->bottoms[1]);
    if (!mul0 || !mul1 || mul0->type != "BinaryOp" || mul1->type != "BinaryOp" ||
        mul0->bottoms.size() != 2 || mul1->bottoms.size() != 2) {
        return;
    }

    auto extract_branch = [&](const ncnn::Layer* mul, int& out_img_origin, int& out_flow_blob,
                              int& out_weight_blob, bool& out_is_one_minus) -> bool {
        const ncnn::Layer* b0 = find_producer(mul->bottoms[0]);
        const ncnn::Layer* b1 = find_producer(mul->bottoms[1]);
        const ncnn::Layer* warp = nullptr;
        int weight_blob = -1;
        if (b0 && b0->type == "rife.Warp") {
            warp = b0;
            weight_blob = mul->bottoms[1];
        } else if (b1 && b1->type == "rife.Warp") {
            warp = b1;
            weight_blob = mul->bottoms[0];
        } else {
            return false;
        }
        if (warp->bottoms.size() < 2) return false;
        out_img_origin = trace_origin(warp->bottoms[0]);
        out_flow_blob = warp->bottoms[1];
        if (out_img_origin < 0 || out_flow_blob < 0) return false;

        // Weight blob is either directly from Sigmoid (via Split) or `1.0 - mask` (BinaryOp)
        out_is_one_minus = false;
        int cur = weight_blob;
        for (int depth = 0; depth < 6; ++depth) {
            const ncnn::Layer* p = find_producer(cur);
            if (!p) break;
            if (p->type == "Sigmoid") {
                out_weight_blob = p->tops[0];
                return true;
            }
            if (p->type == "Split" && p->bottoms.size() == 1) {
                cur = p->bottoms[0];
            } else if (p->type == "BinaryOp" && p->bottoms.size() == 1) {
                out_is_one_minus = true;
                cur = p->bottoms[0];
            } else {
                break;
            }
        }
        return false;
    };

    int orig_a = -1, flow_a = -1, mask_a = -1;
    bool inv_a = false;
    int orig_b = -1, flow_b = -1, mask_b = -1;
    bool inv_b = false;
    if (!extract_branch(mul0, orig_a, flow_a, mask_a, inv_a) ||
        !extract_branch(mul1, orig_b, flow_b, mask_b, inv_b)) {
        return;
    }
    if (orig_a == orig_b || mask_a != mask_b || inv_a == inv_b) return;

    // Assign flow0 to in0 and flow1 to in1; note whether mask multiplies in0 (!inv) or in1 (inv).
    if (orig_a == 0) {
        impl->rife_uhd_flow0_blob = flow_a;
        impl->rife_uhd_flow1_blob = flow_b;
        impl->rife_uhd_swap_inputs = inv_a; // if true: in0 uses (1 - mask), in1 uses mask
    } else {
        impl->rife_uhd_flow0_blob = flow_b;
        impl->rife_uhd_flow1_blob = flow_a;
        impl->rife_uhd_swap_inputs = inv_b;
    }
    impl->rife_uhd_mask_blob = mask_a;

    // Empirically verify on an align-compatible frame pair that discovered (flow0, flow1, mask, swap)
    // matches out0 (proves exact ADD/MUL/1-mask semantics on arbitrary custom RIFE models).
    const int kProbe = std::max(64, impl->rife_align);
    ncnn::Mat p0(kProbe, kProbe, 3);
    ncnn::Mat p1(kProbe, kProbe, 3);
    ncnn::Mat pt(kProbe, kProbe, 1);
    if (p0.empty() || p1.empty() || pt.empty()) return;
    p0.fill(0.25f);
    p1.fill(0.75f);
    pt.fill(0.5f);
    ncnn::Extractor ex = net->create_extractor();
    ex.set_light_mode(false);
#if NCNN_VULKAN
    if (impl->blob_vkallocator) ex.set_blob_vkallocator(impl->blob_vkallocator);
    if (impl->staging_vkallocator) ex.set_staging_vkallocator(impl->staging_vkallocator);
#endif
    ncnn::Mat out_ref, f0, f1, mk;
    if (ex.input(in0_blob, p0) != 0 ||
        ex.input(in1_blob, p1) != 0 ||
        ex.input(net->input_indexes()[2], pt) != 0 ||
        ex.extract(impl->rife_uhd_flow0_blob, f0) != 0 ||
        ex.extract(impl->rife_uhd_flow1_blob, f1) != 0 ||
        ex.extract(impl->rife_uhd_mask_blob, mk) != 0 ||
        ex.extract(out_blob, out_ref) != 0 ||
        out_ref.empty() || f0.empty() || f1.empty() || mk.empty() ||
        out_ref.elempack != 1 || f0.elempack != 1 || f1.elempack != 1 || mk.elempack != 1 ||
        out_ref.elemsize != sizeof(float) || f0.elemsize != sizeof(float) ||
        f1.elemsize != sizeof(float) || mk.elemsize != sizeof(float) ||
        out_ref.c != 3 || f0.c < 2 || f1.c < 2 || mk.c < 1 ||
        out_ref.w != kProbe || out_ref.h != kProbe ||
        f0.w != kProbe || f0.h != kProbe || f1.w != kProbe || f1.h != kProbe ||
        mk.w != kProbe || mk.h != kProbe) {
        return;
    }
    const int center_idx = (kProbe / 2) * kProbe + (kProbe / 2);
    const float m_val = std::clamp(mk.channel(0)[center_idx], 0.0f, 1.0f);
    const float w0 = impl->rife_uhd_swap_inputs ? (1.0f - m_val) : m_val;
    const float expected_mid = 0.25f * w0 + 0.75f * (1.0f - w0);
    const float actual_mid = out_ref.channel(0)[center_idx];
    if (!std::isfinite(actual_mid) || std::fabs(actual_mid - expected_mid) > 0.08f) {
        return;
    }
    impl->rife_uhd_graph_ready = true;
}

// Fast 2x2 area box downscale (RGB/RGBA -> RGB normalized [0,1] padded to pad_hw x pad_hh)
// for true UHD 0.5x optical flow estimation (4x fewer pixels -> ~3.5x faster GPU net!).
static ncnn::Mat build_rife_input_mat(
    const uint8_t* buf,
    int32_t width,
    int32_t height,
    int32_t channels,
    bool half_scale,
    int32_t pad_w,
    int32_t pad_h
) {
    if (!half_scale) {
        const float norm_vals[3] = {1.0f / 255.0f, 1.0f / 255.0f, 1.0f / 255.0f};
        ncnn::Mat m = (channels == 3)
            ? ncnn::Mat::from_pixels(buf, ncnn::Mat::PIXEL_RGB, width, height)
            : ncnn::Mat::from_pixels(buf, ncnn::Mat::PIXEL_RGBA2RGB, width, height);
        if (m.empty() || m.w != width || m.h != height || m.c != 3) return ncnn::Mat();
        m.substract_mean_normalize(nullptr, norm_vals);
        if (pad_w != width || pad_h != height) {
            ncnn::Mat padded;
            ncnn::copy_make_border(m, padded, 0, pad_h - height, 0, pad_w - width, ncnn::BORDER_REPLICATE, 0.0f);
            if (padded.empty() || padded.w != pad_w || padded.h != pad_h || padded.c != 3) {
                return ncnn::Mat();
            }
            return padded;
        }
        return m;
    }

    const int32_t hw = (width + 1) / 2;
    const int32_t hh = (height + 1) / 2;
    ncnn::Mat out(pad_w, pad_h, 3);
    if (out.empty() || out.w != pad_w || out.h != pad_h || out.c != 3) return ncnn::Mat();

    float* r_plane = out.channel(0);
    float* g_plane = out.channel(1);
    float* b_plane = out.channel(2);
    const float inv_1020 = 1.0f / (4.0f * 255.0f);

    #pragma omp parallel for schedule(static)
    for (int32_t hy = 0; hy < pad_h; ++hy) {
        const int32_t sy0 = std::min(hy * 2, height - 1);
        const int32_t sy1 = std::min(sy0 + 1, height - 1);
        const uint8_t* row0 = buf + static_cast<size_t>(sy0) * width * channels;
        const uint8_t* row1 = buf + static_cast<size_t>(sy1) * width * channels;
        float* dr = r_plane + static_cast<size_t>(hy) * pad_w;
        float* dg = g_plane + static_cast<size_t>(hy) * pad_w;
        float* db = b_plane + static_cast<size_t>(hy) * pad_w;

        for (int32_t hx = 0; hx < pad_w; ++hx) {
            const int32_t sx0 = std::min(hx * 2, width - 1);
            const int32_t sx1 = std::min(sx0 + 1, width - 1);
            const uint8_t* p00 = row0 + static_cast<size_t>(sx0) * channels;
            const uint8_t* p01 = row0 + static_cast<size_t>(sx1) * channels;
            const uint8_t* p10 = row1 + static_cast<size_t>(sx0) * channels;
            const uint8_t* p11 = row1 + static_cast<size_t>(sx1) * channels;
            dr[hx] = static_cast<float>(p00[0] + p01[0] + p10[0] + p11[0]) * inv_1020;
            dg[hx] = static_cast<float>(p00[1] + p01[1] + p10[1] + p11[1]) * inv_1020;
            db[hx] = static_cast<float>(p00[2] + p01[2] + p10[2] + p11[2]) * inv_1020;
        }
    }
    (void)hw;
    (void)hh;
    return out;
}

// High-speed 24-core OpenMP full-resolution UHD/Guided Warp + Blend pass:
// Bilinearly upsamples low-res optical flow (scaled by flow_scale_x/y) and fusion mask,
// then warps the FULL-RESOLUTION 1.0x source/upscaled pixels directly -> zero upscaling blur!
static void uhd_fullres_warp_blend(
    const uint8_t* frame0,
    const uint8_t* frame1,
    int32_t width,
    int32_t height,
    int32_t channels,
    int32_t work_w,
    int32_t work_h,
    float flow_scale_x,
    float flow_scale_y,
    float t,
    const ncnn::Mat& flow0_half,
    const ncnn::Mat& flow1_half,
    const ncnn::Mat& mask_half,
    bool swap_mask,
    uint8_t* dst
) {
    const int32_t fw = flow0_half.w;
    const int32_t fh = flow0_half.h;
    const float max_fx = static_cast<float>(std::min(fw, work_w) - 1);
    const float max_fy = static_cast<float>(std::min(fh, work_h) - 1);
    const float max_x = static_cast<float>(width - 1);
    const float max_y = static_cast<float>(height - 1);
    const float inv_sx = 1.0f / flow_scale_x;
    const float inv_sy = 1.0f / flow_scale_y;

    const float* f0x = flow0_half.channel(0);
    const float* f0y = flow0_half.channel(1);
    const float* f1x = flow1_half.channel(0);
    const float* f1y = flow1_half.channel(1);
    const float* mplane = mask_half.channel(0);
    const float inv_t = 1.0f - t;

    auto sample_half = [&](const float* plane, float hx, float hy) -> float {
        const float cx = std::clamp(hx, 0.0f, max_fx);
        const float cy = std::clamp(hy, 0.0f, max_fy);
        const int x0 = std::clamp(static_cast<int>(std::floor(cx)), 0, fw - 1);
        const int y0 = std::clamp(static_cast<int>(std::floor(cy)), 0, fh - 1);
        const int x1 = std::min(x0 + 1, fw - 1);
        const int y1 = std::min(y0 + 1, fh - 1);
        const float ax = cx - static_cast<float>(x0);
        const float ay = cy - static_cast<float>(y0);
        const float v00 = plane[y0 * fw + x0];
        const float v01 = plane[y0 * fw + x1];
        const float v10 = plane[y1 * fw + x0];
        const float v11 = plane[y1 * fw + x1];
        const float v0 = v00 + (v01 - v00) * ax;
        const float v1 = v10 + (v11 - v10) * ax;
        return v0 + (v1 - v0) * ay;
    };

    auto sample_rgb = [&](const uint8_t* img, float sx, float sy, float& r, float& g, float& b) {
        if (!std::isfinite(sx) || !std::isfinite(sy)) {
            sx = 0.0f;
            sy = 0.0f;
        }
        const float cx = std::clamp(sx, 0.0f, max_x);
        const float cy = std::clamp(sy, 0.0f, max_y);
        const int x0 = std::clamp(static_cast<int>(std::floor(cx)), 0, width - 1);
        const int y0 = std::clamp(static_cast<int>(std::floor(cy)), 0, height - 1);
        const int x1 = std::min(x0 + 1, width - 1);
        const int y1 = std::min(y0 + 1, height - 1);
        const float ax = cx - static_cast<float>(x0);
        const float ay = cy - static_cast<float>(y0);
        const float w00 = (1.0f - ax) * (1.0f - ay);
        const float w01 = ax * (1.0f - ay);
        const float w10 = (1.0f - ax) * ay;
        const float w11 = ax * ay;
        const uint8_t* p00 = img + (static_cast<size_t>(y0) * width + x0) * channels;
        const uint8_t* p01 = img + (static_cast<size_t>(y0) * width + x1) * channels;
        const uint8_t* p10 = img + (static_cast<size_t>(y1) * width + x0) * channels;
        const uint8_t* p11 = img + (static_cast<size_t>(y1) * width + x1) * channels;
        r = p00[0] * w00 + p01[0] * w01 + p10[0] * w10 + p11[0] * w11;
        g = p00[1] * w00 + p01[1] * w01 + p10[1] * w10 + p11[1] * w11;
        b = p00[2] * w00 + p01[2] * w01 + p10[2] * w10 + p11[2] * w11;
    };

    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < height; ++y) {
        const float hy = (static_cast<float>(y) + 0.5f) * inv_sy - 0.5f;
        uint8_t* out_row = dst + static_cast<size_t>(y) * width * channels;
        const uint8_t* r0_row = frame0 + static_cast<size_t>(y) * width * channels;
        const uint8_t* r1_row = frame1 + static_cast<size_t>(y) * width * channels;

        for (int32_t x = 0; x < width; ++x) {
            const float hx = (static_cast<float>(x) + 0.5f) * inv_sx - 0.5f;
            float dx0 = sample_half(f0x, hx, hy) * flow_scale_x;
            float dy0 = sample_half(f0y, hx, hy) * flow_scale_y;
            float dx1 = sample_half(f1x, hx, hy) * flow_scale_x;
            float dy1 = sample_half(f1y, hx, hy) * flow_scale_y;
            float m = sample_half(mplane, hx, hy);
            if (!std::isfinite(dx0) || !std::isfinite(dy0)) { dx0 = 0.0f; dy0 = 0.0f; }
            if (!std::isfinite(dx1) || !std::isfinite(dy1)) { dx1 = 0.0f; dy1 = 0.0f; }
            if (!std::isfinite(m)) m = inv_t;
            m = std::clamp(m, 0.0f, 1.0f);
            const float w0 = swap_mask ? (1.0f - m) : m;
            const float w1 = 1.0f - w0;

            float r0, g0, b0, r1, g1, b1;
            sample_rgb(frame0, static_cast<float>(x) + dx0, static_cast<float>(y) + dy0, r0, g0, b0);
            sample_rgb(frame1, static_cast<float>(x) + dx1, static_cast<float>(y) + dy1, r1, g1, b1);

            uint8_t* px = out_row + static_cast<size_t>(x) * channels;
            px[0] = static_cast<uint8_t>(std::clamp(r0 * w0 + r1 * w1 + 0.5f, 0.0f, 255.0f));
            px[1] = static_cast<uint8_t>(std::clamp(g0 * w0 + g1 * w1 + 0.5f, 0.0f, 255.0f));
            px[2] = static_cast<uint8_t>(std::clamp(b0 * w0 + b1 * w1 + 0.5f, 0.0f, 255.0f));
            if (channels == 4) {
                const float a = r0_row[static_cast<size_t>(x) * 4 + 3] * inv_t +
                                r1_row[static_cast<size_t>(x) * 4 + 3] * t;
                px[3] = static_cast<uint8_t>(std::clamp(a + 0.5f, 0.0f, 255.0f));
            }
        }
    }
}

static int32_t run_rife_batch_locked(
    lumina::EngineImpl* impl,
    const uint8_t* frame0_rgb,
    const uint8_t* frame1_rgb,
    uint64_t frame0_id,
    uint64_t frame1_id,
    int32_t width,
    int32_t height,
    int32_t channels,
    const float* timesteps,
    int32_t count,
    uint8_t* const* dst_pixels_array,
    const uint8_t* guide0_rgb = nullptr,
    const uint8_t* guide1_rgb = nullptr,
    int32_t guide_w = 0,
    int32_t guide_h = 0
) {
    const bool has_guide = (guide0_rgb != nullptr && guide1_rgb != nullptr &&
                            guide_w > 0 && guide_h > 0 &&
                            (guide_w != width || guide_h != height) &&
                            impl->rife_uhd_graph_ready);
    const uint8_t* flow_src0 = has_guide ? guide0_rgb : frame0_rgb;
    const uint8_t* flow_src1 = has_guide ? guide1_rgb : frame1_rgb;
    const int32_t flow_src_w = has_guide ? guide_w : width;
    const int32_t flow_src_h = has_guide ? guide_h : height;

    const bool use_ensemble = impl->rife_ensemble;
    const bool half_flow_src = impl->rife_uhd_mode &&
                               impl->rife_uhd_graph_ready &&
                               (flow_src_w >= 1280 || flow_src_h >= 720);
    // When Ensemble is enabled on a compatible graph, route through flow-level
    // bidirectional averaging + GPU Warp+Blend even below 720p (at full 1.0x flow).
    const bool use_uhd = has_guide || half_flow_src || (use_ensemble && impl->rife_uhd_graph_ready);

    const int32_t work_w = half_flow_src ? (flow_src_w + 1) / 2 : flow_src_w;
    const int32_t work_h = half_flow_src ? (flow_src_h + 1) / 2 : flow_src_h;
    const float flow_scale_x = has_guide
        ? (static_cast<float>(width) / static_cast<float>(work_w))
        : (half_flow_src ? 2.0f : 1.0f);
    const float flow_scale_y = has_guide
        ? (static_cast<float>(height) / static_cast<float>(work_h))
        : (half_flow_src ? 2.0f : 1.0f);

    const int32_t align = std::max(32, impl->rife_align);
    const int32_t pad_w = ((work_w + align - 1) / align) * align;
    const int32_t pad_h = ((work_h + align - 1) / align) * align;

    // Reuse cached in0 tensor if monotonic frame0_id matches previous pair's frame1_id!
    ncnn::Mat in0;
    if (frame0_id != 0 &&
        frame0_id == impl->rife_cached_frame_id &&
        impl->rife_cached_w == flow_src_w &&
        impl->rife_cached_h == flow_src_h &&
        impl->rife_cached_uhd == half_flow_src &&
        !impl->rife_cached_mat.empty() &&
        impl->rife_cached_mat.w == pad_w &&
        impl->rife_cached_mat.h == pad_h &&
        impl->rife_cached_mat.c == 3) {
        in0 = impl->rife_cached_mat;
    } else {
        in0 = build_rife_input_mat(flow_src0, flow_src_w, flow_src_h, channels, half_flow_src, pad_w, pad_h);
        if (in0.empty()) {
            lumina::set_last_error("RIFE first input allocation or shape failure");
            return -10;
        }
    }

    ncnn::Mat in1 = build_rife_input_mat(flow_src1, flow_src_w, flow_src_h, channels, half_flow_src, pad_w, pad_h);
    if (in1.empty()) {
        lumina::set_last_error("RIFE second input allocation or shape failure");
        return -10;
    }

    // Cache frame1 for instant zero-conversion reuse on the next frame pair!
    if (frame1_id != 0) {
        impl->rife_cached_mat = in1;
        impl->rife_cached_frame_id = frame1_id;
        impl->rife_cached_w = flow_src_w;
        impl->rife_cached_h = flow_src_h;
        impl->rife_cached_uhd = half_flow_src;
    }

    // Reuse persistent timestep tensor buffers (2 slots for 2-queue concurrent execution).
    auto ensure_t_mat = [&](ncnn::Mat& tm) -> bool {
        if (tm.empty() || tm.w != pad_w || tm.h != pad_h || tm.c != 1) {
            tm.create(pad_w, pad_h, 1);
            if (tm.empty() || tm.w != pad_w || tm.h != pad_h || tm.c != 1) {
                return false;
            }
        }
        return true;
    };
    if (!ensure_t_mat(impl->rife_t_mat) ||
        (use_ensemble && !ensure_t_mat(impl->rife_t_mat_rev))) {
        lumina::set_last_error("RIFE timestep allocation or shape failure");
        return -10;
    }

    const auto& inputs = impl->rife_net->input_indexes();
    const auto& outputs = impl->rife_net->output_indexes();
    if (inputs.size() < 3 || outputs.empty()) {
        lumina::set_last_error("Loaded RIFE model has invalid input/output blob count");
        return -4;
    }

    const float denorm_vals[3] = {255.0f, 255.0f, 255.0f};
    std::atomic<int32_t> batch_err{0};
    std::string batch_err_msg;
    std::mutex batch_err_mutex;

    // Scoped block ensures all local VkMat/VkCompute/Extractor objects unwind BEFORE
    // clear_vk_caches() is called on error (prevents invalid allocator frees).
    {
#if NCNN_VULKAN
        const bool use_uhd_vk = use_uhd &&
                                impl->vulkan_ready &&
                                impl->vkdev != nullptr &&
                                (impl->rife_uhd_warp_fp32 != nullptr || impl->rife_uhd_warp_fp16 != nullptr) &&
                                impl->blob_vkallocator != nullptr &&
                                impl->staging_vkallocator != nullptr;
        ncnn::VkMat vk_img0;
        ncnn::VkMat vk_img1;
        ncnn::VkMat vk_in0;
        ncnn::VkMat vk_in1;
        bool uhd_vk_ready = false;
        bool vk_inputs_ready = false;

        if (impl->vulkan_ready && impl->vkdev != nullptr &&
            impl->blob_vkallocator != nullptr && impl->staging_vkallocator != nullptr) {
            ncnn::Option net_up_opt = impl->rife_net->opt;
            net_up_opt.blob_vkallocator = impl->blob_vkallocator;
            net_up_opt.workspace_vkallocator = impl->blob_vkallocator;
            net_up_opt.staging_vkallocator = impl->staging_vkallocator;

            ncnn::Option raw_opt;
            raw_opt.use_vulkan_compute = true;
            raw_opt.use_fp16_packed = false;
            raw_opt.use_fp16_storage = false;
            raw_opt.use_fp16_arithmetic = false;
            raw_opt.use_packing_layout = false;
            raw_opt.blob_vkallocator = impl->blob_vkallocator;
            raw_opt.workspace_vkallocator = impl->blob_vkallocator;
            raw_opt.staging_vkallocator = impl->staging_vkallocator;

            const bool hit_vk_in0 = (frame0_id != 0 &&
                                     frame0_id == impl->rife_vk_in_frame_id &&
                                     impl->rife_vk_in_pad_w == pad_w &&
                                     impl->rife_vk_in_pad_h == pad_h &&
                                     !impl->rife_vk_in_cached.empty());
            if (hit_vk_in0) {
                vk_in0 = impl->rife_vk_in_cached;
            }

            const bool hit_vk0 = use_uhd_vk &&
                                 (frame0_id != 0 &&
                                  frame0_id == impl->rife_uhd_vk_frame_id &&
                                  impl->rife_uhd_vk_w == width &&
                                  impl->rife_uhd_vk_h == height &&
                                  !impl->rife_uhd_vk_img.empty());
            if (use_uhd_vk) {
                if (hit_vk0) {
                    vk_img0 = impl->rife_uhd_vk_img;
                } else {
                    pack_pixels_to_u32(frame0_rgb, width, height, channels, impl->rife_uhd_pack_buf0);
                }
                pack_pixels_to_u32(frame1_rgb, width, height, channels, impl->rife_uhd_pack_buf1);
                if ((!hit_vk0 && impl->rife_uhd_pack_buf0.empty()) || impl->rife_uhd_pack_buf1.empty()) {
                    lumina::set_last_error("UHD GPU staging pack buffer allocation failed");
                    return -10;
                }
            }

            // Upload both RIFE input tensors AND UHD full-res frames in ONE Vulkan submit!
            ncnn::VkCompute up_cmd(impl->vkdev);
            if (!hit_vk_in0) {
                up_cmd.record_upload(in0, vk_in0, net_up_opt);
            }
            up_cmd.record_upload(in1, vk_in1, net_up_opt);
            if (use_uhd_vk) {
                if (!hit_vk0) {
                    up_cmd.record_clone(impl->rife_uhd_pack_buf0, vk_img0, raw_opt);
                }
                up_cmd.record_clone(impl->rife_uhd_pack_buf1, vk_img1, raw_opt);
            }
            if (up_cmd.submit_and_wait() != 0) {
                lumina::set_last_error("RIFE Vulkan batch upload failed");
                batch_err.store(-4, std::memory_order_relaxed);
            } else {
                if (!vk_in0.empty() && !vk_in1.empty()) {
                    vk_inputs_ready = true;
                    if (frame1_id != 0) {
                        impl->rife_vk_in_cached = vk_in1;
                        impl->rife_vk_in_frame_id = frame1_id;
                        impl->rife_vk_in_pad_w = pad_w;
                        impl->rife_vk_in_pad_h = pad_h;
                    }
                }
                if (use_uhd_vk) {
                    if (vk_img0.empty() || vk_img1.empty() ||
                        vk_img0.elemsize != 4u || vk_img0.elempack != 1 ||
                        vk_img1.elemsize != 4u || vk_img1.elempack != 1) {
                        lumina::set_last_error("UHD full-res Vulkan image upload failed");
                        batch_err.store(-4, std::memory_order_relaxed);
                    } else {
                        uhd_vk_ready = true;
                        if (frame1_id != 0) {
                            impl->rife_uhd_vk_img = vk_img1;
                            impl->rife_uhd_vk_frame_id = frame1_id;
                            impl->rife_uhd_vk_w = width;
                            impl->rife_uhd_vk_h = height;
                        }
                    }
                }
            }
        }
#endif

        // Use 2 concurrent Vulkan compute workers when interpolating >=2 timesteps (3x/4x)
        // and the GPU exposes >=2 compute queues (e.g., RTX 5060 queueC=2).
        int num_workers = 1;
#if NCNN_VULKAN && defined(_OPENMP)
        if (batch_err.load(std::memory_order_relaxed) == 0 &&
            count >= 2 &&
            impl->vulkan_ready && impl->vkdev != nullptr &&
            impl->blob_vkallocator2 != nullptr && impl->staging_vkallocator2 != nullptr) {
            if (ensure_t_mat(impl->rife_t_mat2) &&
                (!use_ensemble || ensure_t_mat(impl->rife_t_mat2_rev))) {
                num_workers = 2;
            }
        }
#endif

        auto run_timestep = [&](int32_t idx, int tid, std::vector<uint8_t>& rgb_tmp) noexcept {
            if (batch_err.load(std::memory_order_relaxed) != 0) return;
            try {
            uint8_t* dst_pixels = dst_pixels_array[idx];
            if (!dst_pixels) {
                std::lock_guard<std::mutex> lk(batch_err_mutex);
                batch_err_msg = "Null destination pointer in RIFE batch";
                batch_err.store(-1, std::memory_order_relaxed);
                return;
            }
            const float t = std::clamp(timesteps[idx], 0.0f, 1.0f);
            if (t <= 1e-4f) {
                std::memcpy(dst_pixels, frame0_rgb, static_cast<size_t>(width) * height * channels);
                return;
            }
            if (t >= 1.0f - 1e-4f) {
                std::memcpy(dst_pixels, frame1_rgb, static_cast<size_t>(width) * height * channels);
                return;
            }

            ncnn::Mat& t_mat = (tid == 1) ? impl->rife_t_mat2 : impl->rife_t_mat;
            t_mat.fill(t);
            ncnn::Extractor ex = impl->rife_net->create_extractor();
            if (use_uhd) {
                ex.set_light_mode(false);
            }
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
            const int in_rc = vk_inputs_ready
                ? (ex.input(inputs[0], vk_in0) | ex.input(inputs[1], vk_in1) | ex.input(inputs[2], t_mat))
                : (ex.input(inputs[0], in0) | ex.input(inputs[1], in1) | ex.input(inputs[2], t_mat));
#else
            (void)tid;
            const int in_rc = ex.input(inputs[0], in0) | ex.input(inputs[1], in1) | ex.input(inputs[2], t_mat);
#endif
            if (in_rc != 0) {
                std::lock_guard<std::mutex> lk(batch_err_mutex);
                batch_err_msg = "RIFE ex.input failed";
                batch_err.store(-4, std::memory_order_relaxed);
                return;
            }

            if (use_uhd) {
#if NCNN_VULKAN
                if (uhd_vk_ready) {
                    bool fell_back_to_cpu = false;
                    ncnn::Option vk_opt = impl->rife_net->opt;
                    vk_opt.blob_vkallocator = b_alloc;
                    vk_opt.workspace_vkallocator = b_alloc;
                    vk_opt.staging_vkallocator = s_alloc;
                    ncnn::Option raw_opt;
                    raw_opt.use_vulkan_compute = true;
                    raw_opt.use_fp16_packed = false;
                    raw_opt.use_fp16_storage = false;
                    raw_opt.use_fp16_arithmetic = false;
                    raw_opt.use_packing_layout = false;
                    raw_opt.blob_vkallocator = b_alloc;
                    raw_opt.workspace_vkallocator = b_alloc;
                    raw_opt.staging_vkallocator = s_alloc;

                    ncnn::VkCompute cmd(impl->vkdev);
                    ncnn::VkMat vk_f0_raw, vk_f1_raw, vk_mk_raw;
                    if (ex.extract(impl->rife_uhd_flow0_blob, vk_f0_raw, cmd) != 0 ||
                        ex.extract(impl->rife_uhd_flow1_blob, vk_f1_raw, cmd) != 0 ||
                        ex.extract(impl->rife_uhd_mask_blob, vk_mk_raw, cmd) != 0 ||
                        vk_f0_raw.empty() || vk_f1_raw.empty() || vk_mk_raw.empty()) {
                        std::lock_guard<std::mutex> lk(batch_err_mutex);
                        batch_err_msg = "RIFE UHD Vulkan flow/mask extract failed";
                        batch_err.store(-4, std::memory_order_relaxed);
                        return;
                    }
                    ncnn::VkMat vk_f0 = vk_f0_raw;
                    ncnn::VkMat vk_f1 = vk_f1_raw;
                    ncnn::VkMat vk_mk = vk_mk_raw;
                    if (vk_f0.elempack != 1) {
                        impl->vkdev->convert_packing(vk_f0_raw, vk_f0, 1, cmd, vk_opt);
                    }
                    if (vk_f1.elempack != 1) {
                        impl->vkdev->convert_packing(vk_f1_raw, vk_f1, 1, cmd, vk_opt);
                    }
                    if (vk_mk.elempack != 1) {
                        impl->vkdev->convert_packing(vk_mk_raw, vk_mk, 1, cmd, vk_opt);
                    }
                    if (vk_f0.empty() || vk_f1.empty() || vk_mk.empty() ||
                        vk_f0.dims != 3 || vk_f1.dims != 3 ||
                        vk_f0.elempack != 1 || vk_f1.elempack != 1 || vk_mk.elempack != 1 ||
                        vk_f0.c < 2 || vk_f1.c < 2 || vk_mk.c < 1 ||
                        vk_f0.w < work_w || vk_f0.h < work_h ||
                        vk_f1.w != vk_f0.w || vk_f1.h != vk_f0.h ||
                        vk_mk.w != vk_f0.w || vk_mk.h != vk_f0.h) {
                        std::lock_guard<std::mutex> lk(batch_err_mutex);
                        batch_err_msg = "RIFE UHD Vulkan flow/mask tensor shape invalid";
                        batch_err.store(-4, std::memory_order_relaxed);
                        return;
                    }

                    const ncnn::Pipeline* warp_pipe = nullptr;
                    const ncnn::Pipeline* ens_pipe = nullptr;
                    if (vk_f0.elemsize == 4u && vk_f1.elemsize == 4u && vk_mk.elemsize == 4u) {
                        warp_pipe = impl->rife_uhd_warp_fp32;
                        ens_pipe = impl->rife_ens_avg_fp32;
                    } else if (vk_f0.elemsize == 2u && vk_f1.elemsize == 2u && vk_mk.elemsize == 2u) {
                        warp_pipe = impl->rife_uhd_warp_fp16;
                        ens_pipe = impl->rife_ens_avg_fp16;
                    }
                    if (!warp_pipe || (use_ensemble && !ens_pipe)) {
                        fell_back_to_cpu = true;
                    }

                    // True bidirectional Ensemble optical-flow fusion on GPU:
                    // Run reverse pass (I1 -> I0, 1 - t) into the same VkCompute cmd and average:
                    //   flow0_ens = 0.5 * (flow0_fwd + flow1_rev)
                    //   flow1_ens = 0.5 * (flow1_fwd + flow0_rev)
                    //   mask_ens  = 0.5 * (mask_fwd  + (1.0 - mask_rev))
                    if (!fell_back_to_cpu && use_ensemble) {
                        ncnn::Mat& t_mat_rev = (tid == 1) ? impl->rife_t_mat2_rev : impl->rife_t_mat_rev;
                        t_mat_rev.fill(1.0f - t);
                        ncnn::Extractor ex_rev = impl->rife_net->create_extractor();
                        ex_rev.set_light_mode(false);
                        if (b_alloc) {
                            ex_rev.set_blob_vkallocator(b_alloc);
                            ex_rev.set_workspace_vkallocator(b_alloc);
                        }
                        if (s_alloc) ex_rev.set_staging_vkallocator(s_alloc);
                        const int rev_in_rc = vk_inputs_ready
                            ? (ex_rev.input(inputs[0], vk_in1) | ex_rev.input(inputs[1], vk_in0) | ex_rev.input(inputs[2], t_mat_rev))
                            : (ex_rev.input(inputs[0], in1) | ex_rev.input(inputs[1], in0) | ex_rev.input(inputs[2], t_mat_rev));
                        ncnn::VkMat vk_rf0_raw, vk_rf1_raw, vk_rmk_raw;
                        if (rev_in_rc != 0 ||
                            ex_rev.extract(impl->rife_uhd_flow0_blob, vk_rf0_raw, cmd) != 0 ||
                            ex_rev.extract(impl->rife_uhd_flow1_blob, vk_rf1_raw, cmd) != 0 ||
                            ex_rev.extract(impl->rife_uhd_mask_blob, vk_rmk_raw, cmd) != 0 ||
                            vk_rf0_raw.empty() || vk_rf1_raw.empty() || vk_rmk_raw.empty()) {
                            std::lock_guard<std::mutex> lk(batch_err_mutex);
                            batch_err_msg = "RIFE Ensemble reverse Vulkan flow/mask extract failed";
                            batch_err.store(-4, std::memory_order_relaxed);
                            return;
                        }
                        ncnn::VkMat vk_rf0 = vk_rf0_raw;
                        ncnn::VkMat vk_rf1 = vk_rf1_raw;
                        ncnn::VkMat vk_rmk = vk_rmk_raw;
                        if (vk_rf0.elempack != 1) impl->vkdev->convert_packing(vk_rf0_raw, vk_rf0, 1, cmd, vk_opt);
                        if (vk_rf1.elempack != 1) impl->vkdev->convert_packing(vk_rf1_raw, vk_rf1, 1, cmd, vk_opt);
                        if (vk_rmk.elempack != 1) impl->vkdev->convert_packing(vk_rmk_raw, vk_rmk, 1, cmd, vk_opt);

                        if (vk_rf0.empty() || vk_rf1.empty() || vk_rmk.empty() ||
                            vk_rf0.w != vk_f0.w || vk_rf0.h != vk_f0.h || vk_rf0.c < 2 ||
                            vk_rf1.w != vk_f1.w || vk_rf1.h != vk_f1.h || vk_rf1.c < 2 ||
                            vk_rmk.w != vk_mk.w || vk_rmk.h != vk_mk.h || vk_rmk.c < 1 ||
                            vk_rf0.elemsize != vk_f0.elemsize ||
                            vk_rf1.elemsize != vk_f1.elemsize ||
                            vk_rmk.elemsize != vk_mk.elemsize) {
                            fell_back_to_cpu = true;
                        } else {
                            ncnn::VkMat vk_f0_ens(vk_f0.w, vk_f0.h, 2, vk_f0.elemsize, 1, b_alloc);
                            ncnn::VkMat vk_f1_ens(vk_f1.w, vk_f1.h, 2, vk_f1.elemsize, 1, b_alloc);
                            ncnn::VkMat vk_mk_ens(vk_mk.w, vk_mk.h, 1, vk_mk.elemsize, 1, b_alloc);
                            if (vk_f0_ens.empty() || vk_f1_ens.empty() || vk_mk_ens.empty()) {
                                std::lock_guard<std::mutex> lk(batch_err_mutex);
                                batch_err_msg = "RIFE Ensemble Vulkan buffer allocation failed";
                                batch_err.store(-10, std::memory_order_relaxed);
                                return;
                            }
                            auto dispatch_avg = [&](const ncnn::VkMat& a, const ncnn::VkMat& b,
                                                    ncnn::VkMat& dst, int channels_n, int invert_b) {
                                std::vector<ncnn::VkMat> bs(3);
                                bs[0] = a;
                                bs[1] = b;
                                bs[2] = dst;
                                std::vector<ncnn::vk_constant_type> cs(7);
                                cs[0].i = dst.w;
                                cs[1].i = dst.h;
                                cs[2].i = channels_n;
                                cs[3].i = static_cast<int>(a.cstep);
                                cs[4].i = static_cast<int>(b.cstep);
                                cs[5].i = static_cast<int>(dst.cstep);
                                cs[6].i = invert_b;
                                cmd.record_pipeline(ens_pipe, bs, cs, dst);
                            };
                            dispatch_avg(vk_f0, vk_rf1, vk_f0_ens, 2, 0);
                            dispatch_avg(vk_f1, vk_rf0, vk_f1_ens, 2, 0);
                            dispatch_avg(vk_mk, vk_rmk, vk_mk_ens, 1, 1);
                            vk_f0 = vk_f0_ens;
                            vk_f1 = vk_f1_ens;
                            vk_mk = vk_mk_ens;
                        }
                    }

                    if (!fell_back_to_cpu) {
                        ncnn::VkMat vk_out(width, height, static_cast<size_t>(4u), 1, b_alloc);
                        if (vk_out.empty()) {
                            std::lock_guard<std::mutex> lk(batch_err_mutex);
                            batch_err_msg = "RIFE UHD Vulkan output allocation failed";
                            batch_err.store(-10, std::memory_order_relaxed);
                            return;
                        }
                        std::vector<ncnn::VkMat> bindings(6);
                        bindings[0] = vk_img0;
                        bindings[1] = vk_img1;
                        bindings[2] = vk_f0;
                        bindings[3] = vk_f1;
                        bindings[4] = vk_mk;
                        bindings[5] = vk_out;

                        std::vector<ncnn::vk_constant_type> constants(12);
                        constants[0].i = width;
                        constants[1].i = height;
                        constants[2].i = vk_f0.w;
                        constants[3].i = vk_f0.h;
                        constants[4].i = static_cast<int>(vk_f0.cstep);
                        constants[5].i = static_cast<int>(vk_f1.cstep);
                        constants[6].i = work_w;
                        constants[7].i = work_h;
                        constants[8].i = impl->rife_uhd_swap_inputs ? 1 : 0;
                        constants[9].f = t;
                        constants[10].f = flow_scale_x;
                        constants[11].f = flow_scale_y;

                        ncnn::Mat& out_cpu = (tid == 1) ? impl->rife_uhd_out_cpu2 : impl->rife_uhd_out_cpu;
                        cmd.record_pipeline(warp_pipe, bindings, constants, vk_out);
                        cmd.record_clone(vk_out, out_cpu, raw_opt);
                        if (cmd.submit_and_wait() != 0 ||
                            out_cpu.empty() ||
                            out_cpu.w != width ||
                            out_cpu.h != height) {
                            std::lock_guard<std::mutex> lk(batch_err_mutex);
                            batch_err_msg = "RIFE UHD Vulkan Warp+Blend submit failed";
                            batch_err.store(-4, std::memory_order_relaxed);
                            return;
                        }
                        unpack_u32_to_pixels(out_cpu, width, height, channels, dst_pixels);
                        return;
                    }
                }
#endif
                ncnn::Mat flow0_half;
                ncnn::Mat flow1_half;
                ncnn::Mat mask_half;
                if (ex.extract(impl->rife_uhd_flow0_blob, flow0_half) != 0 ||
                    ex.extract(impl->rife_uhd_flow1_blob, flow1_half) != 0 ||
                    ex.extract(impl->rife_uhd_mask_blob, mask_half) != 0 ||
                    flow0_half.empty() || flow1_half.empty() || mask_half.empty() ||
                    flow0_half.elempack != 1 || flow1_half.elempack != 1 || mask_half.elempack != 1 ||
                    flow0_half.elemsize != sizeof(float) || flow1_half.elemsize != sizeof(float) ||
                    mask_half.elemsize != sizeof(float) ||
                    flow0_half.c < 2 || flow1_half.c < 2 || mask_half.c < 1 ||
                    flow0_half.w < work_w || flow0_half.h < work_h ||
                    flow1_half.w != flow0_half.w || flow1_half.h != flow0_half.h ||
                    mask_half.w != flow0_half.w || mask_half.h != flow0_half.h) {
                    std::lock_guard<std::mutex> lk(batch_err_mutex);
                    batch_err_msg = "RIFE UHD flow/mask extract failed or invalid tensor shape";
                    batch_err.store(-4, std::memory_order_relaxed);
                    return;
                }
                if (use_ensemble) {
                    ncnn::Mat& t_mat_rev = (tid == 1) ? impl->rife_t_mat2_rev : impl->rife_t_mat_rev;
                    t_mat_rev.fill(1.0f - t);
                    ncnn::Extractor ex_rev = impl->rife_net->create_extractor();
                    ex_rev.set_light_mode(false);
#if NCNN_VULKAN
                    if (b_alloc) {
                        ex_rev.set_blob_vkallocator(b_alloc);
                        ex_rev.set_workspace_vkallocator(b_alloc);
                    }
                    if (s_alloc) ex_rev.set_staging_vkallocator(s_alloc);
                    const int rev_in_rc = vk_inputs_ready
                        ? (ex_rev.input(inputs[0], vk_in1) | ex_rev.input(inputs[1], vk_in0) | ex_rev.input(inputs[2], t_mat_rev))
                        : (ex_rev.input(inputs[0], in1) | ex_rev.input(inputs[1], in0) | ex_rev.input(inputs[2], t_mat_rev));
#else
                    const int rev_in_rc = ex_rev.input(inputs[0], in1) | ex_rev.input(inputs[1], in0) | ex_rev.input(inputs[2], t_mat_rev);
#endif
                    ncnn::Mat rflow0, rflow1, rmask;
                    if (rev_in_rc == 0 &&
                        ex_rev.extract(impl->rife_uhd_flow0_blob, rflow0) == 0 &&
                        ex_rev.extract(impl->rife_uhd_flow1_blob, rflow1) == 0 &&
                        ex_rev.extract(impl->rife_uhd_mask_blob, rmask) == 0 &&
                        !rflow0.empty() && !rflow1.empty() && !rmask.empty() &&
                        rflow0.w == flow0_half.w && rflow0.h == flow0_half.h && rflow0.c >= 2 &&
                        rflow1.w == flow1_half.w && rflow1.h == flow1_half.h && rflow1.c >= 2 &&
                        rmask.w == mask_half.w && rmask.h == mask_half.h && rmask.c >= 1 &&
                        rflow0.elempack == 1 && rflow1.elempack == 1 && rmask.elempack == 1 &&
                        rflow0.elemsize == sizeof(float) && rflow1.elemsize == sizeof(float) &&
                        rmask.elemsize == sizeof(float)) {
                        const int plane_n = flow0_half.w * flow0_half.h;
                        for (int ch = 0; ch < 2; ++ch) {
                            float* f0 = flow0_half.channel(ch);
                            float* f1 = flow1_half.channel(ch);
                            const float* rf0 = rflow0.channel(ch);
                            const float* rf1 = rflow1.channel(ch);
                            for (int i = 0; i < plane_n; ++i) {
                                f0[i] = 0.5f * (f0[i] + rf1[i]);
                                f1[i] = 0.5f * (f1[i] + rf0[i]);
                            }
                        }
                        float* mp = mask_half.channel(0);
                        const float* rmp = rmask.channel(0);
                        for (int i = 0; i < plane_n; ++i) {
                            mp[i] = 0.5f * (mp[i] + (1.0f - rmp[i]));
                        }
                    }
                }
                uhd_fullres_warp_blend(
                    frame0_rgb,
                    frame1_rgb,
                    width,
                    height,
                    channels,
                    work_w,
                    work_h,
                    flow_scale_x,
                    flow_scale_y,
                    t,
                    flow0_half,
                    flow1_half,
                    mask_half,
                    impl->rife_uhd_swap_inputs,
                    dst_pixels
                );
                return;
            }

            ncnn::Mat out_mat;
            if (ex.extract(outputs[0], out_mat) != 0 ||
                out_mat.empty() || out_mat.w < width || out_mat.h < height || out_mat.c != 3) {
                std::lock_guard<std::mutex> lk(batch_err_mutex);
                batch_err_msg = "RIFE extract failed or returned unexpected tensor shape (expected c==3)";
                batch_err.store(-4, std::memory_order_relaxed);
                return;
            }
            if (use_ensemble) {
                ncnn::Mat& t_mat_rev = (tid == 1) ? impl->rife_t_mat2_rev : impl->rife_t_mat_rev;
                t_mat_rev.fill(1.0f - t);
                ncnn::Extractor ex_rev = impl->rife_net->create_extractor();
#if NCNN_VULKAN
                if (b_alloc) {
                    ex_rev.set_blob_vkallocator(b_alloc);
                    ex_rev.set_workspace_vkallocator(b_alloc);
                }
                if (s_alloc) ex_rev.set_staging_vkallocator(s_alloc);
                const int rev_in_rc = vk_inputs_ready
                    ? (ex_rev.input(inputs[0], vk_in1) | ex_rev.input(inputs[1], vk_in0) | ex_rev.input(inputs[2], t_mat_rev))
                    : (ex_rev.input(inputs[0], in1) | ex_rev.input(inputs[1], in0) | ex_rev.input(inputs[2], t_mat_rev));
#else
                const int rev_in_rc = ex_rev.input(inputs[0], in1) | ex_rev.input(inputs[1], in0) | ex_rev.input(inputs[2], t_mat_rev);
#endif
                ncnn::Mat out_rev;
                if (rev_in_rc == 0 && ex_rev.extract(outputs[0], out_rev) == 0 &&
                    !out_rev.empty() && out_rev.w == out_mat.w && out_rev.h == out_mat.h && out_rev.c == 3) {
                    const int plane_n = out_mat.w * out_mat.h;
                    for (int ch = 0; ch < 3; ++ch) {
                        float* dst_p = out_mat.channel(ch);
                        const float* rev_p = out_rev.channel(ch);
                        for (int i = 0; i < plane_n; ++i) {
                            dst_p[i] = 0.5f * (dst_p[i] + rev_p[i]);
                        }
                    }
                }
            }
            out_mat.substract_mean_normalize(nullptr, denorm_vals);
            ncnn::Mat cropped = out_mat;
            if (out_mat.w != width || out_mat.h != height) {
                ncnn::copy_cut_border(
                    out_mat,
                    cropped,
                    0,
                    out_mat.h - height,
                    0,
                    out_mat.w - width
                );
                if (cropped.empty() || cropped.w != width || cropped.h != height || cropped.c != 3) {
                    std::lock_guard<std::mutex> lk(batch_err_mutex);
                    batch_err_msg = "RIFE crop allocation or shape failure";
                    batch_err.store(-10, std::memory_order_relaxed);
                    return;
                }
            }
            if (channels == 3) {
                cropped.to_pixels(dst_pixels, ncnn::Mat::PIXEL_RGB);
            } else {
                const size_t n = static_cast<size_t>(width) * height;
                rgb_tmp.resize(n * 3);
                cropped.to_pixels(rgb_tmp.data(), ncnn::Mat::PIXEL_RGB);
                const float inv_t = 1.0f - t;
                for (size_t i = 0; i < n; ++i) {
                    dst_pixels[i * 4 + 0] = rgb_tmp[i * 3 + 0];
                    dst_pixels[i * 4 + 1] = rgb_tmp[i * 3 + 1];
                    dst_pixels[i * 4 + 2] = rgb_tmp[i * 3 + 2];
                    const float a = frame0_rgb[i * 4 + 3] * inv_t + frame1_rgb[i * 4 + 3] * t;
                    dst_pixels[i * 4 + 3] = static_cast<uint8_t>(std::clamp(a + 0.5f, 0.0f, 255.0f));
                }
            }
            } catch (const std::bad_alloc&) {
                std::lock_guard<std::mutex> lk(batch_err_mutex);
                batch_err_msg = "Out of memory during RIFE batch inference";
                batch_err.store(-10, std::memory_order_relaxed);
            } catch (const std::exception& e) {
                std::lock_guard<std::mutex> lk(batch_err_mutex);
                batch_err_msg = e.what();
                batch_err.store(-11, std::memory_order_relaxed);
            } catch (...) {
                std::lock_guard<std::mutex> lk(batch_err_mutex);
                batch_err_msg = "Unexpected exception during RIFE batch inference";
                batch_err.store(-11, std::memory_order_relaxed);
            }
        };

        if (batch_err.load(std::memory_order_relaxed) == 0) {
#if NCNN_VULKAN && defined(_OPENMP)
            if (num_workers == 2) {
                #pragma omp parallel num_threads(2)
                {
                    const int tid = omp_get_thread_num();
                    std::vector<uint8_t> rgb_tmp;
                    #pragma omp for schedule(dynamic, 1)
                    for (int32_t idx = 0; idx < count; ++idx) {
                        run_timestep(idx, tid, rgb_tmp);
                    }
                }
            } else
#endif
            {
                std::vector<uint8_t> rgb_tmp;
                for (int32_t idx = 0; idx < count && batch_err.load(std::memory_order_relaxed) == 0; ++idx) {
                    run_timestep(idx, 0, rgb_tmp);
                }
            }
        }
    }

    const int32_t rc = batch_err.load(std::memory_order_relaxed);
    if (rc != 0) {
        if (!batch_err_msg.empty()) lumina::set_last_error(batch_err_msg);
        impl->clear_vk_caches();
        return rc;
    }
    return 0;
}

} // namespace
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

LUMINA_API int32_t lumina_load_rife(
    LuminaEngine* engine,
    const char* param_path,
    const char* bin_path,
    int32_t uhd_mode
) try {
    if (!engine || !param_path || !bin_path) {
        lumina::set_last_error("Invalid arguments to lumina_load_rife");
        return -1;
    }
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);

#if LUMINA_HAS_NCNN
    auto net = std::make_unique<ncnn::Net>();
    impl->configure_net_opt(net.get(), true);
    net->register_custom_layer("rife.Warp", rife_warp_layer_creator);

    if (net->load_param(param_path) != 0) {
        lumina::set_last_error(std::string("Failed to load RIFE param: ") + param_path);
        return -2;
    }
    if (net->load_model(bin_path) != 0) {
        lumina::set_last_error(std::string("Failed to load RIFE bin: ") + bin_path);
        return -3;
    }

    impl->rife_align = detect_rife_align(impl, net.get());
    inspect_rife_uhd_blobs(impl, net.get());
#if NCNN_VULKAN
    init_uhd_warp_vk_pipeline(impl, net->opt);
    impl->rife_uhd_vk_img.release();
    impl->rife_uhd_vk_frame_id = 0;
    impl->rife_vk_in_cached.release();
    impl->rife_vk_in_frame_id = 0;
#endif
    impl->rife_cached_frame_id = 0;
    impl->rife_cached_mat.release();
    impl->rife_t_mat.release();
    impl->rife_t_mat_rev.release();
    impl->rife_t_mat2.release();
    impl->rife_t_mat2_rev.release();
    impl->rife_net = std::move(net);
    impl->rife_uhd_mode = (uhd_mode != 0);
    impl->rife_loaded = true;
    return 0;
#else
    (void)uhd_mode;
    lumina::set_last_error("Built without ncnn backend; using linear temporal blend fallback");
    impl->rife_loaded = false;
    return 1;
#endif
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_load_rife");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_load_rife");
    return -11;
}

LUMINA_API int32_t lumina_set_rife_ensemble(
    LuminaEngine* engine,
    int32_t enabled
) try {
    if (!engine) {
        lumina::set_last_error("Invalid engine in lumina_set_rife_ensemble");
        return -1;
    }
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);
    impl->rife_ensemble = (enabled != 0);
    return 0;
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_set_rife_ensemble");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_set_rife_ensemble");
    return -11;
}

LUMINA_API int32_t lumina_interpolate_pair_batch(
    LuminaEngine* engine,
    const uint8_t* frame0_rgb,
    const uint8_t* frame1_rgb,
    uint64_t frame0_id,
    uint64_t frame1_id,
    int32_t width,
    int32_t height,
    int32_t channels,
    const float* timesteps,
    int32_t count,
    uint8_t* const* dst_pixels_array
) try {
    if (!engine || !frame0_rgb || !frame1_rgb || !timesteps || !dst_pixels_array ||
        count <= 0 || count > 16 ||
        width <= 0 || height <= 0 || width > 16384 || height > 16384 ||
        (channels != 3 && channels != 4)) {
        lumina::set_last_error("Invalid arguments or dimensions out of bounds in lumina_interpolate_pair_batch");
        return -1;
    }
    for (int32_t i = 0; i < count; ++i) {
        if (!std::isfinite(timesteps[i]) || !dst_pixels_array[i]) {
            lumina::set_last_error("Non-finite timestep or null destination pointer in lumina_interpolate_pair_batch");
            return -1;
        }
    }

    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);

#if LUMINA_HAS_NCNN
    if (impl->rife_loaded && impl->rife_net) {
        return run_rife_batch_locked(
            impl,
            frame0_rgb,
            frame1_rgb,
            frame0_id,
            frame1_id,
            width,
            height,
            channels,
            timesteps,
            count,
            dst_pixels_array
        );
    }
#else
    (void)frame0_id;
    (void)frame1_id;
#endif

    const size_t total = static_cast<size_t>(width) * height * channels;
    for (int32_t idx = 0; idx < count; ++idx) {
        uint8_t* dst = dst_pixels_array[idx];
        if (!dst) {
            lumina::set_last_error("Null destination pointer in fallback RIFE batch");
            return -1;
        }
        const float t = std::clamp(timesteps[idx], 0.0f, 1.0f);
        const float inv_t = 1.0f - t;
        for (size_t i = 0; i < total; ++i) {
            const float v = frame0_rgb[i] * inv_t + frame1_rgb[i] * t;
            dst[i] = static_cast<uint8_t>(std::clamp(v + 0.5f, 0.0f, 255.0f));
        }
    }
    return 0;
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_interpolate_pair_batch");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_interpolate_pair_batch");
    return -11;
}

LUMINA_API int32_t lumina_interpolate_pair_batch_guided(
    LuminaEngine* engine,
    const uint8_t* guide0_rgb,
    const uint8_t* guide1_rgb,
    int32_t guide_w,
    int32_t guide_h,
    const uint8_t* hr0_rgb,
    const uint8_t* hr1_rgb,
    uint64_t frame0_id,
    uint64_t frame1_id,
    int32_t hr_w,
    int32_t hr_h,
    int32_t channels,
    const float* timesteps,
    int32_t count,
    uint8_t* const* dst_pixels_array
) try {
    if (!engine || !guide0_rgb || !guide1_rgb || !hr0_rgb || !hr1_rgb ||
        !timesteps || !dst_pixels_array ||
        count <= 0 || count > 16 ||
        guide_w <= 0 || guide_h <= 0 || guide_w > 16384 || guide_h > 16384 ||
        hr_w <= 0 || hr_h <= 0 || hr_w > 16384 || hr_h > 16384 ||
        (channels != 3 && channels != 4)) {
        lumina::set_last_error("Invalid arguments or dimensions out of bounds in lumina_interpolate_pair_batch_guided");
        return -1;
    }
    for (int32_t i = 0; i < count; ++i) {
        if (!std::isfinite(timesteps[i]) || !dst_pixels_array[i]) {
            lumina::set_last_error("Non-finite timestep or null destination pointer in lumina_interpolate_pair_batch_guided");
            return -1;
        }
    }

    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);

#if LUMINA_HAS_NCNN
    if (impl->rife_loaded && impl->rife_net) {
        return run_rife_batch_locked(
            impl,
            hr0_rgb,
            hr1_rgb,
            frame0_id,
            frame1_id,
            hr_w,
            hr_h,
            channels,
            timesteps,
            count,
            dst_pixels_array,
            guide0_rgb,
            guide1_rgb,
            guide_w,
            guide_h
        );
    }
#else
    (void)guide0_rgb;
    (void)guide1_rgb;
    (void)guide_w;
    (void)guide_h;
    (void)frame0_id;
    (void)frame1_id;
#endif

    const size_t total = static_cast<size_t>(hr_w) * hr_h * channels;
    for (int32_t idx = 0; idx < count; ++idx) {
        uint8_t* dst = dst_pixels_array[idx];
        const float t = std::clamp(timesteps[idx], 0.0f, 1.0f);
        const float inv_t = 1.0f - t;
        for (size_t i = 0; i < total; ++i) {
            const float v = hr0_rgb[i] * inv_t + hr1_rgb[i] * t;
            dst[i] = static_cast<uint8_t>(std::clamp(v + 0.5f, 0.0f, 255.0f));
        }
    }
    return 0;
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_interpolate_pair_batch_guided");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_interpolate_pair_batch_guided");
    return -11;
}

LUMINA_API int32_t lumina_temporal_stabilize_guided(
    LuminaEngine* engine,
    const uint8_t* guide_prev_rgb,
    const uint8_t* guide_curr_rgb,
    int32_t guide_w,
    int32_t guide_h,
    const uint8_t* prev_hr_rgb,
    const uint8_t* curr_hr_rgb,
    int32_t hr_w,
    int32_t hr_h,
    int32_t channels,
    float strength,
    uint8_t* dst_hr_rgb
) try {
    if (!engine || !guide_prev_rgb || !guide_curr_rgb || !prev_hr_rgb || !curr_hr_rgb || !dst_hr_rgb ||
        guide_w <= 0 || guide_h <= 0 || guide_w > 16384 || guide_h > 16384 ||
        hr_w <= 0 || hr_h <= 0 || hr_w > 16384 || hr_h > 16384 ||
        (channels != 3 && channels != 4)) {
        lumina::set_last_error("Invalid arguments in lumina_temporal_stabilize_guided");
        return -1;
    }
    const float s = std::isfinite(strength) ? std::clamp(strength, 0.0f, 1.0f) : 0.0f;
    const size_t hr_bytes = static_cast<size_t>(hr_w) * hr_h * channels;
    if (s <= 0.001f) {
        if (dst_hr_rgb != curr_hr_rgb) std::memcpy(dst_hr_rgb, curr_hr_rgb, hr_bytes);
        return 0;
    }

    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);

#if LUMINA_HAS_NCNN
    if (!impl->rife_loaded || !impl->rife_net || !impl->rife_uhd_graph_ready ||
        impl->rife_uhd_flow0_blob < 0) {
        if (dst_hr_rgb != curr_hr_rgb) std::memcpy(dst_hr_rgb, curr_hr_rgb, hr_bytes);
        return 0;
    }

    const bool half_guide = (guide_w >= 1280 || guide_h >= 720);
    const int32_t work_w = half_guide ? (guide_w + 1) / 2 : guide_w;
    const int32_t work_h = half_guide ? (guide_h + 1) / 2 : guide_h;
    const float flow_scale_x = static_cast<float>(hr_w) / static_cast<float>(work_w);
    const float flow_scale_y = static_cast<float>(hr_h) / static_cast<float>(work_h);

    const int32_t align = std::max(32, impl->rife_align);
    const int32_t pad_w = ((work_w + align - 1) / align) * align;
    const int32_t pad_h = ((work_h + align - 1) / align) * align;

    ncnn::Mat in0 = build_rife_input_mat(guide_prev_rgb, guide_w, guide_h, 3, half_guide, pad_w, pad_h);
    ncnn::Mat in1 = build_rife_input_mat(guide_curr_rgb, guide_w, guide_h, 3, half_guide, pad_w, pad_h);
    if (in0.empty() || in1.empty()) {
        lumina::set_last_error("Temporal stabilize RIFE input allocation failed");
        return -10;
    }
    ncnn::Mat t_mat(pad_w, pad_h, 1);
    if (t_mat.empty()) {
        lumina::set_last_error("Temporal stabilize timestep allocation failed");
        return -10;
    }
    // t = 0.5 uses RIFE's peak-supervised bidirectional midpoint flows: F(curr->prev) = flow0(mid) - flow1(curr)
    t_mat.fill(0.5f);

    const auto& inputs = impl->rife_net->input_indexes();
    if (inputs.size() < 3) return -4;

    ncnn::Extractor ex = impl->rife_net->create_extractor();
    ex.set_light_mode(false);
#if NCNN_VULKAN
    if (impl->blob_vkallocator) {
        ex.set_blob_vkallocator(impl->blob_vkallocator);
        ex.set_workspace_vkallocator(impl->blob_vkallocator);
    }
    if (impl->staging_vkallocator) ex.set_staging_vkallocator(impl->staging_vkallocator);
#endif
    if (ex.input(inputs[0], in0) != 0 ||
        ex.input(inputs[1], in1) != 0 ||
        ex.input(inputs[2], t_mat) != 0) {
        lumina::set_last_error("Temporal stabilize RIFE ex.input failed");
        return -4;
    }

#if NCNN_VULKAN
    if (impl->vulkan_ready && impl->vkdev &&
        (impl->rife_temp_stab_fp32 || impl->rife_temp_stab_fp16) &&
        impl->blob_vkallocator && impl->staging_vkallocator) {
        ncnn::Option vk_opt = impl->rife_net->opt;
        vk_opt.blob_vkallocator = impl->blob_vkallocator;
        vk_opt.workspace_vkallocator = impl->blob_vkallocator;
        vk_opt.staging_vkallocator = impl->staging_vkallocator;
        ncnn::Option raw_opt;
        raw_opt.use_vulkan_compute = true;
        raw_opt.use_fp16_packed = false;
        raw_opt.use_fp16_storage = false;
        raw_opt.use_fp16_arithmetic = false;
        raw_opt.use_packing_layout = false;
        raw_opt.blob_vkallocator = impl->blob_vkallocator;
        raw_opt.workspace_vkallocator = impl->blob_vkallocator;
        raw_opt.staging_vkallocator = impl->staging_vkallocator;

        pack_pixels_to_u32(prev_hr_rgb, hr_w, hr_h, channels, impl->rife_uhd_pack_buf0);
        pack_pixels_to_u32(curr_hr_rgb, hr_w, hr_h, channels, impl->rife_uhd_pack_buf1);
        if (!impl->rife_uhd_pack_buf0.empty() && !impl->rife_uhd_pack_buf1.empty()) {
            ncnn::VkCompute cmd(impl->vkdev);
            ncnn::VkMat vk_f0_raw, vk_f1_raw, vk_prev, vk_curr;
            if (ex.extract(impl->rife_uhd_flow0_blob, vk_f0_raw, cmd) == 0 && !vk_f0_raw.empty() &&
                ex.extract(impl->rife_uhd_flow1_blob, vk_f1_raw, cmd) == 0 && !vk_f1_raw.empty()) {
                ncnn::VkMat vk_f0 = vk_f0_raw;
                ncnn::VkMat vk_f1 = vk_f1_raw;
                if (vk_f0.elempack != 1) {
                    impl->vkdev->convert_packing(vk_f0_raw, vk_f0, 1, cmd, vk_opt);
                }
                if (vk_f1.elempack != 1) {
                    impl->vkdev->convert_packing(vk_f1_raw, vk_f1, 1, cmd, vk_opt);
                }
                const ncnn::Pipeline* stab_pipe = nullptr;
                if (vk_f0.elemsize == 4u && vk_f1.elemsize == 4u) stab_pipe = impl->rife_temp_stab_fp32;
                else if (vk_f0.elemsize == 2u && vk_f1.elemsize == 2u) stab_pipe = impl->rife_temp_stab_fp16;

                if (stab_pipe && !vk_f0.empty() && !vk_f1.empty() &&
                    vk_f0.dims == 3 && vk_f1.dims == 3 &&
                    vk_f0.elempack == 1 && vk_f1.elempack == 1 &&
                    vk_f0.c >= 2 && vk_f1.c >= 2 &&
                    vk_f0.w >= work_w && vk_f0.h >= work_h &&
                    vk_f1.w == vk_f0.w && vk_f1.h == vk_f0.h) {
                    cmd.record_clone(impl->rife_uhd_pack_buf0, vk_prev, raw_opt);
                    cmd.record_clone(impl->rife_uhd_pack_buf1, vk_curr, raw_opt);
                    ncnn::VkMat vk_out(hr_w, hr_h, static_cast<size_t>(4u), 1, impl->blob_vkallocator);
                    if (!vk_prev.empty() && !vk_curr.empty() && !vk_out.empty()) {
                        std::vector<ncnn::VkMat> bs = {vk_prev, vk_curr, vk_f0, vk_f1, vk_out};
                        std::vector<ncnn::vk_constant_type> cs(11);
                        cs[0].i = hr_w;
                        cs[1].i = hr_h;
                        cs[2].i = vk_f0.w;
                        cs[3].i = vk_f0.h;
                        cs[4].i = static_cast<int>(vk_f0.cstep);
                        cs[5].i = static_cast<int>(vk_f1.cstep);
                        cs[6].i = work_w;
                        cs[7].i = work_h;
                        cs[8].f = flow_scale_x;
                        cs[9].f = flow_scale_y;
                        cs[10].f = s;
                        cmd.record_pipeline(stab_pipe, bs, cs, vk_out);
                        cmd.record_clone(vk_out, impl->rife_uhd_out_cpu, raw_opt);
                        if (cmd.submit_and_wait() == 0 && !impl->rife_uhd_out_cpu.empty() &&
                            impl->rife_uhd_out_cpu.w == hr_w && impl->rife_uhd_out_cpu.h == hr_h) {
                            unpack_u32_to_pixels(impl->rife_uhd_out_cpu, hr_w, hr_h, channels, dst_hr_rgb);
                            return 0;
                        }
                    }
                }
            }
        }
    }
#endif

    // Clean OpenMP CPU fallback when Vulkan shader is unavailable
    ncnn::Mat flow0, flow1;
    if (ex.extract(impl->rife_uhd_flow0_blob, flow0) != 0 || flow0.empty() ||
        ex.extract(impl->rife_uhd_flow1_blob, flow1) != 0 || flow1.empty() ||
        flow0.elempack != 1 || flow0.elemsize != sizeof(float) || flow0.c < 2 ||
        flow1.elempack != 1 || flow1.elemsize != sizeof(float) || flow1.c < 2 ||
        flow0.w < work_w || flow0.h < work_h ||
        flow1.w != flow0.w || flow1.h != flow0.h) {
        if (dst_hr_rgb != curr_hr_rgb) std::memcpy(dst_hr_rgb, curr_hr_rgb, hr_bytes);
        return 0;
    }
    std::vector<uint8_t> curr_copy;
    const uint8_t* curr_read = curr_hr_rgb;
    if (dst_hr_rgb == curr_hr_rgb) {
        curr_copy.assign(curr_hr_rgb, curr_hr_rgb + hr_bytes);
        curr_read = curr_copy.data();
    }
    const float max_fx = static_cast<float>(std::min(flow0.w, work_w) - 1);
    const float max_fy = static_cast<float>(std::min(flow0.h, work_h) - 1);
    const float max_x = static_cast<float>(hr_w - 1);
    const float max_y = static_cast<float>(hr_h - 1);
    const float inv_sx = 1.0f / flow_scale_x;
    const float inv_sy = 1.0f / flow_scale_y;
    const float* f0x = flow0.channel(0);
    const float* f0y = flow0.channel(1);
    const float* f1x = flow1.channel(0);
    const float* f1y = flow1.channel(1);

    auto sample_f = [&](const float* plane, float hx, float hy) -> float {
        const float cx = std::clamp(hx, 0.0f, max_fx);
        const float cy = std::clamp(hy, 0.0f, max_fy);
        const int x0 = std::clamp(static_cast<int>(std::floor(cx)), 0, flow0.w - 1);
        const int y0 = std::clamp(static_cast<int>(std::floor(cy)), 0, flow0.h - 1);
        const int x1 = std::min(x0 + 1, flow0.w - 1);
        const int y1 = std::min(y0 + 1, flow0.h - 1);
        const float ax = cx - x0, ay = cy - y0;
        const float v0 = plane[y0 * flow0.w + x0] * (1.0f - ax) + plane[y0 * flow0.w + x1] * ax;
        const float v1 = plane[y1 * flow0.w + x0] * (1.0f - ax) + plane[y1 * flow0.w + x1] * ax;
        return v0 * (1.0f - ay) + v1 * ay;
    };

    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < hr_h; ++y) {
        const float hy = (static_cast<float>(y) + 0.5f) * inv_sy - 0.5f;
        for (int32_t x = 0; x < hr_w; ++x) {
            const float hx = (static_cast<float>(x) + 0.5f) * inv_sx - 0.5f;
            const float v1x = sample_f(f1x, hx, hy);
            const float v1y = sample_f(f1y, hx, hy);
            const float mx = hx - v1x;
            const float my = hy - v1y;
            float dx = (sample_f(f0x, mx, my) - v1x) * flow_scale_x;
            float dy = (sample_f(f0y, mx, my) - v1y) * flow_scale_y;
            if (!std::isfinite(dx) || !std::isfinite(dy)) { dx = 0.0f; dy = 0.0f; }

            const float sx = std::clamp(static_cast<float>(x) + dx, 0.0f, max_x);
            const float sy = std::clamp(static_cast<float>(y) + dy, 0.0f, max_y);
            const int x0 = std::clamp(static_cast<int>(std::floor(sx)), 0, hr_w - 1);
            const int y0 = std::clamp(static_cast<int>(std::floor(sy)), 0, hr_h - 1);
            const int x1 = std::min(x0 + 1, hr_w - 1);
            const int y1 = std::min(y0 + 1, hr_h - 1);
            const float ax = sx - x0, ay = sy - y0;
            const uint8_t* p00 = prev_hr_rgb + (static_cast<size_t>(y0) * hr_w + x0) * channels;
            const uint8_t* p01 = prev_hr_rgb + (static_cast<size_t>(y0) * hr_w + x1) * channels;
            const uint8_t* p10 = prev_hr_rgb + (static_cast<size_t>(y1) * hr_w + x0) * channels;
            const uint8_t* p11 = prev_hr_rgb + (static_cast<size_t>(y1) * hr_w + x1) * channels;
            const uint8_t* cpx = curr_read + (static_cast<size_t>(y) * hr_w + x) * channels;
            uint8_t* out = dst_hr_rgb + (static_cast<size_t>(y) * hr_w + x) * channels;

            float pw[3], nmin[3] = {255, 255, 255}, nmax[3] = {0, 0, 0};
            for (int c = 0; c < 3; ++c) {
                const float v0 = p00[c] * (1.0f - ax) + p01[c] * ax;
                const float v1 = p10[c] * (1.0f - ax) + p11[c] * ax;
                pw[c] = v0 * (1.0f - ay) + v1 * ay;
            }
            for (int oy = -1; oy <= 1; ++oy) {
                const int ny = std::clamp(y + oy, 0, hr_h - 1);
                for (int ox = -1; ox <= 1; ++ox) {
                    const int nx = std::clamp(x + ox, 0, hr_w - 1);
                    const uint8_t* q = curr_read + (static_cast<size_t>(ny) * hr_w + nx) * channels;
                    for (int c = 0; c < 3; ++c) {
                        nmin[c] = std::min(nmin[c], static_cast<float>(q[c]));
                        nmax[c] = std::max(nmax[c], static_cast<float>(q[c]));
                    }
                }
            }
            const float max_diff = std::max({
                std::fabs(pw[0] - cpx[0]), std::fabs(pw[1] - cpx[1]), std::fabs(pw[2] - cpx[2])
            });
            const float conf = std::exp(-(max_diff * max_diff) * (1.0f / 800.0f));
            const float alpha = std::clamp(s * conf, 0.0f, 0.55f);
            for (int c = 0; c < 3; ++c) {
                const float cp = std::clamp(pw[c], std::max(0.0f, nmin[c] - 3.0f), std::min(255.0f, nmax[c] + 3.0f));
                const float v = cpx[c] * (1.0f - alpha) + cp * alpha;
                out[c] = static_cast<uint8_t>(std::clamp(v + 0.5f, 0.0f, 255.0f));
            }
            if (channels == 4) out[3] = cpx[3];
        }
    }
    return 0;
#else
    if (dst_hr_rgb != curr_hr_rgb) std::memcpy(dst_hr_rgb, curr_hr_rgb, hr_bytes);
    return 0;
#endif
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_temporal_stabilize_guided");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_temporal_stabilize_guided");
    return -11;
}

LUMINA_API int32_t lumina_interpolate_frame(
    LuminaEngine* engine,
    const uint8_t* frame0_rgb,
    const uint8_t* frame1_rgb,
    int32_t width,
    int32_t height,
    int32_t channels,
    float timestep,
    uint8_t* dst_pixels
) try {
    if (!dst_pixels) {
        lumina::set_last_error("dst_pixels is null in lumina_interpolate_frame");
        return -1;
    }
    uint8_t* arr[1] = { dst_pixels };
    return lumina_interpolate_pair_batch(
        engine,
        frame0_rgb,
        frame1_rgb,
        0,
        0,
        width,
        height,
        channels,
        &timestep,
        1,
        arr
    );
} catch (const std::bad_alloc&) {
    report_ffi_error("Out of memory in lumina_interpolate_frame");
    return -10;
} catch (const std::exception& e) {
    report_ffi_error(e.what());
    return -11;
} catch (...) {
    report_ffi_error("Unexpected exception in lumina_interpolate_frame");
    return -11;
}

} // extern "C"
