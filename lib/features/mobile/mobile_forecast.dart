import 'dart:math' as math;

import '../../core/models/media_models.dart';
import '../../core/theme/lumina_theme.dart';

/// Storage / memory risk level for an Android mobile batch before execution.
/// Priority order (highest first):
/// 1. [insufficient] — Exceeds available device storage -> HARD RED BLOCK (cannot proceed).
/// 2. [memoryWarning] / [lowSpace] / [largeFile] — Soft warnings -> User may insist at own risk.
enum MobileStorageRisk {
  safe,
  largeFile,
  lowSpace,
  memoryWarning,
  insufficient,
}

/// Per-item output size, memory safety, and processing time forecast.
class MobileItemForecast {
  const MobileItemForecast({
    required this.taskId,
    required this.estimatedOutputBytes,
    required this.estimatedSeconds,
    required this.exceedsMemoryLimit,
    required this.isLargeSingleImage,
    required this.isOverOneGigabyte,
  });

  final String taskId;
  final int estimatedOutputBytes;
  final double estimatedSeconds;
  final bool exceedsMemoryLimit;
  final bool isLargeSingleImage;
  final bool isOverOneGigabyte;
}

/// Whole-queue storage awareness, large-file alerting, and ETA forecast.
class MobileBatchForecast {
  const MobileBatchForecast({
    required this.items,
    required this.activeItemCount,
    required this.totalOutputBytes,
    required this.requiredSpaceBytes,
    required this.availableDiskBytes,
    required this.totalEstimatedSeconds,
    required this.risk,
    required this.advisory,
    required this.hasLargeSingleImage,
    required this.isOverOneGigabyte,
    required this.memoryBlockedFileName,
  });

  final Map<String, MobileItemForecast> items;
  final int activeItemCount;
  final int totalOutputBytes;
  final int requiredSpaceBytes;
  final int availableDiskBytes; // -1 when unavailable
  final double totalEstimatedSeconds;
  final MobileStorageRisk risk;
  final String advisory;
  final bool hasLargeSingleImage;
  final bool isOverOneGigabyte;
  final String? memoryBlockedFileName;

  /// Only exceeding available device storage is a hard non-overridable block (#1 priority).
  bool get blocksRun => risk == MobileStorageRisk.insufficient;

  /// All other warnings (high memory, >1GB, >40MB lossless image, low space) allow
  /// the user to insist and proceed at their own risk.
  bool get needsConfirmation =>
      !blocksRun &&
      (risk == MobileStorageRisk.memoryWarning ||
          risk == MobileStorageRisk.largeFile ||
          risk == MobileStorageRisk.lowSpace ||
          isOverOneGigabyte ||
          hasLargeSingleImage);

  double get diskUsageRatio {
    if (availableDiskBytes <= 0 || requiredSpaceBytes <= 0) return 0.0;
    return (requiredSpaceBytes / availableDiskBytes).clamp(0.0, 1.0);
  }
}

/// Lightweight on-device throughput calibrator (EMA per media kind & backend).
/// Learns the real speed of the current phone SoC after the first finished task
/// so subsequent pre-run ETA predictions become increasingly accurate.
class MobileEtaCalibrator {
  MobileEtaCalibrator._();
  static final MobileEtaCalibrator instance = MobileEtaCalibrator._();

  final Map<String, double> _multipliers = <String, double>{};
  final Map<String, int> _sampleCounts = <String, int>{};

  String _bucketKey({required bool isVideo, required bool isGpu}) =>
      '${isVideo ? 'v' : 'i'}_${isGpu ? 'g' : 'c'}';

  double multiplierFor({required bool isVideo, required bool isGpu}) =>
      _multipliers[_bucketKey(isVideo: isVideo, isGpu: isGpu)] ?? 1.0;

  int sampleCountFor({required bool isVideo, required bool isGpu}) =>
      _sampleCounts[_bucketKey(isVideo: isVideo, isGpu: isGpu)] ?? 0;

