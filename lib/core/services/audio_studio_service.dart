import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../ffi/lumina_ncnn_ffi.dart';
import '../models/media_models.dart';
import 'installed_runtime.dart';

/// Audio file extensions accepted directly in Audio Studio (in addition to all video formats).
const Set<String> audioFileExtensions = {
  'mp3',
  'wav',
  'flac',
  'aac',
  'm4a',
  'ogg',
  'opus',
  'wma',
  'aiff',
  'aif',
  'mka',
  'ac3',
  'eac3',
};

bool isSupportedAudioStudioFile(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0 || dot >= path.length - 1) return false;
  final ext = path.substring(dot + 1).toLowerCase();
  return audioFileExtensions.contains(ext) || videoExtensions.contains(ext);
}

enum AudioProcessingMode {
  extractOnly,
  enhance,
  extractVocals,
  removeVocals,
  splitDualTrack,
  remixTracks,
}

enum AudioDenoiseLevel { off, light, medium, strong }

enum AudioOutputFormat { copy, wav, flac, mp3, aac, opus }

class AudioEngineCapabilities {
  const AudioEngineCapabilities({
    required this.hasAiVocalSeparator,
    required this.hasRnnoise,
    required this.aiProviderName,
    this.kimVocalModelPath,
    this.rnnoiseModelPath,
  });

  final bool hasAiVocalSeparator;
  final bool hasRnnoise;
  final String aiProviderName;
  final String? kimVocalModelPath;
  final String? rnnoiseModelPath;
}

class AudioMediaSpec {
  const AudioMediaSpec({
    required this.path,
    required this.fileName,
    required this.isFromVideo,
    required this.fileSizeBytes,
    required this.durationSecs,
    required this.sampleRate,
    required this.channels,
    required this.codecName,
    this.bitrateBps,
    this.videoCodec,
    this.waveformPeaks = const <double>[],
  });

  final String path;
  final String fileName;
  final bool isFromVideo;
  final int fileSizeBytes;
  final double durationSecs;
  final int sampleRate;
  final int channels;
  final String codecName;
  final int? bitrateBps;
  final String? videoCodec;
  final List<double> waveformPeaks;

  AudioMediaSpec copyWith({List<double>? waveformPeaks}) {
    return AudioMediaSpec(
      path: path,
      fileName: fileName,
      isFromVideo: isFromVideo,
      fileSizeBytes: fileSizeBytes,
      durationSecs: durationSecs,
      sampleRate: sampleRate,
      channels: channels,
      codecName: codecName,
      bitrateBps: bitrateBps,
      videoCodec: videoCodec,
      waveformPeaks: waveformPeaks ?? this.waveformPeaks,
    );
  }

  String get channelLabel => switch (channels) {
    1 => 'Mono',
    2 => 'Stereo',
    6 => '5.1',
    8 => '7.1',
    _ => '${channels}ch',
  };

  String get sampleRateLabel => sampleRate >= 1000
      ? '${(sampleRate / 1000).toStringAsFixed(1)} kHz'
      : '$sampleRate Hz';
}

class AudioStudioSettings {
  const AudioStudioSettings({
    this.mode = AudioProcessingMode.extractOnly,
    this.denoiseLevel = AudioDenoiseLevel.off,
    this.lowCutHz = 0,
    this.clarityBoost = 0.0,
    this.declickEnabled = false,
    this.deesserEnabled = false,
    this.loudnessNormEnabled = false,
    this.targetLufs = -14.0,
    this.upsample48k = false,
    this.vocalGainDb = 0.0,
    this.accompanimentGainDb = 0.0,
    this.trimStartFrac = 0.0,
    this.trimEndFrac = 1.0,
    this.outputFormat = AudioOutputFormat.copy,
    this.remuxToSourceVideo = false,
    this.outputDir = '',
  });

  final AudioProcessingMode mode;
  final AudioDenoiseLevel denoiseLevel;
  final int lowCutHz;
  final double clarityBoost;
  final bool declickEnabled;
  final bool deesserEnabled;
  final bool loudnessNormEnabled;
  final double targetLufs;
  final bool upsample48k;
  final double vocalGainDb;
  final double accompanimentGainDb;
  final double trimStartFrac;
  final double trimEndFrac;
  final AudioOutputFormat outputFormat;
  /// When true and source is a video (and mode produces a single processed track),
  /// remuxes the processed audio back into the original video losslessly (`-c:v copy`).
  final bool remuxToSourceVideo;
  final String outputDir;

  bool get hasTrim => trimStartFrac > 0.002 || trimEndFrac < 0.998;

  bool get supportsVideoRemux =>
      mode != AudioProcessingMode.splitDualTrack &&
      mode != AudioProcessingMode.extractOnly;

  bool get needsVocalSeparation =>
      mode == AudioProcessingMode.extractVocals ||
      mode == AudioProcessingMode.removeVocals ||
      mode == AudioProcessingMode.splitDualTrack ||
      mode == AudioProcessingMode.remixTracks;

  /// Vocal-only filters (never applied to instrumental/accompaniment stems or lossless strip).
  bool get hasVocalFilters =>
      denoiseLevel != AudioDenoiseLevel.off ||
      lowCutHz > 0 ||
      clarityBoost > 0.01 ||
      deesserEnabled;

  /// Mastering filters safe for full mixes & instrumental stems.
  bool get hasMasterFilters =>
      declickEnabled || loudnessNormEnabled || upsample48k;

  bool get hasAnyFilter => hasVocalFilters || hasMasterFilters;

  /// Lossless stream copy is strictly honored whenever `extractOnly` + `copy` + no trim,
  /// ignoring any stale vocal/master filter state left from other modes.
  bool get canStreamCopy =>
      mode == AudioProcessingMode.extractOnly &&
      outputFormat == AudioOutputFormat.copy &&
      !hasTrim;

