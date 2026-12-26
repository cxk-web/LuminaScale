import '../../core/widgets/hud_language.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/media_models.dart';
import '../../core/services/window_bridge.dart';
import '../../core/theme/lumina_theme.dart';

class CompactWorkbench extends StatelessWidget {
  const CompactWorkbench({
    super.key,
    required this.english,
    required this.tasks,
    required this.selected,
    required this.viewer,
    required this.controls,
    required this.action,
    required this.storage,
    required this.outputDir,
    required this.onPick,
    required this.onSelect,
    required this.onRemove,
    required this.onOutput,
    required this.onReset,
    required this.onFull,
  });
  final bool english;
  final List<QueueTaskItem> tasks;
  final QueueTaskItem? selected;
  final Widget viewer, controls, action;
  final BatchStorageSummary storage;
  final String outputDir;
  final VoidCallback onPick, onOutput, onReset, onFull;
  final ValueChanged<String> onSelect, onRemove;
  String tr(String zh, String en) => english ? en : zh;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final item = selected;
    final dir = outputDir.isEmpty ? tr('与源文件同目录', 'Source folder') : outputDir;
    final risk = storage.riskLevel;
    final preview = item != null
        ? viewer
        : GlassPanel(
            borderRadius: 20,
            child: InkWell(
              onTap: onPick,
              borderRadius: BorderRadius.circular(16),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 66,
                      height: 66,
                      decoration: BoxDecoration(
                        color: colors.primary.withValues(alpha: .12),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Icon(
                        Icons.add_photo_alternate_outlined,
                        size: 32,
                        color: colors.primary,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      tr('导入图片或视频', 'Import photos or videos'),
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      tr('点击选择，或将文件拖到这里', 'Click to browse or drop files here'),
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
    final panel = GlassPanel(
      padding: const EdgeInsets.all(16),
      borderRadius: 18,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.tune_rounded, size: 18, color: colors.primary),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  tr('快速处理', 'Quick controls'),
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              TextButton(
                onPressed: onFull,
                child: Text(
                  tr('完整模式', 'Full mode'),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          controls,
          const Divider(height: 30),
          Row(
            children: [
              Expanded(
                child: Text(
                  tr('输出位置', 'Save to'),
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (outputDir.isNotEmpty)
                IconButton(
                  onPressed: onReset,
                  tooltip: tr('恢复默认', 'Reset folder'),
                  icon: const Icon(Icons.restart_alt_rounded, size: 17),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Tooltip(
            message: dir,
            child: InkWell(
              onTap: onOutput,
              borderRadius: BorderRadius.circular(9),
              child: Container(
                padding: const EdgeInsets.all(11),
                decoration: BoxDecoration(
                  color: colors.onSurface.withValues(alpha: .055),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.folder_outlined,
                      size: 17,
                      color: colors.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        dir,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                    const Icon(Icons.chevron_right_rounded, size: 18),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          if (tasks.isNotEmpty) ...[
            Row(
              children: [
                Expanded(
                  child: Text(
                    tr('预计输出', 'Est. output'),
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
                Text(
                  formatBytes(storage.totalEstimatedOutputBytes),
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            if (risk != StorageRiskLevel.safe)
              UiText(
                storage.advisoryMessage,
                style: TextStyle(
                  fontSize: 12,
                  color: risk == StorageRiskLevel.insufficient
                      ? LuminaColors.dangerRed
                      : LuminaColors.warnAmber,
                ),
              ),
            const SizedBox(height: 14),
          ],
          action,
        ],
      ),
    );
    return LayoutBuilder(
      builder: (context, box) {
        final wide = box.maxWidth >= 850 && box.maxHeight >= 350;
        final workspace = Column(
          children: [
            Expanded(child: preview),
            if (item != null) ...[
              const SizedBox(height: 10),
              GlassPanel(
                borderRadius: 14,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Column(
                  children: [
                    Row(
                      children: [
                        IconButton(
                          onPressed: onPick,
                          tooltip: tr('添加素材', 'Add files'),
                          icon: const Icon(Icons.add_rounded, size: 19),
                        ),
                        UiText(
                          '${tasks.indexOf(item) + 1}/${tasks.length}',
                          style: TextStyle(
                            color: colors.primary,
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: DropdownButtonHideUnderline(
                            child: DropdownButton<String>(
                              isExpanded: true,
                              value: item.id,
                              menuMaxHeight: 300,
                              onChanged: (id) {
                                if (id != null) onSelect(id);
                              },
                              items: [
                                for (final t in tasks)
                                  DropdownMenuItem(
                                    value: t.id,
                                    child: Row(
                                      children: [
                                        Icon(
                                          switch (t.status) {
                                            JobStatus.completed =>
                                              Icons.check_circle_outline,
                                            JobStatus.failed =>
                                              Icons.error_outline_rounded,
                                            JobStatus.running =>
                                              Icons.timelapse_rounded,
                                            _ =>
                                              t.media.kind == MediaKind.image
                                                  ? Icons.image_outlined
                                                  : Icons.movie_outlined,
                                          },
                                          size: 16,
                                          color: t.status == JobStatus.failed
                                              ? LuminaColors.dangerRed
                                              : t.status == JobStatus.completed
                                              ? LuminaColors.safeGreen
                                              : colors.onSurfaceVariant,
                                        ),
                                        const SizedBox(width: 7),
                                        Expanded(
                                          child: Text(
                                            t.media.fileName,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 12,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        if (item.outputPath != null &&
                            item.status == JobStatus.completed)
                          IconButton(
                            tooltip: tr('定位成品', 'Show output'),
                            onPressed: () =>
                                WindowsWindowBridge.revealInExplorer(
                                  item.outputPath!,
                                ),
                            icon: const Icon(
                              Icons.folder_open_rounded,
                              size: 18,
                            ),
                          ),
                        if (item.status != JobStatus.running)
                          IconButton(
                            tooltip: tr('移除', 'Remove'),
                            onPressed: () => onRemove(item.id),
                            icon: const Icon(Icons.close_rounded, size: 17),
                          ),
                      ],
                    ),
                    if (item.status == JobStatus.running)
                      LinearProgressIndicator(value: item.progress),
                    if (item.status == JobStatus.failed &&
                        item.errorMessage != null)
                      UiText(
                        item.errorMessage!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: LuminaColors.dangerRed,
                          fontSize: 12,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ],
        );
        return Padding(
          padding: EdgeInsets.fromLTRB(wide ? 16 : 10, 4, wide ? 16 : 10, 14),
          child: wide
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: workspace),
                    const SizedBox(width: 14),
                    SizedBox(
                      width: 326,
                      child: SingleChildScrollView(child: panel),
                    ),
                  ],
                )
              : SingleChildScrollView(
                  child: Column(
                    children: [
                      SizedBox(
                        height: (box.maxHeight * .48).clamp(310.0, 490.0),
                        child: workspace,
                      ),
                      const SizedBox(height: 10),
                      panel,
                    ],
                  ),
                ),
        );
      },
    );
  }
}
