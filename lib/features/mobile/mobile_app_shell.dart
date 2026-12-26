import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/ffi/lumina_ncnn_ffi.dart';
import '../../core/models/media_models.dart';
import '../../core/services/android_media_bridge.dart';
import '../../core/services/app_preferences_service.dart';
import '../../core/services/history_service.dart';
import '../../core/services/lumina_service.dart';
import '../../core/theme/lumina_theme.dart';
import 'mobile_components.dart';
import 'mobile_forecast.dart';
import 'mobile_log_store.dart';
import 'mobile_model_hub_sheet.dart';
import 'mobile_palette.dart';
import 'mobile_sheets.dart';

enum _BlurFixMode { auto, fixed, off }

enum _InterpQuality { standard, fast, halfFlow }

enum _ExportQuality { low, medium, high, ultra }

/// Dedicated ALH-Pro-inspired Android mobile experience:
/// 4 focused single-purpose tabs (图片放大 / 视频补帧 / 视频超分 / 设置),
/// monochrome card hierarchy, floating frosted bottom capsule, and built-in
/// offline Vulkan ncnn + MediaCodec hardware acceleration.
class MobileAppShell extends StatefulWidget {
  const MobileAppShell({
    super.key,
    required this.initialPrefs,
    required this.onThemeModeChanged,
  });

  final AppPreferences initialPrefs;
  final ValueChanged<String> onThemeModeChanged;

  @override
  State<MobileAppShell> createState() => _MobileAppShellState();
}

