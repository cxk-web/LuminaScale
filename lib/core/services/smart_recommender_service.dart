import 'installed_runtime.dart';
import 'android_media_bridge.dart';
import 'semantic_vision_service.dart';
import 'smart_learning_service.dart';
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import '../models/media_models.dart';

/// Result of automatic content-aware media classification & model recommendation.
class SmartModelRecommendation {
  const SmartModelRecommendation({
    required this.sceneLabel,
    this.sceneKey = '',
    this.sceneConfidence = 0.86,
    this.animeLogit = 0.0,
    this.featureVector = const [],
    this.scale = ScaleFactor.x2,
    required this.recommendedPreset,
    required this.appliedPriority,
    required this.idealUpscaleModelId,
    required this.appliedUpscaleModelId,
    required this.idealModelName,
    required this.appliedModelName,
    required this.recommendedInterpFactor,
    required this.recommendedDedup,
    required this.reason,
    required this.idealNeedsDownload,
    this.moireRiskDetected = false,
    this.suggestedTuning = const DetailTuning(),
    this.baseSuggestedTuning,
    this.suggestedSharpen = 0.12,
    this.baseSuggestedSharpen,
    this.suggestedDenoise = 0.0,
    this.baseSuggestedDenoise,
    this.moireCoverageRatio = 0.0,
    this.moireConfidenceLabel = '',
    this.moireHint = '',
    this.suggestFaceRestore = false,
    this.suggestOldPhotoRestore = false,
    this.oldPhotoHint = '',
    this.suggestedOldPhotoScratchStrength = 0.65,
    this.suggestedOldPhotoToneStrength = 0.55,
    this.suggestedFaceFidelityW = 0.65,
    this.recommendedTtaMode = 0,
    this.recommendedBlendModelId = '',
    this.recommendedBlendAlpha = 0.28,
    this.semanticSampleCount = 0,
    this.learnedMoireStrength,
    this.lockedByMetadata = false,
    this.rlApplied = false,
    this.rlVisits = 0,
    this.rlNote = '',
  });

  final ScaleFactor scale;
  final String sceneLabel;
  final String sceneKey;
  final double sceneConfidence;
  final double animeLogit;
  final List<double> featureVector;
  final ContentPreset recommendedPreset;
  final PerformancePriority appliedPriority;
  final String idealUpscaleModelId;
  final String appliedUpscaleModelId;
  final String idealModelName;
  final String appliedModelName;
  final ScaleFactor recommendedInterpFactor;
  final DedupMode recommendedDedup;
  final String reason;
  final bool idealNeedsDownload;
  final bool lockedByMetadata;
  final double? learnedMoireStrength;
  final bool rlApplied;
  final int rlVisits;
  final String rlNote;

  /// True when stocking / sheer nylon weave or periodic fabric moiré risk is detected.
  /// Always surfaced as an opt-in prompt so the user decides whether to remove moiré.
  final DetailTuning suggestedTuning;
  final DetailTuning? baseSuggestedTuning;
  final double suggestedSharpen;
  final double? baseSuggestedSharpen;
  final double suggestedDenoise;
  final double? baseSuggestedDenoise;

  DetailTuning get uncalibratedTuning => baseSuggestedTuning ?? suggestedTuning;
  double get uncalibratedSharpen => baseSuggestedSharpen ?? suggestedSharpen;
  double get uncalibratedDenoise => baseSuggestedDenoise ?? suggestedDenoise;

  DetailTuning tuningFor(EnhancementSettings settings) {
    if (!settings.adaptiveTexture ||
        settings.preset != ContentPreset.auto ||
        settings.upscaleFactor == ScaleFactor.x1) {
      return settings.tuning;
    }
    final cur = settings.tuning;
    return cur.copyWith(
      ai: suggestedTuning.ai,
      texture: suggestedTuning.texture,
      clarity: cur.clarity > 0.001 ? cur.clarity : suggestedTuning.clarity,
      unsharp: cur.unsharp > 0.001 ? cur.unsharp : suggestedTuning.unsharp,
      detail: cur.detail > 0.001 ? cur.detail : suggestedTuning.detail,
      edge: cur.edge > 0.001 ? cur.edge : suggestedTuning.edge,
    );
  }

  double sharpenFor(EnhancementSettings settings) {
    if (!settings.adaptiveTexture ||
        settings.preset != ContentPreset.auto ||
        settings.upscaleFactor == ScaleFactor.x1) {
      return settings.sharpenStrength;
    }
    return suggestedSharpen;
  }

  double denoiseFor(EnhancementSettings settings) {
    if (!settings.adaptiveTexture ||
        settings.preset != ContentPreset.auto ||
        settings.upscaleFactor == ScaleFactor.x1) {
      return settings.denoiseStrength;
    }
    return suggestedDenoise;
  }

  final bool moireRiskDetected;
  final double moireCoverageRatio;
  final String moireConfidenceLabel;
  final String moireHint;
  final bool suggestFaceRestore;
  final bool suggestOldPhotoRestore;
  final String oldPhotoHint;
  final double suggestedOldPhotoScratchStrength;
  final double suggestedOldPhotoToneStrength;
  final double suggestedFaceFidelityW;
  final int recommendedTtaMode;
  final String recommendedBlendModelId;
  final double recommendedBlendAlpha;
  final int semanticSampleCount;
}

class _HeaderHints {
  const _HeaderHints({
    required this.hasCameraExif,
    required this.hasIllustrationSoftware,
  });

  final bool hasCameraExif;
  final bool hasIllustrationSoftware;
}

class _VisualMetrics {
  const _VisualMetrics({
    required this.exactFlatRatio,
    required this.softGradRatio,
    required this.celPurity,
    required this.inkEdgeRatio,
    required this.top16PaletteMass,
    required this.activeColorBins,
    required this.vividRatio,
    required this.highVividRatio,
    required this.monoRatio,
    required this.whiteRatio,
    required this.blackRatio,
    required this.extremeBwRatio,
    required this.grain,
    required this.fine,
    required this.outline,
    this.blockiness = 1.0,
    this.sharpness = 0.5,
    this.skinRatio = 0.0,
    this.celStepRatio = 0.0,
    this.colorRidgeRatio = 0.0,
    this.tintedMonoRatio = 0.0,
    this.warmPaperRatio = 0.0,
    this.lowSatRatio = 0.0,
    this.paperGrain = 0.0,
    this.vividHueBins = 0,
    this.vividHueTop2Mass = 0.0,
    this.patchMeanDiag = 0.0,
    this.patchCelPurity = 0.0,
    this.q25TileCelPurity = 0.0,
    this.borderWarmPaperRatio = 0.0,
    this.semantic,
    this.moireClusterTiles = 0,
    this.sheerDarkWeaveTiles = 0,
    this.moireCoverageRatio = 0.0,
    this.medianCb = 0,
    this.medianCr = 0,
    this.warmSepiaRatio = 0.0,
    this.lumaP5 = 0,
    this.lumaP95 = 255,
    this.scratchImpulseRatio = 0.0,
  });

  final double exactFlatRatio;
  final double softGradRatio;
  final double celPurity;
  final double inkEdgeRatio;
  final double top16PaletteMass;
  final int activeColorBins;
  final double vividRatio;
  final double highVividRatio;
  final double monoRatio;
  final double whiteRatio;
  final double blackRatio;
  final double extremeBwRatio;
  final double grain, fine, outline;
  final double blockiness;
  final double sharpness;
  final double skinRatio;
  final double celStepRatio;
  final double colorRidgeRatio;
  final double tintedMonoRatio;
  final double warmPaperRatio;
  final double lowSatRatio;
  final double paperGrain;
  final int vividHueBins;
  final double vividHueTop2Mass;
  final double patchMeanDiag;
  final double patchCelPurity;
  final double q25TileCelPurity;
  final double borderWarmPaperRatio;
  final SemanticVisionResult? semantic;
  final int moireClusterTiles;
  final int sheerDarkWeaveTiles;
  final double moireCoverageRatio;
  final int medianCb;
  final int medianCr;
  final double warmSepiaRatio;
  final int lumaP5;
  final int lumaP95;
  final double scratchImpulseRatio;

  /// Normalized 12-dimensional feature vector (v3) for online RL scene boundary calibration.
  /// Indices 0..7 (v1) and 8..9 (v2) are preserved identically for backwards compatibility;
  /// indices 10..11 add color-agnostic celStepRatio and colorRidgeRatio.
  List<double> get featureVector => [
    celPurity.clamp(0.0, 1.0),
    exactFlatRatio.clamp(0.0, 1.0),
    softGradRatio.clamp(0.0, 1.0),
    top16PaletteMass.clamp(0.0, 1.0),
    (inkEdgeRatio * 10.0).clamp(0.0, 1.0),
    (highVividRatio * 3.0).clamp(0.0, 1.0),
    (outline * 25.0).clamp(0.0, 1.0),
    (grain / 12.0).clamp(0.0, 1.0),
    skinRatio.clamp(0.0, 1.0),
    (activeColorBins / 300.0).clamp(0.0, 1.0),
    (celStepRatio * 40.0).clamp(0.0, 1.0),
    (colorRidgeRatio * 20.0).clamp(0.0, 1.0),
  ];
}

/// Content-aware media classifier combining:
/// 1. Fast binary EXIF/XMP camera & illustration software header inspection (<1ms)
/// 2. 256x256 bilinear RGB cel-vs-bokeh structure analysis (exact flat vs continuous
///    soft gradients, dark ink outlines, 16x16x16 quantized palette mass, saturation,
///    and bimodal white-paper/black-ink manga checks)
/// Designed with a conservative real-photo prior so indoor portraits, bokeh, studio
/// walls, and B&W photography are never misclassified as 2D anime or manga.
class SmartRecommenderService {
  static final _visualCache = <String, _VisualMetrics>{};
  static final _pending = <String, Future<_VisualMetrics?>>{};

  /// Auto-selects the best matching model for manual presets (`photo` / `anime` / `anime4k`)
  /// respecting the chosen [PerformancePriority] (`quality` vs `speed`).
  static String selectPresetModel({
    required ContentPreset preset,
    required PerformancePriority priority,
    required List<ModelEntryView> catalog,
  }) {
    if (preset == ContentPreset.anime4k) return 'anime4k-v4';
    final chain = switch (preset) {
      ContentPreset.photo => switch (priority) {
        PerformancePriority.quality => const [
          'high-fidelity-4x',
          'realplksr-4x',
          'remacri-4x',
          '4x-nomos8k-sc',
          '4x-lsdir',
          'ultrasharp-4x',
          'realesrgan-x4plus',
          'ultramix-balanced-4x',
        ],
        PerformancePriority.balanced => const [
          'realplksr-4x',
          'ultramix-balanced-4x',
          'realesrgan-x4plus',
          'remacri-4x',
          'high-fidelity-4x',
          'upscayl-lite-4x',
        ],
        PerformancePriority.speed => const [
          'upscayl-lite-4x',
          'realesr-general-wdn-v3',
          'realesrgan-x4plus',
        ],
      },
      ContentPreset.anime => switch (priority) {
        PerformancePriority.quality => const [
          'realcugan-pro',
          'digital-art-4x',
          'realesrgan-x4plus-anime',
          'realcugan-se',
          'realesr-animevideov3',
        ],
        PerformancePriority.balanced => const [
          'realcugan-se',
          'realesrgan-x4plus-anime',
          'realesr-animevideov3',
          'realcugan-pro',
        ],
        PerformancePriority.speed => const [
          'realesr-animevideov3',
          'realcugan-se',
          'anime4k-v4',
          'realcugan-pro',
        ],
      },
      ContentPreset.anime4k => const ['anime4k-v4'],
      ContentPreset.auto => switch (priority) {
        PerformancePriority.quality => const [
          'high-fidelity-4x',
          'realplksr-4x',
          'remacri-4x',
          'realesrgan-x4plus',
          'realesr-animevideov3',
        ],
        PerformancePriority.balanced => const [
          'realplksr-4x',
          'ultramix-balanced-4x',
          'realesrgan-x4plus',
          'realcugan-se',
          'realesr-animevideov3',
        ],
        PerformancePriority.speed => const [
          'upscayl-lite-4x',
          'realesr-general-wdn-v3',
          'realesr-animevideov3',
        ],
      },
    };
    final byId = {for (final m in catalog) m.id: m};
    for (final id in chain) {
      if (byId[id]?.isInstalled == true) return id;
    }
    return chain.first;
  }

  static bool isBitrateLimited(MediaSpec media) {
    if (media.kind != MediaKind.video) return false;
    final fps = media.fps ?? 0;
    final pixels = media.width * media.height;
    final video = media.videoBitrateBps ?? 0;
    final bps = video > 0
        ? video
        : (media.totalBitrateBps ?? 0) - (media.audioBitrateBps ?? 0);
    if (!fps.isFinite || fps <= 0 || pixels <= 0 || bps <= 0) return false;
    final codec = media.videoCodec?.toLowerCase();
    final threshold = switch (codec) {
      'av1' => .024,
      'hevc' || 'h265' || 'vp9' => .032,
      _ => .05,
    };
    return bps / (pixels * fps) < threshold;
  }

  /// Shared scale-compatibility gate reused by both `recommendFor` and UI feedback flows.
  static bool supportsScale(ModelEntryView model, ScaleFactor scale) {
    if (scale == ScaleFactor.x1) return true;
    if (model.id == 'waifu2x-cunet') return scale == ScaleFactor.x2;
    if (model.id == 'realcugan-pro' && scale == ScaleFactor.x4) return false;
    if (model.isCustom && model.nativeScale < scale.value) return false;
    return model.supportedScales.contains(scale.value);
  }

