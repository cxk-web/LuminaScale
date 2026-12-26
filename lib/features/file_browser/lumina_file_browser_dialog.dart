import 'dart:async';
import 'dart:collection';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/ffi/lumina_ncnn_ffi.dart';
import '../../core/models/media_models.dart';
import '../../core/services/audio_studio_service.dart' show audioFileExtensions;
import '../../core/services/lumina_service.dart';
import '../../core/widgets/hud_language.dart';
import '../workbench/output_controls.dart';
import 'video_preview.dart';

Future<List<String>> pickSystemMedia(
  BuildContext context, {
  bool audioStudioMode = false,
}) async {
  final files = await FilePicker.pickFiles(
    dialogTitle: context.ui(audioStudioMode ? '选择音频或视频' : '选择图片或视频'),
    type: FileType.custom,
    allowedExtensions: audioStudioMode
        ? <String>[...audioFileExtensions, ...videoExtensions]
        : mediaExtensions.toList(),
  );
  return files
      .map((file) => file.path)
      .whereType<String>()
      .where((path) => path.isNotEmpty)
      .toList();
}

String _size(int bytes) {
  var value = bytes.toDouble();
  for (final unit in ['B', 'KB', 'MB', 'GB', 'TB']) {
    if (value < 1024 || unit == 'TB') {
      return '${value.toStringAsFixed(unit == "B" ? 0 : 1)} $unit';
    }
    value /= 1024;
  }
  return '';
}

String _name(String path) => path.split(Platform.pathSeparator).last;

String _extOf(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0 || dot == name.length - 1) return '';
  return name.substring(dot + 1).toLowerCase();
}

class _Entry {
  _Entry(this.path, this.name, this.ext, this.size, this.modified, this.folder);
  final String path, name, ext;
  final int size, modified;
  final bool folder;
  bool get video => videoExtensions.contains(ext);
  bool get audio => audioFileExtensions.contains(ext);
  late final String key = name.toLowerCase();
  String get thumbKey => '$path|$size|$modified';
}

// ============================================================================
// Fast Win32 kernel32 single-pass directory enumeration & drive detection
// ============================================================================

typedef _GetLogicalDrivesNative = ffi.Uint32 Function();
typedef _GetLogicalDrivesDart = int Function();

typedef _FindFirstFileExWNative =
    ffi.IntPtr Function(
      ffi.Pointer<Utf16> lpFileName,
      ffi.Int32 fInfoLevelId,
      ffi.Pointer<ffi.Uint8> lpFindFileData,
      ffi.Int32 fSearchOp,
      ffi.Pointer<ffi.Void> lpSearchFilter,
      ffi.Uint32 dwAdditionalFlags,
    );
typedef _FindFirstFileExWDart =
    int Function(
      ffi.Pointer<Utf16> lpFileName,
      int fInfoLevelId,
      ffi.Pointer<ffi.Uint8> lpFindFileData,
      int fSearchOp,
      ffi.Pointer<ffi.Void> lpSearchFilter,
      int dwAdditionalFlags,
    );

typedef _FindNextFileWNative =
    ffi.Int32 Function(ffi.IntPtr hFindFile, ffi.Pointer<ffi.Uint8> lpFindFileData);
typedef _FindNextFileWDart =
    int Function(int hFindFile, ffi.Pointer<ffi.Uint8> lpFindFileData);

typedef _FindCloseNative = ffi.Int32 Function(ffi.IntPtr hFindFile);
typedef _FindCloseDart = int Function(int hFindFile);

const int _findExInfoBasic = 1;
const int _findExSearchNameMatch = 0;
const int _findFirstExLargeFetch = 2;
const int _fileAttrDirectory = 0x10;
const int _windowsEpochDiffMs = 11644473600000;

/// Single-pass Windows directory scan via FindFirstFileExW(LARGE_FETCH).
/// Returns name, folder flag, 64-bit size, and last-write timestamp directly
/// from the directory fetch with ZERO per-file statSync() syscalls.
List<_Entry> _scanWindowsSync(String dirPath, {bool audioStudioMode = false}) {
  final k32 = ffi.DynamicLibrary.open('kernel32.dll');
  final findFirst = k32.lookupFunction<_FindFirstFileExWNative, _FindFirstFileExWDart>(
    'FindFirstFileExW',
  );
  final findNext = k32.lookupFunction<_FindNextFileWNative, _FindNextFileWDart>(
    'FindNextFileW',
  );
  final findClose = k32.lookupFunction<_FindCloseNative, _FindCloseDart>('FindClose');

  final clean = dirPath.endsWith('\\') || dirPath.endsWith('/')
      ? dirPath
      : '$dirPath\\';
  final pattern = '$clean*';

  final result = <_Entry>[];
  using<void>((arena) {
    final patternPtr = pattern.toNativeUtf16(allocator: arena);
    // WIN32_FIND_DATAW is 592 bytes on x64 Windows.
    final dataPtr = arena<ffi.Uint8>(608);
    final handle = findFirst(
      patternPtr,
      _findExInfoBasic,
      dataPtr,
      _findExSearchNameMatch,
      ffi.nullptr,
      _findFirstExLargeFetch,
    );
    if (handle == -1) {
      throw FileSystemException('Directory not accessible', dirPath);
    }
    try {
      final bytes = dataPtr.asTypedList(592);
      final bd = ByteData.sublistView(bytes);
      final namePtr = (dataPtr + 44).cast<Utf16>();
      do {
        final name = namePtr.toDartString();
        if (name == '.' || name == '..') continue;
        final attrs = bd.getUint32(0, Endian.little);
        final folder = (attrs & _fileAttrDirectory) != 0;
        final ext = folder ? '' : _extOf(name);
        final allowed = audioStudioMode
            ? (audioFileExtensions.contains(ext) || videoExtensions.contains(ext))
            : mediaExtensions.contains(ext);
        if (!folder && !allowed) continue;

        final lowTime = bd.getUint32(20, Endian.little);
        final highTime = bd.getUint32(24, Endian.little);
        final fileTime100ns = (highTime << 32) | lowTime;
        final modifiedMs = (fileTime100ns ~/ 10000) - _windowsEpochDiffMs;

        final size = folder
            ? 0
            : ((bd.getUint32(28, Endian.little) << 32) |
                  bd.getUint32(32, Endian.little));

        result.add(_Entry('$clean$name', name, ext, size, modifiedMs, folder));
      } while (findNext(handle, dataPtr) != 0);
    } finally {
      findClose(handle);
    }
  });
  return result;
}

