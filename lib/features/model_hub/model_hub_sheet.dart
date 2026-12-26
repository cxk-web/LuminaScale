import '../../core/widgets/hud_language.dart';
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import '../../core/models/media_models.dart';
import '../../core/services/lumina_service.dart';
import '../../core/services/model_download_service.dart';
import '../../core/services/model_stats_service.dart';
import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/monolith_kit.dart';

/// Stateful On-Demand AI Model Hub with:
/// - Category filter tabs (全部 / 实拍写实 / 动漫插画 / 极速着色器 / 光流补帧 / 自定义)
/// - 19+ verified official/community ncnn models + real multi-mirror streaming download
/// - "+ 导入自定义模型" workflow for arbitrary user `.param + .bin` ncnn models
/// - Smart-recommended model highlight badge
class ModelHubSheet extends StatefulWidget {
  const ModelHubSheet({
    super.key,
    required this.models,
    required this.engineService,
    required this.onModelsChanged,
    required this.onSelectModel,
    required this.activeUpscaleId,
    required this.activeInterpId,
    this.activeDemoireId = '',
    this.recommendedModelId,
    this.initialCategory = 'all',
  });

  final List<ModelEntryView> models;
  final LuminaEngineService engineService;
  final ValueChanged<List<ModelEntryView>> onModelsChanged;
  final void Function(ModelEntryView model) onSelectModel;
  final String activeUpscaleId;
  final String activeInterpId;
  final String activeDemoireId;
  final String? recommendedModelId;
  final String initialCategory;

  @override
  State<ModelHubSheet> createState() => _ModelHubSheetState();
}

class _ModelHubSheetState extends State<ModelHubSheet> {
  final ModelDownloadManager _dlMgr = ModelDownloadManager.instance;
  StreamSubscription<ModelDownloadEvent>? _dlEventSub;
  late List<ModelEntryView> _models;
  late String _selectedCategory;
  final Map<String, String> _localErrors = {};
  Map<String, int> _usageCounts = const {};
  bool _showHistogram = true;
  int _histogramMode = 0; // 0 = 能力对比直方图, 1 = 使用次数直方图

  static const List<(String id, String label, IconData icon)> _categories = [
    ('all', '全部', Icons.apps_rounded),
    ('photo_sr', '实拍写实', Icons.photo_camera_rounded),
    ('anime_sr', '动漫插画', Icons.auto_awesome_rounded),
    ('demoire', '去摩尔纹', Icons.grid_off_rounded),
    ('face_restore', '人像修复', Icons.face_retouching_natural_rounded),
    ('shader', '极速着色器', Icons.bolt_rounded),
    ('rife_interp', '光流补帧', Icons.slow_motion_video_rounded),
    ('custom', '自定义', Icons.extension_rounded),
  ];

  static bool _isDownloadableBuiltIn(ModelEntryView m) =>
      !m.isInstalled &&
      !m.isCustom &&
      m.id != 'anime4k-v4' &&
      m.id != 'esdnet-uhdm-demoire';

  @override
  void initState() {
    super.initState();
    _models = List.of(widget.models);
    _selectedCategory = widget.initialCategory;
    _dlMgr.addListener(_onDownloadManagerChanged);
    _dlEventSub = _dlMgr.events.listen((ev) {
      if (ev.succeeded && mounted) {
        unawaited(_refreshManifest());
      }
    });
    _loadUsageStats();
  }

  void _onDownloadManagerChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadUsageStats() async {
    final counts = await ModelStatsService.loadUsageCounts();
    if (mounted) {
      setState(() => _usageCounts = counts);
    }
  }

  @override
  void dispose() {
    // NEVER cancel active downloads when closing the sheet — they continue silently
    // in the background via ModelDownloadManager until completion or explicit Cancel.
    _dlMgr.removeListener(_onDownloadManagerChanged);
    unawaited(_dlEventSub?.cancel());
    super.dispose();
  }

  Future<void> _pullAllMissingInTab() async {
    if (_dlMgr.isBatchPulling) return;
    final missing = _filteredModels()
        .where((m) => _isDownloadableBuiltIn(m) && !_dlMgr.isDownloading(m.id))
        .toList();
    if (missing.isEmpty) return;
    unawaited(_dlMgr.pullAllMissing(missing));
  }

  void _cancelBatchPull() {
    _dlMgr.cancelBatchPull();
  }

