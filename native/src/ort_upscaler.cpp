#include "internal.hpp"

#include <algorithm>
#include <array>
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

#if defined(_WIN32) && defined(LUMINA_HAS_ORT_HEADERS) && LUMINA_HAS_ORT_HEADERS
#include <onnxruntime_c_api.h>

namespace {

// Minimal pure-C ABI mirror of Microsoft's OrtDmlApi from dml_provider_factory.h
// (avoids pulling in DirectML.h / d3d12.h SDK headers at compile time).
enum LuminaOrtDmlDeviceFilter : uint32_t {
    kOrtDmlFilterGpu = 1u << 0,
};

enum LuminaOrtDmlPerfPref : int32_t {
    kOrtDmlPerfDefault = 0,
    kOrtDmlPerfHighPerformance = 1,
    kOrtDmlPerfMinPower = 2,
};

struct LuminaOrtDmlDeviceOptions {
    LuminaOrtDmlPerfPref Preference;
    LuminaOrtDmlDeviceFilter Filter;
};

struct LuminaOrtDmlApi {
    OrtStatus*(ORT_API_CALL* SessionOptionsAppendExecutionProvider_DML)(
        OrtSessionOptions* options, int device_id);
    OrtStatus*(ORT_API_CALL* SessionOptionsAppendExecutionProvider_DML1)(
        OrtSessionOptions* options, void* dml_device, void* cmd_queue);
    OrtStatus*(ORT_API_CALL* CreateGPUAllocationFromD3DResource)(
        void* d3d_resource, void** dml_resource);
    OrtStatus*(ORT_API_CALL* FreeGPUAllocation)(void* dml_resource);
    OrtStatus*(ORT_API_CALL* GetD3D12ResourceFromAllocation)(
        OrtAllocator* provider, void* dml_resource, void** d3d_resource);
    OrtStatus*(ORT_API_CALL* SessionOptionsAppendExecutionProvider_DML2)(
        OrtSessionOptions* options, LuminaOrtDmlDeviceOptions* device_opts);
    OrtStatus*(ORT_API_CALL* GetDMLDevice)(
        OrtSessionOptions* options, void** dml_device);
    OrtStatus*(ORT_API_CALL* GetDMLCommandQueue)(
        OrtSessionOptions* options, void** cmd_queue);
};

using OrtGetApiBaseFn = const OrtApiBase*(ORT_API_CALL*)(void);

struct OrtRuntimeGlobals {
    std::mutex mutex;
    std::string runtime_dir;
    bool load_attempted = false;
    bool available = false;
    HMODULE dml_mod = nullptr;
    HMODULE ort_mod = nullptr;
    const OrtApiBase* api_base = nullptr;
    const OrtApi* api = nullptr;
    OrtEnv* env = nullptr;
    int32_t active_sessions = 0;
    bool has_cuda = false;
    bool has_dml = false;
    int32_t active_provider = 0; // 0=none, 1=CPU, 2=DirectML, 3=CUDA
    std::string version;
    std::string provider_name;
};

OrtRuntimeGlobals g_ort;

static std::wstring utf8_to_wide(const std::string& s) {
    if (s.empty()) return std::wstring();
    const int n = MultiByteToWideChar(
        CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), nullptr, 0);
    if (n <= 0) return std::wstring();
    std::wstring w(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(
        CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), w.data(), n);
    return w;
}

static bool consume_ort_status(const OrtApi* api, OrtStatus* st, std::string* err_out = nullptr) {
    if (!st) return true;
    if (api) {
        const char* msg = api->GetErrorMessage(st);
        if (err_out && msg) *err_out = msg;
        api->ReleaseStatus(st);
    }
    return false;
}

static void probe_providers_locked() {
    g_ort.has_cuda = false;
    g_ort.has_dml = false;
    g_ort.active_provider = 1;
    g_ort.provider_name = "CPUExecutionProvider";
    if (!g_ort.api) return;

    char** providers = nullptr;
    int count = 0;
    OrtStatus* st = g_ort.api->GetAvailableProviders(&providers, &count);
    if (consume_ort_status(g_ort.api, st) && providers && count > 0) {
        for (int i = 0; i < count; ++i) {
            if (!providers[i]) continue;
            if (std::strcmp(providers[i], "CUDAExecutionProvider") == 0) {
                g_ort.has_cuda = true;
            } else if (std::strcmp(providers[i], "DmlExecutionProvider") == 0) {
                g_ort.has_dml = true;
            }
        }
        g_ort.api->ReleaseAvailableProviders(providers, count);
    }

    // Verify DirectML provider API is also resolvable if listed
    if (g_ort.has_dml) {
        const void* dml_api = nullptr;
        OrtStatus* dst = g_ort.api->GetExecutionProviderApi("DML", ORT_API_VERSION, &dml_api);
        if (!consume_ort_status(g_ort.api, dst) || !dml_api) {
            g_ort.has_dml = false;
        }
    }

    if (g_ort.has_cuda) {
        g_ort.active_provider = 3;
        g_ort.provider_name = "CUDAExecutionProvider";
    } else if (g_ort.has_dml) {
        g_ort.active_provider = 2;
        g_ort.provider_name = "DmlExecutionProvider";
    }
}

static HMODULE try_load_ort_from_dir(const std::wstring& dir, HMODULE& out_dml_mod) {
    if (dir.empty()) return nullptr;
    const std::wstring sep = (dir.back() == L'\\' || dir.back() == L'/') ? L"" : L"\\";
    const std::wstring ort_path = dir + sep + L"onnxruntime.dll";
    if (GetFileAttributesW(ort_path.c_str()) == INVALID_FILE_ATTRIBUTES) {
        return nullptr;
    }
    // Pre-load companion DirectML.dll from the same folder if bundled so
    // Microsoft.AI.DirectML 1.15+ takes precedence over older System32 builds.
    const std::wstring dml_path = dir + sep + L"DirectML.dll";
    if (GetFileAttributesW(dml_path.c_str()) != INVALID_FILE_ATTRIBUTES) {
        out_dml_mod = LoadLibraryExW(
            dml_path.c_str(), nullptr,
            LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    }
    HMODULE mod = LoadLibraryExW(
        ort_path.c_str(), nullptr,
        LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    if (!mod) {
        mod = LoadLibraryW(ort_path.c_str());
    }
    return mod;
}

static bool ensure_ort_loaded_locked() {
    if (g_ort.available && g_ort.api) return true;
    if (g_ort.load_attempted && !g_ort.available) return false;
    g_ort.load_attempted = true;

    std::vector<std::wstring> candidates;
    if (!g_ort.runtime_dir.empty()) {
        candidates.push_back(utf8_to_wide(g_ort.runtime_dir));
    }
    // Also probe next to this DLL and models_cache/.runtimes/onnxruntime
    wchar_t mod_buf[MAX_PATH] = {};
    HMODULE self_mod = nullptr;
    if (GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            reinterpret_cast<LPCWSTR>(&ensure_ort_loaded_locked),
            &self_mod) &&
        GetModuleFileNameW(self_mod, mod_buf, MAX_PATH) > 0) {
        std::wstring self_dir(mod_buf);
        const size_t slash = self_dir.find_last_of(L"\\/");
        if (slash != std::wstring::npos) {
            self_dir.resize(slash);
            candidates.push_back(self_dir);
            candidates.push_back(self_dir + L"\\models_cache\\.runtimes\\onnxruntime");
        }
    }
    wchar_t cwd_buf[MAX_PATH] = {};
    if (GetCurrentDirectoryW(MAX_PATH, cwd_buf) > 0) {
        std::wstring cwd(cwd_buf);
        candidates.push_back(cwd + L"\\models_cache\\.runtimes\\onnxruntime");
    }

    HMODULE ort_mod = nullptr;
    HMODULE dml_mod = nullptr;
    for (const auto& dir : candidates) {
        ort_mod = try_load_ort_from_dir(dir, dml_mod);
        if (ort_mod) break;
    }
    if (!ort_mod) {
        ort_mod = LoadLibraryW(L"onnxruntime.dll");
    }
    if (!ort_mod) {
        return false;
    }

    auto get_base = reinterpret_cast<OrtGetApiBaseFn>(
        GetProcAddress(ort_mod, "OrtGetApiBase"));
    if (!get_base) {
        FreeLibrary(ort_mod);
        if (dml_mod) FreeLibrary(dml_mod);
        return false;
    }
    const OrtApiBase* base = get_base();
    if (!base) {
        FreeLibrary(ort_mod);
        if (dml_mod) FreeLibrary(dml_mod);
        return false;
    }
    const OrtApi* api = base->GetApi(ORT_API_VERSION);
    if (!api) {
        // Gracefully probe slightly older ORT runtime DLLs down to v17 (ORT 1.17+)
        for (uint32_t v = ORT_API_VERSION - 1; v >= 17 && !api; --v) {
            api = base->GetApi(v);
        }
    }
    if (!api) {
        FreeLibrary(ort_mod);
        if (dml_mod) FreeLibrary(dml_mod);
        return false;
    }

    g_ort.ort_mod = ort_mod;
    g_ort.dml_mod = dml_mod;
    g_ort.api_base = base;
    g_ort.api = api;
    g_ort.env = nullptr; // Created lazily per active session batch and released when idle
    const char* ver = base->GetVersionString ? base->GetVersionString() : "unknown";
    g_ort.version = ver ? ver : "unknown";
    probe_providers_locked();
    g_ort.available = true;
    return true;
}

static OrtEnv* acquire_ort_env_locked(std::string& err_out) {
    if (!ensure_ort_loaded_locked() || !g_ort.api) {
        err_out = "ONNX Runtime optional DLL not found in runtime directory";
        return nullptr;
    }
    if (!g_ort.env) {
        OrtEnv* env = nullptr;
        OrtStatus* st = g_ort.api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "LuminaScaleORT", &env);
        if (!consume_ort_status(g_ort.api, st, &err_out) || !env) {
            return nullptr;
        }
        g_ort.env = env;
    }
    ++g_ort.active_sessions;
    return g_ort.env;
}

