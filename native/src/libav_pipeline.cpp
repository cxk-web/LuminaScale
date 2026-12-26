#include "internal.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <exception>
#include <mutex>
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

#if defined(_WIN32) && defined(LUMINA_HAS_LIBAV_HEADERS) && LUMINA_HAS_LIBAV_HEADERS
#if defined(_MSC_VER)
#pragma warning(push)
#pragma warning(disable : 4819)
#endif
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/dict.h>
#include <libavutil/error.h>
#include <libavutil/frame.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/log.h>
#include <libavutil/mathematics.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libavutil/pixfmt.h>
#include <libswscale/swscale.h>
}
#if defined(_MSC_VER)
#pragma warning(pop)
#endif

namespace {

struct LibavApi {
    // avutil
    void (*av_log_set_level)(int) = nullptr;
    AVFrame* (*av_frame_alloc)(void) = nullptr;
    void (*av_frame_free)(AVFrame**) = nullptr;
    void (*av_frame_unref)(AVFrame*) = nullptr;
    int (*av_frame_get_buffer)(AVFrame*, int) = nullptr;
    int (*av_frame_make_writable)(AVFrame*) = nullptr;
    AVBufferRef* (*av_buffer_ref)(const AVBufferRef*) = nullptr;
    void (*av_buffer_unref)(AVBufferRef**) = nullptr;
    int (*av_hwdevice_ctx_create)(AVBufferRef**, enum AVHWDeviceType, const char*, AVDictionary*, int) = nullptr;
    int (*av_hwframe_transfer_data)(AVFrame*, const AVFrame*, int) = nullptr;
    int (*av_dict_set)(AVDictionary**, const char*, const char*, int) = nullptr;
    void (*av_dict_free)(AVDictionary**) = nullptr;
    int (*av_opt_set)(void*, const char*, const char*, int) = nullptr;
    int (*av_strerror)(int, char*, size_t) = nullptr;
    int64_t (*av_rescale_q)(int64_t, AVRational, AVRational) = nullptr;

    // swscale
    struct SwsContext* (*sws_getContext)(
        int, int, enum AVPixelFormat, int, int, enum AVPixelFormat,
        int, SwsFilter*, SwsFilter*, const double*) = nullptr;
    int (*sws_scale)(
        struct SwsContext*, const uint8_t* const*, const int*, int, int,
        uint8_t* const*, const int*) = nullptr;
    void (*sws_freeContext)(struct SwsContext*) = nullptr;

    // avcodec
    const AVCodec* (*avcodec_find_decoder)(enum AVCodecID) = nullptr;
    const AVCodec* (*avcodec_find_encoder_by_name)(const char*) = nullptr;
    const AVCodecHWConfig* (*avcodec_get_hw_config)(const AVCodec*, int) = nullptr;
    AVCodecContext* (*avcodec_alloc_context3)(const AVCodec*) = nullptr;
    void (*avcodec_free_context)(AVCodecContext**) = nullptr;
    int (*avcodec_parameters_to_context)(AVCodecContext*, const AVCodecParameters*) = nullptr;
    int (*avcodec_parameters_from_context)(AVCodecParameters*, const AVCodecContext*) = nullptr;
    int (*avcodec_parameters_copy)(AVCodecParameters*, const AVCodecParameters*) = nullptr;
    int (*avcodec_open2)(AVCodecContext*, const AVCodec*, AVDictionary**) = nullptr;
    int (*avcodec_send_packet)(AVCodecContext*, const AVPacket*) = nullptr;
    int (*avcodec_receive_frame)(AVCodecContext*, AVFrame*) = nullptr;
    int (*avcodec_send_frame)(AVCodecContext*, const AVFrame*) = nullptr;
    int (*avcodec_receive_packet)(AVCodecContext*, AVPacket*) = nullptr;
    void (*avcodec_flush_buffers)(AVCodecContext*) = nullptr;
    AVPacket* (*av_packet_alloc)(void) = nullptr;
    void (*av_packet_free)(AVPacket**) = nullptr;
    void (*av_packet_unref)(AVPacket*) = nullptr;
    void (*av_packet_rescale_ts)(AVPacket*, AVRational, AVRational) = nullptr;

    // avformat
    int (*avformat_open_input)(AVFormatContext**, const char*, const AVInputFormat*, AVDictionary**) = nullptr;
    void (*avformat_close_input)(AVFormatContext**) = nullptr;
    int (*avformat_find_stream_info)(AVFormatContext*, AVDictionary**) = nullptr;
    int (*av_find_best_stream)(AVFormatContext*, enum AVMediaType, int, int, const AVCodec**, int) = nullptr;
    int (*av_read_frame)(AVFormatContext*, AVPacket*) = nullptr;
    int (*av_seek_frame)(AVFormatContext*, int, int64_t, int) = nullptr;
    int (*avformat_alloc_output_context2)(AVFormatContext**, const AVOutputFormat*, const char*, const char*) = nullptr;
    void (*avformat_free_context)(AVFormatContext*) = nullptr;
    AVStream* (*avformat_new_stream)(AVFormatContext*, const AVCodec*) = nullptr;
    int (*avio_open)(AVIOContext**, const char*, int) = nullptr;
    int (*avio_closep)(AVIOContext**) = nullptr;
    int (*avformat_write_header)(AVFormatContext*, AVDictionary**) = nullptr;
    int (*av_interleaved_write_frame)(AVFormatContext*, AVPacket*) = nullptr;
    int (*av_write_trailer)(AVFormatContext*) = nullptr;
};

struct LibavGlobals {
    std::mutex mutex;
    std::string runtime_dir;
    bool load_attempted = false;
    bool available = false;
    HMODULE mod_avutil = nullptr;
    HMODULE mod_swscale = nullptr;
    HMODULE mod_avcodec = nullptr;
    HMODULE mod_avformat = nullptr;
    LibavApi fn{};
    LuminaLibavInfo info{};
};

LibavGlobals g_libav;

static std::wstring utf8_to_wide_av(const std::string& s) {
    if (s.empty()) return std::wstring();
    const int n = MultiByteToWideChar(
        CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), nullptr, 0);
    if (n <= 0) return std::wstring();
    std::wstring w(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(
        CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), w.data(), n);
    return w;
}

template <typename FnPtr>
static bool load_sym(HMODULE mod, const char* name, FnPtr& out) {
    out = reinterpret_cast<FnPtr>(GetProcAddress(mod, name));
    return out != nullptr;
}

