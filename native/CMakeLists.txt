cmake_minimum_required(VERSION 3.20)
project(lumina_ncnn LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

option(LUMINA_USE_NCNN "Link against Tencent ncnn library when available" ON)

set(LUMINA_SOURCES
    src/ncnn_context.cpp
    src/upscaler_engine.cpp
    src/rife_engine.cpp
    src/postprocess_vk.cpp
    src/scene_cut.cpp
    src/face_restore.cpp
    src/old_photo_restore.cpp
    src/ort_upscaler.cpp
    src/libav_pipeline.cpp
    src/semantic_engine.cpp
    src/win_shell_thumb.cpp
)

add_library(lumina_ncnn SHARED ${LUMINA_SOURCES})
target_compile_definitions(lumina_ncnn PRIVATE LUMINA_NCNN_BUILD=1)
target_include_directories(lumina_ncnn PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/include)

set(ORT_INCLUDE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/third_party/onnxruntime/include")
if(WIN32 AND EXISTS "${ORT_INCLUDE_DIR}/onnxruntime_c_api.h")
    target_include_directories(lumina_ncnn PRIVATE "${ORT_INCLUDE_DIR}")
    target_compile_definitions(lumina_ncnn PRIVATE LUMINA_HAS_ORT_HEADERS=1)
    message(STATUS "LuminaScale: Enabled optional dynamic ONNX Runtime (CUDA/DirectML) backend headers")
else()
    target_compile_definitions(lumina_ncnn PRIVATE LUMINA_HAS_ORT_HEADERS=0)
endif()

set(FFMPEG_DEV_INCLUDE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/third_party/ffmpeg-dev/include")
if(WIN32 AND EXISTS "${FFMPEG_DEV_INCLUDE_DIR}/libavcodec/avcodec.h")
    target_include_directories(lumina_ncnn PRIVATE "${FFMPEG_DEV_INCLUDE_DIR}")
    target_compile_definitions(lumina_ncnn PRIVATE LUMINA_HAS_LIBAV_HEADERS=1)
    message(STATUS "LuminaScale: Enabled optional dynamic libav (HW decode/encode zero-pipe) headers")
else()
    target_compile_definitions(lumina_ncnn PRIVATE LUMINA_HAS_LIBAV_HEADERS=0)
endif()

if(LUMINA_USE_NCNN)
    if(ANDROID)
        set(NCNN_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/third_party/ncnn-android/${ANDROID_ABI}")
    else()
        set(NCNN_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/third_party/ncnn-windows/x64")
    endif()

    if(EXISTS "${NCNN_ROOT}/lib/cmake/ncnn/ncnnConfig.cmake")
        set(ncnn_DIR "${NCNN_ROOT}/lib/cmake/ncnn")
        find_package(ncnn REQUIRED)
        target_link_libraries(lumina_ncnn PRIVATE ncnn)
        target_compile_definitions(lumina_ncnn PRIVATE LUMINA_HAS_NCNN=1)
        message(STATUS "LuminaScale: Linked official ncnn from ${NCNN_ROOT}")
    else()
        message(WARNING "LuminaScale: Prebuilt ncnn not found at ${NCNN_ROOT}; building with fallback SIMD/Lanczos engine")
        target_compile_definitions(lumina_ncnn PRIVATE LUMINA_HAS_NCNN=0)
    endif()
else()
    target_compile_definitions(lumina_ncnn PRIVATE LUMINA_HAS_NCNN=0)
endif()

if(MSVC)
    target_compile_definitions(lumina_ncnn PRIVATE _CRT_SECURE_NO_WARNINGS)
    target_compile_options(lumina_ncnn PRIVATE /O2 /GL /Gy /W3 /EHsc /arch:AVX2)
    target_link_options(lumina_ncnn PRIVATE /LTCG /OPT:REF /OPT:ICF)
    target_link_libraries(lumina_ncnn PRIVATE ole32 shell32 gdi32 user32)
else()
    target_compile_options(lumina_ncnn PRIVATE -Oz -ffunction-sections -fdata-sections -fvisibility=hidden -Wall)
    target_link_options(lumina_ncnn PRIVATE -Wl,--gc-sections -Wl,--strip-all)
    if(ANDROID)
        target_link_libraries(lumina_ncnn PRIVATE log android)
    endif()
endif()
