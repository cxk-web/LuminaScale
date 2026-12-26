import 'package:lumina_scale/features/history/history_sheet.dart';
import 'dart:io';
import 'dart:convert';
import 'package:lumina_scale/features/model_hub/model_hub_sheet.dart';
import 'package:lumina_scale/core/widgets/hud_language.dart';
import 'package:lumina_scale/core/widgets/translations.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lumina_scale/core/services/app_preferences_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumina_scale/core/ffi/lumina_ncnn_ffi.dart';
import 'package:lumina_scale/core/models/media_models.dart';
import 'package:lumina_scale/core/services/device_diagnostics_service.dart';
import 'package:lumina_scale/core/services/lumina_service.dart';
import 'package:lumina_scale/core/theme/lumina_theme.dart';
import 'package:lumina_scale/core/widgets/theme_reveal_overlay.dart';
import 'package:lumina_scale/features/device_check/device_check_dialog.dart';
import 'package:lumina_scale/features/workbench/workbench_page.dart';
import 'package:lumina_scale/features/workbench/output_controls.dart';

class _TestPreferences extends AppPreferencesService {
  AppPreferences saved = const AppPreferences();
  @override
  Future<AppPreferences> load() async => saved;
  @override
  Future<void> save(AppPreferences value) async { saved = value; }
}

void expectEnglish(WidgetTester tester) {
  final han = RegExp(r'[一-龥]');
  final labels = <String>[
    for (final text in tester.widgetList<RichText>(find.byType(RichText))) text.text.toPlainText(),
    for (final tip in tester.widgetList<Tooltip>(find.byType(Tooltip))) tip.message ?? '',
    for (final field in tester.widgetList<TextField>(find.byType(TextField))) ...[
      field.decoration?.hintText ?? '', field.decoration?.labelText ?? '',
    ],
  ];
  expect(labels.where(han.hasMatch), isEmpty);
}