  void recordSample({
    required bool isVideo,
    required bool isGpu,
    required double baselineSeconds,
    required double actualSeconds,
  }) {
    if (baselineSeconds < 0.2 || actualSeconds < 0.1) return;
    final key = _bucketKey(isVideo: isVideo, isGpu: isGpu);
    final observed = (actualSeconds / baselineSeconds).clamp(0.18, 6.0);
    final prev = _multipliers[key];
    // Faster convergence on first 2 runs, smooth EMA afterwards.
    final alpha = prev == null ? 0.65 : 0.35;
    _multipliers[key] =
        prev == null ? (1.0 * (1.0 - alpha) + observed * alpha) : (prev * (1.0 - alpha) + observed * alpha);
    _sampleCounts[key] = (_sampleCounts[key] ?? 0) + 1;
  }

  void resetForTest() {
    _multipliers.clear();
    _sampleCounts.clear();
  }
}

/// Pure-Dart Android storage, memory, output-size, and dual-stage ETA engine.
class MobileForecastEngine {
  static const int kOneGiB = 1024 * 1024 * 1024;
  static const int kLargeSingleImageBytes = 40 * 1024 * 1024; // 40 MiB
  static const int kMaxMobileRgbaBytes = 256 * 1024 * 1024; // Matches MediaCodecBridge.kt
  static const int kMobilePeakRam64Bytes = 620 * 1024 * 1024; // Matches MediaCodecBridge.kt
  static const double kLowSpaceWarnRatio = 0.85;

  /// Human-readable Chinese duration string for ETA badges.
  static String formatDuration(double seconds, {bool prefixApprox = true}) {
    if (!seconds.isFinite || seconds <= 0) return '< 1 秒';
    final prefix = prefixApprox ? '约 ' : '';
    if (seconds < 1.0) return '< 1 秒';
    final total = seconds.round();
    if (total < 60) return '$prefix$total 秒';
    final mins = total ~/ 60;
    final remSecs = total % 60;
    if (mins < 60) {
      if (remSecs == 0) return '$prefix$mins 分钟';
      return '$prefix$mins 分 $remSecs 秒';
    }
    final hours = mins ~/ 60;
    final remMins = mins % 60;
    if (remMins == 0) return '$prefix$hours 小时';
    return '$prefix$hours 小时 $remMins 分';
  }

