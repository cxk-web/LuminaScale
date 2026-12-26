import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import '../../core/ffi/lumina_ncnn_ffi.dart';
import '../../core/models/media_models.dart';
import '../../core/services/android_media_bridge.dart';
import '../../core/services/history_service.dart';
import '../../core/services/live_telemetry_service.dart';
import '../../core/services/lumina_service.dart';
import '../../core/services/model_download_service.dart';
import '../../core/services/smart_learning_service.dart';
import '../../core/services/smart_recommender_service.dart';
import '../../core/services/video_chunk_resume_service.dart';
import '../../core/services/window_bridge.dart';
import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/lumina_feedback.dart';
import '../batch_queue/batch_queue_panel.dart';
import '../compare_viewer/split_compare_viewer.dart';
import '../device_check/device_check_dialog.dart';
import '../history/history_sheet.dart';
import '../media_inspector/media_spec_card.dart';
import '../model_hub/model_hub_sheet.dart';
import '../storage_gauge/storage_gauge_widget.dart';
import 'lumina_top_bar.dart';
import 'scale_selector.dart';
import 'output_controls.dart';
import 'settings_dialog.dart';
import 'compact_workbench.dart';
import 'video_trim_bar.dart';
import 'workbench_shortcuts.dart';
import 'workspace_deck.dart';
import '../../core/widgets/hud_language.dart';
import '../../core/services/app_preferences_service.dart';
import '../../core/services/audio_studio_service.dart'
    show AudioStudioSettings, audioFileExtensions;
import '../file_browser/lumina_file_browser_dialog.dart';
import '../audio_studio/audio_studio_page.dart';

/// Adaptive Windows 3-Column Darkroom Workbench & Android Single-Hand Sheet
/// with live Vulkan GPU probing, real-time AI comparison preview, and floating glass top bar.
class WorkbenchPage extends StatefulWidget {
  const WorkbenchPage({
    super.key,
    required this.isDarkMode,
    required this.onToggleTheme,
    this.onToggleThemeAt,
    this.initialTasks = const [],
    this.availableDiskBytes = -1,
    this.autoFirstRunSelfCheck = false,
    this.enableLiveTelemetry = true,
    this.preferences,
    this.initialEnglish = false,
    this.onLanguageChanged,
  });

  final bool isDarkMode;
  final VoidCallback onToggleTheme;
  final ValueChanged<Offset>? onToggleThemeAt;
  final List<QueueTaskItem> initialTasks;
  final int availableDiskBytes;
  final bool autoFirstRunSelfCheck;
  final bool enableLiveTelemetry;
  final AppPreferencesService? preferences;
  final ValueChanged<bool>? onLanguageChanged;
  final bool initialEnglish;

  @override
  State<WorkbenchPage> createState() => _WorkbenchPageState();
}

class _WorkbenchPageState extends State<WorkbenchPage> {
  final LuminaEngineService _service = LuminaEngineService();
  late List<QueueTaskItem> _tasks;
  String? _selectedId;
  EnhancementSettings _settings = const EnhancementSettings(
    preset: ContentPreset.auto,
    upscaleModelId: 'realesr-animevideov3',
    interpModelId: 'rife-v4.26',
  );
  List<ModelEntryView> _models = const [];
  final Map<String, SmartModelRecommendation> _smartRecsByTask = {};
  final _analyses = <(String, String, PerformancePriority, ScaleFactor, List<ModelEntryView>, int),
      Future<SmartModelRecommendation?>>{};
  final _moireChoices = <String, ({double strength, double sharp, bool gentle})>{};
  int _policyEpoch = 0;
  final Map<String, Set<String>> _rejectedModelsBySlot = {};
  final Set<String> _userTunedTaskIds = {};
  SmartModelRecommendation? get _smartRec => _smartRecsByTask[_selectedId];
  late final Future<void> _runtimeReady;
  int _availableDiskBytes = -1;
  bool _manualDedup = false;
  bool _manualTta = false;
  bool _manualBlend = false;
  NativeGpuInfo _gpuInfo = const NativeGpuInfo(
    gpuIndex: -1,
    gpuName: '检测 GPU 中...',
    vramBytes: 0,
    vulkanAvailable: false,
    recommendedTileSize: 256,
    nativeLibraryLoaded: false,
  );

  // Live AI comparison preview, video poster frame cache, hardware telemetry & Win32 window state
  final Map<String, LivePreviewOutcome> _previewCache = {};
  final Map<String, String> _videoPosterCache = {};
  final Set<String> _videoPosterInFlight = {};
  final Map<String, double> _videoPreviewFrac = {};
  final Set<String> _dismissedMoireTaskIds = {};
  final Set<String> _dismissedPortraitTaskIds = {};
  int _activePageIndex = 0;
  final GlobalKey<AudioStudioPageState> _audioStudioKey = GlobalKey();
  final GlobalKey<SplitCompareViewerState> _viewerKey = GlobalKey();
  bool _audioStudioRunning = false;
  AudioStudioSettings? _savedAudioSettings;
  List<SavedStudioPreset> _customPresets = const <SavedStudioPreset>[];
  WindowBounds? _windowBounds;
  Timer? _boundsSaveTimer;
  bool _blendPickerExpanded = false;
  String? _activeSliderHint;
  StreamSubscription<ModelDownloadEvent>? _bgDownloadEventSub;
  final Map<String, bool> _rlFeedbackGiven = {};
  bool _isPreviewRunning = false;
  int _previewSeq = 0;
  Future<void>? _activePreviewFuture;
  bool _isDraggingFiles = false;
  bool _isMaximized = false;
  LiveHardwareTelemetryController? _telemetryCtrl;

  bool _isBatchRunning = false;
  bool _isBatchStopping = false;
  bool _isBatchPaused = false;
  Completer<void>? _pauseResumeGate;
  int _batchStepIndex = 0;
  int _batchTotalCount = 0;
  int _activeRunToken = 0;
  Future<void>? _activeBatchFuture;
  int _idCounter = 1;
  int _historyCount = 0;
  bool _isExitConfirmOpen = false;
  bool _isReleasingPerformance = false;
  bool _isReleaseConfirmOpen = false;
  Timer? _etaTicker;
  String? _runningTaskId;
  DateTime? _runningTaskStartedAt;
  DateTime? _videoRateOriginAt;
  double _videoRateOriginProg = 0.0;
  double _runningEmaRate = 0.0; // progress fraction per second
  double _runningLastProg = 0.0;
  DateTime? _runningLastRateSampleAt;
  DateTime? _runningLastEtaTickAt;
  double _lastEtaProgress = 0;
  double? _lastComputedEtaSec;
  double _runningImageEstTotalSec = 8.0;
  int _lastUiProgressPaintMs = 0;
  final Map<String, double> _calibratedImageSecPerMp = {};


  @override
  void initState() {
    super.initState();
    _tasks = List.of(widget.initialTasks);
    _preferencesReady = _restorePreferences();
    unawaited(
      SmartLearningService.load().then((policy) {
        if (!mounted || policy.isEmpty) return;
        setState(() {
          _policyEpoch++;
          _smartRecsByTask.clear();
        });
        _analyzeSelected();
      }).catchError((_) {}),
    );
    _refreshDiskSpace();
    if (_tasks.isNotEmpty) {
      _selectedId = _tasks.first.id;
    }
    WindowsWindowBridge.attachListeners(
      onDragStateChanged: (dragging) {
        if (mounted && _isDraggingFiles != dragging) {
          setState(() => _isDraggingFiles = dragging);
        }
      },
      onFilesDropped: _handleDroppedPaths,
      onMaximizeChanged: (maximized) {
        if (mounted && _isMaximized != maximized) {
          setState(() => _isMaximized = maximized);
        }
      },
      onCloseRequested: _handleCloseRequested,
      onBoundsChanged: (bounds) {
        _windowBounds = bounds;
        _boundsSaveTimer?.cancel();
        _boundsSaveTimer = Timer(
          const Duration(milliseconds: 450),
          () => unawaited(_savePreferences()),
        );
      },
    );
    WindowsWindowBridge.setDarkMode(widget.isDarkMode);
    if (widget.enableLiveTelemetry) {
      _telemetryCtrl = LiveHardwareTelemetryController()..start();
    }
    _runtimeReady = _initRuntime();
    ModelDownloadManager.instance.addListener(_onBgDownloadStateChanged);
    _bgDownloadEventSub = ModelDownloadManager.instance.events.listen(
      _onBgDownloadEvent,
    );
    if (widget.autoFirstRunSelfCheck) {
      _maybeAutoRunFirstLaunchSelfCheck();
    }
  }

  void _onBgDownloadStateChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _onBgDownloadEvent(ModelDownloadEvent ev) async {
    if (!mounted) return;
    if (ev.succeeded) {
      final fresh = await _service.loadModelManifest();
      if (!mounted) return;
      setState(() {
        _models = fresh;
        _smartRecsByTask.clear();
      });
      _analyzeSelected();
      LuminaToast.show(
        context,
        _tr(
          '模型「${ev.modelName}」已后台下载完成，现可直接使用！',
          'Model "${ev.modelName}" finished downloading in background and is ready.',
        ),
        tone: LuminaToastTone.success,
      );
    } else if (!ev.cancelled && ev.error != null) {
      LuminaToast.show(
        context,
        _tr(
          '模型「${ev.modelName}」下载失败：${ev.error}',
          'Download failed for "${ev.modelName}": ${ev.error}',
        ),
        tone: LuminaToastTone.error,
      );
    }
  }

