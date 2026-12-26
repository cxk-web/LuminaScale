import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import '../ffi/lumina_ncnn_ffi.dart';

/// Persisted record of a completed or failed super-resolution / RIFE job.
class HistoryRecord {
  const HistoryRecord({
    required this.id,
    required this.completedAt,
    required this.fileName,
    required this.sourcePath,
    this.outputPath,
    required this.mediaKind,
    required this.status,
    required this.srcWidth,
    required this.srcHeight,
    required this.dstWidth,
    required this.dstHeight,
    required this.upscaleFactor,
    required this.interpFactor,
    this.targetFps,
    required this.modelId,
    required this.modelName,
    this.rifeModelId,
    required this.priorityLabel,
    required this.elapsedMs,
    this.outputSizeBytes,
    this.errorMessage,
  });

  final String id;
  final DateTime completedAt;
  final String fileName;
  final String sourcePath;
  final String? outputPath;
  final String mediaKind; // 'image' | 'video' | 'audio'
  final String status; // 'completed' | 'failed'
  final int srcWidth;
  final int srcHeight;
  final int dstWidth;
  final int dstHeight;
  final int upscaleFactor;
  final int interpFactor;
  final int? targetFps;
  final String modelId;
  final String modelName;
  final String? rifeModelId;
  final String priorityLabel;
  final int elapsedMs;
  final int? outputSizeBytes;
  final String? errorMessage;

  bool get isCompleted => status == 'completed';
  bool get isVideo => mediaKind == 'video';
  bool get isAudio => mediaKind == 'audio';

  Map<String, dynamic> toJson() => {
        'id': id,
        'completed_at': completedAt.toIso8601String(),
        'file_name': fileName,
        'source_path': sourcePath,
        'output_path': outputPath,
        'media_kind': mediaKind,
        'status': status,
        'src_w': srcWidth,
        'src_h': srcHeight,
        'dst_w': dstWidth,
        'dst_h': dstHeight,
        'upscale_factor': upscaleFactor,
        'interp_factor': interpFactor,
        'target_fps': targetFps,
        'model_id': modelId,
        'model_name': modelName,
        'rife_model_id': rifeModelId,
        'priority_label': priorityLabel,
        'elapsed_ms': elapsedMs,
        'output_size_bytes': outputSizeBytes,
        'error_message': errorMessage,
      };

