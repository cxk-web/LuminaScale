import 'hud_language.dart';
import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import '../theme/lumina_theme.dart';

/// Flutter 120Hz port of selected **MONOLITH // UI v2.0** precision telemetry components:
/// - [MonolithSpotlightCard]: pointer-tracking radial spotlight border + 4 corner precision reticles
/// - [MonolithLiveStatusBadge]: radar-pulse / sync / degraded / offline status capsule
/// - [MonolithSegmentedBar]: precision segmented matrix progress meter with frontier glow
/// - [MonolithSignalMatrixLoader]: 3×3 staggered neural matrix probe loader
/// - [MonolithTactileCopyField]: monospace copy field with specular sweep + floating COPIED badge

enum MonolithStatus { online, syncing, degraded, offline }

class MonolithSpotlightCard extends StatefulWidget {
  const MonolithSpotlightCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(14),
    this.borderRadius = 14,
    this.showReticles = true,
    this.accentColor,
    this.backgroundColor,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double borderRadius;
  final bool showReticles;
  final Color? accentColor;
  final Color? backgroundColor;

  @override
  State<MonolithSpotlightCard> createState() => _MonolithSpotlightCardState();
}

class _MonolithSpotlightCardState extends State<MonolithSpotlightCard> {
  bool _hovered = false;
  Offset _pointer = Offset.zero;
  Size _size = Size.zero;

  Alignment _pointerAlignment() {
    if (_size.width <= 0 || _size.height <= 0) return Alignment.center;
    final dx = ((_pointer.dx / _size.width) * 2 - 1).clamp(-1.2, 1.2);
    final dy = ((_pointer.dy / _size.height) * 2 - 1).clamp(-1.2, 1.2);
    return Alignment(dx, dy);
  }

