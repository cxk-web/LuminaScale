import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/hud_language.dart';
import 'video_player_controls.dart';

/// Shared left-side clipper for split-screen before/after video & image compare.
class SplitLeftClipper extends CustomClipper<Rect> {
  const SplitLeftClipper(this.fraction);
  final double fraction;

  @override
  Rect getClip(Size size) =>
      Rect.fromLTWH(0, 0, size.width * fraction.clamp(0.0, 1.0), size.height);

  @override
  bool shouldReclip(covariant SplitLeftClipper oldClipper) =>
      oldClipper.fraction != fraction;
}

/// Synchronized single- or dual-video playback controller for the workbench
/// comparator and its fullscreen view.
///
/// Audio invariant: in dual-video mode (`afterPath != null`), ONLY the primary
/// result player outputs audio; the original source player is initialized with
/// `PlayerConfiguration(muted: true)` and locked to `volume = 0` so audio never doubles.
class SyncedVideoCompareController extends ChangeNotifier {
  SyncedVideoCompareController({
    required this.beforePath,
    this.afterPath,
    double initialSplitFraction = 0.5,
    double initialVolume = 75.0,
    this.onPositionSettled,
  }) : splitNotifier = ValueNotifier<double>(initialSplitFraction.clamp(0.0, 1.0)),
       _volume = initialVolume.clamp(0.0, 100.0),
       _lastVolume = initialVolume > 0 ? initialVolume.clamp(0.0, 100.0) : 75.0;

  final String beforePath;
  final String? afterPath;
  final ValueChanged<double>? onPositionSettled;

  /// Dedicated 120Hz notifier for the split divider so dragging never rebuilds
  /// playback controls, metadata pills, or unrelated widget subtrees.
  final ValueNotifier<double> splitNotifier;

  bool get isDual => afterPath != null && afterPath!.isNotEmpty;

  Player? _beforePlayer;
  VideoController? _beforeController;
  Player? _afterPlayer;
  VideoController? _afterController;

  VideoController? get beforeController => _beforeController;
  VideoController? get afterController => _afterController;

  /// Master clock and sole audio owner.
  Player? get _primary => isDual ? _afterPlayer : _beforePlayer;

  /// Slave video player in dual-video mode (strictly muted at all times).
  Player? get _secondary => isDual ? _beforePlayer : null;

  final List<StreamSubscription<dynamic>> _subs = [];
  Timer? _watchdog;
  Timer? _driftTimer;
  Future<void> _opQueue = Future<void>.value();
  bool _opActive = false;
  DateTime _lastSeekAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastDriftFixAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool _ready = false;
  bool _videoFramesReady = false;
  bool _failed = false;
  bool _disposed = false;
  bool _fullscreen = false;
  double _volume;
  double _lastVolume;
  double? _dragMs;

  bool get ready => _ready;
  bool get videoFramesReady => _videoFramesReady;
  bool get failed => _failed;
  bool get isDisposed => _disposed;
  bool get fullscreen => _fullscreen;
  double get splitFraction => splitNotifier.value;
  double get volume => _volume;
  double get lastVolume => _lastVolume;

  int get primaryPositionMs => _primary?.state.position.inMilliseconds ?? 0;
  int get secondaryPositionMs => _secondary?.state.position.inMilliseconds ?? 0;
  bool get primaryPlaying => _primary?.state.playing ?? false;
  bool get secondaryPlaying => _secondary?.state.playing ?? false;
  double get primaryVolume => _primary?.state.volume ?? 0.0;
  double get secondaryVolume => _secondary?.state.volume ?? 0.0;

  bool get isPlaying {
    final p = _primary;
    if (p == null) return false;
    return p.state.playing && !p.state.completed;
  }

  int get durationMs {
    final pMs = _primary?.state.duration.inMilliseconds ?? 0;
    if (pMs > 0) return pMs;
    return _secondary?.state.duration.inMilliseconds ?? 0;
  }

  int get positionMs {
    final len = durationMs;
    final raw =
        _dragMs ?? (_primary?.state.position.inMilliseconds.toDouble() ?? 0.0);
    if (len <= 0) return raw < 0 ? 0 : raw.round();
    return raw.clamp(0.0, len.toDouble()).round();
  }