static HMODULE load_dll_in_dir(const std::wstring& dir, const std::wstring& dll_name) {
    const std::wstring sep = (!dir.empty() && dir.back() != L'\\' && dir.back() != L'/') ? L"\\" : L"";
    const std::wstring full = dir.empty() ? dll_name : (dir + sep + dll_name);
    if (!dir.empty() && GetFileAttributesW(full.c_str()) == INVALID_FILE_ATTRIBUTES) {
        return nullptr;
    }
    HMODULE m = LoadLibraryExW(
        full.c_str(), nullptr,
        LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    if (!m) m = LoadLibraryW(full.c_str());
    return m;
}

static std::string av_err_string(const LibavApi& fn, int errnum) {
    char buf[128] = {};
    if (fn.av_strerror) {
        fn.av_strerror(errnum, buf, sizeof(buf));
        return std::string(buf);
    }
    std::snprintf(buf, sizeof(buf), "AVERROR(%d)", errnum);
    return std::string(buf);
}

static bool ensure_libav_loaded_locked() {
    if (g_libav.available) return true;
    if (g_libav.load_attempted) return false;
    g_libav.load_attempted = true;

    const std::wstring avutil_dll = L"avutil-" + std::to_wstring(LIBAVUTIL_VERSION_MAJOR) + L".dll";
    const std::wstring swscale_dll = L"swscale-" + std::to_wstring(LIBSWSCALE_VERSION_MAJOR) + L".dll";
    const std::wstring avcodec_dll = L"avcodec-" + std::to_wstring(LIBAVCODEC_VERSION_MAJOR) + L".dll";
    const std::wstring avformat_dll = L"avformat-" + std::to_wstring(LIBAVFORMAT_VERSION_MAJOR) + L".dll";

    std::vector<std::wstring> dirs;
    if (!g_libav.runtime_dir.empty()) {
        dirs.push_back(utf8_to_wide_av(g_libav.runtime_dir));
    }
    wchar_t mod_buf[MAX_PATH] = {};
    HMODULE self_mod = nullptr;
    if (GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            reinterpret_cast<LPCWSTR>(&ensure_libav_loaded_locked),
            &self_mod) &&
        GetModuleFileNameW(self_mod, mod_buf, MAX_PATH) > 0) {
        std::wstring self_dir(mod_buf);
        const size_t slash = self_dir.find_last_of(L"\\/");
        if (slash != std::wstring::npos) {
            self_dir.resize(slash);
            dirs.push_back(self_dir);
            dirs.push_back(self_dir + L"\\models_cache\\.runtimes\\ffmpeg-shared");
        }
    }
    wchar_t cwd_buf[MAX_PATH] = {};
    if (GetCurrentDirectoryW(MAX_PATH, cwd_buf) > 0) {
        dirs.push_back(std::wstring(cwd_buf) + L"\\models_cache\\.runtimes\\ffmpeg-shared");
    }
    dirs.push_back(L""); // PATH fallback

    HMODULE m_util = nullptr, m_sws = nullptr, m_cod = nullptr, m_fmt = nullptr;
    for (const auto& d : dirs) {
        m_util = load_dll_in_dir(d, avutil_dll);
        if (!m_util) continue;
        m_sws = load_dll_in_dir(d, swscale_dll);
        m_cod = load_dll_in_dir(d, avcodec_dll);
        m_fmt = load_dll_in_dir(d, avformat_dll);
        if (m_sws && m_cod && m_fmt) break;
        if (m_fmt) FreeLibrary(m_fmt);
        if (m_cod) FreeLibrary(m_cod);
        if (m_sws) FreeLibrary(m_sws);
        FreeLibrary(m_util);
        m_util = m_sws = m_cod = m_fmt = nullptr;
    }
    if (!m_util || !m_sws || !m_cod || !m_fmt) {
        return false;
    }

    LibavApi fn{};
    const bool ok =
        load_sym(m_util, "av_log_set_level", fn.av_log_set_level) &&
        load_sym(m_util, "av_frame_alloc", fn.av_frame_alloc) &&
        load_sym(m_util, "av_frame_free", fn.av_frame_free) &&
        load_sym(m_util, "av_frame_unref", fn.av_frame_unref) &&
        load_sym(m_util, "av_frame_get_buffer", fn.av_frame_get_buffer) &&
        load_sym(m_util, "av_frame_make_writable", fn.av_frame_make_writable) &&
        load_sym(m_util, "av_buffer_ref", fn.av_buffer_ref) &&
        load_sym(m_util, "av_buffer_unref", fn.av_buffer_unref) &&
        load_sym(m_util, "av_hwdevice_ctx_create", fn.av_hwdevice_ctx_create) &&
        load_sym(m_util, "av_hwframe_transfer_data", fn.av_hwframe_transfer_data) &&
        load_sym(m_util, "av_dict_set", fn.av_dict_set) &&
        load_sym(m_util, "av_dict_free", fn.av_dict_free) &&
        load_sym(m_util, "av_opt_set", fn.av_opt_set) &&
        load_sym(m_util, "av_strerror", fn.av_strerror) &&
        load_sym(m_util, "av_rescale_q", fn.av_rescale_q) &&
        load_sym(m_sws, "sws_getContext", fn.sws_getContext) &&
        load_sym(m_sws, "sws_scale", fn.sws_scale) &&
        load_sym(m_sws, "sws_freeContext", fn.sws_freeContext) &&
        load_sym(m_cod, "avcodec_find_decoder", fn.avcodec_find_decoder) &&
        load_sym(m_cod, "avcodec_find_encoder_by_name", fn.avcodec_find_encoder_by_name) &&
        load_sym(m_cod, "avcodec_get_hw_config", fn.avcodec_get_hw_config) &&
        load_sym(m_cod, "avcodec_alloc_context3", fn.avcodec_alloc_context3) &&
        load_sym(m_cod, "avcodec_free_context", fn.avcodec_free_context) &&
        load_sym(m_cod, "avcodec_parameters_to_context", fn.avcodec_parameters_to_context) &&
        load_sym(m_cod, "avcodec_parameters_from_context", fn.avcodec_parameters_from_context) &&
        load_sym(m_cod, "avcodec_parameters_copy", fn.avcodec_parameters_copy) &&
        load_sym(m_cod, "avcodec_open2", fn.avcodec_open2) &&
        load_sym(m_cod, "avcodec_send_packet", fn.avcodec_send_packet) &&
        load_sym(m_cod, "avcodec_receive_frame", fn.avcodec_receive_frame) &&
        load_sym(m_cod, "avcodec_send_frame", fn.avcodec_send_frame) &&
        load_sym(m_cod, "avcodec_receive_packet", fn.avcodec_receive_packet) &&
        load_sym(m_cod, "avcodec_flush_buffers", fn.avcodec_flush_buffers) &&
        load_sym(m_cod, "av_packet_alloc", fn.av_packet_alloc) &&
        load_sym(m_cod, "av_packet_free", fn.av_packet_free) &&
        load_sym(m_cod, "av_packet_unref", fn.av_packet_unref) &&
        load_sym(m_cod, "av_packet_rescale_ts", fn.av_packet_rescale_ts) &&
        load_sym(m_fmt, "avformat_open_input", fn.avformat_open_input) &&
        load_sym(m_fmt, "avformat_close_input", fn.avformat_close_input) &&
        load_sym(m_fmt, "avformat_find_stream_info", fn.avformat_find_stream_info) &&
        load_sym(m_fmt, "av_find_best_stream", fn.av_find_best_stream) &&
        load_sym(m_fmt, "av_read_frame", fn.av_read_frame) &&
        load_sym(m_fmt, "av_seek_frame", fn.av_seek_frame) &&
        load_sym(m_fmt, "avformat_alloc_output_context2", fn.avformat_alloc_output_context2) &&
        load_sym(m_fmt, "avformat_free_context", fn.avformat_free_context) &&
        load_sym(m_fmt, "avformat_new_stream", fn.avformat_new_stream) &&
        load_sym(m_fmt, "avio_open", fn.avio_open) &&
        load_sym(m_fmt, "avio_closep", fn.avio_closep) &&
        load_sym(m_fmt, "avformat_write_header", fn.avformat_write_header) &&
        load_sym(m_fmt, "av_interleaved_write_frame", fn.av_interleaved_write_frame) &&
        load_sym(m_fmt, "av_write_trailer", fn.av_write_trailer);

    if (!ok) {
        FreeLibrary(m_fmt);
        FreeLibrary(m_cod);
        FreeLibrary(m_sws);
        FreeLibrary(m_util);
        return false;
    }

    fn.av_log_set_level(AV_LOG_ERROR);

    g_libav.mod_avutil = m_util;
    g_libav.mod_swscale = m_sws;
    g_libav.mod_avcodec = m_cod;
    g_libav.mod_avformat = m_fmt;
    g_libav.fn = fn;

    std::memset(&g_libav.info, 0, sizeof(g_libav.info));
    g_libav.info.runtime_available = 1;
    std::snprintf(
        g_libav.info.version, sizeof(g_libav.info.version),
        "avcodec %d / avformat %d",
        LIBAVCODEC_VERSION_MAJOR, LIBAVFORMAT_VERSION_MAJOR);

    // Probe HW decode devices cleanly
    AVBufferRef* test_dev = nullptr;
    if (fn.av_hwdevice_ctx_create(&test_dev, AV_HWDEVICE_TYPE_CUDA, nullptr, nullptr, 0) == 0 && test_dev) {
        g_libav.info.has_cuda_hwaccel = 1;
        fn.av_buffer_unref(&test_dev);
    }
    test_dev = nullptr;
    if (fn.av_hwdevice_ctx_create(&test_dev, AV_HWDEVICE_TYPE_D3D11VA, nullptr, nullptr, 0) == 0 && test_dev) {
        g_libav.info.has_d3d11va_hwaccel = 1;
        fn.av_buffer_unref(&test_dev);
    }
    g_libav.info.has_nvenc_h264 = fn.avcodec_find_encoder_by_name("h264_nvenc") != nullptr ? 1 : 0;
    g_libav.info.has_nvenc_hevc = fn.avcodec_find_encoder_by_name("hevc_nvenc") != nullptr ? 1 : 0;
    g_libav.info.has_nvenc_av1 = fn.avcodec_find_encoder_by_name("av1_nvenc") != nullptr ? 1 : 0;
    g_libav.available = true;
    return true;
}

