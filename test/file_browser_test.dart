import 'package:lumina_scale/core/widgets/hud_language.dart';

import 'dart:io';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:lumina_scale/features/file_browser/video_preview.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lumina_scale/core/services/lumina_service.dart';
import 'package:lumina_scale/core/theme/lumina_theme.dart';
import 'package:lumina_scale/features/file_browser/lumina_file_browser_dialog.dart';

class _PreviewService extends LuminaEngineService {
  int active = 0, peak = 0, calls = 0;
  @override
  Future<String?> extractVideoPreviewFrame(
    String videoPath, {
    double? positionSecs,
    int? thumbnailWidth,
  }) async {
    calls++;
    active++;
    if (active > peak) peak = active;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    active--;
    return null;
  }
}

void main() {
  testWidgets('Grid double-click opens an image without losing selection', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('lumina_grid_');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/pixel.png').writeAsBytesSync(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      ),
    );
    File('${dir.path}/pixel.png').copySync('${dir.path}/second.png');
    File('${dir.path}/skip.mp4').createSync();
    bool ready = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LuminaFileBrowserDialog(
            initialDirectory: dir.path,
            service: _PreviewService(),
            onDirectoryChanged: (_) => ready = true,
          ),
        ),
      ),
    );
    for (int i = 0; i < 60 && !ready; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    final tile = find.text('pixel.png');
    await tester.tap(tile);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    await tester.tap(tile);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await tester.tap(find.byTooltip('放大'));
    await tester.pump();
    expect(
      tester
          .widget<InteractiveViewer>(find.byType(InteractiveViewer))
          .transformationController!
          .value
          .getMaxScaleOnAxis(),
      greaterThan(1),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(Dialog).last,
        matching: find.text('second.png'),
      ),
      findsOneWidget,
    );
    expect(
      tester
          .widget<InteractiveViewer>(find.byType(InteractiveViewer))
          .transformationController!
          .value
          .getMaxScaleOnAxis(),
      1,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(Dialog).last,
        matching: find.text('pixel.png'),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('关闭预览'));
    await tester.pumpAndSettle();
    expect(find.text('批量导入 (1)'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  for (final (narrow, english) in [
    (true, false),
    (false, false),
    (true, true),
    (false, true),
  ]) {
    testWidgets(
      'Browser virtualizes files, searches and imports multiple items (compact=$narrow, english=$english)',
      (tester) async {
        tester.view.physicalSize = narrow
            ? const Size(390, 844)
            : const Size(1360, 850);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final dir = Directory.systemTemp.createTempSync('lumina_browser_');
        addTearDown(() => dir.deleteSync(recursive: true));
        if (!narrow) {
          for (int i = 0; i < 1000; i++) {
            File('${dir.path}/extra$i.mp4').createSync();
          }
        }
        for (int i = 0; i < 150; i++) {
          File('${dir.path}/clip$i.mp4').writeAsStringSync('abc');
        }
        File('${dir.path}/ignore.txt').createSync();
        final engine = _PreviewService();
        List<String>? result;
        String? visited;
        await tester.pumpWidget(
          MaterialApp(
            builder: (_, child) => HudLanguage(english: english, child: child!),
            theme: narrow ? LuminaTheme.light() : LuminaTheme.dark(),
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async {
                    result = await showDialog<List<String>>(
                      context: context,
                      builder: (_) => LuminaFileBrowserDialog(
                        initialDirectory: dir.path,
                        service: engine,
                        onDirectoryChanged: (path) => visited = path,
                      ),
                    );
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        for (int i = 0; i < 60 && visited == null; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        expect(visited, dir.path);
        expect(find.text(english ? 'Browse' : '系统弹窗'), findsOneWidget);
        expect(engine.peak, 2);
        expect(engine.calls, lessThan(150));
        await tester.tap(find.text(english ? 'Size' : '大小'));
        await tester.pump();
        await tester.tap(find.text(english ? 'Select all' : '全选当前'));
        await tester.pump();
        expect(
          find.text(
            english
                ? 'Import (${narrow ? 150 : 1150})'
                : '批量导入 (${narrow ? 150 : 1150})',
          ),
          findsOneWidget,
        );
        await tester.tap(find.text(english ? 'Clear' : '清空选择'));
        await tester.pump();
        await tester.tap(find.text(english ? 'Photos' : '图片').last);
        await tester.pump();
        expect(
          find.text(english ? 'No matching files' : '没有匹配的素材'),
          findsOneWidget,
        );
        await tester.tap(find.text(english ? 'Videos' : '视频').last);
        await tester.pump();
        await tester.tap(find.byTooltip(english ? 'List' : '列表视图'));
        await tester.pump();
        await tester.enterText(find.byType(TextField).last, 'clip14');
        await tester.pump();
        await tester.tap(find.text(english ? 'Select all' : '全选当前'));
        await tester.pump();
        expect(
          find.text(english ? 'Selected 11 items · 33 B' : '已选 11 项 · 33 B'),
          findsOneWidget,
        );
        await tester.tap(find.text(english ? 'Clear' : '清空选择'));
        await tester.pump();
        await tester.enterText(find.byType(TextField).last, 'clip149');
        await tester.pump();
        final item = find.text('clip149.mp4');
        await tester.tap(item);
        await tester.pump(const Duration(milliseconds: 80));
        await tester.tap(item);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump();
        expect(find.byType(VideoPreview), findsOneWidget);
        await tester.tap(find.byTooltip(english ? 'Close preview' : '关闭预览'));
        await tester.pumpAndSettle();
        expect(find.text(english ? 'Import (1)' : '批量导入 (1)'), findsNothing);
        await tester.tap(item);
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump();
        await tester.tap(find.text(english ? 'Import (1)' : '批量导入 (1)'));
        await tester.pumpAndSettle();
        expect(result?.single, endsWith('clip149.mp4'));
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('Prewarmed directory renders on Frame 0 and selects on 0ms single click', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('lumina_prewarm_');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/instant.png').writeAsBytesSync(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      ),
    );
    await tester.runAsync(() async {
      LuminaFileBrowserDialog.prewarm(dir.path);
      await Future<void>.delayed(const Duration(milliseconds: 120));
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LuminaFileBrowserDialog(
            initialDirectory: dir.path,
            service: _PreviewService(),
          ),
        ),
      ),
    );
    // Frame 0: already displays directory item without loading placeholder!
    expect(find.text('正在读取目录…'), findsNothing);
    expect(find.text('instant.png'), findsOneWidget);

    // Zero-delay single click (no 300ms double-tap arena wait needed!)
    await tester.tap(find.text('instant.png'));
    await tester.pump();
    expect(find.text('批量导入 (1)'), findsOneWidget);
    // Flush the 320ms double-tap reset timer cleanly before test teardown.
    await tester.pump(const Duration(milliseconds: 350));
    expect(tester.takeException(), isNull);
  });
}
