enum MediaKind { image, video }

const imageExtensions = {
  'png','jpg','jpeg','jpe','jfif','webp','bmp','tiff','tif','avif','heic','heif',
  'jxl','jp2','j2k','tga','dds','psd','exr','hdr','qoi','ppm','pgm','pbm','pam','ico',
};
const videoExtensions = {
  'mp4','mkv','mov','webm','avi','m4v','flv','ts','m2ts','mts','m2t','mpg','mpeg',
  'm2v','vob','wmv','asf','3gp','3g2','ogv','mxf','f4v','rm','rmvb','divx','dv',
  'gif','apng',
};

bool needsImagePreview(String path) {
  final ext=path.split('.').last.toLowerCase();
  return imageExtensions.contains(ext) &&
      !const {'png','jpg','jpeg','jpe','jfif','webp','bmp'}.contains(ext);
}

const mediaExtensions = {...imageExtensions, ...videoExtensions};

enum ScaleFactor {
  x1(1, '1x'),
  x2(2, '2x'),
  x3(3, '3x'),
  x4(4, '4x'),
  // Higher factors are for temporal interpolation only.
  x5(5, '5x'),
  x6(6, '6x'),
  x8(8, '8x');

  const ScaleFactor(this.value, this.label);
  final int value;
  final String label;
}

enum VideoCodec {
  h264('H.264'),
  h265('H.265 (HEVC)'),
  av1('AV1');

  const VideoCodec(this.label);
  final String label;
}

enum ImageFormatOut {
  png('PNG'),
  jpg('JPG'),
  webp('WebP'),
  tiff('TIFF'),
  bmp('BMP');

  bool get compatible => this == png || this == jpg;
  bool get lossless => this == png || this == tiff || this == bmp;

  const ImageFormatOut(this.label);
  final String label;
}

enum ContentPreset {
  photo('实拍照片/视频'),
  anime('二次元/动漫'),
  anime4k('Anime4K 极速'),
  auto('智能识别');

  const ContentPreset(this.label);
  final String label;
}

enum PerformancePriority {
  quality('质量', '满血旗舰 · 不计显存与耗时'),
  balanced('平衡', '画质与效率均衡 · 日常推荐'),
  speed('速度', '高细节轻量 · 低显存极速');

  const PerformancePriority(this.label, this.subtitle);
  final String label;
  final String subtitle;
}

enum DedupMode {
  off('关闭'),
  smart('智能检测'),
  animeOnesTwos('动漫一拍二'),
  animeThrees('动漫一拍三');

  const DedupMode(this.label);
  final String label;
}

enum PipelineMode { zeroTempStreaming, chunkedResumable }

enum StorageRiskLevel { safe, warning, insufficient }

enum JobStatus { pending, running, paused, completed, failed, cancelled }

class MediaSpec {
  const MediaSpec({
    required this.path,
    required this.fileName,
    required this.kind,
    required this.fileSizeBytes,
    required this.containerFormat,
    required this.width,
    required this.height,
    required this.megapixels,
    this.bitDepth = 8,
    this.hasAlpha = false,
    this.colorSpace,
    this.colorTransfer,
    this.colorPrimaries,
    this.colorRange,
    this.masteringDisplay,
    this.contentLightLevel,
    this.videoCodec,
    this.audioCodec,
    this.totalBitrateBps,
    this.videoBitrateBps,
    this.audioBitrateBps,
    this.fps,
    this.isVfr = false,
    this.durationSecs,
    this.frameCount,
  });

  final String path;
  final String fileName;
  final MediaKind kind;
  final int fileSizeBytes;
  final String containerFormat;
  final int width;
  final int height;
  final double megapixels;
  final int bitDepth;
  final bool hasAlpha;
  final String? colorSpace;
  final String? colorTransfer;
  final String? colorPrimaries;
  final String? colorRange;
  final String? masteringDisplay;
  final String? contentLightLevel;
  final String? videoCodec;
  final String? audioCodec;
  final int? totalBitrateBps;
  final int? videoBitrateBps;
  final int? audioBitrateBps;
  final double? fps;
  final bool isVfr;
  final double? durationSecs;
  final int? frameCount;