class _MobileAppShellState extends State<MobileAppShell>
    with WidgetsBindingObserver {
  final LuminaEngineService _service = LuminaEngineService();
  final AppPreferencesService _prefsService = AppPreferencesService();

  late AppPreferences _prefs = widget.initialPrefs;
  int _tabIndex = 0;

  // Runtime state
  NativeGpuInfo _gpuInfo = const NativeGpuInfo(
    gpuIndex: -1,
    gpuName: '检测中…',
    vramBytes: 0,
    vulkanAvailable: false,
    recommendedTileSize: 128,
    nativeLibraryLoaded: false,
  );
  List<ModelEntryView> _models = const [];
  int _cacheBytes = 0;
  int _availableDiskBytes = -1;
  int _androidSdkInt = 36;
  late final Future<void> _runtimeReady;
  bool _busy = false;
  int _runToken = 0;
  bool _cancelled = false;
  DateTime? _activeTaskStartedAt;
  Timer? _etaTicker;

  // Tab 0: 图片放大
  final List<QueueTaskItem> _imageTasks = [];
  String _imgScenePreset = 'general';
  ScaleFactor _imgScale = ScaleFactor.x2;
  String _imgModelId = 'realesr-general-wdn-v3';
  _BlurFixMode _blurFixMode = _BlurFixMode.auto;
  bool _enhanceExpanded = false;
  double _denoise = 0.0;
  double _sharpen = 0.15;
  double _demoire = 0.0;
  bool _deblock = false;
  bool _antiAlias = false;
  ImageFormatOut _imgFormat = ImageFormatOut.png;
  int _imgQuality = 92;

  // Tab 1: 视频补帧
  final List<QueueTaskItem> _interpTasks = [];
  ScaleFactor _interpFactor = ScaleFactor.x2;
  bool _interpHighQualityModel = false; // false = rife-v4.25-lite, true = rife-v4.26
  _InterpQuality _interpQuality = _InterpQuality.standard;
  bool _sceneCutEnabled = true;
  double _sceneCutThreshold = 35.0; // 10..80 -> 0.10..0.80
  String _interpTrimMode = 'full'; // full | preview5s | custom
  RangeValues _interpTrimFrac = const RangeValues(0.0, 1.0);
  String _interpContainer = 'mp4'; // mp4 | webm | 3gp
  VideoCodec _interpCodec = VideoCodec.h264;
  _ExportQuality _interpExportQuality = _ExportQuality.high;
  bool _interpKeepAudio = true;

  // Tab 2: 视频超分
  final List<QueueTaskItem> _videoSrTasks = [];
  ScaleFactor _vidScale = ScaleFactor.x2;
  ScaleFactor _vidComboRife = ScaleFactor.x1; // x1=off, x2=2x RIFE combo, x3=3x RIFE combo
  String _vidModelId = 'realesr-animevideov3';
  String _vidTrimMode = 'full'; // full | preview5s | custom
  RangeValues _vidTrimFrac = const RangeValues(0.0, 1.0);
  String _vidContainer = 'mp4'; // mp4 | webm | 3gp
  VideoCodec _vidCodec = VideoCodec.h264;
  _ExportQuality _vidExportQuality = _ExportQuality.high;
  bool _vidKeepAudio = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _runtimeReady = _initMobileRuntime();
  }

  @override
  void dispose() {
    _etaTicker?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(AndroidMediaBridge.setKeepScreenOn(false));
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshCacheSize());
      unawaited(_refreshAvailableDisk());
    }
  }

  Future<void> _initMobileRuntime() async {
    final gpu = await LuminaNcnnFfi.probeGpu().catchError(
      (_) => _gpuInfo,
    );
    final models = await _service.loadModelManifest().catchError(
      (_) => <ModelEntryView>[],
    );
    final mem = await AndroidMediaBridge.getDeviceMemoryInfo();
    final cacheBytes = await AndroidMediaBridge.getCacheSizeBytes();
    final outDir = AndroidMediaBridge.resolveWritableOutputDir();
    final freeDisk = await AndroidMediaBridge.getDiskFreeBytes(outDir);
    if (!mounted) return;
    setState(() {
      _gpuInfo = gpu;
      _models = models;
      _cacheBytes = cacheBytes;
      _availableDiskBytes = freeDisk ?? -1;
      _androidSdkInt = (mem?['sdkInt'] as num?)?.toInt() ?? 36;
      _imgModelId = _pickInstalledOrDefault(_imgModelId, const [
        'realesr-general-wdn-v3',
        'upscayl-lite-4x',
        'realesr-animevideov3',
        'realcugan-se',
      ]);
      _vidModelId = _pickInstalledOrDefault(_vidModelId, const [
        'realesr-animevideov3',
        'upscayl-lite-4x',
        'realesr-general-wdn-v3',
        'realcugan-se',
      ]);
    });
  }

  String _pickInstalledOrDefault(String preferred, List<String> fallbacks) {
    bool isInstalled(String id) =>
        _models.any((m) => m.id == id && m.isInstalled);
    if (isInstalled(preferred)) return preferred;
    for (final f in fallbacks) {
      if (isInstalled(f)) return f;
    }
    return preferred;
  }

  Future<void> _refreshModels() async {
    final models = await _service.loadModelManifest().catchError((_) => _models);
    if (!mounted) return;
    setState(() => _models = models);
  }

  Future<void> _refreshCacheSize() async {
    final b = await AndroidMediaBridge.getCacheSizeBytes();
    if (mounted) setState(() => _cacheBytes = b);
  }

  Future<int> _refreshAvailableDisk() async {
    final outDir = AndroidMediaBridge.resolveWritableOutputDir();
    final free = await AndroidMediaBridge.getDiskFreeBytes(outDir);
    final val = free ?? _availableDiskBytes;
    if (mounted && free != null && _availableDiskBytes != free) {
      setState(() => _availableDiskBytes = free);
    }
    return val;
  }

  double get _activeTaskElapsedSecs {
    final started = _activeTaskStartedAt;
    if (!_busy || started == null) return 0.0;
    return DateTime.now().difference(started).inMilliseconds / 1000.0;
  }

  EnhancementSettings _buildImageSettings(QueueTaskItem item) {
    final autoBoost = _blurFixMode == _BlurFixMode.auto &&
        (item.media.megapixels < 1.2 ||
            item.media.containerFormat == 'jpg' ||
            item.media.containerFormat == 'jpeg');
    return EnhancementSettings(
      upscaleFactor: _imgScale,
      interpFactor: ScaleFactor.x1,
      upscaleModelId: _imgModelId,
      performancePriority: switch (_prefs.performanceMode) {
        'full' => PerformancePriority.quality,
        'conservative' => PerformancePriority.speed,
        _ => PerformancePriority.balanced,
      },
      imageFormat: _imgFormat,
      imageQuality: _imgQuality,
      denoiseStrength: autoBoost
          ? math.max(_denoise, 0.22)
          : (_blurFixMode == _BlurFixMode.off ? 0.0 : _denoise),
      sharpenStrength: autoBoost
          ? math.max(_sharpen, 0.25)
          : (_blurFixMode == _BlurFixMode.off ? 0.0 : _sharpen),
      demoireStrength: _demoire,
      deblockEnabled: _deblock || autoBoost,
      antiAliasEnabled: _antiAlias,
    );
  }

  int get _effectiveInterpUhdMode =>
      _interpQuality == _InterpQuality.standard &&
              _prefs.performanceMode != 'full'
          ? -1
          : 1;

  EnhancementSettings _buildInterpSettings(QueueTaskItem item) {
    final srcFps = item.media.fps ?? 30.0;
    final outFps = srcFps * _interpFactor.value;
    final kbps = _exportBitrateKbps(
      item.media.width,
      item.media.height,
      outFps,
      _interpExportQuality,
    );
    final (trimS, trimE) = _resolveTrimBounds(
      _interpTrimMode,
      _interpTrimFrac,
      item.media.durationSecs,
    );
    return EnhancementSettings(
      upscaleFactor: ScaleFactor.x1,
      interpFactor: _interpFactor,
      interpModelId:
          _interpHighQualityModel ? 'rife-v4.26' : 'rife-v4.25-lite',
      sceneChangeThreshold:
          _sceneCutEnabled ? _sceneCutThreshold / 100.0 : 0.0,
      videoCodec: _interpCodec,
      videoKbps: kbps,
      keepAudio: _interpKeepAudio,
      trimStartSec: trimS,
      trimEndSec: trimE,
      denoiseStrength: 0.0,
      sharpenStrength: 0.0,
      demoireStrength: 0.0,
      deblockEnabled: false,
      antiAliasEnabled: false,
    );
  }

  EnhancementSettings _buildVideoSrSettings(QueueTaskItem item) {
    final srcFps = item.media.fps ?? 30.0;
    final outFps = srcFps * _vidComboRife.value;
    final outW = item.media.width * _vidScale.value;
    final outH = item.media.height * _vidScale.value;
    final kbps = _exportBitrateKbps(
      outW,
      outH,
      outFps,
      _vidExportQuality,
    );
    final (trimS, trimE) = _resolveTrimBounds(
      _vidTrimMode,
      _vidTrimFrac,
      item.media.durationSecs,
    );
    return EnhancementSettings(
      upscaleFactor: _vidScale,
      interpFactor: _vidComboRife,
      upscaleModelId: _vidModelId,
      interpModelId:
          _interpHighQualityModel ? 'rife-v4.26' : 'rife-v4.25-lite',
      sceneChangeThreshold:
          _sceneCutEnabled ? _sceneCutThreshold / 100.0 : 0.0,
      performancePriority: switch (_prefs.performanceMode) {
        'full' => PerformancePriority.quality,
        'conservative' => PerformancePriority.speed,
        _ => PerformancePriority.balanced,
      },
      videoCodec: _vidCodec,
      videoKbps: kbps,
      keepAudio: _vidKeepAudio,
      trimStartSec: trimS,
      trimEndSec: trimE,
    );
  }

  MobileBatchForecast _forecastForQueue({
    required List<QueueTaskItem> queue,
    required EnhancementSettings Function(QueueTaskItem item) buildSettings,
    int rifeUhdMode = -1,
    String videoContainerExt = 'mp4',
    int? availableDiskOverride,
  }) {
    return MobileForecastEngine.estimateBatch(
      queue: queue,
      buildSettings: buildSettings,
      availableDiskBytes: availableDiskOverride ?? _availableDiskBytes,
      isGpu: _effectiveGpuIndex >= 0,
      performanceMode: _prefs.performanceMode,
      rifeUhdMode: rifeUhdMode,
      videoContainerExt: videoContainerExt,
    );
  }

  Future<bool> _confirmPreRunGuardrails(MobileBatchForecast forecast) async {
    if (!mounted) return false;
    final p = MobilePalette.of(context);

    // PRIORITY #1 (HIGHEST): Exceeding available device storage is STRICTLY BLOCKED
    // with a red warning and CANNOT be overridden.
    if (forecast.risk == MobileStorageRisk.insufficient) {
      final clearAndRetry = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: p.card,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: BorderSide(color: p.danger.withValues(alpha: 0.6), width: 1.4),
          ),
          title: Row(
            children: [
              Icon(Icons.block_rounded, color: p.danger, size: 23),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '存储空间不足 · 禁止生成',
                  style: TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w800,
                    color: p.danger,
                  ),
                ),
              ),
            ],
          ),
          content: Text(
            '${forecast.advisory}\n\n'
            '预估成品体积：${formatBytes(forecast.totalOutputBytes)}\n'
            '安全所需空间（含相册写入余量）：${formatBytes(forecast.requiredSpaceBytes)}\n'
            '当前设备可用空间：${formatBytes(forecast.availableDiskBytes)}\n\n'
            '为防止写满手机存储导致系统异常或数据损坏，已禁止本次生成操作。请先清理空间、减少批量任务数或改用高压缩格式（WebP/JPG/H.265）。',
            style: TextStyle(
              fontSize: 13.5,
              height: 1.55,
              color: p.textPrimary,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('返回调整'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: p.danger),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('先清理临时缓存'),
            ),
          ],
        ),
      );
      if (clearAndRetry == true) {
        final freed = await AndroidMediaBridge.clearTempCache();
        await _refreshCacheSize();
        await _refreshAvailableDisk();
        _showToast('已清理 ${formatBytes(freed)} 临时缓存，请重新检查可用空间');
      }
      return false;
    }

    // All other warnings (>1GB, >40MB lossless image, low space >=85%, high memory):
    // Inform the user clearly; if the user insists, allow execution at user's own risk.
    if (forecast.needsConfirmation) {
      final title = forecast.risk == MobileStorageRisk.memoryWarning
          ? '高内存占用风险提醒'
          : forecast.isOverOneGigabyte
              ? '超大文件提醒（预估超 1 GB）'
              : forecast.risk == MobileStorageRisk.lowSpace
                  ? '存储空间紧张提醒'
                  : '大体积无损图片提醒';
      final proceed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: p.card,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          title: Row(
            children: [
              Icon(Icons.warning_amber_rounded, color: p.warning, size: 23),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w800,
                    color: p.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          content: Text(
            '预估生成体积：${formatBytes(forecast.totalOutputBytes)}\n'
            '预计处理耗时：${MobileForecastEngine.formatDuration(forecast.totalEstimatedSeconds)}\n'
            '${forecast.availableDiskBytes >= 0 ? '设备剩余存储：${formatBytes(forecast.availableDiskBytes)}\n' : ''}'
            '\n${forecast.advisory}\n\n'
            '免责提示：若您执意按当前参数继续生成，由此可能引发的存储空间剧增、设备明显发热、卡顿或内存不足中断等后果将由您自行承担。',
            style: TextStyle(
              fontSize: 13.5,
              height: 1.55,
              color: p.textSecondary,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('返回调整参数'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('执意继续（后果自负）'),
            ),
          ],
        ),
      );
      return proceed == true;
    }

    return true;
  }

  Future<void> _savePrefs(AppPreferences next) async {
    setState(() => _prefs = next);
    await _prefsService.save(next);
  }

  void _showToast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
      );
  }

  int get _effectiveGpuIndex {
    if (_prefs.inferenceDevice == 'cpu') return -1;
    if (_prefs.inferenceDevice == 'gpu') {
      return _gpuInfo.gpuIndex >= 0 ? _gpuInfo.gpuIndex : 0;
    }
    return _gpuInfo.vulkanAvailable && _gpuInfo.gpuIndex >= 0
        ? _gpuInfo.gpuIndex
        : -1;
  }

  String _modelDisplayLabel(String id) {
    return switch (id) {
      'realesr-general-wdn-v3' => '通用',
      'upscayl-lite-4x' => '极速 SPAN',
      'realesr-animevideov3' => '动漫/视频高速',
      'realcugan-se' => '动漫/插画',
      _ => _models
          .where((m) => m.id == id)
          .map((m) => m.name.split('(').first.trim())
          .firstOrNull ??
          id,
    };
  }

  String _tileDisplayLabel() {
    return _prefs.tileSizeOverride <= 0 ? '自动' : '${_prefs.tileSizeOverride} px';
  }

  String _themeDisplayLabel(String mode) {
    return switch (mode) {
      'light' => '浅色',
      'dark' => '深色',
      _ => '跟随系统',
    };
  }

  int _exportBitrateKbps(int outW, int outH, double outFps, _ExportQuality q) {
    final pixelsPerSec = outW * outH * outFps;
    final bpp = switch (q) {
      _ExportQuality.low => 0.055,
      _ExportQuality.medium => 0.095,
      _ExportQuality.high => 0.145,
      _ExportQuality.ultra => 0.22,
    };
    final rawKbps = (pixelsPerSec * bpp / 1000.0).round();
    return rawKbps.clamp(2000, 60000);
  }

  // ---------------------------------------------------------------------------
  // Media Picker
  // ---------------------------------------------------------------------------

  Future<void> _pickMedia({
    required bool isVideo,
    required List<QueueTaskItem> target,
    bool anyFile = false,
  }) async {
    if (_busy) return;
    try {
      final pickedFiles = await FilePicker.pickFiles(
        type: anyFile
            ? FileType.any
            : (isVideo ? FileType.video : FileType.image),
      );
      if (pickedFiles.isEmpty) return;
      final added = <QueueTaskItem>[];
      int skipped = 0;
      for (final f in pickedFiles) {
        final path = f.path;
        if (path == null || path.isEmpty) {
          skipped++;
          continue;
        }
        if (target.any((t) => t.media.path == path)) continue;
        try {
          final spec = await _service.probeLocalFile(path);
          if (isVideo && spec.kind != MediaKind.video) {
            skipped++;
            continue;
          }
          if (!isVideo && spec.kind != MediaKind.image) {
            skipped++;
            continue;
          }
          added.add(
            QueueTaskItem(
              id: 'm_${DateTime.now().microsecondsSinceEpoch}_${added.length}',
              media: spec,
              status: JobStatus.pending,
            ),
          );
        } catch (_) {
          skipped++;
        }
      }
      if (!mounted) return;
      if (added.isNotEmpty) {
        setState(() => target.addAll(added));
        unawaited(_refreshAvailableDisk());
      } else if (skipped > 0) {
        _showToast(
          isVideo ? '未检测到有效视频文件，请确认格式' : '未检测到有效图片文件，请确认格式',
        );
      }
    } catch (e) {
      _showToast('选择文件失败：$e');
    }
  }

  // ---------------------------------------------------------------------------
  // Execution Pipeline (Real Vulkan ncnn + MediaCodec)
  // ---------------------------------------------------------------------------

  Future<void> _runBatch({
    required String logTag,
    required List<QueueTaskItem> queue,
    required EnhancementSettings Function(QueueTaskItem item) buildSettings,
    int rifeUhdMode = -1,
    String videoContainerExt = 'mp4',
  }) async {
    if (_busy || queue.isEmpty) return;
    await _runtimeReady;
    if (!mounted) return;

    // Pre-run live storage, memory & >1GB large-file confirmation gate
    final liveFreeDisk = await _refreshAvailableDisk();
    if (!mounted) return;
    final preForecast = _forecastForQueue(
      queue: queue,
      buildSettings: buildSettings,
      rifeUhdMode: rifeUhdMode,
      videoContainerExt: videoContainerExt,
      availableDiskOverride: liveFreeDisk,
    );
    final allowed = await _confirmPreRunGuardrails(preForecast);
    if (!allowed || !mounted || _busy || queue.isEmpty) return;

    final myToken = ++_runToken;
    _cancelled = false;
    setState(() {
      _busy = true;
      for (int i = 0; i < queue.length; i++) {
        if (queue[i].status != JobStatus.completed) {
          queue[i] = queue[i].copyWith(
            status: JobStatus.pending,
            progress: 0,
            currentFps: 0,
            clearError: true,
          );
        }
      }
    });
    _etaTicker?.cancel();
    _etaTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !_busy) return;
      setState(() {});
    });

    var legacyPermGranted = true;
    if (_androidSdkInt < 29) {
      legacyPermGranted =
          await AndroidMediaBridge.requestLegacyStoragePermission();
    }
    if (!mounted || _cancelled || myToken != _runToken) {
      _etaTicker?.cancel();
      if (mounted && myToken == _runToken) setState(() => _busy = false);
      return;
    }

    // Freeze batch snapshot so mid-run UI changes cannot mutate active tasks.
    final frozenItems = List<QueueTaskItem>.from(queue);
    final frozenSettings = <String, EnhancementSettings>{
      for (final item in frozenItems) item.id: buildSettings(item),
    };
    final frozenGpuIndex = _effectiveGpuIndex;
    final frozenTileOverride =
        _prefs.tileSizeOverride > 0 ? _prefs.tileSizeOverride : null;
    final frozenPerfMode = _prefs.performanceMode;
    final hasVideos = frozenItems.any((e) => e.media.kind == MediaKind.video);

    if (_prefs.keepScreenOn) {
      unawaited(AndroidMediaBridge.setKeepScreenOn(true));
    }
    if (hasVideos) {
      await AndroidMediaBridge.startForegroundTask(
        title: 'LuminaScale 批量处理中',
        detail: '共 ${frozenItems.length} 个任务',
        progress: 2,
      );
    }

    final outDir = AndroidMediaBridge.resolveWritableOutputDir();
    int doneCount = 0;
    int galleryFailCount = 0;
    int failCount = 0;

    try {
      for (int idx = 0; idx < frozenItems.length; idx++) {
        if (_cancelled || myToken != _runToken) break;
        final item = frozenItems[idx];
        final liveIndex = queue.indexWhere((q) => q.id == item.id);
        if (liveIndex < 0) continue;
        if (queue[liveIndex].status == JobStatus.completed) {
          doneCount++;
          continue;
        }
        final settings = frozenSettings[item.id]!;
        final outExt = item.media.kind == MediaKind.video
            ? videoContainerExt
            : settings.imageFormat.name;
        final stem = item.media.fileName.replaceAll(RegExp(r'\.[^.]+$'), '');
        final suffix = logTag == '视频补帧'
            ? '_${settings.interpFactor.label}fps'
            : '_${settings.upscaleFactor.label}';
        final outPath =
            '$outDir/$stem${suffix}_${DateTime.now().millisecondsSinceEpoch}.$outExt';

        if (mounted) {
          setState(() {
            _activeTaskStartedAt = DateTime.now();
            queue[liveIndex] = queue[liveIndex].copyWith(
              status: JobStatus.running,
              progress: 0.02,
              currentFps: 0,
            );
          });
        }

        final sw = Stopwatch()..start();
        MobileLogStore.instance.add(
          logTag,
          '开始处理 ${item.media.fileName} (${item.media.width}×${item.media.height})',
        );

        var gallerySaved = false;
        try {
          final finalPath = await _service.processMediaTask(
            item,
            settings,
            outPath,
            gpuInfo: _gpuInfo,
            gpuIndexOverride: frozenGpuIndex,
            tileSizeOverride: frozenTileOverride,
            performanceMode: frozenPerfMode,
            rifeUhdMode: rifeUhdMode,
            manageForegroundService: !hasVideos,
            onGallerySaved: (ok) => gallerySaved = ok,
            isCancelled: () => _cancelled || myToken != _runToken,
            onProgress: (prog, fps) {
              if (!mounted || myToken != _runToken) return;
              final pos = queue.indexWhere((q) => q.id == item.id);
              if (pos < 0) return;
              setState(() {
                queue[pos] = queue[pos].copyWith(progress: prog, currentFps: fps);
              });
            },
            onTelemetry: (t) {
              if (!mounted || myToken != _runToken) return;
              final pos = queue.indexWhere((q) => q.id == item.id);
              if (pos < 0) return;
              setState(() {
                queue[pos] = queue[pos].copyWith(
                  activeStage: t.stage,
                  processedFrames: t.processedFrames,
                  totalFrames: t.totalFrames,
                );
              });
            },
          );
          sw.stop();
          final actualSecs = sw.elapsedMilliseconds / 1000.0;
          final baselineSecs = MobileForecastEngine.estimateBaselineSeconds(
            item.media,
            settings,
            isGpu: frozenGpuIndex >= 0,
            performanceMode: frozenPerfMode,
            rifeUhdMode: rifeUhdMode,
          );
          MobileEtaCalibrator.instance.recordSample(
            isVideo: item.media.kind == MediaKind.video,
            isGpu: frozenGpuIndex >= 0,
            baselineSeconds: baselineSecs,
            actualSeconds: actualSecs,
          );
          final sec = actualSecs.toStringAsFixed(1);
          doneCount++;
          if (!gallerySaved) galleryFailCount++;
          MobileLogStore.instance.add(
            logTag,
            gallerySaved
                ? '完成 ${item.media.fileName} · 用时 ${sec}s · 已保存到相册'
                : '完成 ${item.media.fileName} · 用时 ${sec}s · 已保存到应用目录（未写入系统相册${legacyPermGranted ? '' : '，缺少存储权限'}）',
          );
          final outSize = await File(finalPath).exists()
              ? await File(finalPath).length()
              : null;
          unawaited(
            HistoryService.addRecord(
              HistoryRecord(
                id: item.id,
                completedAt: DateTime.now(),
                fileName: item.media.fileName,
                sourcePath: item.media.path,
                outputPath: finalPath,
                mediaKind: item.media.kind.name,
                status: 'completed',
                srcWidth: item.media.width,
                srcHeight: item.media.height,
                dstWidth: item.media.width * settings.upscaleFactor.value,
                dstHeight: item.media.height * settings.upscaleFactor.value,
                upscaleFactor: settings.upscaleFactor.value,
                interpFactor: settings.interpFactor.value,
                modelId: settings.upscaleModelId,
                modelName: _modelDisplayLabel(settings.upscaleModelId),
                rifeModelId: settings.interpFactor.value > 1
                    ? settings.interpModelId
                    : null,
                priorityLabel: frozenPerfMode,
                elapsedMs: sw.elapsedMilliseconds,
                outputSizeBytes: outSize,
              ),
            ),
          );
          if (mounted) {
            final pos = queue.indexWhere((q) => q.id == item.id);
            if (pos >= 0) {
              setState(() {
                queue[pos] = queue[pos].copyWith(
                  status: JobStatus.completed,
                  progress: 1.0,
                  outputPath: finalPath,
                );
              });
            }
          }
        } catch (e) {
          sw.stop();
          final msg = e.toString().replaceFirst('Bad state: ', '');
          final pos = queue.indexWhere((q) => q.id == item.id);
          if (_cancelled || msg.contains('取消')) {
            MobileLogStore.instance.add(logTag, '已取消 ${item.media.fileName}');
            if (mounted && pos >= 0) {
              setState(() {
                queue[pos] = queue[pos].copyWith(
                  status: JobStatus.cancelled,
                  progress: 0,
                );
              });
            }
            break;
          }
          failCount++;
          MobileLogStore.instance.add(
            logTag,
            '失败 ${item.media.fileName}：$msg',
            isError: true,
          );
          if (mounted && pos >= 0) {
            setState(() {
              queue[pos] = queue[pos].copyWith(
                status: JobStatus.failed,
                errorMessage: msg,
              );
            });
          }
        }
      }
    } finally {
      _etaTicker?.cancel();
      _activeTaskStartedAt = null;
      if (hasVideos) {
        unawaited(AndroidMediaBridge.stopForegroundTask());
      }
      unawaited(AndroidMediaBridge.setKeepScreenOn(false));
      unawaited(_refreshCacheSize());
      unawaited(_refreshAvailableDisk());
      if (mounted && myToken == _runToken) {
        setState(() => _busy = false);
        if (_cancelled) {
          _showToast('已停止处理');
        } else if (failCount == 0 && doneCount > 0) {
          _showToast(
            galleryFailCount == 0
                ? '全部完成（$doneCount 项），已自动保存到相册'
                : '完成 $doneCount 项（$galleryFailCount 项已存应用目录，可用分享按钮导出）',
          );
        } else if (doneCount > 0 && failCount > 0) {
          _showToast('完成 $doneCount 项，失败 $failCount 项');
        } else if (failCount > 0) {
          _showToast('处理失败，请查看运行日志');
        }
      }
    }
  }

  void _cancelCurrentRun() {
    if (!_busy) return;
    setState(() => _cancelled = true);
    _showToast('正在停止任务…');
  }

  // ---------------------------------------------------------------------------
  // Model & Setting Sheets
  // ---------------------------------------------------------------------------

  Future<void> _selectUpscaleModel({required bool forVideo}) async {
    final current = forVideo ? _vidModelId : _imgModelId;
    final builtInMeta = <String, (String, String, String?)>{
      'realesr-general-wdn-v3': (
        '通用修复 (Real-ESRGAN v3)',
        '照片、截图与压缩图均衡修复 · 内置离线',
        '内置',
      ),
      'upscayl-lite-4x': (
        '极速轻量 (Upscayl Lite SPAN)',
        '手机高分辨率大图与视频极速推理 · 内置离线',
        '内置',
      ),
      'realesr-animevideov3': (
        '动漫 / 视频高速 (AnimeVideo v3)',
        '原生 2×/3×/4×，线条利落、视频速度最快 · 内置离线',
        '内置',
      ),
      'realcugan-se': (
        '动漫 / 插画降噪 (Real-CUGAN)',
        '二次元插画去噪与清晰线条还原 · 内置离线',
        '内置',
      ),
    };

    final options =
        <({String value, String title, String? subtitle, String? badge})>[];
    for (final entry in builtInMeta.entries) {
      options.add((
        value: entry.key,
        title: entry.value.$1,
        subtitle: entry.value.$2,
        badge: entry.value.$3,
      ));
    }
    for (final m in _models) {
      if (!m.isInstalled || builtInMeta.containsKey(m.id)) continue;
      if (m.category == 'photo_sr' || m.category == 'anime_sr') {
        options.add((
          value: m.id,
          title: m.name,
          subtitle: m.description,
          badge: '已下载',
        ));
      }
    }

    final picked = await showMobileOptionSheet<String>(
      context: context,
      title: forVideo ? '选择视频超分模型' : '选择图片超分模型',
      options: options,
      current: current,
    );
    if (picked != null && mounted) {
      setState(() {
        if (forVideo) {
          _vidModelId = picked;
        } else {
          _imgModelId = picked;
        }
      });
    }
  }

  Future<void> _selectTileSize() async {
    final picked = await showMobileOptionSheet<int>(
      context: context,
      title: '分块大小',
      current: _prefs.tileSizeOverride,
      options: const [
        (value: 0, title: '自动', subtitle: '按设备 GPU 显存与性能模式自动匹配（推荐）', badge: '推荐'),
        (value: 96, title: '96 px', subtitle: '低内存老机型，极致稳定防闪退', badge: null),
        (value: 128, title: '128 px', subtitle: '中端手机均衡分块，温控更稳', badge: null),
        (value: 192, title: '192 px', subtitle: '旗舰芯片高速推理，减少接缝', badge: null),
        (value: 256, title: '256 px', subtitle: '大内存旗舰极限速度', badge: null),
      ],
    );
    if (picked != null) {
      await _savePrefs(_prefs.copyWith(tileSizeOverride: picked));
    }
  }

  Future<void> _selectThemeMode() async {
    final picked = await showMobileOptionSheet<String>(
      context: context,
      title: '主题和样式',
      current: _prefs.mobileThemeMode,
      options: const [
        (value: 'system', title: '跟随系统', subtitle: '自动跟随手机深色/浅色外观', badge: null),
        (value: 'light', title: '浅色', subtitle: '清爽纯白卡片与高对比极简风', badge: null),
        (value: 'dark', title: '深色', subtitle: '低眩光暗房黑白极简风', badge: null),
      ],
    );
    if (picked != null) {
      await _savePrefs(
        _prefs.copyWith(
          mobileThemeMode: picked,
          isDarkMode: picked == 'dark',
        ),
      );
      widget.onThemeModeChanged(picked);
    }
  }

  // ---------------------------------------------------------------------------
  // Tab Builders
  // ---------------------------------------------------------------------------

  void _openModelStudio() {
    showMobileModelStudioSheet(
      context: context,
      initialModels: _models,
      engineService: _service,
      activeImageModelId: _imgModelId,
      activeVideoModelId: _vidModelId,
      activeRifeModelId:
          _interpHighQualityModel ? 'rife-v4.26' : 'rife-v4.25-lite',
      onModelsChanged: (updated) {
        if (mounted) setState(() => _models = updated);
      },
      onSelectModel: (m) {
        if (!mounted) return;
        setState(() {
          if (m.category == 'rife_interp') {
            _interpHighQualityModel = m.id != 'rife-v4.25-lite';
          } else if (m.category == 'photo_sr' || m.category == 'anime_sr') {
            _imgModelId = m.id;
            _vidModelId = m.id;
            _imgScenePreset = 'custom';
          }
        });
        _showToast('已切换模型：${_modelDisplayLabel(m.id)}');
      },
    ).then((_) => unawaited(_refreshModels()));
  }

  void _applyImageScenePreset(String id) {
    setState(() {
      _imgScenePreset = id;
      switch (id) {
        case 'general':
          _imgModelId = 'realesr-general-wdn-v3';
          _blurFixMode = _BlurFixMode.auto;
          _denoise = 0.0;
          _sharpen = 0.15;
          _deblock = false;
        case 'anime':
          _imgModelId = 'realcugan-se';
          _blurFixMode = _BlurFixMode.fixed;
          _denoise = 0.15;
          _sharpen = 0.10;
          _deblock = false;
        case 'fast':
          _imgModelId = 'upscayl-lite-4x';
          _blurFixMode = _BlurFixMode.off;
          _denoise = 0.0;
          _sharpen = 0.08;
          _deblock = false;
        case 'restore':
          _imgModelId = 'realesr-general-wdn-v3';
          _blurFixMode = _BlurFixMode.auto;
          _denoise = 0.35;
          _sharpen = 0.25;
          _deblock = true;
      }
    });
  }

  Widget _buildImageTab() {
    final p = MobilePalette.of(context);
    final pendingCount =
        _imageTasks.where((t) => t.status != JobStatus.completed).length;

    const scenePresets = <(String id, String label, IconData icon)>[
      ('general', '智能通用', Icons.auto_awesome_rounded),
      ('anime', '二次元动漫', Icons.brush_rounded),
      ('fast', '极速轻量', Icons.bolt_rounded),
      ('restore', '老图去噪', Icons.healing_rounded),
    ];

    final imageForecast = _forecastForQueue(
      queue: _imageTasks,
      buildSettings: _buildImageSettings,
    );

    final heroAndLog = <Widget>[
      MobileHeroMediaCard(
        isVideo: false,
        tasks: _imageTasks,
        busy: _busy,
        targetScaleFactor: _imgScale.value,
        forecast: imageForecast,
        activeTaskElapsedSecs: _activeTaskElapsedSecs,
        onPick: () => _pickMedia(isVideo: false, target: _imageTasks),
        onPickAnyFile: () =>
            _pickMedia(isVideo: false, target: _imageTasks, anyFile: true),
        onRemove: (id) =>
            setState(() => _imageTasks.removeWhere((t) => t.id == id)),
        onClear: () => setState(() => _imageTasks.clear()),
        onCompareImage: (task) {
          if (task.outputPath == null) return;
          showMobileImageCompareSheet(
            context,
            originalPath: task.media.path,
            enhancedPath: task.outputPath!,
            fileName: task.media.fileName,
          );
        },
      ),
      const SizedBox(height: 12),
      SizedBox(
        height: 38,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: scenePresets.length,
          separatorBuilder: (_, _) => const SizedBox(width: 8),
          itemBuilder: (_, idx) {
            final s = scenePresets[idx];
            final sel = s.$1 == _imgScenePreset;
            return GestureDetector(
              onTap: () => _applyImageScenePreset(s.$1),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                padding: const EdgeInsets.symmetric(horizontal: 13),
                decoration: BoxDecoration(
                  color: sel ? p.accentSoft : p.card,
                  borderRadius: BorderRadius.circular(13),
                  border: Border.all(
                    color: sel ? p.accent : p.cardBorder,
                    width: sel ? 1.4 : 1,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      s.$3,
                      size: 15,
                      color: sel ? p.accent : p.textSecondary,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      s.$2,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: sel ? FontWeight.w700 : FontWeight.w500,
                        color: sel ? p.accent : p.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    ];

    final controlsColumn = <Widget>[
      MobileCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const MobileCardTitle('光学超分参数'),
            const SizedBox(height: 14),
            MobileScaleTileDeck<ScaleFactor>(
              value: _imgScale,
              onChanged: (v) => setState(() => _imgScale = v),
              options: const [
                (value: ScaleFactor.x2, primary: '2×', caption: '均衡清晰'),
                (value: ScaleFactor.x3, primary: '3×', caption: '高解析力'),
                (value: ScaleFactor.x4, primary: '4×', caption: '极致放大'),
              ],
            ),
            const SizedBox(height: 10),
            MobileDisclosureRow(
              label: '推理模型',
              value: _modelDisplayLabel(_imgModelId),
              valueAccent: true,
              onTap: () => _selectUpscaleModel(forVideo: false),
            ),
            MobileStackedSegmentBlock<_BlurFixMode>(
              label: '模糊图智能修复',
              value: _blurFixMode,
              onChanged: (v) => setState(() => _blurFixMode = v),
              onHelp: () => showMobileHelpSheet(
                context,
                title: '模糊图智能修复',
                body:
                    '• 自动：对低分辨率或存在 JPEG 压缩块的图片自动启用轻度去噪与细节锐化，同时避免过度涂抹。\n'
                    '• 固定缩放：严格按目标倍率进行纯模型重建并保留细节锐化。\n'
                    '• 关：不做额外修复增强，直接输出原始模型推理结果。',
              ),
              options: const [
                MobileSegmentOption(_BlurFixMode.auto, '自动'),
                MobileSegmentOption(_BlurFixMode.fixed, '固定缩放'),
                MobileSegmentOption(_BlurFixMode.off, '关'),
              ],
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      MobileCard(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: () => setState(() => _enhanceExpanded = !_enhanceExpanded),
              borderRadius: BorderRadius.circular(10),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    Text(
                      '画面增强',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: p.textPrimary,
                      ),
                    ),
                    const Spacer(),
                    AnimatedRotation(
                      turns: _enhanceExpanded ? 0.5 : 0.0,
                      duration: const Duration(milliseconds: 180),
                      child: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: p.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            AnimatedCrossFade(
              duration: const Duration(milliseconds: 200),
              crossFadeState: _enhanceExpanded
                  ? CrossFadeState.showSecond
                  : CrossFadeState.showFirst,
              firstChild: const SizedBox.shrink(),
              secondChild: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Column(
                  children: [
                    MobileSliderRow(
                      label: '降噪强度',
                      value: _denoise * 100,
                      min: 0,
                      max: 100,
                      divisions: 20,
                      valueLabel: '${(_denoise * 100).round()}',
                      onChanged: (v) => setState(() => _denoise = v / 100),
                    ),
                    MobileSliderRow(
                      label: '锐化细节',
                      value: _sharpen * 100,
                      min: 0,
                      max: 100,
                      divisions: 20,
                      valueLabel: '${(_sharpen * 100).round()}',
                      onChanged: (v) => setState(() => _sharpen = v / 100),
                    ),
                    MobileSliderRow(
                      label: '去摩尔纹',
                      value: _demoire * 100,
                      min: 0,
                      max: 100,
                      divisions: 20,
                      valueLabel: '${(_demoire * 100).round()}',
                      onChanged: (v) => setState(() => _demoire = v / 100),
                    ),
                    MobileSwitchRow(
                      label: '去压缩色块 (Deblock)',
                      value: _deblock,
                      onChanged: (v) => setState(() => _deblock = v),
                    ),
                    MobileSwitchRow(
                      label: '抗锯齿平滑',
                      value: _antiAlias,
                      onChanged: (v) => setState(() => _antiAlias = v),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      MobileCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MobileStackedSegmentBlock<ImageFormatOut>(
              label: '输出格式（支持无损与高压缩）',
              value: _imgFormat,
              onChanged: (v) => setState(() => _imgFormat = v),
              options: const [
                MobileSegmentOption(ImageFormatOut.png, 'PNG'),
                MobileSegmentOption(ImageFormatOut.jpg, 'JPG'),
                MobileSegmentOption(ImageFormatOut.webp, 'WebP'),
                MobileSegmentOption(ImageFormatOut.bmp, 'BMP'),
                MobileSegmentOption(ImageFormatOut.tiff, 'TIFF'),
              ],
            ),
            if (_imgFormat == ImageFormatOut.jpg ||
                _imgFormat == ImageFormatOut.webp) ...[
              const SizedBox(height: 4),
              MobileSliderRow(
                label: _imgFormat == ImageFormatOut.webp && _imgQuality >= 100
                    ? 'WebP 无损'
                    : '压缩质量',
                value: _imgQuality.toDouble(),
                min: 70,
                max: 100,
                divisions: 30,
                valueLabel: '$_imgQuality',
                onChanged: (v) => setState(() => _imgQuality = v.round()),
              ),
            ],
          ],
        ),
      ),
      if (_imageTasks.isNotEmpty) ...[
        const SizedBox(height: 12),
        MobilePrimaryButton(
          label: _busy
              ? '停止处理'
              : imageForecast.blocksRun
                  ? '存储空间不足 · 禁止生成'
                  : (pendingCount > 0 ? '开始放大 ($pendingCount 张)' : '重新放大全部'),
          icon: _busy
              ? Icons.stop_rounded
              : imageForecast.blocksRun
                  ? Icons.block_rounded
                  : Icons.auto_awesome_rounded,
          destructive: _busy || imageForecast.blocksRun,
          onPressed: _busy
              ? _cancelCurrentRun
              : () {
                  if (imageForecast.blocksRun) {
                    unawaited(_confirmPreRunGuardrails(imageForecast));
                    return;
                  }
                  if (pendingCount == 0) {
                    for (int i = 0; i < _imageTasks.length; i++) {
                      _imageTasks[i] = _imageTasks[i].copyWith(
                        status: JobStatus.pending,
                        progress: 0,
                      );
                    }
                  }
                  _runBatch(
                    logTag: '图片放大',
                    queue: _imageTasks,
                    buildSettings: _buildImageSettings,
                  );
                },
        ),
      ],
      const SizedBox(height: 12),
      MobileRunLogCard(
        tag: '图片放大',
        onViewAll: () => showMobileLogViewerSheet(context),
      ),
    ];

    return MobileResponsiveTabLayout(
      storageKeyId: 'tab_image',
      primaryColumn: heroAndLog,
      secondaryColumn: controlsColumn,
    );
  }

  (double?, double?) _resolveTrimBounds(
    String mode,
    RangeValues frac,
    double? durationSecs,
  ) {
    if (mode == 'preview5s') {
      final dur = durationSecs ?? 5.0;
      return (0.0, math.min(5.0, dur));
    }
    if (mode == 'custom' && durationSecs != null && durationSecs > 0.5) {
      final s = (frac.start * durationSecs).clamp(0.0, durationSecs - 0.2);
      final e = (frac.end * durationSecs).clamp(s + 0.2, durationSecs);
      return (s, e);
    }
    return (null, null);
  }

  Widget _buildTrimCard({
    required String mode,
    required RangeValues frac,
    required List<QueueTaskItem> tasks,
    required ValueChanged<String> onModeChanged,
    required ValueChanged<RangeValues> onFracChanged,
  }) {
    final p = MobilePalette.of(context);
    final refDur = tasks.isNotEmpty ? (tasks.first.media.durationSecs ?? 0.0) : 0.0;
    final startLabel = refDur > 0.2
        ? '${(frac.start * refDur).toStringAsFixed(1)}s'
        : '${(frac.start * 100).round()}%';
    final endLabel = refDur > 0.2
        ? '${(frac.end * refDur).toStringAsFixed(1)}s'
        : '${(frac.end * 100).round()}%';

    return MobileCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MobileStackedSegmentBlock<String>(
            label: '片段试跑 / 区间裁剪',
            value: mode,
            onChanged: onModeChanged,
            onHelp: () => showMobileHelpSheet(
              context,
              title: '片段试跑与裁剪说明',
              body:
                  '• 全片：完整处理整段视频。\n'
                  '• 前 5 秒试跑：仅处理前 5 秒快速验证画质、帧率与耗时，满意后再切回全片。\n'
                  '• 自定义：拖动滑块选择起止区间，只导出您需要的片段。',
            ),
            options: const [
              MobileSegmentOption('full', '全片'),
              MobileSegmentOption('preview5s', '前 5 秒试跑'),
              MobileSegmentOption('custom', '自定义'),
            ],
          ),
          if (mode == 'custom') ...[
            const SizedBox(height: 6),
            if (tasks.isNotEmpty && refDur <= 0.5)
              Text(
                '当前视频未探测到有效时长，自定义裁剪不可用（请选「全片」或「前 5 秒试跑」）',
                style: TextStyle(fontSize: 12, color: p.warning),
              )
            else ...[
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  activeTrackColor: p.accent,
                  inactiveTrackColor: p.track,
                  thumbColor: p.accent,
                  overlayColor: p.accent.withValues(alpha: 0.14),
                  trackHeight: 4,
                ),
                child: RangeSlider(
                  values: frac,
                  min: 0.0,
                  max: 1.0,
                  onChanged: (v) {
                    if (v.end - v.start >= 0.04) {
                      onFracChanged(v);
                    }
                  },
                ),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '起点 $startLabel',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: p.accent,
                    ),
                  ),
                  Text(
                    '终点 $endLabel',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: p.accent,
                    ),
                  ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildInterpTab() {
    final pendingCount =
        _interpTasks.where((t) => t.status != JobStatus.completed).length;
    final interpForecast = _forecastForQueue(
      queue: _interpTasks,
      buildSettings: _buildInterpSettings,
      rifeUhdMode: _effectiveInterpUhdMode,
      videoContainerExt: _interpContainer,
    );

    return MobileResponsiveTabLayout(
      storageKeyId: 'tab_interp',
      primaryColumn: [
        MobileHeroMediaCard(
          isVideo: true,
          tasks: _interpTasks,
          busy: _busy,
          targetInterpFactor: _interpFactor.value,
          forecast: interpForecast,
          activeTaskElapsedSecs: _activeTaskElapsedSecs,
          onPick: () => _pickMedia(isVideo: true, target: _interpTasks),
          onPickAnyFile: () =>
              _pickMedia(isVideo: true, target: _interpTasks, anyFile: true),
          onRemove: (id) =>
              setState(() => _interpTasks.removeWhere((t) => t.id == id)),
          onClear: () => setState(() => _interpTasks.clear()),
        ),
      ],
      secondaryColumn: [
        MobileCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const MobileCardTitle('RIFE 光流补帧'),
              const SizedBox(height: 14),
              MobileScaleTileDeck<ScaleFactor>(
                value: _interpFactor,
                onChanged: (v) => setState(() => _interpFactor = v),
                options: const [
                  (value: ScaleFactor.x2, primary: '2×', caption: '60fps 丝滑'),
                  (value: ScaleFactor.x3, primary: '3×', caption: '90fps 高帧'),
                  (value: ScaleFactor.x4, primary: '4×', caption: '120fps 极限'),
                ],
              ),
              const SizedBox(height: 10),
              MobileInlineSegmentRow<bool>(
                label: '模型',
                value: _interpHighQualityModel,
                onChanged: (v) => setState(() => _interpHighQualityModel = v),
                options: const [
                  MobileSegmentOption(false, '均衡'),
                  MobileSegmentOption(true, '高质量'),
                ],
              ),
              const SizedBox(height: 6),
              MobileStackedSegmentBlock<_InterpQuality>(
                label: '质量',
                value: _interpQuality,
                onChanged: (v) => setState(() => _interpQuality = v),
                onHelp: () => showMobileHelpSheet(
                  context,
                  title: '补帧光流质量说明',
                  body:
                      '• 标准：720p 以上自动启用 UHD 光流，兼顾清晰度与帧率。\n'
                      '• 快速 / 半分辨率光流：强制以半分辨率计算 RIFE 光流场，速度更快且更省电。',
                ),
                options: const [
                  MobileSegmentOption(_InterpQuality.standard, '标准'),
                  MobileSegmentOption(_InterpQuality.fast, '快速'),
                  MobileSegmentOption(_InterpQuality.halfFlow, '半分辨率光流'),
                ],
              ),
              const SizedBox(height: 4),
              MobileSwitchRow(
                label: '转场判定',
                value: _sceneCutEnabled,
                onChanged: (v) => setState(() => _sceneCutEnabled = v),
              ),
              if (_sceneCutEnabled)
                MobileSliderRow(
                  label: '转场阈值',
                  value: _sceneCutThreshold,
                  min: 10,
                  max: 80,
                  divisions: 70,
                  valueLabel: '${_sceneCutThreshold.round()}',
                  onChanged: (v) => setState(() => _sceneCutThreshold = v),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _buildTrimCard(
          mode: _interpTrimMode,
          frac: _interpTrimFrac,
          tasks: _interpTasks,
          onModeChanged: (v) => setState(() {
            _interpTrimMode = v;
            // Allow re-running previously previewed clips when switching trim range
            for (int i = 0; i < _interpTasks.length; i++) {
              if (_interpTasks[i].status == JobStatus.completed) {
                _interpTasks[i] = _interpTasks[i].copyWith(
                  status: JobStatus.pending,
                  progress: 0,
                );
              }
            }
          }),
          onFracChanged: (v) => setState(() => _interpTrimFrac = v),
        ),
        const SizedBox(height: 12),
        MobileCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              MobileInlineSegmentRow<String>(
                label: '封装格式',
                value: _interpContainer,
                onChanged: (v) => setState(() => _interpContainer = v),
                options: const [
                  MobileSegmentOption('mp4', 'MP4'),
                  MobileSegmentOption('webm', 'WebM'),
                  MobileSegmentOption('3gp', '3GP'),
                ],
              ),
              if (_interpContainer != 'webm') ...[
                const SizedBox(height: 6),
                MobileInlineSegmentRow<VideoCodec>(
                  label: '导出编码',
                  value: _interpCodec,
                  onChanged: (v) => setState(() => _interpCodec = v),
                  options: const [
                    MobileSegmentOption(VideoCodec.h264, 'H.264'),
                    MobileSegmentOption(VideoCodec.h265, 'H.265'),
                    MobileSegmentOption(VideoCodec.av1, 'AV1'),
                  ],
                ),
              ],
              const SizedBox(height: 6),
              MobileStackedSegmentBlock<_ExportQuality>(
                label: '导出质量',
                value: _interpExportQuality,
                onChanged: (v) => setState(() => _interpExportQuality = v),
                options: const [
                  MobileSegmentOption(_ExportQuality.low, '低'),
                  MobileSegmentOption(_ExportQuality.medium, '中'),
                  MobileSegmentOption(_ExportQuality.high, '高'),
                  MobileSegmentOption(_ExportQuality.ultra, '极高'),
                ],
              ),
              const SizedBox(height: 4),
              MobileSwitchRow(
                label: '保留音频',
                value: _interpKeepAudio,
                onChanged: (v) => setState(() => _interpKeepAudio = v),
              ),
            ],
          ),
        ),
        if (_interpTasks.isNotEmpty) ...[
          const SizedBox(height: 12),
          MobilePrimaryButton(
            label: _busy
                ? '停止补帧'
                : interpForecast.blocksRun
                    ? '存储空间不足 · 禁止生成'
                    : (pendingCount > 0 ? '开始补帧 ($pendingCount 个)' : '重新补帧全部'),
            icon: _busy
                ? Icons.stop_rounded
                : interpForecast.blocksRun
                    ? Icons.block_rounded
                    : Icons.slow_motion_video_rounded,
            destructive: _busy || interpForecast.blocksRun,
            onPressed: _busy
                ? _cancelCurrentRun
                : () {
                    if (interpForecast.blocksRun) {
                      unawaited(_confirmPreRunGuardrails(interpForecast));
                      return;
                    }
                    if (pendingCount == 0) {
                      for (int i = 0; i < _interpTasks.length; i++) {
                        _interpTasks[i] = _interpTasks[i].copyWith(
                          status: JobStatus.pending,
                          progress: 0,
                        );
                      }
                    }
                    _runBatch(
                      logTag: '视频补帧',
                      queue: _interpTasks,
                      rifeUhdMode: _effectiveInterpUhdMode,
                      videoContainerExt: _interpContainer,
                      buildSettings: _buildInterpSettings,
                    );
                  },
          ),
        ],
        const SizedBox(height: 12),
        MobileRunLogCard(
          tag: '视频补帧',
          onViewAll: () => showMobileLogViewerSheet(context),
        ),
      ],
    );
  }

  Widget _buildVideoSrTab() {
    final pendingCount =
        _videoSrTasks.where((t) => t.status != JobStatus.completed).length;
    final videoSrForecast = _forecastForQueue(
      queue: _videoSrTasks,
      buildSettings: _buildVideoSrSettings,
      videoContainerExt: _vidContainer,
    );

    return MobileResponsiveTabLayout(
      storageKeyId: 'tab_video_sr',
      primaryColumn: [
        MobileHeroMediaCard(
          isVideo: true,
          tasks: _videoSrTasks,
          busy: _busy,
          targetScaleFactor: _vidScale.value,
          targetInterpFactor: _vidComboRife.value,
          forecast: videoSrForecast,
          activeTaskElapsedSecs: _activeTaskElapsedSecs,
          onPick: () => _pickMedia(isVideo: true, target: _videoSrTasks),
          onPickAnyFile: () =>
              _pickMedia(isVideo: true, target: _videoSrTasks, anyFile: true),
          onRemove: (id) =>
              setState(() => _videoSrTasks.removeWhere((t) => t.id == id)),
          onClear: () => setState(() => _videoSrTasks.clear()),
        ),
      ],
      secondaryColumn: [
        MobileCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const MobileCardTitle('视频超分参数'),
              const SizedBox(height: 14),
              MobileScaleTileDeck<ScaleFactor>(
                value: _vidScale,
                onChanged: (v) => setState(() => _vidScale = v),
                options: const [
                  (value: ScaleFactor.x2, primary: '2×', caption: '高清流畅'),
                  (value: ScaleFactor.x3, primary: '3×', caption: '超清画质'),
                  (value: ScaleFactor.x4, primary: '4×', caption: '4K 影院'),
                ],
              ),
              const SizedBox(height: 10),
              MobileDisclosureRow(
                label: '超分模型',
                value: _modelDisplayLabel(_vidModelId),
                valueAccent: true,
                onTap: () => _selectUpscaleModel(forVideo: true),
                onHelp: () => showMobileHelpSheet(
                  context,
                  title: '视频超分模型说明',
                  body:
                      '• 动漫/视频高速 (AnimeVideo v3)：原生 2×/3×/4×，速度最快，推荐手机端视频优先使用。\n'
                      '• 通用修复 / 极速 SPAN：适合实拍 vlog 与压缩画质修复。',
                ),
              ),
              MobileDisclosureRow(
                label: '分块大小',
                value: _tileDisplayLabel(),
                onTap: _selectTileSize,
                onHelp: () => showMobileHelpSheet(
                  context,
                  title: '分块大小说明',
                  body:
                      '推理时将画面切分为小块逐块送入 GPU。分块越小显存占用越低、越不容易闪退；分块越大速度越快。建议保持「自动」。',
                ),
              ),
              const SizedBox(height: 6),
              MobileInlineSegmentRow<ScaleFactor>(
                label: '联动补帧',
                value: _vidComboRife,
                onChanged: (v) => setState(() => _vidComboRife = v),
                onHelp: () => showMobileHelpSheet(
                  context,
                  title: '视频超分 + RIFE 补帧一次直出',
                  body:
                      '在单次硬件解码与编码管线内同时完成「AI 超分 + RIFE 光流补帧」，避免两次转码造成的画质损失，并利用三段并行流水线提升吞吐。',
                ),
                options: const [
                  MobileSegmentOption(ScaleFactor.x1, '关闭'),
                  MobileSegmentOption(ScaleFactor.x2, '2×'),
                  MobileSegmentOption(ScaleFactor.x3, '3×'),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _buildTrimCard(
          mode: _vidTrimMode,
          frac: _vidTrimFrac,
          tasks: _videoSrTasks,
          onModeChanged: (v) => setState(() {
            _vidTrimMode = v;
            for (int i = 0; i < _videoSrTasks.length; i++) {
              if (_videoSrTasks[i].status == JobStatus.completed) {
                _videoSrTasks[i] = _videoSrTasks[i].copyWith(
                  status: JobStatus.pending,
                  progress: 0,
                );
              }
            }
          }),
          onFracChanged: (v) => setState(() => _vidTrimFrac = v),
        ),
        const SizedBox(height: 12),
        MobileCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              MobileInlineSegmentRow<String>(
                label: '封装格式',
                value: _vidContainer,
                onChanged: (v) => setState(() => _vidContainer = v),
                options: const [
                  MobileSegmentOption('mp4', 'MP4'),
                  MobileSegmentOption('webm', 'WebM'),
                  MobileSegmentOption('3gp', '3GP'),
                ],
              ),
              if (_vidContainer != 'webm') ...[
                const SizedBox(height: 6),
                MobileInlineSegmentRow<VideoCodec>(
                  label: '导出编码',
                  value: _vidCodec,
                  onChanged: (v) => setState(() => _vidCodec = v),
                  options: const [
                    MobileSegmentOption(VideoCodec.h264, 'H.264'),
                    MobileSegmentOption(VideoCodec.h265, 'H.265'),
                    MobileSegmentOption(VideoCodec.av1, 'AV1'),
                  ],
                ),
              ],
              const SizedBox(height: 6),
              MobileStackedSegmentBlock<_ExportQuality>(
                label: '导出质量',
                value: _vidExportQuality,
                onChanged: (v) => setState(() => _vidExportQuality = v),
                options: const [
                  MobileSegmentOption(_ExportQuality.low, '低'),
                  MobileSegmentOption(_ExportQuality.medium, '中'),
                  MobileSegmentOption(_ExportQuality.high, '高'),
                  MobileSegmentOption(_ExportQuality.ultra, '极高'),
                ],
              ),
              const SizedBox(height: 4),
              MobileSwitchRow(
                label: '保留音频',
                value: _vidKeepAudio,
                onChanged: (v) => setState(() => _vidKeepAudio = v),
              ),
            ],
          ),
        ),
        if (_videoSrTasks.isNotEmpty) ...[
          const SizedBox(height: 12),
          MobilePrimaryButton(
            label: _busy
                ? '停止超分'
                : videoSrForecast.blocksRun
                    ? '存储空间不足 · 禁止生成'
                    : (pendingCount > 0 ? '开始超分 ($pendingCount 个)' : '重新超分全部'),
            icon: _busy
                ? Icons.stop_rounded
                : videoSrForecast.blocksRun
                    ? Icons.block_rounded
                    : Icons.smart_display_rounded,
            destructive: _busy || videoSrForecast.blocksRun,
            onPressed: _busy
                ? _cancelCurrentRun
                : () {
                    if (videoSrForecast.blocksRun) {
                      unawaited(_confirmPreRunGuardrails(videoSrForecast));
                      return;
                    }
                    if (pendingCount == 0) {
                      for (int i = 0; i < _videoSrTasks.length; i++) {
                        _videoSrTasks[i] = _videoSrTasks[i].copyWith(
                          status: JobStatus.pending,
                          progress: 0,
                        );
                      }
                    }
                    _runBatch(
                      logTag: '视频超分',
                      queue: _videoSrTasks,
                      videoContainerExt: _vidContainer,
                      buildSettings: _buildVideoSrSettings,
                    );
                  },
          ),
        ],
        const SizedBox(height: 12),
        MobileRunLogCard(
          tag: '视频超分',
          onViewAll: () => showMobileLogViewerSheet(context),
        ),
      ],
    );
  }

  Widget _buildSettingsTab() {
    final p = MobilePalette.of(context);
    final installedCount = _models.where((m) => m.isInstalled).length;

    return MobileResponsiveTabLayout(
      storageKeyId: 'tab_settings',
      primaryColumn: [
        // Card 1: 后台保活
        MobileCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const MobileCardTitle('后台保活'),
              const SizedBox(height: 10),
              MobileIconTileRow(
                icon: Icons.battery_charging_full_rounded,
                title: '允许后台高耗电',
                subtitle: '放宽电池优化限制',
                onTap: () async {
                  await AndroidMediaBridge.requestBatteryOptimization();
                },
              ),
              MobileIconTileRow(
                icon: Icons.lock_outline_rounded,
                title: '后台锁定',
                subtitle: '在最近任务中锁定应用',
                onTap: () => showMobileHelpSheet(
                  context,
                  title: '如何在最近任务中锁定应用',
                  body:
                      '打开系统「多任务 / 最近任务」界面，下拉或长按 LuminaScale 卡片并点击锁形图标，可显著降低长时间处理视频时被国产系统杀后台的概率。',
                ),
              ),
              MobileIconTileRow(
                icon: Icons.notifications_none_rounded,
                title: '开启通知权限',
                subtitle: '在通知栏查看处理进度',
                onTap: () async {
                  await AndroidMediaBridge.requestNotificationPermission();
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Card 2: Standalone 主题和样式
        MobileCard(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
          child: MobileDisclosureRow(
            label: '主题和样式',
            value: _themeDisplayLabel(_prefs.mobileThemeMode),
            onTap: _selectThemeMode,
          ),
        ),
      ],
      secondaryColumn: [
        // Card 3: 处理设置
        MobileCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const MobileCardTitle('处理设置'),
              const SizedBox(height: 12),
              MobileInlineSegmentRow<String>(
                label: '性能模式',
                value: _prefs.performanceMode,
                onChanged: (v) =>
                    _savePrefs(_prefs.copyWith(performanceMode: v)),
                onHelp: () => showMobileHelpSheet(
                  context,
                  title: '性能模式说明',
                  body:
                      '• 保守：限制分块并更早触发温控降频，机身更凉、适合长视频。\n'
                      '• 均衡：画质、速度与发热均衡（推荐）。\n'
                      '• 全速：关闭应用自身温控退避以获得最高速度，请注意设备散热。',
                ),
                options: const [
                  MobileSegmentOption('conservative', '保守'),
                  MobileSegmentOption('balanced', '均衡'),
                  MobileSegmentOption('full', '全速'),
                ],
              ),
              const SizedBox(height: 6),
              MobileInlineSegmentRow<String>(
                label: '推理设备',
                value: _prefs.inferenceDevice,
                onChanged: (v) =>
                    _savePrefs(_prefs.copyWith(inferenceDevice: v)),
                options: const [
                  MobileSegmentOption('auto', '自动'),
                  MobileSegmentOption('gpu', 'GPU'),
                  MobileSegmentOption('cpu', 'CPU'),
                ],
              ),
              const SizedBox(height: 4),
              MobileSwitchRow(
                label: '处理时保持亮屏',
                value: _prefs.keepScreenOn,
                onChanged: (v) => _savePrefs(_prefs.copyWith(keepScreenOn: v)),
              ),
              MobileDisclosureRow(
                label: '模型工坊',
                value: installedCount > 0 ? '已就绪 $installedCount 个模型' : '管理模型',
                valueAccent: true,
                onTap: _openModelStudio,
              ),
              MobileDisclosureRow(
                label: '设备硬件自检',
                value: _gpuInfo.vulkanAvailable ? 'Vulkan 就绪' : '查看详情',
                onTap: () {
                  showMobileDiagnosticsSheet(
                    context: context,
                    engineService: _service,
                    cachedModels: _models,
                  );
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Card 4: 存储与日志
        MobileCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const MobileCardTitle('存储与日志'),
              const SizedBox(height: 8),
              MobileDisclosureRow(
                label: '缓存占用',
                value: formatBytes(_cacheBytes),
                showChevron: false,
              ),
              MobileDisclosureRow(
                label: '清理缓存',
                onTap: () async {
                  if (_busy) {
                    _showToast('任务处理中，请稍后再清理缓存');
                    return;
                  }
                  final freed = await AndroidMediaBridge.clearTempCache();
                  await _refreshCacheSize();
                  await _refreshAvailableDisk();
                  _showToast('已释放 ${formatBytes(freed)} 临时缓存');
                },
              ),
              MobileDisclosureRow(
                label: '查看日志',
                onTap: () => showMobileLogViewerSheet(context),
              ),
              MobileDisclosureRow(
                label: '分享日志',
                onTap: () => AndroidMediaBridge.shareText(
                  MobileLogStore.instance.exportPlainText(),
                ),
              ),
              MobileDisclosureRow(
                label: '导出日志',
                onTap: () async {
                  final saved = await AndroidMediaBridge.exportLogFile(
                    MobileLogStore.instance.exportPlainText(),
                    fileName:
                        'luminascale_log_${DateTime.now().millisecondsSinceEpoch}.txt',
                  );
                  _showToast(
                    saved != null ? '日志已导出：$saved' : '导出日志失败',
                  );
                },
              ),
              MobileDisclosureRow(
                label: '处理历史',
                onTap: () {
                  showMobileHistorySheet(
                    context: context,
                    onRequeuePath: (path) async {
                      try {
                        final spec = await _service.probeLocalFile(path);
                        if (!mounted) return;
                        setState(() {
                          final item = QueueTaskItem(
                            id: 're_${DateTime.now().microsecondsSinceEpoch}',
                            media: spec,
                            status: JobStatus.pending,
                          );
                          if (spec.kind == MediaKind.video) {
                            _videoSrTasks.add(item);
                            _tabIndex = 2;
                          } else {
                            _imageTasks.add(item);
                            _tabIndex = 0;
                          }
                        });
                      } catch (_) {}
                    },
                  );
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Card 5: 关于 LuminaScale
        MobileCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              MobileCardTitle(
                '关于 LuminaScale',
                trailing: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: p.track,
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: Text(
                    '1.2.0',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: p.textSecondary,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              MobileDisclosureRow(
                label: '系统兼容',
                value: 'Android 7.0 – 17 (API $_androidSdkInt)',
                showChevron: false,
              ),
              MobileDisclosureRow(
                label: '当前图形芯片',
                value: _gpuInfo.gpuName,
                showChevron: false,
              ),
              MobileDisclosureRow(
                label: 'GitHub 开源仓库',
                value: 'cxk-web/LuminaScale',
                valueAccent: true,
                onTap: () async {
                  const repoUrl = 'https://github.com/cxk-web/LuminaScale';
                  final ok = await AndroidMediaBridge.openExternalUrl(repoUrl);
                  if (!ok) {
                    await Clipboard.setData(const ClipboardData(text: repoUrl));
                    _showToast('已复制 GitHub 仓库链接，请在浏览器中打开');
                  }
                },
              ),
              MobileDisclosureRow(
                label: 'Releases 版本更新',
                value: '检查最新版',
                onTap: () async {
                  const relUrl =
                      'https://github.com/cxk-web/LuminaScale/releases/latest';
                  final ok = await AndroidMediaBridge.openExternalUrl(relUrl);
                  if (!ok) {
                    await Clipboard.setData(const ClipboardData(text: relUrl));
                    _showToast('已复制 Releases 链接，请在浏览器中打开');
                  }
                },
              ),
              MobileDisclosureRow(
                label: '使用协议与免责声明',
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const MobileDisclaimerScreen(readOnly: true),
                    ),
                  );
                },
              ),
              MobileDisclosureRow(
                label: '恢复默认设置',
                onTap: () async {
                  await _savePrefs(
                    const AppPreferences(disclaimerAccepted: true),
                  );
                  widget.onThemeModeChanged('system');
                  setState(() {
                    _imgScale = ScaleFactor.x2;
                    _blurFixMode = _BlurFixMode.auto;
                    _denoise = 0.0;
                    _sharpen = 0.15;
                    _demoire = 0.0;
                    _deblock = false;
                    _antiAlias = false;
                    _imgFormat = ImageFormatOut.png;
                    _imgQuality = 92;
                    _interpFactor = ScaleFactor.x2;
                    _interpHighQualityModel = false;
                    _interpQuality = _InterpQuality.standard;
                    _sceneCutEnabled = true;
                    _sceneCutThreshold = 35.0;
                    _interpCodec = VideoCodec.h264;
                    _interpExportQuality = _ExportQuality.high;
                    _interpKeepAudio = true;
                    _vidScale = ScaleFactor.x2;
                    _vidCodec = VideoCodec.h264;
                    _vidExportQuality = _ExportQuality.high;
                    _vidKeepAudio = true;
                  });
                  _showToast('已恢复默认设置');
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    if (!_prefs.disclaimerAccepted) {
      return MobileDisclaimerScreen(
        onAccept: () => _savePrefs(_prefs.copyWith(disclaimerAccepted: true)),
      );
    }

    final installedCount = _models.where((m) => m.isInstalled).length;
    return Scaffold(
      backgroundColor: p.canvas,
      body: SafeArea(
        bottom: false,
        child: Stack(
          children: [
            Column(
              children: [
                MobileBrandHeader(
                  vulkanReady: _gpuInfo.vulkanAvailable,
                  installedModelCount: installedCount,
                  onOpenModels: _openModelStudio,
                ),
                Expanded(
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 220),
                    switchInCurve: Curves.easeOutCubic,
                    switchOutCurve: Curves.easeInCubic,
                    transitionBuilder: (child, anim) {
                      return FadeTransition(
                        opacity: anim,
                        child: SlideTransition(
                          position: Tween<Offset>(
                            begin: const Offset(0, 0.025),
                            end: Offset.zero,
                          ).animate(anim),
                          child: child,
                        ),
                      );
                    },
                    child: KeyedSubtree(
                      key: ValueKey<int>(_tabIndex),
                      child: switch (_tabIndex) {
                        0 => _buildImageTab(),
                        1 => _buildInterpTab(),
                        2 => _buildVideoSrTab(),
                        _ => _buildSettingsTab(),
                      },
                    ),
                  ),
                ),
              ],
            ),
            Align(
              alignment: Alignment.bottomCenter,
              child: MobileBottomNavCapsule(
                currentIndex: _tabIndex,
                onTap: (idx) => setState(() => _tabIndex = idx),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