  /// Estimates output file bytes for a single Android image or trimmed video.
  static int estimateOutputBytes(
    MediaSpec media,
    EnhancementSettings cfg, {
    String videoContainerExt = 'mp4',
  }) {
    final s = cfg.upscaleFactor.value.clamp(1, 4);
    final dstW = math.max(1, media.width * s);
    final dstH = math.max(1, media.height * s);

    if (media.kind == MediaKind.image) {
      final srcPixels = math.max(1, media.width * media.height);
      final srcBpp = media.fileSizeBytes > 0
          ? media.fileSizeBytes / srcPixels
          : 0.45;
      final q = cfg.imageQuality.clamp(60, 100);
      final fmt = cfg.effectiveImageFormat;
      if (fmt == ImageFormatOut.bmp) {
        final stride = ((dstW * 3 + 3) ~/ 4) * 4;
        return 54 + stride * dstH;
      }
      if (fmt == ImageFormatOut.tiff) {
        // Android baseline RGB TIFF (3 bytes/pixel + minimal IFD header).
        return dstW * dstH * 3 + 4096;
      }
      final baseBpp = switch (fmt) {
        ImageFormatOut.png => 1.45,
        ImageFormatOut.jpg => 0.24 * math.pow(2.0, (q - 92) / 12.0),
        ImageFormatOut.webp => q >= 100
            ? 1.15 // Android API 30+ WEBP_LOSSLESS
            : 0.16 * math.pow(2.0, (q - 90) / 12.0),
        _ => 1.45,
      };
      final refBpp = switch (media.containerFormat.toLowerCase()) {
        'jpeg' || 'jpg' => 0.24,
        'webp' => 0.16,
        'bmp' => 3.0,
        _ => 1.45,
      };
      final entropy = math.pow(srcBpp / refBpp, 0.25).clamp(0.65, 1.35);
      return math.max(4096, (dstW * dstH * baseBpp * entropy).ceil());
    }

    // Video output estimation (honors active preview5s / custom trim range).
    final rawDur = (media.durationSecs ?? 15.0).clamp(0.2, 86400.0);
    final effDur = cfg.effectiveVideoDuration(rawDur).clamp(0.2, rawDur);
    final srcFps = (media.fps ?? 30.0).clamp(1.0, 240.0);
    final outFps = cfg.outputFps(srcFps).clamp(1.0, 240.0);

    final double videoBps;
    if (cfg.videoKbps > 0) {
      videoBps = cfg.videoKbps * 1000.0;
    } else {
      final evenW = (dstW ~/ 2) * 2;
      final evenH = (dstH ~/ 2) * 2;
      videoBps = math
          .max(4000000.0, evenW * evenH * outFps * 0.14)
          .clamp(4000000.0, 80000000.0);
    }

    // Container / codec overhead adjustment (WebM VP9 slightly more compact).
    final containerFactor = videoContainerExt.toLowerCase() == 'webm' ? 0.88 : 1.03;
    final audioBps = cfg.keepAudio && media.audioCodec != null
        ? (media.audioBitrateBps ?? 128000).toDouble()
        : 0.0;
    final totalBytes = ((videoBps + audioBps) * effDur * containerFactor / 8.0).ceil();
    return math.max(32 * 1024, totalBytes);
  }

  /// Checks whether a single image exceeds Android's native DirectBuffer RAM guardrails.
  static bool exceedsImageMemoryLimit(MediaSpec media, EnhancementSettings cfg) {
    if (media.kind != MediaKind.image) return false;
    final s = cfg.upscaleFactor.value.clamp(1, 4);
    final dstW = media.width * s;
    final dstH = media.height * s;
    if (dstW <= 0 || dstH <= 0 || dstW > 32768 || dstH > 32768) return true;
    final srcRgba = media.width * media.height * 4;
    final dstRgba = dstW * dstH * 4;
    if (dstRgba > kMaxMobileRgbaBytes) return true;
    final hasPost = cfg.denoiseStrength > 0.001 ||
        cfg.sharpenStrength > 0.001 ||
        cfg.demoireStrength > 0.001 ||
        cfg.deblockEnabled ||
        cfg.antiAliasEnabled;
    final estPeak = srcRgba +
        dstRgba +
        (media.width * media.height * 3) +
        (dstW * dstH * 3) +
        (hasPost ? dstRgba : 0);
    return estPeak > kMobilePeakRam64Bytes;
  }

  /// Relative compute weight of an upscaler model on mobile Vulkan/CPU.
  static double _upscaleModelWeight(String modelId) {
    final id = modelId.toLowerCase();
    if (id.contains('animevideov3') ||
        id.contains('lite') ||
        id.contains('general-wdn')) {
      return 1.0;
    }
    if (id.contains('realcugan') || id.contains('waifu2x')) {
      return 1.6;
    }
    if (id.contains('realplksr')) {
      return 1.9;
    }
    if (id.contains('anime')) {
      return 2.2;
    }
    return 3.3; // Heavy 23-block RRDBNet (Real-ESRGAN x4+, UltraSharp, Remacri, etc.)
  }

