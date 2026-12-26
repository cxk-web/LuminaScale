import 'android_media_bridge.dart';
import 'installed_runtime.dart';
import 'dart:async';
import 'dart:ui' show Offset;
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/services.dart' show rootBundle;
import '../ffi/lumina_ncnn_ffi.dart';
import '../ffi/video_output.dart';
import '../models/media_models.dart';
import 'model_download_service.dart';
import 'model_stats_service.dart';
import 'video_chunk_resume_service.dart';

class LivePreviewOutcome {
  const LivePreviewOutcome({
    required this.beforePath,
    required this.afterPath,
    required this.rawAfterPath,
    required this.outputWidth,
    required this.outputHeight,
    required this.baseEngineLabel,
    required this.telemetryLabel,
    required this.usedVulkanAi,
  });

  final String beforePath;
  final String afterPath;
  final String rawAfterPath;
  final int outputWidth;
  final int outputHeight;
  final String baseEngineLabel;
  final String telemetryLabel;
  final bool usedVulkanAi;

  String get badge {
    if (baseEngineLabel.startsWith('Anime4K')) return 'Anime4K GLSL';
    if (baseEngineLabel.startsWith('Lanczos')) return 'Lanczos 预览';
    if (baseEngineLabel.contains('ncnn CPU')) {
      return baseEngineLabel.contains('(1×)') ? 'CPU AI 去摩尔纹' : 'CPU AI 超分';
    }
    if (!usedVulkanAi) return 'CPU 后处理';
    return baseEngineLabel.contains('(1×)') ? 'Vulkan AI 去摩尔纹' : 'Vulkan AI 超分';
  }
}

class ResolvedModelWeights {
  const ResolvedModelWeights({
    required this.modelId,
    required this.modelName,
    required this.paramPath,
    required this.binPath,
    required this.nativeScale,
  });

  final String modelId;
  final String modelName;
  final String paramPath;
  final String binPath;
  final int nativeScale;

  bool get isOnnx => paramPath.toLowerCase().endsWith('.onnx');
}

/// Platform-agnostic service facade that bridges Flutter UI to `lumina_ncnn.dll` (Vulkan AI)
/// and local FFmpeg / Rust core pipelines.
class LuminaEngineService {
  static bool _needsAac(MediaSpec media, EnhancementSettings settings) =>
      settings.videoExtension != 'mkv' && media.audioCodec != null &&
      !(settings.videoExtension == 'mov'
          ? const {'aac','alac','mp3'}
          : const {'aac','mp3','ac3','eac3','alac','opus'}).contains(media.audioCodec);
  LuminaEngineService({this.useRustFfi = true});

  final bool useRustFfi;
  final _ownedPreviewPaths = <String>{};
  Future<Directory>? _session;

