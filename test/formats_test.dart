import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_scale/core/ffi/lumina_ncnn_ffi.dart';
import 'package:lumina_scale/core/models/media_models.dart';
import 'package:lumina_scale/core/services/lumina_service.dart';

void main() {
  test('Extended stills, animations and video containers round trip', () async {
    if (!Platform.isWindows) {
      markTestSkipped('Windows format matrix');
      return;
    }
    final dir = await Directory.systemTemp.createTemp('lumina_formats_');
    final service = LuminaEngineService();
    final gpu = await LuminaNcnnFfi.probeGpu();
    addTearDown(() async {
      await LuminaNcnnFfi.releaseGpuResources();
      await dir.delete(recursive: true);
    });
    Future<String> make(
      String ext,
      List<String> options, {
      bool video = false,
    }) async {
      final path = '${dir.path}/图 .$ext';
      final result = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=160x96:rate=12:duration=1,format=rgba',
        if (!video) ...['-frames:v', '1'],
        '-threads',
        '1',
        ...options,
        path,
      ]);
      expect(result.exitCode, 0, reason: '$ext ${result.stderr}');
      return path;
    }

    Future<MediaSpec> convert(
      MediaSpec spec,
      String ext, {
      bool serial = false,
    }) async {
      final cfg = EnhancementSettings(
        upscaleFactor: ScaleFactor.x2,
        upscaleModelId: 'upscayl-lite-4x',
        useMov: ext == 'mov',
        imageFormat: ext == 'bmp' ? ImageFormatOut.bmp : ImageFormatOut.tiff,
        interpFactor: ScaleFactor.x1,
        heterogeneousPipeline: !serial,
      );
      final path = await service.processMediaTask(
        QueueTaskItem(id: ext, media: spec, status: JobStatus.pending),
        cfg,
        '${dir.path}/out_${spec.containerFormat}_$serial.$ext',
        gpuInfo: gpu,
        onProgress: (_, _) {},
        isCancelled: () => false,
      );
      final out = await service.probeLocalFile(path);
      expect((out.width, out.height), (320, 192));
      return out;
    }

    final bad = File('${dir.path}/broken.avif');
    await bad.writeAsString('not a photo');
    await expectLater(service.probeLocalFile(bad.path), throwsFormatException);
    for (final file in [
      'phone.heic',
      'pillow.heif',
      'test.dds',
      'test.j2k',
      'test.jpe',
    ]) {
      final heic = File('build/format-fixtures/$file');
      if (!await heic.exists()) continue;
      final spec = await service.probeLocalFile(heic.absolute.path);
      expect((spec.width, spec.height), (320, 240));
      expect(await service.extractVideoPreviewFrame(spec.path), isNotNull);
      expect(
        (await LuminaNcnnFfi.decodeImageToRgba(spec.path, 320, 240)).length,
        320 * 240 * 4,
      );
      // ignore: avoid_print
      print('FORMAT $file OK');
    }
    for (final ext in [
      'tif',
      'jfif',
      'avif',
      'jxl',
      'tga',
      'qoi',
      'jp2',
      'ppm',
      'pgm',
      'pbm',
      'pam',
      'exr',
      'hdr',
      'ico',
    ]) {
      final path = await make(ext, switch (ext) {
        'avif' => [
          '-c:v',
          'libaom-av1',
          '-cpu-used',
          '8',
          '-pix_fmt',
          'yuv420p',
        ],
        'jfif' => ['-f', 'image2', '-c:v', 'mjpeg'],
        'ico' => ['-c:v', 'bmp'],
        _ => [],
      });
      final spec = await service.probeLocalFile(path);
      expect(spec.kind, MediaKind.image);
      expect((spec.width, spec.height), (160, 96));
      if (needsImagePreview(path)) {
        final preview = await service.extractVideoPreviewFrame(
          path,
          positionSecs: 0,
        );
        expect(preview, isNotNull, reason: ext);
        expect((await service.probeLocalFile(preview!)).width, 160);
      }
      final rgba = await LuminaNcnnFfi.decodeImageToRgba(path, 160, 96);
      expect(rgba.length, 160 * 96 * 4);
      if (ext == 'avif' || ext == 'tif') {
        final result = await convert(spec, ext == 'tif' ? 'tiff' : 'bmp');
        expect(result.hasAlpha, ext == 'tif');
      }
      // ignore: avoid_print
      print('FORMAT $ext OK');
    }
    final ding = File('${Platform.environment["WINDIR"]}/Media/ding.wav');
    for (final ext in [
      'gif',
      'apng',
      if (ding.existsSync()) 'wmv',
      'mpg',
      'm2ts',
      '3gp',
      'ogv',
      'mxf',
    ]) {
      final path = await make(ext, switch (ext) {
        'wmv' => [
          '-i',
          ding.path,
          '-c:a',
          'wmav2',
          '-c:v',
          'wmv2',
          '-pix_fmt',
          'yuv420p',
        ],
        'm2ts' || 'mpg' => ['-c:v', 'mpeg2video', '-r', '24'],
        '3gp' => ['-c:v', 'mpeg4', '-pix_fmt', 'yuv420p'],
        'mxf' => ['-c:v', 'mpeg2video', '-r', '25', '-pix_fmt', 'yuv422p'],
        _ => [],
      }, video: true);
      final spec = await service.probeLocalFile(path);
      expect(spec.kind, MediaKind.video);
      expect((spec.width, spec.height), (160, 96));
      expect(await service.extractVideoPreviewFrame(path), isNotNull);
      if (ext == 'gif' || ext == 'apng' || ext == 'wmv') {
        final result = await convert(spec, 'mp4', serial: ext == 'gif');
        expect(result.frameCount, greaterThanOrEqualTo(11));
        if (ext == 'wmv') {
          expect(result.audioCodec, 'aac');
          final mov = await convert(spec, 'mov');
          expect(mov.videoCodec, 'hevc');
          expect(mov.audioCodec, 'aac');
        }
      }
      // ignore: avoid_print
      print('FORMAT $ext OK');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('Fast static image header sniffer probes 20 images in <150ms without ffprobe', () async {
    final dir = await Directory.systemTemp.createTemp('lumina_fast_probe_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final service = LuminaEngineService();
    final sep = Platform.pathSeparator;
    final pngPath = '${dir.path}${sep}sample.png';
    final jpgPath = '${dir.path}${sep}sample.jpg';
    final webpPath = '${dir.path}${sep}sample.webp';
    final bmpPath = '${dir.path}${sep}sample.bmp';
    final apngPath = '${dir.path}${sep}anim.png';

    for (final args in [
      ['-y', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=640x360:d=0.1,format=rgba', '-frames:v', '1', pngPath],
      ['-y', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=640x360:d=0.1', '-frames:v', '1', jpgPath],
      ['-y', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=640x360:d=0.1,format=rgba,geq=r=r(X\\,Y):g=g(X\\,Y):b=b(X\\,Y):a=128', '-frames:v', '1', '-c:v', 'libwebp', '-lossless', '1', webpPath],
      ['-y', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=640x360:d=0.1', '-frames:v', '1', bmpPath],
      ['-y', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=160x96:r=10:d=0.5,format=rgba', '-f', 'apng', apngPath],
    ]) {
      final r = await Process.run('ffmpeg', args);
      expect(r.exitCode, 0, reason: 'ffmpeg fixture failed: ${r.stderr}');
    }

    // Verify accuracy across PNG (alpha), JPG, lossless RGBA WebP, BMP, and APNG (.png ext -> video!)
    final sPng = await service.probeLocalFile(pngPath);
    final sJpg = await service.probeLocalFile(jpgPath);
    final sWebp = await service.probeLocalFile(webpPath);
    final sBmp = await service.probeLocalFile(bmpPath);
    final sApng = await service.probeLocalFile(apngPath);

    expect((sPng.kind, sPng.width, sPng.height, sPng.hasAlpha), (MediaKind.image, 640, 360, true));
    expect((sJpg.kind, sJpg.width, sJpg.height, sJpg.hasAlpha), (MediaKind.image, 640, 360, false));
    expect((sWebp.kind, sWebp.width, sWebp.height, sWebp.hasAlpha), (MediaKind.image, 640, 360, true));
    expect((sBmp.kind, sBmp.width, sBmp.height), (MediaKind.image, 640, 360));
    expect((sApng.kind, sApng.width, sApng.height), (MediaKind.video, 160, 96));

    // Benchmark 20 static image probes (previously ~20 x 50-150ms = 1-3s serial ffprobe!)
    final sw = Stopwatch()..start();
    for (int i = 0; i < 5; i++) {
      await service.probeLocalFile(pngPath);
      await service.probeLocalFile(jpgPath);
      await service.probeLocalFile(webpPath);
      await service.probeLocalFile(bmpPath);
    }
    sw.stop();
    // ignore: avoid_print
    print('FAST_PROBE_20_IMAGES: ${sw.elapsedMilliseconds} ms');
    expect(sw.elapsedMilliseconds, lessThan(150));
  });
}
