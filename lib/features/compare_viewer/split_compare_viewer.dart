import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui';
import 'package:material_ui/material_ui.dart';
import '../../core/models/media_models.dart';
import '../../core/services/window_bridge.dart';
import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/hud_language.dart';
import '../../core/widgets/lumina_feedback.dart';
import 'synced_video_compare.dart';
import 'video_player_controls.dart';

/// 120Hz Interactive Split-Screen Before/After Comparator with
/// wheel/pinch zoom (1x..8x), real Vulkan AI preview comparison (images & video keyframes),
/// corner labels, and GLSL Neural Scanline shader during inference.
class SplitCompareViewer extends StatefulWidget {
  const SplitCompareViewer({
    super.key,
    required this.selectedTask,
    required this.settings,
    required this.estimate,
    required this.onPickFiles,
    this.previewBeforePath,
    this.previewAfterPath,
    this.aiTelemetryLabel,
    this.previewBadge,
    this.isPreviewRunning = false,
    this.onRunAiPreview,
    this.onCancelAiPreview,
    this.detailView = false,
    this.onRegion,
    this.regionSize,
    this.videoPosterBeforePath,
    this.videoPosterAfterPath,
    this.videoSeekFraction = 0.15,
    this.onVideoSeekFractionChanged,
    this.onVideoPositionSynced,
    this.onOpenVideoExternal,
    this.batchIndex = 0,
    this.batchTotal = 0,
    this.elapsedSeconds = 0,
  });

  final QueueTaskItem? selectedTask;
  final EnhancementSettings settings;
  final SingleEstimateView? estimate;
  final VoidCallback onPickFiles;
  final String? previewBeforePath;
  final String? previewAfterPath;
  final String? aiTelemetryLabel;
  final String? previewBadge;
  final bool isPreviewRunning;
  final VoidCallback? onRunAiPreview;
  final VoidCallback? onCancelAiPreview;
  final ValueChanged<Offset?>? onRegion;
  final bool detailView;
  final Size? regionSize;
  final String? videoPosterBeforePath;
  final String? videoPosterAfterPath;
  final double videoSeekFraction;
  final ValueChanged<double>? onVideoSeekFractionChanged;
  final ValueChanged<double>? onVideoPositionSynced;
  final ValueChanged<String>? onOpenVideoExternal;
  final int batchIndex;
  final int batchTotal;
  final int elapsedSeconds;

  @override
  State<SplitCompareViewer> createState() => SplitCompareViewerState();
}

