import 'dart:convert';
import 'dart:io';

import '../ffi/lumina_ncnn_ffi.dart';
import 'android_media_bridge.dart';

class SavedStudioPreset {
  const SavedStudioPreset({
    required this.id,
    required this.name,
    required this.scope,
    required this.payload,
  });

  final String id;
  final String name;
  /// `'upscaler'` or `'audio'`
  final String scope;
  final Map<String, dynamic> payload;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'scope': scope,
        'payload': payload,
      };

  static SavedStudioPreset? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final name = raw['name'];
    final scope = raw['scope'];
    final payload = raw['payload'];
    if (id is! String ||
        id.isEmpty ||
        name is! String ||
        name.trim().isEmpty ||
        scope is! String ||
        payload is! Map) {
      return null;
    }
    return SavedStudioPreset(
      id: id,
      name: name.trim(),
      scope: scope,
      payload: Map<String, dynamic>.from(payload),
    );
  }
}

class AppPreferences {
  const AppPreferences({
    this.outputDir = '',
    this.compatibilityMode = false,
    this.lastBrowserDir = '',
    this.compactHud = false,
    this.english = false,
    this.adaptiveEngine = true,
    this.isDarkMode = true,
    this.mobileThemeMode = 'system',
    this.disclaimerAccepted = false,
    this.performanceMode = 'balanced',
    this.inferenceDevice = 'auto',
    this.keepScreenOn = true,
    this.tileSizeOverride = 0,
    this.upscalerDefaults,
    this.audioDefaults,
    this.customPresets = const <SavedStudioPreset>[],
    this.windowBounds,
  });
  final String outputDir;
  final bool compatibilityMode;
  final String lastBrowserDir;
  final bool compactHud;
  final bool english;
  final bool adaptiveEngine;
  final bool isDarkMode;
  final String mobileThemeMode; // 'system' | 'light' | 'dark'
  final bool disclaimerAccepted;
  final String performanceMode; // 'conservative' | 'balanced' | 'full'
  final String inferenceDevice; // 'auto' | 'gpu' | 'cpu'
  final bool keepScreenOn;
  final int tileSizeOverride; // 0 = auto
  final Map<String, dynamic>? upscalerDefaults;
  final Map<String, dynamic>? audioDefaults;
  final List<SavedStudioPreset> customPresets;
  final Map<String, dynamic>? windowBounds;

  AppPreferences copyWith({
    String? outputDir,
    bool? compatibilityMode,
    String? lastBrowserDir,
    bool? compactHud,
    bool? english,
    bool? adaptiveEngine,
    bool? isDarkMode,
    String? mobileThemeMode,
    bool? disclaimerAccepted,
    String? performanceMode,
    String? inferenceDevice,
    bool? keepScreenOn,
    int? tileSizeOverride,
  }) {
    return AppPreferences(
      outputDir: outputDir ?? this.outputDir,
      compatibilityMode: compatibilityMode ?? this.compatibilityMode,
      lastBrowserDir: lastBrowserDir ?? this.lastBrowserDir,
      compactHud: compactHud ?? this.compactHud,
      english: english ?? this.english,
      adaptiveEngine: adaptiveEngine ?? this.adaptiveEngine,
      isDarkMode: isDarkMode ?? this.isDarkMode,
      mobileThemeMode: mobileThemeMode ?? this.mobileThemeMode,
      disclaimerAccepted: disclaimerAccepted ?? this.disclaimerAccepted,
      performanceMode: performanceMode ?? this.performanceMode,
      inferenceDevice: inferenceDevice ?? this.inferenceDevice,
      keepScreenOn: keepScreenOn ?? this.keepScreenOn,
      tileSizeOverride: tileSizeOverride ?? this.tileSizeOverride,
      upscalerDefaults: upscalerDefaults,
      audioDefaults: audioDefaults,
      customPresets: customPresets,
      windowBounds: windowBounds,
    );
  }
}

class AppPreferencesService {
  AppPreferencesService({this.cacheDir});
  final String? cacheDir;
  Future<void> _pending = Future.value();

