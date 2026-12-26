import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_scale/core/models/media_models.dart';
import 'package:lumina_scale/features/mobile/mobile_forecast.dart';

void main() {
  setUp(() {
    MobileEtaCalibrator.instance.resetForTest();
  });

  MediaSpec sampleImage({
    String name = 'photo.png',
    int w = 1920,
    int h = 1080,
    int bytes = 1200000,
  }) =>
      MediaSpec(
        path: '/sdcard/Pictures/$name',
        fileName: name,
        kind: MediaKind.image,
        width: w,
        height: h,
        megapixels: (w * h) / 1e6,
        fileSizeBytes: bytes,
        containerFormat: 'png',
      );

  MediaSpec sampleVideo({
    String name = 'clip.mp4',
    int w = 1920,
    int h = 1080,
    double dur = 300.0,
    double fps = 30.0,
  }) =>
      MediaSpec(
        path: '/sdcard/Movies/$name',
        fileName: name,
        kind: MediaKind.video,
        width: w,
        height: h,
        megapixels: (w * h) / 1e6,
        fileSizeBytes: 120 * 1024 * 1024,
        durationSecs: dur,
        fps: fps,
        audioCodec: 'aac',
        audioBitrateBps: 128000,
        containerFormat: 'mp4',
      );

  test('Flags >40MB single lossless image and >1GB image batch with confirmation', () {
    // Single 4K -> 8K BMP (~95 MB) triggers large single image warning
    final img1 = QueueTaskItem(
      id: 'i1',
      media: sampleImage(name: 'poster.png', w: 3000, h: 2000),
      status: JobStatus.pending,
    );
    final fSingle = MobileForecastEngine.estimateBatch(
      queue: [img1],
      buildSettings: (_) => const EnhancementSettings(
        upscaleFactor: ScaleFactor.x2,
        imageFormat: ImageFormatOut.bmp,
      ),
      availableDiskBytes: 20 * 1024 * 1024 * 1024,
      isGpu: true,
      performanceMode: 'balanced',
    );
    expect(fSingle.hasLargeSingleImage, isTrue);
    expect(fSingle.risk, MobileStorageRisk.largeFile);
    expect(fSingle.needsConfirmation, isTrue);
    expect(fSingle.blocksRun, isFalse);

    // 16 such BMP images (~1.1 GB total) triggers >1GB warning
    final bigBatch = List.generate(
      16,
      (i) => QueueTaskItem(
        id: 'b$i',
        media: sampleImage(name: 'img_$i.png', w: 3000, h: 2000),
        status: JobStatus.pending,
      ),
    );
    final fBatch = MobileForecastEngine.estimateBatch(
      queue: bigBatch,
      buildSettings: (_) => const EnhancementSettings(
        upscaleFactor: ScaleFactor.x2,
        imageFormat: ImageFormatOut.bmp,
      ),
      availableDiskBytes: 20 * 1024 * 1024 * 1024,
      isGpu: true,
      performanceMode: 'balanced',
    );
    expect(fBatch.isOverOneGigabyte, isTrue);
    expect(fBatch.risk, MobileStorageRisk.largeFile);
    expect(fBatch.advisory, contains('超过 1 GB'));
  });

  test('Exceeding available storage is #1 hard block; high memory allows user override', () {
    // Huge 4000x3000 * 4x = 16000x12000 -> exceeds 256 MiB RAM, plenty of disk -> user may insist
    final hugeImg = QueueTaskItem(
      id: 'huge',
      media: sampleImage(name: 'huge_raw.png', w: 4000, h: 3000),
      status: JobStatus.pending,
    );
    final fMem = MobileForecastEngine.estimateBatch(
      queue: [hugeImg],
      buildSettings: (_) => const EnhancementSettings(
        upscaleFactor: ScaleFactor.x4,
        imageFormat: ImageFormatOut.webp,
      ),
      availableDiskBytes: 50 * 1024 * 1024 * 1024,
      isGpu: true,
      performanceMode: 'balanced',
    );
    expect(fMem.risk, MobileStorageRisk.memoryWarning);
    expect(fMem.blocksRun, isFalse);
    expect(fMem.needsConfirmation, isTrue);
    expect(fMem.memoryBlockedFileName, 'huge_raw.png');

    // Same huge image when storage is ALSO insufficient -> insufficient MUST win (#1 priority!)
    final fBoth = MobileForecastEngine.estimateBatch(
      queue: [hugeImg],
      buildSettings: (_) => const EnhancementSettings(
        upscaleFactor: ScaleFactor.x4,
        imageFormat: ImageFormatOut.bmp,
      ),
      availableDiskBytes: 100 * 1024 * 1024,
      isGpu: true,
      performanceMode: 'balanced',
    );
    expect(fBoth.risk, MobileStorageRisk.insufficient);
    expect(fBoth.blocksRun, isTrue);
    expect(fBoth.advisory, contains('禁止生成'));

    // Long 5-min 4K video (~1.3 GB) on a phone with only 500 MB free -> strictly blocked
    final longVid = QueueTaskItem(
      id: 'v1',
      media: sampleVideo(dur: 300),
      status: JobStatus.pending,
    );
    final fDisk = MobileForecastEngine.estimateBatch(
      queue: [longVid],
      buildSettings: (_) => const EnhancementSettings(
        upscaleFactor: ScaleFactor.x2,
        videoKbps: 36000,
      ),
      availableDiskBytes: 500 * 1024 * 1024,
      isGpu: true,
      performanceMode: 'balanced',
    );
    expect(fDisk.risk, MobileStorageRisk.insufficient);
    expect(fDisk.blocksRun, isTrue);
    expect(fDisk.needsConfirmation, isFalse);
  });

  test('Video preview 5s trim sharply reduces estimated size and ETA', () {
    final vid = QueueTaskItem(
      id: 'v2',
      media: sampleVideo(dur: 120),
      status: JobStatus.pending,
    );
    final full = MobileForecastEngine.estimateBatch(
      queue: [vid],
      buildSettings: (_) => const EnhancementSettings(
        upscaleFactor: ScaleFactor.x2,
        videoKbps: 24000,
      ),
      availableDiskBytes: 20 * 1024 * 1024 * 1024,
      isGpu: true,
      performanceMode: 'balanced',
    );
    final preview5s = MobileForecastEngine.estimateBatch(
      queue: [vid],
      buildSettings: (_) => const EnhancementSettings(
        upscaleFactor: ScaleFactor.x2,
        videoKbps: 24000,
        trimStartSec: 0.0,
        trimEndSec: 5.0,
      ),
      availableDiskBytes: 20 * 1024 * 1024 * 1024,
      isGpu: true,
      performanceMode: 'balanced',
    );
    expect(preview5s.totalOutputBytes, lessThan(full.totalOutputBytes ~/ 10));
    expect(preview5s.totalEstimatedSeconds, lessThan(full.totalEstimatedSeconds / 10));
  });

  test('Dual-stage ETA calibrator adapts pre-run estimate and computes live video ETA', () {
    final img = sampleImage(w: 1280, h: 720);
    const cfg = EnhancementSettings(
      upscaleFactor: ScaleFactor.x2,
      upscaleModelId: 'upscayl-lite-4x',
    );
    final before = MobileForecastEngine.estimateSeconds(
      img,
      cfg,
      isGpu: true,
      performanceMode: 'balanced',
    );
    final base = MobileForecastEngine.estimateBaselineSeconds(
      img,
      cfg,
      isGpu: true,
      performanceMode: 'balanced',
    );
    // Suppose this phone runs 2x slower than baseline
    MobileEtaCalibrator.instance.recordSample(
      isVideo: false,
      isGpu: true,
      baselineSeconds: base,
      actualSeconds: base * 2.0,
    );
    final after = MobileForecastEngine.estimateSeconds(
      img,
      cfg,
      isGpu: true,
      performanceMode: 'balanced',
    );
    expect(after, greaterThan(before * 1.4));

    // Live video ETA from frame counter + fps: 180 remaining frames at 15 fps = 12s
    final runningVid = QueueTaskItem(
      id: 'rv',
      media: sampleVideo(dur: 10),
      status: JobStatus.running,
      progress: 0.4,
      currentFps: 15.0,
      processedFrames: 120,
      totalFrames: 300,
    );
    final rem = MobileForecastEngine.computeLiveRemainingSeconds(
      task: runningVid,
      preRunEstimatedSeconds: 40.0,
      elapsedSeconds: 8.0,
    );
    expect(rem, closeTo(12.0, 0.01));
    expect(MobileForecastEngine.formatDuration(rem), '约 12 秒');
    expect(MobileForecastEngine.formatDuration(135), '约 2 分 15 秒');
  });
}
