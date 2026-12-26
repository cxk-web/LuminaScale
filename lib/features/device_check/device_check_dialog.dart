import '../../core/widgets/hud_language.dart';
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import '../../core/models/media_models.dart';
import '../../core/services/device_diagnostics_service.dart';
import '../../core/services/lumina_service.dart';
import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/monolith_kit.dart';

/// Glassmorphism + MONOLITH // UI Telemetry "本机设备自检" Dialog.
/// Combines ALH Pro's comprehensive hardware/engine/feature readiness audit
/// with LuminaScale's darkroom glassmorphism & MONOLITH precision widgets.
class DeviceSelfCheckDialog extends StatefulWidget {
  const DeviceSelfCheckDialog({
    super.key,
    required this.engineService,
    this.cachedModels,
    this.onOpenModelHub,
    this.initialReport,
  });

  final LuminaEngineService engineService;
  final List<ModelEntryView>? cachedModels;
  final VoidCallback? onOpenModelHub;
  final DeviceDiagnosticsReport? initialReport;

  @override
  State<DeviceSelfCheckDialog> createState() => _DeviceSelfCheckDialogState();
}

class _DeviceSelfCheckDialogState extends State<DeviceSelfCheckDialog> {
  DeviceDiagnosticsReport? _report;
  bool _loading = true;
  String? _error;
  bool _copiedAll = false;
  Timer? _copyResetTimer;

  @override
  void initState() {
    super.initState();
    if (widget.initialReport != null) {
      _report = widget.initialReport;
      _loading = false;
    } else {
      _runCheck();
    }
  }

  @override
  void dispose() {
    _copyResetTimer?.cancel();
    super.dispose();
  }