static void release_ort_env_ref() {
    std::lock_guard<std::mutex> lock(g_ort.mutex);
    if (g_ort.active_sessions > 0) {
        --g_ort.active_sessions;
    }
    if (g_ort.active_sessions == 0 && g_ort.env && g_ort.api) {
        g_ort.api->ReleaseEnv(g_ort.env);
        g_ort.env = nullptr;
    }
}

// IEEE-754 float32 <-> float16 helpers (branchless-safe, NaN/Inf guarded)
static inline uint16_t f32_to_f16(float value) {
    uint32_t x = 0;
    std::memcpy(&x, &value, sizeof(x));
    const uint32_t sign = (x >> 16) & 0x8000u;
    int32_t exp = static_cast<int32_t>((x >> 23) & 0xFFu) - 127 + 15;
    uint32_t mant = x & 0x7FFFFFu;
    if (exp <= 0) {
        if (exp < -10) return static_cast<uint16_t>(sign);
        mant |= 0x800000u;
        const uint32_t shift = static_cast<uint32_t>(14 - exp);
        return static_cast<uint16_t>(sign | (mant >> shift));
    }
    if (exp >= 31) {
        return static_cast<uint16_t>(sign | 0x7BFFu); // clamp finite max instead of Inf
    }
    return static_cast<uint16_t>(sign | (static_cast<uint32_t>(exp) << 10) | (mant >> 13));
}

static inline float f16_to_f32(uint16_t h) {
    const uint32_t sign = (static_cast<uint32_t>(h & 0x8000u)) << 16;
    const uint32_t exp = (h >> 10) & 0x1Fu;
    const uint32_t mant = h & 0x3FFu;
    uint32_t f = 0;
    if (exp == 0) {
        if (mant == 0) {
            f = sign;
        } else {
            int32_t e = -14;
            uint32_t m = mant;
            while ((m & 0x400u) == 0) {
                m <<= 1;
                --e;
            }
            m &= 0x3FFu;
            f = sign | (static_cast<uint32_t>(e + 127) << 23) | (m << 13);
        }
    } else if (exp == 31) {
        f = sign | 0x7F800000u | (mant << 13);
    } else {
        f = sign | ((exp + 112u) << 23) | (mant << 13);
    }
    float out = 0.0f;
    std::memcpy(&out, &f, sizeof(out));
    return out;
}

static inline uint8_t clamp_u8_f(float v) {
    if (!std::isfinite(v) || v <= 0.0f) return 0;
    if (v >= 255.0f) return 255;
    return static_cast<uint8_t>(v + 0.5f);
}

struct OrtUpscalerState {
    const OrtApi* api = nullptr;
    OrtSession* session = nullptr;
    OrtMemoryInfo* cpu_mem = nullptr;
    std::string model_path;
    std::string input_name;
    std::string output_name;
    std::string provider_used;
    ONNXTensorElementDataType input_type = ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT;
    ONNXTensorElementDataType output_type = ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT;
    int32_t native_scale = 4;
    int32_t fixed_h = 0;  // >0 when model has static spatial input size
    int32_t fixed_w = 0;
    int32_t align = 16;   // SwinIR/HAT/DAT-2 window multiple (divisible by 8 and 16)
    bool loaded = false;
    bool holds_env_ref = false;

    ~OrtUpscalerState() {
        if (api) {
            if (session) {
                api->ReleaseSession(session);
                session = nullptr;
            }
            if (cpu_mem) {
                api->ReleaseMemoryInfo(cpu_mem);
                cpu_mem = nullptr;
            }
        }
        if (holds_env_ref) {
            holds_env_ref = false;
            release_ort_env_ref();
        }
    }
};

static void destroy_ort_upscaler_state(void* ptr) {
    delete static_cast<OrtUpscalerState*>(ptr);
}

static bool run_ort_tile(
    OrtUpscalerState& st,
    const std::vector<float>& in_nchw_f32,
    int32_t tile_w,
    int32_t tile_h,
    std::vector<float>& out_nchw_f32,
    int32_t& out_w,
    int32_t& out_h,
    std::string& err_out
) {
    const OrtApi* api = st.api;
    if (!api || !st.session || !st.cpu_mem) {
        err_out = "ORT session not initialized";
        return false;
    }

    const int64_t in_dims[4] = {1, 3, tile_h, tile_w};
    const size_t in_count = static_cast<size_t>(3) * tile_h * tile_w;
    OrtValue* input_tensor = nullptr;
    std::vector<uint16_t> in_f16;

    OrtStatus* s = nullptr;
    if (st.input_type == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16) {
        in_f16.resize(in_count);
        for (size_t i = 0; i < in_count; ++i) {
            in_f16[i] = f32_to_f16(in_nchw_f32[i]);
        }
        s = api->CreateTensorWithDataAsOrtValue(
            st.cpu_mem,
            in_f16.data(),
            in_f16.size() * sizeof(uint16_t),
            in_dims,
            4,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16,
            &input_tensor);
    } else {
        s = api->CreateTensorWithDataAsOrtValue(
            st.cpu_mem,
            const_cast<float*>(in_nchw_f32.data()),
            in_count * sizeof(float),
            in_dims,
            4,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
            &input_tensor);
    }
    if (!consume_ort_status(api, s, &err_out) || !input_tensor) {
        return false;
    }

    const char* in_names[1] = {st.input_name.c_str()};
    const char* out_names[1] = {st.output_name.c_str()};
    OrtValue* output_tensor = nullptr;

    s = api->Run(
        st.session,
        nullptr,
        in_names,
        &input_tensor,
        1,
        out_names,
        1,
        &output_tensor);
    api->ReleaseValue(input_tensor);
    if (!consume_ort_status(api, s, &err_out) || !output_tensor) {
        if (output_tensor) api->ReleaseValue(output_tensor);
        return false;
    }

    OrtTensorTypeAndShapeInfo* info = nullptr;
    s = api->GetTensorTypeAndShape(output_tensor, &info);
    if (!consume_ort_status(api, s, &err_out) || !info) {
        api->ReleaseValue(output_tensor);
        return false;
    }

    size_t ndims = 0;
    s = api->GetDimensionsCount(info, &ndims);
    if (!consume_ort_status(api, s, &err_out) || ndims != 4) {
        api->ReleaseTensorTypeAndShapeInfo(info);
        api->ReleaseValue(output_tensor);
        err_out = "Unexpected ORT output tensor rank (expected 4D NCHW)";
        return false;
    }
    int64_t out_dims[4] = {};
    s = api->GetDimensions(info, out_dims, 4);
    ONNXTensorElementDataType out_dtype = ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT;
    api->GetTensorElementType(info, &out_dtype);
    api->ReleaseTensorTypeAndShapeInfo(info);
    if (!consume_ort_status(api, s, &err_out) || out_dims[1] < 3 ||
        out_dims[2] <= 0 || out_dims[3] <= 0) {
        api->ReleaseValue(output_tensor);
        err_out = "Invalid ORT output tensor shape";
        return false;
    }

    out_h = static_cast<int32_t>(out_dims[2]);
    out_w = static_cast<int32_t>(out_dims[3]);
    const size_t out_count = static_cast<size_t>(3) * out_h * out_w;
    out_nchw_f32.resize(out_count);

    void* raw_out = nullptr;
    s = api->GetTensorMutableData(output_tensor, &raw_out);
    if (!consume_ort_status(api, s, &err_out) || !raw_out) {
        api->ReleaseValue(output_tensor);
        return false;
    }

    if (out_dtype == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16) {
        const auto* ptr16 = static_cast<const uint16_t*>(raw_out);
        for (size_t i = 0; i < out_count; ++i) {
            const float v = f16_to_f32(ptr16[i]);
            out_nchw_f32[i] = std::isfinite(v) ? v : 0.0f;
        }
    } else if (out_dtype == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
        const auto* ptr32 = static_cast<const float*>(raw_out);
        for (size_t i = 0; i < out_count; ++i) {
            const float v = ptr32[i];
            out_nchw_f32[i] = std::isfinite(v) ? v : 0.0f;
        }
    } else {
        api->ReleaseValue(output_tensor);
        err_out = "Unsupported ORT output element type (expected float32 or float16)";
        return false;
    }

    api->ReleaseValue(output_tensor);
    return true;
}

