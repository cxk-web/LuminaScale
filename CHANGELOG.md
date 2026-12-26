# Changelog

All notable changes to **LuminaScale** are documented in this file.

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
