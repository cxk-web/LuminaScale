import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/hud_language.dart';

/// Compact In/Out clip trimming control for Video Upscaling tasks.
/// Lets users upscale a selected time range instead of processing the entire video.
class VideoTrimRangeCard extends StatelessWidget {
  const VideoTrimRangeCard({
    super.key,
    required this.durationSecs,
    required this.trimStartSec,
    required this.trimEndSec,
    required this.onChanged,
    required this.onReset,
  });

  final double durationSecs;
  final double? trimStartSec;
  final double? trimEndSec;
  final void Function(double startSec, double endSec) onChanged;
  final VoidCallback onReset;

  String _fmt(double secs) {
    final s = secs.isFinite && secs > 0 ? secs : 0.0;
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final rem = s - h * 3600 - m * 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${rem.toStringAsFixed(1).padLeft(4, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${rem.toStringAsFixed(1).padLeft(4, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final total = math.max(0.5, durationSecs);
    final double start = (trimStartSec ?? 0.0).clamp(0.0, total).toDouble();
    final double end =
        (trimEndSec ?? total).clamp(math.min(total, start + 0.2), total).toDouble();
    final isTrimmed = start > 0.05 || end < total - 0.05;
    final clipDur = math.max(0.1, end - start);

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
      decoration: BoxDecoration(
        color: isTrimmed
            ? LuminaColors.accentCyan.withValues(alpha: isDark ? 0.11 : 0.08)
            : (isDark
                ? Colors.white.withValues(alpha: 0.035)
                : Colors.black.withValues(alpha: 0.03)),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: isTrimmed
              ? LuminaColors.accentCyan.withValues(alpha: 0.42)
              : (isDark ? Colors.white10 : Colors.black12),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(
                Icons.content_cut_rounded,
                size: 13.5,
                color: LuminaColors.accentCyan,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  context.hud('视频片段裁切（In / Out）', 'Video Clip Trim (In / Out)'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (isTrimmed)
                InkWell(
                  onTap: onReset,
                  borderRadius: BorderRadius.circular(6),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    child: Text(
                      context.hud('重置全片', 'Full'),
                      style: const TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: LuminaColors.accentCyan,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 2),
          Row(
            children: [
              Flexible(
                child: Text(
                  '${_fmt(start)} — ${_fmt(end)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontFamily: 'Consolas',
                    fontWeight: FontWeight.w700,
                    color: LuminaColors.accentCyan,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  isTrimmed
                      ? context.hud(
                          '已选 ${_fmt(clipDur)} / 总 ${_fmt(total)}',
                          'Clip ${_fmt(clipDur)} / ${_fmt(total)}',
                        )
                      : context.hud(
                          '全片 ${_fmt(total)}',
                          'Full ${_fmt(total)}',
                        ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontFamily: 'Consolas',
                    color: isDark ? Colors.white54 : Colors.black54,
                  ),
                ),
              ),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 2.8,
              activeTrackColor: LuminaColors.accentCyan,
              inactiveTrackColor: isDark ? Colors.white12 : Colors.black12,
              thumbColor: LuminaColors.accentCyan,
              overlayColor: LuminaColors.accentCyan.withValues(alpha: 0.16),
              rangeThumbShape: const RoundRangeSliderThumbShape(
                enabledThumbRadius: 6,
              ),
            ),
            child: RangeSlider(
              values: RangeValues(start, end),
              min: 0.0,
              max: total,
              onChanged: (values) {
                final s = values.start.clamp(0.0, total);
                final e = values.end.clamp(0.0, total);
                if (e - s < math.min(0.25, total)) return;
                onChanged(s, e);
              },
            ),
          ),
        ],
      ),
    );
  }
}
