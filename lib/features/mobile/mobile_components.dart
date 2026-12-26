import 'dart:io';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/media_models.dart';
import '../../core/services/android_media_bridge.dart';
import '../../core/theme/lumina_theme.dart';
import 'mobile_forecast.dart';
import 'mobile_log_store.dart';
import 'mobile_palette.dart';

/// Custom-drawn LuminaScale Optical Prism Aperture emblem (original brand identity).
class LuminaOpticalMark extends StatelessWidget {
  const LuminaOpticalMark({super.key, this.size = 36});
  final double size;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: p.prismGradient,
        borderRadius: BorderRadius.circular(size * 0.30),
        boxShadow: [
          BoxShadow(
            color: p.accent.withValues(alpha: 0.28),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: CustomPaint(
        painter: _OpticalIrisPainter(),
      ),
    );
  }
}

class _OpticalIrisPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.width * 0.30;
    final ringPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.92)
      ..style = PaintingStyle.stroke
      ..strokeWidth = size.width * 0.065;
    canvas.drawCircle(c, r, ringPaint);

    // Inner prism diamond glint
    final d = size.width * 0.14;
    final path = Path()
      ..moveTo(c.dx, c.dy - d)
      ..lineTo(c.dx + d, c.dy)
      ..lineTo(c.dx, c.dy + d)
      ..lineTo(c.dx - d, c.dy)
      ..close();
    canvas.drawPath(
      path,
      Paint()
        ..color = const Color(0xFF7DD3FC)
        ..style = PaintingStyle.fill,
    );

    // Subtle viewfinder tick at top-right
    final tickPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.72)
      ..strokeWidth = size.width * 0.055
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      Offset(size.width * 0.72, size.height * 0.22),
      Offset(size.width * 0.78, size.height * 0.28),
      tickPaint,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Top Optical Studio header with custom emblem, `OPTICAL LAB` micro-tag, and
/// a tappable live engine/model status pill on the right.
class MobileBrandHeader extends StatelessWidget {
  const MobileBrandHeader({
    super.key,
    required this.vulkanReady,
    required this.installedModelCount,
    required this.onOpenModels,
  });

