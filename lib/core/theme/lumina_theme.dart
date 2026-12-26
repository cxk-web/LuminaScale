import 'dart:ui';
import 'package:material_ui/material_ui.dart';

/// LuminaScale Pro Studio Graphite / Light Minimalist design tokens.
/// Restrained neutral obsidian surfaces + single precision studio-blue accent
/// (eliminates generic cyan-to-violet gradient clutter).
class LuminaColors {
  static const Color darkBg = Color(0xFF0C0D10);
  static const Color darkSurface = Color(0xEC14161B);
  static const Color darkElevated = Color(0xFF1C1F26);
  static const Color darkInset = Color(0xFF101216);
  static const Color darkBorder = Color(0x18FFFFFF);

  static const Color lightBg = Color(0xFFF4F5F7);
  static const Color lightSurface = Color(0xF5FFFFFF);
  static const Color lightElevated = Color(0xFFECEEF2);
  static const Color lightInset = Color(0xFFE7E9EE);
  static const Color lightBorder = Color(0x140F172A);

  // Single restrained primary studio accent + muted semantic tones
  static const Color accentCyan = Color(0xFF3B82F6);   // Precision Studio Blue
  static const Color accentViolet = Color(0xFF6366F1); // Muted Indigo (chart series / subtle tag)
  static const Color accentTeal = Color(0xFF14B8A6);   // Restrained Telemetry Teal

  static const Color safeGreen = Color(0xFF22C55E);
  static const Color warnAmber = Color(0xFFF59E0B);
  static const Color dangerRed = Color(0xFFEF4444);

  // Subtle single-hue studio sheen (zero rainbow cyan-to-purple gradient)
  static const LinearGradient primaryGradient = LinearGradient(
    colors: [Color(0xFF3B82F6), Color(0xFF2563EB)],
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
  );
}

class LuminaTheme {
  static const String _uiFont = 'Microsoft YaHei UI';
  static const List<String> _uiFontFallback = [
    'Microsoft YaHei',
    'Segoe UI',
    'PingFang SC',
    'Noto Sans SC',
  ];