  double get seekFraction {
    final len = durationMs;
    if (len <= 0) return 0.0;
    return (positionMs / len).clamp(0.0, 1.0);
  }

  /// Starts libmpv player(s), loads media paused on frame 0 (or [initialFraction]),
  /// and strictly silences the secondary track in dual-video mode.
  void initialize({
    double initialFraction = 0.0,
    bool autoPlay = false,
    bool attachVideoOutput = true,
  }) {
    if (_disposed || _beforePlayer != null) return;
    try {
      MediaKit.ensureInitialized();
      final before = _beforePlayer = Player(
        configuration: PlayerConfiguration(muted: isDual),
      );
      if (attachVideoOutput) _beforeController = VideoController(before);

      Player? after;
      if (isDual) {
        after = _afterPlayer = Player();
        if (attachVideoOutput) _afterController = VideoController(after);
      }

      final primary = _primary!;
      final secondary = _secondary;

      void checkReady() {
        if (_disposed || _failed) return;
        final pHasVideo = (primary.state.width ?? 0) > 0;
        final sHasVideo =
            secondary == null || (secondary.state.width ?? 0) > 0;
        final pLoaded = pHasVideo || primary.state.duration > Duration.zero;
        final sLoaded =
            secondary == null ||
            sHasVideo ||
            secondary.state.duration > Duration.zero;
        if (pHasVideo && sHasVideo && !_videoFramesReady) {
          _videoFramesReady = true;
        }
        if (pLoaded && sLoaded && !_ready) {
          _ready = true;
          _watchdog?.cancel();
        }
        _notify();
      }

      for (final stream in <Stream<dynamic>>[
        primary.stream.position,
        primary.stream.duration,
        primary.stream.playing,
        primary.stream.completed,
        primary.stream.volume,
        primary.stream.width,
        primary.stream.height,
        primary.stream.buffering,
      ]) {
        _subs.add(stream.listen((_) => checkReady()));
      }

      _subs.add(
        primary.stream.completed.listen((done) {
          if (_disposed || !done || secondary == null) return;
          if (secondary.state.playing) {
            unawaited(secondary.pause().catchError((Object _) {}));
          }
          _notify();
        }),
      );

      _subs.add(
        primary.stream.error.listen((_) {
          if (!_ready) _markFailed();
        }),
      );

      if (secondary != null) {
        for (final stream in <Stream<dynamic>>[
          secondary.stream.width,
          secondary.stream.height,
          secondary.stream.duration,
        ]) {
          _subs.add(stream.listen((_) => checkReady()));
        }
        // Continuously guard single-audio invariant so secondary volume stays 0.
        _subs.add(
          secondary.stream.volume.listen((v) {
            if (_disposed || v <= 0) return;
            _enforceSecondaryMuted(secondary);
          }),
        );
        _subs.add(
          secondary.stream.error.listen((_) {
            if (!_ready) _markFailed();
          }),
        );
      }

      _watchdog = Timer(const Duration(seconds: 15), () {
        if (!_ready && !_disposed) _markFailed();
      });

      _driftTimer = Timer.periodic(
        const Duration(milliseconds: 350),
        (_) => _guardSyncDrift(),
      );

      _enqueue(() async {
        await primary.setVolume(_volume);
        if (secondary != null) {
          await secondary.setVolume(0);
        }
        if (_disposed || _failed) return;

        final opens = <Future<void>>[
          primary.open(
            Media(Uri.file(isDual ? afterPath! : beforePath).toString()),
            play: false,
          ),
          if (secondary != null)
            secondary.open(
              Media(Uri.file(beforePath).toString()),
              play: false,
            ),
        ];
        await Future.wait(opens);
        if (_disposed || _failed) return;

        if (secondary != null) {
          await secondary.setVolume(0);
        }

        if (initialFraction > 0.01 && initialFraction < 0.99) {
          // Wait briefly for demuxer duration so we can jump to the user's frame.
          for (int i = 0; i < 12 && durationMs <= 0 && !_disposed; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 35));
          }
          final len = durationMs;
          if (len > 200 && !_disposed && !_failed) {
            final targetMs = (len * initialFraction).round().clamp(0, len - 50);
            await _seekBothUnlocked(targetMs);
          }
        }

        if (autoPlay && !_disposed && !_failed) {
          await _playUnlocked();
        }
      });
    } catch (_) {
      _markFailed();
    }
  }

  void _enforceSecondaryMuted(Player secondary) {
    if (secondary.state.volume > 0) {
      unawaited(secondary.setVolume(0).catchError((Object _) {}));
    }
  }

  void _markFailed() {
    if (_disposed || _failed) return;
    _failed = true;
    _watchdog?.cancel();
    unawaited(_beforePlayer?.stop().catchError((Object _) {}));
    unawaited(_afterPlayer?.stop().catchError((Object _) {}));
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> _enqueue(Future<void> Function() task) {
    _opQueue = _opQueue.then((_) async {
      if (_disposed || _failed) return;
      _opActive = true;
      try {
        await task();
      } catch (_) {
        if (!_ready) _markFailed();
      } finally {
        _opActive = false;
      }
    });
    return _opQueue;
  }

  Duration _clampForPlayer(Player player, int targetMs) {
    final d = player.state.duration.inMilliseconds;
    final clamped = d > 0 ? targetMs.clamp(0, d) : (targetMs < 0 ? 0 : targetMs);
    return Duration(milliseconds: clamped);
  }

  Future<void> _seekBothUnlocked(int targetMs) async {
    final primary = _primary;
    final secondary = _secondary;
    if (primary == null || _disposed || _failed) return;
    _lastSeekAt = DateTime.now();
    await Future.wait([
      primary.seek(_clampForPlayer(primary, targetMs)),
      if (secondary != null)
        secondary.seek(_clampForPlayer(secondary, targetMs)),
    ]);
    if (secondary != null) _enforceSecondaryMuted(secondary);
    _emitSettledPosition();
  }

  Future<void> _playUnlocked() async {
    final primary = _primary;
    final secondary = _secondary;
    if (primary == null || _disposed || _failed) return;

    final len = durationMs;
    final cur = primary.state.position.inMilliseconds;
    final atEnd = primary.state.completed || (len > 300 && cur >= len - 120);
    if (atEnd) {
      await _seekBothUnlocked(0);
    } else if (secondary != null) {
      final drift =
          (secondary.state.position - primary.state.position).inMilliseconds
              .abs();
      if (drift > 40) {
        _lastSeekAt = DateTime.now();
        await secondary.seek(_clampForPlayer(secondary, cur));
      }
    }
    if (secondary != null) _enforceSecondaryMuted(secondary);

    await Future.wait([
      primary.play(),
      if (secondary != null) secondary.play(),
    ]);
    _notify();
  }

  Future<void> _pauseUnlocked() async {
    final primary = _primary;
    final secondary = _secondary;
    if (primary == null || _disposed || _failed) return;

    await Future.wait([
      primary.pause(),
      if (secondary != null) secondary.pause(),
    ]);

    if (secondary != null && !_disposed) {
      final pPos = primary.state.position;
      final drift = (secondary.state.position - pPos).inMilliseconds.abs();
      if (drift > 25) {
        _lastSeekAt = DateTime.now();
        await secondary.seek(
          _clampForPlayer(secondary, pPos.inMilliseconds),
        );
      }
    }
    _emitSettledPosition();
    _notify();
  }

  void _guardSyncDrift() {
    if (_disposed || _failed || !_ready || !isDual || !isPlaying) return;
    if (_dragMs != null || _opActive) return;
    final primary = _primary;
    final secondary = _secondary;
    if (primary == null || secondary == null) return;
    if (primary.state.buffering || secondary.state.buffering) return;

    final now = DateTime.now();
    if (now.difference(_lastSeekAt).inMilliseconds < 450) return;
    if (now.difference(_lastDriftFixAt).inMilliseconds < 700) return;

    final pMs = primary.state.position.inMilliseconds;
    final sMs = secondary.state.position.inMilliseconds;
    final sDur = secondary.state.duration.inMilliseconds;
    if (sDur > 0 && pMs >= sDur - 80) return;

    if ((sMs - pMs).abs() > 140) {
      _lastDriftFixAt = now;
      _enqueue(() async {
        if (_disposed || !isPlaying) return;
        final target = primary.state.position.inMilliseconds;
        await secondary.seek(_clampForPlayer(secondary, target));
        _enforceSecondaryMuted(secondary);
      });
    }
  }

  void _emitSettledPosition() {
    if (onPositionSettled == null) return;
    final len = durationMs;
    if (len <= 0) return;
    onPositionSettled!((positionMs / len).clamp(0.0, 1.0));
  }

  void togglePlayPause() {
    if (!_ready || _failed || _disposed) return;
    if (isPlaying) {
      pause();
    } else {
      play();
    }
  }

  void play() {
    if (!_ready || _failed || _disposed) return;
    unawaited(_enqueue(_playUnlocked));
  }

  void pause() {
    if (_failed || _disposed) return;
    unawaited(_enqueue(_pauseUnlocked));
  }

  void updateDragMs(double ms) {
    if (_disposed) return;
    _dragMs = ms;
    _notify();
  }

  void endDragMs(double ms) {
    if (_disposed) return;
    _dragMs = null;
    seekToMs(ms.round());
    _notify();
  }

  void seekToMs(int ms) {
    if (!_ready || _failed || _disposed) return;
    unawaited(_enqueue(() => _seekBothUnlocked(ms)));
  }

  void stepSeconds(int deltaSeconds) {
    if (!_ready || _failed || _disposed) return;
    final len = durationMs;
    if (len <= 0) return;
    final next = (positionMs + deltaSeconds * 1000).clamp(0, len);
    seekToMs(next);
  }

  void setVolume(double v) {
    if (_disposed) return;
    final clamped = v.clamp(0.0, 100.0);
    _volume = clamped;
    if (clamped > 0.5) _lastVolume = clamped;
    _notify();
    final primary = _primary;
    final secondary = _secondary;
    if (primary != null && !_failed) {
      unawaited(primary.setVolume(clamped).catchError((Object _) {}));
    }
    if (secondary != null && !_failed) {
      _enforceSecondaryMuted(secondary);
    }
  }

  void toggleMute() {
    setVolume(_volume <= 0.5 ? (_lastVolume > 0.5 ? _lastVolume : 75.0) : 0.0);
  }

  void setSplitFraction(double fraction) {
    if (_disposed) return;
    final clamped = fraction.clamp(0.0, 1.0);
    if ((clamped - splitNotifier.value).abs() < 0.0002) return;
    splitNotifier.value = clamped;
  }

  void setFullscreenState(bool value) {
    if (_fullscreen == value || _disposed) return;
    _fullscreen = value;
    _notify();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    splitNotifier.dispose();
    _watchdog?.cancel();
    _driftTimer?.cancel();
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    final b = _beforePlayer;
    final a = _afterPlayer;
    _beforePlayer = null;
    _afterPlayer = null;
    _beforeController = null;
    _afterController = null;
    if (b != null) unawaited(b.dispose().catchError((Object _) {}));
    if (a != null) unawaited(a.dispose().catchError((Object _) {}));
    super.dispose();
  }
}

