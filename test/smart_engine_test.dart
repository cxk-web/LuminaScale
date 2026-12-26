import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_scale/core/models/media_models.dart';
import 'package:lumina_scale/core/services/smart_recommender_service.dart';
import 'package:lumina_scale/core/services/lumina_service.dart';

void main() {
  test('Video compression considers codec, frame size, audio and fps', () {
    bool limited(int w, int h, double fps, int bps, String codec) =>
        SmartRecommenderService.isBitrateLimited(
          MediaSpec(
            path: 'test.mp4',
            fileName: 'test.mp4',
            kind: MediaKind.video,
            fileSizeBytes: 1,
            containerFormat: 'mp4',
            width: w,
            height: h,
            megapixels: w * h / 1e6,
            fps: fps,
            videoCodec: codec,
            totalBitrateBps: bps + 320000,
            audioBitrateBps: 320000,
          ),
        );
    expect(limited(1280, 720, 24, 2000000, 'h264'), isFalse);
    expect(limited(3840, 2160, 60, 5000000, 'h264'), isTrue);
    expect(limited(1920, 1080, 24, 2300000, 'hevc'), isFalse);
    expect(limited(1920, 1080, 24, 2300000, 'h264'), isTrue);
    expect(limited(1920, 1080, 0, 2300000, 'h264'), isFalse);
  });
  test('Smart routing ignores intro slates, separates grain and coherent detail', () async {
    final dir = await Directory.systemTemp.createTemp('lumina_smart_eval_');
    addTearDown(() => dir.delete(recursive: true));
    final service = LuminaEngineService();
    final catalog = await service.loadModelManifest();
    const art =
        'color=c=#ff3388:s=640x360:r=24,drawbox=x=40:y=40:w=560:h=280:color=#111118:t=8,drawbox=x=120:y=80:w=220:h=200:color=#44bbff:t=fill';
    const detail =
        'nullsrc=s=640x360:r=24,geq=lum=120+10*sin(X*1.1)*sin(Y*.65)+16*sin(Y/51):cb=128:cr=128';
    final samples = <String, String>{
      'grain.png': 'color=c=gray:s=640x360,noise=alls=36:allf=u:all_seed=123',
      'detail.png': detail,
      'cel.png': art,
      'strokes.png':
          'color=c=#dadde0:s=256x256,drawgrid=w=30:h=40:t=2:c=#797882',
      'intro.mp4':
          'color=black:s=640x360:r=24:d=3[black];$art,trim=duration=5[body];[black][body]concat=n=2:v=1:a=0',
    };
    final recs = <String, SmartModelRecommendation>{};
    for (final entry in samples.entries) {
      final path = '${dir.path}/${entry.key}';
      final result = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        entry.value,
        if (entry.key.endsWith('png')) ...[
          '-frames:v',
          '1',
        ] else ...[
          '-c:v',
          'libx264',
          '-r',
          '24',
          '-t',
          '8',
        ],
        path,
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final spec = await service.probeLocalFile(path);
      if (entry.key == 'intro.mp4') {
        final intro = await service.extractVideoPreviewFrame(
          path,
          positionSecs: 1,
        );
        final body = await service.extractVideoPreviewFrame(
          path,
          positionSecs: 5,
        );
        expect(intro, isNotNull);
        expect(body, isNotNull);
        expect(
          await File(body!).length(),
          greaterThan(await File(intro!).length()),
        );
      }
      final timer = Stopwatch()..start();
      final rec = await SmartRecommenderService.recommendFor(
        media: spec,
        catalog: catalog,
      );
      recs[entry.key] = rec;
      if (entry.key == 'cel.png') {
        for (final priority in PerformancePriority.values) {
          final at4 = await SmartRecommenderService.recommendFor(
            media: spec,
            catalog: catalog,
            scale: ScaleFactor.x4,
            priority: priority,
          );
          expect(at4.idealUpscaleModelId, switch (priority) {
            PerformancePriority.quality => 'realesrgan-x4plus-anime',
            PerformancePriority.balanced => 'realcugan-se',
            PerformancePriority.speed => 'realesr-animevideov3',
          });
          expect(at4.appliedUpscaleModelId, isNot('realcugan-pro'));
        }
      }
      final ms = timer.elapsedMilliseconds;
      timer.reset();
      await SmartRecommenderService.recommendFor(
        media: spec,
        catalog: catalog,
        priority: PerformancePriority.speed,
      );
      // ignore: avoid_print
      print(
        'SMART ${entry.key}: ${rec.sceneLabel}  moire=${rec.moireRiskDetected} texture=${rec.suggestedTuning.texture} cold=$ms cached=${timer.elapsedMilliseconds}',
      );
    }
    const settings = EnhancementSettings(
      preset: ContentPreset.auto,
      upscaleFactor: ScaleFactor.x2,
      tuning: DetailTuning(ai: .91, texture: .12, edge: .37),
    );
    final rec = recs['detail.png']!;
    expect(rec.tuningFor(settings).edge, .37);
    expect(rec.tuningFor(settings).texture, .80);
    expect(
      rec.tuningFor(settings.copyWith(adaptiveTexture: false)),
      same(settings.tuning),
    );
    expect(
      rec.tuningFor(settings.copyWith(preset: ContentPreset.photo)),
      same(settings.tuning),
    );
    expect(
      rec.tuningFor(settings.copyWith(upscaleFactor: ScaleFactor.x1)),
      same(settings.tuning),
    );
    expect(recs['strokes.png']!.recommendedPreset, ContentPreset.anime);
    expect(recs['intro.mp4']!.recommendedPreset, ContentPreset.anime);
    expect(recs['grain.png']!.idealUpscaleModelId, '4x-nmkd-siax');
    expect(recs['grain.png']!.moireRiskDetected, isFalse);
    expect(recs['detail.png']!.moireRiskDetected, isFalse);
    expect(
      recs['detail.png']!.suggestedTuning.texture,
      greaterThan(recs['grain.png']!.suggestedTuning.texture),
    );
    expect(recs['cel.png']!.recommendedPreset, ContentPreset.anime);
  });

  test('Vintage sepia old photo detection & intelligent TTA/blend routing', () async {
    final dir = await Directory.systemTemp.createTemp('lumina_vintage_test_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;
    final sepiaPath = '${dir.path}${sep}sample_640x456.jpg';
    final modernPath = '${dir.path}${sep}modern_color_photo.jpg';

    // 1. Realistic yellowed/sepia vintage photo (640x456, grain, faded blacks, white scratch impulses)
    final g1 = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i',
      'testsrc2=s=640x456:d=1,format=gray,format=rgb24,noise=alls=14:allf=t,'
      'geq=r=clip(44+0.68*r(X\\,Y)+12+if(eq(mod(X+Y\\,97)\\,0)*gt(mod(X\\,11)\\,8)\\,75\\,0)\\,0\\,255)'
      ':g=clip(44+0.68*r(X\\,Y)+4+if(eq(mod(X+Y\\,97)\\,0)*gt(mod(X\\,11)\\,8)\\,75\\,0)\\,0\\,255)'
      ':b=clip(44+0.68*r(X\\,Y)-10+if(eq(mod(X+Y\\,97)\\,0)*gt(mod(X\\,11)\\,8)\\,75\\,0)\\,0\\,255)',
      '-frames:v', '1', '-q:v', '4', sepiaPath,
    ]);
    expect(g1.exitCode, 0, reason: 'sepia fixture failed: ${g1.stderr}');

    // 2. Modern high-contrast colorful photo (must NOT trigger old-photo restoration)
    final g2 = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i',
      'nullsrc=s=960x640,format=rgb24,geq=r=clip(128+105*sin(X/28)+20*cos(Y/17)\\,0\\,255)'
      ':g=clip(128+90*cos(Y/24)+15*sin(X/13)\\,0\\,255)'
      ':b=clip(128+100*sin((X+Y)/31)\\,0\\,255)',
      '-frames:v', '1', '-q:v', '2', modernPath,
    ]);
    expect(g2.exitCode, 0, reason: 'modern fixture failed: ${g2.stderr}');

    final service = LuminaEngineService();
    final catalog = await service.loadModelManifest();
    final installedCatalog = [
      for (final m in catalog) m.copyWith(isInstalled: true),
    ];

    final sepiaSpec = await service.probeLocalFile(sepiaPath);
    final sepiaRecQ = await SmartRecommenderService.recommendFor(
      media: sepiaSpec,
      catalog: installedCatalog,
      scale: ScaleFactor.x2,
      priority: PerformancePriority.quality,
    );
    expect(sepiaRecQ.sceneKey, 'image_vintage_old_photo');
    expect(sepiaRecQ.suggestOldPhotoRestore, isTrue);
    expect(sepiaRecQ.oldPhotoHint, isNotEmpty);
    expect(sepiaRecQ.suggestedTuning.texture, lessThanOrEqualTo(0.45));
    expect(sepiaRecQ.recommendedTtaMode, 2);
    expect(sepiaRecQ.recommendedBlendModelId, isNotEmpty);
    expect(sepiaRecQ.recommendedBlendModelId, isNot(sepiaRecQ.appliedUpscaleModelId));

    // Balanced mode on old photos ALSO activates complementary weight blending (zero-overhead RRDB blend)
    final sepiaRecBalanced = await SmartRecommenderService.recommendFor(
      media: sepiaSpec,
      catalog: installedCatalog,
      scale: ScaleFactor.x2,
      priority: PerformancePriority.balanced,
    );
    expect(sepiaRecBalanced.recommendedBlendModelId, isNotEmpty);

    // Speed mode must keep TTA and blend off so it stays fast
    final sepiaRecSpeed = await SmartRecommenderService.recommendFor(
      media: sepiaSpec,
      catalog: installedCatalog,
      scale: ScaleFactor.x2,
      priority: PerformancePriority.speed,
    );
    expect(sepiaRecSpeed.recommendedTtaMode, 0);
    expect(sepiaRecSpeed.recommendedBlendModelId, isEmpty);

    // Modern colorful photo must NOT be flagged as an old photo
    final modernSpec = await service.probeLocalFile(modernPath);
    final modernRec = await SmartRecommenderService.recommendFor(
      media: modernSpec,
      catalog: installedCatalog,
      scale: ScaleFactor.x2,
      priority: PerformancePriority.quality,
    );
    expect(modernRec.suggestOldPhotoRestore, isFalse);

    // If the user's real vintage photo fixture exists locally, verify it too!
    const realVintage =
        r'C:\Users\cxk\.gemini\antigravity\brain\e16305f5-4080-49a4-ac3c-fa888ad29fd0\.user_uploaded\media_1798219714076_27ea2847.jpg';
    if (File(realVintage).existsSync()) {
      final realSpec = await service.probeLocalFile(realVintage);
      final realRec = await SmartRecommenderService.recommendFor(
        media: realSpec,
        catalog: installedCatalog,
        scale: ScaleFactor.x2,
        priority: PerformancePriority.quality,
      );
      // ignore: avoid_print
      print(
        'REAL_VINTAGE: key=${realRec.sceneKey} label=${realRec.sceneLabel} '
        'old=${realRec.suggestOldPhotoRestore} face=${realRec.suggestFaceRestore} '
        'model=${realRec.appliedUpscaleModelId}+${realRec.recommendedBlendModelId} '
        'tta=${realRec.recommendedTtaMode}x tex=${realRec.suggestedTuning.texture} '
        'hint=${realRec.oldPhotoHint}',
      );
      expect(realRec.sceneKey, 'image_vintage_old_photo');
      expect(realRec.suggestOldPhotoRestore, isTrue);
      expect(realRec.suggestFaceRestore, isTrue);
      expect(realRec.recommendedTtaMode, 2);
      expect(realRec.recommendedBlendModelId, isNotEmpty);
    }
  });

  test('Real anime illustration (including social/photo-named files) never misclassifies as photo', () async {
    const realRem =
        r'C:\Users\cxk\.gemini\antigravity\brain\e16305f5-4080-49a4-ac3c-fa888ad29fd0\.user_uploaded\media_1798223034686_acc1c8f7.jpg';
    if (!File(realRem).existsSync()) return;

    final dir = await Directory.systemTemp.createTemp('lumina_rem_eval_');
    addTearDown(() => dir.delete(recursive: true));
    final service = LuminaEngineService();
    final catalog = await service.loadModelManifest();
    final installedCatalog = catalog.map((m) => m.copyWith(isInstalled: true)).toList();

    for (final testName in const ['rem_wallpaper.jpg', 'img_20261226_001.jpg', 'mmexport1798223034.jpg', 'twitter_rem.jpg']) {
      final copyPath = '${dir.path}${Platform.pathSeparator}$testName';
      await File(realRem).copy(copyPath);
      final spec = await service.probeLocalFile(copyPath);
      final rec = await SmartRecommenderService.recommendFor(
        media: spec,
        catalog: installedCatalog,
        scale: ScaleFactor.x2,
        priority: PerformancePriority.quality,
      );
      // ignore: avoid_print
      print(
        'REM_TEST [$testName]: key=${rec.sceneKey} label=${rec.sceneLabel} '
        'preset=${rec.recommendedPreset.name} conf=${(rec.sceneConfidence * 100).round()}% '
        'logit=${rec.animeLogit.toStringAsFixed(2)} reason=${rec.reason}',
      );
      expect(rec.recommendedPreset, ContentPreset.anime, reason: 'Failed for $testName: ${rec.reason}');
      expect(rec.suggestFaceRestore, isFalse, reason: 'Anime must never suggest human CodeFormer');
    }

    // Fix 1b: Stray camera EXIF on a high-confidence anime illustration must not force photo mode
    final rawRem = await File(realRem).readAsBytes();
    final exifPayload = <int>[
      ...'Exif\x00\x00Xiaomi 14 Ultra ExposureTime 1/120'.codeUnits,
    ];
    final app1Len = exifPayload.length + 2;
    final remWithExif = <int>[
      rawRem[0], rawRem[1], // SOI 0xFF 0xD8
      0xFF, 0xE1, (app1Len >> 8) & 0xFF, app1Len & 0xFF,
      ...exifPayload,
      ...rawRem.sublist(2),
    ];
    final remExifPath = '${dir.path}${Platform.pathSeparator}img_xiaomi_rem.jpg';
    await File(remExifPath).writeAsBytes(remWithExif);
    final remExifSpec = await service.probeLocalFile(remExifPath);
    final remExifRec = await SmartRecommenderService.recommendFor(
      media: remExifSpec,
      catalog: installedCatalog,
      scale: ScaleFactor.x2,
      priority: PerformancePriority.quality,
    );
    expect(remExifRec.recommendedPreset, ContentPreset.anime, reason: remExifRec.reason);
    expect(remExifRec.lockedByMetadata, isFalse);
  });

  test('Regression guard for all 6 hardcoded misrouting traps', () async {
    final dir = await Directory.systemTemp.createTemp('lumina_guard6_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;
    final service = LuminaEngineService();
    final catalog = await service.loadModelManifest();
    final installedCatalog = [
      for (final m in catalog) m.copyWith(isInstalled: true),
    ];

    // Helper: prepend a JPEG APP1 EXIF block to an existing JPEG file
    Future<String> injectExif(String srcJpg, String outName, String exifAscii) async {
      final raw = await File(srcJpg).readAsBytes();
      final payload = 'Exif\x00\x00$exifAscii'.codeUnits;
      final segLen = payload.length + 2;
      final outPath = '${dir.path}$sep$outName';
      await File(outPath).writeAsBytes([
        raw[0], raw[1],
        0xFF, 0xE1, (segLen >> 8) & 0xFF, segLen & 0xFF,
        ...payload,
        ...raw.sublist(2),
      ]);
      return outPath;
    }

    // 1. Heavily grainy sepia vintage photo + phone camera EXIF (fixes #1 & #6a):
    //    Must STILL detect `image_vintage_old_photo` (not overwritten by `noisy` or blocked by EXIF)
    //    and retain Balanced-mode complementary weight blend.
    final heavySepiaRaw = '${dir.path}${sep}heavy_grain_sepia.jpg';
    final r1 = await Process.run('ffmpeg', [
      '-y', '-v', 'error', '-f', 'lavfi', '-i',
      'testsrc2=s=640x456:d=1,format=gray,format=rgb24,noise=alls=28:allf=u:all_seed=7,'
      'geq=r=clip(44+0.68*r(X\\,Y)+12\\,0\\,255):g=clip(44+0.68*r(X\\,Y)+4\\,0\\,255):b=clip(44+0.68*r(X\\,Y)-10\\,0\\,255)',
      '-frames:v', '1', '-q:v', '4', heavySepiaRaw,
    ]);
    expect(r1.exitCode, 0, reason: r1.stderr.toString());
    final phoneDigitizedVintage = await injectExif(
      heavySepiaRaw,
      'IMG_2026_digitized_print.jpg',
      'iPhone 15 Pro ExposureTime 1/60 FNumber 1.8',
    );
    final digitizedSpec = await service.probeLocalFile(phoneDigitizedVintage);
    final digitizedRec = await SmartRecommenderService.recommendFor(
      media: digitizedSpec,
      catalog: installedCatalog,
      scale: ScaleFactor.x2,
      priority: PerformancePriority.balanced,
    );
    expect(digitizedRec.sceneKey, 'image_vintage_old_photo', reason: digitizedRec.reason);
    expect(digitizedRec.suggestOldPhotoRestore, isTrue);
    expect(digitizedRec.recommendedBlendModelId, isNotEmpty);

    // 2. Clean small modern JPEG (480x360, high quality) & clean modern WebP (960x640) (fix #2):
    //    Must NOT falsely trigger `suggestOldPhotoRestore` or old-photo label.
    final smallCleanJpg = '${dir.path}${sep}avatar_480x360.jpg';
    final cleanWebp = '${dir.path}${sep}modern_photo_960x640.webp';
    final r2a = await Process.run('ffmpeg', [
      '-y', '-v', 'error', '-f', 'lavfi', '-i',
      'nullsrc=s=480x360,format=rgb24,geq=r=clip(128+105*sin(X/22)+20*cos(Y/15)\\,0\\,255)'
      ':g=clip(128+90*cos(Y/19)+15*sin(X/13)\\,0\\,255):b=clip(128+100*sin((X+Y)/27)\\,0\\,255)',
      '-frames:v', '1', '-q:v', '2', smallCleanJpg,
    ]);
    expect(r2a.exitCode, 0, reason: r2a.stderr.toString());
    final r2b = await Process.run('ffmpeg', [
      '-y', '-v', 'error', '-f', 'lavfi', '-i',
      'nullsrc=s=960x640,format=rgb24,geq=r=clip(128+105*sin(X/28)+20*cos(Y/17)\\,0\\,255)'
      ':g=clip(128+90*cos(Y/24)+15*sin(X/13)\\,0\\,255):b=clip(128+100*sin((X+Y)/31)\\,0\\,255)',
      '-frames:v', '1', '-quality', '85', cleanWebp,
    ]);
    expect(r2b.exitCode, 0, reason: r2b.stderr.toString());
    final smallRec = await SmartRecommenderService.recommendFor(
      media: await service.probeLocalFile(smallCleanJpg),
      catalog: installedCatalog,
    );
    final webpRec = await SmartRecommenderService.recommendFor(
      media: await service.probeLocalFile(cleanWebp),
      catalog: installedCatalog,
    );
    expect(smallRec.suggestOldPhotoRestore, isFalse, reason: smallRec.reason);
    expect(webpRec.suggestOldPhotoRestore, isFalse, reason: webpRec.reason);
    expect(smallRec.sceneLabel.contains('老照片'), isFalse);
    expect(webpRec.sceneLabel.contains('老照片'), isFalse);

    // 3. Real photo with anime/cosplay filename must NOT be pulled into anime when semantic says photo (fix #3):
    const realVintage =
        r'C:\Users\cxk\.gemini\antigravity\brain\e16305f5-4080-49a4-ac3c-fa888ad29fd0\.user_uploaded\media_1798219714076_27ea2847.jpg';
    if (File(realVintage).existsSync()) {
      final cosplayNamed = '${dir.path}${sep}anime_cosplay_2d.jpg';
      await File(realVintage).copy(cosplayNamed);
      final cosplayRec = await SmartRecommenderService.recommendFor(
        media: await service.probeLocalFile(cosplayNamed),
        catalog: installedCatalog,
      );
      expect(cosplayRec.recommendedPreset, ContentPreset.photo, reason: cosplayRec.reason);
    }

    // 4. Clean modern B&W studio image named `retro_1999_黑白照.png` must NOT trigger old-photo restoration (fix #4):
    final cleanBwRetro = '${dir.path}${sep}retro_1999_黑白照.png';
    final r4 = await Process.run('ffmpeg', [
      '-y', '-v', 'error', '-f', 'lavfi', '-i',
      'nullsrc=s=1600x1200,geq=lum=clip(128+120*sin(X/35)*cos(Y/31)\\,0\\,255):cb=128:cr=128',
      '-frames:v', '1', cleanBwRetro,
    ]);
    expect(r4.exitCode, 0, reason: r4.stderr.toString());
    final cleanBwRec = await SmartRecommenderService.recommendFor(
      media: await service.probeLocalFile(cleanBwRetro),
      catalog: installedCatalog,
    );
    expect(cleanBwRec.sceneKey, isNot('image_vintage_old_photo'), reason: cleanBwRec.reason);
    expect(cleanBwRec.suggestOldPhotoRestore, isFalse);

    // 5. Scale fallback appends instead of erasing original diagnostic reason (fix #6b):
    final celPath = '${dir.path}${sep}cel_scale4.png';
    final r5 = await Process.run('ffmpeg', [
      '-y', '-v', 'error', '-f', 'lavfi', '-i',
      'color=c=#ff3388:s=640x360:r=24,drawbox=x=40:y=40:w=560:h=280:color=#111118:t=8,drawbox=x=120:y=80:w=220:h=200:color=#44bbff:t=fill',
      '-frames:v', '1', celPath,
    ]);
    expect(r5.exitCode, 0, reason: r5.stderr.toString());
    final cel4Rec = await SmartRecommenderService.recommendFor(
      media: await service.probeLocalFile(celPath),
      catalog: installedCatalog,
      scale: ScaleFactor.x4,
      priority: PerformancePriority.quality,
    );
    expect(cel4Rec.reason, contains('[质量]'));
    expect(cel4Rec.reason, contains('4×'));
  });
}
