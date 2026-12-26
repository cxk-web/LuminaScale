import 'package:material_ui/material_ui.dart';

import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/hud_language.dart';

/// Formats milliseconds as `MM:SS` or `H:MM:SS`.
String formatMediaClock(int ms) {
  final safeMs = ms < 0 ? 0 : ms;
  final d = Duration(milliseconds: safeMs);
  String two(int x) => x.toString().padLeft(2, '0');
  return '${d.inHours == 0 ? "" : "${d.inHours}:"}${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
}

/// Studio-grade video transport bar shared by the enlarged `VideoPreview` dialog,
/// the inline workbench `SplitCompareViewer`, and the fullscreen comparison stage.
class LuminaVideoControlBar extends StatelessWidget {
  const LuminaVideoControlBar({
    super.key,
    required this.positionMs,
    required this.durationMs,
    required this.playing,
    required this.volume,
    required this.fullscreen,
    required this.onTogglePlay,
    required this.onSeekChanged,
    required this.onSeekEnd,
    required this.onVolumeChanged,
    required this.onToggleMute,
    required this.onToggleFullscreen,
    this.enabled = true,
    this.isDualSynced = false,
    this.darkOverlay = false,
    this.compact = false,
    this.leadingExtras = const [],
    this.trailingExtras = const [],
  });

  final int positionMs;
  final int durationMs;
  final bool playing;
  final double volume;
  final bool fullscreen;
  final VoidCallback onTogglePlay;
  final ValueChanged<double> onSeekChanged;
  final ValueChanged<double> onSeekEnd;
  final ValueChanged<double> onVolumeChanged;
  final VoidCallback onToggleMute;
  final VoidCallback onToggleFullscreen;
  final bool enabled;
  final bool isDualSynced;
  final bool darkOverlay;
  final bool compact;
  final List<Widget> leadingExtras;
  final List<Widget> trailingExtras;

  IconData _volumeIcon(double v) {
    if (v <= 0.5) return Icons.volume_off_rounded;
    if (v < 50) return Icons.volume_down_rounded;
    return Icons.volume_up_rounded;
  }

