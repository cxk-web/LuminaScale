import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/models/media_models.dart';
import '../../core/services/lumina_service.dart';
import '../../core/services/model_download_service.dart';
import '../../core/theme/lumina_theme.dart';
import 'mobile_palette.dart';

/// Unified-layer native mobile Model Studio bottom sheet.
/// Matches LuminaScale's Optical Prism mobile surfaces 1:1 (replaces the desktop
/// dark-glass `ModelHubSheet` on Android).
Future<void> showMobileModelStudioSheet({
  required BuildContext context,
  required List<ModelEntryView> initialModels,
  required LuminaEngineService engineService,
  required String activeImageModelId,
  required String activeVideoModelId,
  required String activeRifeModelId,
  required ValueChanged<List<ModelEntryView>> onModelsChanged,
  required ValueChanged<ModelEntryView> onSelectModel,
}) {
  final p = MobilePalette.of(context);
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: p.canvas,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) => _MobileModelStudioBody(
      initialModels: initialModels,
      engineService: engineService,
      activeImageModelId: activeImageModelId,
      activeVideoModelId: activeVideoModelId,
      activeRifeModelId: activeRifeModelId,
      onModelsChanged: onModelsChanged,
      onSelectModel: onSelectModel,
    ),
  );
}

class _MobileModelStudioBody extends StatefulWidget {
  const _MobileModelStudioBody({
    required this.initialModels,
    required this.engineService,
    required this.activeImageModelId,
    required this.activeVideoModelId,
    required this.activeRifeModelId,
    required this.onModelsChanged,
    required this.onSelectModel,
  });

  final List<ModelEntryView> initialModels;
  final LuminaEngineService engineService;
  final String activeImageModelId;
  final String activeVideoModelId;
  final String activeRifeModelId;
  final ValueChanged<List<ModelEntryView>> onModelsChanged;
  final ValueChanged<ModelEntryView> onSelectModel;

  @override
  State<_MobileModelStudioBody> createState() => _MobileModelStudioBodyState();
}

class _MobileModelStudioBodyState extends State<_MobileModelStudioBody> {
  static const _starterIds = <String>{
    'realesr-general-wdn-v3',
    'upscayl-lite-4x',
    'realesr-animevideov3',
    'realcugan-se',
    'rife-v4.25-lite',
  };

  static const _androidCategories = <String>{
    'photo_sr',
    'anime_sr',
    'rife_interp',
    'demoire',
  };

  static const _filters = <(String id, String label)>[
    ('all', '全部'),
    ('installed', '已就绪'),
    ('photo_sr', '实拍超分'),
    ('anime_sr', '动漫插画'),
    ('rife_interp', '光流补帧'),
    ('demoire', '去摩尔纹'),
  ];

  late List<ModelEntryView> _models = widget.initialModels;
  String _filter = 'all';
  StreamSubscription<ModelDownloadEvent>? _sub;

