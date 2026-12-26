#pragma once

#include <stdint.h>
#include <stddef.h>

#if defined(_WIN32)
  #if defined(LUMINA_NCNN_BUILD)
    #define LUMINA_API __declspec(dllexport)
  #else
    #define LUMINA_API __declspec(dllimport)
  #endif
#else
  #define LUMINA_API __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LuminaEngine LuminaEngine;

typedef struct {
    int32_t gpu_index;
    char gpu_name[128];
    uint64_t vram_bytes;
    int32_t vulkan_available;
    int32_t recommended_tile_size;
} LuminaGpuInfo;

typedef struct {
    int32_t gpu_index;
    char gpu_name[128];
    uint64_t vram_bytes;
    int32_t device_type;         // 0=discrete, 1=integrated, 2=virtual, 3=cpu
    int32_t is_recommended;      // 1 if default best Vulkan device
    int32_t recommended_tile_size;
    int32_t support_fp16;        // 1 if fp16 storage/arithmetic supported
    int32_t support_int8;        // 1 if int8 storage supported
    int32_t support_coop_matrix; // 1 if cooperative matrix supported
    uint32_t api_version;        // packed Vulkan API version
    uint32_t rough_score;        // ncnn device performance score
} LuminaGpuDetail;

typedef struct {
    float denoise_strength;    // 0.0..1.0
    float sharpen_strength;    // 0.0..1.0 (USM)
    int32_t deblock_enabled;   // 0 or 1
    int32_t anti_alias_enabled;// 0 or 1
    float demoire_strength;    // 0.0..1.0 (Pre-SR YCbCr chroma + periodic luma anti-moire)
} LuminaPostProcessParams;

// V2 is opt-in. Original exports and their parameter layout remain unchanged.
typedef struct {
    LuminaPostProcessParams base;
    float reconstruction, texture, clarity, unsharp, detail, edge;
    int32_t temporal;
} LuminaPostV2;

// Lifecycle & Hardware Detection
LUMINA_API int32_t lumina_probe_gpu(LuminaGpuInfo* out_info);
LUMINA_API int32_t lumina_get_gpu_count(void);
LUMINA_API int32_t lumina_probe_gpu_detail(int32_t index, LuminaGpuDetail* out_detail);
LUMINA_API LuminaEngine* lumina_engine_create(int32_t gpu_index, int32_t tile_size, int32_t use_fp16);
LUMINA_API void lumina_engine_destroy(LuminaEngine* engine);
// Releases global Vulkan GPU instance and driver VRAM pools when no engines are active.
// Returns 0 if released (or already idle), 1 if skipped because an engine is still active.
LUMINA_API int32_t lumina_release_gpu(void);

// Configure directory for persistent Vulkan PipelineCache storage (UTF-8 path).
// Passing nullptr or "" disables disk persistence (RAM-only cache).
// Returns 0 on success, <0 on error.
LUMINA_API int32_t lumina_set_pipeline_cache_dir(const char* utf8_dir);

// Returns cumulative count of FP16 NaN/Inf/overflow fallbacks to FP32 on this engine
// instance, or -1 if engine is null.
LUMINA_API int64_t lumina_get_fp16_fallback_count(LuminaEngine* engine);

// Model Loading (ncnn .param + .bin)
LUMINA_API int32_t lumina_load_upscaler(
    LuminaEngine* engine,
    const char* param_path,
    const char* bin_path,
    int32_t native_scale
);

// Load two super-resolution models blended by `blend_alpha` in [0.0, 1.0] (0=A, 1=B, 0.3=70%A+30%B).
// When both models share the exact weight layout and scale (e.g. Remacri + UltraSharp, or
// FP16 Remacri + FP32 NMKD-Siax), linearly interpolates weights in memory for 1x single-pass speed
// (*out_blend_mode = 1). When architectures or scales differ, loads both networks and blends outputs
// (*out_blend_mode = 2). Returns 0 on success.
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
);

