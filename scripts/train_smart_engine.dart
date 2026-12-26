import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:lumina_scale/core/models/media_models.dart';
import 'package:lumina_scale/core/services/installed_runtime.dart';
import 'package:lumina_scale/core/services/smart_learning_service.dart';
import 'package:lumina_scale/core/services/smart_recommender_service.dart';

/// Multi-folder / multi-domain offline evaluator & Reinforcement Learning trainer
/// for LuminaScale's SmartRecommenderService.
///
/// Usage:
///   dart run scripts/train_smart_engine.dart \
///     --input "F:\folder1" --input "F:\folder2" \
///     --label photo|anime \
///     --output "F:\测试" \
///     [--eval-only] [--sync-cache] [--epochs 3] [--concurrency 6]
///
/// Multi-domain manifest mode:
///   dart run scripts/train_smart_engine.dart \
///     --manifest "F:\测试\scouted_dataset\manifest.json" \
///     --output "F:\测试\scouted_eval" \
///     [--policy "models_cache\smart_rl_policy.json"] \
///     [--eval-only] [--val-split 0.3] [--epochs 4]
Future<void> main(List<String> args) async {
  final inputDirs = <String>[];
  final animeInputDirs = <String>[];
  String? manifestPath;
  String? policyPath;
  String? outputDir;
  String label = 'photo';
  bool evalOnly = false;
  bool syncCache = false;
  bool seedPriors = false;
  int epochs = 3;
  int concurrency = 6;
  double valSplit = 0.2;

  for (int i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--input':
        if (i + 1 < args.length) inputDirs.add(args[++i]);
      case '--anime-input':
        if (i + 1 < args.length) animeInputDirs.add(args[++i]);
      case '--manifest':
        if (i + 1 < args.length) manifestPath = args[++i];
      case '--policy':
        if (i + 1 < args.length) policyPath = args[++i];
      case '--output':
        if (i + 1 < args.length) outputDir = args[++i];
      case '--label':
        if (i + 1 < args.length) label = args[++i].toLowerCase();
      case '--eval-only':
        evalOnly = true;
      case '--sync-cache':
        syncCache = true;
      case '--seed-priors':
        seedPriors = true;
      case '--epochs':
        if (i + 1 < args.length) {
          epochs = int.tryParse(args[++i]) ?? epochs;
        }
      case '--val-split':
        if (i + 1 < args.length) {
          valSplit = (double.tryParse(args[++i]) ?? valSplit).clamp(0.0, 0.5);
        }
      case '--concurrency':
        if (i + 1 < args.length) {
          concurrency = int.tryParse(args[++i]) ?? concurrency;
        }
    }
  }

  if (manifestPath != null) {
    await _runManifestMode(
      manifestPath: manifestPath,
      policyPath: policyPath,
      outputDir: outputDir ?? 'build/smart_manifest_eval',
      evalOnly: evalOnly,
      syncCache: syncCache,
      epochs: epochs,
      valSplit: valSplit,
      concurrency: concurrency,
    );
    return;
  }

  if (inputDirs.isEmpty) {
    stderr.writeln('Missing --input <folder> or --manifest <manifest.json>');
    exit(2);
  }
  final outDir = Directory(outputDir ?? 'build/smart_train_out');
  await outDir.create(recursive: true);

  final expectedPreset = label == 'anime'
      ? ContentPreset.anime
      : ContentPreset.photo;

  final catalog = await _loadCatalog();
  final inputs = <({String pack, File file})>[];
  for (final dirPath in inputDirs) {
    final dir = Directory(dirPath);
    if (!dir.existsSync()) {
      stderr.writeln('[WARN] Folder not found, skipping: $dirPath');
      continue;
    }
    final packName = dir.uri.pathSegments
        .where((s) => s.isNotEmpty)
        .lastOrNull ?? dir.path;
    final local = <File>[];
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final ext = entity.path.split('.').last.toLowerCase();
      if (mediaExtensions.contains(ext)) {
        local.add(entity);
      }
    }
    local.sort((a, b) => a.path.compareTo(b.path));
    for (final f in local) {
      inputs.add((pack: packName, file: f));
    }
  }

  stdout.writeln(
    '[TRAIN] Found ${inputs.length} media files across ${inputDirs.length} folder(s) (groundTruth=$label)',
  );

  // 1. Probe all files & evaluate COLD-START baseline in parallel
  final stopwatch = Stopwatch()..start();
  final samples = <_SampleEval>[];
  int nextIdx = 0;
  int failedProbes = 0;

  Future<void> worker() async {
    while (true) {
      final idx = nextIdx++;
      if (idx >= inputs.length) break;
      final item = inputs[idx];
      final spec = await _probeMedia(item.file);
      if (spec == null) {
        failedProbes++;
        continue;
      }
      final baseRec = await SmartRecommenderService.recommendFor(
        media: spec,
        catalog: catalog,
        priority: PerformancePriority.quality,
        scale: ScaleFactor.x2,
        policy: SmartRlPolicy.empty,
      );
      samples.add(_SampleEval(pack: item.pack, spec: spec, baseline: baseRec));
    }
  }

  await Future.wait(
    List.generate(math.max(1, concurrency), (_) => worker()),
  );
  samples.sort((a, b) {
    final c = a.pack.compareTo(b.pack);
    return c != 0 ? c : a.spec.fileName.compareTo(b.spec.fileName);
  });

  final baseStats = _summarize(samples, expectedPreset, useTrained: false);
  stdout.writeln(
    '[BASELINE] ${samples.length} files analyzed ($failedProbes probe failed) in '
    '${(stopwatch.elapsedMilliseconds / 1000).toStringAsFixed(1)}s | '
    'Accuracy: ${baseStats.correct}/${baseStats.total} (${(baseStats.accuracy * 100).toStringAsFixed(2)}%) | '
    'Misclassified: ${baseStats.misclassified.length} | '
    'MoireDetected: ${baseStats.moireCount} | '
    'AvgConf: ${(baseStats.avgConfidence * 100).toStringAsFixed(1)}% | '
    'MaxLogit: ${baseStats.maxLogit.toStringAsFixed(2)}',
  );
  stdout.writeln('[BASELINE] Scene distribution: ${baseStats.sceneCounts}');
  stdout.writeln('[BASELINE] Model distribution: ${baseStats.modelCounts}');

  // Per-pack breakdown
  final packs = <String>{for (final s in samples) s.pack}.toList()..sort();
  stdout.writeln('[BASELINE] Per-pack summary:');
  for (final p in packs) {
    final ps = samples.where((s) => s.pack == p).toList();
    final st = _summarize(ps, expectedPreset, useTrained: false);
    stdout.writeln(
      '  - $p: ${st.correct}/${st.total} (${(st.accuracy * 100).toStringAsFixed(1)}%) | '
      'mis=${st.misclassified.length} | moire=${st.moireCount} | '
      'maxLogit=${st.maxLogit.toStringAsFixed(2)} | avgConf=${(st.avgConfidence * 100).toStringAsFixed(1)}%',
    );
  }

  if (baseStats.misclassified.isNotEmpty) {
    stdout.writeln('[BASELINE] Misclassified samples (${baseStats.misclassified.length}):');
    for (final s in baseStats.misclassified.take(30)) {
      final r = s.baseline;
      stdout.writeln(
        '  ! [${s.pack}] ${s.spec.fileName} (${s.spec.kind.name} ${s.spec.width}x${s.spec.height}) -> '
        'pred=${r.recommendedPreset.name} scene="${r.sceneLabel}" '
        'logit=${r.animeLogit.toStringAsFixed(2)} conf=${(r.sceneConfidence * 100).round()}% '
        'model=${r.appliedUpscaleModelId} feat=${r.featureVector.map((v) => v.toStringAsFixed(2)).toList()}',
      );
    }
  }

  final sortedByLogit = List<_SampleEval>.from(samples)
    ..sort((a, b) => b.baseline.animeLogit.compareTo(a.baseline.animeLogit));
  stdout.writeln('[BASELINE] Top 15 highest animeLogit (most borderline):');
  for (final s in sortedByLogit.take(15)) {
    final r = s.baseline;
    stdout.writeln(
      '  * [${s.pack}] ${s.spec.fileName} (${s.spec.kind.name} ${s.spec.width}x${s.spec.height}) | '
      'logit=${r.animeLogit.toStringAsFixed(2)} pred=${r.recommendedPreset.name} '
      'scene="${r.sceneLabel}" moire=${r.moireRiskDetected} '
      'feat=${r.featureVector.map((v) => v.toStringAsFixed(2)).toList()}',
    );
  }

  if (evalOnly) {
    await _writeReport(
      outDir: outDir,
      srcDirs: inputDirs,
      label: label,
      samples: samples,
      packs: packs,
      baseStats: baseStats,
      trainedStats: baseStats,
      policy: SmartRlPolicy.empty,
      animeAnchorPass: 0,
      animeAnchorTotal: 0,
    );
    return;
  }

  // 2. Build balanced synthetic anime/manga anchors (prevents catastrophic forgetting!)
  final tmpAnchors = await Directory.systemTemp.createTemp('lumina_rl_anchors_');
  final animeAnchors = <({String name, MediaSpec spec, SmartModelRecommendation base})>[];
  try {
    const anchorDefs = <String, String>{
      'anchor_cel_1.png':
          'color=c=#ff3388:s=640x360:r=24,drawbox=x=40:y=40:w=560:h=280:color=#111118:t=8,drawbox=x=120:y=80:w=220:h=200:color=#44bbff:t=fill',
      'anchor_cel_2.png':
          'color=c=#22ccff:s=640x360:r=24,drawbox=x=20:y=30:w=600:h=300:color=#0b0c12:t=6,drawbox=x=90:y=60:w=180:h=220:color=#ffee33:t=fill,drawbox=x=330:y=90:w=210:h=160:color=#ff5599:t=fill',
      'anchor_strokes.png':
          'color=c=#dadde0:s=256x256,drawgrid=w=30:h=40:t=2:c=#797882',
      'anchor_anime_vid.mp4':
          'color=c=#ff3388:s=640x360:r=24,drawbox=x=40:y=40:w=560:h=280:color=#111118:t=8,drawbox=x=120:y=80:w=220:h=200:color=#44bbff:t=fill',
    };
    for (final entry in anchorDefs.entries) {
      final path = '${tmpAnchors.path}${Platform.pathSeparator}${entry.key}';
      final isVid = entry.key.endsWith('.mp4');
      final res = await Process.run(InstalledRuntime.ffmpeg, [
        '-v', 'error',
        '-f', 'lavfi',
        '-i', entry.value,
        if (!isVid) ...['-frames:v', '1'] else ...['-c:v', 'libx264', '-r', '24', '-t', '3'],
        path,
      ]);
      if (res.exitCode != 0) continue;
      final spec = await _probeMedia(File(path));
      if (spec == null) continue;
      final rec = await SmartRecommenderService.recommendFor(
        media: spec,
        catalog: catalog,
        policy: SmartRlPolicy.empty,
      );
      animeAnchors.add((name: entry.key, spec: spec, base: rec));
    }

    // Optional real anime validation folders (--anime-input)
    for (final dirPath in animeInputDirs) {
      final dir = Directory(dirPath);
      if (!dir.existsSync()) continue;
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final ext = entity.path.split('.').last.toLowerCase();
        if (!mediaExtensions.contains(ext)) continue;
        final spec = await _probeMedia(entity);
        if (spec == null) continue;
        final rec = await SmartRecommenderService.recommendFor(
          media: spec,
          catalog: catalog,
          policy: SmartRlPolicy.empty,
        );
        animeAnchors.add((name: spec.fileName, spec: spec, base: rec));
      }
    }

    // Deterministic stratified holdout split (every 5th sample when valSplit=0.2)
    final trainSamples = <_SampleEval>[];
    final valSamples = <_SampleEval>[];
    final stride = valSplit > 0 ? math.max(2, (1.0 / valSplit).round()) : 0;
    for (int i = 0; i < samples.length; i++) {
      if (stride > 0 && i % stride == stride - 1) {
        valSamples.add(samples[i]);
      } else {
        trainSamples.add(samples[i]);
      }
    }

    // 3. Multi-epoch balanced classifier calibration (never pollutes qTable with fake unexecuted visits)
    var policy = SmartRlPolicy.empty;
    for (int epoch = 1; epoch <= epochs; epoch++) {
      int corrections = 0;

      for (final s in trainSamples) {
        final cur = await SmartRecommenderService.recommendFor(
          media: s.spec,
          catalog: catalog,
          priority: PerformancePriority.quality,
          scale: ScaleFactor.x2,
          policy: policy,
        );
        final isCorrect = cur.recommendedPreset == expectedPreset;
        final lowMargin = expectedPreset == ContentPreset.photo
            ? cur.animeLogit > -1.0
            : cur.animeLogit < 1.0;

        if ((!isCorrect || lowMargin) &&
            !cur.lockedByMetadata &&
            cur.featureVector.isNotEmpty) {
          policy = policy.updateSceneClassifier(
            features: cur.featureVector,
            targetIsAnime: expectedPreset == ContentPreset.anime,
            currentLogit: cur.animeLogit,
          );
          corrections++;
        }
      }

      // Replay anime anchors to preserve anime/manga precision (zero drift!)
      for (final a in animeAnchors) {
        final cur = await SmartRecommenderService.recommendFor(
          media: a.spec,
          catalog: catalog,
          policy: policy,
        );
        if (cur.recommendedPreset != ContentPreset.anime ||
            cur.animeLogit < 0.9) {
          if (cur.featureVector.isNotEmpty) {
            policy = policy.updateSceneClassifier(
              features: cur.featureVector,
              targetIsAnime: true,
              currentLogit: cur.animeLogit,
            );
          }
        }
      }

      stdout.writeln(
        '[EPOCH $epoch/$epochs] train=${trainSamples.length} val=${valSamples.length} '
        'classifierUpdates=${policy.classifierUpdates} corrections=$corrections '
        'bias=${policy.classifierBias.toStringAsFixed(3)} '
        'w=${policy.classifierWeights.map((v) => v.toStringAsFixed(2)).toList()}',
      );
    }

    // Optional gentle prior seeding (--seed-priors): capped at n=1 per isolated scene bucket
    // so genuine local user feedback & GPU runs remain immediately responsive on click #1.
    if (seedPriors) {
      final seeded = <String>{};
      for (final s in trainSamples) {
        final r = s.baseline;
        if (r.recommendedPreset != expectedPreset || r.sceneKey.isEmpty) continue;
        final seedKey = '${r.sceneKey}|${r.appliedUpscaleModelId}';
        if (!seeded.add(seedKey)) continue;
        policy = policy.updateModelReward(
          sceneKey: r.sceneKey,
          priority: PerformancePriority.quality,
          scale: ScaleFactor.x2,
          modelId: r.appliedUpscaleModelId,
          reward: 0.25,
          succeeded: true,
        );
      }
    }

    if (valSamples.isNotEmpty) {
      int valOk = 0;
      for (final s in valSamples) {
        final vRec = await SmartRecommenderService.recommendFor(
          media: s.spec,
          catalog: catalog,
          priority: PerformancePriority.quality,
          scale: ScaleFactor.x2,
          policy: policy,
        );
        if (vRec.recommendedPreset == expectedPreset) valOk++;
      }
      stdout.writeln(
        '[HOLDOUT VAL] $valOk/${valSamples.length} (${(valOk / valSamples.length * 100).toStringAsFixed(2)}%)',
      );
    }

    // 4. Re-evaluate ALL samples & anime anchors with trained policy
    for (final s in samples) {
      s.trained = await SmartRecommenderService.recommendFor(
        media: s.spec,
        catalog: catalog,
        priority: PerformancePriority.quality,
        scale: ScaleFactor.x2,
        policy: policy,
      );
    }

    int animePass = 0;
    for (final a in animeAnchors) {
      final after = await SmartRecommenderService.recommendFor(
        media: a.spec,
        catalog: catalog,
        policy: policy,
      );
      final ok = after.recommendedPreset == ContentPreset.anime;
      if (ok) animePass++;
      stdout.writeln(
        '[ANCHOR] ${a.name}: pred=${after.recommendedPreset.name} '
        'logit=${after.animeLogit.toStringAsFixed(2)} conf=${(after.sceneConfidence * 100).round()}% '
        'ok=$ok',
      );
    }

    final trainedStats = _summarize(samples, expectedPreset, useTrained: true);
    stdout.writeln(
      '[TRAINED] Accuracy: ${trainedStats.correct}/${trainedStats.total} '
      '(${(trainedStats.accuracy * 100).toStringAsFixed(2)}%) | '
      'Misclassified: ${trainedStats.misclassified.length} | '
      'MoireDetected: ${trainedStats.moireCount} | '
      'AvgConf: ${(trainedStats.avgConfidence * 100).toStringAsFixed(1)}% | '
      'MaxLogit: ${trainedStats.maxLogit.toStringAsFixed(2)} | '
      'AnimeAnchors: $animePass/${animeAnchors.length}',
    );

    // 5. Save trained policy & detailed reports to output folder
    await _writeReport(
      outDir: outDir,
      srcDirs: inputDirs,
      label: label,
      samples: samples,
      packs: packs,
      baseStats: baseStats,
      trainedStats: trainedStats,
      policy: policy,
      animeAnchorPass: animePass,
      animeAnchorTotal: animeAnchors.length,
    );

    if (syncCache) {
      final cacheFile = File(
        'models_cache${Platform.pathSeparator}smart_rl_policy.json',
      );
      await cacheFile.parent.create(recursive: true);
      final encoded = const JsonEncoder.withIndent('  ').convert(policy.toJson());
      await File('${cacheFile.path}.bak').writeAsString(encoded, flush: true);
      await cacheFile.writeAsString(encoded, flush: true);
      stdout.writeln('[SYNC] Updated ${cacheFile.absolute.path}');
    }
  } finally {
    try {
      await tmpAnchors.delete(recursive: true);
    } catch (_) {}
  }
}