  @override
  void initState() {
    super.initState();
    _sub = ModelDownloadManager.instance.events.listen((ev) {
      if (!mounted) return;
      if (ev.succeeded) {
        unawaited(_reloadManifest());
      }
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _reloadManifest() async {
    final fresh = await widget.engineService.loadModelManifest().catchError(
          (_) => _models,
        );
    if (!mounted) return;
    setState(() => _models = fresh);
    widget.onModelsChanged(fresh);
  }

  List<ModelEntryView> get _androidModels {
    return _models.where((m) {
      if (!_androidCategories.contains(m.category)) return false;
      // Hide desktop-only ONNX models on Android.
      if (m.id.toLowerCase().contains('onnx')) return false;
      return true;
    }).toList();
  }

  List<ModelEntryView> get _filteredModels {
    final base = _androidModels;
    final list = switch (_filter) {
      'installed' => base.where((m) => m.isInstalled).toList(),
      'all' => base,
      _ => base.where((m) => m.category == _filter).toList(),
    };
    list.sort((a, b) {
      final aStarter = _starterIds.contains(a.id) ? 0 : 1;
      final bStarter = _starterIds.contains(b.id) ? 0 : 1;
      if (aStarter != bStarter) return aStarter.compareTo(bStarter);
      if (a.isInstalled != b.isInstalled) return a.isInstalled ? -1 : 1;
      if (a.recommendedAndroid != b.recommendedAndroid) {
        return a.recommendedAndroid ? -1 : 1;
      }
      return a.sizeBytes.compareTo(b.sizeBytes);
    });
    return list;
  }

  bool _isActive(ModelEntryView m) {
    if (m.category == 'rife_interp') return m.id == widget.activeRifeModelId;
    return m.id == widget.activeImageModelId || m.id == widget.activeVideoModelId;
  }

  String _categoryLabel(String cat) {
    return switch (cat) {
      'photo_sr' => '实拍超分',
      'anime_sr' => '动漫插画',
      'rife_interp' => '光流补帧',
      'demoire' => 'AI 去摩尔纹',
      _ => '模型',
    };
  }

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    final allAndroid = _androidModels;
    final installedCount = allAndroid.where((m) => m.isInstalled).length;
    final visible = _filteredModels;

    return SafeArea(
      top: false,
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.88,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: 10),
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
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 10, 8),
              child: Row(
                children: [
                  Expanded(
                    child: MobileCardTitle(
                      '模型工坊',
                      subtitle: '已就绪 $installedCount / ${allAndroid.length} · 支持离线推理与按需扩展',
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(Icons.close_rounded, color: p.textSecondary),
                  ),
                ],
              ),
            ),
            SizedBox(
              height: 40,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 18),
                itemCount: _filters.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (_, idx) {
                  final f = _filters[idx];
                  final selected = f.$1 == _filter;
                  return GestureDetector(
                    onTap: () => setState(() => _filter = f.$1),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      alignment: Alignment.center,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      decoration: BoxDecoration(
                        color: selected ? p.active : p.card,
                        borderRadius: BorderRadius.circular(99),
                        border: Border.all(
                          color: selected ? p.active : p.cardBorder,
                          width: 1,
                        ),
                      ),
                      child: Text(
                        f.$2,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w500,
                          color: selected ? p.onActive : p.textSecondary,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 10),
            Expanded(
              child: ListenableBuilder(
                listenable: ModelDownloadManager.instance,
                builder: (_, _) {
                  final mgr = ModelDownloadManager.instance;
                  final missingInView = visible
                      .where((m) => !m.isInstalled)
                      .toList(growable: false);
                  final missingTotalBytes = missingInView.fold<int>(
                    0,
                    (sum, m) => sum + m.sizeBytes,
                  );

                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (mgr.isBatchPulling)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(18, 0, 18, 10),
                          child: MobileCard(
                            radius: 18,
                            padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Row(
                                  children: [
                                    SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2.2,
                                        color: p.accent,
                                      ),
                                    ),
                                    const SizedBox(width: 9),
                                    Expanded(
                                      child: Text(
                                        '一键拉取中 (${mgr.batchPullSucceeded + mgr.batchPullFailed}/${mgr.batchPullTotal}) · ${mgr.batchPullCurrentName}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w700,
                                          color: p.textPrimary,
                                        ),
                                      ),
                                    ),
                                    TextButton(
                                      onPressed: mgr.cancelBatchPull,
                                      style: TextButton.styleFrom(
                                        foregroundColor: p.danger,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                        ),
                                        minimumSize: const Size(0, 30),
                                      ),
                                      child: const Text(
                                        '停止',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(99),
                                  child: LinearProgressIndicator(
                                    value: mgr.batchPullTotal > 0
                                        ? ((mgr.batchPullSucceeded +
                                                    mgr.batchPullFailed +
                                                    mgr.aggregateFraction) /
                                                mgr.batchPullTotal)
                                            .clamp(0.03, 1.0)
                                        : null,
                                    minHeight: 5,
                                    backgroundColor: p.track,
                                    valueColor:
                                        AlwaysStoppedAnimation<Color>(p.accent),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      else if (missingInView.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(18, 0, 18, 10),
                          child: Container(
                            padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
                            decoration: BoxDecoration(
                              color: p.accentSoft,
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(
                                color: p.accent.withValues(alpha: 0.28),
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.cloud_download_outlined,
                                  size: 20,
                                  color: p.accent,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _filter == 'all'
                                            ? '可补充 ${missingInView.length} 个云端模型'
                                            : '本类可补充 ${missingInView.length} 个模型',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w700,
                                          color: p.textPrimary,
                                        ),
                                      ),
                                      Text(
                                        '约 ${formatBytes(missingTotalBytes)} · 多镜像自动测速并发拉取',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: p.textSecondary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                GestureDetector(
                                  onTap: () => unawaited(
                                    mgr.pullAllMissing(missingInView),
                                  ),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 13,
                                      vertical: 8,
                                    ),
                                    decoration: BoxDecoration(
                                      gradient: p.prismGradient,
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Text(
                                      _filter == 'all' ? '一键拉取全部' : '一键拉取本类',
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                        color: Colors.white,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      Expanded(
                        child: visible.isEmpty
                            ? Center(
                                child: Text(
                                  '该分类暂无可用模型',
                                  style: TextStyle(
                                    fontSize: 14,
                                    color: p.textSecondary,
                                  ),
                                ),
                              )
                            : ListView.separated(
                                padding: const EdgeInsets.fromLTRB(
                                  18,
                                  2,
                                  18,
                                  22,
                                ),
                                itemCount: visible.length,
                                separatorBuilder: (_, _) =>
                                    const SizedBox(height: 10),
                                itemBuilder: (_, idx) =>
                                    _buildModelCard(p, visible[idx]),
                              ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildModelCard(MobilePalette p, ModelEntryView m) {
    final mgr = ModelDownloadManager.instance;
    final downloading = mgr.isDownloading(m.id);
    final prog = mgr.progressFor(m.id);
    final err = mgr.errorFor(m.id);
    final isStarter = _starterIds.contains(m.id);
    final active = m.isInstalled && _isActive(m);
    final canSelect = m.category == 'photo_sr' ||
        m.category == 'anime_sr' ||
        m.category == 'rife_interp';

    return MobileCard(
      radius: 20,
      padding: const EdgeInsets.all(15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      m.name,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: p.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        _pill(
                          text: _categoryLabel(m.category),
                          bg: p.track,
                          fg: p.textSecondary,
                        ),
                        if (isStarter)
                          _pill(
                            text: '内置离线',
                            bg: p.accentSoft,
                            fg: p.accent,
                          )
                        else if (m.isInstalled)
                          _pill(
                            text: '已下载',
                            bg: p.successSoft,
                            fg: p.success,
                          ),
                        if (m.recommendedAndroid && !isStarter)
                          _pill(
                            text: '移动端推荐',
                            bg: p.cyanSoft,
                            fg: p.cyan,
                          ),
                        _pill(
                          text: formatBytes(m.sizeBytes),
                          bg: p.track,
                          fg: p.textSecondary,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (m.isInstalled && !isStarter && !downloading)
                IconButton(
                  tooltip: '删除模型',
                  visualDensity: VisualDensity.compact,
                  onPressed: () async {
                    await ModelDownloadService.deleteModel(m.id);
                    await _reloadManifest();
                  },
                  icon: Icon(
                    Icons.delete_outline_rounded,
                    size: 19,
                    color: p.textSecondary,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 9),
          Text(
            m.description,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              height: 1.45,
              color: p.textSecondary,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              _metricBar(p, '画质', m.qualityStars / 5.0),
              const SizedBox(width: 14),
              _metricBar(p, '速度', m.speedStars / 5.0),
            ],
          ),
          if (downloading && prog != null) ...[
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(99),
              child: LinearProgressIndicator(
                value: prog.fraction.clamp(0.02, 1.0),
                minHeight: 5,
                backgroundColor: p.track,
                valueColor: AlwaysStoppedAnimation<Color>(p.accent),
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${prog.stageLabel} · ${(prog.fraction * 100).round()}%',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: p.textSecondary),
                  ),
                ),
                TextButton(
                  onPressed: () => mgr.cancelDownload(m.id),
                  style: TextButton.styleFrom(
                    foregroundColor: p.danger,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 28),
                  ),
                  child: const Text(
                    '取消',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ] else ...[
            if (err != null && err.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '下载失败：$err',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: p.danger),
              ),
            ],
            const SizedBox(height: 12),
            if (m.isInstalled)
              Row(
                children: [
                  Expanded(
                    child: active
                        ? Container(
                            height: 38,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: p.accentSoft,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: p.accent, width: 1.2),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.check_circle_rounded,
                                  size: 16,
                                  color: p.accent,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  '当前使用中',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                    color: p.accent,
                                  ),
                                ),
                              ],
                            ),
                          )
                        : canSelect
                            ? SizedBox(
                                height: 38,
                                child: ElevatedButton(
                                  onPressed: () {
                                    widget.onSelectModel(m);
                                    Navigator.of(context).pop();
                                  },
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: p.active,
                                    foregroundColor: p.onActive,
                                    elevation: 0,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                  ),
                                  child: const Text(
                                    '立即选用',
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              )
                            : Container(
                                height: 38,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: p.track,
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Text(
                                  '已就绪（去摩尔纹自动调用）',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: p.textSecondary,
                                  ),
                                ),
                              ),
                  ),
                ],
              )
            else
              SizedBox(
                height: 38,
                child: OutlinedButton.icon(
                  onPressed: () {
                    mgr.clearError(m.id);
                    unawaited(mgr.startDownload(m));
                  },
                  icon: const Icon(Icons.download_rounded, size: 17),
                  label: Text(
                    err != null ? '重试下载 (${formatBytes(m.sizeBytes)})' : '下载权重 (${formatBytes(m.sizeBytes)})',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: p.accent,
                    side: BorderSide(color: p.accent.withValues(alpha: 0.45)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _pill({
    required String text,
    required Color bg,
    required Color fg,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          color: fg,
        ),
      ),
    );
  }

  Widget _metricBar(MobilePalette p, String label, double ratio) {
    return Expanded(
      child: Row(
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 11.5, color: p.textSecondary),
          ),
          const SizedBox(width: 7),
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(99),
              child: LinearProgressIndicator(
                value: ratio.clamp(0.1, 1.0),
                minHeight: 4.5,
                backgroundColor: p.track,
                valueColor: AlwaysStoppedAnimation<Color>(p.accent),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