  AudioStudioSettings copyWith({
    AudioProcessingMode? mode,
    AudioDenoiseLevel? denoiseLevel,
    int? lowCutHz,
    double? clarityBoost,
    bool? declickEnabled,
    bool? deesserEnabled,
    bool? loudnessNormEnabled,
    double? targetLufs,
    bool? upsample48k,
    double? vocalGainDb,
    double? accompanimentGainDb,
    double? trimStartFrac,
    double? trimEndFrac,
    AudioOutputFormat? outputFormat,
    bool? remuxToSourceVideo,
    String? outputDir,
  }) {
    return AudioStudioSettings(
      mode: mode ?? this.mode,
      denoiseLevel: denoiseLevel ?? this.denoiseLevel,
      lowCutHz: lowCutHz ?? this.lowCutHz,
      clarityBoost: clarityBoost ?? this.clarityBoost,
      declickEnabled: declickEnabled ?? this.declickEnabled,
      deesserEnabled: deesserEnabled ?? this.deesserEnabled,
      loudnessNormEnabled: loudnessNormEnabled ?? this.loudnessNormEnabled,
      targetLufs: targetLufs ?? this.targetLufs,
      upsample48k: upsample48k ?? this.upsample48k,
      vocalGainDb: vocalGainDb ?? this.vocalGainDb,
      accompanimentGainDb: accompanimentGainDb ?? this.accompanimentGainDb,
      trimStartFrac: trimStartFrac ?? this.trimStartFrac,
      trimEndFrac: trimEndFrac ?? this.trimEndFrac,
      outputFormat: outputFormat ?? this.outputFormat,
      remuxToSourceVideo: remuxToSourceVideo ?? this.remuxToSourceVideo,
      outputDir: outputDir ?? this.outputDir,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'mode': mode.name,
        'denoiseLevel': denoiseLevel.name,
        'lowCutHz': lowCutHz,
        'clarityBoost': clarityBoost,
        'declickEnabled': declickEnabled,
        'deesserEnabled': deesserEnabled,
        'loudnessNormEnabled': loudnessNormEnabled,
        'targetLufs': targetLufs,
        'upsample48k': upsample48k,
        'vocalGainDb': vocalGainDb,
        'accompanimentGainDb': accompanimentGainDb,
        'outputFormat': outputFormat.name,
        'remuxToSourceVideo': remuxToSourceVideo,
      };

  factory AudioStudioSettings.fromJson(
    Map<String, dynamic> json, {
    String outputDir = '',
  }) {
    AudioProcessingMode parseMode(dynamic v) => AudioProcessingMode.values
        .where((e) => e.name == v)
        .firstOrNull ??
        AudioProcessingMode.extractOnly;
    AudioDenoiseLevel parseDenoise(dynamic v) => AudioDenoiseLevel.values
        .where((e) => e.name == v)
        .firstOrNull ??
        AudioDenoiseLevel.off;
    AudioOutputFormat parseFmt(dynamic v) => AudioOutputFormat.values
        .where((e) => e.name == v)
        .firstOrNull ??
        AudioOutputFormat.copy;
    return AudioStudioSettings(
      mode: parseMode(json['mode']),
      denoiseLevel: parseDenoise(json['denoiseLevel']),
      lowCutHz: (json['lowCutHz'] as num?)?.toInt() ?? 0,
      clarityBoost: ((json['clarityBoost'] as num?)?.toDouble() ?? 0.0)
          .clamp(0.0, 1.0),
      declickEnabled: json['declickEnabled'] == true,
      deesserEnabled: json['deesserEnabled'] == true,
      loudnessNormEnabled: json['loudnessNormEnabled'] == true,
      targetLufs: ((json['targetLufs'] as num?)?.toDouble() ?? -14.0)
          .clamp(-24.0, -8.0),
      upsample48k: json['upsample48k'] == true,
      vocalGainDb: ((json['vocalGainDb'] as num?)?.toDouble() ?? 0.0)
          .clamp(-24.0, 12.0),
      accompanimentGainDb:
          ((json['accompanimentGainDb'] as num?)?.toDouble() ?? 0.0)
              .clamp(-24.0, 12.0),
      outputFormat: parseFmt(json['outputFormat']),
      remuxToSourceVideo: json['remuxToSourceVideo'] == true,
      outputDir: outputDir,
    );
  }
}

class AudioTaskItem {
  const AudioTaskItem({
    required this.id,
    required this.media,
    required this.status,
    this.progress = 0.0,
    this.stage = '',
    this.outputPaths = const <String>[],
    this.usedAiSeparator = false,
    this.errorMessage,
  });

  final String id;
  final AudioMediaSpec media;
  final JobStatus status;
  final double progress;
  final String stage;
  final List<String> outputPaths;
  final bool usedAiSeparator;
  final String? errorMessage;

  String? get primaryOutputPath =>
      outputPaths.isNotEmpty ? outputPaths.first : null;

  AudioTaskItem copyWith({
    AudioMediaSpec? media,
    JobStatus? status,
    double? progress,
    String? stage,
    List<String>? outputPaths,
    bool? usedAiSeparator,
    String? errorMessage,
    bool clearError = false,
  }) {
    return AudioTaskItem(
      id: id,
      media: media ?? this.media,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      stage: stage ?? this.stage,
      outputPaths: outputPaths ?? this.outputPaths,
      usedAiSeparator: usedAiSeparator ?? this.usedAiSeparator,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }
}

class AudioProcessOutcome {
  const AudioProcessOutcome({
    required this.outputPaths,
    required this.elapsedMs,
    required this.usedStreamCopy,
    this.usedAiSeparator = false,
    this.usedRnnoise = false,
  });

  final List<String> outputPaths;
  final int elapsedMs;
  final bool usedStreamCopy;
  final bool usedAiSeparator;
  final bool usedRnnoise;
}

/// Offline Audio Studio service modeled on ALH-Pro's audio workshop:
/// - Direct video & audio import with instant stream probing and waveform peaks
/// - Lossless audio stripping from videos (`-vn -c:a copy`) or high-quality format conversion
/// - Real AI neural vocal/accompaniment separation via UVR MDX-Net (`Kim_Vocal_2.onnx`)
///   running on ONNX Runtime DirectML / CUDA GPU (zero phase artifacts, works on mono & stereo)
/// - 3-tier RNNoise neural denoise (`arnndn`) + calibrated FFT denoise, 2nd-order low-cut,
///   tuned declick+declip, targeted de-esser, gain-compensated clarity EQ+compressor,
///   EBU R128 loudness normalization (with sample-rate guard), SoXR 48kHz upsampling,
///   waveform trimming, and 12s live audition preview rendering.
class AudioStudioService {
  static String? _findModelFile(String relativeSubpath) {
    final sep = Platform.pathSeparator;
    final normRel = relativeSubpath.replaceAll('/', sep);
    final roots = <String>[
      LuminaNcnnFfi.resolveModelsCacheDir(),
      if (InstalledRuntime.cache != null) InstalledRuntime.cache!.path,
      if (!Platform.isAndroid) '${Directory.current.path}${sep}models_cache',
    ];
    if (!Platform.isAndroid) {
      try {
        var dir = File(Platform.resolvedExecutable).parent;
        for (int i = 0; i < 6; i++) {
          roots.add('${dir.path}${sep}models_cache');
          final parent = dir.parent;
          if (parent.path == dir.path) break;
          dir = parent;
        }
      } catch (_) {}
    }

    final seen = <String>{};
    for (final r in roots) {
      if (r.isEmpty || !seen.add(r)) continue;
      final candidate = File('$r$sep$normRel');
      if (candidate.existsSync() && candidate.lengthSync() > 1024) {
        return candidate.absolute.path;
      }
    }
    return null;
  }

  /// Resolves local UVR `Kim_Vocal_2.onnx` if installed.
  static String? resolveKimVocal2OnnxPath() =>
      _findModelFile('uvr-kim-vocal-2/Kim_Vocal_2.onnx');

  /// Resolves local RNNoise `sh.rnnn` neural denoise model if installed.
  static String? resolveRnnoiseModelPath() =>
      _findModelFile('rnnoise-models/sh.rnnn');

  /// Probes available AI audio engines (ONNX GPU vocal separator + RNNoise).
  Future<AudioEngineCapabilities> probeCapabilities() async {
    final kimPath = resolveKimVocal2OnnxPath();
    final rnnPath = resolveRnnoiseModelPath();
    bool hasOrt = false;
    String provider = '';
    if (kimPath != null) {
      final ort = await LuminaNcnnFfi.probeOrtBackend();
      hasOrt = ort.runtimeAvailable;
      provider = ort.hasCuda
          ? 'CUDA GPU'
          : (ort.hasDirectMl ? 'DirectML GPU' : 'CPU');
    }
    return AudioEngineCapabilities(
      hasAiVocalSeparator: kimPath != null && hasOrt,
      hasRnnoise: rnnPath != null,
      aiProviderName: provider,
      kimVocalModelPath: kimPath,
      rnnoiseModelPath: rnnPath,
    );
  }

  /// Probes an audio or video file for its primary audio track metadata.
  /// Throws [FormatException] if the file contains no readable audio stream.
  Future<AudioMediaSpec> probeAudioSource(String path) async {
    final file = File(path);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file || stat.size == 0) {
      throw const FormatException('文件不存在或为空');
    }
    final name = file.uri.pathSegments.last;
    final proc = await Process.run(
      InstalledRuntime.ffprobe,
      [
        '-v',
        'quiet',
        '-print_format',
        'json',
        '-show_format',
        '-show_streams',
        file.absolute.path,
      ],
      stdoutEncoding: const Utf8Codec(allowMalformed: true),
      stderrEncoding: const Utf8Codec(allowMalformed: true),
    );
    if (proc.exitCode != 0 || !(proc.stdout as String).trim().startsWith('{')) {
      throw const FormatException('无法解析音视频元数据');
    }