/// Zero-deadzone 120Hz direct-follow split divider line + circular drag handle.
///
/// Uses raw pointer tracking (`Listener` with `HitTestBehavior.opaque`) on a
/// generous 48px-wide full-height hit strip positioned above `InteractiveViewer`
/// so grabbing the handle NEVER enters the gesture arena, has 0px touch-slop
/// deadzone, never conflicts with image pan/zoom, and stays locked 1:1 to the
/// mouse cursor.
class SplitDividerOverlay extends StatefulWidget {
  const SplitDividerOverlay({
    super.key,
    required this.splitNotifier,
    required this.viewportWidth,
    required this.viewportHeight,
    required this.onChanged,
    this.onDragStateChanged,
  });

  final ValueNotifier<double> splitNotifier;
  final double viewportWidth;
  final double viewportHeight;
  final ValueChanged<double> onChanged;
  final ValueChanged<bool>? onDragStateChanged;

  @override
  State<SplitDividerOverlay> createState() => _SplitDividerOverlayState();
}

class _SplitDividerOverlayState extends State<SplitDividerOverlay> {
  static const double _hitWidth = 48.0;
  int? _activePointer;
  double _grabOffsetX = 0.0;
  bool _hovered = false;
  bool _dragging = false;

  void _updateFromGlobal(Offset globalPosition) {
    final width = widget.viewportWidth;
    if (width <= 0) return;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.attached) return;
    final local = box.globalToLocal(globalPosition);
    final targetX = (local.dx - _grabOffsetX).clamp(0.0, width);
    widget.onChanged((targetX / width).clamp(0.0, 1.0));
  }

  void _endDrag(int pointer) {
    if (_activePointer != pointer) return;
    _activePointer = null;
    if (_dragging) {
      setState(() => _dragging = false);
      widget.onDragStateChanged?.call(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final width = widget.viewportWidth;
    final height = widget.viewportHeight;
    if (width <= 0 || height <= 0) return const SizedBox.shrink();

    return ValueListenableBuilder<double>(
      valueListenable: widget.splitNotifier,
      builder: (context, split, _) {
        final lineX = (width * split).clamp(0.0, width);
        final stripLeft = (lineX - _hitWidth * 0.5).clamp(
          0.0,
          (width - _hitWidth).clamp(0.0, width),
        );
        final lineInStrip = (lineX - stripLeft).clamp(1.0, _hitWidth - 1.0);
        final active = _dragging || _hovered;
        final knobSize = _dragging ? 40.0 : (_hovered ? 38.0 : 34.0);

        return Stack(
          fit: StackFit.expand,
          children: [
            // Exact sub-pixel vertical split line (always at true lineX)
            Positioned(
              left: lineX - 1.0,
              top: 0,
              bottom: 0,
              child: IgnorePointer(
                child: Container(
                  width: _dragging ? 2.5 : 2.0,
                  decoration: BoxDecoration(
                    gradient: LuminaColors.primaryGradient,
                    boxShadow: [
                      BoxShadow(
                        color: LuminaColors.accentCyan.withValues(
                          alpha: active ? 0.92 : 0.72,
                        ),
                        blurRadius: active ? 14 : 9,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            // Generous 48px opaque hit strip that intercepts pointer events
            // immediately with zero gesture-arena lag and zero slop deadzone.
            Positioned(
              left: stripLeft,
              top: 0,
              bottom: 0,
              width: _hitWidth,
              child: MouseRegion(
                cursor: SystemMouseCursors.resizeLeftRight,
                onEnter: (_) {
                  if (!_hovered) setState(() => _hovered = true);
                },
                onExit: (_) {
                  if (_hovered) setState(() => _hovered = false);
                },
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (e) {
                    if (_activePointer != null) return;
                    final box = context.findRenderObject() as RenderBox?;
                    if (box == null || !box.attached) return;
                    final local = box.globalToLocal(e.position);
                    _activePointer = e.pointer;
                    // Keep slight off-center grabs inside the handle smooth (no jump),
                    // while snapping cleanly when clicking further away.
                    final rawOffset = local.dx - lineX;
                    _grabOffsetX = rawOffset.abs() <= 16.0 ? rawOffset : 0.0;
                    setState(() => _dragging = true);
                    widget.onDragStateChanged?.call(true);
                    _updateFromGlobal(e.position);
                  },
                  onPointerMove: (e) {
                    if (e.pointer != _activePointer) return;
                    _updateFromGlobal(e.position);
                  },
                  onPointerUp: (e) => _endDrag(e.pointer),
                  onPointerCancel: (e) => _endDrag(e.pointer),
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned(
                          left: lineInStrip - knobSize * 0.5,
                          top: (height - knobSize) * 0.5,
                          child: Container(
                            width: knobSize,
                            height: knobSize,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: LuminaColors.primaryGradient,
                              border: Border.all(
                                color: Colors.white,
                                width: active ? 2.4 : 2.0,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.52),
                                  blurRadius: active ? 16 : 12,
                                ),
                                if (active)
                                  BoxShadow(
                                    color: LuminaColors.accentCyan.withValues(
                                      alpha: 0.45,
                                    ),
                                    blurRadius: 14,
                                  ),
                              ],
                            ),
                            child: const Icon(
                              Icons.compare_arrows_rounded,
                              color: Colors.white,
                              size: 18,
                            ),
                          ),
                        ),
                      ],
                    ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Interactive single- or dual-video viewport with real-time draggable split
/// divider (viewport-space clipped, locked 1:1 to cursor) and synchronized
/// pinch/wheel zoom (1x–12x).
class SyncedVideoStage extends StatefulWidget {
  const SyncedVideoStage({
    super.key,
    required this.controller,
    required this.zoomController,
    this.stageBackground = Colors.transparent,
    this.onDoubleTap,
    this.onSingleTap,
    this.onLongPressInspect,
    this.onViewportSize,
    this.loadingOverlay,
  });

  final SyncedVideoCompareController controller;
  final TransformationController zoomController;
  final Color stageBackground;
  final VoidCallback? onDoubleTap;
  final VoidCallback? onSingleTap;
  final ValueChanged<Offset>? onLongPressInspect;
  final ValueChanged<Size>? onViewportSize;
  final Widget? loadingOverlay;

  @override
  State<SyncedVideoStage> createState() => _SyncedVideoStageState();
}

class _SyncedVideoStageState extends State<SyncedVideoStage> {
  int? _canvasPointer;
  Offset? _canvasDownPos;
  bool _canvasDraggingSplit = false;

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final zoomController = widget.zoomController;

    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final isDual = controller.isDual;
        final beforeCtrl = controller.beforeController;
        final afterCtrl = controller.afterController;

        return LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            final height = constraints.maxHeight;
            widget.onViewportSize?.call(constraints.biggest);

            final beforeVideo = beforeCtrl == null
                ? const SizedBox.shrink()
                : Video(
                    controller: beforeCtrl,
                    controls: NoVideoControls,
                    fit: BoxFit.contain,
                    fill: Colors.transparent,
                    filterQuality: isDual
                        ? FilterQuality.low
                        : FilterQuality.medium,
                    wakelock: !isDual,
                    pauseUponEnteringBackgroundMode: false,
                  );

            final afterVideo = afterCtrl == null
                ? const SizedBox.shrink()
                : Video(
                    controller: afterCtrl,
                    controls: NoVideoControls,
                    fit: BoxFit.contain,
                    fill: Colors.transparent,
                    filterQuality: FilterQuality.high,
                    pauseUponEnteringBackgroundMode: false,
                  );

            return Container(
              color: widget.stageBackground,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // Base interactive layer: pan/zoom + tap/double-tap + quick
                  // horizontal canvas swipe to move split when fitted (1x).
                  AnimatedBuilder(
                    animation: zoomController,
                    builder: (context, child) {
                      final zoomedIn =
                          zoomController.value.getMaxScaleOnAxis() > 1.03;
                      return Listener(
                        onPointerDown: (e) {
                          if (!isDual || zoomedIn) return;
                          _canvasPointer = e.pointer;
                          _canvasDownPos = e.localPosition;
                          _canvasDraggingSplit = false;
                        },
                        onPointerMove: (e) {
                          if (!isDual || zoomedIn || e.pointer != _canvasPointer) {
                            return;
                          }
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
                          controller.setSplitFraction(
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
                          onTap: () {
                            if (!_canvasDraggingSplit) {
                              widget.onSingleTap?.call();
                            }
                          },
                          onDoubleTap: widget.onDoubleTap,
                          onLongPressStart: widget.onLongPressInspect == null
                              ? null
                              : (d) =>
                                  widget.onLongPressInspect!(d.localPosition),
                          child: InteractiveViewer(
                            transformationController: zoomController,
                            panEnabled: zoomedIn,
                            scaleEnabled: true,
                            minScale: 1.0,
                            maxScale: 12.0,
                            scaleFactor: 260.0,
                            child: child!,
                          ),
                        ),
                      );
                    },
                    child: isDual ? afterVideo : beforeVideo,
                  ),

                  // Top clipped original video in VIEWPORT space so split stays
                  // pixel-locked to the blue divider line at ANY zoom/pan!
                  if (isDual)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: ValueListenableBuilder<double>(
                          valueListenable: controller.splitNotifier,
                          builder: (context, split, child) => ClipRect(
                            clipper: SplitLeftClipper(split),
                            child: child,
                          ),
                          child: AnimatedBuilder(
                            animation: zoomController,
                            builder: (context, child) => Transform(
                              transform: zoomController.value,
                              child: child,
                            ),
                            child: beforeVideo,
                          ),
                        ),
                      ),
                    ),

                  // Loading fallback while libmpv decodes first frame
                  if (!controller.videoFramesReady && !controller.failed)
                    IgnorePointer(
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (widget.loadingOverlay != null)
                            widget.loadingOverlay!,
                          Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.68),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.14),
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2.2,
                                      color: LuminaColors.accentCyan,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Text(
                                    isDual
                                        ? context.hud(
                                            '正在加载双路对比视频…',
                                            'Loading synced videos…',
                                          )
                                        : context.hud(
                                            '正在加载视频…',
                                            'Loading video…',
                                          ),
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),

                  // Zero-deadzone 120Hz draggable divider overlay
                  if (isDual)
                    SplitDividerOverlay(
                      splitNotifier: controller.splitNotifier,
                      viewportWidth: width,
                      viewportHeight: height,
                      onChanged: controller.setSplitFraction,
                    ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

/// Seamless fullscreen theater reusing the exact same [SyncedVideoCompareController]
/// so playback position, play/pause, split divider, and single-track audio stay
/// 100% synchronized when entering and leaving fullscreen.
class FullscreenVideoComparePage extends StatefulWidget {
  const FullscreenVideoComparePage({
    super.key,
    required this.controller,
    required this.title,
    this.resolutionText,
    this.fpsText,
    this.beforeCornerLabel,
    this.afterCornerLabel,
  });

  final SyncedVideoCompareController controller;
  final String title;
  final String? resolutionText;
  final String? fpsText;
  final String? beforeCornerLabel;
  final String? afterCornerLabel;

  @override
  State<FullscreenVideoComparePage> createState() =>
      _FullscreenVideoComparePageState();
}

class _FullscreenVideoComparePageState
    extends State<FullscreenVideoComparePage> {
  final TransformationController _zoomController = TransformationController();
  bool _nativeFullscreenEntered = false;

  @override
  void initState() {
    super.initState();
    widget.controller.setFullscreenState(true);
    _nativeFullscreenEntered = true;
    unawaited(defaultEnterNativeFullscreen().catchError((Object _) {}));
  }

  void _exitFullscreen() {
    if (mounted) Navigator.of(context).pop();
  }

  @override
  void dispose() {
    widget.controller.setFullscreenState(false);
    if (_nativeFullscreenEntered) {
      _nativeFullscreenEntered = false;
      unawaited(defaultExitNativeFullscreen().catchError((Object _) {}));
    }
    _zoomController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;

    return PopScope(
      canPop: true,
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.space): ctrl.togglePlayPause,
          const SingleActivator(LogicalKeyboardKey.keyF): _exitFullscreen,
          const SingleActivator(LogicalKeyboardKey.escape): _exitFullscreen,
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
              ctrl.stepSeconds(-5),
          const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
              ctrl.stepSeconds(5),
        },
        child: Focus(
          autofocus: true,
          child: Scaffold(
            backgroundColor: const Color(0xFF08090D),
            body: ListenableBuilder(
              listenable: ctrl,
              builder: (context, _) {
                final isDual = ctrl.isDual;
                return Column(
                  children: [
                    // Top studio HUD bar
                    LayoutBuilder(
                      builder: (context, constraints) {
                        final w = constraints.maxWidth;
                        final showMetaPills = w >= 660;
                        final showSnapButtons = isDual && w >= 500;
                        return Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xE810131A),
                            border: Border(
                              bottom: BorderSide(
                                color: Colors.white.withValues(alpha: 0.10),
                              ),
                            ),
                          ),
                          child: Row(
                            children: [
                              const LuminaHeaderIcon(
                                icon: Icons.compare_rounded,
                                size: 28,
                                iconSize: 15,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        widget.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: Color(0xFFF1F5F9),
                                          fontWeight: FontWeight.w700,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                    if (showMetaPills &&
                                        widget.resolutionText != null) ...[
                                      const SizedBox(width: 10),
                                      _FullscreenPill(
                                        icon: Icons
                                            .photo_size_select_large_rounded,
                                        text: widget.resolutionText!,
                                      ),
                                    ],
                                    if (showMetaPills &&
                                        widget.fpsText != null) ...[
                                      const SizedBox(width: 6),
                                      _FullscreenPill(
                                        icon: Icons.speed_rounded,
                                        text: widget.fpsText!,
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              if (showSnapButtons) ...[
                                const SizedBox(width: 8),
                                _FsSnapBtn(
                                  label: context.hud('原片', 'Source'),
                                  onTap: () => ctrl.setSplitFraction(0.96),
                                ),
                                const SizedBox(width: 5),
                                _FsSnapBtn(
                                  label: '50/50',
                                  onTap: () => ctrl.setSplitFraction(0.5),
                                ),
                                const SizedBox(width: 5),
                                _FsSnapBtn(
                                  label: context.hud('AI成品', 'Result'),
                                  onTap: () => ctrl.setSplitFraction(0.04),
                                ),
                              ],
                              const SizedBox(width: 6),
                              IconButton(
                                tooltip: context.hud('重置缩放', 'Reset zoom'),
                                visualDensity: VisualDensity.compact,
                                onPressed: () =>
                                    _zoomController.value = Matrix4.identity(),
                                icon: const Icon(
                                  Icons.fit_screen_rounded,
                                  size: 18,
                                  color: Color(0xFFE2E8F0),
                                ),
                              ),
                              IconButton(
                                tooltip: context.hud('退出全屏', 'Exit fullscreen'),
                                visualDensity: VisualDensity.compact,
                                onPressed: _exitFullscreen,
                                icon: const Icon(
                                  Icons.close_rounded,
                                  size: 19,
                                  color: Color(0xFFE2E8F0),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),

                    // Edge-to-edge live split-compare video theater
                    Expanded(
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          SyncedVideoStage(
                            controller: ctrl,
                            zoomController: _zoomController,
                            stageBackground: const Color(0xFF08090D),
                            onSingleTap: ctrl.togglePlayPause,
                            onDoubleTap: _exitFullscreen,
                          ),
                          if (isDual) ...[
                            Positioned(
                              left: 14,
                              bottom: 12,
                              child: IgnorePointer(
                                child: _FsCornerBadge(
                                  text:
                                      widget.beforeCornerLabel ??
                                      context.hud('原片', 'Source'),
                                  color: Colors.white70,
                                ),
                              ),
                            ),
                            Positioned(
                              right: 14,
                              bottom: 12,
                              child: IgnorePointer(
                                child: _FsCornerBadge(
                                  text:
                                      widget.afterCornerLabel ??
                                      context.hud('AI成品 · 同步对比', 'Result · Synced'),
                                  color: LuminaColors.safeGreen,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),

                    // Synchronized bottom studio control dock
                    LuminaVideoControlBar(
                      positionMs: ctrl.positionMs,
                      durationMs: ctrl.durationMs,
                      playing: ctrl.isPlaying,
                      volume: ctrl.volume,
                      fullscreen: true,
                      enabled: ctrl.ready && !ctrl.failed,
                      isDualSynced: isDual,
                      darkOverlay: true,
                      onTogglePlay: ctrl.togglePlayPause,
                      onSeekChanged: ctrl.updateDragMs,
                      onSeekEnd: ctrl.endDragMs,
                      onVolumeChanged: ctrl.setVolume,
                      onToggleMute: ctrl.toggleMute,
                      onToggleFullscreen: _exitFullscreen,
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _FullscreenPill extends StatelessWidget {
  const _FullscreenPill({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(99),
        border: Border.all(
          color: LuminaColors.accentCyan.withValues(alpha: 0.30),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12.5, color: LuminaColors.accentCyan),
          const SizedBox(width: 5),
          Text(
            text,
            style: const TextStyle(
              color: Color(0xFFE2E8F0),
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _FsSnapBtn extends StatelessWidget {
  const _FsSnapBtn({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(99),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(color: Colors.white12),
        ),
        child: Text(
          label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

class _FsCornerBadge extends StatelessWidget {
  const _FsCornerBadge({required this.text, required this.color});
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.38)),
      ),
      child: Text(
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