class _SampleEval {
  _SampleEval({required this.pack, required this.spec, required this.baseline});
  final String pack;
  final MediaSpec spec;
  final SmartModelRecommendation baseline;
  SmartModelRecommendation? trained;
}

class _EvalStats {
  const _EvalStats({
    required this.total,
    required this.correct,
    required this.misclassified,
    required this.moireCount,
    required this.avgConfidence,
    required this.avgLogit,
    required this.maxLogit,
    required this.sceneCounts,
    required this.modelCounts,
  });

  final int total;
  final int correct;
  final List<_SampleEval> misclassified;
  final int moireCount;
  final double avgConfidence;
  final double avgLogit;
  final double maxLogit;
  final Map<String, int> sceneCounts;
  final Map<String, int> modelCounts;
  double get accuracy => total == 0 ? 1.0 : correct / total;
}

_EvalStats _summarize(
  List<_SampleEval> samples,
  ContentPreset expected, {
  required bool useTrained,
}) {
  int correct = 0;
  int moire = 0;
  double confSum = 0;
  double logitSum = 0;
  double maxLogit = -99.0;
  final mis = <_SampleEval>[];
  final scenes = <String, int>{};
  final models = <String, int>{};

  for (final s in samples) {
    final r = useTrained ? (s.trained ?? s.baseline) : s.baseline;
    if (r.recommendedPreset == expected) {
      correct++;
    } else {
      mis.add(s);
    }
    if (r.moireRiskDetected) moire++;
    confSum += r.sceneConfidence;
    logitSum += r.animeLogit;
    if (r.animeLogit > maxLogit) maxLogit = r.animeLogit;
    scenes[r.sceneLabel] = (scenes[r.sceneLabel] ?? 0) + 1;
    models[r.appliedUpscaleModelId] = (models[r.appliedUpscaleModelId] ?? 0) + 1;
  }
  return _EvalStats(
    total: samples.length,
    correct: correct,
    misclassified: mis,
    moireCount: moire,
    avgConfidence: samples.isEmpty ? 0 : confSum / samples.length,
    avgLogit: samples.isEmpty ? 0 : logitSum / samples.length,
    maxLogit: samples.isEmpty ? 0 : maxLogit,
    sceneCounts: scenes,
    modelCounts: models,
  );
}

