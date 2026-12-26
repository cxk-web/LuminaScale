import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_scale/core/ffi/lumina_ncnn_ffi.dart';
import 'package:lumina_scale/core/ffi/video_output.dart';
import 'package:lumina_scale/core/models/media_models.dart';
import 'package:lumina_scale/core/services/history_service.dart';
import 'package:lumina_scale/core/services/lumina_service.dart';
import 'package:lumina_scale/core/services/app_preferences_service.dart';

void main() {
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lumina_output_');
    addTearDown(() => dir.delete(recursive: true));
  });
  test('Preferences preserve ordered writes, deleted output and damaged JSON fall back safely', () async {
    final service = AppPreferencesService(cacheDir: dir.path);
    final custom = await dir.createTemp('输出');
    await Future.wait([
      service.save(const AppPreferences()),
      service.save(
        AppPreferences(
          outputDir: custom.path,
          lastBrowserDir: dir.path,
          compatibilityMode: true,
          compactHud: true,
          adaptiveEngine: false,
          english: true,
        ),
      ),
    ]);
    final saved = await AppPreferencesService(cacheDir: dir.path).load();
    expect(saved.adaptiveEngine, isFalse);
    expect(saved.outputDir, custom.path);
    expect(saved.lastBrowserDir, dir.path);
    expect(saved.compatibilityMode, isTrue);
    expect(saved.compactHud && saved.english, isTrue);
    expect(File('${dir.path}/user_preferences.json.tmp').existsSync(), isFalse);
    await custom.delete();
    expect((await service.load()).outputDir, isEmpty);
    await File('${dir.path}/user_preferences.json').writeAsString('{');
    final defaults = await service.load();
    expect(defaults.adaptiveEngine, isTrue);
    expect(defaults.compatibilityMode || defaults.compactHud || defaults.english, isFalse);
  });

  test('Absolute output PTS aligns anchors, deferred duplicates and fractional rates', () {
    final clock = OutputTimeline(24, 60);
    final first = clock.advance(1);
    expect(first.times, [.4, .8]);
    expect(first.copyCurrent, isFalse);
    final second = clock.advance(2);
    expect(second.copyCurrent, isTrue);
    expect(second.times.first, closeTo(.2, 1e-8));
    expect(second.times.last, closeTo(.6, 1e-8));
    expect(
      clock.advance(4).times,
      [.2, .4, .6, .8].map((n) => closeTo(n, 1e-8)).toList(),
    );
    expect(OutputTimeline(29.97, 30).interpolate, isFalse);
    final long = OutputTimeline(30000 / 1001, 144);
    int count = 1;
    for (int i = 1; i < 30000; i++) {
      final pair = long.advance(i);
      count += pair.times.length + (pair.copyCurrent ? 1 : 0);
    }
    expect(count + long.tailCopies(30000), 144 * 1001);
  });

  test('History retains absolute target FPS and accepts older records', () {
    final data = <String, dynamic>{
      'id': 'v',
      'file_name': 'a.mp4',
      'source_path': 'a.mp4',
      'interp_factor': 3,
    };
    expect(HistoryRecord.fromJson(data)!.targetFps, isNull);
    data['target_fps'] = 90;
    expect(HistoryRecord.fromJson(data)!.toJson()['target_fps'], 90);
  });

  final engine = LuminaEngineService();
  Future<String> source() async {
    final path = '${dir.path}/motion.mkv';
    final result = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=160x120:rate=24:duration=1',
      '-f',
      'lavfi',
      '-i',
      'anullsrc=r=48000:cl=stereo:d=1',
      '-c:v',
      'libx264',
      '-c:a',
      'flac',
      path,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    return path;
  }

  for (final (dual, multiplier, target) in [
    (true, 1, 60), (false, 1, 60),
    (true, 8, null), (false, 6, null),
    (true, 1, 85),
  ]) {
    final expected = target ?? 24 * multiplier;
    test('Vulkan RIFE 24 → $expected fps, heterogeneous=$dual', () async {
      final gpu = await LuminaNcnnFfi.probeGpu();
      final weights = engine.resolveRifeWeights('rife-v4.6')!;
      final result = await LuminaNcnnFfi.processVideoStreamWithVulkan(
        srcPath: await source(),
        outputPath: '${dir.path}/rife.mp4',
        srcWidth: 160,
        srcHeight: 120,
        targetScale: 1,
        interpFactor: multiplier,
        srcFps: 24,
        targetOutputFps: target?.toDouble(),
        estimatedSourceFrames: 24,
        gpuIndex: gpu.gpuIndex,
        tileSize: 192,
        enableHeterogeneousPipeline: dual,
        rifeParamPath: weights.paramPath,
        rifeBinPath: weights.binPath,
        codecArgs: const ['-c:v', 'libx264'],
        keepAudio: true,
        compatibilityMode: true,
        denoiseStrength: 0,
        sharpenStrength: 0,
        deblockEnabled: false,
        antiAliasEnabled: false,
        dedupModeIndex: 0,
        sceneChangeThreshold: .32,
        onProgress: (_, _) {},
        isCancelled: () => false,
      );
      expect(result.usedRife, isTrue);
      expect(result.interpolatedFrames, greaterThan(0));
      expect(result.outputFramesWritten, expected);
      final out = await engine.probeLocalFile(result.outputPath);
      expect(out.fps, expected);
      expect(out.frameCount, expected);
      expect(out.audioCodec, 'aac');
    });
  }
  test('Compatible WebP request is planned and written as PNG', () async {
    final png = '${dir.path}/input.png';
    final gen = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=64x64',
      '-frames:v',
      '1',
      png,
    ]);
    expect(gen.exitCode, 0);
    const cfg = EnhancementSettings(
      upscaleFactor: ScaleFactor.x1,
      compatibilityMode: true,
      imageFormat: ImageFormatOut.webp,
    );
    final image = await engine.probeLocalFile(png);
    final out = await engine.processMediaTask(
      QueueTaskItem(id: 'photo', media: image, status: JobStatus.pending),
      cfg,
      '${dir.path}/output.webp',
      gpuInfo: await LuminaNcnnFfi.probeGpu(),
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    expect(out, endsWith('.png'));
    expect((await File(out).readAsBytes()).take(8), [
      137,
      80,
      78,
      71,
      13,
      10,
      26,
      10,
    ]);
    expect(
      cfg.copyWith(compatibilityMode: false).effectiveImageFormat,
      ImageFormatOut.webp,
    );
  });
  for (final native in [true, false]) {
    test(
      'Preset with compatible H.264, AAC and faststart, native=$native',
      () async {
        final spec = await engine.probeLocalFile(await source());
        final gpu = native
            ? await LuminaNcnnFfi.probeGpu()
            : const NativeGpuInfo(
                gpuIndex: 0,
                gpuName: '',
                vramBytes: 0,
                vulkanAvailable: false,
                recommendedTileSize: 192,
                nativeLibraryLoaded: false,
              );
        final cfg = EnhancementSettings(
          upscaleFactor: ScaleFactor.x1,
          interpModelId: 'rife-v4.6',
          targetFps: native ? 60 : 12,
          compatibilityMode: true,
          videoCodec: VideoCodec.av1,
        );
        expect(engine.estimateSingle(spec, cfg).targetFps, cfg.targetFps);
        final out = await engine.processMediaTask(
          QueueTaskItem(id: 'clip', media: spec, status: JobStatus.pending),
          cfg,
          '${dir.path}/compat.mp4',
          gpuInfo: gpu,
          onProgress: (_, _) {},
          isCancelled: () => false,
        );
        final video = await engine.probeLocalFile(out);
        expect(video.fps, cfg.targetFps);
        expect(video.frameCount, cfg.targetFps);
        expect(video.videoCodec, 'h264');
        expect(video.audioCodec, 'aac');
        final meta = await Process.run('ffprobe', [
          '-v',
          'error',
          '-select_streams',
          'v:0',
          '-show_streams',
          '-of',
          'json',
          out,
        ]);
        final stream = jsonDecode(meta.stdout)['streams'][0];
        expect(stream['pix_fmt'], 'yuv420p');
        expect(stream['color_space'], 'bt709');
        expect(stream['level'], 42);
        expect(stream['profile'], 'High');
        final bytes = latin1.decode(await File(out).readAsBytes());
        expect(
          bytes.indexOf('moov'),
          inExclusiveRange(0, bytes.indexOf('mdat')),
        );
      },
    );
  }
}
