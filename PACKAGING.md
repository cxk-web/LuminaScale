# LuminaScale 打包与发布构建文档（Windows PC）

## Windows 个人安装版 v1.0.0（Full 全量版 / Base 基础版）

双击 `dist/LuminaScale-1.0.0-x64-Full-Setup.msi`（全量离线模型）或 `dist/LuminaScale-1.0.0-x64-Base-Setup.msi`（基础模型 + 识别引擎 + RNNoise），使用当前用户安装。默认位置为 `%LOCALAPPDATA%\Programs\LuminaScale`，可更改。请使用独立的程序目录，避免与便携包混用。可从 Windows 的「已安装的应用」卸载。

- 安装包内含播放器、FFmpeg 与 FFprobe 9.1、VC143 运行库与初始 AI 权重。首次启动会把完整权重复制到 `%LOCALAPPDATA%\LuminaScale\models_cache`，已有同名目录保持不动。用户在模型中心删除的权重不会在重启时恢复。
- 卸载保留用户配置、历史记录、模型缓存与 `starter_receipts`。重新安装后若需要补充某个模型，请在模型中心下载。便携版的自定义模型、历史记录和设置不会自动迁移。
- 由当前 Release 目录构建，请先编译原生 DLL 和 Windows 应用。准备 Python 3.10+、WiX 3.14.1、Visual Studio 2022 x64 VC143 CRT/OpenMP 可再发行文件、本机模型缓存及 PATH 中的 Gyan FFmpeg 静态包（含 LICENSE 和 README.txt）。执行：
  - 全量版：`python scripts/build_installer.py --wix build/setup/toolset --version 1.0.0 --edition full`
  - 基础版：`python scripts/build_installer.py --wix build/setup/toolset --version 1.0.0 --edition base`
  可用 `--crt` 指定 VS 的 x64 运行库目录。发布升级时递增 `--version`。
- 安装包未签名，面向本机/个人使用。对外分发前应复核各模型及二进制组件的许可与源码提供要求。

本文档记录 **LuminaScale**（当前版本 **v1.0.0**，目前仅正式发布 Windows x64 PC 版，Android 端尚未完成测试）从原生 C++20 Vulkan/ORT 推理内核、Rust 核心库到 Flutter 桌面端的完整编译、校验、打包与排障流程。

---

## 一、构建产物与结构总览

| 平台 / 版本 | 发布产物路径 | 当前实测体积 | 核心组成 |
| :--- | :--- | :---: | :--- |
| **Windows x64 全量安装版 (Full)** | `dist/LuminaScale-1.0.0-x64-Full-Setup.msi` | **`1009.29 MB`** | 主程序 + 原生内核 + FFmpeg/FFprobe + VC143 + 全量 25 组 ncnn/CodeFormer/MobileCLIP2/UVR/RNNoise/ONNX 模型与 DirectML 运行时 |
| **Windows x64 基础安装版 (Base)** | `dist/LuminaScale-1.0.0-x64-Base-Setup.msi` | **`340.47 MB`** | 主程序 + 原生内核 + FFmpeg/FFprobe + VC143 + 10 组基础超分/插帧模型 + MobileCLIP2 智能识别引擎 + RNNoise 降噪 |
| **Windows x64 便携版 (Portable)** | `dist/LuminaScale-1.0.0-windows-x64-portable.zip` | **`215.17 MB`** | 免安装绿包（主程序 + 原生内核 + FFmpeg/FFprobe + VC143 运行库），模型按需在模型中心下载至同级 `models_cache/` |
| **Android `arm64-v8a` APK** | `dist/LuminaScale-android-arm64-v8a.apk` | 实验预留（尚未测试） | Flutter AOT + `liblumina_ncnn.so` + `liblumina_core.so` + Kotlin `MediaCodec` 硬编桥接 |

