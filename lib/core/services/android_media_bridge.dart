import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';

/// Probe result returned by Android native `BitmapFactory`/`ExifInterface` or
/// `MediaExtractor` (`MediaCodecBridge.probeVideo`) without desktop `ffprobe`.
class AndroidProbeResult {
  const AndroidProbeResult({
    required this.isVideo,
    required this.width,
    required this.height,
    required this.fileSizeBytes,
    this.durationSecs,
    this.bitrateBps,
    this.fps,
    this.codec,
    this.hasAudio = false,
    this.hasAlpha = false,
    this.rotation = 0,
  });

  final bool isVideo;
  final int width;
  final int height;
  final int fileSizeBytes;
  final double? durationSecs;
  final int? bitrateBps;
  final double? fps;
  final String? codec;
  final bool hasAudio;
  final bool hasAlpha;
  final int rotation;

  static AndroidProbeResult? fromMap(dynamic raw) {
    if (raw is! Map) return null;
    final w = (raw['width'] as num?)?.toInt() ?? 0;
    final h = (raw['height'] as num?)?.toInt() ?? 0;
    if (w <= 0 || h <= 0) return null;
    return AndroidProbeResult(
      isVideo: raw['isVideo'] == true,
      width: w,
      height: h,
      fileSizeBytes: (raw['fileSizeBytes'] as num?)?.toInt() ?? 0,
      durationSecs: (raw['durationSecs'] as num?)?.toDouble(),
      bitrateBps: (raw['bitrateBps'] as num?)?.toInt(),
      fps: (raw['fps'] as num?)?.toDouble(),
      codec: raw['codec']?.toString(),
      hasAudio: raw['hasAudio'] == true,
      hasAlpha: raw['hasAlpha'] == true,
      rotation: (raw['rotation'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Hardware video processing progress event emitted by Kotlin `MediaCodecBridge`.
class AndroidVideoProgressEvent {
  const AndroidVideoProgressEvent({
    required this.jobId,
    required this.progress,
    required this.fps,
    required this.frameIndex,
    required this.totalFrames,
    required this.stage,
  });

  final String jobId;
  final double progress;
  final double fps;
  final int frameIndex;
  final int totalFrames;
  final String stage;
}

/// Result returned when Android hardware `MediaCodec` + JNI `liblumina_ncnn.so`
/// video processing completes.
class AndroidVideoResult {
  const AndroidVideoResult({
    required this.outputPath,
    required this.framesOut,
    required this.elapsedMs,
    required this.usedVulkanAi,
    required this.encoderLabel,
  });

  final String outputPath;
  final int framesOut;
  final int elapsedMs;
  final bool usedVulkanAi;
  final String encoderLabel;
}

/// Native Android platform bridge (`com.luminascale/android_media`).
/// Replaces desktop `ffmpeg`/`ffprobe`/Win32 calls on Android with zero-bloat
/// OS-native `BitmapFactory`, `ExifInterface`, `MediaMetadataRetriever`,
/// `MediaExtractor`/`MediaCodec`/`MediaMuxer` + JNI `liblumina_ncnn.so`,
/// `StatFs`, `MediaStore`, and `UpscaleForegroundService`.
class AndroidMediaBridge {
  static const MethodChannel _channel =
      MethodChannel('com.luminascale/android_media');

  static bool _initialized = false;
  static String? _filesDir;
  static String? _cacheDir;
  static String? _modelsCacheDir;
  static String? _defaultOutputDir;

  static final Map<String, void Function(AndroidVideoProgressEvent)>
      _progressListeners = <String, void Function(AndroidVideoProgressEvent)>{};

  static String? get modelsCacheDir => _modelsCacheDir;
  static String? get defaultOutputDir => _defaultOutputDir;
  static String? get filesDir => _filesDir;
  static String? get cacheDir => _cacheDir;

  /// Must be called once during app startup (after `WidgetsFlutterBinding.ensureInitialized`).
  /// Safe no-op on non-Android platforms and in headless tests.
  static Future<void> initialize() async {
    if (!Platform.isAndroid || _initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onVideoProgress' && call.arguments is Map) {
        final m = call.arguments as Map;
        final jobId = m['jobId']?.toString() ?? '';
        final listener = _progressListeners[jobId];
        if (listener != null) {
          listener(
            AndroidVideoProgressEvent(
              jobId: jobId,
              progress: ((m['progress'] as num?)?.toDouble() ?? 0.0)
                  .clamp(0.0, 1.0),
              fps: (m['fps'] as num?)?.toDouble() ?? 0.0,
              frameIndex: (m['frameIndex'] as num?)?.toInt() ?? 0,
              totalFrames: (m['totalFrames'] as num?)?.toInt() ?? 0,
              stage: m['stage']?.toString() ?? '',
            ),
          );
        }
      }
    });
    try {
      final raw = await _channel.invokeMethod<dynamic>('getAppPaths');
      if (raw is Map) {
        _filesDir = raw['filesDir']?.toString();
        _cacheDir = raw['cacheDir']?.toString();
        _modelsCacheDir = raw['modelsCacheDir']?.toString();
        _defaultOutputDir = raw['defaultOutputDir']?.toString();
      }
    } catch (_) {
      // Fallback to Dart-resolvable app-private paths if channel not attached (e.g. tests).
    }
    if (_modelsCacheDir == null || _modelsCacheDir!.isEmpty) {
      final base = Directory.systemTemp.parent.path;
      _modelsCacheDir = '$base/files/models_cache';
    }
    if (_defaultOutputDir == null || _defaultOutputDir!.isEmpty) {
      final base = _filesDir ?? '${Directory.systemTemp.parent.path}/files';
      _defaultOutputDir = '$base/LuminaScale_Output';
    }
    try {
      await Directory(_modelsCacheDir!).create(recursive: true);
    } catch (_) {}
    try {
      await Directory(_defaultOutputDir!).create(recursive: true);
    } catch (_) {}
  }

  /// Resolves a guaranteed-writable models cache directory on Android even before
  /// [initialize] completes (never touches read-only `/system/bin` or `/`).
  static String resolveAndroidModelsCacheDirSync() {
    if (_modelsCacheDir != null && _modelsCacheDir!.isNotEmpty) {
      return _modelsCacheDir!;
    }
    final fallback = '${Directory.systemTemp.parent.path}/files/models_cache';
    try {
      Directory(fallback).createSync(recursive: true);
    } catch (_) {}
    return fallback;
  }

  /// Resolves a guaranteed-writable output directory on Android.
  /// Never writes into read-only `content://` or picker cache directories.
  static String resolveWritableOutputDir([String? preferred]) {
    if (preferred != null &&
        preferred.trim().isNotEmpty &&
        !preferred.trim().startsWith('content://')) {
      final dir = Directory(preferred.trim());
      try {
        dir.createSync(recursive: true);
        return dir.path;
      } catch (_) {}
    }
    final def = _defaultOutputDir ??
        '${Directory.systemTemp.parent.path}/files/LuminaScale_Output';
    try {
      Directory(def).createSync(recursive: true);
    } catch (_) {}
    return def;
  }

  static Future<int?> getDiskFreeBytes(String path) async {
    if (!Platform.isAndroid) return null;
    try {
      final res = await _channel.invokeMethod<dynamic>(
        'getDiskFreeBytes',
        <String, dynamic>{'path': path},
      );
      return (res as num?)?.toInt();
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> getTelemetry() async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _channel.invokeMethod<dynamic>('getTelemetry');
      if (raw is Map) return Map<String, dynamic>.from(raw);
    } catch (_) {}
    return null;
  }

  static Future<Map<String, dynamic>?> queryCodecCapabilities() async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _channel.invokeMethod<dynamic>('queryCodecCapabilities');
      if (raw is Map) return Map<String, dynamic>.from(raw);
    } catch (_) {}
    return null;
  }

  static Future<AndroidProbeResult?> probeMedia(String path) async {
    if (!Platform.isAndroid || path.isEmpty) return null;
    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'probeMedia',
        <String, dynamic>{'path': path},
      );
      return AndroidProbeResult.fromMap(raw);
    } catch (_) {
      return null;
    }
  }

  static Future<bool> extractPreviewFrame({
    required String srcPath,
    required String outPath,
    required bool isVideo,
    double positionSecs = 0.5,
    int? maxWidth,
    int? cropX,
    int? cropY,
    int? cropW,
    int? cropH,
    int? targetWidth,
    int? targetHeight,
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      final ok = await _channel.invokeMethod<bool>(
        'extractPreviewFrame',
        <String, dynamic>{
          'srcPath': srcPath,
          'outPath': outPath,
          'isVideo': isVideo,
          'positionSecs': positionSecs,
          'maxWidth': ?maxWidth,
          'cropX': ?cropX,
          'cropY': ?cropY,
          'cropW': ?cropW,
          'cropH': ?cropH,
          'targetWidth': ?targetWidth,
          'targetHeight': ?targetHeight,
        },
      );
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Decodes an image or video keyframe into a raw RGBA8888 file at [rawOutPath]
  /// (using file exchange avoids Android's 1 MB Binder IPC transaction limit).
  static Future<Uint8List> decodeToRgba({
    required String srcPath,
    required int width,
    required int height,
    bool isVideoFrame = false,
    double positionSecs = 0.5,
    bool Function()? isCancelled,
  }) async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('AndroidMediaBridge.decodeToRgba is Android-only');
    }
    if (isCancelled?.call() == true) throw StateError('任务已取消');
    final tmpDir = await Directory.systemTemp.createTemp('lumina_dec_');
    final rawFile = File('${tmpDir.path}/frame.rgba');
    try {
      final ok = await _channel.invokeMethod<bool>(
        'decodeToRgbaFile',
        <String, dynamic>{
          'srcPath': srcPath,
          'rawOutPath': rawFile.path,
          'width': width,
          'height': height,
          'isVideoFrame': isVideoFrame,
          'positionSecs': positionSecs,
        },
      );
      if (isCancelled?.call() == true) throw StateError('任务已取消');
      if (ok != true || !await rawFile.exists()) {
        throw StateError('Android 原生解码图像失败：$srcPath');
      }
      final bytes = await rawFile.readAsBytes();
      final expected = width * height * 4;
      if (bytes.length != expected) {
        throw StateError('Android 解码字节数不匹配 (${bytes.length}/$expected)');
      }
      return bytes;
    } finally {
      try {
        await tmpDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// Encodes raw RGBA8888 bytes to PNG/JPG/WebP at [outPath] via Android Bitmap.
  static Future<void> encodeRgbaToFile({
    required Uint8List rawRgba,
    required int width,
    required int height,
    required String outPath,
    required String formatExt,
    required int quality,
    bool Function()? isCancelled,
  }) async {
    if (!Platform.isAndroid) {
      throw UnsupportedError(
        'AndroidMediaBridge.encodeRgbaToFile is Android-only',
      );
    }
    if (isCancelled?.call() == true) throw StateError('任务已取消');
    final tmpDir = await Directory.systemTemp.createTemp('lumina_enc_');
    final rawFile = File('${tmpDir.path}/frame.rgba');
    try {
      await rawFile.writeAsBytes(rawRgba, flush: true);
      if (isCancelled?.call() == true) throw StateError('任务已取消');
      final ok = await _channel.invokeMethod<bool>(
        'encodeRgbaFile',
        <String, dynamic>{
          'rawInPath': rawFile.path,
          'outPath': outPath,
          'width': width,
          'height': height,
          'formatExt': formatExt.toLowerCase(),
          'quality': quality.clamp(10, 100),
        },
      );
      if (isCancelled?.call() == true) throw StateError('任务已取消');
      if (ok != true || !await File(outPath).exists() || await File(outPath).length() == 0) {
        throw StateError('Android 原生编码图像失败：$outPath');
      }
    } finally {
      try {
        await tmpDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// Samples `[256x256 view, 256x256 center-crop]` RGB24 pairs for SmartRecommender
  /// & MobileCLIP2 without FFmpeg.
  static Future<Uint8List?> sampleSmartPatches({
    required String srcPath,
    required bool isVideo,
    required List<double> times,
  }) async {
    if (!Platform.isAndroid) return null;
    final tmpDir = await Directory.systemTemp.createTemp('lumina_smart_');
    final rawFile = File('${tmpDir.path}/patches.rgb');
    try {
      final ok = await _channel.invokeMethod<bool>(
        'sampleSmartPatches',
        <String, dynamic>{
          'srcPath': srcPath,
          'isVideo': isVideo,
          'times': times,
          'rawOutPath': rawFile.path,
        },
      );
      if (ok != true || !await rawFile.exists()) return null;
      final bytes = await rawFile.readAsBytes();
      final expected = times.length * 2 * 256 * 256 * 3;
      return bytes.length == expected ? bytes : null;
    } catch (_) {
      return null;
    } finally {
      try {
        await tmpDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// Executes full Android hardware-accelerated video super-resolution & RIFE
  /// interpolation using `MediaExtractor` + `MediaCodec` + JNI `liblumina_ncnn.so`
  /// + `MediaMuxer` (with lossless audio passthrough & thermal guard).
  static Future<AndroidVideoResult> processVideoHardware({
    required String srcPath,
    required String outputPath,
    required int targetScale,
    required int outWidth,
    required int outHeight,
    required double srcFps,
    required double outFps,
    required String codecName, // 'h264' | 'h265'
    required int bitrateBps,
    bool keepAudio = true,
    String? upscaleParamPath,
    String? upscaleBinPath,
    int upscaleNativeScale = 4,
    String? rifeParamPath,
    String? rifeBinPath,
    String? demoireParamPath,
    String? demoireBinPath,
    int tileSize = 192,
    double denoiseStrength = 0.0,
    double sharpenStrength = 0.0,
    double demoireStrength = 0.0,
    bool deblockEnabled = false,
    bool antiAliasEnabled = false,
    double? trimStartSecs,
    double? trimEndSecs,
    int gpuIndex = 0,
    String performanceMode = 'balanced',
    int rifeUhdMode = -1,
    double sceneChangeThreshold = 0.35,
    void Function(AndroidVideoProgressEvent event)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('processVideoHardware is Android-only');
    }
    final jobId = 'vid_${DateTime.now().microsecondsSinceEpoch}';
    if (onProgress != null) {
      _progressListeners[jobId] = onProgress;
    }
    Timer? cancelPoller;
    if (isCancelled != null) {
      cancelPoller = Timer.periodic(const Duration(milliseconds: 200), (t) {
        if (isCancelled()) {
          t.cancel();
          unawaited(cancelVideoHardware(jobId));
        }
      });
    }
    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'processVideoHardware',
        <String, dynamic>{
          'jobId': jobId,
          'srcPath': srcPath,
          'outputPath': outputPath,
          'targetScale': targetScale,
          'outWidth': outWidth,
          'outHeight': outHeight,
          'srcFps': srcFps,
          'outFps': outFps,
          'codec': codecName,
          'bitrateBps': bitrateBps,
          'keepAudio': keepAudio,
          'upscaleParamPath': upscaleParamPath ?? '',
          'upscaleBinPath': upscaleBinPath ?? '',
          'upscaleNativeScale': upscaleNativeScale,
          'rifeParamPath': rifeParamPath ?? '',
          'rifeBinPath': rifeBinPath ?? '',
          'demoireParamPath': demoireParamPath ?? '',
          'demoireBinPath': demoireBinPath ?? '',
          'tileSize': tileSize,
          'denoiseStrength': denoiseStrength,
          'sharpenStrength': sharpenStrength,
          'demoireStrength': demoireStrength,
          'deblockEnabled': deblockEnabled,
          'antiAliasEnabled': antiAliasEnabled,
          'trimStartSecs': ?trimStartSecs,
          'trimEndSecs': ?trimEndSecs,
          'gpuIndex': gpuIndex,
          'performanceMode': performanceMode,
          'rifeUhdMode': rifeUhdMode,
          'sceneChangeThreshold': sceneChangeThreshold,
        },
      );
      if (raw is! Map) {
        if (isCancelled?.call() == true) {
          throw StateError('任务已取消');
        }
        throw StateError('Android 硬件视频管线返回异常结果');
      }
      return AndroidVideoResult(
        outputPath: raw['outputPath']?.toString() ?? outputPath,
        framesOut: (raw['framesOut'] as num?)?.toInt() ?? 0,
        elapsedMs: (raw['elapsedMs'] as num?)?.toInt() ?? 0,
        usedVulkanAi: raw['usedVulkanAi'] == true,
        encoderLabel: raw['encoderLabel']?.toString() ?? 'Android MediaCodec',
      );
    } on PlatformException catch (e) {
      if (e.code == 'CANCELLED' || isCancelled?.call() == true) {
        throw StateError('任务已取消');
      }
      throw StateError(e.message ?? 'Android 视频硬件处理失败 (${e.code})');
    } finally {
      cancelPoller?.cancel();
      _progressListeners.remove(jobId);
    }
  }

  static Future<String> processImageDirect({
    required String srcPath,
    required String outputPath,
    required int targetScale,
    required String formatExt,
    int quality = 95,
    String? upscaleParamPath,
    String? upscaleBinPath,
    int upscaleNativeScale = 4,
    String? demoireParamPath,
    String? demoireBinPath,
    int gpuIndex = 0,
    int tileSize = 192,
    double denoiseStrength = 0.0,
    double sharpenStrength = 0.0,
    double demoireStrength = 0.0,
    bool deblockEnabled = false,
    bool antiAliasEnabled = false,
    bool Function()? isCancelled,
  }) async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('processImageDirect is Android-only');
    }
    final jobId = 'img_${DateTime.now().microsecondsSinceEpoch}';
    Timer? cancelPoller;
    if (isCancelled != null) {
      cancelPoller = Timer.periodic(const Duration(milliseconds: 200), (t) {
        if (isCancelled()) {
          t.cancel();
          unawaited(cancelVideoHardware(jobId));
        }
      });
    }
    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'processImageDirect',
        <String, dynamic>{
          'jobId': jobId,
          'srcPath': srcPath,
          'outputPath': outputPath,
          'targetScale': targetScale,
          'formatExt': formatExt,
          'quality': quality,
          'upscaleParamPath': upscaleParamPath ?? '',
          'upscaleBinPath': upscaleBinPath ?? '',
          'upscaleNativeScale': upscaleNativeScale,
          'demoireParamPath': demoireParamPath ?? '',
          'demoireBinPath': demoireBinPath ?? '',
          'gpuIndex': gpuIndex,
          'tileSize': tileSize,
          'denoiseStrength': denoiseStrength,
          'sharpenStrength': sharpenStrength,
          'demoireStrength': demoireStrength,
          'deblockEnabled': deblockEnabled,
          'antiAliasEnabled': antiAliasEnabled,
        },
      );
      if (raw is! Map) {
        if (isCancelled?.call() == true) {
          throw StateError('任务已取消');
        }
        throw StateError('Android 原生图片管线返回异常结果');
      }
      return raw['outputPath']?.toString() ?? outputPath;
    } on PlatformException catch (e) {
      if (e.code == 'CANCELLED' || isCancelled?.call() == true) {
        throw StateError('任务已取消');
      }
      throw StateError(e.message ?? 'Android 图片推理失败 (${e.code})');
    } finally {
      cancelPoller?.cancel();
    }
  }

  static Future<void> cancelVideoHardware(String jobId) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>(
        'cancelVideoHardware',
        <String, dynamic>{'jobId': jobId},
      );
    } catch (_) {}
  }

  /// Publishes a finished image or video into Android Gallery (`MediaStore`
  /// `Pictures/LuminaScale` or `Movies/LuminaScale`) so users can view/share it immediately.
  static Future<String?> saveToGallery(
    String filePath, {
    required bool isVideo,
  }) async {
    if (!Platform.isAndroid || filePath.isEmpty) return null;
    try {
      return await _channel.invokeMethod<String>(
        'saveToGallery',
        <String, dynamic>{'path': filePath, 'isVideo': isVideo},
      );
    } catch (_) {
      return null;
    }
  }

  static Future<bool> openOrShareFile(String filePath) async {
    if (!Platform.isAndroid || filePath.isEmpty) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'shareFile',
            <String, dynamic>{'path': filePath},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> openExternalUrl(String url) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'openExternalUrl',
            <String, dynamic>{'url': url},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> startForegroundTask({
    required String title,
    required String detail,
    int progress = 0,
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'startForegroundService',
            <String, dynamic>{
              'title': title,
              'detail': detail,
              'progress': progress.clamp(0, 100),
            },
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> updateForegroundTask({
    required String title,
    required String detail,
    int progress = 0,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>(
        'updateForegroundService',
        <String, dynamic>{
          'title': title,
          'detail': detail,
          'progress': progress.clamp(0, 100),
        },
      );
    } catch (_) {}
  }

  static Future<void> stopForegroundTask() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('stopForegroundService');
    } catch (_) {}
  }

  /// Unpacks bundled offline starter models from APK `assets/starter_models`
  /// into writable `filesDir/models_cache` (idempotent, atomic).
  static Future<int> seedStarterModels() async {
    if (!Platform.isAndroid) return 0;
    try {
      return (await _channel.invokeMethod<num>('seedStarterModels'))?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static Future<bool> setKeepScreenOn(bool enabled) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'setKeepScreenOn',
            <String, dynamic>{'enabled': enabled},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> requestBatteryOptimization() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('requestBatteryOptimization') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> requestNotificationPermission() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('requestNotificationPermission') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> requestLegacyStoragePermission() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('requestLegacyStoragePermission') ??
          true;
    } catch (_) {
      return true;
    }
  }

  static Future<int> getCacheSizeBytes() async {
    if (!Platform.isAndroid) return 0;
    try {
      return (await _channel.invokeMethod<num>('getCacheSizeBytes'))?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static Future<int> clearTempCache() async {
    if (!Platform.isAndroid) return 0;
    try {
      return (await _channel.invokeMethod<num>('clearTempCache'))?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static Future<Map<String, dynamic>?> getDeviceMemoryInfo() async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _channel.invokeMethod<dynamic>('getDeviceMemoryInfo');
      if (raw is Map) return Map<String, dynamic>.from(raw);
    } catch (_) {}
    return null;
  }

  static Future<bool> shareText(String text, {String title = 'LuminaScale 日志'}) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'shareText',
            <String, dynamic>{'text': text, 'title': title},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<String?> exportLogFile(
    String content, {
    String fileName = 'luminascale_log.txt',
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>(
        'exportLogFile',
        <String, dynamic>{'content': content, 'fileName': fileName},
      );
    } catch (_) {
      return null;
    }
  }
}
