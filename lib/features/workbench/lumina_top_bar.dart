import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/ffi/lumina_ncnn_ffi.dart';
import '../../core/services/live_telemetry_service.dart';
import '../../core/services/window_bridge.dart';
import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/hud_language.dart';

/// Refined, spacious borderless glassmorphism Top Command Bar:
/// - Left: Clean brand identity + primary workspace switcher (`Upscaler | Audio`).
/// - Center: Generous draggable titlebar whitespace for effortless window movement.
/// - Right: On-demand Live AI Preview + single unified Hardware Status pill
///   (GPU name + live load/temp, full CPU/VRAM/RAM breakdown on hover, click for self-check)
///   + compact Model Hub pill + borderless ghost utility icon cluster + pinned Win11 captions.
class LuminaTopBar extends StatelessWidget {
  const LuminaTopBar({
    super.key,
    required this.isDarkMode,
    required this.onToggleTheme,
    this.onToggleThemeAt,
    required this.onPickFiles,
    required this.onOpenModelHub,
    required this.onOpenHistory,
    required this.onOpenDeviceCheck,
    required this.onSettings,
    this.compactHud = false,
    required this.onQuickAiPreview,
    this.onCancelAiPreview,
    this.hasLivePreview = false,
    this.onReleasePerformance,
    this.isReleasingPerformance = false,
    this.hasActiveWork = false,
    required this.gpuInfo,
    this.telemetry,
    this.telemetryListenable,
    required this.installedModelCount,
    required this.totalModelCount,
    this.downloadingModelCount = 0,
    this.downloadingModelFraction = 0.0,
    this.downloadingSummary = '',
    this.historyCount = 0,
    required this.canRunPreview,
    required this.isPreviewRunning,
    required this.taskCount,
    this.audioTaskCount = 0,
    this.canRunAudioPreview = false,
    this.isAudioPreviewRunning = false,
    this.hasAudioPreview = false,
    this.onQuickAudioPreview,
    this.upscalerBusy = false,
    this.audioBusy = false,
    this.isMaximized = false,
    this.onRequestClose,
    this.activePageIndex = 0,
    this.onSelectPage,
  });

  final bool isDarkMode;
  final VoidCallback onToggleTheme;
  final ValueChanged<Offset>? onToggleThemeAt;
  final VoidCallback onPickFiles;
  final VoidCallback onOpenModelHub;
  final VoidCallback onOpenHistory;
  final VoidCallback onOpenDeviceCheck;
  final VoidCallback onSettings;
  final bool compactHud;
  final VoidCallback onQuickAiPreview;
  final VoidCallback? onCancelAiPreview;
  final bool hasLivePreview;
  final VoidCallback? onReleasePerformance;
  final bool isReleasingPerformance;
  final bool hasActiveWork;
  final NativeGpuInfo gpuInfo;
  final HardwareTelemetrySample? telemetry;
  final ValueListenable<HardwareTelemetrySample?>? telemetryListenable;
  final int installedModelCount;
  final int totalModelCount;
  final int downloadingModelCount;
  final double downloadingModelFraction;
  final String downloadingSummary;
  final int historyCount;
  final bool canRunPreview;
  final bool isPreviewRunning;
  final int taskCount;
  final int audioTaskCount;
  final bool canRunAudioPreview;
  final bool isAudioPreviewRunning;
  final bool hasAudioPreview;
  final VoidCallback? onQuickAudioPreview;
  final bool upscalerBusy;
  final bool audioBusy;
  final bool isMaximized;
  final VoidCallback? onRequestClose;
  final int activePageIndex;
  final ValueChanged<int>? onSelectPage;

