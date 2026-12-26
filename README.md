# LuminaScale — Windows & Android 本地 AI 图像/视频超分、补帧与离线音频工坊

> **当前版本：`v1.2.0`（Windows x64 极速安装/安全卸载 + Android 存储感知/硬拦截与双阶段 ETA · 双端已接入 MIT 协议与免责声明）**
> 仓库地址：[https://github.com/cxk-web/LuminaScale](https://github.com/cxk-web/LuminaScale)
> 最新下载：[GitHub Releases](https://github.com/cxk-web/LuminaScale/releases/latest)

LuminaScale 是一款基于 **Flutter + C++20（Vulkan ncnn / ONNX DirectML）+ Rust + Android MediaCodec** 打造的跨端离线 AI 影音增强工作站：
- **Windows x64 桌面端**：集 **AI 画质超分、RIFE 视频补帧、离线 AI 音频工坊** 于一体，主打低显存占用、120Hz 暗房交互体验与零云端隐私泄漏；
- **Android 移动端（API 24–37 / 16 KB 页对齐）**：零 FFmpeg 冗余、内置 5 套开箱即用离线模型，搭载 **逐分块 Lanczos3 直接下采样 + 零临时文件 JNI 图片直出 + 三线程双缓冲视频流水线（MediaCodec ∥ Vulkan GPU）**，支持视频超分联动 RIFE 补帧、400% 双指缩放分屏对比与前 5 秒片段试跑。

---

## 发行版本说明

### Android 原生离线版（`v1.2.0` · Android 7.0 – 17 / API 24–37）

前往 [GitHub Releases](https://github.com/cxk-web/LuminaScale/releases/latest) 按设备架构选择下载（均已通过 16 KB 页大小对齐与正式 Release 签名，内置 5 套离线模型开箱即用）：

| 版本 | 文件名（点击直链下载） | 适用设备 | 说明 |
| :--- | :--- | :--- | :--- |
| **64 位主力版（推荐）** | [`LuminaScale-1.2.0-android-arm64-v8a.apk`](https://github.com/cxk-web/LuminaScale/releases/download/v1.2.0/LuminaScale-1.2.0-android-arm64-v8a.apk) | 绝大多数现代安卓手机 / 平板（ARM64） | 体积最小（`53.16 MB`），含 5 套内置离线模型与 Vulkan 加速 |
| **32 位兼容版** | [`LuminaScale-1.2.0-android-armeabi-v7a.apk`](https://github.com/cxk-web/LuminaScale/releases/download/v1.2.0/LuminaScale-1.2.0-android-armeabi-v7a.apk) | 老旧 32 位安卓机型（Android 7.0+） | 体积精简（`47.16 MB`），适配 32 位内存安全预算 |
| **三架构通用版** | [`LuminaScale-1.2.0-android-universal.apk`](https://github.com/cxk-web/LuminaScale/releases/download/v1.2.0/LuminaScale-1.2.0-android-universal.apk) | 全架构手机 + x86_64 模拟器 / 平板 | 内含 `arm64-v8a + armeabi-v7a + x86_64`（`118.03 MB`） |

### Windows x64 PC 版（`v1.2.0` · 极速 MSI 安装 / 双重确认安全卸载）

前往 [GitHub Releases](https://github.com/cxk-web/LuminaScale/releases/latest) 选择对应形态（已内置中英双语免责声明、MIT 协议与第三方许可；MSI 安装器自动创建 `LuminaScale\` 专属文件夹、支持安装期勾选桌面/开始菜单快捷方式、双媒体 CAB 5–10 秒极速安装，并支持在软件「设置 → 关于 → 卸载软件」中经双重防误触确认后零残留卸载）：

| 版本 | 文件名（点击直链下载） | 形态 / 体积 | 内置模型内容 | 适用人群 |
| :--- | :--- | :---: | :--- | :--- |
| **全量完整安装版 (Full)** | [`LuminaScale-1.2.0-x64-Full-Setup.msi`](https://github.com/cxk-web/LuminaScale/releases/download/v1.2.0/LuminaScale-1.2.0-x64-Full-Setup.msi) | 安装版 · `1,157.25 MB` | 全量模型库（25 组 ncnn 超分/补帧/去摩尔纹/老照片 + CodeFormer 人脸修复 + MobileCLIP2 智能识别引擎 + UVR GPU 人声分离 + RNNoise + RGT/SwinIR/UltraSharpV2 ONNX 模型与 DirectML 运行时） | 追求彻底离线一步到位、免去后续拉取模型的用户 |
| **基础安装版 (Base · 推荐)** | [`LuminaScale-1.2.0-x64-Base-Setup.msi`](https://github.com/cxk-web/LuminaScale/releases/download/v1.2.0/LuminaScale-1.2.0-x64-Base-Setup.msi) | 安装版 · `348.41 MB` | 精选 10 组基础超分/插帧模型 + **MobileCLIP2 智能识别引擎** + **RNNoise 人声降噪**（不含其余需额外拉取的重型大模型，可在软件「模型中心」按需下载） | 体积与开箱体验最均衡，推荐绝大多数用户 |
| **便携免安装版 (Portable)** | [`LuminaScale-1.2.0-windows-x64-portable.zip`](https://github.com/cxk-web/LuminaScale/releases/download/v1.2.0/LuminaScale-1.2.0-windows-x64-portable.zip) | 绿色便携 · `215.20 MB` | 不内置大模型（已内置 FFmpeg/FFprobe + VC143 运行库），解压即运行，模型在「模型中心」按需下载至同级 `models_cache/` | 习惯绿色免安装、U 盘随身携带或复用已有模型目录的用户 |

---

## 核心功能一览

### 1. AI 画质超分与视频补帧（Upscaler）
- **双脑智能识别 + 8D 智能纹理匹配 + 本地强化学习（RL v4）**：内置 MobileCLIP2-S0 语义视觉 + 底层特征双脑引擎，精准区分动漫、实拍、人像、动物、文字/UI、老照片、摩尔纹等 11 类场景；8 维纹理后处理（AI 重建强度、原始纹理保留、无重影清晰度、钝化蒙版、保留细节、边缘增强、Lab-L 亮度域防光晕锐化、轻度降噪）按场景自动适配，并从用户习惯本地持续学习。
- **全能超分与专项修复**：Vulkan FP16 / ONNX DirectML GPU 加速 + CPU/GPU 异构并行，支持 `1×/2×/3×/4×` 超分、静态图 TTA 自集成（2×/4×/8×）、双模型权重混合、1× 织物去摩尔纹、CodeFormer 人像修复、老照片去划痕/褪色还原、Anime4K GLSL 极速动漫模式。
- **RIFE 视频补帧与长视频断点续传**：支持任意目标帧率、双向光流 Ensemble、时域防闪烁、转场防鬼影与动漫去重帧；长视频自动切入 GOP 关键帧分片流式管道支持断点续传（`.lumina_resume` 支持一键清理）；支持 **In/Out 视频片段区间裁切** 与 H.264/H.265/AV1 10-bit HDR NVENC 硬编。
- **120Hz 交互式对比视口**：支持 **卷帘分屏 / 左右并排同步缩放平移** 双视图切换、最高 12× 缩放、双击 1:1、局部原分辨率 AI 精算、双流同步视频对比播放，以及一键 **复制成品图到剪贴板**。
- **专业批量队列**：拖拽排序、队列暂停/继续、单任务独立参数锁定、自定义预设保存、实时磁盘空间预估、定位源文件/成品，以及视频一键 **发送到音频工坊**。

### 2. 离线 AI 音频工坊（Audio Studio）
- **6 大严格分轨处理模式**：`无损剥离`（原生 `-c:a copy`）、`人声精修`（3 挡纯语音 RNNoise + 柔缓扩展门 + 低切 + 清晰增强 + Declick/De-esser + 真·双遍线性 EBU R128 响度归一 + 48kHz SoXR 升采样）、`提取人声`、`消除人声(伴奏)`、`分离双轨`、`人声/伴奏重混`（UVR `Kim_Vocal_2.onnx` GPU 引擎，带逐块峰值归一化与 67% 3× 重叠镜像填充，伴奏轨严格隔离人声滤镜）。
- **音轨无损回填原视频（`-c:v copy`）**：零画面重编码，直接把精修/分离/重混后的音轨封装回原视频。
- **专业波形试听与操控**：浅/深色自适应高对比指针、逐帧鼠标拖动定位、`←/→`（`±1s`）与 `Shift+←/→`（`±0.1s`）微调、独立音量与静音控制、首尾裁剪、从指针位置生成 **15s 实时效果试听**、快捷/自定义音频预设，以及定位源文件与成品。

### 3. Windows 原生桌面体验
- **160ms 无重影顺序淡切** + 停靠面板零无效模糊 + 局部硬件监控刷新 + 一键「释放性能」回收 Vulkan 显存与缓存；
- **原生任务栏实时进度条**（进行中绿 / 暂停黄）+ 后台完成闪烁提醒 + 完成提示内置「打开目录」按钮；
- **窗口位置/大小/最大化与深浅色主题持久化**（深/浅色圆形涟漪动画）；
- **`Ctrl+V` 直接粘贴剪贴板截图/文件**、全局拖放（自动识别音频并路由至音频工坊）、内置 Win32 极速文件管理器、图片/视频/音频统一处理历史，以及全套快捷键（设置 → 快捷键可查）与中英双语切换。

---

## 工程目录结构

```text
├── lib/                 # Flutter 跨端 UI（Windows 桌面工作台/音频工坊 + Android 原生 Optical Prism 移动端）
├── shaders/             # GLSL 着色器（Anime4K、AI 扫描光束等）
├── rust/                # lumina_core（媒体探测、空间估算、模型与管线辅助）
├── native/              # C++20 推理与后处理内核（Windows lumina_ncnn.dll + Android JNI liblumina_ncnn.so）
├── windows/             # Windows Win32/DWM 无边框宿主（任务栏进度、窗口记忆、OLE 拖放、剪贴板）
├── android/             # Android 原生宿主（MediaCodec 三线程硬件视频管线、JNI 图片直出、16KB 对齐、前台保活）
├── assets/              # models_manifest.json 模型仓库清单
├── scripts/             # build_release.ps1（便携包）与 build_installer.py（Full / Base MSI 安装包）
├── LICENSE              # MIT 开源许可证（LuminaScale 本体源码）
├── THIRD_PARTY_LICENSES.md # 第三方引擎与 AI 模型权重归属及许可说明
├── CHANGELOG.md         # 版本更新日志
└── PACKAGING.md         # 完整编译、校验与打包文档
```

## 快速构建与验证（Windows）

完整构建步骤见 **[PACKAGING.md](./PACKAGING.md)**：

```powershell
# 1. 编译 C++20 原生内核
cmake --build native/build-win --config Release --target lumina_ncnn -j 8

# 2. 编译 Windows Release（免开发者模式）
cmake --build build/windows/x64 --config Release --target INSTALL

# 3. 分别打包 Full 安装版 & Base 安装版 MSI
python scripts/build_installer.py --wix build/setup/toolset --version 1.2.0 --edition full
python scripts/build_installer.py --wix build/setup/toolset --version 1.2.0 --edition base
```

---

## 免责声明与开源许可

- **本体开源协议**：LuminaScale 本体源码遵循 **[MIT License](./LICENSE)** 开源发布。
- **第三方引擎与模型权重许可**：安装包内附及「模型中心 / 模型工坊」按需拉取的第三方运行库（`ncnn`、`ONNX Runtime`、`FFmpeg`、`RNNoise` 等）与 AI 模型权重（`Real-ESRGAN`、`Real-CUGAN`、`RIFE`、`CodeFormer`、`UVR`、`MobileCLIP2` 等）版权均归原作者所有，遵循各自原许可协议，详见 **[THIRD_PARTY_LICENSES.md](./THIRD_PARTY_LICENSES.md)**。其中部分模型（如 **CodeFormer / S-Lab 1.0**）明确限制非商业用途，若用于商业场景请务必自行核验上游协议并承担合规责任。
- **本地离线隐私声明**：本软件全部图像、视频与音频 AI 推理均在用户本机离线完成；除用户主动下载模型权重或点击打开外部链接外，不采集、不上传任何个人文件或隐私数据。
- **AI 重建边界与合法授权**：AI 超分、人脸精修、补帧与人声分离均属于算法概率重建，不保证与原始物理信息完全一致，请勿将处理结果用于司法取证、医疗诊断等严肃场景；请仅处理您拥有合法著作权、肖像权及使用授权的素材，严禁用于侵权或违法用途。
- **按现状提供与风险提示（AS IS）**：本软件按「现状」免费提供，不附带任何明示或默示担保。GPU / Vulkan 持续满载运算（尤其是移动端「全速」模式）会导致设备升温与耗电增加，处理重要素材前请自行备份原件；作者不对因使用本软件导致的硬件损耗、数据丢失或任何直接/间接损害承担赔偿责任。