  static HistoryRecord? fromJson(dynamic raw) {
    if (raw is! Map<String, dynamic>) return null;
    try {
      final id = raw['id'] as String?;
      final fileName = raw['file_name'] as String?;
      final sourcePath = raw['source_path'] as String?;
      if (id == null || fileName == null || sourcePath == null) return null;
      return HistoryRecord(
        id: id,
        completedAt: DateTime.tryParse(raw['completed_at'] as String? ?? '') ??
            DateTime.now(),
        fileName: fileName,
        sourcePath: sourcePath,
        outputPath: raw['output_path'] as String?,
        mediaKind: raw['media_kind'] as String? ?? 'image',
        status: raw['status'] as String? ?? 'completed',
        srcWidth: (raw['src_w'] as num?)?.toInt() ?? 0,
        srcHeight: (raw['src_h'] as num?)?.toInt() ?? 0,
        dstWidth: (raw['dst_w'] as num?)?.toInt() ?? 0,
        dstHeight: (raw['dst_h'] as num?)?.toInt() ?? 0,
        upscaleFactor: (raw['upscale_factor'] as num?)?.toInt() ?? 2,
        targetFps: (raw['target_fps'] as num?)?.toInt(),
        interpFactor: (raw['interp_factor'] as num?)?.toInt() ?? 1,
        modelId: raw['model_id'] as String? ?? '',
        modelName: raw['model_name'] as String? ?? '',
        rifeModelId: raw['rife_model_id'] as String?,
        priorityLabel: raw['priority_label'] as String? ?? '质量优先',
        elapsedMs: (raw['elapsed_ms'] as num?)?.toInt() ?? 0,
        outputSizeBytes: (raw['output_size_bytes'] as num?)?.toInt(),
        errorMessage: raw['error_message'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Serialized, atomic `.bak`-protected processing history store persisted in
/// `models_cache/processing_history.json` so completed tasks survive restarts.
class HistoryService {
  static const int _maxRecords = 300;
  static Future<void> _ioQueue = Future<void>.value();
  static List<HistoryRecord>? _cache;
  static int _rev = 0;

  /// Notifies open UI listeners (e.g. `HistorySheet`) whenever history changes.
  static final ValueNotifier<int> revisionNotifier = ValueNotifier<int>(0);

  static Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _ioQueue = _ioQueue.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  static File _historyFile() {
    final dir = LuminaNcnnFfi.resolveModelsCacheDir();
    return File('$dir${Platform.pathSeparator}processing_history.json');
  }

  static Future<({int rev, List<HistoryRecord> records})?> _tryParse(
    File file,
  ) async {
    try {
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      int rev = 0;
      List<dynamic> rawList;
      if (decoded is Map<String, dynamic> && decoded['records'] is List) {
        rev = (decoded['rev'] as num?)?.toInt() ?? 0;
        rawList = decoded['records'] as List<dynamic>;
      } else if (decoded is List) {
        // Backward compatibility with legacy bare-list format
        rawList = decoded;
      } else {
        return null;
      }
      final list = <HistoryRecord>[];
      for (final item in rawList) {
        final rec = HistoryRecord.fromJson(item);
        if (rec != null) list.add(rec);
      }
      return (rev: rev, records: list);
    } catch (_) {
      return null;
    }
  }

  static Future<List<HistoryRecord>> _ensureLoadedLocked() async {
    if (_cache != null) return _cache!;
    final file = _historyFile();
    final bak = File('${file.path}.bak');
    final primary = await _tryParse(file);
    final backup = await _tryParse(bak);

    // Pick whichever valid copy has the higher revision (recovers seamlessly if app
    // crashed between writing `.bak` and swapping the primary file).
    if (primary != null && backup != null) {
      if (backup.rev > primary.rev) {
        _rev = backup.rev;
        _cache = backup.records;
      } else {
        _rev = primary.rev;
        _cache = primary.records;
      }
    } else if (primary != null) {
      _rev = primary.rev;
      _cache = primary.records;
    } else if (backup != null) {
      _rev = backup.rev;
      _cache = backup.records;
    } else {
      _rev = 0;
      _cache = <HistoryRecord>[];
    }
    return _cache!;
  }

  static Future<void> _persistLocked(
    List<HistoryRecord> records,
    int nextRev,
  ) async {
    final file = _historyFile();
    await file.parent.create(recursive: true);
    final encoded = const JsonEncoder.withIndent('  ').convert({
      'rev': nextRev,
      'records': records.map((r) => r.toJson()).toList(),
    });

    final bakTmp = File('${file.path}.bak.tmp');
    final bak = File('${file.path}.bak');
    await bakTmp.writeAsString(encoded, flush: true);
    if (await bak.exists()) await bak.delete();
    await bakTmp.rename(bak.path);

    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(encoded, flush: true);
    if (await file.exists()) await file.delete();
    await tmp.rename(file.path);
  }

  static Future<List<HistoryRecord>> loadHistory() async {
    return _serialized(() async {
      final loaded = await _ensureLoadedLocked();
      return List<HistoryRecord>.unmodifiable(loaded);
    });
  }

  static Future<List<HistoryRecord>> addRecord(HistoryRecord record) async {
    return _serialized(() async {
      final current = await _ensureLoadedLocked();
      // Copy-on-write: only update in-memory cache AFTER disk persistence succeeds!
      final next = List<HistoryRecord>.of(current)..insert(0, record);
      if (next.length > _maxRecords) {
        next.removeRange(_maxRecords, next.length);
      }
      final nextRev = _rev + 1;
      await _persistLocked(next, nextRev);
      _rev = nextRev;
      _cache = next;
      revisionNotifier.value++;
      return List<HistoryRecord>.unmodifiable(_cache!);
    });
  }

  static Future<List<HistoryRecord>> deleteRecord(String id) async {
    return deleteRecords({id});
  }

  static Future<List<HistoryRecord>> deleteRecords(Set<String> ids) async {
    if (ids.isEmpty) return loadHistory();
    return _serialized(() async {
      final current = await _ensureLoadedLocked();
      final next = current.where((r) => !ids.contains(r.id)).toList();
      final nextRev = _rev + 1;
      await _persistLocked(next, nextRev);
      _rev = nextRev;
      _cache = next;
      revisionNotifier.value++;
      return List<HistoryRecord>.unmodifiable(_cache!);
    });
  }

  static Future<List<HistoryRecord>> clearAll() async {
    return _serialized(() async {
      await _ensureLoadedLocked();
      final next = <HistoryRecord>[];
      final nextRev = _rev + 1;
      await _persistLocked(next, nextRev);
      _rev = nextRev;
      _cache = next;
      revisionNotifier.value++;
      return const [];
    });
  }
}
