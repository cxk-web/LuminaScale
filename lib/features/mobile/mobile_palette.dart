import 'dart:ui';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Original LuminaScale "Optical Prism Studio" mobile design tokens.
/// Light mode: Warm architectural alabaster + porcelain cards + prism indigo/cyan accent.
/// Dark mode: Deep obsidian darkroom + luminous slate cards + electric prism highlights.
@immutable
class MobilePalette {
  const MobilePalette({
    required this.isDark,
    required this.canvas,
    required this.card,
    required this.cardBorder,
    required this.track,
    required this.accent,
    required this.accentLight,
    required this.accentSoft,
    required this.cyan,
    required this.cyanSoft,
    required this.active,
    required this.onActive,
    required this.textPrimary,
    required this.textSecondary,
    required this.switchOffBorder,
    required this.outline,
    required this.dockBg,
    required this.dockRim,
    required this.dockActivePill,
    required this.dockActiveText,
    required this.dockInactiveText,
    required this.success,
    required this.successSoft,
    required this.warning,
    required this.danger,
    required this.dangerSoft,
  });

  final bool isDark;
  final Color canvas;
  final Color card;
  final Color cardBorder;
  final Color track;
  final Color accent;
  final Color accentLight;
  final Color accentSoft;
  final Color cyan;
  final Color cyanSoft;
  final Color active;
  final Color onActive;
  final Color textPrimary;
  final Color textSecondary;
  final Color switchOffBorder;
  final Color outline;
  final Color dockBg;
  final Color dockRim;
  final Color dockActivePill;
  final Color dockActiveText;
  final Color dockInactiveText;
  final Color success;
  final Color successSoft;
  final Color warning;
  final Color danger;
  final Color dangerSoft;

  LinearGradient get prismGradient => LinearGradient(
        colors: isDark
            ? const [Color(0xFF4F46E5), Color(0xFF6366F1), Color(0xFF0EA5E9)]
            : const [Color(0xFF3730A3), Color(0xFF4F46E5), Color(0xFF0284C7)],
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
      );

  static const light = MobilePalette(
    isDark: false,
    canvas: Color(0xFFF2F1EC), // Warm architectural alabaster
    card: Color(0xFFFFFFFF),
    cardBorder: Color(0xFFE6E3DA),
    track: Color(0xFFECEAE3),
    accent: Color(0xFF4338CA), // Optical cobalt-indigo
    accentLight: Color(0xFF6366F1),
    accentSoft: Color(0xFFEEF0FF),
    cyan: Color(0xFF0891B2),
    cyanSoft: Color(0xFFECFEFF),
    active: Color(0xFF1A1E33), // Deep indigo-obsidian
    onActive: Color(0xFFFFFFFF),
    textPrimary: Color(0xFF151824),
    textSecondary: Color(0xFF64697B),
    switchOffBorder: Color(0xFF8A8F9E),
    outline: Color(0xFFDCD9CE),
    dockBg: Color(0xEC141826), // Signature Midnight Glass Floating Dock
    dockRim: Color(0xFF2B324A),
    dockActivePill: Color(0xFF4F46E5),
    dockActiveText: Color(0xFFFFFFFF),
    dockInactiveText: Color(0xFF9BA3BC),
    success: Color(0xFF0D9488),
    successSoft: Color(0xFFCCFBF1),
    warning: Color(0xFFD97706),
    danger: Color(0xFFDC2626),
    dangerSoft: Color(0xFFFEE2E2),
  );

  static const dark = MobilePalette(
    isDark: true,
    canvas: Color(0xFF0B0D14), // Obsidian optical darkroom
    card: Color(0xFF131722),
    cardBorder: Color(0xFF22293D),
    track: Color(0xFF1C2131),
    accent: Color(0xFF6366F1),
    accentLight: Color(0xFF818CF8),
    accentSoft: Color(0xFF1E2246),
    cyan: Color(0xFF38BDF8),
    cyanSoft: Color(0xFF11293C),
    active: Color(0xFF4F46E5),
    onActive: Color(0xFFFFFFFF),
    textPrimary: Color(0xFFF3F5FA),
    textSecondary: Color(0xFF949DB5),
    switchOffBorder: Color(0xFF56607A),
    outline: Color(0xFF2B334A),
    dockBg: Color(0xEB181D2D),
    dockRim: Color(0xFF323C59),
    dockActivePill: Color(0xFF6366F1),
    dockActiveText: Color(0xFFFFFFFF),
    dockInactiveText: Color(0xFF8D97B3),
    success: Color(0xFF2DD4BF),
    successSoft: Color(0xFF103130),
    warning: Color(0xFFF59E0B),
    danger: Color(0xFFF87171),
    dangerSoft: Color(0xFF3A1920),
  );