Future<List<ModelEntryView>> _loadCatalog() async {
  final raw = await File('assets/models_manifest.json').readAsString();
  final decoded = jsonDecode(raw) as Map<String, dynamic>;
  final list = (decoded['models'] as List).cast<Map<String, dynamic>>();
  final cacheDir = Directory('models_cache');
  return list.map((m) {
    final id = m['id'] as String;
    final dir = Directory('${cacheDir.path}${Platform.pathSeparator}$id');
    final installed =
        id == 'anime4k-v4' ||
        (dir.existsSync() &&
            dir
                .listSync()
                .whereType<File>()
                .any((f) => f.path.endsWith('.param')));
    return ModelEntryView(
      id: id,
      name: m['name'] as String,
      category: m['category'] as String,
      supportedScales: (m['supported_scales'] as List)
          .map((e) => (e as num).toInt())
          .toList(),
      nativeX3: m['native_x3'] == true,
      sizeBytes: (m['size_bytes'] as num).toInt(),
      recommendedPc: m['recommended_pc'] == true,
      recommendedAndroid: m['recommended_android'] == true,
      qualityStars: (m['quality_stars'] as num).toInt(),
      speedStars: (m['speed_stars'] as num).toInt(),
      description: m['description'] as String? ?? '',
      isInstalled: installed,
    );
  }).toList();
}

