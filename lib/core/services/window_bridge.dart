import 'dart:ffi' as ffi;
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'android_media_bridge.dart';

/// Native Windows Runner bridge (`com.luminascale/window`) providing:
/// - Borderless Win11 caption drag, minimize, maximize/restore, close, DWM dark sync
/// - Native Win32 OLE Drag & Drop (`IDropTarget`) hover state & dropped UTF-8 paths
/// - Taskbar live progress (`ITaskbarList3`), completion flash (`FlashWindowEx`),
///   window bounds memory (`WINDOWPLACEMENT`), and clipboard image/file paste & copy.
/// Safely no-ops on Android and in headless Flutter widget tests.
enum TaskbarProgressState { none, indeterminate, normal, paused, error }

class WindowBounds {
  const WindowBounds({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.maximized,
  });

  final int x;
  final int y;
  final int width;
  final int height;
  final bool maximized;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'x': x,
        'y': y,
        'width': width,
        'height': height,
        'maximized': maximized,
      };

  static WindowBounds? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final x = (raw['x'] as num?)?.toInt();
    final y = (raw['y'] as num?)?.toInt();
    final w = (raw['width'] as num?)?.toInt();
    final h = (raw['height'] as num?)?.toInt();
    if (x == null || y == null || w == null || h == null) return null;
    if (w < 840 || h < 560) return null;
    return WindowBounds(
      x: x,
      y: y,
      width: w,
      height: h,
      maximized: raw['maximized'] == true,
    );
  }
}

class ClipboardMediaPayload {
  const ClipboardMediaPayload({
    required this.kind,
    this.imagePath,
    this.filePaths = const <String>[],
  });

  /// `'none'` | `'image'` | `'files'`
  final String kind;
  final String? imagePath;
  final List<String> filePaths;

  bool get isEmpty =>
      kind == 'none' ||
      (kind == 'image' && (imagePath == null || imagePath!.isEmpty)) ||
      (kind == 'files' && filePaths.isEmpty);
}

class WindowsWindowBridge {
  static const MethodChannel _channel = MethodChannel('com.luminascale/window');

  static final _kernel = ffi.DynamicLibrary.open('kernel32.dll');

  static int? diskFreeBytes(String outputDir) {
    if (!Platform.isWindows) return null;
    try {
      var dir = Directory(outputDir).absolute;
      while (!dir.existsSync()) {
        final parent = dir.parent;
        if (parent.path == dir.path) return null;
        dir = parent;
      }
      final query = _kernel.lookupFunction<
          ffi.Int32 Function(ffi.Pointer<Utf16>, ffi.Pointer<ffi.Uint64>,
              ffi.Pointer<ffi.Uint64>, ffi.Pointer<ffi.Uint64>),
          int Function(ffi.Pointer<Utf16>, ffi.Pointer<ffi.Uint64>,
              ffi.Pointer<ffi.Uint64>, ffi.Pointer<ffi.Uint64>)>('GetDiskFreeSpaceExW');
      return using<int?>((arena) {
        final available = arena<ffi.Uint64>();
        final path = dir.path.endsWith(Platform.pathSeparator)
            ? dir.path
            : '${dir.path}${Platform.pathSeparator}';
        final ok = query(path.toNativeUtf16(allocator: arena), available,
            ffi.nullptr, ffi.nullptr);
        return ok == 0 ? null : available.value;
      });
    } catch (_) {
      return null;
    }
  }