  static ThemeData dark() {
    final scheme = ColorScheme(
      brightness: Brightness.dark,
      primary: LuminaColors.accentCyan,
      onPrimary: Colors.white,
      primaryContainer: const Color(0xFF1D3557),
      onPrimaryContainer: const Color(0xFFDBEAFE),
      secondary: const Color(0xFF94A3B8),
      onSecondary: const Color(0xFF0F172A),
      // Refined graphite tonal surface with crisp near-white text (12.8:1 contrast)
      secondaryContainer: const Color(0xFF232833),
      onSecondaryContainer: const Color(0xFFF1F5F9),
      tertiary: LuminaColors.accentTeal,
      onTertiary: const Color(0xFF042F2E),
      tertiaryContainer: const Color(0xFF134E4A),
      onTertiaryContainer: const Color(0xFFCCFBF1),
      error: LuminaColors.dangerRed,
      onError: Colors.white,
      errorContainer: const Color(0xFF450A0A),
      onErrorContainer: const Color(0xFFFECACA),
      surface: const Color(0xFF14161B),
      onSurface: const Color(0xFFF1F5F9),
      onSurfaceVariant: const Color(0xFF94A3B8),
      // Muted hairline outline (never stark pure white)
      outline: const Color(0xFF333947),
      outlineVariant: const Color(0xFF222630),
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: const Color(0xFFF1F5F9),
      onInverseSurface: const Color(0xFF0F172A),
      inversePrimary: const Color(0xFF1D4ED8),
      surfaceContainerLowest: const Color(0xFF0C0D10),
      surfaceContainerLow: const Color(0xFF111318),
      surfaceContainer: const Color(0xFF14161B),
      surfaceContainerHigh: const Color(0xFF1C1F26),
      surfaceContainerHighest: const Color(0xFF252A34),
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      scaffoldBackgroundColor: LuminaColors.darkBg,
      colorScheme: scheme,
      fontFamily: _uiFont,
      fontFamilyFallback: _uiFontFallback,
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          textStyle: const TextStyle(
            fontFamily: _uiFont,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: const Color(0xFFE2E8F0),
          side: const BorderSide(color: Color(0xFF333947), width: 1.0),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
          textStyle: const TextStyle(
            fontFamily: _uiFont,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: const Color(0xFFCBD5E1),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          textStyle: const TextStyle(
            fontFamily: _uiFont,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: LuminaColors.accentCyan,
        inactiveTrackColor: Colors.white.withValues(alpha: 0.12),
        thumbColor: Colors.white,
        overlayColor: LuminaColors.accentCyan.withValues(alpha: 0.14),
        trackHeight: 2.5,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5.5),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: LuminaColors.darkInset,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Color(0xFF2D3340)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Color(0xFF2D3340)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: LuminaColors.accentCyan, width: 1.2),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: LuminaColors.darkInset,
        selectedColor: LuminaColors.accentCyan.withValues(alpha: 0.18),
        side: const BorderSide(color: Color(0xFF2A303C)),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        showCheckmark: false,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      ),
      snackBarTheme: const SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: Color(0xF5161920),
        contentTextStyle: TextStyle(
          fontFamily: _uiFont,
          fontSize: 12.5,
          fontWeight: FontWeight.w500,
          color: Color(0xFFF1F5F9),
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(12)),
        ),
        elevation: 0,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: const Color(0xFF161920),
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: Colors.white.withValues(alpha: 0.12)),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: const Color(0xF51A1E27),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.42),
              blurRadius: 14,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        textStyle: const TextStyle(
          fontFamily: _uiFont,
          fontSize: 11.5,
          height: 1.4,
          color: Color(0xFFE2E8F0),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        waitDuration: const Duration(milliseconds: 420),
      ),
    );
  }

  static ThemeData light() {
    final scheme = ColorScheme(
      brightness: Brightness.light,
      primary: const Color(0xFF2563EB),
      onPrimary: Colors.white,
      primaryContainer: const Color(0xFFDBEAFE),
      onPrimaryContainer: const Color(0xFF1E3A8A),
      secondary: const Color(0xFF475569),
      onSecondary: Colors.white,
      // Clean silver-slate tonal surface with deep ink text (14.5:1 contrast — never dark-on-dark!)
      secondaryContainer: const Color(0xFFE8ECF2),
      onSecondaryContainer: const Color(0xFF0F172A),
      tertiary: const Color(0xFF0D9488),
      onTertiary: Colors.white,
      tertiaryContainer: const Color(0xFFCCFBF1),
      onTertiaryContainer: const Color(0xFF115E59),
      error: const Color(0xFFDC2626),
      onError: Colors.white,
      errorContainer: const Color(0xFFFEE2E2),
      onErrorContainer: const Color(0xFF7F1D1D),
      surface: Colors.white,
      onSurface: const Color(0xFF0F172A),
      onSurfaceVariant: const Color(0xFF475569),
      outline: const Color(0xFFCBD5E1),
      outlineVariant: const Color(0xFFE2E8F0),
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: const Color(0xFF1E293B),
      onInverseSurface: const Color(0xFFF8FAFC),
      inversePrimary: const Color(0xFF93C5FD),
      surfaceContainerLowest: Colors.white,
      surfaceContainerLow: const Color(0xFFF8FAFC),
      surfaceContainer: const Color(0xFFF1F5F9),
      surfaceContainerHigh: const Color(0xFFE8ECF2),
      surfaceContainerHighest: const Color(0xFFE2E8F0),
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      scaffoldBackgroundColor: LuminaColors.lightBg,
      colorScheme: scheme,
      fontFamily: _uiFont,
      fontFamilyFallback: _uiFontFallback,
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          textStyle: const TextStyle(
            fontFamily: _uiFont,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: const Color(0xFF1E293B),
          side: const BorderSide(color: Color(0xFFCBD5E1), width: 1.0),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
          textStyle: const TextStyle(
            fontFamily: _uiFont,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: const Color(0xFF334155),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          textStyle: const TextStyle(
            fontFamily: _uiFont,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: const Color(0xFF2563EB),
        inactiveTrackColor: Colors.black.withValues(alpha: 0.12),
        thumbColor: const Color(0xFF2563EB),
        overlayColor: const Color(0xFF2563EB).withValues(alpha: 0.12),
        trackHeight: 2.5,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5.5),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: LuminaColors.lightInset,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Color(0xFF2563EB), width: 1.2),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: LuminaColors.lightInset,
        selectedColor: const Color(0xFF2563EB).withValues(alpha: 0.12),
        side: const BorderSide(color: Color(0xFFCBD5E1)),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        showCheckmark: false,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      ),
      snackBarTheme: const SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: Color(0xFAFFFFFF),
        contentTextStyle: TextStyle(
          fontFamily: _uiFont,
          fontSize: 12.5,
          fontWeight: FontWeight.w500,
          color: Color(0xFF0F172A),
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(12)),
        ),
        elevation: 0,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: const BorderSide(color: Color(0xFFCBD5E1)),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: const Color(0xF51E293B),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.22),
              blurRadius: 12,
              offset: const Offset(0, 5),
            ),
          ],
        ),
        textStyle: const TextStyle(
          fontFamily: _uiFont,
          fontSize: 11.5,
          height: 1.4,
          color: Color(0xFFF8FAFC),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        waitDuration: const Duration(milliseconds: 420),
      ),
    );
  }
}

