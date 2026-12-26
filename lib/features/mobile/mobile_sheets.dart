import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/media_models.dart';
import '../../core/services/android_media_bridge.dart';
import '../../core/services/device_diagnostics_service.dart';
import '../../core/services/history_service.dart';
import '../../core/services/lumina_service.dart';
import '../../core/theme/lumina_theme.dart';
import 'mobile_palette.dart';

/// Unified-layer native mobile Device Hardware Diagnostics sheet.
/// Replaces the desktop dark-glass `DeviceSelfCheckDialog` on Android.
Future<void> showMobileDiagnosticsSheet({
  required BuildContext context,
  required LuminaEngineService engineService,
  required List<ModelEntryView> cachedModels,
}) {
  final p = MobilePalette.of(context);
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: p.canvas,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (_) => _MobileDiagnosticsBody(
      engineService: engineService,
      cachedModels: cachedModels,
    ),
  );
}

class _MobileDiagnosticsBody extends StatefulWidget {
  const _MobileDiagnosticsBody({
    required this.engineService,
    required this.cachedModels,
  });

  final LuminaEngineService engineService;
  final List<ModelEntryView> cachedModels;

  @override
  State<_MobileDiagnosticsBody> createState() => _MobileDiagnosticsBodyState();
}

class _MobileDiagnosticsBodyState extends State<_MobileDiagnosticsBody> {
  DeviceDiagnosticsReport? _report;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_run());
  }

  Future<void> _run() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final r = await DeviceDiagnosticsService.runSelfCheck(
        engineService: widget.engineService,
        cachedModels: widget.cachedModels,
      );
      if (!mounted) return;
      setState(() {
        _report = r;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Color _sevColor(MobilePalette p, CheckSeverity s) {
    return switch (s) {
      CheckSeverity.ready => p.success,
      CheckSeverity.warning => p.warning,
      CheckSeverity.missing => p.danger,
    };
  }

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return SafeArea(
      top: false,
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.84,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 10, 18, 16),
          child: Column(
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
              Row(
                children: [
                  const Expanded(
                    child: MobileCardTitle(
                      '设备硬件自检',
                      subtitle: 'Vulkan GPU · MediaCodec · 内存与本地模型',
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(Icons.close_rounded, color: p.textSecondary),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Expanded(
                child: _loading
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            CircularProgressIndicator(color: p.accent),
                            const SizedBox(height: 12),
                            Text(
                              '正在检测本机 Vulkan 与编解码硬件…',
                              style: TextStyle(
                                fontSize: 13.5,
                                color: p.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      )
                    : _error != null
                        ? Center(
                            child: Text(
                              '检测失败：$_error',
                              style: TextStyle(color: p.danger),
                            ),
                          )
                        : _buildReport(p, _report!),
              ),
              if (_report != null) ...[
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: MobileSecondaryButton(
                        label: '重新检测',
                        icon: Icons.refresh_rounded,
                        onPressed: _run,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: MobileSecondaryButton(
                        label: '复制报告',
                        icon: Icons.copy_rounded,
                        onPressed: () async {
                          await Clipboard.setData(
                            ClipboardData(text: _report!.toPlainTextReport()),
                          );
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('已复制设备诊断报告')),
                            );
                          }
                        },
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
  }

  Widget _buildReport(MobilePalette p, DeviceDiagnosticsReport r) {
    return ListView(
      children: [
        MobileCard(
          radius: 20,
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '硬件概览',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                  color: p.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              _kv(p, '图形芯片', r.gpuSummaryText),
              _kv(p, '处理器', '${r.cpuName} (${r.cpuCores} 核)'),
              _kv(
                p,
                '可用内存',
                '${formatBytes(r.ramFreeBytes)} / ${formatBytes(r.ramTotalBytes)}',
              ),
              _kv(
                p,
                '硬件编码',
                r.hardwareEncoders.isEmpty
                    ? '系统软件编码回退'
                    : r.hardwareEncoders.join(' · '),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        MobileCard(
          radius: 20,
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '核心管线状态',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                  color: p.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              for (final line in r.engineLines)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        margin: const EdgeInsets.only(top: 6),
                        decoration: BoxDecoration(
                          color: _sevColor(p, line.severity),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              line.label,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                color: p.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              line.statusText,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: _sevColor(p, line.severity),
                              ),
                            ),
                            if (line.detail != null && line.detail!.isNotEmpty) ...[
                              const SizedBox(height: 3),
                              Text(
                                line.detail!,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  height: 1.45,
                                  color: p.textSecondary,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        MobileCard(
          radius: 20,
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '功能就绪度 (${r.readyFeatureCount}/${r.features.length})',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                  color: p.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              for (final f in r.features)
                Padding(
                  padding: const EdgeInsets.only(bottom: 9),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              f.name,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: p.textPrimary,
                              ),
                            ),
                            Text(
                              f.detail,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                height: 1.4,
                                color: p.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: _sevColor(p, f.severity).withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          f.statusText,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: _sevColor(p, f.severity),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _kv(MobilePalette p, String k, String v) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Text(
              k,
              style: TextStyle(fontSize: 12.5, color: p.textSecondary),
            ),
          ),
          Expanded(
            child: Text(
              v,
              textAlign: TextAlign.end,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: p.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Unified-layer native mobile History bottom sheet.
Future<void> showMobileHistorySheet({
  required BuildContext context,
  required Future<void> Function(String sourcePath) onRequeuePath,
}) {
  final p = MobilePalette.of(context);
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: p.canvas,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (_) => _MobileHistoryBody(onRequeuePath: onRequeuePath),
  );
}

class _MobileHistoryBody extends StatefulWidget {
  const _MobileHistoryBody({required this.onRequeuePath});
  final Future<void> Function(String sourcePath) onRequeuePath;

  @override
  State<_MobileHistoryBody> createState() => _MobileHistoryBodyState();
}

class _MobileHistoryBodyState extends State<_MobileHistoryBody> {
  List<HistoryRecord> _records = const [];
  bool _loading = true;
  String _filter = 'all';

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final list = await HistoryService.loadHistory().catchError(
      (_) => <HistoryRecord>[],
    );
    if (!mounted) return;
    setState(() {
      _records = list;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    final visible = switch (_filter) {
      'image' => _records.where((r) => !r.isVideo && !r.isAudio).toList(),
      'video' => _records.where((r) => r.isVideo).toList(),
      _ => _records,
    };

    return SafeArea(
      top: false,
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.80,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 10, 18, 16),
          child: Column(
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
              Row(
                children: [
                  Expanded(
                    child: MobileCardTitle(
                      '处理历史',
                      subtitle: '共 ${_records.length} 条记录',
                    ),
                  ),
                  if (_records.isNotEmpty)
                    TextButton(
                      onPressed: () async {
                        await HistoryService.clearAll();
                        await _load();
                      },
                      style: TextButton.styleFrom(
                        foregroundColor: p.textSecondary,
                      ),
                      child: const Text('清空'),
                    ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: Icon(Icons.close_rounded, color: p.textSecondary),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              MobileSegmentedPill<String>(
                height: 38,
                value: _filter,
                onChanged: (v) => setState(() => _filter = v),
                options: const [
                  MobileSegmentOption('all', '全部'),
                  MobileSegmentOption('image', '图片'),
                  MobileSegmentOption('video', '视频'),
                ],
              ),
              const SizedBox(height: 12),
              Expanded(
                child: _loading
                    ? Center(child: CircularProgressIndicator(color: p.accent))
                    : visible.isEmpty
                        ? Center(
                            child: Text(
                              '暂无处理历史',
                              style: TextStyle(
                                fontSize: 14,
                                color: p.textSecondary,
                              ),
                            ),
                          )
                        : ListView.separated(
                            itemCount: visible.length,
                            separatorBuilder: (_, _) =>
                                const SizedBox(height: 9),
                            itemBuilder: (_, idx) {
                              final r = visible[idx];
                              return MobileCard(
                                radius: 18,
                                padding: const EdgeInsets.all(13),
                                child: Row(
                                  children: [
                                    Container(
                                      width: 40,
                                      height: 40,
                                      decoration: BoxDecoration(
                                        color: r.isCompleted
                                            ? p.accentSoft
                                            : p.dangerSoft,
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                      child: Icon(
                                        r.isVideo
                                            ? Icons.movie_outlined
                                            : Icons.image_outlined,
                                        size: 20,
                                        color: r.isCompleted
                                            ? p.accent
                                            : p.danger,
                                      ),
                                    ),
                                    const SizedBox(width: 11),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            r.fileName,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w700,
                                              color: p.textPrimary,
                                            ),
                                          ),
                                          const SizedBox(height: 3),
                                          Text(
                                            '${r.srcWidth}×${r.srcHeight} → ${r.dstWidth}×${r.dstHeight} · ${(r.elapsedMs / 1000.0).toStringAsFixed(1)}s',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              color: p.textSecondary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (r.outputPath != null && r.isCompleted)
                                      IconButton(
                                        tooltip: '分享',
                                        visualDensity: VisualDensity.compact,
                                        onPressed: () =>
                                            AndroidMediaBridge.openOrShareFile(
                                          r.outputPath!,
                                        ),
                                        icon: Icon(
                                          Icons.ios_share_rounded,
                                          size: 18,
                                          color: p.textPrimary,
                                        ),
                                      ),
                                    IconButton(
                                      tooltip: '再次处理',
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () async {
                                        Navigator.of(context).pop();
                                        await widget.onRequeuePath(r.sourcePath);
                                      },
                                      icon: Icon(
                                        Icons.replay_rounded,
                                        size: 19,
                                        color: p.accent,
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
