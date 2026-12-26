#include "lumina_ncnn.h"

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <objbase.h>
#include <shobjidl.h>

#include <algorithm>
#include <cstring>
#include <string>
#include <vector>

namespace {

struct ThreadComGuard {
    bool should_uninit = false;
    bool ok = false;

    ThreadComGuard() {
        const HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
        if (hr == S_OK || hr == S_FALSE) {
            should_uninit = true;
            ok = true;
        } else if (hr == RPC_E_CHANGED_MODE) {
            // Thread already initialized COM in another apartment mode; still usable.
            should_uninit = false;
            ok = true;
        }
    }

    ~ThreadComGuard() {
        if (should_uninit) {
            CoUninitialize();
        }
    }
};

bool ensure_thread_com() {
    thread_local ThreadComGuard guard;
    return guard.ok;
}

} // namespace

extern "C" {

LUMINA_API int32_t lumina_win_shell_thumbnail(
    const char* utf8_path,
    int32_t max_size,
    uint8_t* out_rgba,
    int32_t max_bytes,
    int32_t* out_w,
    int32_t* out_h
) {
    if (!utf8_path || !*utf8_path || !out_rgba || !out_w || !out_h) {
        return -1;
    }
    if (max_size < 16 || max_size > 1024 || max_bytes <= 0) {
        return -2;
    }
    if (!ensure_thread_com()) {
        return -3;
    }

    const int wlen = MultiByteToWideChar(CP_UTF8, 0, utf8_path, -1, nullptr, 0);
    if (wlen <= 1) {
        return -4;
    }
    std::wstring wpath(static_cast<size_t>(wlen), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, utf8_path, -1, wpath.data(), wlen);

    IShellItemImageFactory* factory = nullptr;
    HRESULT hr = SHCreateItemFromParsingName(
        wpath.c_str(),
        nullptr,
        IID_PPV_ARGS(&factory)
    );
    if (FAILED(hr) || !factory) {
        return -5;
    }

    SIZE req_size{max_size, max_size};
    HBITMAP hbmp = nullptr;
    // THUMBNAILONLY ensures we only accept real decoded/cached media thumbnails
    // and never generic OS file icons (so unsupported formats fall back cleanly).
    hr = factory->GetImage(
        req_size,
        SIIGBF_RESIZETOFIT | SIIGBF_THUMBNAILONLY,
        &hbmp
    );
    factory->Release();
    if (FAILED(hr) || !hbmp) {
        return -6;
    }

    BITMAP bm{};
    if (GetObjectW(hbmp, sizeof(bm), &bm) == 0 || bm.bmWidth <= 0 || bm.bmHeight <= 0) {
        DeleteObject(hbmp);
        return -7;
    }

    const int32_t w = bm.bmWidth;
    const int32_t h = bm.bmHeight;
    const int64_t required = static_cast<int64_t>(w) * static_cast<int64_t>(h) * 4;
    if (required <= 0 || required > max_bytes) {
        DeleteObject(hbmp);
        return -8;
    }

    BITMAPINFO bmi{};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = w;
    bmi.bmiHeader.biHeight = -h; // Top-down DIB
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    HDC hdc = GetDC(nullptr);
    const int scanlines = GetDIBits(hdc, hbmp, 0, static_cast<UINT>(h), out_rgba, &bmi, DIB_RGB_COLORS);
    ReleaseDC(nullptr, hdc);
    DeleteObject(hbmp);

    if (scanlines <= 0) {
        return -9;
    }

    // Swizzle BGRA -> RGBA and normalize opaque alpha when GDI writes A=0
    // (common for JPEG / video frame thumbnails returned by Shell).
    const size_t pixel_count = static_cast<size_t>(w) * static_cast<size_t>(h);
    bool any_nonzero_alpha = false;
    for (size_t i = 0; i < pixel_count; ++i) {
        uint8_t* px = out_rgba + i * 4;
        const uint8_t b = px[0];
        px[0] = px[2];
        px[2] = b;
        if (px[3] != 0) {
            any_nonzero_alpha = true;
        }
    }
    if (!any_nonzero_alpha) {
        for (size_t i = 0; i < pixel_count; ++i) {
            out_rgba[i * 4 + 3] = 255;
        }
    }

    *out_w = w;
    *out_h = h;
    return 0;
}

} // extern "C"

#else

extern "C" {

LUMINA_API int32_t lumina_win_shell_thumbnail(
    const char* /*utf8_path*/,
    int32_t /*max_size*/,
    uint8_t* /*out_rgba*/,
    int32_t /*max_bytes*/,
    int32_t* /*out_w*/,
    int32_t* /*out_h*/
) {
    return -100;
}

} // extern "C"

#endif