  void _updatePointer(Offset localPosition) {
    final box = context.findRenderObject() as RenderBox?;
    if (box != null && box.hasSize) {
      setState(() {
        _size = box.size;
        _pointer = localPosition;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = widget.accentColor ?? LuminaColors.accentCyan;
    final baseBorder = isDark
        ? Colors.white.withValues(alpha: 0.10)
        : Colors.black.withValues(alpha: 0.09);
    // Solid/high-opacity inner card surface so the outer spotlight border NEVER bleeds through
    final innerFill = widget.backgroundColor ??
        (isDark
            ? const Color(0xF2101522)
            : const Color(0xF5FFFFFF));
    final reticleColor = _hovered
        ? accent.withValues(alpha: 0.85)
        : (isDark ? Colors.white24 : Colors.black26);
    final pointerAlign = _pointerAlignment();

    return MouseRegion(
      onEnter: (event) {
        _hovered = true;
        _updatePointer(event.localPosition);
      },
      onExit: (_) => setState(() => _hovered = false),
      onHover: (event) => _updatePointer(event.localPosition),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 220),
        padding: const EdgeInsets.all(1.15),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(widget.borderRadius),
          gradient: _hovered
              ? RadialGradient(
                  center: pointerAlign,
                  radius: 0.78,
                  stops: const [0.0, 0.52, 1.0],
                  colors: [
                    accent.withValues(alpha: isDark ? 0.78 : 0.65),
                    accent.withValues(alpha: isDark ? 0.22 : 0.16),
                    baseBorder,
                  ],
                )
              : null,
          color: _hovered ? null : baseBorder,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(widget.borderRadius - 1.15),
          child: Stack(
            children: [
              // Layer 1: Dedicated opaque/frosted card surface (never replaced by gradient!)
              Positioned.fill(
                child: ColoredBox(color: innerFill),
              ),
              // Layer 2: Ultra-subtle localized pointer sheen on top (keeps text razor-sharp)
              Positioned.fill(
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 220),
                    opacity: _hovered ? 1.0 : 0.0,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: RadialGradient(
                          center: pointerAlign,
                          radius: 0.72,
                          stops: const [0.0, 0.55, 1.0],
                          colors: [
                            accent.withValues(alpha: isDark ? 0.065 : 0.045),
                            accent.withValues(alpha: isDark ? 0.018 : 0.012),
                            Colors.transparent,
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: widget.padding,
                child: widget.child,
              ),
              if (widget.showReticles) ...[
                _CornerReticle(
                  alignment: Alignment.topLeft,
                  hovered: _hovered,
                  color: reticleColor,
                ),
                _CornerReticle(
                  alignment: Alignment.topRight,
                  hovered: _hovered,
                  color: reticleColor,
                ),
                _CornerReticle(
                  alignment: Alignment.bottomLeft,
                  hovered: _hovered,
                  color: reticleColor,
                ),
                _CornerReticle(
                  alignment: Alignment.bottomRight,
                  hovered: _hovered,
                  color: reticleColor,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _CornerReticle extends StatelessWidget {
  const _CornerReticle({
    required this.alignment,
    required this.hovered,
    required this.color,
  });

  final Alignment alignment;
  final bool hovered;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final isTop = alignment.y < 0;
    final isLeft = alignment.x < 0;
    final offset = hovered ? 6.0 : 8.0;
    return Positioned(
      top: isTop ? offset : null,
      bottom: !isTop ? offset : null,
      left: isLeft ? offset : null,
      right: !isLeft ? offset : null,
      child: IgnorePointer(
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          width: 9,
          height: 9,
          decoration: BoxDecoration(
            border: Border(
              top: isTop ? BorderSide(color: color, width: 1.2) : BorderSide.none,
              bottom: !isTop
                  ? BorderSide(color: color, width: 1.2)
                  : BorderSide.none,
              left:
                  isLeft ? BorderSide(color: color, width: 1.2) : BorderSide.none,
              right: !isLeft
                  ? BorderSide(color: color, width: 1.2)
                  : BorderSide.none,
            ),
          ),
        ),
      ),
    );
  }
}

class MonolithLiveStatusBadge extends StatefulWidget {
  const MonolithLiveStatusBadge({
    super.key,
    required this.status,
    required this.label,
    this.meta,
    this.tooltip,
    this.onTap,
    this.animate = true,
  });

  final MonolithStatus status;
  final String label;
  final String? meta;
  final String? tooltip;
  final VoidCallback? onTap;
  final bool animate;

  @override
  State<MonolithLiveStatusBadge> createState() =>
      _MonolithLiveStatusBadgeState();
}

class _MonolithLiveStatusBadgeState extends State<MonolithLiveStatusBadge>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1700),
    );
    if (widget.animate &&
        (widget.status == MonolithStatus.online ||
            widget.status == MonolithStatus.syncing)) {
      _pulse.repeat();
    }
  }

  @override
  void didUpdateWidget(covariant MonolithLiveStatusBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    final shouldRun = widget.animate &&
        (widget.status == MonolithStatus.online ||
            widget.status == MonolithStatus.syncing);
    if (shouldRun && !_pulse.isAnimating) {
      _pulse.repeat();
    } else if (!shouldRun && _pulse.isAnimating) {
      _pulse.stop();
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  Color _statusColor() {
    switch (widget.status) {
      case MonolithStatus.online:
        return LuminaColors.safeGreen;
      case MonolithStatus.syncing:
        return LuminaColors.accentCyan;
      case MonolithStatus.degraded:
        return LuminaColors.warnAmber;
      case MonolithStatus.offline:
        return LuminaColors.dangerRed;
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final color = _statusColor();

    final pill = InkWell(
      onTap: widget.onTap,
      borderRadius: BorderRadius.circular(99),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5.5),
        decoration: BoxDecoration(
          color: color.withValues(alpha: isDark ? 0.13 : 0.11),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(color: color.withValues(alpha: 0.42)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 11,
              height: 11,
              child: AnimatedBuilder(
                animation: _pulse,
                builder: (context, _) {
                  if (widget.status == MonolithStatus.online) {
                    final t = _pulse.value;
                    return Stack(
                      alignment: Alignment.center,
                      children: [
                        Container(
                          width: 6 + 5 * t,
                          height: 6 + 5 * t,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: color.withValues(alpha: (1 - t) * 0.55),
                          ),
                        ),
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: color,
                          ),
                        ),
                      ],
                    );
                  }
                  if (widget.status == MonolithStatus.syncing) {
                    return Transform.rotate(
                      angle: _pulse.value * 2 * math.pi,
                      child: Icon(
                        Icons.sync_rounded,
                        size: 11,
                        color: color,
                      ),
                    );
                  }
                  if (widget.status == MonolithStatus.degraded) {
                    return Transform.rotate(
                      angle: math.pi / 4,
                      child: Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: color,
                          borderRadius: BorderRadius.circular(1),
                        ),
                      ),
                    );
                  }
                  return Container(
                    width: 6.5,
                    height: 6.5,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: color, width: 1.4),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(width: 6),
            UiText(
              widget.label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.2,
                color: isDark ? Colors.white : Colors.black87,
              ),
            ),
            if (widget.meta != null && widget.meta!.isNotEmpty) ...[
              const SizedBox(width: 6),
              Container(
                width: 1,
                height: 11,
                color: color.withValues(alpha: 0.35),
              ),
              const SizedBox(width: 6),
              UiText(
                widget.meta!,
                style: TextStyle(
                  fontSize: 10,
                  fontFamily: 'Consolas',
                  fontWeight: FontWeight.w600,
                  color: isDark ? Colors.white70 : Colors.black54,
                ),
              ),
            ],
          ],
        ),
      ),
    );

    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      return UiTooltip(message: widget.tooltip!, child: pill);
    }
    return pill;
  }
}