class SplitCompareViewerState extends State<SplitCompareViewer>
    with SingleTickerProviderStateMixin {
  Size _viewport = Size.zero;

  /// Dedicated 120Hz split-divider state so dragging only repaints the clip
  /// rect and divider handle — zero full-viewer rebuilds, zero lag.
  final ValueNotifier<double> _splitNotifier = ValueNotifier<double>(0.5);
  final TransformationController _zoomController = TransformationController();
  late final AnimationController _scanController;
  FragmentProgram? _scanProgram;

  SyncedVideoCompareController? _videoController;
  String? _videoMediaKey;
  double _lastVideoVolume = 75.0;
  bool _isFullscreenOpen = false;
  bool _forceVideoPlayback = false;
  bool _sideBySide = false;
  bool _dividerDragging = false;
  bool _zoomed1to1 = false;
  Offset _lastDoubleTapLocal = Offset.zero;

  // Quick horizontal canvas drag when fitted (1.0x) moves the split smoothly
  // without fighting InteractiveViewer pan when zoomed in.
  int? _canvasPointer;
  Offset? _canvasDownPos;
  bool _canvasDraggingSplit = false;

  double get _splitFraction => _splitNotifier.value;
  double? _prePeekSplit;

  /// Keyboard shortcut (`0`): fit image/video to viewport.
  void resetToFit() => _resetZoom();

  /// Keyboard shortcut (`1`): zoom to 1:1 native pixel scale.
  void zoomTo1to1() {
    final task = widget.selectedTask;
    if (task == null) return;
    _zoomTo(_targetScaleFor1to1(task));
  }

  /// Keyboard shortcut (`Space`): play/pause inline video compare, or toggle
  /// full original image peek when comparing images.
  void toggleSpaceAction() {
    final vc = _videoController;
    if (vc != null && widget.selectedTask?.media.kind == MediaKind.video) {
      vc.togglePlayPause();
      return;
    }
    if (_prePeekSplit != null) {
      _splitNotifier.value = _prePeekSplit!;
      _prePeekSplit = null;
    } else {
      _prePeekSplit = _splitNotifier.value;
      _splitNotifier.value = 0.99;
    }
  }

  /// Pauses inline video compare playback cleanly (e.g. when switching to Audio Studio).
  void pauseVideoPlayback() {
    final vc = _videoController;
    if (vc != null && (vc.primaryPlaying || vc.secondaryPlaying)) {
      vc.pause();
    }
  }

  double _targetScaleFor1to1(QueueTaskItem task) {
    if (_viewport.isEmpty) return 2.5;
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    final rawW = widget.regionSize?.width ??
        (widget.estimate?.targetWidth ??
                task.media.width * widget.settings.upscaleFactor.value)
            .toDouble();
    final rawH = widget.regionSize?.height ??
        (widget.estimate?.targetHeight ??
                task.media.height * widget.settings.upscaleFactor.value)
            .toDouble();
    final imgW = rawW > 0 ? rawW : task.media.width.toDouble();
    final imgH = rawH > 0 ? rawH : task.media.height.toDouble();
    if (imgW <= 0 || imgH <= 0) return 2.5;

    final fit = applyBoxFit(BoxFit.contain, Size(imgW, imgH), _viewport).destination;
    if (fit.width <= 0 || fit.height <= 0) return 2.5;

    final logicalNativeW = imgW / dpr;
    final nativeZoom = logicalNativeW / fit.width;
    // Always provide a meaningful crisp zoom-in even for small low-res images
    // whose native pixel size already fits inside the viewport.
    return nativeZoom.clamp(2.0, 8.0);
  }

  void _zoomTo(double targetScale, {Offset? focalViewport}) {
    if (_viewport.isEmpty) return;
    final s = targetScale.clamp(1.0, 12.0);
    if (s <= 1.01) {
      _resetZoom();
      return;
    }
    final focal = focalViewport ?? _viewport.center(Offset.zero);
    final scenePoint = _zoomController.toScene(focal);
    final tx = (focal.dx - scenePoint.dx * s)
        .clamp(_viewport.width * (1.0 - s), 0.0);
    final ty = (focal.dy - scenePoint.dy * s)
        .clamp(_viewport.height * (1.0 - s), 0.0);
    _zoomController.value = Matrix4.identity()
      ..translateByDouble(tx, ty, 0.0, 1.0)
      ..scaleByDouble(s, s, 1.0, 1.0);
    if (!_zoomed1to1) {
      setState(() => _zoomed1to1 = true);
    }
  }

  void _toggleOneToOne(QueueTaskItem task, {Offset? focalViewport}) {
    if (widget.detailView) {
      widget.onRegion?.call(null);
      _resetZoom();
      return;
    }
    final currentScale = _zoomController.value.getMaxScaleOnAxis();
    if (currentScale > 1.15) {
      _resetZoom();
      return;
    }
    _zoomTo(_targetScaleFor1to1(task), focalViewport: focalViewport);
  }

  void _inspect(Offset position) {
    final task = widget.selectedTask;
    if (task == null || _viewport.isEmpty) return;
    final media = task.media;
    final image = Size(media.width.toDouble(), media.height.toDouble());
    final fit = applyBoxFit(BoxFit.contain, image, _viewport).destination;
    final rect = Alignment.center.inscribe(fit, Offset.zero & _viewport);
    if (rect.isEmpty) return;
    final point = _zoomController.toScene(position);
    widget.onRegion?.call(Offset(
      ((point.dx - rect.left) / rect.width).clamp(0.0, 1.0),
      ((point.dy - rect.top) / rect.height).clamp(0.0, 1.0),
    ));
  }

  void _onZoomChanged() {
    final zoomed = _zoomController.value.getMaxScaleOnAxis() > 1.15;
    if (zoomed != _zoomed1to1 && mounted) {
      setState(() => _zoomed1to1 = zoomed);
    }
  }

  @override
  void initState() {
    super.initState();
    _zoomController.addListener(_onZoomChanged);
    _scanController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 3),
    );
    _syncScanAnimation();
    _loadScanShader();
    _syncVideoController();
  }

  void _syncScanAnimation() {
    final running =
        widget.isPreviewRunning ||
        widget.selectedTask?.status == JobStatus.running;
    if (running && !_scanController.isAnimating) {
      _scanController.repeat();
    } else if (!running && _scanController.isAnimating) {
      _scanController.stop();
    }
  }

  String? _completedVideoOutput(QueueTaskItem? task) {
    if (task == null ||
        task.media.kind != MediaKind.video ||
        task.status != JobStatus.completed ||
        task.outputPath == null) {
      return null;
    }
    return File(task.outputPath!).existsSync() ? task.outputPath! : null;
  }

  bool _shouldUseLiveVideo() {
    final task = widget.selectedTask;
    if (task == null || task.media.kind != MediaKind.video) return false;
    final running = widget.isPreviewRunning || task.status == JobStatus.running;
    if (running || widget.detailView) return false;
    if (task.media.path.isEmpty || !File(task.media.path).existsSync()) {
      return false;
    }
    final completedOut = _completedVideoOutput(task);
    if (completedOut != null) return true;
    final hasStaticPreview =
        widget.previewAfterPath != null &&
        File(widget.previewAfterPath!).existsSync();
    return !hasStaticPreview || _forceVideoPlayback;
  }

  String? _computeVideoMediaKey() {
    if (!_shouldUseLiveVideo()) return null;
    final task = widget.selectedTask!;
    final beforePath = task.media.path;
    final afterPath = _completedVideoOutput(task);
    final afterStamp = afterPath != null
        ? File(afterPath).lastModifiedSync().millisecondsSinceEpoch
        : 0;
    return '${task.id}|$beforePath|${afterPath ?? ""}|$afterStamp';
  }

  void _onVideoControllerChanged() {
    final ctrl = _videoController;
    if (ctrl == null || !mounted) return;
    _lastVideoVolume = ctrl.volume;
  }

  void _onVideoSplitChanged() {
    final ctrl = _videoController;
    if (ctrl == null || !mounted) return;
    if ((ctrl.splitFraction - _splitNotifier.value).abs() >= 0.0002) {
      _splitNotifier.value = ctrl.splitFraction;
    }
  }

  void _disposeVideoController() {
    final ctrl = _videoController;
    if (ctrl == null) return;
    _lastVideoVolume = ctrl.volume;
    _splitNotifier.value = ctrl.splitFraction;
    ctrl.removeListener(_onVideoControllerChanged);
    ctrl.splitNotifier.removeListener(_onVideoSplitChanged);
    _videoController = null;
    _videoMediaKey = null;
    ctrl.dispose();
  }

  void _syncVideoController() {
    final nextKey = _computeVideoMediaKey();
    if (nextKey == _videoMediaKey) return;
    _disposeVideoController();
    if (nextKey == null) return;

    final task = widget.selectedTask!;
    final afterPath = _completedVideoOutput(task);
    final ctrl = SyncedVideoCompareController(
      beforePath: task.media.path,
      afterPath: afterPath,
      initialSplitFraction: _splitFraction,
      initialVolume: _lastVideoVolume,
      onPositionSettled: widget.onVideoPositionSynced,
    );
    ctrl.addListener(_onVideoControllerChanged);
    ctrl.splitNotifier.addListener(_onVideoSplitChanged);
    _videoController = ctrl;
    _videoMediaKey = nextKey;
    final initFrac = afterPath != null ? 0.0 : widget.videoSeekFraction;
    // Defer libmpv/D3D11 player initialization to post-frame so the newly
    // imported item paints in the queue immediately on Frame 0 with zero hitch.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !identical(_videoController, ctrl)) return;
      ctrl.initialize(initialFraction: initFrac);
    });
  }

  void _setSplitFraction(double value) {
    final clamped = value.clamp(0.0, 1.0);
    if (_videoController != null) {
      _videoController!.setSplitFraction(clamped);
    }
    if ((clamped - _splitNotifier.value).abs() >= 0.0002) {
      _splitNotifier.value = clamped;
    }
  }

  Future<void> _openFullscreenVideo(QueueTaskItem task) async {
    final ctrl = _videoController;
    if (ctrl == null || _isFullscreenOpen || ctrl.failed) return;

    final targetW =
        widget.estimate?.targetWidth ??
        task.media.width * widget.settings.upscaleFactor.value;
    final targetH =
        widget.estimate?.targetHeight ??
        task.media.height * widget.settings.upscaleFactor.value;
    final resText = '${task.media.width}×${task.media.height} → $targetW×$targetH';
    final fpsText = task.media.fps != null
        ? '${task.media.fps!.toStringAsFixed(2)} → ${widget.settings.outputFps(task.media.fps!).toStringAsFixed(2)} fps'
        : null;
    final beforeLabel = context.hud(
      '原片 · ${task.media.width}×${task.media.height}',
      'Source · ${task.media.width}×${task.media.height}',
    );
    final afterLabel = context.hud('AI成品 · 同步对比', 'Result · Synced');

    setState(() => _isFullscreenOpen = true);
    try {
      await Navigator.of(context, rootNavigator: true).push<void>(
        PageRouteBuilder<void>(
          opaque: true,
          transitionDuration: const Duration(milliseconds: 140),
          reverseTransitionDuration: const Duration(milliseconds: 120),
          pageBuilder: (_, _, _) => FullscreenVideoComparePage(
            controller: ctrl,
            title: task.media.fileName,
            resolutionText: resText,
            fpsText: fpsText,
            beforeCornerLabel: beforeLabel,
            afterCornerLabel: afterLabel,
          ),
          transitionsBuilder: (_, anim, _, child) =>
              FadeTransition(opacity: anim, child: child),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _isFullscreenOpen = false);
        _splitNotifier.value = ctrl.splitFraction;
      }
    }
  }

  @override
  void didUpdateWidget(covariant SplitCompareViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.detailView != widget.detailView ||
        oldWidget.selectedTask?.id != widget.selectedTask?.id) {
      _resetZoom();
    }
    if (oldWidget.selectedTask?.id != widget.selectedTask?.id) {
      _forceVideoPlayback = false;
    } else if (widget.previewAfterPath != oldWidget.previewAfterPath &&
        widget.previewAfterPath != null) {
      _forceVideoPlayback = false;
    }
    _syncScanAnimation();
    _syncVideoController();
  }

  Future<void> _loadScanShader() async {
    try {
      final p = await FragmentProgram.fromAsset('shaders/ai_scanline.frag');
      if (mounted) setState(() => _scanProgram = p);
    } catch (_) {}
  }

  @override
  void dispose() {
    _zoomController.removeListener(_onZoomChanged);
    _disposeVideoController();
    _splitNotifier.dispose();
    _scanController.dispose();
    _zoomController.dispose();
    super.dispose();
  }

  void _resetZoom() {
    _zoomController.value = Matrix4.identity();
    if (_zoomed1to1 && mounted) {
      setState(() => _zoomed1to1 = false);
    }
  }

  static String _formatVideoTimestamp(double secs) {
    final s = secs.isFinite && secs > 0 ? secs.round() : 0;
    final m = s ~/ 60;
    final r = s % 60;
    return '${m.toString().padLeft(2, '0')}:${r.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final task = widget.selectedTask;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    if (task == null) {
      return GlassPanel(
        borderRadius: 22,
        child: Stack(
          fit: StackFit.expand,
          children: [
            CustomPaint(
              painter: _SubtleGridPainter(
                color: (isDark ? Colors.white : Colors.black).withValues(
                  alpha: 0.035,
                ),
              ),
            ),
            Center(
              child: InkWell(
                onTap: widget.onPickFiles,
                borderRadius: BorderRadius.circular(24),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 240),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 42,
                    vertical: 44,
                  ),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(
                      color: LuminaColors.accentCyan.withValues(alpha: 0.42),
                      width: 1.5,
                    ),
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        LuminaColors.accentCyan.withValues(alpha: 0.09),
                        LuminaColors.accentViolet.withValues(alpha: 0.08),
                      ],
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 72,
                        height: 72,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: LuminaColors.primaryGradient,
                          boxShadow: [
                            BoxShadow(
                              color: LuminaColors.accentCyan.withValues(
                                alpha: 0.42,
                              ),
                              blurRadius: 28,
                            ),
                          ],
                        ),
                        child: const Icon(
                          Icons.auto_awesome_rounded,
                          color: Colors.white,
                          size: 34,
                        ),
                      ),
                      const SizedBox(height: 20),
                      Text(
                        context.hud('点击导入图片或视频，开启 Vulkan AI 实时对比', 'Import a photo or video to preview'),
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        context.hud('支持 PNG / JPG / WebP / MP4 / MKV / MOV · 即刻解析规模、码率、帧率与空间占用', 'PNG / JPG / WebP / MP4 / MKV / MOV'),
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: isDark ? Colors.white60 : Colors.black54,
                        ),
                      ),
                      const SizedBox(height: 18),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        alignment: WrapAlignment.center,
                        children: [
                          const _FeatureChip(
                            icon: Icons.bolt_rounded,
                            label: 'Real-ESRGAN Vulkan GPU',
                          ),
                          _FeatureChip(
                            icon: Icons.animation_rounded,
                            label: context.hud('RIFE x2 / x3 / x4 任意倍率', 'RIFE interpolation'),
                          ),
                          _FeatureChip(
                            icon: Icons.memory_rounded,
                            label: context.hud('零临时帧流式管道', 'Direct streaming'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }

    final isRunning =
        widget.isPreviewRunning || task.status == JobStatus.running;
    final isVideo = task.media.kind == MediaKind.video;
    final completedVideoOut = _completedVideoOutput(task);
    final finishedImage = !widget.detailView &&
        task.status == JobStatus.completed &&
        !isVideo &&
        task.outputPath != null &&
        File(task.outputPath!).existsSync();
    final finishedVideo = !widget.detailView &&
        completedVideoOut != null &&
        widget.videoPosterAfterPath != null &&
        File(widget.videoPosterAfterPath!).existsSync();
    final finished = finishedImage || completedVideoOut != null;
    final hasStaticAiPreview = !finished &&
        widget.previewAfterPath != null &&
        File(widget.previewAfterPath!).existsSync();
    final videoCtrl = _videoController;
    final liveVideoActive =
        isVideo &&
        !isRunning &&
        !widget.detailView &&
        videoCtrl != null &&
        !videoCtrl.failed;
    final isDualLiveVideo = liveVideoActive && videoCtrl.isDual;
    final sourceImage = widget.videoPosterBeforePath ?? task.media.path;
    final beforeImgPath = finishedImage
        ? sourceImage
        : (widget.previewBeforePath ??
            (isVideo ? widget.videoPosterBeforePath : sourceImage));
    final afterImgPath = finishedImage
        ? (widget.videoPosterAfterPath ?? task.outputPath)
        : (finishedVideo
            ? widget.videoPosterAfterPath
            : widget.previewAfterPath);
    final badge = finished
        ? context.hud('成品预览', 'Output')
        : (widget.previewBadge ?? context.hud('增强预览', 'Preview'));
    final hasRealAiOutput =
        isDualLiveVideo ||
        (afterImgPath != null && File(afterImgPath).existsSync());
    final showSplitSnapControls = !liveVideoActive || isDualLiveVideo;

    Widget buildTopToolbar() {
      return Positioned(
        top: 12,
        left: 12,
        right: 12,
        child: Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _FloatingPill(
                  icon: Icons.photo_size_select_large_rounded,
                  text:
                      '${task.media.width}×${task.media.height} → ${widget.estimate?.targetWidth ?? task.media.width * widget.settings.upscaleFactor.value}×${widget.estimate?.targetHeight ?? task.media.height * widget.settings.upscaleFactor.value}',
                ),
                if (task.media.kind == MediaKind.video &&
                    task.media.fps != null)
                  _FloatingPill(
                    icon: Icons.speed_rounded,
                    text:
                        '${task.media.fps!.toStringAsFixed(2)} → ${widget.settings.outputFps(task.media.fps!).toStringAsFixed(2)} fps',
                  ),
                if (!finished && widget.aiTelemetryLabel != null)
                  _FloatingPill(
                    icon: Icons.bolt_rounded,
                    text: widget.aiTelemetryLabel!,
                    accent: LuminaColors.safeGreen,
                  ),
              ],
            ),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (widget.isPreviewRunning && widget.onCancelAiPreview != null)
                  Tooltip(
                    message: context.hud(
                      '立即取消本次实时 AI 对比推理',
                      'Cancel live AI preview immediately',
                    ),
                    child: InkWell(
                      onTap: widget.onCancelAiPreview,
                      borderRadius: BorderRadius.circular(99),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFDC2626),
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.close_rounded,
                              size: 13.5,
                              color: Colors.white,
                            ),
                            const SizedBox(width: 4),
                            UiText(
                              context.hud('取消对比', 'Cancel'),
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                else if (widget.onRunAiPreview != null && !hasRealAiOutput)
                  InkWell(
                    onTap: () {
                      if (videoCtrl != null) {
                        widget.onVideoPositionSynced?.call(
                          videoCtrl.seekFraction,
                        );
                      }
                      widget.onRunAiPreview!();
                    },
                    borderRadius: BorderRadius.circular(99),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        gradient: LuminaColors.primaryGradient,
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.bolt_rounded,
                            size: 13,
                            color: Colors.white,
                          ),
                          const SizedBox(width: 4),
                          UiText(
                            context.hud('生成 AI 对比', 'Preview'),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                else if (hasStaticAiPreview &&
                    !finished &&
                    widget.onCancelAiPreview != null)
                  Tooltip(
                    message: context.hud(
                      '关闭当前 AI 对比预览，恢复原图',
                      'Close AI preview and return to source',
                    ),
                    child: _QuickSnapBtn(
                      label: context.hud('关闭对比', 'Close preview'),
                      onTap: widget.onCancelAiPreview!,
                    ),
                  ),
                if (isVideo &&
                    !isRunning &&
                    !widget.detailView &&
                    completedVideoOut == null &&
                    hasStaticAiPreview &&
                    File(task.media.path).existsSync())
                  _QuickSnapBtn(
                    label: liveVideoActive
                        ? context.hud('AI 帧对比', 'AI frame')
                        : context.hud('视频播放', 'Video'),
                    onTap: () {
                      setState(() => _forceVideoPlayback = !_forceVideoPlayback);
                      _syncVideoController();
                    },
                  ),
                if (showSplitSnapControls) ...[
                  Tooltip(
                    message: context.hud(
                      _sideBySide
                          ? '切回卷帘对比模式'
                          : '切换为左右并排同步缩放对比（两侧联动平移与缩放）',
                      _sideBySide
                          ? 'Switch back to Split Curtain view'
                          : 'Switch to Side-by-Side synced pan & zoom compare',
                    ),
                    child: _QuickSnapBtn(
                      label: _sideBySide
                          ? context.hud('卷帘', 'Split')
                          : context.hud('并排', 'Side'),
                      active: _sideBySide,
                      onTap: () => setState(() => _sideBySide = !_sideBySide),
                    ),
                  ),
                  if (!_sideBySide) ...[
                    _QuickSnapBtn(
                      label: isVideo
                          ? context.hud('原片', 'Source')
                          : context.hud('原图', 'Source'),
                      onTap: () => _setSplitFraction(1.0),
                    ),
                    _QuickSnapBtn(
                      label: '50/50',
                      onTap: () => _setSplitFraction(0.5),
                    ),
                    _QuickSnapBtn(
                      label: context.hud('AI成品', 'Result'),
                      onTap: () => _setSplitFraction(0.0),
                    ),
                  ],
                ],
                if (finishedImage && Platform.isWindows && task.outputPath != null)
                  Tooltip(
                    message: context.hud(
                      '一键复制高清成品图到剪贴板（可直接 Ctrl+V 粘贴发送）',
                      'Copy upscaled image to clipboard',
                    ),
                    child: _QuickSnapBtn(
                      label: context.hud('复制成品', 'Copy'),
                      onTap: () async {
                        final ok = await WindowsWindowBridge
                            .copyImageFileToClipboard(task.outputPath!);
                        if (!context.mounted) return;
                        LuminaToast.show(
                          context,
                          ok
                              ? context.hud(
                                  '已复制成品图到剪贴板，可直接 Ctrl+V 粘贴发送',
                                  'Copied upscaled image to clipboard',
                                )
                              : context.hud(
                                  '复制图片到剪贴板失败',
                                  'Failed to copy image to clipboard',
                                ),
                          tone: ok
                              ? LuminaToastTone.success
                              : LuminaToastTone.error,
                          icon: ok
                              ? Icons.content_copy_rounded
                              : Icons.error_outline_rounded,
                        );
                      },
                    ),
                  ),
                Tooltip(
                  message: context.hud(
                    _zoomed1to1 || widget.detailView
                        ? '恢复全图适应窗口（也可双击画面切换）'
                        : '一键放大到 1:1 像素细节（可自由拖动画面，滚轮缩放，双击切换）',
                    _zoomed1to1 || widget.detailView
                        ? 'Fit full image to window (or double-click canvas)'
                        : 'Zoom to 1:1 pixel detail (drag to pan, scroll to zoom, double-click to toggle)',
                  ),
                  child: _QuickSnapBtn(
                    label: (_zoomed1to1 || widget.detailView)
                        ? context.hud('适应', 'Fit')
                        : '1:1',
                    active: _zoomed1to1 || widget.detailView,
                    onTap: () => _toggleOneToOne(task),
                  ),
                ),
                if (widget.onRegion != null &&
                    !finishedImage &&
                    !isDualLiveVideo &&
                    (math.max(task.media.width, task.media.height) > 960 ||
                        widget.detailView))
                  Tooltip(
                    message: context.hud(
                      widget.detailView
                          ? '退出局部原分辨率推理，回到整图预览'
                          : '对当前画面中心执行原分辨率局部 AI 精细对比（长按画面任意点也可定位）',
                      widget.detailView
                          ? 'Exit native-res crop preview'
                          : 'Run native-resolution AI crop preview on center (or long-press any point)',
                    ),
                    child: _QuickSnapBtn(
                      label: widget.detailView
                          ? context.hud('退局部', 'Full')
                          : context.hud('局部精算', 'HQ Crop'),
                      active: widget.detailView,
                      onTap: () {
                        if (widget.detailView) {
                          widget.onRegion!(null);
                        } else {
                          if (videoCtrl != null) {
                            widget.onVideoPositionSynced?.call(
                              videoCtrl.seekFraction,
                            );
                          }
                          _inspect(_viewport.center(Offset.zero));
                        }
                      },
                    ),
                  ),
                IconButton.filledTonal(
                  tooltip: context.hud('重置缩放', 'Reset zoom'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () {
                    if (widget.detailView) widget.onRegion?.call(null);
                    _resetZoom();
                  },
                  icon: const Icon(Icons.fit_screen_rounded, size: 17),
                ),
              ],
            ),
          ],
        ),
      );
    }

    if (liveVideoActive) {
      return GlassPanel(
        padding: EdgeInsets.zero,
        borderRadius: 22,
        child: ListenableBuilder(
          listenable: videoCtrl,
          builder: (context, _) {
            return Column(
              children: [
                Expanded(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      CustomPaint(
                        painter: _SubtleGridPainter(
                          color: (isDark ? Colors.white : Colors.black)
                              .withValues(alpha: 0.03),
                        ),
                      ),
                      if (_isFullscreenOpen)
                        Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 10,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.55),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.14),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.fullscreen_rounded,
                                  size: 18,
                                  color: LuminaColors.accentCyan,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  context.hud(
                                    '全屏对比播放中…',
                                    'Playing in fullscreen…',
                                  ),
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      else
                        SyncedVideoStage(
                          controller: videoCtrl,
                          zoomController: _zoomController,
                          onViewportSize: (s) => _viewport = s,
                          onSingleTap: videoCtrl.togglePlayPause,
                          onDoubleTap: () => _openFullscreenVideo(task),
                          onLongPressInspect:
                              widget.detailView ||
                                  widget.isPreviewRunning ||
                                  widget.onRegion == null
                              ? null
                              : _inspect,
                          loadingOverlay: beforeImgPath != null &&
                                  File(beforeImgPath).existsSync()
                              ? Image.file(
                                  File(beforeImgPath),
                                  fit: BoxFit.contain,
                                  gaplessPlayback: true,
                                )
                              : null,
                        ),
                      buildTopToolbar(),
                      Positioned(
                        left: 14,
                        bottom: 12,
                        child: IgnorePointer(
                          child: _CornerTag(
                            text: context.hud(
                              '原片 · ${task.media.width}×${task.media.height}',
                              'Source · ${task.media.width}×${task.media.height}',
                            ),
                            color: Colors.white70,
                          ),
                        ),
                      ),
                      if (isDualLiveVideo)
                        Positioned(
                          right: 14,
                          bottom: 12,
                          child: IgnorePointer(
                            child: _CornerTag(
                              text: context.hud(
                                'AI成品 · 同步对比',
                                'Result · Synced',
                              ),
                              color: LuminaColors.safeGreen,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                LuminaVideoControlBar(
                  positionMs: videoCtrl.positionMs,
                  durationMs: videoCtrl.durationMs,
                  playing: videoCtrl.isPlaying,
                  volume: videoCtrl.volume,
                  fullscreen: _isFullscreenOpen,
                  enabled: videoCtrl.ready && !videoCtrl.failed,
                  isDualSynced: isDualLiveVideo,
                  compact: true,
                  onTogglePlay: videoCtrl.togglePlayPause,
                  onSeekChanged: videoCtrl.updateDragMs,
                  onSeekEnd: videoCtrl.endDragMs,
                  onVolumeChanged: videoCtrl.setVolume,
                  onToggleMute: videoCtrl.toggleMute,
                  onToggleFullscreen: () => _openFullscreenVideo(task),
                ),
              ],
            );
          },
        ),
      );
    }

    return GlassPanel(
      padding: EdgeInsets.zero,
      borderRadius: 22,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Darkroom subtle checkerboard backdrop
          CustomPaint(
            painter: _SubtleGridPainter(
              color: (isDark ? Colors.white : Colors.black).withValues(
                alpha: 0.03,
              ),
            ),
          ),

          // Interactive zoomable before/after viewport with viewport-space split
          // clipping (split edge stays locked 1:1 to divider at ANY zoom/pan!)
          // and zero-deadzone 120Hz divider handle above InteractiveViewer.
          LayoutBuilder(
            builder: (context, constraints) {
              _viewport = constraints.biggest;
              final width = constraints.maxWidth;
              final height = constraints.maxHeight;

              final enhancedCanvas = _buildMediaCanvas(
                task,
                imagePath: hasRealAiOutput ? afterImgPath : beforeImgPath,
                isEnhancedSide: true,
                hasRealAi: hasRealAiOutput,
                label: isVideo
                    ? context.hud('正在提取视频预览画面…', 'Extracting frame…')
                    : context.hud('正在加载画面…', 'Loading…'),
              );
              final originalCanvas = _buildMediaCanvas(
                task,
                imagePath: beforeImgPath,
                isEnhancedSide: false,
                hasRealAi: false,
                label: isVideo
                    ? context.hud('正在提取视频预览画面…', 'Extracting frame…')
                    : context.hud('正在加载画面…', 'Loading…'),
              );

              if (_sideBySide && showSplitSnapControls) {
                Widget syncedPane(Widget canvas) => GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onDoubleTapDown: (d) =>
                          _lastDoubleTapLocal = d.localPosition,
                      onDoubleTap: () => _toggleOneToOne(
                        task,
                        focalViewport: _lastDoubleTapLocal,
                      ),
                      child: InteractiveViewer(
                        transformationController: _zoomController,
                        panEnabled: true,
                        scaleEnabled: true,
                        minScale: 1.0,
                        maxScale: 12.0,
                        scaleFactor: 260.0,
                        child: canvas,
                      ),
                    );
                return Row(
                  children: [
                    Expanded(child: ClipRect(child: syncedPane(originalCanvas))),
                    Container(
                      width: 2,
                      color: LuminaColors.accentCyan.withValues(alpha: 0.45),
                    ),
                    Expanded(child: ClipRect(child: syncedPane(enhancedCanvas))),
                  ],
                );
              }

              return Stack(
                fit: StackFit.expand,
                children: [
                  // Base layer: pan/zoom (mouse drag pans freely when zoomed in;
                  // double-click toggles 1:1 right at the cursor; horizontal drag
                  // while fitted at 1x also slides the split smoothly).
                  AnimatedBuilder(
                    animation: _zoomController,
                    builder: (context, child) {
                      final zoomedIn =
                          _zoomController.value.getMaxScaleOnAxis() > 1.03;
                      return MouseRegion(
                        cursor: _dividerDragging
                            ? SystemMouseCursors.resizeLeftRight
                            : (zoomedIn
                                ? SystemMouseCursors.grab
                                : SystemMouseCursors.basic),
                        child: Listener(
                          onPointerDown: (e) {
                            if (zoomedIn) return;
                            _canvasPointer = e.pointer;
                            _canvasDownPos = e.localPosition;
                            _canvasDraggingSplit = false;
                          },
                          onPointerMove: (e) {
                            if (zoomedIn || e.pointer != _canvasPointer) return;
                            final down = _canvasDownPos;
                            if (down == null || width <= 0) return;
                            if (!_canvasDraggingSplit) {
                              final dx = (e.localPosition.dx - down.dx).abs();
                              final dy = (e.localPosition.dy - down.dy).abs();
                              if (dx > 4.0 && dx >= dy) {
                                _canvasDraggingSplit = true;
                              } else {
                                return;
                              }
                            }
                            _setSplitFraction(
                              (e.localPosition.dx / width).clamp(0.0, 1.0),
                            );
                          },
                          onPointerUp: (e) {
                            if (e.pointer == _canvasPointer) {
                              _canvasPointer = null;
                              _canvasDownPos = null;
                              _canvasDraggingSplit = false;
                            }
                          },
                          onPointerCancel: (e) {
                            if (e.pointer == _canvasPointer) {
                              _canvasPointer = null;
                              _canvasDownPos = null;
                              _canvasDraggingSplit = false;
                            }
                          },
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onDoubleTapDown: (d) =>
                                _lastDoubleTapLocal = d.localPosition,
                            onDoubleTap: () => _toggleOneToOne(
                              task,
                              focalViewport: _lastDoubleTapLocal,
                            ),
                            onLongPressStart:
                                widget.detailView ||
                                    widget.isPreviewRunning ||
                                    widget.onRegion == null
                                ? null
                                : (e) => _inspect(e.localPosition),
                            child: InteractiveViewer(
                              transformationController: _zoomController,
                              panEnabled: zoomedIn,
                              scaleEnabled: true,
                              minScale: 1.0,
                              maxScale: 12.0,
                              scaleFactor: 260.0,
                              child: child!,
                            ),
                          ),
                        ),
                      );
                    },
                    child: enhancedCanvas,
                  ),

                  // Top original layer clipped in VIEWPORT space with synchronized
                  // zoom transform so the split boundary matches the divider line
                  // pixel-for-pixel even at 8x zoom!
                  Positioned.fill(
                    child: IgnorePointer(
                      child: ValueListenableBuilder<double>(
                        valueListenable: _splitNotifier,
                        builder: (context, split, child) => ClipRect(
                          clipper: SplitLeftClipper(split),
                          child: child,
                        ),
                        child: AnimatedBuilder(
                          animation: _zoomController,
                          builder: (context, child) => Transform(
                            transform: _zoomController.value,
                            child: child,
                          ),
                          child: originalCanvas,
                        ),
                      ),
                    ),
                  ),

                  // Neural Scanline GLSL Shader overlay during active inference
                  if (isRunning && _scanProgram != null)
                    IgnorePointer(
                      child: AnimatedBuilder(
                        animation: _scanController,
                        builder: (context, _) {
                          return CustomPaint(
                            painter: _ScanlinePainter(
                              program: _scanProgram!,
                              progress: widget.isPreviewRunning
                                  ? 0.55
                                  : task.progress,
                              time: _scanController.value * 3.0,
                            ),
                          );
                        },
                      ),
                    ),

                  // Zero-deadzone 120Hz direct-follow split divider handle
                  SplitDividerOverlay(
                    splitNotifier: _splitNotifier,
                    viewportWidth: width,
                    viewportHeight: height,
                    onChanged: _setSplitFraction,
                    onDragStateChanged: (dragging) {
                      if (_dividerDragging != dragging && mounted) {
                        setState(() => _dividerDragging = dragging);
                      }
                    },
                  ),
                ],
              );
            },
          ),

          // Top floating before/after resolution & quick snap toolbar
          buildTopToolbar(),

          // Bottom corner Before / After badges
          if (!isRunning) ...[
            Positioned(
              left: 14,
              bottom: 12,
              child: IgnorePointer(
                child: _CornerTag(
                  text: context.hud('原图 · ${task.media.width}×${task.media.height}', 'Source · ${task.media.width}×${task.media.height}'),
                  color: Colors.white70,
                ),
              ),
            ),
            Positioned(
              right: 14,
              bottom: 12,
              child: IgnorePointer(
                child: _CornerTag(
                  text: hasRealAiOutput
                      ? context.hud('$badge · 已就绪', '$badge · Ready')
                      : context.hud('待推理 ${widget.settings.upscaleFactor.label}', 'Pending ${widget.settings.upscaleFactor.label}'),
                  color: hasRealAiOutput
                      ? LuminaColors.safeGreen
                      : LuminaColors.accentCyan,
                ),
              ),
            ),
            if (isVideo && widget.onVideoSeekFractionChanged != null)
              Positioned(
                left: 12,
                right: 12,
                bottom: 10,
                child: LayoutBuilder(
                  builder: (context, c) {
                    final compact = c.maxWidth < 520;
                    return Padding(
                      padding: compact
                          ? const EdgeInsets.only(bottom: 34)
                          : const EdgeInsets.symmetric(horizontal: 132),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 420),
                          child: GlassPanel(
                            enableBlur: true,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            borderRadius: 99,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.movie_filter_rounded,
                                  size: 13.5,
                                  color: LuminaColors.accentCyan,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  _formatVideoTimestamp(
                                    (task.media.durationSecs ?? 0.0) *
                                        widget.videoSeekFraction,
                                  ),
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontFamily: 'Consolas',
                                    fontWeight: FontWeight.w700,
                                    color:
                                        isDark ? Colors.white70 : Colors.black87,
                                  ),
                                ),
                                Expanded(
                                  child: SliderTheme(
                                    data: SliderTheme.of(context).copyWith(
                                      trackHeight: 2.5,
                                      thumbShape: const RoundSliderThumbShape(
                                        enabledThumbRadius: 5.5,
                                      ),
                                      overlayShape: const RoundSliderOverlayShape(
                                        overlayRadius: 11,
                                      ),
                                    ),
                                    child: Slider(
                                      value: widget.videoSeekFraction
                                          .clamp(0.0, 1.0),
                                      onChanged:
                                          widget.onVideoSeekFractionChanged,
                                    ),
                                  ),
                                ),
                                Text(
                                  _formatVideoTimestamp(
                                    task.media.durationSecs ?? 0.0,
                                  ),
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontFamily: 'Consolas',
                                    color:
                                        isDark ? Colors.white54 : Colors.black54,
                                  ),
                                ),
                                if (widget.onOpenVideoExternal != null) ...[
                                  const SizedBox(width: 6),
                                  InkWell(
                                    onTap: () => widget.onOpenVideoExternal!(
                                      (task.status == JobStatus.completed &&
                                              task.outputPath != null &&
                                              File(task.outputPath!).existsSync())
                                          ? task.outputPath!
                                          : task.media.path,
                                    ),
                                    borderRadius: BorderRadius.circular(99),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: LuminaColors.accentCyan
                                            .withValues(alpha: 0.16),
                                        borderRadius: BorderRadius.circular(99),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(
                                            Icons.play_arrow_rounded,
                                            size: 13,
                                            color: LuminaColors.accentCyan,
                                          ),
                                          const SizedBox(width: 2),
                                          UiText(
                                            (task.status ==
                                                        JobStatus.completed &&
                                                    task.outputPath != null &&
                                                    File(task.outputPath!)
                                                        .existsSync())
                                                ? context.hud('播放成品', 'Play result')
                                                : context.hud('播放原片', 'Play source'),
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
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],

          // Bottom live progress HUD overlay when running
          if (isRunning)
            Positioned(
              left: 16,
              right: 16,
              bottom: 14,
              child: _LiveProgressHud(
                task: task,
                settings: widget.settings,
                isPreviewRunning: widget.isPreviewRunning,
                onCancelPreview: widget.onCancelAiPreview,
                batchIndex: widget.batchIndex,
                batchTotal: widget.batchTotal,
                elapsedSeconds: widget.elapsedSeconds,
                isDark: isDark,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildMediaCanvas(
    QueueTaskItem task, {
    required String? imagePath,
    required bool isEnhancedSide,
    required bool hasRealAi,
    required String label,
  }) {
    if (imagePath != null && File(imagePath).existsSync()) {
      final baseProvider = FileImage(File(imagePath));
      final provider = widget.detailView
          ? baseProvider as ImageProvider
          : ResizeImage.resizeIfNeeded(1920, null, baseProvider);
      final image = Image(
        image: provider,
        key: ValueKey('${imagePath}_${File(imagePath).lastModifiedSync().millisecondsSinceEpoch}_${widget.detailView}'),
        fit: BoxFit.contain,
        gaplessPlayback: true,
        filterQuality: isEnhancedSide ? FilterQuality.high : FilterQuality.low,
      );
      final pixels = widget.regionSize;
      if (widget.detailView && pixels != null) {
        final size = pixels / MediaQuery.devicePixelRatioOf(context);
        return ClipRect(child: OverflowBox(
          minWidth: size.width, maxWidth: size.width,
          minHeight: size.height, maxHeight: size.height, child: image,
        ));
      }
      return image;
    }

    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: isEnhancedSide
              ? [const Color(0xFF10243C), const Color(0xFF1F163B)]
              : [const Color(0xFF121622), const Color(0xFF181D2E)],
        ),
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              task.media.kind == MediaKind.video
                  ? Icons.movie_filter_rounded
                  : Icons.image_rounded,
              size: 62,
              color: hasRealAi
                  ? LuminaColors.safeGreen
                  : (isEnhancedSide ? LuminaColors.accentCyan : Colors.white38),
            ),
            const SizedBox(height: 12),
            Text(
              task.media.fileName,
              style: const TextStyle(
                fontWeight: FontWeight.w700,
                fontSize: 15,
              ),
            ),
            const SizedBox(height: 6),
            UiText(
              label,
              style: TextStyle(
                color: isEnhancedSide ? LuminaColors.accentTeal : Colors.white54,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ScanlinePainter extends CustomPainter {
  _ScanlinePainter({
    required this.program,
    required this.progress,
    required this.time,
  });

  final FragmentProgram program;
  final double progress;
  final double time;

  @override
  void paint(Canvas canvas, Size size) {
    final shader = program.fragmentShader();
    shader.setFloat(0, size.width);
    shader.setFloat(1, size.height);
    shader.setFloat(2, progress);
    shader.setFloat(3, time);
    canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
  }

  @override
  bool shouldRepaint(covariant _ScanlinePainter old) =>
      old.progress != progress || old.time != time;
}

class _SubtleGridPainter extends CustomPainter {
  _SubtleGridPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.0;
    const step = 28.0;
    for (double x = 0; x < size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (double y = 0; y < size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _SubtleGridPainter oldDelegate) =>
      oldDelegate.color != color;
}

class _FloatingPill extends StatelessWidget {
  const _FloatingPill({
    required this.icon,
    required this.text,
    this.accent = LuminaColors.accentCyan,
  });

  final IconData icon;
  final String text;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.62),
        borderRadius: BorderRadius.circular(99),
        border: Border.all(color: accent.withValues(alpha: 0.32)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13.5, color: accent),
          const SizedBox(width: 6),
          UiText(
            text,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _QuickSnapBtn extends StatelessWidget {
  const _QuickSnapBtn({
    required this.label,
    required this.onTap,
    this.active = false,
  });
  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(99),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: active
              ? LuminaColors.accentCyan.withValues(alpha: 0.28)
              : Colors.black.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(
            color: active
                ? LuminaColors.accentCyan.withValues(alpha: 0.85)
                : Colors.white12,
          ),
        ),
        child: UiText(
          label,
          style: TextStyle(
            color: active ? const Color(0xFFDBEAFE) : Colors.white,
            fontSize: 11.5,
            fontWeight: active ? FontWeight.w700 : FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

class _CornerTag extends StatelessWidget {
  const _CornerTag({required this.text, required this.color});
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.62),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: UiText(
        text,
        style: TextStyle(
          color: color,
          fontSize: 11,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _FeatureChip extends StatelessWidget {
  const _FeatureChip({required this.icon, required this.label});
  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: isDark
            ? Colors.white.withValues(alpha: 0.06)
            : Colors.black.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(99),
        border: Border.all(color: isDark ? Colors.white12 : Colors.black12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: LuminaColors.accentTeal),
          const SizedBox(width: 5),
          UiText(
            label,
            style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

class _LiveProgressHud extends StatelessWidget {
  const _LiveProgressHud({
    required this.task,
    required this.settings,
    required this.isPreviewRunning,
    this.onCancelPreview,
    required this.batchIndex,
    required this.batchTotal,
    required this.elapsedSeconds,
    required this.isDark,
  });

  final QueueTaskItem task;
  final EnhancementSettings settings;
  final bool isPreviewRunning;
  final VoidCallback? onCancelPreview;
  final int batchIndex;
  final int batchTotal;
  final int elapsedSeconds;
  final bool isDark;

  static String _fmtClock(int secs) {
    final s = secs.clamp(0, 864000);
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final r = s % 60;
    if (h > 0) {
      return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${r.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${r.toString().padLeft(2, '0')}';
  }

  static String _fmtEta(int? secs) {
    if (secs == null) return '测速中…';
    if (secs < 0) return '收尾中…';
    if (secs == 0) return '即将完成';
    return _fmtClock(secs);
  }

  @override
  Widget build(BuildContext context) {
    final primaryText = isDark ? Colors.white : const Color(0xFF0F172A);
    final mutedText = isDark ? Colors.white60 : const Color(0xFF475569);
    final pillBg = isDark
        ? Colors.white.withValues(alpha: 0.08)
        : Colors.black.withValues(alpha: 0.055);
    final pillBorder = isDark
        ? Colors.white.withValues(alpha: 0.12)
        : Colors.black.withValues(alpha: 0.10);

    final isVideo = task.media.kind == MediaKind.video;
    final outW = task.media.width * settings.upscaleFactor.value;
    final outH = task.media.height * settings.upscaleFactor.value;
    final srcFps = task.media.fps;
    final outFps = srcFps != null ? settings.outputFps(srcFps) : null;

    final stageTitle = isPreviewRunning
        ? '实时推理对比：正在抽取关键帧并执行 ${settings.upscaleModelId} (${settings.upscaleFactor.label})…'
        : (task.activeStage.isNotEmpty
            ? task.activeStage
            : 'Vulkan GPU 推理处理中…');

    final transformText = isVideo && srcFps != null && outFps != null
        ? '${task.media.width}×${task.media.height}@${srcFps.round()} → $outW×$outH@${outFps.round()}'
        : '${task.media.width}×${task.media.height} → $outW×$outH';

    final frameCounter = isVideo
        ? (task.processedFrames > 0
            ? (task.totalFrames > 0
                ? (task.outputFrames > task.processedFrames
                    ? '源帧 ${task.processedFrames}/${task.totalFrames} · 已出 ${task.outputFrames} 帧'
                    : '进度 ${task.processedFrames}/${task.totalFrames} 帧')
                : '已处理 ${task.processedFrames} 源帧 · 输出 ${task.outputFrames} 帧')
            : (task.totalFrames > 0 ? '共约 ${task.totalFrames} 源帧' : '准备帧流…'))
        : '静态高清图像处理';

    final pctText = isPreviewRunning
        ? '推理中'
        : '${(task.progress.clamp(0.0, 1.0) * 100).toStringAsFixed(1)}%';

    return GlassPanel(
      enableBlur: true,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      borderRadius: 14,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Row 1: Current active pipeline stage + queue pill + live sliding-window FPS + ETA
          Row(
            children: [
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2.1,
                  color: LuminaColors.accentCyan,
                ),
              ),
              const SizedBox(width: 9),
              if (!isPreviewRunning && batchTotal > 1 && batchIndex > 0) ...[
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: LuminaColors.accentCyan.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: LuminaColors.accentCyan.withValues(alpha: 0.35),
                    ),
                  ),
                  child: UiText(
                    '队列 $batchIndex/$batchTotal',
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      fontFamily: 'Consolas',
                      color: LuminaColors.accentCyan,
                    ),
                  ),
                ),
                const SizedBox(width: 7),
              ],
              Expanded(
                child: UiText(
                  stageTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 12.5,
                    color: primaryText,
                  ),
                ),
              ),
              if (!isPreviewRunning && task.currentFps > 0.05) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                  decoration: BoxDecoration(
                    color: LuminaColors.safeGreen.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(
                      color: LuminaColors.safeGreen.withValues(alpha: 0.32),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      UiText(
                        '实时 ${task.currentFps.toStringAsFixed(1)} fps',
                        style: const TextStyle(
                          color: LuminaColors.safeGreen,
                          fontWeight: FontWeight.w700,
                          fontFamily: 'Consolas',
                          fontSize: 11.5,
                        ),
                      ),
                      if (task.averageFps > 0.05) ...[
                        UiText(
                          ' · 均 ${task.averageFps.toStringAsFixed(1)}',
                          style: TextStyle(
                            color: isDark ? Colors.white60 : const Color(0xFF334155),
                            fontWeight: FontWeight.w600,
                            fontFamily: 'Consolas',
                            fontSize: 10.5,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              if (isPreviewRunning && onCancelPreview != null) ...[
                const SizedBox(width: 8),
                InkWell(
                  onTap: onCancelPreview,
                  borderRadius: BorderRadius.circular(7),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3.5,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFDC2626).withValues(alpha: 0.90),
                      borderRadius: BorderRadius.circular(7),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.close_rounded,
                          size: 13,
                          color: Colors.white,
                        ),
                        const SizedBox(width: 3),
                        UiText(
                          context.hud('取消', 'Cancel'),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              if (!isPreviewRunning) ...[
                const SizedBox(width: 8),
                UiText(
                  '剩余 ${_fmtEta(task.etaSeconds)}',
                  style: TextStyle(
                    color: LuminaColors.accentCyan,
                    fontWeight: FontWeight.w700,
                    fontFamily: 'Consolas',
                    fontSize: 11.5,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 6),
          // Row 2: Active file, resolution/fps spec, live frame counts, engine tag
          Row(
            children: [
              Expanded(
                child: Text(
                  '${task.media.fileName}  ·  $transformText  ·  ${context.ui(frameCounter)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontFamily: 'Consolas',
                    color: mutedText,
                  ),
                ),
              ),
              if (!isPreviewRunning && task.engineTag.isNotEmpty) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 1.5),
                  decoration: BoxDecoration(
                    color: pillBg,
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: pillBorder),
                  ),
                  child: UiText(
                    task.engineTag,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: isDark ? Colors.white70 : const Color(0xFF334155),
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 7),
          // Row 3: Smooth progress bar + exact percentage + elapsed clock
          Row(
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: LinearProgressIndicator(
                    value: isPreviewRunning
                        ? null
                        : task.progress.clamp(0.0, 1.0),
                    minHeight: 5.5,
                    backgroundColor: isDark
                        ? Colors.white.withValues(alpha: 0.10)
                        : Colors.black.withValues(alpha: 0.08),
                    valueColor: const AlwaysStoppedAnimation<Color>(
                      LuminaColors.accentCyan,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              UiText(
                pctText,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  fontFamily: 'Consolas',
                  color: primaryText,
                ),
              ),
              if (!isPreviewRunning && elapsedSeconds > 0) ...[
                const SizedBox(width: 6),
                UiText(
                  '· ${_fmtClock(elapsedSeconds)}',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontFamily: 'Consolas',
                    color: mutedText,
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
