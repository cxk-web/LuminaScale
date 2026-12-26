import '../../core/widgets/hud_language.dart';
import 'package:material_ui/material_ui.dart';
import '../../core/models/media_models.dart';
import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/monolith_kit.dart';

/// Animated real-time storage watermark gauge showing output estimate,
/// peak temporary space and available disk margin.
class StorageGaugeWidget extends StatelessWidget {
  const StorageGaugeWidget({
    super.key,
    required this.summary,
  });

  final BatchStorageSummary summary;

  Color _riskColor(StorageRiskLevel level) {
    switch (level) {
      case StorageRiskLevel.safe:
        return LuminaColors.safeGreen;
      case StorageRiskLevel.warning:
        return LuminaColors.warnAmber;
      case StorageRiskLevel.insufficient:
        return LuminaColors.dangerRed;
    }
  }

  String _riskBadge(StorageRiskLevel level) {
    switch (level) {
      case StorageRiskLevel.safe:
        return '空间充裕';
      case StorageRiskLevel.warning:
        return '空间紧张';
      case StorageRiskLevel.insufficient:
        return '空间不足';
    }
  }

  @override
  Widget build(BuildContext context) {
    final color = _riskColor(summary.riskLevel);
    final clampedRatio = summary.usageRatio.clamp(0.0, 1.0);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final videoOnly = summary.items.isNotEmpty &&
        summary.items.every((i) => i.targetFps != null);

    return MonolithSpotlightCard(
      padding: const EdgeInsets.all(14),
      borderRadius: 14,
      accentColor: color,
      backgroundColor: isDark
          ? LuminaColors.darkSurface
          : LuminaColors.lightSurface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.storage_rounded, size: 17, color: color),
              const SizedBox(width: 7),
              Expanded(child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: Text(
                context.hud('智能空间预估', 'Storage'),
                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
              ))),
              AnimatedContainer(
                duration: const Duration(milliseconds: 260),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(99),
                ),
                child: UiText(
                  _riskBadge(summary.riskLevel),
                  style: TextStyle(
                    color: color,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          // MONOLITH segmented matrix disk watermark bar
          MonolithSegmentedBar(
            ratio: summary.items.isEmpty ? 0.0 : clampedRatio.clamp(0.05, 1.0),
            label: 'DISK WATERMARK',
            valueText: '${(clampedRatio * 100).toStringAsFixed(1)}%',
            segments: 20,
            accentColor: color,
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: _MetricCol(
                  title: context.hud('预计成品', 'Output'),
                  value: formatBytes(summary.totalEstimatedOutputBytes),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _MetricCol(
                  title: videoOnly ? context.hud('连续流式零临时帧', 'Streaming') : context.hud('临时空间峰值', 'Peak temp'),
                  value: formatBytes(summary.peakTempBytes),
                  accent: LuminaColors.accentTeal,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _MetricCol(
                  title: context.hud('磁盘可用', 'Free space'),
                  value: summary.availableDiskBytes < 0
                      ? context.hud('未知', 'Unknown')
                      : formatBytes(summary.availableDiskBytes),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          UiText(
            summary.advisoryMessage,
            style: TextStyle(
              fontSize: 11.5,
              color: summary.riskLevel == StorageRiskLevel.safe
                  ? (isDark ? Colors.white60 : Colors.black54)
                  : color,
            ),
          ),
        ],
      ),
    );
  }
}

class _MetricCol extends StatelessWidget {
  const _MetricCol({
    required this.title,
    required this.value,
    this.accent,
  });

  final String title;
  final String value;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        UiText(
          title,
          style: TextStyle(
            fontSize: 10.5,
            color: isDark ? Colors.white54 : Colors.black54,
          ),
        ),
        const SizedBox(height: 2),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          child: UiText(
            value,
            key: ValueKey(value),
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: accent,
            ),
          ),
        ),
      ],
    );
  }
}