  static MobilePalette of(BuildContext context) {
    return Theme.of(context).brightness == Brightness.dark ? dark : light;
  }
}

/// Architectural optical card with subtle warm/obsidian hairline border.
class MobileCard extends StatelessWidget {
  const MobileCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.symmetric(horizontal: 18, vertical: 18),
    this.onTap,
    this.radius = 22,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    final inner = Padding(padding: padding, child: child);
    return Container(
      decoration: BoxDecoration(
        color: p.card,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: p.cardBorder, width: 1),
        boxShadow: p.isDark
            ? null
            : [
                BoxShadow(
                  color: const Color(0xFF1A1E33).withValues(alpha: 0.035),
                  blurRadius: 14,
                  offset: const Offset(0, 4),
                ),
              ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Material(
        color: Colors.transparent,
        child: onTap != null
            ? InkWell(
                onTap: onTap,
                splashColor: p.accent.withValues(alpha: 0.06),
                highlightColor: p.accent.withValues(alpha: 0.03),
                child: inner,
              )
            : inner,
      ),
    );
  }
}

/// Section title with a subtle vertical prism bar accent.
class MobileCardTitle extends StatelessWidget {
  const MobileCardTitle(this.title, {super.key, this.trailing, this.subtitle});

  final String title;
  final String? subtitle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Container(
          width: 3.5,
          height: 16,
          decoration: BoxDecoration(
            gradient: p.prismGradient,
            borderRadius: BorderRadius.circular(99),
          ),
        ),
        const SizedBox(width: 9),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 16.5,
                  fontWeight: FontWeight.w700,
                  color: p.textPrimary,
                  letterSpacing: -0.2,
                ),
              ),
              if (subtitle != null && subtitle!.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  subtitle!,
                  style: TextStyle(fontSize: 12, color: p.textSecondary),
                ),
              ],
            ],
          ),
        ),
        ?trailing,
      ],
    );
  }
}

/// Tactile optical multiplier tile deck (e.g. 2× 清晰 / 3× 超清 / 4× 极致).
class MobileScaleTileDeck<T> extends StatelessWidget {
  const MobileScaleTileDeck({
    super.key,
    required this.options,
    required this.value,
    required this.onChanged,
  });

  final List<({T value, String primary, String caption})> options;
  final T value;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return Row(
      children: [
        for (int i = 0; i < options.length; i++) ...[
          if (i > 0) const SizedBox(width: 9),
          Expanded(
            child: _ScaleTileItem(
              primary: options[i].primary,
              caption: options[i].caption,
              selected: options[i].value == value,
              palette: p,
              onTap: () => onChanged(options[i].value),
            ),
          ),
        ],
      ],
    );
  }
}

class _ScaleTileItem extends StatelessWidget {
  const _ScaleTileItem({
    required this.primary,
    required this.caption,
    required this.selected,
    required this.palette,
    required this.onTap,
  });

