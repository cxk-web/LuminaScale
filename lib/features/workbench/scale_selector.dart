import 'package:material_ui/material_ui.dart';

import '../../core/models/media_models.dart';
import '../../core/theme/lumina_theme.dart';

/// Shared animated rail for spatial scale, interpolation and performance.
/// Supports both instant tap selection and smooth continuous horizontal dragging across tiers.
class MagneticScaleSelector<T extends Object> extends StatefulWidget {
  const MagneticScaleSelector({
    super.key,
    required this.title,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
    this.subtitle,
  });

  final String title;
  final String? subtitle;
  final T? value;
  final String Function(T) label;
  final List<T> options;
  final ValueChanged<T> onChanged;

  @override
  State<MagneticScaleSelector<T>> createState() =>
      _MagneticScaleSelectorState<T>();
}

class _MagneticScaleSelectorState<T extends Object>
    extends State<MagneticScaleSelector<T>> {
  double? _dragLeft;
  bool _isDragging = false;

  void _selectFromDx(double dx, double totalWidth, {required bool dragging}) {
    if (totalWidth <= 0 || widget.options.isEmpty) return;
    final segW = totalWidth / widget.options.length;
    final clampedLeft = (dx - segW * 0.5).clamp(0.0, totalWidth - segW);
    final idx = (dx / segW).floor().clamp(0, widget.options.length - 1);
    final next = widget.options[idx];

    setState(() {
      _isDragging = dragging;
      _dragLeft = dragging ? clampedLeft : null;
    });
    if (next != widget.value) {
      widget.onChanged(next);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final value = widget.value;
    final activeIdx = value == null ? -1 : widget.options.indexOf(value);
    final neutral = value == ScaleFactor.x1 || value is PerformancePriority;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              widget.title,
              style: const TextStyle(
                fontWeight: FontWeight.w700,
                fontSize: 12.5,
              ),
            ),
            if (widget.subtitle != null) ...[
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  widget.subtitle!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: isDark ? Colors.white54 : Colors.black54,
                  ),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 6),
        Container(
          height: 34,
          padding: const EdgeInsets.all(2.5),
          decoration: BoxDecoration(
            color: isDark ? LuminaColors.darkInset : LuminaColors.lightInset,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              color: _isDragging
                  ? LuminaColors.accentCyan.withValues(alpha: 0.55)
                  : (isDark
                        ? Colors.white.withValues(alpha: 0.08)
                        : Colors.black.withValues(alpha: 0.08)),
            ),
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final totalW = constraints.maxWidth;
              final segW = totalW / widget.options.length;
              final pillLeft = _dragLeft ?? (activeIdx * segW);

              return MouseRegion(
                cursor: _isDragging
                    ? SystemMouseCursors.grabbing
                    : SystemMouseCursors.click,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (d) => _selectFromDx(
                    d.localPosition.dx,
                    totalW,
                    dragging: false,
                  ),
                  onHorizontalDragStart: (d) =>
                      _selectFromDx(d.localPosition.dx, totalW, dragging: true),
                  onHorizontalDragUpdate: (d) =>
                      _selectFromDx(d.localPosition.dx, totalW, dragging: true),
                  onHorizontalDragEnd: (_) => setState(() {
                    _isDragging = false;
                    _dragLeft = null;
                  }),
                  onHorizontalDragCancel: () => setState(() {
                    _isDragging = false;
                    _dragLeft = null;
                  }),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      if (activeIdx >= 0)
                        AnimatedPositioned(
                          duration: _isDragging
                              ? Duration.zero
                              : const Duration(milliseconds: 190),
                          curve: Curves.easeOutCubic,
                          left: pillLeft,
                          top: 0,
                          bottom: 0,
                          width: segW,
                          child: Container(
                            decoration: BoxDecoration(
                              color: neutral
                                  ? (isDark
                                        ? const Color(0xFF282D38)
                                        : Colors.white)
                                  : LuminaColors.accentCyan,
                              borderRadius: BorderRadius.circular(6.5),
                              border: Border.all(
                                color: neutral
                                    ? (isDark
                                          ? Colors.white.withValues(alpha: 0.10)
                                          : Colors.black.withValues(
                                              alpha: 0.08,
                                            ))
                                    : Colors.white.withValues(alpha: 0.14),
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(
                                    alpha: isDark ? 0.24 : 0.08,
                                  ),
                                  blurRadius: 4,
                                  offset: const Offset(0, 1),
                                ),
                              ],
                            ),
                          ),
                        ),
                      Row(
                        children: [
                          for (final opt in widget.options)
                            Expanded(
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (opt is PerformancePriority &&
                                        opt == value) ...[
                                      Icon(
                                        Icons.circle,
                                        size: 6,
                                        color: switch (opt) {
                                          PerformancePriority.quality =>
                                            LuminaColors.accentCyan,
                                          PerformancePriority.balanced =>
                                            LuminaColors.accentTeal,
                                          PerformancePriority.speed =>
                                            LuminaColors.safeGreen,
                                        },
                                      ),
                                      const SizedBox(width: 5),
                                    ],
                                    Text(
                                      widget.label(opt),
                                      style: TextStyle(
                                        fontWeight: opt == widget.value
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                        fontSize: 12,
                                        color: opt == widget.value
                                            ? (neutral && !isDark
                                                  ? Colors.black87
                                                  : Colors.white)
                                            : (isDark
                                                  ? Colors.white60
                                                  : Colors.black54),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