Future<MediaSpec?> _probeMedia(File file) async {
  try {
    final stat = await file.stat();
    final name = file.uri.pathSegments.last;
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    final isVideo = videoExtensions.contains(ext);

    final res = await Process.run(InstalledRuntime.ffprobe, [
      '-v',
      'quiet',
      '-print_format',
      'json',
      '-show_format',
      '-show_streams',
      file.path,
    ]);
    if (res.exitCode != 0) return null;
    final json = jsonDecode(res.stdout.toString()) as Map<String, dynamic>;
    final streams = (json['streams'] as List? ?? const [])
        .cast<Map<String, dynamic>>();
    final vStream = streams.where((s) => s['codec_type'] == 'video').firstOrNull;
    final aStream = streams.where((s) => s['codec_type'] == 'audio').firstOrNull;
    if (vStream == null) return null;

    int w = (vStream['width'] as num?)?.toInt() ?? 0;
    int h = (vStream['height'] as num?)?.toInt() ?? 0;
    final sideData = (vStream['side_data_list'] as List? ?? const []);
    for (final sd in sideData) {
      if (sd is Map && sd['rotation'] is num) {
        final rot = (sd['rotation'] as num).abs().round() % 360;
        if (rot == 90 || rot == 270) {
          final t = w;
          w = h;
          h = t;
        }
      }
    }
    if (w <= 0 || h <= 0) return null;

    double? fps;
    final rawFps = (vStream['avg_frame_rate'] ?? vStream['r_frame_rate'])
        ?.toString();
    if (rawFps != null && rawFps.contains('/')) {
      final parts = rawFps.split('/');
      final numVal = double.tryParse(parts[0]);
      final denVal = double.tryParse(parts[1]);
      if (numVal != null && denVal != null && denVal > 0) {
        final f = numVal / denVal;
        if (f.isFinite && f > 0 && f < 240) fps = f;
      }
    }

    final format = (json['format'] as Map?)?.cast<String, dynamic>();
    final dur = double.tryParse(
      (format?['duration'] ?? vStream['duration'] ?? '').toString(),
    );
    final totalBps = int.tryParse((format?['bit_rate'] ?? '').toString());
    final videoBps = int.tryParse((vStream['bit_rate'] ?? '').toString());
    final audioBps = int.tryParse((aStream?['bit_rate'] ?? '').toString());

    return MediaSpec(
      path: file.path,
      fileName: name,
      kind: isVideo ? MediaKind.video : MediaKind.image,
      fileSizeBytes: stat.size,
      containerFormat: ext,
      width: w,
      height: h,
      megapixels: (w * h) / 1e6,
      videoCodec: vStream['codec_name']?.toString(),
      audioCodec: aStream?['codec_name']?.toString(),
      totalBitrateBps: totalBps,
      videoBitrateBps: videoBps,
      audioBitrateBps: audioBps,
      fps: isVideo ? fps : null,
      durationSecs: isVideo ? dur : null,
    );
  } catch (_) {
    return null;
  }
}

Future<void> _writeReport({
  required Directory outDir,
  required List<String> srcDirs,
  required String label,
  required List<_SampleEval> samples,
  required List<String> packs,
  required _EvalStats baseStats,
  required _EvalStats trainedStats,
  required SmartRlPolicy policy,
  required int animeAnchorPass,
  required int animeAnchorTotal,
}) async {
  final policyPath =
      '${outDir.path}${Platform.pathSeparator}smart_rl_policy.json';
  await File(policyPath).writeAsString(
    const JsonEncoder.withIndent('  ').convert(policy.toJson()),
    flush: true,
  );

  final rows = <Map<String, dynamic>>[];
  final csv = StringBuffer(
    'pack,file_name,kind,width,height,size_kb,base_preset,base_scene,base_logit,base_conf,base_model,'
    'trained_preset,trained_scene,trained_logit,trained_conf,trained_model,rl_applied,moire_risk,moire_pct,'
    'cel_purity,exact_flat,soft_grad,top16_palette,ink_edge_x10,high_vivid_x3,outline_x25,grain_div12,skin_ratio,color_bins_norm,cel_step_x40,color_ridge_x20\n',
  );
  for (final s in samples) {
    final b = s.baseline;
    final t = s.trained ?? s.baseline;
    final f = t.featureVector.length == SmartRlPolicy.featureDim
        ? t.featureVector
        : List<double>.filled(SmartRlPolicy.featureDim, 0.0);
    rows.add({
      'pack': s.pack,
      'fileName': s.spec.fileName,
      'kind': s.spec.kind.name,
      'width': s.spec.width,
      'height': s.spec.height,
      'sizeBytes': s.spec.fileSizeBytes,
      'baseline': {
        'preset': b.recommendedPreset.name,
        'sceneKey': b.sceneKey,
        'sceneLabel': b.sceneLabel,
        'animeLogit': double.parse(b.animeLogit.toStringAsFixed(4)),
        'confidence': double.parse(b.sceneConfidence.toStringAsFixed(4)),
        'model': b.appliedUpscaleModelId,
        'moireRisk': b.moireRiskDetected,
        'moireCoverage': double.parse(b.moireCoverageRatio.toStringAsFixed(4)),
      },
      'trained': {
        'preset': t.recommendedPreset.name,
        'sceneKey': t.sceneKey,
        'sceneLabel': t.sceneLabel,
        'animeLogit': double.parse(t.animeLogit.toStringAsFixed(4)),
        'confidence': double.parse(t.sceneConfidence.toStringAsFixed(4)),
        'model': t.appliedUpscaleModelId,
        'rlApplied': t.rlApplied,
        'rlNote': t.rlNote,
        'moireRisk': t.moireRiskDetected,
        'moireCoverage': double.parse(t.moireCoverageRatio.toStringAsFixed(4)),
        'tuningAi': double.parse(t.suggestedTuning.ai.toStringAsFixed(3)),
        'tuningTexture':
            double.parse(t.suggestedTuning.texture.toStringAsFixed(3)),
      },
      'features': [for (final v in f) double.parse(v.toStringAsFixed(4))],
    });

    String esc(String v) => '"${v.replaceAll('"', '""')}"';
    csv.writeln([
      esc(s.pack),
      esc(s.spec.fileName),
      s.spec.kind.name,
      s.spec.width,
      s.spec.height,
      (s.spec.fileSizeBytes / 1024).round(),
      b.recommendedPreset.name,
      esc(b.sceneLabel),
      b.animeLogit.toStringAsFixed(3),
      (b.sceneConfidence * 100).toStringAsFixed(1),
      b.appliedUpscaleModelId,
      t.recommendedPreset.name,
      esc(t.sceneLabel),
      t.animeLogit.toStringAsFixed(3),
      (t.sceneConfidence * 100).toStringAsFixed(1),
      t.appliedUpscaleModelId,
      t.rlApplied,
      t.moireRiskDetected,
      (t.moireCoverageRatio * 100).toStringAsFixed(1),
      ...f.map((v) => v.toStringAsFixed(4)),
    ].join(','));
  }

  final perPackSummary = <String, Map<String, dynamic>>{};
  for (final p in packs) {
    final ps = samples.where((s) => s.pack == p).toList();
    final bs = _summarize(
      ps,
      label == 'anime' ? ContentPreset.anime : ContentPreset.photo,
      useTrained: false,
    );
    final ts = _summarize(
      ps,
      label == 'anime' ? ContentPreset.anime : ContentPreset.photo,
      useTrained: true,
    );
    perPackSummary[p] = {
      'total': ts.total,
      'images': ps.where((x) => x.spec.kind == MediaKind.image).length,
      'videos': ps.where((x) => x.spec.kind == MediaKind.video).length,
      'baseAccuracy': bs.accuracy,
      'trainedAccuracy': ts.accuracy,
      'baseMisclassified': bs.misclassified.length,
      'trainedMisclassified': ts.misclassified.length,
      'moireCount': ts.moireCount,
      'avgConfidence': ts.avgConfidence,
      'maxLogit': ts.maxLogit,
    };
  }

  final jsonPath = '${outDir.path}${Platform.pathSeparator}per_file_eval.json';
  await File(jsonPath).writeAsString(
    const JsonEncoder.withIndent('  ').convert({
      'sourceDirs': srcDirs,
      'groundTruthLabel': label,
      'generatedAt': DateTime.now().toIso8601String(),
      'perPack': perPackSummary,
      'baseline': {
        'total': baseStats.total,
        'correct': baseStats.correct,
        'accuracy': baseStats.accuracy,
        'misclassifiedCount': baseStats.misclassified.length,
        'moireCount': baseStats.moireCount,
        'avgConfidence': baseStats.avgConfidence,
        'avgLogit': baseStats.avgLogit,
        'maxLogit': baseStats.maxLogit,
        'sceneCounts': baseStats.sceneCounts,
        'modelCounts': baseStats.modelCounts,
      },
      'trained': {
        'total': trainedStats.total,
        'correct': trainedStats.correct,
        'accuracy': trainedStats.accuracy,
        'misclassifiedCount': trainedStats.misclassified.length,
        'moireCount': trainedStats.moireCount,
        'avgConfidence': trainedStats.avgConfidence,
        'avgLogit': trainedStats.avgLogit,
        'maxLogit': trainedStats.maxLogit,
        'sceneCounts': trainedStats.sceneCounts,
        'modelCounts': trainedStats.modelCounts,
        'animeAnchorPass': animeAnchorPass,
        'animeAnchorTotal': animeAnchorTotal,
      },
      'samples': rows,
    }),
    flush: true,
  );
  await File('${outDir.path}${Platform.pathSeparator}per_file_eval.csv')
      .writeAsString(csv.toString(), flush: true);

  final imgTotal = samples.where((s) => s.spec.kind == MediaKind.image).length;
  final vidTotal = samples.where((s) => s.spec.kind == MediaKind.video).length;
  final md = StringBuffer()
    ..writeln('# LuminaScale 智能识别引擎多素材包强化学习训练报告')
    ..writeln()
    ..writeln('- **训练素材包数量**：${packs.length} 套真人实拍素材包')
    ..writeln('- **总样本规模**：共 **${samples.length}** 个素材（图片 **$imgTotal** 张 + 视频 **$vidTotal** 段）')
    ..writeln(
      '- **标注真值**：${label == "anime" ? "全部为二次元 / 动画素材（`anime`）" : "全部为真人实拍图片 / 实拍视频（`photo`）"}',
    )
    ..writeln('- **生成时间**：${DateTime.now().toIso8601String()}')
    ..writeln()
    ..writeln('## 一、全量训练前后核心指标汇总')
    ..writeln()
    ..writeln('| 指标 | 训练前（当前规则基线） | 训练后（RL 强化学习） |')
    ..writeln('| :--- | :---: | :---: |')
    ..writeln(
      '| **真人识别准确率** | ${baseStats.correct}/${baseStats.total} (**${(baseStats.accuracy * 100).toStringAsFixed(2)}%**) | ${trainedStats.correct}/${trainedStats.total} (**${(trainedStats.accuracy * 100).toStringAsFixed(2)}%**) |',
    )
    ..writeln(
      '| **误判为二次元数量** | ${baseStats.misclassified.length} | **${trainedStats.misclassified.length}** |',
    )
    ..writeln(
      '| **最窄边界 Anime Logit（越负越稳）** | ${baseStats.maxLogit.toStringAsFixed(2)} | **${trainedStats.maxLogit.toStringAsFixed(2)}** |',
    )
    ..writeln(
      '| **平均分类置信度** | ${(baseStats.avgConfidence * 100).toStringAsFixed(1)}% | **${(trainedStats.avgConfidence * 100).toStringAsFixed(1)}%** |',
    )
    ..writeln(
      '| **丝袜 / 高密织物摩尔纹检出** | ${baseStats.moireCount}/${baseStats.total} | ${trainedStats.moireCount}/${trainedStats.total} |',
    )
    ..writeln(
      '| **二次元锚点防遗忘验证** | — | **$animeAnchorPass / $animeAnchorTotal 通过** |',
    )
    ..writeln()
    ..writeln('## 二、分素材包明细')
    ..writeln()
    ..writeln('| 素材包 | 图/视数量 | 训练前准确率 | 训练后准确率 | 摩尔纹检出 | 最窄 Logit | 平均置信度 |')
    ..writeln('| :--- | :---: | :---: | :---: | :---: | :---: | :---: |');
  for (final p in packs) {
    final s = perPackSummary[p]!;
    md.writeln(
      '| `$p` | ${s['images']}P + ${s['videos']}V | ${((s['baseAccuracy'] as double) * 100).toStringAsFixed(1)}% | **${((s['trainedAccuracy'] as double) * 100).toStringAsFixed(1)}%** | ${s['moireCount']} | ${(s['maxLogit'] as double).toStringAsFixed(2)} | ${((s['avgConfidence'] as double) * 100).toStringAsFixed(1)}% |',
    );
  }
  md
    ..writeln()
    ..writeln('## 三、学到的强化学习策略参数')
    ..writeln()
    ..writeln('- 总反馈次数（`totalFeedback`）：**${policy.totalFeedback}**')
    ..writeln('- 分类边界在线更新次数（`classifierUpdates`）：**${policy.classifierUpdates}**')
    ..writeln('- 分类偏置（`classifierBias`）：`${policy.classifierBias.toStringAsFixed(4)}`')
    ..writeln(
      '- 12 维特征校准权重：`${policy.classifierWeights.map((v) => v.toStringAsFixed(3)).toList()}`',
    );

  if (baseStats.misclassified.isNotEmpty) {
    md
      ..writeln()
      ..writeln('## 四、训练前误判样本修正明细')
      ..writeln()
      ..writeln('| 素材包 | 文件名 | 训练前判定（Logit） | 训练后判定（Logit） |')
      ..writeln('| :--- | :--- | :--- | :--- |');
    for (final s in baseStats.misclassified) {
      final b = s.baseline;
      final t = s.trained ?? s.baseline;
      md.writeln(
        '| `${s.pack}` | `${s.spec.fileName}` | ${b.sceneLabel} (`${b.animeLogit.toStringAsFixed(2)}`) | ${t.sceneLabel} (`${t.animeLogit.toStringAsFixed(2)}`) |',
      );
    }
  }

  await File('${outDir.path}${Platform.pathSeparator}training_report.md')
      .writeAsString(md.toString(), flush: true);
  stdout.writeln('[SAVED] Reports & policy written to ${outDir.path}');
}