  @override
  void didUpdateWidget(covariant WorkbenchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isDarkMode != widget.isDarkMode) {
      WindowsWindowBridge.setDarkMode(widget.isDarkMode);
      unawaited(_savePreferences());
    }
  }

  @override
  void dispose() {
    ModelDownloadManager.instance.removeListener(_onBgDownloadStateChanged);
    unawaited(_bgDownloadEventSub?.cancel());
    _previewCache.clear();
    if (!_isPreviewRunning) _service.prunePreviews(_previewCache.values);
    _etaTicker?.cancel();
    _detailSeekTimer?.cancel();
    _boundsSaveTimer?.cancel();
    _telemetryCtrl?.dispose();
    unawaited(
      WindowsWindowBridge.setTaskbarProgress(TaskbarProgressState.none),
    );
    WindowsWindowBridge.setPreventClose(false);
    WindowsWindowBridge.detachListeners();
    super.dispose();
  }

  bool get _hasActiveWork =>
      _isBatchRunning ||
      _isBatchStopping ||
      _isPreviewRunning ||
      _audioStudioRunning ||
      _tasks.any((t) => t.status == JobStatus.running);

  String _activeWorkDescription() {
    if (_audioStudioRunning) {
      return _audioStudioKey.currentState
              ?.activeWorkSummary(english: _english) ??
          _tr('音频工坊：正在执行音频处理任务', 'Audio Studio: task running');
    }
    final running = _tasks
        .where((t) => t.status == JobStatus.running)
        .firstOrNull;
    if (running != null) {
      return _tr(
        '当前任务：${running.media.fileName}（${(running.progress * 100).toStringAsFixed(1)}%）',
        'Active task: ${running.media.fileName} (${(running.progress * 100).toStringAsFixed(1)}%)',
      );
    }
    if (_isBatchStopping) {
      return _tr(
        '正在停止批量处理并清理临时文件',
        'Stopping batch processing and cleaning up temp files',
      );
    }
    if (_isBatchRunning) {
      return _tr(
        '当前正在执行批量超分 / 补帧队列',
        'Running batch upscaling / interpolation queue',
      );
    }
    return _tr(
      '当前正在执行实时 AI 对比推理',
      'Running live AI comparison preview',
    );
  }

  List<String> _candidateResumeCacheDirs() {
    final dirs = <String>{};
    if (_settings.outputDir.isNotEmpty) dirs.add(_settings.outputDir);
    if (_lastBrowserDir.isNotEmpty) dirs.add(_lastBrowserDir);
    for (final t in _tasks) {
      final parent = File(t.media.path).parent.path;
      if (parent.isNotEmpty) dirs.add(parent);
    }
    return dirs.toList(growable: false);
  }

  Future<void> _handleReleasePerformance() async {
    if (!mounted || _isReleasingPerformance || _isReleaseConfirmOpen) return;

    if (_hasActiveWork) {
      _isReleaseConfirmOpen = true;
      final detail = _activeWorkDescription();
      final alreadyStopping = _isBatchStopping;
      try {
        final abortAndRelease = await showLuminaConfirmDialog(
          context: context,
          title: _tr('当前有任务正在运行', 'Active Task Running'),
          highlightLine: detail,
          message: alreadyStopping
              ? _tr(
                  '请稍候片刻，待当前任务安全收尾后软件会自动释放显卡显存与系统资源。',
                  'Please wait while the active job finishes safely; VRAM will be released automatically.',
                )
              : _tr(
                  '当前仍处于处理任务中，直接释放性能会中止正在进行的处理并丢弃未完成进度。\n'
                      '建议继续等待任务结束（完成后软件会自动释放显卡显存），或选择先中止任务再立即释放。',
                  'Freeing memory now will abort the running job and discard unfinished progress.\n'
                      'Wait for completion (VRAM is released automatically) or abort and release immediately.',
                ),
          cancelLabel: alreadyStopping
              ? _tr('知道了', 'Got it')
              : _tr('继续运行', 'Keep Running'),
          confirmLabel: alreadyStopping
              ? null
              : _tr('中止任务并释放', 'Abort & Release'),
          tone: LuminaToastTone.warning,
          destructive: true,
        );
        if (abortAndRelease != true || !mounted) return;
      } finally {
        _isReleaseConfirmOpen = false;
      }

      setState(() => _isReleasingPerformance = true);
      try {
        final batch = _activeBatchFuture;
        final preview = _activePreviewFuture;
        if (_isBatchRunning || _isBatchStopping) {
          _stopBatchProcessing();
        }
        if (_isPreviewRunning) {
          ++_previewSeq;
        }
        if (_audioStudioRunning) {
          await _audioStudioKey.currentState?.cancelActiveWork();
        }
        await Future.wait<void>([
          if (batch != null)
            batch.timeout(const Duration(seconds: 8), onTimeout: () {}),
          if (preview != null)
            preview.timeout(const Duration(seconds: 5), onTimeout: () {}),
        ]);
        if (!mounted) return;
        // Reset any stale running status if no live batch runner owned it.
        if (!_isBatchRunning &&
            _tasks.any((t) => t.status == JobStatus.running)) {
          setState(() {
            _tasks = _tasks
                .map((t) => t.status == JobStatus.running
                    ? t.copyWith(status: JobStatus.pending, progress: 0)
                    : t)
                .toList();
          });
          _syncWindowCloseGuard();
        }
        await _performResourceRelease(abortedWork: true);
      } finally {
        if (mounted) {
          setState(() => _isReleasingPerformance = false);
        }
      }
      return;
    }

    setState(() => _isReleasingPerformance = true);
    try {
      await _performResourceRelease(abortedWork: false);
    } finally {
      if (mounted) {
        setState(() => _isReleasingPerformance = false);
      }
    }
  }

  Future<void> _performResourceRelease({required bool abortedWork}) async {
    final clearedPreviews = _previewCache.length;
    if (mounted) {
      setState(() {
        _previewCache.clear();
        _analyses.clear();
      });
    } else {
      _previewCache.clear();
      _analyses.clear();
    }
    _service.prunePreviews(const []);

    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();

    final purgedResume = await VideoChunkResumeService.clearResumeCaches(
      _candidateResumeCacheDirs(),
    );
    final gpuStatus = await LuminaNcnnFfi.releaseGpuResourcesStatus();
    final trimmedRam = LuminaNcnnFfi.trimProcessWorkingSet();
    _telemetryCtrl?.refreshNow();

    if (!mounted) return;
    final prefix = abortedWork
        ? _tr('已中止当前任务并', 'Aborted active work & ')
        : _tr('已', '');
    final detailParts = <String>[
      if (gpuStatus == 0) _tr('归还 Vulkan 显存池', 'freed Vulkan VRAM pool'),
      if (clearedPreviews > 0)
        _tr('清理 $clearedPreviews 组预览图缓存', 'cleared $clearedPreviews preview caches'),
      if (!purgedResume.isEmpty)
        _tr(
          '清理 ${formatBytes(purgedResume.totalBytes)} 断点分片缓存',
          'purged ${formatBytes(purgedResume.totalBytes)} resume cache',
        ),
      if (trimmedRam) _tr('回收闲置系统内存', 'trimmed idle RAM'),
    ];
    final message = gpuStatus == 1
        ? _tr(
            '$prefix清理界面缓存，但仍有后台 GPU 推理尚未完全退出，请稍后再试',
            '${prefix}cleared UI cache, but a background GPU job is still winding down',
          )
        : _tr(
            '$prefix释放性能：${detailParts.isEmpty ? '已清理图像与显存缓存' : detailParts.join('、')}',
            '${prefix}Memory released: ${detailParts.isEmpty ? 'cleared image & VRAM caches' : detailParts.join(', ')}',
          );

    LuminaToast.show(
      context,
      message,
      tone: gpuStatus == 1 ? LuminaToastTone.warning : LuminaToastTone.success,
      icon: gpuStatus == 1
          ? Icons.warning_amber_rounded
          : Icons.cleaning_services_rounded,
    );
  }

  void _syncWindowCloseGuard() {
    WindowsWindowBridge.setPreventClose(_hasActiveWork || _isExitConfirmOpen);
    _telemetryCtrl?.setHighFrequency(_hasActiveWork);
  }

  Future<void> _handleCloseRequested() async {
    if (!mounted || _isExitConfirmOpen) return;
    if (!_hasActiveWork) {
      await WindowsWindowBridge.forceClose();
      return;
    }
    _isExitConfirmOpen = true;

    final statusDetail = _activeWorkDescription();

    try {
      final confirmExit = await showLuminaConfirmDialog(
        context: context,
        title: _tr('有任务正在处理中', 'Tasks In Progress'),
        highlightLine: statusDetail,
        message: _tr(
          '现在退出将立即中止后台处理并清理未完成文件，确定要退出 LuminaScale 吗？',
          'Exiting now will abort background processing and discard unfinished files. Exit LuminaScale?',
        ),
        cancelLabel: _tr('继续处理', 'Keep Working'),
        confirmLabel: _tr('中止并退出', 'Abort & Exit'),
        tone: LuminaToastTone.warning,
        destructive: true,
      );
      if (confirmExit == true && mounted) {
        final batch = _activeBatchFuture;
        final preview = _activePreviewFuture;
        if (_isBatchRunning || _isBatchStopping) _stopBatchProcessing();
        if (_isPreviewRunning) ++_previewSeq; // Ignore late preview results.
        if (_audioStudioRunning) {
          await _audioStudioKey.currentState?.cancelActiveWork();
        }
        await Future.wait<void>([
          if (batch != null)
            batch.timeout(const Duration(seconds: 8), onTimeout: () {}),
          if (preview != null)
            preview.timeout(const Duration(seconds: 5), onTimeout: () {}),
        ]);
        await WindowsWindowBridge.forceClose();
      }
    } finally {
      _isExitConfirmOpen = false;
      if (mounted) _syncWindowCloseGuard();
    }
  }

  void _refreshDiskSpace() {
    if (widget.availableDiskBytes >= 0) {
      _availableDiskBytes = widget.availableDiskBytes;
      return;
    }
    if (Platform.isAndroid) {
      final targetDir = AndroidMediaBridge.resolveWritableOutputDir(_settings.outputDir);
      unawaited(
        AndroidMediaBridge.getDiskFreeBytes(targetDir).then((free) {
          if (!mounted || free == null) return;
          if (_availableDiskBytes != free) {
            setState(() => _availableDiskBytes = free);
          }
        }),
      );
      return;
    }
    final dirs = _settings.outputDir.isNotEmpty
        ? {_settings.outputDir}
        : {
            for (final task in _tasks)
              if (task.status != JobStatus.completed)
                File(task.media.path).absolute.parent.path,
          };
    if (dirs.isEmpty) dirs.add(Directory.current.path);
    int? minimum;
    for (final dir in dirs) {
      final free = WindowsWindowBridge.diskFreeBytes(dir);
      if (free == null) {
        _availableDiskBytes = -1;
        return;
      }
      if (minimum == null || free < minimum) minimum = free;
    }
    _availableDiskBytes = minimum ?? -1;
  }

  late final _preferences = widget.preferences ?? AppPreferencesService();
  bool _compactHud = false;
  bool _adaptiveEngine = true;

  void _setAdaptiveEngine(bool enabled) {
    if (_adaptiveEngine == enabled) return;
    setState(() {
      if (enabled) {
        _settings = _settings.copyWith(preset: ContentPreset.auto);
      } else if (_settings.preset == ContentPreset.auto) {
        final rec = _smartRec;
        _settings = _settings.copyWith(
          preset: rec?.recommendedPreset ?? ContentPreset.photo,
          upscaleModelId: rec?.appliedUpscaleModelId ?? 'realesrgan-x4plus',
          tuning: rec?.tuningFor(_settings),
          dedupMode: _effective.dedupMode,
        );
      }
      _adaptiveEngine = enabled;
      _smartRecsByTask.clear();
    });
    if (enabled) _analyzeSelected();
    unawaited(_savePreferences());
  }
  late bool _english = widget.initialEnglish;

  String _tr(String zh, String en) => _english ? en : zh;

  void _changeHud(bool compact, bool english) {
    setState(() {
      _compactHud = compact;
      _english = english;
    });
    widget.onLanguageChanged?.call(english);
    unawaited(_savePreferences());
  }

  Future<void> _openSettings() async {
    await _preferencesReady;
    if (!mounted) return;
    await showLuminaDialog<void>(
      context: context,
      builder: (_) => SettingsDialog(
        compact: _compactHud,
        english: _english,
        adaptiveEngine: _adaptiveEngine,
        onAdaptiveChanged: _setAdaptiveEngine,
        onChanged: _changeHud,
        learningSummary: SmartLearningService.currentPolicy.summary,
        loadResumeCache: () => VideoChunkResumeService.inspectResumeCaches(
          _candidateResumeCacheDirs(),
        ),
        onClearResumeCache: () async {
          final cleared = await VideoChunkResumeService.clearResumeCaches(
            _candidateResumeCacheDirs(),
          );
          if (mounted) {
            LuminaToast.show(
              context,
              _tr(
                '已清理 ${cleared.jobCount} 组断点分片缓存（${formatBytes(cleared.totalBytes)}）',
                'Purged ${cleared.jobCount} resume cache job(s) (${formatBytes(cleared.totalBytes)})',
              ),
              tone: LuminaToastTone.success,
              icon: Icons.cleaning_services_rounded,
            );
          }
          return cleared;
        },
        onResetLearning: () async {
          await SmartLearningService.reset();
          if (!mounted) return;
          setState(() {
            _policyEpoch++;
            _rlFeedbackGiven.clear();
            _rejectedModelsBySlot.clear();
            _smartRecsByTask.clear();
          });
          _analyzeSelected();
          LuminaToast.show(
            context,
            _tr('已清空智能识别学习记忆', 'Cleared local RL memory'),
            tone: LuminaToastTone.info,
            duration: const Duration(seconds: 2),
            icon: Icons.psychology_rounded,
          );
        },
      ),
    );
  }

  late final Future<void> _preferencesReady;
  String _lastBrowserDir = '';

  Future<void> _restorePreferences() async {
    final saved = await _preferences.load();
    if (!mounted) return;
    if (_english != saved.english) widget.onLanguageChanged?.call(saved.english);
    final restoredAudio = saved.audioDefaults != null
        ? AudioStudioSettings.fromJson(
            saved.audioDefaults!,
            outputDir: _outputChanged ? _settings.outputDir : saved.outputDir,
          )
        : null;
    setState(() {
      _lastBrowserDir = saved.lastBrowserDir;
      _compactHud = saved.compactHud;
      _adaptiveEngine = saved.adaptiveEngine;
      _customPresets = saved.customPresets;
      _savedAudioSettings = restoredAudio;
      _windowBounds = WindowBounds.fromJson(saved.windowBounds);
      if (saved.upscalerDefaults != null) {
        _settings = _settings.applyDefaultsJson(saved.upscalerDefaults!);
      }
      if (!_adaptiveEngine && _settings.preset == ContentPreset.auto) {
        _smartRecsByTask.clear();
        _settings = _settings.copyWith(
          preset: ContentPreset.photo, upscaleModelId: 'realesrgan-x4plus',
        );
      }
      _english = saved.english;
      _settings = _settings.copyWith(
        outputDir: _outputChanged ? null : saved.outputDir,
        compatibilityMode: _modeChanged ? null : saved.compatibilityMode,
      );
      _refreshDiskSpace();
    });
    if (restoredAudio != null) {
      _audioStudioKey.currentState?.applySettings(restoredAudio);
    }
    final savedBounds = _windowBounds;
    if (savedBounds != null && Platform.isWindows) {
      unawaited(WindowsWindowBridge.setWindowBounds(savedBounds));
    }
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      LuminaFileBrowserDialog.prewarm(_lastBrowserDir);
    }
  }

  bool _outputChanged = false;
  bool _modeChanged = false;

  Future<void> _savePreferences() async {
    await _preferencesReady;
    try {
      await _preferences.save(AppPreferences(
        outputDir: _settings.outputDir,
        compatibilityMode: _settings.compatibilityMode,
        lastBrowserDir: _lastBrowserDir,
        adaptiveEngine: _adaptiveEngine,
        compactHud: _compactHud,
        english: _english,
        isDarkMode: widget.isDarkMode,
        upscalerDefaults: _settings.toDefaultsJson(),
        audioDefaults: _savedAudioSettings?.toJson(),
        customPresets: _customPresets,
        windowBounds: _windowBounds?.toJson(),
      ));
    } on FileSystemException {
      if (mounted) {
        LuminaToast.show(
          context,
          _tr('无法保存偏好设置，请检查缓存目录权限', 'Failed to save preferences'),
        );
      }
    }
  }

  void _setOutputDirectory(String path) {
    _outputChanged = true;
    setState(() {
      _settings = _settings.copyWith(outputDir: path);
      _refreshDiskSpace();
    });
    _savePreferences();
  }

  Future<void> _pickOutputDirectory() async {
    try {
      final uri = await FilePicker.pickDirectory(
        dialogTitle: _tr('选择超分 / 插帧成品输出目录', 'Choose output folder'),
      );
      if (uri == null || !mounted) return;
      final dirPath = uri.scheme == 'file'
          ? uri.toFilePath(windows: Platform.isWindows)
          : uri.toString();
      if (Platform.isAndroid && dirPath.startsWith('content://')) {
        if (mounted) {
          LuminaToast.show(
            context,
            _tr(
              'Android 成品将自动写入应用目录并同步保存至系统相册（Pictures/Movies/LuminaScale）',
              'On Android, outputs save to app storage and publish to Gallery automatically',
            ),
            tone: LuminaToastTone.info,
          );
        }
        return;
      }
      if (dirPath.isNotEmpty) {
        _setOutputDirectory(dirPath);
      }
    } catch (e) {
      if (mounted) {
        LuminaToast.show(
          context,
          '选择输出目录失败：$e',
          tone: LuminaToastTone.error,
        );
      }
    }
  }

  String _imageSpeedKey(EnhancementSettings cfg) =>
      '${cfg.upscaleModelId}_x${cfg.upscaleFactor.value}_dm${cfg.aiDemoireModelId}';

  double _estimateImageTotalSec(MediaSpec media, EnhancementSettings cfg) {
    final mp = (media.width * media.height) / 1e6;
    final key = _imageSpeedKey(cfg);
    final calibrated = _calibratedImageSecPerMp[key];
    if (calibrated != null && calibrated > 0.02) {
      return (mp * calibrated + 0.8).clamp(1.2, 600.0);
    }

    // Model-aware prior on desktop Vulkan GPU (self-calibrates after first completed image)
    double secPerMp;
    if (cfg.upscaleFactor == ScaleFactor.x1) {
      secPerMp = 0.25;
    } else if (cfg.upscaleModelId == 'anime4k-v4') {
      secPerMp = 0.18;
    } else if (cfg.upscaleModelId == 'upscayl-lite-4x' ||
        cfg.upscaleModelId == 'realesr-general-wdn-v3' ||
        cfg.upscaleModelId == 'realesr-animevideov3') {
      secPerMp = 0.65;
    } else if (cfg.upscaleModelId == 'realcugan-se' ||
        cfg.upscaleModelId == 'realcugan-pro' ||
        cfg.upscaleModelId == 'realesrgan-x4plus-anime' ||
        cfg.upscaleModelId == 'waifu2x-cunet') {
      secPerMp = 1.15;
    } else if (cfg.upscaleModelId == '4x-nmkd-siax') {
      secPerMp = 3.6;
    } else {
      // Standard 33MB 4x RRDBNet (UltraSharp / Remacri / UltraMix / Real-ESRGAN x4+)
      secPerMp = 2.4;
    }
    if (cfg.aiDemoireModelId.isNotEmpty) {
      secPerMp += 2.6;
    } else if (cfg.demoireStrength > 0.005) {
      secPerMp += 0.18;
    }
    if (cfg.effectiveImageFormat == ImageFormatOut.png && cfg.upscaleFactor.value >= 3) {
      secPerMp += 0.35;
    }
    return (mp * secPerMp + 1.4).clamp(1.5, 600.0);
  }

  void _startDynamicEtaTicker(
    String taskId,
    MediaSpec media,
    EnhancementSettings cfg,
  ) {
    _etaTicker?.cancel();
    _runningTaskId = taskId;
    _runningTaskStartedAt = DateTime.now();
    _videoRateOriginAt = null;
    _videoRateOriginProg = 0.0;
    _runningLastRateSampleAt = _runningTaskStartedAt;
    _runningLastEtaTickAt = null;
    _lastEtaProgress = 0;
    _runningLastProg = 0.01;
    _runningEmaRate = 0.0;
    _lastComputedEtaSec = null;
    final isVideo = media.kind == MediaKind.video;
    _runningImageEstTotalSec =
        isVideo ? 0.0 : _estimateImageTotalSec(media, cfg);

    _etaTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !_isBatchRunning || _runningTaskId != taskId) {
        _etaTicker?.cancel();
        return;
      }
      final idx = _tasks.indexWhere((t) => t.id == taskId);
      if (idx == -1 || _tasks[idx].status != JobStatus.running) return;
      final cur = _tasks[idx];
      final now = DateTime.now();
      final elapsedSec =
          now.difference(_runningTaskStartedAt!).inMilliseconds / 1000.0;

      if (!isVideo) {
        // Monotonic linear countdown up to 92%, then graceful "收尾中…" (etaSeconds = -1)
        // instead of hyperbolic inflation that counts UP!
        final estTotal = _runningImageEstTotalSec;
        double nextProg;
        int nextEta;
        if (elapsedSec <= estTotal * 0.92) {
          nextProg = (0.04 + 0.88 * (elapsedSec / estTotal)).clamp(0.04, 0.92);
          nextEta = (estTotal - elapsedSec).ceil().clamp(1, 86400);
        } else {
          final over = elapsedSec - estTotal * 0.92;
          nextProg = (0.92 + 0.05 * (1.0 - 1.0 / (1.0 + over / 12.0)))
              .clamp(0.92, 0.97);
          nextEta = -1; // Rendered as "收尾中…"
        }
        setState(() {
          _updateTaskById(
            taskId,
            (t) => t.copyWith(progress: nextProg, etaSeconds: nextEta),
          );
        });
        return;
      }

      // Only interpolate for three seconds after a real progress advance,
      // but always tick UI once per second so the elapsed clock stays live!
      final anchor = _runningLastEtaTickAt;
      final estimate = _lastComputedEtaSec;
      int? nextEta = cur.etaSeconds;
      if (anchor != null && estimate != null && estimate > 0) {
        final elapsed = now.difference(anchor).inMilliseconds / 1000;
        if (elapsed <= 3 && estimate - elapsed >= 1.5) {
          nextEta = (estimate - elapsed).round().clamp(2, 86400);
        }
      }
      setState(() {
        if (nextEta != null && nextEta != cur.etaSeconds) {
          _updateTaskById(taskId, (t) => t.copyWith(etaSeconds: nextEta));
        }
      });
    });
  }

  int? _updateEmaAndComputeEta(double p, {required bool isVideo}) {
    if (!isVideo) {
      // Single-image tasks are driven cleanly by the calibrated monotonic ticker
      final elapsed = _runningTaskStartedAt != null
          ? DateTime.now().difference(_runningTaskStartedAt!).inMilliseconds /
              1000.0
          : 0.0;
      if (p >= 0.995) return 0;
      final rem = (_runningImageEstTotalSec - elapsed).ceil();
      return rem >= 1 ? rem : -1;
    }

    final now = DateTime.now();
    // Anchor steady-state video clock at the first real frame progress (p >= 0.02)
    // so one-time model load & Vulkan shader compilation never distort per-frame ETA!
    if (_videoRateOriginAt == null && p >= 0.015) {
      _videoRateOriginAt = now;
      _videoRateOriginProg = p;
      _runningLastProg = p;
      _lastEtaProgress = p;
      _runningLastRateSampleAt = now;
      return null;
    }

    if (p <= _lastEtaProgress) return null;
    _lastEtaProgress = p;
    if (_runningLastRateSampleAt != null && p > _runningLastProg + 0.0005) {
      final dt = now.difference(_runningLastRateSampleAt!).inMilliseconds / 1000.0;
      if (dt >= 0.08) {
        final instantRate = (p - _runningLastProg) / dt;
        _runningEmaRate = _runningEmaRate <= 0
            ? instantRate
            : (_runningEmaRate * 0.78 + instantRate * 0.22);
        _runningLastProg = p;
        _runningLastRateSampleAt = now;
      }
    }

    if (p >= 0.995) {
      _lastComputedEtaSec = 0;
      return 0;
    }

    // Blend steady-state average rate since Frame 1 (60%) + recent EMA rate (40%)
    double effectiveRate = _runningEmaRate;
    if (_videoRateOriginAt != null && p > _videoRateOriginProg + 0.002) {
      final steadySec =
          now.difference(_videoRateOriginAt!).inMilliseconds / 1000.0;
      if (steadySec >= 0.25) {
        final steadyRate = (p - _videoRateOriginProg) / steadySec;
        effectiveRate = _runningEmaRate > 1e-5
            ? (steadyRate * 0.60 + _runningEmaRate * 0.40)
            : steadyRate;
      }
    }

    if (effectiveRate > 1e-5) {
      final etaSec = (1.0 - p) / effectiveRate;
      _runningLastEtaTickAt = now;
      _lastComputedEtaSec = etaSec;
      return etaSec < 1.0 ? -1 : etaSec.round().clamp(1, 86400);
    }
    return null;
  }

  Future<void> _maybeAutoRunFirstLaunchSelfCheck() async {
    try {
      final baseDir = Platform.isWindows
          ? (Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path)
          : Platform.isAndroid
              ? (AndroidMediaBridge.filesDir ?? Directory.systemTemp.path)
              : Directory.systemTemp.path;
      final marker = File(
        '$baseDir${Platform.pathSeparator}LuminaScale${Platform.pathSeparator}first_run_selfcheck.v1',
      );
      if (await marker.exists()) return;
      await marker.parent.create(recursive: true);
      await marker.writeAsString(DateTime.now().toIso8601String());
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openDeviceSelfCheck();
      });
    } catch (_) {}
  }

  void _switchWorkspace(int idx) {
    final next = idx.clamp(0, 1);
    if (_activePageIndex == next) return;
    if (_activePageIndex == 1 && next == 0) {
      unawaited(_audioStudioKey.currentState?.pausePlayback());
    } else if (_activePageIndex == 0 && next == 1) {
      _viewerKey.currentState?.pauseVideoPlayback();
    }
    setState(() => _activePageIndex = next);
  }

  Future<void> _sendTaskToAudioStudio(QueueTaskItem task) async {
    final preferredPath =
        (task.outputPath != null && File(task.outputPath!).existsSync())
            ? task.outputPath!
            : task.media.path;
    _switchWorkspace(1);
    await _audioStudioKey.currentState?.importDroppedPaths([preferredPath]);
    if (!mounted) return;
    LuminaToast.show(
      context,
      _tr(
        '已将「${task.media.fileName}」发送到音频工坊',
        'Sent "${task.media.fileName}" to Audio Studio',
      ),
      tone: LuminaToastTone.info,
      icon: Icons.graphic_eq_rounded,
    );
  }

  Future<void> _handleDroppedPaths(List<String> rawPaths) async {
    if (_activePageIndex == 1) {
      await _audioStudioKey.currentState?.importDroppedPaths(rawPaths);
      return;
    }
    final supported = Set<String>.from(mediaExtensions);
    final audioExts = Set<String>.from(audioFileExtensions);
    final result = await Isolate.run(() {
      final mediaOut = <String>[];
      final audioOut = <String>[];
      String extOf(String path) {
        final dot = path.lastIndexOf('.');
        if (dot < 0 || dot >= path.length - 1) return '';
        return path.substring(dot + 1).toLowerCase();
      }

      void classify(String path) {
        final ext = extOf(path);
        if (supported.contains(ext)) {
          mediaOut.add(path);
        } else if (audioExts.contains(ext)) {
          audioOut.add(path);
        }
      }

      for (final raw in rawPaths) {
        final type = FileSystemEntity.typeSync(raw);
        if (type == FileSystemEntityType.directory) {
          try {
            for (final entity in Directory(raw).listSync(recursive: true)) {
              if (entity is File) classify(entity.path);
            }
          } catch (_) {}
        } else if (type == FileSystemEntityType.file) {
          classify(raw);
        }
      }
      return (media: mediaOut, audio: audioOut);
    });

    if (result.media.isEmpty && result.audio.isNotEmpty) {
      _switchWorkspace(1);
      await _audioStudioKey.currentState?.importDroppedPaths(result.audio);
      if (mounted) {
        LuminaToast.show(
          context,
          _tr(
            '检测到 ${result.audio.length} 个音频文件，已自动切换并导入音频工坊',
            'Detected ${result.audio.length} audio file(s) — routed to Audio Studio',
          ),
          tone: LuminaToastTone.info,
          icon: Icons.graphic_eq_rounded,
        );
      }
      return;
    }

    if (result.media.isEmpty) {
      if (mounted) {
        LuminaToast.show(
          context,
          _tr(
            '未发现受支持的图片、视频或音频格式（支持 PNG/JPG/WebP/MP4/MKV/MOV/MP3/WAV/FLAC 等）',
            'No supported image, video, or audio files found',
          ),
          tone: LuminaToastTone.warning,
        );
      }
      return;
    }

    await _importPaths(result.media, viaDrop: true);
    if (result.audio.isNotEmpty) {
      unawaited(_audioStudioKey.currentState?.importDroppedPaths(result.audio));
    }
  }

  Future<void> _importPaths(List<String> paths, {bool viaDrop = false}) async {
    final validPaths = paths.where((p) => p.isNotEmpty).toList(growable: false);
    if (validPaths.isEmpty) return;

    // Parallel bounded-concurrency probing (up to 6 workers) with progressive
    // UI flushes so imported items appear immediately instead of blocking 2-3s.
    const maxWorkers = 6;
    final workerCount = math.min(maxWorkers, validPaths.length);
    final results = List<MediaSpec?>.filled(validPaths.length, null);
    final doneFlags = List<bool>.filled(validPaths.length, false);
    int nextToProbe = 0;
    int nextToFlush = 0;
    int totalAdded = 0;
    int totalSkipped = 0;
    String? firstAddedId;
    String? lastAddedId;
    DateTime lastFlushAt = DateTime.fromMillisecondsSinceEpoch(0);

    void flushReady({bool force = false}) {
      if (!mounted) return;
      final now = DateTime.now();
      if (!force &&
          totalAdded > 0 &&
          now.difference(lastFlushAt).inMilliseconds < 50) {
        return;
      }
      final batch = <QueueTaskItem>[];
      while (nextToFlush < validPaths.length && doneFlags[nextToFlush]) {
        final spec = results[nextToFlush];
        if (spec != null) {
          final id =
              'job_${DateTime.now().millisecondsSinceEpoch}_${_idCounter++}';
          batch.add(
            QueueTaskItem(id: id, media: spec, status: JobStatus.pending),
          );
          firstAddedId ??= id;
          lastAddedId = id;
        } else {
          totalSkipped++;
        }
        nextToFlush++;
      }
      if (batch.isEmpty) return;
      final isFirstFlush = totalAdded == 0;
      totalAdded += batch.length;
      lastFlushAt = now;
      setState(() {
        _tasks.addAll(batch);
        if (isFirstFlush || force) {
          _selectedId = lastAddedId ?? firstAddedId ?? _selectedId;
        }
        _refreshDiskSpace();
      });
      if (isFirstFlush) {
        _analyzeSelected();
      }
    }

    Future<void> worker() async {
      while (true) {
        final idx = nextToProbe++;
        if (idx >= validPaths.length) return;
        try {
          results[idx] = await _service.probeLocalFile(validPaths[idx]);
        } catch (_) {
          results[idx] = null;
        }
        doneFlags[idx] = true;
        flushReady();
      }
    }

    await Future.wait(List.generate(workerCount, (_) => worker()));
    flushReady(force: true);

    if (!mounted) return;
    if (totalSkipped > 0) {
      LuminaToast.show(
        context,
        _tr(
          '已跳过 $totalSkipped 个无法读取的文件，请检查格式和解码器。',
          'Skipped $totalSkipped unreadable files. Check the format and decoder.',
        ),
        tone: LuminaToastTone.error,
      );
    }
    if (totalAdded > 0) {
      if (_selectedId != lastAddedId && lastAddedId != null) {
        setState(() => _selectedId = lastAddedId);
      }
      _analyzeSelected();
      if (viaDrop) {
        LuminaToast.show(
          context,
          '已通过鼠标拖放导入 $totalAdded 个素材',
          tone: LuminaToastTone.success,
          duration: const Duration(seconds: 2),
        );
      }
    }
  }

  Future<void> _initRuntime() async {
    final modelsFuture = _service.loadModelManifest().catchError(
      (_) => const <ModelEntryView>[],
    );
    final gpuFuture = LuminaNcnnFfi.probeGpu().catchError(
      (_) => const NativeGpuInfo(
        gpuIndex: -1,
        gpuName: 'CPU Fallback',
        vramBytes: 0,
        vulkanAvailable: false,
        recommendedTileSize: 128,
        nativeLibraryLoaded: false,
      ),
    );
    final historyFuture = HistoryService.loadHistory().catchError(
      (_) => const <HistoryRecord>[],
    );
    final results = await Future.wait([modelsFuture, gpuFuture, historyFuture]);
    try {
      await _preferencesReady;
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _models = results[0] as List<ModelEntryView>;
      _gpuInfo = results[1] as NativeGpuInfo;
      _telemetryCtrl?.preferredGpuName =
          _gpuInfo.gpuIndex >= 0 ? _gpuInfo.gpuName : null;
      _historyCount = (results[2] as List<HistoryRecord>).length;
    });
    _analyzeSelected();
  }

  void _analyzeSelected() {
    final task = _selectedTask;
    if (task == null) return;
    if (task.media.kind == MediaKind.video || needsImagePreview(task.media.path) ||
        needsImagePreview(task.outputPath ?? '')) {
      _ensureVideoPostersFor(task);
    }
    if (!_adaptiveEngine || _smartRec != null || _models.isEmpty) return;
    unawaited(_recommend(task, _settings.performancePriority, _settings.upscaleFactor, _models));
  }

  String _posterKey(String path, double frac) =>
      '$path@${(frac * 20).round()}';

  void _ensureVideoPostersFor(QueueTaskItem task) {
    final frac = _videoPreviewFrac[task.id] ?? 0.15;
    final dur = task.media.durationSecs ?? 4.0;
    final posSec = dur > 0.2 ? (dur * frac).clamp(0.0, dur - 0.05) : 0.0;

    void fetchOne(String videoPath) {
      if (videoPath.isEmpty || !File(videoPath).existsSync()) return;
      if (task.media.kind == MediaKind.image && !needsImagePreview(videoPath)) return;
      final key = _posterKey(videoPath, frac);
      if (_videoPosterCache.containsKey(key) ||
          _videoPosterInFlight.contains(key)) {
        return;
      }
      _videoPosterInFlight.add(key);
      unawaited(
        _service
            .extractVideoPreviewFrame(videoPath, positionSecs: posSec)
            .then((poster) {
          _videoPosterInFlight.remove(key);
          if (!mounted || poster == null) return;
          setState(() {
            _videoPosterCache[key] = poster;
            while (_videoPosterCache.length > 40) {
              _videoPosterCache.remove(_videoPosterCache.keys.first);
            }
          });
        }).catchError((_) {
          _videoPosterInFlight.remove(key);
        }),
      );
    }

    fetchOne(task.media.path);
    if (task.status == JobStatus.completed && task.outputPath != null) {
      fetchOne(task.outputPath!);
    }
  }

  Timer? _detailSeekTimer;
  void _onVideoSeekFractionChanged(QueueTaskItem task, double frac) {
    final clamped = frac.clamp(0.0, 1.0);
    setState(() => _videoPreviewFrac[task.id] = clamped);
    _ensureVideoPostersFor(task);
    _detailSeekTimer?.cancel();
    if (_regions.containsKey(task.id)) {
      _detailSeekTimer = Timer(const Duration(milliseconds: 280), () async {
        await _activePreviewFuture;
        if (mounted && _selectedId == task.id && _regions.containsKey(task.id) &&
            _videoPreviewFrac[task.id] == clamped && !_isBatchRunning) {
          await _runLiveAiPreview();
        }
      });
    }
  }

  void _openVideoExternal(String path) {
    if (!File(path).existsSync()) return;
    if (Platform.isAndroid) {
      unawaited(AndroidMediaBridge.openOrShareFile(path));
      return;
    }
    if (Platform.isWindows) {
      unawaited(
        Process.start(
          'explorer.exe',
          [File(path).absolute.path],
          mode: ProcessStartMode.detached,
        ).then<void>((_) {}, onError: (_) {}),
      );
    }
  }

  String _rejectionSlotKey(
    String taskId,
    PerformancePriority priority,
    ScaleFactor scale,
  ) => '$taskId|${priority.name}|${scale.value}';

  String _feedbackKey(String taskId, SmartModelRecommendation rec) =>
      '$taskId:${rec.appliedUpscaleModelId}:${rec.appliedPriority.name}:${rec.scale.value}';

  Future<SmartModelRecommendation?> _recommend(
    QueueTaskItem task,
    PerformancePriority priority,
    ScaleFactor scale,
    List<ModelEntryView> catalog,
  ) {
    final epoch = _policyEpoch;
    final key = (task.id, task.media.path, priority, scale, catalog, epoch);
    return _analyses.putIfAbsent(
      key,
      () => _analyzeTask(task, priority, scale, catalog, epoch).whenComplete(() {
        _analyses.remove(key);
      }),
    );
  }

  Future<SmartModelRecommendation?> _analyzeTask(
    QueueTaskItem task,
    PerformancePriority priority,
    ScaleFactor scale,
    List<ModelEntryView> catalog,
    int epoch,
  ) async {
    final id = task.id;
    final path = task.media.path;
    final rejected = Set<String>.unmodifiable(
      _rejectedModelsBySlot[_rejectionSlotKey(id, priority, scale)] ?? const {},
    );
    final SmartModelRecommendation rec;
    try {
      rec = await SmartRecommenderService.recommendFor(
        media: task.media,
        scale: scale,
        catalog: catalog,
        priority: priority,
        excludeModelIds: rejected,
      );
    } catch (_) {
      return null;
    }
    if (mounted &&
        identical(catalog, _models) &&
        _adaptiveEngine &&
        scale == _settings.upscaleFactor &&
        priority == _settings.performancePriority &&
        _tasks.any((t) => t.id == id && t.media.path == path)) {
      if (epoch == _policyEpoch) {
        setState(() => _smartRecsByTask[id] = rec);
      } else if (_selectedId == id && _smartRecsByTask[id] == null) {
        // Policy epoch advanced mid-flight: re-run analysis for the active task cleanly.
        scheduleMicrotask(_analyzeSelected);
      }
    }
    return rec;
  }

  EnhancementSettings _forTask(
    EnhancementSettings common,
    QueueTaskItem task,
    SmartModelRecommendation? rec,
    ({double strength, double sharp, bool gentle})? choice,
    List<ModelEntryView> catalog,
    bool manualDedup, {
    bool manualTta = false,
    bool manualBlend = false,
  }) {
    final override = task.settingsOverride;
    if (override != null) {
      return override.outputDir.isEmpty && common.outputDir.isNotEmpty
          ? override.copyWith(outputDir: common.outputDir)
          : override;
    }
    var cfg = common;
    if (common.preset == ContentPreset.auto && rec != null) {
      final isImg = task.media.kind == MediaKind.image;
      final useSmartTta = isImg && !manualTta;
      final useSmartBlend = isImg && !manualBlend;
      cfg = common.copyWith(
        tuning: rec.tuningFor(common),
        sharpenStrength: rec.sharpenFor(common),
        denoiseStrength: rec.denoiseFor(common),
        upscaleModelId: rec.appliedUpscaleModelId,
        dedupMode: task.media.kind == MediaKind.video && !manualDedup
            ? rec.recommendedDedup
            : common.dedupMode,
        imageTtaMode: useSmartTta ? rec.recommendedTtaMode : common.imageTtaMode,
        blendModelId: useSmartBlend
            ? rec.recommendedBlendModelId
            : common.blendModelId,
        blendAlpha: useSmartBlend && rec.recommendedBlendModelId.isNotEmpty
            ? rec.recommendedBlendAlpha
            : common.blendAlpha,
      );
    }
    if (choice == null) return cfg;
    final gentle = choice.gentle &&
        cfg.performancePriority == PerformancePriority.quality &&
        (cfg.upscaleModelId == 'high-fidelity-4x' ||
            cfg.upscaleModelId == 'ultrasharp-4x' ||
            cfg.upscaleModelId == 'realesrgan-x4plus') &&
        catalog.any((m) => m.id == 'remacri-4x' && m.isInstalled);
    return cfg.copyWith(
      demoireStrength: choice.strength,
      sharpenStrength: choice.sharp,
      upscaleModelId: gentle ? 'remacri-4x' : cfg.upscaleModelId,
    );
  }

  EnhancementSettings get _effective {
    final task = _selectedTask;
    if (task == null) return _settings;
    return _forTask(
      _settings,
      task,
      _smartRec,
      _moireChoices[task.id],
      _models,
      _manualDedup,
      manualTta: _manualTta,
      manualBlend: _manualBlend,
    );
  }

  void _selectTask(String id) {
    setState(() => _selectedId = id);
    _analyzeSelected();
  }

  void _removeTask(String id) => _removeTasks({id});

  void _clearCompleted() => _removeTasks({
        for (final task in _tasks)
          if (task.status == JobStatus.completed) task.id,
      });

  void _removeTasks(Set<String> ids) {
    setState(() {
      _tasks.removeWhere((task) {
        final id = task.id;
        if (!ids.contains(id) || task.status == JobStatus.running) return false;
        _smartRecsByTask.remove(id);
        _dismissedMoireTaskIds.remove(id);
        _dismissedPortraitTaskIds.remove(id);
        _moireChoices.remove(id);
        _regions.remove(id);
        _videoPreviewFrac.remove(id);
        _userTunedTaskIds.remove(id);
        _rlFeedbackGiven.removeWhere((key, _) => key.startsWith('$id:'));
        _rejectedModelsBySlot.removeWhere((key, _) => key.startsWith('$id|'));
        _previewCache.removeWhere((key, _) => key.startsWith('$id:'));
        if (_selectedId == id) _selectedId = null;
        return true;
      });
      _selectedId ??= _tasks.firstOrNull?.id;
      _refreshDiskSpace();
    });
    if (!_isPreviewRunning) _service.prunePreviews(_previewCache.values);
    _analyzeSelected();
  }

  void _setPerformancePriority(PerformancePriority priority) {
    if (_settings.performancePriority == priority) return;
    final sel = _selectedTask;
    setState(() {
      _smartRecsByTask.clear();
      final nextModelId = !_adaptiveEngine || _settings.preset == ContentPreset.auto
          ? _settings.upscaleModelId
          : SmartRecommenderService.selectPresetModel(
              preset: _settings.preset,
              priority: priority,
              catalog: _models,
            );
      _settings = _settings.copyWith(
        performancePriority: priority,
        upscaleModelId: nextModelId,
      );
    });
    unawaited(_savePreferences());
    if (sel != null) {
      _analyzeSelected();
    } else if (_settings.preset == ContentPreset.auto && _models.isNotEmpty) {
      setState(() {
        _settings = _settings.copyWith(
          upscaleModelId: SmartRecommenderService.selectPresetModel(
            preset: ContentPreset.auto,
            priority: priority,
            catalog: _models,
          ),
        );
      });
    }
  }

  void _applySmartRecommendation(SmartModelRecommendation rec) {
    final wasManual = _settings.preset != ContentPreset.auto;
    final selId = _selectedId;
    setState(() {
      _manualDedup = false;
      _manualTta = false;
      _manualBlend = false;
      if (selId != null) {
        _rejectedModelsBySlot.remove(
          _rejectionSlotKey(selId, rec.appliedPriority, rec.scale),
        );
      }
      _settings = _settings.copyWith(
        preset: ContentPreset.auto,
        interpFactor: _selectedTask?.media.kind == MediaKind.video &&
                _settings.targetFps == null
            ? rec.recommendedInterpFactor
            : _settings.interpFactor,
        dedupMode: _selectedTask?.media.kind == MediaKind.video
            ? rec.recommendedDedup
            : _settings.dedupMode,
      );
    });
    if (wasManual && rec.sceneKey.isNotEmpty) {
      unawaited(
        SmartLearningService.recordExplicitFeedback(
          sceneKey: rec.sceneKey,
          priority: rec.appliedPriority,
          scale: rec.scale,
          modelId: rec.appliedUpscaleModelId,
          positive: true,
        ).then((_) {
          if (mounted) _policyEpoch++;
        }),
      );
    }
  }

  Future<void> _giveSmartFeedback(
    String taskId,
    SmartModelRecommendation rec, {
    required bool positive,
  }) async {
    if (rec.sceneKey.isEmpty) return;
    final fbKey = _feedbackKey(taskId, rec);
    final slotKey = _rejectionSlotKey(taskId, rec.appliedPriority, rec.scale);
    await SmartLearningService.recordExplicitFeedback(
      sceneKey: rec.sceneKey,
      priority: rec.appliedPriority,
      scale: rec.scale,
      modelId: rec.appliedUpscaleModelId,
      positive: positive,
    );
    if (!mounted || !_tasks.any((t) => t.id == taskId)) return;

    if (positive) {
      setState(() {
        _policyEpoch++;
        _rlFeedbackGiven[fbKey] = true;
        _rejectedModelsBySlot.remove(slotKey);
      });
      LuminaToast.show(
        context,
        '已强化学习当前策略',
        tone: LuminaToastTone.success,
        duration: const Duration(seconds: 2),
        icon: Icons.thumb_up_alt_rounded,
      );
      return;
    }

    // Check installed eligible alternatives using SmartRecommenderService.supportsScale
    // so waifu2x-cunet / realcugan-pro / custom nativeScale rules stay 100% consistent.
    final allowedCats = rec.recommendedPreset == ContentPreset.photo
        ? const {'photo_sr'}
        : const {'anime_sr', 'shader', 'shader_sr'};
    final installedInCategory = _models
        .where(
          (m) =>
              m.isInstalled &&
              allowedCats.contains(m.category) &&
              SmartRecommenderService.supportsScale(m, rec.scale),
        )
        .map((m) => m.id)
        .toSet();

    if (installedInCategory.length <= 1) {
      setState(() {
        _policyEpoch++;
        _rlFeedbackGiven[fbKey] = false;
      });
      LuminaToast.show(
        context,
        '当前类别暂无其他已安装模型，可前往模型中心下载',
        tone: LuminaToastTone.info,
        duration: const Duration(seconds: 3),
        icon: Icons.hub_outlined,
      );
      return;
    }

    final rejected = _rejectedModelsBySlot.putIfAbsent(slotKey, () => <String>{});
    rejected.add(rec.appliedUpscaleModelId);
    final exhausted = installedInCategory.every(rejected.contains);
    if (exhausted) {
      rejected.clear();
    }

    setState(() {
      _policyEpoch++;
      _rlFeedbackGiven[fbKey] = false;
      _smartRecsByTask.removeWhere(
        (id, r) => id == taskId || r.sceneKey == rec.sceneKey,
      );
    });
    LuminaToast.show(
      context,
      exhausted
          ? '已遍历全部可用推荐方案，已重置候选列表'
          : '已降低该方案权重，正在切换下一推荐',
      tone: LuminaToastTone.info,
      duration: const Duration(seconds: 2),
      icon: Icons.autorenew_rounded,
    );
    _analyzeSelected();
  }

  QueueTaskItem? get _selectedTask {
    if (_tasks.isEmpty) return null;
    for (final t in _tasks) {
      if (t.id == _selectedId) return t;
    }
    return _tasks.first;
  }

  final _regions = <String, Offset>{};
  int _adjustRevision = 0;
  Future<void> _refreshTuningPreview(bool rebuild) async {
    final id = _selectedId;
    if (id == null || !_previewCache.keys.any((k) => k.startsWith('$id:')) && !_isPreviewRunning) return;
    final revision = ++_adjustRevision;
    await _activePreviewFuture;
    if (!mounted || revision != _adjustRevision || id != _selectedId) return;
    if (rebuild || !_previewCache.containsKey(_previewKey(id))) {
      await _runLiveAiPreview();
    } else {
      await _reapplyLivePreviewPostprocess();
    }
  }

  String _previewKey(String taskId, [EnhancementSettings? cfg]) {
    final s = cfg ?? _effective;
    final dmBucket = (s.demoireStrength * 100).round();
    final blendBucket = (s.blendAlpha * 100).round();
    final faceBucket = s.faceRestoreEnabled
        ? '${(s.faceRestoreStrength * 100).round()}_${(s.faceFidelityW * 100).round()}_${(s.faceGrainMatch * 100).round()}'
        : '0';
    final oldBucket = s.oldPhotoRestoreEnabled
        ? '${(s.oldPhotoScratchStrength * 100).round()}_${(s.oldPhotoToneStrength * 100).round()}'
        : '0';
    return '$taskId:${s.upscaleModelId}_b${s.blendModelId}_${blendBucket}_fr${faceBucket}_op${oldBucket}_${s.upscaleFactor.value}_${s.performancePriority.name}_dm${dmBucket}_${s.aiDemoireModelId}_${s.tuning.ai}_${s.tuning.texture}_${_regions[taskId]?.dx}_${_regions[taskId]?.dy}_${_videoPreviewFrac[taskId]}';
  }

  void _applyMoireRemovalChoice({
    required String taskId,
    required double strength,
    bool preferGentleModel = false,
  }) {
    final task = _selectedTask;
    if (task == null || task.id != taskId) return;
    final prevHadPreview = _previewCache.containsKey(_previewKey(task.id));
    setState(() {
      _moireChoices[task.id] = (
        strength: strength,
        sharp: _settings.sharpenStrength.clamp(0.0, strength >= 0.6 ? 0.05 : 0.08),
        gentle: preferGentleModel,
      );
    });
    unawaited(
      SmartLearningService.recordMoireFeedback(
        accepted: true,
        chosenStrength: strength,
      ),
    );
    LuminaToast.show(
      context,
      strength >= 0.6
          ? '已开启强效超分前去摩尔纹 (${(strength * 100).round()}%) 并自动收敛 USM 锐化以防网纹硬化'
          : '已开启轻度去丝袜彩纹 (${(strength * 100).round()}%)，保留自然细腻网眼',
      tone: LuminaToastTone.info,
      duration: const Duration(seconds: 2),
      icon: Icons.grid_off_rounded,
    );
    if (prevHadPreview) {
      unawaited(_runLiveAiPreview());
    }
  }

  void _changeFilter({double? strength, double? sharp}) {
    final id = _selectedId;
    final choice = _moireChoices[id];
    if (id != null && choice != null) {
      _moireChoices[id] = (
        strength: strength ?? choice.strength,
        sharp: sharp ?? choice.sharp,
        gentle: choice.gentle && strength != 0,
      );
    } else {
      _settings = _settings.copyWith(
        demoireStrength: strength,
        sharpenStrength: sharp,
      );
    }
  }

  void _cachePreview(QueueTaskItem task, String key, LivePreviewOutcome value) {
    if (!_tasks.any((t) => t.id == task.id && t.media.path == task.media.path)) {
      return;
    }
    setState(() {
      _previewCache.removeWhere((k, _) => k.startsWith('${task.id}:'));
      _previewCache[key] = value;
      while (_previewCache.length > 8) {
        _previewCache.remove(_previewCache.keys.first);
      }
    });
  }

  void _finishPreview(Completer<void> done) {
    if (!done.isCompleted) done.complete();
    if (_activePreviewFuture != done.future) return;
    _activePreviewFuture = null;
    _service.prunePreviews(_previewCache.values);
    if (!mounted) return;
    setState(() => _isPreviewRunning = false);
    _syncWindowCloseGuard();
    if (!_isBatchRunning && !_isBatchStopping) {
      unawaited(LuminaNcnnFfi.releaseGpuResources());
    }
  }

  /// Cancels an in-flight AI preview immediately OR exits an active AI preview
  /// comparison back to the original source view.
  void _cancelOrCloseLiveAiPreview() {
    final task = _selectedTask;
    final wasRunning = _isPreviewRunning;
    final hadCached =
        task != null &&
        _previewCache.keys.any((k) => k.startsWith('${task.id}:'));
    final hadRegion = task != null && _regions.containsKey(task.id);
    if (!wasRunning && !hadCached && !hadRegion) return;

    ++_previewSeq;
    ++_adjustRevision;
    _detailSeekTimer?.cancel();
    setState(() {
      _isPreviewRunning = false;
      if (task != null) {
        _previewCache.removeWhere((k, _) => k.startsWith('${task.id}:'));
        _regions.remove(task.id);
      }
    });
    _activePreviewFuture = null;
    _service.prunePreviews(_previewCache.values);
    _syncWindowCloseGuard();
    if (!_isBatchRunning && !_isBatchStopping) {
      unawaited(LuminaNcnnFfi.releaseGpuResources());
    }
    if (mounted) {
      LuminaToast.show(
        context,
        wasRunning
            ? _tr('已取消实时 AI 对比推理', 'Cancelled live AI preview')
            : _tr('已关闭实时 AI 对比，恢复原图显示', 'Closed live AI preview'),
        tone: LuminaToastTone.info,
        duration: const Duration(seconds: 2),
        icon: Icons.close_rounded,
      );
    }
  }

  /// Fast ~100ms in-place sharpen/denoise update when user adjusts sliders on an active preview.
  Future<void> _reapplyLivePreviewPostprocess() async {
    final task = _selectedTask;
    if (task == null || _isPreviewRunning || _isExitConfirmOpen) return;
    final key = _previewKey(task.id);
    final existing = _previewCache[key];
    if (existing == null) return;

    final seq = ++_previewSeq;
    final done = Completer<void>();
    _activePreviewFuture = done.future;
    setState(() => _isPreviewRunning = true);
    _syncWindowCloseGuard();
    try {
      final updated = await _service.reapplyPreviewPostprocess(
        base: existing,
        settings: _effective,
      );
      if (!mounted || seq != _previewSeq) return;
      _cachePreview(task, key, updated);
    } catch (_) {
      // Keep the previous preview on post-processing failure.
    } finally {
      _finishPreview(done);
    }
  }

  Future<void> _pickMediaFiles() async {
    try {
      await _preferencesReady;
      if (!mounted) return;
      final paths = Platform.isWindows || Platform.isMacOS || Platform.isLinux
          ? await showGeneralDialog<List<String>>(
              context: context,
              barrierDismissible: true,
              barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
              barrierColor: Colors.black54,
              transitionDuration: const Duration(milliseconds: 75),
              pageBuilder: (_, _, _) => LuminaFileBrowserDialog(
                initialDirectory: _lastBrowserDir,
                service: _service,
                onDirectoryChanged: (path) {
                  if (_lastBrowserDir == path) return;
                  _lastBrowserDir = path;
                  _savePreferences();
                },
              ),
              transitionBuilder: (_, anim, _, child) => FadeTransition(
                opacity: CurvedAnimation(parent: anim, curve: Curves.easeOut),
                child: child,
              ),
            )
          : await pickSystemMedia(context);
      if (mounted && paths != null && paths.isNotEmpty) await _importPaths(paths);
    } catch (e) {
      if (mounted) {
        LuminaToast.show(
          context,
          '导入素材失败：$e',
          tone: LuminaToastTone.error,
        );
      }
    }
  }

  Future<void> _runLiveAiPreview() async {
    final task = _selectedTask;
    if (task == null || _isPreviewRunning || _isExitConfirmOpen) return;

    final seq = ++_previewSeq;
    final done = Completer<void>();
    _activePreviewFuture = done.future;
    setState(() => _isPreviewRunning = true);
    _syncWindowCloseGuard();
    try {
      if (_settings.preset == ContentPreset.auto && _smartRec == null) {
        await _runtimeReady;
        if (!mounted || _selectedId != task.id || seq != _previewSeq) return;
        if (_smartRec == null) {
          await _recommend(task, _settings.performancePriority, _settings.upscaleFactor, _models);
        }
        if (!mounted || _selectedId != task.id || seq != _previewSeq) return;
      }
      final runSettings = _effective;
      final runKey = _previewKey(task.id, runSettings);
      final outcome = await _service.runLiveAiPreview(
        region: _regions[task.id],
        seekFraction: _videoPreviewFrac[task.id] ?? .15,
        task: task,
        settings: runSettings,
        gpuInfo: _gpuInfo,
        isCancelled: () => !mounted || seq != _previewSeq,
      );
      if (!mounted || seq != _previewSeq) return;
      _cachePreview(task, runKey, outcome);
      if (_selectedId != task.id) return;
      LuminaToast.show(
        context,
        '实时 AI 对比已生成：${outcome.telemetryLabel}',
        tone: LuminaToastTone.success,
        duration: const Duration(seconds: 2),
        icon: Icons.compare_rounded,
      );
    } catch (e) {
      if (!mounted || seq != _previewSeq) return;
      LuminaToast.show(
        context,
        '实时 AI 预览失败：$e',
        tone: LuminaToastTone.error,
      );
    } finally {
      _finishPreview(done);
    }
  }

  void _openDeviceSelfCheck() {
    showLuminaDialog<void>(
      context: context,
      builder: (_) => DeviceSelfCheckDialog(
        engineService: _service,
        cachedModels: _models,
        onOpenModelHub: _openModelHub,
      ),
    );
  }

  void _openHistorySheet() {
    showLuminaDialog<void>(
      context: context,
      builder: (_) => Dialog(
        backgroundColor: Colors.transparent,
        child: GlassPanel(
          enableBlur: true,
          padding: EdgeInsets.zero,
          borderRadius: 22,
          child: HistorySheet(
            onRequeuePath: (srcPath) async {
              final dot = srcPath.lastIndexOf('.');
              final ext = dot >= 0 && dot < srcPath.length - 1
                  ? srcPath.substring(dot + 1).toLowerCase()
                  : '';
              if (audioFileExtensions.contains(ext)) {
                _switchWorkspace(1);
                await _audioStudioKey.currentState?.importDroppedPaths([
                  srcPath,
                ]);
                return;
              }
              await _importPaths([srcPath]);
            },
            onCountChanged: (count) {
              if (mounted && _historyCount != count) {
                setState(() => _historyCount = count);
              }
            },
          ),
        ),
      ),
    );
  }

  void _openModelHub({
    String initialCategory = 'all',
    String? highlightModelId,
  }) {
    showLuminaDialog<void>(
      context: context,
      builder: (_) => Dialog(
        backgroundColor: Colors.transparent,
        child: GlassPanel(
          enableBlur: true,
          padding: EdgeInsets.zero,
          borderRadius: 22,
          child: ModelHubSheet(
            models: _models,
            engineService: _service,
            activeUpscaleId: _effective.upscaleModelId,
            activeInterpId: _settings.interpModelId,
            activeDemoireId: _settings.aiDemoireModelId,
            recommendedModelId: highlightModelId ?? _smartRec?.idealUpscaleModelId,
            initialCategory: initialCategory,
            onModelsChanged: (fresh) {
              if (mounted) {
                setState(() {
                  _models = fresh;
                  _smartRecsByTask.clear();
                });
                _analyzeSelected();
              }
            },
            onSelectModel: (m) {
              if (m.category == 'rife_interp') {
                setState(() {
                  _settings = _settings.copyWith(interpModelId: m.id);
                });
                return;
              }
              if (m.category == 'demoire') {
                setState(() {
                  final nextId = _settings.aiDemoireModelId == m.id ? '' : m.id;
                  _settings = _settings.copyWith(
                    // Neural and CPU prefilters are independent.
                    aiDemoireModelId: nextId,
                  );
                });
                return;
              }
              if (m.category == 'face_restore') {
                setState(() {
                  _settings = _settings.copyWith(
                    faceRestoreEnabled: !_settings.faceRestoreEnabled,
                  );
                });
                return;
              }
              final prevRec = _smartRec;
              setState(() {
                _settings = _settings.copyWith(
                  upscaleModelId: m.id,
                  preset: m.id == 'anime4k-v4'
                      ? ContentPreset.anime4k
                      : (m.category == 'anime_sr'
                          ? ContentPreset.anime
                          : ContentPreset.photo),
                );
              });
              if (prevRec != null &&
                  prevRec.sceneKey.isNotEmpty &&
                  prevRec.appliedUpscaleModelId != m.id) {
                unawaited(
                  SmartLearningService.recordModelOverride(
                    sceneKey: prevRec.sceneKey,
                    priority: prevRec.appliedPriority,
                    scale: prevRec.scale,
                    recommendedModelId: prevRec.appliedUpscaleModelId,
                    chosenModelId: m.id,
                  ).then((_) {
                    if (!mounted) return;
                    setState(() {
                      _policyEpoch++;
                      _smartRecsByTask.removeWhere(
                        (_, r) => r.sceneKey == prevRec.sceneKey,
                      );
                    });
                    _analyzeSelected();
                  }),
                );
              }
            },
          ),
        ),
      ),
    ).then((_) {
      if (mounted && ModelDownloadManager.instance.hasActiveDownloads) {
        LuminaToast.show(
          context,
          _tr(
            '模型已转入后台静默下载（${ModelDownloadManager.instance.activeSummary}），完成后将自动提醒',
            'Model download continues silently in background (${ModelDownloadManager.instance.activeSummary}).',
          ),
          tone: LuminaToastTone.info,
        );
      }
    });
  }

  void _updateTaskById(
    String id,
    QueueTaskItem Function(QueueTaskItem) updater,
  ) {
    final idx = _tasks.indexWhere((t) => t.id == id);
    if (idx == -1) return;
    _tasks[idx] = updater(_tasks[idx]);
  }

  void _toggleBatchPause() {
    if (!_isBatchRunning || _isBatchStopping) return;
    if (_isBatchPaused) {
      final gate = _pauseResumeGate;
      _pauseResumeGate = null;
      setState(() => _isBatchPaused = false);
      if (gate != null && !gate.isCompleted) gate.complete();
      unawaited(
        WindowsWindowBridge.setTaskbarProgress(
          TaskbarProgressState.normal,
          progress: _batchTotalCount > 0
              ? ((_batchStepIndex - 1) / _batchTotalCount).clamp(0.0, 1.0)
              : 0.0,
        ),
      );
      LuminaToast.show(
        context,
        _tr('批量队列已恢复运行', 'Batch queue resumed'),
        tone: LuminaToastTone.info,
        icon: Icons.play_arrow_rounded,
      );
    } else {
      _pauseResumeGate = Completer<void>();
      setState(() => _isBatchPaused = true);
      unawaited(
        WindowsWindowBridge.setTaskbarProgress(
          TaskbarProgressState.paused,
          progress: _batchTotalCount > 0
              ? ((_batchStepIndex - 1) / _batchTotalCount).clamp(0.05, 1.0)
              : 0.05,
        ),
      );
      LuminaToast.show(
        context,
        _tr(
          '将在当前任务完成后暂停队列（点击「继续」恢复）',
          'Will pause queue after current item finishes (click Resume to continue)',
        ),
        tone: LuminaToastTone.warning,
        icon: Icons.pause_circle_outline_rounded,
      );
    }
  }

  void _stopBatchProcessing() {
    if (!_isBatchRunning || _isBatchStopping) return;
    _activeRunToken++;
    final gate = _pauseResumeGate;
    _pauseResumeGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
    _etaTicker?.cancel();
    _runningTaskId = null;
    setState(() {
      _isBatchPaused = false;
      _isBatchStopping = true;
      for (int i = 0; i < _tasks.length; i++) {
        if (_tasks[i].status == JobStatus.running ||
            _tasks[i].status == JobStatus.paused) {
          _tasks[i] = _tasks[i].copyWith(status: JobStatus.cancelled);
        }
      }
    });
    _syncWindowCloseGuard();
  }

  Future<void> _startBatchProcessing() async {
    await _preferencesReady;
    if (!mounted ||
        _tasks.isEmpty ||
        _isBatchRunning ||
        _isBatchStopping ||
        _isExitConfirmOpen) {
      return;
    }
    setState(_refreshDiskSpace);
    final storage = _storageSummary();
    if (storage.riskLevel == StorageRiskLevel.insufficient) {
      LuminaToast.show(
        context,
        '目标磁盘可用空间不足，请先清理空间或调整输出编码/目录。',
        tone: LuminaToastTone.error,
      );
      return;
    }

    final common = _settings;
    final manualDedup = _manualDedup;
    final manualTta = _manualTta;
    final manualBlend = _manualBlend;
    final choices = Map.of(_moireChoices);
    final recommendations = Map.of(_smartRecsByTask);
    final reservedOutputs = _reserveOutputPaths(common);
    final myRunToken = ++_activeRunToken;
    final doneCompleter = Completer<void>();
    _activeBatchFuture = doneCompleter.future;
    final snapshotIds = reservedOutputs.keys.toList(growable: false);
    setState(() {
      _isBatchRunning = true;
      _batchStepIndex = 0;
      _batchTotalCount = snapshotIds.length;
    });
    _syncWindowCloseGuard();

    WarmImageGpuSession? warmSession;
    Future<void>? inFlightEncode;
    String? prefetchedTaskId;
    Future<Uint8List>? prefetchedRgba;

    Future<void> flushInFlightEncode() async {
      final pending = inFlightEncode;
      inFlightEncode = null;
      if (pending != null) {
        try {
          await pending;
        } catch (_) {}
      }
    }

    Future<void> closeWarmSession() async {
      final s = warmSession;
      warmSession = null;
      if (s != null) {
        try {
          await s.close();
        } catch (_) {}
      }
    }

    Future<void> recordTaskCompleted({
      required String taskId,
      required QueueTaskItem task,
      required EnhancementSettings frozenSettings,
      required String activeModelName,
      required String verifiedPath,
      required int elapsedMs,
      SmartModelRecommendation? frozenRec,
    }) async {
      final isVideoTask = task.media.kind == MediaKind.video;
      if (!isVideoTask && elapsedMs > 200) {
        final mp = (task.media.width * task.media.height) / 1e6;
        if (mp > 0.05) {
          final obsSecPerMp = (elapsedMs / 1000.0) / mp;
          final key = _imageSpeedKey(frozenSettings);
          final prev = _calibratedImageSecPerMp[key];
          _calibratedImageSecPerMp[key] =
              prev == null ? obsSecPerMp : (prev * 0.5 + obsSecPerMp * 0.5);
        }
      }
      if (!mounted) return;
      final outBytes =
          File(verifiedPath).existsSync() ? File(verifiedPath).lengthSync() : null;
      final rawW = task.media.width * frozenSettings.upscaleFactor.value;
      final rawH = task.media.height * frozenSettings.upscaleFactor.value;
      final dstW = isVideoTask ? (rawW ~/ 2) * 2 : rawW;
      final dstH = isVideoTask ? (rawH ~/ 2) * 2 : rawH;
      int nextHistoryCount = _historyCount;
      try {
        final updatedHistory = await HistoryService.addRecord(
          HistoryRecord(
            id: 'hist_${DateTime.now().microsecondsSinceEpoch}_${_idCounter++}',
            completedAt: DateTime.now(),
            fileName: task.media.fileName,
            sourcePath: task.media.path,
            outputPath: verifiedPath,
            mediaKind: task.media.kind.name,
            status: 'completed',
            srcWidth: task.media.width,
            srcHeight: task.media.height,
            dstWidth: dstW,
            dstHeight: dstH,
            upscaleFactor: frozenSettings.upscaleFactor.value,
            targetFps: isVideoTask ? frozenSettings.activeTargetFps(task.media.fps ?? 24) : null,
            interpFactor:
                isVideoTask && frozenSettings.targetFps == null ? frozenSettings.interpFactor.value : 1,
            modelId: frozenSettings.upscaleModelId,
            modelName: activeModelName,
            rifeModelId: isVideoTask && frozenSettings.needsRife(task.media.fps ?? 24)
                ? frozenSettings.interpModelId
                : null,
            priorityLabel: frozenSettings.performancePriority.label,
            elapsedMs: elapsedMs,
            outputSizeBytes: outBytes,
          ),
        );
        nextHistoryCount = updatedHistory.length;
      } catch (_) {}
      // Once output is atomically committed to disk, ALWAYS record completed state even
      // if the user clicked Stop milliseconds after commit (prevents disk/UI state split).
      final taskRec = frozenRec;
      if (taskRec != null &&
          taskRec.sceneKey.isNotEmpty &&
          frozenSettings.upscaleFactor != ScaleFactor.x1) {
        final userEdited = _userTunedTaskIds.contains(taskId) &&
            !(frozenSettings.preset == ContentPreset.auto &&
                frozenSettings.adaptiveTexture);
        unawaited(
          SmartLearningService.recordExecutionOutcome(
            sceneKey: taskRec.sceneKey,
            priority: frozenSettings.performancePriority,
            scale: frozenSettings.upscaleFactor,
            modelId: frozenSettings.upscaleModelId,
            success: true,
            elapsedMs: elapsedMs,
            megapixels: task.media.megapixels,
            isFallbackRun: taskRec.idealNeedsDownload &&
                frozenSettings.upscaleModelId == taskRec.appliedUpscaleModelId,
            userEditedTuning: userEdited,
            baseSuggestedTuning: taskRec.uncalibratedTuning,
            usedTuning: frozenSettings.tuning,
            baseSuggestedSharpen: taskRec.uncalibratedSharpen,
            usedSharpen: frozenSettings.sharpenStrength,
            baseSuggestedDenoise: taskRec.uncalibratedDenoise,
            usedDenoise: frozenSettings.denoiseStrength,
            usedFaceRestore: frozenSettings.faceRestoreEnabled,
            usedFaceFidelityW: frozenSettings.faceFidelityW,
            usedOldPhotoRestore: frozenSettings.oldPhotoRestoreEnabled,
            usedOldPhotoScratch: frozenSettings.oldPhotoScratchStrength,
            usedOldPhotoTone: frozenSettings.oldPhotoToneStrength,
            userEditedBlend: manualBlend &&
                frozenSettings.blendModelId.isNotEmpty,
            usedBlendAlpha: frozenSettings.blendAlpha,
          ).then((_) {
            if (mounted) _policyEpoch++;
          }),
        );
      }
      if (!mounted) return;
      setState(() {
        _historyCount = nextHistoryCount;
        _updateTaskById(
          taskId,
          (t) => t.copyWith(
            status: JobStatus.completed,
            progress: 1.0,
            etaSeconds: 0,
            outputPath: verifiedPath,
          ),
        );
      });
      if (isVideoTask || needsImagePreview(verifiedPath)) {
        final doneTask = _tasks.where((t) => t.id == taskId).firstOrNull;
        if (doneTask != null) _ensureVideoPostersFor(doneTask);
      }
    }

    Future<void> recordTaskFailed({
      required String taskId,
      required QueueTaskItem task,
      required EnhancementSettings frozenSettings,
      required String activeModelName,
      required int elapsedMs,
      required Object error,
      SmartModelRecommendation? frozenRec,
    }) async {
      if (!mounted || myRunToken != _activeRunToken) return;
      final errText = error.toString();
      if (!errText.contains('已取消')) {
        try {
          final updatedHistory = await HistoryService.addRecord(
            HistoryRecord(
              id: 'hist_${DateTime.now().microsecondsSinceEpoch}_${_idCounter++}',
              completedAt: DateTime.now(),
              fileName: task.media.fileName,
              sourcePath: task.media.path,
              mediaKind: task.media.kind.name,
              status: 'failed',
              srcWidth: task.media.width,
              srcHeight: task.media.height,
              dstWidth: task.media.width * frozenSettings.upscaleFactor.value,
              dstHeight: task.media.height * frozenSettings.upscaleFactor.value,
              upscaleFactor: frozenSettings.upscaleFactor.value,
              targetFps: task.media.kind == MediaKind.video ? frozenSettings.activeTargetFps(task.media.fps ?? 24) : null,
              interpFactor: task.media.kind == MediaKind.video && frozenSettings.targetFps == null
                  ? frozenSettings.interpFactor.value
                  : 1,
              modelId: frozenSettings.upscaleModelId,
              modelName: activeModelName,
              priorityLabel: frozenSettings.performancePriority.label,
              elapsedMs: elapsedMs,
              errorMessage: errText,
            ),
          );
          if (mounted) _historyCount = updatedHistory.length;
        } catch (_) {}
        final taskRec = frozenRec;
        if (taskRec != null &&
            taskRec.sceneKey.isNotEmpty &&
            frozenSettings.upscaleFactor != ScaleFactor.x1) {
          unawaited(
            SmartLearningService.recordExecutionOutcome(
              sceneKey: taskRec.sceneKey,
              priority: frozenSettings.performancePriority,
              scale: frozenSettings.upscaleFactor,
              modelId: frozenSettings.upscaleModelId,
              success: false,
              elapsedMs: elapsedMs,
              megapixels: task.media.megapixels,
            ).then((_) {
              if (mounted) _policyEpoch++;
            }),
          );
        }
      }
      if (!mounted || myRunToken != _activeRunToken) return;
      setState(() {
        _updateTaskById(
          taskId,
          (t) => t.copyWith(
            status: JobStatus.failed,
            errorMessage: errText,
          ),
        );
      });
    }

    try {
      await _runtimeReady;
      if (!mounted || myRunToken != _activeRunToken) return;
      final catalog = _models;
      for (int stepIdx = 0; stepIdx < snapshotIds.length; stepIdx++) {
        final taskId = snapshotIds[stepIdx];
        if (!mounted || myRunToken != _activeRunToken) break;
        if (_isBatchPaused && _pauseResumeGate != null) {
          if (mounted) {
            setState(() {
              _updateTaskById(
                taskId,
                (t) => t.status == JobStatus.pending
                    ? t.copyWith(status: JobStatus.paused)
                    : t,
              );
            });
          }
          await _pauseResumeGate!.future;
          if (!mounted || myRunToken != _activeRunToken) break;
        }
        final idx = _tasks.indexWhere((t) => t.id == taskId);
        if (idx == -1) continue;
        final task = _tasks[idx];
        if (task.status == JobStatus.completed) continue;
        var rec = recommendations[taskId];
        if (identical(catalog, _models) &&
            common.upscaleFactor == _settings.upscaleFactor &&
            common.performancePriority == _settings.performancePriority) {
          rec ??= _smartRecsByTask[taskId];
        }
        if (common.preset == ContentPreset.auto && rec == null) {
          rec = await _recommend(task, common.performancePriority, common.upscaleFactor, catalog);
          if (!mounted || myRunToken != _activeRunToken) break;
          if (!_tasks.any((t) => t.id == taskId && t.media.path == task.media.path)) {
            continue;
          }
        }
        final frozenSettings = _forTask(
          common,
          task,
          rec,
          choices[taskId],
          catalog,
          manualDedup,
          manualTta: manualTta,
          manualBlend: manualBlend,
        );

        setState(() {
          _batchStepIndex = stepIdx + 1;
          _selectedId = taskId;
          _updateTaskById(
            taskId,
            (t) => t.copyWith(
              status: JobStatus.running,
              progress: 0.02,
              clearTelemetry: true,
              activeStage: '准备任务与初始化引擎…',
              clearEta: true,
              clearError: true,
            ),
          );
        });
        _analyzeSelected();
        _startDynamicEtaTicker(taskId, task.media, frozenSettings);

        final outPath = reservedOutputs[taskId]!;
        final taskSw = Stopwatch()..start();
        final activeModelName = frozenSettings.upscaleFactor == ScaleFactor.x1
            ? '关闭超分'
            : (_models
                    .where((m) => m.id == frozenSettings.upscaleModelId)
                    .firstOrNull
                    ?.name ??
                frozenSettings.upscaleModelId);

        final useWarmHeteroImage = common.heterogeneousPipeline &&
            _service.canUseWarmImageSession(task, frozenSettings, _gpuInfo);

        if (useWarmHeteroImage) {
          // True 3-Stage CPU+GPU Heterogeneous Batch Photo Pipeline:
          // Stage 1 (CPU FFmpeg decode prefetch N+1) ||
          // Stage 2 (Warm persistent Vulkan GPU N, zero model reload!) ||
          // Stage 3 (Async CPU OpenMP postprocess + fast pipe encode N-1)
          Future<Uint8List>? myPrefetch;
          if (prefetchedTaskId == taskId) {
            myPrefetch = prefetchedRgba;
            prefetchedTaskId = null;
            prefetchedRgba = null;
          }
          // Kick off CPU decode prefetch for the next queued image ONLY if it can also
          // use the warm GPU pipeline (skipping Anime4K / non-warm tasks) and bind cancel!
          if (stepIdx + 1 < snapshotIds.length) {
            final nextId = snapshotIds[stepIdx + 1];
            final nextTask = _tasks.where((t) => t.id == nextId).firstOrNull;
            if (nextTask != null &&
                nextTask.status != JobStatus.completed &&
                nextTask.media.kind == MediaKind.image &&
                File(nextTask.media.path).existsSync()) {
              final nextRec = recommendations[nextId] ??
                  ((identical(catalog, _models) &&
                          common.upscaleFactor == _settings.upscaleFactor &&
                          common.performancePriority ==
                              _settings.performancePriority)
                      ? _smartRecsByTask[nextId]
                      : null);
              final nextSettings = _forTask(
                common,
                nextTask,
                nextRec,
                choices[nextId],
                catalog,
                manualDedup,
                manualTta: manualTta,
                manualBlend: manualBlend,
              );
              if (_service.canUseWarmImageSession(
                nextTask,
                nextSettings,
                _gpuInfo,
              )) {
                prefetchedTaskId = nextId;
                final nextDecode = LuminaNcnnFfi.decodeImageToRgba(
                  nextTask.media.path,
                  nextTask.media.width,
                  nextTask.media.height,
                  isCancelled: () => !mounted || myRunToken != _activeRunToken,
                );
                prefetchedRgba = nextDecode;
                unawaited(nextDecode.then<void>((_) {}, onError: (_) {}));
              }
            }
          }

          try {
            if (mounted) {
              setState(() {
                _updateTaskById(
                  taskId,
                  (t) => t.copyWith(
                    activeStage: frozenSettings.aiDemoireModelId.isNotEmpty
                        ? '1× AI 去摩尔纹 → Vulkan 双队列超分 ${frozenSettings.upscaleFactor.label} ($activeModelName)'
                        : 'Vulkan 双队列超分 ${frozenSettings.upscaleFactor.label} ($activeModelName)',
                    engineTag: 'Vulkan 双队列 · 常驻热引擎',
                    totalFrames: 1,
                  ),
                );
              });
            }
            if (warmSession != null && !warmSession!.isAlive) {
              await closeWarmSession();
            }
            final activeSession =
                warmSession ??= await WarmImageGpuSession.start();
            final gpuOut = await _service.runWarmImageGpuStage(
              session: activeSession,
              task: task,
              settings: frozenSettings,
              gpuInfo: _gpuInfo,
              prefetchedRgba: myPrefetch,
              isCancelled: () => !mounted || myRunToken != _activeRunToken,
            );
            if (!mounted || myRunToken != _activeRunToken) break;
            _etaTicker?.cancel();
            setState(() {
              _updateTaskById(
                taskId,
                (t) => t.copyWith(
                  progress: 0.92,
                  etaSeconds: 1,
                  activeStage: 'CPU 24核后处理与无损封装落盘…',
                ),
              );
            });
            // Keep at most 1 CPU encode in flight so peak RAM stays bounded
            await flushInFlightEncode();
            if (!mounted || myRunToken != _activeRunToken) break;

            final capturedTask = task;
            final capturedSettings = frozenSettings;
            final capturedModelName = activeModelName;
            final capturedSw = taskSw;
            final capturedRec = rec;
            inFlightEncode = () async {
              try {
                await LuminaNcnnFfi.postprocessAndEncodeRgba(
                  rawRgba: gpuOut.rgba,
                  width: gpuOut.dstW,
                  height: gpuOut.dstH,
                  outputPath: outPath,
                  tuning: capturedSettings.tuning,
                  denoiseStrength: capturedSettings.denoiseStrength,
                  sharpenStrength: capturedSettings.sharpenStrength,
                  deblockEnabled: capturedSettings.deblockEnabled,
                  antiAliasEnabled: capturedSettings.antiAliasEnabled,
                  imageFormatExt: capturedSettings.effectiveImageFormat.name,
                  imageQuality: capturedSettings.imageQuality,
                  isCancelled: () => !mounted || myRunToken != _activeRunToken,
                );
                if (Platform.isAndroid) {
                  await AndroidMediaBridge.saveToGallery(
                    outPath,
                    isVideo: false,
                  );
                }
                capturedSw.stop();
                await recordTaskCompleted(
                  taskId: taskId,
                  task: capturedTask,
                  frozenSettings: capturedSettings,
                  activeModelName: capturedModelName,
                  verifiedPath: outPath,
                  elapsedMs: capturedSw.elapsedMilliseconds,
                  frozenRec: capturedRec,
                );
              } catch (e) {
                capturedSw.stop();
                await recordTaskFailed(
                  taskId: taskId,
                  task: capturedTask,
                  frozenSettings: capturedSettings,
                  activeModelName: capturedModelName,
                  elapsedMs: capturedSw.elapsedMilliseconds,
                  error: e,
                  frozenRec: capturedRec,
                );
              }
            }();
          } catch (e) {
            taskSw.stop();
            _etaTicker?.cancel();
            if (warmSession != null && !warmSession!.isAlive) {
              await closeWarmSession();
            }
            await recordTaskFailed(
              taskId: taskId,
              task: task,
              frozenSettings: frozenSettings,
              activeModelName: activeModelName,
              elapsedMs: taskSw.elapsedMilliseconds,
              error: e,
              frozenRec: rec,
            );
          }
          continue;
        }

        // Before starting a video / Anime4K / non-warm task, finish pending photo encode
        // and release the warm photo engine so full GPU VRAM is available.
        await flushInFlightEncode();
        await closeWarmSession();
        if (!mounted || myRunToken != _activeRunToken) break;

        try {
          final isVideoTask = task.media.kind == MediaKind.video;
          String lastPaintedStage = '';
          final verifiedPath = await _service.processMediaTask(
            task,
            frozenSettings,
            outPath,
            gpuInfo: _gpuInfo,
            onProgress: (p, fps) {
              if (!mounted || myRunToken != _activeRunToken) return;
              final eta = _updateEmaAndComputeEta(p, isVideo: isVideoTask);
              final nowMs = DateTime.now().millisecondsSinceEpoch;
              // Throttle UI rebuilds to ~10 Hz (always painting completion) to keep UI buttery smooth
              if (p < 0.99 && nowMs - _lastUiProgressPaintMs < 100) return;
              _lastUiProgressPaintMs = nowMs;
              final overallProg = (stepIdx + p.clamp(0.0, 1.0)) /
                  math.max(1, snapshotIds.length);
              unawaited(
                WindowsWindowBridge.setTaskbarProgress(
                  _isBatchPaused
                      ? TaskbarProgressState.paused
                      : TaskbarProgressState.normal,
                  progress: overallProg,
                ),
              );
              setState(() {
                _updateTaskById(
                  taskId,
                  (t) => t.copyWith(
                    progress: isVideoTask ? p : (p >= 0.99 ? 1.0 : t.progress),
                    currentFps: fps,
                    etaSeconds: eta,
                  ),
                );
              });
            },
            onTelemetry: (tele) {
              if (!mounted || myRunToken != _activeRunToken) return;
              final stageChanged =
                  tele.stage.isNotEmpty && tele.stage != lastPaintedStage;
              final nowMs = DateTime.now().millisecondsSinceEpoch;
              if (!stageChanged &&
                  tele.progress < 0.99 &&
                  nowMs - _lastUiProgressPaintMs < 100) {
                return;
              }
              _lastUiProgressPaintMs = nowMs;
              if (stageChanged) lastPaintedStage = tele.stage;
              final eta =
                  _updateEmaAndComputeEta(tele.progress, isVideo: isVideoTask);
              setState(() {
                _updateTaskById(
                  taskId,
                  (t) => t.copyWith(
                    progress: isVideoTask
                        ? tele.progress
                        : (tele.progress >= 0.99 ? 1.0 : t.progress),
                    currentFps: tele.instantFps,
                    averageFps: tele.averageFps,
                    activeStage: tele.stage.isNotEmpty
                        ? tele.stage
                        : t.activeStage,
                    processedFrames: tele.processedFrames,
                    totalFrames: tele.totalFrames > 0
                        ? tele.totalFrames
                        : t.totalFrames,
                    outputFrames: tele.outputFrames,
                    engineTag: tele.engineTag.isNotEmpty
                        ? tele.engineTag
                        : t.engineTag,
                    completedChunks: tele.completedChunks,
                    totalChunks: tele.totalChunks,
                    etaSeconds: eta ?? t.etaSeconds,
                  ),
                );
              });
            },
            isCancelled: () => !mounted || myRunToken != _activeRunToken,
          );
          taskSw.stop();
          if (!mounted || myRunToken != _activeRunToken) break;
          _etaTicker?.cancel();
          await recordTaskCompleted(
            taskId: taskId,
            task: task,
            frozenSettings: frozenSettings,
            activeModelName: activeModelName,
            verifiedPath: verifiedPath,
            elapsedMs: taskSw.elapsedMilliseconds,
            frozenRec: rec,
          );
        } catch (e) {
          taskSw.stop();
          if (!mounted || myRunToken != _activeRunToken) break;
          _etaTicker?.cancel();
          await recordTaskFailed(
            taskId: taskId,
            task: task,
            frozenSettings: frozenSettings,
            activeModelName: activeModelName,
            elapsedMs: taskSw.elapsedMilliseconds,
            error: e,
            frozenRec: rec,
          );
        }
      }

      await flushInFlightEncode();
      await closeWarmSession();

      if (mounted && myRunToken == _activeRunToken) {
        final completedTasks =
            _tasks.where((t) => t.status == JobStatus.completed).toList();
        final okCount = completedTasks.length;
        final failCount =
            _tasks.where((t) => t.status == JobStatus.failed).length;
        final revealPath = completedTasks
            .map((t) => t.outputPath)
            .whereType<String>()
            .where((p) => p.isNotEmpty)
            .lastOrNull;
        unawaited(WindowsWindowBridge.flashTaskbar());
        LuminaToast.show(
          context,
          failCount > 0
              ? _tr(
                  '批量执行结束：成功 $okCount 项，失败 $failCount 项（自动释放显存中）',
                  'Batch finished: $okCount succeeded, $failCount failed',
                )
              : _tr(
                  '批量处理全部完成：共 $okCount 项已落盘校验，已自动释放显卡显存！',
                  'Batch complete: $okCount item(s) saved & verified, VRAM released!',
                ),
          tone: failCount > 0
              ? LuminaToastTone.error
              : LuminaToastTone.success,
          duration: const Duration(seconds: 5),
          actionLabel:
              revealPath != null ? _tr('打开目录', 'Open Folder') : null,
          onAction: revealPath != null
              ? () => unawaited(WindowsWindowBridge.revealInExplorer(revealPath))
              : null,
        );
      }
    } finally {
      unawaited(
        WindowsWindowBridge.setTaskbarProgress(TaskbarProgressState.none),
      );
      final pendingPrefetch = prefetchedRgba;
      prefetchedRgba = null;
      prefetchedTaskId = null;
      if (pendingPrefetch != null) {
        await pendingPrefetch
            .timeout(const Duration(milliseconds: 500), onTimeout: () => Uint8List(0))
            .then<void>((_) {}, onError: (_) {});
      }
      await flushInFlightEncode();
      await closeWarmSession();
      if (!doneCompleter.isCompleted) doneCompleter.complete();
      if (_activeBatchFuture == doneCompleter.future) {
        _activeBatchFuture = null;
        _etaTicker?.cancel();
        _runningTaskId = null;
        if (mounted) {
          setState(() {
            _isBatchRunning = false;
            _isBatchStopping = false;
            _isBatchPaused = false;
          });
          _pauseResumeGate = null;
          _syncWindowCloseGuard();
        }
      }
      // Release Vulkan VRAM asynchronously after UI snaps to 100% so completion is instant!
      if (!_isPreviewRunning) {
        unawaited(LuminaNcnnFfi.releaseGpuResources());
      }
    }
  }

  Map<String, String> _reserveOutputPaths(EnhancementSettings settings) {
    String key(String path) {
      final normalized = File(path).absolute.uri.normalizePath().toFilePath();
      return Platform.isWindows ? normalized.toLowerCase() : normalized;
    }

    final reserved = _tasks.map((task) => key(task.media.path)).toSet();
    final outputs = <String, String>{};
    for (final task in _tasks) {
      if (task.status == JobStatus.completed) continue;
      final requested = _computeOutputPath(task, settings);
      final dot = requested.lastIndexOf('.');
      var candidate = requested;
      var suffix = 2;
      while (reserved.contains(key(candidate)) ||
          FileSystemEntity.typeSync(candidate, followLinks: false) !=
              FileSystemEntityType.notFound) {
        candidate = '${requested.substring(0, dot)}_${suffix++}${requested.substring(dot)}';
      }
      reserved.add(key(candidate));
      outputs[task.id] = candidate;
    }
    return outputs;
  }

  String _computeOutputPath(QueueTaskItem task, [EnhancementSettings? cfg]) {
    final s = cfg ?? _settings;
    final srcPath = File(task.media.path).absolute.uri.normalizePath().toFilePath();
    final sep = Platform.pathSeparator;
    final idx = srcPath.lastIndexOf('.');
    final base = idx > srcPath.lastIndexOf(sep) + 1
        ? srcPath.substring(0, idx)
        : srcPath;
    final ext = task.media.kind == MediaKind.video
        ? s.videoExtension
        : s.effectiveImageFormat.name;
    final upPart = s.upscaleFactor == ScaleFactor.x1
        ? ''
        : '_${s.upscaleFactor.label}';
    final target = s.activeTargetFps(task.media.fps ?? 24);
    final interpPart = switch (task.media.kind) {
      MediaKind.image => '',
      MediaKind.video when target != null => '_${target}fps',
      MediaKind.video when s.targetFps == null && s.interpFactor != ScaleFactor.x1 =>
        '_f${s.interpFactor.label}',
      MediaKind.video => '',
    };
    final suffix = (upPart.isEmpty && interpPart.isEmpty)
        ? '_enhanced'
        : '$upPart$interpPart';
    if (Platform.isAndroid) {
      final name = base.split(sep).last;
      final outDir = AndroidMediaBridge.resolveWritableOutputDir(s.outputDir);
      final cleanDir = outDir.endsWith(sep)
          ? outDir.substring(0, outDir.length - 1)
          : outDir;
      return '$cleanDir$sep$name$suffix.$ext';
    }
    if (s.outputDir.isNotEmpty) {
      final name = base.split(sep).last;
      final cleanDir = s.outputDir.endsWith(sep)
          ? s.outputDir.substring(0, s.outputDir.length - 1)
          : s.outputDir;
      return '$cleanDir$sep$name$suffix.$ext';
    }
    return '$base$suffix.$ext';
  }

  BatchStorageSummary _storageSummary() => _service.estimateBatch(
        _tasks
            .where((t) => t.status != JobStatus.completed)
            .map((t) => t.media)
            .toList(),
        _settings,
        availableDiskBytes: _availableDiskBytes,
      );

  void _selectRelativeQueueTask(int delta) {
    if (_tasks.isEmpty) return;
    final cur = _tasks.indexWhere((t) => t.id == _selectedId);
    final base = cur < 0 ? 0 : cur;
    final next = (base + delta).clamp(0, _tasks.length - 1);
    if (next == cur) return;
    _selectTask(_tasks[next].id);
  }

  void _toggleSelectedTaskOverride() {
    final sel = _selectedTask;
    if (sel == null) return;
    final idx = _tasks.indexWhere((t) => t.id == sel.id);
    if (idx < 0) return;
    final hadOverride = sel.settingsOverride != null;
    setState(() {
      _tasks[idx] = hadOverride
          ? sel.copyWith(clearSettingsOverride: true)
          : sel.copyWith(settingsOverride: _effective);
    });
    LuminaToast.show(
      context,
      hadOverride
          ? _tr(
              '已清除「${sel.media.fileName}」独立参数，恢复跟随全局设置',
              'Cleared pinned settings for "${sel.media.fileName}"',
            )
          : _tr(
              '已为「${sel.media.fileName}」锁定当前参数（批量处理时优先独立生效）',
              'Pinned current settings for "${sel.media.fileName}"',
            ),
      tone: LuminaToastTone.info,
      icon: hadOverride ? Icons.link_off_rounded : Icons.push_pin_rounded,
    );
  }

  void _updateVideoTrimForSelected(double? startSec, double? endSec) {
    final sel = _selectedTask;
    final clear = startSec == null && endSec == null;
    setState(() {
      if (sel != null && sel.settingsOverride != null) {
        final idx = _tasks.indexWhere((t) => t.id == sel.id);
        if (idx >= 0) {
          _tasks[idx] = sel.copyWith(
            settingsOverride: sel.settingsOverride!.copyWith(
              trimStartSec: startSec,
              trimEndSec: endSec,
              clearTrim: clear,
            ),
          );
        }
      } else {
        _settings = _settings.copyWith(
          trimStartSec: startSec,
          trimEndSec: endSec,
          clearTrim: clear,
        );
      }
    });
  }

  Future<void> _promptSaveCustomPreset() async {
    final ctrl = TextEditingController();
    final name = await showLuminaDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_tr('保存当前参数为预设', 'Save Current Settings as Preset')),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(
            hintText: _tr('例如：4K动漫60帧 / 人像精修', 'e.g. 4K Anime 60fps'),
            border: const OutlineInputBorder(),
          ),
          onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(_tr('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: Text(_tr('保存', 'Save')),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (!mounted || name == null || name.isEmpty) return;
    final preset = SavedStudioPreset(
      id: 'preset_${DateTime.now().microsecondsSinceEpoch}',
      name: name,
      scope: 'upscaler',
      payload: _effective.toDefaultsJson(),
    );
    setState(() {
      _customPresets = [
        ..._customPresets.where((p) => !(p.scope == 'upscaler' && p.name == name)),
        preset,
      ];
    });
    unawaited(_savePreferences());
    LuminaToast.show(
      context,
      _tr('已保存预设「$name」', 'Saved preset "$name"'),
      tone: LuminaToastTone.success,
      icon: Icons.bookmark_added_rounded,
    );
  }

  void _applyCustomPreset(SavedStudioPreset preset) {
    setState(() {
      _settings = _settings.applyDefaultsJson(preset.payload);
      _smartRecsByTask.clear();
    });
    unawaited(_savePreferences());
    _analyzeSelected();
    LuminaToast.show(
      context,
      _tr('已应用预设「${preset.name}」', 'Applied preset "${preset.name}"'),
      tone: LuminaToastTone.info,
      icon: Icons.bookmarks_rounded,
    );
  }

  Future<void> _pasteFromClipboard() async {
    if (isEditableFocusActive()) return;
    final payload = await WindowsWindowBridge.readClipboardMedia();
    if (!mounted) return;
    if (payload.isEmpty) {
      LuminaToast.show(
        context,
        _tr(
          '剪贴板中未检测到图片或媒体文件',
          'No image or media files found in clipboard',
        ),
        tone: LuminaToastTone.warning,
        duration: const Duration(seconds: 2),
      );
      return;
    }
    if (payload.kind == 'files' && payload.filePaths.isNotEmpty) {
      await _handleDroppedPaths(payload.filePaths);
      return;
    }
    if (payload.kind == 'image' && payload.imagePath != null) {
      _switchWorkspace(0);
      await _importPaths([payload.imagePath!], viaDrop: true);
      if (mounted) {
        LuminaToast.show(
          context,
          _tr('已从剪贴板粘贴图片并加入超分队列', 'Pasted image from clipboard into queue'),
          tone: LuminaToastTone.success,
          icon: Icons.content_paste_rounded,
        );
      }
    }
  }

  void _saveAudioCustomPreset(String name, AudioStudioSettings settings) {
    final preset = SavedStudioPreset(
      id: 'aud_preset_${DateTime.now().microsecondsSinceEpoch}',
      name: name,
      scope: 'audio',
      payload: settings.toJson(),
    );
    setState(() {
      _customPresets = [
        ..._customPresets.where((p) => !(p.scope == 'audio' && p.name == name)),
        preset,
      ];
    });
    unawaited(_savePreferences());
    LuminaToast.show(
      context,
      _tr('已保存音频预设「$name」', 'Saved audio preset "$name"'),
      tone: LuminaToastTone.success,
      icon: Icons.bookmark_added_rounded,
    );
  }

  void _deleteCustomPreset(String id) {
    setState(() {
      _customPresets = _customPresets.where((p) => p.id != id).toList();
    });
    unawaited(_savePreferences());
  }

  @override
  Widget build(BuildContext context) => HudLanguage(
    english: _english,
    child: _buildWorkbench(),
  );

  Widget _buildWorkbench() {
    final storage = _storageSummary();
    final effective = _effective;
    final selected = _selectedTask;
    SingleEstimateView? selectedEstimate;
    LivePreviewOutcome? livePreview;
    if (selected != null) {
      selectedEstimate = _service.estimateSingle(selected.media, effective);
      livePreview = _previewCache[_previewKey(selected.id)];
    }

    final viewer = SplitCompareViewer(
      key: _viewerKey,
      selectedTask: selected,
      settings: effective,
      estimate: selectedEstimate,
      onPickFiles: _pickMediaFiles,
      previewBeforePath: livePreview?.beforePath,
      previewAfterPath: livePreview?.afterPath,
      previewBadge: livePreview?.badge,
      aiTelemetryLabel: livePreview?.telemetryLabel,
      isPreviewRunning: _isPreviewRunning,
      onRunAiPreview: _runLiveAiPreview,
      onCancelAiPreview: _cancelOrCloseLiveAiPreview,
      regionSize: livePreview == null ? null : Size(livePreview.outputWidth.toDouble(), livePreview.outputHeight.toDouble()),
      detailView: selected != null && _regions.containsKey(selected.id),
      onRegion: (point) {
        if (_isPreviewRunning || selected == null) return;
        setState(() {
          if (point == null) {
            _regions.remove(selected.id);
          } else {
            _regions[selected.id] = point;
          }
        });
        unawaited(_runLiveAiPreview());
      },
      videoPosterBeforePath: selected != null
          ? _videoPosterCache[_posterKey(
              selected.media.path,
              _videoPreviewFrac[selected.id] ?? 0.15,
            )]
          : null,
      videoPosterAfterPath: selected != null &&
              selected.outputPath != null
          ? _videoPosterCache[_posterKey(
              selected.outputPath!,
              _videoPreviewFrac[selected.id] ?? 0.15,
            )]
          : null,
      videoSeekFraction: selected != null
          ? (_videoPreviewFrac[selected.id] ?? 0.15)
          : 0.15,
      onVideoSeekFractionChanged: selected != null
          ? (f) =>
              _onVideoSeekFractionChanged(selected, f)
          : null,
      onVideoPositionSynced: selected != null
          ? (f) => _videoPreviewFrac[selected.id] = f.clamp(0.0, 1.0)
          : null,
      onOpenVideoExternal: _openVideoExternal,
      batchIndex: _batchStepIndex,
      batchTotal: _batchTotalCount,
      elapsedSeconds: _runningTaskStartedAt != null
          ? DateTime.now()
              .difference(_runningTaskStartedAt!)
              .inSeconds
          : 0,
    );
    final installedCount = _models.where((m) => m.isInstalled).length;
    final audioState = _audioStudioKey.currentState;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.digit1, control: true): () =>
            _switchWorkspace(0),
        const SingleActivator(LogicalKeyboardKey.digit2, control: true): () =>
            _switchWorkspace(1),
        const SingleActivator(LogicalKeyboardKey.keyO, control: true): () {
          if (_activePageIndex == 1) {
            unawaited(_audioStudioKey.currentState?.pickFiles());
          } else {
            unawaited(_pickMediaFiles());
          }
        },
        const SingleActivator(LogicalKeyboardKey.keyV, control: true): () {
          unawaited(_pasteFromClipboard());
        },
        const SingleActivator(LogicalKeyboardKey.enter, control: true): () {
          if (_activePageIndex == 1) {
            unawaited(_audioStudioKey.currentState?.triggerStartOrStopBatch());
          } else if (_isBatchRunning) {
            _stopBatchProcessing();
          } else if (_tasks.isNotEmpty) {
            unawaited(_startBatchProcessing());
          }
        },
        const SingleActivator(LogicalKeyboardKey.keyP, control: true): () {
          if (_activePageIndex == 1) {
            if (_audioStudioKey.currentState?.canAudition == true) {
              unawaited(
                _audioStudioKey.currentState?.triggerOrCancelAudition(),
              );
            }
          } else if (selected != null) {
            if (_isPreviewRunning || livePreview != null) {
              _cancelOrCloseLiveAiPreview();
            } else {
              unawaited(_runLiveAiPreview());
            }
          }
        },
        const SingleActivator(LogicalKeyboardKey.space): () {
          if (isEditableFocusActive()) return;
          if (_activePageIndex == 1) {
            unawaited(_audioStudioKey.currentState?.togglePlayPause());
          } else {
            _viewerKey.currentState?.toggleSpaceAction();
          }
        },
        const SingleActivator(LogicalKeyboardKey.arrowUp): () {
          if (isEditableFocusActive()) return;
          if (_activePageIndex == 1) {
            _audioStudioKey.currentState?.selectRelativeTask(-1);
          } else {
            _selectRelativeQueueTask(-1);
          }
        },
        const SingleActivator(LogicalKeyboardKey.arrowDown): () {
          if (isEditableFocusActive()) return;
          if (_activePageIndex == 1) {
            _audioStudioKey.currentState?.selectRelativeTask(1);
          } else {
            _selectRelativeQueueTask(1);
          }
        },
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
          if (isEditableFocusActive() || _activePageIndex != 1) return;
          unawaited(_audioStudioKey.currentState?.nudgePosition(-1.0));
        },
        const SingleActivator(LogicalKeyboardKey.arrowRight): () {
          if (isEditableFocusActive() || _activePageIndex != 1) return;
          unawaited(_audioStudioKey.currentState?.nudgePosition(1.0));
        },
        const SingleActivator(LogicalKeyboardKey.arrowLeft, shift: true): () {
          if (isEditableFocusActive() || _activePageIndex != 1) return;
          unawaited(_audioStudioKey.currentState?.nudgePosition(-0.1));
        },
        const SingleActivator(LogicalKeyboardKey.arrowRight, shift: true): () {
          if (isEditableFocusActive() || _activePageIndex != 1) return;
          unawaited(_audioStudioKey.currentState?.nudgePosition(0.1));
        },
        const SingleActivator(LogicalKeyboardKey.delete): () {
          if (isEditableFocusActive()) return;
          if (_activePageIndex == 1) {
            _audioStudioKey.currentState?.removeSelectedTask();
          } else if (selected != null && selected.status != JobStatus.running) {
            _removeTask(selected.id);
          }
        },
        const SingleActivator(LogicalKeyboardKey.digit0): () {
          if (isEditableFocusActive() || _activePageIndex != 0) return;
          _viewerKey.currentState?.resetToFit();
        },
        const SingleActivator(LogicalKeyboardKey.digit1): () {
          if (isEditableFocusActive() || _activePageIndex != 0) return;
          _viewerKey.currentState?.zoomTo1to1();
        },
      },
      child: Focus(
        autofocus: true,
        child: AuroraShaderBackground(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: Stack(
              fit: StackFit.expand,
              children: [
                SafeArea(
                  child: Column(
                    children: [
                      // Seamless Borderless Floating Glassmorphism Top Command Bar
                      LuminaTopBar(
                        isDarkMode: widget.isDarkMode,
                        onToggleTheme: widget.onToggleTheme,
                        onToggleThemeAt: widget.onToggleThemeAt,
                        onPickFiles: _activePageIndex == 1
                            ? () => _audioStudioKey.currentState?.pickFiles()
                            : _pickMediaFiles,
                        onOpenModelHub: _openModelHub,
                        onOpenHistory: _openHistorySheet,
                        onSettings: _openSettings,
                        compactHud: _compactHud,
                        onOpenDeviceCheck: _openDeviceSelfCheck,
                        onQuickAiPreview: _runLiveAiPreview,
                        onCancelAiPreview: _cancelOrCloseLiveAiPreview,
                        hasLivePreview: livePreview != null,
                        onReleasePerformance: _handleReleasePerformance,
                        isReleasingPerformance: _isReleasingPerformance,
                        hasActiveWork: _hasActiveWork,
                        gpuInfo: _gpuInfo,
                        telemetryListenable: _telemetryCtrl?.sampleNotifier,
                        installedModelCount: installedCount,
                        totalModelCount: _models.length,
                        downloadingModelCount:
                            ModelDownloadManager.instance.activeCount,
                        downloadingModelFraction:
                            ModelDownloadManager.instance.aggregateFraction,
                        downloadingSummary:
                            ModelDownloadManager.instance.activeSummary,
                        historyCount: _historyCount,
                        canRunPreview: _activePageIndex == 0 && selected != null,
                        isPreviewRunning: _isPreviewRunning,
                        taskCount: _tasks.length,
                        audioTaskCount: audioState?.taskCount ?? 0,
                        canRunAudioPreview: audioState?.canAudition ?? false,
                        isAudioPreviewRunning:
                            audioState?.isRenderingPreview ?? false,
                        hasAudioPreview: audioState?.hasActivePreview ?? false,
                        onQuickAudioPreview: () => unawaited(
                          _audioStudioKey.currentState
                              ?.triggerOrCancelAudition(),
                        ),
                        upscalerBusy: _isBatchRunning || _isPreviewRunning,
                        audioBusy: _audioStudioRunning ||
                            (audioState?.isPlaying ?? false),
                        isMaximized: _isMaximized,
                        onRequestClose: _handleCloseRequested,
                        activePageIndex: _activePageIndex,
                        onSelectPage: _switchWorkspace,
                      ),
                  // Main adaptive workspace with crisp 160ms sequential fade-through
                  Expanded(
                    child: WorkspaceDeck(
                      activeIndex: _activePageIndex,
                  upscalerChild: LayoutBuilder(
                    builder: (context, constraints) {
                    if (_compactHud) {
                      return CompactWorkbench(
                        english: _english,
                        tasks: _tasks,
                        selected: selected,
                        viewer: viewer,
                        controls: Column(children: [
                          _priorityControl(),
                          const SizedBox(height: 14),
                          _scaleControl(),
                          if (_tasks.any((t) => t.media.kind == MediaKind.video)) ...[
                            const SizedBox(height: 14),
                            _fpsControl(),
                          ],
                        ]),
                        action: _batchAction(),
                        storage: storage,
                        outputDir: _settings.outputDir,
                        onPick: _pickMediaFiles,
                        onSelect: _selectTask,
                        onRemove: _removeTask,
                        onOutput: _pickOutputDirectory,
                        onReset: () => _setOutputDirectory(''),
                        onFull: () => _changeHud(false, _english),
                      );
                    }
                    final isDesktop = constraints.maxWidth >= 980;
                    if (isDesktop) {
                      return Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                        child: Row(
                          children: [
                            // Left column: Batch Queue
                            SizedBox(
                              width: 280,
                              child: BatchQueuePanel(
                                tasks: _tasks,
                                selectedId: selected?.id,
                                onSelect: _selectTask,
                                onRemove: _removeTask,
                                onReorder: _handleReorder,
                                onPickFiles: _pickMediaFiles,
                                onOpenHistory: _openHistorySheet,
                                onSendToAudioStudio: _sendTaskToAudioStudio,
                                historyCount: _historyCount,
                                onClearCompleted: _clearCompleted,
                              ),
                            ),
                            const SizedBox(width: 14),
                            // Center column: 120Hz Compare Viewport + Media Spec Card
                            Expanded(
                              child: Column(
                                children: [
                                  Expanded(
                                    child: viewer,
                                  ),
                                  if (selected != null) ...[
                                    const SizedBox(height: 12),
                                    MediaSpecCard(
                                      media: selected.media,
                                      estimate: selectedEstimate,
                                      settings: effective,
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            const SizedBox(width: 14),
                            // Right column: Controls + Storage Gauge + Launch (unified 352px width)
                            SizedBox(
                              width: 352,
                              child: _buildControlPanel(storage),
                            ),
                          ],
                        ),
                      );
                    }

                    // Mobile / Android single-hand adaptive layout
                    return Column(
                      children: [
                        Expanded(
                          flex: 5,
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
                            child: viewer,
                          ),
                        ),
                        Expanded(
                          flex: 6,
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                            child: Column(
                              children: [
                                if (selected != null) ...[
                                  MediaSpecCard(
                                    media: selected.media,
                                    estimate: selectedEstimate,
                                    settings: effective,
                                  ),
                                  const SizedBox(height: 10),
                                ],
                                _buildControlPanel(
                                  storage,
                                  isScrollableInline: true,
                                ),
                                if (_tasks.isNotEmpty) ...[
                                  const SizedBox(height: 10),
                                  SizedBox(
                                    height: 220,
                                    child: BatchQueuePanel(
                                      tasks: _tasks,
                                      selectedId: selected?.id,
                                      onSelect: _selectTask,
                                      onRemove: _removeTask,
                                      onReorder: _handleReorder,
                                      onPickFiles: _pickMediaFiles,
                                      onSendToAudioStudio:
                                          _sendTaskToAudioStudio,
                                      onClearCompleted: _clearCompleted,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
                  audioChild: AudioStudioPage(
                    key: _audioStudioKey,
                    defaultOutputDir: _settings.outputDir,
                    initialBrowserDir: _lastBrowserDir,
                    initialSettings: _savedAudioSettings,
                    customPresets: _customPresets
                        .where((p) => p.scope == 'audio')
                        .toList(growable: false),
                    onSaveCustomPreset: _saveAudioCustomPreset,
                    onDeleteCustomPreset: _deleteCustomPreset,
                    engineService: _service,
                    onSettingsChanged: (audSettings) {
                      _savedAudioSettings = audSettings;
                      unawaited(_savePreferences());
                    },
                    onToolbarStateChanged: () {
                      if (mounted) setState(() {});
                    },
                    onBrowserDirChanged: (path) {
                      if (_lastBrowserDir == path) return;
                      _lastBrowserDir = path;
                      _savePreferences();
                    },
                    onHistoryUpdated: (count) {
                      if (mounted && _historyCount != count) {
                        setState(() => _historyCount = count);
                      }
                    },
                    onActiveChanged: (running) {
                      if (!mounted) return;
                      setState(() => _audioStudioRunning = running);
                      _syncWindowCloseGuard();
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
            // Live Glowing Drop-Zone Overlay when dragging files over the window
            if (_isDraggingFiles)
              IgnorePointer(
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  color: Colors.black.withValues(alpha: 0.58),
                  padding: const EdgeInsets.all(24),
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(
                        color: LuminaColors.accentCyan,
                        width: 2.5,
                      ),
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          LuminaColors.accentCyan.withValues(alpha: 0.16),
                          LuminaColors.accentViolet.withValues(alpha: 0.16),
                        ],
                      ),
                    ),
                    child: Center(
                      child: GlassPanel(
                        enableBlur: true,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 36,
                          vertical: 28,
                        ),
                        borderRadius: 22,
                        borderColor: LuminaColors.accentCyan.withValues(
                          alpha: 0.65,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _activePageIndex == 1
                                  ? Icons.graphic_eq_rounded
                                  : Icons.file_download_done_rounded,
                              size: 52,
                              color: LuminaColors.accentCyan,
                            ),
                            const SizedBox(height: 14),
                            UiText(
                              _activePageIndex == 1
                                  ? _tr(
                                      '松开鼠标即可导入音频工坊',
                                      'Drop to import into Audio Studio',
                                    )
                                  : _tr(
                                      '松开鼠标即可批量导入超分队列',
                                      'Drop to add to Upscaler queue',
                                    ),
                              style: const TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w800,
                                color: Colors.white,
                              ),
                            ),
                            const SizedBox(height: 6),
                            UiText(
                              _activePageIndex == 1
                                  ? _tr(
                                      '支持 MP3/WAV/FLAC/M4A 音频或 MP4/MKV/MOV 视频，或直接拖入整个文件夹',
                                      'Supports MP3/WAV/FLAC/M4A audio, MP4/MKV/MOV video, or folders',
                                    )
                                  : _tr(
                                      '支持图片、视频或文件夹；纯音频文件将自动路由至音频工坊',
                                      'Supports images, videos & folders; audio files route to Audio Studio automatically',
                                    ),
                              style: const TextStyle(
                                fontSize: 12.5,
                                color: Colors.white70,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
      ),
    );
  }

  Widget _priorityControl() =>
      MagneticScaleSelector<PerformancePriority>(
        title: _tr('性能挡位', 'Performance'),
        subtitle: _english ? switch (_settings.performancePriority) {
          PerformancePriority.quality => 'Maximum detail',
          PerformancePriority.balanced => 'Balanced quality and speed',
          PerformancePriority.speed => 'Fast, low VRAM',
        } : _settings.performancePriority.subtitle,
        options: PerformancePriority.values,
        label: (mode) => _english ? switch (mode) {
          PerformancePriority.quality => 'Quality',
          PerformancePriority.balanced => 'Balanced',
          PerformancePriority.speed => 'Speed',
        } : mode.label,
        value: _settings.performancePriority,
        onChanged: _setPerformancePriority,
      );

  Widget _scaleControl() =>
      MagneticScaleSelector<ScaleFactor>(
        title: _tr('超分辨率挡位', 'Upscaling'),
        label: (scale) => scale == ScaleFactor.x1 ? _tr('关闭', 'Off') : scale.label,
        subtitle: _settings.upscaleFactor == ScaleFactor.x1
            ? _tr('已关闭超分（可纯插帧 / 锐化降噪）', 'Original size')
            : (_settings.upscaleFactor == ScaleFactor.x3
                ? _tr('原生x3 / x4→Lanczos3', 'Native 3× / Lanczos3')
                : _tr('Vulkan FP16 推理', 'Vulkan FP16')),
        value: _settings.upscaleFactor,
        options: const [
          ScaleFactor.x1,
          ScaleFactor.x2,
          ScaleFactor.x3,
          ScaleFactor.x4,
        ],
        onChanged: (v) {
          if (v == _settings.upscaleFactor) return;
          setState(() {
            _settings = _settings.copyWith(upscaleFactor: v);
            _smartRecsByTask.clear();
          });
          unawaited(_savePreferences());
          _analyzeSelected();
        },
      );

  Widget _fpsControl() =>
      FpsControls(_settings, _selectedTask?.media.fps,
          (value) => setState(() => _settings = value));

  Widget _batchAction() => Row(
        children: [
          if (_isBatchRunning && !_isBatchStopping) ...[
            SizedBox(
              height: 42,
              child: OutlinedButton.icon(
                onPressed: _toggleBatchPause,
                style: OutlinedButton.styleFrom(
                  foregroundColor: _isBatchPaused
                      ? LuminaColors.safeGreen
                      : LuminaColors.warnAmber,
                  side: BorderSide(
                    color: (_isBatchPaused
                            ? LuminaColors.safeGreen
                            : LuminaColors.warnAmber)
                        .withValues(alpha: 0.65),
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                icon: Icon(
                  _isBatchPaused
                      ? Icons.play_arrow_rounded
                      : Icons.pause_rounded,
                  size: 18,
                ),
                label: Text(
                  _isBatchPaused
                      ? _tr('继续', 'Resume')
                      : _tr('暂停', 'Pause'),
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 12.5,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: SizedBox(
              height: 42,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: _isBatchRunning
                      ? const Color(0xFFDC2626)
                      : const Color(0xFF2563EB),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.14),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(
                        alpha: widget.isDarkMode ? 0.30 : 0.12,
                      ),
                      blurRadius: 10,
                      offset: const Offset(0, 3),
                    ),
                  ],
                ),
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.transparent,
                    shadowColor: Colors.transparent,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  onPressed: _isBatchStopping
                      ? null
                      : _isBatchRunning
                          ? _stopBatchProcessing
                          : _tasks.isEmpty
                              ? _pickMediaFiles
                              : _startBatchProcessing,
                  icon: Icon(
                    _isBatchRunning
                        ? Icons.stop_rounded
                        : _tasks.isEmpty
                            ? Icons.add_photo_alternate_rounded
                            : Icons.rocket_launch_rounded,
                  ),
                  label: UiText(
                    _isBatchStopping
                        ? _tr('停止中…', 'Stopping…')
                        : _isBatchRunning
                            ? _tr('停止批量处理', 'Stop batch')
                            : _tasks.isEmpty
                                ? _tr('导入图片 / 视频开始', 'Import files')
                                : _tr(
                                    '开始批量处理 (${_tasks.length} 项)',
                                    'Start batch (${_tasks.length})',
                                  ),
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 13.5,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      );

  Widget _buildControlPanel(
    BatchStorageSummary storage, {
    bool isScrollableInline = false,
  }) {
    final effective = _effective;
    final selectedId = _selectedId;
    final rec = _smartRec;
    final hasVideo = _tasks.any((t) => t.media.kind == MediaKind.video);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final activeModel = _models
        .where((m) => m.id == effective.upscaleModelId)
        .firstOrNull;

    final controls = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Card 1: AI Engine, Preset & Scales
        GlassPanel(
          padding: const EdgeInsets.all(14),
          borderRadius: 18,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.tune_rounded,
                    size: 16,
                    color: LuminaColors.accentCyan,
                  ),
                  const SizedBox(width: 7),
                  Text(
                    _tr('AI 引擎与挡位工坊', 'AI engine'),
                    style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
                  ),
                  const Spacer(),
                  InkWell(
                    onTap: _openModelHub,
                    borderRadius: BorderRadius.circular(99),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: (activeModel?.isInstalled == true
                                ? LuminaColors.safeGreen
                                : LuminaColors.accentCyan)
                            .withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: activeModel?.isInstalled == true
                                  ? LuminaColors.safeGreen
                                  : LuminaColors.warnAmber,
                            ),
                          ),
                          const SizedBox(width: 5),
                          UiText(
                            activeModel?.isInstalled == true
                                ? _tr('权重就绪', 'Installed')
                                : _tr('切换模型', 'Models'),
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: activeModel?.isInstalled == true
                                  ? LuminaColors.safeGreen
                                  : LuminaColors.accentCyan,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              // Content Preset chips
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: ContentPreset.values.where((p) => _adaptiveEngine || p != ContentPreset.auto).map((p) {
                  final active = _settings.preset == p;
                  return ChoiceChip(
                    label: UiText(p.label, style: const TextStyle(fontSize: 11.5)),
                    selected: active,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) {
                      final activeRec = _smartRec;
                      if (p == ContentPreset.auto && activeRec != null) {
                        _applySmartRecommendation(activeRec);
                        return;
                      }
                      if (activeRec != null &&
                          !activeRec.lockedByMetadata &&
                          p != ContentPreset.auto &&
                          p != activeRec.recommendedPreset &&
                          activeRec.featureVector.isNotEmpty) {
                        unawaited(
                          SmartLearningService.recordSceneCorrection(
                            featureVector: activeRec.featureVector,
                            currentLogit: activeRec.animeLogit,
                            chosenPreset: p,
                          ).then((_) {
                            if (!mounted) return;
                            setState(() {
                              _policyEpoch++;
                              _smartRecsByTask.clear();
                            });
                            _analyzeSelected();
                          }),
                        );
                      }
                      setState(() {
                        _settings = _settings.copyWith(
                          preset: p,
                          upscaleModelId: p == ContentPreset.auto
                              ? (activeRec?.appliedUpscaleModelId ??
                                  SmartRecommenderService.selectPresetModel(
                                    preset: ContentPreset.auto,
                                    priority: _settings.performancePriority,
                                    catalog: _models,
                                  ))
                              : SmartRecommenderService.selectPresetModel(
                                  preset: p,
                                  priority: _settings.performancePriority,
                                  catalog: _models,
                                ),
                        );
                      });
                    },
                  );
                }).toList(),
              ),
              const SizedBox(height: 10),
              // Quality vs Speed Priority Switch (auto-matches best model & VRAM tiling)
              _priorityControl(),
              if (rec != null && selectedId != null && effective.upscaleFactor != ScaleFactor.x1) ...[
                const SizedBox(height: 10),
                _SmartRecommendationBanner(
                  rec: rec,
                  currentModelId: effective.preset == ContentPreset.auto ? effective.upscaleModelId : '',
                  feedbackValue: _rlFeedbackGiven[_feedbackKey(selectedId, rec)],
                  onAdopt: () {
                    if (identical(rec, _smartRec)) {
                      _applySmartRecommendation(rec);
                    }
                  },
                  onDownloadIdeal: () {
                    final idealEntry = _models
                        .where((m) => m.id == rec.idealUpscaleModelId)
                        .firstOrNull;
                    _openModelHub(
                      initialCategory: idealEntry?.category ?? 'all',
                      highlightModelId: rec.idealUpscaleModelId,
                    );
                  },
                  onFeedback: (positive) => _giveSmartFeedback(
                    selectedId,
                    rec,
                    positive: positive,
                  ),
                ),
                LuminaCollapsibleSection(
                  expanded: rec.moireRiskDetected &&
                      !_dismissedMoireTaskIds.contains(selectedId) &&
                      effective.demoireStrength < 0.05 &&
                      _settings.aiDemoireModelId.isEmpty,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: _MoireDetectedChoiceBanner(
                      rec: rec,
                      onRemoveMost: () => _applyMoireRemovalChoice(
                        taskId: selectedId,
                        strength: (rec.learnedMoireStrength != null &&
                                rec.learnedMoireStrength! >= 0.52)
                            ? rec.learnedMoireStrength!
                            : 0.78,
                        preferGentleModel: true,
                      ),
                      onMildChroma: () => _applyMoireRemovalChoice(
                        taskId: selectedId,
                        strength: (rec.learnedMoireStrength != null &&
                                rec.learnedMoireStrength! < 0.52)
                            ? rec.learnedMoireStrength!
                            : 0.35,
                        preferGentleModel: false,
                      ),
                      onDismiss: () {
                        setState(() {
                          if (_selectedId == selectedId) {
                            _dismissedMoireTaskIds.add(selectedId);
                          }
                        });
                        unawaited(
                          SmartLearningService.recordMoireFeedback(
                            accepted: false,
                          ),
                        );
                      },
                    ),
                  ),
                ),
                LuminaCollapsibleSection(
                  expanded: ((rec.suggestOldPhotoRestore &&
                              !_settings.oldPhotoRestoreEnabled) ||
                          (rec.suggestFaceRestore &&
                              !rec.suggestOldPhotoRestore &&
                              !_settings.faceRestoreEnabled &&
                              !SmartLearningService
                                  .currentPolicy.prefersSuppressFacePrompt)) &&
                      !_dismissedPortraitTaskIds.contains(selectedId),
                  child: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: _PortraitOldPhotoChoiceBanner(
                      rec: rec,
                      faceModelReady: _models.any(
                        (m) => m.id == 'face-codeformer' && m.isInstalled,
                      ),
                      faceAlreadyEnabled: _settings.faceRestoreEnabled,
                      onEnableCombined: () {
                        final faceReady = _models.any(
                          (m) => m.id == 'face-codeformer' && m.isInstalled,
                        );
                        final isOld = rec.suggestOldPhotoRestore;
                        setState(() {
                          _dismissedPortraitTaskIds.add(selectedId);
                          _settings = _settings.copyWith(
                            oldPhotoRestoreEnabled: isOld
                                ? true
                                : _settings.oldPhotoRestoreEnabled,
                            oldPhotoScratchStrength: isOld
                                ? rec.suggestedOldPhotoScratchStrength
                                : _settings.oldPhotoScratchStrength,
                            oldPhotoToneStrength: isOld
                                ? rec.suggestedOldPhotoToneStrength
                                : _settings.oldPhotoToneStrength,
                            faceRestoreEnabled: faceReady
                                ? true
                                : _settings.faceRestoreEnabled,
                            faceFidelityW: rec.suggestedFaceFidelityW,
                            faceTtaEnabled: faceReady,
                          );
                        });
                        if (isOld) {
                          unawaited(
                            SmartLearningService.recordOldPhotoFeedback(
                              accepted: true,
                              scratchStrength:
                                  rec.suggestedOldPhotoScratchStrength,
                              toneStrength: rec.suggestedOldPhotoToneStrength,
                            ),
                          );
                        }
                        if (faceReady) {
                          unawaited(
                            SmartLearningService.recordFaceRestoreFeedback(
                              accepted: true,
                              fidelityW: rec.suggestedFaceFidelityW,
                            ),
                          );
                        }
                        unawaited(_refreshTuningPreview(true));
                      },
                      onEnableSecondary: () {
                        if (rec.suggestOldPhotoRestore) {
                          setState(() {
                            _dismissedPortraitTaskIds.add(selectedId);
                            _settings = _settings.copyWith(
                              oldPhotoRestoreEnabled: true,
                              oldPhotoScratchStrength:
                                  rec.suggestedOldPhotoScratchStrength,
                              oldPhotoToneStrength:
                                  rec.suggestedOldPhotoToneStrength,
                            );
                          });
                          unawaited(
                            SmartLearningService.recordOldPhotoFeedback(
                              accepted: true,
                              scratchStrength:
                                  rec.suggestedOldPhotoScratchStrength,
                              toneStrength: rec.suggestedOldPhotoToneStrength,
                            ),
                          );
                        } else {
                          setState(() {
                            _dismissedPortraitTaskIds.add(selectedId);
                            _settings = _settings.copyWith(
                              faceRestoreEnabled: true,
                              faceFidelityW: 0.40,
                              faceTtaEnabled: true,
                            );
                          });
                          unawaited(
                            SmartLearningService.recordFaceRestoreFeedback(
                              accepted: true,
                              fidelityW: 0.40,
                            ),
                          );
                        }
                        unawaited(_refreshTuningPreview(true));
                      },
                      onOpenModelHub: () =>
                          _openModelHub(highlightModelId: 'face-codeformer'),
                      onDismiss: () {
                        setState(() {
                          _dismissedPortraitTaskIds.add(selectedId);
                        });
                        if (rec.suggestOldPhotoRestore) {
                          unawaited(
                            SmartLearningService.recordOldPhotoFeedback(
                              accepted: false,
                            ),
                          );
                        } else if (rec.suggestFaceRestore) {
                          unawaited(
                            SmartLearningService.recordFaceRestoreFeedback(
                              accepted: false,
                            ),
                          );
                        }
                      },
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              _scaleControl(),
              const SizedBox(height: 12),
              _fpsControl(),
              if (_selectedTask != null &&
                  _selectedTask!.media.kind == MediaKind.video &&
                  (_selectedTask!.media.durationSecs ?? 0.0) > 0.5) ...[
                const SizedBox(height: 10),
                VideoTrimRangeCard(
                  durationSecs: _selectedTask!.media.durationSecs!,
                  trimStartSec: effective.trimStartSec,
                  trimEndSec: effective.trimEndSec,
                  onChanged: (s, e) => _updateVideoTrimForSelected(s, e),
                  onReset: () => _updateVideoTrimForSelected(null, null),
                ),
              ],
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  ActionChip(
                    avatar: const Icon(
                      Icons.bookmark_add_outlined,
                      size: 13.5,
                      color: LuminaColors.accentCyan,
                    ),
                    label: Text(
                      _tr('存为预设', 'Save preset'),
                      style: const TextStyle(fontSize: 10.5),
                    ),
                    visualDensity: VisualDensity.compact,
                    onPressed: _promptSaveCustomPreset,
                  ),
                  if (_selectedTask != null)
                    ActionChip(
                      avatar: Icon(
                        _selectedTask!.settingsOverride != null
                            ? Icons.push_pin_rounded
                            : Icons.push_pin_outlined,
                        size: 13.5,
                        color: _selectedTask!.settingsOverride != null
                            ? LuminaColors.accentViolet
                            : LuminaColors.accentCyan,
                      ),
                      label: Text(
                        _selectedTask!.settingsOverride != null
                            ? _tr('清除本项独立参数', 'Unpin task')
                            : _tr('锁定本项独立参数', 'Pin for task'),
                        style: const TextStyle(fontSize: 10.5),
                      ),
                      visualDensity: VisualDensity.compact,
                      onPressed: _toggleSelectedTaskOverride,
                    ),
                  for (final preset
                      in _customPresets.where((p) => p.scope == 'upscaler'))
                    InputChip(
                      label: Text(
                        preset.name,
                        style: const TextStyle(fontSize: 10.5),
                      ),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _applyCustomPreset(preset),
                      onDeleted: () => _deleteCustomPreset(preset.id),
                    ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // Card 2: Output Codec & Zero-Weight Post-Processing
        GlassPanel(
          padding: const EdgeInsets.all(14),
          borderRadius: 18,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (hasVideo) ...[
                FormatControls(_settings, true, (value) {
                  setState(() => _settings = value);
                  unawaited(_savePreferences());
                }),
                VideoRateControls(_settings, (value) {
                  setState(() => _settings = value);
                  unawaited(_savePreferences());
                }),
                DedupControls(effective.dedupMode, (value) => setState(() {
                  _manualDedup = true;
                  _settings = _settings.copyWith(dedupMode: value);
                })),
              ],
              if (!hasVideo || _tasks.any((task) => task.media.kind == MediaKind.image))
                FormatControls(_settings, false, (value) {
                  setState(() => _settings = value);
                  unawaited(_savePreferences());
                }),
              const SizedBox(height: 10),
              Material(
                type: MaterialType.transparency,
                child: SwitchListTile(
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  tileColor: Theme.of(context).colorScheme.onSurface.withValues(alpha: .05),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  title: const UiText('兼容模式',style: TextStyle(fontSize: 13,fontWeight: FontWeight.bold)),
                  subtitle: const UiText('视频使用 H.264 High · yuv420p · faststart，保留音频时转为 AAC。图片使用 JPG / PNG。适合旧电脑、Windows 播放器、微信、剪辑软件和手机。',style: TextStyle(fontSize: 12,height: 1.45)),
                  value: _settings.compatibilityMode,
                  onChanged: (value) {
                    _modeChanged = true;
                    setState(() => _settings = _settings.copyWith(compatibilityMode: value));
                    _savePreferences();
                  },
                ),
              ),
              const SizedBox(height: 8),
              if (effective.preset == ContentPreset.auto &&
                  effective.upscaleFactor != ScaleFactor.x1)
                Row(
                  children: [
                    Expanded(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              _tr('智能纹理匹配', 'Auto texture'),
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (_settings.adaptiveTexture &&
                              _smartRec != null) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: LuminaColors.accentCyan
                                    .withValues(alpha: 0.16),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                _smartRec!.rlApplied
                                    ? _tr('8D+RL', '8D+RL')
                                    : _tr('8D智能', '8D Auto'),
                                style: const TextStyle(
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w700,
                                  color: LuminaColors.accentCyan,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    LuminaStudioSwitch(
                      value: _settings.adaptiveTexture,
                      onChanged: (on) {
                        setState(() {
                          if (on && _selectedId != null) {
                            _userTunedTaskIds.remove(_selectedId);
                          }
                          _settings = _settings.copyWith(
                            adaptiveTexture: on,
                            tuning: on
                                ? const DetailTuning()
                                : effective.tuning,
                            sharpenStrength: on
                                ? 0.15
                                : effective.sharpenStrength,
                            denoiseStrength: on
                                ? 0.0
                                : effective.denoiseStrength,
                          );
                        });
                        _refreshTuningPreview(true);
                      },
                    ),
                  ],
                ),
              TextureControls(
                effective.tuning,
                (t) => setState(() {
                  final changed = t.ai != effective.tuning.ai ||
                      t.texture != effective.tuning.texture ||
                      t.clarity != effective.tuning.clarity ||
                      t.unsharp != effective.tuning.unsharp ||
                      t.detail != effective.tuning.detail ||
                      t.edge != effective.tuning.edge;
                  if (changed && _selectedId != null) {
                    _userTunedTaskIds.add(_selectedId!);
                  }
                  _settings = _settings.copyWith(
                    adaptiveTexture: !changed && _settings.adaptiveTexture,
                    tuning: t,
                    sharpenStrength: changed && _settings.adaptiveTexture
                        ? effective.sharpenStrength
                        : _settings.sharpenStrength,
                    denoiseStrength: changed && _settings.adaptiveTexture
                        ? effective.denoiseStrength
                        : _settings.denoiseStrength,
                  );
                }),
                _refreshTuningPreview,
                () {
                  setState(() {
                    if (_selectedId != null) {
                      _userTunedTaskIds.remove(_selectedId);
                    }
                    _manualTta = false;
                    _manualBlend = false;
                    _changeFilter(sharp: 0.15);
                    _settings = _settings.copyWith(
                      adaptiveTexture: true,
                      tuning: const DetailTuning(),
                      denoiseStrength: 0.0,
                      sharpenStrength: 0.15,
                    );
                  });
                  _refreshTuningPreview(true);
                },
                enabled: effective.upscaleFactor != ScaleFactor.x1,
                onActiveHintChanged: (h) {
                  if (_activeSliderHint != h) {
                    setState(() => _activeSliderHint = h);
                  }
                },
              ),
              StudioSliderRow(
                label: _tr('锐化', 'Sharpen'),
                hint: _tr(
                  '锐化：全局细微提锐，适度 10–25% 让出图更干脆利落；拉过高易出现锯齿与噪点感（智能纹理匹配开启时会按场景自动适配）',
                  'Sharpen: subtle global crispness (10–25% recommended); auto-matched per scene when Auto texture is enabled.',
                ),
                onActiveHintChanged: (h) {
                  if (_activeSliderHint != h) {
                    setState(() => _activeSliderHint = h);
                  }
                },
                value: effective.sharpenStrength,
                onChanged: (v) => setState(() {
                  if (_selectedId != null) {
                    _userTunedTaskIds.add(_selectedId!);
                  }
                  if (_settings.adaptiveTexture) {
                    _settings = _settings.copyWith(
                      adaptiveTexture: false,
                      tuning: effective.tuning,
                      denoiseStrength: effective.denoiseStrength,
                    );
                  }
                  _changeFilter(sharp: v);
                }),
                onChangeEnd: (_) => _refreshTuningPreview(false),
              ),
              StudioSliderRow(
                label: _tr('轻度降噪', 'Denoise'),
                hint: _tr(
                  '轻度降噪：双边平滑残留彩噪与暗部颗粒；过高会轻微柔化皮肤毛孔与细微纹理（智能纹理匹配开启时会按噪点自动介入）',
                  'Denoise: edge-preserving bilateral cleanup for grain/blocks; auto-matched when Auto texture is enabled.',
                ),
                onActiveHintChanged: (h) {
                  if (_activeSliderHint != h) {
                    setState(() => _activeSliderHint = h);
                  }
                },
                value: effective.denoiseStrength,
                onChanged: (v) => setState(() {
                  if (_selectedId != null) {
                    _userTunedTaskIds.add(_selectedId!);
                  }
                  _settings = _settings.copyWith(
                    adaptiveTexture: false,
                    tuning: _settings.adaptiveTexture
                        ? effective.tuning
                        : _settings.tuning,
                    sharpenStrength: _settings.adaptiveTexture
                        ? effective.sharpenStrength
                        : _settings.sharpenStrength,
                    denoiseStrength: v,
                  );
                }),
                onChangeEnd: (_) => _refreshTuningPreview(false),
              ),
              AnimatedSize(
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: _activeSliderHint == null
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: LuminaColors.accentCyan
                                .withValues(alpha: isDark ? 0.10 : 0.08),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: LuminaColors.accentCyan
                                  .withValues(alpha: 0.28),
                            ),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Padding(
                                padding: EdgeInsets.only(top: 1.5),
                                child: Icon(
                                  Icons.info_outline_rounded,
                                  size: 13,
                                  color: LuminaColors.accentCyan,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  _activeSliderHint!,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    height: 1.38,
                                    color: isDark
                                        ? Colors.white.withValues(alpha: 0.82)
                                        : Colors.black87,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
              ),
              const SizedBox(height: 6),
              Divider(
                height: 1,
                color: isDark
                    ? Colors.white.withValues(alpha: 0.07)
                    : Colors.black.withValues(alpha: 0.07),
              ),
              const SizedBox(height: 8),
              // Flat precision studio rows (zero nested box clutter, zero M3 switch overflow!)
              Row(
                children: [
                  Icon(
                    Icons.grid_off_rounded,
                    size: 14,
                    color: effective.demoireStrength > 0.005
                        ? LuminaColors.accentCyan
                        : (isDark ? Colors.white54 : Colors.black45),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: UiTooltip(
                      message: '在超分前去除丝袜/高密织物彩虹摩尔纹与波浪干涉',
                      child: Text(
                        _tr('织物去摩尔纹', 'Fabric moiré reduction'),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: isDark ? Colors.white.withValues(alpha: 0.88) : Colors.black87,
                        ),
                      ),
                    ),
                  ),
                  LuminaStudioSwitch(
                    value: effective.demoireStrength > 0.005,
                    onChanged: (on) {
                      final hadPrev = _selectedTask != null &&
                          _previewCache.containsKey(
                            _previewKey(_selectedTask!.id),
                          );
                      setState(() {
                        _changeFilter(
                          strength: on ? 0.30 : 0.0,
                          sharp: on && effective.sharpenStrength > 0.08
                              ? 0.05
                              : effective.sharpenStrength,
                        );
                      });
                      if (hadPrev) unawaited(_runLiveAiPreview());
                    },
                  ),
                ],
              ),
              LuminaCollapsibleSection(
                expanded: effective.demoireStrength > 0.005,
                child: Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: StudioSliderRow(
                    label: _tr('强度', 'Strength'),
                    leadingIndent: 21,
                    subdued: true,
                    value: effective.demoireStrength.clamp(0.0, 1.0),
                    onChanged: (v) => setState(
                      () => _changeFilter(strength: v),
                    ),
                    onChangeEnd: (_) {
                      final sel = _selectedTask;
                      if (sel != null && _previewCache.isNotEmpty) {
                        unawaited(_runLiveAiPreview());
                      }
                    },
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  const SizedBox(width: 21),
                  Text(
                    _tr('1× 模型', '1× model'),
                    style: TextStyle(
                      fontSize: 11,
                      color: isDark ? Colors.white54 : Colors.black54,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: UiText(
                      _settings.aiDemoireModelId.isEmpty
                          ? _tr('未启用', 'Off')
                          : (_models
                                  .where(
                                    (m) => m.id == _settings.aiDemoireModelId,
                                  )
                                  .firstOrNull
                                  ?.name
                                  .split(' (')
                                  .first ??
                              _settings.aiDemoireModelId),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: _settings.aiDemoireModelId.isEmpty
                            ? FontWeight.w400
                            : FontWeight.w600,
                        color: _settings.aiDemoireModelId.isEmpty
                            ? (isDark ? Colors.white38 : Colors.black38)
                            : LuminaColors.accentCyan,
                      ),
                    ),
                  ),
                  if (_settings.aiDemoireModelId.isNotEmpty) ...[
                    const SizedBox(width: 4),
                    InkWell(
                      onTap: () => setState(
                        () => _settings = _settings.copyWith(
                          aiDemoireModelId: '',
                        ),
                      ),
                      borderRadius: BorderRadius.circular(5),
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: Icon(
                          Icons.close_rounded,
                          size: 13,
                          color: isDark ? Colors.white54 : Colors.black54,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(width: 6),
                  InkWell(
                    onTap: () => _openModelHub(initialCategory: 'demoire'),
                    borderRadius: BorderRadius.circular(6),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: isDark
                            ? LuminaColors.darkElevated
                            : LuminaColors.lightElevated,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: isDark
                              ? Colors.white.withValues(alpha: 0.10)
                              : Colors.black.withValues(alpha: 0.10),
                        ),
                      ),
                      child: Text(
                        _tr('配置', 'Configure'),
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: isDark ? Colors.white70 : Colors.black87,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Divider(
                height: 1,
                color: isDark
                    ? Colors.white.withValues(alpha: 0.07)
                    : Colors.black.withValues(alpha: 0.07),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(
                    Icons.memory_rounded,
                    size: 14,
                    color: _settings.heterogeneousPipeline
                        ? LuminaColors.accentCyan
                        : (isDark ? Colors.white54 : Colors.black45),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: UiTooltip(
                      message:
                          '图片批处理：热模型常驻零重载 + CPU 预解码 ∥ GPU 推理 ∥ CPU 后处理与管道高速编码；\n视频：CPU 解码/去摩尔纹/后处理 ∥ GPU 超分插帧 ∥ NVENC 并发（任务结束自动释放显存）',
                      child: Text(
                        _tr('CPU+GPU 异构并行', 'CPU + GPU parallel processing'),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: isDark ? Colors.white.withValues(alpha: 0.88) : Colors.black87,
                        ),
                      ),
                    ),
                  ),
                  LuminaStudioSwitch(
                    value: _settings.heterogeneousPipeline,
                    onChanged: (v) => setState(
                      () => _settings = _settings.copyWith(
                        heterogeneousPipeline: v,
                      ),
                    ),
                  ),
                ],
              ),
              if (hasVideo) ...[
                const SizedBox(height: 8),
                Divider(
                  height: 1,
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.07)
                      : Colors.black.withValues(alpha: 0.07),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(
                      Icons.compare_arrows_rounded,
                      size: 14,
                      color: _settings.rifeEnsemble
                          ? LuminaColors.accentCyan
                          : (isDark ? Colors.white54 : Colors.black45),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: UiTooltip(
                        message: _tr(
                          '在 GPU 显存内融合正向 (I0→I1, t) 与反向 (I1→I0, 1−t) 双向光流与遮挡掩码后再变形，大幅减少快速大位移与遮挡边缘鬼影（补帧耗时约 ×1.8，质量优先推荐）。',
                          'Averages forward (I0->I1, t) and reverse (I1->I0, 1-t) optical flow and occlusion masks on GPU before warping to reduce large-motion ghosting (~1.8x slower, best for Quality mode).',
                        ),
                        child: Text(
                          _tr('双向光流融合 (Ensemble)', 'Bidirectional flow (Ensemble)'),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: isDark
                                ? Colors.white.withValues(alpha: 0.88)
                                : Colors.black87,
                          ),
                        ),
                      ),
                    ),
                    LuminaStudioSwitch(
                      value: _settings.rifeEnsemble,
                      onChanged: (v) => setState(
                        () => _settings = _settings.copyWith(
                          rifeEnsemble: v,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Divider(
                  height: 1,
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.07)
                      : Colors.black.withValues(alpha: 0.07),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(
                      Icons.auto_fix_high_rounded,
                      size: 14,
                      color: _settings.temporalStabilize
                          ? LuminaColors.accentCyan
                          : (isDark ? Colors.white54 : Colors.black45),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: UiTooltip(
                        message: _tr(
                          '复用 GPU RIFE 低分光流把上一帧超分画面对齐到当前帧，结合 3×3 邻域钳位与遮挡门控平滑高频闪烁，消除视频树叶/织物/远景呼吸效应（切镜自动重置，零拖影）。',
                          'Warps the previous upscaled frame onto the current frame using low-res GPU RIFE optical flow with 3x3 neighborhood clamping and occlusion gating to eliminate video SR shimmer without ghosting.',
                        ),
                        child: Text(
                          _tr('时域防闪烁 (光流稳像)', 'Temporal stability (Optical flow)'),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: isDark
                                ? Colors.white.withValues(alpha: 0.88)
                                : Colors.black87,
                          ),
                        ),
                      ),
                    ),
                    LuminaStudioSwitch(
                      value: _settings.temporalStabilize,
                      onChanged: (v) => setState(
                        () => _settings = _settings.copyWith(
                          temporalStabilize: v,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Divider(
                  height: 1,
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.07)
                      : Colors.black.withValues(alpha: 0.07),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(
                      Icons.hdr_on_rounded,
                      size: 14,
                      color: (_settings.output10Bit && !_settings.compatibilityMode)
                          ? LuminaColors.accentCyan
                          : (isDark ? Colors.white54 : Colors.black45),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: UiTooltip(
                        message: _tr(
                          '使用 H.265 / AV1 输出 10-bit P010 精准色深（BT.709 / BT.2020）并自动透传 HDR10 / HLG 色彩标签，显著减少天空与暗部色带。兼容模式或 H.264 下自动回退 8-bit。',
                          'Outputs 10-bit P010 color with BT.709/BT.2020 matrices for H.265/AV1 and preserves HDR10/HLG tags to prevent banding. Falls back to 8-bit in compatibility mode or H.264.',
                        ),
                        child: Text(
                          _tr('10-bit 色深 / HDR 透传', '10-bit color & HDR passthrough'),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: isDark
                                ? Colors.white.withValues(alpha: 0.88)
                                : Colors.black87,
                          ),
                        ),
                      ),
                    ),
                    Opacity(
                      opacity: _settings.compatibilityMode ? 0.45 : 1.0,
                      child: LuminaStudioSwitch(
                        value: _settings.output10Bit && !_settings.compatibilityMode,
                        onChanged: (v) {
                          if (_settings.compatibilityMode) return;
                          setState(
                            () => _settings = _settings.copyWith(
                              output10Bit: v,
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Divider(
                  height: 1,
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.07)
                      : Colors.black.withValues(alpha: 0.07),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(
                      Icons.playlist_play_rounded,
                      size: 14,
                      color: _settings.chunkedResumeEnabled
                          ? LuminaColors.accentCyan
                          : (isDark ? Colors.white54 : Colors.black45),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: UiTooltip(
                        message: _tr(
                          '超过 2 分钟的长视频自动按关键帧（GOP）分段独立落盘并保存断点；崩溃、断电或取消后重新开始将自动跳过已完成分片，末尾零重编码瞬秒合并并直通原音轨。',
                          'Automatically splits videos longer than 2 minutes along keyframes (GOP) with atomic checkpoints; restarting after crash or cancel skips finished chunks and concatenates losslessly with original audio.',
                        ),
                        child: Text(
                          _tr('长视频 GOP 分片断点续传', 'Long-video GOP chunked resume'),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: isDark
                                ? Colors.white.withValues(alpha: 0.88)
                                : Colors.black87,
                          ),
                        ),
                      ),
                    ),
                    LuminaStudioSwitch(
                      value: _settings.chunkedResumeEnabled,
                      onChanged: (v) => setState(
                        () => _settings = _settings.copyWith(
                          chunkedResumeEnabled: v,
                        ),
                      ),
                    ),
                  ],
                ),
                LuminaCollapsibleSection(
                  expanded: _settings.chunkedResumeEnabled,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Row(
                      children: [
                        Text(
                          _tr('分片步长', 'Chunk size'),
                          style: TextStyle(
                            fontSize: 11,
                            color: isDark ? Colors.white54 : Colors.black54,
                          ),
                        ),
                        const Spacer(),
                        for (final sec in const [30, 60, 120]) ...[
                          if (sec != 30) const SizedBox(width: 4),
                          InkWell(
                            borderRadius: BorderRadius.circular(6),
                            onTap: () => setState(
                              () => _settings = _settings.copyWith(
                                chunkDurationSec: sec,
                              ),
                            ),
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 180),
                              curve: Curves.easeOutCubic,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: _settings.chunkDurationSec == sec
                                    ? LuminaColors.accentCyan
                                        .withValues(alpha: 0.18)
                                    : (isDark
                                        ? Colors.white.withValues(alpha: 0.05)
                                        : Colors.black.withValues(alpha: 0.04)),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: _settings.chunkDurationSec == sec
                                      ? LuminaColors.accentCyan
                                          .withValues(alpha: 0.55)
                                      : Colors.transparent,
                                ),
                              ),
                              child: Text(
                                '${sec}s',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: _settings.chunkDurationSec == sec
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  color: _settings.chunkDurationSec == sec
                                      ? LuminaColors.accentCyan
                                      : (isDark
                                          ? Colors.white70
                                          : Colors.black54),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
              if (!hasVideo) ...[
                const SizedBox(height: 8),
                Divider(
                  height: 1,
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.07)
                      : Colors.black.withValues(alpha: 0.07),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(
                      Icons.grid_view_rounded,
                      size: 14,
                      color: effective.imageTtaMode >= 2
                          ? LuminaColors.accentCyan
                          : (isDark ? Colors.white54 : Colors.black45),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: UiTooltip(
                        message: _tr(
                          '导出静态图时对原图执行多方向翻转/旋转推理并逆变换平均（2×/4×/8× 自集成），显著抑制伪影并提升边缘与微纹理精细度（仅导出阶段生效，预览保持瞬时响应）。质量模式下小/中图自动启用 2×。',
                          'Runs multi-orientation dihedral self-ensemble (2x/4x/8x) during static image export to reduce artifacts and sharpen fine textures (live preview stays instant). Auto-enabled at 2x in Quality mode for <=2.5MP photos.',
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                _tr('静态图 TTA 自集成', 'Image TTA self-ensemble'),
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: isDark
                                      ? Colors.white.withValues(alpha: 0.88)
                                      : Colors.black87,
                                ),
                              ),
                            ),
                            if (!_manualTta &&
                                _settings.preset == ContentPreset.auto &&
                                (_smartRec?.recommendedTtaMode ?? 0) >= 2) ...[
                              const SizedBox(width: 5),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: LuminaColors.accentCyan
                                      .withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  _tr('智能', 'Auto'),
                                  style: const TextStyle(
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w700,
                                    color: LuminaColors.accentCyan,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    TtaSegmentedBar(
                      value: effective.imageTtaMode,
                      offLabel: _tr('关', 'Off'),
                      isDark: isDark,
                      onChanged: (m) {
                        setState(() {
                          _manualTta = true;
                          _settings = _settings.copyWith(imageTtaMode: m);
                        });
                        unawaited(
                          SmartLearningService.recordTtaFeedback(
                            chosenMode: m,
                          ),
                        );
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Divider(
                  height: 1,
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.07)
                      : Colors.black.withValues(alpha: 0.07),
                ),
                const SizedBox(height: 8),
                Builder(
                  builder: (context) {
                    final blendCandidates = _models
                        .where(
                          (m) =>
                              m.isInstalled &&
                              m.category != 'interpolation' &&
                              m.category != 'rife_interp' &&
                              m.category != 'demoire' &&
                              m.category != 'face_restore' &&
                              m.category != 'semantic' &&
                              m.id != 'anime4k-v4' &&
                              m.id != _effective.upscaleModelId,
                        )
                        .toList();
                    final activeBlendId = blendCandidates
                            .any((m) => m.id == effective.blendModelId)
                        ? effective.blendModelId
                        : '';
                    final isAutoBlend = !_manualBlend &&
                        _settings.preset == ContentPreset.auto &&
                        (_smartRec?.recommendedBlendModelId.isNotEmpty ??
                            false) &&
                        activeBlendId == _smartRec?.recommendedBlendModelId;
                    final pctB = (effective.blendAlpha * 100).round();
                    final pctA = 100 - pctB;
                    final activeModel = blendCandidates
                        .where((m) => m.id == activeBlendId)
                        .firstOrNull;
                    final primaryModelId = effective.upscaleModelId;
                    const rrdbSet = {
                      'realesrgan-x4plus',
                      'ultrasharp-4x',
                      'remacri-4x',
                      'high-fidelity-4x',
                      'ultramix-balanced-4x',
                      '4x-nmkd-siax',
                      '4x-nomos8k-sc',
                      '4x-lsdir',
                      'digital-art-4x',
                    };
                    bool isSameArch(String candidateId) =>
                        rrdbSet.contains(primaryModelId) &&
                        rrdbSet.contains(candidateId);

                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        InkWell(
                          borderRadius: BorderRadius.circular(9),
                          onTap: () => setState(
                            () => _blendPickerExpanded = !_blendPickerExpanded,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.blender_rounded,
                                  size: 14,
                                  color: activeBlendId.isNotEmpty
                                      ? LuminaColors.accentCyan
                                      : (isDark
                                            ? Colors.white54
                                            : Colors.black45),
                                ),
                                const SizedBox(width: 7),
                                UiTooltip(
                                  message: _tr(
                                    '在内存中线性插值混合两个超分模型的权重（同架构 RRDB 模型零额外耗时；跨架构自动双模融合），实时预览与导出均生效。老照片在平衡/质量档自动启用互补融合。',
                                    'Blends two upscaler models in memory (zero extra time for matching RRDB architectures, automatic dual-pass across architectures). Auto-enabled for old photos in Balanced & Quality modes.',
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        _tr('模型权重混合', 'Model weight blend'),
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: isDark
                                              ? Colors.white
                                                    .withValues(alpha: 0.88)
                                              : Colors.black87,
                                        ),
                                      ),
                                      if (isAutoBlend) ...[
                                        const SizedBox(width: 5),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 5,
                                            vertical: 1,
                                          ),
                                          decoration: BoxDecoration(
                                            color: LuminaColors.accentCyan
                                                .withValues(alpha: 0.16),
                                            borderRadius: BorderRadius.circular(
                                              4,
                                            ),
                                          ),
                                          child: Text(
                                            _tr('智能', 'Auto'),
                                            style: const TextStyle(
                                              fontSize: 9.5,
                                              fontWeight: FontWeight.w700,
                                              color: LuminaColors.accentCyan,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: AnimatedContainer(
                                    duration: const Duration(milliseconds: 180),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: _blendPickerExpanded
                                          ? LuminaColors.accentCyan
                                                .withValues(alpha: 0.12)
                                          : (activeBlendId.isNotEmpty
                                                ? LuminaColors.accentCyan
                                                      .withValues(
                                                        alpha: isDark
                                                            ? 0.10
                                                            : 0.08,
                                                      )
                                                : (isDark
                                                      ? Colors.white.withValues(
                                                          alpha: 0.05,
                                                        )
                                                      : Colors.black.withValues(
                                                          alpha: 0.04,
                                                        ))),
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(
                                        color: _blendPickerExpanded ||
                                                activeBlendId.isNotEmpty
                                            ? LuminaColors.accentCyan
                                                  .withValues(alpha: 0.45)
                                            : (isDark
                                                  ? Colors.white12
                                                  : Colors.black12),
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            activeModel != null
                                                ? activeModel.name
                                                : _tr(
                                                    '关闭 (单模型)',
                                                    'Off (Single)',
                                                  ),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight:
                                                  activeBlendId.isNotEmpty
                                                  ? FontWeight.w600
                                                  : FontWeight.w500,
                                              color: activeBlendId.isNotEmpty
                                                  ? LuminaColors.accentCyan
                                                  : (isDark
                                                        ? Colors.white70
                                                        : Colors.black54),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 4),
                                        AnimatedRotation(
                                          turns: _blendPickerExpanded
                                              ? 0.5
                                              : 0.0,
                                          duration: const Duration(
                                            milliseconds: 220,
                                          ),
                                          curve: Curves.easeOutCubic,
                                          child: Icon(
                                            Icons.keyboard_arrow_down_rounded,
                                            size: 16,
                                            color: _blendPickerExpanded ||
                                                    activeBlendId.isNotEmpty
                                                ? LuminaColors.accentCyan
                                                : (isDark
                                                      ? Colors.white54
                                                      : Colors.black45),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        // Smooth inline darkroom glass drawer (replaces jarring Material dropdown!)
                        AnimatedSize(
                          duration: const Duration(milliseconds: 230),
                          curve: Curves.easeOutCubic,
                          alignment: Alignment.topCenter,
                          child: !_blendPickerExpanded
                              ? const SizedBox.shrink()
                              : Padding(
                                  padding: const EdgeInsets.only(top: 7),
                                  child: Container(
                                    constraints: const BoxConstraints(
                                      maxHeight: 220,
                                    ),
                                    decoration: BoxDecoration(
                                      color: isDark
                                          ? const Color(0xFF0E131B)
                                          : const Color(0xFFF3F6FA),
                                      borderRadius: BorderRadius.circular(11),
                                      border: Border.all(
                                        color: LuminaColors.accentCyan
                                            .withValues(alpha: 0.28),
                                      ),
                                    ),
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(11),
                                      child: ListView(
                                        shrinkWrap: true,
                                        padding: const EdgeInsets.all(5),
                                        children: [
                                          _BlendOptionTile(
                                            title: _tr(
                                              '关闭 (仅使用主模型)',
                                              'Off (Single model)',
                                            ),
                                            subtitle: _tr(
                                              '标准单模型推理',
                                              'Standard single-model pass',
                                            ),
                                            selected: activeBlendId.isEmpty,
                                            isDark: isDark,
                                            onTap: () {
                                              setState(() {
                                                _manualBlend = true;
                                                _blendPickerExpanded = false;
                                                _settings = _settings.copyWith(
                                                  blendModelId: '',
                                                );
                                              });
                                              unawaited(
                                                SmartLearningService
                                                    .recordBlendFeedback(
                                                  enabled: false,
                                                ),
                                              );
                                              unawaited(
                                                _refreshTuningPreview(true),
                                              );
                                            },
                                          ),
                                          for (final m in blendCandidates)
                                            _BlendOptionTile(
                                              title: m.name,
                                              subtitle: isSameArch(m.id)
                                                  ? _tr(
                                                      '同架构内存权重插值 · 0 额外耗时',
                                                      'Same-arch weight blend · 0 overhead',
                                                    )
                                                  : _tr(
                                                      '跨架构双模输出融合',
                                                      'Cross-arch dual-model blend',
                                                    ),
                                              badge: isSameArch(m.id)
                                                  ? _tr('0耗时', 'Fast')
                                                  : null,
                                              selected: activeBlendId == m.id,
                                              isDark: isDark,
                                              onTap: () {
                                                setState(() {
                                                  _manualBlend = true;
                                                  _blendPickerExpanded = false;
                                                  _settings = _settings
                                                      .copyWith(
                                                        blendModelId: m.id,
                                                      );
                                                });
                                                unawaited(
                                                  SmartLearningService
                                                      .recordBlendFeedback(
                                                    enabled: true,
                                                    alpha: effective.blendAlpha,
                                                  ),
                                                );
                                                unawaited(
                                                  _refreshTuningPreview(true),
                                                );
                                              },
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                        ),
                        AnimatedSize(
                          duration: const Duration(milliseconds: 200),
                          curve: Curves.easeOutCubic,
                          alignment: Alignment.topCenter,
                          child: activeBlendId.isEmpty
                              ? const SizedBox.shrink()
                              : Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: Row(
                                    children: [
                                      Text(
                                        _tr('混合比例', 'Blend ratio'),
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: isDark
                                              ? Colors.white60
                                              : Colors.black54,
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: SliderTheme(
                                          data: SliderTheme.of(context)
                                              .copyWith(
                                                trackHeight: 2.5,
                                                thumbShape:
                                                    const RoundSliderThumbShape(
                                                      enabledThumbRadius: 5.5,
                                                    ),
                                                overlayShape:
                                                    const RoundSliderOverlayShape(
                                                      overlayRadius: 11,
                                                    ),
                                              ),
                                          child: Slider(
                                            value: effective.blendAlpha.clamp(
                                              0.1,
                                              0.9,
                                            ),
                                            min: 0.1,
                                            max: 0.9,
                                            divisions: 16,
                                            activeColor:
                                                LuminaColors.accentCyan,
                                            onChanged: (v) => setState(() {
                                              _manualBlend = true;
                                              _settings = _settings.copyWith(
                                                blendModelId: activeBlendId,
                                                blendAlpha: v,
                                              );
                                            }),
                                            onChangeEnd: (_) => unawaited(
                                              _refreshTuningPreview(true),
                                            ),
                                          ),
                                        ),
                                      ),
                                      Text(
                                        '$pctA% / $pctB%',
                                        style: const TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w600,
                                          color: LuminaColors.accentCyan,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 8),
                Divider(
                  height: 1,
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.07)
                      : Colors.black.withValues(alpha: 0.07),
                ),
                const SizedBox(height: 8),
                Builder(
                  builder: (context) {
                    final faceReady = _models.any(
                      (m) => m.id == 'face-codeformer' && m.isInstalled,
                    );
                    final pct = (_settings.faceRestoreStrength * 100).round();
                    final wVal = _settings.faceFidelityW.clamp(0.15, 0.90);
                    final grainPct = (_settings.faceGrainMatch * 100).round();
                    final scratchPct =
                        (_settings.oldPhotoScratchStrength * 100).round();
                    final tonePct =
                        (_settings.oldPhotoToneStrength * 100).round();
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.healing_rounded,
                              size: 14,
                              color: _settings.oldPhotoRestoreEnabled
                                  ? LuminaColors.accentCyan
                                  : (isDark ? Colors.white54 : Colors.black45),
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: UiTooltip(
                                message: _tr(
                                  '在超分前优先清除老照片白点/折痕/划痕，并自适应校正泛黄褪色与色阶动态范围（黑白老照片自动锁定零偏色，仅恢复反差），防止划痕被 AI 放大。',
                                  'Repairs dust specks, scratches, and creases before upscaling and revives faded/yellowed tones (strictly monochrome-safe on B&W photos) so scratches are never amplified by SR.',
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        _tr(
                                          '老照片去划痕 / 褪色还原',
                                          'Old photo scratch & tone restore',
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: isDark
                                              ? Colors.white
                                                  .withValues(alpha: 0.88)
                                              : Colors.black87,
                                        ),
                                      ),
                                    ),
                                    if ((_smartRec?.suggestOldPhotoRestore ??
                                            false) &&
                                        !_settings.oldPhotoRestoreEnabled) ...[
                                      const SizedBox(width: 5),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 5,
                                          vertical: 1,
                                        ),
                                        decoration: BoxDecoration(
                                          color: LuminaColors.warnAmber
                                              .withValues(alpha: 0.18),
                                          borderRadius:
                                              BorderRadius.circular(4),
                                        ),
                                        child: Text(
                                          _tr('建议开启', 'Suggested'),
                                          style: const TextStyle(
                                            fontSize: 9.5,
                                            fontWeight: FontWeight.w700,
                                            color: LuminaColors.warnAmber,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                            LuminaStudioSwitch(
                              value: _settings.oldPhotoRestoreEnabled,
                              onChanged: (v) {
                                setState(
                                  () => _settings = _settings.copyWith(
                                    oldPhotoRestoreEnabled: v,
                                  ),
                                );
                                unawaited(_refreshTuningPreview(true));
                              },
                            ),
                          ],
                        ),
                        LuminaCollapsibleSection(
                          expanded: _settings.oldPhotoRestoreEnabled,
                          child: Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Column(
                              children: [
                                Row(
                                  children: [
                                    Text(
                                      _tr('划痕斑点', 'Scratches'),
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: isDark
                                            ? Colors.white60
                                            : Colors.black54,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: SliderTheme(
                                        data: SliderTheme.of(context).copyWith(
                                          trackHeight: 2.5,
                                          thumbShape:
                                              const RoundSliderThumbShape(
                                            enabledThumbRadius: 5.5,
                                          ),
                                          overlayShape:
                                              const RoundSliderOverlayShape(
                                            overlayRadius: 11,
                                          ),
                                        ),
                                        child: Slider(
                                          value: _settings
                                              .oldPhotoScratchStrength
                                              .clamp(0.0, 1.0),
                                          min: 0.0,
                                          max: 1.0,
                                          divisions: 20,
                                          activeColor: LuminaColors.accentCyan,
                                          onChanged: (v) => setState(
                                            () => _settings = _settings.copyWith(
                                              oldPhotoScratchStrength: v,
                                            ),
                                          ),
                                          onChangeEnd: (_) => unawaited(
                                            _refreshTuningPreview(true),
                                          ),
                                        ),
                                      ),
                                    ),
                                    Text(
                                      '$scratchPct%',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: LuminaColors.accentCyan,
                                      ),
                                    ),
                                  ],
                                ),
                                Row(
                                  children: [
                                    Text(
                                      _tr('褪色去黄', 'Tone / WB'),
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: isDark
                                            ? Colors.white60
                                            : Colors.black54,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: SliderTheme(
                                        data: SliderTheme.of(context).copyWith(
                                          trackHeight: 2.5,
                                          thumbShape:
                                              const RoundSliderThumbShape(
                                            enabledThumbRadius: 5.5,
                                          ),
                                          overlayShape:
                                              const RoundSliderOverlayShape(
                                            overlayRadius: 11,
                                          ),
                                        ),
                                        child: Slider(
                                          value: _settings.oldPhotoToneStrength
                                              .clamp(0.0, 1.0),
                                          min: 0.0,
                                          max: 1.0,
                                          divisions: 20,
                                          activeColor: LuminaColors.accentCyan,
                                          onChanged: (v) => setState(
                                            () => _settings = _settings.copyWith(
                                              oldPhotoToneStrength: v,
                                            ),
                                          ),
                                          onChangeEnd: (_) => unawaited(
                                            _refreshTuningPreview(true),
                                          ),
                                        ),
                                      ),
                                    ),
                                    Text(
                                      '$tonePct%',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: LuminaColors.accentCyan,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Divider(
                          height: 1,
                          color: isDark
                              ? Colors.white.withValues(alpha: 0.07)
                              : Colors.black.withValues(alpha: 0.07),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Icon(
                              Icons.face_retouching_natural_rounded,
                              size: 14,
                              color: (_settings.faceRestoreEnabled && faceReady)
                                  ? LuminaColors.accentCyan
                                  : (isDark ? Colors.white54 : Colors.black45),
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: UiTooltip(
                                message: _tr(
                                  '通过 SCRFD 5点定位 + Catmull-Rom 双三次对齐至 512×512，支持真 CodeFormer 神经保真度 w、五官水平翻转 TTA 2×、YCbCr 光影对齐与胶片肤质颗粒匹配，无人脸自动跳过。',
                                  'Uses SCRFD 5-point landmarks + Catmull-Rom bicubic alignment to 512x512 with dynamic CodeFormer neural fidelity w, optional 2x flip Face TTA, YCbCr tone alignment, and film-grain texture matching.',
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        _tr(
                                          '人像专项修复 (CodeFormer)',
                                          'Portrait face restore (CodeFormer)',
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: isDark
                                              ? Colors.white
                                                  .withValues(alpha: 0.88)
                                              : Colors.black87,
                                        ),
                                      ),
                                    ),
                                    if ((_smartRec?.suggestFaceRestore ??
                                            false) &&
                                        !_settings.faceRestoreEnabled) ...[
                                      const SizedBox(width: 5),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 5,
                                          vertical: 1,
                                        ),
                                        decoration: BoxDecoration(
                                          color: LuminaColors.accentCyan
                                              .withValues(alpha: 0.16),
                                          borderRadius:
                                              BorderRadius.circular(4),
                                        ),
                                        child: Text(
                                          _tr('建议开启', 'Suggested'),
                                          style: const TextStyle(
                                            fontSize: 9.5,
                                            fontWeight: FontWeight.w700,
                                            color: LuminaColors.accentCyan,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                            LuminaStudioSwitch(
                              value: _settings.faceRestoreEnabled,
                              onChanged: (v) {
                                setState(
                                  () => _settings = _settings.copyWith(
                                    faceRestoreEnabled: v,
                                  ),
                                );
                                unawaited(_refreshTuningPreview(true));
                              },
                            ),
                          ],
                        ),
                        LuminaCollapsibleSection(
                          expanded: _settings.faceRestoreEnabled,
                          child: Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: !faceReady
                                ? Text(
                                    _tr(
                                      '未检测到 CodeFormer 权重，请先在模型中心下载「人像修复」模型包。',
                                      'CodeFormer weights not installed. Download Face Restore from Model Hub first.',
                                    ),
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: isDark
                                          ? Colors.amber.shade300
                                          : Colors.amber.shade800,
                                    ),
                                  )
                                : Column(
                                    children: [
                                      Row(
                                        children: [
                                          Text(
                                            _tr('融合强度', 'Blend'),
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: isDark
                                                  ? Colors.white60
                                                  : Colors.black54,
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: SliderTheme(
                                              data: SliderTheme.of(context)
                                                  .copyWith(
                                                trackHeight: 2.5,
                                                thumbShape:
                                                    const RoundSliderThumbShape(
                                                  enabledThumbRadius: 5.5,
                                                ),
                                                overlayShape:
                                                    const RoundSliderOverlayShape(
                                                  overlayRadius: 11,
                                                ),
                                              ),
                                              child: Slider(
                                                value: _settings
                                                    .faceRestoreStrength
                                                    .clamp(0.2, 1.0),
                                                min: 0.2,
                                                max: 1.0,
                                                divisions: 16,
                                                activeColor:
                                                    LuminaColors.accentCyan,
                                                onChanged: (v) => setState(
                                                  () => _settings =
                                                      _settings.copyWith(
                                                    faceRestoreStrength: v,
                                                  ),
                                                ),
                                                onChangeEnd: (_) => unawaited(
                                                  _refreshTuningPreview(true),
                                                ),
                                              ),
                                            ),
                                          ),
                                          Text(
                                            '$pct%',
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: LuminaColors.accentCyan,
                                            ),
                                          ),
                                        ],
                                      ),
                                      Row(
                                        children: [
                                          UiTooltip(
                                            message: _tr(
                                              'CodeFormer 内部神经保真权重 w：低值 (0.25~0.45) 强力重构极模糊老照片五官，高值 (0.65~0.85) 严格保留现代人像本人相貌特征。',
                                              'CodeFormer internal neural CFT weight w: lower (0.25-0.45) aggressively restores blurry old portraits; higher (0.65-0.85) strictly preserves identity.',
                                            ),
                                            child: Text(
                                              _tr('保真权重 w', 'Fidelity w'),
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: isDark
                                                    ? Colors.white60
                                                    : Colors.black54,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: SliderTheme(
                                              data: SliderTheme.of(context)
                                                  .copyWith(
                                                trackHeight: 2.5,
                                                thumbShape:
                                                    const RoundSliderThumbShape(
                                                  enabledThumbRadius: 5.5,
                                                ),
                                                overlayShape:
                                                    const RoundSliderOverlayShape(
                                                  overlayRadius: 11,
                                                ),
                                              ),
                                              child: Slider(
                                                value: wVal,
                                                min: 0.15,
                                                max: 0.90,
                                                divisions: 15,
                                                activeColor:
                                                    LuminaColors.accentCyan,
                                                onChanged: (v) => setState(
                                                  () => _settings =
                                                      _settings.copyWith(
                                                    faceFidelityW: v,
                                                  ),
                                                ),
                                                onChangeEnd: (_) => unawaited(
                                                  _refreshTuningPreview(true),
                                                ),
                                              ),
                                            ),
                                          ),
                                          Text(
                                            wVal.toStringAsFixed(2),
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: LuminaColors.accentCyan,
                                            ),
                                          ),
                                        ],
                                      ),
                                      Row(
                                        children: [
                                          UiTooltip(
                                            message: _tr(
                                              '把原图人像的高频胶片/皮肤微粒感回注到修复结果中，消除塑料蜡像感，让修复后的脸部与老照片背景质感浑然一体。',
                                              'Re-injects natural high-frequency film/skin micro-grain from the original face to prevent a smooth waxy look on grainy or vintage photos.',
                                            ),
                                            child: Text(
                                              _tr('肤质颗粒', 'Film grain'),
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: isDark
                                                    ? Colors.white60
                                                    : Colors.black54,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: SliderTheme(
                                              data: SliderTheme.of(context)
                                                  .copyWith(
                                                trackHeight: 2.5,
                                                thumbShape:
                                                    const RoundSliderThumbShape(
                                                  enabledThumbRadius: 5.5,
                                                ),
                                                overlayShape:
                                                    const RoundSliderOverlayShape(
                                                  overlayRadius: 11,
                                                ),
                                              ),
                                              child: Slider(
                                                value: _settings.faceGrainMatch
                                                    .clamp(0.0, 1.0),
                                                min: 0.0,
                                                max: 1.0,
                                                divisions: 20,
                                                activeColor:
                                                    LuminaColors.accentCyan,
                                                onChanged: (v) => setState(
                                                  () => _settings =
                                                      _settings.copyWith(
                                                    faceGrainMatch: v,
                                                  ),
                                                ),
                                                onChangeEnd: (_) => unawaited(
                                                  _refreshTuningPreview(true),
                                                ),
                                              ),
                                            ),
                                          ),
                                          Text(
                                            '$grainPct%',
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: LuminaColors.accentCyan,
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 4),
                                      Row(
                                        children: [
                                          Expanded(
                                            child: UiTooltip(
                                              message: _tr(
                                                '导出时对每张对齐人脸执行正反双镜像推理并融合平均，显著提升双眼瞳孔、鼻翼与牙齿对称稳定性（仅导出阶段生效）。',
                                                'Runs horizontal-flip 2x self-ensemble on each aligned face during export to stabilize eye, pupil, and teeth symmetry.',
                                              ),
                                              child: Text(
                                                _tr(
                                                  '五官对称增强 (Face TTA 2×)',
                                                  'Eye/mouth symmetry (Face TTA 2×)',
                                                ),
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color: isDark
                                                      ? Colors.white70
                                                      : Colors.black54,
                                                ),
                                              ),
                                            ),
                                          ),
                                          LuminaStudioSwitch(
                                            value: _settings.faceTtaEnabled,
                                            onChanged: (v) => setState(
                                              () => _settings =
                                                  _settings.copyWith(
                                                faceTtaEnabled: v,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ],
              const SizedBox(height: 8),
              Divider(
                height: 1,
                color: isDark
                    ? Colors.white.withValues(alpha: 0.07)
                    : Colors.black.withValues(alpha: 0.07),
              ),
              const SizedBox(height: 8),
              // Custom Output Directory Picker (restrained neutral chrome)
              Row(
                children: [
                  Icon(
                    Icons.folder_outlined,
                    size: 14,
                    color: isDark ? Colors.white54 : Colors.black54,
                  ),
                  const SizedBox(width: 7),
                  Text(
                    _tr('输出位置', 'Save to'),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: isDark ? Colors.white.withValues(alpha: 0.88) : Colors.black87,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Tooltip(
                      message: _settings.outputDir.isEmpty
                          ? _tr('默认保存在源文件所在目录', 'Save next to source by default')
                          : _settings.outputDir,
                      child: Text(
                        _settings.outputDir.isEmpty
                            ? _tr('与源文件同目录', 'Source folder')
                            : _settings.outputDir,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontSize: 11,
                          fontFamily: _settings.outputDir.isEmpty
                              ? null
                              : 'Consolas',
                          color: _settings.outputDir.isEmpty
                              ? (isDark ? Colors.white38 : Colors.black45)
                              : (isDark ? Colors.white70 : Colors.black87),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  InkWell(
                    onTap: _pickOutputDirectory,
                    borderRadius: BorderRadius.circular(6),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: isDark
                            ? LuminaColors.darkElevated
                            : LuminaColors.lightElevated,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: isDark
                              ? Colors.white.withValues(alpha: 0.10)
                              : Colors.black.withValues(alpha: 0.10),
                        ),
                      ),
                      child: Text(
                        _tr('更改', 'Change'),
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: isDark ? Colors.white70 : Colors.black87,
                        ),
                      ),
                    ),
                  ),
                  if (_settings.outputDir.isNotEmpty) ...[
                    const SizedBox(width: 4),
                    UiTooltip(
                      message: '恢复默认（与源文件同目录）',
                      child: InkWell(
                        onTap: () => _setOutputDirectory(''),
                        borderRadius: BorderRadius.circular(6),
                        child: Padding(
                          padding: const EdgeInsets.all(3),
                          child: Icon(
                            Icons.restart_alt_rounded,
                            size: 14,
                            color: isDark ? Colors.white54 : Colors.black54,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        StorageGaugeWidget(summary: storage),
        const SizedBox(height: 10),
        _batchAction(),
      ],
    );

    if (isScrollableInline) return controls;
    return SingleChildScrollView(child: controls);
  }

  void _handleReorder(int oldIndex, int newIndex) {
    setState(() {
      final item = _tasks.removeAt(oldIndex);
      _tasks.insert(newIndex.clamp(0, _tasks.length), item);
    });
  }
}

class _SmartRecommendationBanner extends StatelessWidget {
  const _SmartRecommendationBanner({
    required this.rec,
    required this.currentModelId,
    required this.onAdopt,
    required this.onDownloadIdeal,
    this.feedbackValue,
    this.onFeedback,
  });

  final SmartModelRecommendation rec;
  final String currentModelId;
  final VoidCallback onAdopt;
  final VoidCallback onDownloadIdeal;
  final bool? feedbackValue;
  final ValueChanged<bool>? onFeedback;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final alreadyApplied = currentModelId == rec.appliedUpscaleModelId;
    final confPct = (rec.sceneConfidence * 100).round();

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: LuminaColors.accentTeal.withValues(alpha: isDark ? 0.10 : 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: LuminaColors.accentTeal.withValues(alpha: 0.35),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.psychology_rounded,
                size: 14.5,
                color: LuminaColors.accentTeal,
              ),
              const SizedBox(width: 5),
              Expanded(
                child: UiText(
                  '智慧识别：${rec.sceneLabel}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: LuminaColors.accentTeal,
                  ),
                ),
              ),
              Container(
                margin: const EdgeInsets.only(right: 5),
                padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1.5),
                decoration: BoxDecoration(
                  color: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(
                  '$confPct%',
                  style: TextStyle(
                    fontSize: 9.5,
                    fontFamily: 'Consolas',
                    fontWeight: FontWeight.w700,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
                ),
              ),
              if (rec.rlApplied)
                Tooltip(
                  message: context.ui(
                    rec.rlNote.isNotEmpty ? rec.rlNote : '已按你的历史偏好强化调整模型',
                  ),
                  child: Container(
                    margin: const EdgeInsets.only(right: 5),
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: LuminaColors.accentViolet.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(99),
                      border: Border.all(
                        color: LuminaColors.accentViolet.withValues(alpha: 0.42),
                      ),
                    ),
                    child: Text(
                      context.hud('RL已学习', 'RL Learned'),
                      style: const TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w800,
                        color: LuminaColors.accentViolet,
                      ),
                    ),
                  ),
                ),
              if (rec.idealNeedsDownload)
                InkWell(
                  onTap: onDownloadIdeal,
                  borderRadius: BorderRadius.circular(99),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: LuminaColors.accentCyan.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(99),
                    ),
                    child: const UiText(
                      '拉取旗舰',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: LuminaColors.accentCyan,
                      ),
                    ),
                  ),
                )
              else if (!alreadyApplied)
                InkWell(
                  onTap: onAdopt,
                  borderRadius: BorderRadius.circular(99),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: LuminaColors.accentTeal.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(99),
                    ),
                    child: const UiText(
                      '一键采纳',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: LuminaColors.accentTeal,
                      ),
                    ),
                  ),
                )
              else
                const UiText(
                  '已自动匹配',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: LuminaColors.safeGreen,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${rec.scale.label}  ·  ${context.hud("AI 强度", "AI strength")} ${(rec.suggestedTuning.ai * 100).round()}%  ·  '
            '${context.hud("推荐纹理", "Suggested texture")} ${(rec.suggestedTuning.texture * 100).round()}%',
            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 3),
          UiText(
            rec.reason,
            style: TextStyle(
              fontSize: 10.5,
              height: 1.4,
              color: isDark ? Colors.white70 : Colors.black87,
            ),
          ),
          const SizedBox(height: 5),
          Row(
            children: [
              Expanded(
                child: UiText(
                  () {
                    final baseEngine = rec.idealNeedsDownload
                        ? '首选 ${rec.idealModelName.split(' (').first}（未下载）· 当前选用 ${rec.appliedModelName.split(' (').first}'
                        : '推荐引擎：${rec.appliedModelName.split(' (').first}';
                    final extras = <String>[
                      if (rec.recommendedInterpFactor != ScaleFactor.x1)
                        'RIFE ${rec.recommendedInterpFactor.label}',
                      if (rec.recommendedBlendModelId.isNotEmpty) '互补权重融合',
                      if (rec.recommendedTtaMode >= 2)
                        'TTA ${rec.recommendedTtaMode}×',
                    ];
                    return extras.isEmpty
                        ? baseEngine
                        : '$baseEngine + ${extras.join(' · ')}';
                  }(),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: isDark ? Colors.white60 : Colors.black54,
                  ),
                ),
              ),
              if (onFeedback != null && rec.sceneKey.isNotEmpty) ...[
                const SizedBox(width: 6),
                Tooltip(
                  message: context.hud('满意此推荐（强化学习）', 'Good match (reinforce)'),
                  child: InkWell(
                    onTap: feedbackValue == true ? null : () => onFeedback!(true),
                    borderRadius: BorderRadius.circular(6),
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: feedbackValue == true
                            ? LuminaColors.safeGreen.withValues(alpha: 0.20)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Icon(
                        feedbackValue == true
                            ? Icons.thumb_up_alt_rounded
                            : Icons.thumb_up_off_alt_rounded,
                        size: 13.5,
                        color: feedbackValue == true
                            ? LuminaColors.safeGreen
                            : (isDark ? Colors.white54 : Colors.black45),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                Tooltip(
                  message: context.hud('换一个推荐（降低权重）', 'Try another (penalize)'),
                  child: InkWell(
                    onTap: () => onFeedback!(false),
                    borderRadius: BorderRadius.circular(6),
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        Icons.thumb_down_off_alt_rounded,
                        size: 13.5,
                        color: isDark ? Colors.white54 : Colors.black45,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

/// Interactive user-choice card shown when stocking / high-frequency fabric moiré
/// risk is detected — never forces demoiré silently; lets the user choose directly.
class _MoireDetectedChoiceBanner extends StatelessWidget {
  const _MoireDetectedChoiceBanner({
    required this.rec,
    required this.onRemoveMost,
    required this.onMildChroma,
    required this.onDismiss,
  });

  final SmartModelRecommendation rec;
  final VoidCallback onRemoveMost;
  final VoidCallback onMildChroma;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: LuminaColors.warnAmber.withValues(alpha: isDark ? 0.12 : 0.10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: LuminaColors.warnAmber.withValues(alpha: 0.48),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.grid_off_rounded,
                size: 14.5,
                color: LuminaColors.warnAmber,
              ),
              const SizedBox(width: 5),
              Expanded(
                child: UiText(
                  '检测到丝袜 / 织物摩尔纹（${rec.moireConfidenceLabel}）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: LuminaColors.warnAmber,
                  ),
                ),
              ),
              InkWell(
                onTap: onDismiss,
                borderRadius: BorderRadius.circular(6),
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: Icon(
                    Icons.close_rounded,
                    size: 14,
                    color: isDark ? Colors.white54 : Colors.black54,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          UiText(
            rec.moireHint,
            style: TextStyle(
              fontSize: 10.5,
              height: 1.32,
              color: isDark ? Colors.white70 : Colors.black87,
            ),
          ),
          const SizedBox(height: 7),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              InkWell(
                onTap: onRemoveMost,
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4.5,
                  ),
                  decoration: BoxDecoration(
                    color: LuminaColors.accentViolet.withValues(alpha: 0.24),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: LuminaColors.accentViolet.withValues(alpha: 0.65),
                    ),
                  ),
                  child: UiText(
                    rec.learnedMoireStrength != null &&
                            rec.learnedMoireStrength! >= 0.52
                        ? '去除大部分摩尔纹 (推荐 · ${(rec.learnedMoireStrength! * 100).round()}%)'
                        : '去除大部分摩尔纹 (推荐)',
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      color: LuminaColors.accentViolet,
                    ),
                  ),
                ),
              ),
              InkWell(
                onTap: onMildChroma,
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4.5,
                  ),
                  decoration: BoxDecoration(
                    color: LuminaColors.accentCyan.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: LuminaColors.accentCyan.withValues(alpha: 0.45),
                    ),
                  ),
                  child: UiText(
                    rec.learnedMoireStrength != null &&
                            rec.learnedMoireStrength! < 0.52
                        ? '轻度去彩纹 (偏好 · ${(rec.learnedMoireStrength! * 100).round()}%)'
                        : '轻度去彩纹',
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: LuminaColors.accentCyan,
                    ),
                  ),
                ),
              ),
              InkWell(
                onTap: onDismiss,
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4.5,
                  ),
                  decoration: BoxDecoration(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.06)
                        : Colors.black.withValues(alpha: 0.05),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: UiText(
                    '暂不开启',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: isDark ? Colors.white60 : Colors.black54,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Opt-in prompt shown when Smart Engine detects a portrait or degraded/old photo.
/// Never auto-enables face or old-photo restoration; lets the user explicitly pick
/// a preset or skip for the current media item.
class _PortraitOldPhotoChoiceBanner extends StatelessWidget {
  const _PortraitOldPhotoChoiceBanner({
    required this.rec,
    required this.faceModelReady,
    this.faceAlreadyEnabled = false,
    required this.onEnableCombined,
    required this.onEnableSecondary,
    required this.onOpenModelHub,
    required this.onDismiss,
  });

  final SmartModelRecommendation rec;
  final bool faceModelReady;
  final bool faceAlreadyEnabled;
  final VoidCallback onEnableCombined;
  final VoidCallback onEnableSecondary;
  final VoidCallback onOpenModelHub;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isOld = rec.suggestOldPhotoRestore;
    final title = isOld
        ? context.hud(
            '检测到老照片特征，是否开启去划痕 / 褪色还原？',
            'Vintage / old photo detected — enable restoration?',
          )
        : context.hud(
            '检测到人像主体，是否开启 CodeFormer 五官精修？',
            'Portrait detected — enable CodeFormer face restoration?',
          );
    final subtitle = isOld
        ? (rec.oldPhotoHint.isNotEmpty
            ? context.hud(
                rec.oldPhotoHint,
                'Detected aged sepia/B&W tone, grain, or scratches. Off by default; enable scratch/tone revival and optional face restore.',
              )
            : context.hud(
                '默认不自动开启，避免误改原图；可按需选择去划痕/泛黄还原或联动五官精修。',
                'Off by default so originals stay untouched. Choose scratch/tone revival or combined face restore.',
              ))
        : context.hud(
            '默认不自动开启，防止过度修饰；开启后自动 5 点定位精修五官并保留自然肤质颗粒。',
            'Off by default to avoid unwanted edits. Opt in for 5-point aligned face restoration with natural skin grain.',
          );

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            LuminaColors.accentCyan.withValues(alpha: isDark ? 0.14 : 0.10),
            LuminaColors.accentViolet.withValues(alpha: isDark ? 0.11 : 0.07),
          ],
        ),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: LuminaColors.accentCyan.withValues(alpha: 0.42),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isOld ? Icons.auto_fix_high_rounded : Icons.face_retouching_natural_rounded,
                size: 14,
                color: LuminaColors.accentCyan,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: isDark ? Colors.white : Colors.black87,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            subtitle,
            style: TextStyle(
              fontSize: 10.5,
              height: 1.35,
              color: isDark ? Colors.white60 : Colors.black54,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (!isOld && !faceModelReady)
                InkWell(
                  onTap: onOpenModelHub,
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4.5,
                    ),
                    decoration: BoxDecoration(
                      color: LuminaColors.accentCyan.withValues(alpha: 0.20),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: LuminaColors.accentCyan.withValues(alpha: 0.55),
                      ),
                    ),
                    child: Text(
                      context.hud('前往下载人像模型', 'Download Face Model'),
                      style: const TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        color: LuminaColors.accentCyan,
                      ),
                    ),
                  ),
                )
              else ...[
                InkWell(
                  onTap: onEnableCombined,
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4.5,
                    ),
                    decoration: BoxDecoration(
                      color: LuminaColors.accentCyan.withValues(alpha: 0.20),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: LuminaColors.accentCyan.withValues(alpha: 0.55),
                      ),
                    ),
                    child: Text(
                      isOld
                          ? (faceModelReady && !faceAlreadyEnabled
                              ? context.hud('去划痕 + 人像精修 (推荐)', 'Scratch + Face Restore')
                              : context.hud('开启老照片修复 (推荐)', 'Enable Old-Photo Restore'))
                          : context.hud('开启五官精修 (自然保真)', 'Face Restore (Natural)'),
                      style: const TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        color: LuminaColors.accentCyan,
                      ),
                    ),
                  ),
                ),
                if (isOld ? (faceModelReady && !faceAlreadyEnabled) : true)
                  InkWell(
                    onTap: onEnableSecondary,
                    borderRadius: BorderRadius.circular(8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4.5,
                      ),
                      decoration: BoxDecoration(
                        color: LuminaColors.accentViolet.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: LuminaColors.accentViolet.withValues(alpha: 0.45),
                        ),
                      ),
                      child: Text(
                        isOld
                            ? context.hud('仅去划痕/去黄', 'Scratch & Tone Only')
                            : context.hud('强力模糊重建 (w=0.40)', 'Strong Deblur (w=0.40)'),
                        style: const TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: LuminaColors.accentViolet,
                        ),
                      ),
                    ),
                  ),
              ],
              InkWell(
                onTap: onDismiss,
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4.5,
                  ),
                  decoration: BoxDecoration(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.06)
                        : Colors.black.withValues(alpha: 0.05),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: UiText(
                    '暂不开启',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: isDark ? Colors.white60 : Colors.black54,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _BlendOptionTile extends StatefulWidget {
  const _BlendOptionTile({
    required this.title,
    required this.subtitle,
    this.badge,
    required this.selected,
    required this.isDark,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final String? badge;
  final bool selected;
  final bool isDark;
  final VoidCallback onTap;

  @override
  State<_BlendOptionTile> createState() => _BlendOptionTileState();
}

class _BlendOptionTileState extends State<_BlendOptionTile> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final bg = widget.selected
        ? LuminaColors.accentCyan.withValues(alpha: widget.isDark ? 0.16 : 0.12)
        : (_hovering
              ? (widget.isDark
                    ? Colors.white.withValues(alpha: 0.06)
                    : Colors.black.withValues(alpha: 0.045))
              : Colors.transparent);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: InkWell(
        onTap: widget.onTap,
        borderRadius: BorderRadius.circular(8),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          margin: const EdgeInsets.symmetric(vertical: 1.5),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: widget.selected
                  ? LuminaColors.accentCyan.withValues(alpha: 0.50)
                  : Colors.transparent,
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            widget.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: widget.selected
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: widget.selected
                                  ? LuminaColors.accentCyan
                                  : (widget.isDark
                                        ? Colors.white.withValues(alpha: 0.90)
                                        : Colors.black87),
                            ),
                          ),
                        ),
                        if (widget.badge != null) ...[
                          const SizedBox(width: 5),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4.5,
                              vertical: 0.5,
                            ),
                            decoration: BoxDecoration(
                              color: LuminaColors.safeGreen.withValues(
                                alpha: 0.16,
                              ),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              widget.badge!,
                              style: const TextStyle(
                                fontSize: 9,
                                fontWeight: FontWeight.w700,
                                color: LuminaColors.safeGreen,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 1.5),
                    Text(
                      widget.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10,
                        color: widget.isDark ? Colors.white54 : Colors.black45,
                      ),
                    ),
                  ],
                ),
              ),
              if (widget.selected) ...[
                const SizedBox(width: 6),
                const Icon(
                  Icons.check_rounded,
                  size: 15,
                  color: LuminaColors.accentCyan,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