  Future<void> _runCheck() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final report = await DeviceDiagnosticsService.runSelfCheck(
        engineService: widget.engineService,
        cachedModels: widget.cachedModels,
      );
      if (!mounted) return;
      setState(() {
        _report = report;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _copyFullReport() async {
    final report = _report;
    if (report == null) return;
    await Clipboard.setData(ClipboardData(text: context.ui(report.toPlainTextReport())));
    if (!mounted) return;
    _copyResetTimer?.cancel();
    setState(() => _copiedAll = true);
    _copyResetTimer = Timer(const Duration(milliseconds: 1700), () {
      if (mounted) setState(() => _copiedAll = false);
    });
  }

  Color _severityColor(CheckSeverity s) {
    switch (s) {
      case CheckSeverity.ready:
        return LuminaColors.safeGreen;
      case CheckSeverity.warning:
        return LuminaColors.warnAmber;
      case CheckSeverity.missing:
        return LuminaColors.dangerRed;
    }
  }

  IconData _severityIcon(CheckSeverity s) {
    switch (s) {
      case CheckSeverity.ready:
        return Icons.check_circle_rounded;
      case CheckSeverity.warning:
        return Icons.warning_amber_rounded;
      case CheckSeverity.missing:
        return Icons.cancel_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final screen = MediaQuery.sizeOf(context);
    final dialogWidth = screen.width < 720 ? screen.width - 28 : 660.0;
    final dialogMaxHeight = (screen.height * 0.84).clamp(420.0, 740.0);

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 20),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: dialogWidth,
          maxHeight: dialogMaxHeight,
        ),
        child: GlassPanel(
          enableBlur: true,
          borderRadius: 22,
          blurSigma: 28,
          padding: const EdgeInsets.fromLTRB(22, 18, 22, 18),
          borderColor: isDark
              ? Colors.white.withValues(alpha: 0.16)
              : Colors.black.withValues(alpha: 0.1),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Header
              Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      gradient: LuminaColors.primaryGradient,
                      borderRadius: BorderRadius.circular(11),
                      boxShadow: [
                        BoxShadow(
                          color: LuminaColors.accentCyan.withValues(alpha: 0.34),
                          blurRadius: 14,
                          offset: const Offset(0, 3),
                        ),
                      ],
                    ),
                    child: const Icon(
                      Icons.monitor_heart_rounded,
                      color: Colors.white,
                      size: 19,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const UiText(
                          '本机设备自检',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.2,
                          ),
                        ),
                        UiText(
                          _report == null
                              ? '正在实时扫描 Vulkan GPU、显存、驱动与 AI 引擎…'
                              : 'GPU / 显存 / 驱动 / 硬编器与全功能就绪度诊断',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: isDark ? Colors.white54 : Colors.black54,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_report != null && !_loading)
                    MonolithLiveStatusBadge(
                      status: _report!.hasMissingItems
                          ? MonolithStatus.degraded
                          : MonolithStatus.online,
                      label: _report!.hasMissingItems
                          ? '${_report!.readyFeatureCount}/${_report!.features.length} 就绪'
                          : '全部就绪',
                      animate: true,
                    ),
                  const SizedBox(width: 6),
                  IconButton(
                    tooltip: context.hud('关闭', 'Close'),
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 19),
                  ),
                ],
              ),
              const SizedBox(height: 14),

              // Body
              Flexible(
                child: _loading
                    ? const Padding(
                        padding: EdgeInsets.symmetric(vertical: 56),
                        child: Center(
                          child: MonolithSignalMatrixLoader(
                            label: 'SCANNING GPU · VRAM · NVENC · AI WEIGHTS',
                          ),
                        ),
                      )
                    : _error != null
                        ? Center(
                            child: UiText(
                              '自检异常：$_error',
                              style: const TextStyle(
                                color: LuminaColors.dangerRed,
                              ),
                            ),
                          )
                        : _buildReportContent(context, _report!, isDark),
              ),

              const SizedBox(height: 14),

              // Footer actions (responsive Wrap so narrow mobile screens never clip buttons)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  OutlinedButton.icon(
                    onPressed: _loading ? null : _runCheck,
                    icon: const Icon(Icons.refresh_rounded, size: 15),
                    label: const UiText('重新自检'),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                    ),
                  ),
                  OutlinedButton.icon(
                    onPressed: _report == null ? null : _copyFullReport,
                    icon: Icon(
                      _copiedAll
                          ? Icons.check_rounded
                          : Icons.content_copy_rounded,
                      size: 14,
                    ),
                    label: UiText(_copiedAll ? '已复制诊断报告' : '复制报告'),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                    ),
                  ),
                  if (_report != null &&
                      _report!.hasMissingItems &&
                      widget.onOpenModelHub != null)
                    TextButton.icon(
                      onPressed: () {
                        Navigator.of(context).pop();
                        widget.onOpenModelHub!();
                      },
                      icon: const Icon(Icons.hub_rounded, size: 15),
                      label: const UiText('补充模型'),
                    ),
                  FilledButton(
                    onPressed: () => Navigator.of(context).pop(),
                    style: FilledButton.styleFrom(
                      backgroundColor: LuminaColors.accentCyan,
                      foregroundColor: const Color(0xFF04101A),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 24,
                        vertical: 11,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(11),
                      ),
                    ),
                    child: const UiText(
                      '确定',
                      style: TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildReportContent(
    BuildContext context,
    DeviceDiagnosticsReport report,
    bool isDark,
  ) {
    final vramUsedRatio = (report.vramTotalBytes > 0 && report.vramFreeBytes > 0)
        ? (1.0 - report.vramFreeBytes / report.vramTotalBytes).clamp(0.0, 1.0)
        : 0.0;
    final ramUsedRatio = (report.ramTotalBytes > 0 && report.ramFreeBytes > 0)
        ? (1.0 - report.ramFreeBytes / report.ramTotalBytes).clamp(0.0, 1.0)
        : 0.0;

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Section 1: Hardware Telemetry Card (MONOLITH Spotlight + Reticles)
          MonolithSpotlightCard(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _SpecRow(
                  label: '计算设备',
                  value: report.gpuSummaryText,
                  highlight: false,
                ),
                const SizedBox(height: 6),
                _SpecRow(
                  label: '推荐计算设备',
                  value: report.recommendedGpuText,
                  highlight: true,
                ),
                const SizedBox(height: 6),
                _SpecRow(
                  label: '处理器',
                  value: '${report.cpuName} · ${report.cpuCores} 核',
                ),
                const SizedBox(height: 6),
                _SpecRow(
                  label: '显卡驱动',
                  value: report.gpuDriverVersion,
                ),
                const SizedBox(height: 12),
                // Precision segmented VRAM & RAM telemetry bars
                if (report.vramTotalBytes > 0) ...[
                  MonolithSegmentedBar(
                    ratio: vramUsedRatio > 0 ? vramUsedRatio : 0.25,
                    label: '显存 VRAM',
                    valueText: report.vramSummaryText,
                    sublabel: vramUsedRatio > 0
                        ? '已占 ${(vramUsedRatio * 100).round()}%'
                        : null,
                    segments: 24,
                    accentColor: LuminaColors.accentCyan,
                  ),
                  const SizedBox(height: 10),
                ],
                if (report.ramTotalBytes > 0)
                  MonolithSegmentedBar(
                    ratio: ramUsedRatio > 0 ? ramUsedRatio : 0.4,
                    label: '系统内存 RAM',
                    valueText: report.ramSummaryText,
                    sublabel: ramUsedRatio > 0
                        ? '已占 ${(ramUsedRatio * 100).round()}%'
                        : null,
                    segments: 24,
                    accentColor: LuminaColors.accentViolet,
                  ),
              ],
            ),
          ),

          const SizedBox(height: 12),

          // Section 2: Accelerator & Model Lines (ALH Pro color-coded scannable summary)
          MonolithSpotlightCard(
            padding: const EdgeInsets.all(14),
            accentColor: LuminaColors.accentViolet,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                UiText(
                  '引擎与加速管线',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.4,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
                ),
                const SizedBox(height: 8),
                ...report.engineLines.map((line) {
                  final color = _severityColor(line.severity);
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3.5),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 1.5),
                          child: Icon(
                            _severityIcon(line.severity),
                            size: 14,
                            color: color,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text.rich(
                            TextSpan(
                              children: [
                                TextSpan(
                                  text: context.ui('${line.label}：'),
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w700,
                                    color: color,
                                  ),
                                ),
                                TextSpan(
                                  text: context.ui(line.statusText),
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: color.withValues(alpha: 0.92),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                }),
              ],
            ),
          ),

          const SizedBox(height: 12),

          // Section 3: Feature Readiness Matrix (功能自检)
          MonolithSpotlightCard(
            padding: const EdgeInsets.all(14),
            accentColor: LuminaColors.accentCyan,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    UiText(
                      '功能自检',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.4,
                        color: isDark ? Colors.white : Colors.black87,
                      ),
                    ),
                    const Spacer(),
                    UiText(
                      '${report.readyFeatureCount}/${report.features.length} 项完全可用',
                      style: TextStyle(
                        fontSize: 11,
                        fontFamily: 'Consolas',
                        color: isDark ? Colors.white54 : Colors.black54,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ...report.features.map((f) {
                  final color = _severityColor(f.severity);
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: color,
                          ),
                        ),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              UiText(
                                f.name,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: color,
                                ),
                              ),
                              UiText(
                                f.detail,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color:
                                      isDark ? Colors.white54 : Colors.black54,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: color.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(99),
                            border: Border.all(
                              color: color.withValues(alpha: 0.36),
                            ),
                          ),
                          child: UiText(
                            f.statusText,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: color,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                }),
              ],
            ),
          ),

          const SizedBox(height: 12),

          // Section 4: MONOLITH Tactile Copy Field for models_cache directory
          MonolithTactileCopyField(
            label: 'MODELS CACHE PATH',
            value: report.modelsCacheDir,
          ),
        ],
      ),
    );
  }
}

class _SpecRow extends StatelessWidget {
  const _SpecRow({
    required this.label,
    required this.value,
    this.highlight = false,
  });

  final String label;
  final String value;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 96,
          child: UiText(
            '$label：',
            style: TextStyle(
              fontSize: 12.5,
              color: isDark ? Colors.white54 : Colors.black54,
            ),
          ),
        ),
        Expanded(
          child: UiText(
            value,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: highlight ? FontWeight.w700 : FontWeight.w500,
              color: highlight
                  ? LuminaColors.accentCyan
                  : (isDark ? Colors.white : Colors.black87),
            ),
          ),
        ),
      ],
    );
  }
}