  Future<void> _refreshManifest() async {
    final fresh = await widget.engineService.loadModelManifest();
    if (!mounted) return;
    setState(() => _models = fresh);
    widget.onModelsChanged(fresh);
  }

  List<ModelEntryView> _filteredModels() {
    final list = _models.where((m) {
      switch (_selectedCategory) {
        case 'all':
          return true;
        case 'custom':
          return m.isCustom;
        default:
          return !m.isCustom && m.category == _selectedCategory;
      }
    }).toList();

    // Surface smart-recommended model to top of current tab if present
    if (widget.recommendedModelId != null) {
      final recIdx = list.indexWhere((m) => m.id == widget.recommendedModelId);
      if (recIdx > 0) {
        final rec = list.removeAt(recIdx);
        list.insert(0, rec);
      }
    }
    return list;
  }

  int _countForCategory(String catId) {
    switch (catId) {
      case 'all':
        return _models.length;
      case 'custom':
        return _models.where((m) => m.isCustom).length;
      default:
        return _models.where((m) => !m.isCustom && m.category == catId).length;
    }
  }

  Future<bool> _startDownload(ModelEntryView model, {bool batch = false}) {
    setState(() => _localErrors.remove(model.id));
    return _dlMgr.startDownload(model, batch: batch);
  }

  void _cancelDownload(String modelId) {
    _dlMgr.cancelDownload(modelId);
  }

  Future<void> _deleteModel(ModelEntryView model) async {
    try {
      if (model.isCustom) {
        await ModelDownloadService.deleteCustomModel(model.id);
      } else {
        await ModelDownloadService.deleteModel(model.id);
      }
      await _refreshManifest();
    } catch (e) {
      if (!mounted) return;
      setState(() => _localErrors[model.id] = '清理失败：$e');
    }
  }