  Future<Directory> _openPreviewSession() async {
    final root = Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}lumina_preview',
    );
    await root.create(recursive: true);
    final session = await root.createTemp('session_');
    unawaited(_expirePreviews(root, session));
    return session;
  }

  static Future<void> _expirePreviews(Directory root, Directory current) async {
    final cutoff = DateTime.now().subtract(const Duration(hours: 24));
    final generated = RegExp(
      r'^(?:(?:raw|after)_[1-4]x|before|predm|fx)_\d+\.png$|^poster_[a-zA-Z0-9_]+\.(?:jpg|png)$',
    );
    Future<void> expire(File file) async {
      if (!generated.hasMatch(file.uri.pathSegments.last)) return;
      try {
        if ((await file.lastModified()).isBefore(cutoff)) {
          await file.delete();
        }
      } on FileSystemException {
        // A previous session may still hold the file.
      }
    }

    try {
      await for (final entry in root.list(followLinks: false)) {
        if (entry is File) {
          await expire(entry);
        } else if (entry is Directory &&
            entry.path != current.path &&
            entry.path.split(Platform.pathSeparator).last.startsWith('session_')) {
          await for (final child in entry.list(followLinks: false)) {
            if (child is File) await expire(child);
          }
          try {
            if ((await entry.stat()).modified.isBefore(cutoff)) {
              await entry.delete();
            }
          } on FileSystemException {
            // Only empty directories may be removed.
          }
        }
      }
    } on FileSystemException {
      // Best effort only.
    }
  }

  void prunePreviews(Iterable<LivePreviewOutcome> retained) {
    final keep = <String>{
      for (final item in retained) ...[
        item.beforePath, item.rawAfterPath, item.afterPath,
      ],
    };
    for (final path in _ownedPreviewPaths.difference(keep)) {
      _ownedPreviewPaths.remove(path);
      final file = File(path);
      unawaited(file.delete().catchError((_) => file));
    }
  }


  /// Fast (~60-100ms) keyframe extractor so imported/completed videos render real
  /// frames immediately in SplitCompareViewer instead of a blank placeholder.
  Future<String?> extractVideoPreviewFrame(
    String videoPath, {
    double? positionSecs,
    int? thumbnailWidth,
  }) async {
    final src = File(videoPath);
    if (!await src.exists()) return null;
    final dir = await (_session ??= _openPreviewSession());
    final still = needsImagePreview(videoPath);
    final sec = (still ? 0.0 : positionSecs ?? 0.5).clamp(0.0, 86400.0);
    final stat = await src.stat();
    final hash = Object.hash(videoPath, stat.size, stat.modified.microsecondsSinceEpoch).toUnsigned(32).toRadixString(16);
    final tag = (sec * 10).round();
    final outPath =
        '${dir.path}${Platform.pathSeparator}poster_${hash}_${tag}_${thumbnailWidth ?? 0}.${still ? 'png' : 'jpg'}';
    final outFile = File(outPath);
    if (await outFile.exists() && await outFile.length() > 0) {
      return outPath;
    }

    if (Platform.isAndroid) {
      final ok = await AndroidMediaBridge.extractPreviewFrame(
        srcPath: src.absolute.path,
        outPath: outPath,
        isVideo: !still,
        positionSecs: sec,
        maxWidth: thumbnailWidth ?? (still ? 2048 : 960),
      );
      if (ok && await outFile.exists() && await outFile.length() > 0) {
        return outPath;
      }
      return null;
    }

    Future<bool> runExtract(bool withSeek) async {
      final res = await Process.run(InstalledRuntime.ffmpeg, [
        '-y',
        '-v', 'error',
        '-nostdin',
        if (withSeek && sec > 0.05) ...['-ss', sec.toStringAsFixed(2)],
        '-i', src.absolute.path,
        '-frames:v', '1',
        if (still) ...[
          '-vf',"scale='min(iw,${thumbnailWidth ?? 4096})':'min(ih,${thumbnailWidth ?? 4096})':force_original_aspect_ratio=decrease:flags=bilinear,format=rgba",
          '-compression_level','2',
        ] else ...[
          if (thumbnailWidth != null) ...['-vf', 'scale=$thumbnailWidth:-2'],
          '-q:v', '2',
        ],
        outPath,
      ]);
      return res.exitCode == 0 &&
          await outFile.exists() &&
          await outFile.length() > 0;
    }

    if (await runExtract(true) || (sec > 0.05 && await runExtract(false))) {
      return outPath;
    }
    return null;
  }

  Future<List<ModelEntryView>> loadModelManifest() async {
    final cacheDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final customRecords = await ModelDownloadService.loadCustomModels();
    final customViews = customRecords
        .map(
          (c) => ModelEntryView(
            id: c.id,
            name: c.name,
            category: c.category,
            supportedScales: c.category == 'demoire' ? const [1] : const [2, 3, 4],
            nativeX3: c.nativeScale == 3,
            sizeBytes: c.sizeBytes,
            recommendedPc: true,
            recommendedAndroid: c.sizeBytes <= 12 * 1024 * 1024,
            qualityStars: 4,
            speedStars: 4,
            description: c.description,
            isInstalled: _checkModelInstalled(cacheDir, c.id),
            isCustom: true,
            nativeScale: c.nativeScale,
          ),
        )
        .toList();

    try {
      String raw;
      try {
        raw = await rootBundle.loadString('assets/models_manifest.json');
      } catch (_) {
        raw = await File('assets/models_manifest.json').readAsString();
      }
      final jsonMap = jsonDecode(raw) as Map<String, dynamic>;
      final list = (jsonMap['models'] as List<dynamic>? ?? []);
      final builtIn = list.map((e) {
        final m = e as Map<String, dynamic>;
        final id = m['id'] as String;
        final parts = (m['files'] as List<dynamic>? ?? const [])
            .cast<Map<String, dynamic>>();
        final installed = id == 'realesr-animevideov3' && parts.isNotEmpty
            ? parts.every((part) {
                final path = [cacheDir, id, part['name'] as String]
                    .join(Platform.pathSeparator);
                final file = File(path);
                return file.existsSync() && file.lengthSync() > 0;
              })
            : _checkModelInstalled(cacheDir, id);
        return ModelEntryView(
          id: id,
          name: m['name'] as String,
          category: m['category'] as String,
          supportedScales: (m['supported_scales'] as List<dynamic>)
              .map((v) => (v as num).toInt())
              .toList(),
          nativeX3: m['native_x3'] as bool? ?? false,
          sizeBytes: (m['size_bytes'] as num).toInt(),
          recommendedPc: m['recommended_pc'] as bool? ?? true,
          recommendedAndroid: m['recommended_android'] as bool? ?? false,
          qualityStars: (m['quality_stars'] as num?)?.toInt() ?? 4,
          speedStars: (m['speed_stars'] as num?)?.toInt() ?? 4,
          description: m['description'] as String? ?? '',
          isInstalled: installed,
        );
      }).toList();
      return [...builtIn, ...customViews];
    } catch (_) {
      return [
        ModelEntryView(
          id: 'realesrgan-x4plus',
          name: 'Real-ESRGAN x4+ (实拍旗舰)',
          category: 'photo_sr',
          supportedScales: const [2, 3, 4],
          nativeX3: false,
          sizeBytes: 33540549,
          recommendedPc: true,
          recommendedAndroid: false,
          qualityStars: 5,
          speedStars: 3,
          description: '实拍照片与视频高质感超分，x2/x3 自动高精度下采样。',
          isInstalled: _checkModelInstalled(cacheDir, 'realesrgan-x4plus'),
        ),
        ModelEntryView(
          id: 'realesr-animevideov3',
          name: 'Real-ESRGAN AnimeVideo v3 (全档位极速)',
          category: 'anime_sr',
          supportedScales: const [2, 3, 4],
          nativeX3: true,
          sizeBytes: 3750000,
          recommendedPc: true,
          recommendedAndroid: true,
          qualityStars: 4,
          speedStars: 5,
          description: '原生支持 x2/x3/x4 三档，单模型仅 1.2MB，极速低热。',
          isInstalled: _checkModelInstalled(cacheDir, 'realesr-animevideov3'),
        ),
        ModelEntryView(
          id: 'rife-v4.6',
          name: 'RIFE v4.6 (任意倍率光流插帧)',
          category: 'rife_interp',
          supportedScales: const [2, 3, 4],
          nativeX3: true,
          sizeBytes: 10631069,
          recommendedPc: true,
          recommendedAndroid: true,
          qualityStars: 5,
          speedStars: 4,
          description: '任意浮点 timestep 单次原生输出 x2/x3/x4 帧率。',
          isInstalled: _checkModelInstalled(cacheDir, 'rife-v4.6'),
        ),
        ...customViews,
      ];
    }
  }

  bool _checkModelInstalled(String cacheDir, String modelId) {
    if (modelId == 'anime4k-v4') return !Platform.isAndroid;
    if (modelId == 'face-codeformer') {
      return resolveFaceRestoreWeights() != null;
    }
    final dir = Directory('$cacheDir${Platform.pathSeparator}$modelId');
    if (!dir.existsSync()) return false;
    final files = dir.listSync().whereType<File>().toList();
    final hasOnnx = files.any(
      (f) => f.path.toLowerCase().endsWith('.onnx') && f.lengthSync() > 1024,
    );
    if (hasOnnx) return true;
    final hasParam = files.any((f) => f.path.endsWith('.param'));
    final hasBin = files.any((f) => f.path.endsWith('.bin') && f.lengthSync() > 1024);
    return hasParam && hasBin;
  }

  /// Resolves installed SCRFD 2.5G KPS detector + CodeFormer encoder/generator weights.
  /// Checks `models_cache/face-codeformer/` first, allowing detector in `models_cache/face-scrfd-2.5g/`.
  FaceRestoreWeightPaths? resolveFaceRestoreWeights() {
    final cacheDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final sep = Platform.pathSeparator;
    final cfDir = '$cacheDir${sep}face-codeformer';
    final detDir = '$cacheDir${sep}face-scrfd-2.5g';
    final encP = '$cfDir${sep}encoder.param';
    final encB = '$cfDir${sep}encoder.bin';
    final genP = '$cfDir${sep}generator.param';
    final genB = '$cfDir${sep}generator.bin';
    if (!File(encP).existsSync() ||
        !File(encB).existsSync() ||
        !File(genP).existsSync() ||
        !File(genB).existsSync()) {
      return null;
    }
    for (final base in [cfDir, detDir]) {
      final detP = '$base${sep}scrfd_2.5g_kps-opt2.param';
      final detB = '$base${sep}scrfd_2.5g_kps-opt2.bin';
      if (File(detP).existsSync() && File(detB).existsSync()) {
        return FaceRestoreWeightPaths(
          detParam: detP,
          detBin: detB,
          encParam: encP,
          encBin: encB,
          genParam: genP,
          genBin: genB,
        );
      }
    }
    return null;
  }

  static String? _cachedAnime4kShaderPath;

  /// Resolves the bundled MIT Anime4K v4 Mode A GLSL shader on disk (extracting
  /// from Flutter assets into temp cache once in Release AOT builds).
  Future<String?> resolveAnime4kShaderPath() async {
    if (_cachedAnime4kShaderPath != null &&
        File(_cachedAnime4kShaderPath!).existsSync()) {
      return _cachedAnime4kShaderPath;
    }
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final sep = Platform.pathSeparator;
    final candidates = <String>[
      '${Directory.current.path}${sep}shaders${sep}anime4k_v4_a.glsl',
      '$exeDir${sep}data${sep}flutter_assets${sep}shaders${sep}anime4k_v4_a.glsl',
      '$exeDir${sep}shaders${sep}anime4k_v4_a.glsl',
    ];
    for (final c in candidates) {
      if (File(c).existsSync()) {
        _cachedAnime4kShaderPath = c;
        return c;
      }
    }
    try {
      final glsl = await rootBundle.loadString('shaders/anime4k_v4_a.glsl');
      final outDir = Directory(
        '${Directory.systemTemp.path}${sep}lumina_shaders',
      );
      await outDir.create(recursive: true);
      final outFile = File('${outDir.path}${sep}anime4k_v4_a.glsl');
      await outFile.writeAsString(glsl, flush: true);
      _cachedAnime4kShaderPath = outFile.path;
      return outFile.path;
    } catch (_) {
      return null;
    }
  }

  static Future<ProcessResult> _encodePreview(List<String> args) async {
    final stage = await MediaOutputStage.create(args.last);
    try {
      final result = await Process.run(
        InstalledRuntime.ffmpeg,
        [...args.take(args.length - 1), stage.file.path],
        stderrEncoding: const Utf8Codec(allowMalformed: true),
      );
      if (result.exitCode == 0) stage.commit();
      return result;
    } finally {
      await stage.dispose();
    }
  }

  static Future<int> _runFfmpegWithTimeout(
    List<String> args, {
    String? workingDirectory,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    Process? proc;
    final stage = await MediaOutputStage.create(args.last);
    try {
      proc = await Process.start(
        InstalledRuntime.ffmpeg,
        [...args.take(args.length - 1), stage.file.path],
        workingDirectory: workingDirectory,
      );
      await proc.stdin.close().catchError((_) {});
      final drainOut = proc.stdout.drain<void>();
      final drainErr = proc.stderr.drain<void>();
      final code = await proc.exitCode.timeout(timeout);
      await drainOut;
      await drainErr;
      if (code == 0) stage.commit();
      return code;
    } on TimeoutException {
      proc?.kill(ProcessSignal.sigkill);
      if (proc != null) {
        await proc.exitCode
            .timeout(const Duration(milliseconds: 400), onTimeout: () => -1);
      }
      return -1;
    } catch (_) {
      return -1;
    } finally {
      await stage.dispose();
    }
  }

  /// Resolves the exact `.param` and `.bin` paths on disk for the requested model & scale.
  /// Falls back cleanly to any installed upscaler if the requested model isn't cached yet.
  ResolvedModelWeights? resolveUpscalerWeights(
    String requestedModelId,
    int scale,
  ) {
    final cacheDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final sep = Platform.pathSeparator;

    ResolvedModelWeights? tryId(String id) {
      final dirPath = '$cacheDir$sep$id';
      if (!Directory(dirPath).existsSync()) return null;

      if (id == 'realesr-animevideov3') {
        final s = scale.clamp(2, 4);
        final p = '$dirPath${sep}realesr-animevideov3-x$s.param';
        final b = '$dirPath${sep}realesr-animevideov3-x$s.bin';
        if (File(p).existsSync() && File(b).existsSync()) {
          return ResolvedModelWeights(
            modelId: id,
            modelName: 'AnimeVideo v3 x$s',
            paramPath: p,
            binPath: b,
            nativeScale: s,
          );
        }
      }

      if (id == 'realesrgan-x4plus') {
        final p = '$dirPath${sep}realesrgan-x4plus.param';
        final b = '$dirPath${sep}realesrgan-x4plus.bin';
        if (File(p).existsSync() && File(b).existsSync()) {
          return ResolvedModelWeights(
            modelId: id,
            modelName: 'Real-ESRGAN x4+',
            paramPath: p,
            binPath: b,
            nativeScale: 4,
          );
        }
      }

      if (id == 'realesrgan-x4plus-anime') {
        final p = '$dirPath${sep}realesrgan-x4plus-anime.param';
        final b = '$dirPath${sep}realesrgan-x4plus-anime.bin';
        if (File(p).existsSync() && File(b).existsSync()) {
          return ResolvedModelWeights(
            modelId: id,
            modelName: 'Real-ESRGAN Anime',
            paramPath: p,
            binPath: b,
            nativeScale: 4,
          );
        }
      }

      if (id == 'upscayl-lite-4x') {
        final p = '$dirPath${sep}upscayl-lite-4x.param';
        final b = '$dirPath${sep}upscayl-lite-4x.bin';
        if (File(p).existsSync() && File(b).existsSync()) {
          return ResolvedModelWeights(
            modelId: id,
            modelName: 'Upscayl Lite SPAN',
            paramPath: p,
            binPath: b,
            nativeScale: 4,
          );
        }
      }

      if (id == 'realplksr-4x') {
        final p = '$dirPath${sep}realplksr-4x.param';
        final b = '$dirPath${sep}realplksr-4x.bin';
        if (File(p).existsSync() && File(b).existsSync()) {
          return ResolvedModelWeights(
            modelId: id,
            modelName: 'RealPLKSR 4x',
            paramPath: p,
            binPath: b,
            nativeScale: 4,
          );
        }
      }

      if (id == 'realcugan-se' || id == 'realcugan-pro') {
        final maxS = id == 'realcugan-pro' ? 3 : 4;
        final s = scale.clamp(2, maxS);
        final p = '$dirPath${sep}up${s}x-conservative.param';
        final b = '$dirPath${sep}up${s}x-conservative.bin';
        if (File(p).existsSync() && File(b).existsSync()) {
          return ResolvedModelWeights(
            modelId: id,
            modelName:
                '${id == 'realcugan-pro' ? 'Real-CUGAN Pro' : 'Real-CUGAN SE'} x$s',
            paramPath: p,
            binPath: b,
            nativeScale: s,
          );
        }
      }

      if (id == 'waifu2x-cunet') {
        final p = '$dirPath${sep}scale2.0x_model.param';
        final b = '$dirPath${sep}scale2.0x_model.bin';
        if (File(p).existsSync() && File(b).existsSync()) {
          return ResolvedModelWeights(
            modelId: id,
            modelName: 'Waifu2x CUNet x2',
            paramPath: p,
            binPath: b,
            nativeScale: 2,
          );
        }
      }

      // Check persisted custom model metadata first so exact nativeScale & paired filenames are honored!
      final customMeta = ModelDownloadService.findCustomModelSync(id);
      if (customMeta != null &&
          (!const {'photo_sr', 'anime_sr'}.contains(customMeta.category) ||
              customMeta.nativeScale < 2 || customMeta.nativeScale > 4)) {
        return null;
      }
      if (customMeta != null &&
          customMeta.paramFile.isNotEmpty &&
          customMeta.binFile.isNotEmpty) {
        final p = '$dirPath$sep${customMeta.paramFile}';
        final b = '$dirPath$sep${customMeta.binFile}';
        if (File(p).existsSync() && File(b).existsSync()) {
          return ResolvedModelWeights(
            modelId: id,
            modelName: customMeta.name,
            paramPath: p,
            binPath: b,
            nativeScale: customMeta.nativeScale,
          );
        }
      }

      // Generic paired stem scan inside model directory (supports all Upscayl 4x ncnn models
      // AND optional ONNX Runtime Transformer/CNN models like SwinIR / RGT / HAT / DAT-2)
      final files = Directory(dirPath).listSync().whereType<File>().toList();
      final onnxFile = files
          .where((f) =>
              f.path.toLowerCase().endsWith('.onnx') && f.lengthSync() > 1024)
          .firstOrNull;
      if (onnxFile != null) {
        final lowerName = onnxFile.path.split(sep).last.toLowerCase();
        int inferredScale = customMeta?.nativeScale ?? 4;
        if (customMeta == null) {
          if (lowerName.contains('2x') || lowerName.contains('x2')) {
            inferredScale = 2;
          } else if (lowerName.contains('3x') || lowerName.contains('x3')) {
            inferredScale = 3;
          }
        }
        final friendlyName = switch (id) {
          'swinir-m-4x-onnx' => 'SwinIR-M 4x (ONNX)',
          'rgt-4x-onnx' => 'RGT Transformer 4x (ONNX)',
          'ultrasharp-v2-4x-onnx' => 'UltraSharp v2 4x (ONNX)',
          _ => customMeta?.name ?? '$id (ONNX)',
        };
        return ResolvedModelWeights(
          modelId: id,
          modelName: friendlyName,
          paramPath: onnxFile.path,
          binPath: onnxFile.path,
          nativeScale: inferredScale.clamp(1, 4),
        );
      }
      final paramByStem = <String, File>{};
      final binByStem = <String, File>{};
      for (final f in files) {
        final name = f.path.split(sep).last;
        final lower = name.toLowerCase();
        if (lower.endsWith('.param')) {
          paramByStem[lower.substring(0, lower.length - 6)] = f;
        } else if (lower.endsWith('.bin')) {
          binByStem[lower.substring(0, lower.length - 4)] = f;
        }
      }
      final matchedStem =
          paramByStem.keys.where(binByStem.containsKey).firstOrNull;
      if (matchedStem != null) {
        final param = paramByStem[matchedStem]!;
        final bin = binByStem[matchedStem]!;
        int inferredScale = customMeta?.nativeScale ?? 4;
        if (customMeta == null) {
          if (matchedStem.contains('2x') || matchedStem.contains('x2')) {
            inferredScale = 2;
          } else if (matchedStem.contains('3x') || matchedStem.contains('x3')) {
            inferredScale = 3;
          }
        }
        return ResolvedModelWeights(
          modelId: id,
          modelName: customMeta?.name ?? id,
          paramPath: param.path,
          binPath: bin.path,
          nativeScale: inferredScale.clamp(2, 4),
        );
      }
      return null;
    }

    final direct = tryId(requestedModelId);
    if (direct != null) return direct;

    // Category-safe execution fallback: never silently run an anime model on a photo request!
    const animeModelIds = {
      'realesr-animevideov3',
      'realesrgan-x4plus-anime',
      'digital-art-4x',
      'realcugan-se',
      'realcugan-pro',
      'waifu2x-cunet',
    };
    final isAnimeReq = animeModelIds.contains(requestedModelId);
    final fallbacks = isAnimeReq
        ? const [
            'realesr-animevideov3',
            'realcugan-pro',
            'realcugan-se',
            'realesrgan-x4plus-anime',
          ]
        : const [
            'realesrgan-x4plus',
            'upscayl-lite-4x',
            'realesr-general-wdn-v3',
          ];
    for (final fb in fallbacks) {
      final hit = tryId(fb);
      if (hit != null) return hit;
    }
    return null;
  }

  /// Resolves installed 1x neural demoiré / pre-SR restoration weights (`category == 'demoire'`).
  /// Returns null when [requestedId] is empty or not installed on disk.
  ResolvedModelWeights? resolveDemoireWeights(String requestedId) {
    final id = requestedId.trim();
    if (id.isEmpty) return null;
    final cacheDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final sep = Platform.pathSeparator;
    final dirPath = '$cacheDir$sep$id';
    if (!Directory(dirPath).existsSync()) return null;

    final customMeta = ModelDownloadService.findCustomModelSync(id);
    if (customMeta != null && customMeta.category != 'demoire') {
      return null;
    }
    if (customMeta != null &&
        customMeta.paramFile.isNotEmpty &&
        customMeta.binFile.isNotEmpty) {
      final p = '$dirPath$sep${customMeta.paramFile}';
      final b = '$dirPath$sep${customMeta.binFile}';
      if (File(p).existsSync() && File(b).existsSync()) {
        return ResolvedModelWeights(
          modelId: id,
          modelName: customMeta.name,
          paramPath: p,
          binPath: b,
          nativeScale: 1,
        );
      }
    }

    final files = Directory(dirPath).listSync().whereType<File>().toList();
    final paramByStem = <String, File>{};
    final binByStem = <String, File>{};
    for (final f in files) {
      final name = f.path.split(sep).last;
      final lower = name.toLowerCase();
      if (lower.endsWith('.param')) {
        paramByStem[lower.substring(0, lower.length - 6)] = f;
      } else if (lower.endsWith('.bin')) {
        binByStem[lower.substring(0, lower.length - 4)] = f;
      }
    }
    final matchedStem =
        paramByStem.keys.where(binByStem.containsKey).firstOrNull;
    if (matchedStem == null) return null;
    final label = switch (id) {
      '1x-fatality-restore' => '1x Fatality 预清理',
      'esdnet-uhdm-demoire' => 'ESDNet-UHDM 去摩尔纹',
      _ => customMeta?.name ?? id,
    };
    return ResolvedModelWeights(
      modelId: id,
      modelName: label,
      paramPath: paramByStem[matchedStem]!.path,
      binPath: binByStem[matchedStem]!.path,
      nativeScale: 1,
    );
  }

  /// Resolves installed RIFE optical-flow weights (`flownet.param` + `flownet.bin`).
  ResolvedModelWeights? resolveRifeWeights(String requestedRifeId) {
    final cacheDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final sep = Platform.pathSeparator;
    final candidates = <String>[
      requestedRifeId,
      if (requestedRifeId != 'rife-v4.26') 'rife-v4.26',
      if (requestedRifeId != 'rife-v4.25') 'rife-v4.25',
      if (requestedRifeId != 'rife-v4.25-lite') 'rife-v4.25-lite',
      if (requestedRifeId != 'rife-v4.6') 'rife-v4.6',
      if (requestedRifeId != 'rife-v4') 'rife-v4',
    ];
    for (final id in candidates) {
      final dirPath = '$cacheDir$sep$id';
      if (id.isEmpty || id.contains('..') || id.contains('/') || id.contains('\\')) {
        continue;
      }
      final dir = Directory(dirPath);
      if (!dir.existsSync()) {
        continue;
      }
      final custom = ModelDownloadService.findCustomModelSync(id);
      if (custom != null && custom.category != 'rife_interp') {
        continue;
      }
      final files = <String, File>{
        for (final f in dir.listSync(followLinks: false).whereType<File>())
          f.uri.pathSegments.last.toLowerCase(): f,
      };
      final pairs = <(String, String)>[
        if (custom != null)
          (custom.paramFile.toLowerCase(), custom.binFile.toLowerCase()),
        ('flownet.param', 'flownet.bin'),
        for (final key in files.keys.where((k) => k.endsWith('.param')))
          (key, '${key.substring(0, key.length - 6)}.bin'),
      ];
      for (final (param, bin) in pairs) {
        final p = files[param];
        final b = files[bin];
        if (p == null || b == null || p.lengthSync() == 0 || b.lengthSync() == 0) {
          continue;
        }
        return ResolvedModelWeights(
          modelId: id,
          modelName: custom?.name ??
              switch (id) {
                'rife-v4.26' => 'RIFE v4.26 光流',
                'rife-v4.25' => 'RIFE v4.25 光流',
                'rife-v4.25-lite' => 'RIFE v4.25 Lite 光流',
                'rife-v4.6' => 'RIFE v4.6 光流',
                _ => 'RIFE v4.0 光流',
              },
          paramPath: p.path,
          binPath: b.path,
          nativeScale: 1,
        );
      }
    }
    return null;
  }

  /// Shared effective video CRF accounting for Quality (-2), Balanced (0), Speed (+1),
  /// ensuring storage estimation and actual FFmpeg encoding stay 100% consistent.
  static int effectiveVideoCrf(EnhancementSettings settings) {
    final delta = switch (settings.performancePriority) {
      PerformancePriority.quality => -2,
      PerformancePriority.balanced => 0,
      PerformancePriority.speed => 1,
    };
    return (settings.videoCrf + delta).clamp(12, 28);
  }

  /// Vulkan image upscale wrapper with automatic OOM tile-size backoff (e.g., 640 -> 384 -> 256 -> 192)
  /// so Quality mode uses maximum tile size on capable GPUs without crashing low-VRAM devices.
  Future<AiInferenceResult> _upscaleWithTileBackoff({
    required String srcPath,
    required String outputPath,
    required int srcWidth,
    required int srcHeight,
    required int targetScale,
    required ResolvedModelWeights? weights,
    required NativeGpuInfo gpuInfo,
    required EnhancementSettings settings,
    required double denoiseStrength,
    required double sharpenStrength,
    required bool deblockEnabled,
    required bool antiAliasEnabled,
    bool applyPost = false,
    bool enableTta = false,
    double demoireStrength = 0.0,
    ResolvedModelWeights? demoireWeights,
    required String imageFormatExt,
    required int imageQuality,
    bool isVideoFrame = false,
    bool Function()? isCancelled,
  }) async {
    final blendWeights = (!isVideoFrame &&
            weights != null &&
            targetScale > 1 &&
            settings.blendModelId.isNotEmpty &&
            settings.blendModelId != settings.upscaleModelId &&
            settings.blendAlpha > 0.001)
        ? resolveUpscalerWeights(settings.blendModelId, targetScale)
        : null;
    final ttaMode = (!isVideoFrame && enableTta && targetScale > 1)
        ? settings.imageTtaMode
        : 0;
    final faceWeights = (!isVideoFrame &&
            settings.faceRestoreEnabled &&
            settings.faceRestoreStrength > 0.005)
        ? resolveFaceRestoreWeights()
        : null;
    final oldPhotoScratch = (!isVideoFrame && settings.oldPhotoRestoreEnabled)
        ? settings.oldPhotoScratchStrength
        : 0.0;
    final oldPhotoTone = (!isVideoFrame && settings.oldPhotoRestoreEnabled)
        ? settings.oldPhotoToneStrength
        : 0.0;
    final initialTile = resolveEffectiveTileSize(settings, gpuInfo);
    final candidates = <int>[initialTile];
    for (final step in const [384, 256, 192, 128]) {
      if (step < initialTile) candidates.add(step);
    }

    Object? lastErr;
    for (final tile in candidates) {
      try {
        if (isCancelled?.call() == true) throw StateError('任务已取消');
        return await LuminaNcnnFfi.upscaleImageWithVulkan(
          tuning: applyPost ? settings.tuning : settings.tuning.base,
          srcPath: srcPath,
          outputPath: outputPath,
          isVideoFrame: isVideoFrame,
          isCancelled: isCancelled,
          srcWidth: srcWidth,
          srcHeight: srcHeight,
          targetScale: targetScale,
          paramPath: weights?.paramPath ?? '',
          binPath: weights?.binPath ?? '',
          nativeModelScale: weights?.nativeScale ?? 1,
          gpuIndex: gpuInfo.gpuIndex,
          tileSize: tile,
          denoiseStrength: denoiseStrength,
          sharpenStrength: sharpenStrength,
          deblockEnabled: deblockEnabled,
          antiAliasEnabled: antiAliasEnabled,
          demoireStrength: demoireStrength,
          demoireParamPath: demoireWeights?.paramPath,
          demoireBinPath: demoireWeights?.binPath,
          ttaMode: ttaMode,
          blendParamPath: blendWeights?.paramPath,
          blendBinPath: blendWeights?.binPath,
          blendNativeScale: blendWeights?.nativeScale ?? 4,
          blendAlpha: blendWeights != null ? settings.blendAlpha : 0.0,
          faceWeights: faceWeights,
          faceRestoreStrength: settings.faceRestoreStrength,
          faceFidelityW: settings.faceFidelityW,
          faceTtaEnabled: enableTta && settings.faceTtaEnabled,
          faceGrainMatch: settings.faceGrainMatch,
          oldPhotoScratchStrength: oldPhotoScratch,
          oldPhotoToneStrength: oldPhotoTone,
          imageFormatExt: imageFormatExt,
          imageQuality: imageQuality,
        );
      } catch (e) {
        lastErr = e;
      }
    }
    throw lastErr ?? StateError('Vulkan 推理失败');
  }

  /// Resolves Vulkan tile size according to Quality vs Speed priority:
  /// - Quality: generous tile size (320px on >=10GB, 256px on >=6GB, 192px on >=4GB;
  ///   pixel-identical with 16px overlap padding while preventing 999-layer RRDBNet OOM)
  /// - Speed: compact VRAM-bounded tile size (256px on >=8GB, 192px on >=4GB, 128px below)
  static int resolveEffectiveTileSize(
    EnhancementSettings settings,
    NativeGpuInfo gpuInfo,
  ) {
    final baseTile = gpuInfo.recommendedTileSize > 0
        ? gpuInfo.recommendedTileSize
        : (Platform.isAndroid ? 128 : 256);
    if (Platform.isAndroid) {
      return switch (settings.performancePriority) {
        PerformancePriority.quality => math.min(math.max(baseTile, 160), 256),
        PerformancePriority.balanced => math.min(math.max(baseTile, 128), 192),
        PerformancePriority.speed => math.min(baseTile, 128),
      };
    }
    final vramGb = gpuInfo.vramBytes / (1024 * 1024 * 1024);
    if (settings.performancePriority == PerformancePriority.quality) {
      if (vramGb >= 10.0) return math.min(math.max(baseTile, 320), 384);
      if (vramGb >= 6.0) return 256;
      if (vramGb >= 4.0) return 192;
      return 128;
    }
    if (settings.performancePriority == PerformancePriority.balanced) {
      if (vramGb >= 6.0) return 256;
      if (vramGb >= 4.0) return 192;
      return 128;
    }
    // Speed priority: fast throughput + compact VRAM footprint
    if (vramGb >= 6.0) return math.min(baseTile, 256);
    if (vramGb >= 4.0) return math.min(baseTile, 192);
    return math.min(baseTile, 128);
  }

  Future<int> _cleanBeforeScale({
    required String source,
    required String output,
    required int width,
    required int height,
    required EnhancementSettings settings,
    required NativeGpuInfo gpuInfo,
    required ResolvedModelWeights? neural,
    bool isVideoFrame = false,
    bool Function()? isCancelled,
  }) async {
    if (neural == null) {
      return LuminaNcnnFfi.postprocessImageFile(
        srcPath: source,
        outputPath: output,
        width: width,
        height: height,
        denoiseStrength: 0,
        sharpenStrength: 0,
        deblockEnabled: false,
        antiAliasEnabled: false,
        demoireStrength: settings.demoireStrength,
        isVideoFrame: isVideoFrame,
        isCancelled: isCancelled,
      );
    }
    final result = await _upscaleWithTileBackoff(
      srcPath: source,
      outputPath: output,
      srcWidth: width,
      srcHeight: height,
      targetScale: 1,
      weights: null,
      gpuInfo: gpuInfo,
      settings: settings,
      denoiseStrength: 0,
      sharpenStrength: 0,
      deblockEnabled: false,
      antiAliasEnabled: false,
      demoireStrength: settings.demoireStrength,
      demoireWeights: neural,
      imageFormatExt: 'png',
      imageQuality: 100,
      isVideoFrame: isVideoFrame,
      isCancelled: isCancelled,
    );
    unawaited(ModelStatsService.recordUsage(neural.modelId));
    return result.elapsedMs;
  }

  // Keep both branches in one filter graph: no extra file or decoder.
  // The shader output supplies color. Only source luma contributes grain.
  static String _shaderMix(String graph, int w, int h, DetailTuning t,
      {bool image = false}) {
    if (t.ai >= 1 && t.texture <= 0) return graph;
    final fmt = image ? 'yuva444p' : 'yuv420p';
    final useBase = t.ai < 1;
    final useBand = t.texture > 0;
    final extra = useBase && useBand ? 'split[base][band]' : useBase ? 'null[base]' : 'null[band]';
    return [
      'split[model][ref]',
      '[model]$graph,format=$fmt[sr]',
      '[ref]format=$fmt,$extra',
      if (useBase) '[base]scale=$w:$h:flags=bicubic[resized]',
      if (useBand) "[band]convolution=0m='0 -1 0 -1 4 -1 0 -1 0':0rdiv=0.18:0bias=128,scale=$w:$h:flags=bilinear[hp]",
      if (useBase) '[sr][resized]blend=all_opacity=${t.ai}${useBand ? "[mixed]" : ""}',
      if (useBand) '${useBase ? "[mixed]" : "[sr]"}[hp]blend=c0_mode=grainmerge:c0_opacity=${t.texture}',
    ].join(';');
  }

  static List<String> _extraFilters(DetailTuning t) => [
    if (t.clarity > 0) 'unsharp=11:11:${t.clarity*.65}:5:5:0',
    if (t.unsharp > 0) 'unsharp=5:5:${t.unsharp*1.8}:5:5:0',
    if (t.detail > 0) 'unsharp=3:3:${t.detail}:3:3:0',
    if (t.edge > 0) 'cas=strength=${t.edge}',
  ];

  /// Generates a real-time before/after Vulkan AI comparison preview for either
  /// an Image or a representative Video frame.
  Future<LivePreviewOutcome> runLiveAiPreview({
    Offset? region,
    double? seekFraction,
    required QueueTaskItem task,
    required EnhancementSettings settings,
    required NativeGpuInfo gpuInfo,
    bool Function()? isCancelled,
  }) async {
    void checkCancelled() {
      if (isCancelled?.call() == true) throw StateError('任务已取消');
    }

    checkCancelled();
    final tempDir = await (_session ??= _openPreviewSession());
    checkCancelled();
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final sep = Platform.pathSeparator;

    String beforePath = task.media.path;
    int srcW = task.media.width;
    int srcH = task.media.height;

    // Preview sampling: Quality 1280px, Balanced 960px, Speed 800px.
    final maxPreviewEdge = switch (settings.performancePriority) {
      PerformancePriority.quality => 1280,
      PerformancePriority.balanced => 960,
      PerformancePriority.speed => 800,
    };
    final longEdge = math.max(srcW, srcH);
    final needDownscalePreview = region == null && longEdge > maxPreviewEdge;
    String? crop;
    if (region != null) {
      // Source pixels, including a 32px guard band on each side of a 512px patch.
      srcW = math.min(576, srcW);
      srcH = math.min(576, srcH);
      final x = (region.dx * task.media.width - srcW / 2).round().clamp(0, task.media.width - srcW);
      final y = (region.dy * task.media.height - srcH / 2).round().clamp(0, task.media.height - srcH);
      crop = 'crop=$srcW:$srcH:$x:$y:exact=1';
    }
    final seconds = seekFraction == null || task.media.durationSecs == null
        ? .5 : (task.media.durationSecs! * seekFraction.clamp(0.0, .999));

    if (needDownscalePreview) {
      final ratio = maxPreviewEdge / longEdge;
      srcW = math.max(16, ((srcW * ratio).round() ~/ 2) * 2);
      srcH = math.max(16, ((srcH * ratio).round() ~/ 2) * 2);
    }

    var seekPreview = task.media.kind == MediaKind.video;
    if (task.media.kind == MediaKind.video || needDownscalePreview || crop != null) {
      beforePath = '${tempDir.path}${sep}before_$stamp.png';
      _ownedPreviewPaths.add(beforePath);
      if (Platform.isAndroid) {
        int? cropX, cropY, cropW, cropH;
        if (region != null) {
          cropW = srcW;
          cropH = srcH;
          cropX = (region.dx * task.media.width - srcW / 2)
              .round()
              .clamp(0, math.max(0, task.media.width - srcW));
          cropY = (region.dy * task.media.height - srcH / 2)
              .round()
              .clamp(0, math.max(0, task.media.height - srcH));
        }
        final ok = await AndroidMediaBridge.extractPreviewFrame(
          srcPath: task.media.path,
          outPath: beforePath,
          isVideo: task.media.kind == MediaKind.video,
          positionSecs: seconds,
          cropX: cropX,
          cropY: cropY,
          cropW: cropW,
          cropH: cropH,
          targetWidth: needDownscalePreview ? srcW : null,
          targetHeight: needDownscalePreview ? srcH : null,
        );
        if (!ok || !File(beforePath).existsSync() || File(beforePath).lengthSync() == 0) {
          throw StateError('无法通过 Android 原生解码器抽取预览源帧');
        }
      } else {
        final extArgs = <String>[
          '-n',
          '-v', 'error',
          if (task.media.kind == MediaKind.video) ...['-ss', seconds.toStringAsFixed(4)],
          '-i', task.media.path,
          '-frames:v', '1',
          if (crop != null) ...['-vf', crop],
          if (needDownscalePreview) ...['-vf', 'scale=$srcW:$srcH:flags=lanczos'],
          beforePath,
        ];
        final extProc = await _encodePreview(extArgs);
        if (extProc.exitCode != 0 || !File(beforePath).existsSync() || File(beforePath).lengthSync() == 0) {
          if (File(beforePath).existsSync()) await File(beforePath).delete();
          seekPreview = false;
          final retry = await _encodePreview([
            '-n',
            '-v', 'error',
            '-i', task.media.path,
            '-frames:v', '1',
            if (crop != null) ...['-vf', crop],
            if (needDownscalePreview) ...['-vf', 'scale=$srcW:$srcH:flags=lanczos'],
            beforePath,
          ]);
          if (retry.exitCode != 0 || !File(beforePath).existsSync()) {
            throw StateError('无法抽取预览源帧: ${retry.stderr}');
          }
        }
      }
    }
    checkCancelled();

    final rawAfterPath =
        '${tempDir.path}${sep}raw_${settings.upscaleFactor.label}_$stamp.png';
    final afterPath =
        '${tempDir.path}${sep}after_${settings.upscaleFactor.label}_$stamp.png';
    _ownedPreviewPaths.addAll([rawAfterPath, afterPath]);
    final demoireWeights = resolveDemoireWeights(settings.aiDemoireModelId);
    final hasDemoire =
        settings.demoireStrength > 0.005 || demoireWeights != null;

    // When Super-Resolution is turned OFF (ScaleFactor.x1), run 1x neural demoiré (if enabled)
    // and/or fast native zero-weight pre-SR demoiré + 5x5 USM sharpen / bilateral denoise!
    if (settings.upscaleFactor == ScaleFactor.x1) {
      final hasPost = settings.tuning.hasPost || settings.denoiseStrength > 0.005 ||
          settings.sharpenStrength > 0.005 ||
          settings.deblockEnabled ||
          settings.antiAliasEnabled;
      if (demoireWeights != null && gpuInfo.nativeLibraryLoaded) {
        final aiRes = await _upscaleWithTileBackoff(
          srcPath: beforePath,
          outputPath: rawAfterPath,
          srcWidth: srcW,
          srcHeight: srcH,
          targetScale: 1,
          weights: null,
          gpuInfo: gpuInfo,
          settings: settings,
          denoiseStrength: 0.0,
          sharpenStrength: 0.0,
          deblockEnabled: false,
          antiAliasEnabled: false,
          demoireStrength: settings.demoireStrength,
          demoireWeights: demoireWeights,
          imageFormatExt: 'png',
          imageQuality: 95,
          isCancelled: isCancelled,
        );
        checkCancelled();
        String displayPath = rawAfterPath;
        int postMs = 0;
        if (hasPost) {
          postMs = await LuminaNcnnFfi.postprocessImageFile(
            tuning: settings.tuning,
            srcPath: rawAfterPath,
            outputPath: afterPath,
            width: srcW,
            height: srcH,
            denoiseStrength: settings.denoiseStrength,
            sharpenStrength: settings.sharpenStrength,
            deblockEnabled: settings.deblockEnabled,
            antiAliasEnabled: settings.antiAliasEnabled,
          );
          displayPath = afterPath;
        }
        unawaited(ModelStatsService.recordUsage(demoireWeights.modelId));
        final baseLabel = '${demoireWeights.modelName} (1×) · ${aiRes.engineLabel}';
        final dmTag = settings.demoireStrength > 0.005
            ? ' · 去摩尔纹${(settings.demoireStrength * 100).round()}%'
            : '';
        final fxTag = hasPost
            ? ' · 锐化${(settings.sharpenStrength * 100).round()}% 降噪${(settings.denoiseStrength * 100).round()}%'
            : '';
        return LivePreviewOutcome(
          beforePath: beforePath,
          afterPath: displayPath,
          rawAfterPath: rawAfterPath,
          outputWidth: srcW,
          outputHeight: srcH,
          baseEngineLabel: '$baseLabel$dmTag',
          telemetryLabel: '$baseLabel$dmTag$fxTag · ${aiRes.elapsedMs + postMs} ms',
          usedVulkanAi: aiRes.usedVulkanAi,
        );
      }

      if (settings.demoireStrength > 0.005 && gpuInfo.nativeLibraryLoaded) {
        await LuminaNcnnFfi.postprocessImageFile(
          srcPath: beforePath,
          outputPath: rawAfterPath,
          width: srcW,
          height: srcH,
          denoiseStrength: 0.0,
          sharpenStrength: 0.0,
          deblockEnabled: false,
          antiAliasEnabled: false,
          demoireStrength: settings.demoireStrength,
        );
      } else {
        final stage = await MediaOutputStage.create(rawAfterPath);
        try {
          await File(beforePath).copy(stage.file.path);
          stage.commit();
        } finally {
          await stage.dispose();
        }
      }
      String displayPath = rawAfterPath;
      int postMs = 0;
      if (hasPost && gpuInfo.nativeLibraryLoaded) {
        postMs = await LuminaNcnnFfi.postprocessImageFile(
          tuning: settings.tuning,
          srcPath: rawAfterPath,
          outputPath: afterPath,
          width: srcW,
          height: srcH,
          denoiseStrength: settings.denoiseStrength,
          sharpenStrength: settings.sharpenStrength,
          deblockEnabled: settings.deblockEnabled,
          antiAliasEnabled: settings.antiAliasEnabled,
        );
        displayPath = afterPath;
      }
      final baseLabel = settings.demoireStrength > 0.005
          ? '已关闭超分 · 去摩尔纹${(settings.demoireStrength * 100).round()}%'
          : '已关闭超分 · 原尺寸画质增强';
      final fxTag = hasPost
          ? ' · 锐化${(settings.sharpenStrength * 100).round()}% 降噪${(settings.denoiseStrength * 100).round()}%'
          : (hasDemoire ? '' : ' · 原图直出');
      return LivePreviewOutcome(
        beforePath: beforePath,
        afterPath: displayPath,
        rawAfterPath: rawAfterPath,
        outputWidth: srcW,
        outputHeight: srcH,
        baseEngineLabel: baseLabel,
        telemetryLabel: '$baseLabel$fxTag · $postMs ms',
        usedVulkanAi: false,
      );
    }

    // Ultra-fast 336KB zero-weight Anime4K v4 GLSL shader path via Vulkan libplacebo (desktop FFmpeg only)
    if (!Platform.isAndroid && settings.upscaleModelId == 'anime4k-v4') {
      final shaderPath = await resolveAnime4kShaderPath();
      final targetW = srcW * settings.upscaleFactor.value;
      final targetH = srcH * settings.upscaleFactor.value;
      final sw = Stopwatch()..start();
      File? clean;
      bool usedShader = false;
      try {
        if (hasDemoire && gpuInfo.nativeLibraryLoaded) {
          final path = '${tempDir.path}${sep}predm_$stamp.png';
          _ownedPreviewPaths.add(path);
          final full = needDownscalePreview;
          await _cleanBeforeScale(
            source: full ? task.media.path : beforePath,
            output: path,
            width: full ? task.media.width : srcW,
            height: full ? task.media.height : srcH,
            settings: settings,
            gpuInfo: gpuInfo,
            neural: demoireWeights,
            isVideoFrame: full && seekPreview,
          );
          clean = File(path);
        }
        final input = clean?.path ?? beforePath;
        final resize = clean != null && needDownscalePreview
            ? 'scale=$srcW:$srcH:flags=lanczos,'
            : '';
        if (shaderPath != null) {
          final shader = File(shaderPath);
          final vkDev = gpuInfo.gpuIndex >= 0 ? gpuInfo.gpuIndex : 0;
          final rc = await _runFfmpegWithTimeout(
            [
              '-n', '-v', 'error',
              '-init_hw_device', 'vulkan=vk:$vkDev', '-filter_hw_device', 'vk',
              '-i', File(input).absolute.path,
              '-vf',
              resize + _shaderMix('format=rgba,hwupload,libplacebo=w=$targetW:h=$targetH:custom_shader_path=${shader.uri.pathSegments.last}:upscaler=ewa_lanczos,hwdownload,format=rgba', targetW, targetH, settings.tuning, image: true),
              '-frames:v', '1', '-update', '1', File(rawAfterPath).absolute.path,
            ],
            workingDirectory: shader.parent.path,
          );
          usedShader = rc == 0;
        }
        if (!usedShader) {
          final result = await _encodePreview([
            '-n', '-v', 'error', '-i', input,
            '-vf', '${resize}scale=$targetW:$targetH:flags=lanczos',
            '-frames:v', '1', rawAfterPath,
          ]);
          if (result.exitCode != 0) {
            throw StateError('生成预览图失败: ${result.stderr}');
          }
        }
      } finally {
        final temp = clean;
        if (temp != null) {
          await temp.delete().catchError((_) => temp);
        }
      }
      sw.stop();
      final hasPost = settings.tuning.hasPost || settings.denoiseStrength > 0.005 ||
          settings.sharpenStrength > 0.005 ||
          settings.deblockEnabled ||
          settings.antiAliasEnabled;
      String displayPath = rawAfterPath;
      int postMs = 0;
      if (hasPost && gpuInfo.nativeLibraryLoaded) {
        postMs = await LuminaNcnnFfi.postprocessImageFile(
          tuning: settings.tuning,
          srcPath: rawAfterPath,
          outputPath: afterPath,
          width: targetW,
          height: targetH,
          denoiseStrength: settings.denoiseStrength,
          sharpenStrength: settings.sharpenStrength,
          deblockEnabled: settings.deblockEnabled,
          antiAliasEnabled: settings.antiAliasEnabled,
        );
        displayPath = afterPath;
      }
      final dmTag = settings.demoireStrength > 0.005
          ? ' + 去摩尔纹${(settings.demoireStrength * 100).round()}%'
          : '';
      final baseLabel = usedShader
          ? 'Anime4K v4 GLSL$dmTag · Vulkan libplacebo'
          : 'Lanczos 预览$dmTag';
      final fxTag = hasPost
          ? ' · 锐化${(settings.sharpenStrength * 100).round()}% 降噪${(settings.denoiseStrength * 100).round()}%'
          : '';
      if (usedShader) {
        unawaited(ModelStatsService.recordUsage('anime4k-v4'));
      }
      return LivePreviewOutcome(
        beforePath: beforePath,
        afterPath: displayPath,
        rawAfterPath: rawAfterPath,
        outputWidth: targetW,
        outputHeight: targetH,
        baseEngineLabel: baseLabel,
        telemetryLabel: '$baseLabel$fxTag · ${sw.elapsedMilliseconds + postMs} ms',
        usedVulkanAi: usedShader || (demoireWeights != null && gpuInfo.gpuIndex >= 0),
      );
    }

    final weights = resolveUpscalerWeights(
      settings.upscaleModelId,
      settings.upscaleFactor.value,
    );

    if (weights != null && gpuInfo.nativeLibraryLoaded) {
      // First generate clean raw AI-upscaled base (including pre-SR demoiré, 0 postprocess)
      // so subsequent sharpen/denoise slider drags re-filter in ~120ms without re-running Vulkan!
      final aiRes = await _upscaleWithTileBackoff(
        srcPath: beforePath,
        outputPath: rawAfterPath,
        srcWidth: srcW,
        srcHeight: srcH,
        targetScale: settings.upscaleFactor.value,
        weights: weights,
        gpuInfo: gpuInfo,
        settings: settings,
        denoiseStrength: 0.0,
        sharpenStrength: 0.0,
        deblockEnabled: false,
        antiAliasEnabled: false,
        demoireStrength: settings.demoireStrength,
        demoireWeights: demoireWeights,
        imageFormatExt: 'png',
        imageQuality: 95,
        isCancelled: isCancelled,
      );
      checkCancelled();

      final hasPost = settings.tuning.hasPost || settings.denoiseStrength > 0.005 ||
          settings.sharpenStrength > 0.005 ||
          settings.deblockEnabled ||
          settings.antiAliasEnabled;
      String displayPath = rawAfterPath;
      int postMs = 0;
      if (hasPost) {
        postMs = await LuminaNcnnFfi.postprocessImageFile(
          tuning: settings.tuning,
          srcPath: rawAfterPath,
          outputPath: afterPath,
          width: aiRes.outputWidth,
          height: aiRes.outputHeight,
          denoiseStrength: settings.denoiseStrength,
          sharpenStrength: settings.sharpenStrength,
          deblockEnabled: settings.deblockEnabled,
          antiAliasEnabled: settings.antiAliasEnabled,
        );
        displayPath = afterPath;
      }

      final dmPrefix = demoireWeights != null
          ? '${demoireWeights.modelName} → '
          : (settings.demoireStrength > 0.005
              ? '去摩尔纹${(settings.demoireStrength * 100).round()}% → '
              : '');
      final baseLabel = '$dmPrefix${weights.modelName} · ${aiRes.engineLabel}';
      final fxTag = hasPost
          ? ' · 锐化${(settings.sharpenStrength * 100).round()}% 降噪${(settings.denoiseStrength * 100).round()}%'
          : '';
      if (demoireWeights != null) {
        unawaited(ModelStatsService.recordUsage(demoireWeights.modelId));
      }
      unawaited(ModelStatsService.recordUsage(weights.modelId));
      return LivePreviewOutcome(
        beforePath: beforePath,
        afterPath: displayPath,
        rawAfterPath: rawAfterPath,
        outputWidth: aiRes.outputWidth,
        outputHeight: aiRes.outputHeight,
        baseEngineLabel: baseLabel,
        telemetryLabel: '$baseLabel$fxTag · ${aiRes.elapsedMs + postMs} ms',
        usedVulkanAi: aiRes.usedVulkanAi,
      );
    }

    // Fallback if model weights are not downloaded yet
    final sw = Stopwatch()..start();
    final targetW = srcW * settings.upscaleFactor.value;
    final targetH = srcH * settings.upscaleFactor.value;
    final proc = await _encodePreview([
      '-n',
      '-v', 'error',
      '-i', beforePath,
      '-vf', 'scale=$targetW:$targetH:flags=lanczos',
      rawAfterPath,
    ]);
    sw.stop();
    if (proc.exitCode != 0 || !File(rawAfterPath).existsSync()) {
      throw StateError('生成预览图失败: ${proc.stderr}');
    }
    final hasFilters = settings.tuning.hasPost || settings.denoiseStrength > .005 ||
        settings.sharpenStrength > .005;
    if (hasFilters && gpuInfo.nativeLibraryLoaded) {
      await LuminaNcnnFfi.postprocessImageFile(
        srcPath: rawAfterPath, outputPath: afterPath, width: targetW, height: targetH,
        tuning: settings.tuning, denoiseStrength: settings.denoiseStrength,
        sharpenStrength: settings.sharpenStrength, deblockEnabled: settings.deblockEnabled,
        antiAliasEnabled: settings.antiAliasEnabled);
    }
    return LivePreviewOutcome(
      beforePath: beforePath,
      afterPath: hasFilters && gpuInfo.nativeLibraryLoaded ? afterPath : rawAfterPath,
      rawAfterPath: rawAfterPath,
      outputWidth: targetW,
      outputHeight: targetH,
      baseEngineLabel: 'Lanczos 预览 (未下载模型)',
      telemetryLabel: 'Lanczos 预览 (未下载模型) · ${sw.elapsedMilliseconds} ms',
      usedVulkanAi: false,
    );
  }

  /// Fast post-processing refresh on an already-computed [LivePreviewOutcome] when the user
  /// adjusts USM Sharpen / Bilateral Denoise sliders (~100ms, zero re-inference).
  Future<LivePreviewOutcome> reapplyPreviewPostprocess({
    required LivePreviewOutcome base,
    required EnhancementSettings settings,
  }) async {
    final hasPost = settings.tuning.hasPost || settings.denoiseStrength > 0.005 ||
        settings.sharpenStrength > 0.005 ||
        settings.deblockEnabled ||
        settings.antiAliasEnabled;
    if (!hasPost) {
      return LivePreviewOutcome(
        beforePath: base.beforePath,
        afterPath: base.rawAfterPath,
        rawAfterPath: base.rawAfterPath,
        outputWidth: base.outputWidth,
        outputHeight: base.outputHeight,
        baseEngineLabel: base.baseEngineLabel,
        telemetryLabel: '${base.baseEngineLabel} · 原生输出',
        usedVulkanAi: base.usedVulkanAi,
      );
    }
    final tempDir = await (_session ??= _openPreviewSession());
    final outPath =
        '${tempDir.path}${Platform.pathSeparator}fx_${DateTime.now().microsecondsSinceEpoch}.png';
    _ownedPreviewPaths.add(outPath);
    final ms = await LuminaNcnnFfi.postprocessImageFile(
      tuning: settings.tuning,
      srcPath: base.rawAfterPath,
      outputPath: outPath,
      width: base.outputWidth,
      height: base.outputHeight,
      denoiseStrength: settings.denoiseStrength,
      sharpenStrength: settings.sharpenStrength,
      deblockEnabled: settings.deblockEnabled,
      antiAliasEnabled: settings.antiAliasEnabled,
    );
    return LivePreviewOutcome(
      beforePath: base.beforePath,
      afterPath: outPath,
      rawAfterPath: base.rawAfterPath,
      outputWidth: base.outputWidth,
      outputHeight: base.outputHeight,
      baseEngineLabel: base.baseEngineLabel,
      telemetryLabel:
          '${base.baseEngineLabel} · 锐化${(settings.sharpenStrength * 100).round()}% 降噪${(settings.denoiseStrength * 100).round()}% · $ms ms',
      usedVulkanAi: base.usedVulkanAi,
    );
  }

  /// Mirrors `rust/src/estimator.rs` formula for instant 120Hz UI responsiveness.
  SingleEstimateView estimateSingle(MediaSpec media, EnhancementSettings cfg) {
    final s = cfg.upscaleFactor.value;
    final targetW = media.width * s;
    final targetH = media.height * s;
    final targetMp = (targetW * targetH) / 1e6;

    if (media.kind == MediaKind.image) {
      final srcPixels = math.max(1, media.width * media.height);
      final srcBpp = media.fileSizeBytes / srcPixels;
      final q = cfg.imageQuality.clamp(60, 100);
      final baseBpp = switch (cfg.effectiveImageFormat) {
        ImageFormatOut.png => 1.45,
        ImageFormatOut.tiff => 4.0,
        ImageFormatOut.bmp => 3.0,
        ImageFormatOut.jpg => 0.24 * math.pow(2.0, (q - 92) / 12),
        ImageFormatOut.webp => 0.16 * math.pow(2.0, (q - 90) / 12),
      };
      final refBpp = switch (media.containerFormat.toLowerCase()) {
        'jpeg' || 'jpg' => 0.24,
        'webp' => 0.16,
        'bmp' => 3.0,
        _ => 1.45,
      };
      final entropy = math.pow(srcBpp / refBpp, 0.25).clamp(0.65, 1.35);
      final estOut = switch(cfg.effectiveImageFormat) {
        ImageFormatOut.bmp => 54 + ((targetW*3+3) ~/4)*4*targetH,
        ImageFormatOut.tiff => targetW*targetH*4 + targetH*16+4096,
        _ => (targetW * targetH * baseBpp * entropy).ceil(),
      };
      return SingleEstimateView(
        sourcePath: media.path,
        targetWidth: targetW,
        targetHeight: targetH,
        targetMegapixels: targetMp,
        estimatedOutputBytes: estOut,
        estimatedTempBytes: targetW * targetH * 4,
        pipelineMode: PipelineMode.zeroTempStreaming,
      );
    }

    final srcFps = media.fps ?? 24.0;
    final targetFps = cfg.outputFps(srcFps);
    final duration = media.durationSecs ?? 60.0;
    final inferredSrcBps = (media.videoBitrateBps ?? 0) > 0
        ? media.videoBitrateBps!
        : math.max(128000.0, media.width * media.height * srcFps * 0.09);
    final kCodec = switch (cfg.effectiveVideoCodec) {
      VideoCodec.h264 => 1.0,
      VideoCodec.h265 => 0.62,
      VideoCodec.av1 => 0.50,
    };
    final crfFactor = math.pow(2.0, (20.0 - effectiveVideoCrf(cfg)) / 6.5);
    final estVideoBps = cfg.videoKbps > 0 ? cfg.videoKbps * 1000 : inferredSrcBps *
        math.pow(s, 1.55) *
        math.pow(targetFps / srcFps, 0.55) *
        kCodec *
        crfFactor;
    final audioBps = cfg.keepAudio
        ? (cfg.compatibilityMode || _needsAac(media,cfg)) && media.audioCodec != null
            ? 192000
            : (media.audioBitrateBps ?? (media.audioCodec == null ? 0 : 128000))
        : 0;
    final estTotalBps = estVideoBps + audioBps;
    final estOut = (estTotalBps * duration * 1.03 / 8).ceil();
    final useChunked = cfg.chunkedResumeEnabled &&
        duration > VideoChunkResumeService.defaultAutoThresholdSecs;

    return SingleEstimateView(
      sourcePath: media.path,
      targetWidth: targetW,
      targetHeight: targetH,
      targetMegapixels: targetMp,
      targetFps: targetFps,
      estimatedOutputBytes: estOut,
      estimatedTempBytes:
          useChunked ? (estOut * 1.05).ceil() : 16 * 1024 * 1024,
      pipelineMode: useChunked
          ? PipelineMode.chunkedResumable
          : PipelineMode.zeroTempStreaming,
      estimatedBitrateBps: estTotalBps.round(),
    );
  }

  BatchStorageSummary estimateBatch(
    List<MediaSpec> items,
    EnhancementSettings cfg, {
    required int availableDiskBytes,
  }) {
    final singles = items.map((m) => estimateSingle(m, cfg)).toList();
    final totalIn = items.fold<int>(0, (s, e) => s + e.fileSizeBytes);
    final totalOut = singles.fold<int>(0, (s, e) => s + e.estimatedOutputBytes);
    final peakTemp = singles.fold<int>(
      0,
      (mx, e) => math.max(mx, e.estimatedTempBytes),
    );
    final requiredWithMargin = ((totalOut + peakTemp) * 115 + 99) ~/ 100;
    final ratio = availableDiskBytes > 0
        ? requiredWithMargin / availableDiskBytes
        : (availableDiskBytes < 0 || items.isEmpty ? 0.0 : 1.0);

    final StorageRiskLevel risk;
    final String advisory;
    if (items.isEmpty) {
      risk = StorageRiskLevel.safe;
      advisory = '已就绪：添加图片或视频后自动实时计算目标体积与零临时帧安全余量。';
    } else if (availableDiskBytes < 0) {
      risk = StorageRiskLevel.warning;
      advisory = '无法查询磁盘可用空间，请确认输出目录容量。';
    } else if (ratio >= 1.0) {
      risk = StorageRiskLevel.insufficient;
      advisory = '空间不足！请切换至更大磁盘目录、改用 H.265/AV1 编码或减少单批任务数。';
    } else if (ratio >= 0.75) {
      risk = StorageRiskLevel.warning;
      advisory = '空间较紧张（预计占用 ${(ratio * 100).toStringAsFixed(0)}% 可用空间），建议改用 HEVC/AV1。';
    } else {
      advisory = items.any((m) => m.kind == MediaKind.video)
          ? '视频采用连续流式零临时帧处理，已预留临时空间。'
          : '已计入单张图片的 RGBA 临时空间峰值。';
      risk = StorageRiskLevel.safe;
    }

    return BatchStorageSummary(
      items: singles,
      totalInputBytes: totalIn,
      totalEstimatedOutputBytes: totalOut,
      peakTempBytes: peakTemp,
      requiredBytesWithMargin: requiredWithMargin,
      availableDiskBytes: availableDiskBytes,
      usageRatio: ratio,
      riskLevel: risk,
      advisoryMessage: advisory,
    );
  }

  /// Fast local media probe:
  /// - Static images (PNG/JPG/JPEG/WebP/BMP): pure-Dart binary header sniffer
  ///   (<0.5ms, zero child process, full EXIF rotation + APNG/anim-WebP guard).
  /// - Videos / animated images / exotic formats (TIFF/HEIC/AVIF): `ffprobe`.
  Future<MediaSpec> probeLocalFile(String path) async {
    final file = File(path);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file || stat.size == 0) {
      throw const FormatException('Empty or missing file');
    }
    final name = file.uri.pathSegments.last;
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    var isVideo = videoExtensions.contains(ext);

    if (!isVideo && const {'png', 'jpg', 'jpeg', 'webp', 'bmp'}.contains(ext)) {
      final fast = await _fastSniffStaticImage(file, stat.size, name, ext);
      if (fast != null) return fast;
    }

    if (Platform.isAndroid) {
      final aProbe = await AndroidMediaBridge.probeMedia(file.absolute.path);
      if (aProbe != null) {
        final mp = (aProbe.width * aProbe.height) / 1e6;
        if (!aProbe.isVideo) {
          return MediaSpec(
            path: path,
            fileName: name,
            kind: MediaKind.image,
            fileSizeBytes: aProbe.fileSizeBytes > 0 ? aProbe.fileSizeBytes : stat.size,
            containerFormat: ext.isEmpty ? 'png' : ext,
            width: aProbe.width,
            height: aProbe.height,
            megapixels: mp,
            hasAlpha: aProbe.hasAlpha,
          );
        }
        final dur = (aProbe.durationSecs != null && aProbe.durationSecs! > 0)
            ? aProbe.durationSecs!
            : 0.0;
        final fps = (aProbe.fps != null && aProbe.fps! > 0.5) ? aProbe.fps! : 30.0;
        return MediaSpec(
          path: path,
          fileName: name,
          kind: MediaKind.video,
          fileSizeBytes: aProbe.fileSizeBytes > 0 ? aProbe.fileSizeBytes : stat.size,
          containerFormat: ext.isEmpty ? 'mp4' : ext,
          width: aProbe.width,
          height: aProbe.height,
          megapixels: mp,
          durationSecs: dur > 0 ? dur : null,
          fps: fps,
          frameCount: dur > 0 ? (dur * fps).round() : null,
          totalBitrateBps: aProbe.bitrateBps,
          videoBitrateBps: aProbe.bitrateBps,
          videoCodec: aProbe.codec,
          audioCodec: aProbe.hasAudio ? 'aac' : null,
        );
      }
      if (isVideo) {
        throw const FormatException('Android MediaExtractor 无法读取此视频流');
      }
    }

    // Use ffprobe for videos, animated GIF/APNG/WebP, TIFF/AVIF/HEIC, or header fallback.
    try {
      final proc = await Process.run(
        InstalledRuntime.ffprobe,
        [
          '-v', 'quiet',
          '-print_format', 'json',
          '-show_format',
          '-show_streams',
          if (const {'gif','apng','webp','png'}.contains(ext)) '-count_packets',
          file.absolute.path,
        ],
        stdoutEncoding: const Utf8Codec(allowMalformed: true),
        stderrEncoding: const Utf8Codec(allowMalformed: true),
      );
      if (proc.exitCode == 0 && (proc.stdout as String).trim().startsWith('{')) {
        final parsed = jsonDecode(proc.stdout as String) as Map<String, dynamic>;
        final streams = (parsed['streams'] as List<dynamic>? ?? []);
        final fmt = (parsed['format'] as Map<String, dynamic>? ?? {});
        Map<String, dynamic>? vStream;
        Map<String, dynamic>? aStream;
        for (final s in streams) {
          final sm = s as Map<String, dynamic>;
          if (sm['codec_type'] == 'video' && vStream == null) vStream = sm;
          if (sm['codec_type'] == 'audio' && aStream == null) aStream = sm;
        }
        if (vStream != null) {
          var w = (vStream['width'] as num?)?.toInt() ?? 0;
          var h = (vStream['height'] as num?)?.toInt() ?? 0;
          // Handle EXIF / DisplayMatrix 90 or 270 degree rotation so displayed dimensions match decoded frames
          final sideData = (vStream['side_data_list'] as List<dynamic>? ?? []);
          for (final sd in sideData) {
            final rot = ((sd as Map<String, dynamic>)['rotation'] as num?)?.toInt();
            if (rot != null && (rot.abs() == 90 || rot.abs() == 270)) {
              final tmpDim = w;
              w = h;
              h = tmpDim;
              break;
            }
          }
          if (w > 0 && h > 0) {
            final pixFmt = '${vStream['pix_fmt'] ?? ''}';
            final depth = int.tryParse('${vStream['bits_per_raw_sample']}') ?? 0;
            final bitDepth = depth > 0 ? depth :
                int.tryParse(RegExp(r'(9|10|12|14|16|32)(?:le|be)$').firstMatch(pixFmt)?.group(1) ?? '') ??
                (pixFmt.startsWith('rgb48') || pixFmt.startsWith('rgba64') ? 16 : 8);
            final codec = vStream['codec_name'];
            final count = int.tryParse('${vStream['nb_frames']}') ??
                int.tryParse('${vStream['nb_read_packets']}');
            if (codec == 'gif' || codec == 'apng' || codec == 'webp_anim') {
              isVideo = count != 1;
            }
            final hasAlpha = pixFmt.contains('rgba') || pixFmt.contains('bgra') || pixFmt.contains('yuva') || pixFmt.startsWith('gbrap') || pixFmt.startsWith('ya');
            if (!isVideo) {
              return MediaSpec(
                path: path,
                fileName: name,
                kind: MediaKind.image,
                fileSizeBytes: stat.size,
                containerFormat: ext.isEmpty ? 'png' : ext,
                width: w,
                height: h,
                megapixels: (w * h) / 1e6,
                bitDepth: bitDepth,
                hasAlpha: hasAlpha,
                colorSpace: vStream['color_space'] as String? ?? 'sRGB',
              );
            }

            final avgFps = _parseRational(vStream['avg_frame_rate'] as String?);
            final rFps = _parseRational(vStream['r_frame_rate'] as String?);
            final fps = [avgFps,rFps].whereType<double>().where((v)=>v.isFinite && v>0).firstOrNull ?? 30.0;
            final isVfr = avgFps != null && rFps != null && (avgFps - rFps).abs() > 0.25;
            final dur = double.tryParse('${fmt['duration'] ?? vStream['duration']}') ??
                (count != null ? count / fps : null);
            final totalBps = int.tryParse('${fmt['bit_rate'] ?? ''}');
            final vBps = int.tryParse('${vStream['bit_rate'] ?? ''}');
            final aBps = int.tryParse('${aStream?['bit_rate'] ?? ''}');
            final nbFrames = count ??
                (dur != null ? (dur * fps).round() : null);

            String? masteringDisplay;
            String? contentLightLevel;
            for (final sd in sideData) {
              final sdm = sd as Map<String, dynamic>;
              final sdt = '${sdm['side_data_type'] ?? ''}'.toLowerCase();
              if (sdt.contains('mastering display') &&
                  sdm['max_luminance'] != null) {
                masteringDisplay =
                    'G(${sdm['green_x']},${sdm['green_y']})B(${sdm['blue_x']},${sdm['blue_y']})R(${sdm['red_x']},${sdm['red_y']})WP(${sdm['white_point_x']},${sdm['white_point_y']})L(${sdm['max_luminance']},${sdm['min_luminance']})';
              } else if (sdt.contains('content light') &&
                  sdm['max_content'] != null) {
                contentLightLevel =
                    '${sdm['max_content']},${sdm['max_average'] ?? 0}';
              }
            }

            return MediaSpec(
              path: path,
              fileName: name,
              kind: MediaKind.video,
              fileSizeBytes: stat.size,
              containerFormat: ext.isEmpty ? 'mp4' : ext,
              width: w,
              height: h,
              megapixels: (w * h) / 1e6,
              bitDepth: bitDepth,
              colorSpace: vStream['color_space'] as String?,
              colorTransfer: vStream['color_transfer'] as String?,
              colorPrimaries: vStream['color_primaries'] as String?,
              colorRange: vStream['color_range'] as String?,
              masteringDisplay: masteringDisplay,
              contentLightLevel: contentLightLevel,
              videoCodec: vStream['codec_name'] as String?,
              audioCodec: aStream?['codec_name'] as String?,
              totalBitrateBps: totalBps,
              videoBitrateBps: vBps,
              audioBitrateBps: aBps,
              fps: fps,
              isVfr: isVfr,
              durationSecs: dur,
              frameCount: nbFrames,
            );
          }
        }
      }
    } catch (_) {}

    if(isVideo) throw const FormatException('No readable video stream');
    final dims = await _sniffImageDimensions(file);
    final w = dims.$1;
    final h = dims.$2;
    return MediaSpec(
      path: path,
      fileName: name,
      kind: isVideo ? MediaKind.video : MediaKind.image,
      fileSizeBytes: stat.size,
      containerFormat: ext.isEmpty ? 'png' : ext,
      width: w,
      height: h,
      megapixels: (w * h) / 1e6,
      bitDepth: 8,
      hasAlpha: ext == 'png' || ext == 'webp',
      colorSpace: 'sRGB',
      fps: isVideo ? 30.0 : null,
      durationSecs: isVideo ? 60.0 : null,
    );
  }

  double? _parseRational(String? raw) {
    if (raw == null || !raw.contains('/')) return double.tryParse(raw ?? '');
    final parts = raw.split('/');
    final numVal = double.tryParse(parts[0]);
    final denVal = double.tryParse(parts[1]);
    if (numVal == null || denVal == null || denVal == 0) return null;
    return numVal / denVal;
  }

  /// Pure-Dart <0.5ms binary header sniffer for static PNG / JPEG / WebP / BMP.
  /// Handles PNG IHDR bit-depth/alpha + `acTL` APNG detection, JPEG SOF + EXIF
  /// orientation (90°/270° swap), WebP VP8/VP8L/VP8X + `ANIM` detection, and BMP DIB.
  /// Returns `null` for animated or unusual files so `ffprobe` handles them accurately.
  Future<MediaSpec?> _fastSniffStaticImage(
    File file,
    int fileSize,
    String name,
    String ext,
  ) async {
    try {
      final readLen = math.min(fileSize, 131072);
      final raf = await file.open();
      final Uint8List bytes;
      try {
        bytes = await raf.read(readLen);
      } finally {
        await raf.close();
      }
      if (bytes.length < 16) return null;

      int u16be(int o) => (bytes[o] << 8) | bytes[o + 1];
      int u16le(int o) => bytes[o] | (bytes[o + 1] << 8);
      int u32be(int o) =>
          (bytes[o] << 24) |
          (bytes[o + 1] << 16) |
          (bytes[o + 2] << 8) |
          bytes[o + 3];
      int u32le(int o) =>
          bytes[o] |
          (bytes[o + 1] << 8) |
          (bytes[o + 2] << 16) |
          (bytes[o + 3] << 24);

      // 1. PNG (magic 89 50 4E 47 0D 0A 1A 0A)
      if (bytes.length >= 29 &&
          bytes[0] == 0x89 &&
          bytes[1] == 0x50 &&
          bytes[2] == 0x4E &&
          bytes[3] == 0x47) {
        final w = u32be(16);
        final h = u32be(20);
        final bitDepth = bytes[24];
        final colorType = bytes[25];
        if (w <= 0 || h <= 0 || w > 65536 || h > 65536) return null;
        // Scan pre-IDAT chunks for `acTL` (APNG animation) or `tRNS` (indexed transparency)
        bool hasTrns = false;
        int off = 8;
        while (off + 12 <= bytes.length) {
          final len = u32be(off);
          final t0 = bytes[off + 4];
          final t1 = bytes[off + 5];
          final t2 = bytes[off + 6];
          final t3 = bytes[off + 7];
          // 'acTL' -> animated PNG, let ffprobe count frames cleanly
          if (t0 == 0x61 && t1 == 0x63 && t2 == 0x54 && t3 == 0x4C) {
            return null;
          }
          // 'tRNS' -> transparency chunk
          if (t0 == 0x74 && t1 == 0x52 && t2 == 0x4E && t3 == 0x53) {
            hasTrns = true;
          }
          // 'IDAT' -> no acTL can appear after IDAT per APNG spec
          if (t0 == 0x49 && t1 == 0x44 && t2 == 0x41 && t3 == 0x54) {
            break;
          }
          if (len > 64 * 1024 * 1024) break;
          off += 12 + len;
        }
        final hasAlpha = colorType == 4 || colorType == 6 || hasTrns;
        return MediaSpec(
          path: file.path,
          fileName: name,
          kind: MediaKind.image,
          fileSizeBytes: fileSize,
          containerFormat: ext,
          width: w,
          height: h,
          megapixels: (w * h) / 1e6,
          bitDepth: bitDepth > 0 ? bitDepth : 8,
          hasAlpha: hasAlpha,
          colorSpace: 'sRGB',
        );
      }

      // 2. JPEG (magic FF D8) with full EXIF Orientation parsing
      if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
        int orientation = 1;
        int w = 0;
        int h = 0;
        int bitDepth = 8;
        int i = 2;
        while (i + 4 <= bytes.length) {
          if (bytes[i] != 0xFF) break;
          while (i < bytes.length && bytes[i] == 0xFF) {
            i++;
          }
          if (i >= bytes.length) break;
          final marker = bytes[i++];
          if (marker == 0xD9 || marker == 0xDA) break; // EOI / SOS
          if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) continue;
          if (i + 2 > bytes.length) break;
          final segLen = u16be(i);
          if (segLen < 2 || i + segLen > bytes.length) break;

          // APP1 EXIF Orientation tag (0x0112)
          if (marker == 0xE1 &&
              segLen >= 16 &&
              bytes[i + 2] == 0x45 &&
              bytes[i + 3] == 0x78 &&
              bytes[i + 4] == 0x69 &&
              bytes[i + 5] == 0x66 &&
              bytes[i + 6] == 0x00 &&
              bytes[i + 7] == 0x00) {
            final tiff = i + 8;
            final little =
                bytes[tiff] == 0x49 && bytes[tiff + 1] == 0x49; // 'II'
            final big = bytes[tiff] == 0x4D && bytes[tiff + 1] == 0x4D; // 'MM'
            if (little || big) {
              int r16(int o) => little ? u16le(o) : u16be(o);
              int r32(int o) => little ? u32le(o) : u32be(o);
              final ifdOff = r32(tiff + 4);
              final ifdStart = tiff + ifdOff;
              if (ifdOff >= 8 && ifdStart + 2 <= i + segLen) {
                final count = r16(ifdStart);
                for (int e = 0; e < count; e++) {
                  final ent = ifdStart + 2 + e * 12;
                  if (ent + 12 > i + segLen) break;
                  if (r16(ent) == 0x0112) {
                    orientation = r16(ent + 8);
                    break;
                  }
                }
              }
            }
          }

          // SOF0 / SOF1 / SOF2 / SOF3
          if ((marker >= 0xC0 && marker <= 0xC3) && segLen >= 9) {
            bitDepth = bytes[i + 2];
            h = u16be(i + 3);
            w = u16be(i + 5);
            break;
          }
          i += segLen;
        }
        if (w > 0 && h > 0 && w <= 65536 && h <= 65536) {
          if (orientation >= 5 && orientation <= 8) {
            final tmp = w;
            w = h;
            h = tmp;
          }
          return MediaSpec(
            path: file.path,
            fileName: name,
            kind: MediaKind.image,
            fileSizeBytes: fileSize,
            containerFormat: ext,
            width: w,
            height: h,
            megapixels: (w * h) / 1e6,
            bitDepth: bitDepth > 0 ? bitDepth : 8,
            hasAlpha: false,
            colorSpace: 'sRGB',
          );
        }
        return null;
      }

      // 3. WebP (RIFF....WEBP)
      if (bytes.length >= 30 &&
          bytes[0] == 0x52 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46 &&
          bytes[3] == 0x46 &&
          bytes[8] == 0x57 &&
          bytes[9] == 0x45 &&
          bytes[10] == 0x42 &&
          bytes[11] == 0x50) {
        final c0 = bytes[12], c1 = bytes[13], c2 = bytes[14], c3 = bytes[15];
        int w = 0, h = 0;
        bool hasAlpha = false;
        if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x58) {
          // 'VP8X' extended header
          final flags = bytes[20];
          if ((flags & 0x02) != 0) return null; // Animated WebP -> ffprobe
          hasAlpha = (flags & 0x10) != 0;
          w = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
          h = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
        } else if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x20) {
          // 'VP8 ' lossy
          if (bytes[23] == 0x9D && bytes[24] == 0x01 && bytes[25] == 0x2A) {
            w = u16le(26) & 0x3FFF;
            h = u16le(28) & 0x3FFF;
          }
        } else if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x4C) {
          // 'VP8L' lossless
          if (bytes[20] == 0x2F) {
            final b = u32le(21);
            w = (b & 0x3FFF) + 1;
            h = ((b >> 14) & 0x3FFF) + 1;
            hasAlpha = ((b >> 28) & 1) != 0;
          }
        }
        if (w > 0 && h > 0 && w <= 65536 && h <= 65536) {
          return MediaSpec(
            path: file.path,
            fileName: name,
            kind: MediaKind.image,
            fileSizeBytes: fileSize,
            containerFormat: ext,
            width: w,
            height: h,
            megapixels: (w * h) / 1e6,
            bitDepth: 8,
            hasAlpha: hasAlpha,
            colorSpace: 'sRGB',
          );
        }
        return null;
      }

      // 4. BMP (magic 'BM')
      if (bytes.length >= 30 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
        final dibSize = u32le(14);
        if (dibSize >= 40) {
          final rawW = u32le(18);
          final rawH = u32le(22);
          final w = rawW.toSigned(32).abs();
          final h = rawH.toSigned(32).abs();
          final bpp = u16le(28);
          if (w > 0 && h > 0 && w <= 65536 && h <= 65536) {
            return MediaSpec(
              path: file.path,
              fileName: name,
              kind: MediaKind.image,
              fileSizeBytes: fileSize,
              containerFormat: ext,
              width: w,
              height: h,
              megapixels: (w * h) / 1e6,
              bitDepth: 8,
              hasAlpha: bpp == 32,
              colorSpace: 'sRGB',
            );
          }
        }
      }
    } catch (_) {}
    return null;
  }

  Future<(int, int)> _sniffImageDimensions(File file) async {
    try {
      final bytes = await file.openRead(0, 65536).fold<List<int>>(
        <int>[],
        (prev, chunk) => prev..addAll(chunk),
      );
      if (bytes.length >= 24 &&
          bytes[0] == 0x89 &&
          bytes[1] == 0x50 &&
          bytes[2] == 0x4E &&
          bytes[3] == 0x47) {
        final w = (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
        final h = (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23];
        if (w > 0 && h > 0) return (w, h);
      }
      if (bytes.length >= 12 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
        int i = 2;
        while (i + 9 < bytes.length) {
          if (bytes[i] != 0xFF) break;
          final marker = bytes[i + 1];
          if (marker == 0xC0 || marker == 0xC2) {
            final h = (bytes[i + 5] << 8) | bytes[i + 6];
            final w = (bytes[i + 7] << 8) | bytes[i + 8];
            if (w > 0 && h > 0) return (w, h);
          }
          final segLen = (bytes[i + 2] << 8) | bytes[i + 3];
          if (segLen < 2) break;
          i += 2 + segLen;
        }
      }
    } catch (_) {}
    throw const FormatException('Unsupported or unreadable media');
  }

  /// Returns true when [task] can execute through the warm persistent GPU session
  /// (3-stage CPU+GPU heterogeneous batch photo pipeline: prefetch decode || warm GPU || async pipe encode).
  bool canUseWarmImageSession(
    QueueTaskItem task,
    EnhancementSettings settings,
    NativeGpuInfo gpuInfo,
  ) {
    if (task.media.kind != MediaKind.image || !gpuInfo.nativeLibraryLoaded) {
      return false;
    }
    final animeImage =
        settings.upscaleFactor.value > 1 && settings.upscaleModelId == 'anime4k-v4';
    if (animeImage) return false;
    final weights = settings.upscaleFactor.value > 1
        ? resolveUpscalerWeights(
            settings.upscaleModelId,
            settings.upscaleFactor.value,
          )
        : null;
    final demoireWeights = resolveDemoireWeights(settings.aiDemoireModelId);
    return weights != null || demoireWeights != null;
  }

  /// Executes Stage 2 (warm GPU inference) of the heterogeneous batch photo pipeline,
  /// consuming an optionally CPU-prefetched RGBA frame and returning raw upscaled RGBA
  /// so Stage 3 (CPU OpenMP postprocess + fast pipe encode) can overlap with the next image!
  Future<({
    Uint8List rgba,
    int dstW,
    int dstH,
    String? upscalerModelId,
    String? demoireModelId,
  })> runWarmImageGpuStage({
    required WarmImageGpuSession session,
    required QueueTaskItem task,
    required EnhancementSettings settings,
    required NativeGpuInfo gpuInfo,
    Future<Uint8List>? prefetchedRgba,
    required bool Function() isCancelled,
  }) async {
    final srcFile = File(task.media.path);
    if (!await srcFile.exists()) {
      throw StateError('源文件不存在：${task.media.path}');
    }
    if (isCancelled()) throw StateError('任务已取消');

    final weights = settings.upscaleFactor.value > 1
        ? resolveUpscalerWeights(
            settings.upscaleModelId,
            settings.upscaleFactor.value,
          )
        : null;
    final blendWeights = (weights != null &&
            settings.blendModelId.isNotEmpty &&
            settings.blendModelId != settings.upscaleModelId &&
            settings.blendAlpha > 0.001)
        ? resolveUpscalerWeights(
            settings.blendModelId,
            settings.upscaleFactor.value,
          )
        : null;
    final demoireWeights = resolveDemoireWeights(settings.aiDemoireModelId);
    final faceWeights = (settings.faceRestoreEnabled &&
            settings.faceRestoreStrength > 0.005)
        ? resolveFaceRestoreWeights()
        : null;
    final hasOldPhoto = settings.oldPhotoRestoreEnabled &&
        (settings.oldPhotoScratchStrength > 0.005 ||
            settings.oldPhotoToneStrength > 0.005);
    if (weights == null &&
        demoireWeights == null &&
        faceWeights == null &&
        !hasOldPhoto) {
      throw StateError('缺少可用的 ncnn 超分、去摩尔纹或人像修复权重');
    }

    final rawSrc = prefetchedRgba != null
        ? await prefetchedRgba
        : await LuminaNcnnFfi.decodeImageToRgba(
            task.media.path,
            task.media.width,
            task.media.height,
          );
    if (isCancelled()) throw StateError('任务已取消');

    final initialTile = resolveEffectiveTileSize(settings, gpuInfo);
    final candidates = <int>[initialTile];
    for (final step in const [256, 192, 128]) {
      if (step < initialTile) candidates.add(step);
    }

    Object? lastErr;
    Uint8List? rawDst;
    for (final tile in candidates) {
      try {
        if (isCancelled()) throw StateError('任务已取消');
        rawDst = await session.upscaleRgba(
          tuning: settings.tuning.base,
          rawSrc: rawSrc,
          srcWidth: task.media.width,
          srcHeight: task.media.height,
          targetScale: settings.upscaleFactor.value,
          paramPath: weights?.paramPath ?? '',
          binPath: weights?.binPath ?? '',
          nativeModelScale: weights?.nativeScale ?? 1,
          gpuIndex: gpuInfo.gpuIndex,
          tileSize: tile,
          demoireStrength: settings.demoireStrength,
          demoireParamPath: demoireWeights?.paramPath,
          demoireBinPath: demoireWeights?.binPath,
          ttaMode: settings.imageTtaMode,
          blendParamPath: blendWeights?.paramPath,
          blendBinPath: blendWeights?.binPath,
          blendNativeScale: blendWeights?.nativeScale ?? 4,
          blendAlpha: blendWeights != null ? settings.blendAlpha : 0.0,
          faceWeights: faceWeights,
          faceRestoreStrength: settings.faceRestoreStrength,
          faceFidelityW: settings.faceFidelityW,
          faceTtaEnabled: settings.faceTtaEnabled,
          faceGrainMatch: settings.faceGrainMatch,
          oldPhotoScratchStrength:
              settings.oldPhotoRestoreEnabled ? settings.oldPhotoScratchStrength : 0.0,
          oldPhotoToneStrength:
              settings.oldPhotoRestoreEnabled ? settings.oldPhotoToneStrength : 0.0,
        );
        break;
      } catch (e) {
        lastErr = e;
        final msg = e.toString();
        final isVramErr = msg.contains('(-8)') ||
            msg.contains('VRAM') ||
            msg.contains('extract failed') ||
            msg.contains('Out of memory');
        if (!isVramErr || tile == candidates.last) rethrow;
      }
    }
    if (rawDst == null) {
      throw StateError('常驻 GPU 批处理推理失败: $lastErr');
    }
    if (demoireWeights != null) {
      unawaited(ModelStatsService.recordUsage(demoireWeights.modelId));
    }
    if (weights != null) {
      unawaited(ModelStatsService.recordUsage(weights.modelId));
    }
    final dstW = task.media.width * settings.upscaleFactor.value;
    final dstH = task.media.height * settings.upscaleFactor.value;
    return (
      rgba: rawDst,
      dstW: dstW,
      dstH: dstH,
      upscalerModelId: weights?.modelId,
      demoireModelId: demoireWeights?.modelId,
    );
  }

  /// Executes real local upscaling / frame interpolation:
  /// - Images with installed ncnn weights run REAL Vulkan GPU AI super-resolution via `lumina_ncnn.dll`!
  /// - Videos (or images without weights) execute FFmpeg hardware/Lanczos+USM pipeline with on-disk verification.
  Future<String> processMediaTask(
    QueueTaskItem task,
    EnhancementSettings settings,
    String outputPath, {
    required NativeGpuInfo gpuInfo,
    required void Function(double progress, double fps) onProgress,
    void Function(TaskTelemetry telemetry)? onTelemetry,
    required bool Function() isCancelled,
    double? chunkThresholdSecsOverride,
    int? gpuIndexOverride,
    int? tileSizeOverride,
    String performanceMode = 'balanced',
    int rifeUhdMode = -1,
    bool manageForegroundService = true,
    void Function(bool savedToGallery)? onGallerySaved,
  }) async {
    if (task.media.kind == MediaKind.image && settings.compatibilityMode &&
        const {'webp','bmp','tiff'}.contains(outputPath.split('.').last.toLowerCase())) {
      outputPath = '${outputPath.substring(0, outputPath.lastIndexOf('.'))}.png';
    }
    final sourceRate = task.media.fps ?? 24.0;
    final outputRate = settings.outputFps(sourceRate);
    final srcFile = File(task.media.path);
    if (!await srcFile.exists()) {
      throw StateError('源文件不存在：${task.media.path}');
    }

    void reportTelemetry(TaskTelemetry t) {
      onTelemetry?.call(t);
    }

    onProgress(0.01, 0.0);
    reportTelemetry(
      TaskTelemetry(
        progress: 0.01,
        instantFps: 0.0,
        stage: '校验素材与准备推理引擎…',
        totalFrames: task.media.kind == MediaKind.video
            ? (task.media.frameCount ??
                ((task.media.durationSecs ?? 5.0) * (task.media.fps ?? 24.0))
                    .round())
            : 1,
      ),
    );
    final demoireWeights = resolveDemoireWeights(settings.aiDemoireModelId);

    // Real Vulkan GPU AI image super-resolution / 1x neural demoiré / native zero-weight demoiré path
    final animeImage = !Platform.isAndroid &&
        settings.upscaleFactor.value > 1 &&
        settings.upscaleModelId == 'anime4k-v4';
    if (task.media.kind == MediaKind.image &&
        gpuInfo.nativeLibraryLoaded && !animeImage) {
      final wantNeuralSr = settings.upscaleFactor.value > 1;
      final weights = wantNeuralSr
          ? resolveUpscalerWeights(
              settings.upscaleModelId,
              settings.upscaleFactor.value,
            )
          : null;
      final faceWeights = (settings.faceRestoreEnabled &&
              settings.faceRestoreStrength > 0.005)
          ? resolveFaceRestoreWeights()
          : null;
      final hasOldPhoto = settings.oldPhotoRestoreEnabled &&
          (settings.oldPhotoScratchStrength > 0.005 ||
              settings.oldPhotoToneStrength > 0.005);
      if (weights != null ||
          demoireWeights != null ||
          faceWeights != null ||
          hasOldPhoto ||
          (settings.upscaleFactor == ScaleFactor.x1 &&
              (settings.demoireStrength > 0.005 || Platform.isAndroid))) {
        if (isCancelled()) throw StateError('任务已取消');
        if (weights == null &&
            demoireWeights == null &&
            faceWeights == null &&
            !hasOldPhoto) {
          // Pure 1x native zero-weight demoiré + postprocess on CPU OpenMP
          reportTelemetry(
            TaskTelemetry(
              progress: 0.25,
              instantFps: 0.0,
              stage: Platform.isAndroid
                  ? '原生多核 OpenMP 去摩尔纹与画质后处理…'
                  : '24 核 OpenMP 频域去摩尔纹与画质后处理…',
              totalFrames: 1,
              engineTag: Platform.isAndroid ? 'ARM64 OpenMP' : 'CPU AVX2 OpenMP',
            ),
          );
          await LuminaNcnnFfi.postprocessImageFile(
            tuning: settings.tuning,
            srcPath: task.media.path,
            outputPath: outputPath,
            isCancelled: isCancelled,
            width: task.media.width,
            height: task.media.height,
            denoiseStrength: settings.denoiseStrength,
            sharpenStrength: settings.sharpenStrength,
            deblockEnabled: settings.deblockEnabled,
            antiAliasEnabled: settings.antiAliasEnabled,
            demoireStrength: settings.demoireStrength,
          );
          if (isCancelled()) throw StateError('任务已取消');
          if (Platform.isAndroid) {
            final uri = await AndroidMediaBridge.saveToGallery(outputPath, isVideo: false);
            onGallerySaved?.call(uri != null && uri.isNotEmpty);
          }
          onProgress(1.0, 0.0);
          return outputPath;
        }
        final isOnnxSr = weights?.isOnnx == true;
        final ortInfo = isOnnxSr ? await LuminaNcnnFfi.probeOrtBackend() : null;
        final blendWeights = (weights != null &&
                !isOnnxSr &&
                settings.blendModelId.isNotEmpty &&
                settings.blendModelId != settings.upscaleModelId &&
                settings.blendAlpha > 0.001)
            ? resolveUpscalerWeights(
                settings.blendModelId,
                settings.upscaleFactor.value,
              )
            : null;
        final imgStage = [
          if (hasOldPhoto) '老照片去划痕/色阶还原',
          if (demoireWeights != null) '1× AI 去摩尔纹 (${demoireWeights.modelName})',
          if (weights != null && isOnnxSr)
            '${ortInfo?.shortLabel ?? 'ONNX GPU'} 超分 ${settings.upscaleFactor.label} (${weights.modelName})'
          else if (weights != null && blendWeights != null)
            'Vulkan 混合超分 ${settings.upscaleFactor.label} (${weights.modelName} + ${blendWeights.modelName})'
          else if (weights != null)
            'Vulkan 双队列超分 ${settings.upscaleFactor.label} (${weights.modelName})',
          if (faceWeights != null) '人像专项修复 (CodeFormer)',
        ].join(' → ');
        final imgTags = <String>[
          if (isOnnxSr)
            (ortInfo?.shortLabel ?? 'ONNX GPU')
          else ...[
            'Vulkan 双队列',
            'FP16',
          ],
          if (hasOldPhoto) '老照片修复',
          if (blendWeights != null) '权重混合',
          if (settings.imageTtaMode >= 2) 'TTA ${settings.imageTtaMode}×',
          if (faceWeights != null)
            settings.faceTtaEnabled
                ? '人像修复 (CodeFormer · 五官TTA)'
                : '人像修复 (CodeFormer)',
        ];
        reportTelemetry(
          TaskTelemetry(
            progress: 0.12,
            instantFps: 0.0,
            stage: imgStage.isNotEmpty ? imgStage : 'Vulkan GPU 图像超分处理中…',
            totalFrames: 1,
            engineTag: imgTags.join(' · '),
          ),
        );
        final effectiveImgGpu = (gpuIndexOverride != null ||
                (tileSizeOverride != null && tileSizeOverride > 0))
            ? NativeGpuInfo(
                gpuIndex: gpuIndexOverride ?? gpuInfo.gpuIndex,
                gpuName: (gpuIndexOverride != null && gpuIndexOverride < 0)
                    ? 'CPU NEON'
                    : gpuInfo.gpuName,
                vramBytes: gpuInfo.vramBytes,
                vulkanAvailable: (gpuIndexOverride != null && gpuIndexOverride < 0)
                    ? false
                    : gpuInfo.vulkanAvailable,
                recommendedTileSize: (tileSizeOverride != null && tileSizeOverride > 0)
                    ? tileSizeOverride.clamp(64, 256)
                    : gpuInfo.recommendedTileSize,
                nativeLibraryLoaded: gpuInfo.nativeLibraryLoaded,
              )
            : gpuInfo;
        final effectiveImgSettings = (tileSizeOverride != null && tileSizeOverride > 0)
            ? settings.copyWith(performancePriority: PerformancePriority.quality)
            : settings;
        // Fast zero-temp-file JNI direct image pipeline on Android (skips 2x disk RGBA & Dart copies)
        final canUseAndroidDirect = Platform.isAndroid &&
            !isOnnxSr &&
            blendWeights == null &&
            faceWeights == null &&
            !hasOldPhoto &&
            settings.imageTtaMode <= 1;
        if (canUseAndroidDirect) {
          final tile = (tileSizeOverride != null && tileSizeOverride > 0)
              ? tileSizeOverride.clamp(64, 256)
              : resolveEffectiveTileSize(effectiveImgSettings, effectiveImgGpu);
          final outFile = await AndroidMediaBridge.processImageDirect(
            srcPath: task.media.path,
            outputPath: outputPath,
            targetScale: settings.upscaleFactor.value,
            formatExt: settings.effectiveImageFormat.name,
            quality: settings.imageQuality,
            upscaleParamPath: weights?.paramPath,
            upscaleBinPath: weights?.binPath,
            upscaleNativeScale: weights?.nativeScale ?? 4,
            demoireParamPath: demoireWeights?.paramPath,
            demoireBinPath: demoireWeights?.binPath,
            gpuIndex: gpuIndexOverride ?? effectiveImgGpu.gpuIndex,
            tileSize: tile,
            denoiseStrength: settings.denoiseStrength,
            sharpenStrength: settings.sharpenStrength,
            demoireStrength: settings.demoireStrength,
            deblockEnabled: settings.deblockEnabled,
            antiAliasEnabled: settings.antiAliasEnabled,
            isCancelled: isCancelled,
          );
          if (demoireWeights != null) {
            unawaited(ModelStatsService.recordUsage(demoireWeights.modelId));
          }
          if (weights != null) {
            unawaited(ModelStatsService.recordUsage(weights.modelId));
          }
          final uri = await AndroidMediaBridge.saveToGallery(outFile, isVideo: false);
          onGallerySaved?.call(uri != null && uri.isNotEmpty);
          onProgress(1.0, 0.0);
          return outFile;
        }
        final res = await _upscaleWithTileBackoff(
          applyPost: true,
          enableTta: true,
          srcPath: task.media.path,
          outputPath: outputPath,
          isCancelled: isCancelled,
          srcWidth: task.media.width,
          srcHeight: task.media.height,
          targetScale: settings.upscaleFactor.value,
          weights: weights,
          gpuInfo: effectiveImgGpu,
          settings: effectiveImgSettings,
          denoiseStrength: settings.denoiseStrength,
          sharpenStrength: settings.sharpenStrength,
          deblockEnabled: settings.deblockEnabled,
          antiAliasEnabled: settings.antiAliasEnabled,
          demoireStrength: settings.demoireStrength,
          demoireWeights: demoireWeights,
          imageFormatExt: settings.effectiveImageFormat.name,
          imageQuality: settings.imageQuality,
        );
        if (isCancelled()) throw StateError('任务已取消');
        if (demoireWeights != null) {
          unawaited(ModelStatsService.recordUsage(demoireWeights.modelId));
        }
        if (weights != null) {
          unawaited(ModelStatsService.recordUsage(weights.modelId));
        }
        if (Platform.isAndroid) {
          final uri = await AndroidMediaBridge.saveToGallery(res.outputPath, isVideo: false);
          onGallerySaved?.call(uri != null && uri.isNotEmpty);
        }
        onProgress(1.0, 0.0);
        return res.outputPath;
      }
      if (Platform.isAndroid) {
        throw StateError('请先在模型中心下载至少一个超分模型权重（推荐 Upscayl Lite 或 AnimeVideo v3）');
      }
    }

    // Android zero-FFmpeg Hardware MediaCodec + JNI liblumina_ncnn.so Vulkan video pipeline
    if (Platform.isAndroid && task.media.kind == MediaKind.video) {
      if (!gpuInfo.nativeLibraryLoaded) {
        throw StateError('未加载 Android 原生推理引擎 liblumina_ncnn.so');
      }
      final upscaleEnabled = settings.upscaleFactor.value > 1;
      final videoUpWeights = upscaleEnabled
          ? resolveUpscalerWeights(
              settings.upscaleModelId,
              settings.upscaleFactor.value,
            )
          : null;
      final needsRife = settings.needsRife(sourceRate);
      final cacheDir = LuminaNcnnFfi.resolveModelsCacheDir();
      final preferredRifeId = _checkModelInstalled(cacheDir, settings.interpModelId)
          ? settings.interpModelId
          : (_checkModelInstalled(cacheDir, 'rife-v4.25-lite')
              ? 'rife-v4.25-lite'
              : settings.interpModelId);
      final rifeWeights = needsRife ? resolveRifeWeights(preferredRifeId) : null;
      if (upscaleEnabled && videoUpWeights == null) {
        throw StateError('请先在模型中心下载至少一个超分模型权重（推荐 Upscayl Lite 或 AnimeVideo v3）');
      }
      if (needsRife && rifeWeights == null) {
        throw StateError('请先在模型中心下载 RIFE 插帧模型权重（推荐 RIFE v4.25 Lite）');
      }
      final outW = ((task.media.width * settings.upscaleFactor.value) ~/ 2) * 2;
      final outH = ((task.media.height * settings.upscaleFactor.value) ~/ 2) * 2;
      final tile = (tileSizeOverride != null && tileSizeOverride > 0)
          ? tileSizeOverride.clamp(64, 256)
          : resolveEffectiveTileSize(settings, gpuInfo);
      final bitrateBps = settings.videoKbps > 0 ? settings.videoKbps * 1000 : 0;
      if (manageForegroundService) {
        await AndroidMediaBridge.startForegroundTask(
          title: 'LuminaScale 处理中',
          detail: task.media.fileName,
          progress: 2,
        );
      }
      try {
        final aRes = await AndroidMediaBridge.processVideoHardware(
          srcPath: task.media.path,
          outputPath: outputPath,
          targetScale: settings.upscaleFactor.value,
          outWidth: outW,
          outHeight: outH,
          srcFps: sourceRate,
          outFps: outputRate,
          codecName: switch (settings.effectiveVideoCodec) {
            VideoCodec.av1 => 'av1',
            VideoCodec.h265 => 'h265',
            VideoCodec.h264 => 'h264',
          },
          bitrateBps: bitrateBps,
          keepAudio: settings.keepAudio,
          upscaleParamPath: videoUpWeights?.paramPath,
          upscaleBinPath: videoUpWeights?.binPath,
          upscaleNativeScale: videoUpWeights?.nativeScale ?? 4,
          rifeParamPath: rifeWeights?.paramPath,
          rifeBinPath: rifeWeights?.binPath,
          demoireParamPath: demoireWeights?.paramPath,
          demoireBinPath: demoireWeights?.binPath,
          tileSize: tile,
          denoiseStrength: settings.denoiseStrength,
          sharpenStrength: settings.sharpenStrength,
          demoireStrength: settings.demoireStrength,
          deblockEnabled: settings.deblockEnabled,
          antiAliasEnabled: settings.antiAliasEnabled,
          trimStartSecs: settings.trimStartSec,
          trimEndSecs: settings.trimEndSec,
          gpuIndex: gpuIndexOverride ?? 0,
          performanceMode: performanceMode,
          rifeUhdMode: rifeUhdMode,
          sceneChangeThreshold: settings.sceneChangeThreshold,
          isCancelled: isCancelled,
          onProgress: (ev) {
            onProgress(ev.progress, ev.fps);
            reportTelemetry(
              TaskTelemetry(
                progress: ev.progress,
                instantFps: ev.fps,
                stage: ev.stage,
                processedFrames: ev.frameIndex,
                outputFrames: ev.frameIndex,
                totalFrames: ev.totalFrames,
                engineTag: 'Android Vulkan + MediaCodec',
              ),
            );
            unawaited(
              AndroidMediaBridge.updateForegroundTask(
                title: 'LuminaScale · ${(ev.progress * 100).round()}%',
                detail: '${task.media.fileName} · ${ev.fps.toStringAsFixed(1)} fps',
                progress: (ev.progress * 100).round(),
              ),
            );
          },
        );
        if (videoUpWeights != null) {
          unawaited(ModelStatsService.recordUsage(videoUpWeights.modelId));
        }
        if (rifeWeights != null) {
          unawaited(ModelStatsService.recordUsage(rifeWeights.modelId));
        }
        if (demoireWeights != null) {
          unawaited(ModelStatsService.recordUsage(demoireWeights.modelId));
        }
        final uri = await AndroidMediaBridge.saveToGallery(aRes.outputPath, isVideo: true);
        onGallerySaved?.call(uri != null && uri.isNotEmpty);
        onProgress(1.0, aRes.framesOut / math.max(0.05, aRes.elapsedMs / 1000.0));
        return aRes.outputPath;
      } finally {
        if (manageForegroundService) {
          await AndroidMediaBridge.stopForegroundTask();
        }
      }
    }

    // Real frame-by-frame ncnn Vulkan AI Video Super-Resolution + RIFE Optical Flow
    // zero-temp-frame streaming pipeline (FFmpeg decode -> Vulkan ncnn + RIFE -> NVENC/x265)!
    final isNvidia = gpuInfo.gpuName.toLowerCase().contains('nvidia');
    final effectiveCrf = effectiveVideoCrf(settings);
    final nvencPreset = switch (settings.performancePriority) {
      PerformancePriority.quality => 'p6',
      PerformancePriority.balanced => 'p5',
      PerformancePriority.speed => 'p4',
    };
    final swPreset = switch (settings.performancePriority) {
      PerformancePriority.quality => 'slow',
      PerformancePriority.balanced => 'medium',
      PerformancePriority.speed => 'veryfast',
    };
    final av1Preset = switch (settings.performancePriority) {
      PerformancePriority.quality => '5',
      PerformancePriority.balanced => '6',
      PerformancePriority.speed => '8',
    };
    final nvencTailArgs = switch (settings.performancePriority) {
      PerformancePriority.quality => const ['-rc-lookahead', '8'],
      PerformancePriority.balanced => const ['-rc-lookahead', '0', '-bf', '2'],
      PerformancePriority.speed => const ['-rc-lookahead', '0', '-bf', '0'],
    };
    List<String> rate(bool hardware) => settings.videoKbps > 0
        ? [if (hardware) ...['-rc', 'cbr'],
            '-b:v', '${settings.videoKbps}k',
            '-maxrate', '${settings.videoKbps}k',
            '-bufsize', '${settings.videoKbps ~/ 6}k']
        : [hardware ? '-cq' : '-crf', '$effectiveCrf'];
    final videoCodecsToTry = task.media.kind == MediaKind.video
        ? <List<String>>[
            if (isNvidia)
              switch (settings.effectiveVideoCodec) {
                VideoCodec.h264 => ['-c:v', 'h264_nvenc', ...rate(true), '-preset', nvencPreset, ...nvencTailArgs],
                VideoCodec.h265 => ['-c:v', 'hevc_nvenc', ...rate(true), '-preset', nvencPreset, ...nvencTailArgs],
                VideoCodec.av1 => ['-c:v', 'av1_nvenc', ...rate(true), '-preset', nvencPreset, '-rc-lookahead', '0'],
              },
            switch (settings.effectiveVideoCodec) {
              VideoCodec.h264 => ['-c:v', 'libx264', ...rate(false), '-preset', swPreset],
              VideoCodec.h265 => ['-c:v', 'libx265', ...rate(false), '-preset', swPreset],
              VideoCodec.av1 => ['-c:v', 'libsvtav1', ...rate(false), '-preset', av1Preset],
            },
          ]
        : <List<String>>[const []];

    if (settings.videoExtension == 'mov' && settings.effectiveVideoCodec == VideoCodec.h265 &&
        task.media.kind == MediaKind.video) {
      for(final codec in videoCodecsToTry){
        codec.addAll(['-tag:v','hvc1']);
      }
    }
    if (task.media.kind == MediaKind.video && gpuInfo.nativeLibraryLoaded) {
      final upscaleEnabled = settings.upscaleFactor.value > 1;
      final useAnime4k =
          upscaleEnabled && settings.upscaleModelId == 'anime4k-v4';
      final needsRife = settings.needsRife(sourceRate);
      final videoUpWeights = (!upscaleEnabled || useAnime4k)
          ? null
          : resolveUpscalerWeights(
              settings.upscaleModelId,
              settings.upscaleFactor.value,
            );
      final isDefaultFlagshipRife = settings.interpModelId == 'rife-v4.26' ||
          settings.interpModelId == 'rife-v4.25' ||
          settings.interpModelId == 'rife-v4.6';
      final preferredRifeId =
          settings.preset == ContentPreset.auto &&
                  settings.performancePriority == PerformancePriority.speed &&
                  isDefaultFlagshipRife
              ? (_checkModelInstalled(
                      LuminaNcnnFfi.resolveModelsCacheDir(), 'rife-v4.25-lite')
                  ? 'rife-v4.25-lite'
                  : 'rife-v4')
              : settings.interpModelId;
      final rifeWeights = (needsRife || settings.temporalStabilize)
          ? resolveRifeWeights(preferredRifeId)
          : null;
      final effectiveTemporalStab =
          settings.temporalStabilize && rifeWeights != null;
      final outWEst = task.media.width * settings.upscaleFactor.value;
      final outHEst = task.media.height * settings.upscaleFactor.value;
      final outColorSpace = settings.compatibilityMode
          ? 'bt709'
          : (task.media.isHdr || task.media.effectiveColorSpace == 'bt2020nc')
              ? 'bt2020nc'
              : (outWEst >= 1280 || outHEst >= 720 ||
                      task.media.effectiveColorSpace == 'bt709')
                  ? 'bt709'
                  : 'smpte170m';
      final outColorMatrix = switch (outColorSpace) {
        'bt2020nc' => 2,
        'bt709' => 1,
        _ => 0,
      };
      final outColorPrimaries = task.media.colorPrimaries ??
          (outColorSpace == 'bt2020nc'
              ? 'bt2020'
              : (outColorSpace == 'bt709' ? 'bt709' : 'smpte170m'));
      final outColorTransfer = task.media.colorTransfer ??
          (outColorSpace == 'bt2020nc'
              ? 'bt2020-10'
              : (outColorSpace == 'bt709' ? 'bt709' : 'smpte170m'));
      final supports10BitCodec = !settings.compatibilityMode &&
          (settings.effectiveVideoCodec == VideoCodec.h265 ||
              settings.effectiveVideoCodec == VideoCodec.av1);
      final want10Bit = supports10BitCodec &&
          (settings.output10Bit || task.media.isHdr);

      // Use zero-temp-frame streaming Vulkan ncnn + RIFE + Pre-SR Demoiré pipe whenever:
      // (a) upscaling is enabled & a neural ncnn upscaler is installed, OR
      // (b) RIFE interpolation (>=2x) is enabled & installed, OR
      // (c) pre-SR demoiré (zero-weight or 1x neural) is enabled!
      if (videoUpWeights != null ||
          rifeWeights != null ||
          demoireWeights != null ||
          settings.demoireStrength > 0.005) {
        final rawW = task.media.width * settings.upscaleFactor.value;
        final rawH = task.media.height * settings.upscaleFactor.value;
        final targetW = (rawW ~/ 2) * 2;
        final targetH = (rawH ~/ 2) * 2;
        final vkDev = gpuInfo.gpuIndex >= 0 ? gpuInfo.gpuIndex : 0;

        // ALH Pro PipelineOrderPlan:
        // When upscaling via GPU shader (Anime4K) or Lanczos + RIFE interpolation,
        // run RIFE FIRST at native srcW x srcH (3.5x faster RIFE + 4x smaller pipes!),
        // then upscale on the encoder GPU filtergraph directly into NVENC!
        final srcEvenW = (task.media.width ~/ 2) * 2;
        final srcEvenH = (task.media.height ~/ 2) * 2;
        final interpFirstShader =
            videoUpWeights == null && upscaleEnabled && needsRife && rifeWeights != null;
        final streamScale = interpFirstShader ? 1 : settings.upscaleFactor.value;
        final rifeWorkW = interpFirstShader ? srcEvenW : targetW;
        final rifeWorkH = interpFirstShader ? srcEvenH : targetH;

        final decPipelines = <({
          List<String> hwInit,
          String? vf,
          String? workDir,
          int? frameW,
          int? frameH,
          List<String> encHwInit,
          String? encVf,
          String? encWorkDir,
          bool usedAnime4k,
        })>[];
        if (interpFirstShader && useAnime4k) {
          final a4kPath = await resolveAnime4kShaderPath();
          if (a4kPath != null) {
            final shaderFile = File(a4kPath);
            decPipelines.add((
              hwInit: const <String>[],
              vf: null,
              workDir: null,
              frameW: srcEvenW,
              frameH: srcEvenH,
              encHwInit: ['-init_hw_device', 'vulkan=vk:$vkDev', '-filter_hw_device', 'vk'],
              encVf: _shaderMix('format=nv12,hwupload,libplacebo=w=$targetW:h=$targetH:custom_shader_path=${shaderFile.uri.pathSegments.last}:upscaler=ewa_lanczos:format=nv12,hwdownload,format=nv12', targetW, targetH, settings.tuning),
              encWorkDir: shaderFile.parent.path,
              usedAnime4k: true,
            ));
          }
          decPipelines.add((
            hwInit: const <String>[],
            vf: null,
            workDir: null,
            frameW: srcEvenW,
            frameH: srcEvenH,
            encHwInit: const <String>[],
            encVf: 'scale=$targetW:$targetH:flags=lanczos',
            encWorkDir: null,
            usedAnime4k: false,
          ));
        } else if (interpFirstShader) {
          decPipelines.add((
            hwInit: const <String>[],
            vf: null,
            workDir: null,
            frameW: srcEvenW,
            frameH: srcEvenH,
            encHwInit: const <String>[],
            encVf: 'scale=$targetW:$targetH:flags=lanczos',
            encWorkDir: null,
            usedAnime4k: false,
          ));
        } else if (useAnime4k && (demoireWeights != null || settings.demoireStrength > 0.005)) {
          final a4kPath = await resolveAnime4kShaderPath();
          if (a4kPath != null) {
            final shaderFile = File(a4kPath);
            decPipelines.add((
              hwInit: ['-init_hw_device', 'vulkan=vk:$vkDev', '-filter_hw_device', 'vk'],
              vf: _shaderMix('format=rgba,hwupload,libplacebo=w=$targetW:h=$targetH:custom_shader_path=${shaderFile.uri.pathSegments.last}:upscaler=ewa_lanczos:format=rgba,hwdownload,format=rgba,format=rgb24', targetW, targetH, settings.tuning),
              workDir: shaderFile.parent.path,
              frameW: targetW,
              frameH: targetH,
              encHwInit: const <String>[],
              encVf: null,
              encWorkDir: null,
              usedAnime4k: true,
            ));
          }
          decPipelines.add((
            hwInit: const <String>[],
            vf: 'scale=$targetW:$targetH:flags=lanczos',
            workDir: null,
            frameW: targetW,
            frameH: targetH,
            encHwInit: const <String>[],
            encVf: null,
            encWorkDir: null,
            usedAnime4k: false,
          ));
        } else if (videoUpWeights == null &&
            (rifeWeights != null || demoireWeights != null || settings.demoireStrength > 0.005)) {
          decPipelines.add((
            hwInit: const <String>[],
            vf: 'scale=$targetW:$targetH:flags=lanczos',
            workDir: null,
            frameW: targetW,
            frameH: targetH,
            encHwInit: const <String>[],
            encVf: null,
            encWorkDir: null,
            usedAnime4k: false,
          ));
        } else {
          decPipelines.add((
            hwInit: const <String>[],
            vf: null,
            workDir: null,
            frameW: null,
            frameH: null,
            encHwInit: const <String>[],
            encVf: null,
            encWorkDir: null,
            usedAnime4k: false,
          ));
        }

        final videoDurationSecs = task.media.durationSecs ?? 0.0;
        final hasVideoTrim = settings.hasActiveVideoTrim(videoDurationSecs);
        final double? trimStartSec = hasVideoTrim
            ? (settings.trimStartSec ?? 0.0).clamp(0.0, videoDurationSecs)
            : null;
        final double trimClipSecs = hasVideoTrim
            ? settings.effectiveVideoDuration(videoDurationSecs)
            : videoDurationSecs;
        final int? trimFrameLimit = hasVideoTrim
            ? math.max(1, (trimClipSecs * sourceRate).round())
            : null;

        final calcFrames =
            ((hasVideoTrim ? trimClipSecs : (task.media.durationSecs ?? 5.0)) *
                    (task.media.fps ?? 24.0))
                .round();
        final estFrames = hasVideoTrim
            ? (trimFrameLimit ?? math.max(1, calcFrames))
            : math.max(task.media.frameCount ?? 0, calcFrames);
        final demoireBeforeDec = !interpFirstShader &&
            useAnime4k &&
            (demoireWeights != null || settings.demoireStrength > 0.005);

        // Probe optional P3-2 native C++ libav zero-pipe hardware decode/encode engine.
        final libavInfo = (!useAnime4k && !demoireBeforeDec)
            ? await LuminaNcnnFfi.probeLibavBackend()
            : null;
        final canUseNativeLibavSingle =
            libavInfo != null &&
            libavInfo.runtimeAvailable &&
            (!settings.keepAudio ||
                (!settings.compatibilityMode && !_needsAac(task.media, settings)));
        final libavCodecId = switch (settings.effectiveVideoCodec) {
          VideoCodec.h265 => 1,
          VideoCodec.av1 => 2,
          VideoCodec.h264 => 0,
        };

        // True GOP keyframe-aligned chunked resumable pipeline for untrimmed long videos (>2 min by default).
        final chunkThreshold = chunkThresholdSecsOverride ??
            VideoChunkResumeService.defaultAutoThresholdSecs;
        if (!hasVideoTrim &&
            settings.chunkedResumeEnabled &&
            videoDurationSecs > chunkThreshold) {
          final gopPlan = await VideoChunkResumeService.planGopChunks(
            srcPath: task.media.path,
            durationSecs: videoDurationSecs,
            srcFps: sourceRate,
            chunkDurationSecs: settings.chunkDurationSec,
            fallbackTotalFrames: estFrames,
          );
          if (gopPlan != null && gopPlan.chunks.length >= 2) {
            final srcStat = await srcFile.stat();
            final srcMtimeMs = srcStat.modified.millisecondsSinceEpoch;
            final jobHash = VideoChunkResumeService.computeJobHash(
              srcPath: task.media.path,
              srcSizeBytes: srcStat.size,
              srcMtimeMs: srcMtimeMs,
              outputPath: outputPath,
              settings: settings,
              chunkDurationSec: settings.chunkDurationSec,
            );
            final jobDir =
                VideoChunkResumeService.resolveJobDir(outputPath, jobHash);
            await jobDir.create(recursive: true);

            final totalChunks = gopPlan.chunks.length;
            final ext = outputPath.split('.').last.toLowerCase();
            var checkpoint =
                await VideoChunkResumeService.loadVerifiedCheckpoint(
                  jobDir: jobDir,
                  expectedJobHash: jobHash,
                  expectedSrcSize: srcStat.size,
                  expectedSrcMtimeMs: srcMtimeMs,
                  expectedTotalChunks: totalChunks,
                ) ??
                ChunkResumeCheckpoint(
                  jobHash: jobHash,
                  srcPath: File(task.media.path).absolute.path,
                  srcSizeBytes: srcStat.size,
                  srcMtimeMs: srcMtimeMs,
                  outputPath: File(outputPath).absolute.path,
                  extension: ext,
                  totalChunks: totalChunks,
                  totalSourceFrames: gopPlan.totalSourceFrames,
                  chunks: gopPlan.chunks,
                  completed: const <int, ChunkCheckpointEntry>{},
                );
            await VideoChunkResumeService.saveCheckpointAtomic(
              jobDir,
              checkpoint,
            );

            final resumedCount = checkpoint.completed.length;
            final resumeSw = Stopwatch()..start();
            int doneSrcFrames = 0;
            int doneOutFrames = 0;
            bool usedAnime4kAny = false;
            final totalPlanFrames = math.max(1, gopPlan.totalSourceFrames);

            for (final chunk in gopPlan.chunks) {
              if (isCancelled()) throw StateError('任务已取消');
              final chunkFileName = chunk.fileName(ext);
              final chunkPath =
                  '${jobDir.path}${Platform.pathSeparator}$chunkFileName';

              final existing = checkpoint.completed[chunk.index];
              if (existing != null) {
                doneSrcFrames += existing.srcFramesProcessed > 0
                    ? existing.srcFramesProcessed
                    : chunk.expectedFrames;
                doneOutFrames += existing.outFramesWritten;
                final p = (doneSrcFrames / totalPlanFrames).clamp(0.02, 0.95);
                onProgress(p, 0.0);
                reportTelemetry(
                  TaskTelemetry(
                    progress: p,
                    instantFps: 0.0,
                    stage:
                        '已复用断点分片 ${chunk.index + 1}/$totalChunks',
                    processedFrames: doneSrcFrames,
                    totalFrames: totalPlanFrames,
                    outputFrames: doneOutFrames,
                    engineTag: 'GOP分片续传 · 续传命中 $resumedCount/$totalChunks',
                    completedChunks: checkpoint.completed.length,
                    totalChunks: totalChunks,
                  ),
                );
                continue;
              }

              // Remove any stale unverified fragment before writing atomically.
              final staleChunk = File(chunkPath);
              if (await staleChunk.exists()) {
                await staleChunk.delete();
              }

              final pipeOrder = <int>[
                if (checkpoint.lockedPipeIndex >= 0 &&
                    checkpoint.lockedPipeIndex < decPipelines.length)
                  checkpoint.lockedPipeIndex,
                for (int i = 0; i < decPipelines.length; i++)
                  if (i != checkpoint.lockedPipeIndex) i,
              ];

              VideoStreamAiResult? chunkRes;
              List<String>? winningCodecArgs;
              int winningPipeIdx = 0;
              int winningHwIdx = 0;
              String chunkErr = '';

              chunkTryLoop:
              for (final pIdx in pipeOrder) {
                final pipe = decPipelines[pIdx];
                final canUseNvdec =
                    isNvidia && !demoireBeforeDec && pipe.hwInit.isEmpty;
                final hwDecodeOptions = canUseNvdec
                    ? const <List<String>>[
                        ['-hwaccel', 'cuda'],
                        [],
                      ]
                    : const <List<String>>[[]];
                final hwOrder = <int>[
                  if (checkpoint.lockedHwDecIndex >= 0 &&
                      checkpoint.lockedHwDecIndex < hwDecodeOptions.length)
                    checkpoint.lockedHwDecIndex,
                  for (int i = 0; i < hwDecodeOptions.length; i++)
                    if (i != checkpoint.lockedHwDecIndex) i,
                ];
                final codecCandidates = checkpoint.lockedCodecArgs.isNotEmpty
                    ? <List<String>>[
                        checkpoint.lockedCodecArgs,
                        ...videoCodecsToTry,
                      ]
                    : videoCodecsToTry;

                for (final hIdx in hwOrder) {
                  final hwDecArgs = hwDecodeOptions[hIdx];
                  for (final codecArgs in codecCandidates) {
                    if (isCancelled()) throw StateError('任务已取消');
                    final usedNvdec = hwDecArgs.isNotEmpty;
                    final usedGuidedRife =
                        videoUpWeights != null &&
                        rifeWeights != null &&
                        streamScale > 1;
                    final stageParts = <String>[
                      'GOP分片 ${chunk.index + 1}/$totalChunks',
                      if (demoireWeights != null)
                        '1× 去摩尔纹'
                      else if (settings.demoireStrength > 0.005)
                        '预去摩尔纹',
                      if (interpFirstShader) ...[
                        'RIFE ${settings.interpolationLabel}',
                        pipe.usedAnime4k
                            ? 'Anime4K ${settings.upscaleFactor.label}'
                            : 'Lanczos ${settings.upscaleFactor.label}',
                      ] else ...[
                        if (videoUpWeights != null)
                          'Vulkan 超分 ${settings.upscaleFactor.label} (${videoUpWeights.modelName})'
                        else if (pipe.usedAnime4k)
                          'Anime4K ${settings.upscaleFactor.label}',
                        if (rifeWeights != null)
                          'RIFE ${settings.interpolationLabel}',
                      ],
                    ];
                    final pipeUse10Bit = want10Bit && !pipe.usedAnime4k;
                    final tagParts = <String>[
                      if (usedNvdec) 'NVDEC 硬解',
                      if (videoUpWeights != null || rifeWeights != null)
                        'Vulkan 双队列',
                      if (usedGuidedRife) '低分光流Warp',
                      if (effectiveTemporalStab) '时域防闪烁',
                      if (needsRife &&
                          rifeWeights != null &&
                          settings.rifeEnsemble)
                        'Ensemble 双向光流',
                      if (pipeUse10Bit && task.media.isHdr)
                        '10-bit HDR'
                      else if (pipeUse10Bit)
                        '10-bit ${outColorSpace == 'bt2020nc' ? 'BT.2020' : 'BT.709'}'
                      else if (outColorSpace == 'bt709')
                        'BT.709',
                      'GOP分片续传',
                      if (resumedCount > 0)
                        '续传命中 $resumedCount/$totalChunks',
                      if (codecArgs.any((a) => a.contains('nvenc'))) 'NVENC',
                    ];
                    final stageDesc = stageParts.join(' · ');
                    final tagDesc = tagParts.join(' · ');

                    try {
                      chunkRes = await LuminaNcnnFfi.processVideoStreamWithVulkan(
                        tuning: settings.tuning,
                        srcPath: task.media.path,
                        outputPath: chunkPath,
                        srcWidth: task.media.width,
                        srcHeight: task.media.height,
                        targetScale: streamScale,
                        interpFactor: settings.interpFactor.value,
                        targetOutputFps: outputRate,
                        compatibilityMode: settings.compatibilityMode,
                        transcodeAudio: false,
                        srcFps: sourceRate,
                        estimatedSourceFrames: chunk.expectedFrames,
                        gpuIndex: gpuInfo.gpuIndex,
                        tileSize: resolveEffectiveTileSize(settings, gpuInfo),
                        upscaleParamPath: videoUpWeights?.paramPath,
                        upscaleBinPath: videoUpWeights?.binPath,
                        nativeModelScale: videoUpWeights?.nativeScale ?? 4,
                        demoireBeforeDecoderFilter: demoireBeforeDec,
                        demoireParamPath: demoireWeights?.paramPath,
                        demoireBinPath: demoireWeights?.binPath,
                        demoireStrength: settings.demoireStrength,
                        enableHeterogeneousPipeline:
                            settings.heterogeneousPipeline,
                        rifeParamPath: rifeWeights?.paramPath,
                        rifeBinPath: rifeWeights?.binPath,
                        rifeUhdMode: settings.performancePriority ==
                                PerformancePriority.quality
                            ? (rifeWorkW >= 1920 || rifeWorkH >= 1080)
                            : (rifeWorkW >= 1280 || rifeWorkH >= 720),
                        rifeEnsemble: settings.rifeEnsemble,
                        temporalStabilize: effectiveTemporalStab,
                        colorMatrix: outColorMatrix,
                        output10Bit: pipeUse10Bit,
                        outputColorSpace: outColorSpace,
                        outputColorPrimaries: outColorPrimaries,
                        outputColorTransfer: outColorTransfer,
                        decoderHwInitArgs: pipe.hwInit,
                        decoderHwDecodeArgs: hwDecArgs,
                        decoderFilterGraph: pipe.vf,
                        decoderWorkingDir: pipe.workDir,
                        decodedFrameWidth: pipe.frameW,
                        decodedFrameHeight: pipe.frameH,
                        encoderHwInitArgs: pipe.encHwInit,
                        encoderFilterGraph: pipe.encVf,
                        encoderWorkingDir: pipe.encWorkDir,
                        stageDescription: stageDesc,
                        engineTag: tagDesc,
                        codecArgs: codecArgs,
                        keepAudio: false,
                        denoiseStrength: settings.denoiseStrength,
                        sharpenStrength: settings.sharpenStrength,
                        deblockEnabled: settings.deblockEnabled,
                        antiAliasEnabled: settings.antiAliasEnabled,
                        dedupModeIndex: settings.dedupMode.index,
                        sceneChangeThreshold: settings.sceneChangeThreshold,
                        segmentStartSec: chunk.startSec,
                        segmentFrameLimit:
                            chunk.isLast ? null : chunk.expectedFrames,
                        onProgress: (chunkP, fps) {
                          final overallP =
                              ((doneSrcFrames + chunkP * chunk.expectedFrames) /
                                      totalPlanFrames)
                                  .clamp(0.01, 0.95);
                          onProgress(overallP, fps);
                        },
                        onTelemetry: (m) {
                          final chunkP = (m['p'] as num?)?.toDouble() ?? 0.0;
                          final chunkSrc =
                              (m['srcFrames'] as num?)?.toInt() ?? 0;
                          final chunkOut =
                              (m['outFrames'] as num?)?.toInt() ?? 0;
                          final overallP =
                              ((doneSrcFrames + chunkP * chunk.expectedFrames) /
                                      totalPlanFrames)
                                  .clamp(0.01, 0.95);
                          reportTelemetry(
                            TaskTelemetry(
                              progress: overallP,
                              instantFps:
                                  (m['fps'] as num?)?.toDouble() ?? 0.0,
                              averageFps:
                                  (m['avgFps'] as num?)?.toDouble() ?? 0.0,
                              stage: stageDesc,
                              processedFrames: doneSrcFrames + chunkSrc,
                              totalFrames: totalPlanFrames,
                              outputFrames: doneOutFrames + chunkOut,
                              engineTag: tagDesc,
                              completedChunks: checkpoint.completed.length,
                              totalChunks: totalChunks,
                            ),
                          );
                        },
                        isCancelled: isCancelled,
                      );
                      winningCodecArgs = codecArgs;
                      winningPipeIdx = pIdx;
                      winningHwIdx = hIdx;
                      if (pipe.usedAnime4k) usedAnime4kAny = true;
                      break chunkTryLoop;
                    } catch (e) {
                      if (isCancelled() || e.toString().contains('已取消')) {
                        rethrow;
                      }
                      chunkErr = e.toString();
                    }
                  }
                }
              }

              if (chunkRes == null) {
                throw StateError(
                  'GOP 分片 ${chunk.index + 1}/$totalChunks 处理失败：$chunkErr',
                );
              }

              final chunkFileBytes = await File(chunkPath).length();
              checkpoint = checkpoint.withCompletedChunk(
                ChunkCheckpointEntry(
                  index: chunk.index,
                  fileName: chunkFileName,
                  fileBytes: chunkFileBytes,
                  srcFramesProcessed: chunkRes.sourceFramesProcessed,
                  outFramesWritten: chunkRes.outputFramesWritten,
                  interpolatedFrames: chunkRes.interpolatedFrames,
                  sceneCutsDetected: chunkRes.sceneCutsDetected,
                ),
                codecArgs: winningCodecArgs,
                pipeIndex: winningPipeIdx,
                hwDecIndex: winningHwIdx,
              );
              await VideoChunkResumeService.saveCheckpointAtomic(
                jobDir,
                checkpoint,
              );

              doneSrcFrames += chunkRes.sourceFramesProcessed > 0
                  ? chunkRes.sourceFramesProcessed
                  : chunk.expectedFrames;
              doneOutFrames += chunkRes.outputFramesWritten;
            }

            if (isCancelled()) throw StateError('任务已取消');
            onProgress(0.97, 0.0);
            reportTelemetry(
              TaskTelemetry(
                progress: 0.97,
                instantFps: 0.0,
                stage: '零重编码合并 $totalChunks 个 GOP 分片与音轨…',
                processedFrames: doneSrcFrames,
                totalFrames: totalPlanFrames,
                outputFrames: doneOutFrames,
                engineTag: resumedCount > 0
                    ? 'GOP分片续传 · 续传命中 $resumedCount/$totalChunks'
                    : 'GOP分片续传',
                completedChunks: totalChunks,
                totalChunks: totalChunks,
              ),
            );

            final mergedPath =
                await VideoChunkResumeService.concatChunksWithAudio(
                  jobDir: jobDir,
                  chunkFileNames: gopPlan.chunks
                      .map((c) => c.fileName(ext))
                      .toList(growable: false),
                  srcPath: task.media.path,
                  outputPath: outputPath,
                  keepAudio: settings.keepAudio,
                  compatibilityMode: settings.compatibilityMode,
                  transcodeAudio: _needsAac(task.media, settings),
                  isCancelled: isCancelled,
                );
            await VideoChunkResumeService.cleanupJobDir(jobDir);

            if (demoireWeights != null) {
              unawaited(ModelStatsService.recordUsage(demoireWeights.modelId));
            }
            if (videoUpWeights != null) {
              unawaited(ModelStatsService.recordUsage(videoUpWeights.modelId));
            } else if (usedAnime4kAny) {
              unawaited(ModelStatsService.recordUsage('anime4k-v4'));
            }
            if (rifeWeights != null) {
              unawaited(ModelStatsService.recordUsage(rifeWeights.modelId));
            }
            resumeSw.stop();
            onProgress(
              1.0,
              doneOutFrames / math.max(0.1, resumeSw.elapsedMilliseconds / 1000.0),
            );
            return mergedPath;
          }
        }

        String lastStreamErr = '';

        // P3-2 fast path: In-process C++ libav zero-pipe HW decode + Vulkan/ONNX AI + NVENC encode.
        if (canUseNativeLibavSingle) {
          final libavStageParts = <String>[
            if (demoireWeights != null)
              '1× 去摩尔纹'
            else if (settings.demoireStrength > 0.005)
              '预去摩尔纹',
            if (videoUpWeights != null)
              '${videoUpWeights.isOnnx ? 'ONNX GPU' : 'Vulkan 双队列'}超分 ${settings.upscaleFactor.label} (${videoUpWeights.modelName})',
            if (rifeWeights != null)
              'RIFE ${settings.interpolationLabel}',
          ];
          final libavStageDesc = libavStageParts.isNotEmpty
              ? libavStageParts.join(' → ')
              : '原生 libav 零管道视频处理';
          final libavTagParts = <String>[
            '原生libav零管道',
            if (libavInfo.hasCudaHwaccel)
              'NVDEC 硬解'
            else if (libavInfo.hasD3d11vaHwaccel)
              'D3D11VA 硬解',
            if (videoUpWeights != null && videoUpWeights.isOnnx)
              'ONNX DirectML'
            else if (videoUpWeights != null || rifeWeights != null)
              'Vulkan 双队列',
            if (effectiveTemporalStab) '时域防闪烁',
            if (needsRife && rifeWeights != null && settings.rifeEnsemble)
              'Ensemble 双向光流',
            if (want10Bit && task.media.isHdr)
              '10-bit HDR'
            else if (want10Bit)
              '10-bit ${outColorSpace == 'bt2020nc' ? 'BT.2020' : 'BT.709'}'
            else if (outColorSpace == 'bt709')
              'BT.709',
            if (libavInfo.hasNvencH264 || libavInfo.hasNvencHevc || libavInfo.hasNvencAv1)
              'NVENC',
          ];
          final libavTagDesc = libavTagParts.join(' · ');
          try {
            final libavRes = await LuminaNcnnFfi.processVideoNativeLibav(
              tuning: settings.tuning,
              srcPath: task.media.path,
              outputPath: outputPath,
              targetScale: settings.upscaleFactor.value,
              srcFps: sourceRate,
              targetOutputFps: outputRate,
              codecId: libavCodecId,
              crf: effectiveVideoCrf(settings),
              bitrateKbps: settings.videoKbps,
              colorMatrix: outColorMatrix,
              output10Bit: want10Bit,
              compatibilityMode: settings.compatibilityMode,
              keepAudio: settings.keepAudio,
              preferHwDecode: true,
              preferHwEncode: true,
              gpuIndex: gpuInfo.gpuIndex,
              tileSize: resolveEffectiveTileSize(settings, gpuInfo),
              upscaleParamPath: videoUpWeights?.paramPath,
              upscaleBinPath: videoUpWeights?.binPath,
              nativeModelScale: videoUpWeights?.nativeScale ?? 4,
              demoireParamPath: demoireWeights?.paramPath,
              demoireBinPath: demoireWeights?.binPath,
              demoireStrength: settings.demoireStrength,
              rifeParamPath: rifeWeights?.paramPath,
              rifeBinPath: rifeWeights?.binPath,
              rifeUhdMode: settings.performancePriority ==
                      PerformancePriority.quality
                  ? (rifeWorkW >= 1920 || rifeWorkH >= 1080)
                  : (rifeWorkW >= 1280 || rifeWorkH >= 720),
              rifeEnsemble: settings.rifeEnsemble,
              temporalStabilize: effectiveTemporalStab,
              denoiseStrength: settings.denoiseStrength,
              sharpenStrength: settings.sharpenStrength,
              deblockEnabled: settings.deblockEnabled,
              antiAliasEnabled: settings.antiAliasEnabled,
              dedupModeIndex: settings.dedupMode.index,
              sceneChangeThreshold: settings.sceneChangeThreshold,
              segmentStartSec: trimStartSec ?? 0.0,
              segmentFrameLimit: trimFrameLimit ?? 0,
              onProgress: onProgress,
              onTelemetry: (m) {
                reportTelemetry(
                  TaskTelemetry(
                    progress: (m['p'] as num?)?.toDouble() ?? 0.0,
                    instantFps: (m['fps'] as num?)?.toDouble() ?? 0.0,
                    averageFps: (m['avgFps'] as num?)?.toDouble() ?? 0.0,
                    stage: libavStageDesc,
                    processedFrames: (m['srcFrames'] as num?)?.toInt() ?? 0,
                    totalFrames: estFrames,
                    outputFrames: (m['outFrames'] as num?)?.toInt() ?? 0,
                    engineTag: libavTagDesc,
                  ),
                );
              },
              isCancelled: isCancelled,
            );
            if (demoireWeights != null) {
              unawaited(ModelStatsService.recordUsage(demoireWeights.modelId));
            }
            if (videoUpWeights != null) {
              unawaited(ModelStatsService.recordUsage(videoUpWeights.modelId));
            }
            if (rifeWeights != null) {
              unawaited(ModelStatsService.recordUsage(rifeWeights.modelId));
            }
            final st = libavRes.stream;
            onProgress(
              1.0,
              st.outputFramesWritten / math.max(0.1, st.elapsedMs / 1000.0),
            );
            return st.outputPath;
          } catch (e) {
            if (isCancelled() || e.toString().contains('已取消')) rethrow;
            lastStreamErr = e.toString();
            // Transparent fallback to FFmpeg streaming pipeline below.
          }
        }
        for (final pipe in decPipelines) {
          final canUseNvdec =
              isNvidia && !demoireBeforeDec && pipe.hwInit.isEmpty;
          final hwDecodeOptions = canUseNvdec
              ? const <List<String>>[
                  ['-hwaccel', 'cuda'],
                  [],
                ]
              : const <List<String>>[[]];

          for (final hwDecArgs in hwDecodeOptions) {
            for (final codecArgs in videoCodecsToTry) {
              if (isCancelled()) throw StateError('任务已取消');
              final usedNvdec = hwDecArgs.isNotEmpty;
              final usedGuidedRife =
                  videoUpWeights != null && rifeWeights != null && streamScale > 1;
              final stageParts = <String>[];
              if (demoireWeights != null) {
                stageParts.add('1× 去摩尔纹');
              } else if (settings.demoireStrength > 0.005) {
                stageParts.add('预去摩尔纹');
              }
              if (interpFirstShader) {
                stageParts.add('RIFE ${settings.interpolationLabel} 双队列补帧');
                stageParts.add(
                  pipe.usedAnime4k
                      ? 'Anime4K NV12 ${settings.upscaleFactor.label} 编码'
                      : 'Lanczos ${settings.upscaleFactor.label} 编码',
                );
              } else {
                if (videoUpWeights != null) {
                  stageParts.add(
                    'Vulkan 双队列超分 ${settings.upscaleFactor.label} (${videoUpWeights.modelName})',
                  );
                } else if (pipe.usedAnime4k) {
                  stageParts.add('Anime4K ${settings.upscaleFactor.label}');
                }
                if (rifeWeights != null) {
                  stageParts.add(
                    usedGuidedRife
                        ? '低分光流 RIFE ${settings.interpolationLabel} 高分Warp'
                        : 'RIFE ${settings.interpolationLabel} 双队列补帧',
                  );
                }
              }
              final pipeUse10Bit = want10Bit && !pipe.usedAnime4k;
              final tagParts = <String>[
                if (usedNvdec) 'NVDEC 硬解',
                if (videoUpWeights != null || rifeWeights != null) 'Vulkan 双队列',
                if (usedGuidedRife) '低分光流Warp',
                if (effectiveTemporalStab) '时域防闪烁',
                if (needsRife && rifeWeights != null && settings.rifeEnsemble) 'Ensemble 双向光流',
                if (pipeUse10Bit && task.media.isHdr)
                  '10-bit HDR'
                else if (pipeUse10Bit)
                  '10-bit ${outColorSpace == 'bt2020nc' ? 'BT.2020' : 'BT.709'}'
                else if (outColorSpace == 'bt709')
                  'BT.709',
                if (pipe.usedAnime4k) 'Anime4K NV12',
                if (codecArgs.any((a) => a.contains('nvenc'))) 'NVENC',
              ];
              final stageDesc = stageParts.join(' → ');
              final tagDesc = tagParts.join(' · ');

              try {
                final streamRes = await LuminaNcnnFfi.processVideoStreamWithVulkan(
                  tuning: settings.tuning,
                  srcPath: task.media.path,
                  outputPath: outputPath,
                  srcWidth: task.media.width,
                  srcHeight: task.media.height,
                  targetScale: streamScale,
                  interpFactor: settings.interpFactor.value,
                  targetOutputFps: outputRate,
                  compatibilityMode: settings.compatibilityMode,
                  transcodeAudio: _needsAac(task.media, settings),
                  srcFps: task.media.fps ?? 24.0,
                  estimatedSourceFrames: estFrames,
                  gpuIndex: gpuInfo.gpuIndex,
                  tileSize: resolveEffectiveTileSize(settings, gpuInfo),
                  upscaleParamPath: videoUpWeights?.paramPath,
                  upscaleBinPath: videoUpWeights?.binPath,
                  nativeModelScale: videoUpWeights?.nativeScale ?? 4,
                  demoireBeforeDecoderFilter: demoireBeforeDec,
                  demoireParamPath: demoireWeights?.paramPath,
                  demoireBinPath: demoireWeights?.binPath,
                  demoireStrength: settings.demoireStrength,
                  enableHeterogeneousPipeline: settings.heterogeneousPipeline,
                  rifeParamPath: rifeWeights?.paramPath,
                  rifeBinPath: rifeWeights?.binPath,
                  rifeUhdMode: settings.performancePriority ==
                          PerformancePriority.quality
                      ? (rifeWorkW >= 1920 || rifeWorkH >= 1080)
                      : (rifeWorkW >= 1280 || rifeWorkH >= 720),
                  rifeEnsemble: settings.rifeEnsemble,
                  temporalStabilize: effectiveTemporalStab,
                  colorMatrix: outColorMatrix,
                  output10Bit: pipeUse10Bit,
                  outputColorSpace: outColorSpace,
                  outputColorPrimaries: outColorPrimaries,
                  outputColorTransfer: outColorTransfer,
                  decoderHwInitArgs: pipe.hwInit,
                  decoderHwDecodeArgs: hwDecArgs,
                  decoderFilterGraph: pipe.vf,
                  decoderWorkingDir: pipe.workDir,
                  decodedFrameWidth: pipe.frameW,
                  decodedFrameHeight: pipe.frameH,
                  encoderHwInitArgs: pipe.encHwInit,
                  encoderFilterGraph: pipe.encVf,
                  encoderWorkingDir: pipe.encWorkDir,
                  stageDescription: stageDesc,
                  engineTag: tagDesc,
                  codecArgs: codecArgs,
                  keepAudio: settings.keepAudio,
                  denoiseStrength: settings.denoiseStrength,
                  sharpenStrength: settings.sharpenStrength,
                  deblockEnabled: settings.deblockEnabled,
                  antiAliasEnabled: settings.antiAliasEnabled,
                  dedupModeIndex: settings.dedupMode.index,
                  sceneChangeThreshold: settings.sceneChangeThreshold,
                  segmentStartSec: trimStartSec,
                  segmentFrameLimit: trimFrameLimit,
                  onProgress: onProgress,
                  onTelemetry: (m) {
                    reportTelemetry(
                      TaskTelemetry(
                        progress: (m['p'] as num?)?.toDouble() ?? 0.0,
                        instantFps: (m['fps'] as num?)?.toDouble() ?? 0.0,
                        averageFps: (m['avgFps'] as num?)?.toDouble() ?? 0.0,
                        stage: (m['stage'] as String?) ?? stageDesc,
                        processedFrames:
                            (m['srcFrames'] as num?)?.toInt() ?? 0,
                        totalFrames:
                            (m['totalFrames'] as num?)?.toInt() ?? estFrames,
                        outputFrames: (m['outFrames'] as num?)?.toInt() ?? 0,
                        engineTag: (m['engineTag'] as String?) ?? tagDesc,
                      ),
                    );
                  },
                  isCancelled: isCancelled,
                );
                if (demoireWeights != null) {
                  unawaited(ModelStatsService.recordUsage(demoireWeights.modelId));
                }
                if (videoUpWeights != null) {
                  unawaited(ModelStatsService.recordUsage(videoUpWeights.modelId));
                } else if (pipe.usedAnime4k) {
                  unawaited(ModelStatsService.recordUsage('anime4k-v4'));
                }
                if (rifeWeights != null) {
                  unawaited(ModelStatsService.recordUsage(rifeWeights.modelId));
                }
                onProgress(
                  1.0,
                  streamRes.outputFramesWritten /
                      math.max(0.1, streamRes.elapsedMs / 1000.0),
                );
                return streamRes.outputPath;
              } catch (e) {
                if (isCancelled() || e.toString().contains('已取消')) rethrow;
                lastStreamErr = e.toString();
              }
            }
          }
        }
        // Only throw if streaming failed for every pipeline/encoder option
        if (lastStreamErr.isNotEmpty) {
          throw StateError('逐帧 AI 视频流管线失败：$lastStreamErr');
        }
      }
    }

    // Video (Anime4K 1x pure Vulkan libplacebo / non-AI fallback) FFmpeg pipeline
    final rawW = task.media.width * settings.upscaleFactor.value;
    final rawH = task.media.height * settings.upscaleFactor.value;
    // Video encoders require even width/height
    final targetW = task.media.kind == MediaKind.video ? (rawW ~/ 2) * 2 : rawW;
    final targetH = task.media.kind == MediaKind.video ? (rawH ~/ 2) * 2 : rawH;

    final useAnime4k =
        settings.upscaleFactor.value > 1 && settings.upscaleModelId == 'anime4k-v4';
    final anime4kPath = useAnime4k ? await resolveAnime4kShaderPath() : null;
    final vkDev = gpuInfo.gpuIndex >= 0 ? gpuInfo.gpuIndex : 0;

    final postVfParts = <String>[];
    if (settings.denoiseStrength > 0.01) {
      final luma = (settings.denoiseStrength * 9.0).toStringAsFixed(2);
      final chroma = (settings.denoiseStrength * 6.5).toStringAsFixed(2);
      postVfParts.add('hqdn3d=$luma:$chroma:$luma:$chroma');
    }
    if (settings.sharpenStrength > 0.01) {
      final amt = (settings.sharpenStrength * 2.6).clamp(0.15, 2.6).toStringAsFixed(2);
      postVfParts.add('unsharp=5:5:$amt:5:5:0.0');
    }
    postVfParts.addAll(_extraFilters(settings.tuning));
    if (task.media.kind == MediaKind.video && sourceRate != outputRate) {
      postVfParts.add('fps=$outputRate');
    }

    // Build filter pipelines to attempt: Anime4K Vulkan libplacebo first (when selected),
    // with automatic Lanczos fallback if libplacebo/Vulkan is unavailable.
    // Using workingDirectory = shader parent + pure ASCII relative filename avoids ALL
    // Windows colon/apostrophe/space FFmpeg filtergraph escaping pitfalls!
    final pipelinesToTry = <(List<String> hwInitArgs, String vf, String? workDir)>[];
    if (anime4kPath != null) {
      final shaderFile = File(anime4kPath);
      final shaderDir = shaderFile.parent.path;
      final shaderName = shaderFile.uri.pathSegments.last;
      final pixFmt = task.media.kind == MediaKind.video ? 'nv12' : 'rgba';
      final a4kVf = [
        'format=$pixFmt',
        'hwupload',
        'libplacebo=w=$targetW:h=$targetH:custom_shader_path=$shaderName:upscaler=ewa_lanczos:format=$pixFmt',
        'hwdownload',
        'format=$pixFmt',
      ].join(',');
      pipelinesToTry.add((
        ['-init_hw_device', 'vulkan=vk:$vkDev', '-filter_hw_device', 'vk'],
        [_shaderMix(a4kVf, targetW, targetH, settings.tuning,
            image: task.media.kind == MediaKind.image), ...postVfParts].join(','),
        shaderDir,
      ));
    }
    pipelinesToTry.add((
      const <String>[],
      ['scale=$targetW:$targetH:flags=lanczos', ...postVfParts].join(','),
      null,
    ));

    String lastErr = '';
    final totalDurUs = ((task.media.durationSecs ?? 0.0) * 1000000.0).round();
    String absSrcPath = File(task.media.path).absolute.path;
    final absOutPath = File(outputPath).absolute.path;
    File? preDemoireTmpFile;

    // Keep Anime4K/fallback image batch consistent with live preview: apply pre-SR demoiré
    // at native source resolution BEFORE upscaling!
    if (task.media.kind == MediaKind.image &&
        (settings.demoireStrength > 0.005 || (useAnime4k && demoireWeights != null)) &&
        gpuInfo.nativeLibraryLoaded) {
      final sep = Platform.pathSeparator;
      final tmpPath =
          '${Directory.systemTemp.path}${sep}lumina_batch_predm_${DateTime.now().microsecondsSinceEpoch}.png';
      await _cleanBeforeScale(
        source: absSrcPath,
        output: tmpPath,
        width: task.media.width,
        height: task.media.height,
        settings: settings,
        gpuInfo: gpuInfo,
        neural: demoireWeights,
        isCancelled: isCancelled,
      );
      preDemoireTmpFile = File(tmpPath);
      absSrcPath = preDemoireTmpFile.absolute.path;
    }

    try {
    for (final (hwInitArgs, vfChain, workDir) in pipelinesToTry) {
      for (final codecArgs in videoCodecsToTry) {
        final args = <String>[
          '-n',
          '-nostdin',
          '-progress', 'pipe:1',
          ...hwInitArgs,
          '-i', absSrcPath,
          '-vf', vfChain,
        ];

        if (task.media.kind == MediaKind.video) {
          args.addAll(videoOutputArgs(codecArgs, transcodeAudio:_needsAac(task.media,settings),
              compatible: settings.compatibilityMode, audio: settings.keepAudio));
        } else {
          args.addAll(['-frames:v', '1', '-update', '1']);
          args.addAll(losslessImageArgs(settings.effectiveImageFormat.name));
          if (settings.effectiveImageFormat == ImageFormatOut.jpg) {
            final q = ((100 - settings.imageQuality) / 3.0).round().clamp(2, 31);
            args.addAll(['-q:v', '$q']);
          }
        }
        if (isCancelled()) throw StateError('任务已取消');
        final stage = await MediaOutputStage.create(absOutPath);
        try {
          args.add(stage.file.path);

          final proc = await Process.start(
            InstalledRuntime.ffmpeg,
            args,
            workingDirectory: workDir,
          );
          final stderrBuf = StringBuffer();
          final ffSw = Stopwatch()..start();
          final ffSamples = Queue<({int ms, int frames})>();
          int? ffFirstMs;
          int ffFirstFrame = 0;
          int ffLastFrame = 0;
          int ffLastFrameMs = 0;
          double emaInstantFps = 0.0;
          double latestAvgFps = 0.0;
          double latestFps = 0.0;
          double latestProgress = 0.02;
          final estTotalFrames = task.media.kind == MediaKind.video
              ? ((task.media.durationSecs ?? (task.media.frameCount ?? 120) / sourceRate) * outputRate).round()
              : 1;
          final ffStage = (useAnime4k && hwInitArgs.isNotEmpty)
              ? 'Anime4K Vulkan NV12 着色器实时超分 ${settings.upscaleFactor.label} → 硬件编码'
              : (task.media.kind == MediaKind.video
                  ? 'FFmpeg Lanczos ${settings.upscaleFactor.label} 滤镜超分与编码'
                  : 'Anime4K Vulkan 着色器超分图像');
          final ffTag = [
            if (useAnime4k && hwInitArgs.isNotEmpty) 'Anime4K NV12',
            if (codecArgs.any((a) => a.contains('nvenc'))) 'NVENC',
          ].join(' · ');

          void emitFfTelemetry() {
            final nowMs = ffSw.elapsedMilliseconds;
            double shownInstant = latestFps;
            if (ffFirstMs != null && (nowMs - ffLastFrameMs) > 1200) {
              final oldest = ffSamples.isNotEmpty
                  ? ffSamples.first
                  : (ms: ffFirstMs!, frames: ffFirstFrame);
              final dtSec = (nowMs - oldest.ms) / 1000.0;
              final dF = ffLastFrame - oldest.frames;
              if (dtSec > 0.2) {
                final decayed = dF / dtSec;
                if (decayed < shownInstant) shownInstant = decayed;
              }
            }
            onProgress(latestProgress, shownInstant);
            reportTelemetry(
              TaskTelemetry(
                progress: latestProgress,
                instantFps: shownInstant,
                averageFps: latestAvgFps,
                stage: ffStage,
                processedFrames: ffLastFrame,
                totalFrames: estTotalFrames,
                outputFrames: ffLastFrame,
                engineTag: ffTag,
              ),
            );
          }

          proc.stderr
              .transform(const Utf8Decoder(allowMalformed: true))
              .listen((chunk) {
            if (stderrBuf.length < 4096) stderrBuf.write(chunk);
          });
          proc.stdout
              .transform(const Utf8Decoder(allowMalformed: true))
              .transform(const LineSplitter())
              .listen((line) {
            if (line.startsWith('frame=')) {
              final f = int.tryParse(line.substring(6).trim()) ?? 0;
              if (f > ffLastFrame) {
                final nowMs = ffSw.elapsedMilliseconds;
                ffLastFrame = f;
                ffLastFrameMs = nowMs;
                if (ffFirstMs == null) {
                  ffFirstMs = nowMs;
                  ffFirstFrame = f;
                  ffSamples.addLast((ms: nowMs, frames: f));
                } else {
                  ffSamples.addLast((ms: nowMs, frames: f));
                  while (ffSamples.length > 2 &&
                      (nowMs - ffSamples.first.ms) > 2500) {
                    ffSamples.removeFirst();
                  }
                  final oldest = ffSamples.first;
                  final dtWin = (nowMs - oldest.ms) / 1000.0;
                  final dF = f - oldest.frames;
                  if (dtWin >= 0.12 && dF > 0) {
                    final wFps = dF / dtWin;
                    emaInstantFps = emaInstantFps <= 0.0
                        ? wFps
                        : (emaInstantFps * 0.55 + wFps * 0.45);
                    latestFps = emaInstantFps;
                  }
                  final steadySec = (nowMs - ffFirstMs!) / 1000.0;
                  if (steadySec >= 0.15) {
                    latestAvgFps = (f - ffFirstFrame) / steadySec;
                    if (latestFps <= 0.0) latestFps = latestAvgFps;
                  }
                }
              }
            } else if (line.startsWith('fps=') && ffFirstMs == null) {
              latestFps = double.tryParse(line.substring(4).trim()) ?? latestFps;
            } else if (line.startsWith('out_time_us=') && totalDurUs > 0) {
              final us = int.tryParse(line.substring(12).trim()) ?? 0;
              latestProgress = (0.02 + 0.96 * (us / totalDurUs)).clamp(0.02, 0.985);
              emitFfTelemetry();
            }
          });

          int exitCode = -1;
          while (true) {
            if (isCancelled()) {
              proc.kill(ProcessSignal.sigterm);
              final termRc = await proc.exitCode.timeout(
                const Duration(seconds: 2),
                onTimeout: () => -999999,
              );
              if (termRc == -999999) {
                proc.kill(ProcessSignal.sigkill);
                await proc.exitCode.timeout(
                  const Duration(milliseconds: 500),
                  onTimeout: () => -1,
                );
              }
              throw StateError('任务已取消');
            }
            final exited = await proc.exitCode.timeout(
              const Duration(milliseconds: 250),
              onTimeout: () => -999999,
            );
            if (exited != -999999) {
              exitCode = exited;
              break;
            }
            emitFfTelemetry();
          }

          final outFile = stage.file;
          if (exitCode == 0 && await outFile.exists() && await outFile.length() > 0) {
            stage.commit(isCancelled: isCancelled);
            if (useAnime4k && hwInitArgs.isNotEmpty) {
              unawaited(ModelStatsService.recordUsage('anime4k-v4'));
            }
            onProgress(1.0, latestFps);
            return outputPath;
          }
          lastErr = 'FFmpeg (${codecArgs.join(' ')}) exit=$exitCode: $stderrBuf';
        } finally {
          await stage.dispose();
        }
      }
    }

    throw StateError('处理失败：$lastErr');
    } finally {
      if (preDemoireTmpFile != null && await preDemoireTmpFile.exists()) {
        await preDemoireTmpFile.delete().catchError((_) => preDemoireTmpFile!);
      }
    }
  }
}