static bool run_ort_tiled_rgb(
    OrtUpscalerState& st,
    int32_t engine_tile_size,
    const uint8_t* src_rgb,
    int32_t src_w,
    int32_t src_h,
    std::vector<uint8_t>& out_rgb,
    std::string& err_out
) {
    const int32_t scale = std::max(1, st.native_scale);
    const int32_t out_w = src_w * scale;
    const int32_t out_h = src_h * scale;
    out_rgb.resize(static_cast<size_t>(out_w) * out_h * 3);

    // Transformer self-attention scales quadratically with tile area; cap tile
    // size to keep DirectML/CUDA VRAM and dispatch latency smooth.
    int32_t tile_w = st.fixed_w > 0
        ? st.fixed_w
        : std::clamp(engine_tile_size, 64, 192);
    int32_t tile_h = st.fixed_h > 0
        ? st.fixed_h
        : std::clamp(engine_tile_size, 64, 192);
    if (st.fixed_w == 0) {
        tile_w = ((tile_w + st.align - 1) / st.align) * st.align;
    }
    if (st.fixed_h == 0) {
        tile_h = ((tile_h + st.align - 1) / st.align) * st.align;
    }

    const int32_t overlap = std::min(16, std::min(tile_w, tile_h) / 4);
    const int32_t step_x = std::max(16, tile_w - overlap);
    const int32_t step_y = std::max(16, tile_h - overlap);
    const int32_t feather_out = overlap * scale;

    std::vector<float> accum(static_cast<size_t>(out_w) * out_h * 3, 0.0f);
    std::vector<float> weight_sum(static_cast<size_t>(out_w) * out_h, 0.0f);

    std::vector<int32_t> xs;
    for (int32_t x = 0; x < src_w; x += step_x) {
        xs.push_back(x);
        if (x + tile_w >= src_w) break;
    }
    std::vector<int32_t> ys;
    for (int32_t y = 0; y < src_h; y += step_y) {
        ys.push_back(y);
        if (y + tile_h >= src_h) break;
    }

    std::vector<float> in_nchw;
    std::vector<float> out_nchw;

    for (size_t yi = 0; yi < ys.size(); ++yi) {
        const int32_t y0 = ys[yi];
        const int32_t valid_h = std::min(tile_h, src_h - y0);
        const int32_t run_h = st.fixed_h > 0
            ? st.fixed_h
            : std::max(st.align, ((valid_h + st.align - 1) / st.align) * st.align);

        for (size_t xi = 0; xi < xs.size(); ++xi) {
            const int32_t x0 = xs[xi];
            const int32_t valid_w = std::min(tile_w, src_w - x0);
            const int32_t run_w = st.fixed_w > 0
                ? st.fixed_w
                : std::max(st.align, ((valid_w + st.align - 1) / st.align) * st.align);

            const size_t plane = static_cast<size_t>(run_w) * run_h;
            in_nchw.resize(plane * 3);
            float* r_dst = in_nchw.data();
            float* g_dst = r_dst + plane;
            float* b_dst = g_dst + plane;

            // Reflect-pad right/bottom edges to satisfy Transformer window multiples cleanly
            for (int32_t ty = 0; ty < run_h; ++ty) {
                int32_t sy = y0 + ty;
                if (sy >= src_h) {
                    const int32_t over = sy - (src_h - 1);
                    sy = std::max(0, (src_h - 1) - over);
                }
                const uint8_t* srow = src_rgb + static_cast<size_t>(sy) * src_w * 3;
                const size_t row_off = static_cast<size_t>(ty) * run_w;
                for (int32_t tx = 0; tx < run_w; ++tx) {
                    int32_t sx = x0 + tx;
                    if (sx >= src_w) {
                        const int32_t over = sx - (src_w - 1);
                        sx = std::max(0, (src_w - 1) - over);
                    }
                    const uint8_t* p = srow + static_cast<size_t>(sx) * 3;
                    r_dst[row_off + tx] = p[0] * (1.0f / 255.0f);
                    g_dst[row_off + tx] = p[1] * (1.0f / 255.0f);
                    b_dst[row_off + tx] = p[2] * (1.0f / 255.0f);
                }
            }

            int32_t tw_out = 0, th_out = 0;
            if (!run_ort_tile(st, in_nchw, run_w, run_h, out_nchw, tw_out, th_out, err_out)) {
                return false;
            }
            if (tw_out < valid_w * scale || th_out < valid_h * scale) {
                err_out = "ORT tile output smaller than expected scale";
                return false;
            }

            const int32_t copy_w = valid_w * scale;
            const int32_t copy_h = valid_h * scale;
            const int32_t dst_x0 = x0 * scale;
            const int32_t dst_y0 = y0 * scale;
            const bool has_left = xi > 0;
            const bool has_right = (xi + 1) < xs.size();
            const bool has_top = yi > 0;
            const bool has_bottom = (yi + 1) < ys.size();
            const size_t out_plane = static_cast<size_t>(tw_out) * th_out;
            const float* or_ptr = out_nchw.data();
            const float* og_ptr = or_ptr + out_plane;
            const float* ob_ptr = og_ptr + out_plane;

            constexpr float kPi = 3.14159265358979323846f;
            for (int32_t oy = 0; oy < copy_h; ++oy) {
                float wy = 1.0f;
                if (feather_out > 0) {
                    if (has_top && oy < feather_out) {
                        const float t = (oy + 0.5f) / static_cast<float>(feather_out);
                        wy *= 0.5f - 0.5f * std::cos(kPi * t);
                    }
                    if (has_bottom && oy >= copy_h - feather_out) {
                        const float t = (copy_h - oy - 0.5f) / static_cast<float>(feather_out);
                        wy *= 0.5f - 0.5f * std::cos(kPi * t);
                    }
                }
                const size_t s_off = static_cast<size_t>(oy) * tw_out;
                const size_t d_row = static_cast<size_t>(dst_y0 + oy) * out_w + dst_x0;
                for (int32_t ox = 0; ox < copy_w; ++ox) {
                    float wx = 1.0f;
                    if (feather_out > 0) {
                        if (has_left && ox < feather_out) {
                            const float t = (ox + 0.5f) / static_cast<float>(feather_out);
                            wx *= 0.5f - 0.5f * std::cos(kPi * t);
                        }
                        if (has_right && ox >= copy_w - feather_out) {
                            const float t = (copy_w - ox - 0.5f) / static_cast<float>(feather_out);
                            wx *= 0.5f - 0.5f * std::cos(kPi * t);
                        }
                    }
                    const float w = std::max(1e-4f, wx * wy);
                    const size_t di = d_row + ox;
                    const size_t si = s_off + ox;
                    accum[di * 3 + 0] += std::clamp(or_ptr[si], 0.0f, 1.0f) * 255.0f * w;
                    accum[di * 3 + 1] += std::clamp(og_ptr[si], 0.0f, 1.0f) * 255.0f * w;
                    accum[di * 3 + 2] += std::clamp(ob_ptr[si], 0.0f, 1.0f) * 255.0f * w;
                    weight_sum[di] += w;
                }
            }
        }
    }

    const size_t total_px = static_cast<size_t>(out_w) * out_h;
    #pragma omp parallel for schedule(static)
    for (int64_t i = 0; i < static_cast<int64_t>(total_px); ++i) {
        const float inv = weight_sum[i] > 1e-6f ? (1.0f / weight_sum[i]) : 1.0f;
        out_rgb[i * 3 + 0] = clamp_u8_f(accum[i * 3 + 0] * inv);
        out_rgb[i * 3 + 1] = clamp_u8_f(accum[i * 3 + 1] * inv);
        out_rgb[i * 3 + 2] = clamp_u8_f(accum[i * 3 + 2] * inv);
    }
    return true;
}

// D4 dihedral forward/inverse transforms for optional 2x/4x/8x TTA parity with ncnn
static void ort_d4_forward(
    const uint8_t* src, int32_t w, int32_t h, int32_t op,
    std::vector<uint8_t>& dst, int32_t& dw, int32_t& dh
) {
    const bool transpose = (op >= 4);
    dw = transpose ? h : w;
    dh = transpose ? w : h;
    dst.resize(static_cast<size_t>(dw) * dh * 3);
    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < h; ++y) {
        for (int32_t x = 0; x < w; ++x) {
            int32_t dx = x, dy = y;
            switch (op) {
                case 0: break;
                case 1: dx = w - 1 - x; break;
                case 2: dy = h - 1 - y; break;
                case 3: dx = w - 1 - x; dy = h - 1 - y; break;
                case 4: dx = y; dy = x; break;
                case 5: dx = h - 1 - y; dy = x; break;
                case 6: dx = y; dy = w - 1 - x; break;
                case 7: dx = h - 1 - y; dy = w - 1 - x; break;
                default: break;
            }
            const uint8_t* s = src + (static_cast<size_t>(y) * w + x) * 3;
            uint8_t* d = dst.data() + (static_cast<size_t>(dy) * dw + dx) * 3;
            d[0] = s[0]; d[1] = s[1]; d[2] = s[2];
        }
    }
}

static void ort_d4_inverse_accum(
    const uint8_t* src, int32_t sw, int32_t sh, int32_t op,
    uint16_t* acc, int32_t w, int32_t h
) {
    #pragma omp parallel for schedule(static)
    for (int32_t y = 0; y < h; ++y) {
        for (int32_t x = 0; x < w; ++x) {
            int32_t sx = x, sy = y;
            switch (op) {
                case 0: break;
                case 1: sx = w - 1 - x; break;
                case 2: sy = h - 1 - y; break;
                case 3: sx = w - 1 - x; sy = h - 1 - y; break;
                case 4: sx = y; sy = x; break;
                case 5: sx = h - 1 - y; sy = x; break;
                case 6: sx = y; sy = w - 1 - x; break;
                case 7: sx = h - 1 - y; sy = w - 1 - x; break;
                default: break;
            }
            const uint8_t* s = src + (static_cast<size_t>(sy) * sw + sx) * 3;
            uint16_t* d = acc + (static_cast<size_t>(y) * w + x) * 3;
            d[0] += s[0]; d[1] += s[1]; d[2] += s[2];
        }
    }
}

} // namespace
#endif // _WIN32 && LUMINA_HAS_ORT_HEADERS

static void report_ort_error(const char* msg) noexcept {
    try {
        lumina::set_last_error(msg);
    } catch (...) {
    }
}