class _ManifestItem {
  _ManifestItem({
    required this.id,
    required this.file,
    required this.relPath,
    required this.group,
    required this.domain,
    required this.expectedPreset,
    this.expectedSceneKey,
    this.expectMoire,
    this.title = '',
  });

  final String id;
  final File file;
  final String relPath;
  final String group;
  final String domain;
  final ContentPreset expectedPreset;
  final String? expectedSceneKey;
  final bool? expectMoire;
  final String title;
}

class _ManifestEval {
  _ManifestEval({
    required this.item,
    required this.spec,
    required this.baseline,
  });

  final _ManifestItem item;
  final MediaSpec spec;
  final SmartModelRecommendation baseline;
  SmartModelRecommendation? trained;
}

class _DomainSummary {
  const _DomainSummary({
    required this.total,
    required this.correct,
    required this.tp,
    required this.fp,
    required this.tn,
    required this.fn,
    required this.overconfErrors,
    required this.moireCount,
    required this.avgLogit,
    required this.minLogit,
    required this.maxLogit,
    required this.avgConf,
    required this.sceneCounts,
    required this.modelCounts,
    required this.featureMeans,
    required this.featureStds,
    required this.misclassified,
  });

  final int total;
  final int correct;
  final int tp;
  final int fp;
  final int tn;
  final int fn;
  final int overconfErrors;
  final int moireCount;
  final double avgLogit;
  final double minLogit;
  final double maxLogit;
  final double avgConf;
  final Map<String, int> sceneCounts;
  final Map<String, int> modelCounts;
  final List<double> featureMeans;
  final List<double> featureStds;
  final List<_ManifestEval> misclassified;

  double get accuracy => total == 0 ? 1.0 : correct / total;
  double get precision => (tp + fp) == 0 ? 1.0 : tp / (tp + fp);
  double get recall => (tp + fn) == 0 ? 1.0 : tp / (tp + fn);
  double get f1Anime =>
      (precision + recall) == 0 ? 0.0 : 2 * precision * recall / (precision + recall);
  double get precisionPhoto => (tn + fn) == 0 ? 1.0 : tn / (tn + fn);
  double get recallPhoto => (tn + fp) == 0 ? 1.0 : tn / (tn + fp);
  double get f1Photo => (precisionPhoto + recallPhoto) == 0
      ? 0.0
      : 2 * precisionPhoto * recallPhoto / (precisionPhoto + recallPhoto);
  double get macroF1 => (f1Anime + f1Photo) / 2.0;
}

