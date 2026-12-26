import '../../core/widgets/hud_language.dart';
import 'dart:io';
import 'package:material_ui/material_ui.dart';
import '../../core/services/history_service.dart';
import '../../core/services/window_bridge.dart';
import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/lumina_feedback.dart';
import '../../core/widgets/monolith_kit.dart';

/// Persisted Task History Modal displaying past completed/failed jobs across sessions
/// with filtering, filename/model search, 1-click Explorer reveal, and 1-click re-queue.
class HistorySheet extends StatefulWidget {
  const HistorySheet({
    super.key,
    required this.onRequeuePath,
    required this.onCountChanged,
  });

  final Future<void> Function(String sourcePath) onRequeuePath;
  final ValueChanged<int> onCountChanged;

  @override
  State<HistorySheet> createState() => _HistorySheetState();
}

class _HistorySheetState extends State<HistorySheet> {
  List<HistoryRecord> _records = const [];
  bool _loading = true;
  String _filter = 'all'; // all | image | video | completed | failed
  String _query = '';
  bool _selectionMode = false;
  final Set<String> _selectedIds = <String>{};

  static const List<(String id, String label, IconData icon)> _filters = [
    ('all', '全部', Icons.history_rounded),
    ('image', '图片', Icons.image_rounded),
    ('video', '视频', Icons.movie_rounded),
    ('audio', '音频', Icons.audiotrack_rounded),
    ('completed', '已完成', Icons.check_circle_outline_rounded),
    ('failed', '失败', Icons.error_outline_rounded),
  ];

  @override
  void initState() {
    super.initState();
    HistoryService.revisionNotifier.addListener(_onHistoryChanged);
    _reload();
  }

  @override
  void dispose() {
    HistoryService.revisionNotifier.removeListener(_onHistoryChanged);
    super.dispose();
  }

  void _onHistoryChanged() {
    if (mounted) _reload();
  }

  Future<void> _reload() async {
    final list = await HistoryService.loadHistory();
    if (!mounted) return;
    final validIds = list.map((r) => r.id).toSet();
    setState(() {
      _records = list;
      _loading = false;
      _selectedIds.removeWhere((id) => !validIds.contains(id));
      if (list.isEmpty) _selectionMode = false;
    });
    widget.onCountChanged(list.length);
  }

  List<HistoryRecord> _visibleRecords() {
    final q = _query.trim().toLowerCase();
    return _records.where((r) {
      final matchesFilter = switch (_filter) {
        'image' => !r.isVideo && !r.isAudio,
        'video' => r.isVideo,
        'audio' => r.isAudio,
        'completed' => r.isCompleted,
        'failed' => !r.isCompleted,
        _ => true,
      };
      if (!matchesFilter) return false;
      if (q.isEmpty) return true;
      return r.fileName.toLowerCase().contains(q) ||
          r.modelName.toLowerCase().contains(q) ||
          context.ui(r.modelName).toLowerCase().contains(q) ||
          r.modelId.toLowerCase().contains(q);
    }).toList();
  }

  String _formatTimestamp(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final mo = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final h = dt.hour.toString().padLeft(2, '0');
    final mi = dt.minute.toString().padLeft(2, '0');
    return '$y-$mo-$d $h:$mi';
  }

  String _formatElapsed(int ms) {
    if (ms < 1000) return '${ms}ms';
    final totalSecs = (ms / 1000.0).round();
    if (totalSecs < 60) return '${(ms / 1000.0).toStringAsFixed(1)}s';
    final m = totalSecs ~/ 60;
    final s = totalSecs % 60;
    return '${m}m${s.toString().padLeft(2, '0')}s';
  }

  Future<void> _revealSource(HistoryRecord rec) async {
    final path = rec.sourcePath;
    if (path.isEmpty) return;
    if (!await File(path).exists()) {
      if (mounted) {
        LuminaToast.show(
          context,
          '未找到源文件（可能已被移动或删除）：$path',
          tone: LuminaToastTone.warning,
        );
      }
      return;
    }
    final ok = await WindowsWindowBridge.revealInExplorer(path);
    if (!ok && mounted) {
      LuminaToast.show(
        context,
        '源文件路径：$path',
        tone: LuminaToastTone.info,
      );
    }
  }

  Future<void> _revealOutput(HistoryRecord rec) async {
    final path = rec.outputPath;
    if (path == null || path.isEmpty) return;
    if (!await File(path).exists()) {
      if (mounted) {
        LuminaToast.show(
          context,
          '未找到成品文件（可能已被移动或删除）：$path',
          tone: LuminaToastTone.warning,
        );
      }
      return;
    }
    await WindowsWindowBridge.revealInExplorer(path);
  }