class MonolithSegmentedBar extends StatelessWidget {
  const MonolithSegmentedBar({
    super.key,
    required this.ratio,
    required this.label,
    required this.valueText,
    this.sublabel,
    this.segments = 24,
    this.accentColor,
  });

  final double ratio;
  final String label;
  final String valueText;
  final String? sublabel;
  final int segments;
  final Color? accentColor;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final clamped = ratio.clamp(0.0, 1.0);
    final activeCount = (clamped * segments).round().clamp(0, segments);
    final barColor = accentColor ??
        (clamped > 0.86
            ? LuminaColors.dangerRed
            : clamped > 0.68
                ? LuminaColors.warnAmber
                : LuminaColors.accentCyan);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            UiText(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.5,
                color: isDark ? Colors.white70 : Colors.black87,
              ),
            ),
            const Spacer(),
            if (sublabel != null) ...[
              UiText(
                sublabel!,
                style: TextStyle(
                  fontSize: 10.5,
                  color: isDark ? Colors.white54 : Colors.black54,
                ),
              ),
              const SizedBox(width: 8),
            ],
            UiText(
              valueText,
              style: TextStyle(
                fontSize: 11,
                fontFamily: 'Consolas',
                fontWeight: FontWeight.w700,
                color: barColor,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Row(
          children: List.generate(segments, (i) {
            final filled = i < activeCount;
            final isFrontier = i == activeCount - 1 && activeCount < segments;
            return Expanded(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 240),
                margin: EdgeInsets.only(right: i == segments - 1 ? 0 : 2.5),
                height: isFrontier ? 10 : 8,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(2),
                  color: filled
                      ? barColor.withValues(alpha: isFrontier ? 1.0 : 0.85)
                      : (isDark
                          ? Colors.white.withValues(alpha: 0.09)
                          : Colors.black.withValues(alpha: 0.08)),
                  boxShadow: isFrontier
                      ? [
                          BoxShadow(
                            color: barColor.withValues(alpha: 0.6),
                            blurRadius: 6,
                          ),
                        ]
                      : null,
                ),
              ),
            );
          }),
        ),
      ],
    );
  }
}

class MonolithSignalMatrixLoader extends StatefulWidget {
  const MonolithSignalMatrixLoader({
    super.key,
    this.label = 'PROBING HARDWARE TELEMETRY',
  });

  final String label;

  @override
  State<MonolithSignalMatrixLoader> createState() =>
      _MonolithSignalMatrixLoaderState();
}