> **运行期持久化目录（不打包进压缩包）**：程序运行时会在可执行文件同级或仓库根目录自动使用 `models_cache/` 存放：
> - 已下载的 AI 模型权重（`.param` / `.bin`）
> - 处理历史记录（`processing_history.json` 及 `.bak` 原子备份）
> - 用户偏好记忆（`user_preferences.json`：自定义输出目录、兼容模式开关、文件浏览器上次路径）
> - 模型调用统计（用于模型中心能力/使用直方图）

---

## 二、环境与工具链要求

| 工具 | 推荐 / 本机已验证版本 | 默认路径示例 |
| :--- | :--- | :--- |
| **Flutter SDK** | `3.50.4`（Dart `3.14.4`） | `D:\tools\flutter\bin` |
| **CMake** | `3.31.6`（`≥ 3.20`） | `D:\tools\cmake\bin` |
| **Visual Studio / MSVC** | VS 2022 (`MSBuild 17.14` + C++20 + OpenMP + AVX2) | 系统自动发现 |
| **Rust 工具链** | `stable` + `cargo-ndk`（Android 需用） | `%USERPROFILE%\.cargo\bin` |
| **JDK** | Temurin JDK 17（Android 构建需用） | `D:\tools\jdk\temurin-17` |
| **Android SDK / NDK** | Android SDK + NDK（Android 构建需用） | `D:\tools\Android\Sdk` |
| **FFmpeg / FFprobe** | 需含 `libplacebo`、`cuda`(NVDEC)、`h264_nvenc`/`hevc_nvenc`/`av1_nvenc` | 已加入系统 `PATH` |
| **ncnn 预编译库** | `ncnn 20261020`（含 Vulkan） | `native/third_party/ncnn-windows/x64`（及 `ncnn-android/arm64-v8a`） |

在 PowerShell 中先将工具链加入当前会话 `PATH`：

```powershell
$env:PATH = "D:\tools\flutter\bin;D:\tools\cmake\bin;$env:PATH"
```

---

## 三、Windows x64 完整编译与打包流程

### 1. 编译 C++20 Vulkan 原生推理内核（`lumina_ncnn.dll`）

仅修改 Dart/Flutter UI 时可跳过本步；修改 `native/` 下任意 C++ 源码或 `CMakeLists.txt` 时**必须重新编译**：

```powershell
# 首次配置（已生成 build-win 后可省略）
cmake -S native -B native/build-win -G "Visual Studio 17 2022" -A x64

# Release 零警告编译（启用 /O2 /GL /LTCG /arch:AVX2）
cmake --build native/build-win --config Release
```

- 验收标准：MSVC 输出 **0 警告 / 0 错误**，生成 `native\build-win\Release\lumina_ncnn.dll`。
- 约束：`native/` 源码与注释保持纯 ASCII，避免 MSVC 中文编码告警。

### 2. 编译 Rust 核心引擎（`lumina_core.dll`）

修改 `rust/` 源码时执行：

```powershell
cargo test --manifest-path rust/Cargo.toml --lib
cargo build --manifest-path rust/Cargo.toml --release
Copy-Item -Force "rust\target\release\lumina_core.dll" "build\windows\x64\runner\Release\lumina_core.dll"
```

### 3. 静态分析与全量测试门禁

打包前必须全部通过：

```powershell
flutter analyze
flutter test
```

- 当前基线：`flutter analyze` **0 问题**，`flutter test` **27/27 全部通过**（含 UI 390px 窄屏零溢出、1,150 文件浏览器测试、Vulkan RIFE 24→60 fps 实机双管线、高兼容 H.264/BT.709/AAC/faststart 实机编码与联网模型拉取测试）。

### 4. 编译 Flutter Windows Release

> **关键说明**：如果 Windows 系统未开启「开发者模式（Developer Mode）」，直接运行 `flutter build windows` 可能会因插件符号链接权限失败。推荐使用已生成的 CMake 工程直接编译 `INSTALL` 目标，无需开发者模式即可稳定构建完整 Release 产物。