  @override
  Widget build(BuildContext context) {
    final isDark = darkOverlay || Theme.of(context).brightness == Brightness.dark;
    final bgColor = darkOverlay
        ? const Color(0xE810131A)
        : (isDark ? const Color(0xFF14171F) : const Color(0xFFF6F7FA));
    final borderColor = isDark
        ? Colors.white.withValues(alpha: 0.10)
        : Colors.black.withValues(alpha: 0.08);
    final primaryFg = isDark ? const Color(0xFFF1F5F9) : const Color(0xFF0F172A);
    final mutedFg = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final trackInactive = isDark
        ? Colors.white.withValues(alpha: 0.16)
        : Colors.black.withValues(alpha: 0.14);

    final maxMs = durationMs > 0 ? durationMs.toDouble() : 1.0;
    final curMs = positionMs.toDouble().clamp(0.0, maxMs);
    final clampedVol = volume.clamp(0.0, 100.0);

    return Container(
      decoration: BoxDecoration(
        color: bgColor,
        border: Border(top: BorderSide(color: borderColor, width: 1)),
      ),
      padding: EdgeInsets.fromLTRB(
        compact ? 10 : 14,
        compact ? 6 : 8,
        compact ? 10 : 14,
        compact ? 7 : 9,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Row 1: Full-width precision seekbar aligned cleanly with controls below
          SizedBox(
            height: 20,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3.5,
                activeTrackColor: LuminaColors.accentCyan,
                inactiveTrackColor: trackInactive,
                thumbColor: isDark ? Colors.white : LuminaColors.accentCyan,
                overlayColor: LuminaColors.accentCyan.withValues(alpha: 0.18),
                thumbShape: const RoundSliderThumbShape(
                  enabledThumbRadius: 6,
                  pressedElevation: 3,
                ),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                padding: EdgeInsets.zero,
              ),
              child: Slider(
                value: curMs,
                max: maxMs,
                onChanged: enabled && durationMs > 0 ? onSeekChanged : null,
                onChangeEnd: enabled && durationMs > 0 ? onSeekEnd : null,
              ),
            ),
          ),
          const SizedBox(height: 4),
          // Row 2: Balanced Left (play + time + badge) / Spacer / Right (audio + fullscreen)
          LayoutBuilder(
            builder: (context, constraints) {
              final w = constraints.maxWidth;
              final hidePct = w < 380;
              final hideVolSlider = w < 300;
              final showSyncBadge = isDualSynced && w >= 520;
              final volSliderWidth = w < 440 ? 64.0 : 96.0;

              return Row(
                children: [
                  _StudioIconButton(
                    tooltip: playing
                        ? context.hud('暂停', 'Pause')
                        : context.hud('播放', 'Play'),
                    icon: playing
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                    onPressed: enabled ? onTogglePlay : null,
                    primary: true,
                    isDark: isDark,
                    size: compact ? 32 : 34,
                    iconSize: 20,
                  ),
                  const SizedBox(width: 10),
                  // Monospace tabular clock (never jitters, never steals Spacer width)
                  RichText(
                    maxLines: 1,
                    text: TextSpan(
                      style: const TextStyle(
                        fontFamily: 'Consolas',
                        fontSize: 12,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                      children: [
                        TextSpan(
                          text: formatMediaClock(curMs.round()),
                          style: TextStyle(
                            color: primaryFg,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        TextSpan(
                          text: ' / ${formatMediaClock(durationMs)}',
                          style: TextStyle(
                            color: mutedFg,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (showSyncBadge) ...[
                    const SizedBox(width: 10),
                    Tooltip(
                      message: context.hud(
                        '原片与成品双路同步播放 · 仅输出一路音频',
                        'Source & result synced playback · Single audio track',
                      ),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: LuminaColors.safeGreen.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(99),
                          border: Border.all(
                            color: LuminaColors.safeGreen.withValues(
                              alpha: 0.34,
                            ),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 6,
                              height: 6,
                              decoration: const BoxDecoration(
                                color: LuminaColors.safeGreen,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Text(
                              context.hud('双路同步', 'Synced'),
                              style: const TextStyle(
                                color: LuminaColors.safeGreen,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  ...leadingExtras,
                  const Spacer(),
                  // Right-aligned audio + fullscreen cluster (flush to right edge!)
                  _StudioIconButton(
                    tooltip: clampedVol <= 0.5
                        ? context.hud('取消静音', 'Unmute')
                        : context.hud('静音', 'Mute'),
                    icon: _volumeIcon(clampedVol),
                    onPressed: enabled ? onToggleMute : null,
                    isDark: isDark,
                    size: 32,
                    iconSize: 18,
                  ),
                  if (!hideVolSlider) ...[
                    const SizedBox(width: 4),
                    SizedBox(
                      width: volSliderWidth,
                      height: 24,
                      child: Tooltip(
                        message: isDualSynced
                            ? context.hud('音量（单路音频）', 'Volume (single audio track)')
                            : context.hud('音量', 'Volume'),
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            trackHeight: 3,
                            activeTrackColor: LuminaColors.accentCyan,
                            inactiveTrackColor: trackInactive,
                            thumbColor: isDark
                                ? Colors.white
                                : LuminaColors.accentCyan,
                            overlayColor: LuminaColors.accentCyan.withValues(
                              alpha: 0.16,
                            ),
                            thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 5,
                            ),
                            overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 10,
                            ),
                            padding: EdgeInsets.zero,
                          ),
                          child: Slider(
                            value: clampedVol,
                            max: 100,
                            onChanged: enabled ? onVolumeChanged : null,
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (!hidePct) ...[
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 34,
                      child: Text(
                        '${clampedVol.round()}%',
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontFamily: 'Consolas',
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: mutedFg,
                        ),
                      ),
                    ),
                  ],
                  ...trailingExtras,
                  Container(
                    width: 1,
                    height: 16,
                    margin: const EdgeInsets.symmetric(horizontal: 6),
                    color: borderColor,
                  ),
                  _StudioIconButton(
                    tooltip: fullscreen
                        ? context.hud('退出全屏', 'Exit fullscreen')
                        : context.hud('全屏', 'Fullscreen'),
                    icon: fullscreen
                        ? Icons.fullscreen_exit_rounded
                        : Icons.fullscreen_rounded,
                    onPressed: onToggleFullscreen,
                    isDark: isDark,
                    size: 32,
                    iconSize: 19,
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _StudioIconButton extends StatelessWidget {
  const _StudioIconButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    required this.isDark,
    this.primary = false,
    this.size = 32,
    this.iconSize = 18,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;
  final bool isDark;
  final bool primary;
  final double size;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final fg = primary
        ? Colors.white
        : (isDark ? const Color(0xFFE2E8F0) : const Color(0xFF1E293B));
    final bg = primary
        ? LuminaColors.accentCyan
        : (isDark
            ? Colors.white.withValues(alpha: 0.06)
            : Colors.black.withValues(alpha: 0.05));

    return Tooltip(
      message: tooltip,
      child: Material(
        color: onPressed == null ? bg.withValues(alpha: 0.35) : bg,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: SizedBox(
            width: size,
            height: size,
            child: Icon(
              icon,
              size: iconSize,
              color: onPressed == null ? fg.withValues(alpha: 0.45) : fg,
            ),
          ),
        ),
      ),
    );
  }
}