class _MonolithSignalMatrixLoaderState extends State<MonolithSignalMatrixLoader>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  static const _delays = [0.0, 0.12, 0.24, 0.12, 0.24, 0.36, 0.24, 0.36, 0.48];

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1150),
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            color: isDark
                ? Colors.white.withValues(alpha: 0.05)
                : Colors.black.withValues(alpha: 0.04),
            border: Border.all(
              color: LuminaColors.accentCyan.withValues(alpha: 0.35),
            ),
          ),
          alignment: Alignment.center,
          child: AnimatedBuilder(
            animation: _controller,
            builder: (context, _) {
              return SizedBox(
                width: 24,
                height: 24,
                child: GridView.builder(
                  physics: const NeverScrollableScrollPhysics(),
                  padding: EdgeInsets.zero,
                  itemCount: 9,
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 3,
                    mainAxisSpacing: 4,
                    crossAxisSpacing: 4,
                  ),
                  itemBuilder: (_, idx) {
                    final phase =
                        (_controller.value + _delays[idx]) % 1.0;
                    final wave = 0.5 - 0.5 * math.cos(phase * 2 * math.pi);
                    return Opacity(
                      opacity: 0.18 + 0.82 * wave,
                      child: Transform.scale(
                        scale: 0.8 + 0.3 * wave,
                        child: Container(
                          decoration: BoxDecoration(
                            color: LuminaColors.accentCyan,
                            borderRadius: BorderRadius.circular(1.5),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 12),
        UiText(
          widget.label,
          style: TextStyle(
            fontSize: 11,
            fontFamily: 'Consolas',
            letterSpacing: 1.2,
            color: isDark ? Colors.white60 : Colors.black54,
          ),
        ),
      ],
    );
  }
}

class MonolithTactileCopyField extends StatefulWidget {
  const MonolithTactileCopyField({
    super.key,
    required this.value,
    this.label,
    this.copyPayload,
    this.onCopied,
  });

  final String value;
  final String? label;
  final String? copyPayload;
  final VoidCallback? onCopied;

  @override
  State<MonolithTactileCopyField> createState() =>
      _MonolithTactileCopyFieldState();
}

class _MonolithTactileCopyFieldState extends State<MonolithTactileCopyField>
    with SingleTickerProviderStateMixin {
  bool _copied = false;
  Timer? _resetTimer;
  late final AnimationController _sweep;

  @override
  void initState() {
    super.initState();
    _sweep = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 580),
    );
  }

  @override
  void dispose() {
    _resetTimer?.cancel();
    _sweep.dispose();
    super.dispose();
  }

  Future<void> _triggerCopy() async {
    await Clipboard.setData(
      ClipboardData(text: context.ui(widget.copyPayload ?? widget.value)),
    );
    if (!mounted) return;
    _resetTimer?.cancel();
    setState(() => _copied = true);
    _sweep.forward(from: 0);
    widget.onCopied?.call();
    _resetTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.label != null) ...[
          UiText(
            widget.label!,
            style: TextStyle(
              fontSize: 10,
              fontFamily: 'Consolas',
              letterSpacing: 1.1,
              fontWeight: FontWeight.w700,
              color: isDark ? Colors.white54 : Colors.black54,
            ),
          ),
          const SizedBox(height: 5),
        ],
        AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          decoration: BoxDecoration(
            color: isDark
                ? Colors.white.withValues(alpha: 0.045)
                : Colors.black.withValues(alpha: 0.04),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: _copied
                  ? LuminaColors.accentCyan
                  : (isDark ? Colors.white12 : Colors.black12),
            ),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(9),
            child: Stack(
              children: [
                AnimatedBuilder(
                  animation: _sweep,
                  builder: (context, _) {
                    if (!_sweep.isAnimating) return const SizedBox.shrink();
                    final x = -1.0 + _sweep.value * 3.0;
                    return Positioned.fill(
                      child: IgnorePointer(
                        child: FractionalTranslation(
                          translation: Offset(x, 0),
                          child: Container(
                            width: 120,
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                colors: [
                                  Colors.transparent,
                                  LuminaColors.accentCyan
                                      .withValues(alpha: 0.25),
                                  Colors.transparent,
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(11, 7, 7, 7),
                  child: Row(
                    children: [
                      Expanded(
                        child: UiText(
                          widget.value,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontFamily: 'Consolas',
                            color: isDark ? Colors.white : Colors.black87,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      InkWell(
                        onTap: _triggerCopy,
                        borderRadius: BorderRadius.circular(7),
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 180),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: _copied
                                ? LuminaColors.accentCyan
                                : (isDark
                                    ? Colors.white.withValues(alpha: 0.08)
                                    : Colors.black.withValues(alpha: 0.06)),
                            borderRadius: BorderRadius.circular(7),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _copied
                                    ? Icons.check_rounded
                                    : Icons.content_copy_rounded,
                                size: 13,
                                color: _copied
                                    ? Colors.black
                                    : (isDark
                                        ? Colors.white70
                                        : Colors.black87),
                              ),
                              const SizedBox(width: 4),
                              UiText(
                                _copied ? '已复制' : '复制',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  color: _copied
                                      ? Colors.black
                                      : (isDark
                                          ? Colors.white70
                                          : Colors.black87),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
