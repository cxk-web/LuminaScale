import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_scale/core/ffi/lumina_ncnn_ffi.dart';
import 'package:lumina_scale/core/models/media_models.dart';
import 'package:lumina_scale/core/services/lumina_service.dart';

void main() {
  test('Texture retention, native crop, rate, audio and motion pipelines', () async {
    final service = LuminaEngineService();
    final gpu = await LuminaNcnnFfi.probeGpu();
    if (!gpu.vulkanAvailable || !gpu.nativeLibraryLoaded || !Platform.isWindows) {
      markTestSkipped('Requires Windows Vulkan and installed ncnn weights');
      return;
    }
    final dir = Directory.systemTemp.createTempSync('detail_test_');
    addTearDown(() async {
      service.prunePreviews([]);
      await LuminaNcnnFfi.releaseGpuResources();
      await dir.delete(recursive: true);
    });
    final root = dir.path;
    Future<void> make(List<String> args) async {
      final p = await Process.run('ffmpeg', ['-v', 'error', ...args]);
      expect(p.exitCode, 0, reason: p.stderr.toString());
    }

    const id = 'upscayl-lite-4x';
    const pure = DetailTuning(ai: 1, texture: 0);
    const tuned = DetailTuning(
      clarity: .24,
      unsharp: .18,
      detail: .35,
      edge: .3,
    );
    const cfg = EnhancementSettings(upscaleModelId: id, sharpenStrength: 0);
    final photo = '$root/source.png';
    await make([
      '-f',
      'lavfi',
      '-i',
      'nullsrc=s=640x384,geq=lum=125+8*sin(X*1.7)*sin(Y*1.4)+3*sin(X*.2)+10*cos(Y*.3):cb=128:cr=128',
      '-frames:v',
      '1',
      photo,
    ]);
    final media = await service.probeLocalFile(photo);
    final task = QueueTaskItem(
      id: 'test',
      media: media,
      status: JobStatus.pending,
    );
    final before = await LuminaNcnnFfi.decodeImageToRgba(photo, 640, 384);
    final session = await WarmImageGpuSession.start();
    Future<Uint8List> run(DetailTuning t) async =>
        (await service.runWarmImageGpuStage(
          session: session,
          task: task,
          settings: cfg.copyWith(tuning: t),
          gpuInfo: gpu,
          prefetchedRgba: Future.value(before),
          isCancelled: () => false,
        )).rgba;
    double mae(Uint8List data) {
      double err = 0;
      for (int y = 4; y < 380; y++) {
        for (int x = 4; x < 636; x++) {
          final i = (y * 2 * 1280 + x * 2) * 4;
          final avg =
              (data[i] + data[i + 4] + data[i + 5120] + data[i + 5124]) * .25;
          err += (avg - before[(y * 640 + x) * 4]).abs();
        }
      }
      return err / (376 * 632);
    }

    late Uint8List kept;
    try {
      await run(pure);
      final old = [], next = [];
      double a = 0, b = 0;
      for (int i = 0; i < 6; i++) {
        for (final on in [i.isEven, !i.isEven]) {
          final clock = Stopwatch()..start();
          final output = await run(on ? cfg.tuning : pure);
          (on ? next : old).add(clock.elapsedMilliseconds);
          if (on) {
            kept = output;
            b = mae(output);
          } else {
            a = mae(output);
          }
        }
      }
      // ignore: avoid_print
      print('DETAIL gpu=${gpu.gpuName} source MAE $a -> $b, ms $old -> $next');
      expect(b, lessThan(a));
    } finally {
      await session.close();
    }
    Future<String> process(
      QueueTaskItem t,
      EnhancementSettings s,
      String name,
    ) => service.processMediaTask(
      t,
      s,
      '$root/$name',
      gpuInfo: gpu,
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    final image = await process(task, cfg, 'image.png');
    expect(
      mae(await LuminaNcnnFfi.decodeImageToRgba(image, 1280, 768)),
      closeTo(mae(kept), .03),
    );
    final preview = await service.runLiveAiPreview(
      task: task,
      settings: cfg.copyWith(tuning: tuned),
      gpuInfo: gpu,
      region: const Offset(.8, .45),
    );
    expect(preview.outputWidth, 1152);
    expect(preview.outputHeight, 768);
    final filtered = await LuminaNcnnFfi.decodeImageToRgba(
      preview.afterPath,
      1152,
      768,
    );
    final raw = await LuminaNcnnFfi.decodeImageToRgba(
      preview.rawAfterPath,
      1152,
      768,
    );
    expect(filtered.indexed.any((v) => raw[v.$1] != v.$2), isTrue);
    final hifi = await service.runLiveAiPreview(
      task: task,
      settings: cfg.copyWith(upscaleModelId: 'high-fidelity-4x'),
      gpuInfo: gpu,
      region: const Offset(.4, .4),
    );
    expect(hifi.usedVulkanAi, isTrue);
    final anime = cfg.copyWith(upscaleModelId: 'anime4k-v4', tuning: tuned);
    final shaderPreview = await service.runLiveAiPreview(
      task: task,
      settings: anime,
      gpuInfo: gpu,
    );
    expect(shaderPreview.baseEngineLabel, startsWith('Anime4K'));
    await process(task, anime, 'anime.png');
    final video = '$root/source.mp4';
    await make([
      '-f',
      'lavfi',
      '-i',
      'testsrc2=s=320x180:r=24:d=2',
      '-f',
      'lavfi',
      '-i',
      'anullsrc=r=48000:cl=stereo:d=2',
      '-c:a',
      'aac',
      '-c:v',
      'libx264',
      video,
    ]);
    final clip = QueueTaskItem(
      id: 'clip',
      media: await service.probeLocalFile(video),
      status: JobStatus.pending,
    );
    final videoPatch = await service.runLiveAiPreview(
      task: clip, settings: cfg, gpuInfo: gpu,
      region: const Offset(.5,.5), seekFraction:.35,
    );
    expect(videoPatch.outputWidth, 640);
    expect(videoPatch.usedVulkanAi, isTrue);
    await process(clip, anime.copyWith(videoKbps: 1500), 'anime.mp4');
    await process(
      clip,
      anime.copyWith(interpFactor: ScaleFactor.x2, interpModelId: 'rife-v4.6'),
      'anime_rife.mp4',
    );
    for (final parallel in [false, true]) {
      final options = cfg.copyWith(
        heterogeneousPipeline: parallel,
        tuning: tuned,
        interpFactor: ScaleFactor.x2,
        interpModelId: 'rife-v4.6',
        videoCodec: VideoCodec.h264,
        videoKbps: 1500,
        keepAudio: !parallel,
        useMkv: parallel,
      );
      final file = await process(
        clip,
        options,
        parallel ? 'muted.mkv' : 'sound.mp4',
      );
      final spec = await service.probeLocalFile(file);
      final count = await Process.run('ffprobe', [
        '-v',
        'error',
        '-count_frames',
        '-select_streams',
        'v:0',
        '-show_entries',
        'stream=nb_read_frames',
        '-of',
        'csv=p=0',
        file,
      ]);
      // ignore: avoid_print
      print(
        'DETAIL parallel=$parallel ${spec.width}x${spec.height} fps=${spec.fps} audio=${spec.audioCodec} video=${spec.videoBitrateBps} total=${spec.totalBitrateBps} frames=${count.stdout}',
      );
      final bps = spec.videoBitrateBps ?? spec.totalBitrateBps!;
      expect(bps, closeTo(1500000, 350000));
      expect(spec.width, 640);
      expect(spec.fps, 48);
      expect(count.stdout.toString().trim(), '96');
      expect(spec.audioCodec, parallel ? isNull : 'aac');
      expect(
        service.estimateSingle(clip.media, options).estimatedBitrateBps,
        parallel ? 1500000 : greaterThan(1500000),
      );
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}