  /// Uncalibrated baseline seconds for a single item (used for both ETA & self-calibration).
  static double estimateBaselineSeconds(
    MediaSpec media,
    EnhancementSettings cfg, {
    required bool isGpu,
    required String performanceMode,
    int rifeUhdMode = -1,
  }) {
    final backendMul = isGpu ? 1.0 : 5.2;
    final perfMul = switch (performanceMode) {
      'full' => 0.82,
      'conservative' => 1.38,
      _ => 1.0,
    };
    final s = cfg.upscaleFactor.value.clamp(1, 4);
    final dstMp = (media.width * s * media.height * s) / 1e6;

    if (media.kind == MediaKind.image) {
      final modelW = s > 1 ? _upscaleModelWeight(cfg.upscaleModelId) : 0.25;
      // 4x native models doing 2x/3x still run 4x tile inference; per-tile Lanczos3 avoids RAM spike.
      final nativeScaleFactor = (s > 1 && !cfg.upscaleModelId.contains('animevideov3') && !cfg.upscaleModelId.contains('realcugan'))
          ? (4.0 / s).clamp(1.0, 2.0)
          : 1.0;
      const mobileGpuMpPerSec = 1.85;
      final computeSec =
          (dstMp * modelW * nativeScaleFactor / mobileGpuMpPerSec) *
          backendMul *
          perfMul;
      final ioOverhead = 0.35 + (dstMp * 0.045);
      return (computeSec + ioOverhead).clamp(0.5, 3600.0);
    }

    // Video estimation (accounts for trim, SR, RIFE optical flow, and 3-stage pipeline overlap).
    final rawDur = (media.durationSecs ?? 15.0).clamp(0.2, 86400.0);
    final effDur = cfg.effectiveVideoDuration(rawDur).clamp(0.2, rawDur);
    final srcFps = (media.fps ?? 30.0).clamp(1.0, 240.0);
    final outFps = cfg.outputFps(srcFps).clamp(1.0, 240.0);
    final srcFrames = math.max(1.0, effDur * srcFps);
    final outFrames = math.max(srcFrames, effDur * outFps);

    double totalSec = 0.6; // Codec init + muxer overhead
    if (s > 1) {
      final modelW = _upscaleModelWeight(cfg.upscaleModelId);
      const videoSrMpPerSec = 3.2;
      totalSec += (srcFrames * dstMp * modelW / videoSrMpPerSec) * backendMul * perfMul;
    }

    final needsRife = outFps > srcFps * 1.005;
    if (needsRife) {
      final interpFrames = math.max(1.0, outFrames - srcFrames);
      final rifeWeight = cfg.interpModelId.toLowerCase().contains('4.26') ||
              (cfg.interpModelId.toLowerCase().contains('4.25') &&
                  !cfg.interpModelId.toLowerCase().contains('lite'))
          ? 1.35
          : 0.9;
      final uhdFactor = (rifeUhdMode == 1 || math.max(media.width * s, media.height * s) >= 1280)
          ? 0.72
          : 1.0;
      const rifeMpPerSec = 10.5;
      totalSec += (interpFrames * dstMp * rifeWeight * uhdFactor / rifeMpPerSec) *
          backendMul *
          perfMul;
    }

    if (s <= 1 && !needsRife) {
      // Pure hardware transcode / post-process pass
      totalSec += (outFrames * dstMp / 45.0) * perfMul;
    } else if (s > 1 && needsRife) {
      // 3-stage Decode || Vulkan || Encode overlap amortization
      totalSec *= 0.90;
    }

    return totalSec.clamp(0.8, 86400.0);
  }

  /// Stage-1 pre-run ETA (baseline × on-device self-calibrated EMA multiplier).
  static double estimateSeconds(
    MediaSpec media,
    EnhancementSettings cfg, {
    required bool isGpu,
    required String performanceMode,
    int rifeUhdMode = -1,
    MobileEtaCalibrator? calibrator,
  }) {
    final cal = calibrator ?? MobileEtaCalibrator.instance;
    final base = estimateBaselineSeconds(
      media,
      cfg,
      isGpu: isGpu,
      performanceMode: performanceMode,
      rifeUhdMode: rifeUhdMode,
    );
    final mult = cal.multiplierFor(
      isVideo: media.kind == MediaKind.video,
      isGpu: isGpu,
    );
    return (base * mult).clamp(0.5, 86400.0);
  }