extern "C" {

LUMINA_API int32_t lumina_ort_set_runtime_dir(const char* utf8_dir) try {
#if defined(_WIN32) && defined(LUMINA_HAS_ORT_HEADERS) && LUMINA_HAS_ORT_HEADERS
    std::lock_guard<std::mutex> lock(g_ort.mutex);
    const std::string next = utf8_dir ? std::string(utf8_dir) : std::string();
    if (g_ort.runtime_dir != next) {
        g_ort.runtime_dir = next;
        if (!g_ort.available) {
            g_ort.load_attempted = false; // allow re-probing with new directory
        }
    }
    return 0;
#else
    (void)utf8_dir;
    return 0;
#endif
} catch (const std::exception& e) {
    report_ort_error(e.what());
    return -11;
} catch (...) {
    report_ort_error("Unexpected exception in lumina_ort_set_runtime_dir");
    return -11;
}

LUMINA_API int32_t lumina_ort_probe(LuminaOrtInfo* out_info) try {
    if (!out_info) {
        lumina::set_last_error("Invalid null out_info in lumina_ort_probe");
        return -1;
    }
    std::memset(out_info, 0, sizeof(LuminaOrtInfo));
#if defined(_WIN32) && defined(LUMINA_HAS_ORT_HEADERS) && LUMINA_HAS_ORT_HEADERS
    std::lock_guard<std::mutex> lock(g_ort.mutex);
    if (!ensure_ort_loaded_locked()) {
        return 0; // Not an error: optional runtime simply not installed yet
    }
    out_info->runtime_available = 1;
    out_info->has_cuda = g_ort.has_cuda ? 1 : 0;
    out_info->has_directml = g_ort.has_dml ? 1 : 0;
    out_info->active_provider = g_ort.active_provider;
    std::snprintf(out_info->version, sizeof(out_info->version), "%s", g_ort.version.c_str());
    std::snprintf(out_info->provider_name, sizeof(out_info->provider_name), "%s", g_ort.provider_name.c_str());
    return 0;
#else
    return 0;
#endif
} catch (const std::exception& e) {
    report_ort_error(e.what());
    return -11;
} catch (...) {
    report_ort_error("Unexpected exception in lumina_ort_probe");
    return -11;
}

LUMINA_API int32_t lumina_ort_load_upscaler(
    LuminaEngine* engine,
    const char* onnx_path,
    int32_t native_scale_hint
) try {
    if (!engine || !onnx_path || onnx_path[0] == '\0') {
        lumina::set_last_error("Invalid arguments to lumina_ort_load_upscaler");
        return -1;
    }
#if defined(_WIN32) && defined(LUMINA_HAS_ORT_HEADERS) && LUMINA_HAS_ORT_HEADERS
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> infer_lock(impl->infer_mutex);

    const OrtApi* api = nullptr;
    OrtEnv* env = nullptr;
    bool has_cuda = false;
    bool has_dml = false;
    std::string err;
    {
        std::lock_guard<std::mutex> lock(g_ort.mutex);
        env = acquire_ort_env_locked(err);
        if (!env) {
            lumina::set_last_error(err.empty()
                ? "ONNX Runtime optional DLL not found in runtime directory"
                : err);
            return -2;
        }
        api = g_ort.api;
        has_cuda = g_ort.has_cuda;
        has_dml = g_ort.has_dml;
    }

    auto state = std::make_unique<OrtUpscalerState>();
    state->api = api;
    state->holds_env_ref = true;

    OrtSessionOptions* opts = nullptr;
    if (!consume_ort_status(api, api->CreateSessionOptions(&opts), &err) || !opts) {
        lumina::set_last_error("ORT CreateSessionOptions failed: " + err);
        return -3;
    }

    auto release_opts = [&]() {
        if (opts) {
            api->ReleaseSessionOptions(opts);
            opts = nullptr;
        }
    };

    api->SetSessionGraphOptimizationLevel(opts, ORT_ENABLE_ALL);
    api->SetIntraOpNumThreads(opts, 4);
    api->SetInterOpNumThreads(opts, 1);

    std::string chosen_ep = "CPUExecutionProvider";
    bool gpu_attached = false;

    // 1. Prefer CUDAExecutionProvider if NVIDIA CUDA runtime & EP DLL are present
    if (has_cuda && !gpu_attached) {
        OrtCUDAProviderOptionsV2* cuda_opts = nullptr;
        if (consume_ort_status(api, api->CreateCUDAProviderOptions(&cuda_opts)) && cuda_opts) {
            const char* keys[2] = {"device_id", "arena_extend_strategy"};
            char dev_str[16];
            std::snprintf(dev_str, sizeof(dev_str), "%d", std::max(0, impl->gpu_index));
            const char* vals[2] = {dev_str, "kSameAsRequested"};
            consume_ort_status(api, api->UpdateCUDAProviderOptions(cuda_opts, keys, vals, 2));
            if (consume_ort_status(api, api->SessionOptionsAppendExecutionProvider_CUDA_V2(opts, cuda_opts))) {
                chosen_ep = "CUDAExecutionProvider";
                gpu_attached = true;
            }
            api->ReleaseCUDAProviderOptions(cuda_opts);
        }
    }

    // 2. Otherwise attach DirectML GPU (HighPerformance selects discrete RTX GPU on Optimus!)
    if (has_dml && !gpu_attached) {
        // DirectML requires sequential execution and disabled memory pattern
        api->SetSessionExecutionMode(opts, ORT_SEQUENTIAL);
        api->DisableMemPattern(opts);
        const void* raw_dml = nullptr;
        if (consume_ort_status(api, api->GetExecutionProviderApi("DML", ORT_API_VERSION, &raw_dml)) && raw_dml) {
            const auto* dml = static_cast<const LuminaOrtDmlApi*>(raw_dml);
            LuminaOrtDmlDeviceOptions dml_opts{};
            dml_opts.Preference = kOrtDmlPerfHighPerformance;
            dml_opts.Filter = kOrtDmlFilterGpu;
            if (dml->SessionOptionsAppendExecutionProvider_DML2 &&
                consume_ort_status(api, dml->SessionOptionsAppendExecutionProvider_DML2(opts, &dml_opts))) {
                chosen_ep = "DmlExecutionProvider";
                gpu_attached = true;
            } else if (dml->SessionOptionsAppendExecutionProvider_DML &&
                       consume_ort_status(api, dml->SessionOptionsAppendExecutionProvider_DML(opts, std::max(0, impl->gpu_index)))) {
                chosen_ep = "DmlExecutionProvider";
                gpu_attached = true;
            }
        }
    }

    const std::wstring wpath = utf8_to_wide(onnx_path);
    OrtSession* session = nullptr;
    OrtStatus* st = api->CreateSession(env, wpath.c_str(), opts, &session);
    release_opts();
    if (!consume_ort_status(api, st, &err) || !session) {
        lumina::set_last_error("ORT CreateSession failed: " + err);
        return -4;
    }

    state->session = session;
    state->model_path = onnx_path;
    state->provider_used = chosen_ep;
    state->native_scale = native_scale_hint > 0 ? native_scale_hint : 4;

    st = api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &state->cpu_mem);
    if (!consume_ort_status(api, st, &err) || !state->cpu_mem) {
        lumina::set_last_error("ORT CreateCpuMemoryInfo failed: " + err);
        return -5;
    }

    OrtAllocator* allocator = nullptr;
    if (!consume_ort_status(api, api->GetAllocatorWithDefaultOptions(&allocator), &err) || !allocator) {
        lumina::set_last_error("ORT GetAllocatorWithDefaultOptions failed: " + err);
        return -5;
    }

    char* in_name = nullptr;
    char* out_name = nullptr;
    if (!consume_ort_status(api, api->SessionGetInputName(session, 0, allocator, &in_name), &err) || !in_name) {
        lumina::set_last_error("ORT SessionGetInputName failed: " + err);
        return -6;
    }
    state->input_name = in_name;
    api->AllocatorFree(allocator, in_name);

    if (!consume_ort_status(api, api->SessionGetOutputName(session, 0, allocator, &out_name), &err) || !out_name) {
        lumina::set_last_error("ORT SessionGetOutputName failed: " + err);
        return -6;
    }
    state->output_name = out_name;
    api->AllocatorFree(allocator, out_name);

    // Inspect input 0 dtype and static vs dynamic spatial dims
    OrtTypeInfo* in_type_info = nullptr;
    if (consume_ort_status(api, api->SessionGetInputTypeInfo(session, 0, &in_type_info)) && in_type_info) {
        const OrtTensorTypeAndShapeInfo* tinfo = nullptr;
        if (consume_ort_status(api, api->CastTypeInfoToTensorInfo(in_type_info, &tinfo)) && tinfo) {
            api->GetTensorElementType(tinfo, &state->input_type);
            size_t ndims = 0;
            if (consume_ort_status(api, api->GetDimensionsCount(tinfo, &ndims)) && ndims == 4) {
                int64_t dims[4] = {};
                if (consume_ort_status(api, api->GetDimensions(tinfo, dims, 4))) {
                    if (dims[2] > 0 && dims[3] > 0) {
                        state->fixed_h = static_cast<int32_t>(dims[2]);
                        state->fixed_w = static_cast<int32_t>(dims[3]);
                    }
                }
            }
        }
        api->ReleaseTypeInfo(in_type_info);
    }

    OrtTypeInfo* out_type_info = nullptr;
    if (consume_ort_status(api, api->SessionGetOutputTypeInfo(session, 0, &out_type_info)) && out_type_info) {
        const OrtTensorTypeAndShapeInfo* tinfo = nullptr;
        if (consume_ort_status(api, api->CastTypeInfoToTensorInfo(out_type_info, &tinfo)) && tinfo) {
            api->GetTensorElementType(tinfo, &state->output_type);
        }
        api->ReleaseTypeInfo(out_type_info);
    }

    // Dry-run geometry probe (64x64 or static input dims) to lock exact native scale
    const int32_t probe_w = state->fixed_w > 0 ? state->fixed_w : 64;
    const int32_t probe_h = state->fixed_h > 0 ? state->fixed_h : 64;
    std::vector<float> probe_in(static_cast<size_t>(3) * probe_w * probe_h, 0.5f);
    std::vector<float> probe_out;
    int32_t po_w = 0, po_h = 0;
    if (!run_ort_tile(*state, probe_in, probe_w, probe_h, probe_out, po_w, po_h, err)) {
        lumina::set_last_error("ORT geometry probe failed: " + err);
        return -7;
    }
    if (po_w > 0 && po_w % probe_w == 0) {
        state->native_scale = po_w / probe_w;
    }
    state->loaded = true;

    // Replace previous ORT session cleanly
    if (impl->ort_state && impl->ort_state_destroy) {
        impl->ort_state_destroy(impl->ort_state);
    }
    impl->ort_state = state.release();
    impl->ort_state_destroy = &destroy_ort_upscaler_state;
    impl->texture_width = 0;
    return 0;
#else
    (void)engine;
    (void)onnx_path;
    (void)native_scale_hint;
    lumina::set_last_error("ONNX Runtime backend not available on this platform");
    return -2;
#endif
} catch (const std::bad_alloc&) {
    report_ort_error("Out of memory in lumina_ort_load_upscaler");
    return -10;
} catch (const std::exception& e) {
    report_ort_error(e.what());
    return -11;
} catch (...) {
    report_ort_error("Unexpected exception in lumina_ort_load_upscaler");
    return -11;
}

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
) try {
    if (!engine || !src_pixels || !dst_pixels || src_w <= 0 || src_h <= 0 ||
        dst_w <= 0 || dst_h <= 0 || (channels != 3 && channels != 4)) {
        lumina::set_last_error("Invalid arguments to lumina_ort_upscale_frame_v2");
        return -1;
    }
#if defined(_WIN32) && defined(LUMINA_HAS_ORT_HEADERS) && LUMINA_HAS_ORT_HEADERS
    auto* impl = reinterpret_cast<lumina::EngineImpl*>(engine);
    std::lock_guard<std::mutex> lock(impl->infer_mutex);
    auto* st = static_cast<OrtUpscalerState*>(impl->ort_state);
    if (!st || !st->loaded) {
        lumina::set_last_error("No ONNX upscaler loaded on engine");
        return -2;
    }

    const LuminaPostProcessParams* base_post = v2 ? &v2->base : nullptr;
    const uint8_t* clean_src = src_pixels;
    if (base_post && base_post->demoire_strength > 0.001f) {
        impl->up_pre_buf.resize(static_cast<size_t>(src_w) * src_h * channels);
        lumina::apply_demoire_cpu(
            src_pixels, src_w, src_h, channels,
            base_post->demoire_strength, impl->up_pre_buf.data());
        clean_src = impl->up_pre_buf.data();
    }

    // Extract contiguous RGB24
    const size_t px_cnt = static_cast<size_t>(src_w) * src_h;
    std::vector<uint8_t> rgb_in(px_cnt * 3);
    if (channels == 3) {
        std::memcpy(rgb_in.data(), clean_src, px_cnt * 3);
    } else {
        #pragma omp parallel for schedule(static)
        for (int64_t i = 0; i < static_cast<int64_t>(px_cnt); ++i) {
            rgb_in[i * 3 + 0] = clean_src[i * 4 + 0];
            rgb_in[i * 3 + 1] = clean_src[i * 4 + 1];
            rgb_in[i * 3 + 2] = clean_src[i * 4 + 2];
        }
    }

    const int32_t native_w = src_w * st->native_scale;
    const int32_t native_h = src_h * st->native_scale;
    std::vector<uint8_t> native_rgb;
    std::string err;

    const int32_t tta_passes =
        (impl->upscaler_tta_mode == 8) ? 8 :
        (impl->upscaler_tta_mode == 4) ? 4 :
        (impl->upscaler_tta_mode == 2) ? 2 : 1;

    if (tta_passes == 1) {
        if (!run_ort_tiled_rgb(*st, impl->tile_size, rgb_in.data(), src_w, src_h, native_rgb, err)) {
            lumina::set_last_error("ORT inference failed: " + err);
            return -3;
        }
    } else {
        std::vector<uint16_t> acc(static_cast<size_t>(native_w) * native_h * 3, 0);
        std::vector<uint8_t> aug_in;
        std::vector<uint8_t> aug_out;
        for (int32_t op = 0; op < tta_passes; ++op) {
            int32_t aw = src_w, ah = src_h;
            if (op == 0) {
                if (!run_ort_tiled_rgb(*st, impl->tile_size, rgb_in.data(), src_w, src_h, aug_out, err)) {
                    lumina::set_last_error("ORT TTA pass 0 failed: " + err);
                    return -3;
                }
                ort_d4_inverse_accum(aug_out.data(), native_w, native_h, 0, acc.data(), native_w, native_h);
            } else {
                ort_d4_forward(rgb_in.data(), src_w, src_h, op, aug_in, aw, ah);
                if (!run_ort_tiled_rgb(*st, impl->tile_size, aug_in.data(), aw, ah, aug_out, err)) {
                    lumina::set_last_error("ORT TTA pass failed: " + err);
                    return -3;
                }
                ort_d4_inverse_accum(
                    aug_out.data(), aw * st->native_scale, ah * st->native_scale,
                    op, acc.data(), native_w, native_h);
            }
        }
        native_rgb.resize(static_cast<size_t>(native_w) * native_h * 3);
        const int32_t half = tta_passes / 2;
        #pragma omp parallel for schedule(static)
        for (int64_t i = 0; i < static_cast<int64_t>(native_rgb.size()); ++i) {
            native_rgb[i] = static_cast<uint8_t>((acc[i] + half) / tta_passes);
        }
    }

    // Resize to exact target dimensions (e.g., 4x SwinIR -> 2x/3x via Lanczos3)
    const size_t dst_px = static_cast<size_t>(dst_w) * dst_h;
    std::vector<uint8_t> sr_buf(dst_px * channels);
    if (native_w == dst_w && native_h == dst_h && channels == 3) {
        std::memcpy(sr_buf.data(), native_rgb.data(), dst_px * 3);
    } else if (channels == 3) {
        lumina::lanczos3_resize_rgba_or_rgb(
            native_rgb.data(), native_w, native_h, 3, sr_buf.data(), dst_w, dst_h);
    } else {
        std::vector<uint8_t> resized_rgb(dst_px * 3);
        lumina::lanczos3_resize_rgba_or_rgb(
            native_rgb.data(), native_w, native_h, 3, resized_rgb.data(), dst_w, dst_h);
        std::vector<uint8_t> src_a(px_cnt);
        std::vector<uint8_t> dst_a(dst_px);
        for (size_t i = 0; i < px_cnt; ++i) src_a[i] = clean_src[i * 4 + 3];
        lumina::lanczos3_resize_rgba_or_rgb(
            src_a.data(), src_w, src_h, 1, dst_a.data(), dst_w, dst_h);
        #pragma omp parallel for schedule(static)
        for (int64_t i = 0; i < static_cast<int64_t>(dst_px); ++i) {
            sr_buf[i * 4 + 0] = resized_rgb[i * 3 + 0];
            sr_buf[i * 4 + 1] = resized_rgb[i * 3 + 1];
            sr_buf[i * 4 + 2] = resized_rgb[i * 3 + 2];
            sr_buf[i * 4 + 3] = dst_a[i];
        }
    }

    LuminaPostProcessParams post_after{};
    if (base_post) {
        post_after = *base_post;
        post_after.demoire_strength = 0.0f;
    }
    const bool has_extra_post = v2 && (v2->clarity > 0.001f || v2->unsharp > 0.001f ||
        v2->detail > 0.001f || v2->edge > 0.001f);
    const bool need_post = (base_post != nullptr &&
        (post_after.denoise_strength > 0.001f || post_after.sharpen_strength > 0.001f ||
         post_after.deblock_enabled != 0 || post_after.anti_alias_enabled != 0)) ||
        has_extra_post;
    const bool need_restore = v2 != nullptr && target_scale > 1 &&
        (v2->reconstruction < 0.999f || v2->texture > 0.001f);

#if LUMINA_HAS_NCNN && NCNN_VULKAN
    if (impl->vulkan_ready && (need_restore || need_post)) {
        if (lumina::run_engine_restore_and_postprocess_vk(
                *impl, rgb_in.data(), src_w, src_h,
                sr_buf.data(), dst_w, dst_h, channels,
                need_restore, need_post ? &post_after : nullptr, v2, dst_pixels)) {
            return 0;
        }
    }
#endif
    if (need_post) {
        lumina::apply_postprocess_cpu(
            sr_buf.data(), dst_w, dst_h, channels, post_after, dst_pixels, v2);
    } else {
        std::memcpy(dst_pixels, sr_buf.data(), dst_px * channels);
    }
    return 0;
#else
    (void)engine; (void)src_pixels; (void)src_w; (void)src_h; (void)channels;
    (void)target_scale; (void)v2; (void)dst_pixels; (void)dst_w; (void)dst_h;
    lumina::set_last_error("ONNX Runtime backend not available on this platform");
    return -2;
#endif
} catch (const std::bad_alloc&) {
    report_ort_error("Out of memory in lumina_ort_upscale_frame_v2");
    return -10;
} catch (const std::exception& e) {
    report_ort_error(e.what());
    return -11;
} catch (...) {
    report_ort_error("Unexpected exception in lumina_ort_upscale_frame_v2");
    return -11;
}

