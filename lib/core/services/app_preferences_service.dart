import 'dart:convert';
import 'dart:io';

import '../ffi/lumina_ncnn_ffi.dart';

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
  final Map<String, dynamic>? upscalerDefaults;
  final Map<String, dynamic>? audioDefaults;
  final List<SavedStudioPreset> customPresets;
  final Map<String, dynamic>? windowBounds;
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
            ? '${Directory.systemTemp.parent.path}/files/models_cache'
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