  final String primary;
  final String caption;
  final bool selected;
  final MobilePalette palette;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = palette;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
        decoration: BoxDecoration(
          color: selected ? p.accentSoft : p.track,
          borderRadius: BorderRadius.circular(15),
          border: Border.all(
            color: selected ? p.accent : Colors.transparent,
            width: 1.6,
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (selected) ...[
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: p.accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                ],
                Text(
                  primary,
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.3,
                    color: selected ? p.accent : p.textPrimary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Text(
              caption,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: selected
                    ? p.accent.withValues(alpha: 0.85)
                    : p.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class MobileSegmentOption<T> {
  const MobileSegmentOption(this.value, this.label);
  final T value;
  final String label;
}

/// Prism-styled segmented control with a shared spring-gliding active pill
/// supporting both tap and real-time horizontal finger-drag scrubbing.
class MobileSegmentedPill<T> extends StatefulWidget {
  const MobileSegmentedPill({
    super.key,
    required this.options,
    required this.value,
    required this.onChanged,
    this.height = 42,
  });

  final List<MobileSegmentOption<T>> options;
  final T value;
  final ValueChanged<T> onChanged;
  final double height;

  @override
  State<MobileSegmentedPill<T>> createState() => _MobileSegmentedPillState<T>();
}

class _MobileSegmentedPillState<T> extends State<MobileSegmentedPill<T>> {
  bool _dragging = false;
  double _dragLeft = 0.0;
  int _dragIndex = 0;
  int _dragStartIndex = 0;
  int _lastCommittedIndex = -1;

  int get _selectedIndex {
    final idx = widget.options.indexWhere((o) => o.value == widget.value);
    return idx < 0 ? 0 : idx;
  }

  void _selectIndex(int idx, {bool fromDrag = false}) {
    if (idx < 0 || idx >= widget.options.length) return;
    if (fromDrag) {
      if (idx == _lastCommittedIndex) return;
      _lastCommittedIndex = idx;
      HapticFeedback.selectionClick();
      widget.onChanged(widget.options[idx].value);
      return;
    }
    final nextVal = widget.options[idx].value;
    if (nextVal != widget.value) {
      HapticFeedback.selectionClick();
      widget.onChanged(nextVal);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    final count = widget.options.length;
    if (count == 0) return const SizedBox.shrink();
    final activeIdx = _dragging ? _dragIndex : _selectedIndex;

    return Container(
      height: widget.height,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: p.track,
        borderRadius: BorderRadius.circular(14),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final trackW = constraints.maxWidth;
          final slotW = trackW / count;
          final maxLeft = (trackW - slotW).clamp(0.0, double.infinity);
          final targetLeft = _dragging
              ? _dragLeft.clamp(0.0, maxLeft)
              : (_selectedIndex * slotW).clamp(0.0, maxLeft);

          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) {
              final idx =
                  (details.localPosition.dx / slotW).floor().clamp(0, count - 1);
              _selectIndex(idx);
            },
            onHorizontalDragStart: (details) {
              final x = details.localPosition.dx;
              final startIdx = _selectedIndex;
              final curLeft = startIdx * slotW;
              // Keep exact grab position if user grabs inside the active pill;
              // otherwise center pill smoothly under their finger.
              final insideActive = x >= curLeft && x <= curLeft + slotW;
              final startLeft = insideActive
                  ? curLeft
                  : (x - slotW / 2).clamp(0.0, maxLeft);
              final idx =
                  ((startLeft + slotW / 2) / slotW).floor().clamp(0, count - 1);
              _dragStartIndex = startIdx;
              _lastCommittedIndex = startIdx;
              setState(() {
                _dragging = true;
                _dragLeft = startLeft;
                _dragIndex = idx;
              });
              _selectIndex(idx, fromDrag: true);
            },
            onHorizontalDragUpdate: (details) {
              if (!_dragging) return;
              final nextLeft = (_dragLeft + details.delta.dx).clamp(0.0, maxLeft);
              final idx =
                  ((nextLeft + slotW / 2) / slotW).floor().clamp(0, count - 1);
              setState(() {
                _dragLeft = nextLeft;
                _dragIndex = idx;
              });
              _selectIndex(idx, fromDrag: true);
            },
            onHorizontalDragEnd: (_) {
              if (!_dragging) return;
              final finalIdx = _dragIndex;
              setState(() => _dragging = false);
              _selectIndex(finalIdx, fromDrag: true);
            },
            onHorizontalDragCancel: () {
              if (!_dragging) return;
              final restoreIdx = _dragStartIndex;
              setState(() => _dragging = false);
              _selectIndex(restoreIdx, fromDrag: true);
            },
            child: Stack(
              children: [
                AnimatedPositioned(
                  duration: _dragging
                      ? Duration.zero
                      : const Duration(milliseconds: 260),
                  curve: Curves.easeOutBack,
                  left: targetLeft,
                  top: 0,
                  bottom: 0,
                  width: slotW,
                  child: AnimatedScale(
                    duration: const Duration(milliseconds: 140),
                    scale: _dragging ? 0.97 : 1.0,
                    child: Container(
                      decoration: BoxDecoration(
                        color: p.active,
                        borderRadius: BorderRadius.circular(11),
                        boxShadow: _dragging
                            ? [
                                BoxShadow(
                                  color: p.active.withValues(alpha: 0.28),
                                  blurRadius: 8,
                                  offset: const Offset(0, 2),
                                ),
                              ]
                            : null,
                      ),
                    ),
                  ),
                ),
                Row(
                  children: [
                    for (int i = 0; i < count; i++)
                      Expanded(
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            child: AnimatedDefaultTextStyle(
                              duration: const Duration(milliseconds: 150),
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: i == activeIdx
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: i == activeIdx
                                    ? p.onActive
                                    : p.textSecondary,
                              ),
                              child: Text(
                                widget.options[i].label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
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
        },
      ),
    );
  }
}

class MobileInlineSegmentRow<T> extends StatelessWidget {
  const MobileInlineSegmentRow({
    super.key,
    required this.label,
    required this.options,
    required this.value,
    required this.onChanged,
    this.onHelp,
    this.pillFlex = 62,
  });

  final String label;
  final List<MobileSegmentOption<T>> options;
  final T value;
  final ValueChanged<T> onChanged;
  final VoidCallback? onHelp;
  final int pillFlex;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            flex: 100 - pillFlex,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w500,
                      color: p.textPrimary,
                    ),
                  ),
                ),
                if (onHelp != null) MobileHelpButton(onTap: onHelp!),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: pillFlex,
            child: MobileSegmentedPill<T>(
              options: options,
              value: value,
              onChanged: onChanged,
            ),
          ),
        ],
      ),
    );
  }
}

class MobileStackedSegmentBlock<T> extends StatelessWidget {
  const MobileStackedSegmentBlock({
    super.key,
    required this.label,
    required this.options,
    required this.value,
    required this.onChanged,
    this.onHelp,
  });