  final bool vulkanReady;
  final int installedModelCount;
  final VoidCallback onOpenModels;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Row(
        children: [
          const LuminaOpticalMark(size: 36),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'LuminaScale',
                  style: TextStyle(
                    fontSize: 19,
                    fontWeight: FontWeight.w800,
                    color: p.textPrimary,
                    letterSpacing: -0.4,
                    height: 1.05,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'OPTICAL AI LAB',
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.4,
                    color: p.accent,
                  ),
                ),
              ],
            ),
          ),
          InkWell(
            onTap: onOpenModels,
            borderRadius: BorderRadius.circular(99),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6.5),
              decoration: BoxDecoration(
                color: p.card,
                borderRadius: BorderRadius.circular(99),
                border: Border.all(color: p.cardBorder, width: 1),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: vulkanReady ? p.success : p.warning,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    vulkanReady
                        ? 'Vulkan · $installedModelCount 模型'
                        : '$installedModelCount 离线模型',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: p.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 15,
                    color: p.textSecondary,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Precision Camera-Viewfinder Hero Stage with corner L-reticles (`┌ ┐ └ ┘`),
/// soft optical glow, and live target output preview when media is selected.
class MobileHeroMediaCard extends StatelessWidget {
  const MobileHeroMediaCard({
    super.key,
    required this.isVideo,
    required this.tasks,
    required this.busy,
    required this.onPick,
    required this.onRemove,
    required this.onClear,
    this.onPickAnyFile,
    this.targetScaleFactor = 1,
    this.targetInterpFactor = 1,
    this.onCompareImage,
    this.forecast,
    this.activeTaskElapsedSecs = 0.0,
  });

  final bool isVideo;
  final List<QueueTaskItem> tasks;
  final bool busy;
  final VoidCallback onPick;
  final VoidCallback? onPickAnyFile;
  final ValueChanged<String> onRemove;
  final VoidCallback onClear;
  final int targetScaleFactor;
  final int targetInterpFactor;
  final ValueChanged<QueueTaskItem>? onCompareImage;
  final MobileBatchForecast? forecast;
  final double activeTaskElapsedSecs;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    if (tasks.isEmpty) {
      return RepaintBoundary(
        child: MobileCard(
          onTap: busy ? null : onPick,
          padding: EdgeInsets.zero,
          child: CustomPaint(
            painter: _ViewfinderReticlePainter(
              color: p.accent.withValues(alpha: p.isDark ? 0.42 : 0.28),
            ),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 22),
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: const Alignment(0, -0.3),
                  radius: 1.15,
                  colors: [
                    p.accentSoft.withValues(alpha: p.isDark ? 0.55 : 0.72),
                    p.card,
                  ],
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 54,
                    height: 54,
                    decoration: BoxDecoration(
                      gradient: p.prismGradient,
                      borderRadius: BorderRadius.circular(18),
                      boxShadow: [
                        BoxShadow(
                          color: p.accent.withValues(alpha: 0.24),
                          blurRadius: 14,
                          offset: const Offset(0, 5),
                        ),
                      ],
                    ),
                    child: Icon(
                      isVideo
                          ? Icons.video_call_rounded
                          : Icons.add_photo_alternate_rounded,
                      size: 26,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    isVideo ? '载入视频素材' : '载入图像素材',
                    style: TextStyle(
                      fontSize: 16.5,
                      fontWeight: FontWeight.w800,
                      color: p.textPrimary,
                      letterSpacing: -0.2,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    isVideo
                        ? '支持批量导入 · 硬件极速解码 + Vulkan AI 加速'
                        : '支持批量导入 · 本地离线超分，不上传云端',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12.5, color: p.textSecondary),
                  ),
                  const SizedBox(height: 11),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 5,
                    runSpacing: 5,
                    children: [
                      for (final tag in isVideo
                          ? const ['MP4', 'MOV', 'MKV', 'WebM', 'AVI', 'TS', 'FLV', '3GP']
                          : const ['PNG', 'JPG', 'WebP', 'HEIC', 'AVIF', 'BMP', 'GIF'])
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7.5,
                            vertical: 2.5,
                          ),
                          decoration: BoxDecoration(
                            color: p.track,
                            borderRadius: BorderRadius.circular(7),
                          ),
                          child: Text(
                            tag,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: p.textSecondary,
                            ),
                          ),
                        ),
                    ],
                  ),
                  if (onPickAnyFile != null) ...[
                    const SizedBox(height: 10),
                    InkWell(
                      onTap: busy ? null : onPickAnyFile,
                      borderRadius: BorderRadius.circular(99),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: p.card.withValues(alpha: 0.9),
                          borderRadius: BorderRadius.circular(99),
                          border: Border.all(color: p.outline, width: 1),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.folder_open_rounded,
                              size: 14,
                              color: p.accent,
                            ),
                            const SizedBox(width: 5),
                            Text(
                              '从文件管理器选任意格式',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: p.accent,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    }

    return MobileCard(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
                decoration: BoxDecoration(
                  color: p.accentSoft,
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(
                  isVideo ? '队列 · ${tasks.length} 个视频' : '队列 · ${tasks.length} 张图片',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: p.accent,
                  ),
                ),
              ),
              const Spacer(),
              if (!busy) ...[
                TextButton.icon(
                  onPressed: onPick,
                  icon: const Icon(Icons.add_rounded, size: 17),
                  label: const Text('继续添加'),
                  style: TextButton.styleFrom(
                    foregroundColor: p.accent,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 34),
                    textStyle: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: onClear,
                  style: TextButton.styleFrom(
                    foregroundColor: p.textSecondary,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 34),
                  ),
                  child: const Text(
                    '清空',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          if (forecast != null && forecast!.activeItemCount > 0) ...[
            MobileForecastStrip(forecast: forecast!),
            const SizedBox(height: 10),
          ],
          for (int i = 0; i < tasks.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            _MobileTaskRow(
              task: tasks[i],
              isVideo: isVideo,
              busy: busy,
              targetScaleFactor: targetScaleFactor,
              targetInterpFactor: targetInterpFactor,
              itemForecast: forecast?.items[tasks[i].id],
              availableDiskBytes: forecast?.availableDiskBytes ?? -1,
              activeElapsedSecs: tasks[i].status == JobStatus.running
                  ? activeTaskElapsedSecs
                  : 0.0,
              onRemove: () => onRemove(tasks[i].id),
              onCompare: (!isVideo &&
                      tasks[i].status == JobStatus.completed &&
                      tasks[i].outputPath != null &&
                      onCompareImage != null)
                  ? () => onCompareImage!(tasks[i])
                  : null,
            ),
          ],
        ],
      ),
    );
  }
}