  bool get isHdr =>
      colorTransfer == 'smpte2084' || colorTransfer == 'arib-std-b67';
  bool get is10Bit => bitDepth >= 10 || isHdr;
  String get effectiveColorSpace {
    final cs = (colorSpace ?? '').toLowerCase();
    final cp = (colorPrimaries ?? '').toLowerCase();
    if (isHdr || cs.contains('2020') || cp.contains('2020')) return 'bt2020nc';
    if (cs.contains('709') || cp.contains('709') || width >= 1280 || height >= 720) {
      return 'bt709';
    }
    return 'smpte170m';
  }
  int get colorMatrixCode => switch (effectiveColorSpace) {
    'bt2020nc' => 2,
    'bt709' => 1,
    _ => 0,
  };
}

class DetailTuning {
  const DetailTuning({this.ai = .75, this.texture = .60, this.clarity = 0,
    this.unsharp = 0, this.detail = 0, this.edge = 0});

  final double ai, texture, clarity, unsharp, detail, edge;
  bool get hasPost => clarity + unsharp + detail + edge > .001;
  DetailTuning get base => DetailTuning(ai: ai, texture: texture);
  DetailTuning copyWith({double? ai, double? texture, double? clarity,
      double? unsharp, double? detail, double? edge}) => DetailTuning(
    ai: ai ?? this.ai, texture: texture ?? this.texture,
    clarity: clarity ?? this.clarity, unsharp: unsharp ?? this.unsharp,
    detail: detail ?? this.detail, edge: edge ?? this.edge,
  );
}

class EnhancementSettings {
  const EnhancementSettings({
    this.preset = ContentPreset.photo,
    this.performancePriority = PerformancePriority.balanced,
    this.upscaleFactor = ScaleFactor.x2,
    this.interpFactor = ScaleFactor.x1,
    this.targetFps,
    this.onlyRaiseFps = false,
    this.compatibilityMode = false,
    this.upscaleModelId = 'span-x2-fp16',
    this.blendModelId = '',
    this.blendAlpha = 0.30,
    this.imageTtaMode = 0,
    this.faceRestoreEnabled = false,
    this.faceRestoreStrength = 0.72,
    this.faceFidelityW = 0.60,
    this.faceTtaEnabled = false,
    this.faceGrainMatch = 0.35,
    this.oldPhotoRestoreEnabled = false,
    this.oldPhotoScratchStrength = 0.70,
    this.oldPhotoToneStrength = 0.55,
    this.interpModelId = 'rife-v4.26',
    this.rifeEnsemble = false,
    this.temporalStabilize = false,
    this.output10Bit = false,
    this.chunkedResumeEnabled = true,
    this.chunkDurationSec = 60,
    this.dedupMode = DedupMode.off,
    this.sceneChangeThreshold = 0.32,
    this.imageFormat = ImageFormatOut.png,
    this.imageQuality = 92,
    this.videoCodec = VideoCodec.h265,
    this.videoCrf = 18,
    this.tuning = const DetailTuning(),
    this.videoKbps = 0,
    this.useMkv = false,
    this.useMov = false,
    this.adaptiveTexture = true,
    this.keepAudio = true,
    this.denoiseStrength = 0.0,
    this.sharpenStrength = 0.15,
    this.demoireStrength = 0.0,
    this.aiDemoireModelId = '',
    this.heterogeneousPipeline = true,
    this.deblockEnabled = false,
    this.antiAliasEnabled = false,
    this.trimStartSec,
    this.trimEndSec,
    this.outputDir = '',
  });

  final ContentPreset preset;
  final PerformancePriority performancePriority;
  final ScaleFactor upscaleFactor;
  final ScaleFactor interpFactor;
  final int? targetFps;
  final bool onlyRaiseFps;
  final bool compatibilityMode;
  final String upscaleModelId;
  final String blendModelId;
  final double blendAlpha;
  final int imageTtaMode;
  final bool faceRestoreEnabled;
  final double faceRestoreStrength;
  final double faceFidelityW;
  final bool faceTtaEnabled;
  final double faceGrainMatch;
  final bool oldPhotoRestoreEnabled;
  final double oldPhotoScratchStrength;
  final double oldPhotoToneStrength;
  final String interpModelId;
  final bool rifeEnsemble;
  final bool temporalStabilize;
  final bool output10Bit;
  final bool chunkedResumeEnabled;
  final int chunkDurationSec;
  final DedupMode dedupMode;
  final double sceneChangeThreshold;
  final ImageFormatOut imageFormat;
  final int imageQuality;
  final VideoCodec videoCodec;
  final int videoCrf;
  final DetailTuning tuning;
  final int videoKbps;
  final bool useMkv;
  final bool useMov;
  String get videoExtension => compatibilityMode ? 'mp4' :
      useMkv ? 'mkv' : useMov && videoCodec != VideoCodec.av1 ? 'mov' : 'mp4';
  final bool adaptiveTexture;
  final bool keepAudio;
  final double denoiseStrength;
  final double sharpenStrength;
  final double demoireStrength;
  final String aiDemoireModelId;
  final bool heterogeneousPipeline;
  final bool deblockEnabled;
  final bool antiAliasEnabled;
  /// Optional In/Out clip trim bounds in seconds for video upscaling.
  final double? trimStartSec;
  final double? trimEndSec;
  final String outputDir;

