import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show ChangeNotifier;
import 'package:flutter/services.dart' show rootBundle;
import '../ffi/lumina_ncnn_ffi.dart';
import '../models/media_models.dart';

/// Independent cancellation handle per download invocation.
/// Supports multiple concurrent ranged [HttpClient] sockets and aborts all immediately on [cancel].
class ModelDownloadCancelToken {
  bool _cancelled = false;
  final Set<HttpClient> _activeClients = {};

  bool get isCancelled => _cancelled;

  void attachClient(HttpClient? client) {
    if (client == null) return;
    if (_cancelled) {
      client.close(force: true);
      return;
    }
    _activeClients.add(client);
  }

  void detachClient(HttpClient? client) {
    if (client != null) {
      _activeClients.remove(client);
    }
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final c in _activeClients.toList()) {
      try {
        c.close(force: true);
      } catch (_) {}
    }
    _activeClients.clear();
  }
}

class ModelDownloadEvent {
  const ModelDownloadEvent({
    required this.modelId,
    required this.modelName,
    required this.succeeded,
    this.cancelled = false,
    this.error,
  });

  final String modelId;
  final String modelName;
  final bool succeeded;
  final bool cancelled;
  final String? error;
}

/// Process-wide background model download manager.
/// Keeps downloads running silently when the Model Hub dialog closes; only explicit
/// user cancellation aborts an active transfer, and completion emits a notification event.
class ModelDownloadManager extends ChangeNotifier {
  ModelDownloadManager._();
  static final ModelDownloadManager instance = ModelDownloadManager._();

  final Map<String, ModelDownloadProgress> _progress = {};
  final Map<String, String> _activeNames = {};
  final Map<String, String> _errors = {};
  final Map<String, ModelDownloadCancelToken> _activeTokens = {};
  final Set<String> _batchDownloadModelIds = {};

  final StreamController<ModelDownloadEvent> _eventController =
      StreamController<ModelDownloadEvent>.broadcast();

  Stream<ModelDownloadEvent> get events => _eventController.stream;

  bool _isBatchPulling = false;
  int _batchPullRunId = 0;
  int _batchPullSucceeded = 0;
  int _batchPullFailed = 0;
  int _batchPullTotal = 0;
  String _batchPullCurrentName = '';

  bool get isBatchPulling => _isBatchPulling;
  int get batchPullSucceeded => _batchPullSucceeded;
  int get batchPullFailed => _batchPullFailed;
  int get batchPullTotal => _batchPullTotal;
  String get batchPullCurrentName => _batchPullCurrentName;

  int get activeCount => _activeTokens.length;
  bool get hasActiveDownloads => _activeTokens.isNotEmpty;

  bool isDownloading(String modelId) => _activeTokens.containsKey(modelId);
  ModelDownloadProgress? progressFor(String modelId) => _progress[modelId];
  String? errorFor(String modelId) => _errors[modelId];
  void clearError(String modelId) {
    if (_errors.remove(modelId) != null) notifyListeners();
  }

  /// Overall progress fraction across all active background downloads (for top-bar indicator).
  double get aggregateFraction {
    if (_progress.isEmpty) return 0.0;
    double sum = 0.0;
    for (final p in _progress.values) {
      sum += p.fraction.clamp(0.0, 1.0);
    }
    return (sum / _progress.length).clamp(0.0, 1.0);
  }

  /// Human-readable summary for the top-bar tooltip while downloading silently in background.
  String get activeSummary {
    if (_progress.isEmpty) return '';
    final firstId = _progress.keys.first;
    final p = _progress[firstId]!;
    final name = _activeNames[firstId] ?? firstId;
    final pct = (p.fraction * 100).round();
    final extra = _progress.length > 1 ? ' (+${_progress.length - 1})' : '';
    return '$name · $pct% · ${p.speedLabel}$extra';
  }

  Future<bool> startDownload(
    ModelEntryView model, {
    bool batch = false,
  }) async {
    if (_activeTokens.containsKey(model.id)) return false;
    final token = ModelDownloadCancelToken();
    _activeTokens[model.id] = token;
    _activeNames[model.id] = model.name;
    if (batch) _batchDownloadModelIds.add(model.id);
    _errors.remove(model.id);
    _progress[model.id] = const ModelDownloadProgress(
      fraction: 0.02,
      receivedBytes: 0,
      totalBytes: 1,
      speedBytesPerSec: 0,
      stageLabel: '测速择优镜像中…',
    );
    notifyListeners();

    try {
      await ModelDownloadService.downloadModel(
        modelId: model.id,
        cancelToken: token,
        onProgress: (p) {
          if (_activeTokens[model.id] != token) return;
          _progress[model.id] = p;
          notifyListeners();
        },
      );
      if (_activeTokens[model.id] != token) return false;
      _activeTokens.remove(model.id);
      _activeNames.remove(model.id);
      _batchDownloadModelIds.remove(model.id);
      _progress.remove(model.id);
      _errors.remove(model.id);
      notifyListeners();
      _eventController.add(
        ModelDownloadEvent(
          modelId: model.id,
          modelName: model.name,
          succeeded: true,
        ),
      );
      return true;
    } catch (e) {
      final isCurrent = _activeTokens[model.id] == token;
      final cancelled = token.isCancelled;
      final cleanErr = e.toString().replaceFirst('Bad state: ', '');
      if (isCurrent) {
        _activeTokens.remove(model.id);
        _activeNames.remove(model.id);
        _batchDownloadModelIds.remove(model.id);
        _progress.remove(model.id);
        if (!cancelled) {
          _errors[model.id] = cleanErr;
        }
        notifyListeners();
      }
      _eventController.add(
        ModelDownloadEvent(
          modelId: model.id,
          modelName: model.name,
          succeeded: false,
          cancelled: cancelled,
          error: cancelled ? null : cleanErr,
        ),
      );
      return false;
    }
  }

  void cancelDownload(String modelId) {
    _batchDownloadModelIds.remove(modelId);
    final token = _activeTokens.remove(modelId);
    _activeNames.remove(modelId);
    token?.cancel();
    _progress.remove(modelId);
    notifyListeners();
  }