    final parsed = jsonDecode(proc.stdout as String) as Map<String, dynamic>;
    final streams = (parsed['streams'] as List<dynamic>? ?? const []);
    final fmt = (parsed['format'] as Map<String, dynamic>? ?? const {});
    Map<String, dynamic>? aStream;
    Map<String, dynamic>? vStream;
    for (final s in streams) {
      final sm = s as Map<String, dynamic>;
      if (sm['codec_type'] == 'audio' && aStream == null) aStream = sm;
      if (sm['codec_type'] == 'video' &&
          vStream == null &&
          (sm['disposition'] as Map?)?['attached_pic'] != 1) {
        vStream = sm;
      }
    }
    if (aStream == null) {
      throw const FormatException('该素材不包含音轨（纯静音视频或图片）');
    }

    final dur =
        double.tryParse('${aStream['duration'] ?? fmt['duration'] ?? ''}') ??
        0.0;
    final sr = int.tryParse('${aStream['sample_rate'] ?? ''}') ?? 44100;
    final ch = (aStream['channels'] as num?)?.toInt() ?? 2;
    final codec = '${aStream['codec_name'] ?? 'unknown'}';
    final bps =
        int.tryParse('${aStream['bit_rate'] ?? fmt['bit_rate'] ?? ''}');

    return AudioMediaSpec(
      path: file.absolute.path,
      fileName: name,
      isFromVideo: vStream != null,
      fileSizeBytes: stat.size,
      durationSecs: dur.isFinite && dur > 0 ? dur : 0.0,
      sampleRate: sr > 0 ? sr : 44100,
      channels: ch > 0 ? ch : 2,
      codecName: codec,
      bitrateBps: bps,
      videoCodec: vStream?['codec_name'] as String?,
    );
  }

  /// Extracts normalized [barCount] waveform amplitude peaks in `[0.0, 1.0]`
  /// directly from any audio or video file using a single lightweight 4kHz mono decode.
  Future<List<double>> extractWaveformPeaks(
    String path, {
    int barCount = 140,
  }) async {
    Process? proc;
    try {
      proc = await Process.start(InstalledRuntime.ffmpeg, [
        '-nostdin',
        '-v',
        'error',
        '-i',
        File(path).absolute.path,
        '-vn',
        '-sn',
        '-dn',
        '-ac',
        '1',
        '-ar',
        '4000',
        '-f',
        's16le',
        '-',
      ]);
      final builder = BytesBuilder(copy: false);
      const maxBytes = 32 * 1024 * 1024;
      final child = proc;
      await Future.wait<void>([
        child.exitCode,
        child.stdout.forEach((chunk) {
          if (builder.length + chunk.length <= maxBytes) {
            builder.add(chunk);
          } else {
            child.kill(ProcessSignal.sigkill);
          }
        }),
        child.stderr.drain<void>(),
      ]).timeout(const Duration(seconds: 12));

      final raw = builder.takeBytes();
      final totalSamples = raw.length ~/ 2;
      if (totalSamples < 4) return List<double>.filled(barCount, 0.12);

      final samples = Int16List.view(raw.buffer, raw.offsetInBytes, totalSamples);
      final bars = List<double>.filled(barCount, 0.0);
      final step = totalSamples / barCount;
      double maxPeak = 1e-6;

      for (int b = 0; b < barCount; b++) {
        final start = (b * step).floor().clamp(0, totalSamples - 1);
        final end = ((b + 1) * step).ceil().clamp(start + 1, totalSamples);
        final stride = math.max(1, (end - start) ~/ 128);
        double sumSq = 0.0;
        int n = 0;
        int peak = 0;
        for (int i = start; i < end; i += stride) {
          final v = samples[i].abs();
          if (v > peak) peak = v;
          sumSq += v * v;
          n++;
        }
        final rms = n > 0 ? math.sqrt(sumSq / n) : 0.0;
        final combined = (0.65 * rms + 0.35 * peak) / 32768.0;
        bars[b] = combined;
        if (combined > maxPeak) maxPeak = combined;
      }

      final norm = maxPeak > 0.01 ? (1.0 / maxPeak) : 1.0;
      return List<double>.generate(
        barCount,
        (i) => math.pow((bars[i] * norm).clamp(0.0, 1.0), 0.72)
            .toDouble()
            .clamp(0.06, 1.0),
        growable: false,
      );
    } catch (_) {
      proc?.kill(ProcessSignal.sigkill);
      return List<double>.filled(barCount, 0.15);
    }
  }

  /// Resolves the exact file extension for a given output format + source codec.
  String resolveExtension(AudioOutputFormat format, String sourceCodec) {
    return switch (format) {
      AudioOutputFormat.wav => 'wav',
      AudioOutputFormat.flac => 'flac',
      AudioOutputFormat.mp3 => 'mp3',
      AudioOutputFormat.aac => 'm4a',
      AudioOutputFormat.opus => 'opus',
      AudioOutputFormat.copy => switch (sourceCodec.toLowerCase()) {
        'aac' => 'm4a',
        'mp3' => 'mp3',
        'flac' => 'flac',
        'opus' => 'opus',
        'vorbis' => 'ogg',
        'pcm_s16le' || 'pcm_s24le' || 'pcm_s32le' || 'pcm_f32le' => 'wav',
        'ac3' => 'ac3',
        _ => 'mka',
      },
    };
  }

  List<String> _codecArgsFor(AudioOutputFormat format, {required bool copy}) {
    if (copy) return const ['-c:a', 'copy'];
    return switch (format) {
      AudioOutputFormat.wav => const ['-c:a', 'pcm_s16le'],
      AudioOutputFormat.flac => const ['-c:a', 'flac', '-compression_level', '5'],
      AudioOutputFormat.mp3 => const ['-c:a', 'libmp3lame', '-b:a', '320k'],
      AudioOutputFormat.aac => const [
        '-c:a',
        'aac',
        '-b:a',
        '256k',
        '-movflags',
        '+faststart',
      ],
      AudioOutputFormat.opus => const ['-c:a', 'libopus', '-b:a', '192k'],
      AudioOutputFormat.copy => const ['-c:a', 'flac', '-compression_level', '5'],
    };
  }

  static String _escapeFfmpegFilterPath(String path) {
    return path.replaceAll('\\', '/').replaceAll(':', '\\:');
  }

