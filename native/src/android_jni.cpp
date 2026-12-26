#if defined(__ANDROID__)
#include "lumina_ncnn.h"

#include <jni.h>
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <limits>
#include <string>
#if defined(_OPENMP)
#include <omp.h>
#endif

namespace {

inline uint8_t clamp_u8_int(int v) noexcept {
    if (v < 0) return 0;
    if (v > 255) return 255;
    return static_cast<uint8_t>(v);
}

std::string jstring_to_utf8(JNIEnv* env, jstring s) noexcept {
    if (!s || env->ExceptionCheck()) return {};
    const char* chars = env->GetStringUTFChars(s, nullptr);
    if (!chars) {
        if (env->ExceptionCheck()) env->ExceptionClear();
        return {};
    }
    std::string out;
    try {
        out.assign(chars);
    } catch (...) {
        out.clear();
    }
    env->ReleaseStringUTFChars(s, chars);
    return out;
}

bool checked_mul_i64(int64_t a, int64_t b, int64_t& out) noexcept {
    if (a < 0 || b < 0) return false;
    if (a == 0 || b == 0) {
        out = 0;
        return true;
    }
    if (a > std::numeric_limits<int64_t>::max() / b) return false;
    out = a * b;
    return true;
}

bool checked_plane_end(
    int64_t maxRow,
    int64_t rowStride,
    int64_t maxCol,
    int64_t pixelStride,
    int64_t capacity
) noexcept {
    if (maxRow < 0 || maxCol < 0 || rowStride <= 0 || pixelStride <= 0 || capacity <= 0) {
        return false;
    }
    int64_t rowOff = 0;
    int64_t colOff = 0;
    if (!checked_mul_i64(maxRow, rowStride, rowOff)) return false;
    if (!checked_mul_i64(maxCol, pixelStride, colOff)) return false;
    if (rowOff > std::numeric_limits<int64_t>::max() - colOff) return false;
    const int64_t lastIdx = rowOff + colOff;
    return lastIdx >= 0 && lastIdx < capacity;
}

} // namespace