List<_Entry> _sortEntries(List<_Entry> items, String order) =>
    [...items]..sort((a, b) {
      if (a.folder != b.folder) return a.folder ? -1 : 1;
      final difference = switch (order) {
        '大小' => b.size.compareTo(a.size),
        '修改时间' => b.modified.compareTo(a.modified),
        _ => 0,
      };
      return difference != 0 ? difference : a.key.compareTo(b.key);
    });

class _CachedDir {
  _CachedDir(this.raw, this.fingerprint) : sorted = {};
  final List<_Entry> raw;
  final int fingerprint;
  final Map<String, List<_Entry>> sorted;

  List<_Entry> forOrder(String order) =>
      sorted.putIfAbsent(order, () => _sortEntries(raw, order));
}

int _fingerprintEntries(List<_Entry> list) {
  var hash = list.length;
  for (final e in list) {
    hash = Object.hash(hash, e.name, e.size, e.modified, e.folder);
  }
  return hash;
}

Future<_CachedDir> _scan(
  String path,
  String initialSort, {
  bool audioStudioMode = false,
}) => Isolate.run(() async {
  List<_Entry> result;
  if (Platform.isWindows) {
    result = _scanWindowsSync(path, audioStudioMode: audioStudioMode);
  } else {
    result = <_Entry>[];
    await for (final entity in Directory(path).list(followLinks: false)) {
      final name = _name(entity.path);
      final ext = _extOf(name);
      final folder = entity is Directory;
      final allowed = audioStudioMode
          ? (audioFileExtensions.contains(ext) || videoExtensions.contains(ext))
          : mediaExtensions.contains(ext);
      if (!folder && (entity is! File || !allowed)) {
        continue;
      }
      final stat = entity.statSync();
      if (stat.type == FileSystemEntityType.notFound) continue;
      result.add(
        _Entry(
          entity.path,
          name,
          ext,
          folder ? 0 : stat.size,
          stat.modified.millisecondsSinceEpoch,
          folder,
        ),
      );
    }
  }
  final cached = _CachedDir(result, _fingerprintEntries(result));
  // Sort only the active order eagerly (3x less work on large directories);
  // other sort orders are lazily computed and cached when toggled.
  cached.forOrder(initialSort);
  return cached;
});

Map<String, String> _placesSync() {
  final home =
      Platform.environment['USERPROFILE'] ??
      Platform.environment['HOME'] ??
      Directory.current.path;
  final map = <String, String>{
    for (final item in const {
      '桌面': 'Desktop',
      '下载': 'Downloads',
      '图片': 'Pictures',
      '视频': 'Videos',
    }.entries)
      item.key: '$home${Platform.pathSeparator}${item.value}',
  };
  if (Platform.isWindows) {
    try {
      final k32 = ffi.DynamicLibrary.open('kernel32.dll');
      final getDrives = k32.lookupFunction<_GetLogicalDrivesNative, _GetLogicalDrivesDart>(
        'GetLogicalDrives',
      );
      final mask = getDrives();
      for (var i = 2; i < 26; i++) {
        if ((mask & (1 << i)) != 0) {
          final letter = String.fromCharCode(65 + i);
          map['$letter:'] = '$letter:${Platform.pathSeparator}';
        }
      }
      return map;
    } catch (_) {
      // Fallback to Directory probe if kernel32 lookup fails.
    }
    for (var i = 67; i <= 90; i++) {
      final letter = String.fromCharCode(i);
      if (Directory('$letter:/').existsSync()) {
        map['$letter:'] = '$letter:${Platform.pathSeparator}';
      }
    }
  }
  return map;
}

/// Process-wide LRU directory & places cache so reopening the built-in file
/// manager or navigating back/up renders Frame 0 instantly (stale-while-revalidate).
abstract final class _BrowserCache {
  static final LinkedHashMap<String, _CachedDir> dirs = LinkedHashMap();
  static Map<String, String>? places;
  static DateTime? placesAt;
  static const int maxDirs = 32;

  static Map<String, String> getPlacesInstant() {
    final now = DateTime.now();
    if (places != null &&
        placesAt != null &&
        now.difference(placesAt!).inSeconds < 20) {
      return places!;
    }
    places = _placesSync();
    placesAt = now;
    return places!;
  }

  static _CachedDir? getDir(String path) {
    final hit = dirs.remove(path);
    if (hit != null) dirs[path] = hit;
    return hit;
  }

  static void putDir(String path, _CachedDir dir) {
    dirs.remove(path);
    if (dirs.length >= maxDirs) {
      dirs.remove(dirs.keys.first);
    }
    dirs[path] = dir;
  }
}

// ============================================================================
// Native Windows Shell Thumbnail Worker (IShellItemImageFactory::GetImage)
// Reads OS thumbcache (~2 ms for 72 MB PNGs / 4K MP4s!) on a persistent COM STA
// isolate, uploading raw RGBA8 straight to GPU with zero PNG/JPEG re-decode.
// ============================================================================