  /// Stage-2 live dynamic remaining ETA while a task is actively running.
  static double computeLiveRemainingSeconds({
    required QueueTaskItem task,
    required double preRunEstimatedSeconds,
    required double elapsedSeconds,
  }) {
    // 1. Best signal: real hardware video pipeline frame counter + live fps.
    if (task.media.kind == MediaKind.video &&
        task.currentFps > 0.1 &&
        task.totalFrames > 0 &&
        task.processedFrames > 0 &&
        task.processedFrames < task.totalFrames) {
      final remFrames = task.totalFrames - task.processedFrames;
      return (remFrames / task.currentFps).clamp(0.5, 86400.0);
    }

    // 2. Smooth progress-ratio extrapolation once meaningful progress is observed.
    if (task.progress >= 0.06 && task.progress < 0.99 && elapsedSeconds >= 0.8) {
      final estTotal = elapsedSeconds / task.progress;
      return (estTotal - elapsedSeconds).clamp(0.5, 86400.0);
    }

    // 3. Fallback during single-image JNI inference or early video warm-up.
    final rem = preRunEstimatedSeconds - elapsedSeconds;
    if (rem >= 1.0) return rem;
    // If slightly past initial estimate, avoid showing "0s" while still working.
    return math.max(1.0, preRunEstimatedSeconds * 0.15);
  }