编译前务必先关闭正在运行的 `lumina_scale.exe`，避免 `.exe` / `.dll` 被占用锁死：

```powershell
Stop-Process -Name lumina_scale -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300

# 如首次尚未生成 build/windows/x64 工程，先执行一次 flutter pub get 与 cmake 生成
cmake --build build/windows/x64 --config Release --target INSTALL
```

> 若修改了 `windows/runner/flutter_window.cpp` 等原生 Win32 窗口代码，上述命令会自动重新编译 `lumina_scale.exe`。

### 5. 同步 `lumina_ncnn.dll` 并执行 SHA-256 双向校验

`INSTALL` 目标完成后，显式将最新编译的 `lumina_ncnn.dll` 覆盖到 Release 输出目录并校验哈希一致，杜绝「源码改了但便携包仍是旧 DLL」的版本漂移：

```powershell
$srcDll = "native\build-win\Release\lumina_ncnn.dll"
$dstDll = "build\windows\x64\runner\Release\lumina_ncnn.dll"

Copy-Item -Force $srcDll $dstDll

$h1 = (Get-FileHash $srcDll -Algorithm SHA256).Hash
$h2 = (Get-FileHash $dstDll -Algorithm SHA256).Hash
if ($h1 -ne $h2) { throw "lumina_ncnn.dll SHA-256 mismatch!" }
Write-Host ("DLL OK: {0} bytes | SHA256={1}" -f (Get-Item $dstDll).Length, $h1)
```

### 6. 封装 Windows 绿色便携包（ZIP）

打包前确认 `build\windows\x64\runner\Release\` 下**不存在**误放的 `models_cache/` 或测试临时文件，再执行压缩：

```powershell
New-Item -ItemType Directory -Force "dist" | Out-Null
$zipPath = "dist\LuminaScale-windows-x64-portable.zip"
Remove-Item -Force $zipPath -ErrorAction SilentlyContinue

Compress-Archive `
  -Path "build\windows\x64\runner\Release\*" `
  -DestinationPath $zipPath `
  -CompressionLevel Optimal

$zip = Get-Item $zipPath
Write-Host ("Portable ZIP: {0} bytes ({1:N2} MB)" -f $zip.Length, ($zip.Length / 1MB))
```

### 7. Windows 一键打包脚本（全流程合并版）

可直接复制在仓库根目录执行（含停进程、编原生、跑测试、编 Release、核哈希、打 ZIP）：

```powershell
$ErrorActionPreference = "Stop"
$env:PATH = "D:\tools\flutter\bin;D:\tools\cmake\bin;$env:PATH"

# 1. 原生 C++20 Vulkan 内核
cmake --build native/build-win --config Release

# 2. 静态检查 + 全量测试
flutter analyze
flutter test

# 3. 停止旧进程并构建 Windows Release
Stop-Process -Name lumina_scale -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300
cmake --build build/windows/x64 --config Release --target INSTALL

# 4. 同步并校验 lumina_ncnn.dll
Copy-Item -Force "native\build-win\Release\lumina_ncnn.dll" "build\windows\x64\runner\Release\lumina_ncnn.dll"
$h1 = (Get-FileHash "native\build-win\Release\lumina_ncnn.dll" -Algorithm SHA256).Hash
$h2 = (Get-FileHash "build\windows\x64\runner\Release\lumina_ncnn.dll" -Algorithm SHA256).Hash
if ($h1 -ne $h2) { throw "DLL SHA256 mismatch" }

# 5. 封装便携压缩包
New-Item -ItemType Directory -Force "dist" | Out-Null
$zipPath = "dist\LuminaScale-windows-x64-portable.zip"
Remove-Item -Force $zipPath -ErrorAction SilentlyContinue
Compress-Archive -Path "build\windows\x64\runner\Release\*" -DestinationPath $zipPath -CompressionLevel Optimal
Write-Host ("DONE: {0} ({1:N2} MB) | DLL SHA256={2}" -f $zipPath, ((Get-Item $zipPath).Length / 1MB), $h1)
```