  static void attachListeners({
    required void Function(bool dragging) onDragStateChanged,
    required void Function(List<String> paths) onFilesDropped,
    required void Function(bool maximized) onMaximizeChanged,
    void Function()? onCloseRequested,
    void Function(WindowBounds bounds)? onBoundsChanged,
  }) {
    if (!Platform.isWindows) return;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'onDragStateChanged':
          onDragStateChanged(call.arguments == true);
        case 'onFilesDropped':
          final raw = call.arguments;
          if (raw is List) {
            onFilesDropped(raw.map((e) => e.toString()).toList());
          }
        case 'onMaximizeChanged':
          onMaximizeChanged(call.arguments == true);
        case 'onCloseRequested':
          onCloseRequested?.call();
        case 'onBoundsChanged':
          final parsed = WindowBounds.fromJson(call.arguments);
          if (parsed != null) onBoundsChanged?.call(parsed);
      }
    });
  }

  static void detachListeners() {
    if (!Platform.isWindows) return;
    _channel.setMethodCallHandler(null);
  }

  static Future<void> startDrag() async {
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<void>('startDrag');
    } catch (_) {}
  }

  static Future<void> minimize() async {
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<void>('minimize');
    } catch (_) {}
  }

  static Future<bool> toggleMaximize() async {
    if (!Platform.isWindows) return false;
    try {
      return await _channel.invokeMethod<bool>('toggleMaximize') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> close() async {
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<void>('close');
    } catch (_) {}
  }

  static Future<void> forceClose() async {
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<void>('forceClose');
    } catch (_) {}
  }

  static Future<void> setPreventClose(bool prevent) async {
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<void>('setPreventClose', prevent);
    } catch (_) {}
  }

  /// Opens Windows Explorer and highlights the exact file (handles spaces, `@`, `()`,
  /// commas, and Unicode paths reliably via native Win32 `SHOpenFolderAndSelectItems`).
  /// On Android, invokes native system share / open sheet via `FileProvider`.
  static Future<bool> revealInExplorer(String path) async {
    if (path.isEmpty) return false;
    if (Platform.isAndroid) {
      return AndroidMediaBridge.openOrShareFile(path);
    }
    if (!Platform.isWindows) return false;
    final normalized = File(path).absolute.path.replaceAll('/', '\\');
    try {
      final ok = await _channel.invokeMethod<bool>('revealInExplorer', normalized);
      if (ok == true) return true;
    } catch (_) {}
    // Fallback if channel unavailable
    try {
      final dir = File(normalized).parent.path;
      await Process.start('explorer.exe', [dir]);
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setDarkMode(bool isDark) async {
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<void>('setDarkMode', isDark);
    } catch (_) {}
  }

  static Future<void> setTaskbarProgress(
    TaskbarProgressState state, {
    double progress = 0.0,
  }) async {
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<void>('setTaskbarProgress', <String, dynamic>{
        'state': state.name,
        'progress': progress.clamp(0.0, 1.0),
      });
    } catch (_) {}
  }

  static Future<void> flashTaskbar() async {
    if (!Platform.isWindows) return;
    try {
      await _channel.invokeMethod<void>('flashTaskbar');
    } catch (_) {}
  }

  static Future<WindowBounds?> getWindowBounds() async {
    if (!Platform.isWindows) return null;
    try {
      final raw = await _channel.invokeMethod<dynamic>('getWindowBounds');
      return WindowBounds.fromJson(raw);
    } catch (_) {
      return null;
    }
  }

  static Future<bool> setWindowBounds(WindowBounds bounds) async {
    if (!Platform.isWindows) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'setWindowBounds',
            bounds.toJson(),
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<ClipboardMediaPayload> readClipboardMedia() async {
    if (!Platform.isWindows) {
      return const ClipboardMediaPayload(kind: 'none');
    }
    try {
      final raw = await _channel.invokeMethod<dynamic>('readClipboardMedia');
      if (raw is Map) {
        final kind = raw['kind']?.toString() ?? 'none';
        if (kind == 'image') {
          return ClipboardMediaPayload(
            kind: 'image',
            imagePath: raw['path']?.toString(),
          );
        }
        if (kind == 'files' && raw['paths'] is List) {
          return ClipboardMediaPayload(
            kind: 'files',
            filePaths: (raw['paths'] as List)
                .map((e) => e.toString())
                .where((e) => e.isNotEmpty)
                .toList(),
          );
        }
      }
    } catch (_) {}
    return const ClipboardMediaPayload(kind: 'none');
  }

  static Future<bool> copyImageFileToClipboard(String path) async {
    if (!Platform.isWindows || path.isEmpty) return false;
    final normalized = File(path).absolute.path.replaceAll('/', '\\');
    try {
      return await _channel.invokeMethod<bool>(
            'copyImageFileToClipboard',
            normalized,
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Opens an `https://` or `http://` URL in the user's default system browser.
  static Future<bool> openExternalUrl(String url) async {
    final trimmed = url.trim();
    if (!trimmed.startsWith('https://') && !trimmed.startsWith('http://')) {
      return false;
    }
    if (Platform.isWindows) {
      try {
        final ok = await _channel.invokeMethod<bool>('openExternalUrl', trimmed);
        if (ok == true) return true;
      } catch (_) {}
      try {
        await Process.start('cmd', ['/c', 'start', '', trimmed]);
        return true;
      } catch (_) {
        return false;
      }
    }
    if (Platform.isAndroid) {
      return AndroidMediaBridge.openExternalUrl(trimmed);
    }
    return false;
  }
}