void main() {
  test('English model catalog and worker errors', () {
    final manifest = jsonDecode(File('assets/models_manifest.json').readAsStringSync());
    for (final model in manifest['models']) {
      for (final field in ['name', 'description']) {
        expect(toEnglish(model[field]), isNot(matches(RegExp('[一-龥]'))));
      }
    }
    expect(toEnglish(r'源文件不存在：D:\视频\照片.png'), r'Source missing: D:\视频\照片.png');
    expect(toEnglish('OS Error: 拒绝访问。, errno = 5'), 'Access denied (errno = 5)');
    expect(toEnglish('处理失败：Vulkan 超分推理失败 (-8)'), 'Processing failed: Vulkan upscaling failed (-8)');
  });

  testWidgets('Rate, mute, MKV and texture controls update settings in English', (tester) async {
    var settings = const EnhancementSettings();
    await tester.pumpWidget(MaterialApp(
      builder: (_, child) => HudLanguage(english: true, child: child!),
      home: Scaffold(body: StatefulBuilder(builder: (_, update) => SizedBox(
        width: 285, child: ListView(children: [
          VideoRateControls(settings, (v) => update(() => settings = v)),
          TextureControls(settings.tuning,
              (v) => update(() => settings = settings.copyWith(tuning:v)),
              (_) {}, () {}, enabled:true),
        ]),
      ))),
    ));
    expectEnglish(tester);
    await tester.tap(find.text('Auto'));
    await tester.pumpAndSettle();
    expectEnglish(tester);
    await tester.enterText(find.byType(TextFormField), '12000');
    await tester.pump();
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(settings.videoKbps, 12000);
    await tester.tap(find.text('MOV'));
    await tester.pumpAndSettle();
    expect(settings.videoExtension,'mov');
    expect(settings.copyWith(compatibilityMode:true).videoExtension,'mp4');
    expect(settings.copyWith(videoCodec:VideoCodec.av1).videoExtension,'mp4');
    await tester.tap(find.text('MKV'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Mute'));
    await tester.pumpAndSettle();
    expect(settings.useMkv, isTrue);
    expect(settings.keepAudio, isFalse);
    await tester.tap(find.byType(Slider).first);
    await tester.pumpAndSettle();
    expect(settings.tuning.ai, closeTo(.5,.02));
    await tester.tap(find.byTooltip('Reset bitrate'));
    await tester.pumpAndSettle();
    expect(settings.videoKbps, 0);
    expect(settings.useMkv, isTrue);
  });

  testWidgets('English history uses the selected locale', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: LuminaTheme.dark(),
      locale: const Locale('en'),
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const [Locale('zh'), Locale('en')],
      builder: (_, child) => HudLanguage(english: true, child: child!),
      home: Scaffold(body: Dialog(child: HistorySheet(
        onCountChanged: (_) {}, onRequeuePath: (_) async {},
      ))),
    ));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('History'), findsOneWidget);
    expectEnglish(tester);
  });

  testWidgets('English model hub and custom dialog', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: LuminaTheme.dark(),
      builder: (_, child) => HudLanguage(english: true, child: child!),
      home: Scaffold(body: Dialog(child: ModelHubSheet(
        models: const [ModelEntryView(
          id: 'realesrgan-x4plus', name: 'Real-ESRGAN x4+ (经典实拍旗舰)',
          category: 'photo_sr', supportedScales: [2, 3, 4], nativeX3: false,
          sizeBytes: 5000000, recommendedPc: true, recommendedAndroid: false,
          qualityStars: 4, speedStars: 3, description: '通用超分',
        )],
        engineService: LuminaEngineService(), onSelectModel: (_) {},
        onModelsChanged: (_) {}, activeUpscaleId: '', activeInterpId: '',
      ))),
    ));
    await tester.pump(const Duration(milliseconds: 400));
    expectEnglish(tester);
    await tester.tap(find.text('Import'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Import custom ncnn model'), findsOneWidget);
    expectEnglish(tester);
  });
  final sampleVideo = QueueTaskItem(
    id: 'vid_1',
    status: JobStatus.pending,
    media: const MediaSpec(
      path: 'demo_anime.mp4',
      fileName: 'demo_anime.mp4',
      kind: MediaKind.video,
      fileSizeBytes: 150 * 1024 * 1024,
      containerFormat: 'mp4',
      width: 1920,
      height: 1080,
      megapixels: 2.0736,
      bitDepth: 10,
      videoCodec: 'hevc',
      audioCodec: 'aac',
      totalBitrateBps: 8000000,
      videoBitrateBps: 7800000,
      audioBitrateBps: 192000,
      fps: 23.976,
      isVfr: false,
      durationSecs: 185.0, // Long videos still use continuous streaming.
      frameCount: 4435,
    ),
  );

  testWidgets('HUD layout and language persist without losing the active video', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final prefs = _TestPreferences();
    Widget app() => MaterialApp(
      theme: LuminaTheme.dark(),
      home: WorkbenchPage(
        preferences: prefs,
        isDarkMode: true,
        onToggleTheme: () {},
        initialTasks: [sampleVideo],
        enableLiveTelemetry: false,
      ),
    );
    Future<void> settleUi() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }
    Future<void> tap(Finder target) async {
      await tester.tap(target);
      await settleUi();
    }
    await tester.pumpWidget(app());
    await settleUi();
    final fps = find.byKey(const ValueKey('target-fps'));
    await tester.ensureVisible(fps);
    await tester.enterText(fps, '85');
    await settleUi();
    await tap(find.byTooltip('设置'));
    await tap(find.byType(LuminaStudioSwitch).last);
    expect(prefs.saved.adaptiveEngine,isFalse);
    await tap(find.text('精简'));
    await tap(find.text('关于'));
    expect(find.text('cxk-web'), findsOneWidget);
    await tap(find.text('语言'));
    await tap(find.text('English'));
    expectEnglish(tester);
    await tap(find.byTooltip('Close settings'));
    expect(prefs.saved.compactHud && prefs.saved.english, isTrue);
    expect(find.text('Quick controls'), findsOneWidget);
    expect(find.textContaining('demo_anime.mp4'), findsWidgets);
    expect(tester.widget<TextField>(fps).controller!.text, '85');
    await tester.pumpWidget(const SizedBox.shrink());
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpWidget(app());
    await settleUi();
    expect(find.text('Quick controls'), findsOneWidget);
    await tap(find.byTooltip('Settings'));
    expect(find.text('Adaptive engine'), findsOneWidget);
    expect(prefs.saved.adaptiveEngine,isFalse);
    await tap(find.byType(LuminaStudioSwitch).last);
    expect(prefs.saved.adaptiveEngine,isTrue);
    await tap(find.byTooltip('Close settings'));
    await tap(find.text('Full mode'));
    expect(prefs.saved.compactHud, isFalse);
    expectEnglish(tester);
    tester.view.physicalSize = const Size(1440, 900);
    await settleUi();
    expectEnglish(tester);
  });

  testWidgets('Desktop 3-column workbench displays media specs and updates x2/x3/x4 storage gauge', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    bool isDark = true;
    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) {
          return MaterialApp(
            theme: LuminaTheme.light(),
            darkTheme: LuminaTheme.dark(),
            themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
            home: WorkbenchPage(
              isDarkMode: isDark,
              onToggleTheme: () => setState(() => isDark = !isDark),
              initialTasks: [sampleVideo],
              enableLiveTelemetry: false,
            ),
          );
        },
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('LuminaScale'), findsOneWidget);
    expect(find.textContaining('1920×1080'), findsWidgets);
    expect(find.textContaining('3840×2160'), findsWidgets); // default x2
    expect(find.textContaining('8.00 Mbps'), findsOneWidget);
    expect(find.textContaining('23.98 fps'), findsWidgets);
    expect(find.text('连续流式零临时帧'), findsOneWidget);
    expect(find.textContaining('30s分段缓存'), findsNothing);

    final quality = find.text('质量').first;
    final speed = find.text('速度').first;
    for (final label in [quality, find.text('2x').first]) {
      final rail = find.ancestor(of: label, matching: find.byType(Stack)).first;
      expect(tester.getCenter(label).dy, closeTo(tester.getCenter(rail).dy, .5));
    }
    await tester.dragFrom(tester.getCenter(quality),
        tester.getCenter(speed) - tester.getCenter(quality));
    await tester.pump(const Duration(milliseconds: 220));
    expect(find.text(PerformancePriority.speed.subtitle), findsOneWidget);

    // Tap x3 scale tier and verify target resolution updates to 5760x3240
    await tester.tap(find.text('3x').first);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('5760×3240'), findsWidgets);

    // Tap x4 scale tier and verify target resolution updates to 7680x4320
    await tester.tap(find.text('4x').first);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('7680×4320'), findsWidgets);

    // Slide horizontally across the scale rail from 4x back to 2x and verify resolution updates
    final fourXPos = tester.getCenter(find.text('4x').first);
    final twoXPos = tester.getCenter(find.text('2x').first);
    await tester.dragFrom(fourXPos, twoXPos - fourXPos);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('3840×2160'), findsWidgets);

    // Tap "关闭" (ScaleFactor.x1) on Super-Resolution selector -> keeps native 1920x1080
    await tester.tap(find.text('关闭').first);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('已关闭超分'), findsOneWidget);
    expect(find.textContaining('1920×1080 → 1920×1080'), findsWidgets);

    final field = find.byKey(const ValueKey('target-fps'));
    await tester.ensureVisible(field);
    await tester.enterText(field, '60');
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('23.98 → 60 fps'), findsOneWidget);
    expect(find.textContaining('→ 60.00 fps'), findsWidgets);
    await tester.ensureVisible(find.text('8x'));
    await tester.tap(find.text('8x'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('23.98 → 191.81 fps'), findsNWidgets(2));
    await tester.enterText(field, '12');
    await tester.pump();
    expect(find.text('源帧率已达标，保留原帧率'), findsOneWidget);
    await tester.tap(find.byTooltip('恢复倍率模式'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('23.98 → 191.81 fps'), findsNWidgets(2));
    await tester.tap(find.text('关闭').at(1));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('23.98 → 23.98 fps'), findsNWidgets(2));
    await tester.ensureVisible(find.text('一拍三'));
    await tester.tap(find.text('一拍三'));
    await tester.pump();
    expect(find.textContaining('每三帧'), findsOneWidget);

    // Verify top-right no longer shows redundant "| 自检" text
    expect(find.text('自检'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Compatibility locks video and explains the image fallback', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const settings = EnhancementSettings(
      compatibilityMode: true,
      videoCodec: VideoCodec.av1,
      imageFormat: ImageFormatOut.webp,
    );
    await tester.pumpWidget(MaterialApp(
      theme: LuminaTheme.light(),
      home: Scaffold(body: Column(children: [
        FormatControls(settings, true, (_) => fail('Locked codec changed')),
        FormatControls(settings, false, (_) => fail('Locked WebP changed')),
      ])),
    ));
    expect(find.byIcon(Icons.lock_outline), findsOneWidget);
    expect(find.textContaining('无损保留'), findsOneWidget);
    expect(find.textContaining('多数设备可硬解'), findsOneWidget);
    for (final label in ['AV1', 'H.265 (HEVC)', 'WebP','TIFF','BMP']) {
      await tester.tap(find.text(label));
      await tester.pump();
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('DeviceSelfCheckDialog renders MONOLITH telemetry and feature checklist cleanly', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final mockReport = DeviceDiagnosticsReport(
      checkedAt: DateTime(2026, 12, 23, 23, 15),
      gpus: const [
        NativeGpuDetail(
          gpuIndex: 0,
          gpuName: 'NVIDIA GeForce RTX 5060 Laptop GPU',
          vramBytes: 8 * 1024 * 1024 * 1024,
          deviceType: 0,
          isRecommended: true,
          recommendedTileSize: 512,
          supportFp16: true,
          supportInt8: true,
          supportCoopMatrix: true,
          apiVersion: (1 << 22) | (4 << 12),
          roughScore: 76,
        ),
      ],
      recommendedGpu: null,
      primaryGpuFallback: const NativeGpuInfo(
        gpuIndex: 0,
        gpuName: 'NVIDIA GeForce RTX 5060 Laptop GPU',
        vramBytes: 8 * 1024 * 1024 * 1024,
        vulkanAvailable: true,
        recommendedTileSize: 512,
        nativeLibraryLoaded: true,
      ),
      vramTotalBytes: 8 * 1024 * 1024 * 1024,
      vramFreeBytes: 6 * 1024 * 1024 * 1024,
      vramSource: 'nvidia-smi',
      ramTotalBytes: 16 * 1024 * 1024 * 1024,
      ramFreeBytes: 9 * 1024 * 1024 * 1024,
      cpuName: 'Intel(R) Core(TM) i7-14650HX',
      cpuCores: 24,
      gpuDriverVersion: '32.0.16.2112',
      ffmpegVersion: 'FFmpeg 9.1',
      ffprobeAvailable: true,
      hardwareEncoders: const ['hevc_nvenc', 'h264_nvenc', 'av1_nvenc'],
      nativeNcnnLoaded: true,
      modelsCacheDir: r'C:\models_cache',
      engineLines: const [
        EngineCheckLine(
          label: 'Vulkan / ncnn 加速',
          statusText: '可用 (Vulkan 1.4.0 · FP16)',
          severity: CheckSeverity.ready,
        ),
      ],
      features: const [
        FeatureCheckItem(
          name: '图片超分（实拍 / 通用）',
          statusText: '可用',
          severity: CheckSeverity.ready,
          detail: 'Real-ESRGAN x4+',
        ),
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: LuminaTheme.dark(),
        home: Scaffold(
          body: DeviceSelfCheckDialog(
            engineService: LuminaEngineService(),
            initialReport: mockReport,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('本机设备自检'), findsOneWidget);
    expect(find.textContaining('RTX 5060'), findsWidgets);
    expect(find.textContaining('i7-14650HX'), findsOneWidget);
    expect(find.text('功能自检'), findsOneWidget);
    await tester.pumpWidget(MaterialApp(
      theme: LuminaTheme.light(),
      home: HudLanguage(english: true, child: Scaffold(body: DeviceSelfCheckDialog(
        engineService: LuminaEngineService(), initialReport: mockReport,
      ))),
    ));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Device check'), findsOneWidget);
    expectEnglish(tester);
    expect(toEnglish(mockReport.toPlainTextReport()), isNot(matches(RegExp('[一-龥]'))));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Mobile Android viewport renders cleanly without overflow', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: LuminaTheme.dark(),
        home: WorkbenchPage(
          isDarkMode: true,
          onToggleTheme: () {},
          initialTasks: [sampleVideo],
          enableLiveTelemetry: false,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('LuminaScale'), findsOneWidget);
    expect(find.text('智能空间预估'), findsOneWidget);
    final field = find.byKey(const ValueKey('target-fps'));
    await tester.ensureVisible(field);
    await tester.enterText(field, '144');
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('23.98 → 144 fps'), findsOneWidget);
    await tester.ensureVisible(find.text('兼容模式'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('ThemeRevealScope triggers circular wavefront on every consecutive toggle', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final revealKey = GlobalKey<ThemeRevealScopeState>();
    bool isDark = true;

    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) {
          return MaterialApp(
            themeAnimationDuration: Duration.zero,
            themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
            darkTheme: LuminaTheme.dark(),
            theme: LuminaTheme.light(),
            builder: (ctx, child) => ThemeRevealScope(
              key: revealKey,
              child: child ?? const SizedBox.shrink(),
            ),
            home: Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () {
                    revealKey.currentState!.triggerThemeTransition(
                      origin: const Offset(760, 28),
                      toDark: !isDark,
                      applyThemeChange: () => setState(() => isDark = !isDark),
                    );
                  },
                  child: const Text('TOGGLE'),
                ),
              ),
            ),
          );
        },
      ),
    );
    await tester.pump();

    for (int i = 1; i <= 4; i++) {
      await tester.runAsync(() async {
        final future = revealKey.currentState!.triggerThemeTransition(
          origin: const Offset(760, 28),
          toDark: !isDark,
          applyThemeChange: () {},
        );
        // Pump one frame in case endOfFrame was awaited
        await tester.pump(const Duration(milliseconds: 16));
        await future;
      });
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        revealKey.currentState!.isRevealing,
        isTrue,
        reason: 'Toggle #$i should animate',
      );
      await tester.pump(const Duration(milliseconds: 520));
      expect(revealKey.currentState!.completedRevealCount, i);
      // Let post-frame snapshot disposal frame run
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('Release Performance button warns during active task and releases cleanly when idle', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // 1. Busy state: clicking "释放性能" must show reminder dialog before releasing
    final runningVideo = sampleVideo.copyWith(
      status: JobStatus.running,
      progress: 0.42,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: LuminaTheme.dark(),
        home: WorkbenchPage(
          isDarkMode: true,
          onToggleTheme: () {},
          initialTasks: [runningVideo],
          enableLiveTelemetry: false,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));

    final releaseBtn = find.byIcon(Icons.cleaning_services_rounded);
    expect(releaseBtn, findsOneWidget);
    await tester.tap(releaseBtn);
    await tester.pump(const Duration(milliseconds: 300));

    // Must remind user that a task is currently active
    expect(find.text('当前有任务正在运行'), findsOneWidget);
    expect(find.textContaining('demo_anime.mp4（42.0%）'), findsOneWidget);
    expect(find.text('继续运行'), findsOneWidget);
    expect(find.text('中止任务并释放'), findsOneWidget);

    // Choose "继续运行": dialog closes without interrupting
    await tester.tap(find.text('继续运行'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('当前有任务正在运行'), findsNothing);

    // Tap again and choose "中止任务并释放"
    await tester.tap(releaseBtn);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('中止任务并释放'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 900)),
    );
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.textContaining('已中止当前任务并'), findsOneWidget);

    // Clear first SnackBar before testing idle release
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 350));

    // 2. Now idle: tapping release button releases directly without dialog
    await tester.tap(releaseBtn);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 900)),
    );
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('当前有任务正在运行'), findsNothing);
    expect(find.textContaining('已释放性能'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('StudioSliderRow aligns TextureControls, sharpen, denoise, and indented moire sliders identically', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: LuminaTheme.dark(),
        home: Scaffold(
          body: SizedBox(
            width: 300,
            child: Column(
              children: [
                TextureControls(
                  const DetailTuning(ai: 0.75, texture: 0.60),
                  (_) {},
                  (_) {},
                  () {},
                  enabled: true,
                ),
                StudioSliderRow(
                  label: '锐化',
                  value: 0.17,
                  onChanged: (_) {},
                ),
                StudioSliderRow(
                  label: '轻度降噪',
                  value: 0.0,
                  onChanged: (_) {},
                ),
                StudioSliderRow(
                  label: '强度',
                  leadingIndent: 21,
                  subdued: true,
                  value: 0.30,
                  onChanged: (_) {},
                ),
              ],
            ),
          ),
        ),
      ),
    );
    final sliders = find.byType(Slider);
    expect(sliders, findsNWidgets(9));
    final firstRect = tester.getRect(sliders.at(0));
    for (int i = 1; i < 9; i++) {
      final rect = tester.getRect(sliders.at(i));
      expect(rect.left, closeTo(firstRect.left, 0.01));
      expect(rect.right, closeTo(firstRect.right, 0.01));
    }
    expect(tester.takeException(), isNull);
  });
}