  Future<void> pullAllMissing(List<ModelEntryView> missing) async {
    if (_isBatchPulling || missing.isEmpty) return;
    final queue = missing
        .where((m) => !_activeTokens.containsKey(m.id))
        .toList(growable: false);
    if (queue.isEmpty) return;

    final myRunId = ++_batchPullRunId;
    _isBatchPulling = true;
    _batchPullSucceeded = 0;
    _batchPullFailed = 0;
    _batchPullTotal = queue.length;
    _batchPullCurrentName = queue.first.name;
    notifyListeners();

    for (final model in queue) {
      if (myRunId != _batchPullRunId) break;
      _batchPullCurrentName = model.name;
      notifyListeners();
      final ok = await startDownload(model, batch: true);
      if (myRunId != _batchPullRunId) break;
      if (ok) {
        _batchPullSucceeded++;
      } else {
        _batchPullFailed++;
      }
      notifyListeners();
    }

    if (myRunId == _batchPullRunId) {
      _isBatchPulling = false;
      _batchPullCurrentName = '';
      notifyListeners();
    }
  }

  void cancelBatchPull() {
    _batchPullRunId++;
    for (final id in _batchDownloadModelIds.toList()) {
      cancelDownload(id);
    }
    _isBatchPulling = false;
    _batchPullCurrentName = '';
    notifyListeners();
  }
}

class ModelDownloadProgress {
  const ModelDownloadProgress({
    required this.fraction,
    required this.receivedBytes,
    required this.totalBytes,
    required this.speedBytesPerSec,
    required this.stageLabel,
  });

  final double fraction;
  final int receivedBytes;
  final int totalBytes;
  final double speedBytesPerSec;
  final String stageLabel;

  String get speedLabel {
    if (speedBytesPerSec <= 0) return '连接镜像中…';
    if (speedBytesPerSec >= 1024 * 1024) {
      return '${(speedBytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    return '${(speedBytesPerSec / 1024).toStringAsFixed(0)} KB/s';
  }
}

class _ManifestFileSpec {
  const _ManifestFileSpec({
    required this.name,
    required this.url,
    this.sha256,
    this.sizeBytes,
    this.fallbackUrl,
  });

  final String name;
  final String url;
  final String? sha256;
  final int? sizeBytes;
  final String? fallbackUrl;
}

class _ManifestDownloadPlan {
  const _ManifestDownloadPlan({
    required this.mirrors,
    required this.files,
    required this.expectedTotalBytes,
  });

  final List<String> mirrors;
  final List<_ManifestFileSpec> files;
  final int expectedTotalBytes;
}

/// Hardened multi-mirror streaming HTTP model downloader (`dart:io` HttpClient).
/// - Strict path-segment validation & canonical root-containment check
/// - Per-invocation [ModelDownloadCancelToken] with instant socket abort
/// - Whole-model isolated staging directory + ncnn magic validation + atomic commit
/// - Zero leftover `.part` / staging files on any failure or cancellation
class ModelDownloadService {
  static final RegExp _safeSegmentRe = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$');

  static String _validateSegment(String value, String label) {
    final trimmed = value.trim();
    if (!_safeSegmentRe.hasMatch(trimmed) || trimmed.contains('..')) {
      throw ArgumentError('非法 $label：$value');
    }
    return trimmed;
  }

  static Directory _safeModelDir(String modelId) {
    final safeId = _validateSegment(modelId, 'modelId');
    final root = Directory(LuminaNcnnFfi.resolveModelsCacheDir());
    if (!root.existsSync()) root.createSync(recursive: true);
    final rootCanon = root.resolveSymbolicLinksSync();
    final target = Directory('$rootCanon${Platform.pathSeparator}$safeId');
    final normalizedPrefix = rootCanon.endsWith(Platform.pathSeparator)
        ? rootCanon
        : '$rootCanon${Platform.pathSeparator}';
    if (!target.path.startsWith(normalizedPrefix)) {
      throw StateError('目标路径越界：$modelId');
    }
    return target;
  }

  static Future<bool> _isValidPayloadFile(
    File file, {
    required String fileName,
  }) async {
    if (!await file.exists()) return false;
    final len = await file.length();
    final isParam = fileName.endsWith('.param');
    if (isParam) {
      if (len < 32) return false;
      final headBytes = await file.openRead(0, 64).expand((c) => c).toList();
      final head = utf8.decode(headBytes, allowMalformed: true).trimLeft();
      // Official ncnn .param files always begin with magic "7767517"
      return head.startsWith('7767517');
    } else {
      if (len < 1024) return false;
      final headBytes = await file.openRead(0, 32).expand((c) => c).toList();
      final head = utf8.decode(headBytes, allowMalformed: true).trimLeft().toLowerCase();
      // Reject HTTP 200 HTML error / challenge pages disguised as .bin/.onnx
      if (head.startsWith('<!doctype') || head.startsWith('<html') || head.startsWith('<?xml')) {
        return false;
      }
      return true;
    }
  }

  static Future<bool> _isValidNcnnFile(File file, {required bool isParam}) =>
      _isValidPayloadFile(file, fileName: isParam ? 'model.param' : 'model.bin');