class _ViewfinderReticlePainter extends CustomPainter {
  const _ViewfinderReticlePainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.8
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    const m = 14.0;
    const l = 14.0;
    // Top-left
    canvas.drawPath(
      Path()
        ..moveTo(m, m + l)
        ..lineTo(m, m)
        ..lineTo(m + l, m),
      paint,
    );
    // Top-right
    canvas.drawPath(
      Path()
        ..moveTo(size.width - m - l, m)
        ..lineTo(size.width - m, m)
        ..lineTo(size.width - m, m + l),
      paint,
    );
    // Bottom-left
    canvas.drawPath(
      Path()
        ..moveTo(m, size.height - m - l)
        ..lineTo(m, size.height - m)
        ..lineTo(m + l, size.height - m),
      paint,
    );
    // Bottom-right
    canvas.drawPath(
      Path()
        ..moveTo(size.width - m - l, size.height - m)
        ..lineTo(size.width - m, size.height - m)
        ..lineTo(size.width - m, size.height - m - l),
      paint,
    );
  }

  @override
  bool shouldRepaint(_ViewfinderReticlePainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Compact Optical Prism storage-awareness + pre-run ETA telemetry strip.
class MobileForecastStrip extends StatelessWidget {
  const MobileForecastStrip({super.key, required this.forecast});

  final MobileBatchForecast forecast;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    final bool hardBlocked = forecast.risk == MobileStorageRisk.insufficient;
    final Color statusColor = switch (forecast.risk) {
      MobileStorageRisk.safe => p.success,
      MobileStorageRisk.largeFile ||
      MobileStorageRisk.lowSpace ||
      MobileStorageRisk.memoryWarning =>
        p.warning,
      MobileStorageRisk.insufficient => p.danger,
    };
    final bool hasDisk = forecast.availableDiskBytes >= 0;
    final double barValue = hasDisk ? forecast.diskUsageRatio.clamp(0.03, 1.0) : 0.0;

    return Container(
      padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
      decoration: BoxDecoration(
        color: forecast.risk == MobileStorageRisk.safe
            ? p.track.withValues(alpha: 0.72)
            : statusColor.withValues(
                alpha: hardBlocked
                    ? (p.isDark ? 0.22 : 0.13)
                    : (p.isDark ? 0.14 : 0.09),
              ),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(
          color: forecast.risk == MobileStorageRisk.safe
              ? p.outline.withValues(alpha: 0.55)
              : statusColor.withValues(alpha: hardBlocked ? 0.85 : 0.45),
          width: hardBlocked ? 1.5 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (hardBlocked) ...[
            Row(
              children: [
                Icon(Icons.block_rounded, size: 15, color: p.danger),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    '超出设备可用存储上限 · 已禁止生成',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: p.danger,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
          ],
          Wrap(
            spacing: 10,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _metricChip(
                icon: Icons.data_usage_rounded,
                color: hardBlocked
                    ? p.danger
                    : (forecast.isOverOneGigabyte || forecast.hasLargeSingleImage
                        ? p.warning
                        : p.accent),
                label: '预估 ${formatBytes(forecast.totalOutputBytes)}',
                textColor: hardBlocked ? p.danger : p.textPrimary,
              ),
              _metricChip(
                icon: Icons.schedule_rounded,
                color: p.accent,
                label: '预计 ${MobileForecastEngine.formatDuration(forecast.totalEstimatedSeconds, prefixApprox: false)}',
                textColor: p.textPrimary,
              ),
              if (hasDisk)
                _metricChip(
                  icon: Icons.sd_storage_outlined,
                  color: statusColor,
                  label: '剩余 ${formatBytes(forecast.availableDiskBytes)}',
                  textColor: hardBlocked ? p.danger : p.textSecondary,
                ),
            ],
          ),
          if (hasDisk) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(99),
              child: LinearProgressIndicator(
                value: barValue,
                minHeight: 3.5,
                backgroundColor: p.card.withValues(alpha: 0.8),
                valueColor: AlwaysStoppedAnimation<Color>(statusColor),
              ),
            ),
          ],
          if (forecast.advisory.isNotEmpty) ...[
            const SizedBox(height: 6),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  forecast.blocksRun
                      ? Icons.error_outline_rounded
                      : Icons.warning_amber_rounded,
                  size: 14,
                  color: statusColor,
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    forecast.advisory,
                    style: TextStyle(
                      fontSize: 11.2,
                      height: 1.38,
                      fontWeight: FontWeight.w600,
                      color: statusColor,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _metricChip({
    required IconData icon,
    required Color color,
    required String label,
    required Color textColor,
  }) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 13.5, color: color),
        const SizedBox(width: 4),
        Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w700,
            color: textColor,
          ),
        ),
      ],
    );
  }
}

