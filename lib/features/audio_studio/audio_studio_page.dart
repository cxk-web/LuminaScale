import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import '../../core/models/media_models.dart';
import '../../core/services/app_preferences_service.dart';
import '../../core/services/audio_studio_service.dart';
import '../../core/services/history_service.dart';
import '../../core/services/lumina_service.dart';
import '../../core/services/window_bridge.dart';
import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/hud_language.dart';
import '../../core/widgets/lumina_feedback.dart';
import '../file_browser/lumina_file_browser_dialog.dart';

/// Dedicated Audio Studio page inspired by ALH-Pro's offline audio workshop:
/// - Direct video & audio import (drag-and-drop or file picker)
/// - Lossless audio stripping from videos (`-vn -c:a copy`) or format transcoding
/// - Real AI GPU neural vocal separation (UVR `Kim_Vocal_2.onnx` on ONNX DirectML/CUDA),
///   dual-track stem split, and true independent vocal/accompaniment Re-Mix
/// - 3-tier RNNoise neural denoise, 2nd-order low-cut, declick+declip, targeted de-esser,
///   gain-compensated clarity EQ+compressor, EBU R128 loudness norm, 48kHz SoXR upsampling,
///   12s live effect audition preview, waveform visualization & start/end trimming.
class AudioStudioPage extends StatefulWidget {
  const AudioStudioPage({
    super.key,
    this.defaultOutputDir = '',
    this.initialBrowserDir = '',
    this.initialSettings,
    this.customPresets = const <SavedStudioPreset>[],
    this.onSaveCustomPreset,
    this.onDeleteCustomPreset,
    this.onSettingsChanged,
    this.onToolbarStateChanged,
    this.onBrowserDirChanged,
    this.engineService,
    this.onHistoryUpdated,
    this.onActiveChanged,
  });

  final String defaultOutputDir;
  final String initialBrowserDir;
  final AudioStudioSettings? initialSettings;
  final List<SavedStudioPreset> customPresets;
  final void Function(String name, AudioStudioSettings settings)?
      onSaveCustomPreset;
  final ValueChanged<String>? onDeleteCustomPreset;
  final ValueChanged<AudioStudioSettings>? onSettingsChanged;
  final VoidCallback? onToolbarStateChanged;
  final ValueChanged<String>? onBrowserDirChanged;
  final LuminaEngineService? engineService;
  final ValueChanged<int>? onHistoryUpdated;
  final ValueChanged<bool>? onActiveChanged;

  @override
  State<AudioStudioPage> createState() => AudioStudioPageState();
}

enum _AuditionSource { original, preview, output0, output1 }

class AudioStudioPageState extends State<AudioStudioPage> {
  final AudioStudioService _service = AudioStudioService();
  final List<AudioTaskItem> _tasks = [];
  String? _selectedId;
  late AudioStudioSettings _settings = (widget.initialSettings ??
          const AudioStudioSettings())
      .copyWith(outputDir: widget.defaultOutputDir);
  AudioEngineCapabilities? _caps;
  int _idSeq = 1;
  bool _isRunning = false;
  int _runToken = 0;

  // On-demand 15s live effect audition preview state
  bool _isRenderingPreview = false;
  int _previewToken = 0;
  String? _previewFilePath;
  String? _previewTaskId;
  String _previewStage = '';
  double _previewStartSec = 0.0;
  double _previewEndSec = 0.0;

  // Lazy A/B/C audio audition player (initialized only on first Play click -> 0ms tab open!)
  Player? _player;
  final List<StreamSubscription<dynamic>> _playerSubs = [];
  bool _playing = false;
  bool _isScrubbing = false;
  double _scrubFrac = 0.0;
  int _lastScrubSeekMs = 0;
  _AuditionSource _auditionSource = _AuditionSource.original;
  String? _loadedAudioPath;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _volume = 85.0;
  bool _muted = false;
  final Map<String, List<double>> _outputWaveforms = {};
  late String _browserDir = widget.initialBrowserDir;

  AudioTaskItem? get _selectedTask {
    if (_selectedId == null) return _tasks.firstOrNull;
    for (final t in _tasks) {
      if (t.id == _selectedId) return t;
    }
    return _tasks.firstOrNull;
  }

  bool get isProcessing => _isRunning || _isRenderingPreview;
  int get taskCount => _tasks.length;
  bool get isPlaying => _playing;
  bool get isRenderingPreview => _isRenderingPreview;
  bool get hasActivePreview =>
      _previewFilePath != null && _previewTaskId == _selectedTask?.id;
  bool get canAudition =>
      _selectedTask != null && _settings.mode != AudioProcessingMode.extractOnly;

  String activeWorkSummary({required bool english}) {
    if (_isRenderingPreview) {
      return english
          ? 'Audio Studio: rendering 15s live audition preview'
          : '音频工坊：正在生成 15 秒实时效果试听';
    }
    final running = _tasks
        .where((t) => t.status == JobStatus.running)
        .firstOrNull;
    if (running != null) {
      final pct = (running.progress * 100).toStringAsFixed(0);
      return english
          ? 'Audio Studio: ${running.media.fileName} ($pct%)'
          : '音频工坊：正在处理 ${running.media.fileName}（$pct%）';
    }
    return english
        ? 'Audio Studio: processing audio queue'
        : '音频工坊：正在执行音频批量处理';
  }

  void _notifyParentState() {
    widget.onActiveChanged?.call(isProcessing);
    widget.onToolbarStateChanged?.call();
  }

  /// Cancels any active audio batch/preview job and stops playback cleanly.
  Future<void> cancelActiveWork() async {
    if (_isRunning) _runToken++;
    if (_isRenderingPreview) _previewToken++;
    await _stopPlayback();
    if (!mounted) return;
    setState(() {
      _isRunning = false;
      _isRenderingPreview = false;
      _previewStage = '';
      for (int i = 0; i < _tasks.length; i++) {
        if (_tasks[i].status == JobStatus.running) {
          _tasks[i] = _tasks[i].copyWith(
            status: JobStatus.cancelled,
            stage: _tr('已取消', 'Cancelled'),
          );
        }
      }
    });
    _notifyParentState();
  }

  /// Pauses playback cleanly without resetting playhead (e.g. on tab switch).
  Future<void> pausePlayback() async {
    final p = _player;
    if (p != null && _playing) {
      await p.pause();
    }
  }

  Future<void> togglePlayPause() => _togglePlayPause();

  /// Fine-scrubs playhead by [deltaSec] (e.g. ±1.0s via ArrowLeft/Right or ±0.1s with Shift).
  Future<void> nudgePosition(double deltaSec) async {
    final task = _selectedTask;
    if (task == null) return;
    final dur = _duration.inMilliseconds > 0
        ? _duration.inMilliseconds / 1000.0
        : task.media.durationSecs;
    if (dur <= 0.1) return;
    final curSec = _position.inMilliseconds / 1000.0;
    final targetSec = (curSec + deltaSec).clamp(0.0, dur);
    final targetDur = Duration(milliseconds: (targetSec * 1000).round());
    setState(() => _position = targetDur);
    final p = _player;
    if (p != null) {
      await p.seek(targetDur);
    }
  }

  void _setVolume(double nextVol) {
    final v = nextVol.clamp(0.0, 100.0);
    setState(() {
      _volume = v;
      if (v > 0.5 && _muted) _muted = false;
    });
    unawaited(_player?.setVolume(_muted ? 0.0 : _volume));
  }

  void _toggleMute() {
    setState(() => _muted = !_muted);
    unawaited(_player?.setVolume(_muted ? 0.0 : _volume));
  }

  void _resetAudioParameters() {
    _updateSettings(
      AudioStudioSettings(
        mode: _settings.mode,
        outputFormat: _settings.mode == AudioProcessingMode.extractOnly
            ? AudioOutputFormat.copy
            : AudioOutputFormat.flac,
        outputDir: _settings.outputDir,
      ),
    );
    LuminaToast.show(
      context,
      _tr('已重置当前音频精修参数', 'Audio refinement parameters reset'),
      tone: LuminaToastTone.info,
      duration: const Duration(seconds: 2),
      icon: Icons.restart_alt_rounded,
    );
  }

  Future<void> _promptSaveAudioPreset() async {
    if (widget.onSaveCustomPreset == null) return;
    final ctrl = TextEditingController();
    final name = await showLuminaDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_tr('保存音频工坊预设', 'Save Audio Studio Preset')),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(
            hintText: _tr('例如：播客干声 -14 LUFS', 'e.g. Podcast Clean -14 LUFS'),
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
    widget.onSaveCustomPreset!(name, _settings);
  }

  Future<void> triggerOrCancelAudition() => _renderAndPlayPreview();

  Future<void> triggerStartOrStopBatch() => _startOrStopBatch();

  void selectRelativeTask(int delta) {
    if (_tasks.isEmpty) return;
    final curIdx = _tasks.indexWhere((t) => t.id == _selectedId);
    final base = curIdx < 0 ? 0 : curIdx;
    final nextIdx = (base + delta).clamp(0, _tasks.length - 1);
    if (nextIdx == curIdx) return;
    unawaited(_stopPlayback());
    setState(() {
      _selectedId = _tasks[nextIdx].id;
      _auditionSource = _AuditionSource.original;
      _loadedAudioPath = null;
    });
    _notifyParentState();
  }

  void removeSelectedTask() {
    final sel = _selectedTask;
    if (sel == null || sel.status == JobStatus.running) return;
    final idx = _tasks.indexWhere((t) => t.id == sel.id);
    if (idx < 0) return;
    unawaited(_stopPlayback());
    if (_previewTaskId == sel.id) _cleanupPreviewFile();
    setState(() {
      _tasks.removeAt(idx);
      _selectedId = _tasks.isEmpty
          ? null
          : _tasks[math.min(idx, _tasks.length - 1)].id;
      _auditionSource = _AuditionSource.original;
    });
    _notifyParentState();
  }

  /// Applies saved/loaded settings externally (e.g. after preferences finish loading or preset apply).
  void applySettings(AudioStudioSettings next) {
    _updateSettings(next, notifyPersist: false);
  }

  @override
  void initState() {
    super.initState();
    unawaited(_probeEngineCaps());
  }

  Future<void> _probeEngineCaps() async {
    try {
      final caps = await _service.probeCapabilities();
      if (mounted) setState(() => _caps = caps);
    } catch (_) {}
  }