  static Future<_ManifestDownloadPlan> _loadPlan(String modelId) async {
    final safeId = _validateSegment(modelId, 'modelId');
    String raw;
    try {
      raw = await rootBundle.loadString('assets/models_manifest.json');
    } catch (_) {
      final fallbackFile = File('assets/models_manifest.json');
      if (!fallbackFile.existsSync()) {
        throw StateError('未找到模型清单 assets/models_manifest.json');
      }
      raw = await fallbackFile.readAsString();
    }

    final map = jsonDecode(raw) as Map<String, dynamic>;
    final mirrors = (map['mirrors'] as List<dynamic>? ??
            const ['https://gh-proxy.com/', 'https://ghfast.top/', ''])
        .map((e) => e.toString())
        .toList();

    final models = (map['models'] as List<dynamic>? ?? const []);
    final entry = models
        .cast<Map<String, dynamic>>()
        .where((m) => m['id'] == safeId)
        .firstOrNull;
    if (entry == null) {
      throw StateError('清单中不存在模型：$safeId');
    }

    final rawFiles = (entry['files'] as List<dynamic>? ?? const []);
    final files = <_ManifestFileSpec>[];
    for (final f in rawFiles) {
      final fm = f as Map<String, dynamic>;
      final rawName = (fm['name'] as String? ?? '').trim();
      final url = (fm['url'] as String? ?? '').trim();
      if (rawName.isNotEmpty && url.isNotEmpty) {
        final safeName = _validateSegment(rawName, 'filename');
        files.add(_ManifestFileSpec(
          name: safeName,
          url: url,
          fallbackUrl: fm['fallback_url'] as String?,
          sha256: (fm['sha256'] as String?)?.toLowerCase(),
          sizeBytes: fm['size_bytes'] as int?,
        ));
      }
    }
    if (files.isEmpty) {
      throw StateError('模型 $safeId 暂无直连下载地址，请点击「本地导入」选择 .param/.bin 文件');
    }

    return _ManifestDownloadPlan(
      mirrors: mirrors,
      files: files,
      expectedTotalBytes: (entry['size_bytes'] as num?)?.toInt() ?? 0,
    );
  }

  /// Downloads all files for [modelId] into an isolated staging directory, verifies
  /// ncnn payload integrity, and commits atomically into `models_cache/<modelId>/`.
  static Future<void> downloadModel({
    required String modelId,
    required void Function(ModelDownloadProgress progress) onProgress,
    ModelDownloadCancelToken? cancelToken,
  }) async {
    final token = cancelToken ?? ModelDownloadCancelToken();
    final plan = await _loadPlan(modelId);
    final targetDir = _safeModelDir(modelId);
    final stagingDir = Directory(
      '${targetDir.path}.__staging_${DateTime.now().microsecondsSinceEpoch}',
    );
    await stagingDir.create(recursive: true);

    final totalEstimate =
        plan.expectedTotalBytes > 0 ? plan.expectedTotalBytes : 1;
    int completedBytes = 0;
    final sw = Stopwatch()..start();

    try {
      for (int idx = 0; idx < plan.files.length; idx++) {
        if (token.isCancelled) {
          throw StateError('已取消下载');
        }
        final fileSpec = plan.files[idx];
        final stagedPath =
            '${stagingDir.path}${Platform.pathSeparator}${fileSpec.name}';
        final partPath = '$stagedPath.part';

        onProgress(
          ModelDownloadProgress(
            fraction: (completedBytes / totalEstimate).clamp(0.0, 0.98),
            receivedBytes: completedBytes,
            totalBytes: totalEstimate,
            speedBytesPerSec: sw.elapsedMilliseconds > 100
                ? completedBytes * 1000.0 / sw.elapsedMilliseconds
                : 0,
            stageLabel: '(${idx + 1}/${plan.files.length}) ${fileSpec.name}',
          ),
        );

        final downloadedLen = await _downloadSingleWithMirrors(
          rawUrl: fileSpec.url,
          fallbackUrl: fileSpec.fallbackUrl,
          sha256: fileSpec.sha256,
          sizeBytes: fileSpec.sizeBytes,
          mirrors: plan.mirrors,
          partPath: partPath,
          fileName: fileSpec.name,
          cancelToken: token,
          onChunk: (fileBytes, fileTotal, instantBps) {
            final aggReceived = completedBytes + fileBytes;
            final aggTotal =
                totalEstimate > aggReceived ? totalEstimate : aggReceived;
            final elapsedSec = sw.elapsedMilliseconds / 1000.0;
            final speed = instantBps > 0
                ? instantBps
                : (elapsedSec > 0.05 ? aggReceived / elapsedSec : 0.0);
            onProgress(
              ModelDownloadProgress(
                fraction: (aggReceived / (aggTotal > 0 ? aggTotal : 1))
                    .clamp(0.01, 0.99),
                receivedBytes: aggReceived,
                totalBytes: aggTotal,
                speedBytesPerSec: speed,
                stageLabel: '(${idx + 1}/${plan.files.length}) ${fileSpec.name}',
              ),
            );
          },
        );

        await File(partPath).rename(stagedPath);
        completedBytes += downloadedLen;
      }

      if (token.isCancelled) {
        throw StateError('已取消下载');
      }

      // Whole-model atomic swap: backup existing directory if present, then swap staging in
      Directory? backupDir;
      if (await targetDir.exists()) {
        backupDir = Directory(
          '${targetDir.path}.__backup_${DateTime.now().microsecondsSinceEpoch}',
        );
        await targetDir.rename(backupDir.path);
      }
      try {
        await stagingDir.rename(targetDir.path);
      } catch (e) {
        // Roll back old model cleanly if swap fails
        if (backupDir != null && await backupDir.exists()) {
          await backupDir.rename(targetDir.path).catchError((_) => targetDir);
        }
        rethrow;
      }
      if (backupDir != null && await backupDir.exists()) {
        await backupDir.delete(recursive: true).catchError((_) => backupDir!);
      }

      onProgress(
        ModelDownloadProgress(
          fraction: 1.0,
          receivedBytes: completedBytes,
          totalBytes: completedBytes,
          speedBytesPerSec: sw.elapsedMilliseconds > 0
              ? completedBytes * 1000.0 / sw.elapsedMilliseconds
              : 0,
          stageLabel: '校验完成',
        ),
      );
    } finally {
      token.attachClient(null);
      if (await stagingDir.exists()) {
        await stagingDir.delete(recursive: true).catchError((_) => stagingDir);
      }
    }
  }

