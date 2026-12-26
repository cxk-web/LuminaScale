import 'dart:io';
import 'core/services/android_media_bridge.dart';
import 'core/services/installed_runtime.dart';
import 'core/services/app_preferences_service.dart';
import 'core/widgets/hud_language.dart';

import 'package:material_ui/material_ui.dart';

import 'core/theme/lumina_theme.dart';
import 'core/widgets/theme_reveal_overlay.dart';
import 'features/mobile/mobile_app_shell.dart';
import 'features/workbench/workbench_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await AndroidMediaBridge.initialize();
  if (Platform.isAndroid) {
    await AndroidMediaBridge.seedStarterModels();
  }
  try {
    await InstalledRuntime.prepare();
  } on FileSystemException catch (error) {
    debugPrint('Starter models unavailable: $error');
  }
  final prefs = await AppPreferencesService().load();
  runApp(
    LuminaScaleApp(
      english: prefs.english,
      initialDarkMode: prefs.isDarkMode,
      initialPrefs: prefs,
    ),
  );
}

class LuminaScaleApp extends StatefulWidget {
  const LuminaScaleApp({
    super.key,
    this.english = false,
    this.initialDarkMode = true,
    this.initialPrefs = const AppPreferences(),
  });
  final bool english;
  final bool initialDarkMode;
  final AppPreferences initialPrefs;

  @override
  State<LuminaScaleApp> createState() => _LuminaScaleAppState();
}

class _LuminaScaleAppState extends State<LuminaScaleApp> {
  final GlobalKey<ThemeRevealScopeState> _revealKey = GlobalKey();
  late bool _english = widget.english;
  late bool _isDarkMode = widget.initialDarkMode;
  late bool _targetDarkMode = widget.initialDarkMode;
  late String _mobileThemeMode = widget.initialPrefs.mobileThemeMode;

  ThemeMode get _effectiveThemeMode {
    if (Platform.isAndroid) {
      return switch (_mobileThemeMode) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      };
    }
    return _isDarkMode ? ThemeMode.dark : ThemeMode.light;
  }

  void _handleToggleTheme(Offset? origin) {
    final nextDark = !_targetDarkMode;
    _targetDarkMode = nextDark;
    final scope = _revealKey.currentState;
    if (scope != null && origin != null) {
      scope.triggerThemeTransition(
        origin: origin,
        toDark: nextDark,
        applyThemeChange: () {
          if (mounted) setState(() => _isDarkMode = nextDark);
        },
      );
    } else {
      setState(() => _isDarkMode = nextDark);
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      locale: Locale(_english ? 'en' : 'zh'),
      supportedLocales: const [Locale('en'), Locale('zh')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      title: _english
          ? 'LuminaScale — AI Upscaling and Interpolation'
          : 'LuminaScale — AI 超分插帧工坊',
      debugShowCheckedModeBanner: false,
      themeAnimationDuration: Duration.zero,
      themeMode: _effectiveThemeMode,
      darkTheme: LuminaTheme.dark(),
      theme: LuminaTheme.light(),
      builder: (context, child) => HudLanguage(
        english: _english,
        child: ThemeRevealScope(
          key: _revealKey,
          child: child ?? const SizedBox.shrink(),
        ),
      ),
      home: Platform.isAndroid
          ? MobileAppShell(
              initialPrefs: widget.initialPrefs,
              onThemeModeChanged: (mode) {
                if (mounted) setState(() => _mobileThemeMode = mode);
              },
            )
          : WorkbenchPage(
              initialEnglish: _english,
              onLanguageChanged: (en) {
                if (en != _english) setState(() => _english = en);
              },
              isDarkMode: _isDarkMode,
              onToggleTheme: () => _handleToggleTheme(null),
              onToggleThemeAt: _handleToggleTheme,
              autoFirstRunSelfCheck: true,
            ),
    );
  }
}