  /// Computes complete batch forecast (storage, >1GB alert, memory check, total ETA).
  static MobileBatchForecast estimateBatch({
    required List<QueueTaskItem> queue,
    required EnhancementSettings Function(QueueTaskItem item) buildSettings,
    required int availableDiskBytes,
    required bool isGpu,
    required String performanceMode,
    int rifeUhdMode = -1,
    String videoContainerExt = 'mp4',
    MobileEtaCalibrator? calibrator,
  }) {
    if (queue.isEmpty) {
      return MobileBatchForecast(
        items: const {},
        activeItemCount: 0,
        totalOutputBytes: 0,
        requiredSpaceBytes: 0,
        availableDiskBytes: availableDiskBytes,
        totalEstimatedSeconds: 0,
        risk: MobileStorageRisk.safe,
        advisory: '',
        hasLargeSingleImage: false,
        isOverOneGigabyte: false,
        memoryBlockedFileName: null,
      );
    }

    final pending = queue.where((t) => t.status != JobStatus.completed).toList();
    // If every item is completed, preview the cost of "re-run all".
    final activeItems = pending.isNotEmpty ? pending : queue;

    final itemMap = <String, MobileItemForecast>{};
    int totalOut = 0;
    int maxSingleOut = 0;
    double totalSecs = 0.0;
    bool hasLargeImg = false;
    bool over1Gb = false;
    String? memBlockedName;

    for (final item in queue) {
      final cfg = buildSettings(item);
      final estBytes = estimateOutputBytes(
        item.media,
        cfg,
        videoContainerExt: videoContainerExt,
      );
      final estSecs = estimateSeconds(
        item.media,
        cfg,
        isGpu: isGpu,
        performanceMode: performanceMode,
        rifeUhdMode: rifeUhdMode,
        calibrator: calibrator,
      );
      final memBlocked = exceedsImageMemoryLimit(item.media, cfg);
      final isLargeImg =
          item.media.kind == MediaKind.image && estBytes >= kLargeSingleImageBytes;
      final isItemOver1Gb = estBytes >= kOneGiB;

      itemMap[item.id] = MobileItemForecast(
        taskId: item.id,
        estimatedOutputBytes: estBytes,
        estimatedSeconds: estSecs,
        exceedsMemoryLimit: memBlocked,
        isLargeSingleImage: isLargeImg,
        isOverOneGigabyte: isItemOver1Gb,
      );

      if (activeItems.any((a) => a.id == item.id)) {
        totalOut += estBytes;
        if (estBytes > maxSingleOut) maxSingleOut = estBytes;
        totalSecs += estSecs;
        if (isLargeImg) hasLargeImg = true;
        if (isItemOver1Gb) over1Gb = true;
        if (memBlocked && memBlockedName == null) {
          memBlockedName = item.media.fileName;
        }
      }
    }

    if (totalOut >= kOneGiB) over1Gb = true;

    // Android publishes finished files into MediaStore (app output + gallery copy),
    // so peak storage needs ~totalOut + maxSingleOut + 15% safety headroom.
    final rawRequired = totalOut + maxSingleOut;
    final requiredSpace =
        math.max(16 * 1024 * 1024, (rawRequired * 1.15).ceil());

    final bool hasVideo = activeItems.any((e) => e.media.kind == MediaKind.video);
    final MobileStorageRisk risk;
    final String advisory;

    // PRIORITY #1 (HIGHEST): Exceeding available device storage (single file or batch)
    // ALWAYS triggers a hard red warning & strictly forbids generation.
    final bool exceedsStorage = availableDiskBytes >= 0 &&
        (totalOut > availableDiskBytes || requiredSpace > availableDiskBytes);

    if (exceedsStorage) {
      risk = MobileStorageRisk.insufficient;
      if (maxSingleOut > availableDiskBytes) {
        advisory =
            '禁止生成：单个文件预估生成大小（${formatBytes(maxSingleOut)}）已超出现有可用存储空间（${formatBytes(availableDiskBytes)}），请清理手机存储或降低输出规格';
      } else {
        advisory =
            '禁止生成：当前队列预估所需空间（约 ${formatBytes(requiredSpace)}，含成品 ${formatBytes(totalOut)} 与相册写入余量）已超出现有可用存储空间（${formatBytes(availableDiskBytes)}），请清理存储或减少批量数量';
      }
    } else if (memBlockedName != null) {
      risk = MobileStorageRisk.memoryWarning;
      advisory =
          '「$memBlockedName」目标分辨率超出移动端 256 MiB 推荐内存上限，建议调低倍率（如 2×）；如执意继续可能触发闪退或原生上限保护';
    } else if (availableDiskBytes > 0 &&
        (requiredSpace / availableDiskBytes) >= kLowSpaceWarnRatio) {
      risk = MobileStorageRisk.lowSpace;
      advisory =
          '本次导出将占用大部分剩余存储（需约 ${formatBytes(requiredSpace)} / 剩余 ${formatBytes(availableDiskBytes)}），建议释放空间或改用高压缩格式';
    } else if (over1Gb) {
      risk = MobileStorageRisk.largeFile;
      advisory = hasVideo
          ? '预估成品约 ${formatBytes(totalOut)}（超过 1 GB），建议改用 H.265 / 降低导出质量，或先用「前 5 秒试跑」确认效果'
          : '预估图片产出约 ${formatBytes(totalOut)}（超过 1 GB），建议改用 WebP / JPG 格式可缩小 80%+ 体积';
    } else if (hasLargeImg) {
      risk = MobileStorageRisk.largeFile;
      advisory =
          '检测到超大单张图片输出（预计超 40 MB），无损 PNG/BMP/TIFF 占用较大，如无需无损可改选 WebP / JPG';
    } else {
      risk = MobileStorageRisk.safe;
      advisory = '';
    }

    return MobileBatchForecast(
      items: itemMap,
      activeItemCount: activeItems.length,
      totalOutputBytes: totalOut,
      requiredSpaceBytes: requiredSpace,
      availableDiskBytes: availableDiskBytes,
      totalEstimatedSeconds: totalSecs,
      risk: risk,
      advisory: advisory,
      hasLargeSingleImage: hasLargeImg,
      isOverOneGigabyte: over1Gb,
      memoryBlockedFileName: memBlockedName,
    );
  }
}