  /// Builds deduplicated mirror candidate URLs for GitHub / HuggingFace assets.
  static List<String> _buildCandidateUrls(
    String rawUrl,
    String? fallbackUrl,
    List<String> mirrors,
  ) {
    final out = <String>[];
    void addUnique(String u) {
      if (u.isNotEmpty && !out.contains(u)) out.add(u);
    }

    void addExpanded(String url) {
      if (url.startsWith('https://huggingface.co/')) {
        addUnique(
          url.replaceFirst('https://huggingface.co/', 'https://hf-mirror.com/'),
        );
        addUnique(url);
      } else if (url.contains('github.com') ||
          url.contains('githubusercontent.com')) {
        final extendedMirrors = <String>[
          ...mirrors,
          'https://gh-proxy.com/',
          'https://ghfast.top/',
          'https://ghproxy.net/',
          '',
        ];
        for (final prefix in extendedMirrors) {
          addUnique(prefix.isEmpty ? url : '$prefix$url');
        }
      } else {
        addUnique(url);
      }
    }

    addExpanded(rawUrl);
    if (fallbackUrl != null && fallbackUrl.startsWith('https://')) {
      addExpanded(fallbackUrl);
    }
    return out;
  }

  /// Races all candidate mirrors concurrently with lightweight `Range: bytes=0-0` probes
  /// (3.5s cap) to rank healthy mirrors by real TTFB latency and detect Range support.
  static Future<List<({String url, int ttfbMs, int contentLength, bool supportsRange})>>
  _raceMirrors(
    List<String> candidates,
    ModelDownloadCancelToken cancelToken,
  ) async {
    if (candidates.length <= 1) {
      return [
        for (final u in candidates)
          (url: u, ttfbMs: 0, contentLength: -1, supportsRange: false),
      ];
    }

    final results =
        <({String url, int ttfbMs, int contentLength, bool supportsRange})>[];
    await Future.wait(
      candidates.map((url) async {
        if (cancelToken.isCancelled) return;
        final sw = Stopwatch()..start();
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 3)
          ..idleTimeout = const Duration(seconds: 4);
        cancelToken.attachClient(client);
        try {
          final req = await client
              .getUrl(Uri.parse(url))
              .timeout(const Duration(seconds: 3));
          req.headers.set(HttpHeaders.userAgentHeader, 'LuminaScale/2.0');
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
          final resp = await req.close().timeout(const Duration(milliseconds: 3500));
          sw.stop();
          final status = resp.statusCode;
          int totalLen = -1;
          bool rangeOk = false;
          if (status == 206) {
            rangeOk = true;
            final cr = resp.headers.value(HttpHeaders.contentRangeHeader) ?? '';
            final slash = cr.lastIndexOf('/');
            if (slash >= 0) {
              totalLen = int.tryParse(cr.substring(slash + 1).trim()) ?? -1;
            }
          } else if (status == 200) {
            totalLen = resp.contentLength;
            rangeOk =
                (resp.headers.value(HttpHeaders.acceptRangesHeader) ?? '')
                    .toLowerCase()
                    .contains('bytes');
          }
          await resp
              .drain<void>()
              .timeout(const Duration(milliseconds: 300), onTimeout: () {});
          if (status == 206 || status == 200) {
            results.add((
              url: url,
              ttfbMs: sw.elapsedMilliseconds,
              contentLength: totalLen,
              supportsRange: rangeOk,
            ));
          }
        } catch (_) {
          // Unreachable or slow mirror simply drops out of fast-ranked pool
        } finally {
          cancelToken.detachClient(client);
          client.close(force: true);
        }
      }),
    );

    results.sort((a, b) => a.ttfbMs.compareTo(b.ttfbMs));
    final rankedUrls = results.map((r) => r.url).toSet();
    // Append any unprobed candidates at the tail as fallback
    for (final u in candidates) {
      if (!rankedUrls.contains(u)) {
        results.add((url: u, ttfbMs: 99999, contentLength: -1, supportsRange: false));
      }
    }
    return results;
  }