  Future<void> _requeue(HistoryRecord rec) async {
    if (!await File(rec.sourcePath).exists()) {
      if (mounted) {
        LuminaToast.show(
          context,
          '源文件已不存在：${rec.sourcePath}',
          tone: LuminaToastTone.warning,
        );
      }
      return;
    }
    await widget.onRequeuePath(rec.sourcePath);
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _deleteOne(String id) async {
    final next = await HistoryService.deleteRecord(id);
    if (!mounted) return;
    setState(() {
      _records = next;
      _selectedIds.remove(id);
      if (next.isEmpty) _selectionMode = false;
    });
    widget.onCountChanged(next.length);
  }

  void _toggleSelectionMode() {
    setState(() {
      _selectionMode = !_selectionMode;
      if (!_selectionMode) _selectedIds.clear();
    });
  }

  void _toggleSelectId(String id) {
    setState(() {
      if (_selectedIds.contains(id)) {
        _selectedIds.remove(id);
      } else {
        _selectedIds.add(id);
      }
    });
  }

  void _toggleSelectAllVisible(List<HistoryRecord> visible) {
    final visibleIds = visible.map((r) => r.id).toSet();
    final allSelected =
        visibleIds.isNotEmpty && visibleIds.every(_selectedIds.contains);
    setState(() {
      if (allSelected) {
        _selectedIds.removeAll(visibleIds);
      } else {
        _selectedIds.addAll(visibleIds);
      }
    });
  }

  Future<void> _confirmDeleteSelected() async {
    if (_selectedIds.isEmpty) return;
    final count = _selectedIds.length;
    final ok = await showLuminaConfirmDialog(
      context: context,
      title: '删除选中的 $count 条历史记录？',
      message: '仅移除选中的 $count 条历史记录，不会删除磁盘上已保存的成品或源文件。',
      cancelLabel: '取消',
      confirmLabel: '确认删除 ($count)',
      tone: LuminaToastTone.error,
      destructive: true,
      icon: Icons.delete_outline_rounded,
    );
    if (ok == true) {
      final toRemove = Set<String>.of(_selectedIds);
      final next = await HistoryService.deleteRecords(toRemove);
      if (!mounted) return;
      setState(() {
        _records = next;
        _selectedIds.clear();
        if (next.isEmpty) _selectionMode = false;
      });
      widget.onCountChanged(next.length);
      LuminaToast.show(
        context,
        '已批量删除 $count 条历史记录',
        tone: LuminaToastTone.success,
      );
    }
  }

  Future<void> _confirmClearAll() async {
    if (_records.isEmpty) return;
    final ok = await showLuminaConfirmDialog(
      context: context,
      title: '清空全部历史记录？',
      message: '仅清除历史列表记录，不会删除磁盘上已导出的成品文件。',
      cancelLabel: '取消',
      confirmLabel: '确认清空',
      tone: LuminaToastTone.error,
      destructive: true,
      icon: Icons.delete_sweep_rounded,
    );
    if (ok == true) {
      final next = await HistoryService.clearAll();
      if (!mounted) return;
      setState(() => _records = next);
      widget.onCountChanged(0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final okCount = _records.where((r) => r.isCompleted).length;
    final failCount = _records.length - okCount;
    final visible = _visibleRecords();

    return Container(
      padding: const EdgeInsets.all(20),
      constraints: const BoxConstraints(maxWidth: 820, maxHeight: 700),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Clean Studio Header (no AI-gradient squircle, concise typography)
          Row(
            children: [
              const LuminaHeaderIcon(icon: Icons.history_rounded),
              const SizedBox(width: 10),
              Expanded(
                child: Row(
                  children: [
                    const UiText(
                      '处理历史',
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.2,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: isDark
                            ? LuminaColors.darkElevated
                            : LuminaColors.lightElevated,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: UiText(
                        '${_records.length} 条',
                        style: TextStyle(
                          fontSize: 11,
                          fontFamily: 'Consolas',
                          fontWeight: FontWeight.w600,
                          color: isDark ? Colors.white60 : Colors.black54,
                        ),
                      ),
                    ),
                    if (okCount > 0) ...[
                      const SizedBox(width: 5),
                      _HistoryChip(
                        text: '成功 $okCount',
                        color: LuminaColors.safeGreen,
                      ),
                    ],
                    if (failCount > 0) ...[
                      const SizedBox(width: 5),
                      _HistoryChip(
                        text: '失败 $failCount',
                        color: LuminaColors.dangerRed,
                      ),
                    ],
                  ],
                ),
              ),
              if (_records.isNotEmpty) ...[
                TextButton.icon(
                  onPressed: _toggleSelectionMode,
                  icon: Icon(
                    _selectionMode
                        ? Icons.close_rounded
                        : Icons.checklist_rounded,
                    size: 15,
                  ),
                  label: UiText(
                    _selectionMode ? '退出多选' : '批量选择',
                    style: const TextStyle(fontSize: 12),
                  ),
                  style: TextButton.styleFrom(
                    foregroundColor: _selectionMode
                        ? LuminaColors.accentCyan
                        : (isDark ? Colors.white70 : Colors.black87),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                TextButton.icon(
                  onPressed: _confirmClearAll,
                  icon: const Icon(Icons.delete_outline_rounded, size: 15),
                  label: const UiText('清空', style: TextStyle(fontSize: 12)),
                  style: TextButton.styleFrom(
                    foregroundColor: isDark ? Colors.white60 : Colors.black54,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                  ),
                ),
              ],
              const SizedBox(width: 4),
              IconButton(
                tooltip: context.hud('关闭', 'Close'),
                onPressed: () => Navigator.of(context).pop(),
                iconSize: 18,
                icon: Icon(
                  Icons.close_rounded,
                  color: isDark ? Colors.white60 : Colors.black54,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // Unified recessed segmented filter bar + restrained studio search input
          Row(
            children: [
              Flexible(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Container(
                    padding: const EdgeInsets.all(2.5),
                    decoration: BoxDecoration(
                      color: isDark
                          ? LuminaColors.darkInset
                          : LuminaColors.lightInset,
                      borderRadius: BorderRadius.circular(9),
                      border: Border.all(
                        color: isDark
                            ? Colors.white.withValues(alpha: 0.07)
                            : Colors.black.withValues(alpha: 0.07),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: _filters.map((f) {
                        final (id, label, icon) = f;
                        final active = _filter == id;
                        return InkWell(
                          onTap: () => setState(() => _filter = id),
                          borderRadius: BorderRadius.circular(7),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 140),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: active
                                  ? (isDark
                                      ? const Color(0xFF262B36)
                                      : Colors.white)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(6.5),
                              boxShadow: active
                                  ? [
                                      BoxShadow(
                                        color: Colors.black.withValues(
                                          alpha: isDark ? 0.22 : 0.06,
                                        ),
                                        blurRadius: 4,
                                        offset: const Offset(0, 1),
                                      ),
                                    ]
                                  : null,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  icon,
                                  size: 13,
                                  color: active
                                      ? (isDark ? Colors.white : Colors.black87)
                                      : (isDark
                                          ? Colors.white54
                                          : Colors.black45),
                                ),
                                const SizedBox(width: 5),
                                UiText(
                                  label,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: active
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: active
                                        ? (isDark ? Colors.white : Colors.black87)
                                        : (isDark
                                            ? Colors.white60
                                            : Colors.black54),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 200,
                height: 32,
                child: TextField(
                  onChanged: (v) => setState(() => _query = v),
                  style: const TextStyle(fontSize: 12),
                  decoration: InputDecoration(
                    hintText: context.ui('搜索文件名或模型…'),
                    hintStyle: TextStyle(
                      fontSize: 11.5,
                      color: isDark ? Colors.white38 : Colors.black38,
                    ),
                    prefixIcon: Icon(
                      Icons.search_rounded,
                      size: 15,
                      color: isDark ? Colors.white38 : Colors.black45,
                    ),
                    isDense: true,
                    filled: true,
                    fillColor: isDark
                        ? LuminaColors.darkInset
                        : LuminaColors.lightInset,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(
                        color: isDark
                            ? Colors.white.withValues(alpha: 0.09)
                            : Colors.black.withValues(alpha: 0.09),
                      ),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: const BorderSide(
                        color: LuminaColors.accentCyan,
                        width: 1.1,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // Multi-select batch action bar
          if (_selectionMode && visible.isNotEmpty) ...[
            Builder(
              builder: (_) {
                final visibleIds = visible.map((r) => r.id).toSet();
                final allVisibleSelected = visibleIds.isNotEmpty &&
                    visibleIds.every(_selectedIds.contains);
                return Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: LuminaColors.accentCyan.withValues(
                      alpha: isDark ? 0.12 : 0.08,
                    ),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: LuminaColors.accentCyan.withValues(alpha: 0.28),
                    ),
                  ),
                  child: Row(
                    children: [
                      InkWell(
                        onTap: () => _toggleSelectAllVisible(visible),
                        borderRadius: BorderRadius.circular(6),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              allVisibleSelected
                                  ? Icons.check_box_rounded
                                  : Icons.check_box_outline_blank_rounded,
                              size: 17,
                              color: LuminaColors.accentCyan,
                            ),
                            const SizedBox(width: 6),
                            UiText(
                              allVisibleSelected ? '取消全选' : '全选当前 (${visible.length})',
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      UiText(
                        '已选 ${_selectedIds.length} 条',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontFamily: 'Consolas',
                          color: isDark ? Colors.white60 : Colors.black54,
                        ),
                      ),
                      const Spacer(),
                      FilledButton.icon(
                        onPressed: _selectedIds.isEmpty
                            ? null
                            : _confirmDeleteSelected,
                        icon: const Icon(Icons.delete_rounded, size: 14),
                        label: UiText(
                          '删除选中 (${_selectedIds.length})',
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        style: FilledButton.styleFrom(
                          backgroundColor: LuminaColors.dangerRed,
                          foregroundColor: Colors.white,
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 11,
                            vertical: 6,
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ],

          // Records list
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : visible.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.history_toggle_off_rounded,
                              size: 44,
                              color: isDark ? Colors.white24 : Colors.black26,
                            ),
                            const SizedBox(height: 10),
                            UiText(
                              _records.isEmpty
                                  ? '暂无历史记录'
                                  : '没有匹配筛选条件的历史记录',
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                color: isDark ? Colors.white60 : Colors.black54,
                              ),
                            ),
                            const SizedBox(height: 4),
                            UiText(
                              '完成任意图片、视频或音频处理后，记录会自动永久保存在这里',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: isDark ? Colors.white38 : Colors.black38,
                              ),
                            ),
                          ],
                        ),
                      )
                    : ListView.separated(
                        itemCount: visible.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 9),
                        itemBuilder: (context, idx) {
                          final r = visible[idx];
                          final isSelected = _selectedIds.contains(r.id);
                          final stColor = r.isCompleted
                              ? LuminaColors.safeGreen
                              : LuminaColors.dangerRed;

                          return GestureDetector(
                            onTap: _selectionMode
                                ? () => _toggleSelectId(r.id)
                                : null,
                            child: MonolithSpotlightCard(
                            padding: const EdgeInsets.all(13),
                            borderRadius: 13,
                            accentColor: isSelected
                                ? LuminaColors.accentCyan
                                : (r.isCompleted
                                    ? LuminaColors.accentCyan
                                    : LuminaColors.dangerRed),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    if (_selectionMode) ...[
                                      InkWell(
                                        onTap: () => _toggleSelectId(r.id),
                                        borderRadius: BorderRadius.circular(4),
                                        child: Icon(
                                          isSelected
                                              ? Icons.check_box_rounded
                                              : Icons.check_box_outline_blank_rounded,
                                          size: 18,
                                          color: isSelected
                                              ? LuminaColors.accentCyan
                                              : (isDark
                                                  ? Colors.white38
                                                  : Colors.black38),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                    ],
                                    Icon(
                                      r.isAudio
                                          ? Icons.audiotrack_rounded
                                          : (r.isVideo
                                                ? Icons.movie_rounded
                                                : Icons.image_rounded),
                                      size: 16,
                                      color: r.isAudio
                                          ? LuminaColors.accentCyan
                                          : LuminaColors.accentViolet,
                                    ),
                                    const SizedBox(width: 7),
                                    Expanded(
                                      child: Text(
                                        r.fileName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      _formatTimestamp(r.completedAt),
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontFamily: 'Consolas',
                                        color: isDark
                                            ? Colors.white54
                                            : Colors.black54,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    _HistoryChip(
                                      text: r.isCompleted ? '已完成' : '失败',
                                      color: stColor,
                                    ),
                                    const SizedBox(width: 4),
                                    IconButton(
                                      tooltip: context.ui('删除此条记录'),
                                      onPressed: () => _deleteOne(r.id),
                                      icon: Icon(
                                        Icons.close_rounded,
                                        size: 15,
                                        color: isDark
                                            ? Colors.white38
                                            : Colors.black38,
                                      ),
                                      visualDensity: VisualDensity.compact,
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 24,
                                        minHeight: 24,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  children: [
                                    if (r.isAudio) ...[
                                      if (r.srcWidth > 0)
                                        _HistoryChip(
                                          text:
                                              '${(r.srcWidth / 1000).toStringAsFixed(1)}kHz → ${(r.dstWidth > 0 ? r.dstWidth : r.srcWidth) ~/ 100 / 10}kHz · ${r.srcHeight == 1 ? "Mono" : "${r.srcHeight}ch"}',
                                          color: LuminaColors.accentCyan,
                                        ),
                                      _HistoryChip(
                                        text: '音频工坊',
                                        color: LuminaColors.accentTeal,
                                      ),
                                    ] else ...[
                                      _HistoryChip(
                                        text:
                                            '${r.srcWidth}×${r.srcHeight} → ${r.dstWidth}×${r.dstHeight}',
                                        color: LuminaColors.accentCyan,
                                      ),
                                      _HistoryChip(
                                        text: r.upscaleFactor > 1
                                            ? '超分 ${r.upscaleFactor}x'
                                            : '关闭超分',
                                        color: LuminaColors.accentTeal,
                                      ),
                                      if (r.targetFps != null ||
                                          r.interpFactor > 1)
                                        _HistoryChip(
                                          text: r.targetFps != null
                                              ? '${r.targetFps} fps'
                                              : 'RIFE ${r.interpFactor}x',
                                          color: LuminaColors.accentViolet,
                                        ),
                                    ],
                                    if (r.modelName.isNotEmpty)
                                      _HistoryChip(
                                        text: r.modelName.split(' (').first,
                                        color: isDark
                                            ? Colors.white70
                                            : Colors.black87,
                                      ),
                                    _HistoryChip(
                                      text: r.priorityLabel,
                                      color: LuminaColors.warnAmber,
                                    ),
                                    _HistoryChip(
                                      text: '耗时 ${_formatElapsed(r.elapsedMs)}',
                                      color: isDark
                                          ? Colors.white54
                                          : Colors.black54,
                                    ),
                                    if (r.outputSizeBytes != null &&
                                        r.outputSizeBytes! > 0)
                                      _HistoryChip(
                                        text: formatBytes(r.outputSizeBytes!),
                                        color: LuminaColors.safeGreen,
                                      ),
                                  ],
                                ),
                                if (!r.isCompleted &&
                                    r.errorMessage != null) ...[
                                  const SizedBox(height: 6),
                                  UiText(
                                    r.errorMessage!,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 11,
                                      color: LuminaColors.dangerRed,
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 8),
                                Row(
                                  children: [
                                    Expanded(
                                      child: Tooltip(
                                        message: r.outputPath ?? r.sourcePath,
                                        child: Text(
                                          r.outputPath ?? r.sourcePath,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            color: isDark
                                                ? Colors.white38
                                                : Colors.black45,
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    OutlinedButton.icon(
                                      onPressed: () => _requeue(r),
                                      icon: const Icon(
                                        Icons.replay_rounded,
                                        size: 13.5,
                                      ),
                                      label: const UiText(
                                        '再次处理',
                                        style: TextStyle(fontSize: 11),
                                      ),
                                      style: OutlinedButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 9,
                                          vertical: 4,
                                        ),
                                      ),
                                    ),
                                    if (Platform.isWindows &&
                                        r.sourcePath.isNotEmpty) ...[
                                      const SizedBox(width: 6),
                                      OutlinedButton.icon(
                                        onPressed: () => _revealSource(r),
                                        icon: const Icon(
                                          Icons.folder_outlined,
                                          size: 13.5,
                                        ),
                                        label: const UiText(
                                          '定位源文件',
                                          style: TextStyle(fontSize: 11),
                                        ),
                                        style: OutlinedButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 9,
                                            vertical: 4,
                                          ),
                                        ),
                                      ),
                                    ],
                                    if (r.isCompleted &&
                                        r.outputPath != null &&
                                        Platform.isWindows) ...[
                                      const SizedBox(width: 6),
                                      FilledButton.tonalIcon(
                                        onPressed: () => _revealOutput(r),
                                        icon: const Icon(
                                          Icons.folder_open_rounded,
                                          size: 13.5,
                                        ),
                                        label: const UiText(
                                          '定位成品',
                                          style: TextStyle(fontSize: 11),
                                        ),
                                        style: FilledButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 9,
                                            vertical: 4,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ],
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

class _HistoryChip extends StatelessWidget {
  const _HistoryChip({required this.text, required this.color});
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(6),
      ),
      child: UiText(
        text,
        style: TextStyle(
          color: color,
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}