  /// Builds vocal-only restoration & enhancement filters (low-cut, neural denoise,
  /// gentle downward expander, de-esser, and broadcast-calibrated clarity EQ/compressor).
  /// Never applied to instrumental stems or lossless strip mode.
  ({List<String> filters, bool usedRnnoise}) _buildVocalFilters(
    AudioStudioSettings cfg, {
    String? rnnoisePath,
  }) {
    final filters = <String>[];
    bool usedRnnoise = false;

    if (cfg.lowCutHz > 0) {
      filters.add('highpass=f=${cfg.lowCutHz.clamp(40, 240)}:p=2');
    } else if (cfg.denoiseLevel != AudioDenoiseLevel.off) {
      // Gentle sub-bass rumble guard (<60Hz) keeps 50Hz AC hum out of RNNoise without thinning voice
      filters.add('highpass=f=60:p=2');
    }
    if (cfg.declickEnabled) {
      filters.add('adeclick=w=25:o=75:t=2.2:b=2');
      filters.add('adeclip=t=10');
    }

    switch (cfg.denoiseLevel) {
      case AudioDenoiseLevel.off:
        break;
      case AudioDenoiseLevel.light:
        if (rnnoisePath != null) {
          final esc = _escapeFfmpegFilterPath(rnnoisePath);
          filters.add('aresample=48000:resampler=soxr');
          filters.add("arnndn=m='$esc':mix=0.72");
          usedRnnoise = true;
        } else {
          filters.add('afftdn=nr=10:nf=-32:nt=w');
        }
      case AudioDenoiseLevel.medium:
        if (rnnoisePath != null) {
          final esc = _escapeFfmpegFilterPath(rnnoisePath);
          filters.add('aresample=48000:resampler=soxr');
          filters.add("arnndn=m='$esc':mix=0.95");
          // Smooth downward expander silences pause hiss without hard-gate breathing
          filters.add(
            'compand=attacks=0.01:decays=0.18:points=-90/-110|-46/-58|-34/-34|0/0',
          );
          usedRnnoise = true;
        } else {
          filters.add('afftdn=nr=16:nf=-28:nt=w');
          filters.add(
            'compand=attacks=0.01:decays=0.18:points=-90/-110|-46/-58|-34/-34|0/0',
          );
        }
      case AudioDenoiseLevel.strong:
        if (rnnoisePath != null) {
          final esc = _escapeFfmpegFilterPath(rnnoisePath);
          filters.add('aresample=48000:resampler=soxr');
          // Pure strong speech denoise (never hijacks enhance mode into music vocal separation!)
          filters.add("arnndn=m='$esc':mix=1.0");
          filters.add(
            'compand=attacks=0.008:decays=0.16:points=-90/-118|-42/-60|-30/-30|0/0',
          );
          usedRnnoise = true;
        } else {
          filters.add('afftdn=nr=20:nf=-25:nt=w');
          filters.add(
            'compand=attacks=0.008:decays=0.16:points=-90/-118|-42/-60|-30/-30|0/0',
          );
        }
    }

    if (cfg.deesserEnabled) {
      // Calibrated to the true 5.5–8.5 kHz human sibilance band
      filters.add('deesser=i=0.40:m=0.45:f=0.48:s=o');
    }

    if (cfg.clarityBoost > 0.01) {
      final c = cfg.clarityBoost.clamp(0.0, 1.0);
      final mudCutDb = (-c * 2.0).toStringAsFixed(2);
      final presenceDb = (c * 2.6).toStringAsFixed(2);
      final airDb = (c * 1.4).toStringAsFixed(2);
      // Bounded makeup gain (<= 1.22x / +1.7dB) prevents re-amplifying background noise!
      final makeup = (1.0 + c * 0.22).toStringAsFixed(2);
      filters.add('equalizer=f=240:t=q:w=1.1:g=$mudCutDb');
      filters.add('equalizer=f=2800:t=q:w=1.2:g=$presenceDb');
      filters.add('equalizer=f=7500:t=q:w=1.0:g=$airDb');
      filters.add(
        'acompressor=threshold=-18dB:ratio=1.8:attack=12:release=140:makeup=$makeup',
      );
      filters.add('alimiter=limit=0.95');
    }

    return (filters: filters, usedRnnoise: usedRnnoise);
  }

  /// Builds music-safe mastering filters (declick, 2-pass linear EBU R128 loudnorm,
  /// peak limiter, SoXR 48kHz upsampling, and sample-rate / FLAC frame-size guards).
  List<String> _buildMasterFilters(
    AudioStudioSettings cfg, {
    required int sourceSampleRate,
    bool includeDeclick = false,
    Map<String, String>? measuredLoudnorm,
  }) {
    final filters = <String>[];
    if (includeDeclick && cfg.declickEnabled) {
      filters.add('adeclick=w=25:o=75:t=2.2:b=2');
      filters.add('adeclip=t=10');
    }
    if (cfg.loudnessNormEnabled) {
      final lufs = cfg.targetLufs.clamp(-24.0, -9.0).toStringAsFixed(1);
      if (measuredLoudnorm != null) {
        filters.add(
          'loudnorm=I=$lufs:TP=-1.0:LRA=11:'
          'measured_I=${measuredLoudnorm['input_i']}:'
          'measured_LRA=${measuredLoudnorm['input_lra']}:'
          'measured_TP=${measuredLoudnorm['input_tp']}:'
          'measured_thresh=${measuredLoudnorm['input_thresh']}:'
          'offset=${measuredLoudnorm['target_offset']}:'
          'linear=true',
        );
      } else {
        filters.add('loudnorm=I=$lufs:TP=-1.0:LRA=11');
      }
    } else if (cfg.mode == AudioProcessingMode.remixTracks ||
        cfg.mode == AudioProcessingMode.extractVocals) {
      filters.add('alimiter=limit=0.95');
    }
    if (cfg.upsample48k) {
      filters.add('aresample=48000:resampler=soxr:precision=28');
    } else if (cfg.loudnessNormEnabled) {
      // Prevent FFmpeg loudnorm from inflating output sample rate to 192 kHz!
      final keepSr = sourceSampleRate.clamp(16000, 96000);
      filters.add('aresample=$keepSr:resampler=soxr');
    }
    if (cfg.loudnessNormEnabled) {
      // Split oversized loudnorm 3s frames (>65535 samples) so FLAC encoder never fails
      filters.add('asetnsamples=4096:p=0');
    }
    return filters;
  }

  /// Fast Pass-1 EBU R128 measurement for true linear 2-pass loudnorm (zero silence pumping).
  Future<Map<String, String>?> _measureLoudnormPass({
    required List<String> inputArgs,
    required List<String> preFilters,
    required double targetLufs,
    required bool Function() isCancelled,
  }) async {
    final lufs = targetLufs.clamp(-24.0, -9.0).toStringAsFixed(1);
    final chain = [
      ...preFilters,
      'loudnorm=I=$lufs:TP=-1.0:LRA=11:print_format=json',
    ].join(',');
    final args = <String>[
      '-y',
      '-nostdin',
      '-v',
      'info',
      ...inputArgs,
      '-vn',
      '-sn',
      '-dn',
      '-af',
      chain,
      '-f',
      'null',
      Platform.isWindows ? 'NUL' : '/dev/null',
    ];
    Process? proc;
    Timer? cancelPoller;
    try {
      proc = await Process.start(InstalledRuntime.ffmpeg, args);
      final child = proc;
      cancelPoller = Timer.periodic(const Duration(milliseconds: 80), (_) {
        if (isCancelled()) {
          child.kill(ProcessSignal.sigkill);
          cancelPoller?.cancel();
        }
      });
      final errBuf = StringBuffer();
      final errFuture = child.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen(errBuf.write)
          .asFuture<void>();
      final outFuture = child.stdout.drain<void>();
      final code = await child.exitCode;
      await Future.wait<void>([errFuture, outFuture]);
      if (isCancelled()) throw StateError('任务已取消');
      if (code != 0) return null;

      final text = errBuf.toString();
      final start = text.lastIndexOf('{');
      final end = text.lastIndexOf('}');
      if (start < 0 || end <= start) return null;
      final parsed = jsonDecode(text.substring(start, end + 1));
      if (parsed is! Map<String, dynamic>) return null;
      final inI = double.tryParse('${parsed['input_i'] ?? ''}');
      final inTp = double.tryParse('${parsed['input_tp'] ?? ''}');
      final inLra = double.tryParse('${parsed['input_lra'] ?? ''}');
      final inTh = double.tryParse('${parsed['input_thresh'] ?? ''}');
      final off = double.tryParse('${parsed['target_offset'] ?? ''}');
      // Reject non-finite (-inf on pure silence) so Pass 2 safely falls back
      if (inI == null ||
          !inI.isFinite ||
          inI < -65.0 ||
          inTp == null ||
          !inTp.isFinite ||
          inLra == null ||
          !inLra.isFinite ||
          inTh == null ||
          !inTh.isFinite ||
          off == null ||
          !off.isFinite) {
        return null;
      }
      return {
        'input_i': inI.toStringAsFixed(2),
        'input_tp': inTp.toStringAsFixed(2),
        'input_lra': inLra.toStringAsFixed(2),
        'input_thresh': inTh.toStringAsFixed(2),
        'target_offset': off.toStringAsFixed(2),
      };
    } catch (e) {
      if (e is StateError && e.message.contains('已取消')) rethrow;
      return null;
    } finally {
      cancelPoller?.cancel();
    }
  }