  /// High-speed multi-segment HTTP Range download (6 concurrent connections) for files >= 2 MB.
  /// Dramatically accelerates throttled single-stream mirrors (15 KB/s -> MB/s) and
  /// triggers automatic mirror switch if aggregate speed stalls below 64 KB/s.
  static Future<int> _downloadRangedParallel({
    required String url,
    required int totalBytes,
    required String partPath,
    required bool allowSlowAbort,
    required ModelDownloadCancelToken cancelToken,
    required void Function(int received, int total, double instantBps) onChunk,
  }) async {
    const numSegments = 6;
    final segSize = (totalBytes + numSegments - 1) ~/ numSegments;
    final segPaths = <String>[];
    final segReceived = List<int>.filled(numSegments, 0);
    final window = Queue<({int ms, int bytes})>();
    final sw = Stopwatch()..start();
    DateTime lastEmit = DateTime.fromMillisecondsSinceEpoch(0);
    bool abortedForSlow = false;
    final localToken = ModelDownloadCancelToken();

    void recordBytes(int segIdx, int delta) {
      segReceived[segIdx] += delta;
      final nowMs = sw.elapsedMilliseconds;
      window.add((ms: nowMs, bytes: delta));
      while (window.isNotEmpty && nowMs - window.first.ms > 3500) {
        window.removeFirst();
      }
      int totalRec = 0;
      for (final v in segReceived) {
        totalRec += v;
      }
      int winBytes = 0;
      for (final w in window) {
        winBytes += w.bytes;
      }
      final spanSec = window.length >= 2
          ? math.max(0.25, (nowMs - window.first.ms) / 1000.0)
          : math.max(0.25, nowMs / 1000.0);
      final instantBps = winBytes / spanSec;

      if (allowSlowAbort && nowMs >= 7500 && instantBps < 64 * 1024) {
        abortedForSlow = true;
        localToken.cancel();
        return;
      }
      final now = DateTime.now();
      if (now.difference(lastEmit).inMilliseconds >= 90) {
        lastEmit = now;
        onChunk(totalRec, totalBytes, instantBps);
      }
    }

    // Mirror parent cancellation into localToken
    final cancelBridge = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (cancelToken.isCancelled) localToken.cancel();
    });

    try {
      final futures = <Future<void>>[];
      for (int i = 0; i < numSegments; i++) {
        final start = i * segSize;
        if (start >= totalBytes) break;
        final end = math.min(totalBytes - 1, start + segSize - 1);
        final expectedSegLen = end - start + 1;
        final segPath = '$partPath.seg$i';
        segPaths.add(segPath);

        futures.add(() async {
          Object? segErr;
          for (int attempt = 0; attempt < 2; attempt++) {
            if (cancelToken.isCancelled || localToken.isCancelled) {
              throw StateError(abortedForSlow ? '镜像限速熔断切换' : '已取消下载');
            }
            segReceived[i] = 0;
            final client = HttpClient()
              ..connectionTimeout = const Duration(seconds: 10)
              ..idleTimeout = const Duration(seconds: 15);
            cancelToken.attachClient(client);
            localToken.attachClient(client);
            IOSink? sink;
            try {
              final req = await client
                  .getUrl(Uri.parse(url))
                  .timeout(const Duration(seconds: 12));
              req.headers.set(HttpHeaders.userAgentHeader, 'LuminaScale/2.0');
              req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
              final resp =
                  await req.close().timeout(const Duration(seconds: 15));
              if (resp.statusCode != 206) {
                await resp
                    .drain<void>()
                    .timeout(const Duration(seconds: 2), onTimeout: () {});
                throw StateError('Range 不受支持 (HTTP ${resp.statusCode})');
              }
              final segFile = File(segPath);
              if (await segFile.exists()) await segFile.delete();
              sink = segFile.openWrite();
              int got = 0;
              await for (final chunk
                  in resp.timeout(const Duration(seconds: 18))) {
                if (cancelToken.isCancelled || localToken.isCancelled) {
                  throw StateError(abortedForSlow ? '镜像限速熔断切换' : '已取消下载');
                }
                sink.add(chunk);
                got += chunk.length;
                recordBytes(i, chunk.length);
              }
              await sink.flush();
              await sink.close();
              sink = null;
              if (got != expectedSegLen) {
                throw StateError('分片 $i 长度不符 ($got/$expectedSegLen)');
              }
              return;
            } catch (e) {
              segErr = e;
              try {
                await sink?.close();
              } catch (_) {}
              if (cancelToken.isCancelled || abortedForSlow) rethrow;
            } finally {
              cancelToken.detachClient(client);
              localToken.detachClient(client);
              client.close(force: true);
            }
          }
          throw segErr ?? StateError('分片下载失败');
        }());
      }

      await Future.wait(futures);
      if (cancelToken.isCancelled) throw StateError('已取消下载');

      // Sequentially assemble verified segments into `partPath`
      final outFile = File(partPath);
      if (await outFile.exists()) await outFile.delete();
      final outSink = outFile.openWrite();
      int assembled = 0;
      try {
        for (final sp in segPaths) {
          final sf = File(sp);
          await for (final chunk in sf.openRead()) {
            outSink.add(chunk);
            assembled += chunk.length;
          }
        }
        await outSink.flush();
      } finally {
        await outSink.close();
      }
      return assembled;
    } finally {
      cancelBridge.cancel();
      localToken.cancel();
      for (final sp in segPaths) {
        try {
          final f = File(sp);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
  }

  static Future<int> _downloadSingleWithMirrors({
    required String rawUrl,
    String? fallbackUrl,
    String? sha256,
    int? sizeBytes,
    required List<String> mirrors,
    required String partPath,
    required String fileName,
    required void Function(int fileReceived, int fileTotal, double instantBps)
    onChunk,
    required ModelDownloadCancelToken cancelToken,
  }) async {
    final candidateUrls = _buildCandidateUrls(rawUrl, fallbackUrl, mirrors);
    final ranked = await _raceMirrors(candidateUrls, cancelToken);

    Object? lastError;
    for (int mIdx = 0; mIdx < ranked.length; mIdx++) {
      final probe = ranked[mIdx];
      final candidateUrl = probe.url;
      final hasMoreMirrors = mIdx + 1 < ranked.length;
      if (cancelToken.isCancelled) {
        throw StateError('已取消下载');
      }

      final partFile = File(partPath);
      bool succeeded = false;
      try {
        int received = 0;
        final knownLen =
            probe.contentLength > 0 ? probe.contentLength : (sizeBytes ?? -1);

        // Use 6-way parallel HTTP Range download for files >= 2 MB when mirror supports Range
        if (probe.supportsRange && knownLen >= 2 * 1024 * 1024) {
          try {
            received = await _downloadRangedParallel(
              url: candidateUrl,
              totalBytes: knownLen,
              partPath: partPath,
              allowSlowAbort: hasMoreMirrors,
              cancelToken: cancelToken,
              onChunk: onChunk,
            );
          } catch (rangeErr) {
            if (cancelToken.isCancelled) rethrow;
            // If mirror aborted due to slow speed, immediately advance to next mirror!
            if (rangeErr.toString().contains('限速熔断')) {
              lastError = rangeErr;
              continue;
            }
            // Otherwise fall back cleanly to single-stream on this mirror
            received = 0;
          }
        }

        if (received == 0) {
          final client = HttpClient()
            ..connectionTimeout = const Duration(seconds: 10)
            ..idleTimeout = const Duration(seconds: 18);
          cancelToken.attachClient(client);
          IOSink? sink;
          try {
            final uri = Uri.parse(candidateUrl);
            final req =
                await client.getUrl(uri).timeout(const Duration(seconds: 12));
            req.headers.set(HttpHeaders.userAgentHeader, 'LuminaScale/2.0');
            final resp =
                await req.close().timeout(const Duration(seconds: 16));
            if (resp.statusCode != 200) {
              await resp
                  .drain<void>()
                  .timeout(const Duration(seconds: 2), onTimeout: () {});
              lastError = 'HTTP ${resp.statusCode} ($candidateUrl)';
              continue;
            }

            if (await partFile.exists()) {
              await partFile.delete();
            }
            sink = partFile.openWrite();
            final contentLen = resp.contentLength;
            final sw = Stopwatch()..start();
            final win = Queue<({int ms, int bytes})>();
            DateTime lastEmit = DateTime.fromMillisecondsSinceEpoch(0);

            await for (final chunk
                in resp.timeout(const Duration(seconds: 20))) {
              if (cancelToken.isCancelled) {
                throw StateError('已取消下载');
              }
              if (sizeBytes != null && received + chunk.length > sizeBytes) {
                throw StateError('权重文件超过清单声明大小');
              }
              sink.add(chunk);
              received += chunk.length;

              final nowMs = sw.elapsedMilliseconds;
              win.add((ms: nowMs, bytes: chunk.length));
              while (win.isNotEmpty && nowMs - win.first.ms > 3500) {
                win.removeFirst();
              }
              int wb = 0;
              for (final w in win) {
                wb += w.bytes;
              }
              final spanSec = win.length >= 2
                  ? math.max(0.25, (nowMs - win.first.ms) / 1000.0)
                  : math.max(0.25, nowMs / 1000.0);
              final instantBps = wb / spanSec;

              // Slow-speed watchdog: if >7.5s elapsed and stuck under 64 KB/s, switch mirror!
              if (hasMoreMirrors &&
                  nowMs >= 7500 &&
                  instantBps < 64 * 1024 &&
                  (contentLen < 0 || received < contentLen - 256 * 1024)) {
                throw StateError(
                  '镜像限速 (${(instantBps / 1024).round()} KB/s)，自动切换更快镜像',
                );
              }

              final now = DateTime.now();
              if (now.difference(lastEmit).inMilliseconds >= 90) {
                lastEmit = now;
                onChunk(
                  received,
                  contentLen > 0 ? contentLen : received,
                  instantBps,
                );
              }
            }
            await sink.flush();
            await sink.close();
            sink = null;
            if (contentLen > 0 && received < contentLen) {
              lastError = '下载不完整 ($received / $contentLen bytes)';
              continue;
            }
          } finally {
            try {
              await sink?.close();
            } catch (_) {}
            cancelToken.detachClient(client);
            client.close(force: true);
          }
        }

        if (sizeBytes != null && received != sizeBytes) {
          lastError = '权重大小不符 ($received / $sizeBytes bytes)';
          continue;
        }
        if (sha256 != null) {
          final digest = _Sha256();
          await for (final chunk in partFile.openRead()) {
            digest.add(chunk);
          }
          if (digest.finish() != sha256) {
            lastError = '权重 SHA-256 不符';
            continue;
          }
        }
        if (!await _isValidPayloadFile(partFile, fileName: fileName)) {
          lastError = '权重格式校验失败（疑似镜像返回异常页面）';
          continue;
        }

        succeeded = true;
        onChunk(received, received, 0);
        return received;
      } catch (e) {
        lastError = e;
        if (cancelToken.isCancelled) rethrow;
      } finally {
        if (!succeeded && await partFile.exists()) {
          await partFile.delete().catchError((_) => partFile);
        }
      }
    }
    throw StateError('全部镜像拉取失败：$lastError');
  }

  /// Deletes cached weights for [modelId] strictly within `models_cache`.
  static Future<void> deleteModel(String modelId) async {
    final targetDir = _safeModelDir(modelId);
    if (await targetDir.exists()) {
      await targetDir.delete(recursive: true);
    }
  }

  /// Validates that user-selected local files contain at least one matching
  /// `<stem>.param` (valid ncnn magic) + `<stem>.bin` (>1KB) pair before importing.
  static Future<int> importLocalModelFiles({
    required String modelId,
    required List<String> sourcePaths,
  }) async {
    final targetDir = _safeModelDir(modelId);
    final paramMap = <String, File>{};
    final binMap = <String, File>{};

    for (final src in sourcePaths) {
      final f = File(src);
      if (!await f.exists()) continue;
      final name = src.split(Platform.pathSeparator).last;
      if (!_safeSegmentRe.hasMatch(name) || name.contains('..')) continue;
      final lower = name.toLowerCase();
      if (lower.endsWith('.param') &&
          await _isValidNcnnFile(f, isParam: true)) {
        paramMap[lower.substring(0, lower.length - 6)] = f;
      } else if (lower.endsWith('.bin') &&
          await _isValidNcnnFile(f, isParam: false)) {
        binMap[lower.substring(0, lower.length - 4)] = f;
      }
    }

    final pairedStems = paramMap.keys.toSet().intersection(binMap.keys.toSet());
    if (pairedStems.isEmpty) {
      throw StateError('请同时选择同名的 .param 与 .bin 成对 ncnn 权重文件');
    }

    await targetDir.create(recursive: true);
    int copied = 0;
    for (final stem in pairedStems) {
      final pFile = paramMap[stem]!;
      final bFile = binMap[stem]!;
      final pName = pFile.path.split(Platform.pathSeparator).last;
      final bName = bFile.path.split(Platform.pathSeparator).last;
      await pFile.copy('${targetDir.path}${Platform.pathSeparator}$pName');
      await bFile.copy('${targetDir.path}${Platform.pathSeparator}$bName');
      copied += 2;
    }
    return copied;
  }

  static Future<void> _registryQueue = Future<void>.value();

  static Future<T> _withRegistryLock<T>(Future<T> Function() action) {
    final prev = _registryQueue;
    final completer = Completer<void>();
    _registryQueue = completer.future;
    return prev.then((_) => action()).whenComplete(() {
      if (!completer.isCompleted) completer.complete();
    });
  }

  static File _customRegistryFile() {
    final cacheDir = LuminaNcnnFfi.resolveModelsCacheDir();
    return File('$cacheDir${Platform.pathSeparator}custom_models.json');
  }

  static List<CustomModelRecord> _parseRegistry(File file) {
    final data = jsonDecode(file.readAsStringSync());
    final List<dynamic> rows;
    if (data is List<dynamic>) {
      rows = data; // Legacy registry.
    } else if (data is Map<String, dynamic> && data['version'] == 1) {
      rows = data['models'] as List<dynamic>;
    } else {
      throw const FormatException('无效的模型注册表版本');
    }
    final ids = <String>{};
    return rows.map((row) {
      final record = CustomModelRecord.fromJson(row as Map<String, dynamic>);
      if (!ids.add(record.id) || record.name.trim().isEmpty) {
        throw const FormatException('无效的自定义模型记录');
      }
      for (final value in [record.id, record.paramFile, record.binFile]) {
        if (value.isNotEmpty && _validateSegment(value, 'filename') != value) {
          throw const FormatException('非法自定义模型路径');
        }
      }
      if (record.id.isEmpty) {
        throw const FormatException('缺少自定义模型 ID');
      }
      return record;
    }).toList();
  }

  static List<File> _registryBackups(File file) {
    if (!file.parent.existsSync()) {
      return [];
    }
    final pattern = RegExp(r'^custom_models\.json\.bak(?:_(\d+))?$');
    final stamps = <File, int>{};
    for (final f in file.parent.listSync(followLinks: false).whereType<File>()) {
      final match = pattern.firstMatch(f.uri.pathSegments.last);
      if (match != null) {
        stamps[f] = int.tryParse(match[1] ?? '') ??
            f.lastModifiedSync().microsecondsSinceEpoch;
      }
    }
    return stamps.keys.toList()..sort((a, b) => stamps[b]!.compareTo(stamps[a]!));
  }

  static void _replaceRegistry(File file, String contents) {
    final tmp = File('${file.path}.tmp_${DateTime.now().microsecondsSinceEpoch}');
    try {
      tmp.writeAsStringSync(contents, flush: true);
      tmp.renameSync(file.path);
    } finally {
      if (tmp.existsSync()) {
        tmp.deleteSync();
      }
    }
  }

  static List<CustomModelRecord> _readRegistry({bool strict = false}) {
    final file = _customRegistryFile();
    if (file.existsSync()) {
      try {
        return _parseRegistry(file);
      } catch (_) {
        // Try snapshots from newest to oldest.
      }
    }
    final backups = _registryBackups(file);
    for (final backup in backups) {
      try {
        final records = _parseRegistry(backup);
        try {
          _replaceRegistry(file, backup.readAsStringSync());
        } on FileSystemException {
          // Keep the validated backup usable even on read-only storage.
        }
        return records;
      } catch (_) {
        continue;
      }
    }
    if (strict && (file.existsSync() || backups.isNotEmpty)) {
      throw StateError('自定义模型注册表及备份均损坏，已中止写入');
    }
    return const [];
  }

  static CustomModelRecord? findCustomModelSync(String modelId) =>
      _readRegistry().where((record) => record.id == modelId).firstOrNull;

  static Future<List<CustomModelRecord>> loadCustomModels({
    bool throwOnCorrupt = false,
  }) async {
    final items = _readRegistry(strict: throwOnCorrupt);
    // A crash before the registry commit leaves the registered directory staged.
    for (final item in items) {
      final dir = _safeModelDir(item.id);
      final staged = Directory('${dir.path}.__deleting');
      if (!dir.existsSync() && staged.existsSync()) {
        staged.renameSync(dir.path);
      }
    }
    return items;
  }

  static void _saveCustomModels(List<CustomModelRecord> items) {
    final file = _customRegistryFile();
    file.parent.createSync(recursive: true);
    final encoded = const JsonEncoder.withIndent('  ').convert({
      'version': 1,
      'models': items.map((e) => e.toJson()).toList(),
    });
    final backups = _registryBackups(file);
    final backup = File('${file.path}.bak_${DateTime.now().microsecondsSinceEpoch}');
    if (file.existsSync()) {
      _parseRegistry(file);
      _replaceRegistry(backup, file.readAsStringSync());
    }
    _replaceRegistry(file, encoded);
    // The primary is committed. Never roll back its weights on maintenance errors.
    try {
      _replaceRegistry(backup, encoded);
      for (final old in backups) {
        if (old.path != backup.path) {
          old.deleteSync();
        }
      }
    } on FileSystemException {
      // A previous snapshot can still be used.
    }
  }

  /// Registers a brand-new user-supplied `.param + .bin` ncnn model into `models_cache/custom_<slug>/`.
  static Future<CustomModelRecord> registerCustomModel({
    required String displayName,
    required String category,
    required int nativeScale,
    required List<String> sourcePaths,
  }) {
    return _withRegistryLock(() async {
      if (category == 'demoire'
          ? nativeScale != 1
          : !const {'photo_sr', 'anime_sr', 'rife_interp'}.contains(category) ||
              nativeScale < 2 || nativeScale > 4) {
        throw ArgumentError('模型分类与原生倍率不匹配');
      }
      final cleanName = displayName.trim();
      if (cleanName.isEmpty) {
        throw StateError('请填写自定义模型名称');
      }

      // Validate exactly one unambiguous paired `.param` + `.bin` before touching disk
      final paramMap = <String, File>{};
      final binMap = <String, File>{};
      for (final src in sourcePaths) {
        final f = File(src);
        if (!await f.exists()) continue;
        final name = src.split(Platform.pathSeparator).last;
        if (!_safeSegmentRe.hasMatch(name) || name.contains('..')) continue;
        final lower = name.toLowerCase();
        if (lower.endsWith('.param') &&
            await _isValidNcnnFile(f, isParam: true)) {
          paramMap[lower.substring(0, lower.length - 6)] = f;
        } else if (lower.endsWith('.bin') &&
            await _isValidNcnnFile(f, isParam: false)) {
          binMap[lower.substring(0, lower.length - 4)] = f;
        }
      }
      final pairedStems =
          paramMap.keys.toSet().intersection(binMap.keys.toSet()).toList();
      if (pairedStems.isEmpty) {
        throw StateError('请同时选择同名的 .param 与 .bin 成对 ncnn 权重文件');
      }
      if (pairedStems.length > 1) {
        throw StateError('单次仅支持注册 1 组同名 .param/.bin 权重（当前检测到 ${pairedStems.length} 组）');
      }

      final stem = pairedStems.first;
      final srcParam = paramMap[stem]!;
      final srcBin = binMap[stem]!;
      final pName = srcParam.path.split(Platform.pathSeparator).last;
      final bName = srcBin.path.split(Platform.pathSeparator).last;

      final slugBase = cleanName
          .toLowerCase()
          .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
          .replaceAll(RegExp(r'^-+|-+$'), '');
      final rng = math.Random.secure();
      String id = '';
      late Directory dir;
      for (int attempt = 0; attempt < 8; attempt++) {
        final randHex = rng.nextInt(0xFFFFFF).toRadixString(16).padLeft(6, '0');
        final ts = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
        id = 'custom-${slugBase.isEmpty ? 'model' : slugBase}-$ts-$randHex';
        dir = _safeModelDir(id);
        if (!await dir.exists()) break;
      }

      final existing = await loadCustomModels(throwOnCorrupt: true);
      await dir.create(recursive: true);
      try {
        await srcParam.copy('${dir.path}${Platform.pathSeparator}$pName');
        await srcBin.copy('${dir.path}${Platform.pathSeparator}$bName');
        final totalBytes = await srcParam.length() + await srcBin.length();

        final record = CustomModelRecord(
          id: id,
          name: cleanName,
          category: category,
          nativeScale: nativeScale,
          sizeBytes: totalBytes,
          description: category == 'demoire'
              ? '用户自定义导入的 1× 神经网络去摩尔纹/预处理模型。'
              : '用户自定义导入的 ncnn Vulkan 模型（原生 x$nativeScale）。',
          paramFile: pName,
          binFile: bName,
        );
        _saveCustomModels([...existing, record]);
        return record;
      } catch (_) {
        if (await dir.exists()) {
          await dir.delete(recursive: true).catchError((_) => dir);
        }
        rethrow;
      }
    });
  }

  /// Deletes a user-imported custom model's directory and removes it from `custom_models.json`.
  static Future<void> deleteCustomModel(String modelId) {
    return _withRegistryLock(() async {
      final existing = await loadCustomModels(throwOnCorrupt: true);
      final filtered = existing.where((m) => m.id != modelId).toList();
      if (filtered.length == existing.length || !modelId.startsWith('custom-')) {
        return;
      }
      final dir = _safeModelDir(modelId);
      final staged = Directory('${dir.path}.__deleting');
      final move = dir.existsSync();
      if (move) {
        if (staged.existsSync()) {
          throw StateError('模型隔离目录已存在，已中止删除');
        }
        dir.renameSync(staged.path);
      }
      try {
        _saveCustomModels(filtered);
      } catch (_) {
        if (move) {
          staged.renameSync(dir.path);
        }
        rethrow;
      }
      if (move) {
        await staged.delete(recursive: true);
      }
    });
  }
}

class CustomModelRecord {
  const CustomModelRecord({
    required this.id,
    required this.name,
    required this.category,
    required this.nativeScale,
    required this.sizeBytes,
    required this.description,
    this.paramFile = '',
    this.binFile = '',
  });

  final String id;
  final String name;
  final String category;
  final int nativeScale;
  final int sizeBytes;
  final String description;
  final String paramFile;
  final String binFile;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'category': category,
        'native_scale': nativeScale,
        'size_bytes': sizeBytes,
        'description': description,
        'param_file': paramFile,
        'bin_file': binFile,
      };

  factory CustomModelRecord.fromJson(Map<String, dynamic> m) =>
      CustomModelRecord(
        id: m['id'] as String,
        name: m['name'] as String,
        category: m['category'] as String? ?? 'photo_sr',
        nativeScale: (m['native_scale'] as num?)?.toInt() ?? 4,
        sizeBytes: (m['size_bytes'] as num?)?.toInt() ?? 0,
        description: m['description'] as String? ?? '自定义 ncnn 模型',
        paramFile: m['param_file'] as String? ?? '',
        binFile: m['bin_file'] as String? ?? '',
      );
}