  bool hasActiveVideoTrim(double? durationSecs) {
    final total = durationSecs ?? 0.0;
    if (total <= 0.3) return false;
    final s = (trimStartSec ?? 0.0).clamp(0.0, total);
    final e = (trimEndSec ?? total).clamp(0.0, total);
    return (s > 0.05 || e < total - 0.05) && (e - s >= 0.15);
  }

  double effectiveVideoDuration(double durationSecs) {
    if (!hasActiveVideoTrim(durationSecs)) return durationSecs;
    final s = (trimStartSec ?? 0.0).clamp(0.0, durationSecs);
    final e = (trimEndSec ?? durationSecs).clamp(s + 0.1, durationSecs);
    return e - s;
  }

  int? activeTargetFps(double source) =>
      onlyRaiseFps && (targetFps ?? 0) <= source ? null : targetFps;
  double outputFps(double source) => targetFps == null
      ? source * interpFactor.value
      : activeTargetFps(source)?.toDouble() ?? source;
  bool needsRife(double source) => outputFps(source) > source + 0.25;
  String get interpolationLabel =>
      targetFps == null ? interpFactor.label : '$targetFps fps';
  ImageFormatOut get effectiveImageFormat =>
      compatibilityMode && !imageFormat.compatible
          ? ImageFormatOut.png
          : imageFormat;
  VideoCodec get effectiveVideoCodec =>
      compatibilityMode ? VideoCodec.h264 : videoCodec;