  final String label;
  final List<MobileSegmentOption<T>> options;
  final T value;
  final ValueChanged<T> onChanged;
  final VoidCallback? onHelp;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w500,
                  color: p.textPrimary,
                ),
              ),
              if (onHelp != null) MobileHelpButton(onTap: onHelp!),
            ],
          ),
          const SizedBox(height: 9),
          MobileSegmentedPill<T>(
            options: options,
            value: value,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }
}

class MobileHelpButton extends StatelessWidget {
  const MobileHelpButton({super.key, required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(99),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Icon(
          Icons.help_outline_rounded,
          size: 17.5,
          color: p.textSecondary,
        ),
      ),
    );
  }
}

class MobileSwitchRow extends StatelessWidget {
  const MobileSwitchRow({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.subtitle,
  });

  final String label;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return InkWell(
      onTap: () => onChanged(!value),
      borderRadius: BorderRadius.circular(12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w500,
                        color: p.textPrimary,
                      ),
                    ),
                    if (subtitle != null && subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle!,
                        style: TextStyle(
                          fontSize: 12,
                          color: p.textSecondary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 12),
              MobileMonoSwitch(value: value, onChanged: onChanged),
            ],
          ),
        ),
      ),
    );
  }
}

/// Optical indigo-accented toggle switch supporting tap and left/right drag.
class MobileMonoSwitch extends StatelessWidget {
  const MobileMonoSwitch({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return GestureDetector(
      onTap: () {
        HapticFeedback.selectionClick();
        onChanged(!value);
      },
      onHorizontalDragUpdate: (details) {
        if (details.delta.dx > 3 && !value) {
          HapticFeedback.selectionClick();
          onChanged(true);
        } else if (details.delta.dx < -3 && value) {
          HapticFeedback.selectionClick();
          onChanged(false);
        }
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 170),
        curve: Curves.easeOutCubic,
        width: 50,
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 3),
        decoration: BoxDecoration(
          color: value ? p.accent : p.track,
          borderRadius: BorderRadius.circular(99),
          border: Border.all(
            color: value ? p.accent : p.switchOffBorder,
            width: 1.6,
          ),
        ),
        child: AnimatedAlign(
          duration: const Duration(milliseconds: 170),
          curve: Curves.easeOutCubic,
          alignment: value ? Alignment.centerRight : Alignment.centerLeft,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 170),
            width: value ? 22 : 16,
            height: value ? 22 : 16,
            margin: EdgeInsets.symmetric(horizontal: value ? 0 : 2),
            decoration: BoxDecoration(
              color: value ? Colors.white : p.switchOffBorder,
              shape: BoxShape.circle,
            ),
          ),
        ),
      ),
    );
  }
}

