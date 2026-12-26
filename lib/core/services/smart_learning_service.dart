import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../ffi/lumina_ncnn_ffi.dart';
import '../models/media_models.dart';

/// Per-action Q-value entry in the contextual bandit table.
class RlActionStats {
  const RlActionStats({
    this.qValue = 0.0,
    this.visits = 0,
    this.successes = 0,
    this.failures = 0,
    this.avgMsPerMp = 0.0,
  });

  final double qValue;
  final int visits;
  final int successes;
  final int failures;
  final double avgMsPerMp;

  factory RlActionStats.fromJson(Map<String, dynamic> json) {
    return RlActionStats(
      qValue: ((json['q'] as num?)?.toDouble() ?? 0.0).clamp(-2.0, 2.0),
      visits: math.max(0, (json['n'] as num?)?.toInt() ?? 0),
      successes: math.max(0, (json['ok'] as num?)?.toInt() ?? 0),
      failures: math.max(0, (json['fail'] as num?)?.toInt() ?? 0),
      avgMsPerMp: math.max(0.0, (json['ms'] as num?)?.toDouble() ?? 0.0),
    );
  }

  Map<String, dynamic> toJson() => {
    'q': double.parse(qValue.toStringAsFixed(4)),
    'n': visits,
    'ok': successes,
    'fail': failures,
    if (avgMsPerMp > 0) 'ms': double.parse(avgMsPerMp.toStringAsFixed(1)),
  };

  RlActionStats copyWith({
    double? qValue,
    int? visits,
    int? successes,
    int? failures,
    double? avgMsPerMp,
  }) {
    return RlActionStats(
      qValue: qValue ?? this.qValue,
      visits: visits ?? this.visits,
      successes: successes ?? this.successes,
      failures: failures ?? this.failures,
      avgMsPerMp: avgMsPerMp ?? this.avgMsPerMp,
    );
  }
}

/// Learned per-scene residual tuning offsets for all 8 continuous controls:
/// `DetailTuning(ai, texture, clarity, unsharp, detail, edge)` + `sharpen` + `denoise`.
class RlTuningOffset {
  const RlTuningOffset({
    this.aiDelta = 0.0,
    this.textureDelta = 0.0,
    this.clarityDelta = 0.0,
    this.unsharpDelta = 0.0,
    this.detailDelta = 0.0,
    this.edgeDelta = 0.0,
    this.sharpenDelta = 0.0,
    this.denoiseDelta = 0.0,
    this.samples = 0,
  });

  final double aiDelta;
  final double textureDelta;
  final double clarityDelta;
  final double unsharpDelta;
  final double detailDelta;
  final double edgeDelta;
  final double sharpenDelta;
  final double denoiseDelta;
  final int samples;

  factory RlTuningOffset.fromJson(Map<String, dynamic> json) {
    return RlTuningOffset(
      aiDelta: ((json['ai'] as num?)?.toDouble() ?? 0.0).clamp(-0.25, 0.25),
      textureDelta: ((json['tx'] as num?)?.toDouble() ?? 0.0).clamp(
        -0.25,
        0.25,
      ),
      clarityDelta: ((json['cl'] as num?)?.toDouble() ?? 0.0).clamp(
        -0.22,
        0.22,
      ),
      unsharpDelta: ((json['us'] as num?)?.toDouble() ?? 0.0).clamp(
        -0.22,
        0.22,
      ),
      detailDelta: ((json['dt'] as num?)?.toDouble() ?? 0.0).clamp(-0.22, 0.22),
      edgeDelta: ((json['ed'] as num?)?.toDouble() ?? 0.0).clamp(-0.22, 0.22),
      sharpenDelta: ((json['sh'] as num?)?.toDouble() ?? 0.0).clamp(
        -0.20,
        0.20,
      ),
      denoiseDelta: ((json['dn'] as num?)?.toDouble() ?? 0.0).clamp(
        -0.20,
        0.20,
      ),
      samples: math.max(0, (json['n'] as num?)?.toInt() ?? 0),
    );
  }

  Map<String, dynamic> toJson() => {
    'ai': double.parse(aiDelta.toStringAsFixed(4)),
    'tx': double.parse(textureDelta.toStringAsFixed(4)),
    if (clarityDelta.abs() > 0.0005)
      'cl': double.parse(clarityDelta.toStringAsFixed(4)),
    if (unsharpDelta.abs() > 0.0005)
      'us': double.parse(unsharpDelta.toStringAsFixed(4)),
    if (detailDelta.abs() > 0.0005)
      'dt': double.parse(detailDelta.toStringAsFixed(4)),
    if (edgeDelta.abs() > 0.0005)
      'ed': double.parse(edgeDelta.toStringAsFixed(4)),
    if (sharpenDelta.abs() > 0.0005)
      'sh': double.parse(sharpenDelta.toStringAsFixed(4)),
    if (denoiseDelta.abs() > 0.0005)
      'dn': double.parse(denoiseDelta.toStringAsFixed(4)),
    'n': samples,
  };
}

/// Compact summary shown in Settings / telemetry HUD.
class SmartLearningSummary {
  const SmartLearningSummary({
    required this.totalFeedback,
    required this.learnedScenes,
    required this.classifierUpdates,
    required this.modelEntries,
  });

  final int totalFeedback;
  final int learnedScenes;
  final int classifierUpdates;
  final int modelEntries;
}