// Callback used by libavcodec HW decode to prefer the configured hardware pixel format
static enum AVPixelFormat lumina_hw_get_format(AVCodecContext* ctx, const enum AVPixelFormat* pix_fmts) {
    const auto wanted = static_cast<enum AVPixelFormat>(reinterpret_cast<intptr_t>(ctx->opaque));
    for (const enum AVPixelFormat* p = pix_fmts; *p != AV_PIX_FMT_NONE; ++p) {
        if (*p == wanted) return *p;
    }
    return pix_fmts[0];
}

// Exact mirror of Dart OutputTimeline for zero-drift integer-indexed RIFE scheduling
struct NativeOutputTimeline {
    double source = 24.0;
    double target = 24.0;
    int64_t next = 1;
    int64_t previous = 0;

    bool interpolate() const { return target > source + 0.25; }

    struct Step {
        std::vector<float> times;
        bool copy_current = true;
    };

    Step advance(int64_t current) {
        Step step;
        constexpr double kEps = 1e-8;
        auto pos = [&]() { return static_cast<double>(next) * source / target; };
        while (pos() < static_cast<double>(current) - kEps) {
            const double t = (pos() - static_cast<double>(previous)) /
                             static_cast<double>(current - previous);
            step.times.push_back(static_cast<float>(std::clamp(t, 0.0, 1.0)));
            ++next;
        }
        step.copy_current = std::fabs(pos() - static_cast<double>(current)) <= kEps;
        if (step.copy_current) ++next;
        previous = current;
        return step;
    }

    int64_t tail_copies(int64_t count) const {
        const int64_t expected = static_cast<int64_t>(std::llround(
            static_cast<double>(count) * target / source));
        return std::max<int64_t>(0, expected - next);
    }
};

// Pack contiguous NV12 or P010LE buffer into an AVFrame (honoring linesize stride)
static void copy_yuv_to_avframe(
    const uint8_t* yuv_buf,
    int32_t w,
    int32_t h,
    bool is_10bit,
    AVFrame* frame
) {
    const int32_t y_row_bytes = is_10bit ? (w * 2) : w;
    const int32_t uv_h = h / 2;
    const uint8_t* y_src = yuv_buf;
    const uint8_t* uv_src = yuv_buf + static_cast<size_t>(y_row_bytes) * h;

    if (frame->format == AV_PIX_FMT_NV12 || frame->format == AV_PIX_FMT_P010LE) {
        for (int32_t y = 0; y < h; ++y) {
            std::memcpy(
                frame->data[0] + static_cast<size_t>(y) * frame->linesize[0],
                y_src + static_cast<size_t>(y) * y_row_bytes,
                static_cast<size_t>(y_row_bytes));
        }
        for (int32_t y = 0; y < uv_h; ++y) {
            std::memcpy(
                frame->data[1] + static_cast<size_t>(y) * frame->linesize[1],
                uv_src + static_cast<size_t>(y) * y_row_bytes,
                static_cast<size_t>(y_row_bytes));
        }
    } else if (frame->format == AV_PIX_FMT_YUV420P) {
        for (int32_t y = 0; y < h; ++y) {
            std::memcpy(
                frame->data[0] + static_cast<size_t>(y) * frame->linesize[0],
                y_src + static_cast<size_t>(y) * w,
                static_cast<size_t>(w));
        }
        const int32_t half_w = w / 2;
        #pragma omp parallel for schedule(static)
        for (int32_t y = 0; y < uv_h; ++y) {
            const uint8_t* src_uv = uv_src + static_cast<size_t>(y) * w;
            uint8_t* u_dst = frame->data[1] + static_cast<size_t>(y) * frame->linesize[1];
            uint8_t* v_dst = frame->data[2] + static_cast<size_t>(y) * frame->linesize[2];
            for (int32_t x = 0; x < half_w; ++x) {
                u_dst[x] = src_uv[x * 2 + 0];
                v_dst[x] = src_uv[x * 2 + 1];
            }
        }
    } else if (frame->format == AV_PIX_FMT_YUV420P10LE) {
        // P010LE stores 10-bit values left-aligned in 16-bit (<< 6); YUV420P10LE stores right-aligned (0..1023)
        #pragma omp parallel for schedule(static)
        for (int32_t y = 0; y < h; ++y) {
            const auto* sy = reinterpret_cast<const uint16_t*>(y_src + static_cast<size_t>(y) * w * 2);
            auto* dy = reinterpret_cast<uint16_t*>(frame->data[0] + static_cast<size_t>(y) * frame->linesize[0]);
            for (int32_t x = 0; x < w; ++x) dy[x] = static_cast<uint16_t>(sy[x] >> 6);
        }
        const int32_t half_w = w / 2;
        #pragma omp parallel for schedule(static)
        for (int32_t y = 0; y < uv_h; ++y) {
            const auto* suv = reinterpret_cast<const uint16_t*>(uv_src + static_cast<size_t>(y) * w * 2);
            auto* du = reinterpret_cast<uint16_t*>(frame->data[1] + static_cast<size_t>(y) * frame->linesize[1]);
            auto* dv = reinterpret_cast<uint16_t*>(frame->data[2] + static_cast<size_t>(y) * frame->linesize[2]);
            for (int32_t x = 0; x < half_w; ++x) {
                du[x] = static_cast<uint16_t>(suv[x * 2 + 0] >> 6);
                dv[x] = static_cast<uint16_t>(suv[x * 2 + 1] >> 6);
            }
        }
    }
}

static void configure_color_metadata(
    AVCodecContext* ctx,
    int32_t color_matrix,
    bool output_10bit,
    bool compatibility_mode
) {
    ctx->color_range = AVCOL_RANGE_MPEG;
    if (compatibility_mode || color_matrix == 1) {
        ctx->colorspace = AVCOL_SPC_BT709;
        ctx->color_primaries = AVCOL_PRI_BT709;
        ctx->color_trc = AVCOL_TRC_BT709;
    } else if (color_matrix == 2) {
        ctx->colorspace = AVCOL_SPC_BT2020_NCL;
        ctx->color_primaries = AVCOL_PRI_BT2020;
        ctx->color_trc = output_10bit ? AVCOL_TRC_BT2020_10 : AVCOL_TRC_BT709;
    } else {
        ctx->colorspace = AVCOL_SPC_SMPTE170M;
        ctx->color_primaries = AVCOL_PRI_SMPTE170M;
        ctx->color_trc = AVCOL_TRC_SMPTE170M;
    }
}

} // namespace
#endif // _WIN32 && LUMINA_HAS_LIBAV_HEADERS

static void report_libav_error(const char* msg) noexcept {
    try {
        lumina::set_last_error(msg);
    } catch (...) {
    }
}