// Configure geometric Test-Time Augmentation (Self-Ensemble) for static image upscaling.
// mode: 0/1 = off, 2 = horizontal flip (2 passes), 4 = flips + 180deg (4 passes),
//       8 = full dihedral D4 group (8 passes). Returns 0 on success.
LUMINA_API int32_t lumina_set_upscaler_tta(
    LuminaEngine* engine,
    int32_t mode
);

// Load SCRFD 5-landmark face detector + CodeFormer encoder/generator face restoration models.
// Returns 0 on success.
LUMINA_API int32_t lumina_load_face_restorer(
    LuminaEngine* engine,
    const char* det_param,
    const char* det_bin,
    const char* enc_param,
    const char* enc_bin,
    const char* gen_param,
    const char* gen_bin
);

// Detect faces (SCRFD 5-keypoint), align each face to 512x512 via Umeyama similarity transform,
// run CodeFormer restoration, and soft-feather paste back onto RGB24 or RGBA8 `dst_pixels`
// (may alias `src_pixels`). `strength` in (0.0, 1.0] (default ~0.72).
// Writes restored face count to `*out_faces` (optional). Returns 0 on success.
LUMINA_API int32_t lumina_restore_faces(
    LuminaEngine* engine,
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    float strength,
    uint8_t* dst_pixels,
    int32_t* out_faces
);

// Tune CodeFormer portrait restoration ceiling parameters on an engine:
//   fidelity_w: [0.0, 1.0] true neural CFT fidelity scalar (0.25 = heavy blind deblur,
//               0.60 = balanced, 0.85 = high identity fidelity). Dynamically patches
//               generator CFT Eltwise layers in memory without touching disk weights.
//   face_tta:   0 = single pass, 1 = 2x horizontal-flip self-ensemble for eye/mouth symmetry.
//   grain_match:[0.0, 1.0] film-grain / natural skin micro-texture matching (anti-wax).
LUMINA_API int32_t lumina_set_face_restore_options(
    LuminaEngine* engine,
    float fidelity_w,
    int32_t face_tta,
    float grain_match
);

// Pre-SR Old-Photo Physical Restoration (zero-weight, OpenMP):
//   1. Multi-scale directional morphological scratch, crease & dust detection + harmonic inpainting
//      (strictly chroma- & texture-gated so eyelashes/hair/text remain crisp).
//   2. Adaptive yellowed/faded tone & white-balance revival (monochrome-safe: never tints B&W).
// `dst_pixels` may alias `src_pixels`. Writes repaired pixel count into `*out_repaired_pixels` (optional).
LUMINA_API int32_t lumina_restore_old_photo(
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    float scratch_strength,
    float tone_strength,
    uint8_t* dst_pixels,
    int32_t* out_repaired_pixels
);

// Stage-1 1x Neural Demoire / Pre-SR Restoration Model Loading (e.g., ESDNet / 1x Fatality)
LUMINA_API int32_t lumina_load_demoire(
    LuminaEngine* engine,
    const char* param_path,
    const char* bin_path
);

LUMINA_API int32_t lumina_load_rife(
    LuminaEngine* engine,
    const char* param_path,
    const char* bin_path,
    int32_t uhd_mode
);

// Enable or disable RIFE bidirectional optical-flow Ensemble fusion (0=off, 1=on).
// Averages forward (I0->I1, t) and reverse (I1->I0, 1-t) optical flow & occlusion masks
// on GPU before full-resolution warping to suppress large-motion/occlusion ghosting.
LUMINA_API int32_t lumina_set_rife_ensemble(
    LuminaEngine* engine,
    int32_t enabled
);

// Standalone zero-weight pre-SR stocking/fabric demoire filter (BT.709 YCbCr chroma
// cross-bilateral + directional periodic oscillation luma smoothing, OpenMP accelerated).
LUMINA_API int32_t lumina_demoire_frame(
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    float strength,
    uint8_t* dst_pixels
);

// Standalone 1x Neural Demoire inference via loaded `demoire_net` (Vulkan FP16 tiled).
LUMINA_API int32_t lumina_demoire_neural_frame(
    LuminaEngine* engine,
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    uint8_t* dst_pixels
);

