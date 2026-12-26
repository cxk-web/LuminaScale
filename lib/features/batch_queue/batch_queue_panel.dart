import '../../core/widgets/hud_language.dart';
import 'dart:io';
import 'package:material_ui/material_ui.dart';
import '../../core/models/media_models.dart';
import '../../core/services/window_bridge.dart';
import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/lumina_feedback.dart';

/// Batch processing queue list supporting drag-to-reorder, live status pulse,
/// per-item progress/FPS telemetry, and quick cleanup.
class BatchQueuePanel extends StatelessWidget {
  const BatchQueuePanel({
    super.key,
    required this.tasks,
    required this.selectedId,
    required this.onSelect,
    required this.onRemove,
    required this.onReorder,
    required this.onPickFiles,
    required this.onClearCompleted,
    this.onOpenHistory,
    this.onSendToAudioStudio,
    this.historyCount = 0,
  });

  final List<QueueTaskItem> tasks;
  final String? selectedId;
  final ValueChanged<String> onSelect;
  final ValueChanged<String> onRemove;
  final void Function(int oldIndex, int newIndex) onReorder;
  final VoidCallback onPickFiles;
  final VoidCallback onClearCompleted;
  final VoidCallback? onOpenHistory;
  final ValueChanged<QueueTaskItem>? onSendToAudioStudio;
  final int historyCount;

  Color _statusColor(JobStatus s) {
    switch (s) {
      case JobStatus.pending:
        return Colors.white54;
      case JobStatus.running:
        return LuminaColors.accentCyan;
      case JobStatus.paused:
        return LuminaColors.warnAmber;
      case JobStatus.completed:
        return LuminaColors.safeGreen;
      case JobStatus.failed:
        return LuminaColors.dangerRed;
      case JobStatus.cancelled:
        return Colors.grey;
    }
  }

  String _statusText(BuildContext context, JobStatus s) {
    switch (s) {
      case JobStatus.pending:
        return context.hud('待处理', 'Pending');
      case JobStatus.running:
        return context.hud('处理中', 'Running');
      case JobStatus.paused:
        return context.hud('已暂停', 'Paused');
      case JobStatus.completed:
        return context.hud('已完成', 'Done');
      case JobStatus.failed:
        return context.hud('失败', 'Failed');
      case JobStatus.cancelled:
        return context.hud('已取消', 'Cancelled');
    }
  }

  String _formatEta(BuildContext context, int? secs) {
    if (secs == null) return context.hud('计算中…', 'Estimating...');
    if (secs < 0) return context.hud('收尾中…', 'Finalizing...');
    if (secs < 60) return context.hud('约 ${secs}s', '~${secs}s');
    final m = secs ~/ 60;
    final s = secs % 60;
    if (m < 60) {
      final mm = m.toString().padLeft(2, '0');
      final ss = s.toString().padLeft(2, '0');
      return context.hud('约 $mm:$ss', '~$mm:$ss');
    }
    final h = m ~/ 60;
    final rm = m % 60;
    return context.hud(
      '约 ${h}h${rm.toString().padLeft(2, '0')}m',
      '~${h}h${rm.toString().padLeft(2, '0')}m',
    );
  }