// FIPS 180-4 SHA-256. One block and one message schedule per mirror attempt.
class _Sha256 {
  static const _mask = 0xffffffff;
  static const _k = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5,
    0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
    0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
    0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
    0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
    0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];
  final _state = Uint32List.fromList([
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ]);
  final _words = Uint32List(64);
  final _block = Uint8List(64);
  int _length = 0;

  void add(List<int> bytes) {
    for (var start = 0; start < bytes.length;) {
      final offset = _length & 63;
      final count = math.min(64 - offset, bytes.length - start);
      _block.setRange(offset, offset + count, bytes, start);
      _length += count;
      start += count;
      if (offset + count == 64) _compress();
    }
  }

  String finish() {
    final used = _length & 63;
    final tail = Uint8List((used < 56 ? 64 : 128) - used);
    tail[0] = 0x80;
    ByteData.sublistView(tail).setUint64(tail.length - 8, _length * 8);
    add(tail);
    return _state.map((v) => v.toRadixString(16).padLeft(8, '0')).join();
  }

  static int _rotate(int v, int n) => ((v >>> n) | (v << (32 - n))) & _mask;

  void _compress() {
    final data = ByteData.sublistView(_block);
    final w = _words;
    for (var i = 0; i < 16; i++) {
      w[i] = data.getUint32(i * 4);
    }
    for (var i = 16; i < 64; i++) {
      final x = w[i - 15];
      final y = w[i - 2];
      final s0 = _rotate(x, 7) ^ _rotate(x, 18) ^ (x >>> 3);
      final s1 = _rotate(y, 17) ^ _rotate(y, 19) ^ (y >>> 10);
      w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    var [a, b, c, d, e, f, g, h] = _state;
    for (var i = 0; i < 64; i++) {
      final s1 = _rotate(e, 6) ^ _rotate(e, 11) ^ _rotate(e, 25);
      final t1 = h + s1 + ((e & f) ^ (~e & g)) + _k[i] + w[i];
      final s0 = _rotate(a, 2) ^ _rotate(a, 13) ^ _rotate(a, 22);
      final t2 = s0 + ((a & b) ^ (a & c) ^ (b & c));
      h = g;
      g = f;
      f = e;
      e = (d + t1) & _mask;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & _mask;
    }
    _state[0] += a;
    _state[1] += b;
    _state[2] += c;
    _state[3] += d;
    _state[4] += e;
    _state[5] += f;
    _state[6] += g;
    _state[7] += h;
  }
}