// Super-Resolution on packed RGBA8/RGB8 frame buffer.
// Supports target_scale in {1, 2, 3, 4}: if native_scale == 4 and target_scale == 3,
// automatically performs native x4 inference followed by high-quality Lanczos3 downscale to exact x3.
LUMINA_API int32_t lumina_upscale_frame(
    LuminaEngine* engine,
    const uint8_t* src_pixels,
    int32_t src_w,
    int32_t src_h,
    int32_t channels, // 3 (RGB) or 4 (RGBA)
    int32_t target_scale,
    const LuminaPostProcessParams* post_params,
    uint8_t* dst_pixels, // caller-allocated: (src_w*target_scale)*(src_h*target_scale)*channels
    int32_t dst_w,
    int32_t dst_h
);

LUMINA_API int32_t lumina_upscale_frame_v2(
    LuminaEngine* engine,
    const uint8_t* src_pixels,
    int32_t src_w,
    int32_t src_h,
    int32_t channels, // 3 (RGB) or 4 (RGBA)
    int32_t target_scale,
    const LuminaPostV2* post_params,
    uint8_t* dst_pixels, // caller-allocated: (src_w*target_scale)*(src_h*target_scale)*channels
    int32_t dst_w,
    int32_t dst_h
);

// Arbitrary-timestep RIFE frame interpolation (timestep in (0.0, 1.0)).
// Supports x2 (0.5), x3 (1/3, 2/3), x4 (0.25, 0.5, 0.75) in a single pass.
LUMINA_API int32_t lumina_interpolate_frame(
    LuminaEngine* engine,
    const uint8_t* frame0_rgb,
    const uint8_t* frame1_rgb,
    int32_t width,
    int32_t height,
    int32_t channels, // 3 or 4
    float timestep,
    uint8_t* dst_pixels
);

// Batch arbitrary-timestep RIFE interpolation for one frame pair (frame0 -> frame1).
// Preprocesses frame0 & frame1 once across all `count` timesteps and caches frame1
// by monotonic `frame1_id` (0 = uncached) for zero-copy reuse as frame0 on the next pair.
LUMINA_API int32_t lumina_interpolate_pair_batch(
    LuminaEngine* engine,
    const uint8_t* frame0_rgb,
    const uint8_t* frame1_rgb,
    uint64_t frame0_id,
    uint64_t frame1_id,
    int32_t width,
    int32_t height,
    int32_t channels, // 3 or 4
    const float* timesteps,
    int32_t count,
    uint8_t* const* dst_pixels_array
);

// Guided low-res optical flow + high-res GPU Warp+Blend batch RIFE interpolation.
// Computes optical flow & fusion mask on low-res `guide0_rgb`/`guide1_rgb` (`guide_w x guide_h`),
// then directly warps full-res upscaled `hr0_rgb`/`hr1_rgb` (`hr_w x hr_h`) on GPU with scaled flow.
// Ideal when pairing neural super-resolution with RIFE (4x-16x fewer RIFE pixels, zero extra SR frames).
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
    int32_t channels, // 3 or 4
    const float* timesteps,
    int32_t count,
    uint8_t* const* dst_pixels_array
);

// Optical-flow guided temporal super-resolution stabilization (eliminates video SR shimmer).
// Uses loaded RIFE net to estimate low-res backward flow (guide_curr -> guide_prev at t=1.0),
// warps prev_hr onto curr_hr on Vulkan GPU with 3x3 neighborhood clamping + occlusion gating,
// and writes the stabilized high-res frame into dst_hr_rgb (may alias curr_hr_rgb).
// `strength` in (0.0, 1.0] (recommended 0.35..0.50). Returns 0 on success.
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
);

// Standalone lightweight post-processing (USM sharpen, bilateral/fast denoise, deblock, edge AA)
LUMINA_API int32_t lumina_postprocess_frame(
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    const LuminaPostProcessParams* params,
    uint8_t* dst_pixels
);