  Future<void> _importLocalWeights(ModelEntryView model) async {
    try {
      final picked = await FilePicker.pickFiles(
        dialogTitle: context.ui('选择 ${model.name} 的同名 .param 与 .bin 权重文件'),
        type: FileType.custom,
        allowedExtensions: const ['param', 'bin'],
      );
      if (picked.isEmpty) return;
      final paths = picked
          .map((f) => f.path)
          .whereType<String>()
          .where((p) => p.isNotEmpty)
          .toList();
      await ModelDownloadService.importLocalModelFiles(
        modelId: model.id,
        sourcePaths: paths,
      );
      if (!mounted) return;
      _dlMgr.clearError(model.id);
      setState(() => _localErrors.remove(model.id));
      await _refreshManifest();
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _localErrors[model.id] = e.toString().replaceFirst('Bad state: ', ''),
      );
    }
  }

  Future<void> _openCustomImportDialog() async {
    final record = await showDialog<CustomModelRecord>(
      context: context,
      builder: (_) => const _CustomModelImportDialog(),
    );
    if (record == null || !mounted) return;
    await _refreshManifest();
    if (!mounted) return;
    setState(() => _selectedCategory = 'custom');
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final installedCount = _models.where((m) => m.isInstalled).length;
    final visible = _filteredModels();
    final missingCount = visible.where(_isDownloadableBuiltIn).length;

    return Container(
      padding: const EdgeInsets.all(20),
      constraints: const BoxConstraints(maxWidth: 820, maxHeight: 720),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Clean Studio Header
          Row(
            children: [
              const LuminaHeaderIcon(icon: Icons.hub_rounded),
              const SizedBox(width: 10),
              Expanded(
                child: Row(
                  children: [
                    const UiText(
                      '模型中心',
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
                        '已装 $installedCount/${_models.length}',
                        style: TextStyle(
                          fontSize: 11,
                          fontFamily: 'Consolas',
                          fontWeight: FontWeight.w600,
                          color: isDark ? Colors.white60 : Colors.black54,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (_dlMgr.isBatchPulling)
                OutlinedButton.icon(
                  onPressed: _cancelBatchPull,
                  icon: const Icon(Icons.stop_circle_outlined, size: 16),
                  label: UiText(
                    '停止拉取 (${_dlMgr.batchPullSucceeded + _dlMgr.batchPullFailed}/${_dlMgr.batchPullTotal})',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                  ),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: LuminaColors.warnAmber,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
                )
              else if (missingCount > 0)
                FilledButton.icon(
                  onPressed: _pullAllMissingInTab,
                  icon: const Icon(Icons.cloud_download_rounded, size: 16),
                  label: UiText(
                    _selectedCategory == 'all'
                        ? '一键拉取全部 ($missingCount)'
                        : '一键拉取本类 ($missingCount)',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                  ),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                  ),
                ),
              const SizedBox(width: 6),
              FilledButton.tonalIcon(
                onPressed: _openCustomImportDialog,
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const UiText(
                  '导入自定义',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                ),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: context.ui(_showHistogram ? '收起能力直方图' : '展开能力直方图'),
                onPressed: () =>
                    setState(() => _showHistogram = !_showHistogram),
                icon: Icon(
                  Icons.bar_chart_rounded,
                  color: _showHistogram
                      ? LuminaColors.accentCyan
                      : (isDark ? Colors.white60 : Colors.black54),
                ),
              ),
              IconButton(
                tooltip: context.hud('关闭', 'Close'),
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
          if (_dlMgr.isBatchPulling) ...[
            const SizedBox(height: 10),
            MonolithSegmentedBar(
              ratio: _dlMgr.batchPullTotal > 0
                  ? (_dlMgr.batchPullSucceeded + _dlMgr.batchPullFailed) /
                        _dlMgr.batchPullTotal
                  : 0,
              label: '一键批量拉取中（关闭弹窗将自动转入后台静默下载） · ${_dlMgr.batchPullCurrentName}',
              sublabel: _dlMgr.batchPullFailed > 0
                  ? '成功 ${_dlMgr.batchPullSucceeded} · 失败 ${_dlMgr.batchPullFailed} / 共 ${_dlMgr.batchPullTotal} 组'
                  : '已成功 ${_dlMgr.batchPullSucceeded} / ${_dlMgr.batchPullTotal} 组',
              valueText:
                  '${_dlMgr.batchPullTotal > 0 ? (((_dlMgr.batchPullSucceeded + _dlMgr.batchPullFailed) / _dlMgr.batchPullTotal) * 100).round() : 0}%',
              segments: 28,
              accentColor: LuminaColors.accentTeal,
            ),
          ] else if (_dlMgr.hasActiveDownloads) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: LuminaColors.accentCyan.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: LuminaColors.accentCyan.withValues(alpha: 0.28),
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.downloading_rounded,
                    size: 14,
                    color: LuminaColors.accentCyan,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: UiText(
                      '正在后台多线程加速拉取（可直接关闭此窗口，下载完成后自动提醒）',
                      style: TextStyle(
                        fontSize: 11,
                        color: isDark ? Colors.white70 : Colors.black87,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),

          // Unified recessed category segmented bar
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Container(
              padding: const EdgeInsets.all(2.5),
              decoration: BoxDecoration(
                color: isDark ? LuminaColors.darkInset : LuminaColors.lightInset,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.07)
                      : Colors.black.withValues(alpha: 0.07),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: _categories.map((cat) {
                  final (id, label, icon) = cat;
                  final active = _selectedCategory == id;
                  final count = _countForCategory(id);
                  return InkWell(
                    onTap: () => setState(() => _selectedCategory = id),
                    borderRadius: BorderRadius.circular(6.5),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 140),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: active
                            ? (isDark ? const Color(0xFF262B36) : Colors.white)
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
                                : (isDark ? Colors.white54 : Colors.black45),
                          ),
                          const SizedBox(width: 5),
                          UiText(
                            label,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight:
                                  active ? FontWeight.w700 : FontWeight.w500,
                              color: active
                                  ? (isDark ? Colors.white : Colors.black87)
                                  : (isDark ? Colors.white60 : Colors.black54),
                            ),
                          ),
                          const SizedBox(width: 4),
                          UiText(
                            '$count',
                            style: TextStyle(
                              fontSize: 10,
                              fontFamily: 'Consolas',
                              fontWeight: FontWeight.w600,
                              color: active
                                  ? (isDark ? Colors.white70 : Colors.black54)
                                  : (isDark ? Colors.white38 : Colors.black38),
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
          const SizedBox(height: 10),

          // Model capability & usage histogram panel
          if (_showHistogram && visible.isNotEmpty) ...[
            _ModelCapabilityHistogramCard(
              models: visible,
              usageCounts: _usageCounts,
              mode: _histogramMode,
              onModeChanged: (m) => setState(() => _histogramMode = m),
              activeUpscaleId: widget.activeUpscaleId,
              activeInterpId: widget.activeInterpId,
              activeDemoireId: widget.activeDemoireId,
            ),
            const SizedBox(height: 10),
          ],

          // Model list
          Expanded(
            child: visible.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.extension_outlined,
                          size: 42,
                          color: isDark ? Colors.white24 : Colors.black26,
                        ),
                        const SizedBox(height: 10),
                        UiText(
                          _selectedCategory == 'custom'
                              ? '尚未导入自定义 ncnn 模型'
                              : '当前分类暂无模型',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: isDark ? Colors.white60 : Colors.black54,
                          ),
                        ),
                        if (_selectedCategory == 'custom') ...[
                          const SizedBox(height: 8),
                          FilledButton.tonalIcon(
                            onPressed: _openCustomImportDialog,
                            icon: const Icon(Icons.upload_file_rounded, size: 16),
                            label: const UiText('导入社区 .param + .bin 模型'),
                          ),
                        ],
                      ],
                    ),
                  )
                : ListView.separated(
                    itemCount: visible.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, index) {
                      final m = visible[index];
                      final isSelected =
                          m.id == widget.activeUpscaleId ||
                          m.id == widget.activeInterpId ||
                          (widget.activeDemoireId.isNotEmpty &&
                              m.id == widget.activeDemoireId);
                      final isRecommended = m.id == widget.recommendedModelId;
                      final dl = _dlMgr.progressFor(m.id);
                      final err = _localErrors[m.id] ?? _dlMgr.errorFor(m.id);
                      final profile = ModelStatsService.profileFor(m);
                      final usedCount = _usageCounts[m.id] ?? 0;

                      return MonolithSpotlightCard(
                        padding: const EdgeInsets.all(14),
                        borderRadius: 14,
                        accentColor: isRecommended
                            ? LuminaColors.accentTeal
                            : (isSelected
                                ? LuminaColors.accentCyan
                                : LuminaColors.accentViolet),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 4,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        children: [
                                          UiText(
                                            m.name,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w700,
                                              fontSize: 13.5,
                                            ),
                                          ),
                                          if (isRecommended)
                                            const _TagChip(
                                              text: '✨ 智能推荐',
                                              color: LuminaColors.accentTeal,
                                            ),
                                          _TagChip(
                                            text: formatBytes(m.sizeBytes),
                                            color: LuminaColors.accentCyan,
                                          ),
                                          if (m.nativeX3)
                                            const _TagChip(
                                              text: '原生 x2/x3/x4',
                                              color: LuminaColors.accentTeal,
                                            ),
                                          if (m.recommendedAndroid)
                                            const _TagChip(
                                              text: '安卓优选',
                                              color: LuminaColors.accentViolet,
                                            ),
                                          if (m.isCustom)
                                            const _TagChip(
                                              text: '自定义',
                                              color: LuminaColors.warnAmber,
                                            ),
                                          if (m.id == 'anime4k-v4')
                                            const _TagChip(
                                              text: '内置零权重',
                                              color: LuminaColors.accentCyan,
                                            )
                                          else if (m.isInstalled)
                                            const _TagChip(
                                              text: '已就绪',
                                              color: LuminaColors.safeGreen,
                                            ),
                                        ],
                                      ),
                                      const SizedBox(height: 5),
                                      UiText(
                                        m.description,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: isDark
                                              ? Colors.white60
                                              : Colors.black54,
                                        ),
                                      ),
                                      const SizedBox(height: 6),
                                      Wrap(
                                        spacing: 5,
                                        runSpacing: 4,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        children: [
                                          ...profile.suitabilityTags.map(
                                            (t) => _TagChip(
                                              text: t,
                                              color: isDark
                                                  ? Colors.white60
                                                  : Colors.black54,
                                            ),
                                          ),
                                          _TagChip(
                                            text: '已用 $usedCount 次',
                                            color: usedCount > 0
                                                ? LuminaColors.accentViolet
                                                : (isDark
                                                    ? Colors.white38
                                                    : Colors.black38),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 7),
                                      _MiniCapabilityBars(profile: profile),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 12),
                                if (dl != null)
                                  OutlinedButton.icon(
                                    onPressed: () => _cancelDownload(m.id),
                                    icon: const Icon(
                                      Icons.close_rounded,
                                      size: 15,
                                    ),
                                    label: const UiText('取消'),
                                    style: OutlinedButton.styleFrom(
                                      foregroundColor: LuminaColors.warnAmber,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 8,
                                      ),
                                    ),
                                  )
                                else if (m.isInstalled)
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      FilledButton.tonal(
                                        onPressed: () {
                                          widget.onSelectModel(m);
                                          Navigator.of(context).pop();
                                        },
                                        child: UiText(
                                          m.category == 'demoire'
                                              ? (isSelected ? '取消预处理' : '启用预处理')
                                              : m.category == 'face_restore'
                                                  ? (isSelected ? '关闭人像修复' : '启用人像修复')
                                                  : (isSelected ? '当前使用' : '切换使用'),
                                        ),
                                      ),
                                      if (m.id != 'anime4k-v4') ...[
                                        const SizedBox(width: 4),
                                        IconButton(
                                          tooltip: context.ui(m.isCustom
                                              ? '移除此自定义模型'
                                              : '清理此模型缓存'),
                                          onPressed: () => _deleteModel(m),
                                          icon: Icon(
                                            Icons.delete_outline_rounded,
                                            size: 18,
                                            color: isDark
                                                ? Colors.white54
                                                : Colors.black54,
                                          ),
                                        ),
                                      ],
                                    ],
                                  )
                                else if (m.id == 'esdnet-uhdm-demoire')
                                  FilledButton.tonalIcon(
                                    onPressed: () => _importLocalWeights(m),
                                    icon: const Icon(
                                      Icons.folder_open_rounded,
                                      size: 16,
                                    ),
                                    label: const UiText('导入权重'),
                                  )
                                else
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      IconButton(
                                        tooltip: context.ui('本地导入 .param / .bin'),
                                        onPressed: () =>
                                            _importLocalWeights(m),
                                        icon: Icon(
                                          Icons.folder_open_rounded,
                                          size: 18,
                                          color: isDark
                                              ? Colors.white60
                                              : Colors.black54,
                                        ),
                                      ),
                                      FilledButton.icon(
                                        onPressed: () => _startDownload(m),
                                        icon: const Icon(
                                          Icons.download_rounded,
                                          size: 16,
                                        ),
                                        label: const UiText('拉取'),
                                      ),
                                    ],
                                  ),
                              ],
                            ),
                            if (dl != null) ...[
                              const SizedBox(height: 10),
                              MonolithSegmentedBar(
                                ratio: dl.fraction,
                                label: dl.stageLabel,
                                sublabel: dl.speedLabel,
                                valueText: '${(dl.fraction * 100).round()}%',
                                segments: 24,
                                accentColor: LuminaColors.accentCyan,
                              ),
                            ],
                            if (err != null) ...[
                              const SizedBox(height: 8),
                              UiText(
                                err,
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: LuminaColors.dangerRed,
                                ),
                              ),
                            ],
                          ],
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