/// Immutable snapshot of the local Reinforcement Learning policy (v4):
/// 1. Contextual Bandit Q-table for model ranking (`contextKey -> modelId -> RlActionStats`)
/// 2. Online Logistic/Perceptron boundary weights (`classifierWeights` + `classifierBias`)
///    for calibrating the `anime` vs `photo` visual decision boundary
/// 3. Per-scene 8D residual offsets for full `DetailTuning` + `sharpen` + `denoise`
/// 4. Post-processing preference statistics (moiré, face restore, old photo, TTA, model blend)
class SmartRlPolicy {
  const SmartRlPolicy({
    this.version = 4,
    this.totalFeedback = 0,
    this.classifierUpdates = 0,
    this.classifierBias = 0.0,
    this.classifierWeights = const [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    this.qTable = const {},
    this.tuningOffsets = const {},
    this.moireAccepted = 0,
    this.moireDismissed = 0,
    this.preferredMoireStrength = 0.55,
    this.faceAccepted = 0,
    this.faceDismissed = 0,
    this.preferredFaceFidelityW = 0.62,
    this.oldPhotoAccepted = 0,
    this.oldPhotoDismissed = 0,
    this.preferredOldPhotoScratch = 0.65,
    this.preferredOldPhotoTone = 0.55,
    this.ttaOnCount = 0,
    this.ttaOffCount = 0,
    this.preferredTtaMode = 0,
    this.blendOnCount = 0,
    this.blendOffCount = 0,
    this.preferredBlendAlpha = 0.26,
  });

  static const int featureDim = 12;

  final int version;
  final int totalFeedback;
  final int classifierUpdates;
  final double classifierBias;
  final List<double> classifierWeights;
  final Map<String, Map<String, RlActionStats>> qTable;
  final Map<String, RlTuningOffset> tuningOffsets;
  final int moireAccepted;
  final int moireDismissed;
  final double preferredMoireStrength;
  final int faceAccepted;
  final int faceDismissed;
  final double preferredFaceFidelityW;
  final int oldPhotoAccepted;
  final int oldPhotoDismissed;
  final double preferredOldPhotoScratch;
  final double preferredOldPhotoTone;
  final int ttaOnCount;
  final int ttaOffCount;
  final int preferredTtaMode;
  final int blendOnCount;
  final int blendOffCount;
  final double preferredBlendAlpha;

  SmartRlPolicy _copyWith({
    int? totalFeedback,
    int? classifierUpdates,
    double? classifierBias,
    List<double>? classifierWeights,
    Map<String, Map<String, RlActionStats>>? qTable,
    Map<String, RlTuningOffset>? tuningOffsets,
    int? moireAccepted,
    int? moireDismissed,
    double? preferredMoireStrength,
    int? faceAccepted,
    int? faceDismissed,
    double? preferredFaceFidelityW,
    int? oldPhotoAccepted,
    int? oldPhotoDismissed,
    double? preferredOldPhotoScratch,
    double? preferredOldPhotoTone,
    int? ttaOnCount,
    int? ttaOffCount,
    int? preferredTtaMode,
    int? blendOnCount,
    int? blendOffCount,
    double? preferredBlendAlpha,
  }) {
    return SmartRlPolicy(
      version: version,
      totalFeedback: totalFeedback ?? this.totalFeedback,
      classifierUpdates: classifierUpdates ?? this.classifierUpdates,
      classifierBias: classifierBias ?? this.classifierBias,
      classifierWeights: classifierWeights ?? this.classifierWeights,
      qTable: qTable ?? this.qTable,
      tuningOffsets: tuningOffsets ?? this.tuningOffsets,
      moireAccepted: moireAccepted ?? this.moireAccepted,
      moireDismissed: moireDismissed ?? this.moireDismissed,
      preferredMoireStrength:
          preferredMoireStrength ?? this.preferredMoireStrength,
      faceAccepted: faceAccepted ?? this.faceAccepted,
      faceDismissed: faceDismissed ?? this.faceDismissed,
      preferredFaceFidelityW:
          preferredFaceFidelityW ?? this.preferredFaceFidelityW,
      oldPhotoAccepted: oldPhotoAccepted ?? this.oldPhotoAccepted,
      oldPhotoDismissed: oldPhotoDismissed ?? this.oldPhotoDismissed,
      preferredOldPhotoScratch:
          preferredOldPhotoScratch ?? this.preferredOldPhotoScratch,
      preferredOldPhotoTone:
          preferredOldPhotoTone ?? this.preferredOldPhotoTone,
      ttaOnCount: ttaOnCount ?? this.ttaOnCount,
      ttaOffCount: ttaOffCount ?? this.ttaOffCount,
      preferredTtaMode: preferredTtaMode ?? this.preferredTtaMode,
      blendOnCount: blendOnCount ?? this.blendOnCount,
      blendOffCount: blendOffCount ?? this.blendOffCount,
      preferredBlendAlpha: preferredBlendAlpha ?? this.preferredBlendAlpha,
    );
  }

  static const SmartRlPolicy empty = SmartRlPolicy();

  bool get isEmpty => totalFeedback == 0 && qTable.isEmpty;

  static String exactContextKey(
    String sceneKey,
    PerformancePriority priority,
    ScaleFactor scale,
  ) => '$sceneKey|${priority.name}|${scale.value}x';

  static String broadContextKey(
    String sceneKey,
    PerformancePriority priority,
  ) => '$sceneKey|${priority.name}';

  /// Returns a bounded contextual bandit score bonus in `[-1.7, +1.7]`.
  /// Always returns `0.0` on cold start (`visits == 0`) so expert priors are untouched.
  double modelScoreBonus({
    required String sceneKey,
    required PerformancePriority priority,
    required ScaleFactor scale,
    required String modelId,
  }) {
    final exact = qTable[exactContextKey(sceneKey, priority, scale)]?[modelId];
    final broad = qTable[broadContextKey(sceneKey, priority)]?[modelId];
    double bonus = 0.0;
    if (exact != null && exact.visits > 0) {
      final confidence = math.min(1.0, exact.visits / 1.5);
      bonus += exact.qValue * confidence * 0.90;
    }
    if (broad != null && broad.visits > 0) {
      final confidence = math.min(1.0, broad.visits / 2.0);
      final weight = (exact != null && exact.visits >= 2) ? 0.20 : 0.45;
      bonus += broad.qValue * confidence * weight;
    }
    return bonus.clamp(-1.7, 1.7);
  }

  /// Number of feedback interactions recorded for this `(scene, priority, scale, model)` slot.
  int actionVisits({
    required String sceneKey,
    required PerformancePriority priority,
    required ScaleFactor scale,
    required String modelId,
  }) {
    final exact =
        qTable[exactContextKey(sceneKey, priority, scale)]?[modelId]?.visits ??
        0;
    final broad =
        qTable[broadContextKey(sceneKey, priority)]?[modelId]?.visits ?? 0;
    return math.max(exact, broad);
  }

  /// Bounded online classifier logit delta for `anime` vs `photo` calibration.
  /// Returns `0.0` until at least one scene correction has been learned.
  double animeLogitAdjustment(List<double> features) {
    if (classifierUpdates == 0 || features.length != featureDim) return 0.0;
    double dot = classifierBias;
    for (int i = 0; i < featureDim; i++) {
      final w = i < classifierWeights.length ? classifierWeights[i] : 0.0;
      dot += w * features[i].clamp(0.0, 1.0);
    }
    // Scale smoothly up to full strength by 2 corrections; cap to [-1.6, +1.6]
    // so learned preferences flip borderline scenes without breaking extreme ground truth.
    final maturity = math.min(1.0, classifierUpdates / 2.0);
    return (dot * maturity).clamp(-1.6, 1.6);
  }

  /// Learned preferred demoiré strength once user has accepted at least 2 moiré prompts.
  double? get learnedMoireStrength =>
      moireAccepted >= 2 ? preferredMoireStrength : null;

  /// Learned CodeFormer fidelity `w` once user has used/accepted face restore >= 2 times.
  double? get learnedFaceFidelityW =>
      faceAccepted >= 2 ? preferredFaceFidelityW : null;

  /// True when user repeatedly dismissed face restore prompts without accepting.
  bool get prefersSuppressFacePrompt {
    final total = faceAccepted + faceDismissed;
    return total >= 3 && (faceDismissed / total) >= 0.80;
  }

  /// Learned old-photo scratch/tone strengths once user has used/accepted >= 2 times.
  double? get learnedOldPhotoScratch =>
      oldPhotoAccepted >= 2 ? preferredOldPhotoScratch : null;
  double? get learnedOldPhotoTone =>
      oldPhotoAccepted >= 2 ? preferredOldPhotoTone : null;

  /// Learned TTA preference: returns `0` when user consistently disables auto TTA,
  /// `2`/`4`/`8` when user consistently selects a mode, or `null` on cold start.
  int? get learnedTtaMode {
    final total = ttaOnCount + ttaOffCount;
    if (total < 2) return null;
    if (ttaOffCount >= 2 && (ttaOffCount / total) >= 0.75) return 0;
    if (ttaOnCount >= 2 &&
        (ttaOnCount / total) >= 0.70 &&
        (preferredTtaMode == 2 ||
            preferredTtaMode == 4 ||
            preferredTtaMode == 8)) {
      return preferredTtaMode;
    }
    return null;
  }

  /// Learned model weight blend preference.
  bool get prefersDisableAutoBlend {
    final total = blendOnCount + blendOffCount;
    return total >= 2 && blendOffCount >= 2 && (blendOffCount / total) >= 0.75;
  }

  double? get learnedBlendAlpha =>
      blendOnCount >= 2 ? preferredBlendAlpha : null;

  /// Returns learned 8D continuous texture & post-process residuals for a scene,
  /// or all zeros on cold start.
  ({
    double aiDelta,
    double textureDelta,
    double clarityDelta,
    double unsharpDelta,
    double detailDelta,
    double edgeDelta,
    double sharpenDelta,
    double denoiseDelta,
    int samples,
  })
  tuningAdjustment(String sceneKey) {
    final offset = tuningOffsets[sceneKey];
    if (offset == null || offset.samples <= 0) {
      return (
        aiDelta: 0.0,
        textureDelta: 0.0,
        clarityDelta: 0.0,
        unsharpDelta: 0.0,
        detailDelta: 0.0,
        edgeDelta: 0.0,
        sharpenDelta: 0.0,
        denoiseDelta: 0.0,
        samples: 0,
      );
    }
    final maturity = math.min(1.0, offset.samples / 2.0);
    return (
      aiDelta: (offset.aiDelta * maturity).clamp(-0.22, 0.22),
      textureDelta: (offset.textureDelta * maturity).clamp(-0.22, 0.22),
      clarityDelta: (offset.clarityDelta * maturity).clamp(-0.20, 0.20),
      unsharpDelta: (offset.unsharpDelta * maturity).clamp(-0.20, 0.20),
      detailDelta: (offset.detailDelta * maturity).clamp(-0.20, 0.20),
      edgeDelta: (offset.edgeDelta * maturity).clamp(-0.20, 0.20),
      sharpenDelta: (offset.sharpenDelta * maturity).clamp(-0.18, 0.18),
      denoiseDelta: (offset.denoiseDelta * maturity).clamp(-0.18, 0.18),
      samples: offset.samples,
    );
  }

  /// Extra tile threshold required to trigger moiré prompt when user repeatedly dismisses it.
  int get moireClusterThresholdBias {
    final total = moireAccepted + moireDismissed;
    if (total < 3) return 0;
    final dismissRate = moireDismissed / total;
    if (dismissRate >= 0.75) return 2;
    if (dismissRate >= 0.60) return 1;
    return 0;
  }

  SmartLearningSummary get summary {
    final scenes = <String>{};
    int entries = 0;
    for (final entry in qTable.entries) {
      final scene = entry.key.split('|').first;
      if (scene.isNotEmpty) scenes.add(scene);
      entries += entry.value.length;
    }
    scenes.addAll(tuningOffsets.keys);
    return SmartLearningSummary(
      totalFeedback: totalFeedback,
      learnedScenes: scenes.length,
      classifierUpdates: classifierUpdates,
      modelEntries: entries,
    );
  }

  factory SmartRlPolicy.fromJson(Map<String, dynamic> json) {
    final rawWeights = json['w'];
    final weights = List<double>.filled(featureDim, 0.0);
    if (rawWeights is List) {
      for (int i = 0; i < math.min(featureDim, rawWeights.length); i++) {
        final v = rawWeights[i];
        if (v is num && v.isFinite) {
          weights[i] = v.toDouble().clamp(-1.5, 1.5);
        }
      }
    }

    final q = <String, Map<String, RlActionStats>>{};
    final rawQ = json['qTable'];
    if (rawQ is Map) {
      for (final ctxEntry in rawQ.entries) {
        final ctx = ctxEntry.key.toString();
        final actions = ctxEntry.value;
        if (actions is! Map) continue;
        final inner = <String, RlActionStats>{};
        for (final actEntry in actions.entries) {
          if (actEntry.value is Map) {
            inner[actEntry.key.toString()] = RlActionStats.fromJson(
              Map<String, dynamic>.from(actEntry.value as Map),
            );
          }
        }
        if (inner.isNotEmpty) q[ctx] = inner;
      }
    }

    final tuning = <String, RlTuningOffset>{};
    final rawTuning = json['tuning'];
    if (rawTuning is Map) {
      for (final entry in rawTuning.entries) {
        if (entry.value is Map) {
          tuning[entry.key.toString()] = RlTuningOffset.fromJson(
            Map<String, dynamic>.from(entry.value as Map),
          );
        }
      }
    }

    final rawTtaMode = (json['ttaMode'] as num?)?.toInt() ?? 0;
    final cleanTtaMode = (rawTtaMode == 2 || rawTtaMode == 4 || rawTtaMode == 8)
        ? rawTtaMode
        : 0;

    return SmartRlPolicy(
      version: 4,
      totalFeedback: math.max(0, (json['total'] as num?)?.toInt() ?? 0),
      classifierUpdates: math.max(0, (json['clsN'] as num?)?.toInt() ?? 0),
      classifierBias: ((json['b'] as num?)?.toDouble() ?? 0.0).clamp(-1.2, 1.2),
      classifierWeights: weights,
      qTable: q,
      tuningOffsets: tuning,
      moireAccepted: math.max(0, (json['mAcc'] as num?)?.toInt() ?? 0),
      moireDismissed: math.max(0, (json['mDis'] as num?)?.toInt() ?? 0),
      preferredMoireStrength: ((json['mStr'] as num?)?.toDouble() ?? 0.55)
          .clamp(0.15, 0.90),
      faceAccepted: math.max(0, (json['fAcc'] as num?)?.toInt() ?? 0),
      faceDismissed: math.max(0, (json['fDis'] as num?)?.toInt() ?? 0),
      preferredFaceFidelityW: ((json['fW'] as num?)?.toDouble() ?? 0.62).clamp(
        0.15,
        0.90,
      ),
      oldPhotoAccepted: math.max(0, (json['oAcc'] as num?)?.toInt() ?? 0),
      oldPhotoDismissed: math.max(0, (json['oDis'] as num?)?.toInt() ?? 0),
      preferredOldPhotoScratch: ((json['oScr'] as num?)?.toDouble() ?? 0.65)
          .clamp(0.15, 0.95),
      preferredOldPhotoTone: ((json['oTon'] as num?)?.toDouble() ?? 0.55).clamp(
        0.10,
        0.95,
      ),
      ttaOnCount: math.max(0, (json['ttaOn'] as num?)?.toInt() ?? 0),
      ttaOffCount: math.max(0, (json['ttaOff'] as num?)?.toInt() ?? 0),
      preferredTtaMode: cleanTtaMode,
      blendOnCount: math.max(0, (json['blOn'] as num?)?.toInt() ?? 0),
      blendOffCount: math.max(0, (json['blOff'] as num?)?.toInt() ?? 0),
      preferredBlendAlpha: ((json['blA'] as num?)?.toDouble() ?? 0.26).clamp(
        0.10,
        0.65,
      ),
    );
  }

  Map<String, dynamic> toJson() => {
    'v': version,
    'total': totalFeedback,
    'clsN': classifierUpdates,
    'b': double.parse(classifierBias.toStringAsFixed(4)),
    'w': [
      for (final v in classifierWeights) double.parse(v.toStringAsFixed(4)),
    ],
    'qTable': {
      for (final e in qTable.entries)
        e.key: {for (final a in e.value.entries) a.key: a.value.toJson()},
    },
    'tuning': {for (final e in tuningOffsets.entries) e.key: e.value.toJson()},
    'mAcc': moireAccepted,
    'mDis': moireDismissed,
    'mStr': double.parse(preferredMoireStrength.toStringAsFixed(3)),
    if (faceAccepted > 0 || faceDismissed > 0) ...{
      'fAcc': faceAccepted,
      'fDis': faceDismissed,
      'fW': double.parse(preferredFaceFidelityW.toStringAsFixed(3)),
    },
    if (oldPhotoAccepted > 0 || oldPhotoDismissed > 0) ...{
      'oAcc': oldPhotoAccepted,
      'oDis': oldPhotoDismissed,
      'oScr': double.parse(preferredOldPhotoScratch.toStringAsFixed(3)),
      'oTon': double.parse(preferredOldPhotoTone.toStringAsFixed(3)),
    },
    if (ttaOnCount > 0 || ttaOffCount > 0) ...{
      'ttaOn': ttaOnCount,
      'ttaOff': ttaOffCount,
      'ttaMode': preferredTtaMode,
    },
    if (blendOnCount > 0 || blendOffCount > 0) ...{
      'blOn': blendOnCount,
      'blOff': blendOffCount,
      'blA': double.parse(preferredBlendAlpha.toStringAsFixed(3)),
    },
  };

  /// Pure functional TD(0) contextual bandit update for `(sceneKey, priority, scale, modelId)`.
  SmartRlPolicy updateModelReward({
    required String sceneKey,
    required PerformancePriority priority,
    required ScaleFactor scale,
    required String modelId,
    required double reward,
    bool? succeeded,
    double? msPerMp,
    double minAlpha = 0.22,
    int feedbackDelta = 1,
  }) {
    if (sceneKey.isEmpty || modelId.isEmpty) return this;
    final clampedReward = reward.clamp(-2.0, 2.0);
    final nextQ = <String, Map<String, RlActionStats>>{
      for (final e in qTable.entries)
        e.key: Map<String, RlActionStats>.from(e.value),
    };

    void applyUpdate(String ctxKey, double rewardWeight) {
      final bucket = nextQ.putIfAbsent(ctxKey, () => <String, RlActionStats>{});
      final prev = bucket[modelId] ?? const RlActionStats();
      final nextVisits = prev.visits + 1;
      // Adaptive TD step size: fast adaptation initially (or on explicit feedback), bounded at maturity.
      final alpha = math.max(minAlpha, 1.0 / (prev.visits + 1.0));
      final effReward = (clampedReward * rewardWeight).clamp(-2.0, 2.0);
      final nextVal = (prev.qValue + alpha * (effReward - prev.qValue)).clamp(
        -2.0,
        2.0,
      );
      final nextMs = (msPerMp != null && msPerMp > 0)
          ? (prev.avgMsPerMp <= 0
                ? msPerMp
                : prev.avgMsPerMp * 0.7 + msPerMp * 0.3)
          : prev.avgMsPerMp;
      bucket[modelId] = prev.copyWith(
        qValue: nextVal,
        visits: nextVisits,
        successes: prev.successes + (succeeded == true ? 1 : 0),
        failures: prev.failures + (succeeded == false ? 1 : 0),
        avgMsPerMp: nextMs,
      );
    }

    applyUpdate(exactContextKey(sceneKey, priority, scale), 1.0);
    applyUpdate(broadContextKey(sceneKey, priority), 0.75);

    return _copyWith(
      totalFeedback: totalFeedback + math.max(0, feedbackDelta),
      qTable: nextQ,
    );
  }

  /// Online logistic TD update for the `anime` vs `photo` visual classifier boundary.
  SmartRlPolicy updateSceneClassifier({
    required List<double> features,
    required bool targetIsAnime,
    required double currentLogit,
  }) {
    if (features.length != featureDim) return this;
    final y = targetIsAnime ? 1.0 : 0.0;
    final prob = 1.0 / (1.0 + math.exp(-currentLogit.clamp(-10.0, 10.0)));
    final err = y - prob;
    // Bounded online step with mild L2 regularization (prevents runaway weights).
    const lr = 0.55;
    const decay = 0.96;
    final nextW = List<double>.generate(featureDim, (i) {
      final w = i < classifierWeights.length ? classifierWeights[i] : 0.0;
      final f = features[i].clamp(0.0, 1.0);
      return (w * decay + lr * err * f).clamp(-1.5, 1.5);
    });
    final nextBias = (classifierBias * decay + lr * err * 0.65).clamp(
      -1.2,
      1.2,
    );

    return _copyWith(
      totalFeedback: totalFeedback + 1,
      classifierUpdates: classifierUpdates + 1,
      classifierBias: nextBias,
      classifierWeights: nextW,
    );
  }

  /// Learns the user's preferred 8D continuous texture & post-process residual offset.
  SmartRlPolicy updateTuningPreference({
    required String sceneKey,
    required double aiDelta,
    required double textureDelta,
    double clarityDelta = 0.0,
    double unsharpDelta = 0.0,
    double detailDelta = 0.0,
    double edgeDelta = 0.0,
    double sharpenDelta = 0.0,
    double denoiseDelta = 0.0,
  }) {
    if (sceneKey.isEmpty) return this;
    final next = Map<String, RlTuningOffset>.from(tuningOffsets);
    final prev = next[sceneKey] ?? const RlTuningOffset();
    final alpha = math.max(0.28, 1.0 / (prev.samples + 1.0));
    double ema(double oldVal, double target, double limit) =>
        (oldVal + alpha * (target - oldVal)).clamp(-limit, limit);
    next[sceneKey] = RlTuningOffset(
      aiDelta: ema(prev.aiDelta, aiDelta, 0.25),
      textureDelta: ema(prev.textureDelta, textureDelta, 0.25),
      clarityDelta: ema(prev.clarityDelta, clarityDelta, 0.22),
      unsharpDelta: ema(prev.unsharpDelta, unsharpDelta, 0.22),
      detailDelta: ema(prev.detailDelta, detailDelta, 0.22),
      edgeDelta: ema(prev.edgeDelta, edgeDelta, 0.22),
      sharpenDelta: ema(prev.sharpenDelta, sharpenDelta, 0.20),
      denoiseDelta: ema(prev.denoiseDelta, denoiseDelta, 0.20),
      samples: prev.samples + 1,
    );
    return _copyWith(
      totalFeedback: totalFeedback + 1,
      tuningOffsets: next,
    );
  }

  /// Updates moiré alert acceptance vs dismissal preference.
  SmartRlPolicy updateMoireFeedback({
    required bool accepted,
    double? chosenStrength,
  }) {
    final nextStrength = (accepted && chosenStrength != null)
        ? (preferredMoireStrength * 0.65 + chosenStrength * 0.35).clamp(
            0.15,
            0.90,
          )
        : preferredMoireStrength;
    return _copyWith(
      totalFeedback: totalFeedback + 1,
      moireAccepted: moireAccepted + (accepted ? 1 : 0),
      moireDismissed: moireDismissed + (accepted ? 0 : 1),
      preferredMoireStrength: nextStrength,
    );
  }

  /// Updates CodeFormer face restore preference & learned fidelity `w`.
  SmartRlPolicy updateFaceRestoreFeedback({
    required bool accepted,
    double? fidelityW,
  }) {
    final nextW = (accepted && fidelityW != null)
        ? (preferredFaceFidelityW * 0.65 + fidelityW * 0.35).clamp(0.15, 0.90)
        : preferredFaceFidelityW;
    return _copyWith(
      totalFeedback: totalFeedback + 1,
      faceAccepted: faceAccepted + (accepted ? 1 : 0),
      faceDismissed: faceDismissed + (accepted ? 0 : 1),
      preferredFaceFidelityW: nextW,
    );
  }

  /// Updates Old Photo scratch & tone restoration preference.
  SmartRlPolicy updateOldPhotoFeedback({
    required bool accepted,
    double? scratchStrength,
    double? toneStrength,
  }) {
    final nextScr = (accepted && scratchStrength != null)
        ? (preferredOldPhotoScratch * 0.65 + scratchStrength * 0.35).clamp(
            0.15,
            0.95,
          )
        : preferredOldPhotoScratch;
    final nextTon = (accepted && toneStrength != null)
        ? (preferredOldPhotoTone * 0.65 + toneStrength * 0.35).clamp(0.10, 0.95)
        : preferredOldPhotoTone;
    return _copyWith(
      totalFeedback: totalFeedback + 1,
      oldPhotoAccepted: oldPhotoAccepted + (accepted ? 1 : 0),
      oldPhotoDismissed: oldPhotoDismissed + (accepted ? 0 : 1),
      preferredOldPhotoScratch: nextScr,
      preferredOldPhotoTone: nextTon,
    );
  }

  /// Updates static image TTA self-ensemble preference (`0`, `2`, `4`, `8`).
  SmartRlPolicy updateTtaFeedback({required int chosenMode}) {
    final enabled = chosenMode == 2 || chosenMode == 4 || chosenMode == 8;
    return _copyWith(
      totalFeedback: totalFeedback + 1,
      ttaOnCount: ttaOnCount + (enabled ? 1 : 0),
      ttaOffCount: ttaOffCount + (enabled ? 0 : 1),
      preferredTtaMode: enabled ? chosenMode : preferredTtaMode,
    );
  }

  /// Updates model weight blend preference & learned alpha.
  SmartRlPolicy updateBlendFeedback({
    required bool enabled,
    double? alpha,
  }) {
    final nextAlpha = (enabled && alpha != null)
        ? (preferredBlendAlpha * 0.65 + alpha * 0.35).clamp(0.10, 0.65)
        : preferredBlendAlpha;
    return _copyWith(
      totalFeedback: totalFeedback + 1,
      blendOnCount: blendOnCount + (enabled ? 1 : 0),
      blendOffCount: blendOffCount + (enabled ? 0 : 1),
      preferredBlendAlpha: nextAlpha,
    );
  }
}

/// Persistent local Reinforcement Learning store (`models_cache/smart_rl_policy.json`)
/// with serialized atomic `.tmp` + `.bak` writes matching `ModelStatsService`.
class SmartLearningService {
  static Future<void> _ioQueue = Future<void>.value();
  static SmartRlPolicy _policy = SmartRlPolicy.empty;
  static bool _loaded = false;
  static File? _overrideFile;