  @override
  void didUpdateWidget(covariant AudioStudioPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.defaultOutputDir != widget.defaultOutputDir &&
        _settings.outputDir == oldWidget.defaultOutputDir) {
      _settings = _settings.copyWith(outputDir: widget.defaultOutputDir);
    }
    if (oldWidget.initialBrowserDir != widget.initialBrowserDir &&
        _browserDir.isEmpty) {
      _browserDir = widget.initialBrowserDir;
    }
  }

  @override
  void dispose() {
    _runToken++;
    _previewToken++;
    for (final sub in _playerSubs) {
      unawaited(sub.cancel());
    }
    _playerSubs.clear();
    unawaited(_player?.dispose());
    _cleanupPreviewFile();
    super.dispose();
  }

  void _cleanupPreviewFile() {
    final p = _previewFilePath;
    _previewFilePath = null;
    _previewTaskId = null;
    if (p != null) {
      try {
        final f = File(p);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }

  String _tr(String zh, String en) => context.hud(zh, en);

  void _updateSettings(
    AudioStudioSettings next, {
    bool notifyPersist = true,
  }) {
    final hadPreview = _auditionSource == _AuditionSource.preview;
    if (hadPreview) {
      unawaited(_stopPlayback());
    }
    _cleanupPreviewFile();
    setState(() {
      _settings = next;
      if (hadPreview) _auditionSource = _AuditionSource.original;
    });
    if (notifyPersist) {
      widget.onSettingsChanged?.call(next);
    }
    _notifyParentState();
  }

  /// Entry point for window-level drag-and-drop while Audio Studio tab is active.
  Future<void> importDroppedPaths(List<String> rawPaths) async {
    final collected = await Isolate.run(() {
      final out = <String>[];
      for (final raw in rawPaths) {
        final type = FileSystemEntity.typeSync(raw);
        if (type == FileSystemEntityType.directory) {
          try {
            for (final entity in Directory(raw).listSync(recursive: true)) {
              if (entity is File && isSupportedAudioStudioFile(entity.path)) {
                out.add(entity.path);
              }
            }
          } catch (_) {}
        } else if (type == FileSystemEntityType.file &&
            isSupportedAudioStudioFile(raw)) {
          out.add(raw);
        }
      }
      return out;
    });
    if (collected.isEmpty) {
      if (mounted) {
        LuminaToast.show(
          context,
          _tr(
            '未发现受支持的视频或音频文件（支持 MP4/MKV/MOV/MP3/WAV/FLAC/M4A 等）',
            'No supported audio or video files found (MP4/MKV/MOV/MP3/WAV/FLAC/M4A).',
          ),
          tone: LuminaToastTone.warning,
        );
      }
      return;
    }
    await _importPaths(collected);
  }

  /// Public entry point for top-bar Import button while Audio Studio is active.
  Future<void> pickFiles() => _pickFiles();

  Future<void> _pickFiles() async {
    try {
      final paths =
          Platform.isWindows || Platform.isMacOS || Platform.isLinux
              ? await showGeneralDialog<List<String>>(
                  context: context,
                  barrierDismissible: true,
                  barrierLabel: MaterialLocalizations.of(
                    context,
                  ).modalBarrierDismissLabel,
                  barrierColor: Colors.black54,
                  transitionDuration: const Duration(milliseconds: 75),
                  pageBuilder: (_, _, _) => LuminaFileBrowserDialog(
                    initialDirectory: _browserDir,
                    service: widget.engineService,
                    audioStudioMode: true,
                    onDirectoryChanged: (path) {
                      if (_browserDir == path) return;
                      _browserDir = path;
                      widget.onBrowserDirChanged?.call(path);
                    },
                  ),
                  transitionBuilder: (_, anim, _, child) => FadeTransition(
                    opacity: CurvedAnimation(
                      parent: anim,
                      curve: Curves.easeOut,
                    ),
                    child: child,
                  ),
                )
              : await pickSystemMedia(context, audioStudioMode: true);
      if (mounted && paths != null && paths.isNotEmpty) {
        await _importPaths(paths);
      }
    } catch (e) {
      if (mounted) {
        LuminaToast.show(
          context,
          _tr('选择音视频文件失败：$e', 'Failed to pick audio/video files: $e'),
          tone: LuminaToastTone.error,
        );
      }
    }
  }

  Future<void> _importPaths(List<String> paths) async {
    int skipped = 0;
    final added = <AudioTaskItem>[];

    const maxWorkers = 4;
    final workerCount = math.min(maxWorkers, paths.length);
    final probed = List<AudioMediaSpec?>.filled(paths.length, null);
    int cursor = 0;

    Future<void> worker() async {
      while (true) {
        final i = cursor++;
        if (i >= paths.length) return;
        try {
          probed[i] = await _service.probeAudioSource(paths[i]);
        } catch (_) {
          probed[i] = null;
        }
      }
    }

    await Future.wait(List.generate(workerCount, (_) => worker()));

    for (final spec in probed) {
      if (spec == null) {
        skipped++;
        continue;
      }
      added.add(
        AudioTaskItem(
          id: 'aud_${DateTime.now().millisecondsSinceEpoch}_${_idSeq++}',
          media: spec,
          status: JobStatus.pending,
        ),
      );
    }

    if (!mounted) return;
    if (skipped > 0) {
      LuminaToast.show(
        context,
        _tr(
          '已跳过 $skipped 个不含音轨或无法解码的文件',
          'Skipped $skipped files without a readable audio track.',
        ),
        tone: LuminaToastTone.warning,
      );
    }
    if (added.isNotEmpty) {
      unawaited(_stopPlayback());
      _cleanupPreviewFile();
      setState(() {
        _tasks.addAll(added);
        _selectedId = added.last.id;
        _auditionSource = _AuditionSource.original;
        _settings = _settings.copyWith(trimStartFrac: 0.0, trimEndFrac: 1.0);
      });
      _notifyParentState();
      for (final item in added) {
        unawaited(_loadWaveformFor(item.id, item.media.path));
      }
    }
  }

  Future<void> _loadWaveformFor(String taskId, String path) async {
    final peaks = await _service.extractWaveformPeaks(path, barCount: 140);
    if (!mounted) return;
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return;
    setState(() {
      _tasks[idx] = _tasks[idx].copyWith(
        media: _tasks[idx].media.copyWith(waveformPeaks: peaks),
      );
    });
  }

  Future<void> _loadOutputWaveform(String path) async {
    final peaks = await _service.extractWaveformPeaks(path, barCount: 140);
    if (!mounted) return;
    setState(() => _outputWaveforms[path] = peaks);
  }

  void _ensurePlayer() {
    if (_player != null) return;
    MediaKit.ensureInitialized();
    final p = Player();
    _player = p;
    unawaited(p.setVolume(_muted ? 0.0 : _volume));
    _playerSubs.add(
      p.stream.playing.listen((v) {
        if (mounted) {
          setState(() => _playing = v);
          widget.onToolbarStateChanged?.call();
        }
      }),
    );
    _playerSubs.add(
      p.stream.position.listen((d) {
        if (mounted && !_isScrubbing) setState(() => _position = d);
      }),
    );
    _playerSubs.add(
      p.stream.duration.listen((d) {
        if (mounted) setState(() => _duration = d);
      }),
    );
  }

  String? _resolveAuditionPath(AudioTaskItem task, _AuditionSource src) {
    switch (src) {
      case _AuditionSource.original:
        return task.media.path;
      case _AuditionSource.preview:
        if (_previewTaskId == task.id &&
            _previewFilePath != null &&
            File(_previewFilePath!).existsSync()) {
          return _previewFilePath!;
        }
        return task.media.path;
      case _AuditionSource.output0:
        if (task.outputPaths.isNotEmpty &&
            File(task.outputPaths[0]).existsSync()) {
          return task.outputPaths[0];
        }
        return task.media.path;
      case _AuditionSource.output1:
        if (task.outputPaths.length > 1 &&
            File(task.outputPaths[1]).existsSync()) {
          return task.outputPaths[1];
        }
        return task.media.path;
    }
  }

  Future<void> _switchAuditionSource(
    _AuditionSource next, {
    bool autoPlay = false,
  }) async {
    final wasPlaying = _playing;
    setState(() => _auditionSource = next);
    _loadedAudioPath = null;
    if (autoPlay || wasPlaying) {
      await _playCurrentSource();
    } else {
      await _stopPlayback();
    }
  }

  Future<void> _playCurrentSource() async {
    final task = _selectedTask;
    if (task == null) return;
    final targetPath = _resolveAuditionPath(task, _auditionSource);
    if (targetPath == null) return;
    _ensurePlayer();
    final p = _player!;
    _loadedAudioPath = targetPath;
    await p.open(Media(Uri.file(targetPath).toString()), play: true);
  }

  Future<void> _togglePlayPause() async {
    final task = _selectedTask;
    if (task == null) return;
    final targetPath = _resolveAuditionPath(task, _auditionSource);
    if (targetPath == null) return;
    _ensurePlayer();
    final p = _player!;
    if (_loadedAudioPath != targetPath) {
      _loadedAudioPath = targetPath;
      await p.open(Media(Uri.file(targetPath).toString()), play: true);
    } else if (_playing) {
      await p.pause();
    } else {
      await p.play();
    }
  }

  Future<void> _stopPlayback() async {
    final p = _player;
    if (p != null) {
      await p.pause();
      await p.seek(Duration.zero);
    }
    _loadedAudioPath = null;
    if (mounted) {
      setState(() {
        _playing = false;
        _position = Duration.zero;
      });
    }
  }

  Future<void> _seekToFraction(double frac, {bool throttle = false}) async {
    final task = _selectedTask;
    if (task == null) return;
    final durSecs =
        _duration.inMilliseconds > 200 &&
            _auditionSource != _AuditionSource.original
        ? _duration.inMilliseconds / 1000.0
        : task.media.durationSecs;
    if (durSecs <= 0.1) return;
    final clamped = frac.clamp(0.0, 1.0);
    final target = Duration(milliseconds: (clamped * durSecs * 1000).round());
    if (mounted) {
      setState(() {
        _scrubFrac = clamped;
        _position = target;
      });
    }
    if (_player != null && _loadedAudioPath != null) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (!throttle || nowMs - _lastScrubSeekMs >= 55) {
        _lastScrubSeekMs = nowMs;
        await _player!.seek(target);
      }
    }
  }

  /// Generates a fast <=15s processed audition clip starting from the user's current
  /// playhead (or trim start) using the exact active processing chain.
  Future<void> _renderAndPlayPreview() async {
    final task = _selectedTask;
    if (task == null) return;
    if (_isRenderingPreview) {
      _previewToken++;
      setState(() {
        _isRenderingPreview = false;
        _previewStage = '';
      });
      _notifyParentState();
      return;
    }

    // Capture playhead position BEFORE _stopPlayback() resets _position to zero!
    final totalDur = task.media.durationSecs > 0.2 ? task.media.durationSecs : 15.0;
    final capturedPosSec = _auditionSource == _AuditionSource.preview
        ? _previewStartSec
        : (_position.inMilliseconds / 1000.0);
    final trimStart = _settings.hasTrim ? _settings.trimStartFrac * totalDur : 0.0;
    final trimEnd = _settings.hasTrim ? _settings.trimEndFrac * totalDur : totalDur;
    final double startSec = (_settings.hasTrim
            ? capturedPosSec.clamp(
                trimStart,
                math.max(trimStart, trimEnd - 1.0),
              )
            : (capturedPosSec >= totalDur - 1.0
                ? 0.0
                : capturedPosSec.clamp(0.0, totalDur)))
        .toDouble();
    const maxPreviewSecs = 15.0;
    final endSec = math.min(trimEnd, startSec + maxPreviewSecs);

    final myToken = ++_previewToken;
    await _stopPlayback();
    _cleanupPreviewFile();

    final sep = Platform.pathSeparator;
    final previewPath =
        '${Directory.systemTemp.path}${sep}lumina_aud_preview_${DateTime.now().millisecondsSinceEpoch}.wav';

    setState(() {
      _isRenderingPreview = true;
      _previewStage = _tr('正在生成 15s 效果试听…', 'Rendering 15s preview...');
    });
    _notifyParentState();

    try {
      await _service.renderAuditionPreview(
        media: task.media,
        settings: _settings,
        previewOutputPath: previewPath,
        startSecs: startSec,
        maxPreviewSecs: maxPreviewSecs,
        onProgress: (p, stage) {
          if (!mounted || myToken != _previewToken) return;
          setState(() => _previewStage = stage);
        },
        isCancelled: () => !mounted || myToken != _previewToken,
      );
      if (!mounted || myToken != _previewToken) return;
      _previewFilePath = previewPath;
      _previewTaskId = task.id;
      _previewStartSec = startSec;
      _previewEndSec = endSec;
      unawaited(_loadOutputWaveform(previewPath));
      setState(() {
        _isRenderingPreview = false;
        _previewStage = '';
        _auditionSource = _AuditionSource.preview;
      });
      _notifyParentState();
      await _playCurrentSource();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isRenderingPreview = false;
        _previewStage = '';
      });
      _notifyParentState();
      if (myToken == _previewToken && !e.toString().contains('已取消')) {
        LuminaToast.show(
          context,
          _tr('生成效果试听失败：$e', 'Preview failed: $e'),
          tone: LuminaToastTone.error,
        );
      }
    }
  }

  Future<void> _pickOutputDirectory() async {
    final uri = await FilePicker.pickDirectory(
      dialogTitle: _tr('选择音频输出目录', 'Select Audio Output Directory'),
    );
    if (uri == null || !mounted) return;
    final picked = uri.scheme == 'file'
        ? uri.toFilePath(windows: Platform.isWindows)
        : uri.toString();
    if (picked.isNotEmpty) {
      _updateSettings(_settings.copyWith(outputDir: picked));
    }
  }

  Future<void> _startOrStopBatch({bool forceRerunAll = false}) async {
    if (_isRunning) {
      _runToken++;
      setState(() => _isRunning = false);
      _notifyParentState();
      return;
    }
    if (_tasks.isEmpty) {
      await _pickFiles();
      return;
    }

    var targetIds = forceRerunAll
        ? _tasks.map((t) => t.id).toList()
        : _tasks
              .where((t) => t.status != JobStatus.completed)
              .map((t) => t.id)
              .toList();

    if (targetIds.isEmpty) {
      // All tasks already ran once: re-run the selected task with current settings
      final sel = _selectedTask;
      if (sel != null) {
        targetIds = [sel.id];
      }
    }
    if (targetIds.isEmpty) return;

    await _stopPlayback();
    final myToken = ++_runToken;
    final frozen = _settings;
    setState(() => _isRunning = true);
    _notifyParentState();

    int okCount = 0;
    String? lastOutputPath;
    unawaited(
      WindowsWindowBridge.setTaskbarProgress(
        TaskbarProgressState.normal,
        progress: 0.02,
      ),
    );
    try {
      for (int stepIdx = 0; stepIdx < targetIds.length; stepIdx++) {
        final id = targetIds[stepIdx];
        if (!mounted || myToken != _runToken) break;
        final idx = _tasks.indexWhere((t) => t.id == id);
        if (idx < 0) continue;
        final task = _tasks[idx];
        setState(() {
          _selectedId = id;
          _tasks[idx] = task.copyWith(
            status: JobStatus.running,
            progress: 0.05,
            stage: _tr('准备音频引擎…', 'Preparing audio pipeline...'),
            clearError: true,
          );
        });

        try {
          final outcome = await _service.processAudioTask(
            media: task.media,
            settings: frozen,
            onProgress: (p, stage) {
              if (!mounted || myToken != _runToken) return;
              final cur = _tasks.indexWhere((t) => t.id == id);
              if (cur < 0) return;
              final overall = (stepIdx + p.clamp(0.0, 1.0)) /
                  math.max(1, targetIds.length);
              unawaited(
                WindowsWindowBridge.setTaskbarProgress(
                  TaskbarProgressState.normal,
                  progress: overall,
                ),
              );
              setState(() {
                _tasks[cur] = _tasks[cur].copyWith(progress: p, stage: stage);
              });
            },
            isCancelled: () => !mounted || myToken != _runToken,
          );
          if (!mounted || myToken != _runToken) break;
          final cur = _tasks.indexWhere((t) => t.id == id);
          if (cur >= 0) {
            final engineNote = outcome.usedAiSeparator
                ? _tr('AI GPU 分离完成', 'AI GPU separated')
                : (outcome.usedStreamCopy
                      ? _tr('无损原轨剥离完成', 'Lossless strip done')
                      : (outcome.usedRnnoise
                            ? _tr('RNNoise 神经降噪完成', 'RNNoise enhanced')
                            : _tr('处理完成', 'Done')));
            setState(() {
              _tasks[cur] = _tasks[cur].copyWith(
                status: JobStatus.completed,
                progress: 1.0,
                usedAiSeparator: outcome.usedAiSeparator,
                stage:
                    '$engineNote (${(outcome.elapsedMs / 1000).toStringAsFixed(1)}s)',
                outputPaths: outcome.outputPaths,
              );
              // Automatically point audition to the newly produced output!
              if (_selectedId == id && outcome.outputPaths.isNotEmpty) {
                _auditionSource = _AuditionSource.output0;
                _loadedAudioPath = null;
              }
            });
            for (final outP in outcome.outputPaths) {
              lastOutputPath = outP;
              unawaited(_loadOutputWaveform(outP));
            }
          }
          // Persist completed audio job(s) into shared Processing History
          try {
            final modeLabel = switch (frozen.mode) {
              AudioProcessingMode.extractOnly => '无损剥离',
              AudioProcessingMode.enhance => '人声精修',
              AudioProcessingMode.extractVocals => '提取人声',
              AudioProcessingMode.removeVocals => '消除人声(伴奏)',
              AudioProcessingMode.splitDualTrack => '分离双轨',
              AudioProcessingMode.remixTracks => '人声/伴奏重混',
            };
            final engineLabel = outcome.usedAiSeparator
                ? 'UVR Kim_Vocal_2 (GPU)'
                : (outcome.usedStreamCopy
                      ? '原轨无损直剥'
                      : (outcome.usedRnnoise ? 'RNNoise 神经降噪' : 'FFmpeg 音频引擎'));
            final outSr = frozen.upsample48k ||
                    frozen.outputFormat == AudioOutputFormat.opus
                ? 48000
                : task.media.sampleRate;
            List<HistoryRecord>? latestHistory;
            for (int oi = 0; oi < outcome.outputPaths.length; oi++) {
              final outP = outcome.outputPaths[oi];
              final outBytes = File(outP).existsSync()
                  ? File(outP).lengthSync()
                  : null;
              final stemTag = outcome.outputPaths.length > 1
                  ? (oi == 0 ? ' [人声轨]' : ' [伴奏轨]')
                  : '';
              latestHistory = await HistoryService.addRecord(
                HistoryRecord(
                  id: 'aud_hist_${DateTime.now().microsecondsSinceEpoch}_${_idSeq++}',
                  completedAt: DateTime.now(),
                  fileName: '${task.media.fileName}$stemTag',
                  sourcePath: task.media.path,
                  outputPath: outP,
                  mediaKind: 'audio',
                  status: 'completed',
                  srcWidth: task.media.sampleRate,
                  srcHeight: task.media.channels,
                  dstWidth: outSr,
                  dstHeight: task.media.channels,
                  upscaleFactor: 1,
                  interpFactor: 1,
                  modelId: 'audio_${frozen.mode.name}',
                  modelName: engineLabel,
                  priorityLabel: modeLabel,
                  elapsedMs: outcome.elapsedMs,
                  outputSizeBytes: outBytes,
                ),
              );
            }
            if (mounted && latestHistory != null) {
              widget.onHistoryUpdated?.call(latestHistory.length);
            }
          } catch (_) {}
          okCount++;
        } catch (e) {
          if (!mounted) break;
          final cur = _tasks.indexWhere((t) => t.id == id);
          if (cur >= 0) {
            final cancelled =
                myToken != _runToken || e.toString().contains('已取消');
            setState(() {
              _tasks[cur] = _tasks[cur].copyWith(
                status: cancelled ? JobStatus.cancelled : JobStatus.failed,
                errorMessage: cancelled ? null : e.toString(),
                stage: cancelled ? _tr('已取消', 'Cancelled') : '',
              );
            });
            if (!cancelled) {
              try {
                final updated = await HistoryService.addRecord(
                  HistoryRecord(
                    id: 'aud_fail_${DateTime.now().microsecondsSinceEpoch}_${_idSeq++}',
                    completedAt: DateTime.now(),
                    fileName: task.media.fileName,
                    sourcePath: task.media.path,
                    mediaKind: 'audio',
                    status: 'failed',
                    srcWidth: task.media.sampleRate,
                    srcHeight: task.media.channels,
                    dstWidth: task.media.sampleRate,
                    dstHeight: task.media.channels,
                    upscaleFactor: 1,
                    interpFactor: 1,
                    modelId: 'audio_${frozen.mode.name}',
                    modelName: '音频工坊',
                    priorityLabel: '处理失败',
                    elapsedMs: 0,
                    errorMessage: e.toString(),
                  ),
                );
                if (mounted) widget.onHistoryUpdated?.call(updated.length);
              } catch (_) {}
            }
          }
        }
      }
    } finally {
      unawaited(
        WindowsWindowBridge.setTaskbarProgress(TaskbarProgressState.none),
      );
      if (mounted && myToken == _runToken) {
        setState(() => _isRunning = false);
        _notifyParentState();
        if (okCount > 0) {
          unawaited(WindowsWindowBridge.flashTaskbar());
          final revealTarget = lastOutputPath;
          LuminaToast.show(
            context,
            _tr(
              '音频工坊已完成 $okCount 个任务，点击「试听」即可听成品效果',
              'Completed $okCount task(s) — click Play to audition the result',
            ),
            tone: LuminaToastTone.success,
            duration: const Duration(seconds: 4),
            actionLabel: revealTarget != null
                ? _tr('打开目录', 'Open Folder')
                : null,
            onAction: revealTarget != null
                ? () => unawaited(
                    WindowsWindowBridge.revealInExplorer(revealTarget),
                  )
                : null,
          );
        }
      }
    }
  }

  String _fmtTime(double secs) {
    final s = secs.isFinite && secs > 0 ? secs : 0.0;
    final m = s ~/ 60;
    final rem = s - m * 60;
    return '${m.toString().padLeft(2, '0')}:${rem.toStringAsFixed(1).padLeft(4, '0')}';
  }

  Future<void> _revealFile(
    String path, {
    required String zhLabel,
    required String enLabel,
  }) async {
    final file = File(path);
    if (!await file.exists()) {
      if (mounted) {
        LuminaToast.show(
          context,
          _tr(
            '未找到$zhLabel（可能已被移动或删除）：$path',
            '$enLabel not found (moved or deleted): $path',
          ),
          tone: LuminaToastTone.warning,
        );
      }
      return;
    }
    final ok = await WindowsWindowBridge.revealInExplorer(path);
    if (!ok && mounted) {
      LuminaToast.show(
        context,
        _tr('$zhLabel路径：$path', '$enLabel path: $path'),
        tone: LuminaToastTone.info,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final selected = _selectedTask;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isDesktop = constraints.maxWidth >= 980;
        if (isDesktop) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: Row(
              children: [
                SizedBox(width: 280, child: _buildQueuePanel(isDark, selected)),
                const SizedBox(width: 14),
                Expanded(child: _buildWaveformDeck(isDark, selected)),
                const SizedBox(width: 14),
                SizedBox(
                  width: 352,
                  child: _buildControlsPanel(isDark, selected),
                ),
              ],
            ),
          );
        }
        return ListView(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
          children: [
            SizedBox(height: 310, child: _buildWaveformDeck(isDark, selected)),
            const SizedBox(height: 10),
            _buildControlsPanel(isDark, selected, scrollable: false),
            const SizedBox(height: 10),
            SizedBox(height: 220, child: _buildQueuePanel(isDark, selected)),
          ],
        );
      },
    );
  }

  Widget _buildQueuePanel(bool isDark, AudioTaskItem? selected) {
    final completedCount =
        _tasks.where((t) => t.status == JobStatus.completed).length;
    return GlassPanel(
      padding: const EdgeInsets.all(12),
      borderRadius: 20,
      child: Column(
        children: [
          Row(
            children: [
              const Icon(
                Icons.graphic_eq_rounded,
                size: 18,
                color: LuminaColors.accentCyan,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _tr('音频队列 (${_tasks.length})', 'Audio Queue (${_tasks.length})'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13.5,
                  ),
                ),
              ),
              if (completedCount > 0 && !_isRunning)
                TextButton(
                  onPressed: () {
                    setState(() {
                      _tasks.removeWhere((t) => t.status == JobStatus.completed);
                      if (_selectedId != null &&
                          !_tasks.any((t) => t.id == _selectedId)) {
                        _selectedId = _tasks.firstOrNull?.id;
                      }
                    });
                  },
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  child: Text(
                    _tr('清理已完成', 'Clear done'),
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ),
              IconButton.filledTonal(
                tooltip: _tr('导入视频或音频', 'Import video or audio'),
                onPressed: _pickFiles,
                icon: const Icon(Icons.add_rounded, size: 18),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Expanded(
            child: _tasks.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.audiotrack_rounded,
                          size: 36,
                          color: isDark ? Colors.white24 : Colors.black26,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          _tr(
                            '直接导入视频或音频\n支持视频无损剥离音轨、AI 神经网络人声分离与降噪增强',
                            'Drop videos or audio files\nStrip video audio, AI neural vocal split & denoise',
                          ),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 11.5,
                            height: 1.45,
                            color: isDark ? Colors.white38 : Colors.black45,
                          ),
                        ),
                        const SizedBox(height: 12),
                        FilledButton.tonalIcon(
                          onPressed: _pickFiles,
                          icon: const Icon(Icons.folder_open_rounded, size: 15),
                          label: Text(_tr('导入视频 / 音频', 'Import Video / Audio')),
                        ),
                      ],
                    ),
                  )
                : ListView.separated(
                    itemCount: _tasks.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 7),
                    itemBuilder: (context, index) {
                      final task = _tasks[index];
                      final isSel = task.id == selected?.id;
                      return InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () {
                          unawaited(_stopPlayback());
                          _cleanupPreviewFile();
                          setState(() {
                            _selectedId = task.id;
                            _auditionSource = task.status == JobStatus.completed &&
                                    task.outputPaths.isNotEmpty
                                ? _AuditionSource.output0
                                : _AuditionSource.original;
                            _settings = _settings.copyWith(
                              trimStartFrac: 0.0,
                              trimEndFrac: 1.0,
                            );
                          });
                        },
                        child: Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: isSel
                                ? LuminaColors.accentCyan
                                    .withValues(alpha: isDark ? 0.14 : 0.10)
                                : (isDark
                                    ? Colors.white.withValues(alpha: 0.04)
                                    : Colors.black.withValues(alpha: 0.03)),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: isSel
                                  ? LuminaColors.accentCyan
                                      .withValues(alpha: 0.55)
                                  : Colors.transparent,
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    task.media.isFromVideo
                                        ? Icons.movie_creation_outlined
                                        : Icons.music_note_rounded,
                                    size: 14,
                                    color: task.media.isFromVideo
                                        ? LuminaColors.accentViolet
                                        : LuminaColors.accentCyan,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      task.media.fileName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  if (Platform.isWindows)
                                    IconButton(
                                      tooltip: _tr('定位源文件位置', 'Show source'),
                                      onPressed: () => unawaited(
                                        _revealFile(
                                          task.media.path,
                                          zhLabel: '源文件',
                                          enLabel: 'Source file',
                                        ),
                                      ),
                                      icon: Icon(
                                        Icons.folder_outlined,
                                        size: 14,
                                        color: isDark
                                            ? Colors.white54
                                            : Colors.black54,
                                      ),
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 24,
                                        minHeight: 24,
                                      ),
                                    ),
                                  if (task.status == JobStatus.completed &&
                                      task.primaryOutputPath != null)
                                    IconButton(
                                      tooltip: _tr('定位成品文件', 'Show output'),
                                      onPressed: () => unawaited(
                                        _revealFile(
                                          task.primaryOutputPath!,
                                          zhLabel: '成品文件',
                                          enLabel: 'Output file',
                                        ),
                                      ),
                                      icon: const Icon(
                                        Icons.folder_open_rounded,
                                        size: 14,
                                        color: LuminaColors.safeGreen,
                                      ),
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 24,
                                        minHeight: 24,
                                      ),
                                    ),
                                  if (task.status != JobStatus.running)
                                    IconButton(
                                      tooltip: _tr('移除', 'Remove'),
                                      onPressed: () {
                                        setState(() {
                                          _tasks.removeWhere(
                                            (t) => t.id == task.id,
                                          );
                                          if (_selectedId == task.id) {
                                            _selectedId = _tasks.firstOrNull?.id;
                                          }
                                        });
                                      },
                                      icon: Icon(
                                        Icons.close_rounded,
                                        size: 14,
                                        color: isDark
                                            ? Colors.white38
                                            : Colors.black38,
                                      ),
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 24,
                                        minHeight: 24,
                                      ),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Wrap(
                                spacing: 5,
                                runSpacing: 4,
                                children: [
                                  _MiniBadge(
                                    label: task.media.isFromVideo
                                        ? _tr('视频剥离', 'Video Strip')
                                        : _tr('纯音频', 'Audio'),
                                    color: task.media.isFromVideo
                                        ? LuminaColors.accentViolet
                                        : LuminaColors.accentCyan,
                                  ),
                                  _MiniBadge(
                                    label:
                                        '${task.media.codecName.toUpperCase()} · ${task.media.sampleRateLabel} · ${task.media.channelLabel}',
                                    color: isDark
                                        ? Colors.white54
                                        : Colors.black54,
                                  ),
                                  _MiniBadge(
                                    label: _fmtTime(task.media.durationSecs),
                                    color: isDark
                                        ? Colors.white54
                                        : Colors.black54,
                                  ),
                                ],
                              ),
                              if (task.status == JobStatus.running) ...[
                                const SizedBox(height: 6),
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(4),
                                  child: LinearProgressIndicator(
                                    value: task.progress.clamp(0.0, 1.0),
                                    minHeight: 4,
                                    color: LuminaColors.accentCyan,
                                  ),
                                ),
                                if (task.stage.isNotEmpty) ...[
                                  const SizedBox(height: 3),
                                  Text(
                                    task.stage,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 10.5,
                                      color: LuminaColors.accentCyan,
                                    ),
                                  ),
                                ],
                              ] else if (task.status == JobStatus.completed) ...[
                                const SizedBox(height: 4),
                                Text(
                                  task.outputPaths.length > 1
                                      ? _tr(
                                          '已导出双轨（人声 + 伴奏）',
                                          'Exported 2 tracks (vocals + instrumental)',
                                        )
                                      : (task.stage.isNotEmpty
                                          ? task.stage
                                          : _tr('处理完成', 'Completed')),
                                  style: const TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: LuminaColors.safeGreen,
                                  ),
                                ),
                              ] else if (task.status == JobStatus.failed &&
                                  task.errorMessage != null) ...[
                                const SizedBox(height: 4),
                                Text(
                                  task.errorMessage!,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 10.5,
                                    color: LuminaColors.dangerRed,
                                  ),
                                ),
                              ],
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

  Widget _buildWaveformDeck(bool isDark, AudioTaskItem? selected) {
    final activePath =
        selected != null ? _resolveAuditionPath(selected, _auditionSource) : null;
    final activePeaks = (activePath != null &&
            _auditionSource != _AuditionSource.original &&
            _outputWaveforms[activePath] != null)
        ? _outputWaveforms[activePath]!
        : (selected?.media.waveformPeaks ?? const <double>[]);

    final dur = _duration.inMilliseconds > 200 &&
            _auditionSource != _AuditionSource.original
        ? _duration.inMilliseconds / 1000.0
        : (selected?.media.durationSecs ?? 0.0);
    final playFrac = _isScrubbing
        ? _scrubFrac.clamp(0.0, 1.0)
        : (dur > 0.1
            ? (_position.inMilliseconds / 1000.0 / dur).clamp(0.0, 1.0)
            : 0.0);
    final hasProcessed = selected != null &&
        selected.status == JobStatus.completed &&
        selected.outputPaths.isNotEmpty;
    final hasDualStems = hasProcessed && selected.outputPaths.length > 1;
    final hasPreview = selected != null &&
        _previewTaskId == selected.id &&
        _previewFilePath != null &&
        File(_previewFilePath!).existsSync();

    return GlassPanel(
      padding: const EdgeInsets.all(16),
      borderRadius: 20,
      child: selected == null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 68,
                    height: 68,
                    decoration: BoxDecoration(
                      color: LuminaColors.accentCyan.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: LuminaColors.accentCyan.withValues(alpha: 0.35),
                      ),
                    ),
                    child: const Icon(
                      Icons.graphic_eq_rounded,
                      size: 34,
                      color: LuminaColors.accentCyan,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    _tr('LuminaScale 音频工坊', 'LuminaScale Audio Studio'),
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    _tr(
                      '支持直接拖入视频无损剥离音轨，内置 UVR Kim_Vocal_2 GPU 神经网络人声分离、\nRNNoise 神经降噪、低切清晰增强、EBU R128 响度归一与 12s 实时效果试听。',
                      'Drop videos or audio for lossless stripping, UVR Kim_Vocal_2 GPU neural vocal separation,\nRNNoise neural denoise, clarity boost, EBU R128 loudness & 12s live effect audition.',
                    ),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.5,
                      color: isDark ? Colors.white60 : Colors.black54,
                    ),
                  ),
                  const SizedBox(height: 14),
                  if (_caps != null)
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      alignment: WrapAlignment.center,
                      children: [
                        _MiniBadge(
                          label: _caps!.hasAiVocalSeparator
                              ? _tr(
                                  'AI 人声分离就绪 · UVR Kim_Vocal_2 (${_caps!.aiProviderName})',
                                  'AI Vocal Sep Ready · UVR Kim_Vocal_2 (${_caps!.aiProviderName})',
                                )
                              : _tr('谱域人声分离模式', 'Spectral Vocal Separation'),
                          color: _caps!.hasAiVocalSeparator
                              ? LuminaColors.safeGreen
                              : LuminaColors.warnAmber,
                        ),
                        _MiniBadge(
                          label: _caps!.hasRnnoise
                              ? _tr('RNNoise 神经降噪就绪', 'RNNoise Neural Denoise Ready')
                              : _tr('FFT 降噪引擎', 'FFT Denoise Engine'),
                          color: _caps!.hasRnnoise
                              ? LuminaColors.accentCyan
                              : Colors.white54,
                        ),
                      ],
                    ),
                  const SizedBox(height: 18),
                  FilledButton.icon(
                    onPressed: _pickFiles,
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: Text(_tr('导入视频或音频开始处理', 'Import Video or Audio')),
                  ),
                ],
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Header with source spec & A/B/C audition toggle
                Row(
                  children: [
                    Icon(
                      selected.media.isFromVideo
                          ? Icons.movie_filter_rounded
                          : Icons.audiotrack_rounded,
                      size: 18,
                      color: LuminaColors.accentCyan,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            selected.media.fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            '${selected.media.isFromVideo ? _tr('视频源剥离音轨', 'Audio stripped from video') : _tr('音频源文件', 'Audio source')} · '
                            '${selected.media.codecName.toUpperCase()} · ${selected.media.sampleRateLabel} · '
                            '${selected.media.channelLabel} · ${_fmtTime(selected.media.durationSecs)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: isDark ? Colors.white54 : Colors.black54,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (Platform.isWindows) ...[
                      const SizedBox(width: 4),
                      IconButton(
                        tooltip: _tr('定位源文件位置', 'Show source'),
                        onPressed: () => unawaited(
                          _revealFile(
                            selected.media.path,
                            zhLabel: '源文件',
                            enLabel: 'Source file',
                          ),
                        ),
                        icon: Icon(
                          Icons.folder_outlined,
                          size: 16,
                          color: isDark ? Colors.white60 : Colors.black54,
                        ),
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                      ),
                    ],
                    const SizedBox(width: 6),
                    Wrap(
                      spacing: 4,
                      runSpacing: 4,
                      children: [
                        _SegmentPill(
                          label: _tr('原音', 'Original'),
                          active: _auditionSource == _AuditionSource.original,
                          onTap: () => unawaited(
                            _switchAuditionSource(_AuditionSource.original),
                          ),
                        ),
                        if (hasPreview)
                          _SegmentPill(
                            label: _tr('效果试听', 'Preview'),
                            active: _auditionSource == _AuditionSource.preview,
                            accent: LuminaColors.accentViolet,
                            onTap: () => unawaited(
                              _switchAuditionSource(_AuditionSource.preview),
                            ),
                          ),
                        if (hasProcessed && !hasDualStems)
                          _SegmentPill(
                            label: _tr('成品', 'Processed'),
                            active: _auditionSource == _AuditionSource.output0,
                            accent: LuminaColors.safeGreen,
                            onTap: () => unawaited(
                              _switchAuditionSource(_AuditionSource.output0),
                            ),
                          ),
                        if (hasDualStems) ...[
                          _SegmentPill(
                            label: _tr('人声轨', 'Vocals'),
                            active: _auditionSource == _AuditionSource.output0,
                            accent: LuminaColors.safeGreen,
                            onTap: () => unawaited(
                              _switchAuditionSource(_AuditionSource.output0),
                            ),
                          ),
                          _SegmentPill(
                            label: _tr('伴奏轨', 'Inst'),
                            active: _auditionSource == _AuditionSource.output1,
                            accent: LuminaColors.accentViolet,
                            onTap: () => unawaited(
                              _switchAuditionSource(_AuditionSource.output1),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // Interactive Waveform Canvas (supports click + smooth pixel-accurate drag-to-scrub!)
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, box) {
                      double fracFromDx(double dx) {
                        const padH = 12.0;
                        final innerW = math.max(1.0, box.maxWidth - padH * 2);
                        return ((dx - padH) / innerW).clamp(0.0, 1.0);
                      }

                      return MouseRegion(
                        cursor: SystemMouseCursors.resizeLeftRight,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapDown: (d) {
                            unawaited(
                              _seekToFraction(fracFromDx(d.localPosition.dx)),
                            );
                          },
                          onHorizontalDragStart: (d) {
                            final f = fracFromDx(d.localPosition.dx);
                            setState(() {
                              _isScrubbing = true;
                              _scrubFrac = f;
                            });
                            unawaited(_seekToFraction(f, throttle: true));
                          },
                          onHorizontalDragUpdate: (d) {
                            final f = fracFromDx(d.localPosition.dx);
                            unawaited(_seekToFraction(f, throttle: true));
                          },
                          onHorizontalDragEnd: (_) {
                            final f = _scrubFrac;
                            setState(() => _isScrubbing = false);
                            unawaited(_seekToFraction(f, throttle: false));
                          },
                          onHorizontalDragCancel: () {
                            setState(() => _isScrubbing = false);
                          },
                          child: Container(
                            decoration: BoxDecoration(
                              color: isDark
                                  ? const Color(0xFF0C1018)
                                  : const Color(0xFFF1F5F9),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: _auditionSource !=
                                        _AuditionSource.original
                                    ? LuminaColors.safeGreen
                                        .withValues(alpha: 0.45)
                                    : (isDark
                                        ? Colors.white.withValues(alpha: 0.08)
                                        : Colors.black.withValues(alpha: 0.10)),
                              ),
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 14,
                            ),
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                Positioned.fill(
                                  child: CustomPaint(
                                    painter: _WaveformPainter(
                                      peaks: activePeaks,
                                      trimStart:
                                          _auditionSource ==
                                                  _AuditionSource.original
                                              ? _settings.trimStartFrac
                                              : 0.0,
                                      trimEnd:
                                          _auditionSource ==
                                                  _AuditionSource.original
                                              ? _settings.trimEndFrac
                                              : 1.0,
                                      playhead: playFrac,
                                      isDark: isDark,
                                      isScrubbing: _isScrubbing,
                                      accent: _auditionSource ==
                                              _AuditionSource.original
                                          ? LuminaColors.accentCyan
                                          : LuminaColors.safeGreen,
                                    ),
                                  ),
                                ),
                                Positioned(
                                  left: 4,
                                  top: 0,
                                  child: _MiniBadge(
                                    label: switch (_auditionSource) {
                                      _AuditionSource.original => _tr(
                                        '当前播放：原始音轨（可拖动指针定位）',
                                        'Playing: Original (drag playhead to scrub)',
                                      ),
                                      _AuditionSource.preview => _tr(
                                        '效果试听 (${_fmtTime(_previewStartSec)}–${_fmtTime(_previewEndSec)})',
                                        'Preview (${_fmtTime(_previewStartSec)}–${_fmtTime(_previewEndSec)})',
                                      ),
                                      _AuditionSource.output0 => hasDualStems
                                          ? _tr(
                                              '当前播放：AI 分离人声轨',
                                              'Playing: AI Vocals Stem',
                                            )
                                          : _tr(
                                              '当前播放：处理成品',
                                              'Playing: Processed Output',
                                            ),
                                      _AuditionSource.output1 => _tr(
                                        '当前播放：AI 分离伴奏轨',
                                        'Playing: AI Instrumental Stem',
                                      ),
                                    },
                                    color: _auditionSource ==
                                            _AuditionSource.original
                                        ? LuminaColors.accentCyan
                                        : LuminaColors.safeGreen,
                                  ),
                                ),
                                if (_isScrubbing && dur > 0.1)
                                  Positioned(
                                    left: ((box.maxWidth - 24) * playFrac - 30)
                                        .clamp(0.0, math.max(0.0, box.maxWidth - 88)),
                                    top: -4,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 7,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: isDark
                                            ? const Color(0xFF0F172A)
                                            : const Color(0xFF0F172A),
                                        borderRadius: BorderRadius.circular(6),
                                        border: Border.all(
                                          color: LuminaColors.accentCyan,
                                        ),
                                      ),
                                      child: Text(
                                        _fmtTime(playFrac * dur),
                                        style: const TextStyle(
                                          fontSize: 10.5,
                                          fontFamily: 'Consolas',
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
                      );
                    },
                  ),
                ),

                const SizedBox(height: 10),

                // Start/End Trim Range Slider
                Row(
                  children: [
                    Icon(
                      Icons.content_cut_rounded,
                      size: 14,
                      color: _settings.hasTrim
                          ? LuminaColors.accentCyan
                          : (isDark ? Colors.white54 : Colors.black54),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      _tr('首尾裁剪', 'Trim Range'),
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${_fmtTime(_settings.trimStartFrac * selected.media.durationSecs)}  →  ${_fmtTime(_settings.trimEndFrac * selected.media.durationSecs)}',
                      style: const TextStyle(
                        fontSize: 11,
                        fontFamily: 'Consolas',
                        color: LuminaColors.accentCyan,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const Spacer(),
                    if (_settings.hasTrim)
                      TextButton(
                        onPressed: () => _updateSettings(
                          _settings.copyWith(
                            trimStartFrac: 0.0,
                            trimEndFrac: 1.0,
                          ),
                        ),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        child: Text(
                          _tr('重置裁剪', 'Reset trim'),
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                  ],
                ),
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    activeTrackColor: LuminaColors.accentCyan,
                    inactiveTrackColor: isDark
                        ? Colors.white12
                        : Colors.black12,
                    thumbColor: LuminaColors.accentCyan,
                  ),
                  child: RangeSlider(
                    values: RangeValues(
                      _settings.trimStartFrac,
                      _settings.trimEndFrac,
                    ),
                    min: 0.0,
                    max: 1.0,
                    onChanged: (v) {
                      if (v.end - v.start < 0.01) return;
                      _updateSettings(
                        _settings.copyWith(
                          trimStartFrac: v.start,
                          trimEndFrac: v.end,
                        ),
                      );
                    },
                  ),
                ),

                const SizedBox(height: 6),

                // Transport Controls + Live 12s Effect Audition + Output Reveal
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: _togglePlayPause,
                      icon: Icon(
                        _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                        size: 18,
                      ),
                      label: Text(
                        _playing ? _tr('暂停', 'Pause') : _tr('试听', 'Play'),
                      ),
                    ),
                    IconButton(
                      tooltip: _tr('停止回到开头', 'Stop'),
                      onPressed: _stopPlayback,
                      icon: const Icon(Icons.stop_rounded, size: 18),
                    ),
                    Text(
                      '${_fmtTime(_position.inMilliseconds / 1000.0)} / ${_fmtTime(dur)}',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontFamily: 'Consolas',
                        color: isDark ? Colors.white70 : Colors.black87,
                      ),
                    ),
                    // Independent audition volume & mute control
                    Container(
                      height: 30,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      decoration: BoxDecoration(
                        color: isDark
                            ? Colors.white.withValues(alpha: 0.05)
                            : Colors.black.withValues(alpha: 0.04),
                        borderRadius: BorderRadius.circular(99),
                        border: Border.all(
                          color: isDark ? Colors.white12 : Colors.black12,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          InkWell(
                            onTap: _toggleMute,
                            borderRadius: BorderRadius.circular(99),
                            child: Padding(
                              padding: const EdgeInsets.all(2),
                              child: Icon(
                                _muted || _volume < 1
                                    ? Icons.volume_off_rounded
                                    : (_volume < 50
                                        ? Icons.volume_down_rounded
                                        : Icons.volume_up_rounded),
                                size: 15,
                                color: _muted
                                    ? LuminaColors.warnAmber
                                    : (isDark
                                        ? Colors.white70
                                        : Colors.black87),
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 72,
                            child: SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                trackHeight: 2.2,
                                thumbShape: const RoundSliderThumbShape(
                                  enabledThumbRadius: 5,
                                ),
                                overlayShape: const RoundSliderOverlayShape(
                                  overlayRadius: 10,
                                ),
                                activeTrackColor: _muted
                                    ? Colors.grey
                                    : LuminaColors.accentCyan,
                                thumbColor: _muted
                                    ? Colors.grey
                                    : LuminaColors.accentCyan,
                              ),
                              child: Slider(
                                value: _muted ? 0.0 : _volume,
                                min: 0.0,
                                max: 100.0,
                                onChanged: _setVolume,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    FilledButton.icon(
                      onPressed: _isRunning ? null : _renderAndPlayPreview,
                      style: FilledButton.styleFrom(
                        backgroundColor: _isRenderingPreview
                            ? LuminaColors.dangerRed
                            : LuminaColors.accentViolet,
                        foregroundColor: Colors.white,
                        visualDensity: VisualDensity.compact,
                      ),
                      icon: _isRenderingPreview
                          ? const SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.headphones_rounded, size: 15),
                      label: Text(
                        _isRenderingPreview
                            ? (_previewStage.isNotEmpty
                                ? _previewStage
                                : _tr('生成预览中…', 'Previewing...'))
                            : _tr('从当前位置试听 (15s)', 'Audition Here (15s)'),
                        style: const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (hasProcessed)
                      for (int i = 0; i < selected.outputPaths.length; i++)
                        OutlinedButton.icon(
                          onPressed: () => WindowsWindowBridge
                              .revealInExplorer(selected.outputPaths[i]),
                          icon: const Icon(
                            Icons.folder_open_rounded,
                            size: 14,
                          ),
                          label: Text(
                            selected.outputPaths.length > 1
                                ? (i == 0
                                    ? _tr('打开人声轨', 'Open Vocals')
                                    : _tr('打开伴奏轨', 'Open Instrumental'))
                                : _tr('打开成品目录', 'Open Output'),
                            style: const TextStyle(fontSize: 11.5),
                          ),
                        ),
                  ],
                ),
              ],
            ),
    );
  }

  Widget _buildControlsPanel(
    bool isDark,
    AudioTaskItem? selected, {
    bool scrollable = true,
  }) {
    final caps = _caps;
    final isExtractOnly = _settings.mode == AudioProcessingMode.extractOnly;
    final isInstOnly = _settings.mode == AudioProcessingMode.removeVocals;
    final isDualOrRemix =
        _settings.mode == AudioProcessingMode.splitDualTrack ||
        _settings.mode == AudioProcessingMode.remixTracks;
    final hasUvrGpu = caps != null && caps.hasAiVocalSeparator;
    final modeHint = switch (_settings.mode) {
      AudioProcessingMode.extractOnly => _tr(
        '直接无损剥离原音轨（零重编码，自动忽略下方精修滤镜）。',
        'Lossless stream copy — zero re-encoding, bypasses all post-processing filters.',
      ),
      AudioProcessingMode.enhance => _tr(
        '单轨人声降噪与母带精修：按下方「降噪强度」与精修项处理整条人声。',
        'Single-track voice cleanup & mastering controlled by the refinement panel below.',
      ),
      AudioProcessingMode.extractVocals => _tr(
        'UVR GPU 神经网络剥离纯人声；下方精修参数仅作用于提取出的人声轨。',
        'UVR GPU neural vocal isolation; filters below refine the extracted vocal stem.',
      ),
      AudioProcessingMode.removeVocals => _tr(
        'UVR GPU 提取高保真纯伴奏；已自动屏蔽人声降噪/低切，保护底鼓与贝斯。',
        'UVR GPU instrumental extraction; vocal denoise/low-cut are bypassed to preserve bass & music.',
      ),
      AudioProcessingMode.splitDualTrack => _tr(
        '同时导出人声 + 伴奏两轨；下方人声精修仅作用于人声轨，伴奏轨保持原汁原味。',
        'Exports separate vocal & instrumental stems; vocal filters apply only to the vocal stem.',
      ),
      AudioProcessingMode.remixTracks => _tr(
        '先独立精修人声轨，再与纯净伴奏按下方 dB 增益合轨并做母带响度控制。',
        'Refines vocals first, blends with pure accompaniment by dB gain, then applies mastering.',
      ),
    };
    final denoiseHint = switch (_settings.denoiseLevel) {
      AudioDenoiseLevel.off => _tr(
        '关闭降噪，保留原始环境声与底噪。',
        'Off — keeps original room ambience.',
      ),
      AudioDenoiseLevel.light => _tr(
        '轻度（自然保真）：RNNoise 72% 柔降底噪，保留人声高频光泽。',
        'Light — RNNoise 72% gentle hiss reduction preserving natural highs.',
      ),
      AudioDenoiseLevel.medium => _tr(
        '中度（深度语音）：RNNoise 95% + 柔缓扩展门，静音段干净无抽吸。',
        'Medium — RNNoise 95% + smooth downward expander for clean pauses.',
      ),
      AudioDenoiseLevel.strong => _tr(
        '强力（深度神经降噪）：RNNoise 100% + 双拐点柔缓扩展门，强力压制嘈杂底噪且不吞人声。',
        'Strong — RNNoise 100% + 2-knee smooth expander for noisy speech without cutting voices.',
      ),
    };

    AudioStudioSettings switchModeTo(AudioProcessingMode nextMode) {
      final leavingEnhance =
          _settings.mode == AudioProcessingMode.enhance &&
          nextMode != AudioProcessingMode.enhance;
      return _settings.copyWith(
        mode: nextMode,
        denoiseLevel: nextMode == AudioProcessingMode.enhance
            ? (_settings.denoiseLevel == AudioDenoiseLevel.off
                ? AudioDenoiseLevel.medium
                : _settings.denoiseLevel)
            : (leavingEnhance ? AudioDenoiseLevel.off : _settings.denoiseLevel),
        outputFormat: nextMode == AudioProcessingMode.extractOnly
            ? AudioOutputFormat.copy
            : (_settings.outputFormat == AudioOutputFormat.copy
                ? AudioOutputFormat.flac
                : _settings.outputFormat),
      );
    }

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Card 1: Core Mode Selector (6 modes + dynamic explanation + AI Engine Status)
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
                    size: 15,
                    color: LuminaColors.accentCyan,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _tr('1. 处理模式（核心任务）', '1. Processing Mode'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (hasUvrGpu)
                    _MiniBadge(
                      label: _tr('UVR GPU 就绪', 'UVR GPU'),
                      color: LuminaColors.safeGreen,
                    ),
                  const SizedBox(width: 4),
                  Tooltip(
                    message: _tr('重置当前精修参数', 'Reset parameters'),
                    child: InkWell(
                      onTap: _resetAudioParameters,
                      borderRadius: BorderRadius.circular(6),
                      child: Padding(
                        padding: const EdgeInsets.all(3),
                        child: Icon(
                          Icons.restart_alt_rounded,
                          size: 15,
                          color: isDark ? Colors.white54 : Colors.black54,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              // Quick one-click studio workflow presets + saved custom audio presets
              Wrap(
                spacing: 5,
                runSpacing: 5,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _SegmentPill(
                    label: _tr('播客降噪', 'Podcast'),
                    active: _settings.mode == AudioProcessingMode.enhance &&
                        _settings.denoiseLevel == AudioDenoiseLevel.medium &&
                        _settings.loudnessNormEnabled,
                    onTap: () => _updateSettings(
                      _settings.copyWith(
                        mode: AudioProcessingMode.enhance,
                        denoiseLevel: AudioDenoiseLevel.medium,
                        lowCutHz: 80,
                        clarityBoost: 0.35,
                        deesserEnabled: true,
                        loudnessNormEnabled: true,
                        targetLufs: -16.0,
                        outputFormat: AudioOutputFormat.flac,
                      ),
                    ),
                  ),
                  _SegmentPill(
                    label: _tr('干声提取', 'Dry Vocals'),
                    active: _settings.mode == AudioProcessingMode.extractVocals &&
                        _settings.denoiseLevel == AudioDenoiseLevel.light,
                    onTap: () => _updateSettings(
                      _settings.copyWith(
                        mode: AudioProcessingMode.extractVocals,
                        denoiseLevel: AudioDenoiseLevel.light,
                        lowCutHz: 80,
                        clarityBoost: 0.2,
                        loudnessNormEnabled: true,
                        targetLufs: -14.0,
                        outputFormat: AudioOutputFormat.flac,
                      ),
                    ),
                  ),
                  _SegmentPill(
                    label: _tr('纯净伴奏', 'Clean Inst'),
                    active: _settings.mode == AudioProcessingMode.removeVocals,
                    onTap: () => _updateSettings(
                      _settings.copyWith(
                        mode: AudioProcessingMode.removeVocals,
                        denoiseLevel: AudioDenoiseLevel.off,
                        lowCutHz: 0,
                        clarityBoost: 0.0,
                        deesserEnabled: false,
                        loudnessNormEnabled: true,
                        targetLufs: -14.0,
                        outputFormat: AudioOutputFormat.flac,
                      ),
                    ),
                  ),
                  if (widget.onSaveCustomPreset != null)
                    InkWell(
                      onTap: _promptSaveAudioPreset,
                      borderRadius: BorderRadius.circular(7),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: isDark
                              ? Colors.white.withValues(alpha: 0.05)
                              : Colors.black.withValues(alpha: 0.04),
                          borderRadius: BorderRadius.circular(7),
                          border: Border.all(
                            color: LuminaColors.accentCyan.withValues(alpha: 0.35),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.bookmark_add_outlined,
                              size: 11.5,
                              color: LuminaColors.accentCyan,
                            ),
                            const SizedBox(width: 3),
                            Text(
                              _tr('存预设', 'Save'),
                              style: const TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: LuminaColors.accentCyan,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  for (final preset in widget.customPresets)
                    InputChip(
                      label: Text(
                        preset.name,
                        style: const TextStyle(fontSize: 10.5),
                      ),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      onPressed: () {
                        final loaded = AudioStudioSettings.fromJson(
                          preset.payload,
                          outputDir: _settings.outputDir,
                        );
                        _updateSettings(loaded);
                        LuminaToast.show(
                          context,
                          _tr(
                            '已应用音频预设「${preset.name}」',
                            'Applied audio preset "${preset.name}"',
                          ),
                          tone: LuminaToastTone.info,
                          duration: const Duration(seconds: 2),
                        );
                      },
                      onDeleted: widget.onDeleteCustomPreset == null
                          ? null
                          : () => widget.onDeleteCustomPreset!(preset.id),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _ModeChip(
                    label: _tr('无损剥离', 'Strip / Extract'),
                    icon: Icons.call_split_rounded,
                    selected: _settings.mode == AudioProcessingMode.extractOnly,
                    onTap: () => _updateSettings(
                      switchModeTo(AudioProcessingMode.extractOnly),
                    ),
                  ),
                  _ModeChip(
                    label: _tr('人声精修', 'Voice Clean'),
                    icon: Icons.auto_fix_high_rounded,
                    selected: _settings.mode == AudioProcessingMode.enhance,
                    onTap: () => _updateSettings(
                      switchModeTo(AudioProcessingMode.enhance),
                    ),
                  ),
                  _ModeChip(
                    label: _tr('提取人声', 'Extract Vocals'),
                    icon: Icons.record_voice_over_rounded,
                    selected:
                        _settings.mode == AudioProcessingMode.extractVocals,
                    onTap: () => _updateSettings(
                      switchModeTo(AudioProcessingMode.extractVocals),
                    ),
                  ),
                  _ModeChip(
                    label: _tr('消除人声(伴奏)', 'Instrumental'),
                    icon: Icons.piano_rounded,
                    selected:
                        _settings.mode == AudioProcessingMode.removeVocals,
                    onTap: () => _updateSettings(
                      switchModeTo(AudioProcessingMode.removeVocals),
                    ),
                  ),
                  _ModeChip(
                    label: _tr('分离双轨', 'Split 2 Stems'),
                    icon: Icons.view_stream_rounded,
                    selected:
                        _settings.mode == AudioProcessingMode.splitDualTrack,
                    onTap: () => _updateSettings(
                      switchModeTo(AudioProcessingMode.splitDualTrack),
                    ),
                  ),
                  _ModeChip(
                    label: _tr('人声/伴奏重混', 'Stem Re-Mix'),
                    icon: Icons.equalizer_rounded,
                    selected: _settings.mode == AudioProcessingMode.remixTracks,
                    onTap: () => _updateSettings(
                      switchModeTo(AudioProcessingMode.remixTracks),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                decoration: BoxDecoration(
                  color: LuminaColors.accentCyan
                      .withValues(alpha: isDark ? 0.08 : 0.07),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  modeHint,
                  style: TextStyle(
                    fontSize: 10.5,
                    height: 1.38,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
                ),
              ),
              LuminaCollapsibleSection(
                expanded: _settings.mode == AudioProcessingMode.remixTracks,
                child: Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 5,
                        runSpacing: 5,
                        children: [
                          _SegmentPill(
                            label: _tr('突出人声 (+3/-6dB)', 'Boost Vocal'),
                            active: (_settings.vocalGainDb - 3.0).abs() < 0.2 &&
                                (_settings.accompanimentGainDb + 6.0).abs() <
                                    0.2,
                            onTap: () => _updateSettings(
                              _settings.copyWith(
                                vocalGainDb: 3.0,
                                accompanimentGainDb: -6.0,
                              ),
                            ),
                          ),
                          _SegmentPill(
                            label: _tr('伴奏为主 (-12/0dB)', 'Karaoke'),
                            active:
                                (_settings.vocalGainDb + 12.0).abs() < 0.2 &&
                                _settings.accompanimentGainDb.abs() < 0.2,
                            onTap: () => _updateSettings(
                              _settings.copyWith(
                                vocalGainDb: -12.0,
                                accompanimentGainDb: 0.0,
                              ),
                            ),
                          ),
                          _SegmentPill(
                            label: _tr('归零 (0/0dB)', 'Reset'),
                            active: _settings.vocalGainDb.abs() < 0.2 &&
                                _settings.accompanimentGainDb.abs() < 0.2,
                            onTap: () => _updateSettings(
                              _settings.copyWith(
                                vocalGainDb: 0.0,
                                accompanimentGainDb: 0.0,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      _GainSliderRow(
                        label: _tr('人声音量增益', 'Vocal Gain'),
                        valueDb: _settings.vocalGainDb,
                        onChanged: (v) => _updateSettings(
                          _settings.copyWith(vocalGainDb: v),
                        ),
                      ),
                      const SizedBox(height: 4),
                      _GainSliderRow(
                        label: _tr('伴奏音量增益', 'Accompaniment Gain'),
                        valueDb: _settings.accompanimentGainDb,
                        onChanged: (v) => _updateSettings(
                          _settings.copyWith(accompanimentGainDb: v),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // Card 2: Context-Aware Refinement & Mastering Rack (hidden in Lossless Strip mode!)
        if (!isExtractOnly) ...[
          GlassPanel(
            padding: const EdgeInsets.all(14),
            borderRadius: 18,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(
                      Icons.hearing_rounded,
                      size: 15,
                      color: LuminaColors.accentViolet,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        isInstOnly
                            ? _tr('2. 伴奏母带参数', '2. Instrumental Mastering')
                            : _tr('2. 人声精修与母带参数', '2. Voice Refine & Mastering'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (isDualOrRemix)
                      _MiniBadge(
                        label: _tr('精修仅限人声轨', 'Vocals Stem Only'),
                        color: LuminaColors.accentViolet,
                      )
                    else if (!isInstOnly && caps != null && caps.hasRnnoise)
                      _MiniBadge(
                        label: 'RNNoise',
                        color: LuminaColors.accentCyan,
                      ),
                  ],
                ),
                if (!isInstOnly) ...[
                  const SizedBox(height: 10),
                  Text(
                    _tr('人声降噪强度（神经降噪）', 'Voice Denoise Strength'),
                    style: TextStyle(
                      fontSize: 11.5,
                      color: isDark ? Colors.white70 : Colors.black87,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 5,
                    runSpacing: 5,
                    children: [
                      for (final level in AudioDenoiseLevel.values)
                        _SegmentPill(
                          label: switch (level) {
                            AudioDenoiseLevel.off => _tr('关闭', 'Off'),
                            AudioDenoiseLevel.light => _tr('轻度', 'Light'),
                            AudioDenoiseLevel.medium => _tr('中度', 'Med'),
                            AudioDenoiseLevel.strong => _tr('强力', 'Strong'),
                          },
                          active: _settings.denoiseLevel == level,
                          onTap: () => _updateSettings(
                            _settings.copyWith(denoiseLevel: level),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    denoiseHint,
                    style: TextStyle(
                      fontSize: 10,
                      height: 1.35,
                      color: isDark ? Colors.white54 : Colors.black54,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    _tr('低切滤波（消除电流嗡嗡声 / 喷麦）', 'Low-Cut (Hum / Rumble)'),
                    style: TextStyle(
                      fontSize: 11.5,
                      color: isDark ? Colors.white70 : Colors.black87,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 5,
                    runSpacing: 5,
                    children: [
                      for (final hz in const [0, 60, 80, 100, 120])
                        _SegmentPill(
                          label: hz == 0 ? _tr('关', 'Off') : '${hz}Hz',
                          active: _settings.lowCutHz == hz,
                          onTap: () => _updateSettings(
                            _settings.copyWith(lowCutHz: hz),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Text(
                        _tr('人声清晰增强', 'Clarity Boost'),
                        style: TextStyle(
                          fontSize: 11.5,
                          color: isDark ? Colors.white70 : Colors.black87,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        '${(_settings.clarityBoost * 100).round()}%',
                        style: const TextStyle(
                          fontSize: 11,
                          fontFamily: 'Consolas',
                          color: LuminaColors.accentCyan,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2.5,
                      thumbShape:
                          const RoundSliderThumbShape(enabledThumbRadius: 6),
                      activeTrackColor: LuminaColors.accentCyan,
                      thumbColor: LuminaColors.accentCyan,
                    ),
                    child: Slider(
                      value: _settings.clarityBoost,
                      onChanged: (v) => _updateSettings(
                        _settings.copyWith(clarityBoost: v),
                      ),
                    ),
                  ),
                ],
                if (isInstOnly) const SizedBox(height: 6),
                _CompactSwitchRow(
                  label: _tr('去除爆音 / 削波杂音 (Declick)', 'Remove Clicks / Clipping'),
                  value: _settings.declickEnabled,
                  onChanged: (v) => _updateSettings(
                    _settings.copyWith(declickEnabled: v),
                  ),
                ),
                if (!isInstOnly)
                  _CompactSwitchRow(
                    label: _tr('人声齿音抑制 (De-esser)', 'Vocal De-esser'),
                    value: _settings.deesserEnabled,
                    onChanged: (v) => _updateSettings(
                      _settings.copyWith(deesserEnabled: v),
                    ),
                  ),
                _CompactSwitchRow(
                  label: _tr('EBU R128 双遍线性响度归一', 'EBU R128 2-Pass Loudness'),
                  value: _settings.loudnessNormEnabled,
                  onChanged: (v) => _updateSettings(
                    _settings.copyWith(loudnessNormEnabled: v),
                  ),
                ),
                LuminaCollapsibleSection(
                  expanded: _settings.loudnessNormEnabled,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Wrap(
                      spacing: 5,
                      runSpacing: 5,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          _tr('目标响度', 'Target LUFS'),
                          style: TextStyle(
                            fontSize: 11,
                            color: isDark ? Colors.white54 : Colors.black54,
                          ),
                        ),
                        for (final lufs in const [-14.0, -16.0, -23.0])
                          _SegmentPill(
                            label: '${lufs.toInt()} LUFS',
                            active: (_settings.targetLufs - lufs).abs() < 0.2,
                            onTap: () => _updateSettings(
                              _settings.copyWith(targetLufs: lufs),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                _CompactSwitchRow(
                  label: _tr('智能升采样至 48 kHz (SoXR)', 'Upsample to 48 kHz (SoXR)'),
                  value: _settings.upsample48k,
                  onChanged: (v) => _updateSettings(
                    _settings.copyWith(upsample48k: v),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],

        // Card 3: Output Format, Output Folder & Launch Button
        GlassPanel(
          padding: const EdgeInsets.all(14),
          borderRadius: 18,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.save_alt_rounded,
                    size: 15,
                    color: LuminaColors.safeGreen,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _tr('输出格式与目录', 'Output Format & Folder'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 5,
                runSpacing: 5,
                children: [
                  for (final fmt in AudioOutputFormat.values)
                    _SegmentPill(
                      label: switch (fmt) {
                        AudioOutputFormat.copy => _tr('原轨无损直剥', 'Stream Copy'),
                        AudioOutputFormat.wav => 'WAV',
                        AudioOutputFormat.flac => 'FLAC',
                        AudioOutputFormat.mp3 => 'MP3 320k',
                        AudioOutputFormat.aac => 'AAC',
                        AudioOutputFormat.opus => 'Opus',
                      },
                      active: _settings.outputFormat == fmt,
                      accent: fmt == AudioOutputFormat.copy
                          ? LuminaColors.safeGreen
                          : LuminaColors.accentCyan,
                      onTap: () => _updateSettings(
                        _settings.copyWith(outputFormat: fmt),
                      ),
                    ),
                ],
              ),
              LuminaCollapsibleSection(
                expanded: _settings.outputFormat == AudioOutputFormat.copy &&
                    !_settings.canStreamCopy,
                child: Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    _tr(
                      '提示：启用分离、降噪或裁剪后需重新编码，将自动输出无损 FLAC。',
                      'Note: Filters, separation, or trim require re-encoding; will export lossless FLAC.',
                    ),
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: LuminaColors.warnAmber,
                    ),
                  ),
                ),
              ),
              LuminaCollapsibleSection(
                expanded: selected?.media.isFromVideo == true &&
                    _settings.supportsVideoRemux,
                child: Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: _settings.remuxToSourceVideo
                          ? LuminaColors.accentCyan.withValues(
                              alpha: isDark ? 0.14 : 0.10,
                            )
                          : (isDark
                              ? Colors.white.withValues(alpha: 0.04)
                              : Colors.black.withValues(alpha: 0.03)),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: _settings.remuxToSourceVideo
                            ? LuminaColors.accentCyan.withValues(alpha: 0.45)
                            : (isDark ? Colors.white12 : Colors.black12),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _CompactSwitchRow(
                          label: _tr(
                            '无损回填原视频 (-c:v copy)',
                            'Lossless Remux to Source Video',
                          ),
                          value: _settings.remuxToSourceVideo,
                          onChanged: (v) => _updateSettings(
                            _settings.copyWith(remuxToSourceVideo: v),
                          ),
                        ),
                        Text(
                          _tr(
                            '不重编码视频画面，直接将处理后的音轨封装回原视频',
                            'Zero video re-encode — muxes enhanced audio straight back into the video',
                          ),
                          style: TextStyle(
                            fontSize: 10,
                            height: 1.3,
                            color: isDark ? Colors.white54 : Colors.black54,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _settings.outputDir.isEmpty
                          ? _tr('输出位置：与源文件同目录', 'Output: Source folder')
                          : _settings.outputDir,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: isDark ? Colors.white60 : Colors.black54,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _pickOutputDirectory,
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    child: Text(
                      _tr('更改', 'Change'),
                      style: const TextStyle(fontSize: 11),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              SizedBox(
                height: 42,
                child: FilledButton.icon(
                  onPressed: () => unawaited(_startOrStopBatch()),
                  style: FilledButton.styleFrom(
                    backgroundColor: _isRunning
                        ? LuminaColors.dangerRed
                        : LuminaColors.accentCyan,
                    foregroundColor: _isRunning ? Colors.white : Colors.black,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  icon: Icon(
                    _isRunning
                        ? Icons.stop_rounded
                        : Icons.play_arrow_rounded,
                    size: 20,
                  ),
                  label: Text(
                    _isRunning
                        ? _tr('中止音频处理', 'Stop Audio Processing')
                        : (selected?.media.isFromVideo == true &&
                                _settings.supportsVideoRemux &&
                                _settings.remuxToSourceVideo
                            ? _tr('处理并无损回填原视频', 'Process & Remux Video')
                            : (_settings.canStreamCopy
                                ? _tr('无损剥离音频', 'Strip Audio Losslessly')
                                : _tr('导出完整成品音频', 'Export Processed Audio'))),
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 13,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );

    if (!scrollable) return content;
    return SingleChildScrollView(child: content);
  }
}

class _WaveformPainter extends CustomPainter {
  const _WaveformPainter({
    required this.peaks,
    required this.trimStart,
    required this.trimEnd,
    required this.playhead,
    required this.isDark,
    this.isScrubbing = false,
    this.accent = LuminaColors.accentCyan,
  });

  final List<double> peaks;
  final double trimStart;
  final double trimEnd;
  final double playhead;
  final bool isDark;
  final bool isScrubbing;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final midY = size.height * 0.5;
    final centerLine = Paint()
      ..color = (isDark ? Colors.white : Colors.black).withValues(alpha: 0.08)
      ..strokeWidth = 1;
    canvas.drawLine(Offset(0, midY), Offset(size.width, midY), centerLine);

    final bars = peaks.isNotEmpty ? peaks : List<double>.filled(80, 0.14);
    final n = bars.length;
    final slotW = size.width / n;
    final barW = math.max(1.8, slotW * 0.62);

    final activePaint = Paint()..style = PaintingStyle.fill;
    final mutedPaint = Paint()
      ..color = (isDark ? Colors.white : Colors.black).withValues(alpha: 0.16)
      ..style = PaintingStyle.fill;

    for (int i = 0; i < n; i++) {
      final frac = (i + 0.5) / n;
      final inTrim = frac >= trimStart && frac <= trimEnd;
      final h = math.max(4.0, bars[i].clamp(0.05, 1.0) * (size.height * 0.80));
      final x = i * slotW + (slotW - barW) * 0.5;
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(x, midY - h * 0.5, barW, h),
        const Radius.circular(2),
      );
      if (inTrim) {
        activePaint.color = Color.lerp(
          accent,
          LuminaColors.accentViolet,
          frac,
        )!;
        canvas.drawRRect(rect, activePaint);
      } else {
        canvas.drawRRect(rect, mutedPaint);
      }
    }

    // Theme-adaptive high-contrast scrubbing playhead with top/bottom thumb handle
    final px = playhead.clamp(0.0, 1.0) * size.width;
    final headColor = isDark
        ? (isScrubbing ? LuminaColors.accentCyan : Colors.white)
        : (isScrubbing ? const Color(0xFF0284C7) : const Color(0xFF0F172A));
    final haloPaint = Paint()
      ..color = (isDark ? LuminaColors.accentCyan : const Color(0xFF0284C7))
          .withValues(alpha: isScrubbing ? 0.38 : 0.22)
      ..strokeWidth = isScrubbing ? 7.0 : 5.0
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(px, 2), Offset(px, size.height - 2), haloPaint);

    final playPaint = Paint()
      ..color = headColor
      ..strokeWidth = isScrubbing ? 2.6 : 2.2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(px, 2), Offset(px, size.height - 2), playPaint);

    // Crisp diamond / pill scrubber cap at top and bottom of playhead
    final handlePaint = Paint()
      ..color = headColor
      ..style = PaintingStyle.fill;
    final topCap = Path()
      ..moveTo(px - 5.5, 0)
      ..lineTo(px + 5.5, 0)
      ..lineTo(px, 7.5)
      ..close();
    canvas.drawPath(topCap, handlePaint);
    canvas.drawCircle(
      Offset(px, size.height - 3.5),
      isScrubbing ? 4.2 : 3.2,
      handlePaint,
    );
  }

  @override
  bool shouldRepaint(covariant _WaveformPainter old) =>
      old.peaks != peaks ||
      old.trimStart != trimStart ||
      old.trimEnd != trimEnd ||
      old.playhead != playhead ||
      old.isDark != isDark ||
      old.isScrubbing != isScrubbing ||
      old.accent != accent;
}

class _ModeChip extends StatelessWidget {
  const _ModeChip({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return InkWell(
      borderRadius: BorderRadius.circular(9),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 190),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? LuminaColors.accentCyan.withValues(alpha: 0.18)
              : (isDark
                  ? Colors.white.withValues(alpha: 0.05)
                  : Colors.black.withValues(alpha: 0.04)),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: selected
                ? LuminaColors.accentCyan.withValues(alpha: 0.6)
                : Colors.transparent,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 13,
              color: selected
                  ? LuminaColors.accentCyan
                  : (isDark ? Colors.white60 : Colors.black54),
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected
                    ? LuminaColors.accentCyan
                    : (isDark ? Colors.white70 : Colors.black87),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SegmentPill extends StatelessWidget {
  const _SegmentPill({
    required this.label,
    required this.active,
    required this.onTap,
    this.accent = LuminaColors.accentCyan,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return InkWell(
      borderRadius: BorderRadius.circular(7),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: active
              ? accent.withValues(alpha: 0.18)
              : (isDark
                  ? Colors.white.withValues(alpha: 0.05)
                  : Colors.black.withValues(alpha: 0.04)),
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: active ? accent.withValues(alpha: 0.55) : Colors.transparent,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
            color: active
                ? accent
                : (isDark ? Colors.white70 : Colors.black54),
          ),
        ),
      ),
    );
  }
}

class _MiniBadge extends StatelessWidget {
  const _MiniBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 9.5,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

class _CompactSwitchRow extends StatelessWidget {
  const _CompactSwitchRow({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                color: isDark ? Colors.white70 : Colors.black87,
              ),
            ),
          ),
          LuminaStudioSwitch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}

class _GainSliderRow extends StatelessWidget {
  const _GainSliderRow({
    required this.label,
    required this.valueDb,
    required this.onChanged,
  });

  final String label;
  final double valueDb;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final sign = valueDb >= 0 ? '+' : '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                color: isDark ? Colors.white70 : Colors.black87,
              ),
            ),
            const Spacer(),
            Text(
              '$sign${valueDb.toStringAsFixed(1)} dB',
              style: const TextStyle(
                fontSize: 11,
                fontFamily: 'Consolas',
                color: LuminaColors.accentCyan,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 2.5,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
            activeTrackColor: LuminaColors.accentCyan,
            thumbColor: LuminaColors.accentCyan,
          ),
          child: Slider(
            value: valueDb.clamp(-18.0, 12.0),
            min: -18.0,
            max: 12.0,
            divisions: 60,
            onChanged: onChanged,
          ),
        ),
      ],
    );
  }
}
