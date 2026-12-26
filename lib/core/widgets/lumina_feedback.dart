import 'hud_language.dart';
import 'dart:async';
import 'dart:ui';
import 'package:material_ui/material_ui.dart';
import '../theme/lumina_theme.dart';

/// Semantic tone for floating studio toasts and confirmation dialogs.
enum LuminaToastTone {
  info,
  success,
  warning,
  error,
}

/// Cohesive, restrained floating Studio Toast HUD rendered directly in the root
/// [Overlay] — zero full-width Material SnackBar wrapper, zero ghost border,
/// and clicks outside the compact pill pass straight through to the workspace.
class LuminaToast {
  static OverlayEntry? _activeEntry;
  static VoidCallback? _activeCancel;

  static void dismiss() {
    _activeCancel?.call();
    _activeCancel = null;
    try {
      _activeEntry?.remove();
    } catch (_) {}
    _activeEntry = null;
  }

  static void show(
    BuildContext context,
    String message, {
    LuminaToastTone tone = LuminaToastTone.info,
    Duration duration = const Duration(seconds: 3),
    IconData? icon,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final (accent, defaultIcon) = _toneStyle(tone, isDark);

    // Immediately remove any previous toast so rapid clicks never stack.
    dismiss();

    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => _LuminaToastOverlayItem(
        message: message,
        accent: accent,
        icon: icon ?? defaultIcon,
        isDark: isDark,
        duration: duration,
        actionLabel: actionLabel,
        onAction: onAction,
        onRegisterCancel: (cb) {
          if (_activeEntry == entry) _activeCancel = cb;
        },
        onRemoved: () {
          if (_activeEntry == entry) {
            _activeEntry = null;
            _activeCancel = null;
          }
          try {
            if (entry.mounted) entry.remove();
          } catch (_) {}
        },
      ),
    );

    _activeEntry = entry;
    overlay.insert(entry);
  }

  static (Color, IconData) _toneStyle(LuminaToastTone tone, bool isDark) {
    switch (tone) {
      case LuminaToastTone.success:
        return (
          isDark ? LuminaColors.safeGreen : const Color(0xFF16A34A),
          Icons.check_circle_rounded,
        );
      case LuminaToastTone.warning:
        return (
          isDark ? LuminaColors.warnAmber : const Color(0xFFD97706),
          Icons.warning_amber_rounded,
        );
      case LuminaToastTone.error:
        return (
          isDark ? LuminaColors.dangerRed : const Color(0xFFDC2626),
          Icons.error_outline_rounded,
        );
      case LuminaToastTone.info:
        return (
          isDark ? LuminaColors.accentCyan : const Color(0xFF2563EB),
          Icons.info_outline_rounded,
        );
    }
  }
}

class _LuminaToastOverlayItem extends StatefulWidget {
  const _LuminaToastOverlayItem({
    required this.message,
    required this.accent,
    required this.icon,
    required this.isDark,
    required this.duration,
    this.actionLabel,
    this.onAction,
    required this.onRegisterCancel,
    required this.onRemoved,
  });

  final String message;
  final Color accent;
  final IconData icon;
  final bool isDark;
  final Duration duration;
  final String? actionLabel;
  final VoidCallback? onAction;
  final ValueChanged<VoidCallback> onRegisterCancel;
  final VoidCallback onRemoved;

  @override
  State<_LuminaToastOverlayItem> createState() =>
      _LuminaToastOverlayItemState();
}