  /// Current in-memory policy snapshot (always safe to read synchronously).
  static SmartRlPolicy get currentPolicy => _policy;

  /// Overrides storage file path (for isolated tests) and resets memory cache.
  static void configureForTest(File? file) {
    _overrideFile = file;
    _policy = SmartRlPolicy.empty;
    _loaded = false;
  }

  static File _policyFile() {
    if (_overrideFile != null) return _overrideFile!;
    final dir = LuminaNcnnFfi.resolveModelsCacheDir();
    return File('$dir${Platform.pathSeparator}smart_rl_policy.json');
  }

  static Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _ioQueue = _ioQueue.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  static Future<SmartRlPolicy> load({bool force = false}) {
    return _serialized(() async {
      if (_loaded && !force) return _policy;
      final file = _policyFile();
      final bak = File('${file.path}.bak');
      final parsed = await _tryParse(file) ?? await _tryParse(bak);
      _policy = parsed ?? SmartRlPolicy.empty;
      _loaded = true;
      return _policy;
    });
  }

  static Future<SmartRlPolicy?> _tryParse(File file) async {
    try {
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      return SmartRlPolicy.fromJson(decoded);
    } catch (_) {
      return null;
    }
  }

  static Future<SmartRlPolicy> _mutate(
    SmartRlPolicy Function(SmartRlPolicy current) transform,
  ) {
    return _serialized(() async {
      if (!_loaded) {
        final file = _policyFile();
        final bak = File('${file.path}.bak');
        _policy =
            await _tryParse(file) ??
            await _tryParse(bak) ??
            SmartRlPolicy.empty;
        _loaded = true;
      }
      _policy = transform(_policy);
      await _persistUnlocked(_policy);
      return _policy;
    });
  }