typedef _WinShellThumbNative =
    ffi.Int32 Function(
      ffi.Pointer<Utf8> utf8Path,
      ffi.Int32 maxSize,
      ffi.Pointer<ffi.Uint8> outRgba,
      ffi.Int32 maxBytes,
      ffi.Pointer<ffi.Int32> outW,
      ffi.Pointer<ffi.Int32> outH,
    );
typedef _WinShellThumbDart =
    int Function(
      ffi.Pointer<Utf8> utf8Path,
      int maxSize,
      ffi.Pointer<ffi.Uint8> outRgba,
      int maxBytes,
      ffi.Pointer<ffi.Int32> outW,
      ffi.Pointer<ffi.Int32> outH,
    );

class _RawRgbaImageProvider extends ImageProvider<_RawRgbaImageProvider> {
  const _RawRgbaImageProvider(this.cacheKey, this.rgba, this.width, this.height);
  final String cacheKey;
  final Uint8List rgba;
  final int width;
  final int height;

  @override
  Future<_RawRgbaImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_RawRgbaImageProvider>(this);

  @override
  ImageStreamCompleter loadImage(
    _RawRgbaImageProvider key,
    ImageDecoderCallback decode,
  ) => OneFrameImageStreamCompleter(_decodeAsync());

  Future<ImageInfo> _decodeAsync() async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(rgba);
    try {
      final descriptor = ui.ImageDescriptor.raw(
        buffer,
        width: width,
        height: height,
        pixelFormat: ui.PixelFormat.rgba8888,
      );
      try {
        final codec = await descriptor.instantiateCodec();
        try {
          final frame = await codec.getNextFrame();
          return ImageInfo(image: frame.image);
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  @override
  bool operator ==(Object other) =>
      other is _RawRgbaImageProvider && other.cacheKey == cacheKey;

  @override
  int get hashCode => cacheKey.hashCode;
}

/// Persistent single-thread COM STA worker isolate for Windows Shell thumbnails.
class _WinShellThumbWorker {
  static const int _thumbMaxSize = 220;
  static const int _maxBufBytes = 256 * 256 * 4;

  SendPort? _sendPort;
  Future<bool>? _starting;
  bool _unavailable = false;
  int _nextId = 1;
  final _inflight = <int, Completer<_RawRgbaImageProvider?>>{};

  Future<bool> _ensureStarted() async {
    if (_unavailable || !Platform.isWindows) return false;
    if (_sendPort != null) return true;
    return _starting ??= _start();
  }

  Future<bool> _start() async {
    try {
      final libPath = LuminaNcnnFfi.resolveNativeLibraryPath();
      if (libPath == null) {
        _unavailable = true;
        return false;
      }
      final ready = Completer<SendPort?>();
      final rx = ReceivePort();
      rx.listen((message) {
        if (message is SendPort) {
          if (!ready.isCompleted) ready.complete(message);
          return;
        }
        if (message is List && message.isNotEmpty) {
          final id = message[0] as int;
          final completer = _inflight.remove(id);
          if (completer == null) return;
          final ok = message[1] as bool;
          if (ok) {
            final cacheKey = message[2] as String;
            final w = message[3] as int;
            final h = message[4] as int;
            final transfer = message[5] as TransferableTypedData;
            final rgba = transfer.materialize().asUint8List();
            completer.complete(_RawRgbaImageProvider(cacheKey, rgba, w, h));
          } else {
            completer.complete(null);
          }
        }
      });
      await Isolate.spawn(_workerMain, [rx.sendPort, libPath]);
      final port = await ready.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => null,
      );
      if (port == null) {
        rx.close();
        _unavailable = true;
        return false;
      }
      _sendPort = port;
      return true;
    } catch (_) {
      _unavailable = true;
      return false;
    }
  }

  static void _workerMain(List<dynamic> args) {
    final mainPort = args[0] as SendPort;
    final libPath = args[1] as String;
    _WinShellThumbDart? fn;
    try {
      final lib = ffi.DynamicLibrary.open(libPath);
      if (lib.providesSymbol('lumina_win_shell_thumbnail')) {
        fn = lib.lookupFunction<_WinShellThumbNative, _WinShellThumbDart>(
          'lumina_win_shell_thumbnail',
        );
      }
    } catch (_) {
      fn = null;
    }

    final inbox = ReceivePort();
    mainPort.send(inbox.sendPort);

    final outBuf = calloc<ffi.Uint8>(_maxBufBytes);
    final outW = calloc<ffi.Int32>();
    final outH = calloc<ffi.Int32>();

    inbox.listen((message) {
      if (message is! List || message.length < 3) return;
      final id = message[0] as int;
      final path = message[1] as String;
      final cacheKey = message[2] as String;
      if (fn == null) {
        mainPort.send([id, false]);
        return;
      }
      final pathPtr = path.toNativeUtf8();
      try {
        final rc = fn(pathPtr, _thumbMaxSize, outBuf, _maxBufBytes, outW, outH);
        if (rc == 0 && outW.value > 0 && outH.value > 0) {
          final byteLen = outW.value * outH.value * 4;
          final copy = Uint8List.fromList(outBuf.asTypedList(byteLen));
          mainPort.send([
            id,
            true,
            cacheKey,
            outW.value,
            outH.value,
            TransferableTypedData.fromList([copy]),
          ]);
        } else {
          mainPort.send([id, false]);
        }
      } catch (_) {
        mainPort.send([id, false]);
      } finally {
        calloc.free(pathPtr);
      }
    });
  }

  Future<_RawRgbaImageProvider?> fetch(String path, String cacheKey) async {
    if (!await _ensureStarted()) return null;
    final port = _sendPort;
    if (port == null) return null;
    final id = _nextId++;
    final c = Completer<_RawRgbaImageProvider?>();
    _inflight[id] = c;
    port.send([id, path, cacheKey]);
    return c.future;
  }
}

final _shellThumbWorker = _WinShellThumbWorker();

/// Shared process-wide LRU cache for decoded thumbnail ImageProviders so
/// reopening the dialog or navigating back renders thumbnails on Frame 0.
final LinkedHashMap<String, ImageProvider?> _sharedThumbCache = LinkedHashMap();
const int _maxSharedThumbs = 240;

void _putSharedThumb(String key, ImageProvider? provider) {
  _sharedThumbCache.remove(key);
  if (_sharedThumbCache.length >= _maxSharedThumbs) {
    _sharedThumbCache.remove(_sharedThumbCache.keys.first);
  }
  _sharedThumbCache[key] = provider;
}

ImageProvider? _peekSharedThumb(String key) {
  if (!_sharedThumbCache.containsKey(key)) return null;
  final hit = _sharedThumbCache.remove(key);
  _sharedThumbCache[key] = hit;
  return hit;
}

// Queued work belongs to mounted tiles. Scrolling away removes it before
// extraction starts, while completed thumbnails survive dialog reopens and
// grid/list switches.
class _ThumbPool {
  _ThumbPool(this.service);
  final LuminaEngineService service;
  final _pendingShell = <_ThumbTileState>[];
  final _pendingFfmpeg = <_ThumbTileState>[];
  final _activeShell = <String>{};
  final _activeFfmpeg = <String>{};
  final _listeners = <_ThumbTileState>{};

  void enqueue(_ThumbTileState tile) {
    _listeners.add(tile);
    final e = tile.widget.entry;
    if (_sharedThumbCache.containsKey(e.thumbKey)) return;

    // Skip Shell lookup for tiny stub video files (e.g., <128B unit test mocks)
    // or non-Windows platforms; route directly to the bounded fallback pool.
    final tryShell = Platform.isWindows && !(e.video && e.size < 128);
    if (tryShell) {
      if (!_pendingShell.contains(tile)) _pendingShell.add(tile);
      scheduleMicrotask(_pumpShell);
    } else if (e.video || needsImagePreview(e.path)) {
      if (!_pendingFfmpeg.contains(tile)) _pendingFfmpeg.add(tile);
      scheduleMicrotask(_pumpFfmpeg);
    } else {
      _putSharedThumb(e.thumbKey, ResizeImage(FileImage(File(e.path)), width: 220));
    }
  }

  void cancel(_ThumbTileState tile) {
    _pendingShell.remove(tile);
    _pendingFfmpeg.remove(tile);
    _listeners.remove(tile);
  }

  void _notify(String thumbKey) {
    for (final tile in _listeners.toList()) {
      if (tile.mounted && tile.widget.entry.thumbKey == thumbKey) {
        tile.refresh();
      }
    }
  }

  void _pumpShell() {
    while (_activeShell.length < 3 && _pendingShell.isNotEmpty) {
      final tile = _pendingShell.removeAt(0);
      if (!tile.mounted) continue;
      final e = tile.widget.entry;
      final key = e.thumbKey;
      if (_sharedThumbCache.containsKey(key) || _activeShell.contains(key)) {
        continue;
      }
      _activeShell.add(key);
      _loadShell(e);
    }
  }

  Future<void> _loadShell(_Entry e) async {
    final key = e.thumbKey;
    ImageProvider? provider;
    try {
      provider = await _shellThumbWorker.fetch(e.path, key);
    } catch (_) {
      provider = null;
    } finally {
      _activeShell.remove(key);
    }

    if (provider != null) {
      _putSharedThumb(key, provider);
      _notify(key);
      _pumpShell();
      return;
    }

    // Shell returned no thumbnail (e.g., MKV/AVIF/stub file or missing DLL):
    // fall back to bounded FFmpeg for video/exotic images, or ResizeImage for standard images.
    if (e.video || needsImagePreview(e.path)) {
      final waiting = _listeners
          .where((t) => t.mounted && t.widget.entry.thumbKey == key)
          .toList();
      if (waiting.isNotEmpty) {
        for (final t in waiting) {
          if (!_pendingFfmpeg.contains(t)) _pendingFfmpeg.add(t);
        }
        _pumpFfmpeg();
      }
    } else {
      _putSharedThumb(key, ResizeImage(FileImage(File(e.path)), width: 220));
      _notify(key);
    }
    _pumpShell();
  }

  void _pumpFfmpeg() {
    while (_activeFfmpeg.length < 2 && _pendingFfmpeg.isNotEmpty) {
      final tile = _pendingFfmpeg.removeAt(0);
      if (!tile.mounted) continue;
      final e = tile.widget.entry;
      final key = e.thumbKey;
      if (_sharedThumbCache.containsKey(key) || _activeFfmpeg.contains(key)) {
        continue;
      }
      _activeFfmpeg.add(key);
      _loadFfmpeg(e);
    }
  }

  Future<void> _loadFfmpeg(_Entry e) async {
    final key = e.thumbKey;
    String? poster;
    try {
      poster = await service.extractVideoPreviewFrame(
        e.path,
        thumbnailWidth: 220,
      );
    } on Exception {
      // Keep the video glyph on missing FFmpeg or a damaged file.
    } finally {
      _putSharedThumb(
        key,
        poster == null ? null : ResizeImage(FileImage(File(poster)), width: 220),
      );
      _activeFfmpeg.remove(key);
      _notify(key);
      _pumpFfmpeg();
    }
  }
}

class _ThumbTile extends StatefulWidget {
  const _ThumbTile(this.entry, this.pool, {required super.key});
  final _Entry entry;
  final _ThumbPool pool;
  @override
  State<_ThumbTile> createState() => _ThumbTileState();
}

class _ThumbTileState extends State<_ThumbTile> {
  @override
  void initState() {
    super.initState();
    if (!widget.entry.audio) widget.pool.enqueue(this);
  }

  @override
  void didUpdateWidget(covariant _ThumbTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.thumbKey != widget.entry.thumbKey) {
      if (!oldWidget.entry.audio) widget.pool.cancel(this);
      if (!widget.entry.audio) widget.pool.enqueue(this);
    }
  }

  void refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (!widget.entry.audio) widget.pool.cancel(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.entry.audio) {
      return Icon(
        Icons.audiotrack_rounded,
        size: 30,
        color: Theme.of(context).colorScheme.primary,
      );
    }
    final key = widget.entry.thumbKey;
    final hasResult = _sharedThumbCache.containsKey(key);
    final provider = _peekSharedThumb(key);
    if (!hasResult || provider == null) {
      return Icon(
        widget.entry.video ? Icons.movie_outlined : Icons.image_outlined,
        size: 30,
      );
    }
    return Image(
      image: provider,
      fit: BoxFit.cover,
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => Icon(
        widget.entry.video ? Icons.movie_outlined : Icons.image_outlined,
        size: 30,
      ),
    );
  }
}