class _LuminaToastOverlayItemState extends State<_LuminaToastOverlayItem>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _fade;
  late final Animation<Offset> _slide;
  Timer? _autoDismissTimer;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
      reverseDuration: const Duration(milliseconds: 150),
    );
    _fade = CurvedAnimation(parent: _ctrl, curve: Curves.easeOutCubic);
    _slide = Tween<Offset>(
      begin: const Offset(0, 0.28),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeOutCubic));

    widget.onRegisterCancel(_cancelTimer);
    _ctrl.forward();
    _autoDismissTimer = Timer(widget.duration, _beginClose);
  }

  void _cancelTimer() {
    _autoDismissTimer?.cancel();
    _autoDismissTimer = null;
  }

  Future<void> _beginClose() async {
    if (_closing || !mounted) return;
    _closing = true;
    _cancelTimer();
    try {
      await _ctrl.reverse();
    } catch (_) {}
    widget.onRemoved();
  }

  @override
  void dispose() {
    _cancelTimer();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bg = widget.isDark
        ? const Color(0xEB151820)
        : const Color(0xF5FFFFFF);
    final border = widget.isDark
        ? Color.lerp(Colors.white.withValues(alpha: 0.14), widget.accent, 0.24)!
        : Color.lerp(const Color(0xFFCBD5E1), widget.accent, 0.26)!;
    final fg = widget.isDark
        ? const Color(0xFFF1F5F9)
        : const Color(0xFF0F172A);

    // Align only hit-tests its compact child; left/right workspace stays clickable.
    return SafeArea(
      child: Align(
        alignment: Alignment.bottomCenter,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
          child: FadeTransition(
            opacity: _fade,
            child: SlideTransition(
              position: _slide,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 540),
                child: Material(
                  type: MaterialType.transparency,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(
                            alpha: widget.isDark ? 0.52 : 0.14,
                          ),
                          blurRadius: widget.isDark ? 24 : 18,
                          offset: const Offset(0, 8),
                        ),
                      ],
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                        child: Container(
                          padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
                          decoration: BoxDecoration(
                            color: bg,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: border, width: 1),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 26,
                                height: 26,
                                decoration: BoxDecoration(
                                  color: widget.accent.withValues(
                                    alpha: widget.isDark ? 0.16 : 0.12,
                                  ),
                                  borderRadius: BorderRadius.circular(7),
                                  border: Border.all(
                                    color: widget.accent.withValues(
                                      alpha: widget.isDark ? 0.30 : 0.24,
                                    ),
                                  ),
                                ),
                                child: Icon(
                                  widget.icon,
                                  size: 15,
                                  color: widget.accent,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Flexible(
                                child: UiText(
                                  widget.message,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: fg,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w500,
                                    height: 1.38,
                                  ),
                                ),
                              ),
                              if (widget.actionLabel != null &&
                                  widget.onAction != null) ...[
                                const SizedBox(width: 8),
                                InkWell(
                                  onTap: () {
                                    widget.onAction?.call();
                                    _beginClose();
                                  },
                                  borderRadius: BorderRadius.circular(7),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 9,
                                      vertical: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: widget.accent.withValues(
                                        alpha: widget.isDark ? 0.20 : 0.14,
                                      ),
                                      borderRadius: BorderRadius.circular(7),
                                      border: Border.all(
                                        color: widget.accent.withValues(
                                          alpha: 0.45,
                                        ),
                                      ),
                                    ),
                                    child: UiText(
                                      widget.actionLabel!,
                                      style: TextStyle(
                                        color: widget.accent,
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                              const SizedBox(width: 6),
                              InkWell(
                                onTap: _beginClose,
                                borderRadius: BorderRadius.circular(6),
                                child: Padding(
                                  padding: const EdgeInsets.all(4),
                                  child: Icon(
                                    Icons.close_rounded,
                                    size: 14,
                                    color: widget.isDark
                                        ? Colors.white38
                                        : Colors.black38,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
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

/// Cohesive Studio Confirmation Dialog (replaces generic Material AlertDialogs
/// with precision obsidian/alabaster framing and optional highlighted status card).
Future<bool?> showLuminaConfirmDialog({
  required BuildContext context,
  required String title,
  required String message,
  String? highlightLine,
  String cancelLabel = '取消',
  String? confirmLabel,
  LuminaToastTone tone = LuminaToastTone.warning,
  bool destructive = false,
  IconData? icon,
  bool barrierDismissible = true,
}) {
  return showLuminaDialog<bool>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierColor: Colors.black.withValues(alpha: 0.56),
    builder: (ctx) {
      final isDark = Theme.of(ctx).brightness == Brightness.dark;
      final accent = switch (tone) {
        LuminaToastTone.success =>
          isDark ? LuminaColors.safeGreen : const Color(0xFF16A34A),
        LuminaToastTone.warning =>
          isDark ? LuminaColors.warnAmber : const Color(0xFFD97706),
        LuminaToastTone.error =>
          isDark ? LuminaColors.dangerRed : const Color(0xFFDC2626),
        LuminaToastTone.info =>
          isDark ? LuminaColors.accentCyan : const Color(0xFF2563EB),
      };
      final resolvedIcon = icon ??
          switch (tone) {
            LuminaToastTone.success => Icons.check_circle_rounded,
            LuminaToastTone.warning => Icons.warning_amber_rounded,
            LuminaToastTone.error => Icons.error_outline_rounded,
            LuminaToastTone.info => Icons.info_outline_rounded,
          };

      final bg = isDark ? const Color(0xFF161920) : Colors.white;
      final border = isDark
          ? Colors.white.withValues(alpha: 0.12)
          : const Color(0xFFCBD5E1);
      final titleColor =
          isDark ? const Color(0xFFF8FAFC) : const Color(0xFF0F172A);
      final bodyColor =
          isDark ? const Color(0xFFCBD5E1) : const Color(0xFF334155);

      return Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 430),
          child: Container(
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: border),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.56 : 0.16),
                  blurRadius: 32,
                  offset: const Offset(0, 14),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Header
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 16, 14, 12),
                  child: Row(
                    children: [
                      Container(
                        width: 32,
                        height: 32,
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: isDark ? 0.14 : 0.11),
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(
                            color: accent.withValues(alpha: 0.30),
                          ),
                        ),
                        child: Icon(resolvedIcon, size: 17, color: accent),
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: UiText(
                          title,
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: titleColor,
                            letterSpacing: -0.15,
                          ),
                        ),
                      ),
                      IconButton(
                        onPressed: () => Navigator.of(ctx).pop(false),
                        visualDensity: VisualDensity.compact,
                        splashRadius: 16,
                        icon: Icon(
                          Icons.close_rounded,
                          size: 16,
                          color: isDark ? Colors.white54 : Colors.black45,
                        ),
                      ),
                    ],
                  ),
                ),
                Divider(
                  height: 1,
                  thickness: 1,
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.07)
                      : const Color(0xFFE2E8F0),
                ),
                // Body
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 14, 18, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (highlightLine != null && highlightLine.isNotEmpty) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 11,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: isDark
                                ? LuminaColors.darkInset
                                : LuminaColors.lightInset,
                            borderRadius: BorderRadius.circular(9),
                            border: Border.all(
                              color: accent.withValues(
                                alpha: isDark ? 0.28 : 0.24,
                              ),
                            ),
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: accent,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: UiText(
                                  highlightLine,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: titleColor,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      UiText(
                        message,
                        style: TextStyle(
                          fontSize: 12.8,
                          height: 1.5,
                          color: bodyColor,
                        ),
                      ),
                    ],
                  ),
                ),
                // Footer Actions
                Container(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                  decoration: BoxDecoration(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.025)
                        : const Color(0xFFF8FAFC),
                    borderRadius: const BorderRadius.vertical(
                      bottom: Radius.circular(15),
                    ),
                    border: Border(
                      top: BorderSide(
                        color: isDark
                            ? Colors.white.withValues(alpha: 0.06)
                            : const Color(0xFFE2E8F0),
                      ),
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      OutlinedButton(
                        onPressed: () => Navigator.of(ctx).pop(false),
                        child: UiText(cancelLabel),
                      ),
                      if (confirmLabel != null) ...[
                        const SizedBox(width: 8),
                        FilledButton(
                          style: FilledButton.styleFrom(
                            backgroundColor: destructive
                                ? LuminaColors.dangerRed
                                : LuminaColors.accentCyan,
                            foregroundColor: Colors.white,
                          ),
                          onPressed: () => Navigator.of(ctx).pop(true),
                          child: UiText(confirmLabel),
                        ),
                      ],
                    ],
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

/// Unified darkroom modal dialog opener with smooth spring-like scale + lift + fade.
Future<T?> showLuminaDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  Color? barrierColor,
  Duration transitionDuration = const Duration(milliseconds: 240),
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: barrierColor ?? Colors.black.withValues(alpha: 0.56),
    transitionDuration: transitionDuration,
    pageBuilder: (ctx, _, _) => builder(ctx),
    transitionBuilder: (ctx, animation, _, child) {
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      return FadeTransition(
        opacity: curved,
        child: SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0, 0.028),
            end: Offset.zero,
          ).animate(curved),
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.945, end: 1.0).animate(curved),
            child: child,
          ),
        ),
      );
    },
  );
}