/// Flush right-aligned disclosure row.
class MobileDisclosureRow extends StatelessWidget {
  const MobileDisclosureRow({
    super.key,
    required this.label,
    this.value,
    this.onTap,
    this.onHelp,
    this.showChevron = true,
    this.valueAccent = false,
  });

  final String label;
  final String? value;
  final VoidCallback? onTap;
  final VoidCallback? onHelp;
  final bool showChevron;
  final bool valueAccent;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Row(
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w500,
                    color: p.textPrimary,
                  ),
                ),
                if (onHelp != null) MobileHelpButton(onTap: onHelp!),
              ],
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (value != null && value!.isNotEmpty)
                    Flexible(
                      child: Text(
                        value!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight:
                              valueAccent ? FontWeight.w600 : FontWeight.w400,
                          color: valueAccent ? p.accent : p.textSecondary,
                        ),
                      ),
                    ),
                  if (showChevron) ...[
                    const SizedBox(width: 4),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 19,
                      color: p.textSecondary,
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class MobileIconTileRow extends StatelessWidget {
  const MobileIconTileRow({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.accentTile = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool accentTile;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: accentTile ? p.accentSoft : p.track,
                borderRadius: BorderRadius.circular(13),
              ),
              child: Icon(
                icon,
                size: 20,
                color: accentTile ? p.accent : p.textPrimary,
              ),
            ),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: p.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 12,
                      color: p.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            Icon(Icons.chevron_right_rounded, size: 19, color: p.textSecondary),
          ],
        ),
      ),
    );
  }
}

