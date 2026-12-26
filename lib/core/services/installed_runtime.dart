import 'dart:io';

/// Installed builds carry a private toolchain; portable builds may use PATH.
abstract final class InstalledRuntime {
  static final String _home = File(Platform.resolvedExecutable).parent.path;
  static String _tool(String name) {
    if (Platform.isWindows) {
      final bundled = File('$_home\\tools\\$name.exe');
      if (bundled.existsSync()) return bundled.path;
    }
    return name;
  }

  static final ffmpeg = _tool('ffmpeg');
  static final ffprobe = _tool('ffprobe');

  static Directory? get cache {
    if (!Platform.isWindows ||
        !Directory('$_home\\starter_models').existsSync()) {
      return null;
    }
    final root = Platform.environment['LOCALAPPDATA'];
    if (root == null || root.isEmpty) return null;
    return Directory('$root\\LuminaScale\\models_cache')
      ..createSync(recursive: true);
  }

  /// Publish complete model/runtime directories from `starter_models/`.
  /// Supports ncnn packs (`.param`/`.bin`/`prompts.json`), ONNX packs (`.onnx`),
  /// RNNoise packs (`.rnnn`), and `.runtimes/` subdirectories (e.g. `onnxruntime`).
  /// A per-pack receipt remembers deliberate deletions across upgrades/reinstalls.
  static Future<void> prepare() async {
    final target = cache;
    if (target == null) return;
    final receipts = Directory('${target.parent.path}\\starter_receipts');
    await receipts.create(recursive: true);
    await for (final pack in Directory(
      '$_home\\starter_models',
    ).list(followLinks: false)) {
      if (pack is! Directory) continue;
      final name = pack.path.split(Platform.pathSeparator).last;
      if (name.contains('.__staging_')) continue;

      // Special case: `.runtimes` holds nested runtime subdirectories (e.g. `onnxruntime`)
      if (name == '.runtimes') {
        await _seedRuntimes(pack, target, receipts);
        continue;
      }

      final receipt = File('${receipts.path}\\$name');
      if (await receipt.exists()) continue;
      final dest = Directory('${target.path}\\$name');
      if (!await dest.exists()) {
        final tmp = await target.createTemp('.seed-');
        try {
          final param = <String>{}, bin = <String>{};
          int extraAssets = 0;
          await for (final src in pack.list(followLinks: false)) {
            if (src is! File || await src.length() == 0) continue;
            final file = src.uri.pathSegments.last;
            if (file.endsWith('.tmp')) continue;
            if (file.endsWith('.param')) {
              param.add(file.substring(0, file.length - 6));
            } else if (file.endsWith('.bin')) {
              bin.add(file.substring(0, file.length - 4));
            } else if (file == 'prompts.json' ||
                file.endsWith('.onnx') ||
                file.endsWith('.rnnn')) {
              extraAssets++;
            } else {
              continue;
            }
            await src.copy('${tmp.path}\\$file');
          }
          final hasValidNcnn =
              param.isNotEmpty &&
              param.containsAll(bin) &&
              bin.containsAll(param);
          final hasOnlyExtra = param.isEmpty && bin.isEmpty && extraAssets > 0;
          if (!hasValidNcnn && !hasOnlyExtra) {
            continue;
          }
          if (!await dest.exists()) await tmp.rename(dest.path);
        } finally {
          if (await tmp.exists()) await tmp.delete(recursive: true);
        }
      }
      await receipt.create();
    }
  }

  static Future<void> _seedRuntimes(
    Directory starterRuntimes,
    Directory targetCache,
    Directory receipts,
  ) async {
    final targetRuntimes = Directory('${targetCache.path}\\.runtimes');
    await targetRuntimes.create(recursive: true);
    await for (final sub in starterRuntimes.list(followLinks: false)) {
      if (sub is! Directory) continue;
      final subName = sub.path.split(Platform.pathSeparator).last;
      final receipt = File('${receipts.path}\\runtime_$subName');
      if (await receipt.exists()) continue;
      final dest = Directory('${targetRuntimes.path}\\$subName');
      if (!await dest.exists()) {
        final tmp = await targetRuntimes.createTemp('.seed-rt-');
        try {
          int copied = 0;
          await for (final src in sub.list(followLinks: false)) {
            if (src is! File || await src.length() == 0) continue;
            final file = src.uri.pathSegments.last;
            if (!file.toLowerCase().endsWith('.dll')) continue;
            await src.copy('${tmp.path}\\$file');
            copied++;
          }
          if (copied == 0) continue;
          if (!await dest.exists()) await tmp.rename(dest.path);
        } finally {
          if (await tmp.exists()) await tmp.delete(recursive: true);
        }
      }
      await receipt.create();
    }
  }
}