/// Smooth darkroom expand/collapse container for toggle sub-panels and banners.
/// Animates height, opacity, and subtle vertical glide cleanly without layout snap.
class LuminaCollapsibleSection extends StatelessWidget {
  const LuminaCollapsibleSection({
    super.key,
    required this.expanded,
    required this.child,
    this.duration = const Duration(milliseconds: 240),
    this.curve = Curves.easeOutCubic,
  });

  final bool expanded;
  final Widget child;
  final Duration duration;
  final Curve curve;

  @override
  Widget build(BuildContext context) {
    return ClipRect(
      child: AnimatedSize(
        duration: duration,
        reverseDuration: const Duration(milliseconds: 190),
        curve: curve,
        alignment: Alignment.topCenter,
        child: expanded
            ? TweenAnimationBuilder<double>(
                key: const ValueKey('expanded'),
                tween: Tween<double>(begin: 0.0, end: 1.0),
                duration: duration,
                curve: curve,
                builder: (context, t, inner) => Opacity(
                  opacity: t.clamp(0.0, 1.0),
                  child: Transform.translate(
                    offset: Offset(0, (1.0 - t) * -6.0),
                    child: inner,
                  ),
                ),
                child: child,
              )
            : const SizedBox(width: double.infinity, height: 0),
      ),
    );
  }
}