  @override
  Widget build(BuildContext context) {
    final screenW = MediaQuery.sizeOf(context).width;
    final isCompactMobile = screenW < 440;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        screenW >= 1140 ? 14 : (isCompactMobile ? 8 : 10),
        9,
        screenW >= 1140 ? 14 : (isCompactMobile ? 8 : 10),
        6,
      ),
      child: GlassPanel(
        padding: EdgeInsets.symmetric(
          horizontal: screenW >= 1140 ? 12 : (isCompactMobile ? 8 : 10),
          vertical: 6,
        ),
        borderRadius: 15,
        blurSigma: 20,
        borderColor: isDark
            ? Colors.white.withValues(alpha: 0.12)
            : Colors.black.withValues(alpha: 0.08),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final barW = constraints.maxWidth;
            // Clean breakpoints prioritizing generous center whitespace while keeping
            // Win11 caption controls permanently pinned flush-right.
            final showPageTabs = onSelectPage != null && barW >= 680;
            final showModelPill = barW >= 1020;
            final showHardwarePill = !compactHud && barW >= 640;
            final allowInlineMetrics = !compactHud && barW >= 920;
            final allowVramMetric = !compactHud && barW >= 1560;
            final showWinControls = Platform.isWindows && barW >= 480;
            final isAudioMode = activePageIndex == 1;
            final showContextualAction = isAudioMode
                ? (canRunAudioPreview && onQuickAudioPreview != null)
                : canRunPreview;
            final activeBadgeCount = isAudioMode ? audioTaskCount : taskCount;
            final compactGpuLabel = gpuInfo.shortGpuLabel
                .replaceAll(' · Vulkan', '')
                .replaceAll(' · CPU', '')
                .trim();

            return Row(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      // LEFT: Minimal draggable brand emblem
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onPanStart: (_) => WindowsWindowBridge.startDrag(),
                        onDoubleTap: () => WindowsWindowBridge.toggleMaximize(),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: isCompactMobile ? 25 : 27,
                              height: isCompactMobile ? 25 : 27,
                              decoration: BoxDecoration(
                                color: isDark
                                    ? const Color(0xFF1F242E)
                                    : const Color(0xFF1E293B),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.12),
                                ),
                              ),
                              child: Icon(
                                Icons.camera_rounded,
                                color: Colors.white,
                                size: isCompactMobile ? 14 : 15,
                              ),
                            ),
                            SizedBox(width: isCompactMobile ? 6 : 8),
                            const Text(
                              'LuminaScale',
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 13.5,
                                letterSpacing: -0.2,
                              ),
                            ),
                          ],
                        ),
                      ),

                      if (showPageTabs) ...[
                        const SizedBox(width: 10),
                        Container(
                          width: 1,
                          height: 18,
                          color: isDark ? Colors.white12 : Colors.black12,
                        ),
                        const SizedBox(width: 10),
                        _WorkspacePageSwitcher(
                          activeIndex: activePageIndex,
                          upscalerBusy: upscalerBusy,
                          audioBusy: audioBusy,
                          onSelect: onSelectPage!,
                        ),
                      ],

                      // CENTER + RIGHT: Open draggable titlebar zone + right-aligned sleek tools
                      Expanded(
                        child: Stack(
                          alignment: Alignment.centerRight,
                          children: [
                            Positioned.fill(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onPanStart: (_) =>
                                    WindowsWindowBridge.startDrag(),
                                onDoubleTap: () =>
                                    WindowsWindowBridge.toggleMaximize(),
                                child: const SizedBox.expand(),
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.only(left: 12),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerRight,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    AnimatedSize(
                                      duration: const Duration(
                                        milliseconds: 170,
                                      ),
                                      curve: Curves.easeOutCubic,
                                      alignment: Alignment.centerRight,
                                      child: showContextualAction
                                          ? Padding(
                                              padding: const EdgeInsets.only(
                                                right: 8,
                                              ),
                                              child: _LivePreviewButton(
                                                audioMode: isAudioMode,
                                                isRunning: isAudioMode
                                                    ? isAudioPreviewRunning
                                                    : isPreviewRunning,
                                                hasActivePreview: isAudioMode
                                                    ? hasAudioPreview
                                                    : hasLivePreview,
                                                compact: barW < 760,
                                                onTap: isAudioMode
                                                    ? onQuickAudioPreview
                                                    : ((isPreviewRunning ||
                                                            hasLivePreview)
                                                        ? (onCancelAiPreview ??
                                                            onQuickAiPreview)
                                                        : onQuickAiPreview),
                                              ),
                                            )
                                          : const SizedBox.shrink(),
                                    ),

                                    if (showHardwarePill) ...[
                                      if (telemetryListenable != null)
                                        ValueListenableBuilder<
                                            HardwareTelemetrySample?>(
                                          valueListenable: telemetryListenable!,
                                          builder: (context, liveSample, _) {
                                            final sample =
                                                liveSample ?? telemetry;
                                            return _UnifiedHardwarePill(
                                              gpuInfo: gpuInfo,
                                              gpuLabel: compactGpuLabel,
                                              telemetry: sample,
                                              showInlineMetrics:
                                                  allowInlineMetrics &&
                                                      sample != null,
                                              showVramMetric: allowVramMetric &&
                                                  sample != null,
                                              onTap: onOpenDeviceCheck,
                                            );
                                          },
                                        )
                                      else
                                        _UnifiedHardwarePill(
                                          gpuInfo: gpuInfo,
                                          gpuLabel: compactGpuLabel,
                                          telemetry: telemetry,
                                          showInlineMetrics:
                                              allowInlineMetrics &&
                                                  telemetry != null,
                                          showVramMetric: allowVramMetric &&
                                              telemetry != null,
                                          onTap: onOpenDeviceCheck,
                                        ),
                                      const SizedBox(width: 8),
                                    ],

                                    if (showModelPill) ...[
                                      _CompactModelPill(
                                        installedCount: installedModelCount,
                                        totalCount: totalModelCount,
                                        downloadingCount: downloadingModelCount,
                                        downloadingFraction:
                                            downloadingModelFraction,
                                        downloadingSummary: downloadingSummary,
                                        verbose: barW >= 1380,
                                        onTap: onOpenModelHub,
                                      ),
                                      const SizedBox(width: 6),
                                    ],

                                    if (showHardwarePill || showModelPill) ...[
                                      Container(
                                        width: 1,
                                        height: 16,
                                        color: isDark
                                            ? Colors.white12
                                            : Colors.black12,
                                      ),
                                      const SizedBox(width: 4),
                                    ],

                                    // Compact ghost utility cluster (no noisy per-button boxes)
                                    if (!showPageTabs &&
                                        onSelectPage != null) ...[
                                      _GhostIconBtn(
                                        tooltip: activePageIndex == 0
                                            ? context.hud(
                                                '切换到音频工坊',
                                                'Open Audio Studio',
                                              )
                                            : context.hud(
                                                '返回画质超分',
                                                'Back to Upscaler',
                                              ),
                                        icon: activePageIndex == 0
                                            ? Icons.graphic_eq_rounded
                                            : Icons.auto_awesome_rounded,
                                        size: isCompactMobile ? 28 : 30,
                                        onTap: () => onSelectPage!(
                                          activePageIndex == 0 ? 1 : 0,
                                        ),
                                      ),
                                      const SizedBox(width: 2),
                                    ],

                                    _GhostIconBtn(
                                      tooltip: activePageIndex == 1
                                          ? context.hud(
                                              '导入视频或音频${audioTaskCount > 0 ? " ($audioTaskCount)" : ""}',
                                              'Import audio / video${audioTaskCount > 0 ? " ($audioTaskCount)" : ""}',
                                            )
                                          : context.hud(
                                              '导入素材${taskCount > 0 ? " ($taskCount)" : ""}',
                                              'Import media${taskCount > 0 ? " ($taskCount)" : ""}',
                                            ),
                                      icon: activePageIndex == 1
                                          ? Icons.library_add_outlined
                                          : Icons.add_photo_alternate_outlined,
                                      badgeText: activeBadgeCount > 0
                                          ? '$activeBadgeCount'
                                          : null,
                                      badgeColor: LuminaColors.accentCyan,
                                      size: isCompactMobile ? 28 : 30,
                                      onTap: onPickFiles,
                                    ),
                                    const SizedBox(width: 2),

                                    if (!showModelPill) ...[
                                      _GhostIconBtn(
                                        tooltip: context.hud(
                                          '模型中心 ($installedModelCount/$totalModelCount)',
                                          'Models ($installedModelCount/$totalModelCount)',
                                        ),
                                        icon: Icons.hub_outlined,
                                        badgeText: installedModelCount > 0
                                            ? '$installedModelCount'
                                            : null,
                                        badgeColor: LuminaColors.safeGreen,
                                        size: isCompactMobile ? 28 : 30,
                                        onTap: onOpenModelHub,
                                      ),
                                      const SizedBox(width: 2),
                                    ],

                                    _GhostIconBtn(
                                      tooltip: context.hud(
                                        '历史记录${historyCount > 0 ? " ($historyCount)" : ""}',
                                        'History${historyCount > 0 ? " ($historyCount)" : ""}',
                                      ),
                                      icon: Icons.history_rounded,
                                      badgeText: historyCount > 0
                                          ? '$historyCount'
                                          : null,
                                      badgeColor: LuminaColors.accentViolet,
                                      size: isCompactMobile ? 28 : 30,
                                      onTap: onOpenHistory,
                                    ),

                                    if (!compactHud &&
                                        onReleasePerformance != null) ...[
                                      const SizedBox(width: 2),
                                      _ReleasePerformanceButton(
                                        isReleasing: isReleasingPerformance,
                                        hasActiveWork: hasActiveWork,
                                        size: isCompactMobile ? 28 : 30,
                                        onTap: isReleasingPerformance
                                            ? null
                                            : onReleasePerformance,
                                      ),
                                    ],

                                    const SizedBox(width: 2),
                                    _ThemeToggleBtn(
                                      isDarkMode: isDarkMode,
                                      size: isCompactMobile ? 28 : 30,
                                      onToggle: (origin) {
                                        if (onToggleThemeAt != null) {
                                          onToggleThemeAt!(origin);
                                        } else {
                                          onToggleTheme();
                                        }
                                      },
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(width: 2),
                _GhostIconBtn(
                  tooltip: context.hud('设置', 'Settings'),
                  icon: Icons.settings_outlined,
                  size: isCompactMobile ? 28 : 30,
                  onTap: onSettings,
                ),

                // Pinned native Win11 window caption controls (NEVER clipped)
                if (showWinControls) ...[
                  const SizedBox(width: 6),
                  Container(
                    width: 1,
                    height: 16,
                    color: isDark ? Colors.white12 : Colors.black12,
                  ),
                  const SizedBox(width: 4),
                  _CaptionControlBtn(
                    icon: Icons.remove_rounded,
                    tooltip: context.hud('最小化', 'Minimize'),
                    onTap: WindowsWindowBridge.minimize,
                  ),
                  const SizedBox(width: 2),
                  _CaptionControlBtn(
                    icon: isMaximized
                        ? Icons.filter_none_rounded
                        : Icons.crop_square_rounded,
                    iconSize: isMaximized ? 13 : 15,
                    tooltip: isMaximized
                        ? context.hud('还原窗口', 'Restore')
                        : context.hud('最大化', 'Maximize'),
                    onTap: WindowsWindowBridge.toggleMaximize,
                  ),
                  const SizedBox(width: 2),
                  _CaptionControlBtn(
                    icon: Icons.close_rounded,
                    tooltip: context.hud('关闭', 'Close'),
                    isClose: true,
                    onTap: onRequestClose ?? WindowsWindowBridge.close,
                  ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Unified Hardware Status Pill:
/// Merges the former separate GPU badge + wide telemetry bar into one sleek pill.
/// Shows `● RTX 5060 · 61% · 62°C` (plus optional VRAM on ultra-wide monitors),
/// while hovering reveals the complete 5-metric breakdown (CPU/GPU/Temp/VRAM/RAM).
class _UnifiedHardwarePill extends StatefulWidget {
  const _UnifiedHardwarePill({
    required this.gpuInfo,
    required this.gpuLabel,
    required this.telemetry,
    required this.showInlineMetrics,
    required this.showVramMetric,
    required this.onTap,
  });

  final NativeGpuInfo gpuInfo;
  final String gpuLabel;
  final HardwareTelemetrySample? telemetry;
  final bool showInlineMetrics;
  final bool showVramMetric;
  final VoidCallback onTap;

  @override
  State<_UnifiedHardwarePill> createState() => _UnifiedHardwarePillState();
}

class _UnifiedHardwarePillState extends State<_UnifiedHardwarePill> {
  bool _hovering = false;

  Color _loadColor(double pct) {
    if (pct >= 85) return LuminaColors.dangerRed;
    if (pct >= 65) return LuminaColors.warnAmber;
    return LuminaColors.accentCyan;
  }

  Color _tempColor(int tempC) {
    if (tempC >= 82) return LuminaColors.dangerRed;
    if (tempC >= 70) return LuminaColors.warnAmber;
    return LuminaColors.safeGreen;
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final sample = widget.telemetry;
    final online = widget.gpuInfo.vulkanAvailable;
    final dotColor = online ? LuminaColors.safeGreen : LuminaColors.warnAmber;

    final gpuPct = sample?.gpuPercent?.round();
    final gpuTemp = sample?.gpuTempC;
    final hasVram =
        sample != null &&
        sample.vramTotalBytes != null &&
        sample.vramTotalBytes! > 0;
    final vramPct = hasVram
        ? ((sample.vramUsedBytes ?? 0) / sample.vramTotalBytes! * 100.0)
            .clamp(0.0, 100.0)
        : 0.0;

    final tooltipLines = <String>[
      widget.gpuInfo.gpuName,
      context.hud(
        '推荐分块 Tile: ${widget.gpuInfo.recommendedTileSize}px · ${online ? "Vulkan FP16 已就绪" : "CPU 回退模式"}',
        'Tile: ${widget.gpuInfo.recommendedTileSize}px · ${online ? "Vulkan FP16 Ready" : "CPU Fallback"}',
      ),
      if (sample != null) ...[
        '────────────────────',
        context.hud(
          'CPU 占用：${sample.cpuPercent.round()}%',
          'CPU Load: ${sample.cpuPercent.round()}%',
        ),
        if (gpuPct != null)
          context.hud('GPU 占用：$gpuPct%', 'GPU Load: $gpuPct%'),
        if (gpuTemp != null)
          context.hud('GPU 温度：$gpuTemp°C', 'GPU Temp: $gpuTemp°C'),
        if (hasVram)
          context.hud(
            '显存占用：${sample.vramUsedGb.toStringAsFixed(1)} / ${sample.vramTotalGb.toStringAsFixed(1)} GB (${vramPct.round()}%)',
            'VRAM: ${sample.vramUsedGb.toStringAsFixed(1)} / ${sample.vramTotalGb.toStringAsFixed(1)} GB (${vramPct.round()}%)',
          ),
        if (sample.ramTotalBytes > 0)
          context.hud(
            '内存占用：${sample.ramUsedGb.toStringAsFixed(1)} / ${sample.ramTotalGb.toStringAsFixed(1)} GB (${sample.ramPercent.round()}%)',
            'RAM: ${sample.ramUsedGb.toStringAsFixed(1)} / ${sample.ramTotalGb.toStringAsFixed(1)} GB (${sample.ramPercent.round()}%)',
          ),
      ],
      context.hud('点击查看本机设备自检', 'Click for device diagnostics'),
    ];

    final showMetrics =
        widget.showInlineMetrics &&
        sample != null &&
        (gpuPct != null || gpuTemp != null || sample.cpuPercent >= 0);

    return UiTooltip(
      message: tooltipLines.join('\n'),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: _hovering
                  ? (isDark
                      ? Colors.white.withValues(alpha: 0.09)
                      : Colors.black.withValues(alpha: 0.07))
                  : (isDark
                      ? Colors.white.withValues(alpha: 0.045)
                      : Colors.black.withValues(alpha: 0.04)),
              borderRadius: BorderRadius.circular(99),
              border: Border.all(
                color: _hovering
                    ? dotColor.withValues(alpha: 0.45)
                    : (isDark
                        ? Colors.white.withValues(alpha: 0.10)
                        : Colors.black.withValues(alpha: 0.09)),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 6.5,
                  height: 6.5,
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: dotColor.withValues(alpha: 0.55),
                        blurRadius: 5,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                UiText(
                  widget.gpuLabel,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: isDark ? Colors.white.withValues(alpha: 0.92) : Colors.black87,
                  ),
                ),
                if (showMetrics) ...[
                  Container(
                    margin: const EdgeInsets.symmetric(horizontal: 7),
                    width: 1,
                    height: 10,
                    color: isDark ? Colors.white12 : Colors.black12,
                  ),
                  if (gpuPct != null) ...[
                    Text(
                      '$gpuPct%',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontFamily: 'Consolas',
                        fontWeight: FontWeight.w700,
                        color: _loadColor(sample.gpuPercent ?? 0),
                      ),
                    ),
                  ] else ...[
                    Text(
                      'CPU ${sample.cpuPercent.round()}%',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontFamily: 'Consolas',
                        fontWeight: FontWeight.w700,
                        color: _loadColor(sample.cpuPercent),
                      ),
                    ),
                  ],
                  if (gpuTemp != null) ...[
                    const SizedBox(width: 5),
                    Text(
                      '$gpuTemp°C',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontFamily: 'Consolas',
                        fontWeight: FontWeight.w700,
                        color: _tempColor(gpuTemp),
                      ),
                    ),
                  ],
                  if (widget.showVramMetric && hasVram) ...[
                    Container(
                      margin: const EdgeInsets.symmetric(horizontal: 6),
                      width: 1,
                      height: 10,
                      color: isDark ? Colors.white12 : Colors.black12,
                    ),
                    Text(
                      '${sample.vramUsedGb.toStringAsFixed(1)}/${sample.vramTotalGb.toStringAsFixed(0)}G',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontFamily: 'Consolas',
                        fontWeight: FontWeight.w700,
                        color: _loadColor(vramPct),
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact Model Hub Pill: keeps the high-frequency Models drawer clearly labeled
/// while consuming half the horizontal space of a full nav card.
class _CompactModelPill extends StatefulWidget {
  const _CompactModelPill({
    required this.installedCount,
    required this.totalCount,
    this.downloadingCount = 0,
    this.downloadingFraction = 0.0,
    this.downloadingSummary = '',
    required this.verbose,
    required this.onTap,
  });

  final int installedCount;
  final int totalCount;
  final int downloadingCount;
  final double downloadingFraction;
  final String downloadingSummary;
  final bool verbose;
  final VoidCallback onTap;

  @override
  State<_CompactModelPill> createState() => _CompactModelPillState();
}

class _CompactModelPillState extends State<_CompactModelPill> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isDownloading = widget.downloadingCount > 0;
    final badgeColor = isDownloading
        ? LuminaColors.accentCyan
        : (widget.installedCount > 0
            ? LuminaColors.safeGreen
            : LuminaColors.warnAmber);
    final dlPct = (widget.downloadingFraction * 100).round().clamp(1, 99);

    return UiTooltip(
      message: isDownloading
          ? context.hud(
              '后台静默下载中：${widget.downloadingSummary}\n点击打开模型中心查看或取消',
              'Downloading in background: ${widget.downloadingSummary}\nClick to inspect or cancel',
            )
          : context.hud(
              '模型中心（已下载 ${widget.installedCount}/${widget.totalCount}）',
              'Model Hub (${widget.installedCount}/${widget.totalCount} installed)',
            ),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: InkWell(
          onTap: widget.onTap,
          borderRadius: BorderRadius.circular(8),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 8.5),
            decoration: BoxDecoration(
              color: isDownloading
                  ? LuminaColors.accentCyan.withValues(alpha: 0.14)
                  : (_hovering
                      ? (isDark
                          ? Colors.white.withValues(alpha: 0.09)
                          : Colors.black.withValues(alpha: 0.065))
                      : (isDark
                          ? Colors.white.withValues(alpha: 0.04)
                          : Colors.black.withValues(alpha: 0.035))),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: isDownloading
                    ? LuminaColors.accentCyan.withValues(alpha: 0.45)
                    : (isDark
                        ? Colors.white.withValues(alpha: _hovering ? 0.14 : 0.08)
                        : Colors.black.withValues(alpha: _hovering ? 0.12 : 0.07)),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isDownloading)
                  const SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: LuminaColors.accentCyan,
                    ),
                  )
                else
                  Icon(
                    Icons.hub_outlined,
                    size: 14,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
                const SizedBox(width: 5),
                Text(
                  widget.verbose
                      ? context.hud('模型中心', 'Models')
                      : context.hud('模型', 'Models'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: isDark ? Colors.white.withValues(alpha: 0.88) : Colors.black87,
                  ),
                ),
                const SizedBox(width: 5),
                Text(
                  isDownloading
                      ? '↓$dlPct%'
                      : '${widget.installedCount}/${widget.totalCount}',
                  style: TextStyle(
                    fontSize: 10,
                    fontFamily: 'Consolas',
                    fontWeight: FontWeight.w700,
                    color: badgeColor,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Borderless ghost utility icon button with soft hover surface and optional tiny counter dot.
class _GhostIconBtn extends StatefulWidget {
  const _GhostIconBtn({
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.badgeText,
    this.badgeColor = LuminaColors.safeGreen,
    this.size = 30,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final String? badgeText;
  final Color badgeColor;
  final double size;

  @override
  State<_GhostIconBtn> createState() => _GhostIconBtnState();
}

class _GhostIconBtnState extends State<_GhostIconBtn> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return UiTooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: InkWell(
          onTap: widget.onTap,
          borderRadius: BorderRadius.circular(8),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            width: widget.size,
            height: widget.size,
            decoration: BoxDecoration(
              color: _hovering
                  ? (isDark
                      ? Colors.white.withValues(alpha: 0.10)
                      : Colors.black.withValues(alpha: 0.065))
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            alignment: Alignment.center,
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.center,
              children: [
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 190),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  transitionBuilder: (child, anim) => FadeTransition(
                    opacity: anim,
                    child: ScaleTransition(
                      scale: Tween<double>(begin: 0.82, end: 1.0).animate(anim),
                      child: child,
                    ),
                  ),
                  child: Icon(
                    widget.icon,
                    key: ValueKey(widget.icon.codePoint),
                    size: 16.5,
                    color: _hovering
                        ? (isDark ? Colors.white : Colors.black)
                        : (isDark ? Colors.white70 : Colors.black87),
                  ),
                ),
                if (widget.badgeText != null)
                  Positioned(
                    right: -5,
                    top: -4,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 3.5,
                        vertical: 0.5,
                      ),
                      constraints: const BoxConstraints(minWidth: 13),
                      decoration: BoxDecoration(
                        color: widget.badgeColor,
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: Text(
                        widget.badgeText!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 8.5,
                          height: 1.15,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ThemeToggleBtn extends StatefulWidget {
  const _ThemeToggleBtn({
    required this.isDarkMode,
    required this.onToggle,
    this.size = 30,
  });

  final bool isDarkMode;
  final ValueChanged<Offset> onToggle;
  final double size;

  @override
  State<_ThemeToggleBtn> createState() => _ThemeToggleBtnState();
}

class _ThemeToggleBtnState extends State<_ThemeToggleBtn> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return UiTooltip(
      message: widget.isDarkMode
          ? context.hud('切换浅色模式', 'Switch to light mode')
          : context.hud('切换深色暗房模式', 'Switch to dark mode'),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: Builder(
          builder: (btnCtx) {
            return InkWell(
              onTap: () {
                final box = btnCtx.findRenderObject() as RenderBox?;
                final center = box != null && box.hasSize
                    ? box.localToGlobal(box.size.center(Offset.zero))
                    : Offset.zero;
                widget.onToggle(center);
              },
              borderRadius: BorderRadius.circular(8),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                width: widget.size,
                height: widget.size,
                decoration: BoxDecoration(
                  color: _hovering
                      ? (isDark
                          ? Colors.white.withValues(alpha: 0.10)
                          : Colors.black.withValues(alpha: 0.065))
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 280),
                  transitionBuilder: (child, anim) {
                    return RotationTransition(
                      turns: Tween<double>(begin: 0.72, end: 1.0).animate(anim),
                      child: ScaleTransition(
                        scale: CurvedAnimation(
                          parent: anim,
                          curve: Curves.easeOutBack,
                        ),
                        child: FadeTransition(opacity: anim, child: child),
                      ),
                    );
                  },
                  child: Icon(
                    widget.isDarkMode
                        ? Icons.light_mode_rounded
                        : Icons.dark_mode_rounded,
                    key: ValueKey(widget.isDarkMode),
                    size: 16.5,
                    color: widget.isDarkMode
                        ? LuminaColors.warnAmber
                        : LuminaColors.accentViolet,
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _CaptionControlBtn extends StatefulWidget {
  const _CaptionControlBtn({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.isClose = false,
    this.iconSize = 16,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool isClose;
  final double iconSize;

  @override
  State<_CaptionControlBtn> createState() => _CaptionControlBtnState();
}

class _CaptionControlBtnState extends State<_CaptionControlBtn> {
  bool _hovering = false;
  int? _pressedPointer;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = _hovering
        ? (widget.isClose
            ? const Color(0xFFE11D48)
            : (isDark
                ? Colors.white.withValues(alpha: 0.14)
                : Colors.black.withValues(alpha: 0.08)))
        : Colors.transparent;
    final fg = _hovering && widget.isClose
        ? Colors.white
        : (isDark ? Colors.white70 : Colors.black87);

    return UiTooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) {
            if ((event.buttons & kPrimaryMouseButton) != 0) {
              _pressedPointer = event.pointer;
            }
          },
          onPointerUp: (event) {
            final matched = _pressedPointer == event.pointer;
            _pressedPointer = null;
            if (matched && _hovering) widget.onTap();
          },
          onPointerCancel: (_) => _pressedPointer = null,
          child: Container(
            width: 30,
            height: 28,
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(widget.icon, size: widget.iconSize, color: fg),
          ),
        ),
      ),
    );
  }
}

class _LivePreviewButton extends StatelessWidget {
  const _LivePreviewButton({
    this.audioMode = false,
    required this.isRunning,
    this.hasActivePreview = false,
    required this.compact,
    required this.onTap,
  });

  final bool audioMode;
  final bool isRunning;
  final bool hasActivePreview;
  final bool compact;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final bgColor = isRunning
        ? const Color(0xFFDC2626)
        : (hasActivePreview
            ? (audioMode ? const Color(0xFF0E7490) : const Color(0xFF334155))
            : const Color(0xFF2563EB));
    final tip = audioMode
        ? (isRunning
            ? context.hud('正在生成 15 秒音频试听，点击取消', 'Cancel 15s audio audition')
            : context.hud(
                '从当前指针位置试听 15 秒处理后效果 (Ctrl+P)',
                'Audition 15s processed audio from playhead (Ctrl+P)',
              ))
        : (isRunning
            ? context.hud('点击取消实时 AI 对比推理', 'Cancel live AI preview')
            : (hasActivePreview
                ? context.hud('关闭当前 AI 对比，恢复原图显示', 'Close live AI preview')
                : context.hud(
                    '生成实时 AI 效果对比 (Ctrl+P)',
                    'Generate live AI preview (Ctrl+P)',
                  )));

    return Tooltip(
      message: tip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          height: 28,
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 8 : 10,
          ),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.16),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isRunning)
                const Icon(Icons.close_rounded, size: 14, color: Colors.white)
              else if (audioMode)
                Icon(
                  hasActivePreview
                      ? Icons.hearing_rounded
                      : Icons.headphones_rounded,
                  size: 13.5,
                  color: Colors.white,
                )
              else if (hasActivePreview)
                const Icon(
                  Icons.visibility_off_rounded,
                  size: 13.5,
                  color: Colors.white,
                )
              else
                const Icon(
                  Icons.compare_rounded,
                  size: 13.5,
                  color: Colors.white,
                ),
              if (!compact) ...[
                const SizedBox(width: 5),
                UiText(
                  audioMode
                      ? (isRunning
                          ? context.hud('取消试听', 'Cancel')
                          : (hasActivePreview
                              ? context.hud('重新试听', 'Re-Audition')
                              : context.hud('试听效果', 'Audition')))
                      : (isRunning
                          ? context.hud('取消对比', 'Cancel')
                          : (hasActivePreview
                              ? context.hud('关闭对比', 'Close')
                              : context.hud('实时对比', 'Preview'))),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _ReleasePerformanceButton extends StatefulWidget {
  const _ReleasePerformanceButton({
    required this.isReleasing,
    required this.hasActiveWork,
    required this.onTap,
    this.size = 30,
  });

  final bool isReleasing;
  final bool hasActiveWork;
  final VoidCallback? onTap;
  final double size;

  @override
  State<_ReleasePerformanceButton> createState() =>
      _ReleasePerformanceButtonState();
}

class _ReleasePerformanceButtonState extends State<_ReleasePerformanceButton> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = widget.hasActiveWork
        ? LuminaColors.warnAmber
        : LuminaColors.safeGreen;

    final tooltip = widget.isReleasing
        ? context.hud('正在释放显卡显存与内存缓存...', 'Releasing GPU VRAM and cache...')
        : widget.hasActiveWork
            ? context.hud(
                '当前有任务运行中，点击释放性能将先提醒确认',
                'Tasks running; click to confirm memory release',
              )
            : context.hud(
                '释放性能：清理 Vulkan 显存池、预览缓存与闲置内存',
                'Free memory: release Vulkan VRAM pool & preview cache',
              );

    return UiTooltip(
      message: tooltip,
      child: MouseRegion(
        cursor: widget.onTap != null
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: InkWell(
          onTap: widget.onTap,
          borderRadius: BorderRadius.circular(8),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            width: widget.size,
            height: widget.size,
            decoration: BoxDecoration(
              color: widget.hasActiveWork
                  ? LuminaColors.warnAmber.withValues(alpha: 0.14)
                  : (_hovering
                      ? (isDark
                          ? Colors.white.withValues(alpha: 0.10)
                          : Colors.black.withValues(alpha: 0.065))
                      : Colors.transparent),
              borderRadius: BorderRadius.circular(8),
            ),
            alignment: Alignment.center,
            child: widget.isReleasing
                ? SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: accent,
                    ),
                  )
                : Icon(
                    Icons.cleaning_services_rounded,
                    size: 15.5,
                    color: accent,
                  ),
          ),
        ),
      ),
    );
  }
}

class _WorkspacePageSwitcher extends StatefulWidget {
  const _WorkspacePageSwitcher({
    required this.activeIndex,
    this.upscalerBusy = false,
    this.audioBusy = false,
    required this.onSelect,
  });

  final int activeIndex;
  final bool upscalerBusy;
  final bool audioBusy;
  final ValueChanged<int> onSelect;

  @override
  State<_WorkspacePageSwitcher> createState() => _WorkspacePageSwitcherState();
}

class _WorkspacePageSwitcherState extends State<_WorkspacePageSwitcher> {
  int? _hoverIndex;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final activeIdx = widget.activeIndex.clamp(0, 1);

    Widget tab(int idx, IconData icon, String zh, String en, bool busy) {
      final selected = activeIdx == idx;
      final hovered = _hoverIndex == idx && !selected;
      final fgColor = selected
          ? LuminaColors.accentCyan
          : hovered
              ? (isDark ? Colors.white.withValues(alpha: 0.88) : Colors.black87)
              : (isDark ? Colors.white60 : Colors.black54);
      return Expanded(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hoverIndex = idx),
          onExit: (_) {
            if (_hoverIndex == idx) setState(() => _hoverIndex = null);
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => widget.onSelect(idx),
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AnimatedScale(
                        scale: selected ? 1.04 : 0.96,
                        duration: const Duration(milliseconds: 170),
                        curve: Curves.easeOutCubic,
                        child: Icon(icon, size: 13, color: fgColor),
                      ),
                      const SizedBox(width: 5),
                      AnimatedDefaultTextStyle(
                        duration: const Duration(milliseconds: 170),
                        curve: Curves.easeOutCubic,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w500,
                          color: fgColor,
                        ),
                        child: Text(
                          context.hud(zh, en),
                          maxLines: 1,
                          softWrap: false,
                        ),
                      ),
                      if (busy && !selected) ...[
                        const SizedBox(width: 4),
                        Container(
                          width: 5,
                          height: 5,
                          decoration: const BoxDecoration(
                            color: LuminaColors.accentCyan,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      width: 184,
      height: 28,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: isDark
            ? Colors.white.withValues(alpha: 0.045)
            : Colors.black.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(9),
        border: Border.all(
          color: isDark
              ? Colors.white.withValues(alpha: 0.09)
              : Colors.black.withValues(alpha: 0.08),
        ),
      ),
      child: Stack(
        children: [
          // Smooth gliding indicator pill synced with WorkspaceDeck (170ms)
          Positioned.fill(
            child: AnimatedAlign(
              alignment: activeIdx == 0
                  ? Alignment.centerLeft
                  : Alignment.centerRight,
              duration: const Duration(milliseconds: 170),
              curve: Curves.easeOutCubic,
              child: FractionallySizedBox(
                widthFactor: 0.5,
                heightFactor: 1.0,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        LuminaColors.accentCyan.withValues(
                          alpha: isDark ? 0.24 : 0.18,
                        ),
                        LuminaColors.accentCyan.withValues(
                          alpha: isDark ? 0.14 : 0.10,
                        ),
                      ],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(
                      color: LuminaColors.accentCyan.withValues(
                        alpha: isDark ? 0.56 : 0.45,
                      ),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: LuminaColors.accentCyan.withValues(
                          alpha: isDark ? 0.20 : 0.12,
                        ),
                        blurRadius: 8,
                        offset: const Offset(0, 1),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Row(
            children: [
              tab(0, Icons.auto_awesome_rounded, '画质超分', 'Upscaler',
                  widget.upscalerBusy),
              tab(1, Icons.graphic_eq_rounded, '音频工坊', 'Audio',
                  widget.audioBusy),
            ],
          ),
        ],
      ),
    );
  }
}
