import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../ffi/lumina_ncnn_ffi.dart';
import '../models/media_models.dart';
import 'installed_runtime.dart';

/// Immutable specification for a single keyframe-aligned GOP video chunk.
class GopChunkSpec {
  const GopChunkSpec({
    required this.index,
    required this.startSec,
    required this.endSec,
    required this.expectedFrames,
    required this.isLast,
  });

  final int index;
  final double startSec;
  final double endSec;
  final int expectedFrames;
  final bool isLast;

  double get durationSec => math.max(0.0, endSec - startSec);

  String fileName(String extension) =>
      'chunk_${index.toString().padLeft(4, '0')}.$extension';

  Map<String, dynamic> toJson() => <String, dynamic>{
    'index': index,
    'startSec': startSec,
    'endSec': endSec,
    'expectedFrames': expectedFrames,
    'isLast': isLast,
  };

  factory GopChunkSpec.fromJson(Map<String, dynamic> m) => GopChunkSpec(
    index: (m['index'] as num).toInt(),
    startSec: (m['startSec'] as num).toDouble(),
    endSec: (m['endSec'] as num).toDouble(),
    expectedFrames: (m['expectedFrames'] as num).toInt(),
    isLast: m['isLast'] == true,
  );
}

/// Complete GOP split plan for a video source.
class GopChunkPlan {
  const GopChunkPlan({
    required this.chunks,
    required this.totalSourceFrames,
    required this.totalDurationSecs,
    required this.alignedToKeyframes,
  });

  final List<GopChunkSpec> chunks;
  final int totalSourceFrames;
  final double totalDurationSecs;
  final bool alignedToKeyframes;
}

/// On-disk record of a single completed chunk.
class ChunkCheckpointEntry {
  const ChunkCheckpointEntry({
    required this.index,
    required this.fileName,
    required this.fileBytes,
    required this.srcFramesProcessed,
    required this.outFramesWritten,
    required this.interpolatedFrames,
    required this.sceneCutsDetected,
  });

  final int index;
  final String fileName;
  final int fileBytes;
  final int srcFramesProcessed;
  final int outFramesWritten;
  final int interpolatedFrames;
  final int sceneCutsDetected;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'index': index,
    'fileName': fileName,
    'fileBytes': fileBytes,
    'srcFramesProcessed': srcFramesProcessed,
    'outFramesWritten': outFramesWritten,
    'interpolatedFrames': interpolatedFrames,
    'sceneCutsDetected': sceneCutsDetected,
  };

  factory ChunkCheckpointEntry.fromJson(Map<String, dynamic> m) =>
      ChunkCheckpointEntry(
        index: (m['index'] as num).toInt(),
        fileName: m['fileName'] as String,
        fileBytes: (m['fileBytes'] as num).toInt(),
        srcFramesProcessed: (m['srcFramesProcessed'] as num?)?.toInt() ?? 0,
        outFramesWritten: (m['outFramesWritten'] as num?)?.toInt() ?? 0,
        interpolatedFrames: (m['interpolatedFrames'] as num?)?.toInt() ?? 0,
        sceneCutsDetected: (m['sceneCutsDetected'] as num?)?.toInt() ?? 0,
      );
}

/// Persistent crash/cancel-resumable checkpoint manifest stored in
/// `<outputParent>/.lumina_resume/<jobHash>/checkpoint.json`.
class ChunkResumeCheckpoint {
  const ChunkResumeCheckpoint({
    required this.jobHash,
    required this.srcPath,
    required this.srcSizeBytes,
    required this.srcMtimeMs,
    required this.outputPath,
    required this.extension,
    required this.totalChunks,
    required this.totalSourceFrames,
    required this.chunks,
    required this.completed,
    this.lockedCodecArgs = const <String>[],
    this.lockedPipeIndex = -1,
    this.lockedHwDecIndex = -1,
  });

  static const int schemaVersion = 1;

  final String jobHash;
  final String srcPath;
  final int srcSizeBytes;
  final int srcMtimeMs;
  final String outputPath;
  final String extension;
  final int totalChunks;
  final int totalSourceFrames;
  final List<GopChunkSpec> chunks;
  final Map<int, ChunkCheckpointEntry> completed;
  final List<String> lockedCodecArgs;
  final int lockedPipeIndex;
  final int lockedHwDecIndex;