  EnhancementSettings copyWith({
    ContentPreset? preset,
    PerformancePriority? performancePriority,
    ScaleFactor? upscaleFactor,
    ScaleFactor? interpFactor,
    int? targetFps,
    bool clearTargetFps = false,
    bool? onlyRaiseFps,
    bool? compatibilityMode,
    String? upscaleModelId,
    String? blendModelId,
    double? blendAlpha,
    int? imageTtaMode,
    bool? faceRestoreEnabled,
    double? faceRestoreStrength,
    double? faceFidelityW,
    bool? faceTtaEnabled,
    double? faceGrainMatch,
    bool? oldPhotoRestoreEnabled,
    double? oldPhotoScratchStrength,
    double? oldPhotoToneStrength,
    String? interpModelId,
    bool? rifeEnsemble,
    bool? temporalStabilize,
    bool? output10Bit,
    bool? chunkedResumeEnabled,
    int? chunkDurationSec,
    DedupMode? dedupMode,
    double? sceneChangeThreshold,
    ImageFormatOut? imageFormat,
    int? imageQuality,
    VideoCodec? videoCodec,
    int? videoCrf,
    DetailTuning? tuning,
    int? videoKbps,
    bool? useMkv,
    bool? useMov,
    bool? adaptiveTexture,
    bool? keepAudio,
    double? denoiseStrength,
    double? sharpenStrength,
    double? demoireStrength,
    String? aiDemoireModelId,
    bool? heterogeneousPipeline,
    bool? deblockEnabled,
    bool? antiAliasEnabled,
    double? trimStartSec,
    double? trimEndSec,
    bool clearTrim = false,
    String? outputDir,
  }) {
    return EnhancementSettings(
      preset: preset ?? this.preset,
      performancePriority: performancePriority ?? this.performancePriority,
      upscaleFactor: upscaleFactor ?? this.upscaleFactor,
      interpFactor: interpFactor ?? this.interpFactor,
      targetFps: clearTargetFps ? null : targetFps ?? this.targetFps,
      onlyRaiseFps: clearTargetFps ? false : onlyRaiseFps ?? this.onlyRaiseFps,
      compatibilityMode: compatibilityMode ?? this.compatibilityMode,
      upscaleModelId: upscaleModelId ?? this.upscaleModelId,
      blendModelId: blendModelId ?? this.blendModelId,
      blendAlpha: blendAlpha ?? this.blendAlpha,
      imageTtaMode: imageTtaMode ?? this.imageTtaMode,
      faceRestoreEnabled: faceRestoreEnabled ?? this.faceRestoreEnabled,
      faceRestoreStrength: faceRestoreStrength ?? this.faceRestoreStrength,
      faceFidelityW: faceFidelityW ?? this.faceFidelityW,
      faceTtaEnabled: faceTtaEnabled ?? this.faceTtaEnabled,
      faceGrainMatch: faceGrainMatch ?? this.faceGrainMatch,
      oldPhotoRestoreEnabled:
          oldPhotoRestoreEnabled ?? this.oldPhotoRestoreEnabled,
      oldPhotoScratchStrength:
          oldPhotoScratchStrength ?? this.oldPhotoScratchStrength,
      oldPhotoToneStrength: oldPhotoToneStrength ?? this.oldPhotoToneStrength,
      interpModelId: interpModelId ?? this.interpModelId,
      rifeEnsemble: rifeEnsemble ?? this.rifeEnsemble,
      temporalStabilize: temporalStabilize ?? this.temporalStabilize,
      output10Bit: output10Bit ?? this.output10Bit,
      chunkedResumeEnabled: chunkedResumeEnabled ?? this.chunkedResumeEnabled,
      chunkDurationSec: chunkDurationSec ?? this.chunkDurationSec,
      dedupMode: dedupMode ?? this.dedupMode,
      sceneChangeThreshold: sceneChangeThreshold ?? this.sceneChangeThreshold,
      imageFormat: imageFormat ?? this.imageFormat,
      imageQuality: imageQuality ?? this.imageQuality,
      videoCodec: videoCodec ?? this.videoCodec,
      videoCrf: videoCrf ?? this.videoCrf,
      tuning: tuning ?? this.tuning,
      videoKbps: videoKbps ?? this.videoKbps,
      useMkv: useMov == true ? false : useMkv ?? this.useMkv,
      useMov: useMkv == true ? false : useMov ?? this.useMov,
      adaptiveTexture: adaptiveTexture ?? this.adaptiveTexture,
      keepAudio: keepAudio ?? this.keepAudio,
      denoiseStrength: denoiseStrength ?? this.denoiseStrength,
      sharpenStrength: sharpenStrength ?? this.sharpenStrength,
      demoireStrength: demoireStrength ?? this.demoireStrength,
      aiDemoireModelId: aiDemoireModelId ?? this.aiDemoireModelId,
      heterogeneousPipeline: heterogeneousPipeline ?? this.heterogeneousPipeline,
      deblockEnabled: deblockEnabled ?? this.deblockEnabled,
      antiAliasEnabled: antiAliasEnabled ?? this.antiAliasEnabled,
      trimStartSec: clearTrim ? null : (trimStartSec ?? this.trimStartSec),
      trimEndSec: clearTrim ? null : (trimEndSec ?? this.trimEndSec),
      outputDir: outputDir ?? this.outputDir,
    );
  }

  /// Serializable user-preferred defaults & custom preset snapshot.
  Map<String, dynamic> toDefaultsJson() => <String, dynamic>{
        'preset': preset.name,
        'performancePriority': performancePriority.name,
        'upscaleFactor': upscaleFactor.name,
        'interpFactor': interpFactor.name,
        'targetFps': targetFps,
        'onlyRaiseFps': onlyRaiseFps,
        'imageFormat': imageFormat.name,
        'imageQuality': imageQuality,
        'videoCodec': videoCodec.name,
        'videoCrf': videoCrf,
        'useMkv': useMkv,
        'useMov': useMov,
        'output10Bit': output10Bit,
        'keepAudio': keepAudio,
        'chunkedResumeEnabled': chunkedResumeEnabled,
        'heterogeneousPipeline': heterogeneousPipeline,
        'imageTtaMode': imageTtaMode,
        'faceRestoreEnabled': faceRestoreEnabled,
        'oldPhotoRestoreEnabled': oldPhotoRestoreEnabled,
      };