  static Future<SmartModelRecommendation> recommendFor({
    required MediaSpec media,
    required List<ModelEntryView> catalog,
    PerformancePriority priority = PerformancePriority.quality,
    ScaleFactor scale = ScaleFactor.x2,
    SmartRlPolicy? policy,
    Set<String> excludeModelIds = const {},
  }) async {
    final activePolicy = policy ?? SmartLearningService.currentPolicy;
    final results = await Future.wait([
      _analyzeVisualContent(media),
      _inspectHeaderMetadata(media),
    ]);
    final visual = results[0] as _VisualMetrics?;
    final header = results[1] as _HeaderHints;
    final lowerName = media.fileName.toLowerCase();

    // Word-boundary protected filename hints (prevents hex hashes like `a9f2d8c.jpg`
    // from falsely matching `2d`!). Filename is used as a soft tie-breaker, never a
    // hard override over strong photographic visual evidence.
    final nameSuggestsAnime = RegExp(
      r'(^|[^a-z0-9])(anime|manga|comic|illust|pixiv|vtuber|2d)([^a-z0-9]|$)|(二次元|动漫|番剧|漫画|立绘|插画)',
    ).hasMatch(lowerName);
    final nameSuggestsPhoto = RegExp(
      r'^(img_|dsc_|pxl_|mvimg_|photo_|mmexport|wx_camera|weibo|twitter)',
    ).hasMatch(lowerName);

    final strongCameraPhoto =
        header.hasCameraExif && !header.hasIllustrationSoftware;
    final sem = visual?.semantic;
    // Symmetric semantic sanity guards on metadata headers:
    // - Stray camera EXIF on a high-confidence anime illustration (>=85%) never forces photo.
    // - Stray drawing-app metadata (e.g. a real photo cropped/re-saved in Procreate/CSP/Krita)
    //   never forces anime when semantic vision is >=85% certain it is a real photograph.
    final effectiveCameraLock =
        strongCameraPhoto && (sem == null || sem.animeProb < 0.85);
    final effectiveIllustrationLock =
        header.hasIllustrationSoftware &&
        (sem == null || sem.animeProb >= 0.15);

    // B&W Manga requires monochrome + white paper + ink lineart.
    // Includes a thin-ink/screentone branch because area downscaling to 256x256
    // dilutes 1-2px black strokes on white paper into mid-gray while keeping
    // high whiteRatio, crisp outline, narrow palette, and high celPurity.
    // Guarded by semantic vision so high-key B&W real photography (snow/studio/portrait)
    // is never hijacked into manga lineart.
    final semStronglyRealPhoto =
        sem != null &&
        ((sem.animeProb < 0.15 &&
                sem.bestClass != 'ai_photo' &&
                sem.bestClassProb >= 0.65) ||
            (sem.animeProb < 0.02 &&
                sem.probOf('anime_manga') < 0.01 &&
                sem.bestClassProb >= 0.75));
    final semStronglyNonMangaAnime =
        sem != null &&
        sem.nonMangaAnimeProb >= 0.80 &&
        sem.probOf('anime_manga') < 0.15;
    final isClassicManga =
        visual != null &&
        visual.whiteRatio >= 0.25 &&
        visual.blackRatio >= 0.03 &&
        visual.extremeBwRatio >= 0.45 &&
        visual.inkEdgeRatio >= 0.020;
    final isThinInkManga =
        visual != null &&
        visual.whiteRatio >= 0.45 &&
        visual.outline >= 0.022 &&
        (visual.blackRatio >= 0.003 || visual.inkEdgeRatio >= 0.010) &&
        visual.top16PaletteMass >= 0.85 &&
        visual.celPurity >= 0.55 &&
        visual.exactFlatRatio >= 0.35;
    // Warm-toned / yellowed vintage scanned manga or sepia ink comics cluster tightly
    // around a single paper chroma tint (`tintedMonoRatio >= 0.88`) with crisp lineart.
    final isTintedMonoManga =
        visual != null &&
        visual.tintedMonoRatio >= 0.88 &&
        visual.warmPaperRatio >= 0.55 &&
        visual.outline >= 0.025 &&
        visual.top16PaletteMass >= 0.80 &&
        visual.celPurity >= 0.55 &&
        visual.exactFlatRatio >= 0.42 &&
        visual.paperGrain < 4.5;
    final semMangaHit =
        sem != null &&
        sem.bestClass == 'anime_manga' &&
        sem.bestClassProb >= 0.42 &&
        sem.animeProb >= 0.60 &&
        visual != null &&
        (visual.monoRatio >= 0.72 || visual.tintedMonoRatio >= 0.82) &&
        (visual.outline >= 0.008 || visual.inkEdgeRatio >= 0.010);
    final isMonoManga =
        media.kind == MediaKind.image &&
        !effectiveCameraLock &&
        !semStronglyRealPhoto &&
        visual != null &&
        (semMangaHit ||
            (!semStronglyNonMangaAnime &&
                ((visual.monoRatio >= 0.85 &&
                        (isClassicManga || isThinInkManga)) ||
                    isTintedMonoManga)));

    // Multi-signal 2D Anime / CG classification combining:
    // 1. Zero-shot Semantic Vision Brain (MobileCLIP2-S0 FP16 in native ncnn, when available)
    // 2. Physical Structure Brain (celPurity, celStep, colorRidge, palette, spatial flatness)
    // 3. Online RL boundary calibration (`SmartRlPolicy` v3 12D)
    final features = visual?.featureVector ?? const <double>[];
    final physicalAnimeLogit = visual != null ? _animeLogit(visual) : 0.0;
    // Confidence-aware Dual-Brain fusion:
    // - Real-life cosplayer / studio portrait guard: when physical metrics prove
    //   continuous natural human skin with zero anime lineart/cel-steps/vividness
    //   (`physicalAnimeLogit <= -2.0`), weight physical brain 0.65 ONLY when semantic
    //   vision is uncertain or sees real-human plausibility (never override >=92%
    //   non-portrait anime such as painterly character portraits).
    // - Otherwise trust MobileCLIP2-S0 semantic understanding (0.84/0.16) so painterly,
    //   soft-brush, fireworks, and atmospheric anime achieve >98% accuracy.
    final isStrongRealSkinPhoto =
        visual != null &&
        visual.skinRatio >= 0.16 &&
        visual.highVividRatio < 0.08 &&
        visual.outline < 0.014 &&
        visual.celStepRatio < 0.0125 &&
        visual.colorRidgeRatio < 0.018 &&
        physicalAnimeLogit <= -2.0;
    final isOpticalMoireCapture =
        visual != null &&
        visual.moireClusterTiles >= 4 &&
        visual.moireCoverageRatio >= 0.08 &&
        visual.outline < 0.012 &&
        visual.celStepRatio < 0.012 &&
        physicalAnimeLogit <= -2.0;
    // Strictly-bounded symmetric dual of `isStrongRealSkinPhoto`: when semantic
    // vision only falls into the generic `ai_photo` catch-all (zero `real_*`
    // class support, uncertain `animeProb >= 0.08`) while physical metrics prove
    // clean, zero-grain, non-monochrome 2D drawn lineart, soften `semWeight` so
    // drawn anime interiors / Y2K CG aren't misrouted as AI photos.
    final isStrongDrawnLineart =
        visual != null &&
        visual.grain <= 1.8 &&
        visual.monoRatio < 0.65 &&
        visual.outline >= 0.025 &&
        visual.colorRidgeRatio >= 0.035 &&
        visual.celPurity >= 0.30 &&
        (visual.celStepRatio >= 0.0125 ||
            (visual.celPurity >= 0.45 && visual.exactFlatRatio >= 0.35)) &&
        physicalAnimeLogit >= 1.8;
    final baseAnimeLogit = (visual != null && sem != null)
        ? (() {
            final semAllowsSkinOverride =
                sem.animeProb < 0.92 || sem.probOf('real_portrait') >= 0.05;
            final semAllowsMoireOverride = sem.animeProb < 0.98;
            final semAllowsLineartOverride =
                sem.bestClass == 'ai_photo' &&
                sem.animeProb >= 0.08 &&
                sem.probOf('real_portrait') < 0.05 &&
                sem.probOf('real_landscape') < 0.05 &&
                sem.probOf('real_architecture') < 0.05 &&
                sem.probOf('real_object_food') < 0.05 &&
                sem.probOf('real_animal') < 0.05;
            final double semWeight;
            if ((isStrongRealSkinPhoto && semAllowsSkinOverride) ||
                (isOpticalMoireCapture && semAllowsMoireOverride)) {
              semWeight = 0.35;
            } else if (isStrongDrawnLineart && semAllowsLineartOverride) {
              semWeight = 0.40;
            } else {
              semWeight = 0.84;
            }
            return (semWeight * sem.animeLogit +
                    (1.0 - semWeight) * physicalAnimeLogit)
                .clamp(-4.5, 4.5);
          })()
        : physicalAnimeLogit;
    final rlClassifierDelta =
        visual != null && !isMonoManga && !effectiveCameraLock
        ? activePolicy.animeLogitAdjustment(features)
        : 0.0;
    final calibratedAnimeLogit = baseAnimeLogit + rlClassifierDelta;
    final baseVisualIsAnime =
        visual != null && !isMonoManga && baseAnimeLogit >= 0.0;
    final visualIsAnime = visual != null && !isMonoManga
        ? (activePolicy.classifierUpdates > 0 && !effectiveCameraLock
              ? calibratedAnimeLogit >= 0.0
              : baseVisualIsAnime)
        : false;
    final rlFlippedScene =
        visual != null && !isMonoManga && visualIsAnime != baseVisualIsAnime;
    final lockedByMetadata = effectiveCameraLock || effectiveIllustrationLock;

    // Filename hints ONLY act as soft tie-breakers in physical-only fallback mode
    // (`sem == null`). When MobileCLIP2-S0 semantic vision is active, classification
    // is 100% invariant to deceptive filenames (e.g. `IMG_2026*.jpg` anime or
    // `anime_waifu*.jpg` real photos).
    final filenameAssistedAnime =
        sem == null &&
        nameSuggestsAnime &&
        (visual == null ||
            (visual.celPurity >= 0.58 && visual.softGradRatio < 0.34) ||
            visual.vividRatio >= 0.16 ||
            visual.inkEdgeRatio >= 0.020);

    final strongAnimeEvidence =
        (sem != null && sem.animeProb >= 0.72) ||
        calibratedAnimeLogit >= 0.85 ||
        (visual != null && visual.outline >= .012);

    final isAnimeVisual =
        !effectiveCameraLock &&
        (effectiveIllustrationLock ||
            (visualIsAnime &&
                (sem != null || !nameSuggestsPhoto || strongAnimeEvidence)) ||
            (sem == null && !nameSuggestsPhoto && filenameAssistedAnime));

    final sceneConfidence = (() {
      if (effectiveCameraLock || effectiveIllustrationLock || isMonoManga) {
        return 0.96;
      }
      if (visual == null) return 0.72;
      final signedMargin = isAnimeVisual
          ? calibratedAnimeLogit
          : -calibratedAnimeLogit;
      if (signedMargin <= 0) return 0.58;
      return (1.0 / (1.0 + math.exp(-(0.55 + signedMargin * 0.95)))).clamp(
        0.58,
        0.98,
      );
    })();

    final pixels = media.width * media.height;
    final maxSide = math.max(media.width, media.height);
    final bytesPerPixel = pixels > 0
        ? media.fileSizeBytes / pixels.toDouble()
        : 1.0;
    // Detect genuinely compressed photos via either compact JPEG/WebP size OR
    // measured 8x8 DCT block-boundary energy on the unscaled central patch.
    final hasBlockArtifacts =
        visual != null && visual.blockiness >= 1.52 && visual.grain >= 1.8;
    // Note: Do NOT gate vintage old-photo detection on `!strongCameraPhoto`,
    // resolution (`maxSide`), or filename keywords — rely strictly on measured
    // physical degradation (grain, isolated scratch impulses, faded dynamic range
    // without crisp detail, or DCT blockiness) so modern B&W/warm photos stay clean.
    final sepiaPhysicalAging =
        visual != null &&
        (visual.grain >= 1.8 ||
            (visual.scratchImpulseRatio >= 0.008 && visual.fine < 0.24) ||
            (visual.lumaP5 >= 24 &&
                visual.lumaP95 <= 226 &&
                visual.fine < 0.18) ||
            hasBlockArtifacts);
    final isSepiaVintagePhoto =
        media.kind == MediaKind.image &&
        visual != null &&
        !isAnimeVisual &&
        !isMonoManga &&
        visual.tintedMonoRatio >= 0.84 &&
        visual.medianCb <= -2 &&
        visual.medianCr >= 2 &&
        visual.warmSepiaRatio >= 0.42 &&
        sepiaPhysicalAging;
    final bwLumaSpan = visual != null ? (visual.lumaP95 - visual.lumaP5) : 0;
    // Require genuine physical aging (silver-halide grain, isolated scratches, or
    // compression damage) — never flag clean modern low-contrast B&W photography.
    final bwHardAging =
        visual != null &&
        ((visual.grain >= 2.4 && visual.fine < 0.18 && bwLumaSpan >= 70) ||
            (visual.scratchImpulseRatio >= 0.012 &&
                visual.fine < 0.20 &&
                bwLumaSpan >= 60) ||
            hasBlockArtifacts);
    final bwAgingSignals = visual == null
        ? 0
        : (visual.grain >= 2.2 ? 1 : 0) +
              ((visual.lumaP5 >= 22 && visual.lumaP95 <= 226) ? 1 : 0) +
              (visual.scratchImpulseRatio >= 0.010 ? 1 : 0) +
              ((hasBlockArtifacts || bytesPerPixel < 0.25) ? 1 : 0);
    final isBwVintagePhoto =
        media.kind == MediaKind.image &&
        visual != null &&
        !isAnimeVisual &&
        !isMonoManga &&
        bwHardAging &&
        (visual.monoRatio >= 0.88 || visual.tintedMonoRatio >= 0.92) &&
        bwAgingSignals >= 2;
    final isFadedVintageColorPhoto =
        media.kind == MediaKind.image &&
        visual != null &&
        !isAnimeVisual &&
        !isMonoManga &&
        visual.lumaP5 >= 28 &&
        visual.lumaP95 <= 226 &&
        visual.lowSatRatio >= 0.65 &&
        (visual.warmSepiaRatio >= 0.25 || visual.medianCb <= -3) &&
        (visual.grain >= 2.5 ||
            (visual.scratchImpulseRatio >= 0.010 && visual.fine < 0.20) ||
            hasBlockArtifacts);
    final isVintageOldPhoto =
        isSepiaVintagePhoto || isBwVintagePhoto || isFadedVintageColorPhoto;
    // Unified human-portrait single source of truth for all photographic sub-scenes:
    // uses semantic `real_portrait >= 0.20` when MobileCLIP2-S0 is active (catching
    // B&W human portraits with skinRatio=0 while rejecting warm food/pets/buildings),
    // falling back to pixel skinRatio only when semantic vision is unavailable.
    final isHumanPortrait = sem != null
        ? sem.probOf('real_portrait') >= 0.20
        : (visual != null && visual.skinRatio >= 0.14);
    final isJpegCompressed =
        (media.containerFormat == 'jpg' || media.containerFormat == 'jpeg') &&
        ((maxSide <= 520 && bytesPerPixel < 0.35) ||
            (maxSide <= 900 && bytesPerPixel < 0.18) ||
            (maxSide <= 1400 && bytesPerPixel < 0.10));
    final isWebpCompressed =
        media.containerFormat == 'webp' &&
        ((maxSide <= 900 && bytesPerPixel < 0.08) ||
            (maxSide <= 1400 && bytesPerPixel < 0.05));
    final isHeavyCompressedPhoto =
        media.kind == MediaKind.image &&
        !isAnimeVisual &&
        !isMonoManga &&
        !isVintageOldPhoto &&
        (isJpegCompressed || isWebpCompressed || hasBlockArtifacts);
    final isQuality = priority == PerformancePriority.quality;
    final isBalanced = priority == PerformancePriority.balanced;
    // Only Speed mode throttles huge >=10MP photos down to 2.3MB SPAN/WDN.
    final isHugeImageInSpeed =
        priority == PerformancePriority.speed &&
        media.kind == MediaKind.image &&
        pixels >= 10000000;

    String sceneLabel;
    String sceneKey;
    ContentPreset preset;
    List<String> priorityChain;
    ScaleFactor interp = ScaleFactor.x1;
    DedupMode dedup = DedupMode.off;
    String reason;

    if (media.kind == MediaKind.video) {
      final fps = media.fps ?? 30.0;
      final dur = media.durationSecs ?? 0.0;
      final lowBitrate = isBitrateLimited(media);

      if (fps <= 26.0) {
        interp = ScaleFactor.x2;
      } else if (fps <= 32.0 && dur <= 180) {
        interp = ScaleFactor.x2;
      }

      if (isAnimeVisual) {
        sceneKey = 'video_anime';
        sceneLabel = dur > 60 ? '动漫长视频' : '二次元/动画视频';
        preset = (isQuality || isBalanced)
            ? ContentPreset.anime
            : ContentPreset.anime4k;
        dedup = DedupMode.smart;
        priorityChain = switch (priority) {
          PerformancePriority.quality => const [
            'realcugan-pro',
            'realesr-animevideov3',
            'realesrgan-x4plus-anime',
            'realcugan-se',
            'anime4k-v4',
          ],
          PerformancePriority.balanced => const [
            'realesr-animevideov3',
            'realcugan-se',
            'realesrgan-x4plus-anime',
            'anime4k-v4',
          ],
          PerformancePriority.speed => const [
            'anime4k-v4',
            'realesr-animevideov3',
            'realcugan-se',
          ],
        };
        final ev = (sem != null && sem.animeProb >= 0.70)
            ? '动画画面 · ${fps.toStringAsFixed(0)}fps'
            : '平面色块线条 · ${fps.toStringAsFixed(0)}fps';
        reason = switch (priority) {
          PerformancePriority.quality =>
            '[质量] $ev · 精修边缘线条并开启智能去重',
          PerformancePriority.balanced =>
            '[平衡] $ev · 兼顾线条锐度与高速流畅推理',
          PerformancePriority.speed =>
            '[速度] $ev · 轻量实时着色，低显存极速直出',
        };
      } else if (lowBitrate) {
        sceneKey = 'video_low_bitrate';
        sceneLabel = '低码率压缩视频';
        preset = ContentPreset.photo;
        priorityChain = switch (priority) {
          PerformancePriority.quality => const [
            '4x-nmkd-siax',
            'ultrasharp-4x',
            'realesrgan-x4plus',
            'realesr-general-wdn-v3',
            'upscayl-lite-4x',
          ],
          PerformancePriority.balanced => const [
            'realesr-general-wdn-v3',
            'upscayl-lite-4x',
            'realesr-animevideov3',
            'realesrgan-x4plus',
          ],
          PerformancePriority.speed => const [
            'realesr-general-wdn-v3',
            'upscayl-lite-4x',
            'realesr-animevideov3',
          ],
        };
        reason = switch (priority) {
          PerformancePriority.quality =>
            '[质量] 检测到明显码率压缩 · 优先去除块效应与蚊式噪点',
          PerformancePriority.balanced =>
            '[平衡] 检测到码率压缩 · 选用高速去噪视频引擎均衡提质',
          PerformancePriority.speed =>
            '[速度] 检测到码率压缩 · 轻量降噪超分，兼顾速度与显存',
        };
      } else {
        sceneKey = 'video_photo';
        sceneLabel = '实拍高清视频';
        preset = ContentPreset.photo;
        priorityChain = switch (priority) {
          PerformancePriority.quality => const [
            'high-fidelity-4x',
            'remacri-4x',
            'realesrgan-x4plus',
            'ultrasharp-4x',
            'upscayl-lite-4x',
          ],
          PerformancePriority.balanced => const [
            'upscayl-lite-4x',
            'realesr-general-wdn-v3',
            'realesr-animevideov3',
            'ultramix-balanced-4x',
          ],
          PerformancePriority.speed => const [
            'upscayl-lite-4x',
            'realesr-general-wdn-v3',
            'realesr-animevideov3',
          ],
        };
        reason = switch (priority) {
          PerformancePriority.quality =>
            '[质量] ${media.width}×${media.height} 实拍视频 · 优先还原自然细节与肤色纹理',
          PerformancePriority.balanced =>
            '[平衡] ${media.width}×${media.height} 实拍视频 · 高速引擎兼顾清晰度与流畅吞吐',
          PerformancePriority.speed =>
            '[速度] ${media.width}×${media.height} 实拍视频 · 轻量高细节引擎配合硬件编码直出',
        };
      }
    } else if (isMonoManga) {
      sceneKey = 'image_manga';
      sceneLabel = '黑白漫画 / 线稿';
      preset = ContentPreset.anime;
      priorityChain = switch (priority) {
        PerformancePriority.quality => const [
          'waifu2x-cunet',
          'realcugan-pro',
          'realesrgan-x4plus-anime',
          'realcugan-se',
          'realesr-animevideov3',
        ],
        PerformancePriority.balanced => const [
          'waifu2x-cunet',
          'realcugan-se',
          'realesrgan-x4plus-anime',
          'realesr-animevideov3',
        ],
        PerformancePriority.speed => const [
          'waifu2x-cunet',
          'realcugan-se',
          'realesr-animevideov3',
        ],
      };
      reason = switch (priority) {
        PerformancePriority.quality =>
          '[质量] 高对比黑白线稿 · 精准去网点并保持墨线锐利无毛边',
        PerformancePriority.balanced =>
          '[平衡] 高对比黑白线稿 · 兼顾网点清理与处理效率',
        PerformancePriority.speed =>
          '[速度] 高对比黑白线稿 · 轻量线稿引擎极速清晰放大',
      };
    } else if (isAnimeVisual) {
      final semBackground =
          sem != null &&
          sem.bestClass == 'anime_background' &&
          sem.bestClassProb >= 0.40;
      final semPainterly =
          semBackground ||
          (sem != null &&
              sem.bestClass == 'anime_painterly' &&
              sem.bestClassProb >= 0.45);
      final semCel =
          sem != null &&
          sem.bestClass == 'anime_cel' &&
          sem.bestClassProb >= 0.45;
      final isHighResArt =
          semPainterly ||
          (!semCel && math.max(media.width, media.height) >= 1200);
      sceneKey = isHighResArt ? 'image_anime_art' : 'image_anime_screen';
      sceneLabel = semBackground
          ? '二次元场景 / 背景原画'
          : (semPainterly
                ? '二次元厚涂 / CG 原画'
                : (isHighResArt ? '二次元插画 / CG 立绘' : '动漫截图 / 二次元'));
      preset = ContentPreset.anime;
      priorityChain = switch (priority) {
        PerformancePriority.quality =>
          isHighResArt
              ? const [
                  'digital-art-4x',
                  'realcugan-pro',
                  'realesrgan-x4plus-anime',
                  'realcugan-se',
                  'realesr-animevideov3',
                ]
              : const [
                  'realcugan-pro',
                  'realesrgan-x4plus-anime',
                  'digital-art-4x',
                  'realcugan-se',
                  'realesr-animevideov3',
                ],
        PerformancePriority.balanced => const [
          'realcugan-se',
          'realesrgan-x4plus-anime',
          'realcugan-pro',
          'realesr-animevideov3',
        ],
        PerformancePriority.speed => const [
          'realesr-animevideov3',
          'realcugan-se',
          'anime4k-v4',
          'realcugan-pro',
        ],
      };
      final detailNote = effectiveIllustrationLock
          ? '绘画软件原稿'
          : semBackground
          ? '二次元手绘场景与光影层次'
          : semPainterly
          ? '厚涂笔触与光影渐变'
          : sem != null
          ? '二次元线条与色块特征'
          : '平涂色块与轮廓特征';
      reason = switch (priority) {
        PerformancePriority.quality =>
          isHighResArt
              ? '[质量] $detailNote · 强化笔触与光影层次，避免过度涂抹'
              : '[质量] $detailNote · 锐化干净线条并抑制色带与锯齿',
        PerformancePriority.balanced =>
          '[平衡] $detailNote · 兼顾线条锐度、色块纯净与出图速度',
        PerformancePriority.speed =>
          '[速度] $detailNote · 轻量动漫引擎极速放大，低显存占用',
      };
    } else if (isVintageOldPhoto) {
      final hasVintagePortrait = sem != null
          ? isHumanPortrait
          : visual.skinRatio >= 0.08;
      sceneKey = 'image_vintage_old_photo';
      sceneLabel = isSepiaVintagePhoto
          ? (hasVintagePortrait ? '泛黄老照片（人像）' : '泛黄 / 棕褐老照片')
          : (isBwVintagePhoto
                ? (hasVintagePortrait ? '黑白老照片（人像）' : '黑白历史老照片')
                : (hasVintagePortrait ? '褪色老照片（人像）' : '褪色历史老照片'));
      preset = ContentPreset.photo;
      priorityChain = switch (priority) {
        PerformancePriority.quality => const [
          '4x-nmkd-siax',
          'realplksr-4x',
          'realesrgan-x4plus',
          'high-fidelity-4x',
          'remacri-4x',
          '4x-lsdir',
          'ultrasharp-4x',
        ],
        PerformancePriority.balanced => const [
          'realplksr-4x',
          'realesrgan-x4plus',
          '4x-nmkd-siax',
          'ultramix-balanced-4x',
          'realesr-general-wdn-v3',
        ],
        PerformancePriority.speed => const [
          'realesr-general-wdn-v3',
          'upscayl-lite-4x',
          'realesrgan-x4plus',
        ],
      };
      final hasScratches = visual.scratchImpulseRatio >= 0.008;
      final toneTag = isSepiaVintagePhoto
          ? (hasScratches ? '棕褐泛黄与划痕颗粒' : '棕褐泛黄与暗部褪色')
          : (isBwVintagePhoto
                ? (visual.lumaP5 >= 22 ? '黑白银盐颗粒与暗部泛灰' : '黑白银盐颗粒')
                : '色彩褪化与低反差');
      reason = switch (priority) {
        PerformancePriority.quality =>
          '[质量] 检测到$toneTag · 优先抗退化去颗粒重建，减少噪点回混',
        PerformancePriority.balanced =>
          '[平衡] 检测到$toneTag · 稳定抑制颗粒斑点并重塑细节',
        PerformancePriority.speed =>
          '[速度] 检测到$toneTag · 轻量去噪修复，兼顾速度与观感',
      };
    } else if (isHeavyCompressedPhoto) {
      sceneKey = 'image_compressed_photo';
      sceneLabel = '低分 / 重压缩实拍图';
      preset = ContentPreset.photo;
      priorityChain = switch (priority) {
        PerformancePriority.quality => const [
          '4x-nmkd-siax',
          '4x-lsdir',
          'ultrasharp-4x',
          'realesrgan-x4plus',
          'realesr-general-wdn-v3',
        ],
        PerformancePriority.balanced => const [
          'realesrgan-x4plus',
          'ultramix-balanced-4x',
          '4x-lsdir',
          'realesr-general-wdn-v3',
        ],
        PerformancePriority.speed => const [
          'realesr-general-wdn-v3',
          'upscayl-lite-4x',
          'realesrgan-x4plus',
        ],
      };
      reason = switch (priority) {
        PerformancePriority.quality =>
          '[质量] 检测到低码率块效应 · 优先抹平压缩伪影并重塑自然纹理',
        PerformancePriority.balanced =>
          '[平衡] 检测到低码率压缩 · 平衡去除马赛克与出图效率',
        PerformancePriority.speed =>
          '[速度] 检测到低码率压缩 · 轻量去噪引擎快速提清',
      };
    } else if (isHugeImageInSpeed) {
      sceneKey = 'image_photo_huge';
      sceneLabel = '高像素实拍大图';
      preset = ContentPreset.photo;
      priorityChain = const [
        'upscayl-lite-4x',
        'realesr-general-wdn-v3',
        'realesrgan-x4plus',
      ];
      reason =
          '[速度] ${media.megapixels.toStringAsFixed(1)}MP 高像素大图 · 轻量引擎控显存提速，保留原片观感';
    } else {
      sceneKey = isHumanPortrait
          ? 'image_photo_portrait'
          : 'image_photo_general';
      sceneLabel = '写实照片 / 实拍素材';
      preset = ContentPreset.photo;
      priorityChain = switch (priority) {
        PerformancePriority.quality => const [
          'high-fidelity-4x',
          'realplksr-4x',
          'remacri-4x',
          '4x-nomos8k-sc',
          '4x-lsdir',
          'ultrasharp-4x',
          'realesrgan-x4plus',
          'ultramix-balanced-4x',
        ],
        PerformancePriority.balanced => const [
          'realplksr-4x',
          'ultramix-balanced-4x',
          'realesrgan-x4plus',
          'remacri-4x',
          'high-fidelity-4x',
          'upscayl-lite-4x',
        ],
        PerformancePriority.speed => const [
          'upscayl-lite-4x',
          'realesr-general-wdn-v3',
          'realesrgan-x4plus',
          'ultrasharp-4x',
        ],
      };
      // Use visual semantic subject after classifying a normal photograph;
      // filename hints apply ONLY when semantic vision is unavailable (`sem == null`)
      // to guarantee 100% invariance against deceptive filenames.
      final semArch =
          sem != null &&
          sem.bestClass == 'real_architecture' &&
          sem.bestClassProb >= 0.50;
      final semLandscape =
          sem != null &&
          sem.bestClass == 'real_landscape' &&
          sem.bestClassProb >= 0.55;
      if (isQuality) {
        final isPortraitSkin = isHumanPortrait;
        final allowNameHint = sem == null;
        final preferred = switch (lowerName) {
          _
              when (isPortraitSkin &&
                      (visual?.sheerDarkWeaveTiles ?? 0) >= 6 &&
                      (visual?.moireCoverageRatio ?? 0.0) >= 0.018) ||
                  (allowNameHint &&
                      RegExp(r'\b(fabric|textile|weave)\b|织物|面料|丝袜')
                          .hasMatch(lowerName)) =>
            '4x-lsdir',
          _
              when !isPortraitSkin &&
                  (semArch ||
                      (allowNameHint &&
                          RegExp(r'\b(architecture|building|product)\b|建筑|产品')
                              .hasMatch(lowerName))) =>
            'ultrasharp-4x',
          _
              when !isPortraitSkin &&
                  (semLandscape ||
                      (allowNameHint &&
                          !lowerName.contains('黑森林') &&
                          RegExp(r'\b(forest|landscape|nature)\b|森林|风景')
                              .hasMatch(lowerName))) =>
            '4x-nomos8k-sc',
          _
              when allowNameHint &&
                  !isPortraitSkin &&
                  RegExp(r'\b(hair|fur)\b|毛发|发丝').hasMatch(lowerName) =>
            'remacri-4x',
          _ => 'high-fidelity-4x',
        };
        priorityChain = [
          preferred,
          ...priorityChain.where((id) => id != preferred),
        ];
      }
      final semTag = (sem == null || sem.animeProb >= 0.50)
          ? null
          : switch (sem.bestClass) {
              'real_portrait' => '真人人像',
              'real_architecture' => '建筑实拍',
              'real_landscape' => '自然风景',
              'real_object_food' => '静物实拍',
              'real_animal' => '动物实拍',
              'ai_photo' => '写实影像',
              _ => '自然光影实拍',
            };
      final texNote = strongCameraPhoto
          ? '相机直出实拍'
          : semTag ?? (visual != null ? '连续自然色调' : '标准实拍照片');
      final qualityDetail = sceneKey == 'image_photo_portrait'
          ? '优先保真肤质、发丝与自然光影，避免塑料感'
          : semArch
          ? '强化直线结构与材质微纹理，边缘利落无重影'
          : semLandscape
          ? '精细还原植被、远景与自然层次'
          : '高保真重建自然材质，保留原片质感';
      reason = switch (priority) {
        PerformancePriority.quality => '[质量] $texNote · $qualityDetail',
        PerformancePriority.balanced =>
          '[平衡] $texNote · 兼顾真实质感还原与高效推理',
        PerformancePriority.speed =>
          '[速度] $texNote · 轻量实拍引擎快速提清，显存友好',
      };
    }

    // Stocking / high-frequency fabric moiré detection (non-vintage real photos & live videos).
    // Mutually exclusive with `isVintageOldPhoto` so monochrome film grain on aged prints
    // never collides with RGB fabric moiré or produces contradictory sceneKey/reason states.
    bool moireRiskDetected = false;
    double moireCoverage = 0.0;
    String moireConfidence = '';
    String moireHint = '';
    if (preset == ContentPreset.photo &&
        !isVintageOldPhoto &&
        visual != null) {
      final moireThresh =
          4 +
          activePolicy.moireClusterThresholdBias +
          (isHeavyCompressedPhoto && maxSide <= 480 ? 4 : 0);
      final hasStrongMoire =
          visual.moireClusterTiles >= moireThresh &&
          visual.moireCoverageRatio >= 0.015;
      final hasStockingFabricWithSkin =
          visual.skinRatio >= 0.07 &&
          visual.sheerDarkWeaveTiles >= (moireThresh + 2) &&
          visual.moireCoverageRatio >= 0.018;
      if (hasStrongMoire || hasStockingFabricWithSkin) {
        moireRiskDetected = true;
        moireCoverage = visual.moireCoverageRatio.clamp(0.015, 0.95);
        final highConf =
            visual.moireClusterTiles >= 7 ||
            (hasStrongMoire && hasStockingFabricWithSkin);
        moireConfidence = highConf ? '高风险' : '中风险';
        final pctStr = (moireCoverage * 100).toStringAsFixed(1);
        if (hasStockingFabricWithSkin) {
          moireHint =
              '检测到疑似丝袜 / 细密暗色织物网格与肤色过渡区域（约占画面 $pctStr%），直接超分易产生彩纹或波浪摩尔纹，是否去除大部分摩尔纹？';
        } else {
          moireHint =
              '检测到高频周期织物 / 摩尔纹干涉区域（约占画面 $pctStr%），建议在超分前先去摩尔纹以防伪影固化，是否开启？';
        }
        if (media.kind == MediaKind.image) {
          sceneKey = isHumanPortrait
              ? 'image_photo_portrait_moire'
              : 'image_photo_moire';
        }
      }
    }

    final noisy =
        preset == ContentPreset.photo &&
        !moireRiskDetected &&
        !isVintageOldPhoto &&
        visual != null &&
        visual.grain >= 7 &&
        visual.fine < .12 &&
        visual.moireClusterTiles < 3 &&
        visual.sheerDarkWeaveTiles < 3;
    if (noisy) {
      sceneKey = media.kind == MediaKind.video
          ? 'video_low_bitrate'
          : 'image_noisy_photo';
      final denoiser = isQuality ? '4x-nmkd-siax' : 'realesr-general-wdn-v3';
      priorityChain = [
        denoiser,
        ...priorityChain.where((id) => id != denoiser),
      ];
      final pTag = switch (priority) {
        PerformancePriority.quality => '[质量]',
        PerformancePriority.balanced => '[平衡]',
        PerformancePriority.speed => '[速度]',
      };
      reason = '$pTag 检测到较重随机噪点 · 优先抑噪并降低原图颗粒回混';
    }
    final byId = {for (final m in catalog) m.id: m};
    bool supports(String id) {
      if (scale == ScaleFactor.x1) return true;
      if (id == 'waifu2x-cunet') return scale == ScaleFactor.x2;
      if (id == 'realcugan-pro' && scale == ScaleFactor.x4) return false;
      final model = byId[id];
      if (model == null) return true;
      return supportsScale(model, scale);
    }

    final allowedCategories = preset == ContentPreset.photo
        ? const {'photo_sr'}
        : const {'anime_sr', 'shader', 'shader_sr'};

    final compatible = priorityChain.where(supports).toList();
    if (compatible.isNotEmpty) {
      if (compatible.first != priorityChain.first ||
          (isMonoManga && scale.value > 2)) {
        reason = '$reason（已自动适配 ${scale.value}× 原生支持模型）';
      }
      priorityChain = compatible;
    }

    // Contextual Bandit RL re-ranking: merge domain-expert prior rank with
    // learned local Q-values. On cold start (zero feedback), bonuses are 0.0
    // so the static priorityChain order is preserved 100% deterministically.
    final staticTopId = priorityChain.first;
    final candidates = <String>[...priorityChain];
    if (!activePolicy.isEmpty) {
      for (final m in catalog) {
        if (!candidates.contains(m.id) &&
            allowedCategories.contains(m.category) &&
            supports(m.id)) {
          final bonus = activePolicy.modelScoreBonus(
            sceneKey: sceneKey,
            priority: priority,
            scale: scale,
            modelId: m.id,
          );
          if (bonus > 0.10) {
            candidates.add(m.id);
          }
        }
      }
      final scored = <(String id, double score, int priorRank, double bonus)>[];
      for (int i = 0; i < candidates.length; i++) {
        final id = candidates[i];
        final prior = math.max(0.05, 1.0 - i * 0.14);
        final bonus = activePolicy.modelScoreBonus(
          sceneKey: sceneKey,
          priority: priority,
          scale: scale,
          modelId: id,
        );
        scored.add((id, prior + bonus, i, bonus));
      }
      scored.sort((a, b) {
        final cmp = b.$2.compareTo(a.$2);
        return cmp != 0 ? cmp : a.$3.compareTo(b.$3);
      });
      priorityChain = [for (final s in scored) s.$1];
    }

    // Honor session-excluded models (from explicit 👎) with strict 4-tier precedence:
    // (1) installed non-excluded in priorityChain,
    // (2) installed non-excluded same-category model in catalog,
    // (3) installed excluded in priorityChain,
    // (4) any installed same-category model in catalog.
    final nonExcludedChain = excludeModelIds.isEmpty
        ? priorityChain
        : priorityChain.where((id) => !excludeModelIds.contains(id)).toList();
    final excludedChain = excludeModelIds.isEmpty
        ? const <String>[]
        : priorityChain.where((id) => excludeModelIds.contains(id)).toList();
    if (excludeModelIds.isNotEmpty && nonExcludedChain.isNotEmpty) {
      priorityChain = [...nonExcludedChain, ...excludedChain];
    }

    final idealId = priorityChain.first;
    String? resolvedInstalled;
    bool isEligibleInstalled(String id) {
      final model = byId[id];
      return model != null &&
          model.isInstalled &&
          supportsScale(model, scale) &&
          allowedCategories.contains(model.category);
    }

    // Tier 1: non-excluded model in priorityChain
    for (final candidate in nonExcludedChain) {
      if (isEligibleInstalled(candidate)) {
        resolvedInstalled = candidate;
        break;
      }
    }
    // Tier 2: non-excluded same-category installed model anywhere in catalog
    if (resolvedInstalled == null && excludeModelIds.isNotEmpty) {
      resolvedInstalled = catalog
          .where(
            (m) =>
                m.isInstalled &&
                supportsScale(m, scale) &&
                allowedCategories.contains(m.category) &&
                !excludeModelIds.contains(m.id),
          )
          .map((m) => m.id)
          .firstOrNull;
    }
    // Tier 3: excluded model in priorityChain (fallback when no other installed option exists)
    if (resolvedInstalled == null) {
      for (final candidate in excludedChain) {
        if (isEligibleInstalled(candidate)) {
          resolvedInstalled = candidate;
          break;
        }
      }
    }
    // Tier 4: any installed same-category model in catalog
    resolvedInstalled ??= catalog
        .where(
          (m) =>
              m.isInstalled &&
              supportsScale(m, scale) &&
              allowedCategories.contains(m.category),
        )
        .map((m) => m.id)
        .firstOrNull;
    // If no matching-category model is installed, keep `appliedId = idealId` so UI
    // prompts downloading the recommended photo model (and engine falls back to Lanczos).
    final appliedId = resolvedInstalled ?? idealId;

    final appliedRlBonus = activePolicy.modelScoreBonus(
      sceneKey: sceneKey,
      priority: priority,
      scale: scale,
      modelId: appliedId,
    );
    final appliedRlVisits = activePolicy.actionVisits(
      sceneKey: sceneKey,
      priority: priority,
      scale: scale,
      modelId: appliedId,
    );
    final rlPromotedModel = idealId != staticTopId && !activePolicy.isEmpty;

    final idealEntry = byId[idealId];
    final appliedEntry = byId[appliedId];

    // Full 8D content-aware texture & post-processing profile matching the exact
    // GPU/CPU shader math in `postprocess_vk.cpp`:
    //   - `clarity`: mid-freq local contrast (safe shadow/highlight lift, zero 1px noise boost)
    //   - `unsharp`: ±1.5 dead-zone USM (ignores flat noise, crisps true texture/edges)
    //   - `detail`: non-edge micro-texture boost (ONLY on clean non-portrait/non-cel scenes)
    //   - `edge`: strong-edge lineart sharpening (ONLY anime/manga/architecture, never portraits/noise)
    //   - `sharpen`: global 5x5 USM (suppressed on noisy/vintage/moire/compressed inputs)
    //   - `denoise`: 5x5 edge-preserving bilateral pre-filter (engages smoothly on grain/blocks)
    double round2(double v) => (v * 100.0).round() / 100.0;
    final bool isBitratePoor = isBitrateLimited(media);
    final bool semArch =
        sem != null && sem.animeProb < 0.50 && sem.bestClass == 'real_architecture';
    final bool semLandscape =
        sem != null && sem.animeProb < 0.50 && sem.bestClass == 'real_landscape';
    final bool semAnimal =
        sem != null && sem.animeProb < 0.50 && sem.bestClass == 'real_animal';

    DetailTuning base;
    double baseSharpen;
    double baseDenoise;
    if (visual == null) {
      base = const DetailTuning();
      baseSharpen = 0.12;
      baseDenoise = 0.0;
    } else if (moireRiskDetected) {
      // Fabric/stocking moiré: never harden periodic weave with USM/detail/edge.
      base = const DetailTuning(
        ai: 0.70,
        texture: 0.45,
        clarity: 0.05,
        unsharp: 0.0,
        detail: 0.0,
        edge: 0.0,
      );
      baseSharpen = 0.04;
      baseDenoise = visual.grain >= 5.0 ? 0.10 : 0.0;
    } else if (isMonoManga) {
      // Crisp ink lineart without blurry LR bleed or global USM white halos.
      base = DetailTuning(
        ai: 0.86,
        texture: 0.28,
        clarity: 0.04,
        unsharp: 0.04,
        detail: 0.0,
        edge: (0.14 + (visual.outline * 0.25).clamp(0.0, 0.06)).clamp(0.14, 0.20),
      );
      baseSharpen = 0.0;
      baseDenoise = visual.grain >= 6.5 ? 0.08 : 0.0;
    } else if (preset != ContentPreset.photo) {
      // Perception-first anime: keep neural SR crisp (high ai), eliminate white USM halos.
      final degradedAnime = visual.grain >= 5.5 || isBitratePoor;
      final cleanCel = visual.celPurity >= 0.45;
      if (degradedAnime) {
        base = const DetailTuning(
          ai: 0.84,
          texture: 0.22,
          clarity: 0.05,
          unsharp: 0.04,
          detail: 0.0,
          edge: 0.10,
        );
        baseSharpen = 0.0;
        baseDenoise = ((visual.grain - 4.0) * 0.025).clamp(0.06, 0.14);
      } else if (cleanCel) {
        base = DetailTuning(
          ai: 0.84,
          texture: 0.34,
          clarity: 0.04,
          unsharp: 0.05,
          detail: 0.0,
          edge: (0.08 + (visual.outline * 0.20).clamp(0.0, 0.04)).clamp(
            0.08,
            0.12,
          ),
        );
        baseSharpen = 0.03;
        baseDenoise = 0.0;
      } else {
        // Painterly / rich-gradient anime illustration
        base = DetailTuning(
          ai: 0.82,
          texture: 0.38,
          clarity: 0.05,
          unsharp: 0.06,
          detail: visual.grain < 3.5 ? 0.04 : 0.0,
          edge: 0.06,
        );
        baseSharpen = 0.04;
        baseDenoise = 0.0;
      }
    } else if (isVintageOldPhoto) {
      // Perception-first old photo: let neural denoiser reconstruct cleanly (high ai),
      // avoid waxy heavy denoise, keep eyes/fabric alive via dead-zone luma unsharp & gentle clarity.
      final faded =
          visual.lumaP5 >= 22 || (visual.lumaP95 - visual.lumaP5) < 185;
      base = DetailTuning(
        ai: 0.78,
        texture: 0.28,
        clarity: faded ? 0.08 : 0.05,
        unsharp: 0.08,
        detail: 0.0,
        edge: 0.0,
      );
      baseSharpen = 0.03;
      baseDenoise = ((visual.grain - 3.0) * 0.025 +
              (visual.scratchImpulseRatio >= 0.01 ? 0.03 : 0.0))
          .clamp(0.06, 0.12);
    } else if (visual.grain >= 7.0) {
      // Perception-first noisy photo: high ai lets neural denoiser clean without watercolor smear;
      // dead-zone unsharp preserves real edges while controlled bilateral denoise clears flat grain.
      base = const DetailTuning(
        ai: 0.78,
        texture: 0.24,
        clarity: 0.06,
        unsharp: 0.08,
        detail: 0.0,
        edge: 0.0,
      );
      baseSharpen = 0.0;
      baseDenoise = (0.12 + (visual.grain - 7.0) * 0.015).clamp(0.12, 0.18);
    } else if (isHeavyCompressedPhoto || isBitratePoor) {
      // Perception-first compressed JPEG / low-bitrate video: crisp neural deblocking + natural micro-contrast.
      base = const DetailTuning(
        ai: 0.78,
        texture: 0.26,
        clarity: 0.07,
        unsharp: 0.08,
        detail: 0.0,
        edge: 0.0,
      );
      baseSharpen = 0.02;
      baseDenoise = (0.08 +
              ((visual.blockiness - 1.15) * 0.15).clamp(0.0, 0.05) +
              ((visual.grain - 4.5) * 0.015).clamp(0.0, 0.04))
          .clamp(0.08, 0.14);
    } else if (isHumanPortrait) {
      // Perception-first human portrait: crisp eyes/hair, natural skin pores, zero edge haloing.
      final softPortrait = visual.sharpness < 0.24 && visual.fine < 0.20;
      base = DetailTuning(
        ai: softPortrait ? 0.78 : (visual.fine >= 0.20 ? 0.68 : 0.74),
        texture: softPortrait ? 0.56 : (visual.fine >= 0.20 ? 0.74 : 0.68),
        clarity: 0.04,
        unsharp: softPortrait ? 0.10 : 0.08,
        detail: visual.grain < 3.8 ? 0.04 : 0.0,
        edge: 0.0,
      );
      baseSharpen = visual.grain >= 4.2 ? 0.04 : 0.08;
      baseDenoise = visual.grain >= 4.5
          ? ((visual.grain - 4.2) * 0.03).clamp(0.05, 0.12)
          : 0.0;
    } else {
      // Perception-first clean photo: crisp, punchy, halo-free natural rendering.
      final softPhoto = visual.sharpness < 0.24 && visual.fine < 0.20;
      base = DetailTuning(
        ai: visual.fine >= 0.20 ? 0.62 : (softPhoto ? 0.78 : 0.74),
        texture: visual.fine >= 0.20 ? 0.80 : (softPhoto ? 0.56 : 0.70),
        clarity: (0.05 +
                (semLandscape || semArch ? 0.02 : 0.0) +
                (softPhoto ? 0.03 : 0.0))
            .clamp(0.04, 0.10),
        unsharp: (0.08 +
                (softPhoto ? 0.04 : 0.0) +
                (semArch ? 0.02 : 0.0))
            .clamp(0.06, 0.14),
        detail: visual.grain < 4.0
            ? (semAnimal || semLandscape || visual.fine >= 0.16 ? 0.06 : 0.04)
            : 0.0,
        edge: semArch ? 0.06 : 0.0,
      );
      baseSharpen = visual.grain >= 4.5
          ? 0.04
          : (softPhoto ? 0.10 : 0.08);
      baseDenoise = visual.grain >= 4.5
          ? ((visual.grain - 4.2) * 0.03).clamp(0.05, 0.12)
          : 0.0;
    }
    // Compensate for model choice without increasing the number of passes.
    // Stronger preservation on clean material at large output scales.
    final clean =
        visual != null &&
        !moireRiskDetected &&
        !isVintageOldPhoto &&
        visual.grain < 7 &&
        !isHeavyCompressedPhoto &&
        !isBitratePoor;
    final bias = !clean || scale == ScaleFactor.x1
        ? 0.0
        : (scale.value - 2) * .025 +
              switch (priority) {
                PerformancePriority.quality => 0.0,
                PerformancePriority.balanced => .02,
                PerformancePriority.speed => .04,
              };
    final baseTuning = DetailTuning(
      ai: round2((base.ai - bias).clamp(0.15, 0.95)),
      texture: round2((base.texture + bias).clamp(0.05, 0.95)),
      clarity: round2(base.clarity.clamp(0.0, 0.40)),
      unsharp: round2(base.unsharp.clamp(0.0, 0.40)),
      detail: round2(base.detail.clamp(0.0, 0.40)),
      edge: round2(base.edge.clamp(0.0, 0.40)),
    );
    baseSharpen = round2(baseSharpen.clamp(0.0, 0.35));
    baseDenoise = round2(baseDenoise.clamp(0.0, 0.45));

    final rlTuning = activePolicy.tuningAdjustment(sceneKey);
    final hasRlTuning =
        rlTuning.samples > 0 &&
        (rlTuning.aiDelta.abs() >= 0.015 ||
            rlTuning.textureDelta.abs() >= 0.015 ||
            rlTuning.clarityDelta.abs() >= 0.015 ||
            rlTuning.unsharpDelta.abs() >= 0.015 ||
            rlTuning.detailDelta.abs() >= 0.015 ||
            rlTuning.edgeDelta.abs() >= 0.015 ||
            rlTuning.sharpenDelta.abs() >= 0.015 ||
            rlTuning.denoiseDelta.abs() >= 0.015);
    final tuning = hasRlTuning
        ? DetailTuning(
            ai: round2((baseTuning.ai + rlTuning.aiDelta).clamp(0.15, 0.95)),
            texture: round2(
              (baseTuning.texture + rlTuning.textureDelta).clamp(0.05, 0.95),
            ),
            clarity: round2(
              (baseTuning.clarity + rlTuning.clarityDelta).clamp(0.0, 0.55),
            ),
            unsharp: round2(
              (baseTuning.unsharp + rlTuning.unsharpDelta).clamp(0.0, 0.55),
            ),
            detail: round2(
              (baseTuning.detail + rlTuning.detailDelta).clamp(0.0, 0.55),
            ),
            edge: round2(
              (baseTuning.edge + rlTuning.edgeDelta).clamp(0.0, 0.55),
            ),
          )
        : baseTuning;
    final calibratedSharpen = hasRlTuning
        ? round2((baseSharpen + rlTuning.sharpenDelta).clamp(0.0, 0.45))
        : baseSharpen;
    final calibratedDenoise = hasRlTuning
        ? round2((baseDenoise + rlTuning.denoiseDelta).clamp(0.0, 0.50))
        : baseDenoise;

    final rlApplied =
        rlPromotedModel ||
        rlFlippedScene ||
        hasRlTuning ||
        (appliedRlVisits >= 1 && appliedRlBonus >= 0.20);
    final rlNote = rlPromotedModel
        ? '已按你的历史偏好强化调整模型'
        : rlFlippedScene
        ? '已按你的历史纠正校准场景识别'
        : hasRlTuning
        ? '已融合你的历史纹理与后处理偏好'
        : (appliedRlVisits >= 1 && appliedRlBonus >= 0.20)
        ? '已通过 $appliedRlVisits 次历史反馈验证'
        : '';

    final vintagePortraitHit =
        isVintageOldPhoto &&
        (sem != null ? isHumanPortrait : visual.skinRatio >= 0.08);
    // Real-human CodeFormer restoration must ONLY be suggested on photographic
    // human portraits, never on 2D anime, food, pets, landscapes, or buildings.
    final suggestFace =
        media.kind == MediaKind.image &&
        preset == ContentPreset.photo &&
        (isHumanPortrait || vintagePortraitHit);
    // Old-photo scratch & fade restoration is derived from `sceneKey` as single source
    // of truth so sceneKey, reason, and restoration flags can never contradict each other.
    final suggestOldPhoto =
        media.kind == MediaKind.image && sceneKey == 'image_vintage_old_photo';
    final rawSuggestedScratch = (() {
      if (!suggestOldPhoto || visual == null) return 0.65;
      if (visual.scratchImpulseRatio >= 0.015) return 0.78;
      if (visual.scratchImpulseRatio >= 0.008 || visual.grain >= 3.0) {
        return 0.68;
      }
      return 0.55;
    })();
    final rawSuggestedTone = (() {
      if (!suggestOldPhoto) return 0.55;
      if (isSepiaVintagePhoto) return visual.lumaP5 >= 30 ? 0.68 : 0.60;
      if (isFadedVintageColorPhoto) return 0.65;
      if (isBwVintagePhoto) return visual.lumaP5 >= 25 ? 0.55 : 0.42;
      return 0.50;
    })();
    final rawSuggestedFaceW = isVintageOldPhoto
        ? 0.45
        : (isHeavyCompressedPhoto ? 0.55 : 0.65);
    final suggestedScratch = activePolicy.learnedOldPhotoScratch != null
        ? round2(
            (rawSuggestedScratch * 0.55 +
                    activePolicy.learnedOldPhotoScratch! * 0.45)
                .clamp(0.15, 0.95),
          )
        : rawSuggestedScratch;
    final suggestedTone = activePolicy.learnedOldPhotoTone != null
        ? round2(
            (rawSuggestedTone * 0.55 + activePolicy.learnedOldPhotoTone! * 0.45)
                .clamp(0.10, 0.95),
          )
        : rawSuggestedTone;
    final suggestedFaceW = activePolicy.learnedFaceFidelityW != null
        ? round2(
            (rawSuggestedFaceW * 0.50 +
                    activePolicy.learnedFaceFidelityW! * 0.50)
                .clamp(0.15, 0.90),
          )
        : rawSuggestedFaceW;
    final oldPhotoHint = (() {
      if (!suggestOldPhoto) return '';
      if (isSepiaVintagePhoto) {
        final monoPct = (visual.tintedMonoRatio * 100).round();
        final impPct = (visual.scratchImpulseRatio * 100).toStringAsFixed(1);
        final fadeNote = visual.lumaP5 >= 25 ? ' · 暗部泛灰褪色' : '';
        return '实测为泛黄/棕褐老照片（单色轴聚合 $monoPct% · 颗粒/裂纹脉冲 $impPct%$fadeNote），建议开启去划痕与褪色还原${suggestFace ? "并联动五官精修" : ""}。';
      }
      if (isBwVintagePhoto) {
        final fadeNote = visual.lumaP5 >= 22 ? ' · 暗部褪色泛灰' : '';
        return '实测为黑白历史老照片（银盐颗粒 ${visual.grain.toStringAsFixed(1)}$fadeNote），开启后将先去白点划痕并锁定零偏色恢复反差。';
      }
      if (isFadedVintageColorPhoto) {
        return '实测画面存在明显褪色低反差与泛黄老化，建议开启老照片去划痕与色阶还原。';
      }
      return '检测到低分辨率 / 重压缩受损实拍，可按需开启去划痕/色阶还原与五官重建。';
    })();

    // Intelligent opt-in of zero-artifact quality boosters in Quality mode for static images:
    // - 2x TTA self-ensemble for <= 2.5 MP static images (keeps large photos & Speed/Balanced fast)
    // - Complementary in-memory model weight blend when both models are already installed
    final ttaEligible =
        media.kind == MediaKind.image &&
        isQuality &&
        scale != ScaleFactor.x1 &&
        pixels > 0 &&
        pixels <= 2500000 &&
        !appliedId.endsWith('-onnx') &&
        appliedId != 'anime4k-v4';
    final learnedTta = activePolicy.learnedTtaMode;
    final recTta = !ttaEligible ? 0 : (learnedTta ?? 2);
    final (rawBlendId, rawBlendAlpha) = _pickRecommendedBlend(
      media: media,
      priority: priority,
      scale: scale,
      preset: preset,
      sceneKey: sceneKey,
      appliedId: appliedId,
      byId: byId,
    );
    final recBlendId = activePolicy.prefersDisableAutoBlend ? '' : rawBlendId;
    final recBlendAlpha = (recBlendId.isNotEmpty &&
            activePolicy.learnedBlendAlpha != null)
        ? round2(
            (rawBlendAlpha * 0.45 + activePolicy.learnedBlendAlpha! * 0.55)
                .clamp(0.10, 0.65),
          )
        : rawBlendAlpha;

    return SmartModelRecommendation(
      suggestedTuning: tuning,
      baseSuggestedTuning: baseTuning,
      suggestedSharpen: calibratedSharpen,
      baseSuggestedSharpen: baseSharpen,
      suggestedDenoise: calibratedDenoise,
      baseSuggestedDenoise: baseDenoise,
      sceneLabel: sceneLabel,
      sceneKey: sceneKey,
      sceneConfidence: sceneConfidence,
      animeLogit: calibratedAnimeLogit,
      featureVector: features,
      scale: scale,
      recommendedPreset: preset,
      appliedPriority: priority,
      idealUpscaleModelId: idealId,
      appliedUpscaleModelId: appliedId,
      idealModelName: idealEntry?.name ?? idealId,
      appliedModelName: appliedEntry?.name ?? appliedId,
      recommendedInterpFactor: interp,
      recommendedDedup: dedup,
      reason: reason,
      idealNeedsDownload: idealEntry != null && !idealEntry.isInstalled,
      moireRiskDetected: moireRiskDetected,
      moireCoverageRatio: moireCoverage,
      moireConfidenceLabel: moireConfidence,
      moireHint: moireHint,
      suggestFaceRestore: suggestFace,
      suggestOldPhotoRestore: suggestOldPhoto,
      oldPhotoHint: oldPhotoHint,
      suggestedOldPhotoScratchStrength: suggestedScratch,
      suggestedOldPhotoToneStrength: suggestedTone,
      suggestedFaceFidelityW: suggestedFaceW,
      recommendedTtaMode: recTta,
      recommendedBlendModelId: recBlendId,
      recommendedBlendAlpha: recBlendAlpha,
      semanticSampleCount: visual?.semantic?.sampledFrames ?? 0,
      learnedMoireStrength: activePolicy.learnedMoireStrength,
      lockedByMetadata: lockedByMetadata,
      rlApplied: rlApplied,
      rlVisits: appliedRlVisits,
      rlNote: rlNote,
    );
  }