_DomainSummary _summarizeManifest(
  List<_ManifestEval> samples, {
  required bool useTrained,
}) {
  int correct = 0;
  int tp = 0, fp = 0, tn = 0, fn = 0;
  int overconf = 0;
  int moire = 0;
  double logitSum = 0;
  double minLogit = 999.0;
  double maxLogit = -999.0;
  double confSum = 0;
  final scenes = <String, int>{};
  final models = <String, int>{};
  final mis = <_ManifestEval>[];
  const dim = SmartRlPolicy.featureDim;
  final fSum = List<double>.filled(dim, 0.0);
  final fSqSum = List<double>.filled(dim, 0.0);
  int featN = 0;

  for (final s in samples) {
    final r = useTrained ? (s.trained ?? s.baseline) : s.baseline;
    final expAnime = s.item.expectedPreset == ContentPreset.anime;
    final predAnime = r.recommendedPreset == ContentPreset.anime;
    if (expAnime && predAnime) {
      tp++;
      correct++;
    } else if (!expAnime && !predAnime) {
      tn++;
      correct++;
    } else if (!expAnime && predAnime) {
      fp++;
      mis.add(s);
      if (r.sceneConfidence >= 0.85) overconf++;
    } else {
      fn++;
      mis.add(s);
      if (r.sceneConfidence >= 0.85) overconf++;
    }
    if (r.moireRiskDetected) moire++;
    logitSum += r.animeLogit;
    if (r.animeLogit < minLogit) minLogit = r.animeLogit;
    if (r.animeLogit > maxLogit) maxLogit = r.animeLogit;
    confSum += r.sceneConfidence;
    scenes[r.sceneKey] = (scenes[r.sceneKey] ?? 0) + 1;
    models[r.appliedUpscaleModelId] = (models[r.appliedUpscaleModelId] ?? 0) + 1;
    if (r.featureVector.length == dim) {
      featN++;
      for (int i = 0; i < dim; i++) {
        final v = r.featureVector[i];
        fSum[i] += v;
        fSqSum[i] += v * v;
      }
    }
  }

  final means = List<double>.filled(dim, 0.0);
  final stds = List<double>.filled(dim, 0.0);
  if (featN > 0) {
    for (int i = 0; i < dim; i++) {
      final m = fSum[i] / featN;
      means[i] = m;
      stds[i] = math.sqrt(math.max(0.0, fSqSum[i] / featN - m * m));
    }
  }

  return _DomainSummary(
    total: samples.length,
    correct: correct,
    tp: tp,
    fp: fp,
    tn: tn,
    fn: fn,
    overconfErrors: overconf,
    moireCount: moire,
    avgLogit: samples.isEmpty ? 0.0 : logitSum / samples.length,
    minLogit: samples.isEmpty ? 0.0 : minLogit,
    maxLogit: samples.isEmpty ? 0.0 : maxLogit,
    avgConf: samples.isEmpty ? 0.0 : confSum / samples.length,
    sceneCounts: scenes,
    modelCounts: models,
    featureMeans: means,
    featureStds: stds,
    misclassified: mis,
  );
}