  static Future<void> _persistUnlocked(SmartRlPolicy policy) async {
    try {
      final file = _policyFile();
      await file.parent.create(recursive: true);
      final encoded = const JsonEncoder.withIndent('  ').convert(policy.toJson());
      final tmp = File('${file.path}.tmp');
      final bakTmp = File('${file.path}.bak.tmp');
      final bak = File('${file.path}.bak');

      await bakTmp.writeAsString(encoded, flush: true);
      if (await bak.exists()) await bak.delete();
      await bakTmp.rename(bak.path);

      await tmp.writeAsString(encoded, flush: true);
      if (await file.exists()) await file.delete();
      await tmp.rename(file.path);
    } catch (_) {
      // Never crash inference or UI on read-only storage.
    }
  }

  /// Explicit user 👍 / 👎 reward on a recommendation.
  static Future<SmartRlPolicy> recordExplicitFeedback({
    required String sceneKey,
    required PerformancePriority priority,
    required ScaleFactor scale,
    required String modelId,
    required bool positive,
  }) {
    return _mutate(
      (p) => p.updateModelReward(
        sceneKey: sceneKey,
        priority: priority,
        scale: scale,
        modelId: modelId,
        reward: positive ? 1.0 : -1.10,
        succeeded: positive ? true : null,
        minAlpha: 0.45,
      ),
    );
  }