  /// Picks a complementary installed secondary model for in-memory weight blending
  /// on static images. Vintage / degraded old photos engage in BOTH Quality and Balanced
  /// modes (matching RRDB/ESRGAN weight blending runs at 1.0x speed with zero overhead).
  static (String, double) _pickRecommendedBlend({
    required MediaSpec media,
    required PerformancePriority priority,
    required ScaleFactor scale,
    required ContentPreset preset,
    required String sceneKey,
    required String appliedId,
    required Map<String, ModelEntryView> byId,
  }) {
    final isOldPhotoScene =
        sceneKey == 'image_vintage_old_photo' ||
        sceneKey == 'image_compressed_photo';
    final allowBlend = priority == PerformancePriority.quality ||
        (isOldPhotoScene && priority == PerformancePriority.balanced);
    if (media.kind != MediaKind.image ||
        !allowBlend ||
        scale == ScaleFactor.x1 ||
        appliedId.endsWith('-onnx') ||
        appliedId == 'anime4k-v4') {
      return ('', 0.28);
    }
    List<String> candidates;
    double alpha;
    if (isOldPhotoScene) {
      candidates = const [
        'high-fidelity-4x',
        'remacri-4x',
        'realesrgan-x4plus',
        '4x-nmkd-siax',
      ];
      alpha = 0.28;
    } else if (preset == ContentPreset.photo) {
      candidates = appliedId == 'high-fidelity-4x'
          ? const ['remacri-4x', '4x-nomos8k-sc', 'ultrasharp-4x']
          : const ['high-fidelity-4x', 'remacri-4x', 'ultrasharp-4x'];
      alpha = 0.25;
    } else if (sceneKey == 'image_anime_art' ||
        sceneKey == 'image_anime_screen') {
      candidates = const [
        'realesrgan-x4plus-anime',
        'digital-art-4x',
        'realcugan-pro',
      ];
      alpha = 0.25;
    } else {
      return ('', 0.28);
    }
    for (final id in candidates) {
      if (id == appliedId) continue;
      final m = byId[id];
      if (m != null && m.isInstalled) {
        return (id, alpha);
      }
    }
    return ('', 0.28);
  }