Future<void> _runManifestMode({
  required String manifestPath,
  required String? policyPath,
  required String outputDir,
  required bool evalOnly,
  required bool syncCache,
  required int epochs,
  required double valSplit,
  required int concurrency,
}) async {
  final manifestFile = File(manifestPath);
  if (!manifestFile.existsSync()) {
    stderr.writeln('Manifest not found: $manifestPath');
    exit(2);
  }
  final manifestRoot = manifestFile.parent;
  final raw = jsonDecode(await manifestFile.readAsString());
  final List<dynamic> rawList;
  if (raw is List) {
    rawList = raw;
  } else if (raw is Map && raw['samples'] is List) {
    rawList = raw['samples'] as List;
  } else if (raw is Map && raw['items'] is List) {
    rawList = raw['items'] as List;
  } else {
    stderr.writeln('Unsupported manifest format in $manifestPath');
    exit(2);
  }

  final items = <_ManifestItem>[];
  for (int i = 0; i < rawList.length; i++) {
    final m = (rawList[i] as Map).cast<String, dynamic>();
    final rel = (m['relPath'] ?? m['path'] ?? '').toString();
    if (rel.isEmpty) continue;
    final f = File(rel).isAbsolute
        ? File(rel)
        : File('${manifestRoot.path}${Platform.pathSeparator}$rel');
    if (!f.existsSync()) {
      stderr.writeln('[WARN] Missing file in manifest: ${f.path}');
      continue;
    }
    final group = (m['group'] ?? 'g0').toString();
    final domain = (m['domain'] ?? m['subdomain'] ?? group).toString();
    final expRaw = (m['expectedPreset'] ?? m['expected_preset'] ?? 'photo')
        .toString()
        .toLowerCase();
    final expPreset =
        expRaw == 'anime' ? ContentPreset.anime : ContentPreset.photo;
    items.add(
      _ManifestItem(
        id: (m['id'] ?? '${group}_$i').toString(),
        file: f,
        relPath: rel,
        group: group,
        domain: domain,
        expectedPreset: expPreset,
        expectedSceneKey: (m['expectedSceneKey'] ?? m['expected_scene_key'])
            ?.toString(),
        expectMoire: m['expectMoire'] is bool
            ? m['expectMoire'] as bool
            : (m['expect_moire'] is bool ? m['expect_moire'] as bool : null),
        title: (m['title'] ?? '').toString(),
      ),
    );
  }

  var initialPolicy = SmartRlPolicy.empty;
  if (policyPath != null && File(policyPath).existsSync()) {
    try {
      final pJson = jsonDecode(await File(policyPath).readAsString())
          as Map<String, dynamic>;
      initialPolicy = SmartRlPolicy.fromJson(pJson);
      stdout.writeln(
        '[POLICY] Loaded $policyPath (updates=${initialPolicy.classifierUpdates}, bias=${initialPolicy.classifierBias.toStringAsFixed(3)})',
      );
    } catch (e) {
      stderr.writeln('[WARN] Failed to load policy $policyPath: $e');
    }
  }

  final catalog = await _loadCatalog();
  final outDir = Directory(outputDir);
  await outDir.create(recursive: true);

  stdout.writeln(
    '[MANIFEST] Evaluating ${items.length} samples from $manifestPath (evalOnly=$evalOnly)',
  );

  final sw = Stopwatch()..start();
  final evals = <_ManifestEval>[];
  int nextIdx = 0;
  int failedProbes = 0;

  Future<void> worker() async {
    while (true) {
      final idx = nextIdx++;
      if (idx >= items.length) break;
      final item = items[idx];
      final spec = await _probeMedia(item.file);
      if (spec == null) {
        failedProbes++;
        continue;
      }
      final rec = await SmartRecommenderService.recommendFor(
        media: spec,
        catalog: catalog,
        priority: PerformancePriority.quality,
        scale: ScaleFactor.x2,
        policy: initialPolicy,
      );
      evals.add(_ManifestEval(item: item, spec: spec, baseline: rec));
    }
  }

  await Future.wait(List.generate(math.max(1, concurrency), (_) => worker()));
  evals.sort((a, b) => a.item.id.compareTo(b.item.id));

  final baseAll = _summarizeManifest(evals, useTrained: false);
  final groups = <String>{for (final e in evals) e.item.group}.toList()..sort();

  stdout.writeln(
    '[BASELINE] ${evals.length} samples ($failedProbes failed) in '
    '${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s | '
    'Acc: ${baseAll.correct}/${baseAll.total} (${(baseAll.accuracy * 100).toStringAsFixed(2)}%) | '
    'Macro-F1: ${(baseAll.macroF1 * 100).toStringAsFixed(2)}% | '
    'TP=${baseAll.tp} FP=${baseAll.fp} TN=${baseAll.tn} FN=${baseAll.fn} | '
    'OverconfErr=${baseAll.overconfErrors} | Moire=${baseAll.moireCount}',
  );

  for (final g in groups) {
    final gs = evals.where((e) => e.item.group == g).toList();
    final st = _summarizeManifest(gs, useTrained: false);
    final domain = gs.first.item.domain;
    final exp = gs.first.item.expectedPreset.name;
    stdout.writeln(
      '  - $g ($domain, exp=$exp): ${st.correct}/${st.total} (${(st.accuracy * 100).toStringAsFixed(1)}%) | '
      'logit=[${st.minLogit.toStringAsFixed(2)}..${st.maxLogit.toStringAsFixed(2)}] avg=${st.avgLogit.toStringAsFixed(2)} | '
      'overconf=${st.overconfErrors} | moire=${st.moireCount} | '
      'scenes=${st.sceneCounts} | models=${st.modelCounts}',
    );
  }

  if (baseAll.misclassified.isNotEmpty) {
    stdout.writeln('[BASELINE MISCLASSIFIED (${baseAll.misclassified.length})]:');
    for (final s in baseAll.misclassified) {
      final r = s.baseline;
      stdout.writeln(
        '  ! ${s.item.id} [${s.item.group}/${s.item.domain}] '
        '(${s.spec.width}x${s.spec.height}, ${(s.spec.fileSizeBytes / 1024).round()}KB) '
        'exp=${s.item.expectedPreset.name} -> pred=${r.recommendedPreset.name} '
        'scene=${r.sceneKey} model=${r.appliedUpscaleModelId} '
        'logit=${r.animeLogit.toStringAsFixed(2)} conf=${(r.sceneConfidence * 100).round()}% '
        'moire=${r.moireRiskDetected} lock=${r.lockedByMetadata} '
        'feat=${r.featureVector.map((v) => v.toStringAsFixed(2)).toList()}',
      );
    }
  }

  var policy = initialPolicy;
  _DomainSummary? valBaseStats;
  _DomainSummary? valTrainedStats;

  if (!evalOnly) {
    // Stratified holdout split per group
    final trainSet = <_ManifestEval>[];
    final valSet = <_ManifestEval>[];
    final stride = valSplit > 0 ? math.max(2, (1.0 / valSplit).round()) : 0;
    for (final g in groups) {
      final gs = evals.where((e) => e.item.group == g).toList();
      for (int i = 0; i < gs.length; i++) {
        if (stride > 0 && i % stride == stride - 1) {
          valSet.add(gs[i]);
        } else {
          trainSet.add(gs[i]);
        }
      }
    }

    // Interleave photo & anime samples to avoid order bias in online SGD
    final trainAnime = trainSet
        .where((e) => e.item.expectedPreset == ContentPreset.anime)
        .toList();
    final trainPhoto = trainSet
        .where((e) => e.item.expectedPreset == ContentPreset.photo)
        .toList();
    final interleaved = <_ManifestEval>[];
    final maxLen = math.max(trainAnime.length, trainPhoto.length);
    for (int i = 0; i < maxLen; i++) {
      if (i < trainAnime.length) interleaved.add(trainAnime[i]);
      if (i < trainPhoto.length) interleaved.add(trainPhoto[i]);
    }

    for (int epoch = 1; epoch <= epochs; epoch++) {
      int updates = 0;
      for (final s in interleaved) {
        final cur = await SmartRecommenderService.recommendFor(
          media: s.spec,
          catalog: catalog,
          priority: PerformancePriority.quality,
          scale: ScaleFactor.x2,
          policy: policy,
        );
        final expAnime = s.item.expectedPreset == ContentPreset.anime;
        final isCorrect = cur.recommendedPreset == s.item.expectedPreset;
        final lowMargin = expAnime ? cur.animeLogit < 0.9 : cur.animeLogit > -0.9;
        if ((!isCorrect || lowMargin) &&
            !cur.lockedByMetadata &&
            cur.featureVector.isNotEmpty) {
          policy = policy.updateSceneClassifier(
            features: cur.featureVector,
            targetIsAnime: expAnime,
            currentLogit: cur.animeLogit,
          );
          updates++;
        }
      }
      stdout.writeln(
        '[MANIFEST EPOCH $epoch/$epochs] train=${trainSet.length} val=${valSet.length} '
        'updates=$updates bias=${policy.classifierBias.toStringAsFixed(3)}',
      );
    }

    for (final s in evals) {
      s.trained = await SmartRecommenderService.recommendFor(
        media: s.spec,
        catalog: catalog,
        priority: PerformancePriority.quality,
        scale: ScaleFactor.x2,
        policy: policy,
      );
    }
    if (valSet.isNotEmpty) {
      valBaseStats = _summarizeManifest(valSet, useTrained: false);
      valTrainedStats = _summarizeManifest(valSet, useTrained: true);
      stdout.writeln(
        '[MANIFEST HOLDOUT VAL] Base=${valBaseStats.correct}/${valBaseStats.total} '
        '(${(valBaseStats.accuracy * 100).toStringAsFixed(1)}%, Macro-F1 ${(valBaseStats.macroF1 * 100).toStringAsFixed(1)}%) -> '
        'Trained=${valTrainedStats.correct}/${valTrainedStats.total} '
        '(${(valTrainedStats.accuracy * 100).toStringAsFixed(1)}%, Macro-F1 ${(valTrainedStats.macroF1 * 100).toStringAsFixed(1)}%)',
      );
    }
    if (syncCache) {
      final cacheFile = File(
        'models_cache${Platform.pathSeparator}smart_rl_policy.json',
      );
      await cacheFile.parent.create(recursive: true);
      final encoded = const JsonEncoder.withIndent('  ').convert(policy.toJson());
      await File('${cacheFile.path}.bak').writeAsString(encoded, flush: true);
      await cacheFile.writeAsString(encoded, flush: true);
      stdout.writeln('[SYNC] Updated ${cacheFile.absolute.path}');
    }
  }

  final trainedAll = _summarizeManifest(evals, useTrained: !evalOnly);
  await _writeManifestReport(
    outDir: outDir,
    manifestPath: manifestPath,
    evals: evals,
    groups: groups,
    baseAll: baseAll,
    trainedAll: trainedAll,
    valBaseStats: valBaseStats,
    valTrainedStats: valTrainedStats,
    policy: policy,
    evalOnly: evalOnly,
  );
}