  int _resolveOutputSampleRate(AudioStudioSettings cfg, int sourceSampleRate) {
    if (cfg.upsample48k || cfg.outputFormat == AudioOutputFormat.opus) {
      return 48000;
    }
    return sourceSampleRate.clamp(16000, 96000);
  }

  /// Generates a unique collision-safe output path inside the target directory.
  String buildOutputPath({
    required AudioMediaSpec media,
    required AudioStudioSettings settings,
    required String suffix,
    required String ext,
  }) {
    final sep = Platform.pathSeparator;
    final baseDir = settings.outputDir.trim().isNotEmpty
        ? settings.outputDir.trim()
        : File(media.path).absolute.parent.path;
    final dot = media.fileName.lastIndexOf('.');
    final stem = dot > 0 ? media.fileName.substring(0, dot) : media.fileName;
    var candidate = '$baseDir$sep${stem}_$suffix.$ext';
    int n = 2;
    while (File(candidate).existsSync()) {
      candidate = '$baseDir$sep${stem}_${suffix}_$n.$ext';
      n++;
    }
    return candidate;
  }

  /// Renders a fast audition preview (up to [maxPreviewSecs] seconds starting from
  /// [startSecs]) using the EXACT active processing chain (including GPU AI vocal
  /// separation & RNNoise) so users hear real parameter deltas before full export.
  Future<AudioProcessOutcome> renderAuditionPreview({
    required AudioMediaSpec media,
    required AudioStudioSettings settings,
    required String previewOutputPath,
    double startSecs = 0.0,
    double maxPreviewSecs = 12.0,
    required void Function(double progress, String stage) onProgress,
    required bool Function() isCancelled,
  }) async {
    final dur = media.durationSecs > 0.2 ? media.durationSecs : maxPreviewSecs;
    final trimStart = settings.hasTrim ? settings.trimStartFrac * dur : 0.0;
    final trimEnd = settings.hasTrim ? settings.trimEndFrac * dur : dur;
    final effectiveStart = startSecs.clamp(trimStart, math.max(trimStart, trimEnd - 0.5));
    final effectiveEnd = math.min(trimEnd, effectiveStart + maxPreviewSecs);
    final previewSettings = settings.copyWith(
      mode: settings.mode == AudioProcessingMode.splitDualTrack
          ? AudioProcessingMode.extractVocals
          : settings.mode,
      trimStartFrac: (effectiveStart / dur).clamp(0.0, 0.99),
      trimEndFrac: (effectiveEnd / dur).clamp(0.01, 1.0),
      outputFormat: AudioOutputFormat.wav,
      remuxToSourceVideo: false,
      outputDir: File(previewOutputPath).parent.path,
    );
    return processAudioTask(
      media: media,
      settings: previewSettings,
      explicitSingleOutputPath: previewOutputPath,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
  }

  /// Executes audio stripping / enhancement / AI separation / remix with atomic staging.
  Future<AudioProcessOutcome> processAudioTask({
    required AudioMediaSpec media,
    required AudioStudioSettings settings,
    String? explicitSingleOutputPath,
    required void Function(double progress, String stage) onProgress,
    required bool Function() isCancelled,
  }) async {
    final sw = Stopwatch()..start();
    if (isCancelled()) throw StateError('任务已取消');

    // Lossless video audio-remux (`-c:v copy`): process audio to a temp lossless WAV
    // first, then mux back into the source video without re-encoding a single video frame.
    if (settings.remuxToSourceVideo &&
        media.isFromVideo &&
        explicitSingleOutputPath == null &&
        settings.supportsVideoRemux) {
      final tmpDir = await Directory.systemTemp.createTemp('lumina_remux_');
      try {
        final sep = Platform.pathSeparator;
        final tmpAudio = '${tmpDir.path}${sep}processed_audio.wav';
        final innerOutcome = await processAudioTask(
          media: media,
          settings: settings.copyWith(
            remuxToSourceVideo: false,
            outputFormat: AudioOutputFormat.wav,
          ),
          explicitSingleOutputPath: tmpAudio,
          onProgress: (p, stage) => onProgress((p * 0.88).clamp(0.0, 0.88), stage),
          isCancelled: isCancelled,
        );
        if (isCancelled()) throw StateError('任务已取消');
        onProgress(0.91, '无损回填音轨到原视频 (-c:v copy)…');
        final remuxedPath = await _remuxAudioIntoVideo(
          media: media,
          processedAudioPath: tmpAudio,
          settings: settings,
          isCancelled: isCancelled,
        );
        sw.stop();
        onProgress(1.0, '音轨已无损回填原视频');
        return AudioProcessOutcome(
          outputPaths: [remuxedPath],
          elapsedMs: sw.elapsedMilliseconds,
          usedStreamCopy: false,
          usedAiSeparator: innerOutcome.usedAiSeparator,
          usedRnnoise: innerOutcome.usedRnnoise,
        );
      } finally {
        try {
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        } catch (_) {}
      }
    }

    final rnnoisePath = resolveRnnoiseModelPath();
    final caps = settings.needsVocalSeparation
        ? await probeCapabilities()
        : AudioEngineCapabilities(
            hasAiVocalSeparator: false,
            hasRnnoise: rnnoisePath != null,
            aiProviderName: '',
            rnnoiseModelPath: rnnoisePath,
          );

    // Real AI neural separation path (UVR Kim_Vocal_2.onnx on ONNX DirectML/CUDA GPU)
    // Strictly reserved for vocal/accompaniment separation modes (never hijacks `enhance` denoise!)
    if (settings.needsVocalSeparation &&
        caps.hasAiVocalSeparator &&
        caps.kimVocalModelPath != null) {
      return _processWithAiVocalSeparator(
        media: media,
        settings: settings,
        kimModelPath: caps.kimVocalModelPath!,
        rnnoisePath: rnnoisePath,
        explicitSingleOutputPath: explicitSingleOutputPath,
        sw: sw,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    }

    // Fallback or non-separation path
    if (settings.mode == AudioProcessingMode.splitDualTrack) {
      final effFmt = settings.outputFormat == AudioOutputFormat.copy
          ? AudioOutputFormat.flac
          : settings.outputFormat;
      final ext = resolveExtension(effFmt, media.codecName);
      final vocalsOut = buildOutputPath(
        media: media,
        settings: settings,
        suffix: 'vocals',
        ext: ext,
      );
      final instOut = buildOutputPath(
        media: media,
        settings: settings,
        suffix: 'instrumental',
        ext: ext,
      );
      onProgress(0.08, '分离第 1/2 轨：提取人声…');
      final r1 = await _runSingleFfmpegAudioPass(
        media: media,
        settings: settings.copyWith(
          mode: AudioProcessingMode.extractVocals,
          outputFormat: effFmt,
        ),
        rnnoisePath: rnnoisePath,
        outputPath: vocalsOut,
        onProgress: (p) => onProgress(0.08 + p * 0.44, '分离第 1/2 轨：提取人声…'),
        isCancelled: isCancelled,
      );
      if (isCancelled()) throw StateError('任务已取消');
      onProgress(0.54, '分离第 2/2 轨：提取伴奏…');
      await _runSingleFfmpegAudioPass(
        media: media,
        settings: settings.copyWith(
          mode: AudioProcessingMode.removeVocals,
          outputFormat: effFmt,
        ),
        rnnoisePath: rnnoisePath,
        outputPath: instOut,
        onProgress: (p) => onProgress(0.54 + p * 0.44, '分离第 2/2 轨：提取伴奏…'),
        isCancelled: isCancelled,
      );
      sw.stop();
      onProgress(1.0, '双轨分离完成');
      return AudioProcessOutcome(
        outputPaths: [vocalsOut, instOut],
        elapsedMs: sw.elapsedMilliseconds,
        usedStreamCopy: false,
        usedRnnoise: r1,
      );
    }

    final useCopy = settings.canStreamCopy && explicitSingleOutputPath == null;
    final effFmt = useCopy
        ? AudioOutputFormat.copy
        : (settings.outputFormat == AudioOutputFormat.copy
              ? AudioOutputFormat.flac
              : settings.outputFormat);
    final ext = resolveExtension(effFmt, media.codecName);
    final suffix = switch (settings.mode) {
      AudioProcessingMode.extractOnly =>
        media.isFromVideo ? 'audio_strip' : 'audio_out',
      AudioProcessingMode.enhance => 'audio_enhanced',
      AudioProcessingMode.extractVocals => 'vocals',
      AudioProcessingMode.removeVocals => 'instrumental',
      AudioProcessingMode.remixTracks => 'audio_remix',
      AudioProcessingMode.splitDualTrack => 'audio_split',
    };
    final outPath =
        explicitSingleOutputPath ??
        buildOutputPath(
          media: media,
          settings: settings,
          suffix: suffix,
          ext: ext,
        );
    final stageLabel = useCopy
        ? '无损剥离原音轨…'
        : switch (settings.mode) {
            AudioProcessingMode.extractOnly => '剥离并转码音轨…',
            AudioProcessingMode.enhance =>
              rnnoisePath != null && settings.denoiseLevel != AudioDenoiseLevel.off
                  ? 'RNNoise 神经网络降噪与增强…'
                  : '降噪增强与响度处理…',
            AudioProcessingMode.extractVocals => '人声分离提取…',
            AudioProcessingMode.removeVocals => '消除人声提取伴奏…',
            AudioProcessingMode.remixTracks => '人声/伴奏独立重混…',
            AudioProcessingMode.splitDualTrack => '双轨分离…',
          };
    onProgress(0.08, stageLabel);
    final usedRnn = await _runSingleFfmpegAudioPass(
      media: media,
      settings: settings.copyWith(outputFormat: effFmt),
      rnnoisePath: rnnoisePath,
      outputPath: outPath,
      onProgress: (p) => onProgress(0.08 + p * 0.90, stageLabel),
      isCancelled: isCancelled,
    );
    sw.stop();
    onProgress(1.0, '音频处理完成');
    return AudioProcessOutcome(
      outputPaths: [outPath],
      elapsedMs: sw.elapsedMilliseconds,
      usedStreamCopy: useCopy,
      usedRnnoise: usedRnn,
    );
  }

  /// Full UVR MDX-Net (`Kim_Vocal_2.onnx`) GPU vocal/accompaniment separation +
  /// exact gain-controlled Re-Mix + post-processing encode pipeline.
  Future<AudioProcessOutcome> _processWithAiVocalSeparator({
    required AudioMediaSpec media,
    required AudioStudioSettings settings,
    required String kimModelPath,
    required String? rnnoisePath,
    String? explicitSingleOutputPath,
    required Stopwatch sw,
    required void Function(double progress, String stage) onProgress,
    required bool Function() isCancelled,
  }) async {
    final tmpDir = await Directory.systemTemp.createTemp('lumina_ai_aud_');
    final sep = Platform.pathSeparator;
    final inPcm = '${tmpDir.path}${sep}in_44k.f32';
    final vocPcm = '${tmpDir.path}${sep}vocals_44k.f32';
    final instPcm = '${tmpDir.path}${sep}inst_44k.f32';
    final remixPcm = '${tmpDir.path}${sep}remix_44k.f32';

    try {
      final dur = media.durationSecs > 0.1 ? media.durationSecs : 1.0;
      final trimStart = settings.hasTrim
          ? (settings.trimStartFrac.clamp(0.0, 0.99) * dur)
          : 0.0;
      final trimEnd = settings.hasTrim
          ? (settings.trimEndFrac.clamp(settings.trimStartFrac + 0.01, 1.0) * dur)
          : dur;
      final trimDur = math.max(0.1, trimEnd - trimStart);

      onProgress(0.06, '解码音轨至 44.1kHz 浮点 PCM…');
      // Use sample-accurate output seeking (`-ss` after `-i`) so AAC/MP3/MKV packet boundaries
      // never drop opening vocal syllables during 15s audition previews or trimmed exports.
      await _runFfmpegChecked([
        '-y',
        '-v',
        'error',
        '-nostdin',
        '-i',
        File(media.path).absolute.path,
        if (settings.hasTrim && trimStart > 0.01) ...[
          '-ss',
          trimStart.toStringAsFixed(3),
        ],
        if (settings.hasTrim) ...['-t', trimDur.toStringAsFixed(3)],
        '-vn',
        '-sn',
        '-dn',
        '-ac',
        '2',
        '-ar',
        '44100',
        '-f',
        'f32le',
        inPcm,
      ], isCancelled: isCancelled);

      final needInst = settings.mode != AudioProcessingMode.extractVocals;
      onProgress(0.14, 'AI 神经网络分离人声与伴奏 (UVR GPU)…');
      await LuminaNcnnFfi.separateVocalsWithOrt(
        onnxModelPath: kimModelPath,
        inputPcmPath: inPcm,
        vocalsPcmPath: vocPcm,
        instrumentalPcmPath: needInst ? instPcm : null,
        onProgress: (p) => onProgress(
          0.14 + p * 0.60,
          'AI 神经网络分离人声与伴奏 (${(p * 100).round()}%)…',
        ),
        isCancelled: isCancelled,
      );
      if (isCancelled()) throw StateError('任务已取消');

      final effFmt = settings.outputFormat == AudioOutputFormat.copy
          ? AudioOutputFormat.flac
          : settings.outputFormat;
      final ext = resolveExtension(effFmt, media.codecName);
      final vocalChain = _buildVocalFilters(
        settings,
        rnnoisePath: rnnoisePath,
      );

      Future<void> encodeStem(
        String pcmPath,
        String targetPath, {
        required bool applyVocalFilters,
      }) async {
        final preFilters = applyVocalFilters
            ? vocalChain.filters
            : (settings.declickEnabled
                  ? const ['adeclick=w=25:o=75:t=2.2:b=2', 'adeclip=t=10']
                  : const <String>[]);
        final pcmInputArgs = <String>[
          '-f',
          'f32le',
          '-ar',
          '44100',
          '-ac',
          '2',
          '-i',
          pcmPath,
        ];
        Map<String, String>? lnStats;
        if (settings.loudnessNormEnabled) {
          lnStats = await _measureLoudnormPass(
            inputArgs: pcmInputArgs,
            preFilters: preFilters,
            targetLufs: settings.targetLufs,
            isCancelled: isCancelled,
          );
        }
        final masterFilters = _buildMasterFilters(
          settings,
          sourceSampleRate: 44100,
          includeDeclick: false,
          measuredLoudnorm: lnStats,
        );
        final allFilters = <String>[...preFilters, ...masterFilters];
        final stage = await MediaOutputStage.create(targetPath);
        try {
          final args = <String>[
            '-y',
            '-v',
            'error',
            '-nostdin',
            ...pcmInputArgs,
            if (allFilters.isNotEmpty) ...['-af', allFilters.join(',')],
            '-ar',
            '${_resolveOutputSampleRate(settings.copyWith(outputFormat: effFmt), 44100)}',
            ..._codecArgsFor(effFmt, copy: false),
            stage.file.path,
          ];
          await _runFfmpegChecked(args, isCancelled: isCancelled);
          stage.commit(isCancelled: isCancelled);
        } finally {
          await stage.dispose();
        }
      }

      if (settings.mode == AudioProcessingMode.splitDualTrack) {
        final vocalsOut = buildOutputPath(
          media: media,
          settings: settings,
          suffix: 'vocals',
          ext: ext,
        );
        final instOut = buildOutputPath(
          media: media,
          settings: settings,
          suffix: 'instrumental',
          ext: ext,
        );
        onProgress(0.80, '编码人声轨（含人声精修）…');
        await encodeStem(vocPcm, vocalsOut, applyVocalFilters: true);
        onProgress(0.90, '编码纯净伴奏轨（保留原音色）…');
        await encodeStem(instPcm, instOut, applyVocalFilters: false);
        sw.stop();
        onProgress(1.0, 'AI 双轨分离完成');
        return AudioProcessOutcome(
          outputPaths: [vocalsOut, instOut],
          elapsedMs: sw.elapsedMilliseconds,
          usedStreamCopy: false,
          usedAiSeparator: true,
          usedRnnoise: vocalChain.usedRnnoise,
        );
      }

      String stemToEncode = vocPcm;
      String suffix = 'vocals';
      bool applyVocalOnFinalEncode = true;

      if (settings.mode == AudioProcessingMode.removeVocals) {
        stemToEncode = instPcm;
        suffix = 'instrumental';
        // Never run speech RNNoise / 120Hz low-cut / vocal clarity EQ on instrumental tracks!
        applyVocalOnFinalEncode = false;
      } else if (settings.mode == AudioProcessingMode.remixTracks) {
        // Apply vocal filters ONLY to the isolated vocal stem BEFORE blending with clean accompaniment!
        String cleanVocPcm = vocPcm;
        if (vocalChain.filters.isNotEmpty) {
          onProgress(0.76, '独立精修人声轨（不损伤伴奏）…');
          cleanVocPcm = '${tmpDir.path}${sep}vocals_clean_44k.f32';
          await _runFfmpegChecked([
            '-y',
            '-v',
            'error',
            '-nostdin',
            '-f',
            'f32le',
            '-ar',
            '44100',
            '-ac',
            '2',
            '-i',
            vocPcm,
            '-af',
            '${vocalChain.filters.join(',')},aresample=44100:resampler=soxr',
            '-f',
            'f32le',
            cleanVocPcm,
          ], isCancelled: isCancelled);
        }
        onProgress(0.82, '正在按独立增益合成重混音轨…');
        final vBytes = await File(cleanVocPcm).readAsBytes();
        final iBytes = await File(instPcm).readAsBytes();
        final vFloats = vBytes.buffer.asFloat32List(
          vBytes.offsetInBytes,
          vBytes.lengthInBytes ~/ 4,
        );
        final iFloats = iBytes.buffer.asFloat32List(
          iBytes.offsetInBytes,
          iBytes.lengthInBytes ~/ 4,
        );
        final n = math.min(vFloats.length, iFloats.length);
        final vGain = math
            .pow(10.0, settings.vocalGainDb.clamp(-24.0, 12.0) / 20.0)
            .toDouble();
        final aGain = math
            .pow(10.0, settings.accompanimentGainDb.clamp(-24.0, 12.0) / 20.0)
            .toDouble();
        final outFloats = Float32List(n);
        for (int k = 0; k < n; k++) {
          final s = vFloats[k] * vGain + iFloats[k] * aGain;
          // Soft clip above 0.92 to avoid harsh digital clipping when boosting gains
          if (s > 0.92) {
            outFloats[k] = 0.92 + 0.08 * (1.0 - math.exp(-(s - 0.92) * 4.0));
          } else if (s < -0.92) {
            outFloats[k] = -0.92 - 0.08 * (1.0 - math.exp(-(-s - 0.92) * 4.0));
          } else {
            outFloats[k] = s;
          }
        }
        await File(remixPcm).writeAsBytes(
          outFloats.buffer.asUint8List(),
          flush: true,
        );
        stemToEncode = remixPcm;
        suffix = 'audio_remix';
        // Vocal filters were already applied cleanly to `cleanVocPcm`; final encode runs master chain only.
        applyVocalOnFinalEncode = false;
      }

      final outPath =
          explicitSingleOutputPath ??
          buildOutputPath(
            media: media,
            settings: settings,
            suffix: suffix,
            ext: ext,
          );
      onProgress(0.88, '封装输出音频…');
      await encodeStem(
        stemToEncode,
        outPath,
        applyVocalFilters: applyVocalOnFinalEncode,
      );
      sw.stop();
      onProgress(1.0, 'AI 音频处理完成');
      return AudioProcessOutcome(
        outputPaths: [outPath],
        elapsedMs: sw.elapsedMilliseconds,
        usedStreamCopy: false,
        usedAiSeparator: true,
        usedRnnoise:
            (applyVocalOnFinalEncode ||
                settings.mode == AudioProcessingMode.remixTracks) &&
            vocalChain.usedRnnoise,
      );
    } finally {
      try {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<String> _remuxAudioIntoVideo({
    required AudioMediaSpec media,
    required String processedAudioPath,
    required AudioStudioSettings settings,
    required bool Function() isCancelled,
  }) async {
    final absVideo = File(media.path).absolute.path;
    final srcDot = absVideo.lastIndexOf('.');
    final rawExt = srcDot >= 0 && srcDot < absVideo.length - 1
        ? absVideo.substring(srcDot + 1).toLowerCase()
        : 'mp4';
    final videoExt =
        const {'mp4', 'mkv', 'mov'}.contains(rawExt) ? rawExt : 'mp4';
    final suffix = switch (settings.mode) {
      AudioProcessingMode.enhance => 'audio_enhanced_video',
      AudioProcessingMode.extractVocals => 'vocals_only_video',
      AudioProcessingMode.removeVocals => 'instrumental_video',
      AudioProcessingMode.remixTracks => 'audio_remix_video',
      _ => 'audio_remux_video',
    };
    final finalPath = buildOutputPath(
      media: media,
      settings: settings,
      suffix: suffix,
      ext: videoExt,
    );
    final stage = await MediaOutputStage.create(finalPath);
    try {
      final dur = media.durationSecs > 0.1 ? media.durationSecs : 1.0;
      final trimStart = settings.hasTrim
          ? (settings.trimStartFrac.clamp(0.0, 0.99) * dur)
          : 0.0;
      final trimEnd = settings.hasTrim
          ? (settings.trimEndFrac.clamp(settings.trimStartFrac + 0.01, 1.0) *
              dur)
          : dur;
      final trimDur = math.max(0.1, trimEnd - trimStart);

      final useLosslessMkvAudio = videoExt == 'mkv' &&
          (settings.outputFormat == AudioOutputFormat.flac ||
              settings.outputFormat == AudioOutputFormat.wav);

      final args = <String>[
        '-y',
        '-v',
        'error',
        '-nostdin',
        if (settings.hasTrim && trimStart > 0.01) ...[
          '-ss',
          trimStart.toStringAsFixed(3),
        ],
        if (settings.hasTrim) ...['-t', trimDur.toStringAsFixed(3)],
        '-i',
        absVideo,
        '-i',
        processedAudioPath,
        '-map',
        '0:v:0',
        '-map',
        '1:a:0',
        '-c:v',
        'copy',
        if (useLosslessMkvAudio) ...[
          '-c:a',
          'flac',
        ] else ...[
          '-c:a',
          'aac',
          '-b:a',
          '256k',
        ],
        '-shortest',
        if (settings.hasTrim) ...['-avoid_negative_ts', 'make_zero'],
        if (videoExt == 'mp4' || videoExt == 'mov') ...[
          '-movflags',
          '+faststart',
        ],
        stage.file.path,
      ];
      await _runFfmpegChecked(args, isCancelled: isCancelled);
      stage.commit(isCancelled: isCancelled);
      return finalPath;
    } finally {
      await stage.dispose();
    }
  }

  Future<void> _runFfmpegChecked(
    List<String> args, {
    required bool Function() isCancelled,
  }) async {
    Process? proc;
    Timer? cancelPoller;
    try {
      proc = await Process.start(InstalledRuntime.ffmpeg, args);
      final child = proc;
      cancelPoller = Timer.periodic(const Duration(milliseconds: 80), (_) {
        if (isCancelled()) {
          child.kill(ProcessSignal.sigkill);
          cancelPoller?.cancel();
        }
      });
      final errBuf = StringBuffer();
      final errFuture = child.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen((chunk) {
            if (errBuf.length < 2048) errBuf.write(chunk);
          })
          .asFuture<void>();
      final outFuture = child.stdout.drain<void>();
      final code = await child.exitCode;
      await Future.wait<void>([errFuture, outFuture]);
      if (isCancelled()) throw StateError('任务已取消');
      if (code != 0) {
        throw StateError('FFmpeg 音频处理失败 ($code): ${errBuf.toString().trim()}');
      }
    } finally {
      cancelPoller?.cancel();
    }
  }

  Future<bool> _runSingleFfmpegAudioPass({
    required AudioMediaSpec media,
    required AudioStudioSettings settings,
    required String? rnnoisePath,
    required String outputPath,
    required void Function(double p) onProgress,
    required bool Function() isCancelled,
  }) async {
    final absSrc = File(media.path).absolute.path;
    final stage = await MediaOutputStage.create(outputPath);
    final useCopy = settings.canStreamCopy;
    final dur = media.durationSecs > 0.1 ? media.durationSecs : 1.0;
    final trimStart = settings.hasTrim
        ? (settings.trimStartFrac.clamp(0.0, 0.99) * dur)
        : 0.0;
    final trimEnd = settings.hasTrim
        ? (settings.trimEndFrac.clamp(settings.trimStartFrac + 0.01, 1.0) * dur)
        : dur;
    final trimDur = math.max(0.1, trimEnd - trimStart);

    // Sample-accurate output seeking (`-ss` after `-i`) prevents packet-boundary drops on trims/previews
    final inputArgs = <String>[
      '-i',
      absSrc,
      if (settings.hasTrim && trimStart > 0.01) ...[
        '-ss',
        trimStart.toStringAsFixed(3),
      ],
      if (settings.hasTrim) ...['-t', trimDur.toStringAsFixed(3)],
    ];

    final args = <String>[
      '-y',
      '-v',
      'error',
      '-nostdin',
      ...inputArgs,
      '-vn',
      '-sn',
      '-dn',
    ];

    bool usedRnnoise = false;
    if (!useCopy) {
      final isExtractOnly = settings.mode == AudioProcessingMode.extractOnly;
      final isInstOnly = settings.mode == AudioProcessingMode.removeVocals;
      final vocalInfo = (isExtractOnly || isInstOnly)
          ? (filters: const <String>[], usedRnnoise: false)
          : _buildVocalFilters(settings, rnnoisePath: rnnoisePath);
      usedRnnoise = vocalInfo.usedRnnoise;

      final preFilters = <String>[
        ...vocalInfo.filters,
        if (isInstOnly && settings.declickEnabled) ...const [
          'adeclick=w=25:o=75:t=2.2:b=2',
          'adeclip=t=10',
        ],
      ];

      Map<String, String>? lnStats;
      if (!isExtractOnly && settings.loudnessNormEnabled) {
        lnStats = await _measureLoudnormPass(
          inputArgs: inputArgs,
          preFilters: preFilters,
          targetLufs: settings.targetLufs,
          isCancelled: isCancelled,
        );
      }
      final masterFilters = isExtractOnly
          ? const <String>[]
          : _buildMasterFilters(
              settings,
              sourceSampleRate: media.sampleRate,
              includeDeclick: false,
              measuredLoudnorm: lnStats,
            );
      final postFilters = <String>[...preFilters, ...masterFilters];
      final postChain =
          postFilters.isNotEmpty ? ',${postFilters.join(',')}' : '';
      final isStereo = media.channels >= 2;

      switch (settings.mode) {
        case AudioProcessingMode.extractOnly:
          // Pure lossless transcode / trim with zero stray vocal filters
          break;
        case AudioProcessingMode.enhance:
          if (postFilters.isNotEmpty) {
            args.addAll(['-af', postFilters.join(',')]);
          }
        case AudioProcessingMode.extractVocals:
          // Fallback spectral vocal focus when Kim_Vocal_2.onnx is not present
          args.addAll([
            '-af',
            'highpass=f=180:p=2,lowpass=f=7500:p=2,'
                'equalizer=f=350:t=q:w=1.0:g=-3.0,'
                'equalizer=f=2600:t=q:w=1.0:g=4.0,'
                'afftdn=nr=14:nf=-26:nt=w$postChain',
          ]);
        case AudioProcessingMode.removeVocals:
          if (isStereo) {
            args.addAll([
              '-filter_complex',
              '[0:a]asplit=2[lo][hi];'
                  '[lo]lowpass=f=140:p=2[bass];'
                  '[hi]highpass=f=140:p=2,stereotools=mode=lr>ms,'
                  'pan=stereo|c0=c1|c1=c1[side];'
                  '[bass][side]amix=inputs=2:normalize=0:weights=0.95 1.0$postChain[aout]',
              '-map',
              '[aout]',
            ]);
          } else {
            args.addAll([
              '-af',
              'equalizer=f=1000:t=q:w=0.8:g=-12,equalizer=f=2800:t=q:w=0.9:g=-14$postChain',
            ]);
          }
        case AudioProcessingMode.remixTracks:
          final vGain = settings.vocalGainDb.clamp(-24.0, 12.0).toStringAsFixed(1);
          args.addAll(['-af', 'volume=${vGain}dB$postChain']);
        case AudioProcessingMode.splitDualTrack:
          break;
      }
    }

    if (!useCopy) {
      args.addAll([
        '-ar',
        '${_resolveOutputSampleRate(settings, media.sampleRate)}',
      ]);
    }
    args.addAll(_codecArgsFor(settings.outputFormat, copy: useCopy));
    args.addAll(['-progress', 'pipe:1', stage.file.path]);

    Process? proc;
    Timer? cancelPoller;
    try {
      proc = await Process.start(InstalledRuntime.ffmpeg, args);
      final child = proc;
      cancelPoller = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (isCancelled()) {
          child.kill(ProcessSignal.sigkill);
          cancelPoller?.cancel();
        }
      });

      final errBuf = StringBuffer();
      final errFuture = child.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen((chunk) {
            if (errBuf.length < 2048) errBuf.write(chunk);
          })
          .asFuture<void>();

      final outFuture = child.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('out_time_us=')) {
              final us = int.tryParse(line.substring(12).trim());
              if (us != null && us >= 0 && trimDur > 0.05) {
                final p = ((us / 1e6) / trimDur).clamp(0.0, 0.99);
                onProgress(p);
              }
            }
          })
          .asFuture<void>();

      final code = await child.exitCode;
      await Future.wait<void>([errFuture, outFuture]);
      if (isCancelled()) throw StateError('任务已取消');
      if (code != 0) {
        throw StateError('音频处理失败 (exit $code): ${errBuf.toString().trim()}');
      }
      stage.commit(isCancelled: isCancelled);
      return usedRnnoise;
    } finally {
      cancelPoller?.cancel();
      await stage.dispose();
    }
  }
}
