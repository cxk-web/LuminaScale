# Third-Party Licenses & Model Attributions

LuminaScale's own source code (Flutter UI, Rust `lumina_core`, C++20 glue/post-processing kernel, Android Kotlin bridge, and packaging scripts) is licensed under the **MIT License** (see [LICENSE](./LICENSE)).

**Important Scope Notice:**  
Third-party runtime libraries, shaders, binaries, and pre-trained AI model weights bundled in official installers/APKs or downloaded on demand via the in-app Model Studio are **NOT** covered by LuminaScale's MIT License. All rights remain with their respective authors and upstream projects, and each component is governed by its own upstream license. **Before using any third-party model weight or runtime for commercial purposes, you are solely responsible for verifying compliance with its original license terms.**

---

## 1. Core Frameworks & Native Runtimes

| Component | Upstream Project | Typical License | Platform |
| :--- | :--- | :--- | :---: |
| **Flutter SDK & Engine** | `flutter/flutter` | BSD-3-Clause | Windows & Android |
| **Tencent ncnn** | `Tencent/ncnn` | BSD-3-Clause | Windows & Android |
| **ONNX Runtime & DirectML** | `microsoft/onnxruntime` | MIT | Windows |
| **FFmpeg / FFprobe** | `FFmpeg/FFmpeg` | LGPL-2.1+ / GPL-2.0+ *(depends on distributed build)* | Windows |
| **media_kit / libmpv** | `media-kit/media-kit`, `mpv-player/mpv` | MIT / LGPL-2.1+ / GPL-2.0+ | Windows *(excluded from Android APKs)* |
| **RNNoise** | `xiph/rnnoise` | BSD-3-Clause | Windows |
| **Rust Crates** (`tokio`, `serde`, `image`, `rusqlite`, `reqwest`, `sysinfo`, `zip`, `webp`, etc.) | crates.io upstream authors | MIT / Apache-2.0 / BSD | Windows & Android |
| **Dart / Flutter Packages** (`ffi`, `file_picker`, `cupertino_icons`, `material_ui`, etc.) | pub.dev upstream authors | BSD-3-Clause / MIT | Windows & Android |

> **FFmpeg / libmpv Compliance Note (Windows Releases):** Windows installers and portable archives bundle FFmpeg/FFprobe and libmpv binaries unmodified as external tools/shared libraries. Users redistributing Windows packages must comply with the corresponding upstream LGPL/GPL obligations of the bundled binary build.

---

## 2. AI Model Weights & Shaders

The following models and shaders are either included as starter/offline packs or fetched on demand from upstream repositories defined in `assets/models_manifest.json`:

| Model / Family | Upstream Source / Authors | Upstream License / Usage Notice |
| :--- | :--- | :--- |
| **Anime4K v4 GLSL Shaders** | `bloc97/Anime4K` | MIT License |
| **Real-ESRGAN** (`x4plus`, `Anime 6B`, `AnimeVideo v3`, `General WDN v3`) | `xinntao/Real-ESRGAN`, `nihui/realesrgan-ncnn-vulkan` | BSD-3-Clause |
| **Real-CUGAN** (`SE`, `Pro`) | `bilibili/ailab`, `nihui/realcugan-ncnn-vulkan` | MIT License |
| **Waifu2x** (`CUNet`) | `nagadomi/waifu2x`, `nihui/waifu2x-ncnn-vulkan` | MIT License |
| **Upscayl & Community Super-Resolution Weights** (`Upscayl Lite SPAN`, `RealPLKSR`, `4x-UltraSharp`, `4x-UltraSharp v2`, `Remacri`, `High-Fidelity`, `UltraMix Balanced`, `Digital Art`, `4x-NMKD-Siax`, `4x-Nomos8kSC`, `4x-LSDIR`, `1x-Fatality`) | `upscayl/upscayl`, `upscayl/custom-models`, OpenModelDB & respective community trainers | Subject to each model's upstream community / Creative Commons / open license (some weights carry attribution or non-commercial restrictions) |
| **RIFE Optical Flow** (`v4.0`, `v4.6`, `v4.25`, `v4.25-lite`, `v4.26`) | `megvii-research/ECCV2022-RIFE`, `hzwer/Practical-RIFE`, `nihui/rife-ncnn-vulkan`, `k4yt3x/video2x` | MIT (code); pre-trained weights follow upstream repository terms |
| **ESDNet-UHDM Demoire** | `CVMI-Lab/UHDM` | Upstream research/repository license |
| **CodeFormer + InsightFace SCRFD** *(Windows PC Face Restore)* | `sczhou/CodeFormer`, `FeiGeChuanShu/CodeFormer-ncnn`, `deepinsight/insightface` | **S-Lab License 1.0 / Non-Commercial Research Only** — commercial use is strictly restricted without upstream authorization |
| **SwinIR-M** (`ONNX`) | `JingyunLiang/SwinIR`, `rocca/swin-ir-onnx` | Apache-2.0 |
| **RGT Transformer** (`ONNX`) | `zhengchen1999/RGT`, `deepghs/rgt_upscaler_onnx` | Apache-2.0 |
| **MobileCLIP2-S0** *(Windows Smart Scene Engine)* | `apple/ml-mobileclip` | Apple Sample Code / upstream repository license |
| **UVR `Kim_Vocal_2`** *(Windows Audio Studio)* | `Anjok07/ultimatevocalremovergui` | MIT (GUI) / upstream model weight terms |

---

## 3. Reporting Attribution Issues

If you are an upstream author or copyright holder and notice any inaccurate attribution or licensing concern, please open an issue at [https://github.com/cxk-web/LuminaScale/issues](https://github.com/cxk-web/LuminaScale/issues) and we will update or remove the affected reference promptly.