extern "C" {

LUMINA_API int32_t lumina_libav_set_runtime_dir(const char* utf8_dir) try {
#if defined(_WIN32) && defined(LUMINA_HAS_LIBAV_HEADERS) && LUMINA_HAS_LIBAV_HEADERS
    std::lock_guard<std::mutex> lock(g_libav.mutex);
    const std::string next = utf8_dir ? std::string(utf8_dir) : std::string();
    if (g_libav.runtime_dir != next) {
        g_libav.runtime_dir = next;
        if (!g_libav.available) {
            g_libav.load_attempted = false;
        }
    }
    return 0;
#else
    (void)utf8_dir;
    return 0;
#endif
} catch (const std::exception& e) {
    report_libav_error(e.what());
    return -11;
} catch (...) {
    report_libav_error("Unexpected exception in lumina_libav_set_runtime_dir");
    return -11;
}

LUMINA_API int32_t lumina_libav_probe(LuminaLibavInfo* out_info) try {
    if (!out_info) {
        lumina::set_last_error("Invalid null out_info in lumina_libav_probe");
        return -1;
    }
    std::memset(out_info, 0, sizeof(LuminaLibavInfo));
#if defined(_WIN32) && defined(LUMINA_HAS_LIBAV_HEADERS) && LUMINA_HAS_LIBAV_HEADERS
    std::lock_guard<std::mutex> lock(g_libav.mutex);
    if (!ensure_libav_loaded_locked()) {
        return 0;
    }
    *out_info = g_libav.info;
    return 0;
#else
    return 0;
#endif
} catch (const std::exception& e) {
    report_libav_error(e.what());
    return -11;
} catch (...) {
    report_libav_error("Unexpected exception in lumina_libav_probe");
    return -11;
}

LUMINA_API int32_t lumina_libav_process_video(
    LuminaEngine* engine,
    const LuminaLibavVideoJob* job,
    volatile int32_t* cancel_flag,
    LuminaLibavProgressCb progress_cb,
    void* user_data,
    LuminaLibavVideoResult* out_result
) try {
    if (!engine || !job || !job->src_path || !job->dst_path ||
        job->src_path[0] == '\0' || job->dst_path[0] == '\0') {
        lumina::set_last_error("Invalid arguments to lumina_libav_process_video");
        return -1;
    }
    if (out_result) {
        std::memset(out_result, 0, sizeof(LuminaLibavVideoResult));
    }
#if defined(_WIN32) && defined(LUMINA_HAS_LIBAV_HEADERS) && LUMINA_HAS_LIBAV_HEADERS
    LibavApi fn{};
    {
        std::lock_guard<std::mutex> lock(g_libav.mutex);
        if (!ensure_libav_loaded_locked()) {
            lumina::set_last_error("Optional FFmpeg libav shared DLLs not found");
            return -2;
        }
        fn = g_libav.fn;
    }

    const auto t_start = std::chrono::steady_clock::now();
    auto is_cancelled = [&]() -> bool {
        return cancel_flag != nullptr && (*cancel_flag != 0);
    };

    AVFormatContext* in_fmt = nullptr;
    AVFormatContext* out_fmt = nullptr;
    AVCodecContext* dec_ctx = nullptr;
    AVCodecContext* enc_ctx = nullptr;
    AVBufferRef* hw_dev_ctx = nullptr;
    SwsContext* dec_sws = nullptr;
    int32_t sws_src_w = 0, sws_src_h = 0;
    enum AVPixelFormat sws_src_fmt = AV_PIX_FMT_NONE;

    AVPacket* in_pkt = fn.av_packet_alloc();
    AVPacket* enc_pkt = fn.av_packet_alloc();
    AVFrame* dec_frame = fn.av_frame_alloc();
    AVFrame* sw_frame = fn.av_frame_alloc();
    AVFrame* enc_frame = fn.av_frame_alloc();

    auto cleanup = [&]() {
        if (dec_sws) { fn.sws_freeContext(dec_sws); dec_sws = nullptr; }
        if (enc_frame) fn.av_frame_free(&enc_frame);
        if (sw_frame) fn.av_frame_free(&sw_frame);
        if (dec_frame) fn.av_frame_free(&dec_frame);
        if (enc_pkt) fn.av_packet_free(&enc_pkt);
        if (in_pkt) fn.av_packet_free(&in_pkt);
        if (enc_ctx) fn.avcodec_free_context(&enc_ctx);
        if (dec_ctx) fn.avcodec_free_context(&dec_ctx);
        if (hw_dev_ctx) fn.av_buffer_unref(&hw_dev_ctx);
        if (out_fmt) {
            if (out_fmt->oformat && !(out_fmt->oformat->flags & AVFMT_NOFILE) && out_fmt->pb) {
                fn.avio_closep(&out_fmt->pb);
            }
            fn.avformat_free_context(out_fmt);
            out_fmt = nullptr;
        }
        if (in_fmt) fn.avformat_close_input(&in_fmt);
    };

    if (!in_pkt || !enc_pkt || !dec_frame || !sw_frame || !enc_frame) {
        cleanup();
        lumina::set_last_error("Failed to allocate libav frames/packets");
        return -10;
    }

    // 1. Open input container & locate video (+ optional audio) streams
    int rc = fn.avformat_open_input(&in_fmt, job->src_path, nullptr, nullptr);
    if (rc < 0) {
        cleanup();
        lumina::set_last_error("libav open input failed: " + av_err_string(fn, rc));
        return -3;
    }
    rc = fn.avformat_find_stream_info(in_fmt, nullptr);
    if (rc < 0) {
        cleanup();
        lumina::set_last_error("libav find_stream_info failed: " + av_err_string(fn, rc));
        return -3;
    }

    const AVCodec* decoder = nullptr;
    const int video_idx = fn.av_find_best_stream(in_fmt, AVMEDIA_TYPE_VIDEO, -1, -1, &decoder, 0);
    if (video_idx < 0 || !decoder) {
        cleanup();
        lumina::set_last_error("No decodable video stream found");
        return -4;
    }
    AVStream* in_vstream = in_fmt->streams[video_idx];
    const int audio_idx = (job->keep_audio && job->segment_start_sec <= 0.0005 && job->segment_frame_limit <= 0)
        ? fn.av_find_best_stream(in_fmt, AVMEDIA_TYPE_AUDIO, -1, video_idx, nullptr, 0)
        : -1;

    // 2. Configure decoder with CUDA -> D3D11VA hardware acceleration (auto SW fallback)
    dec_ctx = fn.avcodec_alloc_context3(decoder);
    if (!dec_ctx) {
        cleanup();
        lumina::set_last_error("Failed to allocate decoder context");
        return -4;
    }
    rc = fn.avcodec_parameters_to_context(dec_ctx, in_vstream->codecpar);
    if (rc < 0) {
        cleanup();
        lumina::set_last_error("avcodec_parameters_to_context failed: " + av_err_string(fn, rc));
        return -4;
    }

    int32_t used_hw_dec = 0; // 0=sw, 1=CUDA, 2=D3D11VA
    enum AVPixelFormat hw_pix_fmt = AV_PIX_FMT_NONE;
    if (job->prefer_hw_decode) {
        const enum AVHWDeviceType try_types[2] = {AV_HWDEVICE_TYPE_CUDA, AV_HWDEVICE_TYPE_D3D11VA};
        for (int ti = 0; ti < 2 && used_hw_dec == 0; ++ti) {
            const enum AVHWDeviceType dev_type = try_types[ti];
            for (int cfg_i = 0; ; ++cfg_i) {
                const AVCodecHWConfig* cfg = fn.avcodec_get_hw_config(decoder, cfg_i);
                if (!cfg) break;
                if ((cfg->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) &&
                    cfg->device_type == dev_type) {
                    AVBufferRef* dev = nullptr;
                    if (fn.av_hwdevice_ctx_create(&dev, dev_type, nullptr, nullptr, 0) == 0 && dev) {
                        hw_dev_ctx = dev;
                        dec_ctx->hw_device_ctx = fn.av_buffer_ref(hw_dev_ctx);
                        hw_pix_fmt = cfg->pix_fmt;
                        dec_ctx->opaque = reinterpret_cast<void*>(static_cast<intptr_t>(hw_pix_fmt));
                        dec_ctx->get_format = &lumina_hw_get_format;
                        used_hw_dec = (dev_type == AV_HWDEVICE_TYPE_CUDA) ? 1 : 2;
                        break;
                    }
                }
            }
        }
    }
    if (used_hw_dec == 0) {
        dec_ctx->thread_count = 0;
    }
    rc = fn.avcodec_open2(dec_ctx, decoder, nullptr);
    if (rc < 0 && used_hw_dec != 0) {
        // Transparent retry on software decoder if HW init fails for this profile
        fn.avcodec_free_context(&dec_ctx);
        if (hw_dev_ctx) fn.av_buffer_unref(&hw_dev_ctx);
        used_hw_dec = 0;
        hw_pix_fmt = AV_PIX_FMT_NONE;
        dec_ctx = fn.avcodec_alloc_context3(decoder);
        fn.avcodec_parameters_to_context(dec_ctx, in_vstream->codecpar);
        dec_ctx->thread_count = 0;
        rc = fn.avcodec_open2(dec_ctx, decoder, nullptr);
    }
    if (rc < 0) {
        cleanup();
        lumina::set_last_error("avcodec_open2 decoder failed: " + av_err_string(fn, rc));
        return -4;
    }

    const int32_t src_w = (dec_ctx->width / 2) * 2;
    const int32_t src_h = (dec_ctx->height / 2) * 2;
    const int32_t scale = std::clamp(job->target_scale, 1, 4);
    const int32_t out_w = ((src_w * scale) / 2) * 2;
    const int32_t out_h = ((src_h * scale) / 2) * 2;
    if (src_w <= 0 || src_h <= 0 || out_w <= 0 || out_h <= 0 ||
        out_w > 16384 || out_h > 16384) {
        cleanup();
        lumina::set_last_error("Invalid video dimensions in libav pipeline");
        return -5;
    }

    double src_fps = job->src_fps > 0.1 ? job->src_fps : 24.0;
    if (in_vstream->avg_frame_rate.num > 0 && in_vstream->avg_frame_rate.den > 0) {
        const double r = static_cast<double>(in_vstream->avg_frame_rate.num) /
                         static_cast<double>(in_vstream->avg_frame_rate.den);
        if (r > 1.0 && r <= 240.0) src_fps = r;
    } else if (in_vstream->r_frame_rate.num > 0 && in_vstream->r_frame_rate.den > 0) {
        const double r = static_cast<double>(in_vstream->r_frame_rate.num) /
                         static_cast<double>(in_vstream->r_frame_rate.den);
        if (r > 1.0 && r <= 240.0) src_fps = r;
    }
    const double target_fps = (job->target_fps > src_fps + 0.25) ? job->target_fps : src_fps;
    NativeOutputTimeline timeline{src_fps, target_fps};

    int64_t est_src_frames = job->segment_frame_limit > 0 ? job->segment_frame_limit : 0;
    if (est_src_frames <= 0) {
        if (in_vstream->nb_frames > 0) {
            est_src_frames = in_vstream->nb_frames;
        } else if (in_fmt->duration > 0) {
            est_src_frames = static_cast<int64_t>(
                (static_cast<double>(in_fmt->duration) / AV_TIME_BASE) * src_fps);
        } else {
            est_src_frames = 120;
        }
    }

    // 3. Open output container & configure NVENC (or SW fallback) encoder
    rc = fn.avformat_alloc_output_context2(&out_fmt, nullptr, nullptr, job->dst_path);
    if (rc < 0 || !out_fmt) {
        cleanup();
        lumina::set_last_error("avformat_alloc_output_context2 failed: " + av_err_string(fn, rc));
        return -5;
    }

    const bool compat = (job->compatibility_mode != 0);
    const int32_t eff_codec = compat ? 0 : std::clamp(job->codec_id, 0, 2);
    const bool want_10bit = !compat && (job->output_10bit != 0) && (eff_codec != 0);

    std::vector<std::pair<const char*, bool>> enc_candidates;
    if (eff_codec == 1) {
        if (job->prefer_hw_encode) enc_candidates.push_back({"hevc_nvenc", true});
        enc_candidates.push_back({"libx265", false});
        enc_candidates.push_back({"libx264", false});
    } else if (eff_codec == 2) {
        if (job->prefer_hw_encode) enc_candidates.push_back({"av1_nvenc", true});
        enc_candidates.push_back({"libsvtav1", false});
        enc_candidates.push_back({"libx264", false});
    } else {
        if (job->prefer_hw_encode) enc_candidates.push_back({"h264_nvenc", true});
        enc_candidates.push_back({"libx264", false});
    }

    const AVCodec* encoder = nullptr;
    bool used_hw_enc = false;
    bool enc_is_10bit = false;
    std::string enc_name;

    const int32_t fps_num = static_cast<int32_t>(std::llround(target_fps * 1000.0));
    const int32_t fps_den = 1000;
    const int32_t crf_val = std::clamp(job->crf > 0 ? job->crf : 18, 10, 36);

    for (const auto& cand : enc_candidates) {
        const AVCodec* c = fn.avcodec_find_encoder_by_name(cand.first);
        if (!c) continue;
        AVCodecContext* ctx = fn.avcodec_alloc_context3(c);
        if (!ctx) continue;

        ctx->width = out_w;
        ctx->height = out_h;
        ctx->time_base = AVRational{fps_den, fps_num};
        ctx->framerate = AVRational{fps_num, fps_den};
        ctx->gop_size = std::max(24, static_cast<int32_t>(std::llround(target_fps * 2.0)));
        ctx->max_b_frames = cand.second ? 2 : 2;
        if (out_fmt->oformat->flags & AVFMT_GLOBALHEADER) {
            ctx->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
        }

        const bool use_10b_here = want_10bit && (std::strcmp(cand.first, "libx264") != 0 &&
            std::strcmp(cand.first, "h264_nvenc") != 0);
        if (cand.second) {
            ctx->pix_fmt = use_10b_here ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12;
        } else {
            ctx->pix_fmt = use_10b_here ? AV_PIX_FMT_YUV420P10LE : AV_PIX_FMT_YUV420P;
        }

        configure_color_metadata(ctx, job->color_matrix, use_10b_here, compat);

        AVDictionary* enc_opts = nullptr;
        if (cand.second) {
            fn.av_dict_set(&enc_opts, "preset", "p5", 0);
            fn.av_dict_set(&enc_opts, "tune", "hq", 0);
            if (job->bitrate_kbps > 0) {
                ctx->bit_rate = static_cast<int64_t>(job->bitrate_kbps) * 1000;
                fn.av_dict_set(&enc_opts, "rc", "vbr", 0);
            } else {
                fn.av_dict_set(&enc_opts, "rc", "vbr", 0);
                fn.av_dict_set(&enc_opts, "cq", std::to_string(crf_val).c_str(), 0);
                ctx->bit_rate = 0;
            }
            if (compat && std::strcmp(cand.first, "h264_nvenc") == 0) {
                fn.av_dict_set(&enc_opts, "profile", "high", 0);
                fn.av_dict_set(&enc_opts, "level", "4.2", 0);
            } else if (use_10b_here && std::strcmp(cand.first, "hevc_nvenc") == 0) {
                fn.av_dict_set(&enc_opts, "profile", "main10", 0);
            }
        } else {
            ctx->thread_count = 0;
            if (job->bitrate_kbps > 0) {
                ctx->bit_rate = static_cast<int64_t>(job->bitrate_kbps) * 1000;
            } else {
                fn.av_dict_set(&enc_opts, "crf", std::to_string(crf_val).c_str(), 0);
            }
            if (std::strcmp(cand.first, "libx264") == 0) {
                fn.av_dict_set(&enc_opts, "preset", "medium", 0);
                if (compat) {
                    fn.av_dict_set(&enc_opts, "profile", "high", 0);
                    fn.av_dict_set(&enc_opts, "level", "4.2", 0);
                }
            } else if (std::strcmp(cand.first, "libx265") == 0) {
                fn.av_dict_set(&enc_opts, "preset", "medium", 0);
                fn.av_dict_set(&enc_opts, "log-level", "error", 0);
            }
        }

        const int open_rc = fn.avcodec_open2(ctx, c, &enc_opts);
        fn.av_dict_free(&enc_opts);
        if (open_rc == 0) {
            encoder = c;
            enc_ctx = ctx;
            used_hw_enc = cand.second;
            enc_is_10bit = use_10b_here;
            enc_name = cand.first;
            break;
        }
        fn.avcodec_free_context(&ctx);
    }

    if (!enc_ctx || !encoder) {
        cleanup();
        lumina::set_last_error("Failed to open any libav video encoder");
        return -6;
    }

    AVStream* out_vstream = fn.avformat_new_stream(out_fmt, nullptr);
    if (!out_vstream) {
        cleanup();
        lumina::set_last_error("Failed to allocate output video stream");
        return -6;
    }
    out_vstream->time_base = enc_ctx->time_base;
    out_vstream->avg_frame_rate = enc_ctx->framerate;
    rc = fn.avcodec_parameters_from_context(out_vstream->codecpar, enc_ctx);
    if (rc < 0) {
        cleanup();
        lumina::set_last_error("avcodec_parameters_from_context failed: " + av_err_string(fn, rc));
        return -6;
    }

    // Optional lossless audio stream remux (zero re-encoding)
    AVStream* out_astream = nullptr;
    AVStream* in_astream = nullptr;
    if (audio_idx >= 0) {
        in_astream = in_fmt->streams[audio_idx];
        out_astream = fn.avformat_new_stream(out_fmt, nullptr);
        if (out_astream) {
            if (fn.avcodec_parameters_copy(out_astream->codecpar, in_astream->codecpar) == 0) {
                out_astream->codecpar->codec_tag = 0;
                out_astream->time_base = in_astream->time_base;
            } else {
                out_astream = nullptr;
            }
        }
    }

    if (!(out_fmt->oformat->flags & AVFMT_NOFILE)) {
        rc = fn.avio_open(&out_fmt->pb, job->dst_path, AVIO_FLAG_WRITE);
        if (rc < 0) {
            cleanup();
            lumina::set_last_error("avio_open output failed: " + av_err_string(fn, rc));
            return -7;
        }
    }

    AVDictionary* mux_opts = nullptr;
    const std::string dst_str(job->dst_path);
    if (dst_str.size() >= 4) {
        const std::string ext = dst_str.substr(dst_str.size() - 4);
        if (ext == ".mp4" || ext == ".MP4" || ext == ".mov" || ext == ".MOV") {
            fn.av_dict_set(&mux_opts, "movflags", "+faststart", 0);
        }
    }
    rc = fn.avformat_write_header(out_fmt, &mux_opts);
    fn.av_dict_free(&mux_opts);
    if (rc < 0) {
        cleanup();
        lumina::set_last_error("avformat_write_header failed: " + av_err_string(fn, rc));
        return -7;
    }

    // Allocate reusable output encoder AVFrame
    enc_frame->format = enc_ctx->pix_fmt;
    enc_frame->width = out_w;
    enc_frame->height = out_h;
    rc = fn.av_frame_get_buffer(enc_frame, 32);
    if (rc < 0) {
        cleanup();
        lumina::set_last_error("av_frame_get_buffer failed: " + av_err_string(fn, rc));
        return -10;
    }

    // Seek cleanly for GOP chunk start if requested
    double base_pts_sec = 0.0;
    if (in_vstream->start_time != AV_NOPTS_VALUE) {
        base_pts_sec = static_cast<double>(in_vstream->start_time) *
            static_cast<double>(in_vstream->time_base.num) /
            static_cast<double>(in_vstream->time_base.den);
    }
    if (job->segment_start_sec > 0.0005) {
        const double target_pts = base_pts_sec + job->segment_start_sec;
        const int64_t seek_ts = static_cast<int64_t>(
            target_pts * static_cast<double>(in_vstream->time_base.den) /
            static_cast<double>(in_vstream->time_base.num));
        fn.av_seek_frame(in_fmt, video_idx, seek_ts, AVSEEK_FLAG_BACKWARD);
        fn.avcodec_flush_buffers(dec_ctx);
    }

    // Prepare in-process AI scratch buffers (ZERO pipes, ZERO per-frame allocations!)
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    const bool has_ncnn_up = impl->upscaler_loaded && scale > 1;
    const bool has_ort_up = (impl->ort_state != nullptr) && scale > 1;
    const bool has_rife = impl->rife_loaded;
    const bool do_interp = timeline.interpolate() && has_rife;
    const bool do_temporal = (job->use_temporal_stab != 0) && has_rife;
    const bool use_guided_flow = (has_ncnn_up || has_ort_up) && (src_w != out_w || src_h != out_h);

    const size_t src_rgb_bytes = static_cast<size_t>(src_w) * src_h * 3;
    const size_t out_rgb_bytes = static_cast<size_t>(out_w) * out_h * 3;
    const size_t yuv_bytes = enc_is_10bit
        ? (static_cast<size_t>(out_w) * out_h * 3)
        : (static_cast<size_t>(out_w) * out_h * 3 / 2);

    std::vector<uint8_t> src_rgb(src_rgb_bytes);
    std::vector<uint8_t> prev_guide(src_rgb_bytes);
    std::vector<uint8_t> curr_guide(src_rgb_bytes);
    std::vector<uint8_t> prev_out(out_rgb_bytes);
    std::vector<uint8_t> curr_out(out_rgb_bytes);
    std::vector<uint8_t> interp_out(do_interp ? out_rgb_bytes : 1);
    std::vector<uint8_t> yuv_buf(yuv_bytes);

    LuminaPostV2 pre_v2 = job->post_v2;
    pre_v2.base.denoise_strength = 0.0f;
    pre_v2.base.sharpen_strength = 0.0f;
    pre_v2.base.deblock_enabled = 0;
    pre_v2.base.anti_alias_enabled = 0;
    pre_v2.clarity = 0.0f;
    pre_v2.unsharp = 0.0f;
    pre_v2.detail = 0.0f;
    pre_v2.edge = 0.0f;
    pre_v2.temporal = 1;

    LuminaPostV2 post_v2 = job->post_v2;
    post_v2.base.demoire_strength = 0.0f;
    const bool has_post =
        post_v2.base.denoise_strength > 0.005f ||
        post_v2.base.sharpen_strength > 0.005f ||
        post_v2.base.deblock_enabled != 0 ||
        post_v2.base.anti_alias_enabled != 0 ||
        post_v2.clarity > 0.005f ||
        post_v2.unsharp > 0.005f ||
        post_v2.detail > 0.005f ||
        post_v2.edge > 0.005f;

    const int32_t out_color_mat = compat ? 1 : std::clamp(job->color_matrix, 0, 2);
    const int32_t max_dup_span =
        job->dedup_mode == 1 ? 3 :
        job->dedup_mode == 2 ? 1 :
        job->dedup_mode == 3 ? 2 : 0;
    const float cut_thresh = std::clamp(
        job->scene_cut_threshold > 0.01f ? job->scene_cut_threshold : 0.32f,
        0.05f, 0.95f);
    const float stab_strength = std::clamp(
        job->temporal_stab_strength > 0.01f ? job->temporal_stab_strength : 0.38f,
        0.05f, 0.75f);

    int32_t src_frames_processed = 0;
    int32_t out_frames_written = 0;
    int32_t interpolated_frames = 0;
    int32_t scene_cuts_detected = 0;
    int32_t dup_run = 0;
    uint64_t next_frame_id = 1;
    uint64_t prev_frame_id = 0;
    int64_t out_pts = 0;
    auto last_cb_time = t_start;
    int32_t last_cb_out_frames = 0;

    auto drain_encoder = [&](bool flushing) -> int32_t {
        if (flushing) {
            fn.avcodec_send_frame(enc_ctx, nullptr);
        }
        while (true) {
            const int r = fn.avcodec_receive_packet(enc_ctx, enc_pkt);
            if (r == AVERROR(EAGAIN) || r == AVERROR_EOF) return 0;
            if (r < 0) {
                lumina::set_last_error("avcodec_receive_packet failed: " + av_err_string(fn, r));
                return -8;
            }
            fn.av_packet_rescale_ts(enc_pkt, enc_ctx->time_base, out_vstream->time_base);
            enc_pkt->stream_index = out_vstream->index;
            const int wrc = fn.av_interleaved_write_frame(out_fmt, enc_pkt);
            fn.av_packet_unref(enc_pkt);
            if (wrc < 0) {
                lumina::set_last_error("av_interleaved_write_frame video failed: " + av_err_string(fn, wrc));
                return -8;
            }
        }
    };

    auto encode_rgb_frame = [&](const uint8_t* rgb_ptr) -> int32_t {
        const int32_t yuv_rc = has_post
            ? lumina_postprocess_to_yuv_v2(
                  rgb_ptr, out_w, out_h, &post_v2, out_color_mat,
                  enc_is_10bit ? 1 : 0, yuv_buf.data())
            : lumina_rgb24_to_yuv(
                  rgb_ptr, out_w, out_h, out_color_mat,
                  enc_is_10bit ? 1 : 0, yuv_buf.data());
        if (yuv_rc != 0) return yuv_rc;

        if (fn.av_frame_make_writable(enc_frame) < 0) {
            lumina::set_last_error("av_frame_make_writable failed");
            return -8;
        }
        copy_yuv_to_avframe(yuv_buf.data(), out_w, out_h, enc_is_10bit, enc_frame);
        enc_frame->pts = out_pts++;
        const int s_rc = fn.avcodec_send_frame(enc_ctx, enc_frame);
        if (s_rc < 0) {
            lumina::set_last_error("avcodec_send_frame failed: " + av_err_string(fn, s_rc));
            return -8;
        }
        ++out_frames_written;
        return drain_encoder(false);
    };

    auto process_decoded_avframe = [&](AVFrame* raw_frame) -> int32_t {
        if (is_cancelled()) return -99;

        // Enforce exact GOP segment start boundary when seeking with AVSEEK_FLAG_BACKWARD
        if (job->segment_start_sec > 0.0005 && raw_frame->pts != AV_NOPTS_VALUE) {
            const double f_pts_sec = static_cast<double>(raw_frame->pts) *
                static_cast<double>(in_vstream->time_base.num) /
                static_cast<double>(in_vstream->time_base.den);
            if (f_pts_sec - base_pts_sec < job->segment_start_sec - 0.002) {
                return 0;
            }
        }
        if (job->segment_frame_limit > 0 && src_frames_processed >= job->segment_frame_limit) {
            return 1; // Reached exact chunk frame limit
        }

        // Transfer HW frame to CPU system frame if decoded via CUDA/D3D11VA
        AVFrame* src_frame = raw_frame;
        if (used_hw_dec != 0 && raw_frame->format == hw_pix_fmt) {
            fn.av_frame_unref(sw_frame);
            const int trc = fn.av_hwframe_transfer_data(sw_frame, raw_frame, 0);
            if (trc < 0) {
                lumina::set_last_error("av_hwframe_transfer_data failed: " + av_err_string(fn, trc));
                return -8;
            }
            src_frame = sw_frame;
        }

        const auto cur_fmt = static_cast<enum AVPixelFormat>(src_frame->format);
        if (!dec_sws || sws_src_w != src_frame->width || sws_src_h != src_frame->height ||
            sws_src_fmt != cur_fmt) {
            if (dec_sws) fn.sws_freeContext(dec_sws);
            dec_sws = fn.sws_getContext(
                src_frame->width, src_frame->height, cur_fmt,
                src_w, src_h, AV_PIX_FMT_RGB24,
                SWS_BICUBIC, nullptr, nullptr, nullptr);
            if (!dec_sws) {
                lumina::set_last_error("sws_getContext decode RGB24 failed");
                return -8;
            }
            sws_src_w = src_frame->width;
            sws_src_h = src_frame->height;
            sws_src_fmt = cur_fmt;
        }

        uint8_t* dst_planes[1] = {src_rgb.data()};
        int dst_strides[1] = {src_w * 3};
        fn.sws_scale(
            dec_sws, src_frame->data, src_frame->linesize, 0, src_frame->height,
            dst_planes, dst_strides);

        // Run in-process AI super-resolution (or ORT Transformer SR, or Lanczos/1x)
        int32_t up_rc = 0;
        if (has_ort_up) {
            up_rc = lumina_ort_upscale_frame_v2(
                engine, src_rgb.data(), src_w, src_h, 3, scale, &pre_v2,
                curr_out.data(), out_w, out_h);
        } else if (has_ncnn_up || impl->demoire_loaded || pre_v2.base.demoire_strength > 0.001f) {
            up_rc = lumina_upscale_frame_v2(
                engine, src_rgb.data(), src_w, src_h, 3, scale, &pre_v2,
                curr_out.data(), out_w, out_h);
        } else {
            lumina::lanczos3_resize_rgba_or_rgb(
                src_rgb.data(), src_w, src_h, 3, curr_out.data(), out_w, out_h);
        }
        if (up_rc != 0) return up_rc;

        ++src_frames_processed;

        if (src_frames_processed == 1) {
            const int32_t erc = encode_rgb_frame(curr_out.data());
            if (erc != 0) return erc;
            prev_out.assign(curr_out.begin(), curr_out.end());
            prev_guide.assign(src_rgb.begin(), src_rgb.end());
            prev_frame_id = next_frame_id++;
        } else {
            curr_guide.assign(src_rgb.begin(), src_rgb.end());
            LuminaSceneMetrics sm{};
            lumina_analyze_scene_transition(
                prev_guide.data(), curr_guide.data(), src_w, src_h, cut_thresh, &sm);
            const bool is_cut = sm.is_scene_cut != 0;
            const bool is_static = sm.is_static_pair != 0;
            const bool is_dup = sm.is_duplicate != 0;

            if (!do_interp) {
                if (is_cut) {
                    ++scene_cuts_detected;
                } else if (do_temporal && !is_static) {
                    const int32_t src_stab = lumina_temporal_stabilize_guided(
                        engine, prev_guide.data(), curr_guide.data(), src_w, src_h,
                        prev_out.data(), curr_out.data(), out_w, out_h, 3,
                        stab_strength, curr_out.data());
                    if (src_stab != 0) return src_stab;
                }
                const int32_t erc = encode_rgb_frame(curr_out.data());
                if (erc != 0) return erc;
                prev_out.assign(curr_out.begin(), curr_out.end());
                prev_guide.assign(curr_guide.begin(), curr_guide.end());
                prev_frame_id = next_frame_id++;
            } else {
                if (max_dup_span > 0 && is_dup && dup_run < max_dup_span) {
                    ++dup_run;
                } else {
                    const auto step = timeline.advance(src_frames_processed - 1);
                    if (is_cut) ++scene_cuts_detected;

                    if (do_temporal && !is_cut && !is_static) {
                        const int32_t src_stab = lumina_temporal_stabilize_guided(
                            engine, prev_guide.data(), curr_guide.data(), src_w, src_h,
                            prev_out.data(), curr_out.data(), out_w, out_h, 3,
                            stab_strength, curr_out.data());
                        if (src_stab != 0) return src_stab;
                    }

                    const uint64_t curr_frame_id = next_frame_id++;
                    for (float t : step.times) {
                        if (is_cut || is_static) {
                            const uint8_t* pick = (is_static || t < 0.5f)
                                ? prev_out.data() : curr_out.data();
                            const int32_t erc = encode_rgb_frame(pick);
                            if (erc != 0) return erc;
                        } else {
                            uint8_t* dst_arr[1] = {interp_out.data()};
                            const int32_t irc = use_guided_flow
                                ? lumina_interpolate_pair_batch_guided(
                                      engine, prev_guide.data(), curr_guide.data(), src_w, src_h,
                                      prev_out.data(), curr_out.data(),
                                      prev_frame_id, curr_frame_id,
                                      out_w, out_h, 3, &t, 1, dst_arr)
                                : lumina_interpolate_pair_batch(
                                      engine, prev_out.data(), curr_out.data(),
                                      prev_frame_id, curr_frame_id,
                                      out_w, out_h, 3, &t, 1, dst_arr);
                            if (irc != 0) return irc;
                            ++interpolated_frames;
                            const int32_t erc = encode_rgb_frame(interp_out.data());
                            if (erc != 0) return erc;
                        }
                    }
                    if (step.copy_current) {
                        const int32_t erc = encode_rgb_frame(curr_out.data());
                        if (erc != 0) return erc;
                    }
                    prev_out.assign(curr_out.begin(), curr_out.end());
                    prev_guide.assign(curr_guide.begin(), curr_guide.end());
                    prev_frame_id = curr_frame_id;
                    dup_run = 0;
                }
            }
        }

        if (progress_cb) {
            const auto now = std::chrono::steady_clock::now();
            const double dt = std::chrono::duration<double>(now - last_cb_time).count();
            if (dt >= 0.15 || src_frames_processed == 1) {
                const double inst_fps = dt > 1e-4
                    ? static_cast<double>(out_frames_written - last_cb_out_frames) / dt
                    : 0.0;
                const double p = std::clamp(
                    static_cast<double>(src_frames_processed) /
                        static_cast<double>(std::max<int64_t>(1, est_src_frames)),
                    0.01, 0.98);
                last_cb_time = now;
                last_cb_out_frames = out_frames_written;
                if (progress_cb(p, inst_fps, src_frames_processed, out_frames_written, user_data) != 0) {
                    return -99;
                }
            }
        }
        return 0;
    };

    // 4. Main zero-pipe demux -> HW decode -> Vulkan AI -> HW encode + audio remux loop
    int32_t loop_rc = 0;
    bool hit_chunk_limit = false;
    while (!is_cancelled() && !hit_chunk_limit) {
        const int r = fn.av_read_frame(in_fmt, in_pkt);
        if (r == AVERROR_EOF) break;
        if (r < 0) {
            lumina::set_last_error("av_read_frame failed: " + av_err_string(fn, r));
            loop_rc = -8;
            break;
        }
        if (in_pkt->stream_index == video_idx) {
            const int s = fn.avcodec_send_packet(dec_ctx, in_pkt);
            fn.av_packet_unref(in_pkt);
            if (s < 0) {
                lumina::set_last_error("avcodec_send_packet failed: " + av_err_string(fn, s));
                loop_rc = -8;
                break;
            }
            while (!is_cancelled()) {
                const int rf = fn.avcodec_receive_frame(dec_ctx, dec_frame);
                if (rf == AVERROR(EAGAIN) || rf == AVERROR_EOF) break;
                if (rf < 0) {
                    lumina::set_last_error("avcodec_receive_frame failed: " + av_err_string(fn, rf));
                    loop_rc = -8;
                    break;
                }
                const int32_t prc = process_decoded_avframe(dec_frame);
                fn.av_frame_unref(dec_frame);
                if (prc == 1) {
                    hit_chunk_limit = true;
                    break;
                }
                if (prc != 0) {
                    loop_rc = prc;
                    break;
                }
            }
            if (loop_rc != 0) break;
        } else if (out_astream && in_pkt->stream_index == audio_idx) {
            fn.av_packet_rescale_ts(in_pkt, in_astream->time_base, out_astream->time_base);
            in_pkt->stream_index = out_astream->index;
            in_pkt->pos = -1;
            fn.av_interleaved_write_frame(out_fmt, in_pkt);
            fn.av_packet_unref(in_pkt);
        } else {
            fn.av_packet_unref(in_pkt);
        }
    }

    // Flush decoder cleanly when reading to natural EOF
    if (loop_rc == 0 && !is_cancelled() && !hit_chunk_limit) {
        fn.avcodec_send_packet(dec_ctx, nullptr);
        while (!is_cancelled()) {
            const int rf = fn.avcodec_receive_frame(dec_ctx, dec_frame);
            if (rf == AVERROR(EAGAIN) || rf == AVERROR_EOF) break;
            if (rf < 0) break;
            const int32_t prc = process_decoded_avframe(dec_frame);
            fn.av_frame_unref(dec_frame);
            if (prc == 1) break;
            if (prc != 0) { loop_rc = prc; break; }
        }
    }

    // Emit tail hold frames matching OutputTimeline.tailCopies for exact duration parity
    if (loop_rc == 0 && !is_cancelled() && do_interp && src_frames_processed > 0) {
        const int64_t tails = timeline.tail_copies(src_frames_processed);
        for (int64_t k = 0; k < tails && !is_cancelled(); ++k) {
            loop_rc = encode_rgb_frame(prev_out.data());
            if (loop_rc != 0) break;
        }
    }

    // Flush encoder & write container trailer
    if (loop_rc == 0 && !is_cancelled()) {
        loop_rc = drain_encoder(true);
    }
    if (loop_rc == 0 && !is_cancelled()) {
        const int trc = fn.av_write_trailer(out_fmt);
        if (trc < 0) {
            lumina::set_last_error("av_write_trailer failed: " + av_err_string(fn, trc));
            loop_rc = -8;
        }
    }

    cleanup();

    if (is_cancelled() || loop_rc == -99) {
        lumina::set_last_error("Task cancelled");
        return -99;
    }
    if (loop_rc != 0) {
        return loop_rc;
    }

    const auto elapsed_ms = static_cast<int32_t>(
        std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - t_start).count());
    if (out_result) {
        out_result->src_frames_processed = src_frames_processed;
        out_result->out_frames_written = out_frames_written;
        out_result->interpolated_frames = interpolated_frames;
        out_result->scene_cuts_detected = scene_cuts_detected;
        out_result->used_hw_decode = used_hw_dec;
        out_result->used_hw_encode = used_hw_enc ? 1 : 0;
        out_result->elapsed_ms = elapsed_ms;
        std::snprintf(out_result->decoder_name, sizeof(out_result->decoder_name), "%s",
            decoder ? decoder->name : "");
        std::snprintf(out_result->encoder_name, sizeof(out_result->encoder_name), "%s",
            enc_name.c_str());
    }
    return 0;
#else
    (void)engine; (void)job; (void)cancel_flag; (void)progress_cb; (void)user_data; (void)out_result;
    lumina::set_last_error("Native libav pipeline not available on this platform");
    return -2;
#endif
} catch (const std::bad_alloc&) {
    report_libav_error("Out of memory in lumina_libav_process_video");
    return -10;
} catch (const std::exception& e) {
    report_libav_error(e.what());
    return -11;
} catch (...) {
    report_libav_error("Unexpected exception in lumina_libav_process_video");
    return -11;
}

} // extern "C"