// ============================================================================
// ONNX Runtime GPU AI Audio Vocal Separation (UVR MDX-Net, e.g. Kim_Vocal_2)
// Pure C++20 mixed-radix (Radix-3 * Radix-2) STFT/iSTFT + 50% overlap-add.
// ============================================================================
#if defined(_WIN32) && defined(LUMINA_HAS_ORT_HEADERS) && LUMINA_HAS_ORT_HEADERS
namespace {

struct MdxFftPlan {
    int32_t n_fft = 0;
    int32_t rad3 = 1;    // 3 for 6144 = 3 * 2048, or 1 for pure power-of-2
    int32_t sub_n = 0;   // power-of-2 sub-FFT length
    std::vector<int32_t> bitrev;
    std::vector<float> sub_cos_fwd;
    std::vector<float> sub_sin_fwd;
    std::vector<float> tw_cos_fwd; // twiddle W_N^k for k=0..sub_n-1
    std::vector<float> tw_sin_fwd;
    std::vector<float> tw2_cos_fwd; // twiddle W_N^(2k) for k=0..sub_n-1
    std::vector<float> tw2_sin_fwd;
    std::vector<float> hann;

    bool init(int32_t n) {
        if (n <= 0) return false;
        n_fft = n;
        if (n % 3 == 0) {
            rad3 = 3;
            sub_n = n / 3;
        } else {
            rad3 = 1;
            sub_n = n;
        }
        // sub_n must be a power of 2
        if (sub_n < 2 || (sub_n & (sub_n - 1)) != 0) return false;

        int32_t bits = 0;
        while ((1 << bits) < sub_n) ++bits;
        bitrev.assign(static_cast<size_t>(sub_n), 0);
        for (int32_t i = 0; i < sub_n; ++i) {
            int32_t r = 0;
            for (int32_t b = 0; b < bits; ++b) {
                r = (r << 1) | ((i >> b) & 1);
            }
            bitrev[static_cast<size_t>(i)] = r;
        }

        const double kTwoPi = 6.283185307179586476925286766559;
        sub_cos_fwd.resize(static_cast<size_t>(sub_n / 2));
        sub_sin_fwd.resize(static_cast<size_t>(sub_n / 2));
        for (int32_t i = 0; i < sub_n / 2; ++i) {
            const double ang = -kTwoPi * static_cast<double>(i) / static_cast<double>(sub_n);
            sub_cos_fwd[static_cast<size_t>(i)] = static_cast<float>(std::cos(ang));
            sub_sin_fwd[static_cast<size_t>(i)] = static_cast<float>(std::sin(ang));
        }

        if (rad3 == 3) {
            tw_cos_fwd.resize(static_cast<size_t>(sub_n));
            tw_sin_fwd.resize(static_cast<size_t>(sub_n));
            tw2_cos_fwd.resize(static_cast<size_t>(sub_n));
            tw2_sin_fwd.resize(static_cast<size_t>(sub_n));
            for (int32_t k = 0; k < sub_n; ++k) {
                const double a1 = -kTwoPi * static_cast<double>(k) / static_cast<double>(n_fft);
                const double a2 = -kTwoPi * static_cast<double>(2 * k) / static_cast<double>(n_fft);
                tw_cos_fwd[static_cast<size_t>(k)] = static_cast<float>(std::cos(a1));
                tw_sin_fwd[static_cast<size_t>(k)] = static_cast<float>(std::sin(a1));
                tw2_cos_fwd[static_cast<size_t>(k)] = static_cast<float>(std::cos(a2));
                tw2_sin_fwd[static_cast<size_t>(k)] = static_cast<float>(std::sin(a2));
            }
        }

        // Periodic Hann window (matches torch.hann_window(n_fft, periodic=True))
        hann.resize(static_cast<size_t>(n_fft));
        for (int32_t i = 0; i < n_fft; ++i) {
            hann[static_cast<size_t>(i)] = static_cast<float>(
                0.5 - 0.5 * std::cos(kTwoPi * static_cast<double>(i) / static_cast<double>(n_fft)));
        }
        return true;
    }