/// Crisp 34x18px studio toggle switch (zero Material 3 bloat/overflow, macOS/Linear precision).
class LuminaStudioSwitch extends StatelessWidget {
  const LuminaStudioSwitch({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final trackOff = isDark ? const Color(0xFF2B303A) : const Color(0xFFCBD5E1);
    final trackOn = isDark ? LuminaColors.accentCyan : const Color(0xFF2563EB);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onChanged(!value),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            width: 34,
            height: 18,
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              color: value ? trackOn : trackOff,
              borderRadius: BorderRadius.circular(99),
              border: Border.all(
                color: value
                    ? Colors.white.withValues(alpha: 0.12)
                    : (isDark
                        ? Colors.white.withValues(alpha: 0.08)
                        : Colors.black.withValues(alpha: 0.06)),
              ),
            ),
            child: AnimatedAlign(
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOutCubic,
              alignment: value ? Alignment.centerRight : Alignment.centerLeft,
              child: Container(
                width: 12.5,
                height: 12.5,
                decoration: BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.28),
                      blurRadius: 2.5,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Restrained monochrome inset icon container for modal/panel headers (replaces AI-slop gradient boxes).
class LuminaHeaderIcon extends StatelessWidget {
  const LuminaHeaderIcon({
    super.key,
    required this.icon,
    this.size = 32,
    this.iconSize = 17,
  });

  final IconData icon;
  final double size;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: isDark ? LuminaColors.darkElevated : LuminaColors.lightElevated,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(
          color: isDark
              ? Colors.white.withValues(alpha: 0.10)
              : Colors.black.withValues(alpha: 0.08),
        ),
      ),
      child: Icon(
        icon,
        size: iconSize,
        color: isDark ? Colors.white.withValues(alpha: 0.88) : const Color(0xFF1E293B),
      ),
    );
  }
}

/// Reusable Frosted Dark/Light Glassmorphism Panel with crisp inner highlight.
class GlassPanel extends StatelessWidget {
  const GlassPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.borderRadius = 18,
    this.blurSigma = 18,
    this.enableBlur = false,
    this.borderColor,
    this.gradient,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double borderRadius;
  final double blurSigma;
  final bool enableBlur;
  final Color? borderColor;
  final Gradient? gradient;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final defaultFill = isDark
        ? LuminaColors.darkSurface
        : LuminaColors.lightSurface;
    final defaultBorder = isDark
        ? LuminaColors.darkBorder
        : LuminaColors.lightBorder;

    final panel = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: gradient == null ? defaultFill : null,
        gradient: gradient,
        borderRadius: BorderRadius.circular(borderRadius),
        border: Border.all(
          color: borderColor ?? defaultBorder,
          width: 1.0,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.28 : 0.06),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: child,
    );

    if (!enableBlur) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(borderRadius),
        child: panel,
      );
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
        child: panel,
      ),
    );
  }
}

/// Calm neutral studio graphite / light minimalist backdrop.
class AuroraShaderBackground extends StatelessWidget {
  const AuroraShaderBackground({
    super.key,
    required this.child,
    this.animate = true,
  });

  final Widget child;
  final bool animate;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 280),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: isDark
              ? const [Color(0xFF0C0D10), Color(0xFF0F1116), Color(0xFF0B0C0F)]
              : const [Color(0xFFF4F5F7), Color(0xFFECEEF2), Color(0xFFF4F5F7)],
        ),
      ),
      child: child,
    );
  }
}

String formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  double v = bytes.toDouble();
  int idx = 0;
  while (v >= 1024 && idx < units.length - 1) {
    v /= 1024;
    idx++;
  }
  return '${v.toStringAsFixed(idx == 0 ? 0 : 2)} ${units[idx]}';
}

String formatBitrate(int? bps) {
  if (bps == null || bps <= 0) return '—';
  if (bps >= 1000000) {
    return '${(bps / 1000000.0).toStringAsFixed(2)} Mbps';
  }
  return '${(bps / 1000.0).toStringAsFixed(0)} Kbps';
}

String formatDuration(double? secs) {
  if (secs == null || secs <= 0) return '—';
  final d = Duration(milliseconds: (secs * 1000).round());
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}