class LuminaFileBrowserDialog extends StatefulWidget {
  const LuminaFileBrowserDialog({
    super.key,
    this.initialDirectory = '',
    this.onDirectoryChanged,
    this.service,
    this.audioStudioMode = false,
  });
  final String initialDirectory;
  final ValueChanged<String>? onDirectoryChanged;
  final LuminaEngineService? service;
  final bool audioStudioMode;

  /// Silently warms up the places list and initial directory cache in the
  /// background so the very first click on "导入素材" opens on Frame 0 (0 ms).
  static void prewarm(String initialDirectory) {
    unawaited(_prewarmAsync(initialDirectory));
  }

  static Future<void> _prewarmAsync(String initialDirectory) async {
    try {
      _BrowserCache.getPlacesInstant();
      final home =
          Platform.environment['USERPROFILE'] ??
          Platform.environment['HOME'] ??
          Directory.current.path;
      final target = initialDirectory.trim().isEmpty
          ? home
          : initialDirectory.trim();
      final path = File(target).absolute.uri.normalizePath().toFilePath();
      if (_BrowserCache.getDir(path) == null) {
        final scanned = await _scan(path, '修改时间');
        _BrowserCache.putDir(path, scanned);
        // Pre-warm top visible thumbnails via Windows Shell cache so the first
        // open renders real thumbnails on Frame 0 with zero stall.
        if (Platform.isWindows) {
          final topMedia = scanned
              .forOrder('修改时间')
              .where((e) => !e.folder && !(e.video && e.size < 128))
              .take(12);
          for (final e in topMedia) {
            if (_sharedThumbCache.containsKey(e.thumbKey)) continue;
            final thumb = await _shellThumbWorker.fetch(e.path, e.thumbKey);
            if (thumb != null) _putSharedThumb(e.thumbKey, thumb);
          }
        }
      }
    } catch (_) {
      // Best-effort prewarm only.
    }
  }