  File get _file {
    final sep = Platform.pathSeparator;
    final root =
        cacheDir ??
        (Platform.isAndroid
            ? AndroidMediaBridge.resolveAndroidModelsCacheDirSync()
            : LuminaNcnnFfi.resolveModelsCacheDir());
    return File('$root${sep}user_preferences.json');
  }

  Future<AppPreferences> load() async {
    await _pending;
    try {
      final data = jsonDecode(await _file.readAsString());
      if (data is Map) {
        final output = data['outputDir'];
        final last = data['lastBrowserDir'];
        final rawUp = data['upscalerDefaults'];
        final rawAud = data['audioDefaults'];
        final rawPresets = data['customPresets'];
        final rawBounds = data['windowBounds'];
        final presets = <SavedStudioPreset>[];
        if (rawPresets is List) {
          for (final item in rawPresets) {
            final parsed = SavedStudioPreset.fromJson(item);
            if (parsed != null) presets.add(parsed);
          }
        }
        return AppPreferences(
          outputDir:
              output is String &&
                  output.isNotEmpty &&
                  await Directory(output).exists()
              ? output
              : '',
          compatibilityMode: data['compatibilityMode'] == true,
          lastBrowserDir: last is String ? last : '',
          compactHud: data['hud'] == 'compact',
          adaptiveEngine: data['adaptiveEngine'] != false,
          english: data['language'] == 'en',
          isDarkMode: data['theme'] != 'light',
          mobileThemeMode:
              const {'system', 'light', 'dark'}.contains(data['mobileThemeMode'])
                  ? data['mobileThemeMode'] as String
                  : 'system',
          disclaimerAccepted: data['disclaimerAccepted'] == true,
          performanceMode: const {'conservative', 'balanced', 'full'}
                  .contains(data['performanceMode'])
              ? data['performanceMode'] as String
              : 'balanced',
          inferenceDevice:
              const {'auto', 'gpu', 'cpu'}.contains(data['inferenceDevice'])
                  ? data['inferenceDevice'] as String
                  : 'auto',
          keepScreenOn: data['keepScreenOn'] != false,
          tileSizeOverride: data['tileSizeOverride'] is num
              ? (data['tileSizeOverride'] as num).toInt().clamp(0, 256)
              : 0,
          upscalerDefaults: rawUp is Map ? Map<String, dynamic>.from(rawUp) : null,
          audioDefaults: rawAud is Map ? Map<String, dynamic>.from(rawAud) : null,
          customPresets: presets,
          windowBounds: rawBounds is Map
              ? Map<String, dynamic>.from(rawBounds)
              : null,
        );
      }
    } on FormatException {
      // Ignore damaged preferences.
    } on FileSystemException {
      // First run or a missing cache.
    }
    return const AppPreferences();
  }

  Future<void> save(AppPreferences value) {
    final operation = _pending.then((_) async {
      final file = _file;
      await file.parent.create(recursive: true);
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(
        jsonEncode({
          'outputDir': value.outputDir,
          'compatibilityMode': value.compatibilityMode,
          'lastBrowserDir': value.lastBrowserDir,
          'hud': value.compactHud ? 'compact' : 'full',
          'adaptiveEngine': value.adaptiveEngine,
          'language': value.english ? 'en' : 'zh',
          'theme': value.isDarkMode ? 'dark' : 'light',
          'mobileThemeMode': value.mobileThemeMode,
          'disclaimerAccepted': value.disclaimerAccepted,
          'performanceMode': value.performanceMode,
          'inferenceDevice': value.inferenceDevice,
          'keepScreenOn': value.keepScreenOn,
          'tileSizeOverride': value.tileSizeOverride,
          if (value.upscalerDefaults != null)
            'upscalerDefaults': value.upscalerDefaults,
          if (value.audioDefaults != null) 'audioDefaults': value.audioDefaults,
          if (value.customPresets.isNotEmpty)
            'customPresets':
                value.customPresets.map((p) => p.toJson()).toList(),
          if (value.windowBounds != null) 'windowBounds': value.windowBounds,
        }),
        flush: true,
      );
      await temp.rename(file.path);
    });
    _pending = operation.catchError((_) {});
    return operation;
  }
}