class _MobileTaskRow extends StatelessWidget {
  const _MobileTaskRow({
    required this.task,
    required this.isVideo,
    required this.busy,
    required this.targetScaleFactor,
    required this.targetInterpFactor,
    required this.onRemove,
    this.itemForecast,
    this.availableDiskBytes = -1,
    this.activeElapsedSecs = 0.0,
    this.onCompare,
  });

  final QueueTaskItem task;
  final bool isVideo;
  final bool busy;
  final int targetScaleFactor;
  final int targetInterpFactor;
  final VoidCallback onRemove;
  final MobileItemForecast? itemForecast;
  final int availableDiskBytes;
  final double activeElapsedSecs;
  final VoidCallback? onCompare;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    final m = task.media;
    String projection = '';
    if (targetScaleFactor > 1 && m.width > 0 && m.height > 0) {
      projection =
          '${m.width}×${m.height} → ${m.width * targetScaleFactor}×${m.height * targetScaleFactor}';
    } else if (targetInterpFactor > 1 && m.fps != null && m.fps! > 0) {
      final srcF = m.fps!.round();
      projection = '${srcF}fps → ${srcF * targetInterpFactor}fps';
    } else if (m.width > 0 && m.height > 0) {
      projection = '${m.width}×${m.height}';
    }

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: p.track,
        borderRadius: BorderRadius.circular(15),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(11),
                child: Container(
                  width: 48,
                  height: 48,
                  color: p.card,
                  child: !isVideo && File(m.path).existsSync()
                      ? Image.file(
                          File(m.path),
                          fit: BoxFit.cover,
                          cacheWidth: 140,
                          errorBuilder: (_, _, _) => Icon(
                            Icons.image_outlined,
                            color: p.textSecondary,
                          ),
                        )
                      : Icon(
                          isVideo
                              ? Icons.movie_creation_outlined
                              : Icons.image_outlined,
                          color: p.accent,
                          size: 22,
                        ),
                ),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      m.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: p.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        if (projection.isNotEmpty)
                          Flexible(
                            child: Text(
                              projection,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: p.accent,
                              ),
                            ),
                          ),
                        if (m.fileSizeBytes > 0)
                          Text(
                            ' · ${formatBytes(m.fileSizeBytes)}',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: p.textSecondary,
                            ),
                          ),
                      ],
                    ),
                    if (itemForecast != null &&
                        task.status != JobStatus.completed) ...[
                      const SizedBox(height: 2),
                      Builder(
                        builder: (_) {
                          final overDisk = availableDiskBytes >= 0 &&
                              itemForecast!.estimatedOutputBytes > availableDiskBytes;
                          final badge = overDisk
                              ? ' · 超存储上限（禁止）'
                              : itemForecast!.isOverOneGigabyte
                                  ? ' · 超 1 GB'
                                  : itemForecast!.exceedsMemoryLimit
                                      ? ' · 高内存风险'
                                      : '';
                          final isWarn = overDisk ||
                              itemForecast!.exceedsMemoryLimit ||
                              itemForecast!.isOverOneGigabyte ||
                              itemForecast!.isLargeSingleImage;
                          return Text(
                            '预估 ${formatBytes(itemForecast!.estimatedOutputBytes)}'
                            ' · ${MobileForecastEngine.formatDuration(itemForecast!.estimatedSeconds)}'
                            '$badge',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: isWarn ? FontWeight.w700 : FontWeight.w500,
                              color: overDisk
                                  ? p.danger
                                  : isWarn
                                      ? p.warning
                                      : p.textSecondary,
                            ),
                          );
                        },
                      ),
                    ],
                  ],
                ),
              ),
              if (task.status == JobStatus.completed) ...[
                if (onCompare != null)
                  IconButton(
                    tooltip: '前后对比',
                    visualDensity: VisualDensity.compact,
                    onPressed: onCompare,
                    icon: Icon(Icons.compare_rounded, size: 20, color: p.accent),
                  ),
                if (task.outputPath != null)
                  IconButton(
                    tooltip: '分享成品',
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        AndroidMediaBridge.openOrShareFile(task.outputPath!),
                    icon: Icon(Icons.ios_share_rounded, size: 19, color: p.textPrimary),
                  ),
              ] else if (!busy)
                IconButton(
                  tooltip: '移除',
                  visualDensity: VisualDensity.compact,
                  onPressed: onRemove,
                  icon: Icon(Icons.close_rounded, size: 18, color: p.textSecondary),
                ),
            ],
          ),
          if (task.status == JobStatus.running) ...[
            const SizedBox(height: 9),
            ClipRRect(
              borderRadius: BorderRadius.circular(99),
              child: LinearProgressIndicator(
                value: task.progress > 0.01 ? task.progress.clamp(0.0, 1.0) : null,
                minHeight: 5.5,
                backgroundColor: p.card,
                valueColor: AlwaysStoppedAnimation<Color>(p.accent),
              ),
            ),
            const SizedBox(height: 5),
            Row(
              children: [
                Expanded(
                  child: Text(
                    task.activeStage.isNotEmpty ? task.activeStage : '推理处理中…',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: p.textSecondary),
                  ),
                ),
                Text(
                  () {
                    final pct = '${(task.progress * 100).round()}%';
                    final fpsStr = task.currentFps > 0.05
                        ? ' · ${task.currentFps.toStringAsFixed(1)} fps'
                        : '';
                    final preEst = itemForecast?.estimatedSeconds ?? 0.0;
                    final remSecs = preEst > 0 || task.currentFps > 0.1
                        ? MobileForecastEngine.computeLiveRemainingSeconds(
                            task: task,
                            preRunEstimatedSeconds: preEst > 0 ? preEst : 4.0,
                            elapsedSeconds: activeElapsedSecs,
                          )
                        : 0.0;
                    final etaStr = remSecs > 0
                        ? ' · 剩${MobileForecastEngine.formatDuration(remSecs)}'
                        : '';
                    return '$pct$fpsStr$etaStr';
                  }(),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: p.accent,
                  ),
                ),
              ],
            ),
          ] else if (task.status == JobStatus.completed) ...[
            const SizedBox(height: 5),
            Row(
              children: [
                Icon(Icons.check_circle_rounded, size: 14, color: p.success),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    '已完成 · 点击右侧可对比或分享',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: p.success,
                    ),
                  ),
                ),
              ],
            ),
          ] else if (task.status == JobStatus.failed) ...[
            const SizedBox(height: 5),
            Text(
              task.errorMessage ?? '处理失败',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: p.danger),
            ),
          ],
        ],
      ),
    );
  }
}