  /// User manually selected a different model than what the engine recommended.
  static Future<SmartRlPolicy> recordModelOverride({
    required String sceneKey,
    required PerformancePriority priority,
    required ScaleFactor scale,
    required String recommendedModelId,
    required String chosenModelId,
  }) {
    if (recommendedModelId == chosenModelId || chosenModelId.isEmpty) {
      return Future.value(_policy);
    }
    return _mutate((p) {
      var next = p;
      if (recommendedModelId.isNotEmpty) {
        next = next.updateModelReward(
          sceneKey: sceneKey,
          priority: priority,
          scale: scale,
          modelId: recommendedModelId,
          reward: -0.80,
          minAlpha: 0.45,
          feedbackDelta: 0,
        );
      }
      return next.updateModelReward(
        sceneKey: sceneKey,
        priority: priority,
        scale: scale,
        modelId: chosenModelId,
        reward: 0.95,
        minAlpha: 0.45,
        feedbackDelta: 1,
      );
    });
  }

  /// User corrected the detected scene category (`photo` ↔ `anime`).
  static Future<SmartRlPolicy> recordSceneCorrection({
    required List<double> featureVector,
    required double currentLogit,
    required ContentPreset chosenPreset,
  }) {
    if (chosenPreset == ContentPreset.auto) return Future.value(_policy);
    final isAnime =
        chosenPreset == ContentPreset.anime ||
        chosenPreset == ContentPreset.anime4k;
    return _mutate(
      (p) => p.updateSceneClassifier(
        features: featureVector,
        targetIsAnime: isAnime,
        currentLogit: currentLogit,
      ),
    );
  }

