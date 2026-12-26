import 'package:material_ui/material_ui.dart';

import '../../core/theme/lumina_theme.dart';

/// Crisp, zero-ghosting sequential studio cross-cut between top-level workspaces
/// (0: Upscaler Workbench, 1: Audio Studio).
///
/// Design properties:
/// - Forward-only 0→1 animation controller (160ms) so switching 0→1 and 1→0 share
///   mathematically identical easing (no Flutter `reverseCurve` inversion slam).
/// - Strictly sequential fade: outgoing fades 1→0 in [0.00, 0.42] (`easeInCubic`),
///   incoming fades 0→1 in [0.42, 1.00] (`easeOutCubic`) with a tiny fixed 4px
///   vertical settle — zero overlapping double-exposure, zero `Transform.scale` blur,
///   zero viewport-% horizontal motion vertigo.
/// - Each page is isolated inside a `RepaintBoundary` and composited via GPU
///   `FadeTransition` (no `Opacity` `saveLayer` rebuilds), while settled inactive
///   pages stay `Offstage` + `TickerMode(false)` so state is preserved at 0 idle cost.
class WorkspaceDeck extends StatefulWidget {
  const WorkspaceDeck({
    super.key,
    required this.activeIndex,
    required this.upscalerChild,
    required this.audioChild,
  });

  final int activeIndex;
  final Widget upscalerChild;
  final Widget audioChild;

  @override
  State<WorkspaceDeck> createState() => _WorkspaceDeckState();
}

class _WorkspaceDeckState extends State<WorkspaceDeck>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late int _fromIndex = widget.activeIndex;
  late int _toIndex = widget.activeIndex;

  // Outgoing: 1.0 -> 0.0 during [0.0, 0.42]
  late final Animation<double> _outgoingOpacity;
  // Incoming: 0.0 -> 1.0 during [0.42, 1.0]
  late final Animation<double> _incomingOpacity;
  // Subtle 4px vertical settle during [0.42, 1.0]
  late final Animation<double> _incomingOffsetY;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      value: 1.0,
      duration: const Duration(milliseconds: 160),
    );
    _outgoingOpacity = Tween<double>(begin: 1.0, end: 0.0).animate(
      CurvedAnimation(
        parent: _ctrl,
        curve: const Interval(0.0, 0.42, curve: Curves.easeInCubic),
      ),
    );
    _incomingOpacity = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _ctrl,
        curve: const Interval(0.42, 1.0, curve: Curves.easeOutCubic),
      ),
    );
    _incomingOffsetY = Tween<double>(begin: 4.0, end: 0.0).animate(
      CurvedAnimation(
        parent: _ctrl,
        curve: const Interval(0.42, 1.0, curve: Curves.easeOutCubic),
      ),
    );
    _ctrl.addStatusListener((status) {
      if (status == AnimationStatus.completed && mounted) {
        if (_fromIndex != _toIndex) {
          setState(() => _fromIndex = _toIndex);
        }
      }
    });
  }

  @override
  void didUpdateWidget(covariant WorkspaceDeck oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.activeIndex != _toIndex) {
      _fromIndex = _ctrl.isCompleted ? _toIndex : _fromIndex;
      _toIndex = widget.activeIndex;
      if (_fromIndex != _toIndex) {
        _ctrl.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Widget _buildPane(int index, Widget child) {
    final bool isTarget = index == _toIndex;
    final bool isFrom = index == _fromIndex && _fromIndex != _toIndex;
    final bool settled = _ctrl.isCompleted || _fromIndex == _toIndex;
    final bool isOffstage = settled ? !isTarget : (!isTarget && !isFrom);
    final Animation<double> opacityAnim = settled
        ? kAlwaysCompleteAnimation
        : (isFrom ? _outgoingOpacity : _incomingOpacity);

    // Keep an invariant widget-tree shape across settled/transitioning states
    // so Flutter NEVER unmounts or resets child State (waveforms, queues, playback).
    return Offstage(
      offstage: isOffstage,
      child: TickerMode(
        enabled: !isOffstage,
        child: IgnorePointer(
          ignoring: !isTarget || !settled,
          child: AnimatedBuilder(
            animation: _incomingOffsetY,
            child: FadeTransition(
              key: ValueKey('workspace-fade-$index'),
              opacity: opacityAnim,
              child: RepaintBoundary(child: child),
            ),
            builder: (context, inner) => Transform.translate(
              offset: Offset(
                0,
                (!settled && isTarget) ? _incomingOffsetY.value : 0.0,
              ),
              child: inner,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) {
        return ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: [
              _buildPane(0, widget.upscalerChild),
              _buildPane(1, widget.audioChild),
            ],
          ),
        );
      },
    );
  }
}

/// Gliding segmented pill selector for Image TTA self-ensemble (Off | 2x | 4x | 8x).
class TtaSegmentedBar extends StatelessWidget {
  const TtaSegmentedBar({
    super.key,
    required this.value,
    required this.offLabel,
    required this.isDark,
    required this.onChanged,
  });

  final int value;
  final String offLabel;
  final bool isDark;
  final ValueChanged<int> onChanged;

  static const _modes = [0, 2, 4, 8];

  @override
  Widget build(BuildContext context) {
    final idx = _modes.indexOf(value).clamp(0, _modes.length - 1);
    final alignX = -1.0 + (2.0 * idx / (_modes.length - 1));
    return Container(
      width: 132,
      height: 24,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: isDark
            ? Colors.white.withValues(alpha: 0.045)
            : Colors.black.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(
          color: isDark
              ? Colors.white.withValues(alpha: 0.09)
              : Colors.black.withValues(alpha: 0.08),
        ),
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: AnimatedAlign(
              alignment: Alignment(alignX, 0),
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              child: FractionallySizedBox(
                widthFactor: 0.25,
                heightFactor: 1.0,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: LuminaColors.accentCyan.withValues(
                      alpha: isDark ? 0.22 : 0.16,
                    ),
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(
                      color: LuminaColors.accentCyan.withValues(alpha: 0.72),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Row(
            children: [
              for (final m in _modes)
                Expanded(
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => onChanged(m),
                      child: Center(
                        child: AnimatedDefaultTextStyle(
                          duration: const Duration(milliseconds: 160),
                          curve: Curves.easeOutCubic,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: value == m
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: value == m
                                ? LuminaColors.accentCyan
                                : (isDark ? Colors.white60 : Colors.black54),
                          ),
                          child: Text(m == 0 ? offLabel : '$m×'),
                        ),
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