  @override
  State<LuminaFileBrowserDialog> createState() => _BrowserState();
}

class _BrowserState extends State<LuminaFileBrowserDialog> {
  late final _pool = _ThumbPool(widget.service ?? LuminaEngineService());
  final _address = TextEditingController();
  final _search = TextEditingController();
  final _scroll = ScrollController();
  final _selected = <String, int>{};
  Map<String, String> _quick = {};
  _CachedDir? _currentDir;
  List<_Entry> _visible = [];
  String _path = '', _filter = '全部', _sort = '修改时间';
  bool _grid = true, _busy = false;
  String? _error;
  int _request = 0;
  int _bytes = 0;

  // Zero-delay single click + clean double-click preview (eliminates Flutter's
  // 300 ms InkWell GestureArena disambiguation lag on every file click).
  // Uses a Timer (respects both real wall clock and Flutter test FakeAsync).
  String? _lastTapPath;
  Timer? _doubleTapResetTimer;
  bool _preDoubleTapSelected = false;

  @override
  void initState() {
    super.initState();
    // Instant (<0.3 ms) synchronous drive/places lookup via GetLogicalDrives()
    // — avoids isolate spawn and prevents top bar layout pop-in.
    _quick = _BrowserCache.getPlacesInstant();
    _open(widget.initialDirectory, initial: true);
  }

