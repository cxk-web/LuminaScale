# Changelog

All notable changes to **LuminaScale** are documented in this file.

## [v1.2.0] - 2026-12-27 (Windows x64 Fast Installer & Safe Uninstall + Android Storage Guard & ETA)

> **Windows x64 与 Android 双端同步发布 `v1.2.0`**：Windows 端全面升级极速安装器（4×–8× 提速、自动创建 `LuminaScale\` 专属子目录、安装期可选快捷方式、设置页双重防误触安全卸载与零残留卸载），Android 端新增全链路 **实时存储空间感知、最高优先级超存储硬拦截、大文件提醒** 与 **双阶段自校准 ETA**；双端均已完整接入 MIT 协议与免责声明。

### Added (Windows x64)
- **新一代极速 MSI 安装器（`scripts/build_installer.py`）**：
  - **自动创建 `LuminaScale\` 专属目录**：安装向导选择任意盘符或父目录（如 `D:\`）会即时自动补全为 `D:\LuminaScale\`（手输路径与静默安装同样兜底，绝不将文件散落根目录，已含 `\LuminaScale` 不会重复嵌套）；
  - **可选桌面 & 开始菜单快捷方式**：目标文件夹页新增两个默认勾选复选框（桌面快捷方式 + 开始菜单快捷方式含一键卸载入口），安装时按需勾选；
  - **4×–8× 安装提速**：采用双媒体 CAB 分流（程序/DLL/工具走 `mszip` 压缩；高熵 `.bin`/`.onnx` 大模型权重改为 `CompressionLevel="none"` 零解压直写硬盘）+ `MSIFASTINSTALL="7"` + 目录级组件合并（组件数缩减 ~70%），实测 Base（675 MB 解压量）约 **5.8 秒**、Full（1.51 GB 解压量）约 **9.7 秒** 完成安装；
  - **零残留完整卸载**：记录 `ProductCode` 与安装目录、按最深路径优先顺序清理空目录（实测卸载约 **0.9 秒**，专属子目录与开始菜单文件夹彻底清空），并将 `LICENSE` 与 `THIRD_PARTY_LICENSES.md` 一并打包至 MSI 与便携 ZIP（`scripts/build_release.ps1`）。
- **软件内「设置 → 关于 → 卸载软件」双重防误触确认（`lib/features/workbench/settings_dialog.dart`）**：
  - Windows 端「设置 → 关于」新增红色 `卸载软件` 入口，采用两步防手误确认流程（第 1 步风险提示 → 第 2 步手动勾选确认框解锁红色 `确认卸载并退出` 按钮），自动定位已安装 MSI `ProductCode` 唤起系统原生卸载并优雅退出；便携版自动提示直接删除目录即可。

### Added (Android)
- **移动端存储与内存预检引擎（`lib/features/mobile/mobile_forecast.dart`）**：
  - 实时接入原生 `StatFs` 剩余可用空间（启动、回到前台、导入素材、清理缓存与每批完成后自动刷新），并自动计入 Android 相册发布临时余量（`总产出 + 最大单文件 + 15% 安全余量`）；
  - **最高优先级存储硬拦截 + 其余风险用户可执意放行**：
    - **最高优先级（红字硬拦截 · 禁止生成）**：无论单张图片、单个视频或批量队列，只要预估生成体积或所需空间超出现有手机可用存储上限，顶部红字强警示且主按钮变为红色「存储空间不足 · 禁止生成」，严格禁止生成并提供一键清理临时缓存入口；
    - **可放行风险提示（用户执意继续 · 后果自负）**：整批或单文件预估 **≥ 1 GB**、单张无损图（PNG/BMP/TIFF）预估 **≥ 40 MB**、将占满 **≥ 85%** 剩余存储或超过移动端 `256 MiB` 推荐内存上限时，弹窗明示风险并允许用户点击「执意继续（后果自负）」放行。
- **逐任务与整批预估体积 & 双阶段预估时间**：
  - 图片超分、视频补帧、视频超分三页队列顶部新增 **实时存储水位条 + 预估总体积 + 预计总耗时**，每个待处理任务行实时联动倍率、输出格式（PNG/JPG/WebP/BMP/TIFF）、编码质量与裁剪区间（切换「前 5 秒试跑」即时重算）；
  - **双阶段 ETA + 本机芯片自校准**：处理前按模型复杂度、像素量、Vulkan/CPU 与性能模式给出初始预估，并在每次实跑完成后用 EMA 自动校准当前手机芯片真实速率；处理中按实时帧率 / 进度每秒动态刷新「剩约 xx 秒」。
- **单元测试**：新增 `test/mobile_forecast_test.dart` 覆盖 >40 MB 单图、>1 GB 批量、256 MiB 内存拦截、存储不足拦截、5 秒裁剪联动与双阶段 ETA 自校准。

## [v1.1.1] - 2026-12-26 (MIT License, Third-Party Attributions & Dual-Platform Disclaimers)

> 为仓库正式确立 **MIT 开源许可证**，补齐第三方引擎与 AI 模型权重许可清单，并同步完善 Windows 与 Android 双端内置免责声明与开源许可入口。

### Added
- **开源许可与合规文档**：
  - 根目录新增标准 **[LICENSE](./LICENSE)**（MIT License，`Copyright (c) 2026 cxk-web (LuminaScale)`）；
  - 根目录新增 **[THIRD_PARTY_LICENSES.md](./THIRD_PARTY_LICENSES.md)**，明确隔离 LuminaScale 本体 MIT 协议与第三方运行库（Flutter、ncnn、ONNX Runtime、FFmpeg、libmpv、RNNoise 等）及 11 大类 AI 模型权重（特别标注 CodeFormer / S-Lab 1.0 非商业限制）；
  - [README.md](./README.md) 同步补充「免责声明与开源许可」章节与仓库目录索引。
- **Windows & Android 双端免责声明完善**：
  - **Windows 端**（`settings_dialog.dart`）：「设置 → 关于」新增 **`免责声明与开源许可`** 中英双语弹窗（涵盖本地离线承诺、MIT/AS IS 无担保、第三方模型许可隔离、AI 重建边界与高负载散热提示），内置直达 GitHub `LICENSE` 与 `THIRD_PARTY_LICENSES.md` 快捷入口；
  - **Android 端**（`mobile_components.dart`）：首次启动与「工坊设置 → 关于 → 使用协议与免责声明」升级为完整 4 条款，底部新增 **`MIT 协议原文`** 与 **`第三方许可清单`** 一键跳转按钮。

## [v1.1.0] - 2026-12-26 (Android Native Release · API 24–37)

> 正式发布 **Android 原生离线版（Android 7.0 – 17 / API 24–37）**，全面通过 **16 KB 页大小对齐（`zipalign -P 16`）** 与 **正式 Release 签名（`CN=LuminaScale Studio`）**，提供 **ARM64 主力包 / 32 位老机包 / 三架构通用包** 3 份精简安装包（均内置 5 套开箱即用离线模型，零 FFmpeg 冗余）。Windows x64 PC 端功能完全保留未受影响。

### Added
- **原创 Optical Prism Studio 移动端原生体验（`lib/features/mobile/`）**：
  - 4 标签单手交互工作台（`图片超分` / `视频补帧` / `视频超分` / `工坊设置`），自适应小屏、折叠屏与平板双栏布局，浅色暖雪白 + 深色黑曜石自动切换；
  - 全部连条分段胶囊、底部悬浮岛导航栏与开关均支持 **0ms 横向跟手拖动 + 跨格触觉反馈 + `easeOutBack` 弹性吸附**；
  - 同图层原生移动端弹窗：内置 **模型工坊**（支持「一键拉取全部 / 一键拉取本类」批量离线下载）、**设备硬件自检**、**处理历史**、**运行日志分享/导出**，以及「工坊设置 → 关于」中的 **GitHub 开源仓库与 Releases 一键直达入口**。
- **开箱即用 5 套离线模型 + 多格式全能输入输出**：
  - 安装包内置 5 套精选轻量化 AI 模型（`realesr-general-wdn-v3`、`upscayl-lite-4x`、`realesr-animevideov3`、`realcugan-se`、`rife-v4.25-lite`），首次启动自动原子解包至私有缓存目录，无网也能直接运行；
  - 图片支持 `PNG / JPG / WebP（100 档自动无损）/ BMP / TIFF` 5 种输出与任意格式文件管理器导入（`HEIC / AVIF / BMP / GIF` 等）；视频支持 `MP4 / WebM / 3GP` 封装与 `H.264 / H.265 / AV1` 编码选择及兼容降级。
- **零 FFmpeg 原生硬件媒体与 C++ / JNI 深度性能优化**：
  - **APK 极致瘦身**：剔除 Android 端无用的 `libmpv.so` 与 `libmediakitandroidhelper.so`，通用包直降 ~38.7 MB，ARM64 主力包仅 ~53 MB；
  - **图片超分 2× 提速 + 峰值内存砍半**：C++ 新增逐分块可分离 **Lanczos3 直接下采样**（消除 4× 模型出 2×/3× 时的 549 MiB 整帧中间分配），并打通零磁盘临时文件 **JNI `processImageDirect`**（`Bitmap → Direct ByteBuffer RGBA → Vulkan → 编码直出`），完整处理透明通道非预乘/预乘与白底合成；
  - **三线程双缓冲并行视频流水线 + 超分联动 RIFE 补帧**：`Lumina-Decode` ∥ Vulkan GPU 主线程 ∥ `Lumina-Encode` 三段异步重叠执行，并支持视频超分页直接勾选 **「联动补帧（关闭 / 2× / 3×）」** 单次编解码直出；
  - **400% 双指缩放分屏对比 + 视频片段试跑**：图片对比页支持双指捏合 / 双击 / `1× / 2× / 4×` 快捷缩放与视口坐标系像素级对齐分屏对比；视频双页支持 **「全片 / 前 5 秒试跑 / 自定义区间裁剪」**。

### Verified
- `flutter analyze` 0 问题，`flutter test` 25/25 全部通过；
- 三份 Release 正式签名 APK 全部通过 `zipalign -c -P 16 4`、`apksigner verify` 与零 `libmpv.so` 门禁；
- 已在 **Android 16 (`API 36`)** 实测零崩溃启动、JNI 直出 2× 图片超分入相册与 2.0× 缩放分屏对比，并在 **Android 17 (`API 37` · `PAGE_SIZE = 16384`)** 真实 16 KB 内核页大小下验证零崩溃启动与 Vulkan 5 模型就绪。

## [v1.0.0] - 2026-12-26 (Windows x64 PC Release)

> 当前仅正式发布 **Windows x64 PC 版**（提供 **Full 全量安装版 MSI**、**Base 基础安装版 MSI** 与 **Portable 便携免安装 ZIP** 三个发行版本）；Android 端代码已预留但尚未测试。

### Added
- **3 大官方 Windows 发行形态**：
  - `LuminaScale-1.0.0-x64-Full-Setup.msi`：全量离线安装版（内置全量 ncnn/ONNX/RIFE/CodeFormer/UVR/RNNoise 模型、MobileCLIP2 识别引擎、DirectML 运行时、FFmpeg/FFprobe 与 VC143 运行库）。
  - `LuminaScale-1.0.0-x64-Base-Setup.msi`：基础安装版（内置 10 组精选基础超分/插帧模型、MobileCLIP2 智能识别引擎、RNNoise 语音降噪、FFmpeg/FFprobe 与 VC143 运行库，其余重型模型可在模型中心按需拉取）。
  - `LuminaScale-1.0.0-windows-x64-portable.zip`：绿色免安装便携版（内置 FFmpeg/FFprobe 与 VC143 运行库，模型按需拉取）。
- **离线 AI 音频工坊全面重构**：
  - 6 大严格分轨模式（无损剥离 / 人声精修 / 提取人声 / 消除人声伴奏 / 分离双轨 / 人声与伴奏重混），伴奏轨与无损直剥彻底隔离人声滤镜；
  - 新增 **音轨无损回填原视频 (`-c:v copy`)**；
  - 原生 UVR `Kim_Vocal_2.onnx` 升级逐块线性峰值归一化、镜像填充与 67% 3× 重叠，轻声人声片段召回率跃升至 `99.6%`；
  - 波形区新增浅/深色自适应高对比指针、逐帧拖动定位、`←/→` 键盘微调、独立音量条/静音、15s 指针处试听、内置文件管理器、快捷/自定义音频预设、一键定位源文件与处理历史完整接入。
- **双脑智能识别 + 8D 纹理匹配 + RL v4**：
  - MobileCLIP2-S0 v3 扩展至 11 类场景，配合 8 维连续纹理后处理与本地强化学习；
  - 原生 Vulkan/CPU 后处理修复清晰度十字重影并升级 Lab-L 亮度域防光晕锐化。
- **旗舰桌面工作站体验**：
  - 重做工作区切换为 **160ms 无重影顺序淡切** + 统一双页右栏宽度（`352px`）+ 顶栏主按钮对称复用；
  - 18 处停靠面板关闭无效 `BackdropFilter`，硬件遥测隔离局部刷新，全面提升帧率与流畅度；
  - 新增 Windows 原生任务栏实时进度条（`ITaskbarList3`）、后台完成闪烁提醒、窗口尺寸/位置/最大化与深浅色主题持久化、`Ctrl+V` 剪贴板贴图与一键复制成品图；
  - 对比视口新增 **「卷帘 / 并排同步缩放」** 双视图切换；超分队列新增 **暂停/继续**、**单任务独立参数锁定**、**视频 In/Out 裁切**、**一键发送到音频工坊**、**自定义预设**、孤立 `.lumina_resume` 缓存清理、全套桌面快捷键与「设置 → 关于」GitHub 仓库直达入口。

### Fixed
- 修复 `~EngineImpl()` 在回收 Vulkan allocator 前遗漏释放 5 个 `ncnn::Net`（双模型混合与 CodeFormer 人脸修复）的潜在崩溃隐患。
- 修复跨工作区生命周期与退出/释放性能提示未覆盖音频工坊运行任务的问题。
- 修复英文模式下多处硬编码中文弹窗、角标与处理历史「音频」筛选标签翻译缺失。
