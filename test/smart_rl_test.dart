import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_scale/core/models/media_models.dart';
import 'package:lumina_scale/core/services/lumina_service.dart';
import 'package:lumina_scale/core/services/semantic_vision_service.dart';
import 'package:lumina_scale/core/services/smart_learning_service.dart';
import 'package:lumina_scale/core/services/smart_recommender_service.dart';
import 'package:lumina_scale/core/theme/lumina_theme.dart';
import 'package:lumina_scale/core/widgets/hud_language.dart';
import 'package:lumina_scale/core/widgets/translations.dart';
import 'package:lumina_scale/features/workbench/settings_dialog.dart';
import 'package:material_ui/material_ui.dart';

void _expectNoChinese(WidgetTester tester) {
  final han = RegExp(r'[一-龥]');
  final labels = <String>[
    for (final text in tester.widgetList<RichText>(find.byType(RichText)))
      text.text.toPlainText(),
    for (final tip in tester.widgetList<Tooltip>(find.byType(Tooltip)))
      tip.message ?? '',
  ];
  expect(labels.where(han.hasMatch), isEmpty);
}

void main() {
  test('SmartRlPolicy cold-start is zero-distortion and learns model, tuning, classifier and moiré preferences', () {
    const empty = SmartRlPolicy.empty;
    expect(empty.isEmpty, isTrue);
    expect(
      empty.modelScoreBonus(
        sceneKey: 'image_photo_general',
        priority: PerformancePriority.quality,
        scale: ScaleFactor.x2,
        modelId: 'remacri-4x',
      ),
      0.0,
    );
    expect(
      empty.animeLogitAdjustment(List.filled(SmartRlPolicy.featureDim, 0.5)),
      0.0,
    );
    expect(empty.tuningAdjustment('image_photo_general').aiDelta, 0.0);
    expect(empty.moireClusterThresholdBias, 0);
    expect(empty.learnedMoireStrength, isNull);

    // v1(8D), v2(10D) & v3(12D) -> v4 backwards-compatible migration
    final migratedV1 = SmartRlPolicy.fromJson({
      'v': 1,
      'total': 3,
      'clsN': 2,
      'b': 0.25,
      'w': [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8],
    });
    expect(migratedV1.version, 4);
    expect(migratedV1.classifierWeights.length, SmartRlPolicy.featureDim);
    expect(migratedV1.classifierWeights[7], closeTo(0.8, 0.001));
    expect(migratedV1.classifierWeights[8], 0.0);
    expect(migratedV1.classifierWeights[11], 0.0);

    final migratedV2 = SmartRlPolicy.fromJson({
      'v': 2,
      'total': 4,
      'clsN': 2,
      'b': -0.1,
      'w': [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, -0.5],
      'tuning': {
        'image_photo_general': {'ai': 0.08, 'tx': -0.06, 'n': 2},
      },
    });
    expect(migratedV2.version, 4);
    expect(migratedV2.classifierWeights.length, 12);
    expect(migratedV2.classifierWeights[9], closeTo(-0.5, 0.001));
    expect(migratedV2.classifierWeights[10], 0.0);
    expect(migratedV2.classifierWeights[11], 0.0);
    final v2Adj = migratedV2.tuningAdjustment('image_photo_general');
    expect(v2Adj.aiDelta, closeTo(0.08, 0.001));
    expect(v2Adj.clarityDelta, 0.0);
    expect(v2Adj.sharpenDelta, 0.0);
    expect(v2Adj.denoiseDelta, 0.0);

    // 1. Contextual bandit TD updates promote preferred model & penalize failing model
    var policy = empty
        .updateModelReward(
          sceneKey: 'image_photo_general',
          priority: PerformancePriority.quality,
          scale: ScaleFactor.x2,
          modelId: 'high-fidelity-4x',
          reward: -1.2,
          succeeded: false,
        )
        .updateModelReward(
          sceneKey: 'image_photo_general',
          priority: PerformancePriority.quality,
          scale: ScaleFactor.x2,
          modelId: 'remacri-4x',
          reward: 1.0,
          succeeded: true,
          msPerMp: 420,
        );
    final hiBonus = policy.modelScoreBonus(
      sceneKey: 'image_photo_general',
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      modelId: 'high-fidelity-4x',
    );
    final remBonus = policy.modelScoreBonus(
      sceneKey: 'image_photo_general',
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      modelId: 'remacri-4x',
    );
    expect(remBonus, greaterThan(0.4));
    expect(hiBonus, lessThan(-0.4));
    expect(remBonus, greaterThan(hiBonus + 0.8));

    // Broad context transfer works for a different scale on same scene/priority
    final transferBonus = policy.modelScoreBonus(
      sceneKey: 'image_photo_general',
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x4,
      modelId: 'remacri-4x',
    );
    expect(transferBonus, greaterThan(0.1));

    // 2. Online logistic classifier calibration shifts borderline features smoothly & stays bounded
    final borderline = <double>[
      0.62, 0.42, 0.25, 0.52, 0.22, 0.35, 0.20, 0.15, 0.05, 0.30, 0.55, 0.48,
    ];
    for (int i = 0; i < 4; i++) {
      policy = policy.updateSceneClassifier(
        features: borderline,
        targetIsAnime: true,
        currentLogit: -0.2,
      );
    }
    final logitDelta = policy.animeLogitAdjustment(borderline);
    expect(logitDelta, greaterThan(0.35));
    expect(logitDelta, lessThanOrEqualTo(1.6));

    // 3. Continuous tuning residual learning
    policy = policy
        .updateTuningPreference(
          sceneKey: 'image_photo_general',
          aiDelta: -0.10,
          textureDelta: 0.14,
        )
        .updateTuningPreference(
          sceneKey: 'image_photo_general',
          aiDelta: -0.10,
          textureDelta: 0.14,
        );
    final adj = policy.tuningAdjustment('image_photo_general');
    expect(adj.aiDelta, lessThan(-0.07));
    expect(adj.textureDelta, greaterThan(0.10));

    // 4. Moiré dismissal calibration raises cluster threshold bias; >=2 accepts expose preferred strength
    var moireAcceptPolicy = empty
        .updateMoireFeedback(accepted: true, chosenStrength: 0.35)
        .updateMoireFeedback(accepted: true, chosenStrength: 0.35);
    expect(moireAcceptPolicy.learnedMoireStrength, isNotNull);
    expect(moireAcceptPolicy.learnedMoireStrength!, lessThan(0.50));

    for (int i = 0; i < 4; i++) {
      policy = policy.updateMoireFeedback(accepted: false);
    }
    expect(policy.moireClusterThresholdBias, 2);

    // JSON round-trip preserves everything faithfully
    final roundTrip = SmartRlPolicy.fromJson(policy.toJson());
    expect(roundTrip.totalFeedback, policy.totalFeedback);
    expect(roundTrip.classifierUpdates, policy.classifierUpdates);
    expect(
      roundTrip.modelScoreBonus(
        sceneKey: 'image_photo_general',
        priority: PerformancePriority.quality,
        scale: ScaleFactor.x2,
        modelId: 'remacri-4x',
      ),
      closeTo(remBonus, 0.005),
    );
    expect(
      roundTrip.animeLogitAdjustment(borderline),
      closeTo(logitDelta, 0.005),
    );
    expect(roundTrip.moireClusterThresholdBias, 2);
  });

  test('SmartLearningService persists atomically and steers real SmartRecommenderService ranking', () async {
    final dir = await Directory.systemTemp.createTemp('lumina_rl_test_');
    addTearDown(() async {
      SmartLearningService.configureForTest(null);
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    final policyFile = File('${dir.path}/smart_rl_policy.json');
    SmartLearningService.configureForTest(policyFile);

    // Generate a real textured sample photo via FFmpeg
    final imgPath = '${dir.path}/sample_photo.png';
    final r = await Process.run('ffmpeg', [
      '-v', 'error',
      '-f', 'lavfi',
      '-i', 'nullsrc=s=640x360,geq=lum=120+10*sin(X*1.1)*sin(Y*.65)+16*sin(Y/51):cb=128:cr=128',
      '-frames:v', '1',
      imgPath,
    ]);
    expect(r.exitCode, 0, reason: r.stderr.toString());

    final service = LuminaEngineService();
    final rawCatalog = await service.loadModelManifest();
    // Pretend all photo models are installed so ranking changes are directly observable
    final catalog = [
      for (final m in rawCatalog)
        m.category == 'photo_sr' ? m.copyWith(isInstalled: true) : m,
    ];
    final spec = await service.probeLocalFile(imgPath);

    // Cold-start baseline
    final baseline = await SmartRecommenderService.recommendFor(
      media: spec,
      catalog: catalog,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
    );
    final initialIdeal = baseline.idealUpscaleModelId;
    expect(initialIdeal, isNot('remacri-4x'));
    expect(baseline.rlApplied, isFalse);
    expect(baseline.sceneKey, isNotEmpty);
    expect(baseline.sceneConfidence, inInclusiveRange(0.55, 0.99));
    expect(baseline.featureVector.length, SmartRlPolicy.featureDim);

    // User dislikes default and overrides to remacri-4x + custom texture preference
    await SmartLearningService.recordModelOverride(
      sceneKey: baseline.sceneKey,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      recommendedModelId: baseline.appliedUpscaleModelId,
      chosenModelId: 'remacri-4x',
    );
    await SmartLearningService.recordExecutionOutcome(
      sceneKey: baseline.sceneKey,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      modelId: 'remacri-4x',
      success: true,
      elapsedMs: 650,
      megapixels: spec.megapixels,
      userEditedTuning: true,
      baseSuggestedTuning: baseline.uncalibratedTuning,
      usedTuning: baseline.uncalibratedTuning.copyWith(
        ai: baseline.uncalibratedTuning.ai - 0.12,
        texture: baseline.uncalibratedTuning.texture + 0.10,
      ),
    );
    // Untouched auto run (userEditedTuning=false) must NOT decay learned tuning offset
    final beforeUntouched =
        SmartLearningService.currentPolicy.tuningAdjustment(baseline.sceneKey);
    await SmartLearningService.recordExecutionOutcome(
      sceneKey: baseline.sceneKey,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      modelId: 'remacri-4x',
      success: true,
      elapsedMs: 650,
      megapixels: spec.megapixels,
      userEditedTuning: false,
      baseSuggestedTuning: baseline.uncalibratedTuning,
      usedTuning: baseline.uncalibratedTuning.copyWith(
        ai: baseline.uncalibratedTuning.ai - 0.05,
        texture: baseline.uncalibratedTuning.texture + 0.04,
      ),
    );
    final afterUntouched =
        SmartLearningService.currentPolicy.tuningAdjustment(baseline.sceneKey);
    expect(afterUntouched.samples, beforeUntouched.samples);
    expect(afterUntouched.aiDelta, closeTo(beforeUntouched.aiDelta, 1e-6));

    // Explicit 👎 + excludeModelIds guarantees immediate switch away from current top model
    final nextAfterDislike = await SmartRecommenderService.recommendFor(
      media: spec,
      catalog: catalog,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      excludeModelIds: const {'remacri-4x'},
    );
    expect(nextAfterDislike.appliedUpscaleModelId, isNot('remacri-4x'));

    // Word boundary guard: 'chair.jpg' must NOT match 'hair' -> 'remacri-4x'
    final chairSpec = MediaSpec(
      path: spec.path,
      fileName: 'chair.jpg',
      kind: MediaKind.image,
      fileSizeBytes: spec.fileSizeBytes,
      containerFormat: 'jpg',
      width: 2400,
      height: 1600,
      megapixels: 3.84,
    );
    final chairRec = await SmartRecommenderService.recommendFor(
      media: chairSpec,
      catalog: catalog,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      policy: SmartRlPolicy.empty,
    );
    expect(chairRec.idealUpscaleModelId, isNot('remacri-4x'));

    // English translation key fix check (zero Chinese leak when idealNeedsDownload=true)
    final enNotInstalled = toEnglish(
      '首选 High-Fidelity 4x（未下载）· 当前自动选用 Real-ESRGAN x4+',
    );
    expect(enNotInstalled, isNot(matches(RegExp(r'[一-龥]'))));

    // Regression: excludeModelIds must fall back to an installed same-category model
    // OUTSIDE priorityChain (Tier 2) before ever re-picking an excluded model (Tier 3).
    final sparseCatalog = [
      for (final m in rawCatalog)
        m.copyWith(
          isInstalled: m.id == 'high-fidelity-4x' || m.id == '4x-nmkd-siax',
        ),
    ];
    final sparseExcluded = await SmartRecommenderService.recommendFor(
      media: chairSpec,
      catalog: sparseCatalog,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      policy: SmartRlPolicy.empty,
      excludeModelIds: const {'high-fidelity-4x'},
    );
    expect(sparseExcluded.appliedUpscaleModelId, '4x-nmkd-siax');

    // Regression: isFallbackRun=true must NOT inflate Q-table for fallback model
    final fallbackBefore = SmartLearningService.currentPolicy.actionVisits(
      sceneKey: 'image_photo_general',
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      modelId: 'upscayl-lite-4x',
    );
    await SmartLearningService.recordExecutionOutcome(
      sceneKey: 'image_photo_general',
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      modelId: 'upscayl-lite-4x',
      success: true,
      elapsedMs: 300,
      megapixels: 1.0,
      isFallbackRun: true,
    );
    expect(
      SmartLearningService.currentPolicy.actionVisits(
        sceneKey: 'image_photo_general',
        priority: PerformancePriority.quality,
        scale: ScaleFactor.x2,
        modelId: 'upscayl-lite-4x',
      ),
      fallbackBefore,
    );

    // Regression: anti-phase red-cyan moiré on native patch must trigger moiré & isolated bucket
    final moireImg = '${dir.path}/rainbow_moire.png';
    final mr = await Process.run('ffmpeg', [
      '-v', 'error',
      '-f', 'lavfi',
      '-i',
      "nullsrc=s=512x512,format=rgb24,geq=r='112+28*sin(Y/37)+22*cos(X*3.14159)':g='114+26*sin(Y/43)+12*cos(X*3.14159)':b='110+24*cos(Y/49)-22*cos(X*3.14159)'",
      '-frames:v', '1',
      moireImg,
    ]);
    expect(mr.exitCode, 0, reason: mr.stderr.toString());
    final moireSpec = await service.probeLocalFile(moireImg);
    final moireRec = await SmartRecommenderService.recommendFor(
      media: moireSpec,
      catalog: catalog,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      policy: SmartRlPolicy.empty,
    );
    expect(moireRec.moireRiskDetected, isTrue);
    expect(moireRec.sceneKey, 'image_photo_moire');

    // Regression: thin-ink B&W manga survives flags=area downscaling into image_manga
    final thinMangaImg = '${dir.path}/thin_page.png';
    final tm = await Process.run('ffmpeg', [
      '-v', 'error',
      '-f', 'lavfi',
      '-i',
      'color=c=#f8f8f8:s=1024x1024,drawgrid=w=32:h=32:t=2:c=#181818,drawbox=x=40:y=40:w=944:h=944:color=#101010:t=8',
      '-frames:v', '1',
      thinMangaImg,
    ]);
    expect(tm.exitCode, 0, reason: tm.stderr.toString());
    final thinMangaSpec = await service.probeLocalFile(thinMangaImg);
    final thinMangaRec = await SmartRecommenderService.recommendFor(
      media: thinMangaSpec,
      catalog: catalog,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      policy: SmartRlPolicy.empty,
    );
    expect(thinMangaRec.recommendedPreset, ContentPreset.anime);
    expect(thinMangaRec.sceneKey, 'image_manga');
    expect(thinMangaRec.moireRiskDetected, isFalse);

    // Regression: pastel/colored-outline cel anime (no pure black ink) classifies as anime
    final pastelCelImg = '${dir.path}/pastel_frame.png';
    final pc = await Process.run('ffmpeg', [
      '-v', 'error',
      '-f', 'lavfi',
      '-i',
      'color=c=#ffe8d6:s=960x540,drawbox=x=80:y=60:w=360:h=400:color=#8b5a4a:t=4,drawbox=x=500:y=90:w=360:h=340:color=#6bb8ff:t=fill,drawbox=x=500:y=90:w=360:h=340:color=#5a6d9c:t=4',
      '-frames:v', '1',
      pastelCelImg,
    ]);
    expect(pc.exitCode, 0, reason: pc.stderr.toString());
    final pastelCelSpec = await service.probeLocalFile(pastelCelImg);
    final pastelCelRec = await SmartRecommenderService.recommendFor(
      media: pastelCelSpec,
      catalog: catalog,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      policy: SmartRlPolicy.empty,
    );
    expect(pastelCelRec.recommendedPreset, ContentPreset.anime);
    expect(pastelCelRec.moireRiskDetected, isFalse);

    // Regression: sepia/yellowed vintage manga classifies into image_manga via tintedMonoRatio
    final sepiaMangaImg = '${dir.path}/sepia_page.png';
    final sm = await Process.run('ffmpeg', [
      '-v', 'error',
      '-f', 'lavfi',
      '-i',
      'color=c=#f4ebd0:s=1024x1024,drawgrid=w=28:h=28:t=2:c=#4a3b2c,drawbox=x=40:y=40:w=944:h=944:color=#3a2c1e:t=8',
      '-frames:v', '1',
      sepiaMangaImg,
    ]);
    expect(sm.exitCode, 0, reason: sm.stderr.toString());
    final sepiaMangaSpec = await service.probeLocalFile(sepiaMangaImg);
    final sepiaMangaRec = await SmartRecommenderService.recommendFor(
      media: sepiaMangaSpec,
      catalog: catalog,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      policy: SmartRlPolicy.empty,
    );
    expect(sepiaMangaRec.recommendedPreset, ContentPreset.anime);
    expect(sepiaMangaRec.sceneKey, 'image_manga');
    expect(sepiaMangaRec.moireRiskDetected, isFalse);

    // Regression: white-backdrop studio product/food photo (no drawn contours) stays photo
    final productImg = '${dir.path}/white_studio_dish.png';
    final pr = await Process.run('ffmpeg', [
      '-v', 'error',
      '-f', 'lavfi',
      '-i',
      "nullsrc=s=640x480,format=rgb24,geq=r='if(lt(hypot(X-320,Y-240),110),235-0.18*hypot(X-320,Y-240),250)':g='if(lt(hypot(X-320,Y-240),110),150-0.22*hypot(X-320,Y-240),250)':b='if(lt(hypot(X-320,Y-240),110),35+0.15*hypot(X-320,Y-240),248)'",
      '-frames:v', '1',
      productImg,
    ]);
    expect(pr.exitCode, 0, reason: pr.stderr.toString());
    final productSpec = await service.probeLocalFile(productImg);
    final productRec = await SmartRecommenderService.recommendFor(
      media: productSpec,
      catalog: catalog,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      policy: SmartRlPolicy.empty,
    );
    expect(productRec.recommendedPreset, ContentPreset.photo);
    expect(productRec.moireRiskDetected, isFalse);

    // Regression: v1/v2/v3 -> v4 JSON upgrades version to 4
    expect(
      SmartRlPolicy.fromJson(const {'v': 1, 'total': 1}).version,
      4,
    );
    expect(
      SmartRlPolicy.fromJson(const {'v': 2, 'total': 1}).version,
      4,
    );
    expect(
      SmartRlPolicy.fromJson(const {'v': 3, 'total': 1}).version,
      4,
    );

    expect(policyFile.existsSync(), isTrue);
    expect(File('${policyFile.path}.bak').existsSync(), isTrue);

    // Simulate app restart: clear in-memory cache and reload from disk
    SmartLearningService.configureForTest(policyFile);
    final reloaded = await SmartLearningService.load();
    expect(reloaded.totalFeedback, greaterThanOrEqualTo(2));

    // Re-recommend: RL should now promote remacri-4x AND apply learned texture offset!
    final adapted = await SmartRecommenderService.recommendFor(
      media: spec,
      catalog: catalog,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
    );
    expect(adapted.idealUpscaleModelId, 'remacri-4x');
    expect(adapted.appliedUpscaleModelId, 'remacri-4x');
    expect(adapted.rlApplied, isTrue);
    expect(
      adapted.suggestedTuning.texture,
      greaterThan(baseline.suggestedTuning.texture),
    );
    expect(
      adapted.suggestedTuning.ai,
      lessThan(baseline.suggestedTuning.ai),
    );

    // Reset clears disk and restores baseline behavior
    await SmartLearningService.reset();
    expect(policyFile.existsSync(), isFalse);
    final restored = await SmartRecommenderService.recommendFor(
      media: spec,
      catalog: catalog,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
    );
    expect(restored.idealUpscaleModelId, initialIdeal);
    expect(restored.rlApplied, isFalse);
  });

  testWidgets('SettingsDialog shows RL memory telemetry and resets cleanly in ZH & EN', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    bool resetCalled = false;
    const summary = SmartLearningSummary(
      totalFeedback: 9,
      learnedScenes: 3,
      classifierUpdates: 2,
      modelEntries: 5,
    );

    for (final english in [false, true]) {
      resetCalled = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: LuminaTheme.dark(),
          builder: (_, child) => HudLanguage(english: english, child: child!),
          home: Scaffold(
            body: SettingsDialog(
              key: ValueKey(english),
              compact: false,
              english: english,
              adaptiveEngine: true,
              onAdaptiveChanged: (_) {},
              onChanged: (_, _) {},
              learningSummary: summary,
              onResetLearning: () async => resetCalled = true,
            ),
          ),
        ),
      );
      await tester.pump();
      if (english) _expectNoChinese(tester);
      expect(
        find.textContaining(english ? '9 feedback events' : '已积累 9 次反馈'),
        findsOneWidget,
      );
      await tester.tap(find.text(english ? 'Reset' : '重置记忆'));
      await tester.pumpAndSettle();
      expect(resetCalled, isTrue);
      expect(
        find.textContaining(english ? 'Local RL ready' : '本地强化学习已就绪'),
        findsOneWidget,
      );
      if (english) _expectNoChinese(tester);
      expect(tester.takeException(), isNull);
    }
  });

  test('SemanticVisionService runs native MobileCLIP2-S0 ncnn inference and supports clean fallback', () {
    final modelDir = SemanticVisionService.resolveModelDir();
    expect(modelDir, isNotNull);

    // Build a synthetic 256x256 RGB24 frame (cel-like colored blocks)
    final rgb = Uint8List(256 * 256 * 3);
    for (int y = 0; y < 256; y++) {
      for (int x = 0; x < 256; x++) {
        final idx = (y * 256 + x) * 3;
        rgb[idx] = x < 128 ? 245 : 80;
        rgb[idx + 1] = y < 128 ? 210 : 140;
        rgb[idx + 2] = 235;
      }
    }

    SemanticVisionService.enabled = true;
    final res = SemanticVisionService.classifyRgbSync(rgb, 256, 256);
    expect(res, isNotNull);
    expect(res!.classProbs.length, greaterThanOrEqualTo(10));
    expect(res.classProbs.containsKey('anime_background'), isTrue);
    expect(res.classProbs.containsKey('real_animal'), isTrue);
    expect(res.animeProb, inInclusiveRange(0.0, 1.0));
    expect(res.bestClassProb, inInclusiveRange(0.0, 1.0));
    final sumProbs = res.classProbs.values.fold<double>(0.0, (a, b) => a + b);
    expect(sumProbs, closeTo(1.0, 1e-3));

    // Regression: multi-frame video aggregate supports dynamic anime_background class
    // without hardcoded 4-class whitelist, and preserves domain margin consensus.
    final bgFrame = const SemanticVisionResult(
      bestClass: 'anime_background',
      bestClassProb: 0.88,
      animeProb: 0.96,
      animeLogit: 3.18,
      classProbs: {
        'anime_background': 0.88,
        'anime_painterly': 0.08,
        'ai_photo': 0.03,
        'real_architecture': 0.01,
      },
      maxPhotoSim: 0.24,
      maxAnimeSim: 0.272,
    );
    final agg = SemanticVisionResult.aggregate([bgFrame, bgFrame, bgFrame]);
    expect(agg, isNotNull);
    expect(agg!.bestClass, 'anime_background');
    expect(agg.animeProb, greaterThan(0.90));
    expect(agg.animeLogit, greaterThan(2.0));
    expect(agg.nonMangaAnimeProb, closeTo(0.96, 1e-3));

    // Graceful physical-only fallback when disabled
    SemanticVisionService.enabled = false;
    addTearDown(() => SemanticVisionService.enabled = true);
    expect(SemanticVisionService.classifyRgbSync(rgb, 256, 256), isNull);
  });

  test('Dual-brain classification is 100% invariant to deceptive filenames', () async {
    final dir = await Directory.systemTemp.createTemp('lumina_name_inv_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;
    final srcImg = '${dir.path}${sep}base_sample.jpg';
    final r = await Process.run('ffmpeg', [
      '-y', '-v', 'error', '-f', 'lavfi', '-i',
      'nullsrc=s=800x600,format=rgb24,geq=r=clip(128+95*sin(X/26)+18*cos(Y/19)\\,0\\,255)'
      ':g=clip(128+85*cos(Y/23)+14*sin(X/17)\\,0\\,255)'
      ':b=clip(128+90*sin((X+Y)/29)\\,0\\,255)',
      '-frames:v', '1', '-q:v', '2', srcImg,
    ]);
    expect(r.exitCode, 0, reason: r.stderr.toString());

    final service = LuminaEngineService();
    final catalog = (await service.loadModelManifest())
        .map((m) => m.copyWith(isInstalled: true))
        .toList();
    final deceptiveNames = const [
      'neutral_sample.jpg',
      'IMG_20261226_110022.jpg',
      'pixiv_anime_waifu_2d.jpg',
      '1942_old_vintage_retro_photo.jpg',
      'architecture_forest_hair_fabric.jpg',
    ];
    SmartModelRecommendation? first;
    for (final name in deceptiveNames) {
      final copyPath = '${dir.path}$sep$name';
      await File(srcImg).copy(copyPath);
      final spec = await service.probeLocalFile(copyPath);
      final rec = await SmartRecommenderService.recommendFor(
        media: spec,
        catalog: catalog,
        priority: PerformancePriority.quality,
        scale: ScaleFactor.x2,
        policy: SmartRlPolicy.empty,
      );
      if (first == null) {
        first = rec;
      } else {
        expect(rec.recommendedPreset, first.recommendedPreset, reason: name);
        expect(rec.sceneKey, first.sceneKey, reason: name);
        expect(rec.appliedUpscaleModelId, first.appliedUpscaleModelId, reason: name);
        expect(rec.suggestFaceRestore, first.suggestFaceRestore, reason: name);
        expect(rec.suggestOldPhotoRestore, first.suggestOldPhotoRestore, reason: name);
        expect(rec.moireRiskDetected, first.moireRiskDetected, reason: name);
      }
    }
  });

  test('Drawing-software metadata on a real photo does not hijack strong semantic photo verdict', () async {
    const realVintage =
        r'C:\Users\cxk\.gemini\antigravity\brain\e16305f5-4080-49a4-ac3c-fa888ad29fd0\.user_uploaded\media_1798219714076_27ea2847.jpg';
    if (!File(realVintage).existsSync()) return;

    final dir = await Directory.systemTemp.createTemp('lumina_sw_trap_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final raw = await File(realVintage).readAsBytes();
    final xmpPayload =
        'http://ns.adobe.com/xap/1.0/\x00<xmp:CreatorTool>Clip Studio Paint PRO 3.0</xmp:CreatorTool>'
            .codeUnits;
    final segLen = xmpPayload.length + 2;
    final poisonedPath = '${dir.path}${Platform.pathSeparator}pixiv_anime_csp.jpg';
    await File(poisonedPath).writeAsBytes([
      raw[0],
      raw[1],
      0xFF,
      0xE1,
      (segLen >> 8) & 0xFF,
      segLen & 0xFF,
      ...xmpPayload,
      ...raw.sublist(2),
    ]);

    final service = LuminaEngineService();
    final catalog = (await service.loadModelManifest())
        .map((m) => m.copyWith(isInstalled: true))
        .toList();
    final rec = await SmartRecommenderService.recommendFor(
      media: await service.probeLocalFile(poisonedPath),
      catalog: catalog,
      priority: PerformancePriority.quality,
      scale: ScaleFactor.x2,
      policy: SmartRlPolicy.empty,
    );
    expect(rec.recommendedPreset, ContentPreset.photo, reason: rec.reason);
    expect(rec.lockedByMetadata, isFalse);
  });

  test('SmartRlPolicy v4 learns 8D continuous texture/post-process residuals and booster preferences', () {
    var policy = SmartRlPolicy.empty;
    for (int i = 0; i < 3; i++) {
      policy = policy.updateTuningPreference(
        sceneKey: 'image_noisy_photo',
        aiDelta: -0.08,
        textureDelta: -0.05,
        clarityDelta: 0.06,
        unsharpDelta: -0.04,
        detailDelta: 0.0,
        edgeDelta: 0.0,
        sharpenDelta: -0.05,
        denoiseDelta: 0.10,
      );
    }
    final adj = policy.tuningAdjustment('image_noisy_photo');
    expect(adj.samples, 3);
    expect(adj.aiDelta, closeTo(-0.08, 0.01));
    expect(adj.clarityDelta, closeTo(0.06, 0.01));
    expect(adj.sharpenDelta, closeTo(-0.05, 0.01));
    expect(adj.denoiseDelta, closeTo(0.10, 0.01));

    // Face / Old Photo / TTA / Blend RL preferences round-trip cleanly through JSON
    policy = policy
        .updateFaceRestoreFeedback(accepted: true, fidelityW: 0.48)
        .updateFaceRestoreFeedback(accepted: true, fidelityW: 0.44)
        .updateOldPhotoFeedback(
          accepted: true,
          scratchStrength: 0.80,
          toneStrength: 0.72,
        )
        .updateOldPhotoFeedback(
          accepted: true,
          scratchStrength: 0.78,
          toneStrength: 0.70,
        )
        .updateTtaFeedback(chosenMode: 0)
        .updateTtaFeedback(chosenMode: 0)
        .updateBlendFeedback(enabled: true, alpha: 0.40)
        .updateBlendFeedback(enabled: true, alpha: 0.42);

    final roundTripped = SmartRlPolicy.fromJson(policy.toJson());
    expect(roundTripped.version, 4);
    expect(roundTripped.learnedFaceFidelityW, isNotNull);
    expect(roundTripped.learnedFaceFidelityW!, lessThan(0.58));
    expect(roundTripped.learnedOldPhotoScratch, greaterThan(0.70));
    expect(roundTripped.learnedOldPhotoTone, greaterThan(0.62));
    expect(roundTripped.learnedTtaMode, 0);
    expect(roundTripped.learnedBlendAlpha, greaterThan(0.32));
    expect(
      roundTripped.tuningAdjustment('image_noisy_photo').denoiseDelta,
      closeTo(adj.denoiseDelta, 0.005),
    );
  });

  test('8D Smart Texture Matching differentiates noisy, manga, anime, and clean photos', () async {
    final dir = await Directory.systemTemp.createTemp('lumina_8d_texture_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final service = LuminaEngineService();
    final catalog = (await service.loadModelManifest())
        .map((m) => m.copyWith(isInstalled: true))
        .toList();

    Future<SmartModelRecommendation> evalSynthetic(
      String name,
      String lavfi,
    ) async {
      final path = '${dir.path}${Platform.pathSeparator}$name';
      final p = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        lavfi,
        '-frames:v',
        '1',
        path,
      ]);
      expect(p.exitCode, 0, reason: p.stderr.toString());
      final spec = await service.probeLocalFile(path);
      return SmartRecommenderService.recommendFor(
        media: spec,
        catalog: catalog,
        priority: PerformancePriority.quality,
        scale: ScaleFactor.x2,
        policy: SmartRlPolicy.empty,
      );
    }

    final noisyRec = await evalSynthetic(
      'noisy.png',
      'color=c=gray:s=640x360,noise=alls=36:allf=u:all_seed=123',
    );
    final mangaRec = await evalSynthetic(
      'manga.png',
      'color=c=#dadde0:s=256x256,drawgrid=w=30:h=40:t=2:c=#797882',
    );
    final celRec = await evalSynthetic(
      'cel.png',
      'color=c=#ff3388:s=640x360,drawbox=x=40:y=40:w=560:h=280:color=#111118:t=8,drawbox=x=120:y=80:w=220:h=200:color=#44bbff:t=fill',
    );
    final cleanRec = await evalSynthetic(
      'clean.png',
      'nullsrc=s=640x360,geq=lum=120+10*sin(X*1.1)*sin(Y*.65)+16*sin(Y/51):cb=128:cr=128',
    );

    // Noisy photo: controlled bilateral denoise engages, global sharpen suppressed to 0, zero micro-detail boost
    expect(noisyRec.suggestedDenoise, greaterThanOrEqualTo(0.12));
    expect(noisyRec.suggestedSharpen, 0.0);
    expect(noisyRec.suggestedTuning.detail, 0.0);
    expect(noisyRec.suggestedTuning.edge, 0.0);

    // Manga: strong edge boost with zero global USM sharpen (eliminates ink haloing)
    expect(mangaRec.suggestedTuning.edge, greaterThanOrEqualTo(0.14));
    expect(mangaRec.suggestedSharpen, 0.0);
    expect(mangaRec.suggestedDenoise, 0.0);

    // Clean cel anime: controlled edge + low sharpen + zero denoise
    expect(celRec.suggestedTuning.edge, greaterThanOrEqualTo(0.08));
    expect(celRec.suggestedSharpen, lessThanOrEqualTo(0.06));
    expect(celRec.suggestedDenoise, 0.0);

    // Clean high-detail photo: preserves high texture, zero denoise, subtle unsharp/sharpen
    expect(cleanRec.suggestedTuning.texture, closeTo(0.80, 0.01));
    expect(cleanRec.suggestedDenoise, 0.0);
    expect(cleanRec.suggestedSharpen, greaterThan(0.0));
    expect(cleanRec.suggestedTuning.unsharp, greaterThan(0.0));
  });
}