/// Dialog for importing any third-party community ncnn `.param + .bin` model pair.
class _CustomModelImportDialog extends StatefulWidget {
  const _CustomModelImportDialog();

  @override
  State<_CustomModelImportDialog> createState() =>
      _CustomModelImportDialogState();
}

class _CustomModelImportDialogState extends State<_CustomModelImportDialog> {
  final TextEditingController _nameCtrl = TextEditingController();
  String _category = 'photo_sr';
  int _nativeScale = 4;
  List<String> _pickedPaths = const [];
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickFiles() async {
    try {
      final files = await FilePicker.pickFiles(
        dialogTitle: context.ui('同时选择同名的 .param 与 .bin 文件'),
        type: FileType.custom,
        allowedExtensions: const ['param', 'bin'],
      );
      if (!mounted || files.isEmpty) return;
      final paths = files
          .map((f) => f.path)
          .whereType<String>()
          .where((p) => p.isNotEmpty)
          .toList();
      setState(() {
        _pickedPaths = paths;
        _error = null;
        if (_nameCtrl.text.trim().isEmpty && paths.isNotEmpty) {
          final fname = paths.first.split(Platform.pathSeparator).last;
          final dot = fname.lastIndexOf('.');
          final stem = dot > 0 ? fname.substring(0, dot) : fname;
          _nameCtrl.text = stem;
          final lower = stem.toLowerCase();
          if (lower.contains('1x') ||
              lower.contains('x1') ||
              lower.contains('esdnet') ||
              lower.contains('moire')) {
            _nativeScale = 1;
            _category = 'demoire';
          } else if (lower.contains('2x') || lower.contains('x2')) {
            _nativeScale = 2;
          } else if (lower.contains('3x') || lower.contains('x3')) {
            _nativeScale = 3;
          }
          if (_category != 'demoire' &&
              (lower.contains('anime') ||
                  lower.contains('cugan') ||
                  lower.contains('waifu'))) {
            _category = 'anime_sr';
          }
        }
        if (_category == 'demoire') {
          _nativeScale = 1;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '选择文件失败：$e');
    }
  }

  Future<void> _submit() async {
    if (_pickedPaths.length < 2) {
      setState(() => _error = '请同时选择同名的 .param 与 .bin 成对文件');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final rec = await ModelDownloadService.registerCustomModel(
        displayName: _nameCtrl.text,
        category: _category,
        nativeScale: _nativeScale,
        sourcePaths: _pickedPaths,
      );
      if (!mounted) return;
      Navigator.of(context).pop(rec);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = e.toString().replaceFirst('Bad state: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Dialog(
      backgroundColor: Colors.transparent,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: GlassPanel(
          enableBlur: true,
          borderRadius: 20,
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.extension_rounded,
                    color: LuminaColors.accentCyan,
                  ),
                  const SizedBox(width: 8),
                  const Expanded(child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: UiText(
                    '导入自定义 ncnn 模型',
                    style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800),
                  ))),
                  IconButton(
                    onPressed: _saving ? null : () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _saving ? null : _pickFiles,
                icon: const Icon(Icons.folder_open_rounded, size: 17),
                label: UiText(
                  _pickedPaths.isEmpty
                      ? '选择成对的 .param 与 .bin 文件'
                      : '已选 ${_pickedPaths.length} 个文件（点击重选）',
                ),
              ),
              if (_pickedPaths.isNotEmpty) ...[
                const SizedBox(height: 6),
                UiText(
                  _pickedPaths
                      .map((p) => p.split(Platform.pathSeparator).last)
                      .join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontFamily: 'Consolas',
                    color: isDark ? Colors.white60 : Colors.black54,
                  ),
                ),
              ],
              const SizedBox(height: 12),
              TextField(
                controller: _nameCtrl,
                decoration: InputDecoration(
                  labelText: context.ui('模型显示名称'),
                  hintText: context.ui('例如：4x-MyCustomESRGAN'),
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      isExpanded: true,
                      key: ValueKey(_category),
                      initialValue: _category,
                      decoration: InputDecoration(
                        labelText: context.ui('适用场景分类'),
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                      items: const [
                        DropdownMenuItem(value: 'photo_sr', child: UiText('实拍写实')),
                        DropdownMenuItem(value: 'anime_sr', child: UiText('动漫插画')),
                        DropdownMenuItem(value: 'demoire', child: FittedBox(fit: BoxFit.scaleDown, child: UiText('1× 去摩尔纹'))),
                        DropdownMenuItem(
                          value: 'rife_interp',
                          child: UiText('光流补帧'),
                        ),
                      ],
                      onChanged: (v) {
                        if (v != null) {
                          setState(() {
                            _category = v;
                            if (v == 'demoire') {
                              _nativeScale = 1;
                            } else if (_nativeScale == 1) {
                              _nativeScale = v == 'rife_interp' ? 2 : 4;
                            }
                          });
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 10),
                  SizedBox(
                    width: 120,
                    child: DropdownButtonFormField<int>(
                      isExpanded: true,
                      key: ValueKey('$_category:$_nativeScale'),
                      initialValue: _nativeScale,
                      decoration: InputDecoration(
                        labelText: context.ui('原生倍率'),
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                      items: [
                        for (final scale in _category == 'demoire'
                            ? const [1]
                            : const [2, 3, 4])
                          DropdownMenuItem(
                            value: scale,
                            child: Text(context.hud('原生 ${scale}x', '$scale×')),
                          ),
                      ],
                      onChanged: (v) {
                        if (v != null) {
                          setState(() => _nativeScale = v);
                        }
                      },
                    ),
                  ),
                ],
              ),
              if (_error != null) ...[
                const SizedBox(height: 10),
                UiText(
                  _error!,
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: LuminaColors.dangerRed,
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _saving ? null : () => Navigator.of(context).pop(),
                    child: const UiText('取消'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _saving ? null : _submit,
                    child: UiText(_saving ? '校验导入中…' : '校验并导入'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ModelCapabilityHistogramCard extends StatelessWidget {
  const _ModelCapabilityHistogramCard({
    required this.models,
    required this.usageCounts,
    required this.mode,
    required this.onModeChanged,
    required this.activeUpscaleId,
    required this.activeInterpId,
    this.activeDemoireId = '',
  });

  final List<ModelEntryView> models;
  final Map<String, int> usageCounts;
  final int mode; // 0 = capability grouped histogram, 1 = usage ranking histogram
  final ValueChanged<int> onModeChanged;
  final String activeUpscaleId;
  final String activeInterpId;
  final String activeDemoireId;

  String _shortName(BuildContext context, ModelEntryView m) {
    final base = context.ui(m.name).split(' (').first.trim();
    if (base.length <= 12) return base;
    return '${base.substring(0, 11)}…';
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final totalUses = usageCounts.values.fold<int>(0, (s, v) => s + v);
    final ordered = List<ModelEntryView>.of(models);
    if (mode == 1) {
      ordered.sort((a, b) {
        final ua = usageCounts[a.id] ?? 0;
        final ub = usageCounts[b.id] ?? 0;
        if (ub != ua) return ub.compareTo(ua);
        return ModelStatsService.profileFor(b)
            .overallScore
            .compareTo(ModelStatsService.profileFor(a).overallScore);
      });
    }
    final maxUsage = math.max(
      1,
      ordered.fold<int>(0, (mx, m) => math.max(mx, usageCounts[m.id] ?? 0)),
    );

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: isDark
            ? Colors.white.withValues(alpha: 0.035)
            : Colors.black.withValues(alpha: 0.03),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isDark
              ? Colors.white.withValues(alpha: 0.10)
              : Colors.black.withValues(alpha: 0.08),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.bar_chart_rounded,
                size: 15,
                color: LuminaColors.accentCyan,
              ),
              const SizedBox(width: 6),
              const UiText(
                '模型能力与使用直方图',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
              ),
              const SizedBox(width: 8),
              _TagChip(
                text: '累计调用 $totalUses 次',
                color: LuminaColors.accentViolet,
              ),
              const Spacer(),
              if (mode == 0) ...[
                const _LegendDot(label: '细节', color: LuminaColors.accentCyan),
                const SizedBox(width: 8),
                const _LegendDot(label: '速度', color: LuminaColors.safeGreen),
                const SizedBox(width: 8),
                const _LegendDot(label: '省显存', color: LuminaColors.accentViolet),
                const SizedBox(width: 10),
              ],
              _HistogramModePill(
                label: '能力对比',
                active: mode == 0,
                onTap: () => onModeChanged(0),
              ),
              const SizedBox(width: 4),
              _HistogramModePill(
                label: '使用次数',
                active: mode == 1,
                onTap: () => onModeChanged(1),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 106,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: ordered.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, idx) {
                final m = ordered[idx];
                final prof = ModelStatsService.profileFor(m);
                final uses = usageCounts[m.id] ?? 0;
                final active =
                    m.id == activeUpscaleId ||
                    m.id == activeInterpId ||
                    (activeDemoireId.isNotEmpty && m.id == activeDemoireId);
                final tooltip =
                    '${m.name}\n细节 ${prof.detailScore} · 速度 ${prof.speedScore} · 省显存 ${prof.vramFriendlyScore}\n适用：${prof.suitabilityTags.join(' / ')}\n已使用：$uses 次';

                return UiTooltip(
                  message: tooltip,
                  child: Container(
                    width: 78,
                    padding: const EdgeInsets.fromLTRB(6, 6, 6, 5),
                    decoration: BoxDecoration(
                      color: active
                          ? LuminaColors.accentCyan.withValues(alpha: 0.12)
                          : (isDark
                              ? Colors.white.withValues(alpha: 0.025)
                              : Colors.black.withValues(alpha: 0.025)),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: active
                            ? LuminaColors.accentCyan.withValues(alpha: 0.55)
                            : Colors.transparent,
                      ),
                    ),
                    child: Column(
                      children: [
                        Expanded(
                          child: mode == 0
                              ? Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    _VerticalBar(
                                      ratio: prof.detailScore / 100.0,
                                      color: LuminaColors.accentCyan,
                                      width: 11,
                                    ),
                                    const SizedBox(width: 4),
                                    _VerticalBar(
                                      ratio: prof.speedScore / 100.0,
                                      color: LuminaColors.safeGreen,
                                      width: 11,
                                    ),
                                    const SizedBox(width: 4),
                                    _VerticalBar(
                                      ratio: prof.vramFriendlyScore / 100.0,
                                      color: LuminaColors.accentViolet,
                                      width: 11,
                                    ),
                                  ],
                                )
                              : Column(
                                  mainAxisAlignment: MainAxisAlignment.end,
                                  children: [
                                    UiText(
                                      '$uses',
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontFamily: 'Consolas',
                                        fontWeight: FontWeight.w800,
                                        color: uses > 0
                                            ? LuminaColors.accentCyan
                                            : (isDark
                                                ? Colors.white38
                                                : Colors.black38),
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Expanded(
                                      child: Align(
                                        alignment: Alignment.bottomCenter,
                                        child: _VerticalBar(
                                          ratio: uses == 0
                                              ? 0.06
                                              : (uses / maxUsage).clamp(0.14, 1.0),
                                          color: uses > 0
                                              ? LuminaColors.accentViolet
                                              : (isDark
                                                  ? Colors.white24
                                                  : Colors.black26),
                                          width: 24,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                        ),
                        const SizedBox(height: 5),
                        UiText(
                          _shortName(context, m),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight:
                                active ? FontWeight.w800 : FontWeight.w600,
                            color: active
                                ? LuminaColors.accentCyan
                                : (isDark ? Colors.white70 : Colors.black87),
                          ),
                        ),
                        UiText(
                          prof.suitabilityTags.first,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 8.5,
                            color: isDark ? Colors.white38 : Colors.black45,
                          ),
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

class _VerticalBar extends StatelessWidget {
  const _VerticalBar({
    required this.ratio,
    required this.color,
    required this.width,
  });

  final double ratio;
  final Color color;
  final double width;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxH = constraints.maxHeight.isFinite ? constraints.maxHeight : 56.0;
        final h = math.max(4.0, maxH * ratio.clamp(0.0, 1.0));
        return AnimatedContainer(
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic,
          width: width,
          height: h,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [color, color.withValues(alpha: 0.45)],
            ),
            borderRadius: const BorderRadius.vertical(top: Radius.circular(4)),
          ),
        );
      },
    );
  }
}

class _LegendDot extends StatelessWidget {
  const _LegendDot({required this.label, required this.color});
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 4),
        UiText(
          label,
          style: TextStyle(
            fontSize: 10,
            color: isDark ? Colors.white60 : Colors.black54,
          ),
        ),
      ],
    );
  }
}

class _HistogramModePill extends StatelessWidget {
  const _HistogramModePill({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
        decoration: BoxDecoration(
          color: active
              ? LuminaColors.accentCyan.withValues(alpha: 0.20)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active
                ? LuminaColors.accentCyan.withValues(alpha: 0.6)
                : (isDark ? Colors.white12 : Colors.black12),
          ),
        ),
        child: UiText(
          label,
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: active ? FontWeight.w800 : FontWeight.w600,
            color: active
                ? LuminaColors.accentCyan
                : (isDark ? Colors.white60 : Colors.black54),
          ),
        ),
      ),
    );
  }
}

class _MiniCapabilityBars extends StatelessWidget {
  const _MiniCapabilityBars({required this.profile});
  final ModelCapabilityProfile profile;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: _MiniMetricBar(
            label: '细节',
            score: profile.detailScore,
            color: LuminaColors.accentCyan,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _MiniMetricBar(
            label: '速度',
            score: profile.speedScore,
            color: LuminaColors.safeGreen,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _MiniMetricBar(
            label: '显存友好',
            score: profile.vramFriendlyScore,
            color: LuminaColors.accentViolet,
          ),
        ),
      ],
    );
  }
}

class _MiniMetricBar extends StatelessWidget {
  const _MiniMetricBar({
    required this.label,
    required this.score,
    required this.color,
  });

  final String label;
  final int score;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            UiText(
              label,
              style: TextStyle(
                fontSize: 9.5,
                color: isDark ? Colors.white54 : Colors.black54,
              ),
            ),
            const Spacer(),
            UiText(
              '$score',
              style: TextStyle(
                fontSize: 9.5,
                fontFamily: 'Consolas',
                fontWeight: FontWeight.w700,
                color: color,
              ),
            ),
          ],
        ),
        const SizedBox(height: 2.5),
        ClipRRect(
          borderRadius: BorderRadius.circular(99),
          child: LinearProgressIndicator(
            value: score / 100.0,
            minHeight: 4.5,
            backgroundColor: isDark
                ? Colors.white.withValues(alpha: 0.08)
                : Colors.black.withValues(alpha: 0.08),
            valueColor: AlwaysStoppedAnimation<Color>(color),
          ),
        ),
      ],
    );
  }
}

class _TagChip extends StatelessWidget {
  const _TagChip({required this.text, required this.color});
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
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