LUMINA_API int32_t lumina_postprocess_frame_v2(
    const uint8_t* src_pixels,
    int32_t width,
    int32_t height,
    int32_t channels,
    const LuminaPostV2* params,
    uint8_t* dst_pixels
);

// Fast RGB24 -> NV12 converter (BT.601 studio swing, halves FFmpeg pipe bandwidth).
// Uses Vulkan GPU compute with automatic OpenMP CPU fallback.
// Requires even width and even height. `nv12_dst` must hold `width * height * 3 / 2` bytes.
LUMINA_API int32_t lumina_rgb24_to_nv12(
    const uint8_t* rgb24,
    int32_t width,
    int32_t height,
    uint8_t* nv12_dst
);

// Fused Vulkan GPU post-processing (V2) + RGB24 -> NV12 conversion in a single GPU submit.
// Uploads RGB24 once, executes deblock/bilateral/USM+V2/AA and BT.601 NV12 packing in VRAM,
// and downloads only half-bandwidth NV12 (width * height * 3 / 2 bytes).
LUMINA_API int32_t lumina_postprocess_to_nv12_v2(
    const uint8_t* rgb24_src,
    int32_t width,
    int32_t height,
    const LuminaPostV2* params,
    uint8_t* nv12_dst
);

// Multi-matrix RGB24 -> YUV converter:
//   color_matrix: 0=BT.601 (smpte170m), 1=BT.709 (HD/UHD SDR), 2=BT.2020 (UHD/HDR10/HLG)
//   output_10bit: 0=NV12 (8-bit, w*h*3/2 bytes), 1=P010LE (10-bit, w*h*3 bytes)
LUMINA_API int32_t lumina_rgb24_to_yuv(
    const uint8_t* rgb24,
    int32_t width,
    int32_t height,
    int32_t color_matrix,
    int32_t output_10bit,
    uint8_t* yuv_dst
);

// Fused Vulkan GPU post-processing (V2) + BT.601/BT.709/BT.2020 NV12/P010LE conversion.
LUMINA_API int32_t lumina_postprocess_to_yuv_v2(
    const uint8_t* rgb24_src,
    int32_t width,
    int32_t height,
    const LuminaPostV2* params,
    int32_t color_matrix,
    int32_t output_10bit,
    uint8_t* yuv_dst
);

// HSV color-histogram + shift-tolerant spatial structure scene-cut & motion metrics.
typedef struct {
    float mean_l1;           // Global RGB mean L1 difference in [0, 255]
    float hsv_hist_diff;     // 40-bin HS + 16-bin V Bhattacharyya distance in [0, 1]
    float struct_diff;       // Shift-tolerant YCbCr 16x12 grid ZNCC dissimilarity in [0, 1]
    float combined_score;    // Calibrated flash/pan-resistant scene-cut score in [0, 1]
    int32_t max_local_delta; // Maximum sampled per-channel delta in [0, 255]
    int32_t is_scene_cut;    // 1 if combined_score >= threshold
    int32_t is_static_pair;  // 1 if frame pair is essentially static
    int32_t is_duplicate;    // 1 if anime/video duplicate hold frame
} LuminaSceneMetrics;

// Fast native HSV histogram + spatial structure scene-cut analyzer for tightly packed RGB24.
// `threshold` in [0.05, 0.95] (default 0.32; higher = stricter). Returns 0 on success.
LUMINA_API int32_t lumina_analyze_scene_transition(
    const uint8_t* prev_rgb,
    const uint8_t* curr_rgb,
    int32_t width,
    int32_t height,
    float threshold,
    LuminaSceneMetrics* out_metrics
);

// Zero-shot semantic vision encoder (MobileCLIP2-S0 FP16 on CPU SIMD, 0 GPU VRAM).
// Encodes an RGB24 frame into an L2-normalized 512-dim float32 embedding; returns dim (>0) or <0 on error.
LUMINA_API int32_t lumina_semantic_load(const char* param_path, const char* bin_path);
LUMINA_API int32_t lumina_semantic_encode_rgb256(
    const uint8_t* rgb256,
    int32_t width,
    int32_t height,
    float* out_embedding,
    int32_t max_dim
);
LUMINA_API void lumina_semantic_unload(void);