  EnhancementSettings applyDefaultsJson(Map<String, dynamic> m) {
    T parseEnum<T extends Enum>(List<T> values, dynamic raw, T fallback) {
      if (raw is String) {
        for (final v in values) {
          if (v.name == raw) return v;
        }
      }
      return fallback;
    }

    final rawTargetFps = m['targetFps'];
    return copyWith(
      preset: parseEnum(ContentPreset.values, m['preset'], preset),
      performancePriority: parseEnum(
        PerformancePriority.values,
        m['performancePriority'],
        performancePriority,
      ),
      upscaleFactor:
          parseEnum(ScaleFactor.values, m['upscaleFactor'], upscaleFactor),
      interpFactor:
          parseEnum(ScaleFactor.values, m['interpFactor'], interpFactor),
      targetFps: rawTargetFps is num ? rawTargetFps.toInt() : null,
      clearTargetFps: m.containsKey('targetFps') && rawTargetFps == null,
      onlyRaiseFps: m['onlyRaiseFps'] is bool ? m['onlyRaiseFps'] as bool : null,
      imageFormat:
          parseEnum(ImageFormatOut.values, m['imageFormat'], imageFormat),
      imageQuality: (m['imageQuality'] as num?)?.toInt().clamp(60, 100),
      videoCodec: parseEnum(VideoCodec.values, m['videoCodec'], videoCodec),
      videoCrf: (m['videoCrf'] as num?)?.toInt().clamp(12, 32),
      useMkv: m['useMkv'] is bool ? m['useMkv'] as bool : null,
      useMov: m['useMov'] is bool ? m['useMov'] as bool : null,
      output10Bit: m['output10Bit'] is bool ? m['output10Bit'] as bool : null,
      keepAudio: m['keepAudio'] is bool ? m['keepAudio'] as bool : null,
      chunkedResumeEnabled: m['chunkedResumeEnabled'] is bool
          ? m['chunkedResumeEnabled'] as bool
          : null,
      heterogeneousPipeline: m['heterogeneousPipeline'] is bool
          ? m['heterogeneousPipeline'] as bool
          : null,
      imageTtaMode: (m['imageTtaMode'] as num?)?.toInt(),
      faceRestoreEnabled: m['faceRestoreEnabled'] is bool
          ? m['faceRestoreEnabled'] as bool
          : null,
      oldPhotoRestoreEnabled: m['oldPhotoRestoreEnabled'] is bool
          ? m['oldPhotoRestoreEnabled'] as bool
          : null,
    );
  }
}

class SingleEstimateView {
  const SingleEstimateView({
    required this.sourcePath,
    required this.targetWidth,
    required this.targetHeight,
    required this.targetMegapixels,
    required this.estimatedOutputBytes,
    required this.estimatedTempBytes,
    required this.pipelineMode,
    this.targetFps,
    this.estimatedBitrateBps,
  });

  final String sourcePath;
  final int targetWidth;
  final int targetHeight;
  final double targetMegapixels;
  final double? targetFps;
  final int estimatedOutputBytes;
  final int estimatedTempBytes;
  final PipelineMode pipelineMode;
  final int? estimatedBitrateBps;
}

class BatchStorageSummary {
  const BatchStorageSummary({
    required this.items,
    required this.totalInputBytes,
    required this.totalEstimatedOutputBytes,
    required this.peakTempBytes,
    required this.requiredBytesWithMargin,
    required this.availableDiskBytes,
    required this.usageRatio,
    required this.riskLevel,
    required this.advisoryMessage,
  });

  final List<SingleEstimateView> items;
  final int totalInputBytes;
  final int totalEstimatedOutputBytes;
  final int peakTempBytes;
  final int requiredBytesWithMargin;
  final int availableDiskBytes;
  final double usageRatio;
  final StorageRiskLevel riskLevel;
  final String advisoryMessage;
}

class TaskTelemetry {
  const TaskTelemetry({
    required this.progress,
    required this.instantFps,
    this.averageFps = 0.0,
    this.stage = '',
    this.processedFrames = 0,
    this.totalFrames = 0,
    this.outputFrames = 0,
    this.engineTag = '',
    this.completedChunks = 0,
    this.totalChunks = 1,
  });

  final double progress;
  final double instantFps;
  final double averageFps;
  final String stage;
  final int processedFrames;
  final int totalFrames;
  final int outputFrames;
  final String engineTag;
  final int completedChunks;
  final int totalChunks;
}

class QueueTaskItem {
  const QueueTaskItem({
    required this.id,
    required this.media,
    required this.status,
    this.progress = 0.0,
    this.currentFps = 0.0,
    this.averageFps = 0.0,
    this.activeStage = '',
    this.processedFrames = 0,
    this.totalFrames = 0,
    this.outputFrames = 0,
    this.engineTag = '',
    this.etaSeconds,
    this.completedChunks = 0,
    this.totalChunks = 1,
    this.outputPath,
    this.errorMessage,
    this.settingsOverride,
  });

