import '../../core/widgets/hud_language.dart';
import 'dart:io';
import 'package:material_ui/material_ui.dart';
import '../../core/models/media_models.dart';
import '../../core/services/window_bridge.dart';
import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/lumina_feedback.dart';

/// Displays complete probed metadata for the selected image or video:
/// file size, resolution & megapixel scale, bitrate, exact FPS/VFR, codec, bit depth, duration.
class MediaSpecCard extends StatelessWidget {
  const MediaSpecCard({
    super.key,
    required this.media,
    required this.estimate,
    required this.settings,
  });

  final MediaSpec media;
  final SingleEstimateView? estimate;
  final EnhancementSettings settings;

  @override
  Widget build(BuildContext context) {
    final isVideo = media.kind == MediaKind.video;
    final targetFps = estimate?.targetFps ??
        (media.fps == null ? null : settings.outputFps(media.fps!));
    final targetW = estimate?.targetWidth ?? media.width * settings.upscaleFactor.value;
    final targetH = estimate?.targetHeight ?? media.height * settings.upscaleFactor.value;
    final targetMp = estimate?.targetMegapixels ?? (targetW * targetH) / 1e6;

    return GlassPanel(
      padding: const EdgeInsets.all(14),
      borderRadius: 16,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isVideo ? Icons.videocam_rounded : Icons.image_rounded,
                size: 18,
                color: LuminaColors.accentCyan,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  media.fileName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13.5,
                  ),
                ),
              ),
              if (Platform.isWindows && media.path.isNotEmpty) ...[
                UiTooltip(
                  message: '在资源管理器中定位源文件\n${media.path}',
                  child: InkWell(
                    onTap: () async {
                      if (!await File(media.path).exists()) {
                        if (context.mounted) {
                          LuminaToast.show(
                            context,
                            '未找到源文件：${media.path}',
                            tone: LuminaToastTone.warning,
                          );
                        }
                        return;
                      }
                      await WindowsWindowBridge.revealInExplorer(media.path);
                    },
                    borderRadius: BorderRadius.circular(7),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: Theme.of(context).brightness == Brightness.dark
                            ? LuminaColors.darkElevated
                            : LuminaColors.lightElevated,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(
                          color: Theme.of(context).brightness == Brightness.dark
                              ? Colors.white.withValues(alpha: 0.10)
                              : Colors.black.withValues(alpha: 0.10),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.folder_outlined,
                            size: 12.5,
                            color: Theme.of(context).brightness ==
                                    Brightness.dark
                                ? Colors.white70
                                : Colors.black87,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            context.hud('定位源文件', 'Show source'),
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: Theme.of(context).brightness ==
                                      Brightness.dark
                                  ? Colors.white70
                                  : Colors.black87,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: LuminaColors.accentCyan.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: UiText(
                  media.containerFormat.toUpperCase(),
                  style: const TextStyle(
                    color: LuminaColors.accentCyan,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _SpecTile(
                label: context.hud('文件体积', 'File size'),
                value: formatBytes(media.fileSizeBytes),
                subValue: estimate != null
                    ? '预计 ${formatBytes(estimate!.estimatedOutputBytes)}'
                    : null,
              ),
              _SpecTile(
                label: context.hud('分辨率与规模', 'Resolution'),
                value: '${media.width}×${media.height} (${media.megapixels.toStringAsFixed(2)} MP)',
                subValue: '→ $targetW×$targetH (${targetMp.toStringAsFixed(2)} MP)',
              ),
              if (isVideo) ...[
                _SpecTile(
                  label: context.hud('码率 (总/视频)', 'Bitrate'),
                  value: formatBitrate(media.totalBitrateBps ?? media.videoBitrateBps),
                  subValue: estimate?.estimatedBitrateBps != null
                      ? '预计 ${formatBitrate(estimate!.estimatedBitrateBps)}'
                      : null,
                ),
                _SpecTile(
                  label: media.isVfr ? context.hud('帧率 (VFR 变帧)', 'FPS (VFR)') : context.hud('帧率 (CFR)', 'FPS (CFR)'),
                  value: media.fps != null
                      ? '${media.fps!.toStringAsFixed(2)} fps'
                      : '—',
                  subValue: targetFps != null
                      ? '→ ${targetFps.toStringAsFixed(2)} fps'
                      : null,
                ),
                _SpecTile(
                  label: context.hud('时长与帧数', 'Duration'),
                  value: formatDuration(media.durationSecs),
                  subValue: media.frameCount != null ? '${media.frameCount} 帧' : null,
                ),
                _SpecTile(
                  label: context.hud('音视频编码', 'Codecs'),
                  value: (media.videoCodec ?? 'unknown').toUpperCase(),
                  subValue: media.audioCodec != null
                      ? '+ ${media.audioCodec!.toUpperCase()} · ${media.bitDepth}-bit'
                      : '${media.bitDepth}-bit',
                ),
              ] else ...[
                _SpecTile(
                  label: context.hud('色深与通道', 'Color depth'),
                  value: '${media.bitDepth}-bit ${media.hasAlpha ? 'RGBA 透明' : 'RGB'}',
                  subValue: media.colorSpace ?? 'sRGB',
                ),
                _SpecTile(
                  label: context.hud('目标输出格式', 'Output format'),
                  value: settings.effectiveImageFormat.label,
                  subValue: settings.effectiveImageFormat.lossless
                      ? context.hud('无损压缩', 'Lossless')
                      : '画质 Q${settings.imageQuality}',
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _SpecTile extends StatelessWidget {
  const _SpecTile({
    required this.label,
    required this.value,
    this.subValue,
  });

  final String label;
  final String value;
  final String? subValue;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      constraints: const BoxConstraints(minWidth: 142),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: isDark
            ? Colors.white.withValues(alpha: 0.045)
            : Colors.black.withValues(alpha: 0.035),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: isDark ? Colors.white10 : Colors.black12,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          UiText(
            label,
            style: TextStyle(
              fontSize: 10.5,
              color: isDark ? Colors.white54 : Colors.black54,
            ),
          ),
          const SizedBox(height: 3),
          UiText(
            value,
            style: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (subValue != null) ...[
            const SizedBox(height: 2),
            UiText(
              subValue!,
              style: const TextStyle(
                fontSize: 11,
                color: LuminaColors.accentTeal,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