// Windows Shell fast cached thumbnail extractor (IShellItemImageFactory::GetImage,
// SIIGBF_RESIZETOFIT | SIIGBF_THUMBNAILONLY). Writes top-down RGBA8 into out_rgba.
// Returns 0 on success with exact out_w/out_h, or <0 if unavailable / non-Windows.
LUMINA_API int32_t lumina_win_shell_thumbnail(
    const char* utf8_path,
    int32_t max_size,
    uint8_t* out_rgba,
    int32_t max_bytes,
    int32_t* out_w,
    int32_t* out_h
);

// Retrieve last human-readable error message for diagnostics
LUMINA_API const char* lumina_last_error(void);

// Optional ONNX Runtime GPU Backend (CUDA -> DirectML HighPerformance GPU -> CPU).
// Loaded dynamically at runtime via LoadLibraryW; adds zero mandatory binary bloat.
typedef struct {
    int32_t runtime_available;    // 1 if onnxruntime.dll loaded dynamically
    int32_t has_cuda;             // 1 if CUDAExecutionProvider available
    int32_t has_directml;         // 1 if DmlExecutionProvider available
    int32_t active_provider;      // 0=none, 1=CPU, 2=DirectML, 3=CUDA
    char version[64];             // e.g. "1.24.4"
    char provider_name[64];       // e.g. "DmlExecutionProvider" / "CUDAExecutionProvider"
} LuminaOrtInfo;

// Configure optional directory where onnxruntime.dll (+ DirectML.dll / CUDA EP) live.
LUMINA_API int32_t lumina_ort_set_runtime_dir(const char* utf8_dir);

// Probe optional ONNX Runtime GPU backend availability (lazy-loads DLL once).
LUMINA_API int32_t lumina_ort_probe(LuminaOrtInfo* out_info);

// Load an ONNX super-resolution model (.onnx, e.g. SwinIR / HAT / DAT-2 / RGT / SPAN)
// onto the engine's optional ORT GPU session. Auto-probes tensor names, FP16/FP32 dtype,
// window alignment, and native upscale factor. Returns 0 on success.
LUMINA_API int32_t lumina_ort_load_upscaler(
    LuminaEngine* engine,
    const char* onnx_path,
    int32_t native_scale_hint
);

// Run ONNX GPU super-resolution with feathered overlap tiling, Transformer window padding,
// optional D4 TTA (via engine->upscaler_tta_mode), optional GPU/CPU restore_texture & V2 post,
// and exact Lanczos3 resize to (dst_w, dst_h). Returns 0 on success.
LUMINA_API int32_t lumina_ort_upscale_frame_v2(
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
);

// Progress callback for ONNX audio separation (return non-zero to cancel).
typedef int32_t (*LuminaAudioProgressCb)(double progress, void* user_data);

// AI neural vocal / accompaniment separation using UVR MDX-Net ONNX models
// (e.g. Kim_Vocal_2.onnx: 44100 Hz stereo float32, n_fft=6144, hop=1024, dim_f=3072, dim_t=256)
// executed on ONNX Runtime CUDA / DirectML HighPerformance GPU with CPU fallback.
// `interleaved_stereo_in`: [num_samples * 2] float32 PCM in [-1, 1] at 44100 Hz.
// `vocals_out`: [num_samples * 2] float32 PCM (required).
// `instrumental_out`: [num_samples * 2] float32 PCM (optional, may be NULL).
// Returns 0 on success, -99 on cancellation, <0 on error.
LUMINA_API int32_t lumina_ort_separate_vocals_f32(
    const char* onnx_model_path,
    const float* interleaved_stereo_in,
    int32_t num_samples,
    float* vocals_out,
    float* instrumental_out,
    int32_t n_fft,
    int32_t hop_length,
    int32_t dim_f,
    int32_t dim_t,
    float compensate,
    const volatile int32_t* cancel_flag,
    LuminaAudioProgressCb progress_cb,
    void* user_data
);

