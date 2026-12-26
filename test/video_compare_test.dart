import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_scale/core/models/media_models.dart';
import 'package:lumina_scale/core/theme/lumina_theme.dart';
import 'package:lumina_scale/core/widgets/hud_language.dart';
import 'package:lumina_scale/features/compare_viewer/split_compare_viewer.dart';
import 'package:lumina_scale/features/compare_viewer/synced_video_compare.dart';
import 'package:lumina_scale/features/compare_viewer/video_player_controls.dart';
import 'package:lumina_scale/features/file_browser/video_preview.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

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
  for (final (width, english, dark) in [
    (1200.0, false, true),
    (1200.0, true, false),
    (390.0, false, true),
    (390.0, true, false),
  ]) {
    testWidgets(
      'LuminaVideoControlBar aligns controls flush left/right with zero overflow (w=$width, en=$english, dark=$dark)',
      (tester) async {
        tester.view.physicalSize = Size(width, 400);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        bool playing = false;
        double volume = 75.0;
        bool fullscreen = false;
        int positionMs = 42000;

        await tester.pumpWidget(
          MaterialApp(
            theme: dark ? LuminaTheme.dark() : LuminaTheme.light(),
            builder: (_, child) => HudLanguage(english: english, child: child!),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: StatefulBuilder(
                  builder: (_, setState) => LuminaVideoControlBar(
                    positionMs: positionMs,
                    durationMs: 42000,
                    playing: playing,
                    volume: volume,
                    fullscreen: fullscreen,
                    isDualSynced: true,
                    onTogglePlay: () => setState(() => playing = !playing),
                    onSeekChanged: (v) =>
                        setState(() => positionMs = v.round()),
                    onSeekEnd: (v) => setState(() => positionMs = v.round()),
                    onVolumeChanged: (v) => setState(() => volume = v),
                    onToggleMute: () =>
                        setState(() => volume = volume > 0 ? 0 : 75),
                    onToggleFullscreen: () =>
                        setState(() => fullscreen = !fullscreen),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        if (english) _expectNoChinese(tester);

        // Verify left-anchored play button and right-anchored fullscreen button
        final playRect = tester.getRect(
          find.byTooltip(english ? 'Play' : '播放'),
        );
        final fsRect = tester.getRect(
          find.byTooltip(english ? 'Fullscreen' : '全屏'),
        );
        expect(playRect.left, lessThan(30));
        expect(width - fsRect.right, lessThan(30));

        // On desktop width, verify 75% sits tightly beside the volume slider (not separated by a void)
        if (width >= 500) {
          final pctRect = tester.getRect(find.text('75%'));
          final muteRect = tester.getRect(
            find.byTooltip(english ? 'Mute' : '静音'),
          );
          expect(pctRect.left - muteRect.right, lessThan(130));
          expect(fsRect.left - pctRect.right, lessThan(32));
          expect(
            find.text(english ? 'Synced' : '双路同步'),
            findsOneWidget,
          );
        }

        // Toggle play, mute, fullscreen
        await tester.tap(find.byTooltip(english ? 'Play' : '播放'));
        await tester.pump();
        expect(find.byTooltip(english ? 'Pause' : '暂停'), findsOneWidget);

        await tester.tap(find.byTooltip(english ? 'Mute' : '静音'));
        await tester.pump();
        expect(find.byTooltip(english ? 'Unmute' : '取消静音'), findsOneWidget);

        await tester.tap(find.byTooltip(english ? 'Fullscreen' : '全屏'));
        await tester.pump();
        expect(
          find.byTooltip(english ? 'Exit fullscreen' : '退出全屏'),
          findsOneWidget,
        );
        if (english) _expectNoChinese(tester);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('FullscreenVideoComparePage syncs split fraction & bilingual UI', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 760);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final ctrl = SyncedVideoCompareController(
      beforePath: 'src.mp4',
      afterPath: 'out.mp4',
      initialSplitFraction: 0.5,
      initialVolume: 65,
    );
    addTearDown(ctrl.dispose);

    for (final english in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: LuminaTheme.dark(),
          builder: (_, child) => HudLanguage(english: english, child: child!),
          home: FullscreenVideoComparePage(
            controller: ctrl,
            title: 'sample_clip.mp4',
            resolutionText: '1920×1080 → 3840×2160',
            fpsText: '24.00 → 60.00 fps',
          ),
        ),
      );
      await tester.pump();

      if (english) _expectNoChinese(tester);
      expect(find.text('sample_clip.mp4'), findsOneWidget);
      expect(find.text('1920×1080 → 3840×2160'), findsOneWidget);

      await tester.tap(find.text(english ? 'Source' : '原片').first);
      await tester.pump();
      expect(ctrl.splitFraction, closeTo(0.96, 0.01));

      await tester.tap(find.text(english ? 'Result' : 'AI成品').first);
      await tester.pump();
      expect(ctrl.splitFraction, closeTo(0.04, 0.01));

      await tester.tap(find.text('50/50'));
      await tester.pump();
      expect(ctrl.splitFraction, closeTo(0.50, 0.01));

      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('VideoPreview renders clean header and controls without overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: LuminaTheme.dark(),
        builder: (_, child) => HudLanguage(english: true, child: child!),
        home: const Scaffold(
          body: VideoPreview(path: 'nonexistent.mp4', name: 'demo_preview.mp4'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('demo_preview.mp4'), findsOneWidget);
    _expectNoChinese(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  test(
    'Real libmpv dual-video sync: play/pause/seek synced and strictly single audio track',
    () async {
      final libmpvFile = File('build/windows/x64/runner/Release/libmpv-2.dll');
      if (!Platform.isWindows || !libmpvFile.existsSync()) return;

      final tmp = Directory.systemTemp.createTempSync('lumina_dual_sync_');
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final srcPath = '${tmp.path}${Platform.pathSeparator}source.mp4';
      final outPath = '${tmp.path}${Platform.pathSeparator}result.mp4';

      Future<void> genClip(String path, String size, String color) async {
        final r = await Process.run('ffmpeg', [
          '-y',
          '-f', 'lavfi', '-i', 'testsrc=duration=4:size=$size:rate=24',
          '-f', 'lavfi', '-i', 'sine=frequency=440:duration=4',
          '-vf', 'eq=brightness=$color',
          '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
          '-c:a', 'aac', '-b:a', '96k',
          path,
        ]);
        expect(r.exitCode, 0, reason: 'ffmpeg failed: ${r.stderr}');
      }

      await genClip(srcPath, '320x180', '0.0');
      await genClip(outPath, '640x360', '0.08');

      MediaKit.ensureInitialized(libmpv: libmpvFile.absolute.path);
      final ctrl = SyncedVideoCompareController(
        beforePath: srcPath,
        afterPath: outPath,
        initialVolume: 68,
      );
      addTearDown(ctrl.dispose);

      ctrl.initialize(attachVideoOutput: false);

      // Wait for both real mpv players to decode metadata & first frame
      for (int i = 0; i < 80 && !ctrl.ready && !ctrl.failed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(ctrl.failed, isFalse);
      expect(ctrl.ready, isTrue);
      expect(ctrl.isDual, isTrue);
      expect(ctrl.durationMs, greaterThan(3500));

      // Verify strictly single audio track: primary=68, secondary=0 (strictly muted)
      expect(ctrl.primaryVolume, closeTo(68.0, 1.0));
      expect(ctrl.secondaryVolume, 0.0);

      // Synced play
      ctrl.play();
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(ctrl.primaryPlaying, isTrue);
      expect(ctrl.secondaryPlaying, isTrue);
      expect(ctrl.primaryPositionMs, greaterThan(300));
      expect(
        (ctrl.primaryPositionMs - ctrl.secondaryPositionMs).abs(),
        lessThan(300),
      );
      // Secondary must STILL be strictly muted while playing
      expect(ctrl.secondaryVolume, 0.0);

      // Volume change affects ONLY primary
      ctrl.setVolume(45);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(ctrl.primaryVolume, closeTo(45.0, 1.0));
      expect(ctrl.secondaryVolume, 0.0);

      // Synced seek to 2.4s
      ctrl.seekToMs(2400);
      await Future<void>.delayed(const Duration(milliseconds: 450));
      expect(ctrl.primaryPositionMs, greaterThan(2000));
      expect(
        (ctrl.primaryPositionMs - ctrl.secondaryPositionMs).abs(),
        lessThan(300),
      );

      // Synced pause snaps both cleanly
      ctrl.pause();
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(ctrl.primaryPlaying, isFalse);
      expect(ctrl.secondaryPlaying, isFalse);
      expect(
        (ctrl.primaryPositionMs - ctrl.secondaryPositionMs).abs(),
        lessThan(180),
      );
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  testWidgets(
    'SplitCompareViewer: 1:1 instant zoom toggles cleanly, divider tracks pointer 1:1 even when zoomed, bilingual OK',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      int regionCalls = 0;
      const task = QueueTaskItem(
        id: 't1',
        status: JobStatus.pending,
        media: MediaSpec(
          path: 'missing_sample.png',
          fileName: 'sample_portrait.png',
          kind: MediaKind.image,
          fileSizeBytes: 1024 * 1024,
          containerFormat: 'PNG',
          width: 1920,
          height: 1080,
          megapixels: 2.0736,
        ),
      );
      const settings = EnhancementSettings(upscaleFactor: ScaleFactor.x2);

      for (final english in [false, true]) {
        regionCalls = 0;
        await tester.pumpWidget(
          MaterialApp(
            theme: LuminaTheme.dark(),
            builder: (_, child) => HudLanguage(english: english, child: child!),
            home: Scaffold(
              body: SizedBox(
                width: 1000,
                height: 640,
                child: SplitCompareViewer(
                  selectedTask: task,
                  settings: settings,
                  estimate: null,
                  onPickFiles: () {},
                  onRegion: (_) => regionCalls++,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        if (english) _expectNoChinese(tester);

        // 1. Clicking "1:1" zooms immediately on the existing image WITHOUT triggering slow backend crop inference!
        expect(find.text('1:1'), findsOneWidget);
        await tester.tap(find.text('1:1'));
        await tester.pump();
        expect(regionCalls, 0);
        expect(find.text(english ? 'Fit' : '适应'), findsOneWidget);

        final iv = tester.widget<InteractiveViewer>(
          find.byType(InteractiveViewer),
        );
        expect(iv.transformationController!.value.getMaxScaleOnAxis(), greaterThan(1.8));
        expect(iv.panEnabled, isTrue);

        // 2. While zoomed in, dragging the center split divider handle follows the cursor 1:1 with zero deadzone!
        final handle = find.byIcon(Icons.compare_arrows_rounded);
        final startCenter = tester.getCenter(handle);
        expect(startCenter.dx, closeTo(500.0, 2.0));

        final gesture = await tester.startGesture(startCenter);
        await gesture.moveBy(const Offset(150, 0));
        await tester.pump();
        expect(tester.getCenter(handle).dx, closeTo(650.0, 2.0));

        await gesture.moveBy(const Offset(-300, 0));
        await tester.pump();
        expect(tester.getCenter(handle).dx, closeTo(350.0, 2.0));
        await gesture.up();
        await tester.pump();

        // 3. Clicking "适应" / "Fit" resets smoothly back to 1.0x
        await tester.tap(find.text(english ? 'Fit' : '适应'));
        await tester.pump();
        expect(
          iv.transformationController!.value.getMaxScaleOnAxis(),
          closeTo(1.0, 0.01),
        );
        expect(find.text('1:1'), findsOneWidget);

        // 4. Quick snap Source/Result go full 0%..100%
        await tester.tap(find.text(english ? 'Source' : '原图').first);
        await tester.pump();
        expect(tester.getCenter(handle).dx, greaterThan(970.0));

        await tester.tap(find.text(english ? 'Result' : 'AI成品').first);
        await tester.pump();
        expect(tester.getCenter(handle).dx, lessThan(30.0));

        await tester.tap(find.text('50/50'));
        await tester.pump();
        expect(tester.getCenter(handle).dx, closeTo(500.0, 2.0));

        // 5. Optional "局部精算" / "HQ Crop" button invokes onRegion explicitly when desired
        await tester.tap(find.text(english ? 'HQ Crop' : '局部精算'));
        await tester.pump();
        expect(regionCalls, 1);

        if (english) _expectNoChinese(tester);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'SplitCompareViewer exposes cancel button during preview and close button when preview active (ZH & EN)',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final tmp = Directory.systemTemp.createTempSync('lumina_cancel_prev_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final fakeImg = File('${tmp.path}${Platform.pathSeparator}after.png')
        ..writeAsBytesSync(const [0]);

      const task = QueueTaskItem(
        id: 't_cancel',
        status: JobStatus.pending,
        media: MediaSpec(
          path: 'missing.png',
          fileName: 'sample.png',
          kind: MediaKind.image,
          fileSizeBytes: 512,
          containerFormat: 'PNG',
          width: 1280,
          height: 720,
          megapixels: 0.92,
        ),
      );
      const settings = EnhancementSettings(upscaleFactor: ScaleFactor.x2);

      for (final english in [false, true]) {
        int cancelCount = 0;

        // 1. Running preview: both top bar pill and bottom progress HUD expose Cancel
        await tester.pumpWidget(
          MaterialApp(
            theme: LuminaTheme.dark(),
            builder: (_, child) => HudLanguage(english: english, child: child!),
            home: Scaffold(
              body: SplitCompareViewer(
                selectedTask: task,
                settings: settings,
                estimate: null,
                onPickFiles: () {},
                isPreviewRunning: true,
                onRunAiPreview: () {},
                onCancelAiPreview: () => cancelCount++,
              ),
            ),
          ),
        );
        await tester.pump();
        if (english) _expectNoChinese(tester);

        await tester.tap(find.text(english ? 'Cancel' : '取消对比').first);
        await tester.pump();
        expect(cancelCount, 1);

        await tester.tap(find.text(english ? 'Cancel' : '取消').last);
        await tester.pump();
        expect(cancelCount, 2);

        // 2. Generated static preview: toolbar exposes Close preview button
        await tester.pumpWidget(
          MaterialApp(
            theme: LuminaTheme.dark(),
            builder: (_, child) => HudLanguage(english: english, child: child!),
            home: Scaffold(
              body: SplitCompareViewer(
                selectedTask: task,
                settings: settings,
                estimate: null,
                onPickFiles: () {},
                isPreviewRunning: false,
                previewAfterPath: fakeImg.path,
                onRunAiPreview: () {},
                onCancelAiPreview: () => cancelCount++,
              ),
            ),
          ),
        );
        await tester.pump();
        if (english) _expectNoChinese(tester);

        await tester.tap(find.text(english ? 'Close preview' : '关闭对比'));
        await tester.pump();
        expect(cancelCount, 3);
        expect(tester.takeException(), isNull);
      }
    },
  );
}
