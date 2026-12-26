import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_scale/core/ffi/lumina_ncnn_ffi.dart';
import 'package:lumina_scale/core/models/media_models.dart';
import 'package:lumina_scale/core/services/device_diagnostics_service.dart';
import 'package:lumina_scale/core/services/history_service.dart';
import 'package:lumina_scale/core/services/lumina_service.dart';
import 'package:lumina_scale/core/services/model_download_service.dart';
import 'package:lumina_scale/core/services/model_stats_service.dart';
import 'package:lumina_scale/core/services/semantic_vision_service.dart';
import 'package:lumina_scale/core/services/smart_recommender_service.dart';
import 'package:lumina_scale/core/services/video_chunk_resume_service.dart';

void main() {
  test('E2E diagnose: real PNG, real JPEG, real MP4 -> probe -> live AI preview -> batch process', () async {
    final tmp = await Directory.systemTemp.createTemp('lumina_diag_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    final sep = Platform.pathSeparator;
    final pngPath = '${tmp.path}${sep}test_photo.png';
    final jpgPath = '${tmp.path}${sep}test_photo.jpg';
    final mp4Path = '${tmp.path}${sep}test_clip.mp4';

    // Generate real non-1080p PNG (320x200), JPEG (400x260), and MP4 (320x180 24fps 2s)
    for (final cmd in [
      ['-y', '-f', 'lavfi', '-i', 'testsrc2=size=320x200:duration=0.1', '-frames:v', '1', pngPath],
      ['-y', '-f', 'lavfi', '-i', 'testsrc2=size=400x260:duration=0.1', '-frames:v', '1', '-q:v', '3', jpgPath],
      ['-y', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=24:duration=2', '-c:v', 'libx264', '-pix_fmt', 'yuv420p', mp4Path],
    ]) {
      final r = await Process.run('ffmpeg', cmd);
      expect(r.exitCode, 0, reason: 'ffmpeg gen failed: ${r.stderr}');
    }

    final service = LuminaEngineService();
    final gpu = await LuminaNcnnFfi.probeGpu();
    // ignore: avoid_print
    print('DIAG_GPU: loaded=${gpu.nativeLibraryLoaded} vk=${gpu.vulkanAvailable} idx=${gpu.gpuIndex} name=${gpu.gpuName}');
    // ignore: avoid_print
    print('DIAG_MODELS_DIR: ${LuminaNcnnFfi.resolveModelsCacheDir()}');

    final models = await service.loadModelManifest();
    // ignore: avoid_print
    print('DIAG_MODELS: ${models.map((m) => '${m.id}=${m.isInstalled}').join(', ')}');

    final pngSpec = await service.probeLocalFile(pngPath);
    final jpgSpec = await service.probeLocalFile(jpgPath);
    final mp4Spec = await service.probeLocalFile(mp4Path);
    // ignore: avoid_print
    print('DIAG_PNG_SPEC: ${pngSpec.width}x${pngSpec.height} size=${pngSpec.fileSizeBytes}');
    // ignore: avoid_print
    print('DIAG_JPG_SPEC: ${jpgSpec.width}x${jpgSpec.height} size=${jpgSpec.fileSizeBytes}');
    // ignore: avoid_print
    print('DIAG_MP4_SPEC: ${mp4Spec.width}x${mp4Spec.height} fps=${mp4Spec.fps} dur=${mp4Spec.durationSecs}');

    expect(pngSpec.width, 320);
    expect(pngSpec.height, 200);
    expect(jpgSpec.width, 400);
    expect(jpgSpec.height, 260);
    expect(mp4Spec.width, 320);
    expect(mp4Spec.height, 180);

    final settings = const EnhancementSettings(
      upscaleFactor: ScaleFactor.x2,
      upscaleModelId: 'realesr-animevideov3',
    );

    // 1. Live AI Preview on JPEG + verify fast in-place sharpen & denoise post-process delta
    final jpgTask = QueueTaskItem(id: 't1', media: jpgSpec, status: JobStatus.pending);
    final prevJpg = await service.runLiveAiPreview(
      task: jpgTask,
      settings: settings,
      gpuInfo: gpu,
    );
    // ignore: avoid_print
    print('DIAG_LIVE_PREVIEW_JPG: usedAi=${prevJpg.usedVulkanAi} label=${prevJpg.telemetryLabel} after=${prevJpg.afterPath} exists=${File(prevJpg.afterPath).existsSync()}');
    expect(prevJpg.usedVulkanAi, isTrue);
    expect(File(prevJpg.afterPath).existsSync(), isTrue);

    final sharpPrev = await service.reapplyPreviewPostprocess(
      base: prevJpg,
      settings: settings.copyWith(sharpenStrength: 0.85, denoiseStrength: 0.0),
    );
    final denoisePrev = await service.reapplyPreviewPostprocess(
      base: prevJpg,
      settings: settings.copyWith(sharpenStrength: 0.0, denoiseStrength: 0.85),
    );
    final rawLen = File(prevJpg.rawAfterPath).lengthSync();
    final sharpLen = File(sharpPrev.afterPath).lengthSync();
    final denoiseLen = File(denoisePrev.afterPath).lengthSync();
    // ignore: avoid_print
    print('DIAG_POSTPROCESS_DELTA: rawPng=$rawLen sharp85Png=$sharpLen denoise85Png=$denoiseLen');
    // Strong USM sharpen increases high-frequency PNG entropy; strong bilateral denoise reduces it!
    expect(sharpLen, isNot(equals(rawLen)));
    expect(denoiseLen, isNot(equals(rawLen)));
    expect(sharpLen, greaterThan(denoiseLen));

    // 2. Live AI Preview on MP4
    final mp4Task = QueueTaskItem(id: 't2', media: mp4Spec, status: JobStatus.pending);
    final prevMp4 = await service.runLiveAiPreview(
      task: mp4Task,
      settings: settings,
      gpuInfo: gpu,
    );
    // ignore: avoid_print
    print('DIAG_LIVE_PREVIEW_MP4: usedAi=${prevMp4.usedVulkanAi} label=${prevMp4.telemetryLabel} after=${prevMp4.afterPath} exists=${File(prevMp4.afterPath).existsSync()}');
    expect(prevMp4.usedVulkanAi, isTrue);

    // 3. Batch process on PNG (Vulkan AI) + MP4 (FFmpeg)
    final outPng = '${tmp.path}${sep}out_x2.png';
    final resPng = await service.processMediaTask(
      QueueTaskItem(id: 't3', media: pngSpec, status: JobStatus.pending),
      settings,
      outPng,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    // ignore: avoid_print
    print('DIAG_BATCH_PNG: $resPng size=${File(resPng).lengthSync()}');
    expect(File(resPng).lengthSync(), greaterThan(1000));

    final outMp4 = '${tmp.path}${sep}out_x2.mp4';
    final resMp4 = await service.processMediaTask(
      mp4Task,
      settings,
      outMp4,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    // ignore: avoid_print
    print('DIAG_BATCH_MP4: $resMp4 size=${File(resMp4).lengthSync()}');
    expect(File(resMp4).lengthSync(), greaterThan(1000));

    // 4. Real Anime4K v4 336KB GLSL shader via Vulkan libplacebo (preview JPG + batch MP4)
    final a4kSettings = const EnhancementSettings(
      upscaleFactor: ScaleFactor.x2,
      preset: ContentPreset.anime4k,
      upscaleModelId: 'anime4k-v4',
    );
    final a4kPrev = await service.runLiveAiPreview(
      task: jpgTask,
      settings: a4kSettings,
      gpuInfo: gpu,
    );
    // ignore: avoid_print
    print('DIAG_ANIME4K_PREVIEW: label=${a4kPrev.telemetryLabel} exists=${File(a4kPrev.afterPath).existsSync()}');
    expect(a4kPrev.telemetryLabel, contains('Anime4K v4'));
    expect(File(a4kPrev.afterPath).lengthSync(), greaterThan(1000));

    final outA4kMp4 = '${tmp.path}${sep}out_anime4k_x2.mp4';
    final resA4kMp4 = await service.processMediaTask(
      mp4Task,
      a4kSettings,
      outA4kMp4,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    // ignore: avoid_print
    print('DIAG_ANIME4K_MP4: $resA4kMp4 size=${File(resA4kMp4).lengthSync()}');
    expect(File(resA4kMp4).lengthSync(), greaterThan(1000));
  });

  test('E2E live device self-check probes GPUs, VRAM, CPU, RAM, driver, and FFmpeg encoders', () async {
    final service = LuminaEngineService();
    final report = await DeviceDiagnosticsService.runSelfCheck(
      engineService: service,
    );
    // ignore: avoid_print
    print('\n${report.toPlainTextReport()}\n');
    expect(report.gpus.isNotEmpty, isTrue);
    expect(report.vramTotalBytes, greaterThan(0));
    expect(report.ramTotalBytes, greaterThan(0));
    expect(report.cpuCores, greaterThan(0));
    expect(report.features.length, greaterThanOrEqualTo(6));
  });

  test('E2E live Model Hub download: pull upscayl-lite-4x from mirror and verify files', () async {
    double lastFraction = 0;
    String lastStage = '';
    await ModelDownloadService.downloadModel(
      modelId: 'upscayl-lite-4x',
      onProgress: (p) {
        lastFraction = p.fraction;
        lastStage = '${p.stageLabel} (${p.speedLabel})';
      },
    );
    // ignore: avoid_print
    print('MODEL_PULL_DONE: fraction=$lastFraction stage=$lastStage');
    expect(lastFraction, 1.0);

    final service = LuminaEngineService();
    final weights = service.resolveUpscalerWeights('upscayl-lite-4x', 2);
    expect(weights, isNotNull);
    expect(File(weights!.paramPath).lengthSync(), greaterThan(32));
    expect(File(weights.binPath).lengthSync(), greaterThan(1000000));
  });

  test('E2E smart media-type recommender + custom ncnn model registration', () async {
    final service = LuminaEngineService();
    final catalog = await service.loadModelManifest();
    // 19+ verified models in expanded catalog
    expect(catalog.length, greaterThanOrEqualTo(19));

    final tmp = await Directory.systemTemp.createTemp('lumina_smart_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;

    // 1. Flat vivid cel-shaded anime-like image (with dark ink outlines) -> recommends anime model
    final animeImg = '${tmp.path}${sep}cel_scene.png';
    final r1 = await Process.run('ffmpeg', [
      '-y', '-v', 'error', '-f', 'lavfi',
      '-i', 'color=c=#ff3388:s=640x360:d=0.1',
      '-vf',
      'drawbox=x=40:y=40:w=560:h=280:color=#111118:t=8,'
          'drawbox=x=120:y=80:w=220:h=200:color=#44bbff:t=fill,'
          'drawbox=x=120:y=80:w=220:h=200:color=#111118:t=6',
      '-frames:v', '1', animeImg,
    ]);
    expect(r1.exitCode, 0);
    final animeSpec = await service.probeLocalFile(animeImg);
    final animeRec = await SmartRecommenderService.recommendFor(
      media: animeSpec,
      catalog: catalog,
    );
    // ignore: avoid_print
    print('SMART_REC_ANIME: scene=${animeRec.sceneLabel} ideal=${animeRec.idealUpscaleModelId} applied=${animeRec.appliedUpscaleModelId}');
    expect(animeRec.recommendedPreset, ContentPreset.anime);

    // 2. Monochrome white-paper + black-ink manga panel -> recommends waifu2x-cunet
    final mangaImg = '${tmp.path}${sep}page_01.png';
    final r2 = await Process.run('ffmpeg', [
      '-y', '-v', 'error', '-f', 'lavfi',
      '-i', 'color=c=#f6f6f6:s=800x1100:d=0.1',
      '-vf',
      'drawbox=x=30:y=30:w=740:h=500:color=#101010:t=10,'
          'drawbox=x=30:y=560:w=740:h=500:color=#101010:t=10,'
          'drawbox=x=100:y=120:w=240:h=240:color=#121212:t=fill,'
          'drawbox=x=420:y=660:w=240:h=240:color=#141414:t=fill',
      '-frames:v', '1', mangaImg,
    ]);
    expect(r2.exitCode, 0);
    final mangaSpec = await service.probeLocalFile(mangaImg);
    final mangaRec = await SmartRecommenderService.recommendFor(
      media: mangaSpec,
      catalog: catalog,
    );
    // ignore: avoid_print
    print('SMART_REC_MANGA: scene=${mangaRec.sceneLabel} ideal=${mangaRec.idealUpscaleModelId} applied=${mangaRec.appliedUpscaleModelId}');
    expect(mangaRec.idealUpscaleModelId, 'waifu2x-cunet');

    // 3. Smooth bokeh/indoor portrait photo with hex filename containing "2d" (e.g. Weibo hash)
    //    MUST stay Real Photo (never match "2d" anime substring or smooth-wall false positive)!
    final photoImg = '${tmp.path}${sep}0068c2d9ly1h_portrait.jpg';
    final r3 = await Process.run('ffmpeg', [
      '-y', '-v', 'error', '-f', 'lavfi',
      '-i', 'color=c=#c8b6a6:s=2000x2600:d=0.1',
      '-vf',
      'format=rgb24,geq='
          'r=clip(195+25*sin(X/90)+15*cos(Y/120)\\,0\\,255):'
          'g=clip(182+20*sin(X/95)+12*cos(Y/115)\\,0\\,255):'
          'b=clip(170+18*sin(X/85)+10*cos(Y/130)\\,0\\,255),'
          'noise=alls=4:allf=t+u',
      '-frames:v', '1', '-q:v', '2', photoImg,
    ]);
    expect(r3.exitCode, 0, reason: r3.stderr.toString());
    final photoSpec = await service.probeLocalFile(photoImg);
    final photoRecQuality = await SmartRecommenderService.recommendFor(
      media: photoSpec,
      catalog: catalog,
      priority: PerformancePriority.quality,
    );
    final photoRecSpeed = await SmartRecommenderService.recommendFor(
      media: photoSpec,
      catalog: catalog,
      priority: PerformancePriority.speed,
    );
    // ignore: avoid_print
    print('SMART_REC_PHOTO_QUALITY: scene=${photoRecQuality.sceneLabel} ideal=${photoRecQuality.idealUpscaleModelId} applied=${photoRecQuality.appliedUpscaleModelId}');
    // ignore: avoid_print
    print('SMART_REC_PHOTO_SPEED: scene=${photoRecSpeed.sceneLabel} ideal=${photoRecSpeed.idealUpscaleModelId} applied=${photoRecSpeed.appliedUpscaleModelId}');
    expect(photoRecQuality.recommendedPreset, ContentPreset.photo);
    expect(photoRecQuality.sceneLabel, '写实照片 / 实拍素材');
    expect(photoRecQuality.idealUpscaleModelId, 'high-fidelity-4x');
    expect(photoRecSpeed.recommendedPreset, ContentPreset.photo);
    expect(photoRecSpeed.idealUpscaleModelId, 'upscayl-lite-4x');
    expect(photoRecSpeed.appliedUpscaleModelId, 'upscayl-lite-4x');

    // Verify Balanced tier matches UltraMix Balanced 4x for photo & Real-CUGAN SE for anime
    final photoRecBalanced = await SmartRecommenderService.recommendFor(
      media: photoSpec,
      catalog: catalog,
      priority: PerformancePriority.balanced,
    );
    expect(photoRecBalanced.idealUpscaleModelId, 'ultramix-balanced-4x');
    final animeRecBalanced = await SmartRecommenderService.recommendFor(
      media: animeSpec,
      catalog: catalog,
      priority: PerformancePriority.balanced,
    );
    expect(animeRecBalanced.idealUpscaleModelId, 'realcugan-se');

    // Also verify Anime Quality vs Speed auto-model selection + VRAM tile sizing
    final animeRecSpeed = await SmartRecommenderService.recommendFor(
      media: animeSpec,
      catalog: catalog,
      priority: PerformancePriority.speed,
    );
    expect(animeRecSpeed.idealUpscaleModelId, 'realesr-animevideov3');
    const mock8GbGpu = NativeGpuInfo(
      gpuIndex: 0,
      gpuName: 'RTX 5060',
      vramBytes: 8 * 1024 * 1024 * 1024,
      vulkanAvailable: true,
      recommendedTileSize: 512,
      nativeLibraryLoaded: true,
    );
    expect(
      LuminaEngineService.resolveEffectiveTileSize(
        const EnhancementSettings(performancePriority: PerformancePriority.quality),
        mock8GbGpu,
      ),
      equals(256),
    );
    expect(
      LuminaEngineService.resolveEffectiveTileSize(
        const EnhancementSettings(performancePriority: PerformancePriority.speed),
        mock8GbGpu,
      ),
      lessThanOrEqualTo(256),
    );

    // 4. Register & clean up a custom ncnn model using real validated param/bin
    final srcWeights = service.resolveUpscalerWeights('upscayl-lite-4x', 2);
    expect(srcWeights, isNotNull);
    final customRec = await ModelDownloadService.registerCustomModel(
      displayName: 'TestCustomSR4x',
      category: 'photo_sr',
      nativeScale: 4,
      sourcePaths: [srcWeights!.paramPath, srcWeights.binPath],
    );
    try {
      final refreshed = await service.loadModelManifest();
      expect(refreshed.any((m) => m.id == customRec.id && m.isCustom && m.isInstalled), isTrue);
      final resolved = service.resolveUpscalerWeights(customRec.id, 2);
      expect(resolved, isNotNull);
    } finally {
      await ModelDownloadService.deleteCustomModel(customRec.id);
    }
  });

  test('E2E live streaming frame-by-frame ncnn Vulkan AI video upscale + RIFE x2 optical flow', () async {
    final service = LuminaEngineService();
    final gpu = await LuminaNcnnFfi.probeGpu();
    expect(gpu.nativeLibraryLoaded, isTrue);

    final rifeWeights = service.resolveRifeWeights('rife-v4.6');
    expect(rifeWeights, isNotNull);

    final tmp = await Directory.systemTemp.createTemp('lumina_rife_stream_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;

    // Generate a real 0.8s 12fps MP4 (10 moving frames, 160x120) so Vulkan ncnn x2 + RIFE x2 runs fast & exact
    final srcMp4 = '${tmp.path}${sep}motion_12fps.mp4';
    final gen = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i', 'testsrc2=size=160x120:rate=12:duration=0.8',
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
      srcMp4,
    ]);
    expect(gen.exitCode, 0, reason: gen.stderr.toString());

    final spec = await service.probeLocalFile(srcMp4);
    final outMp4 = '${tmp.path}${sep}out_ncnn_rife_x2.mp4';
    final beforeStats = await ModelStatsService.loadUsageCounts();
    final prevUpCount = beforeStats['realesr-animevideov3'] ?? 0;
    final prevRifeCount = beforeStats['rife-v4.6'] ?? 0;

    final settings = const EnhancementSettings(
      preset: ContentPreset.anime,
      performancePriority: PerformancePriority.speed,
      upscaleFactor: ScaleFactor.x2,
      interpFactor: ScaleFactor.x2,
      upscaleModelId: 'realesr-animevideov3',
      interpModelId: 'rife-v4.6',
      dedupMode: DedupMode.smart,
      videoCodec: VideoCodec.h265,
      keepAudio: false,
    );
    final task = QueueTaskItem(id: 'rife_e2e', media: spec, status: JobStatus.pending);

    double lastProgress = 0.0;
    double lastFps = 0.0;
    final sw = Stopwatch()..start();
    final resultPath = await service.processMediaTask(
      task,
      settings,
      outMp4,
      gpuInfo: gpu,
      onProgress: (p, fps) {
        lastProgress = p;
        if (fps > 0) lastFps = fps;
      },
      isCancelled: () => false,
    );
    sw.stop();

    expect(File(resultPath).existsSync(), isTrue);
    expect(File(resultPath).lengthSync(), greaterThan(2000));
    expect(lastProgress, 1.0);

    // Probe the rendered MP4 to prove exact 2x resolution (320x240) AND exact 2x frame rate (24fps)!
    final outSpec = await service.probeLocalFile(resultPath);
    // ignore: avoid_print
    print('RIFE_STREAM_E2E: ${spec.width}x${spec.height}@${spec.fps}fps -> ${outSpec.width}x${outSpec.height}@${outSpec.fps}fps frames=${outSpec.frameCount} bytes=${outSpec.fileSizeBytes} elapsed=${sw.elapsedMilliseconds}ms liveFps=${lastFps.toStringAsFixed(1)}');
    expect(outSpec.width, 320);
    expect(outSpec.height, 240);
    expect(outSpec.fps ?? 0, closeTo(24.0, 0.5));
    expect(outSpec.frameCount ?? 0, greaterThanOrEqualTo(16));

    // Give fire-and-forget usage counter a moment to flush and verify persistence
    await Future<void>.delayed(const Duration(milliseconds: 120));
    final afterStats = await ModelStatsService.loadUsageCounts();
    expect(afterStats['realesr-animevideov3'] ?? 0, greaterThan(prevUpCount));
    expect(afterStats['rife-v4.6'] ?? 0, greaterThan(prevRifeCount));

    // Also verify PURE RIFE x2 with Super-Resolution OFF (ScaleFactor.x1) -> exact 160x120 @ 24fps!
    final outPureRife = '${tmp.path}${sep}out_pure_rife_x2.mp4';
    final pureRifePath = await service.processMediaTask(
      task,
      settings.copyWith(upscaleFactor: ScaleFactor.x1, interpFactor: ScaleFactor.x2),
      outPureRife,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    final pureSpec = await service.probeLocalFile(pureRifePath);
    // ignore: avoid_print
    print('PURE_RIFE_OFF_UPSCALE_E2E: ${pureSpec.width}x${pureSpec.height}@${pureSpec.fps}fps frames=${pureSpec.frameCount} bytes=${pureSpec.fileSizeBytes}');
    expect(pureSpec.width, 160);
    expect(pureSpec.height, 120);
    expect(pureSpec.fps ?? 0, closeTo(24.0, 0.5));

    // Verify persistent processing history add -> reload -> delete
    final testRec = HistoryRecord(
      id: 'hist_e2e_verify_${DateTime.now().microsecondsSinceEpoch}',
      completedAt: DateTime.now(),
      fileName: 'motion_12fps.mp4',
      sourcePath: srcMp4,
      outputPath: pureRifePath,
      mediaKind: 'video',
      status: 'completed',
      srcWidth: 160,
      srcHeight: 120,
      dstWidth: 160,
      dstHeight: 120,
      upscaleFactor: 1,
      interpFactor: 2,
      modelId: 'realesr-animevideov3',
      modelName: '关闭超分',
      rifeModelId: 'rife-v4.6',
      priorityLabel: '速度优先',
      elapsedMs: 1200,
      outputSizeBytes: pureSpec.fileSizeBytes,
    );
    try {
      final afterAdd = await HistoryService.addRecord(testRec);
      expect(afterAdd.any((r) => r.id == testRec.id), isTrue);
      final reloaded = await HistoryService.loadHistory();
      expect(reloaded.first.id, testRec.id);
    } finally {
      await HistoryService.deleteRecord(testRec.id);
    }
  });

  test('Live Stocking Moire detection + Pre-SR Demoire + CPU+GPU Heterogeneous Pipeline', () async {
    final service = LuminaEngineService();
    final gpu = await LuminaNcnnFfi.probeGpu();
    if (!gpu.nativeLibraryLoaded) return;

    final tmp = await Directory.systemTemp.createTemp('lumina_moire_e2e_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;

    // 1. Synthesize a 256x256 realistic continuous-tone portrait with warm skin upper-half
    //    & dark sheer nylon stocking rainbow moire lower-half (diverse photographic color bins).
    final rawPath = '${tmp.path}${sep}stocking_moire.rgb';
    final pngPath = '${tmp.path}${sep}stocking_moire.png';
    final bytes = Uint8List(256 * 256 * 3);
    for (int y = 0; y < 256; y++) {
      for (int x = 0; x < 256; x++) {
        final idx = (y * 256 + x) * 3;
        final hash = ((x * 73856093) ^ (y * 19349663)) & 15;
        final grain = hash - 7;
        if (y < 110) {
          // Natural photographic skin lighting gradient + subtle sensor grain
          final shade = ((x - 128).abs() * 32) ~/ 128;
          final vShade = (y * 28) ~/ 110;
          bytes[idx] = (224 - shade - vShade ~/ 2 + grain).clamp(0, 255);
          bytes[idx + 1] = (172 - shade - vShade ~/ 2 + grain).clamp(0, 255);
          bytes[idx + 2] = (146 - shade - vShade ~/ 3 + grain).clamp(0, 255);
        } else {
          // Dark sheer nylon stocking curved shading + periodic rainbow moire bands
          final legCurve = ((x - 128).abs() * 44) ~/ 128;
          final checker = ((x + y) & 1) == 0 ? 1 : -1;
          final band = ((x ~/ 2 + y ~/ 2) & 1) == 0 ? 1 : -1;
          final baseL = (76 - legCurve + ((y - 110) * 18) ~/ 146 + checker * 16 + grain ~/ 2);
          bytes[idx] = (baseL + band * 28).clamp(0, 255);
          bytes[idx + 1] = (baseL - band * 24).clamp(0, 255);
          bytes[idx + 2] = (baseL + band * 20).clamp(0, 255);
        }
      }
    }
    await File(rawPath).writeAsBytes(bytes, flush: true);
    final encPng = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-s', '256x256', '-i', rawPath,
      pngPath,
    ]);
    expect(encPng.exitCode, 0);

    final manifest = await service.loadModelManifest();
    final spec = await service.probeLocalFile(pngPath);
    final rec = await SmartRecommenderService.recommendFor(
      media: spec,
      catalog: manifest,
      priority: PerformancePriority.quality,
    );
    // ignore: avoid_print
    print('STOCKING_MOIRE_DETECT: scene=${rec.sceneLabel} detected=${rec.moireRiskDetected} conf=${rec.moireConfidenceLabel} cov=${(rec.moireCoverageRatio * 100).toStringAsFixed(1)}% hint=${rec.moireHint}');
    expect(rec.moireRiskDetected, isTrue);

    // Optional local portrait fixture check (skipped when fixture env var is unset)
    final realPortraitPath = Platform.environment['LUMINA_TEST_MOIRE_PORTRAIT'] ?? '';
    if (realPortraitPath.isNotEmpty && File(realPortraitPath).existsSync()) {
      final realSpec = await service.probeLocalFile(realPortraitPath);
      final realRec = await SmartRecommenderService.recommendFor(
        media: realSpec,
        catalog: manifest,
        priority: PerformancePriority.quality,
      );
      // ignore: avoid_print
      print('REAL_PORTRAIT_MOIRE_CHECK: scene=${realRec.sceneLabel} detected=${realRec.moireRiskDetected} conf=${realRec.moireConfidenceLabel} cov=${(realRec.moireCoverageRatio * 100).toStringAsFixed(1)}%');
      expect(realRec.recommendedPreset, ContentPreset.photo);
      expect(realRec.moireRiskDetected, isTrue);
    }

    // Run C++ pre-SR demoiré at 80% strength and measure rainbow chroma oscillation drop
    final cleanPng = '${tmp.path}${sep}stocking_demoired.png';
    final dmMs = await LuminaNcnnFfi.postprocessImageFile(
      srcPath: pngPath,
      outputPath: cleanPng,
      width: 256,
      height: 256,
      denoiseStrength: 0.0,
      sharpenStrength: 0.0,
      deblockEnabled: false,
      antiAliasEnabled: false,
      demoireStrength: 0.80,
    );
    expect(File(cleanPng).existsSync(), isTrue);

    Future<double> measureLowerChromaRipple(String imgPath) async {
      final dec = await Process.run(
        'ffmpeg',
        ['-v', 'error', '-i', imgPath, '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'],
        stdoutEncoding: null,
      );
      final px = dec.stdout as Uint8List;
      double sum = 0;
      int cnt = 0;
      for (int y = 120; y < 245; y++) {
        for (int x = 5; x < 250; x++) {
          final i = (y * 256 + x) * 3;
          final rg = (px[i] - px[i + 1]).abs();
          final gb = (px[i + 1] - px[i + 2]).abs();
          sum += rg + gb;
          cnt++;
        }
      }
      return cnt > 0 ? sum / cnt : 0.0;
    }

    final beforeRipple = await measureLowerChromaRipple(pngPath);
    final afterRipple = await measureLowerChromaRipple(cleanPng);
    // ignore: avoid_print
    print('DEMOIRE_CHROMA_REDUCTION: before=${beforeRipple.toStringAsFixed(2)} -> after=${afterRipple.toStringAsFixed(2)} (${((1 - afterRipple / beforeRipple) * 100).toStringAsFixed(1)}% reduced) in ${dmMs}ms');
    expect(afterRipple, lessThan(beforeRipple * 0.50));

    // 1b. If ESDNet-UHDM FP16 ncnn is installed, verify LIVE RTX 5060 Vulkan 1x + two-stage
    //     ESDNet -> 2x SR inference on non-32-aligned dimensions (250x210 -> 500x420)!
    final esdWeights = service.resolveDemoireWeights('esdnet-uhdm-demoire');
    if (esdWeights != null) {
      final non32Png = '${tmp.path}${sep}esd_non32.png';
      final mkNon32 = await Process.run('ffmpeg', [
        '-y', '-v', 'error', '-i', pngPath, '-vf', 'scale=250:210:flags=lanczos', non32Png,
      ]);
      expect(mkNon32.exitCode, 0);

      final upLite = service.resolveUpscalerWeights('upscayl-lite-4x', 2);
      expect(upLite, isNotNull);
      final esdOut2x = '${tmp.path}${sep}esd_two_stage_2x.png';
      final esdRes = await LuminaNcnnFfi.upscaleImageWithVulkan(
        srcPath: non32Png,
        outputPath: esdOut2x,
        srcWidth: 250,
        srcHeight: 210,
        targetScale: 2,
        paramPath: upLite!.paramPath,
        binPath: upLite.binPath,
        nativeModelScale: upLite.nativeScale,
        gpuIndex: gpu.gpuIndex,
        tileSize: 256,
        denoiseStrength: 0.0,
        sharpenStrength: 0.0,
        deblockEnabled: false,
        antiAliasEnabled: false,
        demoireStrength: 0.0,
        demoireParamPath: esdWeights.paramPath,
        demoireBinPath: esdWeights.binPath,
        imageFormatExt: 'png',
        imageQuality: 95,
      );
      final esdSpec = await service.probeLocalFile(esdRes.outputPath);
      // ignore: avoid_print
      print('ESDNET_VULKAN_TWO_STAGE_E2E: 250x210 -> ${esdSpec.width}x${esdSpec.height} bytes=${esdSpec.fileSizeBytes} elapsed=${esdRes.elapsedMs}ms');
      expect(esdSpec.width, 500);
      expect(esdSpec.height, 420);
      expect(esdSpec.fileSizeBytes, greaterThan(10000));
    }

    // 2. Verify CPU+GPU 3-Stage Heterogeneous Async Video Pipeline (Decode + GPU Vulkan/RIFE + CPU OpenMP Post + NVENC)
    final upWeights = service.resolveUpscalerWeights('realesr-animevideov3', 2);
    final rifeWeights = service.resolveRifeWeights('rife-v4.6');
    if (upWeights == null || rifeWeights == null) return;

    final srcMp4 = '${tmp.path}${sep}hetero_src.mp4';
    final genVid = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i', 'testsrc2=size=160x120:rate=12:duration=1.0',
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
      srcMp4,
    ]);
    expect(genVid.exitCode, 0);

    final outMp4 = '${tmp.path}${sep}hetero_out.mp4';
    final streamRes = await LuminaNcnnFfi.processVideoStreamWithVulkan(
      srcPath: srcMp4,
      outputPath: outMp4,
      srcWidth: 160,
      srcHeight: 120,
      targetScale: 2,
      interpFactor: 2,
      srcFps: 12.0,
      estimatedSourceFrames: 12,
      gpuIndex: gpu.gpuIndex,
      tileSize: 192,
      upscaleParamPath: upWeights.paramPath,
      upscaleBinPath: upWeights.binPath,
      nativeModelScale: upWeights.nativeScale,
      demoireStrength: 0.65,
      enableHeterogeneousPipeline: true,
      rifeParamPath: rifeWeights.paramPath,
      rifeBinPath: rifeWeights.binPath,
      codecArgs: const ['-c:v', 'libx264', '-crf', '20', '-preset', 'veryfast'],
      keepAudio: false,
      denoiseStrength: 0.15,
      sharpenStrength: 0.10,
      deblockEnabled: false,
      antiAliasEnabled: false,
      dedupModeIndex: 0,
      sceneChangeThreshold: 0.32,
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    final outSpec = await service.probeLocalFile(streamRes.outputPath);
    // ignore: avoid_print
    print('HETERO_PIPELINE_E2E: ${outSpec.width}x${outSpec.height}@${outSpec.fps}fps src=${streamRes.sourceFramesProcessed} out=${streamRes.outputFramesWritten} interp=${streamRes.interpolatedFrames} demoire=${streamRes.usedDemoire} hetero=${streamRes.usedHeterogeneousPipeline} elapsed=${streamRes.elapsedMs}ms');
    expect(streamRes.usedHeterogeneousPipeline, isTrue);
    expect(streamRes.usedDemoire, isTrue);
    expect(streamRes.usedRife, isTrue);
    expect(streamRes.sourceFramesProcessed, 12);
    expect(streamRes.outputFramesWritten, 24);
    expect(outSpec.width, 320);
    expect(outSpec.height, 240);
    expect(outSpec.fps ?? 0, closeTo(24.0, 0.5));
  });

  test('Live CPU+GPU Heterogeneous Batch Photo Speedup + Video Speedup + GPU VRAM Release', () async {
    final service = LuminaEngineService();
    final gpu = await LuminaNcnnFfi.probeGpu();
    if (!gpu.nativeLibraryLoaded || !gpu.vulkanAvailable) return;

    final upLite = service.resolveUpscalerWeights('upscayl-lite-4x', 2);
    if (upLite == null) return;

    final tmp = await Directory.systemTemp.createTemp('lumina_hetero_bench_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;

    // Generate 5 real 960x640 test PNG photos
    final inputs = <String>[];
    for (int i = 0; i < 5; i++) {
      final p = '${tmp.path}${sep}photo_$i.png';
      final gen = await Process.run('ffmpeg', [
        '-y', '-v', 'error',
        '-f', 'lavfi', '-i', 'testsrc2=size=960x640:rate=1:duration=1',
        '-frames:v', '1',
        p,
      ]);
      expect(gen.exitCode, 0);
      inputs.add(p);
    }

    // A) Baseline Serial Cold Batch (5 photos: new Isolate + model reload + serial decode/encode each)
    final serialSw = Stopwatch()..start();
    for (int i = 0; i < inputs.length; i++) {
      await LuminaNcnnFfi.upscaleImageWithVulkan(
        srcPath: inputs[i],
        outputPath: '${tmp.path}${sep}serial_$i.png',
        srcWidth: 960,
        srcHeight: 640,
        targetScale: 2,
        paramPath: upLite.paramPath,
        binPath: upLite.binPath,
        nativeModelScale: upLite.nativeScale,
        gpuIndex: gpu.gpuIndex,
        tileSize: 256,
        denoiseStrength: 0.15,
        sharpenStrength: 0.15,
        deblockEnabled: false,
        antiAliasEnabled: false,
        imageFormatExt: 'png',
        imageQuality: 95,
      );
    }
    serialSw.stop();

    // B) 3-Stage Heterogeneous Warm Batch (CPU decode prefetch N+1 || Warm GPU N || CPU post+pipe encode N-1)
    final heteroSw = Stopwatch()..start();
    final warm = await WarmImageGpuSession.start();
    Future<void>? inFlightEncode;
    Future<Uint8List>? nextDecode;
    try {
      for (int i = 0; i < inputs.length; i++) {
        final curDecode = nextDecode ??
            LuminaNcnnFfi.decodeImageToRgba(inputs[i], 960, 640);
        nextDecode = (i + 1 < inputs.length)
            ? LuminaNcnnFfi.decodeImageToRgba(inputs[i + 1], 960, 640)
            : null;
        final rawSrc = await curDecode;
        final rawDst = await warm.upscaleRgba(
          rawSrc: rawSrc,
          srcWidth: 960,
          srcHeight: 640,
          targetScale: 2,
          paramPath: upLite.paramPath,
          binPath: upLite.binPath,
          nativeModelScale: upLite.nativeScale,
          gpuIndex: gpu.gpuIndex,
          tileSize: 256,
        );
        if (inFlightEncode != null) await inFlightEncode;
        final outPath = '${tmp.path}${sep}hetero_$i.png';
        inFlightEncode = LuminaNcnnFfi.postprocessAndEncodeRgba(
          rawRgba: rawDst,
          width: 1920,
          height: 1280,
          outputPath: outPath,
          denoiseStrength: 0.15,
          sharpenStrength: 0.15,
          deblockEnabled: false,
          antiAliasEnabled: false,
          imageFormatExt: 'png',
          imageQuality: 95,
        );
      }
      if (inFlightEncode != null) await inFlightEncode;
    } finally {
      await warm.close();
    }
    heteroSw.stop();

    // Verify all 5 outputs exist and are valid 1920x1280 PNGs
    for (int i = 0; i < inputs.length; i++) {
      final spec = await service.probeLocalFile('${tmp.path}${sep}hetero_$i.png');
      expect(spec.width, 1920);
      expect(spec.height, 1280);
    }

    // C) Release GPU VRAM and verify clean re-initialization afterwards!
    final released = await LuminaNcnnFfi.releaseGpuResources();
    expect(released, isTrue);

    // Re-init after GPU release must succeed with zero errors
    final reinitPath = '${tmp.path}${sep}after_release_reinit.png';
    final reinitRes = await LuminaNcnnFfi.upscaleImageWithVulkan(
      srcPath: inputs.first,
      outputPath: reinitPath,
      srcWidth: 960,
      srcHeight: 640,
      targetScale: 2,
      paramPath: upLite.paramPath,
      binPath: upLite.binPath,
      nativeModelScale: upLite.nativeScale,
      gpuIndex: gpu.gpuIndex,
      tileSize: 256,
      denoiseStrength: 0.0,
      sharpenStrength: 0.0,
      deblockEnabled: false,
      antiAliasEnabled: false,
      imageFormatExt: 'png',
      imageQuality: 95,
    );
    expect(File(reinitRes.outputPath).existsSync(), isTrue);
    final releasedAgain = await LuminaNcnnFfi.releaseGpuResources();
    expect(releasedAgain, isTrue);

    // D) Video Serial vs Heterogeneous (36 frames 640x360 -> 1280x720 with CPU pre-SR demoiré + postprocess)
    final vSrc = '${tmp.path}${sep}vbench.mp4';
    final genV = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=24:duration=1.5',
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
      vSrc,
    ]);
    expect(genV.exitCode, 0);

    final vSerial = await LuminaNcnnFfi.processVideoStreamWithVulkan(
      srcPath: vSrc,
      outputPath: '${tmp.path}${sep}v_serial.mp4',
      srcWidth: 640,
      srcHeight: 360,
      targetScale: 2,
      interpFactor: 1,
      srcFps: 24.0,
      estimatedSourceFrames: 36,
      gpuIndex: gpu.gpuIndex,
      tileSize: 256,
      upscaleParamPath: upLite.paramPath,
      upscaleBinPath: upLite.binPath,
      nativeModelScale: upLite.nativeScale,
      demoireStrength: 0.65,
      enableHeterogeneousPipeline: false,
      codecArgs: const ['-c:v', 'hevc_nvenc', '-cq', '20', '-preset', 'p4'],
      keepAudio: false,
      denoiseStrength: 0.15,
      sharpenStrength: 0.15,
      deblockEnabled: false,
      antiAliasEnabled: false,
      dedupModeIndex: 0,
      sceneChangeThreshold: 0.32,
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    final vHetero = await LuminaNcnnFfi.processVideoStreamWithVulkan(
      srcPath: vSrc,
      outputPath: '${tmp.path}${sep}v_hetero.mp4',
      srcWidth: 640,
      srcHeight: 360,
      targetScale: 2,
      interpFactor: 1,
      srcFps: 24.0,
      estimatedSourceFrames: 36,
      gpuIndex: gpu.gpuIndex,
      tileSize: 256,
      upscaleParamPath: upLite.paramPath,
      upscaleBinPath: upLite.binPath,
      nativeModelScale: upLite.nativeScale,
      demoireStrength: 0.65,
      enableHeterogeneousPipeline: true,
      codecArgs: const ['-c:v', 'hevc_nvenc', '-cq', '20', '-preset', 'p4'],
      keepAudio: false,
      denoiseStrength: 0.15,
      sharpenStrength: 0.15,
      deblockEnabled: false,
      antiAliasEnabled: false,
      dedupModeIndex: 0,
      sceneChangeThreshold: 0.32,
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    await LuminaNcnnFfi.releaseGpuResources();

    final photoSpeedup = serialSw.elapsedMilliseconds / heteroSw.elapsedMilliseconds;
    final videoSpeedup = vSerial.elapsedMs / vHetero.elapsedMs;
    // ignore: avoid_print
    print('PHOTO_BATCH_5X_BENCH: serial=${serialSw.elapsedMilliseconds}ms vs hetero_warm=${heteroSw.elapsedMilliseconds}ms (${photoSpeedup.toStringAsFixed(2)}x faster!)');
    // ignore: avoid_print
    print('VIDEO_36F_DEMOIRE_BENCH: serial=${vSerial.elapsedMs}ms vs hetero=${vHetero.elapsedMs}ms (${videoSpeedup.toStringAsFixed(2)}x faster!) | GPU_RELEASED=$releasedAgain');
    expect(heteroSw.elapsedMilliseconds, lessThan(serialSw.elapsedMilliseconds));
    expect(vSerial.outputFramesWritten, 36);
    expect(vHetero.outputFramesWritten, 36);
    expect(vHetero.usedHeterogeneousPipeline, isTrue);
    expect(vHetero.usedDemoire, isTrue);
    expect(vHetero.elapsedMs, lessThanOrEqualTo((vSerial.elapsedMs * 1.15).round()));
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('Live 1080p 4x RIFE Turbo (Vulkan RifeWarp + True UHD 0.5x + Batch Reuse)', () async {
    final service = LuminaEngineService();
    final gpu = await LuminaNcnnFfi.probeGpu();
    if (!gpu.nativeLibraryLoaded || !gpu.vulkanAvailable) return;
    final rife = service.resolveRifeWeights('rife-v4.6');
    if (rife == null) return;

    final tmp = await Directory.systemTemp.createTemp('lumina_rife4x_bench_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;

    // 12 frames of 1920x1080 @ 24fps -> 4x RIFE -> 48 frames @ 96fps (NVENC HEVC)
    final srcMp4 = '${tmp.path}${sep}src_1080p.mp4';
    final gen = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i', 'testsrc2=size=1920x1080:rate=24:duration=0.5',
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
      srcMp4,
    ]);
    expect(gen.exitCode, 0);

    final outMp4 = '${tmp.path}${sep}out_1080p_4x.mp4';
    final res = await LuminaNcnnFfi.processVideoStreamWithVulkan(
      srcPath: srcMp4,
      outputPath: outMp4,
      srcWidth: 1920,
      srcHeight: 1080,
      targetScale: 1,
      interpFactor: 4,
      srcFps: 24.0,
      estimatedSourceFrames: 12,
      gpuIndex: gpu.gpuIndex,
      tileSize: 256,
      enableHeterogeneousPipeline: true,
      rifeParamPath: rife.paramPath,
      rifeBinPath: rife.binPath,
      rifeUhdMode: true,
      codecArgs: const ['-c:v', 'hevc_nvenc', '-cq', '20', '-preset', 'p4'],
      keepAudio: false,
      denoiseStrength: 0.0,
      sharpenStrength: 0.0,
      deblockEnabled: false,
      antiAliasEnabled: false,
      dedupModeIndex: 0,
      sceneChangeThreshold: 0.35,
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    await LuminaNcnnFfi.releaseGpuResources();

    final spec = await service.probeLocalFile(res.outputPath);
    // ignore: avoid_print
    print('RIFE_1080P_4X_STREAM_E2E: ${spec.width}x${spec.height}@${spec.fps}fps src=${res.sourceFramesProcessed} out=${res.outputFramesWritten} interp=${res.interpolatedFrames} elapsed=${res.elapsedMs}ms (${(res.outputFramesWritten * 1000.0 / res.elapsedMs).toStringAsFixed(1)} out_fps)');
    expect(res.usedRife, isTrue);
    expect(res.sourceFramesProcessed, 12);
    expect(res.outputFramesWritten, greaterThanOrEqualTo(44));
    expect(spec.width, 1920);
    expect(spec.height, 1080);
    expect(spec.fps ?? 0, closeTo(96.0, 1.0));
  });

  test('Live ALH-Pro Video Balanced Routing + InterpFirst (Anime4K 2x + RIFE 4x) E2E', () async {
    final service = LuminaEngineService();
    final gpu = await LuminaNcnnFfi.probeGpu();
    if (!gpu.nativeLibraryLoaded || !gpu.vulkanAvailable) return;
    final rife = service.resolveRifeWeights('rife-v4.6');
    if (rife == null) return;

    final tmp = await Directory.systemTemp.createTemp('lumina_interp_first_e2e_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;

    // 1. Verify ALH-Pro-style Video Balanced Routing selects fast video-grade models
    final manifest = await service.loadModelManifest();
    final src540p = '${tmp.path}${sep}src_540p.mp4';
    final gen = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i', 'testsrc2=size=960x540:rate=24:duration=0.5',
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
      src540p,
    ]);
    expect(gen.exitCode, 0);

    final probedVideo = await service.probeLocalFile(src540p);
    final videoRec = await SmartRecommenderService.recommendFor(
      media: probedVideo,
      catalog: manifest,
      priority: PerformancePriority.balanced,
    );
    // ignore: avoid_print
    print('VIDEO_BALANCED_ROUTE: scene=${videoRec.sceneLabel} ideal=${videoRec.idealUpscaleModelId} applied=${videoRec.appliedUpscaleModelId}');
    expect(
      const {'upscayl-lite-4x', 'realesr-general-wdn-v3', 'realesr-animevideov3'},
      contains(videoRec.idealUpscaleModelId),
    );

    // 2. Verify InterpFirst (RIFE 4x at 540p -> Anime4K/Lanczos 2x on encoder GPU -> 1080p@96fps)
    final outInterpFirst = '${tmp.path}${sep}out_interp_first_1080p96.mp4';
    final task = QueueTaskItem(
      id: 'interp_first_test',
      media: probedVideo,
      outputPath: outInterpFirst,
      status: JobStatus.pending,
    );
    const settings = EnhancementSettings(
      preset: ContentPreset.anime4k,
      performancePriority: PerformancePriority.balanced,
      upscaleFactor: ScaleFactor.x2,
      interpFactor: ScaleFactor.x4,
      upscaleModelId: 'anime4k-v4',
      interpModelId: 'rife-v4.6',
      keepAudio: false,
      denoiseStrength: 0.0,
      sharpenStrength: 0.0,
    );

    final sw = Stopwatch()..start();
    final outPath = await service.processMediaTask(
      task,
      settings,
      outInterpFirst,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    sw.stop();
    await LuminaNcnnFfi.releaseGpuResources();

    final outSpec = await service.probeLocalFile(outPath);
    // ignore: avoid_print
    print('INTERP_FIRST_A4K_2X_RIFE_4X_E2E: 960x540@24fps -> ${outSpec.width}x${outSpec.height}@${outSpec.fps}fps elapsed=${sw.elapsedMilliseconds}ms (${(48 * 1000.0 / sw.elapsedMilliseconds).toStringAsFixed(1)} out_fps)');
    expect(outSpec.width, 1920);
    expect(outSpec.height, 1080);
    expect(outSpec.fps ?? 0, closeTo(96.0, 1.0));
  });

  test('Live Guided SR+RIFE 4x, NVDEC Decode & Sliding-Window Telemetry E2E', () async {
    final service = LuminaEngineService();
    final gpu = await LuminaNcnnFfi.probeGpu();
    if (!gpu.nativeLibraryLoaded || !gpu.vulkanAvailable) return;
    final up = service.resolveUpscalerWeights('realesr-animevideov3', 2);
    final rife = service.resolveRifeWeights('rife-v4.6');
    if (up == null || rife == null) return;

    final tmp = await Directory.systemTemp.createTemp('lumina_guided_rife_e2e_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;
    final src540p = '${tmp.path}${sep}guided_src_540p.mp4';
    final gen = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=24:duration=0.5',
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
      src540p,
    ]);
    expect(gen.exitCode, 0);

    final probed = await service.probeLocalFile(src540p);
    final outFile = '${tmp.path}${sep}guided_out_720p96.mp4';
    final task = QueueTaskItem(
      id: 'guided_sr_rife_e2e',
      media: probed,
      outputPath: outFile,
      status: JobStatus.pending,
    );
    const settings = EnhancementSettings(
      preset: ContentPreset.anime,
      performancePriority: PerformancePriority.balanced,
      upscaleFactor: ScaleFactor.x2,
      interpFactor: ScaleFactor.x4,
      upscaleModelId: 'realesr-animevideov3',
      interpModelId: 'rife-v4.6',
      keepAudio: false,
      denoiseStrength: 0.0,
      sharpenStrength: 0.0,
    );

    final telemetryEvents = <TaskTelemetry>[];
    final sw = Stopwatch()..start();
    final outPath = await service.processMediaTask(
      task,
      settings,
      outFile,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      onTelemetry: telemetryEvents.add,
      isCancelled: () => false,
    );
    sw.stop();
    await LuminaNcnnFfi.releaseGpuResources();

    final outSpec = await service.probeLocalFile(outPath);
    final stages = telemetryEvents.map((e) => e.stage).where((s) => s.isNotEmpty).toSet();
    final maxInstantFps = telemetryEvents.fold<double>(
      0.0,
      (m, e) => e.instantFps > m ? e.instantFps : m,
    );
    final maxAvgFps = telemetryEvents.fold<double>(
      0.0,
      (m, e) => e.averageFps > m ? e.averageFps : m,
    );
    final maxOutFrames = telemetryEvents.fold<int>(
      0,
      (m, e) => e.outputFrames > m ? e.outputFrames : m,
    );
    final tags = telemetryEvents.map((e) => e.engineTag).where((s) => s.isNotEmpty).toSet();
    // ignore: avoid_print
    print('V90_GUIDED_SR_RIFE_4X_E2E: 640x360@24fps -> ${outSpec.width}x${outSpec.height}@${outSpec.fps}fps elapsed=${sw.elapsedMilliseconds}ms maxInstantFps=${maxInstantFps.toStringAsFixed(1)} maxAvgFps=${maxAvgFps.toStringAsFixed(1)} outFrames=$maxOutFrames stages=${stages.length} tags=$tags');

    expect(outSpec.width, 1280);
    expect(outSpec.height, 720);
    expect(outSpec.fps ?? 0, closeTo(96.0, 1.0));
    expect(telemetryEvents, isNotEmpty);
    expect(stages.length, greaterThanOrEqualTo(2));
    expect(maxInstantFps, greaterThan(0.5));
    expect(maxAvgFps, greaterThan(0.5));
    expect(maxOutFrames, greaterThanOrEqualTo(40));
    expect(tags.any((t) => t.contains('低分光流Warp')), isTrue);

    // Verify fast video preview poster extraction for both source and output video
    final posterSrc = await service.extractVideoPreviewFrame(src540p, positionSecs: 0.2);
    final posterOut = await service.extractVideoPreviewFrame(outPath, positionSecs: 0.2);
    expect(posterSrc, isNotNull);
    expect(File(posterSrc!).existsSync(), isTrue);
    expect(posterOut, isNotNull);
    expect(File(posterOut!).existsSync(), isTrue);
  });

  test('HistoryService batch deleteRecords removes only selected IDs atomically', () async {
    final before = await HistoryService.loadHistory();
    final idA = 'batch_del_test_a_${DateTime.now().microsecondsSinceEpoch}';
    final idB = 'batch_del_test_b_${DateTime.now().microsecondsSinceEpoch}';
    final idC = 'batch_del_test_c_${DateTime.now().microsecondsSinceEpoch}';
    HistoryRecord mk(String id) => HistoryRecord(
      id: id,
      completedAt: DateTime.now(),
      fileName: '$id.mp4',
      sourcePath: 'C:\\tmp\\$id.mp4',
      mediaKind: 'video',
      status: 'completed',
      srcWidth: 1280,
      srcHeight: 720,
      dstWidth: 2560,
      dstHeight: 1440,
      upscaleFactor: 2,
      interpFactor: 2,
      modelId: 'upscayl-lite-4x',
      modelName: 'Upscayl Lite',
      priorityLabel: '平衡',
      elapsedMs: 1200,
    );
    await HistoryService.addRecord(mk(idA));
    await HistoryService.addRecord(mk(idB));
    await HistoryService.addRecord(mk(idC));

    final afterDel = await HistoryService.deleteRecords({idA, idC});
    expect(afterDel.any((r) => r.id == idA), isFalse);
    expect(afterDel.any((r) => r.id == idC), isFalse);
    expect(afterDel.any((r) => r.id == idB), isTrue);

    // Clean up test record B so user's persisted history stays spotless
    final restored = await HistoryService.deleteRecord(idB);
    expect(restored.length, before.length);
  });

  test('Vulkan PipelineCache disk persistence, feathered multi-tile seams, and FP16 NaN->FP32 guard', () async {
    final gpu = await LuminaNcnnFfi.probeGpu();
    if (!gpu.nativeLibraryLoaded || !gpu.vulkanAvailable) {
      return;
    }

    final libPath = LuminaNcnnFfi.resolveNativeLibraryPath()!;
    final tmp = await Directory.systemTemp.createTemp('lumina_p0_engine_');
    final sep = Platform.pathSeparator;
    final vkCacheDir = '${tmp.path}$sep中文_vk_cache';
    addTearDown(() async {
      await LuminaNcnnFfi.releaseGpuResources();
      LuminaNcnnFfi.configurePipelineCacheDir();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    // Ensure clean GPU state before testing cold->warm PipelineCache persistence
    await LuminaNcnnFfi.releaseGpuResources();
    expect(LuminaNcnnFfi.configurePipelineCacheDir(vkCacheDir), isTrue);

    final modelsDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final av3Param = '$modelsDir${sep}realesr-animevideov3${sep}realesr-animevideov3-x2.param';
    final av3Bin = '$modelsDir${sep}realesr-animevideov3${sep}realesr-animevideov3-x2.bin';
    expect(File(av3Param).existsSync(), isTrue);
    expect(File(av3Bin).existsSync(), isTrue);

    // 1. Multi-tile feathered upscale (160x160 with tileSize=64 => 3x3=9 tiles, incl. tiny 32px edge tiles)
    final gradPng = '${tmp.path}${sep}grad_160.png';
    final out1 = '${tmp.path}${sep}out_cold.png';
    final out2 = '${tmp.path}${sep}out_warm.png';
    final genRes = await Process.run('ffmpeg', [
      '-y', '-f', 'lavfi',
      '-i', 'color=c=gray:s=160x160:d=0.1',
      '-vf', "geq=r='min(255,X*255/160)':g='min(255,Y*255/160)':b=128",
      '-frames:v', '1', gradPng,
    ]);
    expect(genRes.exitCode, 0, reason: 'ffmpeg gradient gen failed: ${genRes.stderr}');

    final coldRes = await LuminaNcnnFfi.upscaleImageWithVulkan(
      srcPath: gradPng,
      outputPath: out1,
      srcWidth: 160,
      srcHeight: 160,
      targetScale: 2,
      paramPath: av3Param,
      binPath: av3Bin,
      nativeModelScale: 2,
      gpuIndex: gpu.gpuIndex,
      tileSize: 64,
      denoiseStrength: 0.0,
      sharpenStrength: 0.0,
      deblockEnabled: false,
      antiAliasEnabled: false,
      imageFormatExt: 'png',
      imageQuality: 95,
    );
    expect(File(out1).existsSync(), isTrue);
    await LuminaNcnnFfi.releaseGpuResources();

    // Verify persistent cache file was atomically written with zero leftover .tmp files
    final cacheFiles = Directory(vkCacheDir)
        .listSync()
        .whereType<File>()
        .toList();
    final binCaches = cacheFiles
        .where((f) => f.path.endsWith('.bin') && f.path.contains('lumina_vkcache_v1_'))
        .toList();
    final tmpLeftovers = cacheFiles.where((f) => f.path.contains('.tmp.')).toList();
    expect(binCaches, isNotEmpty, reason: 'Expected persisted Vulkan PipelineCache .bin file');
    expect(binCaches.first.lengthSync(), greaterThan(0));
    expect(tmpLeftovers, isEmpty);

    // Second run after full GPU teardown reloads cache from disk cleanly
    final warmRes = await LuminaNcnnFfi.upscaleImageWithVulkan(
      srcPath: gradPng,
      outputPath: out2,
      srcWidth: 160,
      srcHeight: 160,
      targetScale: 2,
      paramPath: av3Param,
      binPath: av3Bin,
      nativeModelScale: 2,
      gpuIndex: gpu.gpuIndex,
      tileSize: 64,
      denoiseStrength: 0.0,
      sharpenStrength: 0.0,
      deblockEnabled: false,
      antiAliasEnabled: false,
      imageFormatExt: 'png',
      imageQuality: 95,
    );
    expect(File(out2).existsSync(), isTrue);
    // ignore: avoid_print
    print('P0_VK_CACHE_TEST: cacheBytes=${binCaches.first.lengthSync()} coldMs=${coldRes.elapsedMs} warmMs=${warmRes.elapsedMs}');

    // Check feathered output pixels: decode out1 to raw RGB24 and verify seam continuity at x=128 & y=128
    final rawDec = await Process.run(
      'ffmpeg',
      ['-i', out1, '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1'],
      stdoutEncoding: null,
    );
    expect(rawDec.exitCode, 0);
    final rgb = rawDec.stdout as Uint8List;
    expect(rgb.length, 320 * 320 * 3);
    int maxSeamJump = 0;
    for (int y = 4; y < 316; y++) {
      final leftIdx = (y * 320 + 127) * 3;
      final rightIdx = (y * 320 + 128) * 3;
      for (int c = 0; c < 3; c++) {
        final d = (rgb[rightIdx + c] - rgb[leftIdx + c]).abs();
        if (d > maxSeamJump) maxSeamJump = d;
      }
    }
    for (int x = 4; x < 316; x++) {
      final topIdx = (127 * 320 + x) * 3;
      final botIdx = (128 * 320 + x) * 3;
      for (int c = 0; c < 3; c++) {
        final d = (rgb[botIdx + c] - rgb[topIdx + c]).abs();
        if (d > maxSeamJump) maxSeamJump = d;
      }
    }
    // Check 4-way corner intersection (128, 128) is smooth and non-zero
    final cornerIdx = (128 * 320 + 128) * 3;
    expect(rgb[cornerIdx], inInclusiveRange(80, 140));
    expect(rgb[cornerIdx + 1], inInclusiveRange(80, 140));
    expect(rgb[cornerIdx + 2], inInclusiveRange(110, 145));
    expect(maxSeamJump, lessThanOrEqualTo(12), reason: 'Seam jump too large: $maxSeamJump');
    // ignore: avoid_print
    print('P0_FEATHER_TEST: maxSeamJump=$maxSeamJump cornerRGB=(${rgb[cornerIdx]},${rgb[cornerIdx + 1]},${rgb[cornerIdx + 2]})');

    // 2. Deterministic FP16 overflow -> per-tile FP32 NaN guard test:
    // Graph: log(log(log(exp(exp(exp(x)))))) using native Vulkan FP16 UnaryOp shaders.
    // Dark tile (x=64/255=0.251): exp^3(0.251) = 37.2 <= 65504 (FP16-safe).
    // Bright tile (x=1.0): exp^3(1.0) = 3.81e6 > 65504 (overflows FP16 to +Inf -> caught & recovered by FP32 -> 1.0!).
    final ovParam = '${tmp.path}${sep}fp16_overflow.param';
    final ovBin = '${tmp.path}${sep}fp16_overflow.bin';
    File(ovParam).writeAsStringSync(
      '7767517\n'
      '7 7\n'
      'Input            in              0 1 in\n'
      'UnaryOp          e1              1 1 in t1 0=7\n'
      'UnaryOp          e2              1 1 t1 t2 0=7\n'
      'UnaryOp          e3              1 1 t2 t3 0=7\n'
      'UnaryOp          l1              1 1 t3 t4 0=8\n'
      'UnaryOp          l2              1 1 t4 t5 0=8\n'
      'UnaryOp          l3              1 1 t5 out 0=8\n',
    );
    File(ovBin).writeAsBytesSync(const <int>[]);

    final dylib = ffi.DynamicLibrary.open(libPath);
    final createEngine = dylib.lookupFunction<
        ffi.Pointer<ffi.Void> Function(ffi.Int32, ffi.Int32, ffi.Int32),
        ffi.Pointer<ffi.Void> Function(int, int, int)>('lumina_engine_create');
    final destroyEngine = dylib.lookupFunction<
        ffi.Void Function(ffi.Pointer<ffi.Void>),
        void Function(ffi.Pointer<ffi.Void>)>('lumina_engine_destroy');
    final loadDemoire = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>)>('lumina_load_demoire');
    final demoireFrame = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Uint8>),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, int, int, int, ffi.Pointer<ffi.Uint8>)>('lumina_demoire_neural_frame');
    final getFallbackCount = dylib.lookupFunction<
        ffi.Int64 Function(ffi.Pointer<ffi.Void>),
        int Function(ffi.Pointer<ffi.Void>)>('lumina_get_fp16_fallback_count');

    final eng = createEngine(gpu.gpuIndex, 64, 1);
    expect(eng, isNot(equals(ffi.nullptr)));
    try {
      using<void>((Arena arena) {
        final loadRc = loadDemoire(
          eng,
          ovParam.toNativeUtf8(allocator: arena),
          ovBin.toNativeUtf8(allocator: arena),
        );
        expect(loadRc, 0);

        // 128x64 image: left half dark gray (64 -> 64/255*1e5=25098, FP16-safe),
        // right half pure white (255 -> 1.0*1e5=100000, FP16 overflows to +Inf!).
        const w = 128;
        const h = 64;
        final srcPtr = arena<ffi.Uint8>(w * h * 3);
        final dstPtr = arena<ffi.Uint8>(w * h * 3);
        final srcView = srcPtr.asTypedList(w * h * 3);
        for (int y = 0; y < h; y++) {
          for (int x = 0; x < w; x++) {
            final v = x < 64 ? 64 : 255;
            final idx = (y * w + x) * 3;
            srcView[idx] = v;
            srcView[idx + 1] = v;
            srcView[idx + 2] = v;
          }
        }

        final rc = demoireFrame(eng, srcPtr, w, h, 3, dstPtr);
        expect(rc, 0);
        final fbCount = getFallbackCount(eng);
        final dstView = dstPtr.asTypedList(w * h * 3);
        // Left tile interior (x=16, y=32) should stay ~64; right tile interior (x=112, y=32) must recover to ~255!
        final leftVal = dstView[(32 * w + 16) * 3];
        final rightVal = dstView[(32 * w + 112) * 3];
        // ignore: avoid_print
        print('P0_FP16_NAN_GUARD_TEST: fallbackCount=$fbCount leftVal=$leftVal rightVal=$rightVal');
        expect(fbCount, greaterThanOrEqualTo(1), reason: 'Expected FP16 overflow to trigger FP32 fallback');
        expect(leftVal, inInclusiveRange(60, 68));
        expect(rightVal, inInclusiveRange(250, 255));
      });
    } finally {
      destroyEngine(eng);
    }
  });

  test('RIFE v4.25 / v4.26 dynamic 64-align + GPU Ensemble bidirectional symmetry & 4x stream E2E', () async {
    final gpu = await LuminaNcnnFfi.probeGpu();
    if (!gpu.nativeLibraryLoaded || !gpu.vulkanAvailable) {
      return;
    }

    final libPath = LuminaNcnnFfi.resolveNativeLibraryPath()!;
    final modelsDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final sep = Platform.pathSeparator;
    final v425Param = '$modelsDir${sep}rife-v4.25${sep}flownet.param';
    final v425Bin = '$modelsDir${sep}rife-v4.25${sep}flownet.bin';
    final v426Param = '$modelsDir${sep}rife-v4.26${sep}flownet.param';
    final v426Bin = '$modelsDir${sep}rife-v4.26${sep}flownet.bin';
    expect(File(v425Param).existsSync(), isTrue);
    expect(File(v425Bin).existsSync(), isTrue);
    expect(File(v426Param).existsSync(), isTrue);
    expect(File(v426Bin).existsSync(), isTrue);

    final dylib = ffi.DynamicLibrary.open(libPath);
    final createEngine = dylib.lookupFunction<
        ffi.Pointer<ffi.Void> Function(ffi.Int32, ffi.Int32, ffi.Int32),
        ffi.Pointer<ffi.Void> Function(int, int, int)>('lumina_engine_create');
    final destroyEngine = dylib.lookupFunction<
        ffi.Void Function(ffi.Pointer<ffi.Void>),
        void Function(ffi.Pointer<ffi.Void>)>('lumina_engine_destroy');
    final loadRife = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Int32),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, int)>('lumina_load_rife');
    final setEnsemble = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Int32),
        int Function(ffi.Pointer<ffi.Void>, int)>('lumina_set_rife_ensemble');
    final interpFrame = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint8>,
            ffi.Int32, ffi.Int32, ffi.Int32, ffi.Float, ffi.Pointer<ffi.Uint8>),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint8>,
            int, int, int, double, ffi.Pointer<ffi.Uint8>)>('lumina_interpolate_frame');

    // Non-64-divisible resolution (200x140) exercises dynamic 64-align padding on both v4.25 & v4.26
    const w = 200;
    const h = 140;
    final eng = createEngine(gpu.gpuIndex, 256, 1);
    expect(eng, isNot(equals(ffi.nullptr)));
    try {
      using<void>((Arena arena) {
        final f0Ptr = arena<ffi.Uint8>(w * h * 3);
        final f1Ptr = arena<ffi.Uint8>(w * h * 3);
        final outStd = arena<ffi.Uint8>(w * h * 3);
        final outEnsAB = arena<ffi.Uint8>(w * h * 3);
        final outEnsBA = arena<ffi.Uint8>(w * h * 3);
        final f0 = f0Ptr.asTypedList(w * h * 3);
        final f1 = f1Ptr.asTypedList(w * h * 3);

        // Build moving high-contrast square (shifts +24px X, +12px Y) over gradient background
        for (int y = 0; y < h; y++) {
          for (int x = 0; x < w; x++) {
            final idx = (y * w + x) * 3;
            final bgR = (x * 180 ~/ w);
            final bgG = (y * 160 ~/ h);
            final bgB = 70;
            final inBox0 = x >= 40 && x < 90 && y >= 30 && y < 80;
            final inBox1 = x >= 64 && x < 114 && y >= 42 && y < 92;
            f0[idx] = inBox0 ? 245 : bgR;
            f0[idx + 1] = inBox0 ? 60 : bgG;
            f0[idx + 2] = inBox0 ? 40 : bgB;
            f1[idx] = inBox1 ? 245 : bgR;
            f1[idx + 1] = inBox1 ? 60 : bgG;
            f1[idx + 2] = inBox1 ? 40 : bgB;
          }
        }

        for (final entry in [
          ('rife-v4.25', v425Param, v425Bin),
          ('rife-v4.26', v426Param, v426Bin),
        ]) {
          final rcLoad = loadRife(
            eng,
            entry.$2.toNativeUtf8(allocator: arena),
            entry.$3.toNativeUtf8(allocator: arena),
            0,
          );
          expect(rcLoad, 0, reason: '${entry.$1} load failed');

          expect(setEnsemble(eng, 0), 0);
          expect(interpFrame(eng, f0Ptr, f1Ptr, w, h, 3, 0.5, outStd), 0);

          expect(setEnsemble(eng, 1), 0);
          expect(interpFrame(eng, f0Ptr, f1Ptr, w, h, 3, 0.5, outEnsAB), 0);
          expect(interpFrame(eng, f1Ptr, f0Ptr, w, h, 3, 0.5, outEnsBA), 0);

          final ab = outEnsAB.asTypedList(w * h * 3);
          final ba = outEnsBA.asTypedList(w * h * 3);
          final stdView = outStd.asTypedList(w * h * 3);
          double symDiffSum = 0.0;
          double stdDiffSum = 0.0;
          for (int i = 0; i < ab.length; i++) {
            symDiffSum += (ab[i] - ba[i]).abs();
            stdDiffSum += (ab[i] - stdView[i]).abs();
          }
          final symMae = symDiffSum / ab.length;
          final stdMae = stdDiffSum / ab.length;
          // At midpoint (x=77, y=61), the moving red square (centered 65->89, 55->67) must be red!
          final midIdx = (61 * w + 77) * 3;
          // ignore: avoid_print
          print('RIFE_${entry.$1}_ENSEMBLE: symMAE=${symMae.toStringAsFixed(4)} vsStdMAE=${stdMae.toStringAsFixed(3)} midRGB=(${ab[midIdx]},${ab[midIdx + 1]},${ab[midIdx + 2]})');
          expect(symMae, lessThanOrEqualTo(0.8), reason: '${entry.$1} Ensemble(A,B,0.5) must match Ensemble(B,A,0.5)');
          expect(ab[midIdx], greaterThan(180), reason: '${entry.$1} moving object not warped to midpoint');
          expect(ab[midIdx + 1], lessThan(120));
        }
      });
    } finally {
      destroyEngine(eng);
    }

    // End-to-end streaming 4x video test with RIFE v4.26 + Ensemble enabled
    final tmp = await Directory.systemTemp.createTemp('lumina_rife426_ens_');
    addTearDown(() async {
      await LuminaNcnnFfi.releaseGpuResources();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final srcClip = '${tmp.path}${sep}clip_180p.mp4';
    final outClip = '${tmp.path}${sep}clip_4x_ens.mp4';
    final gen = await Process.run('ffmpeg', [
      '-y', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=24:duration=0.5',
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p', srcClip,
    ]);
    expect(gen.exitCode, 0);

    final service = LuminaEngineService();
    final spec = await service.probeLocalFile(srcClip);
    final tags = <String>{};
    final sw = Stopwatch()..start();
    final resPath = await service.processMediaTask(
      QueueTaskItem(id: 'rife426_ens', media: spec, status: JobStatus.pending),
      const EnhancementSettings(
        preset: ContentPreset.photo,
        performancePriority: PerformancePriority.quality,
        upscaleFactor: ScaleFactor.x1,
        interpFactor: ScaleFactor.x4,
        interpModelId: 'rife-v4.26',
        rifeEnsemble: true,
        keepAudio: false,
        denoiseStrength: 0.0,
        sharpenStrength: 0.0,
      ),
      outClip,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      onTelemetry: (t) {
        if (t.engineTag.isNotEmpty) tags.add(t.engineTag);
      },
      isCancelled: () => false,
    );
    sw.stop();
    await LuminaNcnnFfi.releaseGpuResources();

    final outSpec = await service.probeLocalFile(resPath);
    // ignore: avoid_print
    print('RIFE_V426_ENSEMBLE_4X_STREAM: ${spec.width}x${spec.height}@${spec.fps}fps -> ${outSpec.width}x${outSpec.height}@${outSpec.fps}fps elapsed=${sw.elapsedMilliseconds}ms bytes=${File(resPath).lengthSync()} tags=$tags');
    expect(outSpec.width, 320);
    expect(outSpec.height, 180);
    expect(outSpec.fps ?? 0, closeTo(96.0, 1.0));
    expect(tags.any((t) => t.contains('Ensemble 双向光流')), isTrue);
  });

  test('Vulkan GPU postprocess V2, restore_texture, and fused RGB24->NV12 parity, 4K perf & teardown', () async {
    final gpu = await LuminaNcnnFfi.probeGpu();
    if (!gpu.nativeLibraryLoaded || !gpu.vulkanAvailable) {
      return;
    }

    final libPath = LuminaNcnnFfi.resolveNativeLibraryPath()!;
    final dylib = ffi.DynamicLibrary.open(libPath);
    final rgb2nv12 = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Uint8>),
        int Function(ffi.Pointer<ffi.Uint8>, int, int, ffi.Pointer<ffi.Uint8>)>('lumina_rgb24_to_nv12');
    final postV2 = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32, ffi.Int32,
            ffi.Pointer<ffi.Float>, ffi.Pointer<ffi.Uint8>),
        int Function(ffi.Pointer<ffi.Uint8>, int, int, int,
            ffi.Pointer<ffi.Float>, ffi.Pointer<ffi.Uint8>)>('lumina_postprocess_frame_v2');
    final postToNv12 = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32,
            ffi.Pointer<ffi.Float>, ffi.Pointer<ffi.Uint8>),
        int Function(ffi.Pointer<ffi.Uint8>, int, int,
            ffi.Pointer<ffi.Float>, ffi.Pointer<ffi.Uint8>)>('lumina_postprocess_to_nv12_v2');
    final createEngine = dylib.lookupFunction<
        ffi.Pointer<ffi.Void> Function(ffi.Int32, ffi.Int32, ffi.Int32),
        ffi.Pointer<ffi.Void> Function(int, int, int)>('lumina_engine_create');
    final destroyEngine = dylib.lookupFunction<
        ffi.Void Function(ffi.Pointer<ffi.Void>),
        void Function(ffi.Pointer<ffi.Void>)>('lumina_engine_destroy');
    final loadUpscaler = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Int32),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, int)>('lumina_load_upscaler');
    final upscaleV2 = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32,
            ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Float>, ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, int, int,
            int, int, ffi.Pointer<ffi.Float>, ffi.Pointer<ffi.Uint8>, int, int)>('lumina_upscale_frame_v2');

    // Helper: fill LuminaPostV2 layout (12 x 4-byte fields = 48 bytes)
    void writePostV2(ffi.Pointer<ffi.Float> p, {
      double denoise = 0.65,
      double sharpen = 0.45,
      int deblock = 1,
      int aa = 1,
      double demoire = 0.0,
      double ai = 0.75,
      double texture = 0.60,
      double clarity = 0.40,
      double unsharp = 0.35,
      double detail = 0.45,
      double edge = 0.30,
      int temporal = 0,
    }) {
      final f = p.asTypedList(12);
      final i = p.cast<ffi.Int32>().asTypedList(12);
      f[0] = denoise;
      f[1] = sharpen;
      i[2] = deblock;
      i[3] = aa;
      f[4] = demoire;
      f[5] = ai;
      f[6] = texture;
      f[7] = clarity;
      f[8] = unsharp;
      f[9] = detail;
      f[10] = edge;
      i[11] = temporal;
    }

    // 1. Bit-exact BT.601 NV12 parity on non-mod-4 even size (322x182) AND fused postprocess+NV12 parity
    using<void>((Arena arena) {
      const w = 322;
      const h = 182;
      final rgbPtr = arena<ffi.Uint8>(w * h * 3);
      final nv12Gpu = arena<ffi.Uint8>(w * h * 3 ~/ 2);
      final rgb = rgbPtr.asTypedList(w * h * 3);
      for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
          final idx = (y * w + x) * 3;
          rgb[idx] = (x * 7 + y * 3) & 255;
          rgb[idx + 1] = (x * 5 + y * 11 + 40) & 255;
          rgb[idx + 2] = (x * 13 + y * 2 + 90) & 255;
        }
      }
      expect(rgb2nv12(rgbPtr, w, h, nv12Gpu), 0);
      final out = nv12Gpu.asTypedList(w * h * 3 ~/ 2);
      int maxErr = 0;
      for (int y = 0; y < h; y += 2) {
        for (int x = 0; x < w; x += 2) {
          final p00 = (y * w + x) * 3;
          final p01 = p00 + 3;
          final p10 = ((y + 1) * w + x) * 3;
          final p11 = p10 + 3;
          final y00 = ((66 * rgb[p00] + 129 * rgb[p00 + 1] + 25 * rgb[p00 + 2] + 128) >> 8) + 16;
          final y01 = ((66 * rgb[p01] + 129 * rgb[p01 + 1] + 25 * rgb[p01 + 2] + 128) >> 8) + 16;
          final y10 = ((66 * rgb[p10] + 129 * rgb[p10 + 1] + 25 * rgb[p10 + 2] + 128) >> 8) + 16;
          final y11 = ((66 * rgb[p11] + 129 * rgb[p11 + 1] + 25 * rgb[p11 + 2] + 128) >> 8) + 16;
          for (final d in [
            (out[y * w + x] - y00).abs(),
            (out[y * w + x + 1] - y01).abs(),
            (out[(y + 1) * w + x] - y10).abs(),
            (out[(y + 1) * w + x + 1] - y11).abs(),
          ]) {
            if (d > maxErr) maxErr = d;
          }
          final r = (rgb[p00] + rgb[p01] + rgb[p10] + rgb[p11] + 2) >> 2;
          final g = (rgb[p00 + 1] + rgb[p01 + 1] + rgb[p10 + 1] + rgb[p11 + 1] + 2) >> 2;
          final b = (rgb[p00 + 2] + rgb[p01 + 2] + rgb[p10 + 2] + rgb[p11 + 2] + 2) >> 2;
          final cb = (((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128).clamp(16, 240);
          final cr = (((112 * r - 94 * g - 18 * b + 128) >> 8) + 128).clamp(16, 240);
          final uvOff = w * h + (y >> 1) * w + x;
          final dCb = (out[uvOff] - cb).abs();
          final dCr = (out[uvOff + 1] - cr).abs();
          if (dCb > maxErr) maxErr = dCb;
          if (dCr > maxErr) maxErr = dCr;
        }
      }
      expect(maxErr, 0, reason: 'Vulkan NV12 must be bit-exact with BT.601 studio-swing reference');

      // Compare fused postprocess_to_nv12_v2 vs separate postprocess_frame_v2 -> rgb24_to_nv12
      final paramsPtr = arena<ffi.Float>(12);
      writePostV2(paramsPtr);
      final postRgb = arena<ffi.Uint8>(w * h * 3);
      final nv12Sep = arena<ffi.Uint8>(w * h * 3 ~/ 2);
      final nv12Fused = arena<ffi.Uint8>(w * h * 3 ~/ 2);
      expect(postV2(rgbPtr, w, h, 3, paramsPtr, postRgb), 0);
      expect(rgb2nv12(postRgb, w, h, nv12Sep), 0);
      expect(postToNv12(rgbPtr, w, h, paramsPtr, nv12Fused), 0);
      final sepList = nv12Sep.asTypedList(w * h * 3 ~/ 2);
      final fusedList = nv12Fused.asTypedList(w * h * 3 ~/ 2);
      int maxFusedDiff = 0;
      for (int i = 0; i < sepList.length; i++) {
        final d = (sepList[i] - fusedList[i]).abs();
        if (d > maxFusedDiff) maxFusedDiff = d;
      }
      expect(maxFusedDiff, 0, reason: 'Fused GPU postprocess+NV12 must match separate GPU passes bit-for-bit');
    });

    // 2. GPU restore_texture + V2 postprocess vs CPU engine parity (RGBA alpha preservation + temporal=1)
    final modelsDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final sep = Platform.pathSeparator;
    final av3Param = '$modelsDir${sep}realesr-animevideov3${sep}realesr-animevideov3-x2.param';
    final av3Bin = '$modelsDir${sep}realesr-animevideov3${sep}realesr-animevideov3-x2.bin';
    final gpuEng = createEngine(gpu.gpuIndex, 256, 1);
    final cpuEng = createEngine(-1, 256, 0);
    expect(gpuEng, isNot(equals(ffi.nullptr)));
    expect(cpuEng, isNot(equals(ffi.nullptr)));
    try {
      using<void>((Arena arena) {
        final pUtf = av3Param.toNativeUtf8(allocator: arena);
        final bUtf = av3Bin.toNativeUtf8(allocator: arena);
        expect(loadUpscaler(gpuEng, pUtf, bUtf, 2), 0);
        expect(loadUpscaler(cpuEng, pUtf, bUtf, 2), 0);

        const sw = 96;
        const sh = 64;
        const dw = sw * 2;
        const dh = sh * 2;
        final srcPtr = arena<ffi.Uint8>(sw * sh * 4);
        final gpuDst = arena<ffi.Uint8>(dw * dh * 4);
        final cpuDst = arena<ffi.Uint8>(dw * dh * 4);
        final src = srcPtr.asTypedList(sw * sh * 4);
        for (int y = 0; y < sh; y++) {
          for (int x = 0; x < sw; x++) {
            final idx = (y * sw + x) * 4;
            src[idx] = ((x * 3 + y * 2) + ((x ^ y) & 15) * 4) & 255;
            src[idx + 1] = ((x * 2 + y * 5) + 30) & 255;
            src[idx + 2] = ((x * 4 + y * 3) + 60) & 255;
            src[idx + 3] = (128 + ((x + y) & 127)) & 255;
          }
        }
        final paramsPtr = arena<ffi.Float>(12);
        writePostV2(paramsPtr, denoise: 0.30, sharpen: 0.35, temporal: 1);

        // Run 2 consecutive frames to exercise GPU-resident vk_texture_field temporal reuse
        for (int frame = 0; frame < 2; frame++) {
          expect(upscaleV2(gpuEng, srcPtr, sw, sh, 4, 2, paramsPtr, gpuDst, dw, dh), 0);
          expect(upscaleV2(cpuEng, srcPtr, sw, sh, 4, 2, paramsPtr, cpuDst, dw, dh), 0);
        }
        final gList = gpuDst.asTypedList(dw * dh * 4);
        final cList = cpuDst.asTypedList(dw * dh * 4);
        double rgbDiffSum = 0.0;
        int maxAlphaDiff = 0;
        for (int i = 0; i < dw * dh; i++) {
          rgbDiffSum += (gList[i * 4] - cList[i * 4]).abs() +
              (gList[i * 4 + 1] - cList[i * 4 + 1]).abs() +
              (gList[i * 4 + 2] - cList[i * 4 + 2]).abs();
          final ad = (gList[i * 4 + 3] - cList[i * 4 + 3]).abs();
          if (ad > maxAlphaDiff) maxAlphaDiff = ad;
        }
        final rgbMae = rgbDiffSum / (dw * dh * 3);
        // ignore: avoid_print
        print('P1_GPU_RESTORE_POST_PARITY: rgbMAE=${rgbMae.toStringAsFixed(3)} maxAlphaDiff=$maxAlphaDiff');
        expect(rgbMae, lessThanOrEqualTo(2.0));
        expect(maxAlphaDiff, 0);
      });
    } finally {
      destroyEngine(gpuEng);
      destroyEngine(cpuEng);
    }

    // 3. 4K (3840x2160) Vulkan GPU postprocess + fused NV12 throughput benchmark
    using<void>((Arena arena) {
      const w4k = 3840;
      const h4k = 2160;
      final rgb4k = arena<ffi.Uint8>(w4k * h4k * 3);
      final nv124k = arena<ffi.Uint8>(w4k * h4k * 3 ~/ 2);
      final post4k = arena<ffi.Uint8>(w4k * h4k * 3);
      final paramsPtr = arena<ffi.Float>(12);
      writePostV2(paramsPtr, denoise: 0.65, sharpen: 0.45, deblock: 1, aa: 1);

      // Warmup 1 frame to exclude shader compile from steady-state timing
      expect(postToNv12(rgb4k, w4k, h4k, paramsPtr, nv124k), 0);

      final swPost = Stopwatch()..start();
      expect(postV2(rgb4k, w4k, h4k, 3, paramsPtr, post4k), 0);
      swPost.stop();

      final swNv12 = Stopwatch()..start();
      expect(rgb2nv12(rgb4k, w4k, h4k, nv124k), 0);
      swNv12.stop();

      final swFused = Stopwatch()..start();
      expect(postToNv12(rgb4k, w4k, h4k, paramsPtr, nv124k), 0);
      swFused.stop();

      // ignore: avoid_print
      print('P1_4K_GPU_BENCH: postV2_4K=${swPost.elapsedMilliseconds}ms nv12_4K=${swNv12.elapsedMilliseconds}ms fusedPostNv12_4K=${swFused.elapsedMilliseconds}ms');
    });

    // 4. Verify clean GPU release (0 refcount leaks) + post-teardown Vulkan re-initialization
    expect(await LuminaNcnnFfi.releaseGpuResourcesStatus(), 0);
    using<void>((Arena arena) {
      final rgb = arena<ffi.Uint8>(64 * 64 * 3);
      final nv12 = arena<ffi.Uint8>(64 * 64 * 3 ~/ 2);
      final paramsPtr = arena<ffi.Float>(12);
      writePostV2(paramsPtr, denoise: 0.25, sharpen: 0.25);
      expect(postToNv12(rgb, 64, 64, paramsPtr, nv12), 0);
    });
    expect(await LuminaNcnnFfi.releaseGpuResourcesStatus(), 0);
  });

  test('Optical-flow Temporal SR Stabilization + BT.709/BT.2020 10-bit P010LE & HDR10 E2E', () async {
    final gpu = await LuminaNcnnFfi.probeGpu();
    if (!gpu.nativeLibraryLoaded || !gpu.vulkanAvailable) {
      return;
    }

    final libPath = LuminaNcnnFfi.resolveNativeLibraryPath()!;
    final dylib = ffi.DynamicLibrary.open(libPath);
    final rgb2yuv = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32, ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Uint8>),
        int Function(ffi.Pointer<ffi.Uint8>, int, int, int, int, ffi.Pointer<ffi.Uint8>)>('lumina_rgb24_to_yuv');
    final postV2 = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32, ffi.Int32,
            ffi.Pointer<ffi.Float>, ffi.Pointer<ffi.Uint8>),
        int Function(ffi.Pointer<ffi.Uint8>, int, int, int,
            ffi.Pointer<ffi.Float>, ffi.Pointer<ffi.Uint8>)>('lumina_postprocess_frame_v2');
    final postToYuv = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32,
            ffi.Pointer<ffi.Float>, ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Uint8>),
        int Function(ffi.Pointer<ffi.Uint8>, int, int,
            ffi.Pointer<ffi.Float>, int, int, ffi.Pointer<ffi.Uint8>)>('lumina_postprocess_to_yuv_v2');
    final createEngine = dylib.lookupFunction<
        ffi.Pointer<ffi.Void> Function(ffi.Int32, ffi.Int32, ffi.Int32),
        ffi.Pointer<ffi.Void> Function(int, int, int)>('lumina_engine_create');
    final destroyEngine = dylib.lookupFunction<
        ffi.Void Function(ffi.Pointer<ffi.Void>),
        void Function(ffi.Pointer<ffi.Void>)>('lumina_engine_destroy');
    final loadRife = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Int32),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, int)>('lumina_load_rife');
    final tempStab = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint8>,
            ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint8>,
            ffi.Int32, ffi.Int32, ffi.Int32, ffi.Float, ffi.Pointer<ffi.Uint8>),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint8>,
            int, int, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint8>,
            int, int, int, double, ffi.Pointer<ffi.Uint8>)>('lumina_temporal_stabilize_guided');

    // 1. Bit-exact parity between fused Vulkan GPU postprocess+YUV and separate passes
    // across all 3 matrices (BT.601 / BT.709 / BT.2020) and both 8-bit NV12 & 10-bit P010LE
    using<void>((Arena arena) {
      const w = 192;
      const h = 128;
      final rgbPtr = arena<ffi.Uint8>(w * h * 3);
      final postRgb = arena<ffi.Uint8>(w * h * 3);
      final rgb = rgbPtr.asTypedList(w * h * 3);
      for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
          final i = (y * w + x) * 3;
          rgb[i] = (x * 5 + y * 3) & 255;
          rgb[i + 1] = (x * 9 + y * 7 + 50) & 255;
          rgb[i + 2] = (x * 11 + y * 2 + 120) & 255;
        }
      }
      final params = arena<ffi.Float>(12);
      final pf = params.asTypedList(12);
      final pi = params.cast<ffi.Int32>().asTypedList(12);
      pf[0] = 0.35; pf[1] = 0.40; pi[2] = 1; pi[3] = 0; pf[4] = 0.0;
      pf[5] = 1.0; pf[6] = 0.0; pf[7] = 0.25; pf[8] = 0.2; pf[9] = 0.3; pf[10] = 0.2; pi[11] = 0;
      expect(postV2(rgbPtr, w, h, 3, params, postRgb), 0);

      for (final matrix in [0, 1, 2]) {
        for (final tenBit in [0, 1]) {
          final yuvBytes = tenBit == 1 ? (w * h * 3) : (w * h * 3 ~/ 2);
          final sepYuv = arena<ffi.Uint8>(yuvBytes);
          final fusedYuv = arena<ffi.Uint8>(yuvBytes);
          expect(rgb2yuv(postRgb, w, h, matrix, tenBit, sepYuv), 0);
          expect(postToYuv(rgbPtr, w, h, params, matrix, tenBit, fusedYuv), 0);
          final a = sepYuv.asTypedList(yuvBytes);
          final b = fusedYuv.asTypedList(yuvBytes);
          int maxDiff = 0;
          for (int k = 0; k < yuvBytes; k++) {
            final d = (a[k] - b[k]).abs();
            if (d > maxDiff) maxDiff = d;
          }
          expect(maxDiff, 0, reason: 'Mismatch for matrix=$matrix tenBit=$tenBit');
        }
      }
    });

    // 2. Optical-flow Temporal SR Stabilization: shimmer reduction + occlusion anti-ghosting
    final modelsDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final sep = Platform.pathSeparator;
    final rifeParam = '$modelsDir${sep}rife-v4.26${sep}flownet.param';
    final rifeBin = '$modelsDir${sep}rife-v4.26${sep}flownet.bin';
    final eng = createEngine(gpu.gpuIndex, 256, 1);
    expect(eng, isNot(equals(ffi.nullptr)));
    try {
      using<void>((Arena arena) {
        expect(loadRife(eng, rifeParam.toNativeUtf8(allocator: arena), rifeBin.toNativeUtf8(allocator: arena), 0), 0);
        const gw = 128;
        const gh = 96;
        const hw = 256;
        const hh = 192;
        final g0Ptr = arena<ffi.Uint8>(gw * gh * 3);
        final g1Ptr = arena<ffi.Uint8>(gw * gh * 3);
        final hr0Ptr = arena<ffi.Uint8>(hw * hh * 3);
        final hr1Ptr = arena<ffi.Uint8>(hw * hh * 3);
        final dstPtr = arena<ffi.Uint8>(hw * hh * 3);
        final g0 = g0Ptr.asTypedList(gw * gh * 3);
        final g1 = g1Ptr.asTypedList(gw * gh * 3);
        final hr0 = hr0Ptr.asTypedList(hw * hh * 3);
        final hr1 = hr1Ptr.asTypedList(hw * hh * 3);

        // Static textured scene + shimmer (+10 luma pulse) in center + sudden bright occluded box in corner
        for (int y = 0; y < gh; y++) {
          for (int x = 0; x < gw; x++) {
            final i = (y * gw + x) * 3;
            final base = 100 + ((x + y) & 15) * 3;
            final corner = x >= 10 && x < 30 && y >= 10 && y < 30;
            g0[i] = base; g0[i + 1] = base; g0[i + 2] = base;
            g1[i] = corner ? 250 : base; g1[i + 1] = corner ? 20 : base; g1[i + 2] = corner ? 20 : base;
          }
        }
        for (int y = 0; y < hh; y++) {
          for (int x = 0; x < hw; x++) {
            final i = (y * hw + x) * 3;
            final base = 100 + (((x >> 1) + (y >> 1)) & 15) * 3;
            final corner = x >= 20 && x < 60 && y >= 20 && y < 60;
            hr0[i] = base; hr0[i + 1] = base; hr0[i + 2] = base;
            // Add +10 shimmer on curr_hr non-corner pixels
            hr1[i] = corner ? 250 : (base + 10);
            hr1[i + 1] = corner ? 20 : (base + 10);
            hr1[i + 2] = corner ? 20 : (base + 10);
          }
        }

        expect(tempStab(eng, g0Ptr, g1Ptr, gw, gh, hr0Ptr, hr1Ptr, hw, hh, 3, 0.45, dstPtr), 0);
        final dst = dstPtr.asTypedList(hw * hh * 3);
        // Center shimmering pixel should be pulled toward prev_hr (shimmer damped by ~35-45%)
        final midI = (96 * hw + 128) * 3;
        final rawShimmer = (hr1[midI] - hr0[midI]).abs();
        final stabShimmer = (dst[midI] - hr0[midI]).abs();
        // Sudden occluded red box at (40, 40) must NOT ghost (stay near 250, 20, 20)
        final occI = (40 * hw + 40) * 3;
        // ignore: avoid_print
        print('P1_TEMPORAL_STAB: rawShimmer=$rawShimmer stabShimmer=$stabShimmer occRGB=(${dst[occI]},${dst[occI + 1]},${dst[occI + 2]})');
        expect(stabShimmer, lessThan(rawShimmer));
        expect(dst[occI], greaterThan(240));
        expect(dst[occI + 1], lessThan(30));
      });
    } finally {
      destroyEngine(eng);
    }

    // 3. Full End-to-End 10-bit HDR10 (BT.2020 + PQ smpte2084) + Temporal SR + Fused GPU Post+P010LE
    final tmp = await Directory.systemTemp.createTemp('lumina_hdr10_temp_');
    addTearDown(() async {
      await LuminaNcnnFfi.releaseGpuResources();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final srcHdr = '${tmp.path}${sep}hdr10_src.mp4';
    final outHdr = '${tmp.path}${sep}hdr10_out.mp4';
    final gen = await Process.run('ffmpeg', [
      '-y', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=24:duration=0.5',
      '-c:v', 'libx265', '-pix_fmt', 'yuv420p10le',
      '-color_range', 'tv', '-colorspace', 'bt2020nc',
      '-color_primaries', 'bt2020', '-color_trc', 'smpte2084',
      '-x265-params', 'hdr10=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:log-level=error',
      srcHdr,
    ]);
    expect(gen.exitCode, 0, reason: 'ffmpeg HDR10 gen failed: ${gen.stderr}');

    final service = LuminaEngineService();
    final spec = await service.probeLocalFile(srcHdr);
    expect(spec.bitDepth, 10);
    expect(spec.isHdr, isTrue);
    expect(spec.effectiveColorSpace, 'bt2020nc');

    final tags = <String>{};
    final sw = Stopwatch()..start();
    final resPath = await service.processMediaTask(
      QueueTaskItem(id: 'hdr10_temp', media: spec, status: JobStatus.pending),
      const EnhancementSettings(
        preset: ContentPreset.anime,
        performancePriority: PerformancePriority.balanced,
        upscaleFactor: ScaleFactor.x2,
        interpFactor: ScaleFactor.x1,
        upscaleModelId: 'realesr-animevideov3',
        interpModelId: 'rife-v4.26',
        videoCodec: VideoCodec.h265,
        temporalStabilize: true,
        output10Bit: true,
        keepAudio: false,
        sharpenStrength: 0.25,
        denoiseStrength: 0.0,
      ),
      outHdr,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      onTelemetry: (t) {
        if (t.engineTag.isNotEmpty) tags.add(t.engineTag);
      },
      isCancelled: () => false,
    );
    sw.stop();
    await LuminaNcnnFfi.releaseGpuResources();

    final outSpec = await service.probeLocalFile(resPath);
    // ignore: avoid_print
    print('P1_HDR10_TEMPORAL_E2E: ${outSpec.width}x${outSpec.height} ${outSpec.bitDepth}bit cs=${outSpec.colorSpace} cp=${outSpec.colorPrimaries} trc=${outSpec.colorTransfer} elapsed=${sw.elapsedMilliseconds}ms tags=$tags');
    expect(outSpec.width, 640);
    expect(outSpec.height, 360);
    expect(outSpec.bitDepth, 10);
    expect(outSpec.colorSpace, 'bt2020nc');
    expect(outSpec.colorPrimaries, 'bt2020');
    expect(outSpec.colorTransfer, 'smpte2084');
    expect(tags.any((t) => t.contains('时域防闪烁')), isTrue);
    expect(tags.any((t) => t.contains('10-bit HDR')), isTrue);
  });

  test('Step 1: HSV+structural scene-cut detection resists flash/pan, catches real cuts & runs in video E2E', () async {
    const w = 320;
    const h = 180;
    Uint8List buildRichSceneA({int shiftX = 0, double gain = 1.0, int bias = 0}) {
      final buf = Uint8List(w * h * 3);
      for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
          final sx = (x + shiftX).clamp(0, w - 1);
          int r, g, b;
          if (y < 70) {
            // Sky gradient with bright sun disk on left
            final dx = sx - 80;
            final dy = y - 35;
            if (dx * dx + dy * dy < 320) {
              r = 220; g = 200; b = 120;
            } else {
              r = 45 + (sx * 40 ~/ w);
              g = 90 + (y * 50 ~/ 70);
              b = 175;
            }
          } else if (sx > 120 && sx < 210 && y > 65 && y < 145) {
            // Warm terracotta building with dark windows
            final isWin = ((sx - 128) % 24 < 12) && ((y - 75) % 24 < 14);
            r = isWin ? 30 : 185;
            g = isWin ? 40 : 95;
            b = isWin ? 60 : 55;
          } else {
            // Green hillside with textured stripes
            r = 40 + ((sx + y) % 19);
            g = 125 + ((sx * 3 + y * 2) % 35);
            b = 50;
          }
          final i = (y * w + x) * 3;
          buf[i] = (r * gain + bias).round().clamp(0, 255);
          buf[i + 1] = (g * gain + bias).round().clamp(0, 255);
          buf[i + 2] = (b * gain + bias).round().clamp(0, 255);
        }
      }
      return buf;
    }

    Uint8List buildDifferentSceneB() {
      final buf = Uint8List(w * h * 3);
      for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
          int r, g, b;
          if (x < 105) {
            // Purple/crimson dark curtain on left
            r = 140 + ((x * 5) % 40);
            g = 25;
            b = 95 + ((y * 3) % 35);
          } else if ((x - 230) * (x - 230) + (y - 110) * (y - 110) < 1800) {
            // Bright cyan circular spotlight on right-bottom
            r = 35; g = 215; b = 230;
          } else {
            // Dark charcoal diagonal lattice
            final stripe = ((x - y).abs() % 22) < 8;
            r = stripe ? 85 : 22;
            g = stripe ? 75 : 24;
            b = stripe ? 60 : 30;
          }
          final i = (y * w + x) * 3;
          buf[i] = r; buf[i + 1] = g; buf[i + 2] = b;
        }
      }
      return buf;
    }

    Uint8List buildGrayPattern(bool alt) {
      final buf = Uint8List(w * h * 3);
      for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
          final v = alt
              ? (((x ~/ 40) + (y ~/ 45)) % 2 == 0 ? 185 : 65)
              : ((y < 90) ? (x < 160 ? 60 : 190) : (x < 160 ? 190 : 60));
          final i = (y * w + x) * 3;
          buf[i] = v; buf[i + 1] = v; buf[i + 2] = v;
        }
      }
      return buf;
    }

    final sceneA = buildRichSceneA();
    final sceneAFlash = buildRichSceneA(gain: 1.35, bias: 60); // Huge L1 > 60, same scene!
    final sceneAPan = buildRichSceneA(shiftX: 28); // ~8.8% fast pan in 1 frame
    final sceneB = buildDifferentSceneB();
    final gray1 = buildGrayPattern(false);
    final gray2 = buildGrayPattern(true);

    final mSame = LuminaNcnnFfi.analyzeSceneTransitionSync(
      prevRgb: sceneA, currRgb: sceneA, width: w, height: h,
    )!;
    final mFlash = LuminaNcnnFfi.analyzeSceneTransitionSync(
      prevRgb: sceneA, currRgb: sceneAFlash, width: w, height: h,
    )!;
    final mPan = LuminaNcnnFfi.analyzeSceneTransitionSync(
      prevRgb: sceneA, currRgb: sceneAPan, width: w, height: h,
    )!;
    final mCut = LuminaNcnnFfi.analyzeSceneTransitionSync(
      prevRgb: sceneA, currRgb: sceneB, width: w, height: h,
    )!;
    final mGrayCut = LuminaNcnnFfi.analyzeSceneTransitionSync(
      prevRgb: gray1, currRgb: gray2, width: w, height: h,
    )!;

    // Tiny blinking pixel check for static pair guard
    final sceneATinyBlink = Uint8List.fromList(sceneA);
    final blinkIdx = (90 * w + 170) * 3;
    sceneATinyBlink[blinkIdx] = 255;
    sceneATinyBlink[blinkIdx + 1] = 255;
    sceneATinyBlink[blinkIdx + 2] = 255;
    final mBlink = LuminaNcnnFfi.analyzeSceneTransitionSync(
      prevRgb: sceneA, currRgb: sceneATinyBlink, width: w, height: h,
    )!;

    // ignore: avoid_print
    print('STEP1_SCENE_CUT: '
        'same(score=${mSame.combinedScore.toStringAsFixed(3)},static=${mSame.isStaticPair}) '
        'flash(l1=${mFlash.meanL1.toStringAsFixed(1)},hsv=${mFlash.hsvHistDiff.toStringAsFixed(3)},str=${mFlash.structDiff.toStringAsFixed(3)},score=${mFlash.combinedScore.toStringAsFixed(3)},cut=${mFlash.isSceneCut}) '
        'pan(l1=${mPan.meanL1.toStringAsFixed(1)},hsv=${mPan.hsvHistDiff.toStringAsFixed(3)},str=${mPan.structDiff.toStringAsFixed(3)},score=${mPan.combinedScore.toStringAsFixed(3)},cut=${mPan.isSceneCut}) '
        'cut(l1=${mCut.meanL1.toStringAsFixed(1)},hsv=${mCut.hsvHistDiff.toStringAsFixed(3)},str=${mCut.structDiff.toStringAsFixed(3)},score=${mCut.combinedScore.toStringAsFixed(3)},cut=${mCut.isSceneCut}) '
        'grayCut(l1=${mGrayCut.meanL1.toStringAsFixed(1)},str=${mGrayCut.structDiff.toStringAsFixed(3)},score=${mGrayCut.combinedScore.toStringAsFixed(3)},cut=${mGrayCut.isSceneCut}) '
        'blink(maxDelta=${mBlink.maxLocalDelta},static=${mBlink.isStaticPair})');

    expect(mSame.isSceneCut, isFalse);
    expect(mSame.isStaticPair, isTrue);
    expect(mSame.isDuplicate, isTrue);

    // Flash has massive L1 (> 55, which used to FALSE-TRIGGER old detector!) yet MUST NOT cut
    expect(mFlash.meanL1, greaterThan(50.0));
    expect(mFlash.isSceneCut, isFalse);

    // Fast pan has significant motion yet MUST NOT cut
    expect(mPan.isSceneCut, isFalse);

    // Real color+structure cut & same-palette grayscale structural cut MUST cut
    expect(mCut.isSceneCut, isTrue);
    expect(mGrayCut.isSceneCut, isTrue);

    // Tiny blinking pixel must prevent false static-pair skipping
    expect(mBlink.isSceneCut, isFalse);
    expect(mBlink.isStaticPair, isFalse);

    // 4K speed check (< 5 ms including FFI copy, core C++ < 0.2 ms)
    const w4k = 3840;
    const h4k = 2160;
    final libPath = LuminaNcnnFfi.resolveNativeLibraryPath()!;
    final dylib = ffi.DynamicLibrary.open(libPath);
    final fn = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint8>,
            ffi.Int32, ffi.Int32, ffi.Float, ffi.Pointer<ffi.Uint8>),
        int Function(ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint8>,
            int, int, double, ffi.Pointer<ffi.Uint8>)>(
      'lumina_analyze_scene_transition',
    );
    final p4a = calloc<ffi.Uint8>(w4k * h4k * 3);
    final p4b = calloc<ffi.Uint8>(w4k * h4k * 3);
    final pOut = calloc<ffi.Uint8>(64);
    try {
      final sw4k = Stopwatch()..start();
      const iters = 20;
      for (int i = 0; i < iters; i++) {
        expect(fn(p4a, p4b, w4k, h4k, 0.32, pOut), 0);
      }
      sw4k.stop();
      final avgUs = (sw4k.elapsedMicroseconds / iters).round();
      // ignore: avoid_print
      print('STEP1_SCENE_CUT_4K_PERF: ${avgUs}us/frame (3840x2160)');
      expect(avgUs, lessThan(2000));
    } finally {
      calloc.free(p4a);
      calloc.free(p4b);
      calloc.free(pOut);
    }

    // Streaming RIFE video E2E: 12 frames = [4x SceneA, 2x FlashA, 2x SceneA, 4x SceneB]
    // Must detect EXACTLY 1 real hard cut (ignoring both flash-in and flash-out)!
    final gpu = await LuminaNcnnFfi.probeGpu();
    expect(gpu.vulkanAvailable, isTrue);
    final cacheDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final sep = Platform.pathSeparator;
    final rifeDir = '$cacheDir${sep}rife-v4.26';
    final tmp = await Directory.systemTemp.createTemp('lumina_scenecut_e2e_');
    addTearDown(() async {
      await LuminaNcnnFfi.releaseGpuResources();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final rawPath = '${tmp.path}${sep}seq.rgb';
    final mp4In = '${tmp.path}${sep}seq.mp4';
    final mp4Out = '${tmp.path}${sep}seq_48fps.mp4';
    final seqFrames = <Uint8List>[
      sceneA, sceneA, sceneA, sceneA,
      sceneAFlash, sceneAFlash,
      sceneA, sceneA,
      sceneB, sceneB, sceneB, sceneB,
    ];
    final sink = File(rawPath).openWrite();
    for (final f in seqFrames) {
      sink.add(f);
    }
    await sink.close();
    final enc = await Process.run('ffmpeg', [
      '-y', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-s', '${w}x$h', '-r', '24',
      '-i', rawPath, '-c:v', 'libx264', '-crf', '10', '-pix_fmt', 'yuv420p', mp4In,
    ]);
    expect(enc.exitCode, 0, reason: 'ffmpeg encode failed: ${enc.stderr}');

    final res = await LuminaNcnnFfi.processVideoStreamWithVulkan(
      srcPath: mp4In,
      outputPath: mp4Out,
      srcWidth: w,
      srcHeight: h,
      targetScale: 1,
      interpFactor: 2,
      srcFps: 24,
      targetOutputFps: 48,
      estimatedSourceFrames: seqFrames.length,
      gpuIndex: gpu.gpuIndex,
      tileSize: gpu.recommendedTileSize,
      rifeParamPath: '$rifeDir${sep}flownet.param',
      rifeBinPath: '$rifeDir${sep}flownet.bin',
      dedupModeIndex: 0,
      sceneChangeThreshold: 0.32,
      decoderHwInitArgs: const [],
      codecArgs: const ['-c:v', 'libx264', '-crf', '20', '-preset', 'ultrafast'],
      keepAudio: false,
      denoiseStrength: 0.0,
      sharpenStrength: 0.0,
      deblockEnabled: false,
      antiAliasEnabled: false,
      enableHeterogeneousPipeline: true,
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    await LuminaNcnnFfi.releaseGpuResources();
    // ignore: avoid_print
    print('STEP1_SCENE_CUT_VIDEO_E2E: src=${res.sourceFramesProcessed} out=${res.outputFramesWritten} cuts=${res.sceneCutsDetected} elapsed=${res.elapsedMs}ms');
    expect(res.sceneCutsDetected, 1);
    expect(File(res.outputPath).lengthSync(), greaterThan(1024));
  });

  test('Step 2: Static image TTA (2x/4x/8x) & in-memory/cross-arch model weight blending on RTX 5060', () async {
    final gpu = await LuminaNcnnFfi.probeGpu();
    expect(gpu.vulkanAvailable, isTrue);
    final libPath = LuminaNcnnFfi.resolveNativeLibraryPath()!;
    final dylib = ffi.DynamicLibrary.open(libPath);
    final cacheDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final sep = Platform.pathSeparator;

    final createEngine = dylib.lookupFunction<
        ffi.Pointer<ffi.Void> Function(ffi.Int32, ffi.Int32, ffi.Int32),
        ffi.Pointer<ffi.Void> Function(int, int, int)>('lumina_engine_create');
    final destroyEngine = dylib.lookupFunction<
        ffi.Void Function(ffi.Pointer<ffi.Void>),
        void Function(ffi.Pointer<ffi.Void>)>('lumina_engine_destroy');
    final loadUpscaler = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Int32),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, int)>('lumina_load_upscaler');
    final loadBlended = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Int32,
            ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Int32, ffi.Float, ffi.Pointer<ffi.Int32>),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, int,
            ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, int, double, ffi.Pointer<ffi.Int32>)>('lumina_load_upscaler_blended');
    final setTta = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Int32),
        int Function(ffi.Pointer<ffi.Void>, int)>('lumina_set_upscaler_tta');
    final upscaleFrame = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32,
            ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, int, int, int, int,
            ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, int, int)>('lumina_upscale_frame');

    // Non-square asymmetric rich image (72x48) to catch any D4 rotation/transpose axis bugs
    const sw = 72;
    const sh = 48;
    final src = Uint8List(sw * sh * 3);
    for (int y = 0; y < sh; y++) {
      for (int x = 0; x < sw; x++) {
        final i = (y * sw + x) * 3;
        final diag = ((x * 2 + y * 3) % 16) < 6;
        final box = (x >= 10 && x < 28 && y >= 6 && y < 22);
        src[i] = box ? 230 : (diag ? 190 : 40 + (x * 2));
        src[i + 1] = box ? 65 : (diag ? 140 : 60 + (y * 3));
        src[i + 2] = box ? 35 : (diag ? 95 : 185 - x);
      }
    }

    Uint8List flipH(Uint8List img, int w, int h) {
      final out = Uint8List(img.length);
      for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
          final si = (y * w + (w - 1 - x)) * 3;
          final di = (y * w + x) * 3;
          out[di] = img[si]; out[di + 1] = img[si + 1]; out[di + 2] = img[si + 2];
        }
      }
      return out;
    }

    Uint8List rot90Cw(Uint8List img, int w, int h) {
      final outW = h;
      final outH = w;
      final out = Uint8List(img.length);
      for (int y = 0; y < outH; y++) {
        for (int x = 0; x < outW; x++) {
          final sx = y;
          final sy = h - 1 - x;
          final si = (sy * w + sx) * 3;
          final di = (y * outW + x) * 3;
          out[di] = img[si]; out[di + 1] = img[si + 1]; out[di + 2] = img[si + 2];
        }
      }
      return out;
    }

    double maeBytes(Uint8List a, Uint8List b) {
      int sum = 0;
      for (int i = 0; i < a.length; i++) {
        sum += (a[i] - b[i]).abs();
      }
      return sum / a.length;
    }

    final eng = createEngine(gpu.gpuIndex, 256, 1);
    expect(eng, isNot(ffi.nullptr));
    try {
      final remParam = '$cacheDir${sep}remacri-4x${sep}remacri-4x.param';
      final remBin = '$cacheDir${sep}remacri-4x${sep}remacri-4x.bin';
      final usParam = '$cacheDir${sep}ultrasharp-4x${sep}ultrasharp-4x.param';
      final usBin = '$cacheDir${sep}ultrasharp-4x${sep}ultrasharp-4x.bin';
      final siaxParam = '$cacheDir${sep}4x-nmkd-siax${sep}4x_NMKD-Siax_200k.param';
      final siaxBin = '$cacheDir${sep}4x-nmkd-siax${sep}4x_NMKD-Siax_200k.bin';
      final plkParam = '$cacheDir${sep}realplksr-4x${sep}realplksr-4x.param';
      final plkBin = '$cacheDir${sep}realplksr-4x${sep}realplksr-4x.bin';
      final fastParam = '$cacheDir${sep}realesr-animevideov3${sep}realesr-animevideov3-x2.param';
      final fastBin = '$cacheDir${sep}realesr-animevideov3${sep}realesr-animevideov3-x2.bin';

      Uint8List runUp(Uint8List inp, int iw, int ih, int scale) {
        return using<Uint8List>((arena) {
          final pIn = arena<ffi.Uint8>(inp.length);
          final dw = iw * scale;
          final dh = ih * scale;
          final pOut = arena<ffi.Uint8>(dw * dh * 3);
          pIn.asTypedList(inp.length).setAll(0, inp);
          expect(upscaleFrame(eng, pIn, iw, ih, 3, scale, ffi.nullptr, pOut, dw, dh), 0);
          return Uint8List.fromList(pOut.asTypedList(dw * dh * 3));
        });
      }

      // 1. TTA geometric equivariance on non-square (72x48 -> 144x96):
      //    TTA-2x(flipH(I)) == flipH(TTA-2x(I)) and TTA-8x(rot90(I)) == rot90(TTA-8x(I))!
      using<void>((arena) {
        expect(loadUpscaler(eng, fastParam.toNativeUtf8(allocator: arena), fastBin.toNativeUtf8(allocator: arena), 2), 0);
      });
      expect(setTta(eng, 2), 0);
      final tta2Orig = runUp(src, sw, sh, 2);
      final tta2Flip = runUp(flipH(src, sw, sh), sw, sh, 2);
      final tta2SymMae = maeBytes(tta2Flip, flipH(tta2Orig, sw * 2, sh * 2));

      expect(setTta(eng, 8), 0);
      final tta8Orig = runUp(src, sw, sh, 2);
      final tta8Rot = runUp(rot90Cw(src, sw, sh), sh, sw, 2);
      final tta8SymMae = maeBytes(tta8Rot, rot90Cw(tta8Orig, sw * 2, sh * 2));
      expect(setTta(eng, 0), 0);

      // 2. True In-Memory Weight-Space Blending (FP16 Remacri + FP16 UltraSharp -> mode 1!)
      using<void>((arena) {
        expect(loadUpscaler(eng, remParam.toNativeUtf8(allocator: arena), remBin.toNativeUtf8(allocator: arena), 4), 0);
      });
      final outRem = runUp(src, sw, sh, 4);
      using<void>((arena) {
        expect(loadUpscaler(eng, usParam.toNativeUtf8(allocator: arena), usBin.toNativeUtf8(allocator: arena), 4), 0);
      });
      final outUs = runUp(src, sw, sh, 4);

      final blendMode1 = using<int>((arena) {
        final mPtr = arena<ffi.Int32>();
        expect(
          loadBlended(
            eng,
            remParam.toNativeUtf8(allocator: arena), remBin.toNativeUtf8(allocator: arena), 4,
            usParam.toNativeUtf8(allocator: arena), usBin.toNativeUtf8(allocator: arena), 4,
            0.30,
            mPtr,
          ),
          0,
        );
        return mPtr.value;
      });
      final outWeightBlend = runUp(src, sw, sh, 4);
      final diffFromRem = maeBytes(outWeightBlend, outRem);
      final diffFromUs = maeBytes(outWeightBlend, outUs);

      // 3. Mixed FP16 (Remacri) + FP32 (NMKD-Siax) Weight-Space Blending -> mode 1!
      final blendModeFp16Fp32 = using<int>((arena) {
        final mPtr = arena<ffi.Int32>();
        expect(
          loadBlended(
            eng,
            remParam.toNativeUtf8(allocator: arena), remBin.toNativeUtf8(allocator: arena), 4,
            siaxParam.toNativeUtf8(allocator: arena), siaxBin.toNativeUtf8(allocator: arena), 4,
            0.50,
            mPtr,
          ),
          0,
        );
        return mPtr.value;
      });
      final outMixedPrec = runUp(src, sw, sh, 4);

      // 4. Cross-Architecture Dual-Model Blending (RealPLKSR + Remacri -> mode 2!)
      using<void>((arena) {
        expect(loadUpscaler(eng, plkParam.toNativeUtf8(allocator: arena), plkBin.toNativeUtf8(allocator: arena), 4), 0);
      });
      final outPlk = runUp(src, sw, sh, 4);
      final blendModeCross = using<int>((arena) {
        final mPtr = arena<ffi.Int32>();
        expect(
          loadBlended(
            eng,
            plkParam.toNativeUtf8(allocator: arena), plkBin.toNativeUtf8(allocator: arena), 4,
            remParam.toNativeUtf8(allocator: arena), remBin.toNativeUtf8(allocator: arena), 4,
            0.40,
            mPtr,
          ),
          0,
        );
        return mPtr.value;
      });
      final outCross = runUp(src, sw, sh, 4);
      int crossMaxErr = 0;
      for (int i = 0; i < outCross.length; i++) {
        final expected = (0.60 * outPlk[i] + 0.40 * outRem[i]).round().clamp(0, 255);
        final err = (outCross[i] - expected).abs();
        if (err > crossMaxErr) crossMaxErr = err;
      }

      // ignore: avoid_print
      print('STEP2_TTA_AND_BLEND: tta2SymMAE=${tta2SymMae.toStringAsFixed(4)} '
          'tta8RotSymMAE=${tta8SymMae.toStringAsFixed(4)} '
          'weightMode=$blendMode1(dRem=${diffFromRem.toStringAsFixed(2)},dUs=${diffFromUs.toStringAsFixed(2)}) '
          'fp16Fp32Mode=$blendModeFp16Fp32(len=${outMixedPrec.length}) '
          'crossArchMode=$blendModeCross(maxErr=$crossMaxErr)');

      expect(tta2SymMae, lessThan(0.15));
      expect(tta8SymMae, lessThan(0.25));
      expect(blendMode1, 1);
      expect(diffFromRem, greaterThan(0.3));
      expect(diffFromUs, greaterThan(0.3));
      expect(blendModeFp16Fp32, 1);
      expect(blendModeCross, 2);
      expect(crossMaxErr, lessThanOrEqualTo(1));
    } finally {
      destroyEngine(eng);
    }

    // 5. End-to-End LuminaEngineService image export with Weight Blending + TTA 4x
    final tmp = await Directory.systemTemp.createTemp('lumina_step2_e2e_');
    addTearDown(() async {
      await LuminaNcnnFfi.releaseGpuResources();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final srcPng = '${tmp.path}${sep}in.png';
    final outPng = '${tmp.path}${sep}out_blend_tta4.png';
    final gen = await Process.run('ffmpeg', [
      '-y', '-f', 'lavfi', '-i', 'testsrc2=size=64x48:duration=0.1',
      '-frames:v', '1', srcPng,
    ]);
    expect(gen.exitCode, 0);

    final service = LuminaEngineService();
    final spec = await service.probeLocalFile(srcPng);
    final tags = <String>{};
    final swE2e = Stopwatch()..start();
    final resPath = await service.processMediaTask(
      QueueTaskItem(id: 'step2_img', media: spec, status: JobStatus.pending),
      const EnhancementSettings(
        preset: ContentPreset.photo,
        upscaleFactor: ScaleFactor.x2,
        upscaleModelId: 'remacri-4x',
        blendModelId: 'ultrasharp-4x',
        blendAlpha: 0.30,
        imageTtaMode: 4,
        imageFormat: ImageFormatOut.png,
        sharpenStrength: 0.0,
        denoiseStrength: 0.0,
      ),
      outPng,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      onTelemetry: (t) {
        if (t.engineTag.isNotEmpty) tags.add(t.engineTag);
      },
      isCancelled: () => false,
    );
    swE2e.stop();
    await LuminaNcnnFfi.releaseGpuResources();

    final outSpec = await service.probeLocalFile(resPath);
    // ignore: avoid_print
    print('STEP2_SERVICE_E2E: ${outSpec.width}x${outSpec.height} elapsed=${swE2e.elapsedMilliseconds}ms tags=$tags');
    expect(outSpec.width, 128);
    expect(outSpec.height, 96);
    expect(tags.any((t) => t.contains('权重混合') && t.contains('TTA 4×')), isTrue);
  });

  test('Step 3: SCRFD 5-landmark + CodeFormer face restoration, soft feather paste-back & service E2E', () async {
    final gpu = await LuminaNcnnFfi.probeGpu();
    expect(gpu.vulkanAvailable, isTrue);
    final service = LuminaEngineService();
    final faceWeights = service.resolveFaceRestoreWeights();
    expect(
      faceWeights,
      isNotNull,
      reason: 'SCRFD + CodeFormer weights must be installed under models_cache/face-codeformer/',
    );

    final tmp = await Directory.systemTemp.createTemp('lumina_step3_face_');
    addTearDown(() async {
      await LuminaNcnnFfi.releaseGpuResources();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;

    // Fetch a real portrait sample (FeiGeChuanShu/CodeFormer-ncnn data/03.jpg, ~35KB, real scene with face + background)
    final portraitOrig = '${tmp.path}${sep}portrait_orig.jpg';
    final dl = await Process.run('curl.exe', [
      '-fL', '--connect-timeout', '15', '-o', portraitOrig,
      'https://raw.githubusercontent.com/FeiGeChuanShu/CodeFormer-ncnn/main/data/03.jpg',
    ]);
    if (dl.exitCode != 0) {
      final dl2 = await Process.run('curl.exe', [
        '-fL', '--connect-timeout', '15', '-o', portraitOrig,
        'https://ghfast.top/https://raw.githubusercontent.com/FeiGeChuanShu/CodeFormer-ncnn/main/data/03.jpg',
      ]);
      expect(dl2.exitCode, 0, reason: 'Failed to fetch portrait sample: ${dl2.stderr}');
    }
    expect(File(portraitOrig).lengthSync(), greaterThan(2048));

    // Create a blurred 320x320 portrait (embedded in a 420x420 dark frame so corners are guaranteed background)
    final portraitPng = '${tmp.path}${sep}portrait_blur.png';
    final prep = await Process.run('ffmpeg', [
      '-y', '-i', portraitOrig,
      '-vf', 'scale=320:320:force_original_aspect_ratio=decrease,gblur=sigma=2.0,pad=420:420:(ow-iw)/2:(oh-ih)/2:color=#182028',
      portraitPng,
    ]);
    expect(prep.exitCode, 0, reason: 'ffmpeg portrait prep failed: ${prep.stderr}');

    // Non-face synthetic pattern (must detect 0 faces and leave pixels untouched)
    final nonFacePng = '${tmp.path}${sep}non_face.png';
    final genNf = await Process.run('ffmpeg', [
      '-y', '-f', 'lavfi', '-i', 'testsrc2=size=256x256:duration=0.1',
      '-frames:v', '1', nonFacePng,
    ]);
    expect(genNf.exitCode, 0);

    final portraitRgba = await LuminaNcnnFfi.decodeImageToRgba(portraitPng, 420, 420);
    // Stamp synthetic varying alpha to verify RGBA alpha preservation
    for (int y = 0; y < 420; y++) {
      for (int x = 0; x < 420; x++) {
        portraitRgba[(y * 420 + x) * 4 + 3] = ((x + y) % 200) + 55;
      }
    }
    final nonFaceRgba = await LuminaNcnnFfi.decodeImageToRgba(nonFacePng, 256, 256);

    final libPath = LuminaNcnnFfi.resolveNativeLibraryPath()!;
    final dylib = ffi.DynamicLibrary.open(libPath);
    final createEngine = dylib.lookupFunction<
        ffi.Pointer<ffi.Void> Function(ffi.Int32, ffi.Int32, ffi.Int32),
        ffi.Pointer<ffi.Void> Function(int, int, int)>('lumina_engine_create');
    final destroyEngine = dylib.lookupFunction<
        ffi.Void Function(ffi.Pointer<ffi.Void>),
        void Function(ffi.Pointer<ffi.Void>)>('lumina_engine_destroy');
    final loadFace = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>,
            ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>,
            ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>)>(
      'lumina_load_face_restorer',
    );
    final restoreFaces = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32,
            ffi.Int32, ffi.Float, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Int32>),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, int, int, int, double,
            ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Int32>)>(
      'lumina_restore_faces',
    );

    final eng = createEngine(gpu.gpuIndex, 256, 1);
    expect(eng, isNot(ffi.nullptr));
    try {
      using<void>((arena) {
        final rc = loadFace(
          eng,
          faceWeights!.detParam.toNativeUtf8(allocator: arena),
          faceWeights.detBin.toNativeUtf8(allocator: arena),
          faceWeights.encParam.toNativeUtf8(allocator: arena),
          faceWeights.encBin.toNativeUtf8(allocator: arena),
          faceWeights.genParam.toNativeUtf8(allocator: arena),
          faceWeights.genBin.toNativeUtf8(allocator: arena),
        );
        expect(rc, 0);
      });

      // 1. Non-face image: 0 faces detected, exact byte-for-byte no-op
      final nfResult = using<({int faces, int maxDiff})>((arena) {
        final pSrc = arena<ffi.Uint8>(nonFaceRgba.length);
        final pDst = arena<ffi.Uint8>(nonFaceRgba.length);
        final pFaces = arena<ffi.Int32>();
        pSrc.asTypedList(nonFaceRgba.length).setAll(0, nonFaceRgba);
        expect(restoreFaces(eng, pSrc, 256, 256, 4, 0.80, pDst, pFaces), 0);
        final out = pDst.asTypedList(nonFaceRgba.length);
        int md = 0;
        for (int i = 0; i < out.length; i++) {
          final d = (out[i] - nonFaceRgba[i]).abs();
          if (d > md) md = d;
        }
        return (faces: pFaces.value, maxDiff: md);
      });
      expect(nfResult.faces, 0);
      expect(nfResult.maxDiff, 0);

      // 2. Real blurred portrait: low strength (0.35) vs high strength (0.90)
      ({Uint8List out, int faces, int elapsedMs}) runPortrait(double strength) {
        final sw = Stopwatch()..start();
        final res = using<({Uint8List out, int faces})>((arena) {
          final pSrc = arena<ffi.Uint8>(portraitRgba.length);
          final pDst = arena<ffi.Uint8>(portraitRgba.length);
          final pFaces = arena<ffi.Int32>();
          pSrc.asTypedList(portraitRgba.length).setAll(0, portraitRgba);
          expect(restoreFaces(eng, pSrc, 420, 420, 4, strength, pDst, pFaces), 0);
          return (
            out: Uint8List.fromList(pDst.asTypedList(portraitRgba.length)),
            faces: pFaces.value,
          );
        });
        sw.stop();
        return (out: res.out, faces: res.faces, elapsedMs: sw.elapsedMilliseconds);
      }

      final rLow = runPortrait(0.35);
      final rHigh = runPortrait(0.90);

      double gradEnergy(Uint8List rgba, int w, int h) {
        double sum = 0;
        int cnt = 0;
        for (int y = 60; y < h - 60; y++) {
          for (int x = 60; x < w - 60; x++) {
            final i = (y * w + x) * 4;
            final ix = (y * w + x + 1) * 4;
            final iy = ((y + 1) * w + x) * 4;
            sum += (rgba[i] - rgba[ix]).abs() + (rgba[i] - rgba[iy]).abs();
            cnt++;
          }
        }
        return sum / cnt;
      }

      double diffRgb(Uint8List a, Uint8List b) {
        double sum = 0;
        int cnt = 0;
        for (int i = 0; i < a.length; i += 4) {
          sum += (a[i] - b[i]).abs() + (a[i + 1] - b[i + 1]).abs() + (a[i + 2] - b[i + 2]).abs();
          cnt += 3;
        }
        return sum / cnt;
      }

      int maxAlphaDiff = 0;
      for (int i = 3; i < portraitRgba.length; i += 4) {
        final d = (rHigh.out[i] - portraitRgba[i]).abs();
        if (d > maxAlphaDiff) maxAlphaDiff = d;
      }
      // Corner 24x24 padding pixels must remain untouched (0 bleed)
      int cornerMaxDiff = 0;
      for (int y = 0; y < 24; y++) {
        for (int x = 0; x < 24; x++) {
          final i = (y * 420 + x) * 4;
          for (int c = 0; c < 3; c++) {
            final d = (rHigh.out[i + c] - portraitRgba[i + c]).abs();
            if (d > cornerMaxDiff) cornerMaxDiff = d;
          }
        }
      }

      final eIn = gradEnergy(portraitRgba, 420, 420);
      final eOut = gradEnergy(rHigh.out, 420, 420);
      final dLow = diffRgb(portraitRgba, rLow.out);
      final dHigh = diffRgb(portraitRgba, rHigh.out);

      // ignore: avoid_print
      print('STEP3_FACE_RESTORE: faces=${rHigh.faces} elapsed=${rHigh.elapsedMs}ms '
          'gradIn=${eIn.toStringAsFixed(2)} gradOut=${eOut.toStringAsFixed(2)} '
          'diffLow=${dLow.toStringAsFixed(2)} diffHigh=${dHigh.toStringAsFixed(2)} '
          'cornerMaxDiff=$cornerMaxDiff maxAlphaDiff=$maxAlphaDiff');

      expect(rHigh.faces, greaterThanOrEqualTo(1));
      expect(eOut, greaterThan(eIn), reason: 'CodeFormer should restore sharper facial detail');
      expect(dHigh, greaterThan(dLow), reason: 'Higher strength should blend more restored detail');
      expect(cornerMaxDiff, 0);
      expect(maxAlphaDiff, 0);
    } finally {
      destroyEngine(eng);
    }

    // 3. Full LuminaEngineService E2E: 1x face-only AND 2x SR + CodeFormer face restore
    final spec = await service.probeLocalFile(portraitPng);
    final out1x = '${tmp.path}${sep}face_1x.png';
    final out2x = '${tmp.path}${sep}face_2x.png';
    final tags = <String>{};

    final res1x = await service.processMediaTask(
      QueueTaskItem(id: 'face_1x', media: spec, status: JobStatus.pending),
      const EnhancementSettings(
        preset: ContentPreset.photo,
        upscaleFactor: ScaleFactor.x1,
        faceRestoreEnabled: true,
        faceRestoreStrength: 0.75,
        sharpenStrength: 0.0,
        denoiseStrength: 0.0,
      ),
      out1x,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      onTelemetry: (t) {
        if (t.engineTag.isNotEmpty) tags.add(t.engineTag);
      },
      isCancelled: () => false,
    );
    final spec1x = await service.probeLocalFile(res1x);
    expect(spec1x.width, 420);
    expect(spec1x.height, 420);

    final sw2x = Stopwatch()..start();
    final res2x = await service.processMediaTask(
      QueueTaskItem(id: 'face_2x', media: spec, status: JobStatus.pending),
      const EnhancementSettings(
        preset: ContentPreset.photo,
        upscaleFactor: ScaleFactor.x2,
        upscaleModelId: 'realesr-animevideov3',
        faceRestoreEnabled: true,
        faceRestoreStrength: 0.75,
        sharpenStrength: 0.0,
        denoiseStrength: 0.0,
      ),
      out2x,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      onTelemetry: (t) {
        if (t.engineTag.isNotEmpty) tags.add(t.engineTag);
      },
      isCancelled: () => false,
    );
    sw2x.stop();
    await LuminaNcnnFfi.releaseGpuResources();

    final spec2x = await service.probeLocalFile(res2x);
    // ignore: avoid_print
    print('STEP3_SERVICE_E2E: 1x=${spec1x.width}x${spec1x.height} 2x=${spec2x.width}x${spec2x.height} elapsed2x=${sw2x.elapsedMilliseconds}ms tags=$tags');
    expect(spec2x.width, 840);
    expect(spec2x.height, 840);
    expect(tags.any((t) => t.contains('人像修复 (CodeFormer)')), isTrue);
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('Portrait & Old-Photo Ceiling: scratch inpaint, tone/B&W guard, dynamic CFT w, Face TTA 2x & E2E', () async {
    final gpu = await LuminaNcnnFfi.probeGpu();
    expect(gpu.vulkanAvailable, isTrue);
    final libPath = LuminaNcnnFfi.resolveNativeLibraryPath()!;
    final dylib = ffi.DynamicLibrary.open(libPath);
    final restoreOldPhoto = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32, ffi.Int32,
            ffi.Float, ffi.Float, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Int32>),
        int Function(ffi.Pointer<ffi.Uint8>, int, int, int, double, double,
            ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Int32>)>(
      'lumina_restore_old_photo',
    );
    final createEngine = dylib.lookupFunction<
        ffi.Pointer<ffi.Void> Function(ffi.Int32, ffi.Int32, ffi.Int32),
        ffi.Pointer<ffi.Void> Function(int, int, int)>('lumina_engine_create');
    final destroyEngine = dylib.lookupFunction<
        ffi.Void Function(ffi.Pointer<ffi.Void>),
        void Function(ffi.Pointer<ffi.Void>)>('lumina_engine_destroy');
    final loadFace = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>,
            ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>,
            ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>)>(
      'lumina_load_face_restorer',
    );
    final setFaceOpts = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Float, ffi.Int32, ffi.Float),
        int Function(ffi.Pointer<ffi.Void>, double, int, double)>(
      'lumina_set_face_restore_options',
    );
    final restoreFaces = dylib.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, ffi.Int32, ffi.Int32,
            ffi.Int32, ffi.Float, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Int32>),
        int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Uint8>, int, int, int, double,
            ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Int32>)>(
      'lumina_restore_faces',
    );

    // 1. Scratch + dust inpainting accuracy & clean-region zero-damage check
    const w = 160;
    const h = 160;
    final clean = Uint8List(w * h * 4);
    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final i = (y * w + x) * 4;
        clean[i] = 95 + (x * 40 ~/ w);
        clean[i + 1] = 85 + (y * 35 ~/ h);
        clean[i + 2] = 75 + ((x + y) * 20 ~/ (w + h));
        clean[i + 3] = 200 + (x % 50);
      }
    }
    final scratched = Uint8List.fromList(clean);
    // Paint a 2px vertical white scratch (x=70..71, y=20..140) and a 2px dark crease (y=90..91, x=25..135)
    for (int y = 20; y < 140; y++) {
      for (int x = 70; x <= 71; x++) {
        final i = (y * w + x) * 4;
        scratched[i] = 248; scratched[i + 1] = 246; scratched[i + 2] = 244;
      }
    }
    for (int x = 25; x < 135; x++) {
      for (int y = 90; y <= 91; y++) {
        final i = (y * w + x) * 4;
        scratched[i] = 12; scratched[i + 1] = 14; scratched[i + 2] = 16;
      }
    }

    final scratchRes = using<({Uint8List out, int repaired})>((arena) {
      final pSrc = arena<ffi.Uint8>(scratched.length);
      final pDst = arena<ffi.Uint8>(scratched.length);
      final pRep = arena<ffi.Int32>();
      pSrc.asTypedList(scratched.length).setAll(0, scratched);
      expect(restoreOldPhoto(pSrc, w, h, 4, 0.90, 0.0, pDst, pRep), 0);
      return (out: Uint8List.fromList(pDst.asTypedList(scratched.length)), repaired: pRep.value);
    });
    double scratchErrBefore = 0, scratchErrAfter = 0;
    int scratchCnt = 0;
    for (int y = 22; y < 138; y++) {
      for (int x = 70; x <= 71; x++) {
        final i = (y * w + x) * 4;
        scratchErrBefore += (scratched[i] - clean[i]).abs();
        scratchErrAfter += (scratchRes.out[i] - clean[i]).abs();
        scratchCnt++;
      }
    }
    scratchErrBefore /= scratchCnt;
    scratchErrAfter /= scratchCnt;
    // Far unblemished corner (0..18, 0..18) must be 100% untouched + alpha untouched
    int cleanMaxDiff = 0, alphaMaxDiff = 0;
    for (int y = 0; y < 18; y++) {
      for (int x = 0; x < 18; x++) {
        final i = (y * w + x) * 4;
        for (int c = 0; c < 3; c++) {
          final d = (scratchRes.out[i + c] - clean[i + c]).abs();
          if (d > cleanMaxDiff) cleanMaxDiff = d;
        }
      }
    }
    for (int i = 3; i < clean.length; i += 4) {
      final d = (scratchRes.out[i] - clean[i]).abs();
      if (d > alphaMaxDiff) alphaMaxDiff = d;
    }

    // 2. Yellowed color recovery + strict B&W monochrome guard
    final yellowed = Uint8List(w * h * 3);
    final fadedBw = Uint8List(w * h * 3);
    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final base = 60 + ((x + y) * 110 ~/ (w + h)); // faded [60..170]
        final i = (y * w + x) * 3;
        yellowed[i] = (base + 38).clamp(0, 255);     // warm yellow cast: high R
        yellowed[i + 1] = (base + 22).clamp(0, 255); // medium G
        yellowed[i + 2] = (base - 24).clamp(0, 255); // faded B
        fadedBw[i] = base; fadedBw[i + 1] = base; fadedBw[i + 2] = base;
      }
    }
    final yellowFixed = using<Uint8List>((arena) {
      final pS = arena<ffi.Uint8>(yellowed.length);
      final pD = arena<ffi.Uint8>(yellowed.length);
      pS.asTypedList(yellowed.length).setAll(0, yellowed);
      expect(restoreOldPhoto(pS, w, h, 3, 0.0, 0.85, pD, ffi.nullptr), 0);
      return Uint8List.fromList(pD.asTypedList(yellowed.length));
    });
    final bwFixed = using<Uint8List>((arena) {
      final pS = arena<ffi.Uint8>(fadedBw.length);
      final pD = arena<ffi.Uint8>(fadedBw.length);
      pS.asTypedList(fadedBw.length).setAll(0, fadedBw);
      expect(restoreOldPhoto(pS, w, h, 3, 0.0, 0.85, pD, ffi.nullptr), 0);
      return Uint8List.fromList(pD.asTypedList(fadedBw.length));
    });
    double meanCh(Uint8List rgb, int c) {
      int s = 0;
      for (int i = c; i < rgb.length; i += 3) {
        s += rgb[i];
      }
      return s / (rgb.length / 3);
    }
    final castBefore = (meanCh(yellowed, 0) - meanCh(yellowed, 2)).abs();
    final castAfter = (meanCh(yellowFixed, 0) - meanCh(yellowFixed, 2)).abs();
    int bwMaxTint = 0, bwMin = 255, bwMax = 0;
    for (int i = 0; i < bwFixed.length; i += 3) {
      final r = bwFixed[i], g = bwFixed[i + 1], b = bwFixed[i + 2];
      final tint = ((r - g).abs() > (r - b).abs() ? (r - g).abs() : (r - b).abs());
      if (tint > bwMaxTint) bwMaxTint = tint;
      if (r < bwMin) bwMin = r;
      if (r > bwMax) bwMax = r;
    }

    // ignore: avoid_print
    print('OLD_PHOTO_CEILING: repaired=${scratchRes.repaired} '
        'scratchErr=${scratchErrBefore.toStringAsFixed(1)}->${scratchErrAfter.toStringAsFixed(1)} '
        'cleanMaxDiff=$cleanMaxDiff alphaMaxDiff=$alphaMaxDiff '
        'yellowCast=${castBefore.toStringAsFixed(1)}->${castAfter.toStringAsFixed(1)} '
        'bwRange=[$bwMin..$bwMax] bwMaxTint=$bwMaxTint');

    expect(scratchRes.repaired, greaterThan(150));
    expect(scratchErrAfter, lessThan(scratchErrBefore * 0.25));
    expect(cleanMaxDiff, 0);
    expect(alphaMaxDiff, 0);
    expect(castAfter, lessThan(castBefore * 0.5));
    expect(bwMaxTint, 0, reason: 'Monochrome B&W photos must NEVER receive false color tint');
    expect(bwMax - bwMin, greaterThan(160));

    // 3. True Dynamic CodeFormer Neural CFT `w` (w=0.20 vs w=0.85) + Face TTA 2x + Full E2E
    final service = LuminaEngineService();
    final faceWeights = service.resolveFaceRestoreWeights()!;
    final tmp = await Directory.systemTemp.createTemp('lumina_portrait_ceiling_');
    addTearDown(() async {
      await LuminaNcnnFfi.releaseGpuResources();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;
    final portraitOrig = '${tmp.path}${sep}p.jpg';
    final dl = await Process.run('curl.exe', [
      '-fL', '--connect-timeout', '15', '-o', portraitOrig,
      'https://raw.githubusercontent.com/FeiGeChuanShu/CodeFormer-ncnn/main/data/03.jpg',
    ]);
    if (dl.exitCode != 0) {
      final dl2 = await Process.run('curl.exe', [
        '-fL', '--connect-timeout', '15', '-o', portraitOrig,
        'https://ghfast.top/https://raw.githubusercontent.com/FeiGeChuanShu/CodeFormer-ncnn/main/data/03.jpg',
      ]);
      expect(dl2.exitCode, 0);
    }
    final portraitPng = '${tmp.path}${sep}vintage_portrait.png';
    // Simulate blurred + yellowed vintage portrait with a white scratch across background
    final prep = await Process.run('ffmpeg', [
      '-y', '-i', portraitOrig,
      '-vf', 'scale=300:300:force_original_aspect_ratio=decrease,gblur=sigma=2.2,colorbalance=rs=0.18:gs=0.08:bs=-0.18,drawbox=x=30:y=20:w=2:h=220:color=white:t=fill',
      portraitPng,
    ]);
    expect(prep.exitCode, 0);
    final spec = await service.probeLocalFile(portraitPng);
    final pRgba = await LuminaNcnnFfi.decodeImageToRgba(portraitPng, spec.width, spec.height);

    final eng = createEngine(gpu.gpuIndex, 256, 1);
    expect(eng, isNot(ffi.nullptr));
    try {
      using<void>((arena) {
        expect(
          loadFace(
            eng,
            faceWeights.detParam.toNativeUtf8(allocator: arena),
            faceWeights.detBin.toNativeUtf8(allocator: arena),
            faceWeights.encParam.toNativeUtf8(allocator: arena),
            faceWeights.encBin.toNativeUtf8(allocator: arena),
            faceWeights.genParam.toNativeUtf8(allocator: arena),
            faceWeights.genBin.toNativeUtf8(allocator: arena),
          ),
          0,
        );
      });

      Uint8List runWithOpts(double wFidelity, int tta, double grain) {
        expect(setFaceOpts(eng, wFidelity, tta, grain), 0);
        return using<Uint8List>((arena) {
          final pS = arena<ffi.Uint8>(pRgba.length);
          final pD = arena<ffi.Uint8>(pRgba.length);
          final pF = arena<ffi.Int32>();
          pS.asTypedList(pRgba.length).setAll(0, pRgba);
          expect(restoreFaces(eng, pS, spec.width, spec.height, 4, 1.0, pD, pF), 0);
          expect(pF.value, greaterThanOrEqualTo(1));
          return Uint8List.fromList(pD.asTypedList(pRgba.length));
        });
      }

      final outW20 = runWithOpts(0.20, 0, 0.0);
      final outW85 = runWithOpts(0.85, 0, 0.0);
      final outTta = runWithOpts(0.50, 1, 0.40);

      double maeRgb(Uint8List a, Uint8List b) {
        double s = 0;
        int n = 0;
        for (int i = 0; i < a.length; i += 4) {
          s += (a[i] - b[i]).abs() + (a[i + 1] - b[i + 1]).abs() + (a[i + 2] - b[i + 2]).abs();
          n += 3;
        }
        return s / n;
      }

      final cftDiff = maeRgb(outW20, outW85);
      final ttaDiffFromSrc = maeRgb(outTta, pRgba);
      // ignore: avoid_print
      print('CODEFORMER_CEILING: cftW20_vs_W85_MAE=${cftDiff.toStringAsFixed(3)} tta2x_vs_src_MAE=${ttaDiffFromSrc.toStringAsFixed(3)}');
      // Dynamic neural CFT w patching MUST produce measurably distinct generator output!
      expect(cftDiff, greaterThan(0.15));
      expect(ttaDiffFromSrc, greaterThan(0.20));
    } finally {
      destroyEngine(eng);
    }

    // 4. Full End-to-End Service: Old-Photo Pre-Clean -> 2x SR -> CodeFormer w=0.45 + Face TTA 2x
    final outE2e = '${tmp.path}${sep}vintage_restored_2x.png';
    final tags = <String>{};
    final resPath = await service.processMediaTask(
      QueueTaskItem(id: 'vintage_e2e', media: spec, status: JobStatus.pending),
      const EnhancementSettings(
        preset: ContentPreset.photo,
        upscaleFactor: ScaleFactor.x2,
        upscaleModelId: 'realesr-animevideov3',
        oldPhotoRestoreEnabled: true,
        oldPhotoScratchStrength: 0.80,
        oldPhotoToneStrength: 0.65,
        faceRestoreEnabled: true,
        faceRestoreStrength: 0.80,
        faceFidelityW: 0.45,
        faceTtaEnabled: true,
        faceGrainMatch: 0.35,
        sharpenStrength: 0.0,
        denoiseStrength: 0.0,
      ),
      outE2e,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      onTelemetry: (t) {
        if (t.engineTag.isNotEmpty) tags.add(t.engineTag);
      },
      isCancelled: () => false,
    );
    await LuminaNcnnFfi.releaseGpuResources();

    final outSpec = await service.probeLocalFile(resPath);
    // ignore: avoid_print
    print('PORTRAIT_OLD_PHOTO_E2E: ${outSpec.width}x${outSpec.height} tags=$tags');
    expect(outSpec.width, spec.width * 2);
    expect(outSpec.height, spec.height * 2);
    expect(tags.any((t) => t.contains('老照片修复') && t.contains('五官TTA')), isTrue);
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('P2 Item 10: 5-point video semantic profiling + GOP chunked resumable crash-recovery E2E', () async {
    // 1. Unit verify SemanticVisionService.aggregate outlier resistance (4 photo + 1 anime outlier)
    final photoFrame = SemanticVisionResult(
      bestClass: 'real_landscape',
      bestClassProb: 0.88,
      animeProb: 0.04,
      animeLogit: -3.18,
      classProbs: const {'real_landscape': 0.88, 'real_portrait': 0.08, 'anime_cel': 0.04},
      maxPhotoSim: 0.31,
      maxAnimeSim: 0.14,
    );
    final outlierAnimeFrame = SemanticVisionResult(
      bestClass: 'anime_cel',
      bestClassProb: 0.92,
      animeProb: 0.95,
      animeLogit: 2.94,
      classProbs: const {'anime_cel': 0.95, 'real_landscape': 0.05},
      maxPhotoSim: 0.12,
      maxAnimeSim: 0.33,
    );
    final agg = SemanticVisionResult.aggregate([
      outlierAnimeFrame,
      photoFrame,
      photoFrame,
      photoFrame,
      photoFrame,
    ]);
    expect(agg, isNotNull);
    expect(agg!.sampledFrames, 5);
    expect(agg.bestClass, 'real_landscape');
    expect(agg.animeProb, lessThan(0.30));
    expect(agg.animeLogit, lessThan(-1.0));

    final tmp = await Directory.systemTemp.createTemp('lumina_p2_gop_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;
    final service = LuminaEngineService();
    final gpu = await LuminaNcnnFfi.probeGpu();
    if (!gpu.nativeLibraryLoaded) {
      // ignore: avoid_print
      print('SKIP: native lumina_ncnn.dll not loaded');
      return;
    }

    // 2. Generate 6s 24fps H.264 MP4 with B-frames (-bf 2), 2s GOP (-g 48 = 3 GOPs, 144 frames)
    //    and continuous 440Hz AAC audio track. Opening 0.7s is pure black title card to verify
    //    5-point semantic profiling skips black frames and aggregates across the rest!
    final srcVideo = '${tmp.path}${sep}long_gop_test.mp4';
    final genRes = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i', 'color=c=black:s=160x120:r=24:d=0.7',
      '-f', 'lavfi', '-i', 'testsrc2=s=160x120:r=24:d=5.3',
      '-f', 'lavfi', '-i', 'sine=frequency=440:duration=6.0',
      '-filter_complex', '[0:v][1:v]concat=n=2:v=1:a=0[v]',
      '-map', '[v]', '-map', '2:a',
      '-c:v', 'libx264', '-g', '48', '-keyint_min', '48', '-sc_threshold', '0',
      '-bf', '2', '-pix_fmt', 'yuv420p',
      '-c:a', 'aac', '-b:a', '128k',
      srcVideo,
    ]);
    expect(genRes.exitCode, 0, reason: 'ffmpeg src video failed: ${genRes.stderr}');

    final srcSpec = await service.probeLocalFile(srcVideo);
    expect(srcSpec.kind, MediaKind.video);
    expect(srcSpec.width, 160);
    expect(srcSpec.height, 120);

    // 2a. Verify estimateSingle flips PipelineMode at >120s threshold
    final shortEst = service.estimateSingle(
      srcSpec,
      const EnhancementSettings(chunkedResumeEnabled: true),
    );
    expect(shortEst.pipelineMode, PipelineMode.zeroTempStreaming);
    final longSpec = MediaSpec(
      path: srcSpec.path,
      fileName: 'long_4min_test.mp4',
      kind: MediaKind.video,
      width: 1920,
      height: 1080,
      megapixels: (1920 * 1080) / 1e6,
      fileSizeBytes: 250 * 1024 * 1024,
      containerFormat: 'mp4',
      durationSecs: 240.0,
      fps: 24.0,
      frameCount: 5760,
    );
    final longEst = service.estimateSingle(
      longSpec,
      const EnhancementSettings(chunkedResumeEnabled: true),
    );
    expect(longEst.pipelineMode, PipelineMode.chunkedResumable);

    // 2b. Verify 5-point video semantic profiling on real 6s video (with black 0.7s intro)
    final catalog = await service.loadModelManifest();
    final rec = await SmartRecommenderService.recommendFor(
      media: srcSpec,
      catalog: catalog,
      priority: PerformancePriority.balanced,
      scale: ScaleFactor.x2,
    );
    // ignore: avoid_print
    print(
      'MULTI_POINT_VIDEO_SEM: scene=${rec.sceneLabel} samples=${rec.semanticSampleCount} '
      'preset=${rec.recommendedPreset.name}',
    );
    if (SemanticVisionService.resolveModelDir() != null) {
      // 10% (0.6s) is inside the 0.7s black intro and skipped -> 30/50/70/90% = 4 valid frames!
      expect(rec.semanticSampleCount, greaterThanOrEqualTo(3));
    }

    // 3. Verify GOP keyframe planning (exact source frame count -> 3 keyframe-aligned chunks)
    final srcCountProbe = await Process.run('ffprobe', [
      '-v', 'error',
      '-select_streams', 'v:0',
      '-count_packets',
      '-show_entries', 'stream=nb_read_packets',
      '-of', 'csv=p=0',
      srcVideo,
    ]);
    final exactSrcFrames = int.parse(srcCountProbe.stdout.toString().trim());
    final gopPlan = await VideoChunkResumeService.planGopChunks(
      srcPath: srcVideo,
      durationSecs: srcSpec.durationSecs ?? 6.0,
      srcFps: srcSpec.fps ?? 24.0,
      chunkDurationSecs: 2,
    );
    expect(gopPlan, isNotNull);
    expect(gopPlan!.alignedToKeyframes, isTrue);
    expect(gopPlan.chunks.length, 3);
    expect(gopPlan.totalSourceFrames, exactSrcFrames);
    expect(
      gopPlan.chunks.fold<int>(0, (s, c) => s + c.expectedFrames),
      exactSrcFrames,
    );

    // 4. Full RTX 5060 Crash/Cancel -> Resume -> Lossless Concat E2E (2x Vulkan SR + 2x RIFE)
    final outVideo = '${tmp.path}${sep}resumed_2x_48fps.mp4';
    final settings = const EnhancementSettings(
      preset: ContentPreset.photo,
      upscaleFactor: ScaleFactor.x2,
      upscaleModelId: 'realesr-animevideov3',
      interpFactor: ScaleFactor.x2,
      interpModelId: 'rife-v4.26',
      chunkedResumeEnabled: true,
      chunkDurationSec: 2,
      keepAudio: true,
      videoCodec: VideoCodec.h264,
      videoCrf: 20,
      sharpenStrength: 0.0,
      denoiseStrength: 0.0,
    );

    // Attempt 1: Cancel right after Chunk 0 finishes (simulating crash / user stop mid-job)
    bool simulateCrash = false;
    final attempt1Stages = <String>[];
    Object? attempt1Err;
    try {
      await service.processMediaTask(
        QueueTaskItem(id: 'gop_attempt_1', media: srcSpec, status: JobStatus.pending),
        settings,
        outVideo,
        gpuInfo: gpu,
        chunkThresholdSecsOverride: 3.0,
        onProgress: (_, _) {},
        onTelemetry: (t) {
          if (t.stage.isNotEmpty) attempt1Stages.add(t.stage);
          if (t.completedChunks >= 1) {
            simulateCrash = true;
          }
        },
        isCancelled: () => simulateCrash,
      );
    } catch (e) {
      attempt1Err = e;
    }
    expect(attempt1Err, isNotNull, reason: 'Attempt 1 must abort cleanly on simulated crash');
    expect(await File(outVideo).exists(), isFalse, reason: 'Incomplete job must never publish output');

    // Verify persistent checkpoint + chunk_0000.mp4 survived on disk
    final srcStat = await File(srcVideo).stat();
    final jobHash = VideoChunkResumeService.computeJobHash(
      srcPath: srcVideo,
      srcSizeBytes: srcStat.size,
      srcMtimeMs: srcStat.modified.millisecondsSinceEpoch,
      outputPath: outVideo,
      settings: settings,
      chunkDurationSec: 2,
    );
    final jobDir = VideoChunkResumeService.resolveJobDir(outVideo, jobHash);
    final savedCp = await VideoChunkResumeService.loadVerifiedCheckpoint(
      jobDir: jobDir,
      expectedJobHash: jobHash,
      expectedSrcSize: srcStat.size,
      expectedSrcMtimeMs: srcStat.modified.millisecondsSinceEpoch,
      expectedTotalChunks: 3,
    );
    expect(savedCp, isNotNull);
    expect(savedCp!.completed.containsKey(0), isTrue);
    expect(savedCp.completed.length, lessThan(3));
    // ignore: avoid_print
    print(
      'GOP_CRASH_CHECKPOINT: savedCompleted=${savedCp.completed.keys.toList()} '
      'chunk0Bytes=${savedCp.completed[0]!.fileBytes}',
    );

    // Attempt 2: Resume exact same task — must skip Chunk 0 and complete + concat cleanly!
    final attempt2Stages = <String>[];
    final attempt2Tags = <String>{};
    int maxCompletedChunks = 0;
    final finalPath = await service.processMediaTask(
      QueueTaskItem(id: 'gop_attempt_2', media: srcSpec, status: JobStatus.pending),
      settings,
      outVideo,
      gpuInfo: gpu,
      chunkThresholdSecsOverride: 3.0,
      onProgress: (_, _) {},
      onTelemetry: (t) {
        if (t.stage.isNotEmpty) attempt2Stages.add(t.stage);
        if (t.engineTag.isNotEmpty) attempt2Tags.add(t.engineTag);
        if (t.completedChunks > maxCompletedChunks) {
          maxCompletedChunks = t.completedChunks;
        }
      },
      isCancelled: () => false,
    );
    await LuminaNcnnFfi.releaseGpuResources();

    expect(await File(finalPath).exists(), isTrue);
    expect(await jobDir.exists(), isFalse, reason: 'Resume checkpoint dir must be cleaned up on completion');
    expect(
      attempt2Stages.any((s) => s.contains('已复用断点分片 1/3')),
      isTrue,
      reason: 'Expected resume skip log for Chunk 1/3; stages=$attempt2Stages',
    );
    expect(
      attempt2Tags.any((t) => t.contains('GOP分片续传') && t.contains('续传命中')),
      isTrue,
      reason: 'Expected resume hit telemetry tag; tags=$attempt2Tags',
    );
    expect(maxCompletedChunks, 3);

    // Verify exact final resolution, fps, total frame count (144 * 2 = 288!), and audio stream!
    final outProbe = await service.probeLocalFile(finalPath);
    final countProbe = await Process.run('ffprobe', [
      '-v', 'error',
      '-select_streams', 'v:0',
      '-count_packets',
      '-show_entries', 'stream=nb_read_packets',
      '-of', 'csv=p=0',
      finalPath,
    ]);
    final outFrames = int.tryParse(countProbe.stdout.toString().trim()) ?? 0;
    // ignore: avoid_print
    print(
      'GOP_RESUME_E2E: ${outProbe.width}x${outProbe.height} '
      'fps=${outProbe.fps?.toStringAsFixed(1)} frames=$outFrames '
      'audio=${outProbe.audioCodec} tags=$attempt2Tags',
    );
    expect(outProbe.width, 320);
    expect(outProbe.height, 240);
    expect(outProbe.fps ?? 0, closeTo(48.0, 0.5));
    expect(outFrames, exactSrcFrames * 2);
    expect(outProbe.audioCodec, isNotNull);
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('P3-1: Optional ONNX Runtime GPU backend (DirectML/CUDA) SwinIR-M 4x Transformer E2E', () async {
    final service = LuminaEngineService();
    final gpu = await LuminaNcnnFfi.probeGpu();
    final ort = await LuminaNcnnFfi.probeOrtBackend();
    // ignore: avoid_print
    print(
      'P3_1_ORT_PROBE: avail=${ort.runtimeAvailable} ver=${ort.version} '
      'provider=${ort.providerName} gpuAccel=${ort.gpuAccelerated}',
    );
    expect(ort.runtimeAvailable, isTrue, reason: 'Expected optional ORT runtime in models_cache/.runtimes/onnxruntime');
    expect(ort.gpuAccelerated, isTrue, reason: 'Expected DirectML or CUDA GPU execution provider');

    final swinWeights = service.resolveUpscalerWeights('swinir-m-4x-onnx', 4);
    expect(swinWeights, isNotNull);
    expect(swinWeights!.isOnnx, isTrue);

    final tmp = await Directory.systemTemp.createTemp('lumina_p3_ort_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;
    final srcPng = '${tmp.path}${sep}swinir_in.png';
    // Non-multiple-of-16 size (100x76) tests Transformer reflect-padding + feathered tiling!
    final gen = await Process.run('ffmpeg', [
      '-y', '-v', 'error', '-f', 'lavfi',
      '-i', 'testsrc2=s=100x76:d=0.1',
      '-frames:v', '1', srcPng,
    ]);
    expect(gen.exitCode, 0);
    final srcSpec = await service.probeLocalFile(srcPng);

    // 1. Full LuminaEngineService E2E with SwinIR-M 4x Transformer + TTA 2x
    final out4x = '${tmp.path}${sep}swinir_4x_tta2.png';
    final tags = <String>{};
    final resPath = await service.processMediaTask(
      QueueTaskItem(id: 'ort_swinir_e2e', media: srcSpec, status: JobStatus.pending),
      const EnhancementSettings(
        preset: ContentPreset.photo,
        upscaleFactor: ScaleFactor.x4,
        upscaleModelId: 'swinir-m-4x-onnx',
        imageTtaMode: 2,
        sharpenStrength: 0.15,
        denoiseStrength: 0.0,
      ),
      out4x,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      onTelemetry: (t) {
        if (t.engineTag.isNotEmpty) tags.add(t.engineTag);
      },
      isCancelled: () => false,
    );
    final outSpec = await service.probeLocalFile(resPath);
    // ignore: avoid_print
    print('P3_1_SWINIR_E2E: ${outSpec.width}x${outSpec.height} tags=$tags');
    expect(outSpec.width, 400);
    expect(outSpec.height, 304);
    expect(tags.any((t) => t.contains('ONNX DirectML') || t.contains('ONNX CUDA')), isTrue);
    expect(tags.any((t) => t.contains('TTA 2×')), isTrue);

    // 2. WarmImageGpuSession batch reuse with SwinIR-M 4x ONNX -> 2x exact Lanczos3 downscale
    final warm = await WarmImageGpuSession.start();
    try {
      final rawIn = Uint8List(srcSpec.width * srcSpec.height * 4);
      for (int i = 0; i < rawIn.length; i += 4) {
        rawIn[i] = 110;
        rawIn[i + 1] = 140;
        rawIn[i + 2] = 170;
        rawIn[i + 3] = 255;
      }
      final swWarm = Stopwatch()..start();
      final outBytes = await warm.upscaleRgba(
        rawSrc: rawIn,
        srcWidth: srcSpec.width,
        srcHeight: srcSpec.height,
        targetScale: 2,
        paramPath: swinWeights.paramPath,
        binPath: swinWeights.binPath,
        nativeModelScale: swinWeights.nativeScale,
        gpuIndex: gpu.gpuIndex,
        tileSize: 128,
      );
      swWarm.stop();
      // ignore: avoid_print
      print('P3_1_SWINIR_WARM_2X: bytes=${outBytes.length} ${swWarm.elapsedMilliseconds}ms');
      expect(outBytes.length, 200 * 152 * 4);
      expect(outBytes[3], 255);
    } finally {
      await warm.close();
    }
    await LuminaNcnnFfi.releaseGpuResources();
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('P3-2: Native C++ libav zero-pipe HW decode/encode + Vulkan SR + RIFE + 10-bit HEVC E2E', () async {
    final service = LuminaEngineService();
    final gpu = await LuminaNcnnFfi.probeGpu();
    final libav = await LuminaNcnnFfi.probeLibavBackend();
    // ignore: avoid_print
    print(
      'P3_2_LIBAV_PROBE: avail=${libav.runtimeAvailable} ver=${libav.version} '
      'cuda=${libav.hasCudaHwaccel} d3d11=${libav.hasD3d11vaHwaccel} '
      'nvenc=(h264=${libav.hasNvencH264},hevc=${libav.hasNvencHevc},av1=${libav.hasNvencAv1})',
    );
    expect(libav.runtimeAvailable, isTrue);
    expect(libav.hasCudaHwaccel || libav.hasD3d11vaHwaccel, isTrue);
    expect(libav.hasNvencHevc, isTrue);

    final tmp = await Directory.systemTemp.createTemp('lumina_p3_libav_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;
    final srcMp4 = '${tmp.path}${sep}zero_pipe_in.mp4';
    final gen = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i', 'testsrc2=s=240x160:r=24:d=2.0',
      '-f', 'lavfi', '-i', 'sine=frequency=440:duration=2.0',
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
      '-c:a', 'aac', '-b:a', '128k',
      srcMp4,
    ]);
    expect(gen.exitCode, 0);
    final srcSpec = await service.probeLocalFile(srcMp4);

    // 1. Full LuminaEngineService E2E: auto-selects P3-2 Native libav Zero-Pipe!
    final outMp4 = '${tmp.path}${sep}zero_pipe_out_10bit.mp4';
    final tags = <String>{};
    final resPath = await service.processMediaTask(
      QueueTaskItem(id: 'p3_libav_e2e', media: srcSpec, status: JobStatus.pending),
      const EnhancementSettings(
        preset: ContentPreset.photo,
        upscaleFactor: ScaleFactor.x2,
        upscaleModelId: 'realesr-animevideov3',
        interpFactor: ScaleFactor.x2,
        interpModelId: 'rife-v4.26',
        temporalStabilize: true,
        output10Bit: true,
        videoCodec: VideoCodec.h265,
        videoCrf: 18,
        keepAudio: true,
        chunkedResumeEnabled: false,
        sharpenStrength: 0.15,
        denoiseStrength: 0.0,
      ),
      outMp4,
      gpuInfo: gpu,
      onProgress: (_, _) {},
      onTelemetry: (t) {
        if (t.engineTag.isNotEmpty) tags.add(t.engineTag);
      },
      isCancelled: () => false,
    );

    final outSpec = await service.probeLocalFile(resPath);
    final fpProbe = await Process.run('ffprobe', [
      '-v', 'error', '-select_streams', 'v:0',
      '-show_entries', 'stream=codec_name,pix_fmt,color_space,nb_frames',
      '-of', 'compact=p=0', resPath,
    ]);
    final vInfo = fpProbe.stdout.toString().trim();
    // ignore: avoid_print
    print('P3_2_LIBAV_E2E: ${outSpec.width}x${outSpec.height} fps=${outSpec.fps} audio=${outSpec.audioCodec} [$vInfo] tags=$tags');
    expect(tags.any((t) => t.contains('原生libav零管道')), isTrue);
    expect(outSpec.width, 480);
    expect(outSpec.height, 320);
    expect(outSpec.fps ?? 0, closeTo(48.0, 0.5));
    expect(outSpec.audioCodec, 'aac');
    expect(vInfo, contains('codec_name=hevc'));
    expect(vInfo, contains('yuv420p10le'));
    expect(vInfo, contains('nb_frames=96'));

    // 2. Lock-free C cancellation mid-stream must abort cleanly with zero published file
    final cancelOut = '${tmp.path}${sep}zero_pipe_cancelled.mp4';
    bool cancelNow = false;
    Object? cancelErr;
    try {
      await LuminaNcnnFfi.processVideoNativeLibav(
        srcPath: srcMp4,
        outputPath: cancelOut,
        targetScale: 2,
        srcFps: 24.0,
        targetOutputFps: 48.0,
        codecId: 1,
        crf: 18,
        gpuIndex: gpu.gpuIndex,
        tileSize: 256,
        upscaleParamPath: service.resolveUpscalerWeights('realesr-animevideov3', 2)?.paramPath,
        upscaleBinPath: service.resolveUpscalerWeights('realesr-animevideov3', 2)?.binPath,
        nativeModelScale: 2,
        rifeParamPath: service.resolveRifeWeights('rife-v4.26')?.paramPath,
        rifeBinPath: service.resolveRifeWeights('rife-v4.26')?.binPath,
        onProgress: (p, _) {
          if (p > 0.05) cancelNow = true;
        },
        isCancelled: () => cancelNow,
      );
    } catch (e) {
      cancelErr = e;
    }
    expect(cancelErr, isNotNull);
    expect(await File(cancelOut).exists(), isFalse);

    await LuminaNcnnFfi.releaseGpuResources();
  }, timeout: const Timeout(Duration(seconds: 90)));
}