  /// Implicit reward from actual GPU execution outcome (success / failure / speed / 8D tuning / post-process).
  /// Keeps implicit success gentle so default models do not saturate over explicit user choices.
  static Future<SmartRlPolicy> recordExecutionOutcome({
    required String sceneKey,
    required PerformancePriority priority,
    required ScaleFactor scale,
    required String modelId,
    required bool success,
    required int elapsedMs,
    required double megapixels,
    bool isFallbackRun = false,
    bool userEditedTuning = false,
    DetailTuning? baseSuggestedTuning,
    DetailTuning? usedTuning,
    double? baseSuggestedSharpen,
    double? usedSharpen,
    double? baseSuggestedDenoise,
    double? usedDenoise,
    bool usedFaceRestore = false,
    double? usedFaceFidelityW,
    bool usedOldPhotoRestore = false,
    double? usedOldPhotoScratch,
    double? usedOldPhotoTone,
    bool userEditedBlend = false,
    double? usedBlendAlpha,
  }) {
    final msPerMp = (megapixels > 0.05 && elapsedMs > 50)
        ? elapsedMs / megapixels
        : null;
    double? reward;
    if (!success) {
      reward = -1.25;
    } else if (!isFallbackRun) {
      // Gentle implicit reward (0.22..0.34) avoids drowning out explicit 👍/👎 or overrides.
      reward = 0.24;
      if (msPerMp != null && priority != PerformancePriority.quality) {
        if (msPerMp <= 900) {
          reward += 0.10;
        } else if (msPerMp >= 6000) {
          reward -= 0.20;
        }
      }
    }

    return _mutate((p) {
      var next = p;
      if (reward != null) {
        next = next.updateModelReward(
          sceneKey: sceneKey,
          priority: priority,
          scale: scale,
          modelId: modelId,
          reward: reward,
          succeeded: success,
          msPerMp: msPerMp,
          minAlpha: 0.18,
        );
      }
      if (success &&
          userEditedTuning &&
          baseSuggestedTuning != null &&
          usedTuning != null) {
        final dAi = usedTuning.ai - baseSuggestedTuning.ai;
        final dTx = usedTuning.texture - baseSuggestedTuning.texture;
        final dCl = usedTuning.clarity - baseSuggestedTuning.clarity;
        final dUs = usedTuning.unsharp - baseSuggestedTuning.unsharp;
        final dDt = usedTuning.detail - baseSuggestedTuning.detail;
        final dEd = usedTuning.edge - baseSuggestedTuning.edge;
        final dSh = (usedSharpen != null && baseSuggestedSharpen != null)
            ? usedSharpen - baseSuggestedSharpen
            : 0.0;
        final dDn = (usedDenoise != null && baseSuggestedDenoise != null)
            ? usedDenoise - baseSuggestedDenoise
            : 0.0;
        if (dAi.abs() >= 0.03 ||
            dTx.abs() >= 0.03 ||
            dCl.abs() >= 0.03 ||
            dUs.abs() >= 0.03 ||
            dDt.abs() >= 0.03 ||
            dEd.abs() >= 0.03 ||
            dSh.abs() >= 0.025 ||
            dDn.abs() >= 0.025) {
          next = next.updateTuningPreference(
            sceneKey: sceneKey,
            aiDelta: dAi,
            textureDelta: dTx,
            clarityDelta: dCl,
            unsharpDelta: dUs,
            detailDelta: dDt,
            edgeDelta: dEd,
            sharpenDelta: dSh,
            denoiseDelta: dDn,
          );
        }
      }
      if (success && usedFaceRestore && usedFaceFidelityW != null) {
        next = next.updateFaceRestoreFeedback(
          accepted: true,
          fidelityW: usedFaceFidelityW,
        );
      }
      if (success && usedOldPhotoRestore) {
        next = next.updateOldPhotoFeedback(
          accepted: true,
          scratchStrength: usedOldPhotoScratch,
          toneStrength: usedOldPhotoTone,
        );
      }
      if (success && userEditedBlend && usedBlendAlpha != null) {
        next = next.updateBlendFeedback(enabled: true, alpha: usedBlendAlpha);
      }
      return next;
    });
  }