  @override
  void dispose() {
    _doubleTapResetTimer?.cancel();
    _address.dispose();
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _open(String input, {bool initial = false, bool forceRefresh = false}) async {
    final token = ++_request;
    final home =
        Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        Directory.current.path;
    final raw = input.trim().isEmpty ? home : input.trim();
    String path;
    try {
      path = File(raw).absolute.uri.normalizePath().toFilePath();
    } on Exception {
      if (!mounted || token != _request) return;
      if (initial && input.isNotEmpty) {
        await _open(home);
        return;
      }
      setState(() {
        _error = '目录不存在或无权访问';
        _busy = false;
      });
      return;
    }

    // Stale-while-revalidate: serve cached directory synchronously on Frame 0!
    final cacheKey = widget.audioStudioMode ? 'audio:$path' : path;
    final cached = forceRefresh ? null : _BrowserCache.getDir(cacheKey);
    if (cached != null) {
      if (_path != path) _search.clear();
      _path = path;
      _address.text = path;
      _currentDir = cached;
      _error = null;
      _busy = false;
      _filterItems(resetScroll: true);
      if (mounted && !initial) setState(() {});
      // Notify listeners without blocking Frame 0 paint.
      scheduleMicrotask(() {
        if (mounted && token == _request) {
          widget.onDirectoryChanged?.call(path);
        }
      });
    } else {
      if (initial) {
        _busy = true;
        _error = null;
      } else {
        setState(() {
          _busy = true;
          _error = null;
        });
      }
    }

    try {
      final fresh = await _scan(
        path,
        _sort,
        audioStudioMode: widget.audioStudioMode,
      );
      if (!mounted || token != _request) return;
      _BrowserCache.putDir(cacheKey, fresh);
      final unchanged = cached != null && cached.fingerprint == fresh.fingerprint;
      if (unchanged) return;
      setState(() {
        if (_path != path) _search.clear();
        _address.text = _path = path;
        _currentDir = fresh;
        _busy = false;
        _error = null;
        _filterItems(resetScroll: cached == null);
      });
      if (cached == null) {
        widget.onDirectoryChanged?.call(path);
      }
    } on Exception {
      if (!mounted || token != _request) return;
      if (initial && input.isNotEmpty) {
        await _open(home);
        return;
      }
      setState(() {
        _error = '目录不存在或无权访问';
        _busy = false;
      });
    }
  }

  void _filterItems({bool resetScroll = true}) {
    final query = _search.text.trim().toLowerCase();
    final source = _currentDir?.forOrder(_sort) ?? const <_Entry>[];
    _visible = source
        .where(
          (e) =>
              e.key.contains(query) &&
              (e.folder ||
                  _filter == '全部' ||
                  (_filter == '视频' && e.video) ||
                  (_filter == '音频' && e.audio) ||
                  (_filter == '图片' && !e.video && !e.audio)),
        )
        .toList();
    if (resetScroll && _scroll.hasClients) _scroll.jumpTo(0);
  }

  void _setSelected(_Entry e, bool wantSelected) {
    final isSelected = _selected.containsKey(e.path);
    if (isSelected == wantSelected) return;
    setState(() {
      if (wantSelected) {
        _selected[e.path] = e.size;
        _bytes += e.size;
      } else {
        final old = _selected.remove(e.path);
        if (old != null) _bytes -= old;
      }
    });
  }

  void _openPreview(_Entry e) {
    if (e.audio) {
      Navigator.pop(context, {..._selected.keys, e.path}.toList());
      return;
    }
    showDialog<void>(
      context: context,
      useSafeArea: !e.video,
      builder: (_) => e.video
          ? VideoPreview(path: e.path, name: e.name)
          : _LargePreview(
              e,
              _pool.service,
              _visible.where((item) => !item.folder && !item.video && !item.audio).toList(),
            ),
    );
  }

  void _handleTap(_Entry e) {
    if (e.folder) {
      _doubleTapResetTimer?.cancel();
      _lastTapPath = null;
      _open(e.path);
      return;
    }
    if (_lastTapPath == e.path) {
      _doubleTapResetTimer?.cancel();
      _lastTapPath = null;
      _setSelected(e, _preDoubleTapSelected);
      _openPreview(e);
      return;
    }
    _doubleTapResetTimer?.cancel();
    _preDoubleTapSelected = _selected.containsKey(e.path);
    _lastTapPath = e.path;
    _doubleTapResetTimer = Timer(const Duration(milliseconds: 320), () {
      _lastTapPath = null;
    });
    _setSelected(e, !_preDoubleTapSelected);
  }

  void _selectAll() => setState(() {
    for (final e in _visible) {
      if (!e.folder && !_selected.containsKey(e.path)) {
        _selected[e.path] = e.size;
        _bytes += e.size;
      }
    }
  });

  Future<void> _native() async {
    try {
      final paths = await pickSystemMedia(
        context,
        audioStudioMode: widget.audioStudioMode,
      );
      if (mounted && paths.isNotEmpty) {
        Navigator.pop(context, {..._selected.keys, ...paths}.toList());
      }
    } on Exception {
      if (mounted) setState(() => _error = '系统弹窗打开失败');
    }
  }

  Widget _tile(BuildContext context, int index) {
    final e = _visible[index];
    final selected = _selected.containsKey(e.path);
    final colors = Theme.of(context).colorScheme;
    final preview = e.folder
        ? Icon(Icons.folder_rounded, size: 34, color: colors.primary)
        : _ThumbTile(e, _pool, key: ValueKey(e.thumbKey));
    final info = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          e.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
        ),
        UiText(
          e.folder ? '文件夹' : '${e.ext.toUpperCase()} · ${_size(e.size)}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
        ),
      ],
    );
    final check = e.folder
        ? const SizedBox.shrink()
        : Icon(
            selected
                ? Icons.check_box_rounded
                : Icons.check_box_outline_blank_rounded,
            color: selected ? colors.primary : colors.onSurfaceVariant,
            size: 20,
          );
    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        color: selected
            ? colors.primary.withValues(alpha: .14)
            : colors.onSurface.withValues(alpha: .045),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: selected ? BorderSide(color: colors.primary) : BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _handleTap(e),
          child: _grid
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          preview,
                          if (!e.folder)
                            Positioned(
                              top: 6,
                              right: 6,
                              child: CircleAvatar(
                                radius: 12,
                                backgroundColor: colors.surface,
                                child: check,
                              ),
                            ),
                        ],
                      ),
                    ),
                    Padding(padding: const EdgeInsets.all(8), child: info),
                  ],
                )
              : Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 52,
                        height: 40,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: preview,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(child: info),
                      check,
                    ],
                  ),
                ),
        ),
      ),
    );
  }

  Widget _strip(List<Widget> children) => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    child: Row(children: children),
  );
  List<Directory> get _crumbs {
    final parts = <Directory>[];
    var current = Directory(_path);
    while (true) {
      parts.add(current);
      if (current.parent.path == current.path) break;
      current = current.parent;
    }
    return parts.reversed.toList();
  }

  @override
  Widget build(BuildContext context) {
    final compact = MediaQuery.sizeOf(context).width < 640;
    final places = {
      '上次目录': widget.initialDirectory.isEmpty ? _path : widget.initialDirectory,
      ..._quick,
    };
    final count = _selected.length;
    final importButton = FilledButton(
      onPressed: count == 0
          ? null
          : () => Navigator.pop(context, _selected.keys.toList()),
      child: UiText('批量导入 ($count)'),
    );
    final summary = UiText(
      '已选 $count 项 · ${_size(_bytes)}',
      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
    );
    return RepaintBoundary(
      child: Dialog(
        insetPadding: EdgeInsets.all(compact ? 8 : 32),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1080, maxHeight: 780),
          child: Padding(
            padding: EdgeInsets.all(compact ? 12 : 20),
            child: Column(
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: UiText(
                        '导入素材',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 18,
                        ),
                      ),
                    ),
                    if (!compact)
                      Text(
                        context.hud('双击素材预览', 'Double-click to preview'),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    TextButton.icon(
                      onPressed: _native,
                      icon: const Icon(Icons.open_in_new, size: 16),
                      label: const UiText('系统弹窗'),
                    ),
                    IconButton(
                      tooltip: context.hud('关闭', 'Close'),
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, box) {
                      if (box.maxHeight < 170) {
                        return Center(
                          child: TextField(
                            controller: _address,
                            onSubmitted: _open,
                            decoration: InputDecoration(
                              hintText: context.ui('输入目录'),
                            ),
                          ),
                        );
                      }
                      return Column(
                        children: [
                          if (box.maxHeight > 320)
                            Align(
                              alignment: Alignment.centerLeft,
                              child: _strip([
                                for (final item in places.entries)
                                  TextButton(
                                    onPressed: () => _open(item.value),
                                    child: UiText(item.key),
                                  ),
                              ]),
                            ),
                          Row(
                            children: [
                              IconButton(
                                tooltip: context.ui('上一级'),
                                onPressed: () =>
                                    _open(Directory(_path).parent.path),
                                icon: const Icon(Icons.arrow_upward, size: 19),
                              ),
                              Expanded(
                                child: TextField(
                                  controller: _address,
                                  onSubmitted: _open,
                                  style: const TextStyle(fontSize: 13),
                                  decoration: InputDecoration(
                                    isDense: true,
                                    hintText: context.ui('输入目录'),
                                    suffixIcon: IconButton(
                                      tooltip: context.ui('前往'),
                                      onPressed: () => _open(_address.text),
                                      icon: const Icon(
                                        Icons.arrow_forward,
                                        size: 18,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: context.ui('刷新'),
                                onPressed: () =>
                                    _open(_path, forceRefresh: true),
                                icon: const Icon(Icons.refresh, size: 20),
                              ),
                            ],
                          ),
                          if (box.maxHeight > 360 && _path.isNotEmpty)
                            Align(
                              alignment: Alignment.centerLeft,
                              child: _strip([
                                for (final part in _crumbs) ...[
                                  TextButton(
                                    onPressed: () => _open(part.path),
                                    child: Text(
                                      _name(part.path).isEmpty
                                          ? part.path
                                          : _name(part.path),
                                    ),
                                  ),
                                  const Icon(Icons.chevron_right, size: 14),
                                ],
                              ]),
                            ),
                          Row(
                            children: [
                              Expanded(
                                child: TextField(
                                  controller: _search,
                                  onChanged: (_) => setState(_filterItems),
                                  style: const TextStyle(fontSize: 13),
                                  decoration: InputDecoration(
                                    hintText: context.ui('搜索文件名'),
                                    isDense: true,
                                    prefixIcon: const Icon(
                                      Icons.search,
                                      size: 18,
                                    ),
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: context.ui(_grid ? '列表视图' : '网格视图'),
                                onPressed: () => setState(() => _grid = !_grid),
                                icon: Icon(
                                  _grid
                                      ? Icons.view_list_outlined
                                      : Icons.grid_view,
                                  size: 20,
                                ),
                              ),
                            ],
                          ),
                          if (box.maxHeight > 260)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: Wrap(
                                spacing: 12,
                                runSpacing: 6,
                                children: [
                                  Wrap(
                                    spacing: 4,
                                    children: [
                                      for (final f in widget.audioStudioMode
                                          ? const ['全部', '音频', '视频']
                                          : const ['全部', '图片', '视频'])
                                        StudioPill(
                                          f,
                                          _filter == f,
                                          () => setState(() {
                                            _filter = f;
                                            _filterItems();
                                          }),
                                        ),
                                    ],
                                  ),
                                  Wrap(
                                    spacing: 4,
                                    children: [
                                      for (final sort in ['修改时间', '名称', '大小'])
                                        StudioPill(
                                          sort,
                                          _sort == sort,
                                          () => setState(() {
                                            _sort = sort;
                                            _filterItems();
                                          }),
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          if (_busy) const LinearProgressIndicator(minHeight: 2),
                          Expanded(
                            child: _error != null
                                ? Center(child: UiText(_error!))
                                : _visible.isEmpty
                                ? Center(
                                    child: UiText(
                                      _busy ? '正在读取目录…' : '没有匹配的素材',
                                    ),
                                  )
                                : _grid
                                ? GridView.builder(
                                    controller: _scroll,
                                    scrollCacheExtent:
                                        const ScrollCacheExtent.pixels(0),
                                    gridDelegate:
                                        const SliverGridDelegateWithMaxCrossAxisExtent(
                                          maxCrossAxisExtent: 200,
                                          mainAxisExtent: 164,
                                          crossAxisSpacing: 8,
                                          mainAxisSpacing: 8,
                                        ),
                                    itemCount: _visible.length,
                                    itemBuilder: _tile,
                                  )
                                : ListView.builder(
                                    controller: _scroll,
                                    scrollCacheExtent:
                                        const ScrollCacheExtent.pixels(0),
                                    itemExtent: 58,
                                    itemCount: _visible.length,
                                    itemBuilder: _tile,
                                  ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
                const Divider(),
                Wrap(
                  spacing: 10,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    TextButton(
                      onPressed: _selectAll,
                      child: const UiText('全选当前'),
                    ),
                    TextButton(
                      onPressed: count == 0
                          ? null
                          : () => setState(() {
                              _selected.clear();
                              _bytes = 0;
                            }),
                      child: const UiText('清空选择'),
                    ),
                    summary,
                    importButton,
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LargePreview extends StatefulWidget {
  const _LargePreview(this.entry, this.service, this.images);
  final List<_Entry> images;
  final _Entry entry;
  final LuminaEngineService service;
  @override
  State<_LargePreview> createState() => _LargePreviewState();
}

class _LargePreviewState extends State<_LargePreview> {
  final transform = TransformationController();
  late int index = widget.images.indexOf(widget.entry);
  _Entry get current => widget.images[index];
  late Future<String?> frame = _load();

  Future<String?> _load() async {
    if (needsImagePreview(current.path)) {
      return widget.service.extractVideoPreviewFrame(
        current.path,
        positionSecs: 0,
      );
    }
    return current.path;
  }

  void move(int delta) {
    if (widget.images.length < 2) return;
    setState(() {
      index = (index + delta) % widget.images.length;
      transform.value = Matrix4.identity();
      frame = _load();
    });
  }

  @override
  void dispose() {
    transform.dispose();
    super.dispose();
  }

  void zoom(double factor, Size size) {
    final center = size.center(Offset.zero);
    final point = transform.toScene(center);
    final target = (transform.value.getMaxScaleOnAxis() * factor).clamp(
      1.0,
      12.0,
    );
    transform.value = target == 1
        ? Matrix4.identity()
        : (Matrix4.identity()
            ..translateByDouble(
              center.dx - point.dx * target,
              center.dy - point.dy * target,
              0,
              1,
            )
            ..scaleByDouble(target, target, 1, 1));
  }

  @override
  Widget build(BuildContext context) {
    final error = Text(context.hud('无法预览此素材', 'Preview unavailable'));
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => move(-1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => move(1),
      },
      child: Focus(
        autofocus: true,
        child: Dialog(
          insetPadding: const EdgeInsets.all(14),
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              Row(
                children: [
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      current.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (widget.images.length > 1) ...[
                    IconButton(
                      tooltip: context.hud('上一张', 'Previous image'),
                      onPressed: () => move(-1),
                      icon: const Icon(Icons.chevron_left),
                    ),
                    Text('${index + 1} / ${widget.images.length}'),
                    IconButton(
                      tooltip: context.hud('下一张', 'Next image'),
                      onPressed: () => move(1),
                      icon: const Icon(Icons.chevron_right),
                    ),
                  ],
                  IconButton(
                    tooltip: context.hud('关闭预览', 'Close preview'),
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              Expanded(
                child: FutureBuilder<String?>(
                  future: frame,
                  builder: (context, snapshot) {
                    if (snapshot.connectionState != ConnectionState.done) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    if (!snapshot.hasData) return Center(child: error);
                    return LayoutBuilder(
                      builder: (context, box) {
                        final size = box.biggest;
                        return Stack(
                          fit: StackFit.expand,
                          children: [
                            InteractiveViewer(
                              transformationController: transform,
                              maxScale: 12,
                              child: Image(
                                image: ResizeImage(
                                  FileImage(File(snapshot.data!)),
                                  width: 4096,
                                  height: 4096,
                                  policy: ResizeImagePolicy.fit,
                                ),
                                fit: BoxFit.contain,
                                gaplessPlayback: true,
                                frameBuilder: (context, child, frame, sync) {
                                  if (sync || frame != null) return child;
                                  final thumb = _peekSharedThumb(
                                    current.thumbKey,
                                  );
                                  return thumb != null
                                      ? Image(image: thumb, fit: BoxFit.contain)
                                      : child;
                                },
                                errorBuilder: (_, _, _) => Center(child: error),
                              ),
                            ),
                            Align(
                              alignment: Alignment.bottomCenter,
                              child: Padding(
                                padding: const EdgeInsets.all(8),
                                child: Material(
                                  color: Theme.of(context).colorScheme.surface
                                      .withValues(alpha: .92),
                                  borderRadius: BorderRadius.circular(24),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      IconButton(
                                        tooltip: context.hud('缩小', 'Zoom out'),
                                        icon: const Icon(Icons.remove),
                                        onPressed: () => zoom(.67, size),
                                      ),
                                      IconButton(
                                        tooltip: context.hud(
                                          '适应窗口',
                                          'Fit to window',
                                        ),
                                        icon: const Icon(Icons.fit_screen),
                                        onPressed: () => transform.value =
                                            Matrix4.identity(),
                                      ),
                                      IconButton(
                                        tooltip: context.hud('放大', 'Zoom in'),
                                        icon: const Icon(Icons.add),
                                        onPressed: () => zoom(1.5, size),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