Future<void> _writeManifestReport({
  required Directory outDir,
  required String manifestPath,
  required List<_ManifestEval> evals,
  required List<String> groups,
  required _DomainSummary baseAll,
  required _DomainSummary trainedAll,
  required _DomainSummary? valBaseStats,
  required _DomainSummary? valTrainedStats,
  required SmartRlPolicy policy,
  required bool evalOnly,
}) async {
  const featNames = [
    'celPurity',
    'exactFlat',
    'softGrad',
    'top16',
    'inkEdge*10',
    'highVivid*3',
    'outline*25',
    'grain/12',
    'skinRatio',
    'colorBinsNorm',
    'celStep*40',
    'colorRidge*20',
  ];

  final perGroupJson = <String, Map<String, dynamic>>{};
  for (final g in groups) {
    final gs = evals.where((e) => e.item.group == g).toList();
    final bs = _summarizeManifest(gs, useTrained: false);
    final ts = _summarizeManifest(gs, useTrained: !evalOnly);
    perGroupJson[g] = {
      'domain': gs.first.item.domain,
      'expectedPreset': gs.first.item.expectedPreset.name,
      'total': ts.total,
      'baseCorrect': bs.correct,
      'baseAccuracy': bs.accuracy,
      'trainedCorrect': ts.correct,
      'trainedAccuracy': ts.accuracy,
      'overconfErrors': ts.overconfErrors,
      'moireCount': ts.moireCount,
      'minLogit': double.parse(ts.minLogit.toStringAsFixed(3)),
      'avgLogit': double.parse(ts.avgLogit.toStringAsFixed(3)),
      'maxLogit': double.parse(ts.maxLogit.toStringAsFixed(3)),
      'avgConfidence': double.parse(ts.avgConf.toStringAsFixed(4)),
      'sceneCounts': ts.sceneCounts,
      'modelCounts': ts.modelCounts,
      'featureMeans': [
        for (final v in ts.featureMeans) double.parse(v.toStringAsFixed(3)),
      ],
      'featureStds': [
        for (final v in ts.featureStds) double.parse(v.toStringAsFixed(3)),
      ],
    };
  }

  final rows = <Map<String, dynamic>>[];
  final csv = StringBuffer(
    'id,group,domain,rel_path,expected_preset,width,height,size_kb,'
    'pred_preset,correct,scene_key,scene_label,model,logit,conf,moire,locked,'
    'tuning_ai,tuning_texture,${featNames.join(',')}\n',
  );
  for (final s in evals) {
    final r = evalOnly ? s.baseline : (s.trained ?? s.baseline);
    final ok = r.recommendedPreset == s.item.expectedPreset;
    final f = r.featureVector.length == SmartRlPolicy.featureDim
        ? r.featureVector
        : List<double>.filled(SmartRlPolicy.featureDim, 0.0);
    rows.add({
      'id': s.item.id,
      'group': s.item.group,
      'domain': s.item.domain,
      'relPath': s.item.relPath,
      'title': s.item.title,
      'expectedPreset': s.item.expectedPreset.name,
      'width': s.spec.width,
      'height': s.spec.height,
      'sizeBytes': s.spec.fileSizeBytes,
      'predPreset': r.recommendedPreset.name,
      'correct': ok,
      'sceneKey': r.sceneKey,
      'sceneLabel': r.sceneLabel,
      'model': r.appliedUpscaleModelId,
      'animeLogit': double.parse(r.animeLogit.toStringAsFixed(4)),
      'confidence': double.parse(r.sceneConfidence.toStringAsFixed(4)),
      'moireRisk': r.moireRiskDetected,
      'moireCoverage': double.parse(r.moireCoverageRatio.toStringAsFixed(4)),
      'lockedByMetadata': r.lockedByMetadata,
      'tuningAi': double.parse(r.suggestedTuning.ai.toStringAsFixed(3)),
      'tuningTexture':
          double.parse(r.suggestedTuning.texture.toStringAsFixed(3)),
      'features': [for (final v in f) double.parse(v.toStringAsFixed(4))],
    });

    String esc(String v) => '"${v.replaceAll('"', '""')}"';
    csv.writeln([
      esc(s.item.id),
      esc(s.item.group),
      esc(s.item.domain),
      esc(s.item.relPath),
      s.item.expectedPreset.name,
      s.spec.width,
      s.spec.height,
      (s.spec.fileSizeBytes / 1024).round(),
      r.recommendedPreset.name,
      ok,
      esc(r.sceneKey),
      esc(r.sceneLabel),
      r.appliedUpscaleModelId,
      r.animeLogit.toStringAsFixed(3),
      (r.sceneConfidence * 100).toStringAsFixed(1),
      r.moireRiskDetected,
      r.lockedByMetadata,
      r.suggestedTuning.ai.toStringAsFixed(2),
      r.suggestedTuning.texture.toStringAsFixed(2),
      ...f.map((v) => v.toStringAsFixed(4)),
    ].join(','));
  }

  await File('${outDir.path}${Platform.pathSeparator}manifest_eval.json')
      .writeAsString(
    const JsonEncoder.withIndent('  ').convert({
      'manifest': manifestPath,
      'generatedAt': DateTime.now().toIso8601String(),
      'evalOnly': evalOnly,
      'featureNames': featNames,
      'baseline': {
        'total': baseAll.total,
        'correct': baseAll.correct,
        'accuracy': baseAll.accuracy,
        'macroF1': baseAll.macroF1,
        'tp': baseAll.tp,
        'fp': baseAll.fp,
        'tn': baseAll.tn,
        'fn': baseAll.fn,
        'overconfErrors': baseAll.overconfErrors,
        'moireCount': baseAll.moireCount,
      },
      'trained': {
        'total': trainedAll.total,
        'correct': trainedAll.correct,
        'accuracy': trainedAll.accuracy,
        'macroF1': trainedAll.macroF1,
        'tp': trainedAll.tp,
        'fp': trainedAll.fp,
        'tn': trainedAll.tn,
        'fn': trainedAll.fn,
        'overconfErrors': trainedAll.overconfErrors,
        'moireCount': trainedAll.moireCount,
      },
      if (valTrainedStats != null && valBaseStats != null)
        'holdoutVal': {
          'total': valTrainedStats.total,
          'baseAccuracy': valBaseStats.accuracy,
          'baseMacroF1': valBaseStats.macroF1,
          'trainedAccuracy': valTrainedStats.accuracy,
          'trainedMacroF1': valTrainedStats.macroF1,
        },
      'perGroup': perGroupJson,
      'samples': rows,
    }),
    flush: true,
  );
  await File('${outDir.path}${Platform.pathSeparator}manifest_eval.csv')
      .writeAsString(csv.toString(), flush: true);

  final md = StringBuffer()
    ..writeln('# 多域素材智能识别评估报告')
    ..writeln()
    ..writeln('- **Manifest**：`$manifestPath`')
    ..writeln('- **总样本数**：${trainedAll.total}（TP=${trainedAll.tp}, FP=${trainedAll.fp}, TN=${trainedAll.tn}, FN=${trainedAll.fn}）')
    ..writeln(
      '- **总体准确率**：${trainedAll.correct}/${trainedAll.total} (**${(trainedAll.accuracy * 100).toStringAsFixed(2)}%**) | **Macro-F1**：**${(trainedAll.macroF1 * 100).toStringAsFixed(2)}%**',
    )
    ..writeln('- **高置信度误判 (>=85%)**：**${trainedAll.overconfErrors}** | **摩尔纹触发**：${trainedAll.moireCount}')
    ..writeln()
    ..writeln('## 逐子域汇总')
    ..writeln()
    ..writeln('| 组别 | 子域 | 期望 | 准确率 | Logit 区间 (均值) | 高置信误判 | 摩尔纹 | 主场景分布 | 主模型分布 |')
    ..writeln('| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :--- | :--- |');
  for (final g in groups) {
    final s = perGroupJson[g]!;
    md.writeln(
      '| `$g` | `${s['domain']}` | `${s['expectedPreset']}` | '
      '${s['trainedCorrect']}/${s['total']} (**${((s['trainedAccuracy'] as double) * 100).toStringAsFixed(1)}%**) | '
      '`${s['minLogit']}..${s['maxLogit']}` (`${s['avgLogit']}`) | '
      '${s['overconfErrors']} | ${s['moireCount']} | `${s['sceneCounts']}` | `${s['modelCounts']}` |',
    );
  }
  await File('${outDir.path}${Platform.pathSeparator}manifest_report.md')
      .writeAsString(md.toString(), flush: true);
  stdout.writeln('[SAVED] Manifest reports written to ${outDir.path}');
}