    void fft_pow2(float* re, float* im, bool inverse) const {
        const int32_t n = sub_n;
        for (int32_t i = 0; i < n; ++i) {
            const int32_t j = bitrev[static_cast<size_t>(i)];
            if (i < j) {
                std::swap(re[i], re[j]);
                std::swap(im[i], im[j]);
            }
        }
        const float sin_sign = inverse ? -1.0f : 1.0f;
        for (int32_t len = 2; len <= n; len <<= 1) {
            const int32_t half = len >> 1;
            const int32_t step = n / len;
            for (int32_t i = 0; i < n; i += len) {
                for (int32_t j = 0; j < half; ++j) {
                    const int32_t tw_idx = j * step;
                    const float wr = sub_cos_fwd[static_cast<size_t>(tw_idx)];
                    const float wi = sub_sin_fwd[static_cast<size_t>(tw_idx)] * sin_sign;
                    const int32_t u = i + j;
                    const int32_t v = u + half;
                    const float tr = re[v] * wr - im[v] * wi;
                    const float ti = re[v] * wi + im[v] * wr;
                    re[v] = re[u] - tr;
                    im[v] = im[u] - ti;
                    re[u] += tr;
                    im[u] += ti;
                }
            }
        }
    }

    void transform(
        const float* in_re,
        const float* in_im,
        float* out_re,
        float* out_im,
        bool inverse,
        std::vector<float>& scratch
    ) const {
        if (rad3 == 1) {
            std::memcpy(out_re, in_re, static_cast<size_t>(n_fft) * sizeof(float));
            if (in_im) {
                std::memcpy(out_im, in_im, static_cast<size_t>(n_fft) * sizeof(float));
            } else {
                std::memset(out_im, 0, static_cast<size_t>(n_fft) * sizeof(float));
            }
            fft_pow2(out_re, out_im, inverse);
            if (inverse) {
                const float inv_n = 1.0f / static_cast<float>(n_fft);
                for (int32_t i = 0; i < n_fft; ++i) {
                    out_re[i] *= inv_n;
                    out_im[i] *= inv_n;
                }
            }
            return;
        }

        // Mixed-radix N = 3 * M (M = sub_n)
        const int32_t M = sub_n;
        scratch.resize(static_cast<size_t>(6 * M));
        float* r0 = scratch.data();
        float* i0 = r0 + M;
        float* r1 = i0 + M;
        float* i1 = r1 + M;
        float* r2 = i1 + M;
        float* i2 = r2 + M;

        for (int32_t m = 0; m < M; ++m) {
            const int32_t p = 3 * m;
            r0[m] = in_re[p];
            r1[m] = in_re[p + 1];
            r2[m] = in_re[p + 2];
            if (in_im) {
                i0[m] = in_im[p];
                i1[m] = in_im[p + 1];
                i2[m] = in_im[p + 2];
            } else {
                i0[m] = 0.0f;
                i1[m] = 0.0f;
                i2[m] = 0.0f;
            }
        }

        fft_pow2(r0, i0, inverse);
        fft_pow2(r1, i1, inverse);
        fft_pow2(r2, i2, inverse);

        const float sin_sign = inverse ? -1.0f : 1.0f;
        // 3-point DFT butterfly constants: W3^1 = -0.5 - i * sqrt(3)/2 (forward)
        const float kSqrt3Half = 0.86602540378443864676f * (inverse ? 1.0f : -1.0f);
        const float scale = inverse ? (1.0f / static_cast<float>(n_fft)) : 1.0f;

        for (int32_t k = 0; k < M; ++k) {
            const float w1r = tw_cos_fwd[static_cast<size_t>(k)];
            const float w1i = tw_sin_fwd[static_cast<size_t>(k)] * sin_sign;
            const float w2r = tw2_cos_fwd[static_cast<size_t>(k)];
            const float w2i = tw2_sin_fwd[static_cast<size_t>(k)] * sin_sign;

            const float a_r = r0[k];
            const float a_i = i0[k];
            const float b_r = r1[k] * w1r - i1[k] * w1i;
            const float b_i = r1[k] * w1i + i1[k] * w1r;
            const float c_r = r2[k] * w2r - i2[k] * w2i;
            const float c_i = r2[k] * w2i + i2[k] * w2r;

            const float sum_bc_r = b_r + c_r;
            const float sum_bc_i = b_i + c_i;
            const float diff_bc_r = b_r - c_r;
            const float diff_bc_i = b_i - c_i;

            out_re[k] = (a_r + sum_bc_r) * scale;
            out_im[k] = (a_i + sum_bc_i) * scale;

            const float mid_r = a_r - 0.5f * sum_bc_r;
            const float mid_i = a_i - 0.5f * sum_bc_i;
            const float rot_r = -kSqrt3Half * diff_bc_i;
            const float rot_i = kSqrt3Half * diff_bc_r;

            out_re[k + M] = (mid_r + rot_r) * scale;
            out_im[k + M] = (mid_i + rot_i) * scale;
            out_re[k + 2 * M] = (mid_r - rot_r) * scale;
            out_im[k + 2 * M] = (mid_i - rot_i) * scale;
        }
    }
};

static inline float reflect_sample(const float* ch_buf, int32_t len, int32_t idx) {
    if (len <= 1) return ch_buf[0];
    while (idx < 0 || idx >= len) {
        if (idx < 0) idx = -idx;
        if (idx >= len) idx = 2 * len - 2 - idx;
    }
    return ch_buf[idx];
}

} // namespace
#endif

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
) try {
    if (!onnx_model_path || onnx_model_path[0] == '\0' ||
        !interleaved_stereo_in || !vocals_out || num_samples <= 0) {
        lumina::set_last_error("Invalid arguments to lumina_ort_separate_vocals_f32");
        return -1;
    }
#if defined(_WIN32) && defined(LUMINA_HAS_ORT_HEADERS) && LUMINA_HAS_ORT_HEADERS
    if (n_fft <= 0) n_fft = 6144;
    if (hop_length <= 0) hop_length = 1024;
    if (dim_f <= 0) dim_f = 3072;
    if (dim_t <= 0) dim_t = 256;
    if (compensate <= 0.0f) compensate = 1.009f;

    MdxFftPlan fft;
    if (!fft.init(n_fft) || dim_f > n_fft / 2 + 1) {
        lumina::set_last_error("Unsupported n_fft / dim_f in lumina_ort_separate_vocals_f32");
        return -2;
    }

    const OrtApi* api = nullptr;
    OrtEnv* env = nullptr;
    bool has_cuda = false;
    bool has_dml = false;
    std::string err;
    {
        std::lock_guard<std::mutex> lock(g_ort.mutex);
        env = acquire_ort_env_locked(err);
        if (!env) {
            lumina::set_last_error(err.empty()
                ? "ONNX Runtime optional DLL not found"
                : err);
            return -3;
        }
        api = g_ort.api;
        has_cuda = g_ort.has_cuda;
        has_dml = g_ort.has_dml;
    }

    struct EnvGuard {
        ~EnvGuard() { release_ort_env_ref(); }
    } env_guard;

    OrtSessionOptions* opts = nullptr;
    if (!consume_ort_status(api, api->CreateSessionOptions(&opts), &err) || !opts) {
        lumina::set_last_error("ORT CreateSessionOptions failed: " + err);
        return -4;
    }
    struct OptsGuard {
        const OrtApi* a;
        OrtSessionOptions* o;
        ~OptsGuard() { if (a && o) a->ReleaseSessionOptions(o); }
    } opts_guard{api, opts};

    api->SetSessionGraphOptimizationLevel(opts, ORT_ENABLE_ALL);
    api->SetIntraOpNumThreads(opts, 4);
    api->SetInterOpNumThreads(opts, 1);

    bool gpu_attached = false;
    if (has_cuda && !gpu_attached) {
        OrtCUDAProviderOptionsV2* cuda_opts = nullptr;
        if (consume_ort_status(api, api->CreateCUDAProviderOptions(&cuda_opts)) && cuda_opts) {
            if (consume_ort_status(api, api->SessionOptionsAppendExecutionProvider_CUDA_V2(opts, cuda_opts))) {
                gpu_attached = true;
            }
            api->ReleaseCUDAProviderOptions(cuda_opts);
        }
    }
    if (has_dml && !gpu_attached) {
        api->SetSessionExecutionMode(opts, ORT_SEQUENTIAL);
        api->DisableMemPattern(opts);
        const void* raw_dml = nullptr;
        if (consume_ort_status(api, api->GetExecutionProviderApi("DML", ORT_API_VERSION, &raw_dml)) && raw_dml) {
            const auto* dml = static_cast<const LuminaOrtDmlApi*>(raw_dml);
            LuminaOrtDmlDeviceOptions dml_opts{};
            dml_opts.Preference = kOrtDmlPerfHighPerformance;
            dml_opts.Filter = kOrtDmlFilterGpu;
            if (dml->SessionOptionsAppendExecutionProvider_DML2 &&
                consume_ort_status(api, dml->SessionOptionsAppendExecutionProvider_DML2(opts, &dml_opts))) {
                gpu_attached = true;
            } else if (dml->SessionOptionsAppendExecutionProvider_DML &&
                       consume_ort_status(api, dml->SessionOptionsAppendExecutionProvider_DML(opts, 0))) {
                gpu_attached = true;
            }
        }
    }

    const std::wstring wpath = utf8_to_wide(onnx_model_path);
    OrtSession* session = nullptr;
    OrtStatus* st = api->CreateSession(env, wpath.c_str(), opts, &session);
    if (!consume_ort_status(api, st, &err) || !session) {
        lumina::set_last_error("ORT audio session creation failed: " + err);
        return -5;
    }
    struct SessionGuard {
        const OrtApi* a;
        OrtSession* s;
        OrtMemoryInfo* mem = nullptr;
        ~SessionGuard() {
            if (a && mem) a->ReleaseMemoryInfo(mem);
            if (a && s) a->ReleaseSession(s);
        }
    } sg{api, session, nullptr};

    st = api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &sg.mem);
    if (!consume_ort_status(api, st, &err) || !sg.mem) {
        lumina::set_last_error("ORT CreateCpuMemoryInfo failed: " + err);
        return -6;
    }

    OrtAllocator* allocator = nullptr;
    if (!consume_ort_status(api, api->GetAllocatorWithDefaultOptions(&allocator), &err) || !allocator) {
        lumina::set_last_error("ORT GetAllocatorWithDefaultOptions failed: " + err);
        return -6;
    }

    char* in_name_raw = nullptr;
    char* out_name_raw = nullptr;
    st = api->SessionGetInputName(session, 0, allocator, &in_name_raw);
    if (!consume_ort_status(api, st, &err) || !in_name_raw) {
        lumina::set_last_error("ORT audio input name query failed: " + err);
        return -7;
    }
    std::string in_name(in_name_raw);
    (void)allocator->Free(allocator, in_name_raw);

    st = api->SessionGetOutputName(session, 0, allocator, &out_name_raw);
    if (!consume_ort_status(api, st, &err) || !out_name_raw) {
        lumina::set_last_error("ORT audio output name query failed: " + err);
        return -7;
    }
    std::string out_name(out_name_raw);
    (void)allocator->Free(allocator, out_name_raw);

    // Deinterleave input audio into planar L/R with reflection edge padding for seamless chunking
    const int32_t chunk_size = hop_length * (dim_t - 1);
    const int32_t half_fft = n_fft / 2;
    const int32_t trim = n_fft / 2;
    const int32_t gen_size = chunk_size - 2 * trim;
    // 67% overlap (3x coverage) eliminates boundary vocal drop-outs on both short previews & full tracks
    const int32_t step = std::max(hop_length, gen_size / 3);

    // Pad input by `trim` on the left and `chunk_size` on the right using reflection padding
    // (avoids dead-zero boundary attenuation on short 12-15s preview clips).
    const int32_t pad_left = trim;
    const int32_t pad_right = chunk_size;
    const int32_t padded_len = pad_left + num_samples + pad_right;
    std::vector<float> in_l(static_cast<size_t>(padded_len), 0.0f);
    std::vector<float> in_r(static_cast<size_t>(padded_len), 0.0f);
    for (int32_t i = 0; i < num_samples; ++i) {
        in_l[static_cast<size_t>(pad_left + i)] = interleaved_stereo_in[static_cast<size_t>(i) * 2 + 0];
        in_r[static_cast<size_t>(pad_left + i)] = interleaved_stereo_in[static_cast<size_t>(i) * 2 + 1];
    }
    if (num_samples > 1) {
        for (int32_t i = 0; i < pad_left; ++i) {
            const int32_t src_i = std::min(num_samples - 1, pad_left - i);
            in_l[static_cast<size_t>(i)] = in_l[static_cast<size_t>(pad_left + src_i)];
            in_r[static_cast<size_t>(i)] = in_r[static_cast<size_t>(pad_left + src_i)];
        }
        const int32_t right_reflect = std::min(trim, num_samples - 1);
        for (int32_t i = 0; i < right_reflect; ++i) {
            const int32_t src_i = std::max(0, num_samples - 2 - i);
            in_l[static_cast<size_t>(pad_left + num_samples + i)] = in_l[static_cast<size_t>(pad_left + src_i)];
            in_r[static_cast<size_t>(pad_left + num_samples + i)] = in_r[static_cast<size_t>(pad_left + src_i)];
        }
    }

    std::vector<float> acc_l(static_cast<size_t>(num_samples), 0.0f);
    std::vector<float> acc_r(static_cast<size_t>(num_samples), 0.0f);
    std::vector<float> acc_w(static_cast<size_t>(num_samples), 0.0f);

    // Precompute raised-cosine crossfade window across valid interior `gen_size`
    std::vector<float> chunk_win(static_cast<size_t>(gen_size), 1.0f);
    const int32_t fade = std::min(gen_size / 4, step / 2);
    const double kPi = 3.14159265358979323846;
    for (int32_t i = 0; i < fade; ++i) {
        const float w = static_cast<float>(0.5 - 0.5 * std::cos(kPi * (i + 0.5) / fade));
        chunk_win[static_cast<size_t>(i)] = w;
        chunk_win[static_cast<size_t>(gen_size - 1 - i)] = w;
    }

    std::vector<int32_t> starts;
    for (int32_t s = 0; s < num_samples; s += step) {
        starts.push_back(s);
        if (s + gen_size >= num_samples) break;
    }
    if (starts.empty()) starts.push_back(0);

    const size_t tensor_elems = static_cast<size_t>(4) * dim_f * dim_t;
    std::vector<float> stft_tensor(tensor_elems, 0.0f);
    const int64_t tensor_shape[4] = {1, 4, dim_f, dim_t};
    const char* in_names[1] = {in_name.c_str()};
    const char* out_names[1] = {out_name.c_str()};

    std::vector<float> chunk_out_l(static_cast<size_t>(chunk_size), 0.0f);
    std::vector<float> chunk_out_r(static_cast<size_t>(chunk_size), 0.0f);
    std::vector<float> istft_wsum(static_cast<size_t>(chunk_size), 0.0f);

    // Precompute exact iSTFT window normalization denominator (constant across all chunks)
    for (int32_t t = 0; t < dim_t; ++t) {
        const int32_t center = t * hop_length;
        for (int32_t k = 0; k < n_fft; ++k) {
            const int32_t pos = center - half_fft + k;
            if (pos >= 0 && pos < chunk_size) {
                const float w = fft.hann[static_cast<size_t>(k)];
                istft_wsum[static_cast<size_t>(pos)] += w * w;
            }
        }
    }

    for (size_t ci = 0; ci < starts.size(); ++ci) {
        if (cancel_flag && *cancel_flag != 0) {
            lumina::set_last_error("Audio separation cancelled");
            return -99;
        }
        if (progress_cb) {
            const double p = static_cast<double>(ci) / static_cast<double>(starts.size());
            if (progress_cb(p, user_data) != 0) {
                lumina::set_last_error("Audio separation cancelled");
                return -99;
            }
        }

        const int32_t out_offset = starts[ci];
        const float* seg_l = in_l.data() + out_offset; // starts at pad_left - trim + out_offset = out_offset
        const float* seg_r = in_r.data() + out_offset;

        // Per-chunk linear gain normalization into Kim_Vocal_2's optimal [-1.5 dBFS] dynamic range
        // so quiet spoken/whispered vocal segments are never gated out; exact inverse applied after iSTFT.
        float chunk_peak = 0.0f;
        for (int32_t k = 0; k < chunk_size; ++k) {
            const float al = std::abs(seg_l[k]);
            const float ar = std::abs(seg_r[k]);
            if (al > chunk_peak) chunk_peak = al;
            if (ar > chunk_peak) chunk_peak = ar;
        }
        const float chunk_gain = (chunk_peak > 0.002f && chunk_peak < 0.72f)
            ? std::min(0.82f / chunk_peak, 16.0f)
            : 1.0f;
        const float inv_chunk_gain = 1.0f / chunk_gain;

        // Parallel forward STFT for Left & Right channels across `dim_t` frames
        #pragma omp parallel
        {
            std::vector<float> frame_in(static_cast<size_t>(n_fft));
            std::vector<float> spec_re(static_cast<size_t>(n_fft));
            std::vector<float> spec_im(static_cast<size_t>(n_fft));
            std::vector<float> scratch;

            #pragma omp for schedule(static)
            for (int32_t t = 0; t < dim_t; ++t) {
                const int32_t center = t * hop_length;
                for (int32_t ch = 0; ch < 2; ++ch) {
                    const float* seg = (ch == 0) ? seg_l : seg_r;
                    for (int32_t k = 0; k < n_fft; ++k) {
                        const int32_t idx = center - half_fft + k;
                        frame_in[static_cast<size_t>(k)] =
                            reflect_sample(seg, chunk_size, idx) * chunk_gain * fft.hann[static_cast<size_t>(k)];
                    }
                    fft.transform(frame_in.data(), nullptr, spec_re.data(), spec_im.data(), false, scratch);
                    float* dst_re = stft_tensor.data() + static_cast<size_t>(ch * 2 + 0) * dim_f * dim_t;
                    float* dst_im = stft_tensor.data() + static_cast<size_t>(ch * 2 + 1) * dim_f * dim_t;
                    for (int32_t f = 0; f < dim_f; ++f) {
                        dst_re[static_cast<size_t>(f) * dim_t + t] = spec_re[static_cast<size_t>(f)];
                        dst_im[static_cast<size_t>(f) * dim_t + t] = spec_im[static_cast<size_t>(f)];
                    }
                }
            }
        }

        OrtValue* in_tensor = nullptr;
        st = api->CreateTensorWithDataAsOrtValue(
            sg.mem,
            stft_tensor.data(),
            tensor_elems * sizeof(float),
            tensor_shape,
            4,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
            &in_tensor);
        if (!consume_ort_status(api, st, &err) || !in_tensor) {
            lumina::set_last_error("ORT audio input tensor creation failed: " + err);
            return -8;
        }

        OrtValue* out_tensor = nullptr;
        st = api->Run(session, nullptr, in_names, &in_tensor, 1, out_names, 1, &out_tensor);
        api->ReleaseValue(in_tensor);
        if (!consume_ort_status(api, st, &err) || !out_tensor) {
            lumina::set_last_error("ORT audio inference failed: " + err);
            return -9;
        }

        float* out_data = nullptr;
        st = api->GetTensorMutableData(out_tensor, reinterpret_cast<void**>(&out_data));
        if (!consume_ort_status(api, st, &err) || !out_data) {
            api->ReleaseValue(out_tensor);
            lumina::set_last_error("ORT audio output tensor read failed: " + err);
            return -10;
        }

        // Parallel inverse STFT per frame, then overlap-add into chunk_out_l/r
        std::fill(chunk_out_l.begin(), chunk_out_l.end(), 0.0f);
        std::fill(chunk_out_r.begin(), chunk_out_r.end(), 0.0f);

        std::vector<float> ifft_frames_l(static_cast<size_t>(dim_t) * n_fft);
        std::vector<float> ifft_frames_r(static_cast<size_t>(dim_t) * n_fft);

        #pragma omp parallel
        {
            std::vector<float> full_re(static_cast<size_t>(n_fft), 0.0f);
            std::vector<float> full_im(static_cast<size_t>(n_fft), 0.0f);
            std::vector<float> time_re(static_cast<size_t>(n_fft));
            std::vector<float> time_im(static_cast<size_t>(n_fft));
            std::vector<float> scratch;

            #pragma omp for schedule(static)
            for (int32_t t = 0; t < dim_t; ++t) {
                for (int32_t ch = 0; ch < 2; ++ch) {
                    const float* src_re = out_data + static_cast<size_t>(ch * 2 + 0) * dim_f * dim_t;
                    const float* src_im = out_data + static_cast<size_t>(ch * 2 + 1) * dim_f * dim_t;
                    std::fill(full_re.begin(), full_re.end(), 0.0f);
                    std::fill(full_im.begin(), full_im.end(), 0.0f);

                    full_re[0] = src_re[t];
                    full_im[0] = 0.0f;
                    const int32_t max_pos_f = std::min(dim_f, half_fft);
                    for (int32_t f = 1; f < max_pos_f; ++f) {
                        const float r = src_re[static_cast<size_t>(f) * dim_t + t];
                        const float im = src_im[static_cast<size_t>(f) * dim_t + t];
                        full_re[static_cast<size_t>(f)] = r;
                        full_im[static_cast<size_t>(f)] = im;
                        full_re[static_cast<size_t>(n_fft - f)] = r;
                        full_im[static_cast<size_t>(n_fft - f)] = -im;
                    }
                    if (dim_f > half_fft) {
                        full_re[static_cast<size_t>(half_fft)] =
                            src_re[static_cast<size_t>(half_fft) * dim_t + t];
                        full_im[static_cast<size_t>(half_fft)] = 0.0f;
                    }

                    fft.transform(full_re.data(), full_im.data(), time_re.data(), time_im.data(), true, scratch);
                    float* dst_frame = (ch == 0 ? ifft_frames_l.data() : ifft_frames_r.data()) +
                        static_cast<size_t>(t) * n_fft;
                    for (int32_t k = 0; k < n_fft; ++k) {
                        dst_frame[static_cast<size_t>(k)] =
                            time_re[static_cast<size_t>(k)] * fft.hann[static_cast<size_t>(k)];
                    }
                }
            }
        }
        api->ReleaseValue(out_tensor);

        for (int32_t t = 0; t < dim_t; ++t) {
            const int32_t center = t * hop_length;
            const float* fl = ifft_frames_l.data() + static_cast<size_t>(t) * n_fft;
            const float* fr = ifft_frames_r.data() + static_cast<size_t>(t) * n_fft;
            for (int32_t k = 0; k < n_fft; ++k) {
                const int32_t pos = center - half_fft + k;
                if (pos >= 0 && pos < chunk_size) {
                    chunk_out_l[static_cast<size_t>(pos)] += fl[static_cast<size_t>(k)];
                    chunk_out_r[static_cast<size_t>(pos)] += fr[static_cast<size_t>(k)];
                }
            }
        }

        // Accumulate valid interior [trim .. trim + gen_size) into final output
        for (int32_t i = 0; i < gen_size; ++i) {
            const int32_t dst_idx = out_offset + i;
            if (dst_idx >= num_samples) break;
            const int32_t cpos = trim + i;
            const float inv_w = istft_wsum[static_cast<size_t>(cpos)] > 1e-6f
                ? (1.0f / istft_wsum[static_cast<size_t>(cpos)])
                : 0.0f;
            const float cw = chunk_win[static_cast<size_t>(i)];
            acc_l[static_cast<size_t>(dst_idx)] += chunk_out_l[static_cast<size_t>(cpos)] * inv_w * inv_chunk_gain * cw;
            acc_r[static_cast<size_t>(dst_idx)] += chunk_out_r[static_cast<size_t>(cpos)] * inv_w * inv_chunk_gain * cw;
            acc_w[static_cast<size_t>(dst_idx)] += cw;
        }
    }

    // Write final compensated vocals and exact phase-preserving instrumental (orig - vocals)
    for (int32_t i = 0; i < num_samples; ++i) {
        const float inv = acc_w[static_cast<size_t>(i)] > 1e-6f
            ? (compensate / acc_w[static_cast<size_t>(i)])
            : 0.0f;
        const float vl = std::clamp(acc_l[static_cast<size_t>(i)] * inv, -1.0f, 1.0f);
        const float vr = std::clamp(acc_r[static_cast<size_t>(i)] * inv, -1.0f, 1.0f);
        vocals_out[static_cast<size_t>(i) * 2 + 0] = vl;
        vocals_out[static_cast<size_t>(i) * 2 + 1] = vr;
        if (instrumental_out) {
            const float ol = interleaved_stereo_in[static_cast<size_t>(i) * 2 + 0];
            const float or_ = interleaved_stereo_in[static_cast<size_t>(i) * 2 + 1];
            instrumental_out[static_cast<size_t>(i) * 2 + 0] = std::clamp(ol - vl, -1.0f, 1.0f);
            instrumental_out[static_cast<size_t>(i) * 2 + 1] = std::clamp(or_ - vr, -1.0f, 1.0f);
        }
    }
    if (progress_cb) {
        progress_cb(1.0, user_data);
    }
    return 0;
#else
    (void)onnx_model_path; (void)interleaved_stereo_in; (void)num_samples;
    (void)vocals_out; (void)instrumental_out; (void)n_fft; (void)hop_length;
    (void)dim_f; (void)dim_t; (void)compensate; (void)cancel_flag;
    (void)progress_cb; (void)user_data;
    lumina::set_last_error("ONNX Runtime audio separation not available on this platform");
    return -2;
#endif
} catch (const std::bad_alloc&) {
    report_ort_error("Out of memory in lumina_ort_separate_vocals_f32");
    return -10;
} catch (const std::exception& e) {
    report_ort_error(e.what());
    return -11;
} catch (...) {
    report_ort_error("Unexpected exception in lumina_ort_separate_vocals_f32");
    return -11;
}

} // extern "C"