/// Compact inline telemetry / run log card.
class MobileRunLogCard extends StatelessWidget {
  const MobileRunLogCard({
    super.key,
    required this.tag,
    required this.onViewAll,
  });

  final String tag;
  final VoidCallback onViewAll;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return ListenableBuilder(
      listenable: MobileLogStore.instance,
      builder: (context, _) {
        final recent = MobileLogStore.instance.recentFor(tag, maxCount: 3);
        return MobileCard(
          padding: const EdgeInsets.fromLTRB(18, 14, 14, 15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              MobileCardTitle(
                '处理记录',
                trailing: TextButton(
                  onPressed: onViewAll,
                  style: TextButton.styleFrom(
                    foregroundColor: p.accent,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 32),
                  ),
                  child: const Text(
                    '全部日志',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              if (recent.isEmpty)
                Text(
                  '暂无运行记录，载入素材后即可离线处理',
                  style: TextStyle(fontSize: 13, color: p.textSecondary),
                )
              else
                for (final e in recent)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '${e.timeLabel}  ${e.message}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.45,
                        color: e.isError ? p.danger : p.textSecondary,
                      ),
                    ),
                  ),
            ],
          ),
        );
      },
    );
  }
}

Future<void> showMobileLogViewerSheet(BuildContext context) {
  final p = MobilePalette.of(context);
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: p.canvas,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) {
      return SafeArea(
        top: false,
        child: SizedBox(
          height: MediaQuery.sizeOf(ctx).height * 0.76,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 16),
            child: ListenableBuilder(
              listenable: MobileLogStore.instance,
              builder: (_, _) {
                final items = MobileLogStore.instance.entries.reversed.toList();
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: Container(
                        width: 38,
                        height: 4,
                        decoration: BoxDecoration(
                          color: p.outline,
                          borderRadius: BorderRadius.circular(99),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    MobileCardTitle(
                      '运行日志',
                      trailing: items.isNotEmpty
                          ? TextButton(
                              onPressed: MobileLogStore.instance.clear,
                              style: TextButton.styleFrom(
                                foregroundColor: p.textSecondary,
                              ),
                              child: const Text('清空'),
                            )
                          : null,
                    ),
                    const SizedBox(height: 10),
                    Expanded(
                      child: items.isEmpty
                          ? Center(
                              child: Text(
                                '暂无运行记录',
                                style: TextStyle(
                                  fontSize: 14,
                                  color: p.textSecondary,
                                ),
                              ),
                            )
                          : ListView.separated(
                              itemCount: items.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(height: 8),
                              itemBuilder: (_, idx) {
                                final e = items[idx];
                                return MobileCard(
                                  radius: 14,
                                  padding: const EdgeInsets.all(12),
                                  child: Text(
                                    e.toLine(),
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      height: 1.45,
                                      color: e.isError
                                          ? p.danger
                                          : p.textPrimary,
                                    ),
                                  ),
                                );
                              },
                            ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: MobileSecondaryButton(
                            label: '复制',
                            icon: Icons.copy_rounded,
                            onPressed: () async {
                              await Clipboard.setData(
                                ClipboardData(
                                  text: MobileLogStore.instance.exportPlainText(),
                                ),
                              );
                              if (ctx.mounted) {
                                ScaffoldMessenger.of(ctx).showSnackBar(
                                  const SnackBar(content: Text('已复制运行日志')),
                                );
                              }
                            },
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: MobileSecondaryButton(
                            label: '分享日志',
                            icon: Icons.ios_share_rounded,
                            onPressed: () => AndroidMediaBridge.shareText(
                              MobileLogStore.instance.exportPlainText(),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
    },
  );
}

Future<void> showMobileImageCompareSheet(
  BuildContext context, {
  required String originalPath,
  required String enhancedPath,
  required String fileName,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF0B0D14),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
    ),
    builder: (ctx) => _MobileCompareSheetBody(
      originalPath: originalPath,
      enhancedPath: enhancedPath,
      fileName: fileName,
    ),
  );
}

class _MobileCompareSheetBody extends StatefulWidget {
  const _MobileCompareSheetBody({
    required this.originalPath,
    required this.enhancedPath,
    required this.fileName,
  });

  final String originalPath;
  final String enhancedPath;
  final String fileName;

  @override
  State<_MobileCompareSheetBody> createState() => _MobileCompareSheetBodyState();
}

class _MobileCompareSheetBodyState extends State<_MobileCompareSheetBody> {
  final TransformationController _txCtrl = TransformationController();
  double _split = 0.5;
  double _zoom = 1.0;

  @override
  void dispose() {
    _txCtrl.dispose();
    super.dispose();
  }

  void _setZoom(double scale, Size viewport) {
    final s = scale.clamp(1.0, 4.0);
    if (s <= 1.01) {
      _txCtrl.value = Matrix4.identity();
      setState(() => _zoom = 1.0);
      return;
    }
    final cx = viewport.width / 2;
    final cy = viewport.height / 2;
    final m = Matrix4.identity()
      ..setEntry(0, 3, cx - cx * s)
      ..setEntry(1, 3, cy - cy * s)
      ..setEntry(0, 0, s)
      ..setEntry(1, 1, s);
    _txCtrl.value = m;
    setState(() => _zoom = s);
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.88,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 8, 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF4F46E5).withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(99),
                    ),
                    child: Text(
                      '${_zoom.toStringAsFixed(1)}×',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () =>
                        AndroidMediaBridge.openOrShareFile(widget.enhancedPath),
                    icon: const Icon(Icons.ios_share_rounded, color: Colors.white),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, color: Colors.white),
                  ),
                ],
              ),
            ),
            Expanded(
              child: LayoutBuilder(
                builder: (context, box) {
                  final viewport = Size(box.maxWidth, box.maxHeight);
                  final dpr = MediaQuery.devicePixelRatioOf(context);
                  // Higher decode budget up to 2560px so 4x pinch zoom stays razor sharp
                  final maxDecodeW =
                      (box.maxWidth * dpr * 1.5).round().clamp(1080, 2560);
                  final dividerX = box.maxWidth * _split;

                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      // Bottom layer: InteractiveViewer drives synchronized zoom/pan up to 400%
                      GestureDetector(
                        onDoubleTap: () =>
                            _setZoom(_zoom < 1.8 ? 2.5 : 1.0, viewport),
                        child: InteractiveViewer(
                          transformationController: _txCtrl,
                          minScale: 1.0,
                          maxScale: 4.0,
                          boundaryMargin: const EdgeInsets.all(80),
                          onInteractionUpdate: (_) {
                            final s = _txCtrl.value.getMaxScaleOnAxis();
                            if ((s - _zoom).abs() > 0.03) {
                              setState(() => _zoom = s.clamp(1.0, 4.0));
                            }
                          },
                          child: SizedBox(
                            width: box.maxWidth,
                            height: box.maxHeight,
                            child: Image.file(
                              File(widget.enhancedPath),
                              fit: BoxFit.contain,
                              cacheWidth: maxDecodeW,
                              errorBuilder: (_, _, _) => const Center(
                                child: Text(
                                  '无法预览成品图片',
                                  style: TextStyle(color: Colors.white70),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      // Top layer: ClipRect in VIEWPORT space so split curtain aligns pixel-perfectly at any zoom/pan!
                      IgnorePointer(
                        child: ClipRect(
                          clipper: _LeftSplitClipper(_split),
                          child: ValueListenableBuilder<Matrix4>(
                            valueListenable: _txCtrl,
                            builder: (_, matrix, child) => Transform(
                              transform: matrix,
                              child: child,
                            ),
                            child: SizedBox(
                              width: box.maxWidth,
                              height: box.maxHeight,
                              child: Image.file(
                                File(widget.originalPath),
                                fit: BoxFit.contain,
                                cacheWidth: maxDecodeW,
                                errorBuilder: (_, _, _) => const Center(
                                  child: Text(
                                    '无法预览原图',
                                    style: TextStyle(color: Colors.white70),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      // Full-height interactive curtain handle (always smoothly draggable at any zoom)
                      Positioned(
                        left: (dividerX - 24).clamp(0.0, box.maxWidth - 48),
                        top: 0,
                        bottom: 0,
                        width: 48,
                        child: GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onHorizontalDragUpdate: (d) {
                            setState(() {
                              _split = ((_split * box.maxWidth + d.delta.dx) /
                                      box.maxWidth)
                                  .clamp(0.04, 0.96);
                            });
                          },
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              Container(
                                width: 2.2,
                                color: const Color(0xFF818CF8),
                              ),
                              Container(
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(
                                  gradient: const LinearGradient(
                                    colors: [Color(0xFF4F46E5), Color(0xFF0EA5E9)],
                                  ),
                                  shape: BoxShape.circle,
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.black.withValues(alpha: 0.45),
                                      blurRadius: 10,
                                    ),
                                  ],
                                ),
                                child: const Icon(
                                  Icons.compare_arrows_rounded,
                                  size: 20,
                                  color: Colors.white,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      Positioned(
                        left: 14,
                        top: 12,
                        child: _compareTag('原图', false),
                      ),
                      Positioned(
                        right: 14,
                        top: 12,
                        child: _compareTag('Lumina AI', true),
                      ),
                      // Quick zoom level bar at bottom
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 12,
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.all(4),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.68),
                              borderRadius: BorderRadius.circular(99),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.16),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                for (final z in const [1.0, 2.0, 4.0])
                                  GestureDetector(
                                    onTap: () {
                                      HapticFeedback.selectionClick();
                                      _setZoom(z, viewport);
                                    },
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 13,
                                        vertical: 5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: (_zoom - z).abs() < 0.3
                                            ? const Color(0xFF4F46E5)
                                            : Colors.transparent,
                                        borderRadius: BorderRadius.circular(99),
                                      ),
                                      child: Text(
                                        '${z.toInt()}×',
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 12,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 10),
              child: Text(
                '双指捏合/双击最高放大 400% · 左右拖动中线对比细节',
                style: TextStyle(color: Colors.white70, fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _compareTag(String text, bool highlight) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
      decoration: BoxDecoration(
        color: highlight
            ? const Color(0xFF4F46E5).withValues(alpha: 0.9)
            : Colors.black.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(99),
      ),
      child: Text(
        text,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 12,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _LeftSplitClipper extends CustomClipper<Rect> {
  const _LeftSplitClipper(this.fraction);
  final double fraction;

  @override
  Rect getClip(Size size) =>
      Rect.fromLTWH(0, 0, size.width * fraction, size.height);

  @override
  bool shouldReclip(_LeftSplitClipper oldClipper) =>
      oldClipper.fraction != fraction;
}

/// First-launch & Settings disclaimer in exact Optical Prism surface layer.
class MobileDisclaimerScreen extends StatelessWidget {
  const MobileDisclaimerScreen({
    super.key,
    this.onAccept,
    this.readOnly = false,
  });

  final VoidCallback? onAccept;
  final bool readOnly;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return Scaffold(
      backgroundColor: p.canvas,
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(18, 16, 18, 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const LuminaOpticalMark(size: 38),
                        const SizedBox(width: 12),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'LuminaScale',
                              style: TextStyle(
                                fontSize: 20,
                                fontWeight: FontWeight.w800,
                                color: p.textPrimary,
                              ),
                            ),
                            Text(
                              'OPTICAL AI LAB · 本地离线引擎',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 1.1,
                                color: p.accent,
                              ),
                            ),
                          ],
                        ),
                        const Spacer(),
                        if (readOnly)
                          IconButton(
                            onPressed: () => Navigator.of(context).pop(),
                            icon: Icon(Icons.close_rounded, color: p.textPrimary),
                          ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    MobileCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const MobileCardTitle('使用须知与免责声明'),
                          const SizedBox(height: 14),
                          Container(
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: p.accentSoft,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Text(
                              '本地离线承诺：全部 AI 超分与光流补帧均在您的设备本地离线运行，内置 5 套开箱即用模型，除主动下载扩展模型或打开外部链接外，绝不采集或上传任何个人图片、视频与隐私数据。处理重要原件前请先自行备份。',
                              style: TextStyle(
                                fontSize: 13.5,
                                height: 1.6,
                                fontWeight: FontWeight.w500,
                                color: p.textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(height: 16),
                          _item(
                            p,
                            '1. MIT 开源协议与按现状提供（AS IS）',
                            'LuminaScale 本体源码按 MIT License 开源免费提供，不附带任何明示或默示担保。开发者不对因使用、中断、系统兼容、硬件异常或操作不当造成的数据丢失、设备损耗或间接损害承担赔偿责任。',
                          ),
                          const SizedBox(height: 12),
                          _item(
                            p,
                            '2. 第三方引擎与 AI 模型许可',
                            '内置及「模型工坊」可下载的 ncnn、Real-ESRGAN、Real-CUGAN、Waifu2x、RIFE 等第三方引擎与模型权重版权归原作者所有，遵循各自原开源许可协议；如用于商业用途请自行核验上游协议合规性。',
                          ),
                          const SizedBox(height: 12),
                          _item(
                            p,
                            '3. AI 重建边界与合法素材',
                            'AI 超分与光流补帧属于算法概率重建，不保证与原始物理画面完全一致，请勿用于司法取证、医疗诊断等严肃场景；请仅处理您拥有合法著作权与肖像权授权的素材，严禁用于侵权或违法用途。',
                          ),
                          const SizedBox(height: 12),
                          _item(
                            p,
                            '4. 性能、温控与后台保活',
                            'GPU/Vulkan 持续推理会增加耗电与发热，「全速」模式将关闭应用温控退避，如机身明显发烫请及时暂停；长视频建议先试「前 5 秒试跑」，并在「工坊设置」中放宽电池优化与开启通知权限。',
                          ),
                          const SizedBox(height: 14),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              OutlinedButton.icon(
                                onPressed: () => AndroidMediaBridge.openExternalUrl(
                                  'https://github.com/cxk-web/LuminaScale/blob/main/LICENSE',
                                ),
                                icon: Icon(
                                  Icons.description_outlined,
                                  size: 16,
                                  color: p.accent,
                                ),
                                label: Text(
                                  'MIT 协议原文',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: p.textPrimary,
                                  ),
                                ),
                                style: OutlinedButton.styleFrom(
                                  side: BorderSide(color: p.outline),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(99),
                                  ),
                                ),
                              ),
                              OutlinedButton.icon(
                                onPressed: () => AndroidMediaBridge.openExternalUrl(
                                  'https://github.com/cxk-web/LuminaScale/blob/main/THIRD_PARTY_LICENSES.md',
                                ),
                                icon: Icon(
                                  Icons.inventory_2_outlined,
                                  size: 16,
                                  color: p.accent,
                                ),
                                label: Text(
                                  '第三方许可清单',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: p.textPrimary,
                                  ),
                                ),
                                style: OutlinedButton.styleFrom(
                                  side: BorderSide(color: p.outline),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(99),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 8, 18, 16),
              child: MobilePrimaryButton(
                label: readOnly ? '关闭' : '开始使用 LuminaScale',
                icon: readOnly ? null : Icons.arrow_forward_rounded,
                onPressed: readOnly
                    ? () => Navigator.of(context).pop()
                    : onAccept,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _item(MobilePalette p, String title, String body) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 14.5,
            fontWeight: FontWeight.w700,
            color: p.textPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          body,
          style: TextStyle(
            fontSize: 13.5,
            height: 1.55,
            color: p.textSecondary,
          ),
        ),
      ],
    );
  }
}
