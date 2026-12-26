import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import '../theme/lumina_theme.dart';

/// Zero-lag 120Hz Telegram-style GPU circular ripple transition for Dark <-> Light mode.
/// Captures a single GPU snapshot of the old theme via [RepaintBoundary], switches the
/// underlying theme in 1 frame (avoiding 16-frame BackdropFilter re-blur lag), then
/// smoothly expands a glowing circular aperture from the toggle button's exact coordinates.
class ThemeRevealScope extends StatefulWidget {
  const ThemeRevealScope({
    super.key,
    required this.child,
  });

  final Widget child;

  static ThemeRevealScopeState? maybeOf(BuildContext context) {
    return context.findAncestorStateOfType<ThemeRevealScopeState>();
  }

  @override
  State<ThemeRevealScope> createState() => ThemeRevealScopeState();
}

class ThemeRevealScopeState extends State<ThemeRevealScope>
    with SingleTickerProviderStateMixin {
  final GlobalKey _boundaryKey = GlobalKey();
  late final AnimationController _controller;
  late final Animation<double> _curved;

  ui.Image? _oldSnapshot;
  Offset _origin = Offset.zero;
  bool _toDark = true;
  int _transitionSeq = 0;

  @visibleForTesting
  int completedRevealCount = 0;

  @visibleForTesting
  bool get isRevealing => _oldSnapshot != null && _controller.isAnimating;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 460),
    );
    _curved = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeInOutCubic,
    );
    _controller.addStatusListener((status) {
      if (status == AnimationStatus.completed) {
        completedRevealCount++;
        _clearSnapshot();
      }
    });
  }

  void _clearSnapshot() {
    final img = _oldSnapshot;
    if (img != null) {
      _oldSnapshot = null;
      if (mounted) {
        setState(() {});
      }
      // Dispose after current frame finishes compositing so RawImage never reads a freed texture
      WidgetsBinding.instance.addPostFrameCallback((_) {
        img.dispose();
      });
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    _oldSnapshot?.dispose();
    _oldSnapshot = null;
    super.dispose();
  }

  /// Captures the current screen, invokes [applyThemeChange] immediately underneath,
  /// and reveals the new theme via an expanding 120Hz circular wavefront from [origin].
  /// Works reliably on EVERY consecutive toggle even while continuous shaders/animations run.
  Future<void> triggerThemeTransition({
    required Offset origin,
    required bool toDark,
    required VoidCallback applyThemeChange,
  }) async {
    final seq = ++_transitionSeq;
    if (_controller.isAnimating) {
      _controller.stop();
      _clearSnapshot();
    }

    ui.Image? snapshot;
    try {
      var renderObj = _boundaryKey.currentContext?.findRenderObject();
      if (renderObj is RenderRepaintBoundary && renderObj.hasSize) {
        final inFramePipeline =
            SchedulerBinding.instance.schedulerPhase != SchedulerPhase.idle;
        if (renderObj.debugNeedsPaint || inFramePipeline) {
          WidgetsBinding.instance.scheduleFrame();
          await WidgetsBinding.instance.endOfFrame;
          if (!mounted || seq != _transitionSeq) return;
          renderObj = _boundaryKey.currentContext?.findRenderObject();
        }
        if (renderObj is RenderRepaintBoundary && renderObj.hasSize) {
          final dpr = View.maybeOf(context)?.devicePixelRatio ?? 1.0;
          snapshot = await renderObj.toImage(pixelRatio: dpr);
        }
      }
    } catch (e, st) {
      debugPrint('ThemeRevealScope capture error: $e\n$st');
      snapshot = null;
    }

    if (!mounted || seq != _transitionSeq) {
      snapshot?.dispose();
      return;
    }

    if (snapshot == null) {
      applyThemeChange();
      return;
    }

    final prevImg = _oldSnapshot;
    _controller.reset();
    setState(() {
      _oldSnapshot = snapshot;
      _origin = origin;
      _toDark = toDark;
    });
    if (prevImg != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => prevImg.dispose());
    }

    // Switch real theme in 1 frame underneath the frozen old-theme snapshot
    applyThemeChange();

    // Expand circular aperture over 460ms at locked 120Hz
    _controller.forward(from: 0.0);
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(
          key: _boundaryKey,
          child: widget.child,
        ),
        if (_oldSnapshot != null)
          Positioned.fill(
            child: IgnorePointer(
              child: AnimatedBuilder(
                animation: _curved,
                builder: (context, _) {
                  final img = _oldSnapshot;
                  if (img == null) return const SizedBox.shrink();
                  final t = _curved.value;
                  return LayoutBuilder(
                    builder: (context, constraints) {
                      final size = Size(
                        constraints.maxWidth,
                        constraints.maxHeight,
                      );
                      final maxRadius = _computeMaxRadius(_origin, size);
                      final radius = maxRadius * t;
                      return Stack(
                        fit: StackFit.expand,
                        children: [
                          ClipPath(
                            clipper: _InvertedCircleClipper(
                              center: _origin,
                              radius: radius,
                            ),
                            child: RawImage(
                              image: img,
                              fit: BoxFit.fill,
                            ),
                          ),
                          CustomPaint(
                            painter: _WavefrontRingPainter(
                              center: _origin,
                              radius: radius,
                              progress: t,
                              toDark: _toDark,
                            ),
                          ),
                        ],
                      );
                    },
                  );
                },
              ),
            ),
          ),
      ],
    );
  }

  static double _computeMaxRadius(Offset origin, Size size) {
    final dx = math.max(origin.dx, size.width - origin.dx);
    final dy = math.max(origin.dy, size.height - origin.dy);
    return math.sqrt(dx * dx + dy * dy) + 16.0;
  }
}

/// Clips OUT the expanding circle so the new theme underneath is smoothly revealed.
class _InvertedCircleClipper extends CustomClipper<Path> {
  const _InvertedCircleClipper({
    required this.center,
    required this.radius,
  });

  final Offset center;
  final double radius;

  @override
  Path getClip(Size size) {
    final path = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size);
    if (radius > 0.5) {
      path.addOval(Rect.fromCircle(center: center, radius: radius));
    }
    return path;
  }

  @override
  bool shouldReclip(covariant _InvertedCircleClipper oldClipper) {
    return oldClipper.radius != radius || oldClipper.center != center;
  }
}

class _WavefrontRingPainter extends CustomPainter {
  const _WavefrontRingPainter({
    required this.center,
    required this.radius,
    required this.progress,
    required this.toDark,
  });

  final Offset center;
  final double radius;
  final double progress;
  final bool toDark;

  @override
  void paint(Canvas canvas, Size size) {
    if (radius <= 2.0 || progress >= 0.99) return;
    final fade = (1.0 - progress * 0.85).clamp(0.0, 1.0);
    final primary = toDark ? LuminaColors.accentViolet : LuminaColors.accentCyan;
    final secondary = toDark ? LuminaColors.accentCyan : LuminaColors.accentViolet;

    final bloomPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 14.0
      ..color = primary.withValues(alpha: 0.26 * fade)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10);
    canvas.drawCircle(center, radius, bloomPaint);

    final edgePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..color = Color.lerp(primary, secondary, progress)!.withValues(alpha: 0.8 * fade);
    canvas.drawCircle(center, radius, edgePaint);
  }

  @override
  bool shouldRepaint(covariant _WavefrontRingPainter oldDelegate) {
    return oldDelegate.radius != radius || oldDelegate.progress != progress;
  }
}