  final String id;
  final MediaSpec media;
  final JobStatus status;
  final double progress;
  final double currentFps;
  final double averageFps;
  final String activeStage;
  final int processedFrames;
  final int totalFrames;
  final int outputFrames;
  final String engineTag;
  final int? etaSeconds;
  final int completedChunks;
  final int totalChunks;
  final String? outputPath;
  final String? errorMessage;
  /// Optional per-task pinned setting override (scale/priority/codec/trim).
  final EnhancementSettings? settingsOverride;

  QueueTaskItem copyWith({
    JobStatus? status,
    double? progress,
    double? currentFps,
    double? averageFps,
    String? activeStage,
    int? processedFrames,
    int? totalFrames,
    int? outputFrames,
    String? engineTag,
    bool clearTelemetry = false,
    int? etaSeconds,
    bool clearEta = false,
    int? completedChunks,
    int? totalChunks,
    String? outputPath,
    String? errorMessage,
    bool clearError = false,
    EnhancementSettings? settingsOverride,
    bool clearSettingsOverride = false,
  }) {
    return QueueTaskItem(
      id: id,
      media: media,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      currentFps: clearTelemetry ? 0.0 : (currentFps ?? this.currentFps),
      averageFps: clearTelemetry ? 0.0 : (averageFps ?? this.averageFps),
      activeStage: clearTelemetry ? '' : (activeStage ?? this.activeStage),
      processedFrames:
          clearTelemetry ? 0 : (processedFrames ?? this.processedFrames),
      totalFrames: clearTelemetry ? 0 : (totalFrames ?? this.totalFrames),
      outputFrames: clearTelemetry ? 0 : (outputFrames ?? this.outputFrames),
      engineTag: clearTelemetry ? '' : (engineTag ?? this.engineTag),
      etaSeconds: clearEta ? null : (etaSeconds ?? this.etaSeconds),
      completedChunks: completedChunks ?? this.completedChunks,
      totalChunks: totalChunks ?? this.totalChunks,
      outputPath: outputPath ?? this.outputPath,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      settingsOverride: clearSettingsOverride
          ? null
          : (settingsOverride ?? this.settingsOverride),
    );
  }
}

class ModelEntryView {
  const ModelEntryView({
    required this.id,
    required this.name,
    required this.category,
    required this.supportedScales,
    required this.nativeX3,
    required this.sizeBytes,
    required this.recommendedPc,
    required this.recommendedAndroid,
    required this.qualityStars,
    required this.speedStars,
    required this.description,
    this.isInstalled = false,
    this.isCustom = false,
    this.nativeScale = 4,
    this.downloadProgress,
  });

  final String id;
  final String name;
  final String category;
  final List<int> supportedScales;
  final bool nativeX3;
  final int sizeBytes;
  final bool recommendedPc;
  final bool recommendedAndroid;
  final int qualityStars;
  final int speedStars;
  final String description;
  final bool isInstalled;
  final bool isCustom;
  final int nativeScale;
  final double? downloadProgress;

  ModelEntryView copyWith({bool? isInstalled, double? downloadProgress}) {
    return ModelEntryView(
      id: id,
      name: name,
      category: category,
      supportedScales: supportedScales,
      nativeX3: nativeX3,
      sizeBytes: sizeBytes,
      recommendedPc: recommendedPc,
      recommendedAndroid: recommendedAndroid,
      qualityStars: qualityStars,
      speedStars: speedStars,
      description: description,
      isInstalled: isInstalled ?? this.isInstalled,
      isCustom: isCustom,
      nativeScale: nativeScale,
      downloadProgress: downloadProgress,
    );
  }
}

class HardwareProfileView {
  const HardwareProfileView({
    required this.platform,
    required this.cpuCores,
    required this.totalRamBytes,
    required this.gpuName,
    required this.vramBytes,
    required this.vulkanAvailable,
    required this.recommendedTileSize,
    required this.hwEncoders,
  });

  final String platform;
  final int cpuCores;
  final int totalRamBytes;
  final String gpuName;
  final int vramBytes;
  final bool vulkanAvailable;
  final int recommendedTileSize;
  final List<String> hwEncoders;
}