// Optional Native C++ libav Hardware Decode/Encode Zero-Pipe Video Engine.
// Dynamically loads avutil/swscale/avcodec/avformat DLLs at runtime (zero static bloat),
// eliminating FFmpeg subprocess pipes & Dart-to-OS frame copies.
typedef struct {
    int32_t runtime_available;    // 1 if libav DLLs loaded dynamically
    int32_t has_cuda_hwaccel;     // 1 if CUDA NVDEC hardware context is available
    int32_t has_d3d11va_hwaccel;  // 1 if D3D11VA hardware context is available
    int32_t has_nvenc_h264;       // 1 if h264_nvenc encoder is available
    int32_t has_nvenc_hevc;       // 1 if hevc_nvenc encoder is available
    int32_t has_nvenc_av1;        // 1 if av1_nvenc encoder is available
    char version[64];             // e.g. "avcodec 63 / avformat 63"
} LuminaLibavInfo;

typedef struct {
    const char* src_path;
    const char* dst_path;
    int32_t target_scale;         // 1..4
    double src_fps;               // fallback fps when container header lacks r_frame_rate
    double target_fps;            // >= src_fps; > src_fps + 0.25 enables RIFE
    int32_t codec_id;             // 0=h264, 1=hevc, 2=av1
    int32_t crf;                  // 10..36
    int32_t bitrate_kbps;         // 0 = CQ/CRF mode, >0 = VBR target kbps
    int32_t color_matrix;         // 0=BT.601, 1=BT.709, 2=BT.2020
    int32_t output_10bit;         // 0=NV12/YUV420P, 1=P010LE/YUV420P10LE
    int32_t compatibility_mode;   // 1 = H.264 High 4.2 + BT.709 + yuv420p + faststart
    int32_t keep_audio;           // 1 = stream-copy source audio packets directly
    int32_t prefer_hw_decode;     // 1 = try CUDA/D3D11VA hardware decode first
    int32_t prefer_hw_encode;     // 1 = try NVENC first, fallback to software
    int32_t use_temporal_stab;    // 1 = optical-flow Temporal SR Stabilization
    float temporal_stab_strength; // 0.0..0.75 (default 0.38)
    int32_t dedup_mode;           // 0=off, 1=smart, 2=2x, 3=3x
    float scene_cut_threshold;    // default 0.32
    double segment_start_sec;     // >0 for GOP chunk resume seek
    int32_t segment_frame_limit;  // >0 exact source frame limit for GOP chunk
    LuminaPostV2 post_v2;         // full V2 postprocess + restore_texture + demoire
} LuminaLibavVideoJob;

typedef struct {
    int32_t src_frames_processed;
    int32_t out_frames_written;
    int32_t interpolated_frames;
    int32_t scene_cuts_detected;
    int32_t used_hw_decode;       // 0=sw, 1=CUDA, 2=D3D11VA
    int32_t used_hw_encode;       // 0=sw, 1=NVENC
    int32_t elapsed_ms;
    char decoder_name[64];
    char encoder_name[64];
} LuminaLibavVideoResult;

typedef int32_t (*LuminaLibavProgressCb)(
    double progress,
    double instant_fps,
    int32_t src_frames,
    int32_t out_frames,
    void* user_data
);

LUMINA_API int32_t lumina_libav_set_runtime_dir(const char* utf8_dir);
LUMINA_API int32_t lumina_libav_probe(LuminaLibavInfo* out_info);

LUMINA_API int32_t lumina_libav_process_video(
    LuminaEngine* engine,
    const LuminaLibavVideoJob* job,
    volatile int32_t* cancel_flag,
    LuminaLibavProgressCb progress_cb,
    void* user_data,
    LuminaLibavVideoResult* out_result
);

#ifdef __cplusplus
}
#endif