  /// Fast pure-Dart binary header check (<1ms) on the first 64 KB to detect camera EXIF/XMP
  /// vs 2D illustration software tags (Clip Studio / SAI / Procreate / NovelAI).
  static Future<_HeaderHints> _inspectHeaderMetadata(MediaSpec media) async {
    if (media.kind != MediaKind.image) {
      return const _HeaderHints(
        hasCameraExif: false,
        hasIllustrationSoftware: false,
      );
    }
    try {
      final file = File(media.path);
      if (!file.existsSync()) {
        return const _HeaderHints(
          hasCameraExif: false,
          hasIllustrationSoftware: false,
        );
      }
      final raf = await file.open();
      Uint8List head;
      try {
        head = await raf.read(65536);
      } finally {
        await raf.close();
      }
      // Scope metadata scan to actual EXIF APP1 (`Exif\0\0`), XMP (`ns.adobe.com/xap`),
      // or PNG text chunks (`tEXt`/`iTXt`) instead of arbitrary binary payload bytes.
      final segments = <String>[];
      // 1. JPEG APP1 markers (0xFF 0xE1)
      if (head.length >= 4 && head[0] == 0xFF && head[1] == 0xD8) {
        int pos = 2;
        while (pos + 4 <= head.length) {
          if (head[pos] != 0xFF) break;
          final marker = head[pos + 1];
          if (marker == 0xDA || marker == 0xD9) break; // SOS / EOI
          if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
            pos += 2;
            continue;
          }
          final segLen = (head[pos + 2] << 8) | head[pos + 3];
          if (segLen < 2 || pos + 2 + segLen > head.length) break;
          if (marker == 0xE1 || marker == 0xFE) {
            final slice = head.sublist(pos + 4, pos + 2 + segLen);
            segments.add(
              String.fromCharCodes(
                slice.map((b) => (b >= 32 && b <= 126) ? b : 32),
              ),
            );
          }
          pos += 2 + segLen;
        }
      } else {
        // PNG / WebP / TIFF: decode printable ASCII from header window
        final rawAscii = String.fromCharCodes(
          head.map((b) => (b >= 32 && b <= 126) ? b : 32),
        );
        if (rawAscii.contains('Exif') ||
            rawAscii.contains('xmp') ||
            rawAscii.contains('tEXt') ||
            rawAscii.contains('iTXt')) {
          segments.add(rawAscii);
        }
      }

      final metaText = segments.join(' ');
      if (metaText.isEmpty) {
        return const _HeaderHints(
          hasCameraExif: false,
          hasIllustrationSoftware: false,
        );
      }

      final hasIllustration = RegExp(
        r'(Clip Studio|CELSYS|PaintTool SAI|Procreate|NovelAI|Live2D|ibisPaint|MediBang|Krita|Aseprite|Spine)',
        caseSensitive: false,
      ).hasMatch(metaText);

      final hasExifBlock =
          metaText.contains('Exif') ||
          metaText.contains('http://ns.adobe.com/xap');
      // Only genuine optical camera/make tags qualify as camera EXIF — omit generic
      // `DateTimeOriginal` which scanners, screenshots, and photo editors routinely emit.
      final hasCameraBrandOrTag = RegExp(
        r'\b(Canon|Nikon|Sony|Fujifilm|Hasselblad|Leica|Olympus|Panasonic|Pentax|iPhone|Xiaomi|Huawei|Honor|OPPO|vivo|OnePlus|Samsung|Google Pixel|ExposureTime|FNumber|ISOSpeedRatings|FocalLength|LensModel)\b',
        caseSensitive: false,
      ).hasMatch(metaText);

      return _HeaderHints(
        hasCameraExif: hasExifBlock && hasCameraBrandOrTag,
        hasIllustrationSoftware: hasIllustration,
      );
    } catch (_) {
      return const _HeaderHints(
        hasCameraExif: false,
        hasIllustrationSoftware: false,
      );
    }
  }

  static const int _maxCacheEntries = 1024;

  static double _animeLogit(_VisualMetrics visual) {
    // Monochromatic smooth photographic sky washes (volcano sunset, aurora borealis)
    // or isolated bright objects on neutral studio backdrops (`vividRatio < 0.45`):
    // high saturation confined to 1-2 hue bins with zero ink/lineart/celStep structure.
    final isSingleHueSkyWash =
        (visual.vividHueBins <= 1 ||
            (visual.vividHueTop2Mass >= 0.90 &&
                (visual.highVividRatio < 0.20 || visual.vividRatio < 0.45))) &&
        visual.outline < 0.010 &&
        visual.celStepRatio < 0.010 &&
        visual.colorRidgeRatio < 0.018 &&
        visual.inkEdgeRatio < 0.015;

    // White/studio-sweep product & food photography with zero drawn contours:
    // outer 16px border is bright studio backdrop and the entire image lacks lineart.
    final isStudioBackdropNoLineart =
        visual.warmPaperRatio >= 0.45 &&
        visual.borderWarmPaperRatio >= 0.75 &&
        visual.outline < 0.008 &&
        visual.inkEdgeRatio < 0.012 &&
        visual.celStepRatio < 0.008 &&
        visual.colorRidgeRatio < 0.015;

    // Full-color comic/4koma with bold black outlines & calm paper interior:
    // dense black comic lines in the center crop inflate global `grain`, so use `paperGrain`.
    // Strictly above 482-portrait maxima (`outline > 0.0383`, `highVivid > 0.080`).
    final hasCleanComicInk =
        visual.outline >= 0.045 &&
        visual.paperGrain <= 2.0 &&
        visual.q25TileCelPurity >= 0.22 &&
        visual.patchCelPurity >= 0.35 &&
        visual.highVividRatio >= 0.08 &&
        visual.vividRatio >= 0.24;

    // Paper-backed colored/watercolor illustration on bright paper (e.g. h6_008):
    // uses `paperGrain` because global `grain` excludes >250 white paper pixels.
    final hasPaperLineart =
        visual.warmPaperRatio >= 0.55 &&
        visual.lowSatRatio >= 0.72 &&
        visual.outline >= 0.025 &&
        visual.top16PaletteMass >= 0.78 &&
        visual.celPurity >= 0.55 &&
        visual.exactFlatRatio >= 0.42 &&
        visual.paperGrain < 3.0;

    // Classic ultra-flat cel animation (strictly above 482-portrait max celPurity=0.777)
    // where vintage muted colors sit just shy of individual binary anchor thresholds.
    final hasFlatCelComposite =
        visual.celPurity >= 0.78 &&
        visual.exactFlatRatio >= 0.65 &&
        visual.softGradRatio <= 0.20 &&
        visual.top16PaletteMass >= 0.78 &&
        visual.grain <= 1.5 &&
        (visual.outline >= 0.0085 ||
            visual.celStepRatio >= 0.0095 ||
            visual.colorRidgeRatio >= 0.016);

    final hasDarkInk = visual.inkEdgeRatio >= 0.020;
    final hasOutline =
        visual.outline >= 0.0115 && (visual.grain < 4.0 || hasCleanComicInk);
    final hasCelStep = visual.celStepRatio >= 0.0120 && visual.grain < 3.5;
    final hasColorRidge =
        visual.colorRidgeRatio >= 0.022 &&
        (visual.grain < 3.0 || hasCleanComicInk);
    final hasVivid =
        !isSingleHueSkyWash &&
        !isStudioBackdropNoLineart &&
        (visual.highVividRatio >= 0.12 ||
            visual.vividRatio >= 0.26 ||
            (visual.grain <= 1.5 &&
                visual.highVividRatio >= 0.075 &&
                visual.celPurity >= 0.62 &&
                visual.exactFlatRatio >= 0.50 &&
                visual.softGradRatio <= 0.30));
    final hasAnchor =
        hasDarkInk ||
        hasOutline ||
        hasCelStep ||
        hasColorRidge ||
        hasVivid ||
        hasFlatCelComposite ||
        hasPaperLineart ||
        hasCleanComicInk;

    // Continuous real-world photo shading (e.g. neon streets, blue stucco, dark lace/hair)
    // has dominant soft gradients and very few flat cel fills (<30% celPurity).
    // High-celStep soft-bokeh anime (strictly above 482-portrait max 0.0120) is exempted.
    final strongContinuousPhoto =
        (visual.celPurity < 0.30 &&
            visual.softGradRatio >= 0.44 &&
            !(visual.celStepRatio >= 0.0135 && visual.grain < 3.5)) ||
        (visual.celPurity < 0.45 &&
            visual.softGradRatio >= 0.38 &&
            visual.highVividRatio < 0.08 &&
            visual.celStepRatio < 0.012 &&
            visual.colorRidgeRatio < 0.028);

    // Textured real-world photography with moderate grain & continuous gradients
    // (e.g. vivid outdoor portraits/streets) even when saturation is high.
    final texturedContinuousPhoto =
        visual.celPurity < 0.42 &&
        visual.softGradRatio >= 0.44 &&
        visual.grain >= 1.8 &&
        visual.celStepRatio < 0.013;

    // Rich-gamut cluttered real/AI photographs (foliage, stripes, fur, water ripples):
    // wide color gamut, low palette concentration, high native-patch micro-texture,
    // and near-zero flat-flanked cel steps.
    final richGamutPhoto =
        !hasCleanComicInk &&
        visual.activeColorBins >= 380 &&
        visual.top16PaletteMass < 0.45 &&
        visual.celStepRatio < 0.0095 &&
        visual.patchMeanDiag >= 5.5 &&
        visual.vividRatio < 0.55 &&
        visual.inkEdgeRatio < 0.075;

    // Spatial flatness bimodality in non-human architectural/stone/macro photography:
    // smooth sky or studio bokeh lifts global celPurity, while the lower-quartile subject
    // tiles (`q25TileCelPurity <= 0.22`) contain dense real-world texture with muted chroma.
    final bimodalTexturedPhoto =
        visual.highVividRatio < 0.085 &&
        visual.activeColorBins >= 210 &&
        visual.q25TileCelPurity <= 0.22 &&
        (visual.celPurity - visual.q25TileCelPurity) >= 0.20 &&
        visual.inkEdgeRatio >= 0.020 &&
        visual.celStepRatio < 0.0155 &&
        visual.warmPaperRatio < 0.45 &&
        !hasPaperLineart &&
        !hasFlatCelComposite &&
        !hasCleanComicInk;

    // Low-chroma studio/vintage portraits (e.g. sepia backdrops or smooth indoor walls)
    // can exhibit high celPurity/top16/inkEdge at subject-background boundaries despite
    // lacking thin lineart, color-agnostic cel steps, or stylized anime chroma.
    // Gated on skinRatio >= 0.10 so achromatic lineart/sketches (e.g. strokes.png) stay safe.
    final lowChromaStudioPortrait =
        visual.skinRatio >= 0.10 &&
        visual.highVividRatio < 0.03 &&
        visual.outline < 0.012 &&
        visual.celStepRatio < 0.012 &&
        visual.colorRidgeRatio < 0.020;

    // Fine woven fabric portraits (e.g. herringbone tweed) generate high outline/ridge
    // energy without clean flat-flanked cel steps or anime chroma.
    final wovenFabricPortrait =
        visual.skinRatio >= 0.10 &&
        visual.highVividRatio < 0.05 &&
        visual.celStepRatio < 0.010 &&
        visual.exactFlatRatio < 0.35;

    double score = -2.20;
    if (hasAnchor && !lowChromaStudioPortrait && !isStudioBackdropNoLineart) {
      if (visual.celPurity >= 0.70 && visual.exactFlatRatio >= 0.45) {
        score += 1.45;
      } else if (visual.celPurity >= 0.56 && visual.exactFlatRatio >= 0.36) {
        score += 0.90;
      } else if (visual.celPurity >= 0.45 && visual.exactFlatRatio >= 0.28) {
        score += 0.45;
      }
      if (visual.top16PaletteMass >= 0.68) {
        score += 1.00;
      } else if (visual.top16PaletteMass >= 0.52 &&
          visual.activeColorBins <= 180) {
        score += 0.55;
      }
    } else if (!hasAnchor || isStudioBackdropNoLineart) {
      // Smooth studio walls / clean bokeh / white product sweeps without lineart
      // are photographic evidence, not 2D animation.
      score -= 0.90;
    }

    final strokeScale =
        (strongContinuousPhoto ||
            texturedContinuousPhoto ||
            richGamutPhoto ||
            bimodalTexturedPhoto ||
            wovenFabricPortrait)
        ? 0.25
        : 1.0;
    if (visual.inkEdgeRatio >= 0.032) {
      score += 1.05 * strokeScale;
    } else if (visual.inkEdgeRatio >= 0.020) {
      score += 0.55 * strokeScale;
    }
    if (visual.outline >= 0.022 && (visual.grain < 4.0 || hasCleanComicInk)) {
      score += 1.35 * strokeScale;
    } else if (visual.outline >= 0.0115 &&
        (visual.grain < 4.0 || hasCleanComicInk)) {
      score += 0.95 * strokeScale;
    }
    // Color-agnostic flat-flanked cel step edges & thin ridges catch modern colored/brown
    // anime lineart (where black-only inkEdgeRatio misses) while rejecting DSLR portraits.
    if (visual.celStepRatio >= 0.0145 && visual.grain < 3.5) {
      score += 1.20 * strokeScale;
    } else if (visual.celStepRatio >= 0.0115 && visual.grain < 3.5) {
      score += 0.75 * strokeScale;
    }
    if (visual.colorRidgeRatio >= 0.032 &&
        (visual.grain < 3.0 || hasCleanComicInk)) {
      score += 1.00 * strokeScale;
    } else if (visual.colorRidgeRatio >= 0.022 &&
        (visual.grain < 3.0 || hasCleanComicInk)) {
      score += 0.55 * strokeScale;
    }

    final vividScale =
        (strongContinuousPhoto ||
            texturedContinuousPhoto ||
            richGamutPhoto ||
            bimodalTexturedPhoto ||
            isSingleHueSkyWash ||
            isStudioBackdropNoLineart)
        ? 0.35
        : 1.0;
    if (visual.highVividRatio >= 0.20) {
      score += 1.30 * vividScale;
    } else if (visual.highVividRatio >= 0.12) {
      score += 0.80 * vividScale;
    } else if (visual.vividRatio >= 0.28) {
      score += 0.55 * vividScale;
    }

    // Bounded painterly vivid-sky / stylized 2D background boost (Makoto Shinkai / Ghibli):
    // supports both compact-palette skies (<=180 bins) and multi-hue (>=3 hue bins) clean skies.
    if (!isStudioBackdropNoLineart &&
        !isSingleHueSkyWash &&
        visual.grain <= 2.2 &&
        visual.highVividRatio >= 0.22 &&
        visual.exactFlatRatio >= 0.40 &&
        visual.top16PaletteMass >= 0.68 &&
        visual.activeColorBins <= 180 &&
        visual.skinRatio < 0.15) {
      score += 1.45;
    } else if (!isStudioBackdropNoLineart &&
        visual.grain <= 1.5 &&
        visual.highVividRatio >= 0.26 &&
        visual.vividRatio >= 0.62 &&
        visual.vividHueBins >= 3 &&
        visual.celPurity >= 0.45 &&
        visual.exactFlatRatio >= 0.40 &&
        visual.skinRatio < 0.10 &&
        visual.patchMeanDiag < 4.5) {
      score += 1.20;
    }

    // Clean modern cel anime with soft colored ink & moderate saturation (grain <= 1.5).
    if (!isSingleHueSkyWash &&
        !isStudioBackdropNoLineart &&
        visual.grain <= 1.5 &&
        visual.highVividRatio >= 0.075 &&
        visual.celPurity >= 0.58 &&
        visual.exactFlatRatio >= 0.45 &&
        visual.softGradRatio <= 0.32) {
      score += 0.75;
    }

    // Clean flat cel fills with crisp color-agnostic cel steps (above 482-portrait max 0.0120).
    if (visual.grain <= 1.5 &&
        visual.celStepRatio >= 0.0125 &&
        visual.celPurity >= 0.56 &&
        visual.exactFlatRatio >= 0.45) {
      score += 0.60;
    }

    // Uniformly flat pastel 2D illustration with crisp cel steps + thin ridges
    // (strictly above 482-portrait max celStepRatio=0.0120; excludes bimodal sky+stone photos).
    if (!bimodalTexturedPhoto &&
        visual.grain <= 1.5 &&
        visual.celStepRatio >= 0.0135 &&
        visual.colorRidgeRatio >= 0.025 &&
        visual.q25TileCelPurity >= 0.22) {
      score += 1.00;
    }

    // Zero-grain pastel cel anime with high native-patch cel purity & crisp cel steps.
    if (visual.grain <= 0.5 &&
        visual.celStepRatio >= 0.0125 &&
        visual.patchCelPurity >= 0.72 &&
        visual.celPurity >= 0.45) {
      score += 1.10;
    }

    // Pure flat cel composite & clean 2D interior CG boosts.
    if (hasFlatCelComposite) {
      score += 1.15;
    }
    if (!bimodalTexturedPhoto &&
        visual.grain <= 1.2 &&
        visual.outline >= 0.015 &&
        visual.colorRidgeRatio >= 0.025 &&
        visual.celPurity >= 0.44 &&
        visual.patchMeanDiag < 3.5 &&
        visual.skinRatio < 0.20) {
      score += 0.55;
    }
    if (hasPaperLineart) {
      score = math.max(score, 1.80);
    }

    // Photographic counter-evidence penalties.
    if (strongContinuousPhoto) {
      score -= 1.35;
    }
    if (texturedContinuousPhoto) {
      score -= 1.15;
    }
    if (richGamutPhoto) {
      score -= 1.35;
    }
    if (bimodalTexturedPhoto) {
      score -= 1.35;
    }
    if (isSingleHueSkyWash || isStudioBackdropNoLineart) {
      score -= 1.00;
    }
    if (lowChromaStudioPortrait) {
      score -= 2.20;
    }
    if (wovenFabricPortrait) {
      score -= 1.35;
    }
    if (visual.softGradRatio >= 0.28 &&
        visual.vividRatio < 0.14 &&
        visual.celStepRatio < 0.0125 &&
        visual.colorRidgeRatio < 0.024 &&
        !hasFlatCelComposite &&
        !hasPaperLineart) {
      score -= 1.30;
    }
    if (visual.skinRatio >= 0.12 &&
        visual.highVividRatio < 0.06 &&
        visual.inkEdgeRatio < 0.018 &&
        visual.outline < 0.010 &&
        visual.celStepRatio < 0.012 &&
        !hasFlatCelComposite) {
      score -= 1.10;
    }
    if (visual.activeColorBins >= 210 &&
        visual.highVividRatio < 0.08 &&
        visual.inkEdgeRatio < 0.025 &&
        visual.celStepRatio < 0.0125 &&
        visual.colorRidgeRatio < 0.024 &&
        !hasFlatCelComposite &&
        !hasPaperLineart) {
      score -= 1.10;
    }
    if (visual.grain >= 5.0 &&
        (visual.celPurity < 0.65 ||
            visual.q25TileCelPurity < 0.20 ||
            visual.patchCelPurity < 0.35) &&
        !hasPaperLineart) {
      score -= 1.40;
    } else if (visual.grain >= 3.0 &&
        visual.celPurity < 0.50 &&
        visual.softGradRatio >= 0.40 &&
        !hasPaperLineart &&
        !hasCleanComicInk) {
      score -= 1.10;
    }

    // Crisp achromatic lineart / comic strokes (e.g. strokes.png).
    if (visual.outline >= 0.012 &&
        visual.top16PaletteMass >= 0.72 &&
        visual.exactFlatRatio >= 0.64 &&
        visual.celPurity >= 0.76 &&
        visual.grain < 4.0) {
      score = math.max(score, 1.60);
    }

    return score.clamp(-4.5, 4.5);
  }

  static bool _anime(_VisualMetrics visual) => _animeLogit(visual) >= 0.0;

  static Future<_VisualMetrics?> _analyzeVisualContent(MediaSpec media) async {
    final stat = await FileStat.stat(media.path);
    if (stat.type != FileSystemEntityType.file) return null;
    final key =
        '${media.path}|${stat.size}|${stat.modified.microsecondsSinceEpoch}|${media.durationSecs}';
    final cached = _visualCache.remove(key);
    if (cached != null) return _visualCache[key] = cached;
    return _pending.putIfAbsent(
      key,
      () => _sample(media)
          .then((result) {
            if (result != null) {
              if (_visualCache.length >= _maxCacheEntries) {
                _visualCache.remove(_visualCache.keys.first);
              }
              _visualCache[key] = result;
            }
            return result;
          })
          .whenComplete(() {
            _pending.remove(key);
          }),
    );
  }

  // Each seek returns a whole-frame overview and an unscaled central patch.
  // For videos >= 2s, probe 5 evenly spaced points (10%/30%/50%/70%/90%) so
  // opening black cards, title slates, or end credits cannot hijack profiling.
  // Limit decoding to one frame per input; no linear scan through long videos.
  static Future<_VisualMetrics?> _sample(MediaSpec media) async {
    final duration = media.durationSecs ?? 0;
    final times = media.kind == MediaKind.video && duration >= 2.0
        ? [
            duration * .10,
            duration * .30,
            duration * .50,
            duration * .70,
            duration * .90,
          ]
        : media.kind == MediaKind.video && duration >= 0.6
        ? [duration * .16, duration * .50, duration * .84]
        : [0.0];
    final isVid = media.kind == MediaKind.video;
    Uint8List? raw = await _grab(media.path, times, isVideo: isVid);
    if (raw == null && times.length > 3 && duration >= 1.0) {
      raw = await _grab(media.path, [
        duration * .16,
        duration * .51,
        duration * .83,
      ], isVideo: isVid);
    }
    if (raw == null && times.length > 1) {
      final fallbackSec = isVid && duration > 0.5
          ? math.min(2.0, duration * 0.25)
          : 0.0;
      raw = await _grab(media.path, [fallbackSec], isVideo: isVid);
    }
    if (raw == null) return null;
    final useSemantic = SemanticVisionService.enabled;
    return Isolate.run(() => _representative(raw!, useSemantic: useSemantic));
  }

  static const _frameSize = 256 * 256 * 3;

  static Future<Uint8List?> _grab(
    String path,
    List<double> times, {
    bool isVideo = false,
  }) async {
    if (Platform.isAndroid) {
      return AndroidMediaBridge.sampleSmartPatches(
        srcPath: path,
        isVideo: isVideo,
        times: times,
      );
    }
    final filters = <String>[];
    for (int i = 0; i < times.length; i++) {
      filters.add(
        '[$i:v:0]trim=end_frame=1,setpts=PTS-STARTPTS,format=rgb24,split[a$i][b$i]',
      );
      // Area box-averaging prevents 15x bilinear downscaling from aliasing hair/lace into fake moiré.
      filters.add('[a$i]scale=256:256:flags=area,setsar=1[view$i]');
      filters.add(
        "[b$i]crop='min(iw,256)':'min(ih,256)',pad=256:256:(ow-iw)/2:(oh-ih)/2,setsar=1[patch$i]",
      );
    }
    filters.add(
      '${List.generate(times.length, (i) => "[view$i][patch$i]").join()}vstack=inputs=${2 * times.length}:shortest=1',
    );
    Process? proc;
    try {
      proc = await Process.start(InstalledRuntime.ffmpeg, [
        '-nostdin',
        '-v',
        'error',
        '-filter_complex_threads',
        '1',
        for (final t in times) ...[
          if (t > 0) ...['-ss', t.toStringAsFixed(3)],
          '-threads',
          '2',
          '-i',
          path,
        ],
        '-an',
        '-sn',
        '-dn',
        '-filter_complex',
        filters.join(';'),
        '-frames:v',
        '1',
        '-threads',
        '1',
        '-f',
        'rawvideo',
        '-pix_fmt',
        'rgb24',
        '-',
      ]);
      final out = BytesBuilder(copy: false);
      final limit = times.length * _frameSize * 2;
      final child = proc;
      final timeoutSec = times.length >= 5 ? 9 : (times.length > 1 ? 6 : 4);
      await Future.wait<void>([
        child.exitCode,
        child.stdout.forEach((data) {
          if (out.length + data.length <= limit) {
            out.add(data);
          } else {
            child.kill(ProcessSignal.sigkill);
          }
        }),
        child.stderr.drain<void>(),
      ]).timeout(Duration(seconds: timeoutSec));
      return await child.exitCode == 0 && out.length == limit
          ? out.takeBytes()
          : null;
    } catch (_) {
      proc?.kill(ProcessSignal.sigkill);
      return null;
    } finally {
      if (proc != null) {
        await proc.exitCode.timeout(
          const Duration(milliseconds: 500),
          onTimeout: () => -1,
        );
      }
    }
  }

  static _VisualMetrics? _representative(
    Uint8List raw, {
    bool useSemantic = true,
  }) {
    final frames = <({int start, _VisualMetrics metrics})>[];
    for (int start = 0; start < raw.length; start += 2 * _frameSize) {
      final m = _measure(
        Uint8List.sublistView(raw, start, start + 2 * _frameSize),
      );
      if (m.whiteRatio > .985 ||
          m.blackRatio > .985 ||
          m.exactFlatRatio > .998) {
        continue;
      }
      frames.add((start: start, metrics: m));
    }
    if (frames.isEmpty) return null;
    final anime = frames.where((f) => _anime(f.metrics)).length > frames.length / 2;
    final majority = frames.where((v) => _anime(v.metrics) == anime).toList()
      ..sort((a, b) => a.metrics.grain.compareTo(b.metrics.grain));
    final picked = majority[majority.length ~/ 2];
    final chosen = picked.metrics;
    // Run zero-shot MobileCLIP2-S0 across ALL valid sampled frames (e.g. 5 points
    // at 10%/30%/50%/70%/90% for videos — 0 GPU VRAM, ~30ms/frame on CPU SIMD)
    // and aggregate with confidence-weighted median consensus.
    SemanticVisionResult? sem;
    if (useSemantic) {
      if (frames.length == 1) {
        sem = SemanticVisionService.classifyRgbSync(
          Uint8List.sublistView(raw, picked.start, picked.start + _frameSize),
          256,
          256,
        );
      } else {
        final semList = <SemanticVisionResult>[];
        for (final entry in frames) {
          final r = SemanticVisionService.classifyRgbSync(
            Uint8List.sublistView(raw, entry.start, entry.start + _frameSize),
            256,
            256,
          );
          if (r != null) semList.add(r);
        }
        sem = SemanticVisionResult.aggregate(semList);
      }
    }
    // Aggregate moiré across all valid sampled video frames so a close-up frame does not mask fabric moiré.
    int maxMoire = chosen.moireClusterTiles;
    int maxWeave = chosen.sheerDarkWeaveTiles;
    double maxCov = chosen.moireCoverageRatio;
    for (final entry in frames) {
      final f = entry.metrics;
      if (f.moireClusterTiles > maxMoire) maxMoire = f.moireClusterTiles;
      if (f.sheerDarkWeaveTiles > maxWeave) maxWeave = f.sheerDarkWeaveTiles;
      if (f.moireCoverageRatio > maxCov) maxCov = f.moireCoverageRatio;
    }
    return _VisualMetrics(
      exactFlatRatio: chosen.exactFlatRatio,
      softGradRatio: chosen.softGradRatio,
      celPurity: chosen.celPurity,
      inkEdgeRatio: chosen.inkEdgeRatio,
      top16PaletteMass: chosen.top16PaletteMass,
      activeColorBins: chosen.activeColorBins,
      vividRatio: chosen.vividRatio,
      highVividRatio: chosen.highVividRatio,
      monoRatio: chosen.monoRatio,
      whiteRatio: chosen.whiteRatio,
      blackRatio: chosen.blackRatio,
      extremeBwRatio: chosen.extremeBwRatio,
      grain: chosen.grain,
      fine: chosen.fine,
      outline: chosen.outline,
      blockiness: chosen.blockiness,
      sharpness: chosen.sharpness,
      skinRatio: chosen.skinRatio,
      celStepRatio: chosen.celStepRatio,
      colorRidgeRatio: chosen.colorRidgeRatio,
      tintedMonoRatio: chosen.tintedMonoRatio,
      warmPaperRatio: chosen.warmPaperRatio,
      lowSatRatio: chosen.lowSatRatio,
      paperGrain: chosen.paperGrain,
      vividHueBins: chosen.vividHueBins,
      vividHueTop2Mass: chosen.vividHueTop2Mass,
      patchMeanDiag: chosen.patchMeanDiag,
      patchCelPurity: chosen.patchCelPurity,
      q25TileCelPurity: chosen.q25TileCelPurity,
      borderWarmPaperRatio: chosen.borderWarmPaperRatio,
      semantic: sem,
      moireClusterTiles: maxMoire,
      sheerDarkWeaveTiles: maxWeave,
      moireCoverageRatio: maxCov,
      medianCb: chosen.medianCb,
      medianCr: chosen.medianCr,
      warmSepiaRatio: chosen.warmSepiaRatio,
      lumaP5: chosen.lumaP5,
      lumaP95: chosen.lumaP95,
      scratchImpulseRatio: chosen.scratchImpulseRatio,
    );
  }

  static _VisualMetrics _measure(Uint8List bytes) {
    const sampleW = 256;
    const sampleH = 256;
    int exactFlatCount = 0;
    int softGradCount = 0;
    int inkEdgeCount = 0;
    int pairCount = 0;

    int monoCount = 0;
    int vividCount = 0;
    int highVividCount = 0;
    int whiteCount = 0;
    int blackCount = 0;
    int extremeBwCount = 0;
    int skinCount = 0;
    int warmPaperCount = 0;
    int warmSepiaCount = 0;
    int borderWarmPaperCount = 0;
    int borderPxCount = 0;
    int lowSatCount = 0;
    // 8x8 spatial tiles (32x32 px each) measure subject-region flatness independent of sky/backdrop.
    final tileFlatCnt = Int32List(64);
    final tileSoftCnt = Int32List(64);
    final vividHueHist = Int32List(12);
    final cbHist = Int32List(257);
    final crHist = Int32List(257);
    final lumaHist = Int32List(256);

    final paletteCounts = Int32List(4096);
    final lumaBuf = Int16List(sampleW * sampleH);
    final cbBuf = Int16List(sampleW * sampleH);
    final crBuf = Int16List(sampleW * sampleH);
    final chromaBuf = Uint8List(sampleW * sampleH);
    const totalPx = sampleW * sampleH;

    for (int y = 0; y < sampleH; y++) {
      for (int x = 0; x < sampleW; x++) {
        final pxIdx = y * sampleW + x;
        final i = pxIdx * 3;
        final r = bytes[i];
        final g = bytes[i + 1];
        final b = bytes[i + 2];

        final maxC = math.max(r, math.max(g, b));
        final minC = math.min(r, math.min(g, b));
        final chroma = maxC - minC;
        final lum = (r * 299 + g * 587 + b * 114) ~/ 1000;
        final cb = ((b - lum) * 539) ~/ 1000;
        final cr = ((r - lum) * 635) ~/ 1000;
        lumaBuf[pxIdx] = lum;
        cbBuf[pxIdx] = cb;
        crBuf[pxIdx] = cr;
        chromaBuf[pxIdx] = chroma;
        cbHist[(cb + 128).clamp(0, 256)]++;
        crHist[(cr + 128).clamp(0, 256)]++;
        lumaHist[lum.clamp(0, 255)]++;

        if (r >= g - 2 && g >= b - 2 && (r - b) >= 6) {
          warmSepiaCount++;
        }

        // Joint RGB + YCbCr human skin gamut (rejects brick/wood/warm walls).
        if (r > 95 &&
            g > 40 &&
            b > 20 &&
            r > g &&
            r > b &&
            (r - g) > 12 &&
            chroma > 15 &&
            cb >= -51 &&
            cb <= -1 &&
            cr >= 5 &&
            cr <= 45) {
          skinCount++;
        }

        if (chroma <= 14) monoCount++;
        if (chroma <= 32) lowSatCount++;
        if (lum >= 205 && chroma <= 44) warmPaperCount++;
        if (x < 16 || x >= sampleW - 16 || y < 16 || y >= sampleH - 16) {
          borderPxCount++;
          if (lum >= 205 && chroma <= 32) borderWarmPaperCount++;
        }
        if (maxC > 50 && chroma > maxC * 0.45) {
          vividCount++;
          // 12-bin hue histogram over vivid pixels (distinguishes single-hue sky washes
          // like volcano sunsets/auroras from multi-hue anime scenes).
          if (chroma > 0) {
            double h;
            if (maxC == r) {
              h = ((g - b) / chroma) % 6.0;
              if (h < 0) h += 6.0;
            } else if (maxC == g) {
              h = (b - r) / chroma + 2.0;
            } else {
              h = (r - g) / chroma + 4.0;
            }
            final hBin = (h * 2.0).floor().clamp(0, 11);
            vividHueHist[hBin]++;
          }
        }
        if (maxC > 65 && chroma > maxC * 0.62) highVividCount++;
        if (lum >= 225) {
          whiteCount++;
          extremeBwCount++;
        } else if (lum <= 35) {
          blackCount++;
          extremeBwCount++;
        }

        final bin = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4);
        paletteCounts[bin]++;

        final tileIdx = ((y >> 5) << 3) | (x >> 5);
        // Horizontal neighbor
        if (x + 1 < sampleW) {
          final j = i + 3;
          final r2 = bytes[j];
          final g2 = bytes[j + 1];
          final b2 = bytes[j + 2];
          final diff = (r - r2).abs() + (g - g2).abs() + (b - b2).abs();
          pairCount++;
          if (diff <= 3) {
            exactFlatCount++;
            tileFlatCnt[tileIdx]++;
          } else if (diff <= 24) {
            softGradCount++;
            tileSoftCnt[tileIdx]++;
          }
          if (diff >= 75) {
            final lum2 = (r2 * 299 + g2 * 587 + b2 * 114) ~/ 1000;
            if (lum < 75 || lum2 < 75) inkEdgeCount++;
          }
        }

        // Vertical neighbor
        if (y + 1 < sampleH) {
          final j = i + sampleW * 3;
          final r2 = bytes[j];
          final g2 = bytes[j + 1];
          final b2 = bytes[j + 2];
          final diff = (r - r2).abs() + (g - g2).abs() + (b - b2).abs();
          pairCount++;
          if (diff <= 3) {
            exactFlatCount++;
            tileFlatCnt[tileIdx]++;
          } else if (diff <= 24) {
            softGradCount++;
            tileSoftCnt[tileIdx]++;
          }
          if (diff >= 75) {
            final lum2 = (r2 * 299 + g2 * 587 + b2 * 114) ~/ 1000;
            if (lum < 75 || lum2 < 75) inkEdgeCount++;
          }
        }
      }
    }

    // Compute active bins (>=6 pixels) and top-16 palette concentration
    // Thin strokes have brighter pixels on both sides, unlike a step edge
    // or a smooth shadow. Count strokes in both orientations.
    int outlines = 0;
    for (int y = 2; y < sampleH - 2; y++) {
      for (int x = 2; x < sampleW - 2; x++) {
        final i = y * sampleW + x;
        final threshold = lumaBuf[i] + 38;
        if ((lumaBuf[i - 2] > threshold && lumaBuf[i + 2] > threshold) ||
            (lumaBuf[i - 2 * sampleW] > threshold &&
                lumaBuf[i + 2 * sampleW] > threshold)) {
          outlines++;
        }
      }
    }

    // Color-agnostic flat-flanked 2px cel step edges & thin colored lineart ridges.
    // Handles 1px anti-aliasing from area downscaling and colored/brown anime ink.
    int celStepH = 0, celStepHCnt = 0;
    int celStepV = 0, celStepVCnt = 0;
    int ridgeH = 0, ridgeHCnt = 0;
    int ridgeV = 0, ridgeVCnt = 0;
    for (int y = 0; y < sampleH; y++) {
      final row3 = y * sampleW * 3;
      for (int x = 2; x < sampleW - 2; x++) {
        final c = row3 + x * 3;
        final l2 = c - 6;
        final r2 = c + 6;
        final dl = math.max(
          (bytes[c] - bytes[l2]).abs(),
          math.max(
            (bytes[c + 1] - bytes[l2 + 1]).abs(),
            (bytes[c + 2] - bytes[l2 + 2]).abs(),
          ),
        );
        final dr = math.max(
          (bytes[c] - bytes[r2]).abs(),
          math.max(
            (bytes[c + 1] - bytes[r2 + 1]).abs(),
            (bytes[c + 2] - bytes[r2 + 2]).abs(),
          ),
        );
        final lr = math.max(
          (bytes[l2] - bytes[r2]).abs(),
          math.max(
            (bytes[l2 + 1] - bytes[r2 + 1]).abs(),
            (bytes[l2 + 2] - bytes[r2 + 2]).abs(),
          ),
        );
        ridgeHCnt++;
        if (dl >= 26 && dr >= 26 && lr <= 32) ridgeH++;

        if (x + 4 < sampleW) {
          final a = row3 + (x - 2) * 3;
          final b = row3 + x * 3;
          final d = row3 + (x + 2) * 3;
          final e = row3 + (x + 4) * 3;
          final jump =
              (bytes[d] - bytes[b]).abs() +
              (bytes[d + 1] - bytes[b + 1]).abs() +
              (bytes[d + 2] - bytes[b + 2]).abs();
          final flankL =
              (bytes[b] - bytes[a]).abs() +
              (bytes[b + 1] - bytes[a + 1]).abs() +
              (bytes[b + 2] - bytes[a + 2]).abs();
          final flankR =
              (bytes[e] - bytes[d]).abs() +
              (bytes[e + 1] - bytes[d + 1]).abs() +
              (bytes[e + 2] - bytes[d + 2]).abs();
          celStepHCnt++;
          if (jump >= 72 && flankL <= 24 && flankR <= 24) celStepH++;
        }
      }
    }
    const stride3 = sampleW * 3;
    for (int y = 2; y < sampleH - 2; y++) {
      for (int x = 0; x < sampleW; x++) {
        final c = (y * sampleW + x) * 3;
        final t2 = c - 2 * stride3;
        final b2 = c + 2 * stride3;
        final dt = math.max(
          (bytes[c] - bytes[t2]).abs(),
          math.max(
            (bytes[c + 1] - bytes[t2 + 1]).abs(),
            (bytes[c + 2] - bytes[t2 + 2]).abs(),
          ),
        );
        final db = math.max(
          (bytes[c] - bytes[b2]).abs(),
          math.max(
            (bytes[c + 1] - bytes[b2 + 1]).abs(),
            (bytes[c + 2] - bytes[b2 + 2]).abs(),
          ),
        );
        final tb = math.max(
          (bytes[t2] - bytes[b2]).abs(),
          math.max(
            (bytes[t2 + 1] - bytes[b2 + 1]).abs(),
            (bytes[t2 + 2] - bytes[b2 + 2]).abs(),
          ),
        );
        ridgeVCnt++;
        if (dt >= 26 && db >= 26 && tb <= 32) ridgeV++;

        if (y + 4 < sampleH) {
          final a = t2;
          final b = c;
          final d = b2;
          final e = c + 4 * stride3;
          final jump =
              (bytes[d] - bytes[b]).abs() +
              (bytes[d + 1] - bytes[b + 1]).abs() +
              (bytes[d + 2] - bytes[b + 2]).abs();
          final flankT =
              (bytes[b] - bytes[a]).abs() +
              (bytes[b + 1] - bytes[a + 1]).abs() +
              (bytes[b + 2] - bytes[a + 2]).abs();
          final flankB =
              (bytes[e] - bytes[d]).abs() +
              (bytes[e + 1] - bytes[d + 1]).abs() +
              (bytes[e + 2] - bytes[d + 2]).abs();
          celStepVCnt++;
          if (jump >= 72 && flankT <= 24 && flankB <= 24) celStepV++;
        }
      }
    }
    final celStepRatio =
        0.5 *
        ((celStepHCnt > 0 ? celStepH / celStepHCnt : 0.0) +
            (celStepVCnt > 0 ? celStepV / celStepVCnt : 0.0));
    final colorRidgeRatio =
        0.5 *
        ((ridgeHCnt > 0 ? ridgeH / ridgeHCnt : 0.0) +
            (ridgeVCnt > 0 ? ridgeV / ridgeVCnt : 0.0));
    int activeBins = 0;
    final nonZero = <int>[];
    for (int k = 0; k < 4096; k++) {
      final c = paletteCounts[k];
      if (c > 0) {
        nonZero.add(c);
        if (c >= 6) activeBins++;
      }
    }
    nonZero.sort((a, b) => b.compareTo(a));
    int top16Sum = 0;
    final topN = math.min(16, nonZero.length);
    for (int k = 0; k < topN; k++) {
      top16Sum += nonZero[k];
    }

    final exactFlat = pairCount > 0 ? exactFlatCount / pairCount : 0.0;
    final softGrad = pairCount > 0 ? softGradCount / pairCount : 0.0;
    final celPurity = exactFlat / (exactFlat + softGrad + 1e-6);

    final tilePurities = List<double>.generate(64, (k) {
      final f = tileFlatCnt[k];
      final s = tileSoftCnt[k];
      return f / (f + s + 1e-6);
    })..sort();
    final q25TileCelPurity = tilePurities[16];
    final borderWarmPaperRatio =
        borderPxCount > 0 ? borderWarmPaperCount / borderPxCount : 0.0;

    // Tint-invariant monochrome dispersion around median (cb, cr) catches yellowed/sepia
    // vintage scanned manga where chroma > 14 breaks neutral-gray `monoRatio`.
    int medCb = 0, medCr = 0, cbAcc = 0, crAcc = 0;
    for (int k = 0; k < 257; k++) {
      cbAcc += cbHist[k];
      if (cbAcc >= totalPx ~/ 2) {
        medCb = k - 128;
        break;
      }
    }
    for (int k = 0; k < 257; k++) {
      crAcc += crHist[k];
      if (crAcc >= totalPx ~/ 2) {
        medCr = k - 128;
        break;
      }
    }
    int tintedMonoCount = 0;
    for (int idx = 0; idx < totalPx; idx++) {
      if ((cbBuf[idx] - medCb).abs() + (crBuf[idx] - medCr).abs() <= 16) {
        tintedMonoCount++;
      }
    }
    final tintedMonoRatio = tintedMonoCount / totalPx;
    final warmPaperRatio = warmPaperCount / totalPx;
    final warmSepiaRatio = warmSepiaCount / totalPx;
    final lowSatRatio = lowSatCount / totalPx;

    int lumaP5 = 0;
    int lumaP95 = 255;
    int lumAcc = 0;
    final p5Target = (totalPx * 0.05).round();
    final p95Target = (totalPx * 0.95).round();
    bool gotP5 = false;
    for (int k = 0; k < 256; k++) {
      lumAcc += lumaHist[k];
      if (!gotP5 && lumAcc >= p5Target) {
        lumaP5 = k;
        gotP5 = true;
      }
      if (lumAcc >= p95Target) {
        lumaP95 = k;
        break;
      }
    }

    // Isolated bright scratch / dust speckle / crease impulse ratio on full-frame luma.
    // Opposing-neighbor smoothness guard prevents crisp modern B&W textures (hair,
    // foliage, masonry, specular edges) from masquerading as dust/scratches.
    int scratchImpulseCount = 0;
    for (int y = 1; y < sampleH - 1; y++) {
      final row = y * sampleW;
      for (int x = 1; x < sampleW - 1; x++) {
        final idx = row + x;
        final c = lumaBuf[idx];
        final l = lumaBuf[idx - 1];
        final r = lumaBuf[idx + 1];
        final t = lumaBuf[idx - sampleW];
        final b = lumaBuf[idx + sampleW];
        final avg4 = (l + r + t + b) >> 2;
        if (c - avg4 > 22 && (l - r).abs() <= 24 && (t - b).abs() <= 24) {
          scratchImpulseCount++;
        }
      }
    }
    final scratchImpulseRatio = scratchImpulseCount / totalPx;

    int vividHueBins = 0;
    int topHue1 = 0, topHue2 = 0;
    final hueThreshold = math.max(120, (vividCount * 0.04).round());
    for (int k = 0; k < 12; k++) {
      final c = vividHueHist[k];
      if (c >= hueThreshold) vividHueBins++;
      if (c >= topHue1) {
        topHue2 = topHue1;
        topHue1 = c;
      } else if (c > topHue2) {
        topHue2 = c;
      }
    }
    final vividHueTop2Mass =
        vividCount > 0 ? (topHue1 + topHue2) / vividCount : 0.0;

    // 16x16 contiguous block scan for stocking nylon weave & periodic moiré bands
    const tileStep = 16;
    const tilesX = sampleW ~/ tileStep;
    const tilesY = sampleH ~/ tileStep;
    final viewMoireGrid = Uint8List(tilesX * tilesY);
    final viewWeaveGrid = Uint8List(tilesX * tilesY);
    final viewTilePx = Int32List(tilesX * tilesY);

    for (int ty = 0; ty < tilesY; ty++) {
      for (int tx = 0; tx < tilesX; tx++) {
        int oscPx = 0;
        int posChromaPx = 0;
        int negChromaPx = 0;
        int sheerDarkWeavePx = 0;
        int unionPx = 0;
        int dot = 0, energy = 0, lagEnergy = 0;
        final yStart = math.max(1, ty * tileStep);
        final yEnd = math.min(sampleH - 1, (ty + 1) * tileStep);
        final xStart = math.max(1, tx * tileStep);
        final xEnd = math.min(sampleW - 1, (tx + 1) * tileStep);

        for (int y = yStart; y < yEnd; y++) {
          final row = y * sampleW;
          for (int x = xStart; x < xEnd; x++) {
            final idx = row + x;
            final c = lumaBuf[idx];
            final l = lumaBuf[idx - 1];
            final r = lumaBuf[idx + 1];
            final t = lumaBuf[idx - sampleW];
            final b = lumaBuf[idx + sampleW];

            // A repeated pattern correlates at a two-pixel lag. Noise does not.
            if (x >= xStart + 3 && y >= yStart + 3) {
              final dx = c - l, dy = c - t;
              final lx = lumaBuf[idx - 2] - lumaBuf[idx - 3];
              final ly =
                  lumaBuf[idx - 2 * sampleW] - lumaBuf[idx - 3 * sampleW];
              dot += dx * lx + dy * ly;
              energy += dx * dx + dy * dy;
              lagEnergy += lx * lx + ly * ly;
            }
            final osc = (l - 2 * c + r).abs() + (t - 2 * c + b).abs();
            final grad = (r - l).abs() + (b - t).abs();
            final isPeakValley = (l - c) * (r - c) > 0 || (t - c) * (b - c) > 0;

            final isOsc = isPeakValley && osc >= 12 && osc > grad * 1.08;
            if (isOsc) {
              oscPx++;
              // Alternating signed R-B Laplacian detects genuine rainbow moiré fringes
              // while rejecting single-sided bright colored edges (neon signs, hair).
              final j = idx * 3;
              final jl = j - 3;
              final jr = j + 3;
              final rLap = bytes[jl] - 2 * bytes[j] + bytes[jr];
              final bLap = bytes[jl + 2] - 2 * bytes[j + 2] + bytes[jr + 2];
              final rbDiff = rLap - bLap;
              if (rbDiff >= 10) {
                posChromaPx++;
              } else if (rbDiff <= -10) {
                negChromaPx++;
              }
            }
            // Dark-to-sheer nylon stocking/lace signature: requires true peak/valley
            // micro-oscillation stronger than local gradient (rejects smooth shadows/hair).
            final isSheerWeave =
                isPeakValley &&
                c >= 14 &&
                c <= 132 &&
                chromaBuf[idx] <= 42 &&
                osc >= 10 &&
                osc > grad * 1.05;
            if (isSheerWeave) {
              sheerDarkWeavePx++;
            }
            if (isOsc || isSheerWeave) {
              unionPx++;
            }
          }
        }

        // Isolated high frequency energy alone is not evidence of color moire.
        final periodic =
            energy > 800 &&
            lagEnergy > 800 &&
            dot.abs() > .44 * math.sqrt(energy * lagEnergy);
        final tileMoire =
            periodic && oscPx >= 26 && posChromaPx >= 4 && negChromaPx >= 4;
        final tileWeave = periodic && sheerDarkWeavePx >= 36;
        final tIdx = ty * tilesX + tx;
        if (tileMoire) viewMoireGrid[tIdx] = 1;
        if (tileWeave) viewWeaveGrid[tIdx] = 1;
        if (tileMoire && tileWeave) {
          viewTilePx[tIdx] = unionPx;
        } else if (tileMoire) {
          viewTilePx[tIdx] = oscPx;
        } else if (tileWeave) {
          viewTilePx[tIdx] = sheerDarkWeavePx;
        }
      }
    }

    bool hasNeighbor(Uint8List grid, int tx, int ty) {
      if (tx > 0 && grid[ty * tilesX + (tx - 1)] != 0) return true;
      if (tx + 1 < tilesX && grid[ty * tilesX + (tx + 1)] != 0) return true;
      if (ty > 0 && grid[(ty - 1) * tilesX + tx] != 0) return true;
      if (ty + 1 < tilesY && grid[(ty + 1) * tilesX + tx] != 0) return true;
      return false;
    }

    int moireClusterTiles = 0;
    int sheerDarkWeaveTiles = 0;
    int flaggedPixels = 0;
    for (int ty = 0; ty < tilesY; ty++) {
      for (int tx = 0; tx < tilesX; tx++) {
        final tIdx = ty * tilesX + tx;
        final mClust =
            viewMoireGrid[tIdx] != 0 && hasNeighbor(viewMoireGrid, tx, ty);
        final wClust =
            viewWeaveGrid[tIdx] != 0 && hasNeighbor(viewWeaveGrid, tx, ty);
        if (mClust) moireClusterTiles++;
        if (wClust) sheerDarkWeaveTiles++;
        if (mClust || wClust) flaggedPixels += viewTilePx[tIdx];
      }
    }

    // Diagonal high-pass MAD estimates random grain. Count moderate
    // gradients above that floor separately from large contours.
    final patch = Uint8List(totalPx);
    for (int i = 0; i < totalPx; i++) {
      final j = _frameSize + 3 * i;
      patch[i] = (77 * bytes[j] + 150 * bytes[j + 1] + 29 * bytes[j + 2]) >> 8;
    }
    final hist = Int32List(511);
    final paperHist = Int32List(511);
    int count = 0;
    int paperCount = 0;
    int diagSum = 0;
    for (int y = 1; y < sampleH; y++) {
      for (int x = 1; x < sampleW; x++) {
        final i = y * sampleW + x;
        final d =
            (patch[i] -
                    patch[i - 1] -
                    patch[i - sampleW] +
                    patch[i - sampleW - 1])
                .abs();
        // Paper-aware diagonal MAD includes bright white paper (>250) on calm interiors
        // so white-background lineart/manga is not penalized by ink-only hatching grain.
        if (patch[i] >= 5) {
          final gx = (patch[i] - patch[i - 1]).abs();
          final gy = (patch[i] - patch[i - sampleW]).abs();
          if (gx + gy < 24) {
            paperHist[d]++;
            paperCount++;
          }
        }
        if (patch[i] < 5 || patch[i] > 250) continue;
        hist[d]++;
        diagSum += d;
        count++;
      }
    }
    int median = 0, sum = 0;
    while (median < 510 && (sum += hist[median]) < count / 2) {
      median++;
    }
    final grain = median * .7413;
    final patchMeanDiag = count > 0 ? diagSum / count : 0.0;
    int paperMed = 0, paperSum = 0;
    while (paperMed < 510 && (paperSum += paperHist[paperMed]) < paperCount / 2) {
      paperMed++;
    }
    final paperGrain = paperCount > 0 ? paperMed * .7413 : grain;

    // Native 1:1 patch cel purity (skips pure-black ffmpeg padding borders on <256px images).
    int pExactFlat = 0, pSoftGrad = 0;
    for (int y = 0; y < sampleH; y++) {
      for (int x = 0; x < sampleW; x++) {
        final i = _frameSize + (y * sampleW + x) * 3;
        final r = bytes[i], g = bytes[i + 1], b = bytes[i + 2];
        final isPad = r == 0 && g == 0 && b == 0;
        if (x + 1 < sampleW) {
          final j = i + 3;
          final r2 = bytes[j], g2 = bytes[j + 1], b2 = bytes[j + 2];
          if (!(isPad && r2 == 0 && g2 == 0 && b2 == 0)) {
            final diff = (r - r2).abs() + (g - g2).abs() + (b - b2).abs();
            if (diff <= 3) {
              pExactFlat++;
            } else if (diff <= 24) {
              pSoftGrad++;
            }
          }
        }
        if (y + 1 < sampleH) {
          final j = i + sampleW * 3;
          final r2 = bytes[j], g2 = bytes[j + 1], b2 = bytes[j + 2];
          if (!(isPad && r2 == 0 && g2 == 0 && b2 == 0)) {
            final diff = (r - r2).abs() + (g - g2).abs() + (b - b2).abs();
            if (diff <= 3) {
              pExactFlat++;
            } else if (diff <= 24) {
              pSoftGrad++;
            }
          }
        }
      }
    }
    final patchCelPurity =
        (pExactFlat + pSoftGrad) > 0 ? pExactFlat / (pExactFlat + pSoftGrad) : 0.0;
    int coherent = 0;
    int sharpEdges = 0;
    // Phase-invariant 8x8 JPEG DCT blockiness: accumulates gradient per (x%8, y%8)
    // phase so cropped or non-multiple-of-8 images still detect real 8x8 block grids.
    final phaseXSum = Int32List(8);
    final phaseXCnt = Int32List(8);
    final phaseYSum = Int32List(8);
    final phaseYCnt = Int32List(8);
    for (int y = 1; y < sampleH - 1; y++) {
      final py = y & 7;
      for (int x = 1; x < sampleW - 1; x++) {
        final i = y * sampleW + x;
        if (patch[i] < 5 || patch[i] > 250) continue;
        final dx = (patch[i] - patch[i - 1]).abs();
        final dy = (patch[i] - patch[i - sampleW]).abs();
        final g =
            (patch[i - 1] - patch[i + 1]).abs() +
            (patch[i - sampleW] - patch[i + sampleW]).abs();
        if (g > math.max(6, grain * 4) && g < 70) coherent++;
        if (g >= 42) sharpEdges++;
        final px = x & 7;
        phaseXSum[px] += dx;
        phaseXCnt[px]++;
        phaseYSum[py] += dy;
        phaseYCnt[py]++;
      }
    }
    double axisBlockiness(Int32List sums, Int32List cnts) {
      final means = <double>[
        for (int k = 0; k < 8; k++)
          cnts[k] > 0 ? sums[k] / cnts[k] : 0.0,
      ];
      means.sort();
      final med = (means[3] + means[4]) * 0.5;
      return (means[7] + 0.5) / (med + 0.5);
    }

    final blockiness = math.max(
      axisBlockiness(phaseXSum, phaseXCnt),
      axisBlockiness(phaseYSum, phaseYCnt),
    );
    final sharpness = count == 0
        ? 0.5
        : ((sharpEdges / count) * 4.0).clamp(0.0, 1.0);

    // Cross-validate native-resolution central patch for genuine micro-weave /
    // chromatic moiré that area downscaling on `view` may smooth away.
    // Because `patch` covers only a small central crop of high-res images, it requires
    // 4-connected clustered tiles and a higher scale-aware threshold than full-frame `view`.
    final patchMoireGrid = Uint8List(tilesX * tilesY);
    final patchWeaveGrid = Uint8List(tilesX * tilesY);
    final patchTilePx = Int32List(tilesX * tilesY);
    for (int ty = 0; ty < tilesY; ty++) {
      for (int tx = 0; tx < tilesX; tx++) {
        int oscPx = 0, posRipplePx = 0, negRipplePx = 0, weavePx = 0, unionPx = 0;
        int dot = 0, energy = 0, lagEnergy = 0;
        final yStart = math.max(1, ty * tileStep);
        final yEnd = math.min(sampleH - 1, (ty + 1) * tileStep);
        final xStart = math.max(1, tx * tileStep);
        final xEnd = math.min(sampleW - 1, (tx + 1) * tileStep);
        for (int y = yStart; y < yEnd; y++) {
          final row = y * sampleW;
          for (int x = xStart; x < xEnd; x++) {
            final idx = row + x;
            final c = patch[idx];
            final l = patch[idx - 1];
            final r = patch[idx + 1];
            final t = patch[idx - sampleW];
            final b = patch[idx + sampleW];
            if (x >= xStart + 3 && y >= yStart + 3) {
              final dx = c - l, dy = c - t;
              final lx = patch[idx - 2] - patch[idx - 3];
              final ly = patch[idx - 2 * sampleW] - patch[idx - 3 * sampleW];
              dot += dx * lx + dy * ly;
              energy += dx * dx + dy * dy;
              lagEnergy += lx * lx + ly * ly;
            }
            final osc = (l - 2 * c + r).abs() + (t - 2 * c + b).abs();
            final grad = (r - l).abs() + (b - t).abs();
            final isPeakValley = (l - c) * (r - c) > 0 || (t - c) * (b - c) > 0;
            final j = _frameSize + 3 * idx;
            final pr = bytes[j], pg = bytes[j + 1], pb = bytes[j + 2];
            final maxP = math.max(pr, math.max(pg, pb));
            final minP = math.min(pr, math.min(pg, pb));
            final pChroma = maxP - minP;
            final isOsc = isPeakValley && osc >= 14 && osc > grad * 1.12;
            if (isOsc) {
              oscPx++;
              final jl = _frameSize + 3 * (idx - 1);
              final jr = _frameSize + 3 * (idx + 1);
              // Alternating signed 2nd derivatives detect genuine anti-phase rainbow
              // moiré fringes (+A/-A) while cancelling achromatic stripes & one-sided edges.
              final rLap = bytes[jl] - 2 * pr + bytes[jr];
              final bLap = bytes[jl + 2] - 2 * pb + bytes[jr + 2];
              final rbDiff = rLap - bLap;
              if (rbDiff >= 10) {
                posRipplePx++;
              } else if (rbDiff <= -10) {
                negRipplePx++;
              }
            }
            final isWeave =
                isPeakValley &&
                c >= 14 &&
                c <= 132 &&
                pChroma <= 42 &&
                osc >= 10 &&
                osc > grad * 1.05;
            if (isWeave) weavePx++;
            if (isOsc || isWeave) unionPx++;
          }
        }
        final periodic =
            energy > 900 &&
            lagEnergy > 900 &&
            dot.abs() > .46 * math.sqrt(energy * lagEnergy);
        final tMoire =
            periodic && oscPx >= 28 && posRipplePx >= 4 && negRipplePx >= 4;
        final tWeave = periodic && weavePx >= 42;
        final tIdx = ty * tilesX + tx;
        if (tMoire) patchMoireGrid[tIdx] = 1;
        if (tWeave) patchWeaveGrid[tIdx] = 1;
        if (tMoire && tWeave) {
          patchTilePx[tIdx] = unionPx;
        } else if (tMoire) {
          patchTilePx[tIdx] = oscPx;
        } else if (tWeave) {
          patchTilePx[tIdx] = weavePx;
        }
      }
    }

    int patchMoireTiles = 0;
    int patchWeaveTiles = 0;
    int patchFlaggedPx = 0;
    for (int ty = 0; ty < tilesY; ty++) {
      for (int tx = 0; tx < tilesX; tx++) {
        final tIdx = ty * tilesX + tx;
        final mClust =
            patchMoireGrid[tIdx] != 0 && hasNeighbor(patchMoireGrid, tx, ty);
        final wClust =
            patchWeaveGrid[tIdx] != 0 && hasNeighbor(patchWeaveGrid, tx, ty);
        if (mClust) patchMoireTiles++;
        if (wClust) patchWeaveTiles++;
        if (mClust || wClust) patchFlaggedPx += patchTilePx[tIdx];
      }
    }

    // High-ISO random grain suppresses dark-weave false alarms (e.g. night markets).
    if (grain >= 4.5) {
      sheerDarkWeaveTiles = 0;
      patchWeaveTiles = 0;
    }

    // Scale-aware merge between full-frame `view` and native 1:1 central `patch`.
    int mergedMoireTiles = moireClusterTiles;
    int mergedFlaggedPx = flaggedPixels;
    if (patchMoireTiles >= 12) {
      // Strong native-resolution rainbow moiré across a large clustered patch area.
      mergedMoireTiles = math.max(mergedMoireTiles, patchMoireTiles ~/ 3);
      mergedFlaggedPx = math.max(mergedFlaggedPx, patchFlaggedPx);
    } else if (moireClusterTiles >= 2 && patchMoireTiles >= 4) {
      // Native patch corroborates marginal full-frame moiré.
      mergedMoireTiles += 2;
      mergedFlaggedPx = math.max(mergedFlaggedPx, patchFlaggedPx ~/ 2);
    }

    int mergedWeaveTiles = sheerDarkWeaveTiles;
    if (patchWeaveTiles >= 18) {
      mergedWeaveTiles = math.max(mergedWeaveTiles, patchWeaveTiles ~/ 3);
      mergedFlaggedPx = math.max(mergedFlaggedPx, patchFlaggedPx ~/ 2);
    }

    final metrics = _VisualMetrics(
      grain: grain,
      outline: outlines / totalPx,
      fine: count == 0 ? 0 : (coherent / count).clamp(0.0, 1.0),
      blockiness: blockiness,
      sharpness: sharpness,
      exactFlatRatio: exactFlat,
      softGradRatio: softGrad,
      celPurity: celPurity,
      inkEdgeRatio: pairCount > 0 ? inkEdgeCount / pairCount : 0.0,
      top16PaletteMass: top16Sum / totalPx,
      activeColorBins: activeBins,
      vividRatio: vividCount / totalPx,
      highVividRatio: highVividCount / totalPx,
      monoRatio: monoCount / totalPx,
      whiteRatio: whiteCount / totalPx,
      blackRatio: blackCount / totalPx,
      extremeBwRatio: extremeBwCount / totalPx,
      skinRatio: skinCount / totalPx,
      celStepRatio: celStepRatio,
      colorRidgeRatio: colorRidgeRatio,
      tintedMonoRatio: tintedMonoRatio,
      warmPaperRatio: warmPaperRatio,
      lowSatRatio: lowSatRatio,
      paperGrain: paperGrain,
      vividHueBins: vividHueBins,
      vividHueTop2Mass: vividHueTop2Mass,
      patchMeanDiag: patchMeanDiag,
      patchCelPurity: patchCelPurity,
      q25TileCelPurity: q25TileCelPurity,
      borderWarmPaperRatio: borderWarmPaperRatio,
      moireClusterTiles: mergedMoireTiles,
      sheerDarkWeaveTiles: mergedWeaveTiles,
      moireCoverageRatio: (mergedFlaggedPx / totalPx).clamp(0.0, 1.0),
      medianCb: medCb,
      medianCr: medCr,
      warmSepiaRatio: warmSepiaRatio,
      lumaP5: lumaP5,
      lumaP95: lumaP95,
      scratchImpulseRatio: scratchImpulseRatio,
    );
    return metrics;
  }
}