### 8. 打包后真机启动验收

```powershell
Start-Process `
  -FilePath "build\windows\x64\runner\Release\lumina_scale.exe" `
  -WorkingDirectory "build\windows\x64\runner\Release"
```

验收检查项：
- [ ] 无边框窗口四边/四角可流畅拖拉缩放，顶栏 `— □ ×` 在任意窗口宽度下不裁切；
- [ ] 右上角正确识别本机 GPU（如 `RTX 5060 · Vulkan`）与实时 CPU/GPU/温度/显存/内存遥测；
- [ ] 「导入素材」正常弹出高性能内置文件浏览器，可切换「系统弹窗」；
- [ ] 选中视频立即显示预览画面、可拖动时间轴切帧与一键播放；
- [ ] 切换自定义输出目录与兼容模式后重启软件，记忆自动恢复。

---

## 四、Android `arm64-v8a` 打包流程

Android 端采用 `arm64-v8a` 单架构分包 + R8 混淆裁剪 + 符号剥离，原生调用 Kotlin `MediaCodec`（零 FFmpeg 体积开销）：

```powershell
$env:PATH = "D:\tools\flutter\bin;D:\tools\cmake\bin;$env:PATH"
$env:ANDROID_HOME = "D:\tools\Android\Sdk"
$env:ANDROID_SDK_ROOT = "D:\tools\Android\Sdk"
$env:JAVA_HOME = "D:\tools\jdk\temurin-17"

# 1. （如改动 rust/）交叉编译 Rust 核心库至 android jniLibs
cargo ndk -t arm64-v8a -o android/app/src/main/jniLibs build --manifest-path rust/Cargo.toml --release

# 2. （如改动 native/）确保 native/third_party/ncnn-android/arm64-v8a 就绪，通过 NDK CMake 编译 liblumina_ncnn.so

# 3. 构建混淆瘦身 APK 并校验体积预算（<= 25 MB）
.\scripts\build_release.ps1 -Android -CheckBudget
```

产物输出至：`dist/LuminaScale-android-arm64-v8a.apk`，混淆符号保存于 `build/debug-info-android/`（用于线上堆栈还原，切勿随 APK 分发）。

---

## 五、常见问题与排障

| 现象 | 原因 | 解决方法 |
| :--- | :--- | :--- |
| `flutter build windows` 提示符号链接权限失败 | Windows 未开启「开发者模式」 | 改用 `cmake --build build/windows/x64 --config Release --target INSTALL`，或在系统设置中开启开发者模式（`start ms-settings:developers`） |
| `LNK1104` / `Copy-Item` 提示无法覆盖 `lumina_scale.exe` 或 `lumina_ncnn.dll` | 桌面仍有旧版进程在运行 | 先执行 `Stop-Process -Name lumina_scale -Force` 再重新构建 |
| 便携包解压后打开提示找不到 FFmpeg / Anime4K 回退 Lanczos | 目标电脑未安装 FFmpeg 或 FFmpeg 未编译 `libplacebo` | 将含 `libplacebo` 与 `nvenc` 的 `ffmpeg.exe` / `ffprobe.exe` 放在系统 `PATH` 或直接放进便携包根目录（与 `lumina_scale.exe` 同级） |
| 打包出的 ZIP 体积暴涨到数百 MB | `build\windows\x64\runner\Release\` 下误放了 `models_cache/` 权重或临时视频 | 打包前删除输出目录内的 `models_cache/`，仅保留核心运行文件 |
| Android 构建报 JDK / SDK 找不到 | 环境变量未指向本机路径 | 确认设置 `JAVA_HOME=D:\tools\jdk\temurin-17` 与 `ANDROID_HOME=D:\tools\Android\Sdk` |