  /// Records whether the user accepted or dismissed a moiré prompt.
  static Future<SmartRlPolicy> recordMoireFeedback({
    required bool accepted,
    double? chosenStrength,
  }) {
    return _mutate(
      (p) => p.updateMoireFeedback(
        accepted: accepted,
        chosenStrength: chosenStrength,
      ),
    );
  }

  /// Records explicit user acceptance/dismissal of CodeFormer face restore suggestions.
  static Future<SmartRlPolicy> recordFaceRestoreFeedback({
    required bool accepted,
    double? fidelityW,
  }) {
    return _mutate(
      (p) => p.updateFaceRestoreFeedback(
        accepted: accepted,
        fidelityW: fidelityW,
      ),
    );
  }

  /// Records explicit user acceptance/dismissal of Old Photo scratch/tone restoration.
  static Future<SmartRlPolicy> recordOldPhotoFeedback({
    required bool accepted,
    double? scratchStrength,
    double? toneStrength,
  }) {
    return _mutate(
      (p) => p.updateOldPhotoFeedback(
        accepted: accepted,
        scratchStrength: scratchStrength,
        toneStrength: toneStrength,
      ),
    );
  }

  /// Records manual user override on static-image TTA self-ensemble mode.
  static Future<SmartRlPolicy> recordTtaFeedback({required int chosenMode}) {
    return _mutate((p) => p.updateTtaFeedback(chosenMode: chosenMode));
  }

  /// Records manual user override on model weight blending.
  static Future<SmartRlPolicy> recordBlendFeedback({
    required bool enabled,
    double? alpha,
  }) {
    return _mutate(
      (p) => p.updateBlendFeedback(enabled: enabled, alpha: alpha),
    );
  }

  /// Clears all learned RL weights & Q-values back to factory priors.
  static Future<SmartRlPolicy> reset() {
    return _serialized(() async {
      _policy = SmartRlPolicy.empty;
      _loaded = true;
      final file = _policyFile();
      for (final f in [file, File('${file.path}.bak')]) {
        try {
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      return _policy;
    });
  }
}