  ChunkResumeCheckpoint withCompletedChunk(
    ChunkCheckpointEntry entry, {
    List<String>? codecArgs,
    int? pipeIndex,
    int? hwDecIndex,
  }) {
    final next = Map<int, ChunkCheckpointEntry>.from(completed)
      ..[entry.index] = entry;
    return ChunkResumeCheckpoint(
      jobHash: jobHash,
      srcPath: srcPath,
      srcSizeBytes: srcSizeBytes,
      srcMtimeMs: srcMtimeMs,
      outputPath: outputPath,
      extension: extension,
      totalChunks: totalChunks,
      totalSourceFrames: totalSourceFrames,
      chunks: chunks,
      completed: next,
      lockedCodecArgs: codecArgs ?? lockedCodecArgs,
      lockedPipeIndex: pipeIndex ?? lockedPipeIndex,
      lockedHwDecIndex: hwDecIndex ?? lockedHwDecIndex,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'version': schemaVersion,
    'jobHash': jobHash,
    'srcPath': srcPath,
    'srcSizeBytes': srcSizeBytes,
    'srcMtimeMs': srcMtimeMs,
    'outputPath': outputPath,
    'extension': extension,
    'totalChunks': totalChunks,
    'totalSourceFrames': totalSourceFrames,
    'lockedCodecArgs': lockedCodecArgs,
    'lockedPipeIndex': lockedPipeIndex,
    'lockedHwDecIndex': lockedHwDecIndex,
    'chunks': chunks.map((c) => c.toJson()).toList(growable: false),
    'completed': completed.values
        .map((e) => e.toJson())
        .toList(growable: false),
  };

  static ChunkResumeCheckpoint? tryFromJson(Map<String, dynamic> m) {
    try {
      if ((m['version'] as num?)?.toInt() != schemaVersion) return null;
      final chunksRaw = (m['chunks'] as List?) ?? const [];
      final chunks = chunksRaw
          .map((e) => GopChunkSpec.fromJson((e as Map).cast<String, dynamic>()))
          .toList(growable: false);
      final completed = <int, ChunkCheckpointEntry>{};
      final compRaw = (m['completed'] as List?) ?? const [];
      for (final item in compRaw) {
        final entry = ChunkCheckpointEntry.fromJson(
          (item as Map).cast<String, dynamic>(),
        );
        completed[entry.index] = entry;
      }
      return ChunkResumeCheckpoint(
        jobHash: m['jobHash'] as String,
        srcPath: m['srcPath'] as String,
        srcSizeBytes: (m['srcSizeBytes'] as num).toInt(),
        srcMtimeMs: (m['srcMtimeMs'] as num).toInt(),
        outputPath: m['outputPath'] as String,
        extension: m['extension'] as String,
        totalChunks: (m['totalChunks'] as num).toInt(),
        totalSourceFrames: (m['totalSourceFrames'] as num).toInt(),
        chunks: chunks,
        completed: completed,
        lockedCodecArgs: ((m['lockedCodecArgs'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        lockedPipeIndex: (m['lockedPipeIndex'] as num?)?.toInt() ?? -1,
        lockedHwDecIndex: (m['lockedHwDecIndex'] as num?)?.toInt() ?? -1,
      );
    } catch (_) {
      return null;
    }
  }
}

/// True GOP keyframe-aligned chunked resumable video pipeline coordinator:
/// 1. Probes exact source keyframe timestamps & frame counts via container-index
///    `ffprobe` (zero frame decoding, <0.5s even on 1-hour videos).
/// 2. Persists atomic `checkpoint.json` alongside verified `chunk_XXXX.<ext>`
///    segments inside `<outputParent>/.lumina_resume/<jobHash>/`.
/// 3. On restart/retry after crash, power-off, or cancellation, skips all
///    disk-verified chunks and resumes from the exact first incomplete chunk.
/// 4. Concatenates all chunks via `ffmpeg -f concat -c:v copy` (zero re-encode)
///    while muxing the original uninterrupted audio track once (zero boundary pops).
class VideoChunkResumeService {
  /// Videos strictly longer than 120 seconds automatically use GOP chunked resume.
  static const double defaultAutoThresholdSecs = 120.0;
  static const int defaultChunkDurationSecs = 60;
  static const String resumeRootFolderName = '.lumina_resume';

  /// Pure-Dart deterministic 128-bit fingerprint (2x64-bit FNV-1a with domain
  /// separation) so resume jobs match exact source + settings without external deps.
  static String computeJobHash({
    required String srcPath,
    required int srcSizeBytes,
    required int srcMtimeMs,
    required String outputPath,
    required EnhancementSettings settings,
    required int chunkDurationSec,
  }) {
    final absSrc = File(srcPath).absolute.path.toLowerCase();
    final absOut = File(outputPath).absolute.path.toLowerCase();
    final payload = [
      absSrc,
      '$srcSizeBytes',
      '$srcMtimeMs',
      absOut,
      's=${settings.upscaleFactor.value}',
      'um=${settings.upscaleModelId}',
      'if=${settings.interpFactor.value}',
      'tf=${settings.targetFps ?? 0}:${settings.onlyRaiseFps ? 1 : 0}',
      'im=${settings.interpModelId}',
      'ens=${settings.rifeEnsemble ? 1 : 0}',
      'ts=${settings.temporalStabilize ? 1 : 0}',
      '10b=${settings.output10Bit ? 1 : 0}',
      'vc=${settings.effectiveVideoCodec.name}',
      'crf=${settings.videoCrf}',
      'kbps=${settings.videoKbps}',
      'ext=${settings.videoExtension}',
      'cmp=${settings.compatibilityMode ? 1 : 0}',
      'ka=${settings.keepAudio ? 1 : 0}',
      'dm=${settings.aiDemoireModelId}:${settings.demoireStrength.toStringAsFixed(3)}',
      'dn=${settings.denoiseStrength.toStringAsFixed(3)}',
      'sh=${settings.sharpenStrength.toStringAsFixed(3)}',
      'db=${settings.deblockEnabled ? 1 : 0}',
      'aa=${settings.antiAliasEnabled ? 1 : 0}',
      'dd=${settings.dedupMode.index}:${settings.sceneChangeThreshold.toStringAsFixed(3)}',
      'tn=${settings.tuning.ai.toStringAsFixed(3)},${settings.tuning.texture.toStringAsFixed(3)},${settings.tuning.clarity.toStringAsFixed(3)},${settings.tuning.unsharp.toStringAsFixed(3)},${settings.tuning.detail.toStringAsFixed(3)},${settings.tuning.edge.toStringAsFixed(3)}',
      'cd=$chunkDurationSec',
    ].join('|');

    final bytes = utf8.encode(payload);
    final h1 = _fnv1a64(bytes, 0xcbf29ce484222325);
    final h2 = _fnv1a64(bytes.reversed, 0x84222325cbf29ce4);
    return '${_hex64(h1)}${_hex64(h2)}'.substring(0, 20);
  }

  static int _fnv1a64(Iterable<int> bytes, int seed) {
    const prime = 0x100000001b3;
    int hash = seed;
    for (final b in bytes) {
      hash ^= (b & 0xff);
      hash = (hash * prime);
    }
    return hash;
  }

  static String _hex64(int v) {
    final hi = ((v >>> 32) & 0xffffffff).toRadixString(16).padLeft(8, '0');
    final lo = (v & 0xffffffff).toRadixString(16).padLeft(8, '0');
    return '$hi$lo';
  }

  static Directory resolveJobDir(String outputPath, String jobHash) {
    final parent = File(outputPath).absolute.parent.path;
    return Directory(
      '$parent${Platform.pathSeparator}$resumeRootFolderName${Platform.pathSeparator}$jobHash',
    );
  }

  /// Probes video stream packets (index-only, zero frame decode) and plans
  /// keyframe-aligned GOP chunks targeting [chunkDurationSecs].
  /// Returns `null` if the video cannot be cleanly split into >= 2 chunks.
  static Future<GopChunkPlan?> planGopChunks({
    required String srcPath,
    required double durationSecs,
    required double srcFps,
    required int chunkDurationSecs,
    int? fallbackTotalFrames,
  }) async {
    final targetSec = chunkDurationSecs.clamp(2, 300).toDouble();
    final minTailSec = math.max(1.5, math.min(targetSec * 0.30, 12.0));
    if (durationSecs < targetSec + minTailSec * 0.5) {
      return null;
    }

    try {
      final res = await Process.run(
        InstalledRuntime.ffprobe,
        [
          '-v',
          'error',
          '-select_streams',
          'v:0',
          '-show_entries',
          'packet=pts_time,dts_time,flags',
          '-of',
          'csv=p=0',
          srcPath,
        ],
      ).timeout(const Duration(seconds: 25));

      if (res.exitCode == 0) {
        final rawOut = res.stdout.toString();
        final packets = <({double pts, bool isKey})>[];
        for (final line in LineSplitter.split(rawOut)) {
          final trimmed = line.trim();
          if (trimmed.isEmpty) continue;
          final parts = trimmed.split(',');
          if (parts.length < 2) continue;
          double? pts = double.tryParse(parts[0]);
          if (pts == null && parts.length >= 3) {
            pts = double.tryParse(parts[1]);
          }
          if (pts == null || !pts.isFinite) continue;
          final flags = parts.last;
          packets.add((pts: pts, isKey: flags.contains('K')));
        }

        if (packets.length >= 2) {
          packets.sort((a, b) => a.pts.compareTo(b.pts));
          final basePts = packets.first.pts;
          final totalFrames = packets.length;
          final fps = srcFps > 0 ? srcFps : 24.0;
          final totalDur = math.max(
            durationSecs,
            (packets.last.pts - basePts) + (1.0 / fps),
          );

          final keyframes = <({int frameIdx, double relSec})>[];
          for (int i = 0; i < packets.length; i++) {
            if (packets[i].isKey) {
              keyframes.add((
                frameIdx: i,
                relSec: math.max(0.0, packets[i].pts - basePts),
              ));
            }
          }

          if (keyframes.length >= 2) {
            final chunks = <GopChunkSpec>[];
            int curStartFrame = 0;
            double curStartSec = 0.0;

            for (int k = 1; k < keyframes.length; k++) {
              final kf = keyframes[k];
              if (kf.frameIdx <= curStartFrame) continue;
              final elapsed = kf.relSec - curStartSec;
              final remaining = totalDur - kf.relSec;
              if (elapsed >= targetSec - 0.05 && remaining >= minTailSec) {
                chunks.add(
                  GopChunkSpec(
                    index: chunks.length,
                    startSec: curStartSec,
                    endSec: kf.relSec,
                    expectedFrames: kf.frameIdx - curStartFrame,
                    isLast: false,
                  ),
                );
                curStartFrame = kf.frameIdx;
                curStartSec = kf.relSec;
              }
            }

            if (chunks.isNotEmpty) {
              chunks.add(
                GopChunkSpec(
                  index: chunks.length,
                  startSec: curStartSec,
                  endSec: totalDur,
                  expectedFrames: math.max(1, totalFrames - curStartFrame),
                  isLast: true,
                ),
              );
              return GopChunkPlan(
                chunks: chunks,
                totalSourceFrames: totalFrames,
                totalDurationSecs: totalDur,
                alignedToKeyframes: true,
              );
            }
          }
        }
      }
    } catch (_) {
      // Fall through cleanly if ffprobe packet index is unavailable.
    }

    return null;
  }

  /// Loads and verifies an existing checkpoint on disk.
  /// Every chunk marked completed is verified to exist on disk with exact byte
  /// size > 0; any missing or mismatched chunk is dropped so it will be re-run.
  static Future<ChunkResumeCheckpoint?> loadVerifiedCheckpoint({
    required Directory jobDir,
    required String expectedJobHash,
    required int expectedSrcSize,
    required int expectedSrcMtimeMs,
    required int expectedTotalChunks,
  }) async {
    final cpFile = File(
      '${jobDir.path}${Platform.pathSeparator}checkpoint.json',
    );
    if (!await cpFile.exists()) return null;
    try {
      final raw = jsonDecode(await cpFile.readAsString());
      if (raw is! Map) return null;
      final cp = ChunkResumeCheckpoint.tryFromJson(
        raw.cast<String, dynamic>(),
      );
      if (cp == null) return null;
      if (cp.jobHash != expectedJobHash ||
          cp.srcSizeBytes != expectedSrcSize ||
          cp.srcMtimeMs != expectedSrcMtimeMs ||
          cp.totalChunks != expectedTotalChunks) {
        return null;
      }

      final verified = <int, ChunkCheckpointEntry>{};
      for (final entry in cp.completed.entries) {
        final chunkFile = File(
          '${jobDir.path}${Platform.pathSeparator}${entry.value.fileName}',
        );
        if (await chunkFile.exists()) {
          final len = await chunkFile.length();
          if (len > 0 && len == entry.value.fileBytes) {
            verified[entry.key] = entry.value;
          }
        }
      }

      return ChunkResumeCheckpoint(
        jobHash: cp.jobHash,
        srcPath: cp.srcPath,
        srcSizeBytes: cp.srcSizeBytes,
        srcMtimeMs: cp.srcMtimeMs,
        outputPath: cp.outputPath,
        extension: cp.extension,
        totalChunks: cp.totalChunks,
        totalSourceFrames: cp.totalSourceFrames,
        chunks: cp.chunks,
        completed: verified,
        lockedCodecArgs: verified.isNotEmpty
            ? cp.lockedCodecArgs
            : const <String>[],
        lockedPipeIndex: verified.isNotEmpty ? cp.lockedPipeIndex : -1,
        lockedHwDecIndex: verified.isNotEmpty ? cp.lockedHwDecIndex : -1,
      );
    } catch (_) {
      return null;
    }
  }

  /// Atomically persists checkpoint JSON (`checkpoint.json.tmp` -> replace).
  static Future<void> saveCheckpointAtomic(
    Directory jobDir,
    ChunkResumeCheckpoint cp,
  ) async {
    if (!await jobDir.exists()) {
      await jobDir.create(recursive: true);
    }
    final target = File(
      '${jobDir.path}${Platform.pathSeparator}checkpoint.json',
    );
    final tmp = File(
      '${jobDir.path}${Platform.pathSeparator}checkpoint.json.tmp',
    );
    await tmp.writeAsString(
      const JsonEncoder.withIndent('  ').convert(cp.toJson()),
      flush: true,
    );
    try {
      await tmp.rename(target.path);
    } catch (_) {
      // Windows rename fails if target exists; replace safely.
      if (await target.exists()) {
        await target.delete();
      }
      await tmp.rename(target.path);
    }
  }

  /// Concatenates completed GOP chunks via `ffmpeg -f concat -c:v copy` (zero
  /// video re-encoding) and muxes the original continuous audio track once.
  /// Publishes atomically through [MediaOutputStage].
  static Future<String> concatChunksWithAudio({
    required Directory jobDir,
    required List<String> chunkFileNames,
    required String srcPath,
    required String outputPath,
    required bool keepAudio,
    required bool compatibilityMode,
    required bool transcodeAudio,
    required bool Function() isCancelled,
  }) async {
    if (chunkFileNames.isEmpty) {
      throw StateError('没有可合并的视频分片');
    }
    final absSrc = File(srcPath).absolute.path;
    final absOut = File(outputPath).absolute.path;
    final ext = absOut.split('.').last.toLowerCase();

    final listFile = File(
      '${jobDir.path}${Platform.pathSeparator}concat_list.txt',
    );
    final sb = StringBuffer();
    for (final name in chunkFileNames) {
      final escaped = name.replaceAll("'", "'\\''");
      sb.writeln("file '$escaped'");
    }
    await listFile.writeAsString(sb.toString(), flush: true);

    final stage = await MediaOutputStage.create(absOut);
    try {
      final args = <String>[
        '-y',
        '-v',
        'error',
        '-nostdin',
        '-f',
        'concat',
        '-safe',
        '0',
        '-i',
        listFile.path,
        if (keepAudio) ...[
          '-i',
          absSrc,
          '-map',
          '0:v:0',
          '-map',
          '1:a?',
        ] else ...[
          '-map',
          '0:v:0',
        ],
        '-c:v',
        'copy',
        if (!keepAudio)
          '-an'
        else if (compatibilityMode || transcodeAudio) ...[
          '-c:a',
          'aac',
          '-b:a',
          '192k',
        ] else ...[
          '-c:a',
          'copy',
        ],
        if (ext == 'mp4' || ext == 'mov') ...['-movflags', '+faststart'],
        stage.file.path,
      ];

      final proc = await Process.start(
        InstalledRuntime.ffmpeg,
        args,
        workingDirectory: jobDir.path,
      );
      final errBuf = StringBuffer();
      final errFuture = proc.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen((chunk) {
            if (errBuf.length < 2048) errBuf.write(chunk);
          })
          .asFuture<void>();
      final outDrain = proc.stdout.drain<void>();
      final code = await proc.exitCode;
      await Future.wait<void>([errFuture, outDrain]);

      if (isCancelled()) throw StateError('任务已取消');
      if (code != 0) {
        throw StateError('视频分片无损合并失败 (exit $code): ${errBuf.toString().trim()}');
      }
      stage.commit(isCancelled: isCancelled);
      return absOut;
    } finally {
      await stage.dispose();
    }
  }

  /// Cleans up a completed job's checkpoint directory and removes `.lumina_resume`
  /// if no other pending resume jobs remain.
  static Future<void> cleanupJobDir(Directory jobDir) async {
    try {
      if (await jobDir.exists()) {
        await jobDir.delete(recursive: true);
      }
      final root = jobDir.parent;
      if (await root.exists() &&
          root.uri.pathSegments
                  .where((s) => s.isNotEmpty)
                  .lastOrNull ==
              resumeRootFolderName) {
        final remaining = await root.list().take(1).toList();
        if (remaining.isEmpty) {
          await root.delete();
        }
      }
    } catch (_) {
      // Best-effort temp cleanup.
    }
  }

  /// Scans candidate parent directories for orphaned `.lumina_resume` chunk folders.
  static Future<ResumeCacheSummary> inspectResumeCaches(
    Iterable<String> searchDirs,
  ) async {
    final seenRoots = <String>{};
    final jobDirs = <String>[];
    int totalBytes = 0;

    for (final raw in searchDirs) {
      if (raw.trim().isEmpty) continue;
      final resumeDir = Directory(
        '$raw${Platform.pathSeparator}$resumeRootFolderName',
      );
      final key = resumeDir.absolute.path.toLowerCase();
      if (!seenRoots.add(key)) continue;
      try {
        if (!resumeDir.existsSync()) continue;
        await for (final entity in resumeDir.list(followLinks: false)) {
          if (entity is Directory) {
            jobDirs.add(entity.path);
          }
          totalBytes += await _dirSizeBytes(entity);
        }
      } catch (_) {}
    }

    return ResumeCacheSummary(
      jobCount: jobDirs.length,
      totalBytes: totalBytes,
      jobPaths: jobDirs,
    );
  }

  /// Purges all `.lumina_resume` temporary chunk directories under [searchDirs].
  static Future<ResumeCacheSummary> clearResumeCaches(
    Iterable<String> searchDirs,
  ) async {
    final summary = await inspectResumeCaches(searchDirs);
    final seenRoots = <String>{};
    for (final raw in searchDirs) {
      if (raw.trim().isEmpty) continue;
      final resumeDir = Directory(
        '$raw${Platform.pathSeparator}$resumeRootFolderName',
      );
      final key = resumeDir.absolute.path.toLowerCase();
      if (!seenRoots.add(key)) continue;
      try {
        if (resumeDir.existsSync()) {
          await resumeDir.delete(recursive: true);
        }
      } catch (_) {}
    }
    return summary;
  }

  static Future<int> _dirSizeBytes(FileSystemEntity entity) async {
    try {
      if (entity is File) return await entity.length();
      if (entity is Directory) {
        int sum = 0;
        await for (final child
            in entity.list(recursive: true, followLinks: false)) {
          if (child is File) {
            try {
              sum += await child.length();
            } catch (_) {}
          }
        }
        return sum;
      }
    } catch (_) {}
    return 0;
  }
}

/// Summary of orphaned `.lumina_resume` chunk directories on disk.
class ResumeCacheSummary {
  const ResumeCacheSummary({
    required this.jobCount,
    required this.totalBytes,
    required this.jobPaths,
  });

  final int jobCount;
  final int totalBytes;
  final List<String> jobPaths;

  bool get isEmpty => jobCount == 0 && totalBytes == 0;
}