class MobileSliderRow extends StatelessWidget {
  const MobileSliderRow({
    super.key,
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.valueLabel,
    required this.onChanged,
    this.divisions,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final int? divisions;
  final String valueLabel;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 82,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w500,
                color: p.textPrimary,
              ),
            ),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                activeTrackColor: p.accent,
                inactiveTrackColor: p.track,
                thumbColor: p.accent,
                overlayColor: p.accent.withValues(alpha: 0.14),
                trackHeight: 4,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7.5),
              ),
              child: Slider(
                value: value.clamp(min, max),
                min: min,
                max: max,
                divisions: divisions,
                onChanged: onChanged,
              ),
            ),
          ),
          SizedBox(
            width: 38,
            child: Text(
              valueLabel,
              textAlign: TextAlign.end,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                color: p.accent,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Signature Lumina Prism Gradient Primary CTA button.
class MobilePrimaryButton extends StatelessWidget {
  const MobilePrimaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.destructive = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    final enabled = onPressed != null;
    return Container(
      height: 52,
      width: double.infinity,
      decoration: BoxDecoration(
        gradient: !enabled
            ? null
            : destructive
                ? LinearGradient(
                    colors: [p.danger, p.danger.withValues(alpha: 0.85)],
                  )
                : p.prismGradient,
        color: enabled ? null : p.track,
        borderRadius: BorderRadius.circular(16),
        boxShadow: enabled
            ? [
                BoxShadow(
                  color: (destructive ? p.danger : p.accent)
                      .withValues(alpha: p.isDark ? 0.35 : 0.24),
                  blurRadius: 16,
                  offset: const Offset(0, 6),
                ),
              ]
            : null,
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onPressed,
          borderRadius: BorderRadius.circular(16),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (icon != null) ...[
                Icon(
                  icon,
                  size: 19,
                  color: enabled ? Colors.white : p.textSecondary,
                ),
                const SizedBox(width: 8),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.2,
                  color: enabled ? Colors.white : p.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class MobileSecondaryButton extends StatelessWidget {
  const MobileSecondaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    return SizedBox(
      height: 44,
      child: OutlinedButton(
        onPressed: onPressed,
        style: OutlinedButton.styleFrom(
          backgroundColor: p.card,
          foregroundColor: p.textPrimary,
          side: BorderSide(color: p.outline, width: 1),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 17),
              const SizedBox(width: 6),
            ],
            Text(
              label,
              style: const TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Responsive studio container adapting cleanly across:
/// - Compact phones (<360dp): tighter 12dp margins
/// - Standard phones (360-599dp): single-column vertical flow
/// - Foldables / Tablets / Landscape (>=600dp): centered 2-column studio split (max 1040dp)
class MobileResponsiveTabLayout extends StatelessWidget {
  const MobileResponsiveTabLayout({
    super.key,
    required this.storageKeyId,
    required this.primaryColumn,
    required this.secondaryColumn,
  });

  final String storageKeyId;
  final List<Widget> primaryColumn;
  final List<Widget> secondaryColumn;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        final w = box.maxWidth;
        final isCompact = w < 360;
        final isWide = w >= 620;
        final hPad = isCompact ? 12.0 : (isWide ? 24.0 : 16.0);

        if (!isWide) {
          return ListView(
            key: PageStorageKey<String>(storageKeyId),
            physics: const BouncingScrollPhysics(
              parent: AlwaysScrollableScrollPhysics(),
            ),
            padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 118),
            children: [
              ...primaryColumn,
              const SizedBox(height: 12),
              ...secondaryColumn,
            ],
          );
        }

        return SingleChildScrollView(
          key: PageStorageKey<String>('${storageKeyId}_wide'),
          physics: const BouncingScrollPhysics(
            parent: AlwaysScrollableScrollPhysics(),
          ),
          padding: EdgeInsets.fromLTRB(hPad, 6, hPad, 118),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1040),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 5,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: primaryColumn,
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    flex: 6,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: secondaryColumn,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Signature Midnight-Glass Floating Optical Dock with fluid spring-gliding
/// prism indicator, real-time finger-tracking horizontal drag scrubbing,
/// bouncy icon elevation, haptic detents, RepaintBoundary isolation for 120Hz
/// scrolling, and centered max-width on tablets/foldables.
class MobileBottomNavCapsule extends StatefulWidget {
  const MobileBottomNavCapsule({
    super.key,
    required this.currentIndex,
    required this.onTap,
  });

  final int currentIndex;
  final ValueChanged<int> onTap;

  @override
  State<MobileBottomNavCapsule> createState() => _MobileBottomNavCapsuleState();
}

class _MobileBottomNavCapsuleState extends State<MobileBottomNavCapsule> {
  static const _items = <(IconData, IconData, String)>[
    (Icons.auto_fix_high_outlined, Icons.auto_fix_high_rounded, '图片超分'),
    (Icons.slow_motion_video_rounded, Icons.slow_motion_video_rounded, '视频补帧'),
    (Icons.hd_outlined, Icons.hd_rounded, '视频超分'),
    (Icons.tune_rounded, Icons.tune_rounded, '工坊设置'),
  ];

  bool _dragging = false;
  double _dragLeft = 0.0;
  int _dragIndex = 0;
  int _dragStartIndex = 0;
  int _lastCommittedIndex = -1;

  void _selectTab(int idx, {bool fromDrag = false}) {
    final clamped = idx.clamp(0, _items.length - 1);
    if (fromDrag) {
      if (clamped == _lastCommittedIndex) return;
      _lastCommittedIndex = clamped;
      HapticFeedback.selectionClick();
      widget.onTap(clamped);
      return;
    }
    if (clamped != widget.currentIndex) {
      HapticFeedback.selectionClick();
      widget.onTap(clamped);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = MobilePalette.of(context);
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final screenW = MediaQuery.sizeOf(context).width;
    final hMargin = screenW < 360 ? 12.0 : 18.0;
    final activeIdx = _dragging ? _dragIndex : widget.currentIndex;

    return RepaintBoundary(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          hMargin,
          0,
          hMargin,
          bottomInset > 0 ? bottomInset + 8 : 14,
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Container(
            height: 68,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(27),
              boxShadow: [
                BoxShadow(
                  color: const Color(0xFF0B0E1D)
                      .withValues(alpha: p.isDark ? 0.58 : 0.26),
                  blurRadius: 26,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(27),
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
                child: Container(
                  padding: const EdgeInsets.all(5),
                  decoration: BoxDecoration(
                    color: p.dockBg,
                    borderRadius: BorderRadius.circular(27),
                    border: Border.all(color: p.dockRim, width: 1),
                  ),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final count = _items.length;
                      final trackW = constraints.maxWidth;
                      final slotW = trackW / count;
                      final maxLeft =
                          (trackW - slotW).clamp(0.0, double.infinity);
                      final targetLeft = _dragging
                          ? _dragLeft.clamp(0.0, maxLeft)
                          : (widget.currentIndex * slotW).clamp(0.0, maxLeft);

                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTapUp: (details) {
                          final idx = (details.localPosition.dx / slotW)
                              .floor()
                              .clamp(0, count - 1);
                          _selectTab(idx);
                        },
                        onHorizontalDragStart: (details) {
                          final x = details.localPosition.dx;
                          final startIdx = widget.currentIndex;
                          final curLeft = startIdx * slotW;
                          final insideActive =
                              x >= curLeft && x <= curLeft + slotW;
                          final startLeft = insideActive
                              ? curLeft
                              : (x - slotW / 2).clamp(0.0, maxLeft);
                          final idx = ((startLeft + slotW / 2) / slotW)
                              .floor()
                              .clamp(0, count - 1);
                          _dragStartIndex = startIdx;
                          _lastCommittedIndex = startIdx;
                          setState(() {
                            _dragging = true;
                            _dragLeft = startLeft;
                            _dragIndex = idx;
                          });
                          _selectTab(idx, fromDrag: true);
                        },
                        onHorizontalDragUpdate: (details) {
                          if (!_dragging) return;
                          final nextLeft = (_dragLeft + details.delta.dx)
                              .clamp(0.0, maxLeft);
                          final idx = ((nextLeft + slotW / 2) / slotW)
                              .floor()
                              .clamp(0, count - 1);
                          setState(() {
                            _dragLeft = nextLeft;
                            _dragIndex = idx;
                          });
                          _selectTab(idx, fromDrag: true);
                        },
                        onHorizontalDragEnd: (_) {
                          if (!_dragging) return;
                          final finalIdx = _dragIndex;
                          setState(() => _dragging = false);
                          _selectTab(finalIdx, fromDrag: true);
                        },
                        onHorizontalDragCancel: () {
                          if (!_dragging) return;
                          final restoreIdx = _dragStartIndex;
                          setState(() => _dragging = false);
                          _selectTab(restoreIdx, fromDrag: true);
                        },
                        child: Stack(
                          children: [
                            // Fluid finger-tracking & spring-gliding optical prism pill
                            AnimatedPositioned(
                              duration: _dragging
                                  ? Duration.zero
                                  : const Duration(milliseconds: 340),
                              curve: Curves.easeOutBack,
                              left: targetLeft,
                              top: 0,
                              bottom: 0,
                              width: slotW,
                              child: AnimatedScale(
                                duration: const Duration(milliseconds: 140),
                                scale: _dragging ? 1.03 : 1.0,
                                child: Container(
                                  decoration: BoxDecoration(
                                    gradient: p.prismGradient,
                                    borderRadius: BorderRadius.circular(21),
                                    boxShadow: [
                                      BoxShadow(
                                        color: p.accentLight.withValues(
                                          alpha: _dragging ? 0.58 : 0.42,
                                        ),
                                        blurRadius: _dragging ? 18 : 14,
                                        offset: const Offset(0, 2),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            // Interactive tab targets with spring scale + lift
                            Row(
                              children: [
                                for (int i = 0; i < count; i++)
                                  Expanded(
                                    child: _DockTabItem(
                                      icon: i == activeIdx
                                          ? _items[i].$2
                                          : _items[i].$1,
                                      label: _items[i].$3,
                                      selected: i == activeIdx,
                                      activeColor: p.dockActiveText,
                                      inactiveColor: p.dockInactiveText,
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DockTabItem extends StatelessWidget {
  const _DockTabItem({
    required this.icon,
    required this.label,
    required this.selected,
    required this.activeColor,
    required this.inactiveColor,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final Color activeColor;
  final Color inactiveColor;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        AnimatedSlide(
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutBack,
          offset: selected ? const Offset(0, -0.06) : Offset.zero,
          child: AnimatedScale(
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutBack,
            scale: selected ? 1.14 : 0.96,
            child: Icon(
              icon,
              size: 21,
              color: selected ? activeColor : inactiveColor,
            ),
          ),
        ),
        const SizedBox(height: 3),
        AnimatedDefaultTextStyle(
          duration: const Duration(milliseconds: 200),
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? activeColor : inactiveColor,
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

/// Unified-layer bottom sheet option picker sharing exact Optical Prism tokens.
Future<T?> showMobileOptionSheet<T>({
  required BuildContext context,
  required String title,
  required List<({T value, String title, String? subtitle, String? badge})> options,
  required T current,
}) {
  final p = MobilePalette.of(context);
  return showModalBottomSheet<T>(
    context: context,
    backgroundColor: p.canvas,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) {
      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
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
              const SizedBox(height: 16),
              MobileCardTitle(title),
              const SizedBox(height: 14),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final opt in options)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 9),
                          child: InkWell(
                            onTap: () => Navigator.of(ctx).pop(opt.value),
                            borderRadius: BorderRadius.circular(18),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 15,
                                vertical: 13,
                              ),
                              decoration: BoxDecoration(
                                color: opt.value == current
                                    ? p.accentSoft
                                    : p.card,
                                borderRadius: BorderRadius.circular(18),
                                border: Border.all(
                                  color: opt.value == current
                                      ? p.accent
                                      : p.cardBorder,
                                  width: opt.value == current ? 1.5 : 1,
                                ),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Flexible(
                                              child: Text(
                                                opt.title,
                                                style: TextStyle(
                                                  fontSize: 14.5,
                                                  fontWeight: FontWeight.w700,
                                                  color: p.textPrimary,
                                                ),
                                              ),
                                            ),
                                            if (opt.badge != null) ...[
                                              const SizedBox(width: 8),
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                  horizontal: 7,
                                                  vertical: 2,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: p.accent,
                                                  borderRadius:
                                                      BorderRadius.circular(6),
                                                ),
                                                child: Text(
                                                  opt.badge!,
                                                  style: const TextStyle(
                                                    fontSize: 10,
                                                    fontWeight: FontWeight.w700,
                                                    color: Colors.white,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ],
                                        ),
                                        if (opt.subtitle != null &&
                                            opt.subtitle!.isNotEmpty) ...[
                                          const SizedBox(height: 3),
                                          Text(
                                            opt.subtitle!,
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              color: p.textSecondary,
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                  if (opt.value == current)
                                    Icon(
                                      Icons.check_circle_rounded,
                                      size: 20,
                                      color: p.accent,
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

Future<void> showMobileHelpSheet(
  BuildContext context, {
  required String title,
  required String body,
}) {
  final p = MobilePalette.of(context);
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: p.canvas,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) => SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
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
            const SizedBox(height: 16),
            MobileCardTitle(title),
            const SizedBox(height: 12),
            MobileCard(
              padding: const EdgeInsets.all(16),
              child: Text(
                body,
                style: TextStyle(
                  fontSize: 14,
                  height: 1.6,
                  color: p.textSecondary,
                ),
              ),
            ),
            const SizedBox(height: 16),
            MobilePrimaryButton(
              label: '知道了',
              onPressed: () => Navigator.of(ctx).pop(),
            ),
          ],
        ),
      ),
    ),
  );
}