extern "C" {

JNIEXPORT jint JNICALL
Java_com_luminascale_lumina_1scale_MediaCodecBridge_nativeSetVkCacheDir(
    JNIEnv* env, jclass, jstring cacheDir
) {
    const std::string dir = jstring_to_utf8(env, cacheDir);
    if (dir.empty()) return -1;
    return lumina_set_pipeline_cache_dir(dir.c_str());
}

JNIEXPORT jlong JNICALL
Java_com_luminascale_lumina_1scale_MediaCodecBridge_nativeCreateEngine(
    JNIEnv*, jclass, jint gpuIndex, jint tileSize, jint useFp16
) {
    LuminaEngine* eng = lumina_engine_create(gpuIndex, tileSize, useFp16);
    return static_cast<jlong>(reinterpret_cast<uintptr_t>(eng));
}

JNIEXPORT void JNICALL
Java_com_luminascale_lumina_1scale_MediaCodecBridge_nativeDestroyEngine(
    JNIEnv*, jclass, jlong enginePtr
) {
    if (enginePtr != 0) {
        lumina_engine_destroy(
            reinterpret_cast<LuminaEngine*>(static_cast<uintptr_t>(enginePtr)));
    }
}

JNIEXPORT jint JNICALL
Java_com_luminascale_lumina_1scale_MediaCodecBridge_nativeLoadUpscaler(
    JNIEnv* env, jclass, jlong enginePtr, jstring paramPath, jstring binPath, jint nativeScale
) {
    if (enginePtr == 0) return -1;
    const std::string p = jstring_to_utf8(env, paramPath);
    const std::string b = jstring_to_utf8(env, binPath);
    if (p.empty() || b.empty()) return -2;
    return lumina_load_upscaler(
        reinterpret_cast<LuminaEngine*>(static_cast<uintptr_t>(enginePtr)),
        p.c_str(),
        b.c_str(),
        nativeScale
    );
}

JNIEXPORT jint JNICALL
Java_com_luminascale_lumina_1scale_MediaCodecBridge_nativeLoadDemoire(
    JNIEnv* env, jclass, jlong enginePtr, jstring paramPath, jstring binPath
) {
    if (enginePtr == 0) return -1;
    const std::string p = jstring_to_utf8(env, paramPath);
    const std::string b = jstring_to_utf8(env, binPath);
    if (p.empty() || b.empty()) return -2;
    return lumina_load_demoire(
        reinterpret_cast<LuminaEngine*>(static_cast<uintptr_t>(enginePtr)),
        p.c_str(),
        b.c_str()
    );
}

JNIEXPORT jint JNICALL
Java_com_luminascale_lumina_1scale_MediaCodecBridge_nativeLoadRife(
    JNIEnv* env, jclass, jlong enginePtr, jstring paramPath, jstring binPath, jint uhdMode
) {
    if (enginePtr == 0) return -1;
    const std::string p = jstring_to_utf8(env, paramPath);
    const std::string b = jstring_to_utf8(env, binPath);
    if (p.empty() || b.empty()) return -2;
    return lumina_load_rife(
        reinterpret_cast<LuminaEngine*>(static_cast<uintptr_t>(enginePtr)),
        p.c_str(),
        b.c_str(),
        uhdMode
    );
}

JNIEXPORT jint JNICALL
Java_com_luminascale_lumina_1scale_MediaCodecBridge_nativeUpscaleRgb(
    JNIEnv* env,
    jclass,
    jlong enginePtr,
    jobject srcRgbBuf,
    jint srcW,
    jint srcH,
    jint targetScale,
    jobject dstRgbBuf,
    jint dstW,
    jint dstH,
    jfloat denoise,
    jfloat sharpen,
    jfloat demoire,
    jint deblock,
    jint antiAlias
) {
    if (enginePtr == 0 || !srcRgbBuf || !dstRgbBuf || srcW <= 0 || srcH <= 0 ||
        dstW <= 0 || dstH <= 0) {
        return -1;
    }
    const auto* src = static_cast<const uint8_t*>(env->GetDirectBufferAddress(srcRgbBuf));
    auto* dst = static_cast<uint8_t*>(env->GetDirectBufferAddress(dstRgbBuf));
    const int64_t srcCap = env->GetDirectBufferCapacity(srcRgbBuf);
    const int64_t dstCap = env->GetDirectBufferCapacity(dstRgbBuf);
    int64_t srcPx = 0, needSrc = 0, dstPx = 0, needDst = 0;
    if (!checked_mul_i64(srcW, srcH, srcPx) || !checked_mul_i64(srcPx, 3, needSrc) ||
        !checked_mul_i64(dstW, dstH, dstPx) || !checked_mul_i64(dstPx, 3, needDst)) {
        return -2;
    }
    if (!src || !dst || srcCap < needSrc || dstCap < needDst) {
        return -2;
    }

    LuminaPostProcessParams post{};
    post.denoise_strength = denoise;
    post.sharpen_strength = sharpen;
    post.deblock_enabled = deblock;
    post.anti_alias_enabled = antiAlias;
    post.demoire_strength = demoire;

    return lumina_upscale_frame(
        reinterpret_cast<LuminaEngine*>(static_cast<uintptr_t>(enginePtr)),
        src,
        srcW,
        srcH,
        3,
        targetScale,
        &post,
        dst,
        dstW,
        dstH
    );
}

JNIEXPORT jint JNICALL
Java_com_luminascale_lumina_1scale_MediaCodecBridge_nativeUpscaleRgba(
    JNIEnv* env,
    jclass,
    jlong enginePtr,
    jobject srcRgbaBuf,
    jint srcW,
    jint srcH,
    jint targetScale,
    jobject dstRgbaBuf,
    jint dstW,
    jint dstH,
    jfloat denoise,
    jfloat sharpen,
    jfloat demoire,
    jint deblock,
    jint antiAlias
) {
    if (enginePtr == 0 || !srcRgbaBuf || !dstRgbaBuf || srcW <= 0 || srcH <= 0 ||
        dstW <= 0 || dstH <= 0) {
        return -1;
    }
    const auto* src = static_cast<const uint8_t*>(env->GetDirectBufferAddress(srcRgbaBuf));
    auto* dst = static_cast<uint8_t*>(env->GetDirectBufferAddress(dstRgbaBuf));
    const int64_t srcCap = env->GetDirectBufferCapacity(srcRgbaBuf);
    const int64_t dstCap = env->GetDirectBufferCapacity(dstRgbaBuf);
    int64_t srcPx = 0, needSrc = 0, dstPx = 0, needDst = 0;
    if (!checked_mul_i64(srcW, srcH, srcPx) || !checked_mul_i64(srcPx, 4, needSrc) ||
        !checked_mul_i64(dstW, dstH, dstPx) || !checked_mul_i64(dstPx, 4, needDst)) {
        return -2;
    }
    if (!src || !dst || srcCap < needSrc || dstCap < needDst) {
        return -2;
    }

    LuminaPostProcessParams post{};
    post.denoise_strength = denoise;
    post.sharpen_strength = sharpen;
    post.deblock_enabled = deblock;
    post.anti_alias_enabled = antiAlias;
    post.demoire_strength = demoire;

    return lumina_upscale_frame(
        reinterpret_cast<LuminaEngine*>(static_cast<uintptr_t>(enginePtr)),
        src,
        srcW,
        srcH,
        4,
        targetScale,
        &post,
        dst,
        dstW,
        dstH
    );
}

JNIEXPORT jint JNICALL
Java_com_luminascale_lumina_1scale_MediaCodecBridge_nativeInterpolateRgb(
    JNIEnv* env,
    jclass,
    jlong enginePtr,
    jobject f0Buf,
    jobject f1Buf,
    jint width,
    jint height,
    jfloat timestep,
    jobject dstBuf
) {
    if (enginePtr == 0 || !f0Buf || !f1Buf || !dstBuf || width <= 0 || height <= 0) {
        return -1;
    }
    const auto* f0 = static_cast<const uint8_t*>(env->GetDirectBufferAddress(f0Buf));
    const auto* f1 = static_cast<const uint8_t*>(env->GetDirectBufferAddress(f1Buf));
    auto* dst = static_cast<uint8_t*>(env->GetDirectBufferAddress(dstBuf));
    int64_t px = 0, need = 0;
    if (!checked_mul_i64(width, height, px) || !checked_mul_i64(px, 3, need)) return -2;
    if (!f0 || !f1 || !dst ||
        env->GetDirectBufferCapacity(f0Buf) < need ||
        env->GetDirectBufferCapacity(f1Buf) < need ||
        env->GetDirectBufferCapacity(dstBuf) < need) {
        return -2;
    }
    return lumina_interpolate_frame(
        reinterpret_cast<LuminaEngine*>(static_cast<uintptr_t>(enginePtr)),
        f0,
        f1,
        width,
        height,
        3,
        timestep,
        dst
    );
}

// Converts Android MediaCodec YUV_420_888 Image planes (with crop origin, rotation,
// and BT.601/BT.709 + limited/full range support) into packed RGB24 via OpenMP.
// All buffer bounds are checked with 64-bit arithmetic before entering loops.
JNIEXPORT jint JNICALL
Java_com_luminascale_lumina_1scale_MediaCodecBridge_nativeYuv420ToRgb(
    JNIEnv* env,
    jclass,
    jobject yBufObj,
    jobject uBufObj,
    jobject vBufObj,
    jint yRowStride,
    jint yPixelStride,
    jint uRowStride,
    jint uPixelStride,
    jint vRowStride,
    jint vPixelStride,
    jint cropLeft,
    jint cropTop,
    jint width,
    jint height,
    jint rotationDeg,
    jint isBt601,
    jint isFullRange,
    jobject outRgbBufObj
) {
    if (!yBufObj || !uBufObj || !vBufObj || !outRgbBufObj || width <= 0 || height <= 0 ||
        yRowStride <= 0 || yPixelStride <= 0 || uRowStride <= 0 || uPixelStride <= 0 ||
        vRowStride <= 0 || vPixelStride <= 0 || cropLeft < 0 || cropTop < 0) {
        return -1;
    }
    const auto* yPtr = static_cast<const uint8_t*>(env->GetDirectBufferAddress(yBufObj));
    const auto* uPtr = static_cast<const uint8_t*>(env->GetDirectBufferAddress(uBufObj));
    const auto* vPtr = static_cast<const uint8_t*>(env->GetDirectBufferAddress(vBufObj));
    auto* outRgb = static_cast<uint8_t*>(env->GetDirectBufferAddress(outRgbBufObj));
    if (!yPtr || !uPtr || !vPtr || !outRgb) return -2;

    const int64_t yCap = env->GetDirectBufferCapacity(yBufObj);
    const int64_t uCap = env->GetDirectBufferCapacity(uBufObj);
    const int64_t vCap = env->GetDirectBufferCapacity(vBufObj);
    const int64_t outCap = env->GetDirectBufferCapacity(outRgbBufObj);

    int64_t px = 0, needOut = 0;
    if (!checked_mul_i64(width, height, px) || !checked_mul_i64(px, 3, needOut) || outCap < needOut) {
        return -3;
    }

    const int64_t maxSy = static_cast<int64_t>(cropTop) + static_cast<int64_t>(height) - 1;
    const int64_t maxSx = static_cast<int64_t>(cropLeft) + static_cast<int64_t>(width) - 1;
    if (!checked_plane_end(maxSy, yRowStride, maxSx, yPixelStride, yCap) ||
        !checked_plane_end(maxSy >> 1, uRowStride, maxSx >> 1, uPixelStride, uCap) ||
        !checked_plane_end(maxSy >> 1, vRowStride, maxSx >> 1, vPixelStride, vCap)) {
        return -4;
    }

    const int rot = ((rotationDeg % 360) + 360) % 360;
    const int64_t outW = (rot == 90 || rot == 270) ? height : width;
    const int64_t outH = (rot == 90 || rot == 270) ? width : height;
    const int64_t yRS = yRowStride, yPS = yPixelStride;
    const int64_t uRS = uRowStride, uPS = uPixelStride;
    const int64_t vRS = vRowStride, vPS = vPixelStride;

    // Matrix coefficients (scaled by 256)
    const int yScale = isFullRange ? 256 : 298;
    const int yOff = isFullRange ? 0 : 16;
    const int rv = isBt601 ? (isFullRange ? 359 : 409) : (isFullRange ? 403 : 459);
    const int gu = isBt601 ? (isFullRange ? 88 : 100) : (isFullRange ? 48 : 55);
    const int gv = isBt601 ? (isFullRange ? 183 : 208) : (isFullRange ? 120 : 136);
    const int bu = isBt601 ? (isFullRange ? 454 : 516) : (isFullRange ? 475 : 541);

    #pragma omp parallel for schedule(static)
    for (int y = 0; y < height; ++y) {
        const int64_t sy = static_cast<int64_t>(cropTop) + y;
        const int64_t yRowOff = sy * yRS;
        const int64_t uRowOff = (sy >> 1) * uRS;
        const int64_t vRowOff = (sy >> 1) * vRS;
        for (int x = 0; x < width; ++x) {
            const int64_t sx = static_cast<int64_t>(cropLeft) + x;
            const int Y = static_cast<int>(yPtr[yRowOff + sx * yPS]);
            const int U = static_cast<int>(uPtr[uRowOff + (sx >> 1) * uPS]) - 128;
            const int V = static_cast<int>(vPtr[vRowOff + (sx >> 1) * vPS]) - 128;

            const int C = std::max(0, Y - yOff) * yScale;
            const int r = (C + rv * V + 128) >> 8;
            const int g = (C - gu * U - gv * V + 128) >> 8;
            const int b = (C + bu * U + 128) >> 8;

            int64_t dx = x;
            int64_t dy = y;
            if (rot == 90) {
                dx = static_cast<int64_t>(height) - 1 - y;
                dy = x;
            } else if (rot == 180) {
                dx = static_cast<int64_t>(width) - 1 - x;
                dy = static_cast<int64_t>(height) - 1 - y;
            } else if (rot == 270) {
                dx = y;
                dy = static_cast<int64_t>(width) - 1 - x;
            }
            if (dx >= 0 && dx < outW && dy >= 0 && dy < outH) {
                uint8_t* dst = outRgb + (dy * outW + dx) * 3;
                dst[0] = clamp_u8_int(r);
                dst[1] = clamp_u8_int(g);
                dst[2] = clamp_u8_int(b);
            }
        }
    }
    return 0;
}

// Converts packed RGB24 direct ByteBuffer into Android MediaCodec input YUV_420_888
// Image planes (BT.709 limited-range; requires even width and height).
JNIEXPORT jint JNICALL
Java_com_luminascale_lumina_1scale_MediaCodecBridge_nativeRgbToYuv420(
    JNIEnv* env,
    jclass,
    jobject srcRgbBufObj,
    jint width,
    jint height,
    jobject yBufObj,
    jobject uBufObj,
    jobject vBufObj,
    jint yRowStride,
    jint yPixelStride,
    jint uRowStride,
    jint uPixelStride,
    jint vRowStride,
    jint vPixelStride
) {
    if (!srcRgbBufObj || !yBufObj || !uBufObj || !vBufObj ||
        width <= 0 || height <= 0 || (width & 1) != 0 || (height & 1) != 0 ||
        yRowStride <= 0 || yPixelStride <= 0 || uRowStride <= 0 || uPixelStride <= 0 ||
        vRowStride <= 0 || vPixelStride <= 0) {
        return -1;
    }
    const auto* src = static_cast<const uint8_t*>(env->GetDirectBufferAddress(srcRgbBufObj));
    auto* yPtr = static_cast<uint8_t*>(env->GetDirectBufferAddress(yBufObj));
    auto* uPtr = static_cast<uint8_t*>(env->GetDirectBufferAddress(uBufObj));
    auto* vPtr = static_cast<uint8_t*>(env->GetDirectBufferAddress(vBufObj));
    if (!src || !yPtr || !uPtr || !vPtr) return -2;

    const int64_t srcCap = env->GetDirectBufferCapacity(srcRgbBufObj);
    const int64_t yCap = env->GetDirectBufferCapacity(yBufObj);
    const int64_t uCap = env->GetDirectBufferCapacity(uBufObj);
    const int64_t vCap = env->GetDirectBufferCapacity(vBufObj);

    int64_t px = 0, needSrc = 0;
    if (!checked_mul_i64(width, height, px) || !checked_mul_i64(px, 3, needSrc) || srcCap < needSrc) {
        return -3;
    }
    const int64_t uvW = width >> 1;
    const int64_t uvH = height >> 1;
    if (!checked_plane_end(height - 1, yRowStride, width - 1, yPixelStride, yCap) ||
        !checked_plane_end(uvH - 1, uRowStride, uvW - 1, uPixelStride, uCap) ||
        !checked_plane_end(uvH - 1, vRowStride, uvW - 1, vPixelStride, vCap)) {
        return -4;
    }

    const int64_t yRS = yRowStride, yPS = yPixelStride;
    const int64_t uRS = uRowStride, uPS = uPixelStride;
    const int64_t vRS = vRowStride, vPS = vPixelStride;

    #pragma omp parallel for schedule(static)
    for (int y = 0; y < height; ++y) {
        const uint8_t* srow = src + static_cast<int64_t>(y) * width * 3;
        uint8_t* yrow = yPtr + static_cast<int64_t>(y) * yRS;
        for (int x = 0; x < width; ++x) {
            const int r = srow[x * 3 + 0];
            const int g = srow[x * 3 + 1];
            const int b = srow[x * 3 + 2];
            const int Y = ((47 * r + 157 * g + 16 * b + 128) >> 8) + 16;
            yrow[static_cast<int64_t>(x) * yPS] = clamp_u8_int(Y);
        }
    }

    #pragma omp parallel for schedule(static)
    for (int cy = 0; cy < uvH; ++cy) {
        const int y0 = cy * 2;
        const int y1 = y0 + 1;
        const uint8_t* srow0 = src + static_cast<int64_t>(y0) * width * 3;
        const uint8_t* srow1 = src + static_cast<int64_t>(y1) * width * 3;
        const int64_t uRowOff = static_cast<int64_t>(cy) * uRS;
        const int64_t vRowOff = static_cast<int64_t>(cy) * vRS;
        for (int cx = 0; cx < uvW; ++cx) {
            const int x0 = cx * 2;
            const int x1 = x0 + 1;
            const int r = (srow0[x0 * 3 + 0] + srow0[x1 * 3 + 0] + srow1[x0 * 3 + 0] + srow1[x1 * 3 + 0] + 2) >> 2;
            const int g = (srow0[x0 * 3 + 1] + srow0[x1 * 3 + 1] + srow1[x0 * 3 + 1] + srow1[x1 * 3 + 1] + 2) >> 2;
            const int b = (srow0[x0 * 3 + 2] + srow0[x1 * 3 + 2] + srow1[x0 * 3 + 2] + srow1[x1 * 3 + 2] + 2) >> 2;
            const int U = ((-26 * r - 87 * g + 112 * b + 128) >> 8) + 128;
            const int V = ((112 * r - 102 * g - 10 * b + 128) >> 8) + 128;
            uPtr[uRowOff + static_cast<int64_t>(cx) * uPS] = clamp_u8_int(U);
            vPtr[vRowOff + static_cast<int64_t>(cx) * vPS] = clamp_u8_int(V);
        }
    }
    return 0;
}

} // extern "C"
#endif
