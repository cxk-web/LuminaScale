import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lumina_scale/core/models/media_models.dart';
import 'package:lumina_scale/core/services/app_preferences_service.dart';
import 'package:lumina_scale/core/services/audio_studio_service.dart';
import 'package:lumina_scale/core/services/video_chunk_resume_service.dart';
import 'package:lumina_scale/core/services/window_bridge.dart';
import 'package:lumina_scale/core/theme/lumina_theme.dart';
import 'package:lumina_scale/core/widgets/lumina_feedback.dart';
import 'package:lumina_scale/features/workbench/workspace_deck.dart';

class _CounterBox extends StatefulWidget {
  const _CounterBox({super.key, required this.label});
  final String label;

  @override
  State<_CounterBox> createState() => _CounterBoxState();
}

class _CounterBoxState extends State<_CounterBox> {
  int count = 0;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: () => setState(() => count++),
      child: Text('${widget.label}:$count'),
    );
  }
}

void main() {
  testWidgets(
    'WorkspaceDeck preserves state across 0->1->0 switches with sequential fade (no overlap)',
    (tester) async {
      int active = 0;
      late StateSetter rebuild;

      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return WorkspaceDeck(
                activeIndex: active,
                upscalerChild: const _CounterBox(
                  key: ValueKey('up'),
                  label: 'UP',
                ),
                audioChild: const _CounterBox(
                  key: ValueKey('aud'),
                  label: 'AUD',
                ),
              );
            },
          ),
        ),
      );

      // Increment Upscaler state
      await tester.tap(find.text('UP:0'));
      await tester.pump();
      expect(find.text('UP:1'), findsOneWidget);

      // Switch to Audio Studio (0 -> 1)
      rebuild(() => active = 1);
      await tester.pump();
      // Mid-outgoing phase (~30ms): outgoing still fading, incoming opacity strictly 0 (zero double-exposure!)
      await tester.pump(const Duration(milliseconds: 30));
      final f0Out = tester.widget<FadeTransition>(find.byKey(const ValueKey('workspace-fade-0')));
      final f1Out = tester.widget<FadeTransition>(find.byKey(const ValueKey('workspace-fade-1')));
      expect(f0Out.opacity.value, greaterThan(0.01));
      expect(f1Out.opacity.value, equals(0.0));

      // Mid-incoming phase (~110ms): outgoing opacity strictly 0, incoming fading in!
      await tester.pump(const Duration(milliseconds: 80));
      expect(f0Out.opacity.value, equals(0.0));
      expect(f1Out.opacity.value, greaterThan(0.01));

      // Complete 160ms transition
      await tester.pumpAndSettle();
      await tester.tap(find.text('AUD:0'));
      await tester.pump();
      expect(find.text('AUD:1'), findsOneWidget);

      // Switch back (1 -> 0) and verify symmetric zero-overlap & both states survived
      rebuild(() => active = 0);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      final f0Back = tester.widget<FadeTransition>(find.byKey(const ValueKey('workspace-fade-0')));
      final f1Back = tester.widget<FadeTransition>(find.byKey(const ValueKey('workspace-fade-1')));
      expect(f1Back.opacity.value, greaterThan(0.01));
      expect(f0Back.opacity.value, equals(0.0));

      await tester.pumpAndSettle();
      expect(find.text('UP:1'), findsOneWidget);
    },
  );

  testWidgets('GlassPanel disables BackdropFilter by default and enables on opt-in', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Column(
          children: [
            GlassPanel(child: Text('docked')),
            GlassPanel(enableBlur: true, child: Text('floating')),
          ],
        ),
      ),
    );
    expect(find.byType(BackdropFilter), findsOneWidget);
  });

  test('AppPreferencesService persists dark mode, upscaler/audio defaults, and custom presets', () async {
    final dir = await Directory.systemTemp.createTemp('lumina_prefs_v2_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    final svc = AppPreferencesService(cacheDir: dir.path);
    const up = EnhancementSettings(
      performancePriority: PerformancePriority.quality,
      upscaleFactor: ScaleFactor.x4,
      videoCodec: VideoCodec.av1,
      videoCrf: 20,
      imageFormat: ImageFormatOut.webp,
    );
    const aud = AudioStudioSettings(
      mode: AudioProcessingMode.enhance,
      denoiseLevel: AudioDenoiseLevel.medium,
      lowCutHz: 80,
      clarityBoost: 0.35,
      loudnessNormEnabled: true,
      targetLufs: -16.0,
      remuxToSourceVideo: true,
    );
    final preset = SavedStudioPreset(
      id: 'p1',
      name: '4K Anime 60fps',
      scope: 'upscaler',
      payload: up.toDefaultsJson(),
    );

    await svc.save(
      AppPreferences(
        isDarkMode: false,
        english: true,
        compactHud: true,
        upscalerDefaults: up.toDefaultsJson(),
        audioDefaults: aud.toJson(),
        customPresets: [preset],
        windowBounds: const WindowBounds(
          x: 120,
          y: 80,
          width: 1440,
          height: 900,
          maximized: true,
        ).toJson(),
      ),
    );

    final loaded = await svc.load();
    expect(loaded.isDarkMode, isFalse);
    expect(loaded.english, isTrue);
    expect(loaded.compactHud, isTrue);
    final loadedBounds = WindowBounds.fromJson(loaded.windowBounds);
    expect(loadedBounds, isNotNull);
    expect(loadedBounds!.width, 1440);
    expect(loadedBounds.maximized, isTrue);
    expect(loaded.upscalerDefaults, isNotNull);
    final restoredUp =
        const EnhancementSettings().applyDefaultsJson(loaded.upscalerDefaults!);
    expect(restoredUp.performancePriority, PerformancePriority.quality);
    expect(restoredUp.upscaleFactor, ScaleFactor.x4);
    expect(restoredUp.videoCodec, VideoCodec.av1);
    expect(restoredUp.imageFormat, ImageFormatOut.webp);

    expect(loaded.audioDefaults, isNotNull);
    final restoredAud = AudioStudioSettings.fromJson(loaded.audioDefaults!);
    expect(restoredAud.mode, AudioProcessingMode.enhance);
    expect(restoredAud.denoiseLevel, AudioDenoiseLevel.medium);
    expect(restoredAud.lowCutHz, 80);
    expect(restoredAud.remuxToSourceVideo, isTrue);

    expect(loaded.customPresets.length, 1);
    expect(loaded.customPresets.first.name, '4K Anime 60fps');
  });

  test('EnhancementSettings video trim helpers & QueueTaskItem override', () {
    const base = EnhancementSettings();
    expect(base.hasActiveVideoTrim(30.0), isFalse);
    final trimmed = base.copyWith(trimStartSec: 4.0, trimEndSec: 12.5);
    expect(trimmed.hasActiveVideoTrim(30.0), isTrue);
    expect(trimmed.effectiveVideoDuration(30.0), closeTo(8.5, 0.01));
    expect(trimmed.copyWith(clearTrim: true).hasActiveVideoTrim(30.0), isFalse);

    const media = MediaSpec(
      path: 'demo.mp4',
      fileName: 'demo.mp4',
      kind: MediaKind.video,
      width: 1280,
      height: 720,
      fileSizeBytes: 1024,
      containerFormat: 'mp4',
      megapixels: 0.92,
      durationSecs: 30.0,
      fps: 24.0,
    );
    final task = QueueTaskItem(
      id: 't1',
      media: media,
      status: JobStatus.pending,
      settingsOverride: trimmed,
    );
    expect(task.settingsOverride?.trimStartSec, 4.0);
    expect(task.copyWith(clearSettingsOverride: true).settingsOverride, isNull);
  });

  test('VideoChunkResumeService inspects and purges orphaned .lumina_resume folders', () async {
    final dir = await Directory.systemTemp.createTemp('lumina_resume_clean_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;
    final jobDir = Directory('${dir.path}$sep.lumina_resume${sep}job_abc123');
    await jobDir.create(recursive: true);
    await File('${jobDir.path}${sep}chunk_0000.mp4').writeAsBytes(
      List<int>.filled(4096, 42),
    );

    final summary = await VideoChunkResumeService.inspectResumeCaches([dir.path]);
    expect(summary.jobCount, 1);
    expect(summary.totalBytes, 4096);

    final cleared = await VideoChunkResumeService.clearResumeCaches([dir.path]);
    expect(cleared.jobCount, 1);
    expect(cleared.totalBytes, 4096);

    final after = await VideoChunkResumeService.inspectResumeCaches([dir.path]);
    expect(after.isEmpty, isTrue);
  });

  test('AudioStudioService lossless video audio-remux (-c:v copy) preserves video stream', () async {
    final dir = await Directory.systemTemp.createTemp('lumina_aud_remux_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;
    final srcVideo = '${dir.path}${sep}clip.mp4';
    final gen = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i', 'testsrc2=s=160x120:r=24:d=2.0',
      '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=44100:duration=2.0',
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
      '-c:a', 'aac', '-b:a', '128k',
      srcVideo,
    ]);
    expect(gen.exitCode, 0, reason: 'ffmpeg fixture failed: ${gen.stderr}');

    final service = AudioStudioService();
    final spec = await service.probeAudioSource(srcVideo);
    expect(spec.isFromVideo, isTrue);

    final res = await service.processAudioTask(
      media: spec,
      settings: AudioStudioSettings(
        mode: AudioProcessingMode.enhance,
        denoiseLevel: AudioDenoiseLevel.light,
        lowCutHz: 80,
        remuxToSourceVideo: true,
        outputDir: dir.path,
      ),
      onProgress: (_, _) {},
      isCancelled: () => false,
    );

    expect(res.outputPaths.length, 1);
    final outPath = res.outputPaths.first;
    expect(outPath.endsWith('.mp4'), isTrue);
    expect(File(outPath).existsSync(), isTrue);

    // Probe remuxed video with ffprobe to confirm both h264 video and aac audio streams exist
    final probe = await Process.run('ffprobe', [
      '-v', 'error',
      '-show_entries', 'stream=codec_type,codec_name',
      '-of', 'default=noprint_wrappers=1',
      outPath,
    ]);
    expect(probe.exitCode, 0);
    final outText = probe.stdout.toString();
    expect(outText, contains('codec_type=video'));
    expect(outText, contains('codec_name=h264'));
    expect(outText, contains('codec_type=audio'));
    expect(outText, contains('codec_name=aac'));
  });

  testWidgets('LuminaToast renders optional action button and invokes callback', (
    tester,
  ) async {
    bool clicked = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () {
                LuminaToast.show(
                  context,
                  '导出完成',
                  tone: LuminaToastTone.success,
                  actionLabel: '打开目录',
                  onAction: () => clicked = true,
                );
              },
              child: const Text('trigger'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('trigger'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('打开目录'), findsOneWidget);
    await tester.tap(find.text('打开目录'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(clicked, isTrue);
  });
}