  Future<void> _revealFile(
    BuildContext context,
    String path, {
    required String zhLabel,
    required String enLabel,
  }) async {
    final file = File(path);
    if (!await file.exists()) {
      if (context.mounted) {
        LuminaToast.show(
          context,
          context.hud(
            '未找到$zhLabel（可能已被移动或删除）：$path',
            '$enLabel not found (moved or deleted): $path',
          ),
          tone: LuminaToastTone.warning,
        );
      }
      return;
    }
    final ok = await WindowsWindowBridge.revealInExplorer(path);
    if (!ok && context.mounted) {
      LuminaToast.show(
        context,
        context.hud('$zhLabel路径：$path', '$enLabel path: $path'),
        tone: LuminaToastTone.info,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final completedCount =
        tasks.where((t) => t.status == JobStatus.completed).length;

    return GlassPanel(
      padding: const EdgeInsets.all(12),
      borderRadius: 20,
      child: Column(
        children: [
          Row(
            children: [
              const Icon(Icons.layers_rounded, size: 18, color: LuminaColors.accentCyan),
              const SizedBox(width: 8),
              Text(
                context.hud('批量队列 (${tasks.length})', 'Queue (${tasks.length})'),
                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5),
              ),
              const Spacer(),
              if (completedCount > 0)
                TextButton(
                  onPressed: onClearCompleted,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  child: Text(context.hud('清理已完成', 'Clear done'), style: TextStyle(fontSize: 11.5)),
                ),
              IconButton.filledTonal(
                tooltip: context.hud('添加图片/视频', 'Add media'),
                onPressed: onPickFiles,
                icon: const Icon(Icons.add_rounded, size: 18),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Expanded(
            child: tasks.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          context.hud('暂无待处理素材\n点击右上角 + 或直接拖入文件', 'Queue is empty\nClick + or drop files here'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: isDark ? Colors.white38 : Colors.black38,
                          ),
                        ),
                        if (onOpenHistory != null && historyCount > 0) ...[
                          const SizedBox(height: 12),
                          OutlinedButton.icon(
                            onPressed: onOpenHistory,
                            icon: const Icon(Icons.history_rounded, size: 14.5),
                            label: Text(
                              context.hud('查看历史记录 ($historyCount)', 'History ($historyCount)'),
                              style: const TextStyle(fontSize: 11.5),
                            ),
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                        ],
                      ],
                    ),
                  )
                : ReorderableListView.builder(
                    buildDefaultDragHandles: false,
                    itemCount: tasks.length,
                    onReorderItem: onReorder,
                    itemBuilder: (context, index) {
                      final task = tasks[index];
                      final selected = task.id == selectedId;
                      final stColor = _statusColor(task.status);
                      return Padding(
                        key: ValueKey(task.id),
                        padding: const EdgeInsets.only(bottom: 8),
                        child: InkWell(
                          onTap: () => onSelect(task.id),
                          borderRadius: BorderRadius.circular(13),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 220),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(13),
                              color: selected
                                  ? LuminaColors.accentCyan.withValues(alpha: 0.14)
                                  : (isDark
                                      ? Colors.white.withValues(alpha: 0.04)
                                      : Colors.black.withValues(alpha: 0.03)),
                              border: Border.all(
                                color: selected
                                    ? LuminaColors.accentCyan.withValues(alpha: 0.65)
                                    : (isDark ? Colors.white10 : Colors.black12),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    ReorderableDragStartListener(
                                      index: index,
                                      child: Icon(
                                        Icons.drag_indicator_rounded,
                                        size: 16,
                                        color: isDark ? Colors.white30 : Colors.black26,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Icon(
                                      task.media.kind == MediaKind.video
                                          ? Icons.movie_rounded
                                          : Icons.image_rounded,
                                      size: 16,
                                      color: LuminaColors.accentViolet,
                                    ),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        task.media.fileName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                    if (task.media.kind == MediaKind.video &&
                                        onSendToAudioStudio != null)
                                      IconButton(
                                        tooltip: context.hud(
                                          '发送到音频工坊处理音轨',
                                          'Send video to Audio Studio',
                                        ),
                                        onPressed: () =>
                                            onSendToAudioStudio!(task),
                                        icon: const Icon(
                                          Icons.graphic_eq_rounded,
                                          size: 14.5,
                                          color: LuminaColors.accentCyan,
                                        ),
                                        visualDensity: VisualDensity.compact,
                                        padding: EdgeInsets.zero,
                                        constraints: const BoxConstraints(
                                          minWidth: 24,
                                          minHeight: 24,
                                        ),
                                      ),
                                    if (Platform.isWindows)
                                      IconButton(
                                        tooltip: context.hud('定位源文件位置', 'Show source'),
                                        onPressed: () => _revealFile(
                                          context,
                                          task.media.path,
                                          zhLabel: '源文件',
                                          enLabel: 'Source file',
                                        ),
                                        icon: Icon(
                                          Icons.folder_outlined,
                                          size: 14.5,
                                          color: isDark
                                              ? Colors.white54
                                              : Colors.black54,
                                        ),
                                        visualDensity: VisualDensity.compact,
                                        padding: EdgeInsets.zero,
                                        constraints: const BoxConstraints(
                                          minWidth: 24,
                                          minHeight: 24,
                                        ),
                                      ),
                                    IconButton(
                                      tooltip: task.status == JobStatus.running
                                          ? context.hud('处理中不可移除，请先停止', 'Stop processing first')
                                          : context.hud('从队列移除', 'Remove'),
                                      onPressed: task.status == JobStatus.running
                                          ? null
                                          : () => onRemove(task.id),
                                      icon: const Icon(Icons.close_rounded, size: 15),
                                      visualDensity: VisualDensity.compact,
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 24,
                                        minHeight: 24,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 5),
                                Row(
                                  children: [
                                    Expanded(
                                      child: UiText(
                                        '${task.media.width}×${task.media.height} · ${formatBytes(task.media.fileSizeBytes)}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: isDark ? Colors.white54 : Colors.black54,
                                        ),
                                      ),
                                    ),
                                    if (task.settingsOverride != null) ...[
                                      const SizedBox(width: 4),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 5.5,
                                          vertical: 1.5,
                                        ),
                                        decoration: BoxDecoration(
                                          color: LuminaColors.accentViolet
                                              .withValues(alpha: 0.16),
                                          borderRadius:
                                              BorderRadius.circular(99),
                                          border: Border.all(
                                            color: LuminaColors.accentViolet
                                                .withValues(alpha: 0.45),
                                          ),
                                        ),
                                        child: Text(
                                          context.hud(
                                            '${task.settingsOverride!.upscaleFactor.label} 独立',
                                            '${task.settingsOverride!.upscaleFactor.label} Pin',
                                          ),
                                          style: const TextStyle(
                                            fontSize: 9.5,
                                            fontWeight: FontWeight.w700,
                                            color: LuminaColors.accentViolet,
                                          ),
                                        ),
                                      ),
                                    ],
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 7,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: stColor.withValues(alpha: 0.16),
                                        borderRadius: BorderRadius.circular(99),
                                      ),
                                      child: UiText(
                                        task.status == JobStatus.running
                                            ? '${(task.progress * 100).clamp(0, 99.9).toStringAsFixed(1)}%'
                                            : _statusText(context, task.status),
                                        style: TextStyle(
                                          color: stColor,
                                          fontSize: 10.5,
                                          fontFamily: 'Consolas',
                                          fontWeight: FontWeight.w800,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                if (task.status == JobStatus.running ||
                                    (task.progress > 0 && task.progress < 1)) ...[
                                  const SizedBox(height: 6),
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(99),
                                    child: LinearProgressIndicator(
                                      value: task.progress.clamp(0.0, 1.0),
                                      minHeight: 4.5,
                                      backgroundColor: isDark
                                          ? Colors.white.withValues(alpha: 0.08)
                                          : Colors.black.withValues(alpha: 0.08),
                                      valueColor: const AlwaysStoppedAnimation<Color>(
                                        LuminaColors.accentCyan,
                                      ),
                                    ),
                                  ),
                                  if (task.status == JobStatus.running) ...[
                                    if (task.activeStage.isNotEmpty) ...[
                                      const SizedBox(height: 5),
                                      UiText(
                                        task.activeStage,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w600,
                                          color: LuminaColors.accentCyan
                                              .withValues(alpha: isDark ? 0.92 : 0.95),
                                        ),
                                      ),
                                    ],
                                    const SizedBox(height: 4),
                                    Row(
                                      children: [
                                        Icon(
                                          Icons.schedule_rounded,
                                          size: 11.5,
                                          color: LuminaColors.accentCyan
                                              .withValues(alpha: 0.85),
                                        ),
                                        const SizedBox(width: 4),
                                        UiText(
                                          context.hud(
                                            '剩余 ${_formatEta(context, task.etaSeconds)}',
                                            'ETA ${_formatEta(context, task.etaSeconds)}',
                                          ),
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontFamily: 'Consolas',
                                            fontWeight: FontWeight.w600,
                                            color: isDark
                                                ? Colors.white70
                                                : Colors.black87,
                                          ),
                                        ),
                                        if (task.media.kind == MediaKind.video &&
                                            task.totalChunks > 1) ...[
                                          const SizedBox(width: 6),
                                          UiText(
                                            context.hud(
                                              '分片 ${task.completedChunks}/${task.totalChunks}',
                                              'Chunk ${task.completedChunks}/${task.totalChunks}',
                                            ),
                                            style: TextStyle(
                                              fontSize: 10,
                                              fontFamily: 'Consolas',
                                              fontWeight: FontWeight.w700,
                                              color: LuminaColors.accentCyan
                                                  .withValues(alpha: 0.9),
                                            ),
                                          ),
                                        ],
                                        if (task.media.kind == MediaKind.video &&
                                            task.processedFrames > 0) ...[
                                          const SizedBox(width: 6),
                                          UiText(
                                            task.totalFrames > 0
                                                ? context.hud(
                                                    '${task.processedFrames}/${task.totalFrames}帧',
                                                    '${task.processedFrames}/${task.totalFrames}f',
                                                  )
                                                : context.hud(
                                                    '${task.processedFrames}帧',
                                                    '${task.processedFrames}f',
                                                  ),
                                            style: TextStyle(
                                              fontSize: 10,
                                              fontFamily: 'Consolas',
                                              color: isDark
                                                  ? Colors.white54
                                                  : Colors.black54,
                                            ),
                                          ),
                                        ],
                                        const Spacer(),
                                        if (task.currentFps > 0.05)
                                          UiText(
                                            context.hud(
                                              '实时 ${task.currentFps.toStringAsFixed(1)} fps',
                                              '${task.currentFps.toStringAsFixed(1)} fps',
                                            ),
                                            style: const TextStyle(
                                              fontSize: 10.5,
                                              fontFamily: 'Consolas',
                                              fontWeight: FontWeight.w700,
                                              color: LuminaColors.safeGreen,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ],
                                ],
                                if (task.status == JobStatus.failed &&
                                    task.errorMessage != null) ...[
                                  const SizedBox(height: 6),
                                  UiText(
                                    task.errorMessage!,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: LuminaColors.dangerRed,
                                      fontSize: 10.5,
                                    ),
                                  ),
                                ],
                                if (task.status == JobStatus.completed &&
                                    task.outputPath != null &&
                                    Platform.isWindows) ...[
                                  const SizedBox(height: 6),
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          task.outputPath!
                                              .split(Platform.pathSeparator)
                                              .last,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 10,
                                            color: isDark
                                                ? Colors.white38
                                                : Colors.black45,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      if (task.media.kind == MediaKind.image) ...[
                                        IconButton(
                                          tooltip: context.hud(
                                            '复制成品图到剪贴板',
                                            'Copy output image to clipboard',
                                          ),
                                          onPressed: () async {
                                            final ok = await WindowsWindowBridge
                                                .copyImageFileToClipboard(
                                                  task.outputPath!,
                                                );
                                            if (!context.mounted) return;
                                            LuminaToast.show(
                                              context,
                                              ok
                                                  ? context.hud(
                                                      '已复制成品图到剪贴板',
                                                      'Copied output image to clipboard',
                                                    )
                                                  : context.hud(
                                                      '复制成品图失败',
                                                      'Failed to copy output image',
                                                    ),
                                              tone: ok
                                                  ? LuminaToastTone.success
                                                  : LuminaToastTone.error,
                                              icon: Icons.content_copy_rounded,
                                            );
                                          },
                                          icon: const Icon(
                                            Icons.content_copy_rounded,
                                            size: 13.5,
                                            color: LuminaColors.accentCyan,
                                          ),
                                          visualDensity: VisualDensity.compact,
                                          padding: EdgeInsets.zero,
                                          constraints: const BoxConstraints(
                                            minWidth: 24,
                                            minHeight: 24,
                                          ),
                                        ),
                                        const SizedBox(width: 4),
                                      ],
                                      InkWell(
                                        onTap: () => _revealFile(
                                          context,
                                          task.outputPath!,
                                          zhLabel: '成品文件',
                                          enLabel: 'Output file',
                                        ),
                                        borderRadius: BorderRadius.circular(8),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 3.5,
                                          ),
                                          decoration: BoxDecoration(
                                            color: LuminaColors.accentTeal
                                                .withValues(alpha: 0.16),
                                            borderRadius:
                                                BorderRadius.circular(8),
                                            border: Border.all(
                                              color: LuminaColors.accentTeal
                                                  .withValues(alpha: 0.45),
                                            ),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.folder_open_rounded,
                                                size: 12.5,
                                                color: LuminaColors.accentTeal,
                                              ),
                                              SizedBox(width: 4),
                                              Text(
                                                context.hud('定位成品', 'Show output'),
                                                style: TextStyle(
                                                  fontSize: 10.5,
                                                  fontWeight: FontWeight.w800,
                                                  color: LuminaColors.accentTeal,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
