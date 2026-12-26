import '../services/android_media_bridge.dart';
import '../services/installed_runtime.dart';
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:ffi/ffi.dart';
import 'video_output.dart';
import '../models/media_models.dart' show DetailTuning;

/// A private directory on the destination volume for one encoding attempt.
final class MediaOutputStage {
  MediaOutputStage._(this._target, this._dir, this.file);

  static final _kernel32 = ffi.DynamicLibrary.open('kernel32.dll');
  final File _target;
  final Directory _dir;
  final File file;

  static Future<MediaOutputStage> create(String path) async {
    final target = File(path).absolute;
    final name = target.uri.pathSegments.last;
    final dot = name.lastIndexOf('.');
    if (dot < 0) throw ArgumentError('输出路径缺少扩展名');
    await target.parent.create(recursive: true);
    final dir = await target.parent.createTemp('.__tmp_');
    final file = File('${dir.path}${Platform.pathSeparator}output${name.substring(dot)}');
    return MediaOutputStage._(target, dir, file);
  }

  File get raw => File('${_dir.path}${Platform.pathSeparator}frame.rgba');

  // File.rename can replace a destination created after batch planning.
  // Publish without replacement, with no await after the final cancel check.
  void commit({bool Function()? isCancelled}) {
    if (file.lengthSync() == 0) throw StateError('编码结果为空');
    if (isCancelled?.call() == true) throw StateError('任务已取消');
    final ok = using<bool>((arena) {
      if (Platform.isWindows) {
        final move = _kernel32.lookupFunction<
            ffi.Int32 Function(ffi.Pointer<Utf16>, ffi.Pointer<Utf16>),
            int Function(ffi.Pointer<Utf16>, ffi.Pointer<Utf16>)>('MoveFileW');
        return move(file.path.toNativeUtf16(allocator: arena),
                _target.path.toNativeUtf16(allocator: arena)) != 0;
      }
      final libc = ffi.DynamicLibrary.process();
      if ((Platform.isAndroid || Platform.isLinux) &&
          libc.providesSymbol('renameat2')) {
        const atFdcwd = -100;
        const noReplace = 1;
        final rename = libc.lookupFunction<
            ffi.Int32 Function(ffi.Int32, ffi.Pointer<Utf8>, ffi.Int32,
                ffi.Pointer<Utf8>, ffi.Uint32),
            int Function(int, ffi.Pointer<Utf8>, int, ffi.Pointer<Utf8>, int)>(
          'renameat2',
        );
        if (rename(atFdcwd, file.path.toNativeUtf8(allocator: arena), atFdcwd,
                _target.path.toNativeUtf8(allocator: arena), noReplace) == 0) {
          return true;
        }
      }
      // link publishes the complete file atomically and fails on EEXIST.
      final link = libc.lookupFunction<
          ffi.Int32 Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>),
          int Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>)>('link');
      if (link(file.path.toNativeUtf8(allocator: arena),
              _target.path.toNativeUtf8(allocator: arena)) == 0) {
        return true;
      }
      // Android FUSE / sdcardfs disallows POSIX hardlinks; fall back to rename if target absent.
      if (Platform.isAndroid && !_target.existsSync()) {
        try {
          file.renameSync(_target.path);
          return true;
        } on FileSystemException {
          file.copySync(_target.path);
          return _target.existsSync() && _target.lengthSync() > 0;
        }
      }
      return false;
    });
    if (!ok) {
      throw FileSystemException('无法安全提交成品，请检查目标冲突或文件系统权限', _target.path);
    }
  }

  Future<void> dispose() async {
    for (final owned in [raw, file]) {
      try {
        if (await owned.exists()) await owned.delete();
      } on FileSystemException {
        // The encoder may still hold the file.
      }
    }
    try {
      await _dir.delete();
    } on FileSystemException {
      // Never recursively remove unexpected files.
    }
  }
}

/// Native GPU capability summary probed directly from `lumina_ncnn.dll` (Vulkan).
class NativeGpuInfo {
  const NativeGpuInfo({
    required this.gpuIndex,
    required this.gpuName,
    required this.vramBytes,
    required this.vulkanAvailable,
    required this.recommendedTileSize,
    required this.nativeLibraryLoaded,
  });

  final int gpuIndex;
  final String gpuName;
  final int vramBytes;
  final bool vulkanAvailable;
  final int recommendedTileSize;
  final bool nativeLibraryLoaded;

  String get shortGpuLabel {
    if (!nativeLibraryLoaded) return 'FFmpeg 引擎';
    var n = gpuName
        .replaceAll('NVIDIA GeForce ', '')
        .replaceAll(' Laptop GPU', '')
        .replaceAll('Graphics Controller', '')
        .trim();
    if (n.length > 22) n = '${n.substring(0, 20)}…';
    return vulkanAvailable ? '$n · Vulkan' : '$n · CPU';
  }
}

/// Detailed hardware descriptor for a single Vulkan device returned by `lumina_probe_gpu_detail`.
class NativeGpuDetail {
  const NativeGpuDetail({
    required this.gpuIndex,
    required this.gpuName,
    required this.vramBytes,
    required this.deviceType,
    required this.isRecommended,
    required this.recommendedTileSize,
    required this.supportFp16,
    required this.supportInt8,
    required this.supportCoopMatrix,
    required this.apiVersion,
    required this.roughScore,
  });

  final int gpuIndex;
  final String gpuName;
  final int vramBytes;
  final int deviceType; // 0=discrete, 1=integrated, 2=virtual, 3=cpu
  final bool isRecommended;
  final int recommendedTileSize;
  final bool supportFp16;
  final bool supportInt8;
  final bool supportCoopMatrix;
  final int apiVersion;
  final int roughScore;

  String get deviceTypeLabel {
    switch (deviceType) {
      case 0:
        return '独显';
      case 1:
        return '核显';
      case 2:
        return '虚拟 GPU';
      case 3:
        return 'CPU 软渲染';
      default:
        return 'GPU';
    }
  }

  String get vulkanApiLabel {
    if (apiVersion == 0) return 'Vulkan';
    final major = (apiVersion >> 22) & 0x7F;
    final minor = (apiVersion >> 12) & 0x3FF;
    final patch = apiVersion & 0xFFF;
    return 'Vulkan $major.$minor.$patch';
  }
}

class AiInferenceResult {
  const AiInferenceResult({
    required this.outputPath,
    required this.elapsedMs,
    required this.usedVulkanAi,
    required this.engineLabel,
    required this.outputWidth,
    required this.outputHeight,
  });

  final String outputPath;
  final int elapsedMs;
  final bool usedVulkanAi;
  final String engineLabel;
  final int outputWidth;
  final int outputHeight;
}

final class _LuminaGpuInfoStruct extends ffi.Struct {
  @ffi.Int32()
  external int gpuIndex;

  @ffi.Array(128)
  external ffi.Array<ffi.Uint8> gpuName;

  @ffi.Uint64()
  external int vramBytes;

  @ffi.Int32()
  external int vulkanAvailable;

  @ffi.Int32()
  external int recommendedTileSize;
}

final class _LuminaGpuDetailStruct extends ffi.Struct {
  @ffi.Int32()
  external int gpuIndex;

  @ffi.Array(128)
  external ffi.Array<ffi.Uint8> gpuName;

  @ffi.Uint64()
  external int vramBytes;

  @ffi.Int32()
  external int deviceType;

  @ffi.Int32()
  external int isRecommended;

  @ffi.Int32()
  external int recommendedTileSize;

  @ffi.Int32()
  external int supportFp16;

  @ffi.Int32()
  external int supportInt8;

  @ffi.Int32()
  external int supportCoopMatrix;

  @ffi.Uint32()
  external int apiVersion;

  @ffi.Uint32()
  external int roughScore;
}

final class _LuminaPostParamsStruct extends ffi.Struct {
  @ffi.Float()
  external double denoiseStrength;

  @ffi.Float()
  external double sharpenStrength;

  @ffi.Int32()
  external int deblockEnabled;

  @ffi.Int32()
  external int antiAliasEnabled;

  @ffi.Float()
  external double demoireStrength;
  @ffi.Float()
  external double reconstruction;
  @ffi.Float()
  external double texture;
  @ffi.Float()
  external double clarity;
  @ffi.Float()
  external double unsharp;
  @ffi.Float()
  external double detail;
  @ffi.Float()
  external double edge;
  @ffi.Int32()
  external int temporal;

  void configure(DetailTuning t, {bool video = false}) {
    reconstruction = t.ai;
    texture = t.texture;
    clarity = t.clarity;
    unsharp = t.unsharp;
    detail = t.detail;
    edge = t.edge;
    temporal = video ? 1 : 0;
  }
}

final class _LuminaSceneMetricsStruct extends ffi.Struct {
  @ffi.Float()
  external double meanL1;

  @ffi.Float()
  external double hsvHistDiff;

  @ffi.Float()
  external double structDiff;

  @ffi.Float()
  external double combinedScore;

  @ffi.Int32()
  external int maxLocalDelta;

  @ffi.Int32()
  external int isSceneCut;

  @ffi.Int32()
  external int isStaticPair;

  @ffi.Int32()
  external int isDuplicate;
}

final class _LuminaOrtInfoStruct extends ffi.Struct {
  @ffi.Int32()
  external int runtimeAvailable;

  @ffi.Int32()
  external int hasCuda;

  @ffi.Int32()
  external int hasDirectMl;

  @ffi.Int32()
  external int activeProvider;

  @ffi.Array(64)
  external ffi.Array<ffi.Uint8> version;

  @ffi.Array(64)
  external ffi.Array<ffi.Uint8> providerName;
}

/// Optional ONNX Runtime GPU backend capabilities (CUDA / DirectML).
class NativeOrtInfo {
  const NativeOrtInfo({
    required this.runtimeAvailable,
    required this.hasCuda,
    required this.hasDirectMl,
    required this.activeProvider,
    required this.version,
    required this.providerName,
  });

  final bool runtimeAvailable;
  final bool hasCuda;
  final bool hasDirectMl;
  /// 0=none, 1=CPU, 2=DirectML, 3=CUDA
  final int activeProvider;
  final String version;
  final String providerName;

  bool get gpuAccelerated => activeProvider >= 2;
  String get shortLabel => switch (activeProvider) {
    3 => 'ONNX CUDA',
    2 => 'ONNX DirectML',
    1 => 'ONNX CPU',
    _ => 'ONNX Unavailable',
  };
}

typedef _OrtSetRuntimeDirNative = ffi.Int32 Function(ffi.Pointer<Utf8>);
typedef _OrtSetRuntimeDirDart = int Function(ffi.Pointer<Utf8>);

typedef _OrtProbeNative = ffi.Int32 Function(ffi.Pointer<_LuminaOrtInfoStruct>);
typedef _OrtProbeDart = int Function(ffi.Pointer<_LuminaOrtInfoStruct>);

typedef _OrtAudioProgressNative =
    ffi.Int32 Function(ffi.Double progress, ffi.Pointer<ffi.Void> userData);

typedef _OrtSeparateVocalsNative =
    ffi.Int32 Function(
      ffi.Pointer<Utf8> onnxModelPath,
      ffi.Pointer<ffi.Float> interleavedStereoIn,
      ffi.Int32 numSamples,
      ffi.Pointer<ffi.Float> vocalsOut,
      ffi.Pointer<ffi.Float> instrumentalOut,
      ffi.Int32 nFft,
      ffi.Int32 hopLength,
      ffi.Int32 dimF,
      ffi.Int32 dimT,
      ffi.Float compensate,
      ffi.Pointer<ffi.Int32> cancelFlag,
      ffi.Pointer<ffi.NativeFunction<_OrtAudioProgressNative>> progressCb,
      ffi.Pointer<ffi.Void> userData,
    );
typedef _OrtSeparateVocalsDart =
    int Function(
      ffi.Pointer<Utf8> onnxModelPath,
      ffi.Pointer<ffi.Float> interleavedStereoIn,
      int numSamples,
      ffi.Pointer<ffi.Float> vocalsOut,
      ffi.Pointer<ffi.Float> instrumentalOut,
      int nFft,
      int hopLength,
      int dimF,
      int dimT,
      double compensate,
      ffi.Pointer<ffi.Int32> cancelFlag,
      ffi.Pointer<ffi.NativeFunction<_OrtAudioProgressNative>> progressCb,
      ffi.Pointer<ffi.Void> userData,
    );

typedef _OrtLoadUpscalerNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<Utf8>,
  ffi.Int32,
);
typedef _OrtLoadUpscalerDart = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<Utf8>,
  int,
);

typedef _OrtUpscaleFrameNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Uint8>,
  ffi.Int32,
  ffi.Int32,
  ffi.Int32,
  ffi.Int32,
  ffi.Pointer<_LuminaPostParamsStruct>,
  ffi.Pointer<ffi.Uint8>,
  ffi.Int32,
  ffi.Int32,
);
typedef _OrtUpscaleFrameDart = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Uint8>,
  int,
  int,
  int,
  int,
  ffi.Pointer<_LuminaPostParamsStruct>,
  ffi.Pointer<ffi.Uint8>,
  int,
  int,
);

final class _LuminaLibavInfoStruct extends ffi.Struct {
  @ffi.Int32()
  external int runtimeAvailable;

  @ffi.Int32()
  external int hasCudaHwaccel;

  @ffi.Int32()
  external int hasD3d11vaHwaccel;

  @ffi.Int32()
  external int hasNvencH264;

  @ffi.Int32()
  external int hasNvencHevc;

  @ffi.Int32()
  external int hasNvencAv1;

  @ffi.Array(64)
  external ffi.Array<ffi.Uint8> version;
}

final class _LuminaLibavVideoJobStruct extends ffi.Struct {
  external ffi.Pointer<Utf8> srcPath;
  external ffi.Pointer<Utf8> dstPath;

  @ffi.Int32()
  external int targetScale;

  @ffi.Double()
  external double srcFps;

  @ffi.Double()
  external double targetFps;

  @ffi.Int32()
  external int codecId;

  @ffi.Int32()
  external int crf;

  @ffi.Int32()
  external int bitrateKbps;

  @ffi.Int32()
  external int colorMatrix;

  @ffi.Int32()
  external int output10Bit;

  @ffi.Int32()
  external int compatibilityMode;

  @ffi.Int32()
  external int keepAudio;

  @ffi.Int32()
  external int preferHwDecode;

  @ffi.Int32()
  external int preferHwEncode;

  @ffi.Int32()
  external int useTemporalStab;

  @ffi.Float()
  external double temporalStabStrength;

  @ffi.Int32()
  external int dedupMode;

  @ffi.Float()
  external double sceneCutThreshold;

  @ffi.Double()
  external double segmentStartSec;

  @ffi.Int32()
  external int segmentFrameLimit;

  external _LuminaPostParamsStruct postV2;
}

final class _LuminaLibavVideoResultStruct extends ffi.Struct {
  @ffi.Int32()
  external int srcFramesProcessed;

  @ffi.Int32()
  external int outFramesWritten;

  @ffi.Int32()
  external int interpolatedFrames;

  @ffi.Int32()
  external int sceneCutsDetected;

  @ffi.Int32()
  external int usedHwDecode;

  @ffi.Int32()
  external int usedHwEncode;

  @ffi.Int32()
  external int elapsedMs;

  @ffi.Array(64)
  external ffi.Array<ffi.Uint8> decoderName;

  @ffi.Array(64)
  external ffi.Array<ffi.Uint8> encoderName;
}

/// Optional native C++ libav zero-pipe hardware decode/encode capabilities.
class NativeLibavInfo {
  const NativeLibavInfo({
    required this.runtimeAvailable,
    required this.hasCudaHwaccel,
    required this.hasD3d11vaHwaccel,
    required this.hasNvencH264,
    required this.hasNvencHevc,
    required this.hasNvencAv1,
    required this.version,
  });

  final bool runtimeAvailable;
  final bool hasCudaHwaccel;
  final bool hasD3d11vaHwaccel;
  final bool hasNvencH264;
  final bool hasNvencHevc;
  final bool hasNvencAv1;
  final String version;
}

typedef _LibavSetRuntimeDirNative = ffi.Int32 Function(ffi.Pointer<Utf8>);
typedef _LibavSetRuntimeDirDart = int Function(ffi.Pointer<Utf8>);

typedef _LibavProbeNative = ffi.Int32 Function(ffi.Pointer<_LuminaLibavInfoStruct>);
typedef _LibavProbeDart = int Function(ffi.Pointer<_LuminaLibavInfoStruct>);

typedef _LibavProgressCbNative = ffi.Int32 Function(
  ffi.Double,
  ffi.Double,
  ffi.Int32,
  ffi.Int32,
  ffi.Pointer<ffi.Void>,
);

typedef _LibavProcessVideoNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<_LuminaLibavVideoJobStruct>,
  ffi.Pointer<ffi.Int32>,
  ffi.Pointer<ffi.NativeFunction<_LibavProgressCbNative>>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<_LuminaLibavVideoResultStruct>,
);
typedef _LibavProcessVideoDart = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<_LuminaLibavVideoJobStruct>,
  ffi.Pointer<ffi.Int32>,
  ffi.Pointer<ffi.NativeFunction<_LibavProgressCbNative>>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<_LuminaLibavVideoResultStruct>,
);

class SceneTransitionMetrics {
  const SceneTransitionMetrics({
    required this.meanL1,
    required this.hsvHistDiff,
    required this.structDiff,
    required this.combinedScore,
    required this.maxLocalDelta,
    required this.isSceneCut,
    required this.isStaticPair,
    required this.isDuplicate,
  });

  final double meanL1;
  final double hsvHistDiff;
  final double structDiff;
  final double combinedScore;
  final int maxLocalDelta;
  final bool isSceneCut;
  final bool isStaticPair;
  final bool isDuplicate;
}

typedef _ProbeGpuNative = ffi.Int32 Function(ffi.Pointer<_LuminaGpuInfoStruct>);
typedef _ProbeGpuDart = int Function(ffi.Pointer<_LuminaGpuInfoStruct>);

typedef _GetGpuCountNative = ffi.Int32 Function();
typedef _GetGpuCountDart = int Function();

typedef _ProbeGpuDetailNative =
    ffi.Int32 Function(ffi.Int32, ffi.Pointer<_LuminaGpuDetailStruct>);
typedef _ProbeGpuDetailDart =
    int Function(int, ffi.Pointer<_LuminaGpuDetailStruct>);

typedef _CreateEngineNative =
    ffi.Pointer<ffi.Void> Function(ffi.Int32, ffi.Int32, ffi.Int32);
typedef _CreateEngineDart = ffi.Pointer<ffi.Void> Function(int, int, int);

typedef _DestroyEngineNative = ffi.Void Function(ffi.Pointer<ffi.Void>);
typedef _DestroyEngineDart = void Function(ffi.Pointer<ffi.Void>);

typedef _ReleaseGpuNative = ffi.Int32 Function();
typedef _ReleaseGpuDart = int Function();

typedef _SetPipelineCacheDirNative = ffi.Int32 Function(ffi.Pointer<Utf8>);
typedef _SetPipelineCacheDirDart = int Function(ffi.Pointer<Utf8>);

typedef _LoadUpscalerNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      ffi.Int32,
    );
typedef _LoadUpscalerDart =
    int Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      int,
    );

typedef _LoadUpscalerBlendedNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      ffi.Int32,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      ffi.Int32,
      ffi.Float,
      ffi.Pointer<ffi.Int32>,
    );
typedef _LoadUpscalerBlendedDart =
    int Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      int,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      int,
      double,
      ffi.Pointer<ffi.Int32>,
    );

typedef _SetUpscalerTtaNative =
    ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Int32);
typedef _SetUpscalerTtaDart = int Function(ffi.Pointer<ffi.Void>, int);

typedef _LoadFaceRestorerNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
    );
typedef _LoadFaceRestorerDart =
    int Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
    );

typedef _RestoreFacesNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Float,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Int32>,
    );
typedef _RestoreFacesDart =
    int Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      int,
      double,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Int32>,
    );

typedef _SetFaceRestoreOptionsNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Void>,
      ffi.Float,
      ffi.Int32,
      ffi.Float,
    );
typedef _SetFaceRestoreOptionsDart =
    int Function(ffi.Pointer<ffi.Void>, double, int, double);

typedef _RestoreOldPhotoNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Float,
      ffi.Float,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Int32>,
    );
typedef _RestoreOldPhotoDart =
    int Function(
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      int,
      double,
      double,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Int32>,
    );

class FaceRestoreWeightPaths {
  const FaceRestoreWeightPaths({
    required this.detParam,
    required this.detBin,
    required this.encParam,
    required this.encBin,
    required this.genParam,
    required this.genBin,
  });

  final String detParam;
  final String detBin;
  final String encParam;
  final String encBin;
  final String genParam;
  final String genBin;

  bool get existsOnDisk =>
      detParam.isNotEmpty &&
      detBin.isNotEmpty &&
      encParam.isNotEmpty &&
      encBin.isNotEmpty &&
      genParam.isNotEmpty &&
      genBin.isNotEmpty &&
      File(detParam).existsSync() &&
      File(detBin).existsSync() &&
      File(encParam).existsSync() &&
      File(encBin).existsSync() &&
      File(genParam).existsSync() &&
      File(genBin).existsSync();

  String get cacheKey => '$detParam|$encParam|$genParam';
}

typedef _LoadDemoireNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
    );
typedef _LoadDemoireDart =
    int Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
    );

typedef _DemoireFrameNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Float,
      ffi.Pointer<ffi.Uint8>,
    );
typedef _DemoireFrameDart =
    int Function(
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      int,
      double,
      ffi.Pointer<ffi.Uint8>,
    );

typedef _LoadRifeNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      ffi.Int32,
    );
typedef _LoadRifeDart =
    int Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<Utf8>,
      ffi.Pointer<Utf8>,
      int,
    );

typedef _SetRifeEnsembleNative =
    ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Int32);
typedef _SetRifeEnsembleDart = int Function(ffi.Pointer<ffi.Void>, int);

typedef _InterpolatePairBatchNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Uint64,
      ffi.Uint64,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<ffi.Float>,
      ffi.Int32,
      ffi.Pointer<ffi.Pointer<ffi.Uint8>>,
    );
typedef _InterpolatePairBatchDart =
    int Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      int,
      int,
      int,
      ffi.Pointer<ffi.Float>,
      int,
      ffi.Pointer<ffi.Pointer<ffi.Uint8>>,
    );

typedef _InterpolatePairBatchGuidedNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Uint64,
      ffi.Uint64,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<ffi.Float>,
      ffi.Int32,
      ffi.Pointer<ffi.Pointer<ffi.Uint8>>,
    );
typedef _InterpolatePairBatchGuidedDart =
    int Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      int,
      int,
      int,
      ffi.Pointer<ffi.Float>,
      int,
      ffi.Pointer<ffi.Pointer<ffi.Uint8>>,
    );

typedef _UpscaleFrameNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<_LuminaPostParamsStruct>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
    );
typedef _UpscaleFrameDart =
    int Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      int,
      int,
      ffi.Pointer<_LuminaPostParamsStruct>,
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
    );

typedef _LastErrorNative = ffi.Pointer<Utf8> Function();
typedef _LastErrorDart = ffi.Pointer<Utf8> Function();

typedef _PostprocessFrameNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<_LuminaPostParamsStruct>,
      ffi.Pointer<ffi.Uint8>,
    );
typedef _PostprocessFrameDart =
    int Function(
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      int,
      ffi.Pointer<_LuminaPostParamsStruct>,
      ffi.Pointer<ffi.Uint8>,
    );

typedef _Rgb24ToNv12Native =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<ffi.Uint8>,
    );
typedef _Rgb24ToNv12Dart =
    int Function(
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      ffi.Pointer<ffi.Uint8>,
    );

typedef _PostprocessToNv12Native =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<_LuminaPostParamsStruct>,
      ffi.Pointer<ffi.Uint8>,
    );
typedef _PostprocessToNv12Dart =
    int Function(
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      ffi.Pointer<_LuminaPostParamsStruct>,
      ffi.Pointer<ffi.Uint8>,
    );

typedef _Rgb24ToYuvNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<ffi.Uint8>,
    );
typedef _Rgb24ToYuvDart =
    int Function(
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      int,
      int,
      ffi.Pointer<ffi.Uint8>,
    );

typedef _PostprocessToYuvNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<_LuminaPostParamsStruct>,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<ffi.Uint8>,
    );
typedef _PostprocessToYuvDart =
    int Function(
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      ffi.Pointer<_LuminaPostParamsStruct>,
      int,
      int,
      ffi.Pointer<ffi.Uint8>,
    );

typedef _AnalyzeSceneTransitionNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Float,
      ffi.Pointer<_LuminaSceneMetricsStruct>,
    );
typedef _AnalyzeSceneTransitionDart =
    int Function(
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      double,
      ffi.Pointer<_LuminaSceneMetricsStruct>,
    );

typedef _TemporalStabilizeGuidedNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Int32,
      ffi.Int32,
      ffi.Float,
      ffi.Pointer<ffi.Uint8>,
    );
typedef _TemporalStabilizeGuidedDart =
    int Function(
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      ffi.Pointer<ffi.Uint8>,
      ffi.Pointer<ffi.Uint8>,
      int,
      int,
      int,
      double,
      ffi.Pointer<ffi.Uint8>,
    );

/// Safe `dart:ffi` bridge to `lumina_ncnn.dll` / `liblumina_ncnn.so` (Tencent ncnn + Vulkan).
/// Runs heavy GPU inference inside a worker Isolate so the 120Hz UI stays completely fluid.
class LuminaNcnnFfi {
  static String? resolveNativeLibraryPath() {
    if (Platform.isWindows) {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final candidates = <String>[
        '$exeDir\\lumina_ncnn.dll',
        '${Directory.current.path}\\native\\build-win\\Release\\lumina_ncnn.dll',
        '${Directory.current.path}\\build\\windows\\x64\\runner\\Release\\lumina_ncnn.dll',
      ];
      for (final p in candidates) {
        if (File(p).existsSync()) return p;
      }
      return null;
    }
    if (Platform.isAndroid) {
      return 'liblumina_ncnn.so';
    }
    return null;
  }

  static String resolveModelsCacheDir() {
    if (Platform.isAndroid) {
      return AndroidMediaBridge.resolveAndroidModelsCacheDirSync();
    }
    final installed = InstalledRuntime.cache;
    if (installed != null) return installed.path;
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = <String>[
      '$exeDir\\models_cache',
      '${Directory.current.path}\\models_cache',
      // Walk up from build/windows/x64/runner/Release to project root
      '${Directory(exeDir).parent.parent.parent.parent.parent.path}${Platform.pathSeparator}models_cache',
    ];
    for (final c in candidates) {
      if (Directory(c).existsSync()) return c;
    }
    final fallback = '$exeDir${Platform.pathSeparator}models_cache';
    Directory(fallback).createSync(recursive: true);
    return fallback;
  }

  static String? _configuredPipelineCacheDir;

  /// Persistent disk cache directory for compiled Vulkan SPIR-V pipelines
  /// (`models_cache/.vk_cache`), eliminating cold-start shader recompilation.
  static String resolveVulkanPipelineCacheDir() {
    return '${resolveModelsCacheDir()}${Platform.pathSeparator}.vk_cache';
  }

  /// Configures the process-wide Vulkan PipelineCache directory inside `lumina_ncnn.dll`.
  /// Safe to call multiple times across Isolates; returns true when active.
  static bool configurePipelineCacheDir([String? dirPath]) {
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) return false;
    try {
      final dylib = ffi.DynamicLibrary.open(libPath);
      if (!dylib.providesSymbol('lumina_set_pipeline_cache_dir')) return false;
      final setDir = dylib.lookupFunction<_SetPipelineCacheDirNative,
          _SetPipelineCacheDirDart>('lumina_set_pipeline_cache_dir');
      final resolved = dirPath ?? resolveVulkanPipelineCacheDir();
      final ok = using<bool>((Arena arena) {
        final ptr = resolved.isEmpty
            ? ffi.nullptr.cast<Utf8>()
            : resolved.toNativeUtf8(allocator: arena);
        return setDir(ptr) == 0;
      });
      if (ok) {
        _configuredPipelineCacheDir = resolved;
      }
      return ok;
    } catch (_) {
      return false;
    }
  }

  /// Lazily sets the default `models_cache/.vk_cache` directory unless a custom
  /// directory was already configured via [configurePipelineCacheDir].
  static void ensureDefaultPipelineCacheDir() {
    if (_configuredPipelineCacheDir != null) return;
    configurePipelineCacheDir(resolveVulkanPipelineCacheDir());
  }

  static String resolveOrtRuntimeDir() {
    final sep = Platform.pathSeparator;
    return '${resolveModelsCacheDir()}$sep.runtimes${sep}onnxruntime';
  }

  static String resolveLibavRuntimeDir() {
    final sep = Platform.pathSeparator;
    return '${resolveModelsCacheDir()}$sep.runtimes${sep}ffmpeg-shared';
  }

  /// Probes optional native C++ libav zero-pipe hardware decode/encode runtime.
  static Future<NativeLibavInfo> probeLibavBackend() async {
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) {
      return const NativeLibavInfo(
        runtimeAvailable: false,
        hasCudaHwaccel: false,
        hasD3d11vaHwaccel: false,
        hasNvencH264: false,
        hasNvencHevc: false,
        hasNvencAv1: false,
        version: '',
      );
    }
    final rtDir = resolveLibavRuntimeDir();
    return Isolate.run(() {
      try {
        final dylib = ffi.DynamicLibrary.open(libPath);
        if (!dylib.providesSymbol('lumina_libav_probe')) {
          return const NativeLibavInfo(
            runtimeAvailable: false,
            hasCudaHwaccel: false,
            hasD3d11vaHwaccel: false,
            hasNvencH264: false,
            hasNvencHevc: false,
            hasNvencAv1: false,
            version: '',
          );
        }
        return using<NativeLibavInfo>((Arena arena) {
          if (dylib.providesSymbol('lumina_libav_set_runtime_dir')) {
            final setDir = dylib.lookupFunction<_LibavSetRuntimeDirNative,
                _LibavSetRuntimeDirDart>('lumina_libav_set_runtime_dir');
            setDir(rtDir.toNativeUtf8(allocator: arena));
          }
          final probeFn = dylib.lookupFunction<_LibavProbeNative, _LibavProbeDart>(
            'lumina_libav_probe',
          );
          final infoPtr = arena<_LuminaLibavInfoStruct>();
          if (probeFn(infoPtr) != 0) {
            return const NativeLibavInfo(
              runtimeAvailable: false,
              hasCudaHwaccel: false,
              hasD3d11vaHwaccel: false,
              hasNvencH264: false,
              hasNvencHevc: false,
              hasNvencAv1: false,
              version: '',
            );
          }
          final ref = infoPtr.ref;
          final bytes = <int>[];
          for (int i = 0; i < 64; i++) {
            final b = ref.version[i];
            if (b == 0) break;
            bytes.add(b);
          }
          return NativeLibavInfo(
            runtimeAvailable: ref.runtimeAvailable != 0,
            hasCudaHwaccel: ref.hasCudaHwaccel != 0,
            hasD3d11vaHwaccel: ref.hasD3d11vaHwaccel != 0,
            hasNvencH264: ref.hasNvencH264 != 0,
            hasNvencHevc: ref.hasNvencHevc != 0,
            hasNvencAv1: ref.hasNvencAv1 != 0,
            version: utf8.decode(bytes, allowMalformed: true),
          );
        });
      } catch (_) {
        return const NativeLibavInfo(
          runtimeAvailable: false,
          hasCudaHwaccel: false,
          hasD3d11vaHwaccel: false,
          hasNvencH264: false,
          hasNvencHevc: false,
          hasNvencAv1: false,
          version: '',
        );
      }
    });
  }

  /// Zero-pipe in-process C++ libav hardware decode + Vulkan/ONNX AI + NVENC encode pipeline.
  /// Eliminates both FFmpeg child processes and all cross-process named pipe copies.
  static Future<({
    VideoStreamAiResult stream,
    int usedHwDecode,
    int usedHwEncode,
    String decoderName,
    String encoderName,
  })> processVideoNativeLibav({
    DetailTuning tuning = const DetailTuning(),
    required String srcPath,
    required String outputPath,
    required int targetScale,
    required double srcFps,
    required double targetOutputFps,
    required int codecId,
    required int crf,
    int bitrateKbps = 0,
    int colorMatrix = 1,
    bool output10Bit = false,
    bool compatibilityMode = false,
    bool keepAudio = true,
    bool preferHwDecode = true,
    bool preferHwEncode = true,
    required int gpuIndex,
    required int tileSize,
    String? upscaleParamPath,
    String? upscaleBinPath,
    int nativeModelScale = 4,
    String? demoireParamPath,
    String? demoireBinPath,
    double demoireStrength = 0.0,
    String? rifeParamPath,
    String? rifeBinPath,
    bool rifeUhdMode = false,
    bool rifeEnsemble = false,
    bool temporalStabilize = false,
    double temporalStabilizeStrength = 0.38,
    double denoiseStrength = 0.0,
    double sharpenStrength = 0.0,
    bool deblockEnabled = false,
    bool antiAliasEnabled = false,
    int dedupModeIndex = 0,
    double sceneChangeThreshold = 0.32,
    double segmentStartSec = 0.0,
    int segmentFrameLimit = 0,
    required void Function(double progress, double fps) onProgress,
    void Function(Map<String, dynamic> telemetry)? onTelemetry,
    required bool Function() isCancelled,
  }) async {
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) {
      throw StateError('未找到本地 lumina_ncnn.dll');
    }
    ensureDefaultPipelineCacheDir();
    final absSrc = File(srcPath).absolute.path;
    final absOut = File(outputPath).absolute.path;
    final libavDir = resolveLibavRuntimeDir();
    final ortDir = resolveOrtRuntimeDir();
    final stage = await MediaOutputStage.create(absOut);
    final cancelFlag = calloc<ffi.Int32>()..value = 0;

    final msgPort = ReceivePort();
    final errPort = ReceivePort();
    final exitPort = ReceivePort();
    final completer = Completer<({
      VideoStreamAiResult stream,
      int usedHwDecode,
      int usedHwEncode,
      String decoderName,
      String encoderName,
    })>();
    final cancelPoller = Timer.periodic(const Duration(milliseconds: 80), (_) {
      if (isCancelled()) {
        cancelFlag.value = 1;
      }
    });

    void cleanupPorts() {
      cancelPoller.cancel();
      msgPort.close();
      errPort.close();
      exitPort.close();
    }

    errPort.listen((dynamic err) {
      cleanupPorts();
      if (!completer.isCompleted) {
        completer.completeError(StateError('原生 libav 视频管线异常：$err'));
      }
    });

    exitPort.listen((_) {
      cleanupPorts();
      if (!completer.isCompleted) {
        completer.completeError(StateError('原生 libav 视频 Isolate 意外退出'));
      }
    });

    msgPort.listen((dynamic msg) {
      if (msg is! Map) return;
      final type = msg['type'] as String?;
      if (type == 'progress') {
        final p = (msg['p'] as num).toDouble();
        final fps = (msg['fps'] as num).toDouble();
        onProgress(p, fps);
        onTelemetry?.call(Map<String, dynamic>.from(msg));
      } else if (type == 'done') {
        cleanupPorts();
        if (!completer.isCompleted) {
          completer.complete((
            stream: VideoStreamAiResult(
              outputPath: absOut,
              sourceFramesProcessed: (msg['srcFrames'] as num).toInt(),
              outputFramesWritten: (msg['outFrames'] as num).toInt(),
              interpolatedFrames: (msg['interpFrames'] as num).toInt(),
              sceneCutsDetected: (msg['sceneCuts'] as num).toInt(),
              elapsedMs: (msg['elapsedMs'] as num).toInt(),
              usedVulkanUpscaler: msg['usedUpscaler'] as bool,
              usedRife: msg['usedRife'] as bool,
              usedDemoire: msg['usedDemoire'] as bool,
              usedHeterogeneousPipeline: false,
            ),
            usedHwDecode: (msg['usedHwDecode'] as num).toInt(),
            usedHwEncode: (msg['usedHwEncode'] as num).toInt(),
            decoderName: (msg['decoderName'] as String?) ?? '',
            encoderName: (msg['encoderName'] as String?) ?? '',
          ));
        }
      } else if (type == 'error') {
        cleanupPorts();
        if (!completer.isCompleted) {
          completer.completeError(
            StateError(msg['message'] as String? ?? '原生 libav 视频处理失败'),
          );
        }
      }
    });

    try {
      await Isolate.spawn(
        _nativeLibavWorkerEntry,
        <String, dynamic>{
          'replyPort': msgPort.sendPort,
          'libPath': libPath,
          'libavDir': libavDir,
          'ortDir': ortDir,
          'cancelAddr': cancelFlag.address,
          'absSrc': absSrc,
          'tmpOut': stage.file.path,
          'targetScale': targetScale,
          'srcFps': srcFps,
          'targetOutputFps': targetOutputFps,
          'codecId': codecId,
          'crf': crf,
          'bitrateKbps': bitrateKbps,
          'colorMatrix': colorMatrix,
          'output10Bit': output10Bit,
          'compatibilityMode': compatibilityMode,
          'keepAudio': keepAudio,
          'preferHwDecode': preferHwDecode,
          'preferHwEncode': preferHwEncode,
          'gpuIndex': gpuIndex,
          'tileSize': tileSize,
          'upscaleParamPath': upscaleParamPath,
          'upscaleBinPath': upscaleBinPath,
          'nativeModelScale': nativeModelScale,
          'demoireParamPath': demoireParamPath,
          'demoireBinPath': demoireBinPath,
          'demoireStrength': demoireStrength,
          'rifeParamPath': rifeParamPath,
          'rifeBinPath': rifeBinPath,
          'rifeUhdMode': rifeUhdMode,
          'rifeEnsemble': rifeEnsemble,
          'temporalStabilize': temporalStabilize,
          'temporalStabilizeStrength': temporalStabilizeStrength,
          'tuning': tuning,
          'denoiseStrength': denoiseStrength,
          'sharpenStrength': sharpenStrength,
          'deblockEnabled': deblockEnabled,
          'antiAliasEnabled': antiAliasEnabled,
          'dedupModeIndex': dedupModeIndex,
          'sceneChangeThreshold': sceneChangeThreshold,
          'segmentStartSec': segmentStartSec,
          'segmentFrameLimit': segmentFrameLimit,
        },
        onError: errPort.sendPort,
        onExit: exitPort.sendPort,
        errorsAreFatal: true,
      );
      final res = await completer.future;
      stage.commit(isCancelled: isCancelled);
      return res;
    } finally {
      cleanupPorts();
      calloc.free(cancelFlag);
      await stage.dispose();
    }
  }

  static bool _ortRuntimeConfigured = false;

  static void ensureDefaultOrtRuntimeDir() {
    if (_ortRuntimeConfigured) return;
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) return;
    try {
      final dylib = ffi.DynamicLibrary.open(libPath);
      if (!dylib.providesSymbol('lumina_ort_set_runtime_dir')) return;
      final fn = dylib.lookupFunction<_OrtSetRuntimeDirNative, _OrtSetRuntimeDirDart>(
        'lumina_ort_set_runtime_dir',
      );
      using<void>((Arena arena) {
        fn(resolveOrtRuntimeDir().toNativeUtf8(allocator: arena));
      });
      _ortRuntimeConfigured = true;
    } catch (_) {}
  }

  /// Probes optional ONNX Runtime GPU backend (CUDA / DirectML) availability.
  static Future<NativeOrtInfo> probeOrtBackend() async {
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) {
      return const NativeOrtInfo(
        runtimeAvailable: false,
        hasCuda: false,
        hasDirectMl: false,
        activeProvider: 0,
        version: '',
        providerName: '',
      );
    }
    final rtDir = resolveOrtRuntimeDir();
    return Isolate.run(() {
      try {
        final dylib = ffi.DynamicLibrary.open(libPath);
        if (!dylib.providesSymbol('lumina_ort_probe')) {
          return const NativeOrtInfo(
            runtimeAvailable: false,
            hasCuda: false,
            hasDirectMl: false,
            activeProvider: 0,
            version: '',
            providerName: '',
          );
        }
        return using<NativeOrtInfo>((Arena arena) {
          if (dylib.providesSymbol('lumina_ort_set_runtime_dir')) {
            final setDir = dylib.lookupFunction<_OrtSetRuntimeDirNative,
                _OrtSetRuntimeDirDart>('lumina_ort_set_runtime_dir');
            setDir(rtDir.toNativeUtf8(allocator: arena));
          }
          final probeFn = dylib.lookupFunction<_OrtProbeNative, _OrtProbeDart>(
            'lumina_ort_probe',
          );
          final infoPtr = arena<_LuminaOrtInfoStruct>();
          final rc = probeFn(infoPtr);
          if (rc != 0) {
            return const NativeOrtInfo(
              runtimeAvailable: false,
              hasCuda: false,
              hasDirectMl: false,
              activeProvider: 0,
              version: '',
              providerName: '',
            );
          }
          final ref = infoPtr.ref;
          String readCstr(ffi.Array<ffi.Uint8> arr, int maxLen) {
            final bytes = <int>[];
            for (int i = 0; i < maxLen; i++) {
              final b = arr[i];
              if (b == 0) break;
              bytes.add(b);
            }
            return utf8.decode(bytes, allowMalformed: true);
          }

          return NativeOrtInfo(
            runtimeAvailable: ref.runtimeAvailable != 0,
            hasCuda: ref.hasCuda != 0,
            hasDirectMl: ref.hasDirectMl != 0,
            activeProvider: ref.activeProvider,
            version: readCstr(ref.version, 64),
            providerName: readCstr(ref.providerName, 64),
          );
        });
      } catch (_) {
        return const NativeOrtInfo(
          runtimeAvailable: false,
          hasCuda: false,
          hasDirectMl: false,
          activeProvider: 0,
          version: '',
          providerName: '',
        );
      }
    });
  }

  /// Runs UVR MDX-Net AI vocal separation (e.g. Kim_Vocal_2.onnx) on ONNX Runtime
  /// DirectML / CUDA GPU in a background isolate. Reads 44.1kHz stereo f32le PCM from
  /// [inputPcmPath] and writes separated f32le PCM to [vocalsPcmPath] and optional
  /// [instrumentalPcmPath].
  static Future<void> separateVocalsWithOrt({
    required String onnxModelPath,
    required String inputPcmPath,
    required String vocalsPcmPath,
    String? instrumentalPcmPath,
    int nFft = 6144,
    int hopLength = 1024,
    int dimF = 3072,
    int dimT = 256,
    double compensate = 1.009,
    required void Function(double progress) onProgress,
    required bool Function() isCancelled,
  }) async {
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) {
      throw StateError('原生推理库 lumina_ncnn.dll 未加载');
    }
    final rtDir = resolveOrtRuntimeDir();
    final cancelPtr = calloc<ffi.Int32>();
    cancelPtr.value = 0;

    final rx = ReceivePort();
    final completer = Completer<void>();
    Timer? cancelPoller;

    cancelPoller = Timer.periodic(const Duration(milliseconds: 80), (_) {
      if (isCancelled()) {
        cancelPtr.value = 1;
      }
    });

    rx.listen((msg) {
      if (msg is Map) {
        final type = msg['type'];
        if (type == 'progress') {
          onProgress((msg['p'] as num).toDouble());
        } else if (type == 'done') {
          if (!completer.isCompleted) completer.complete();
        } else if (type == 'error') {
          if (!completer.isCompleted) {
            completer.completeError(StateError('${msg['message']}'));
          }
        }
      }
    });

    try {
      await Isolate.spawn(
        _ortAudioSepWorkerEntry,
        <String, dynamic>{
          'sendPort': rx.sendPort,
          'libPath': libPath,
          'rtDir': rtDir,
          'onnxModelPath': onnxModelPath,
          'inputPcmPath': inputPcmPath,
          'vocalsPcmPath': vocalsPcmPath,
          'instrumentalPcmPath': instrumentalPcmPath,
          'nFft': nFft,
          'hopLength': hopLength,
          'dimF': dimF,
          'dimT': dimT,
          'compensate': compensate,
          'cancelAddr': cancelPtr.address,
        },
      );
      await completer.future;
    } finally {
      cancelPoller.cancel();
      rx.close();
      calloc.free(cancelPtr);
    }
  }

  static Future<NativeGpuInfo> probeGpu() async {
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) {
      return const NativeGpuInfo(
        gpuIndex: -1,
        gpuName: 'CPU Fallback',
        vramBytes: 0,
        vulkanAvailable: false,
        recommendedTileSize: 128,
        nativeLibraryLoaded: false,
      );
    }
    ensureDefaultPipelineCacheDir();

    return Isolate.run(() {
      try {
        final dylib = ffi.DynamicLibrary.open(libPath);
        final probeFn = dylib.lookupFunction<_ProbeGpuNative, _ProbeGpuDart>(
          'lumina_probe_gpu',
        );
        final infoPtr = calloc<_LuminaGpuInfoStruct>();
        try {
          final rc = probeFn(infoPtr);
          if (rc != 0) {
            return const NativeGpuInfo(
              gpuIndex: -1,
              gpuName: 'Vulkan Probe Failed',
              vramBytes: 0,
              vulkanAvailable: false,
              recommendedTileSize: 128,
              nativeLibraryLoaded: true,
            );
          }
          final ref = infoPtr.ref;
          final nameBytes = <int>[];
          for (int i = 0; i < 128; i++) {
            final b = ref.gpuName[i];
            if (b == 0) break;
            nameBytes.add(b);
          }
          return NativeGpuInfo(
            gpuIndex: ref.gpuIndex,
            gpuName: String.fromCharCodes(nameBytes),
            vramBytes: ref.vramBytes,
            vulkanAvailable: ref.vulkanAvailable != 0,
            recommendedTileSize: ref.recommendedTileSize,
            nativeLibraryLoaded: true,
          );
        } finally {
          calloc.free(infoPtr);
          try {
            final releaseFn = dylib.lookupFunction<_ReleaseGpuNative, _ReleaseGpuDart>(
              'lumina_release_gpu',
            );
            releaseFn();
          } catch (_) {}
        }
      } catch (_) {
        return const NativeGpuInfo(
          gpuIndex: -1,
          gpuName: 'Native Engine Unavailable',
          vramBytes: 0,
          vulkanAvailable: false,
          recommendedTileSize: 128,
          nativeLibraryLoaded: false,
        );
      }
    });
  }

  /// Enumerates all Vulkan GPUs reported by `lumina_ncnn.dll` (discrete + integrated).
  static Future<List<NativeGpuDetail>> probeAllGpus() async {
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) return const [];

    return Isolate.run(() {
      try {
        final dylib = ffi.DynamicLibrary.open(libPath);
        final countFn =
            dylib.lookupFunction<_GetGpuCountNative, _GetGpuCountDart>(
          'lumina_get_gpu_count',
        );
        final detailFn =
            dylib.lookupFunction<_ProbeGpuDetailNative, _ProbeGpuDetailDart>(
          'lumina_probe_gpu_detail',
        );
        final count = countFn();
        if (count <= 0) return const <NativeGpuDetail>[];

        return using<List<NativeGpuDetail>>((Arena arena) {
          final ptr = arena<_LuminaGpuDetailStruct>();
          final list = <NativeGpuDetail>[];
          final safeCount = count > 16 ? 16 : count;
          for (int i = 0; i < safeCount; i++) {
            final rc = detailFn(i, ptr);
            if (rc != 0) continue;
            final ref = ptr.ref;
            final nameBytes = <int>[];
            for (int k = 0; k < 128; k++) {
              final b = ref.gpuName[k];
              if (b == 0) break;
              nameBytes.add(b);
            }
            list.add(
              NativeGpuDetail(
                gpuIndex: ref.gpuIndex,
                gpuName: String.fromCharCodes(nameBytes),
                vramBytes: ref.vramBytes,
                deviceType: ref.deviceType,
                isRecommended: ref.isRecommended != 0,
                recommendedTileSize: ref.recommendedTileSize,
                supportFp16: ref.supportFp16 != 0,
                supportInt8: ref.supportInt8 != 0,
                supportCoopMatrix: ref.supportCoopMatrix != 0,
                apiVersion: ref.apiVersion,
                roughScore: ref.roughScore,
              ),
            );
          }
          return list;
        });
      } catch (_) {
        return const <NativeGpuDetail>[];
      } finally {
        try {
          final dylib = ffi.DynamicLibrary.open(libPath);
          final releaseFn = dylib.lookupFunction<_ReleaseGpuNative, _ReleaseGpuDart>(
            'lumina_release_gpu',
          );
          releaseFn();
        } catch (_) {}
      }
    });
  }

  /// Native HSV color-histogram + shift-tolerant YCbCr structural scene-cut analyzer.
  /// Resistant to camera flashes, exposure spikes, and fast pans while catching real cuts.
  static SceneTransitionMetrics? analyzeSceneTransitionSync({
    required Uint8List prevRgb,
    required Uint8List currRgb,
    required int width,
    required int height,
    double threshold = 0.32,
  }) {
    final expected = width * height * 3;
    if (width <= 0 ||
        height <= 0 ||
        prevRgb.length < expected ||
        currRgb.length < expected) {
      return null;
    }
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) return null;
    try {
      final dylib = ffi.DynamicLibrary.open(libPath);
      if (!dylib.providesSymbol('lumina_analyze_scene_transition')) return null;
      final fn = dylib.lookupFunction<_AnalyzeSceneTransitionNative,
          _AnalyzeSceneTransitionDart>('lumina_analyze_scene_transition');
      final prevPtr = calloc<ffi.Uint8>(expected);
      final currPtr = calloc<ffi.Uint8>(expected);
      final outPtr = calloc<_LuminaSceneMetricsStruct>();
      try {
        prevPtr.asTypedList(expected).setRange(0, expected, prevRgb);
        currPtr.asTypedList(expected).setRange(0, expected, currRgb);
        final rc = fn(prevPtr, currPtr, width, height, threshold, outPtr);
        if (rc != 0) return null;
        final m = outPtr.ref;
        return SceneTransitionMetrics(
          meanL1: m.meanL1,
          hsvHistDiff: m.hsvHistDiff,
          structDiff: m.structDiff,
          combinedScore: m.combinedScore,
          maxLocalDelta: m.maxLocalDelta,
          isSceneCut: m.isSceneCut != 0,
          isStaticPair: m.isStaticPair != 0,
          isDuplicate: m.isDuplicate != 0,
        );
      } finally {
        calloc.free(prevPtr);
        calloc.free(currPtr);
        calloc.free(outPtr);
      }
    } catch (_) {
      return null;
    }
  }

  /// Releases the global Vulkan GPU instance & driver VRAM pools in `lumina_ncnn.dll`
  /// whenever no active engines remain. Safe to call after any batch, preview, or probe.
  static bool releaseGpuResourcesSync() {
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) return false;
    try {
      final dylib = ffi.DynamicLibrary.open(libPath);
      final releaseFn = dylib.lookupFunction<_ReleaseGpuNative, _ReleaseGpuDart>(
        'lumina_release_gpu',
      );
      return releaseFn() == 0;
    } catch (_) {
      return false;
    }
  }

  /// Async wrapper returning the raw `lumina_release_gpu()` status off the UI thread:
  /// - `0`: Vulkan GPU instance & VRAM pools released (or already idle)
  /// - `1`: At least one native inference engine is still active (skipped safely)
  /// - `-1`: Native library unavailable or error
  static Future<int> releaseGpuResourcesStatus() async {
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) return -1;
    return Isolate.run(() {
      try {
        final dylib = ffi.DynamicLibrary.open(libPath);
        final releaseFn = dylib.lookupFunction<_ReleaseGpuNative, _ReleaseGpuDart>(
          'lumina_release_gpu',
        );
        return releaseFn();
      } catch (_) {
        return -1;
      }
    });
  }

  /// Async wrapper releasing idle Vulkan GPU context / VRAM off the UI thread.
  static Future<bool> releaseGpuResources() async =>
      await releaseGpuResourcesStatus() == 0;

  /// Gently trims unused process working-set pages on Windows so OS RAM drops immediately.
  static bool trimProcessWorkingSet() {
    if (!Platform.isWindows) return false;
    try {
      final k32 = ffi.DynamicLibrary.open('kernel32.dll');
      final getCurrProc = k32.lookupFunction<
          ffi.IntPtr Function(),
          int Function()>('GetCurrentProcess');
      final setWorkingSet = k32.lookupFunction<
          ffi.Int32 Function(ffi.IntPtr, ffi.IntPtr, ffi.IntPtr),
          int Function(int, int, int)>('SetProcessWorkingSetSize');
      return setWorkingSet(getCurrProc(), -1, -1) != 0;
    } catch (_) {
      return false;
    }
  }

  /// Public single-frame RGBA decoder for heterogeneous batch photo prefetching.
  static Future<Uint8List> decodeImageToRgba(
    String srcPath,
    int width,
    int height, {
    bool isVideoFrame = false,
    bool Function()? isCancelled,
  }) =>
      _decodeSingleRgba(
        srcPath,
        width,
        height,
        isVideoFrame: isVideoFrame,
        isCancelled: isCancelled,
      );

  /// Zero-temp-file fast piped RGBA encoder (eliminates disk `frame.rgba` round-trip
  /// and uses fast PNG `-compression_level 2` for ~3x faster photo output).
  static Future<void> _encodeRgbaToStage(
    Uint8List rawRgba,
    int width,
    int height,
    MediaOutputStage stage, {
    required String imageFormatExt,
    required int imageQuality,
    bool Function()? isCancelled,
  }) async {
    final outFile = stage.file;
    if (Platform.isAndroid) {
      await AndroidMediaBridge.encodeRgbaToFile(
        rawRgba: rawRgba,
        width: width,
        height: height,
        outPath: outFile.path,
        formatExt: imageFormatExt,
        quality: imageQuality,
        isCancelled: isCancelled,
      );
      stage.commit(isCancelled: isCancelled);
      return;
    }
    final encArgs = <String>[
      '-n',
      '-v', 'error',
      '-threads', '0',
      '-f', 'rawvideo',
      '-pix_fmt', 'rgba',
      '-s', '${width}x$height',
      '-i', 'pipe:0',
      ...losslessImageArgs(imageFormatExt),
      if (imageFormatExt == 'png') ...['-compression_level', '1', '-pred', 'sub'],
      if (imageFormatExt == 'jpg') ...[
        '-q:v',
        '${((100 - imageQuality) / 3.0).round().clamp(2, 31)}',
      ],
      if (imageFormatExt == 'webp') ...['-quality', '${imageQuality.clamp(10, 100)}'],
      outFile.path,
    ];
    final proc = await Process.start(InstalledRuntime.ffmpeg, encArgs);
    unawaited(proc.stdin.done.catchError((_) {}));
    final stderrBuf = StringBuffer();
    final errFuture = proc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .forEach((s) {
      if (stderrBuf.length < 2048) stderrBuf.write(s);
    });
    final outDrain = proc.stdout.drain<void>();
    Timer? cancelTimer;
    bool cancelledDuringEncode = false;
    if (isCancelled != null) {
      cancelTimer = Timer.periodic(const Duration(milliseconds: 150), (t) {
        if (isCancelled()) {
          cancelledDuringEncode = true;
          t.cancel();
          proc.kill(ProcessSignal.sigkill);
        }
      });
    }
    try {
      const chunkSize = 16 * 1024 * 1024;
      for (int off = 0; off < rawRgba.length; off += chunkSize) {
        if (cancelledDuringEncode || isCancelled?.call() == true) {
          throw StateError('任务已取消');
        }
        final end = (off + chunkSize < rawRgba.length)
            ? off + chunkSize
            : rawRgba.length;
        proc.stdin.add(
          Uint8List.sublistView(rawRgba, off, end),
        );
        await proc.stdin.flush().timeout(const Duration(seconds: 30));
      }
      await proc.stdin.close().timeout(const Duration(seconds: 30));
      final code = await proc.exitCode.timeout(const Duration(seconds: 60));
      await Future.wait<void>([errFuture, outDrain]).timeout(
        const Duration(seconds: 10),
        onTimeout: () => const <void>[],
      );
      if (cancelledDuringEncode || isCancelled?.call() == true) {
        throw StateError('任务已取消');
      }
      if (code != 0 || !await outFile.exists() || await outFile.length() == 0) {
        throw StateError('编码输出图像失败 ($code): $stderrBuf');
      }
      stage.commit(isCancelled: isCancelled);
    } catch (_) {
      proc.kill(ProcessSignal.sigkill);
      await Future.wait<void>([
        Future<void>.sync(() async {
          await proc.stdin.close();
        }),
        proc.exitCode.then<void>((_) {}),
      ]).timeout(const Duration(seconds: 1)).then<void>((_) {}, onError: (_) {});
      rethrow;
    } finally {
      cancelTimer?.cancel();
    }
  }

  /// Runs CPU OpenMP post-process (if enabled) in a worker Isolate and streams the
  /// resulting RGBA directly into FFmpeg fast pipe encoder with atomic commit.
  static Future<void> postprocessAndEncodeRgba({
    DetailTuning tuning = const DetailTuning(),
    required Uint8List rawRgba,
    required int width,
    required int height,
    required String outputPath,
    required double denoiseStrength,
    required double sharpenStrength,
    required bool deblockEnabled,
    required bool antiAliasEnabled,
    required String imageFormatExt,
    required int imageQuality,
    bool Function()? isCancelled,
  }) async {
    if (isCancelled?.call() == true) throw StateError('任务已取消');
    Uint8List finalRgba = rawRgba;
    final hasPost = tuning.hasPost || denoiseStrength > 0.005 ||
        sharpenStrength > 0.005 ||
        deblockEnabled ||
        antiAliasEnabled;
    if (hasPost) {
      final libPath = resolveNativeLibraryPath();
      if (libPath != null) {
        final expectedBytes = width * height * 4;
        final transfer = TransferableTypedData.fromList([rawRgba]);
        final processed = await Isolate.run(() {
          final bytes = transfer.materialize().asUint8List();
          final dylib = ffi.DynamicLibrary.open(libPath);
          final postFn = dylib
              .lookupFunction<_PostprocessFrameNative, _PostprocessFrameDart>(
            'lumina_postprocess_frame_v2',
          );
          return using<TransferableTypedData>((Arena arena) {
            final srcPtr = arena<ffi.Uint8>(expectedBytes);
            final dstPtr = arena<ffi.Uint8>(expectedBytes);
            final postPtr = arena<_LuminaPostParamsStruct>();
            srcPtr.asTypedList(expectedBytes).setAll(0, bytes);
            postPtr.ref
              ..configure(tuning)
              ..denoiseStrength = denoiseStrength
              ..sharpenStrength = sharpenStrength
              ..deblockEnabled = deblockEnabled ? 1 : 0
              ..antiAliasEnabled = antiAliasEnabled ? 1 : 0
              ..demoireStrength = 0.0;
            final rc = postFn(srcPtr, width, height, 4, postPtr, dstPtr);
            if (rc != 0) {
              throw StateError('CPU 后处理滤镜执行失败 ($rc)');
            }
            return TransferableTypedData.fromList([
              dstPtr.asTypedList(expectedBytes),
            ]);
          });
        });
        finalRgba = processed.materialize().asUint8List();
      }
    }
    if (isCancelled?.call() == true) throw StateError('任务已取消');
    final stage = await MediaOutputStage.create(outputPath);
    try {
      await _encodeRgbaToStage(
        finalRgba,
        width,
        height,
        stage,
        imageFormatExt: imageFormatExt,
        imageQuality: imageQuality,
        isCancelled: isCancelled,
      );
    } finally {
      await stage.dispose();
    }
  }

  static Future<Uint8List> _decodeSingleRgba(
    String srcPath,
    int width,
    int height, {
    bool isVideoFrame = false,
    bool Function()? isCancelled,
  }) async {
    final maxBytes = Platform.isAndroid ? 192 * 1024 * 1024 : 512 * 1024 * 1024;
    final expected = width * height * 4;
    if (expected <= 0 || expected > maxBytes) {
      throw ArgumentError(
        Platform.isAndroid
            ? '单帧 RGBA 解码超过移动端 192 MiB 内存安全上限'
            : '单帧 RGBA 解码超过 512 MiB 安全上限',
      );
    }
    if (isCancelled?.call() == true) throw StateError('任务已取消');
    if (Platform.isAndroid) {
      return AndroidMediaBridge.decodeToRgba(
        srcPath: srcPath,
        width: width,
        height: height,
        isVideoFrame: isVideoFrame,
        isCancelled: isCancelled,
      );
    }
    final frame = Uint8List(expected);
    final proc = await Process.start(InstalledRuntime.ffmpeg, [
      '-nostdin', '-v', 'error',
      if (isVideoFrame) ...['-ss', '00:00:00.5'],
      '-i', srcPath,
      '-frames:v', '1',
      '-vf', 'scale=$width:$height:flags=lanczos',
      '-f', 'rawvideo', '-pix_fmt', 'rgba', '-',
    ]);
    var offset = 0;
    var exitCode = -1;
    final errors = StringBuffer();
    bool cancelledDuringDecode = false;
    Timer? cancelTimer;
    if (isCancelled != null) {
      cancelTimer = Timer.periodic(const Duration(milliseconds: 150), (t) {
        if (isCancelled()) {
          cancelledDuringDecode = true;
          t.cancel();
          proc.kill(ProcessSignal.sigkill);
        }
      });
    }
    try {
      await Future.wait<void>([
        proc.stderr.transform(const Utf8Decoder(allowMalformed: true)).forEach((s) {
          if (errors.length < 2048) errors.write(s);
        }),
        proc.stdout.forEach((chunk) {
          if (cancelledDuringDecode || isCancelled?.call() == true) {
            proc.kill(ProcessSignal.sigkill);
            throw StateError('任务已取消');
          }
          final end = offset + chunk.length;
          if (end > expected) {
            proc.kill(ProcessSignal.sigkill);
            throw StateError('解码输出超过单帧 RGBA 大小');
          }
          frame.setRange(offset, end, chunk);
          offset = end;
        }),
        proc.exitCode.then<void>((code) { exitCode = code; }),
      ], eagerError: true).timeout(const Duration(seconds: 30));
    } catch (_) {
      proc.kill(ProcessSignal.sigkill);
      await proc.exitCode.timeout(
        const Duration(seconds: 1),
        onTimeout: () => -1,
      ).catchError((_) => -1);
      rethrow;
    } finally {
      cancelTimer?.cancel();
    }
    if (cancelledDuringDecode || isCancelled?.call() == true) {
      throw StateError('任务已取消');
    }
    if (exitCode != 0 || offset != expected) {
      throw StateError('FFmpeg 单帧解码失败 ($offset/$expected): $errors');
    }
    return frame;
  }

  /// Runs real Vulkan GPU super-resolution via `lumina_ncnn.dll` on an image (or extracted
  /// video frame) inside a background Isolate and writes the result to [outputPath].
  /// Supports optional pre-SR stocking/fabric demoiré (zero-weight YCbCr/luma + 1x neural model).
  static Future<AiInferenceResult> upscaleImageWithVulkan({
    DetailTuning tuning = const DetailTuning(),
    required String srcPath,
    required String outputPath,
    required int srcWidth,
    required int srcHeight,
    required int targetScale,
    required String paramPath,
    required String binPath,
    required int nativeModelScale,
    required int gpuIndex,
    required int tileSize,
    required double denoiseStrength,
    required double sharpenStrength,
    required bool deblockEnabled,
    required bool antiAliasEnabled,
    double demoireStrength = 0.0,
    String? demoireParamPath,
    String? demoireBinPath,
    int ttaMode = 0,
    String? blendParamPath,
    String? blendBinPath,
    int blendNativeScale = 4,
    double blendAlpha = 0.0,
    FaceRestoreWeightPaths? faceWeights,
    double faceRestoreStrength = 0.72,
    double faceFidelityW = 0.60,
    bool faceTtaEnabled = false,
    double faceGrainMatch = 0.35,
    double oldPhotoScratchStrength = 0.0,
    double oldPhotoToneStrength = 0.0,
    required String imageFormatExt,
    required int imageQuality,
    bool isVideoFrame = false,
    bool Function()? isCancelled,
  }) async {
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) {
      throw StateError('未找到本地 lumina_ncnn.dll 推理引擎');
    }
    ensureDefaultPipelineCacheDir();
    final hasUpscalerWeights =
        paramPath.isNotEmpty &&
        binPath.isNotEmpty &&
        File(paramPath).existsSync() &&
        File(binPath).existsSync();
    final hasDemoireWeights =
        demoireParamPath != null &&
        demoireBinPath != null &&
        demoireParamPath.isNotEmpty &&
        demoireBinPath.isNotEmpty &&
        File(demoireParamPath).existsSync() &&
        File(demoireBinPath).existsSync();
    final hasBlendWeights =
        hasUpscalerWeights &&
        blendParamPath != null &&
        blendBinPath != null &&
        blendParamPath.isNotEmpty &&
        blendBinPath.isNotEmpty &&
        blendAlpha > 0.001 &&
        File(blendParamPath).existsSync() &&
        File(blendBinPath).existsSync();
    final hasFaceWeights =
        faceWeights != null &&
        faceRestoreStrength > 0.005 &&
        faceWeights.existsOnDisk;
    final hasOldPhotoRestore =
        oldPhotoScratchStrength > 0.005 || oldPhotoToneStrength > 0.005;
    if (!hasUpscalerWeights &&
        !hasDemoireWeights &&
        !hasFaceWeights &&
        !hasOldPhotoRestore) {
      throw StateError('模型权重文件缺失：$paramPath');
    }

    if (srcWidth <= 0 || srcHeight <= 0 || srcWidth > 16384 || srcHeight > 16384 ||
        targetScale < 1 || targetScale > 4 || nativeModelScale < 1 || nativeModelScale > 4) {
      throw ArgumentError('输入尺寸或超分倍率超出安全边界');
    }
    final dstW = srcWidth * targetScale;
    final dstH = srcHeight * targetScale;
    if (dstW > 32768 || dstH > 32768) {
      throw ArgumentError('目标超分分辨率超出 32K 安全上限 (${dstW}x$dstH)');
    }
    final maxDstRgbaBytes =
        Platform.isAndroid ? 256 * 1024 * 1024 : 1024 * 1024 * 1024;
    if (dstW * dstH * 4 > maxDstRgbaBytes) {
      throw ArgumentError(
        Platform.isAndroid
            ? '目标超分输出 (${dstW}x$dstH) 超过移动端 256 MiB 内存安全上限，请降低倍率'
            : '目标超分输出 (${dstW}x$dstH) 超过 1 GiB 内存安全上限',
      );
    }
    if (Platform.isAndroid && targetScale > 1) {
      final is32Bit = ffi.sizeOf<ffi.IntPtr>() <= 4;
      final srcRgba = srcWidth * srcHeight * 4;
      final usesTileDownscale =
          targetScale < nativeModelScale &&
          ttaMode <= 1 &&
          (blendParamPath == null || blendParamPath.isEmpty);
      final effW = usesTileDownscale ? dstW : srcWidth * nativeModelScale;
      final effH = usesTileDownscale ? dstH : srcHeight * nativeModelScale;
      final nativeRgb = effW * effH * 3;
      final dstRgba = dstW * dstH * 4;
      final estPeakBytes = srcRgba + nativeRgb + dstRgba * 2;
      final peakLimit = is32Bit ? 200 * 1024 * 1024 : 440 * 1024 * 1024;
      if (estPeakBytes > peakLimit) {
        final peakMb = (estPeakBytes / (1024 * 1024)).round();
        final limitMb = (peakLimit / (1024 * 1024)).round();
        throw ArgumentError(
          '当前模型原生 $nativeModelScale× 推理预计峰值内存约 ${peakMb}MB，超过移动端安全上限 (${limitMb}MB)。请改用 2× 原生模型（如 AnimeVideo v3 / Real-CUGAN）或降低倍率。',
        );
      }
    }

    final sw = Stopwatch()..start();

    // Step 1: Decode source image (or video frame) into exact packed RGBA8 via FFmpeg.
    // Explicit -vf scale=srcW:srcH guarantees exact byte count even if EXIF orientation differs.
    final expectedSrcBytes = srcWidth * srcHeight * 4;
    final rawSrc = await _decodeSingleRgba(
      srcPath, srcWidth, srcHeight, isVideoFrame: isVideoFrame,
    );

    final ortRuntimeDir = resolveOrtRuntimeDir();
    final isOnnxModel = paramPath.toLowerCase().endsWith('.onnx');

    // Step 2: Execute real ncnn-vulkan or ONNX Runtime GPU super-resolution inside a background Isolate
    final ({Uint8List bytes, int blendMode, int restoredFaces, int repairedPixels}) inferOut = await Isolate.run(() {
      final dylib = ffi.DynamicLibrary.open(libPath);
      final createEngine =
          dylib.lookupFunction<_CreateEngineNative, _CreateEngineDart>(
        'lumina_engine_create',
      );
      final destroyEngine =
          dylib.lookupFunction<_DestroyEngineNative, _DestroyEngineDart>(
        'lumina_engine_destroy',
      );
      final loadUpscaler =
          dylib.lookupFunction<_LoadUpscalerNative, _LoadUpscalerDart>(
        'lumina_load_upscaler',
      );
      final ortSetRuntimeDir =
          dylib.providesSymbol('lumina_ort_set_runtime_dir')
              ? dylib.lookupFunction<_OrtSetRuntimeDirNative,
                  _OrtSetRuntimeDirDart>('lumina_ort_set_runtime_dir')
              : null;
      final ortLoadUpscaler =
          dylib.providesSymbol('lumina_ort_load_upscaler')
              ? dylib.lookupFunction<_OrtLoadUpscalerNative,
                  _OrtLoadUpscalerDart>('lumina_ort_load_upscaler')
              : null;
      final ortUpscaleFrame =
          dylib.providesSymbol('lumina_ort_upscale_frame_v2')
              ? dylib.lookupFunction<_OrtUpscaleFrameNative,
                  _OrtUpscaleFrameDart>('lumina_ort_upscale_frame_v2')
              : null;
      final loadUpscalerBlended =
          dylib.providesSymbol('lumina_load_upscaler_blended')
              ? dylib.lookupFunction<_LoadUpscalerBlendedNative,
                  _LoadUpscalerBlendedDart>('lumina_load_upscaler_blended')
              : null;
      final setUpscalerTta =
          dylib.providesSymbol('lumina_set_upscaler_tta')
              ? dylib.lookupFunction<_SetUpscalerTtaNative, _SetUpscalerTtaDart>(
                  'lumina_set_upscaler_tta',
                )
              : null;
      final loadFaceRestorer =
          dylib.providesSymbol('lumina_load_face_restorer')
              ? dylib.lookupFunction<_LoadFaceRestorerNative,
                  _LoadFaceRestorerDart>('lumina_load_face_restorer')
              : null;
      final setFaceOptions =
          dylib.providesSymbol('lumina_set_face_restore_options')
              ? dylib.lookupFunction<_SetFaceRestoreOptionsNative,
                  _SetFaceRestoreOptionsDart>('lumina_set_face_restore_options')
              : null;
      final restoreFaces = dylib.providesSymbol('lumina_restore_faces')
          ? dylib.lookupFunction<_RestoreFacesNative, _RestoreFacesDart>(
              'lumina_restore_faces',
            )
          : null;
      final restoreOldPhoto = dylib.providesSymbol('lumina_restore_old_photo')
          ? dylib.lookupFunction<_RestoreOldPhotoNative, _RestoreOldPhotoDart>(
              'lumina_restore_old_photo',
            )
          : null;
      final loadDemoire =
          dylib.lookupFunction<_LoadDemoireNative, _LoadDemoireDart>(
        'lumina_load_demoire',
      );
      final upscaleFrame =
          dylib.lookupFunction<_UpscaleFrameNative, _UpscaleFrameDart>(
        'lumina_upscale_frame_v2',
      );
      final lastError = dylib.lookupFunction<_LastErrorNative, _LastErrorDart>(
        'lumina_last_error',
      );

      final engine = createEngine(gpuIndex, tileSize, 1);
      if (engine == ffi.nullptr) {
        throw StateError('无法初始化 Vulkan ncnn 推理上下文');
      }

      try {
        return using<({Uint8List bytes, int blendMode, int restoredFaces, int repairedPixels})>((Arena arena) {
          final srcPtr = arena<ffi.Uint8>(expectedSrcBytes);
          final dstBytes = dstW * dstH * 4;
          final dstPtr = arena<ffi.Uint8>(dstBytes);
          final postPtr = arena<_LuminaPostParamsStruct>();
          int resolvedBlendMode = 0;
          int restoredFaces = 0;
          int repairedPixels = 0;

          if (hasDemoireWeights) {
            final dmParamPtr = demoireParamPath.toNativeUtf8(allocator: arena);
            final dmBinPtr = demoireBinPath.toNativeUtf8(allocator: arena);
            final dmRc = loadDemoire(engine, dmParamPtr, dmBinPtr);
            if (dmRc != 0) {
              final err = lastError().toDartString();
              throw StateError('加载 1× 去摩尔纹模型失败 ($dmRc): $err');
            }
          }

          if (hasUpscalerWeights && targetScale > 1) {
            final paramPtr = paramPath.toNativeUtf8(allocator: arena);
            if (isOnnxModel) {
              if (ortLoadUpscaler == null || ortUpscaleFrame == null) {
                throw StateError('当前引擎未启用 ONNX Runtime 后端');
              }
              if (ortSetRuntimeDir != null) {
                ortSetRuntimeDir(ortRuntimeDir.toNativeUtf8(allocator: arena));
              }
              final loadRc = ortLoadUpscaler(engine, paramPtr, nativeModelScale);
              if (loadRc != 0) {
                final err = lastError().toDartString();
                throw StateError('加载 ONNX GPU 模型失败 ($loadRc): $err');
              }
            } else {
              final binPtr = binPath.toNativeUtf8(allocator: arena);
              if (hasBlendWeights && loadUpscalerBlended != null) {
                final bParamPtr = blendParamPath.toNativeUtf8(allocator: arena);
                final bBinPtr = blendBinPath.toNativeUtf8(allocator: arena);
                final modeOutPtr = arena<ffi.Int32>();
                final loadRc = loadUpscalerBlended(
                  engine,
                  paramPtr,
                  binPtr,
                  nativeModelScale,
                  bParamPtr,
                  bBinPtr,
                  blendNativeScale,
                  blendAlpha,
                  modeOutPtr,
                );
                if (loadRc != 0) {
                  final err = lastError().toDartString();
                  throw StateError('加载混合 ncnn 模型失败 ($loadRc): $err');
                }
                resolvedBlendMode = modeOutPtr.value;
              } else {
                final loadRc = loadUpscaler(engine, paramPtr, binPtr, nativeModelScale);
                if (loadRc != 0) {
                  final err = lastError().toDartString();
                  throw StateError('加载 ncnn 模型失败 ($loadRc): $err');
                }
              }
            }
            if (setUpscalerTta != null && ttaMode > 1) {
              setUpscalerTta(engine, ttaMode);
            }
          }

          srcPtr.asTypedList(expectedSrcBytes).setAll(0, rawSrc);

          // Stage 0 (Pre-SR Old-Photo Scratch Inpaint & Yellowing/Tone Revival):
          // Must run BEFORE SR so physical scratches & dust are never magnified 4x!
          if (hasOldPhotoRestore && restoreOldPhoto != null) {
            final repPtr = arena<ffi.Int32>();
            final opRc = restoreOldPhoto(
              srcPtr,
              srcWidth,
              srcHeight,
              4,
              oldPhotoScratchStrength,
              oldPhotoToneStrength,
              srcPtr,
              repPtr,
            );
            if (opRc != 0) {
              final err = lastError().toDartString();
              throw StateError('老照片预处理修复失败 ($opRc): $err');
            }
            repairedPixels = repPtr.value;
          }

          postPtr.ref
            ..configure(tuning)
            ..denoiseStrength = denoiseStrength
            ..sharpenStrength = sharpenStrength
            ..deblockEnabled = deblockEnabled ? 1 : 0
            ..antiAliasEnabled = antiAliasEnabled ? 1 : 0
            ..demoireStrength = demoireStrength;

          final rc = (isOnnxModel && hasUpscalerWeights && targetScale > 1 && ortUpscaleFrame != null)
              ? ortUpscaleFrame(
                  engine,
                  srcPtr,
                  srcWidth,
                  srcHeight,
                  4,
                  targetScale,
                  postPtr,
                  dstPtr,
                  dstW,
                  dstH,
                )
              : upscaleFrame(
                  engine,
                  srcPtr,
                  srcWidth,
                  srcHeight,
                  4,
                  targetScale,
                  postPtr,
                  dstPtr,
                  dstW,
                  dstH,
                );
          if (rc != 0) {
            final err = lastError().toDartString();
            throw StateError(isOnnxModel
                ? 'ONNX GPU 超分推理失败 ($rc): $err'
                : 'Vulkan 超分推理失败 ($rc): $err');
          }

          if (hasFaceWeights &&
              loadFaceRestorer != null &&
              restoreFaces != null) {
            if (setFaceOptions != null) {
              setFaceOptions(
                engine,
                faceFidelityW,
                faceTtaEnabled ? 1 : 0,
                faceGrainMatch,
              );
            }
            final flRc = loadFaceRestorer(
              engine,
              faceWeights.detParam.toNativeUtf8(allocator: arena),
              faceWeights.detBin.toNativeUtf8(allocator: arena),
              faceWeights.encParam.toNativeUtf8(allocator: arena),
              faceWeights.encBin.toNativeUtf8(allocator: arena),
              faceWeights.genParam.toNativeUtf8(allocator: arena),
              faceWeights.genBin.toNativeUtf8(allocator: arena),
            );
            if (flRc != 0) {
              final err = lastError().toDartString();
              throw StateError('加载人像修复模型失败 ($flRc): $err');
            }
            final facesOutPtr = arena<ffi.Int32>();
            final frRc = restoreFaces(
              engine,
              dstPtr,
              dstW,
              dstH,
              4,
              faceRestoreStrength,
              dstPtr,
              facesOutPtr,
            );
            if (frRc != 0) {
              final err = lastError().toDartString();
              throw StateError('人像专项修复失败 ($frRc): $err');
            }
            restoredFaces = facesOutPtr.value;
          }

          return (
            bytes: Uint8List.fromList(dstPtr.asTypedList(dstBytes)),
            blendMode: resolvedBlendMode,
            restoredFaces: restoredFaces,
            repairedPixels: repairedPixels,
          );
        });
      } finally {
        destroyEngine(engine);
      }
    });
    final rawDst = inferOut.bytes;

    // Step 3: Stream RGBA8 directly into FFmpeg fast encoder (zero `frame.rgba` temp disk write!)
    final stage = await MediaOutputStage.create(outputPath);
    try {
      await _encodeRgbaToStage(
        rawDst,
        dstW,
        dstH,
        stage,
        imageFormatExt: imageFormatExt,
        imageQuality: imageQuality,
        isCancelled: isCancelled,
      );
    } finally {
      await stage.dispose();
    }

    sw.stop();
    final usedGpu = gpuIndex >= 0;
    final labelParts = <String>[
      usedGpu ? 'ncnn Vulkan GPU' : 'ncnn CPU',
      if (hasOldPhotoRestore) '老照片修复',
      if (inferOut.blendMode == 1) '权重混合',
      if (inferOut.blendMode == 2) '双模融合',
      if (ttaMode >= 2) 'TTA $ttaMode×',
      if (inferOut.restoredFaces > 0) '人像修复 (${inferOut.restoredFaces})',
    ];
    return AiInferenceResult(
      outputPath: outputPath,
      elapsedMs: sw.elapsedMilliseconds,
      usedVulkanAi: usedGpu,
      engineLabel: labelParts.join(' · '),
      outputWidth: dstW,
      outputHeight: dstH,
    );
  }

  /// Fast standalone native C++ OpenMP post-processing (5x5 Gaussian USM sharpen +
  /// 5x5 edge-preserving bilateral denoise) on an already-upscaled image (~80–180ms).
  /// Enables instant live slider preview updates without re-running Vulkan AI inference.
  static Future<int> postprocessImageFile({
    DetailTuning tuning = const DetailTuning(),
    required String srcPath,
    required String outputPath,
    required int width,
    required int height,
    required double denoiseStrength,
    required double sharpenStrength,
    required bool deblockEnabled,
    required bool antiAliasEnabled,
    bool Function()? isCancelled,
    bool isVideoFrame = false,
    double demoireStrength = 0.0,
  }) async {
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) {
      throw StateError('未找到本地 lumina_ncnn.dll');
    }
    if (width <= 0 || height <= 0 || width > 16384 || height > 16384) {
      throw ArgumentError('后处理图像尺寸超出安全范围');
    }

    final sw = Stopwatch()..start();
    final expectedBytes = width * height * 4;
    final rawSrc = await _decodeSingleRgba(
      srcPath, width, height, isVideoFrame: isVideoFrame,
    );

    final Uint8List rawDst = await Isolate.run(() {
      final dylib = ffi.DynamicLibrary.open(libPath);
      final postFn = dylib
          .lookupFunction<_PostprocessFrameNative, _PostprocessFrameDart>(
        'lumina_postprocess_frame_v2',
      );
      return using<Uint8List>((Arena arena) {
        final srcPtr = arena<ffi.Uint8>(expectedBytes);
        final dstPtr = arena<ffi.Uint8>(expectedBytes);
        final postPtr = arena<_LuminaPostParamsStruct>();
        srcPtr.asTypedList(expectedBytes).setAll(0, rawSrc);
        postPtr.ref
          ..configure(tuning)
          ..denoiseStrength = denoiseStrength
          ..sharpenStrength = sharpenStrength
          ..deblockEnabled = deblockEnabled ? 1 : 0
          ..antiAliasEnabled = antiAliasEnabled ? 1 : 0
          ..demoireStrength = demoireStrength;

        final rc = postFn(srcPtr, width, height, 4, postPtr, dstPtr);
        if (rc != 0) {
          throw StateError('后处理滤镜执行失败 ($rc)');
        }
        return Uint8List.fromList(dstPtr.asTypedList(expectedBytes));
      });
    });

    final ext = outputPath.contains('.')
        ? outputPath.split('.').last.toLowerCase()
        : 'png';
    final stage = await MediaOutputStage.create(outputPath);
    try {
      await _encodeRgbaToStage(
        rawDst,
        width,
        height,
        stage,
        imageFormatExt: ext,
        imageQuality: 95,
        isCancelled: isCancelled,
      );
    } finally {
      await stage.dispose();
    }
    sw.stop();
    return sw.elapsedMilliseconds;
  }

  /// Zero-temp-frame streaming AI video pipeline running inside a worker Isolate:
  /// FFmpeg decode (raw RGB24) -> persistent Vulkan `lumina_ncnn.dll` (frame-by-frame
  /// neural super-resolution + RIFE arbitrary-timestep optical flow interpolation +
  /// scene-cut guard + anime duplicate-frame dedup + 5x5 post-process) -> FFmpeg hardware
  /// NVENC/HEVC/H264/AV1 direct encode with lossless source audio copy.
  static Future<VideoStreamAiResult> processVideoStreamWithVulkan({
    DetailTuning tuning = const DetailTuning(),
    required String srcPath,
    required String outputPath,
    required int srcWidth,
    required int srcHeight,
    required int targetScale,
    required int interpFactor,
    required double srcFps,
    double? targetOutputFps,
    bool compatibilityMode = false,
    bool transcodeAudio = false,
    required int estimatedSourceFrames,
    required int gpuIndex,
    required int tileSize,
    String? upscaleParamPath,
    String? upscaleBinPath,
    int nativeModelScale = 4,
    String? demoireParamPath,
    String? demoireBinPath,
    double demoireStrength = 0.0,
    bool demoireBeforeDecoderFilter = false,
    bool enableHeterogeneousPipeline = true,
    String? rifeParamPath,
    String? rifeBinPath,
    bool? rifeUhdMode,
    bool rifeEnsemble = false,
    bool temporalStabilize = false,
    double temporalStabilizeStrength = 0.38,
    int colorMatrix = 1,
    bool output10Bit = false,
    String? outputColorSpace,
    String? outputColorPrimaries,
    String? outputColorTransfer,
    List<String> decoderHwInitArgs = const [],
    List<String> decoderHwDecodeArgs = const [],
    String? decoderFilterGraph,
    String? decoderWorkingDir,
    int? decodedFrameWidth,
    int? decodedFrameHeight,
    List<String> encoderHwInitArgs = const [],
    String? encoderFilterGraph,
    String? encoderWorkingDir,
    String? stageDescription,
    String? engineTag,
    required List<String> codecArgs,
    required bool keepAudio,
    required double denoiseStrength,
    required double sharpenStrength,
    required bool deblockEnabled,
    required bool antiAliasEnabled,
    required int dedupModeIndex,
    required double sceneChangeThreshold,
    double? segmentStartSec,
    int? segmentFrameLimit,
    required void Function(double progress, double fps) onProgress,
    void Function(Map<String, dynamic> telemetry)? onTelemetry,
    required bool Function() isCancelled,
  }) async {
    final libPath = resolveNativeLibraryPath();
    if (libPath == null) {
      throw StateError('未找到本地 lumina_ncnn.dll，无法启动逐帧 Vulkan AI 视频管线');
    }
    ensureDefaultPipelineCacheDir();

    if (demoireBeforeDecoderFilter &&
        (srcWidth <= 0 || srcHeight <= 0 || srcWidth > 16384 ||
            srcHeight > 16384 || decoderFilterGraph == null)) {
      throw ArgumentError('原始视频尺寸或超分滤镜无效');
    }
    final source = srcFps > 0 ? srcFps : 24.0;
    final target = targetOutputFps != null && targetOutputFps > 0
        ? targetOutputFps : source * interpFactor.clamp(1, 8);
    final decW = ((decodedFrameWidth ?? srcWidth) ~/ 2) * 2;
    final decH = ((decodedFrameHeight ?? srcHeight) ~/ 2) * 2;
    final outW = ((srcWidth * targetScale) ~/ 2) * 2;
    final outH = ((srcHeight * targetScale) ~/ 2) * 2;
    if (decW <= 0 || decH <= 0 || decW > 16384 || decH > 16384 ||
        outW <= 0 || outH <= 0 || outW > 16384 || outH > 16384) {
      throw ArgumentError('视频目标尺寸超出安全上限 (${outW}x$outH)');
    }
    final hasNativeScaler = targetScale > 1 &&
        (upscaleParamPath?.isNotEmpty ?? false) &&
        (upscaleBinPath?.isNotEmpty ?? false);
    if (!hasNativeScaler && (decW != outW || decH != outH)) {
      throw ArgumentError('未加载原生超分模型时，解码帧必须与输出帧尺寸一致');
    }

    final absSrc = File(srcPath).absolute.path;
    final absOut = File(outputPath).absolute.path;
    final stage = await MediaOutputStage.create(absOut);

    final msgPort = ReceivePort();
    final errPort = ReceivePort();
    final exitPort = ReceivePort();
    SendPort? cancelPort;
    final completer = Completer<VideoStreamAiResult>();
    Timer? cancelPoller;

    void cleanupPorts() {
      cancelPoller?.cancel();
      msgPort.close();
      errPort.close();
      exitPort.close();
    }

    errPort.listen((dynamic err) {
      cleanupPorts();
      if (!completer.isCompleted) {
        completer.completeError(StateError('流式视频 Isolate 异常终止：$err'));
      }
    });

    exitPort.listen((_) {
      cleanupPorts();
      if (!completer.isCompleted) {
        completer.completeError(StateError('流式视频 Isolate 意外退出，任务已中止'));
      }
    });

    msgPort.listen((dynamic message) {
      if (message is SendPort) {
        cancelPort = message;
        cancelPoller = Timer.periodic(const Duration(milliseconds: 120), (_) {
          if (isCancelled()) {
            cancelPort?.send('cancel');
            cancelPoller?.cancel();
          }
        });
      } else if (message is Map) {
        final type = message['type'] as String?;
        if (type == 'progress') {
          final p = (message['p'] as num).toDouble();
          final fps = (message['fps'] as num).toDouble();
          onProgress(p, fps);
          if (onTelemetry != null) {
            onTelemetry(Map<String, dynamic>.from(message));
          }
        } else if (type == 'done') {
          cleanupPorts();
          if (!completer.isCompleted) {
            completer.complete(
              VideoStreamAiResult(
                outputPath: absOut,
                sourceFramesProcessed: (message['srcFrames'] as num).toInt(),
                outputFramesWritten: (message['outFrames'] as num).toInt(),
                interpolatedFrames: (message['interpFrames'] as num).toInt(),
                sceneCutsDetected: (message['sceneCuts'] as num).toInt(),
                elapsedMs: (message['elapsedMs'] as num).toInt(),
                usedVulkanUpscaler: message['usedUpscaler'] as bool,
                usedRife: message['usedRife'] as bool,
                usedDemoire: message['usedDemoire'] as bool? ?? false,
                usedHeterogeneousPipeline:
                    message['usedHeterogeneous'] as bool? ?? false,
              ),
            );
          }
        } else if (type == 'error') {
          cleanupPorts();
          if (!completer.isCompleted) {
            completer.completeError(
              StateError(message['message'] as String? ?? '流式视频处理失败'),
            );
          }
        }
      }
    });

    try {
      await Isolate.spawn(
        _videoStreamWorkerEntry,
        <String, dynamic>{
          'replyPort': msgPort.sendPort,
          'libPath': libPath,
          'absSrc': absSrc,
          'tmpOut': stage.file.path,
          'decW': decW,
          'decH': decH,
          'outW': outW,
          'outH': outH,
          'targetScale': targetScale,
          'timeline': OutputTimeline(source, target),
          'compatibilityMode': compatibilityMode,
          'transcodeAudio': transcodeAudio,
          'srcFps': source,
          'estimatedSourceFrames': estimatedSourceFrames,
          'gpuIndex': gpuIndex,
          'tileSize': tileSize,
          'upscaleParamPath': upscaleParamPath,
          'upscaleBinPath': upscaleBinPath,
          'nativeModelScale': nativeModelScale,
          'preScale': demoireBeforeDecoderFilter,
          'sourceW': srcWidth,
          'sourceH': srcHeight,
          'preParam': demoireParamPath,
          'preBin': demoireBinPath,
          'preStrength': demoireStrength,
          'demoireParamPath': demoireBeforeDecoderFilter ? null : demoireParamPath,
          'demoireBinPath': demoireBeforeDecoderFilter ? null : demoireBinPath,
          'demoireStrength': demoireBeforeDecoderFilter ? 0.0 : demoireStrength,
          'enableHeterogeneousPipeline': enableHeterogeneousPipeline,
          'rifeParamPath': rifeParamPath,
          'rifeBinPath': rifeBinPath,
          'rifeUhdMode': rifeUhdMode,
          'rifeEnsemble': rifeEnsemble,
          'temporalStabilize': temporalStabilize,
          'temporalStabilizeStrength': temporalStabilizeStrength,
          'colorMatrix': colorMatrix,
          'output10Bit': output10Bit,
          'outputColorSpace': outputColorSpace,
          'outputColorPrimaries': outputColorPrimaries,
          'outputColorTransfer': outputColorTransfer,
          'decoderHwInitArgs': decoderHwInitArgs,
          'decoderHwDecodeArgs': decoderHwDecodeArgs,
          'decoderFilterGraph': decoderFilterGraph,
          'decoderWorkingDir': decoderWorkingDir,
          'encoderHwInitArgs': encoderHwInitArgs,
          'encoderFilterGraph': encoderFilterGraph,
          'encoderWorkingDir': encoderWorkingDir,
          'stageDescription': stageDescription,
          'engineTag': engineTag,
          'codecArgs': codecArgs,
          'keepAudio': keepAudio,
          'denoiseStrength': denoiseStrength,
          'tuning': tuning,
          'sharpenStrength': sharpenStrength,
          'deblockEnabled': deblockEnabled,
          'antiAliasEnabled': antiAliasEnabled,
          'dedupModeIndex': dedupModeIndex,
          'sceneChangeThreshold': sceneChangeThreshold,
          'segmentStartSec': segmentStartSec,
          'segmentFrameLimit': segmentFrameLimit,
        },
        onError: errPort.sendPort,
        onExit: exitPort.sendPort,
        errorsAreFatal: true,
      );
      final result = await completer.future;
      stage.commit(isCancelled: isCancelled);
      return result;
    } finally {
      cleanupPorts();
      await stage.dispose();
    }
  }
}

class VideoStreamAiResult {
  const VideoStreamAiResult({
    required this.outputPath,
    required this.sourceFramesProcessed,
    required this.outputFramesWritten,
    required this.interpolatedFrames,
    required this.sceneCutsDetected,
    required this.elapsedMs,
    required this.usedVulkanUpscaler,
    required this.usedRife,
    this.usedDemoire = false,
    this.usedHeterogeneousPipeline = false,
  });

  final String outputPath;
  final int sourceFramesProcessed;
  final int outputFramesWritten;
  final int interpolatedFrames;
  final int sceneCutsDetected;
  final int elapsedMs;
  final bool usedVulkanUpscaler;
  final bool usedRife;
  final bool usedDemoire;
  final bool usedHeterogeneousPipeline;
}

({double meanL1, int maxLocalDelta}) _sampleFrameMotionStats(
  Uint8List a,
  Uint8List b,
  int totalBytes,
) {
  // Coprime 17-pixel stride (51 bytes) staggers columns across 1280/1920/3840 rows
  // so narrow vertical lines/subtitles/cursors cannot align with sampling blind spots.
  const stride = 51;
  int sum = 0;
  int count = 0;
  int maxLocal = 0;
  for (int i = 0; i + 2 < totalBytes; i += stride) {
    final dr = (a[i] - b[i]).abs();
    final dg = (a[i + 1] - b[i + 1]).abs();
    final db = (a[i + 2] - b[i + 2]).abs();
    final pxMax = dr > dg ? (dr > db ? dr : db) : (dg > db ? dg : db);
    if (pxMax > maxLocal) maxLocal = pxMax;
    sum += dr + dg + db;
    count += 3;
  }
  return (
    meanL1: count > 0 ? sum / count : 0.0,
    maxLocalDelta: maxLocal,
  );
}

/// True sliding-window real-time FPS meter (2.5s rolling window + steady-state average
/// anchored at the first completed frame so cold model loading never drags down FPS,
/// and long videos never suffer cumulative-average inertia freeze!).
class _RealtimeFpsMeter {
  static const int windowMs = 2500;
  final _samples = Queue<({int ms, int frames})>();
  int? _firstFrameMs;
  int _firstFrameCount = 0;
  int _lastFrameMs = 0;
  int _lastFrameCount = 0;
  double _emaInstantFps = 0.0;

  ({double instantFps, double avgFps}) record(int nowMs, int totalFrames) {
    if (totalFrames <= 0) return (instantFps: 0.0, avgFps: 0.0);
    if (_firstFrameMs == null) {
      _firstFrameMs = nowMs;
      _firstFrameCount = totalFrames;
      _lastFrameMs = nowMs;
      _lastFrameCount = totalFrames;
      _samples.addLast((ms: nowMs, frames: totalFrames));
      return (instantFps: 0.0, avgFps: 0.0);
    }
    _lastFrameMs = nowMs;
    _lastFrameCount = totalFrames;
    _samples.addLast((ms: nowMs, frames: totalFrames));
    while (_samples.length > 2 && (nowMs - _samples.first.ms) > windowMs) {
      _samples.removeFirst();
    }
    final oldest = _samples.first;
    final dtWinSec = (nowMs - oldest.ms) / 1000.0;
    final dFrames = totalFrames - oldest.frames;
    double rawWinFps = 0.0;
    if (dtWinSec >= 0.12 && dFrames > 0) {
      rawWinFps = dFrames / dtWinSec;
    } else if (nowMs > _firstFrameMs!) {
      rawWinFps = (totalFrames - _firstFrameCount) /
          ((nowMs - _firstFrameMs!) / 1000.0);
    }
    if (rawWinFps > 0.0) {
      _emaInstantFps = _emaInstantFps <= 0.0
          ? rawWinFps
          : (_emaInstantFps * 0.55 + rawWinFps * 0.45);
    }
    final steadySec = (nowMs - _firstFrameMs!) / 1000.0;
    final avgFps = steadySec >= 0.15
        ? ((totalFrames - _firstFrameCount) / steadySec)
        : _emaInstantFps;
    return (
      instantFps: _emaInstantFps > 0.0 ? _emaInstantFps : avgFps,
      avgFps: avgFps > 0.0 ? avgFps : _emaInstantFps,
    );
  }

  /// Smoothly reflects real-time stalls when heavy frames or encoder flush take >1.5s.
  ({double instantFps, double avgFps}) sampleAt(int nowMs) {
    if (_firstFrameMs == null || _lastFrameCount <= 0) {
      return (instantFps: 0.0, avgFps: 0.0);
    }
    final steadySec = (nowMs - _firstFrameMs!) / 1000.0;
    final avgFps = steadySec >= 0.15
        ? ((_lastFrameCount - _firstFrameCount) / steadySec)
        : _emaInstantFps;
    final idleMs = nowMs - _lastFrameMs;
    if (idleMs <= 1200) {
      return (
        instantFps: _emaInstantFps > 0.0 ? _emaInstantFps : avgFps,
        avgFps: avgFps,
      );
    }
    // Effective rate across the current stall window so user sees real throughput drop
    final oldest = _samples.isNotEmpty ? _samples.first : (ms: _firstFrameMs!, frames: _firstFrameCount);
    final dtSec = (nowMs - oldest.ms) / 1000.0;
    final dFrames = _lastFrameCount - oldest.frames;
    final decayed = dtSec > 0.2 ? (dFrames / dtSec) : 0.0;
    return (
      instantFps: decayed < _emaInstantFps ? decayed : _emaInstantFps,
      avgFps: avgFps,
    );
  }
}

const _encodeTimeout = Duration(seconds: 30);

Future<(int, int)> _finishVideoProcesses(
  Process decoder,
  Process encoder,
  List<Future<void>> drains,
) async {
  await encoder.stdin.flush().timeout(_encodeTimeout);
  await encoder.stdin.close().timeout(_encodeTimeout);
  final codes = await Future.wait([decoder.exitCode, encoder.exitCode])
      .timeout(_encodeTimeout);
  await Future.wait(drains).timeout(_encodeTimeout);
  return (codes[0], codes[1]);
}

Future<void> _abortVideoProcesses(Process? decoder, Process? encoder) async {
  // A blocked pipe cannot reliably close until its reader is dead.
  encoder?.kill(ProcessSignal.sigkill);
  decoder?.kill(ProcessSignal.sigkill);
  await Future.wait<void>([
    if (encoder != null) ...[
      Future<void>.sync(() async {
        await encoder.stdin.close();
      }),
      encoder.exitCode.then<void>((_) {}),
    ],
    if (decoder != null) decoder.exitCode.then<void>((_) {}),
  ]).timeout(const Duration(seconds: 1)).then<void>((_) {}, onError: (_) {});
}

// When FFmpeg performs SR, feed it cleaned source-size RGB frames. Its stdout
// still has the exact scaled dimensions expected by both RIFE pipelines.
class _PreScaleFeed {
  _PreScaleFeed(this.cfg);

  final Map<String, dynamic> cfg;
  Process? _source;
  Future<void>? _done;
  bool _stopped = false;

  bool get enabled => cfg['preScale'] == true;
  int get width => cfg['sourceW'] as int;
  int get height => cfg['sourceH'] as int;
  double? get segmentStartSec => (cfg['segmentStartSec'] as num?)?.toDouble();
  int? get segmentFrameLimit => (cfg['segmentFrameLimit'] as num?)?.toInt();

  List<String> inputArgs(String path) => enabled
      ? [
          '-f', 'rawvideo', '-pix_fmt', 'rgb24',
          '-s', '${width}x$height', '-r', cfg['srcFps'].toString(),
          '-i', 'pipe:0',
        ]
      : [
          if (segmentStartSec != null && segmentStartSec! > 0.0005)
            ...['-ss', segmentStartSec!.toStringAsFixed(6)],
          '-i', path,
        ];

  void start(Process filter) {
    if (!enabled || _stopped) {
      return;
    }
    filter.stdin.done.ignore();
    _done = _pump(filter).catchError((Object error) {
      filter.kill(ProcessSignal.sigkill);
      throw error;
    });
    _done!.ignore(); // Awaited after the filter has emitted its last frame.
    unawaited(filter.exitCode.then<void>((_) => stop()));
  }

  void stop() {
    _stopped = true;
    _source?.kill(ProcessSignal.sigkill);
  }

  Future<void> finish() async {
    await _done?.timeout(_encodeTimeout);
  }

  Future<void> dispose() async {
    stop();
    await _done?.timeout(const Duration(seconds: 1)).catchError((_) {});
  }

  Future<void> _pump(Process filter) async {
    final lib = ffi.DynamicLibrary.open(cfg['libPath'] as String);
    final create = lib.lookupFunction<_CreateEngineNative, _CreateEngineDart>(
      'lumina_engine_create',
    );
    final destroy = lib.lookupFunction<_DestroyEngineNative, _DestroyEngineDart>(
      'lumina_engine_destroy',
    );
    final load = lib.lookupFunction<_LoadDemoireNative, _LoadDemoireDart>(
      'lumina_load_demoire',
    );
    final process = lib.lookupFunction<_UpscaleFrameNative, _UpscaleFrameDart>(
      'lumina_upscale_frame_v2',
    );
    final arena = Arena();
    final engine = create(cfg['gpuIndex'] as int, cfg['tileSize'] as int, 1);
    if (engine == ffi.nullptr) {
      throw StateError('初始化视频预处理引擎失败');
    }
    try {
      final param = cfg['preParam'] as String?;
      final bin = cfg['preBin'] as String?;
      if (param != null && bin != null) {
        final rc = load(engine, param.toNativeUtf8(allocator: arena),
            bin.toNativeUtf8(allocator: arena));
        if (rc != 0) {
          throw StateError('加载视频去摩尔纹模型失败 ($rc)');
        }
      }
      final params = arena<_LuminaPostParamsStruct>();
      params.ref
        ..denoiseStrength = 0
        ..sharpenStrength = 0
        ..deblockEnabled = 0
        ..antiAliasEnabled = 0
        ..demoireStrength = cfg['preStrength'] as double;
      final bytes = width * height * 3;
      final input = arena<ffi.Uint8>(bytes);
      final output = arena<ffi.Uint8>(bytes);
      final frame = input.asTypedList(bytes);
      final transfer = Uint8List(bytes);
      final source = await Process.start(InstalledRuntime.ffmpeg, [
        '-nostdin', '-v', 'error',
        if (segmentStartSec != null && segmentStartSec! > 0.0005)
          ...['-ss', segmentStartSec!.toStringAsFixed(6)],
        '-i', cfg['absSrc'] as String,
        '-vf', 'scale=$width:$height:flags=lanczos',
        if (segmentFrameLimit != null && segmentFrameLimit! > 0)
          ...['-frames:v', '${segmentFrameLimit!}'],
        '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-',
      ]);
      _source = source;
      source.stderr.drain<void>().ignore();
      if (_stopped) {
        throw StateError('视频预处理已停止');
      }
      var fill = 0;
      await for (final chunk in source.stdout) {
        var offset = 0;
        while (offset < chunk.length) {
          if (_stopped) {
            throw StateError('视频预处理已停止');
          }
          final left = chunk.length - offset;
          final take = left < bytes - fill ? left : bytes - fill;
          frame.setRange(fill, fill + take, chunk, offset);
          offset += take;
          fill += take;
          if (fill == bytes) {
            final rc = process(engine, input, width, height, 3, 1, params,
                output, width, height);
            if (rc != 0) {
              throw StateError('原始帧去摩尔纹失败 ($rc)');
            }
            transfer.setAll(0, output.asTypedList(bytes));
            filter.stdin.add(transfer);
            await filter.stdin.flush().timeout(_encodeTimeout);
            fill = 0;
          }
        }
      }
      if (await source.exitCode.timeout(_encodeTimeout) != 0 || fill != 0) {
        throw StateError('原始视频帧解码失败或尾帧截断');
      }
      await filter.stdin.close().timeout(_encodeTimeout);
    } finally {
      destroy(engine);
      arena.releaseAll();
      final source = _source;
      if (source != null) {
        source.kill(ProcessSignal.sigkill);
        await source.exitCode
            .timeout(const Duration(seconds: 1), onTimeout: () => -1)
            .catchError((_) => -1);
      }
    }
  }
}


Future<void> _videoStreamWorkerEntry(Map<String, dynamic> cfg) async {
  final enableHetero = cfg['enableHeterogeneousPipeline'] as bool? ?? true;
  if (enableHetero) {
    await _videoStreamHeterogeneousEntry(cfg);
    return;
  }
  await _videoStreamSerialEntry(cfg);
}

void _nativeLibavWorkerEntry(Map<String, dynamic> cfg) {
  final replyPort = cfg['replyPort'] as SendPort;
  try {
    final libPath = cfg['libPath'] as String;
    final dylib = ffi.DynamicLibrary.open(libPath);
    final createEngine =
        dylib.lookupFunction<_CreateEngineNative, _CreateEngineDart>(
      'lumina_engine_create',
    );
    final destroyEngine =
        dylib.lookupFunction<_DestroyEngineNative, _DestroyEngineDart>(
      'lumina_engine_destroy',
    );
    final loadUpscaler =
        dylib.lookupFunction<_LoadUpscalerNative, _LoadUpscalerDart>(
      'lumina_load_upscaler',
    );
    final loadDemoire =
        dylib.lookupFunction<_LoadDemoireNative, _LoadDemoireDart>(
      'lumina_load_demoire',
    );
    final loadRife = dylib.lookupFunction<_LoadRifeNative, _LoadRifeDart>(
      'lumina_load_rife',
    );
    final lastError = dylib.lookupFunction<_LastErrorNative, _LastErrorDart>(
      'lumina_last_error',
    );
    final setLibavDir = dylib.lookupFunction<_LibavSetRuntimeDirNative,
        _LibavSetRuntimeDirDart>('lumina_libav_set_runtime_dir');
    final processVideo = dylib.lookupFunction<_LibavProcessVideoNative,
        _LibavProcessVideoDart>('lumina_libav_process_video');

    final engine = createEngine(
      cfg['gpuIndex'] as int,
      cfg['tileSize'] as int,
      1,
    );
    if (engine == ffi.nullptr) {
      replyPort.send({'type': 'error', 'message': '无法初始化原生 libav Vulkan 引擎'});
      return;
    }

    try {
      using<void>((Arena arena) {
        setLibavDir((cfg['libavDir'] as String).toNativeUtf8(allocator: arena));

        final dmParam = cfg['demoireParamPath'] as String?;
        final dmBin = cfg['demoireBinPath'] as String?;
        bool usedDemoire = false;
        if (dmParam != null && dmBin != null && dmParam.isNotEmpty && dmBin.isNotEmpty) {
          final rc = loadDemoire(
            engine,
            dmParam.toNativeUtf8(allocator: arena),
            dmBin.toNativeUtf8(allocator: arena),
          );
          if (rc != 0) {
            throw StateError('加载 1× 去摩尔纹模型失败 ($rc): ${lastError().toDartString()}');
          }
          usedDemoire = true;
        }

        final upParam = cfg['upscaleParamPath'] as String?;
        final upBin = cfg['upscaleBinPath'] as String?;
        final targetScale = cfg['targetScale'] as int;
        bool usedUpscaler = false;
        if (targetScale > 1 && upParam != null && upParam.isNotEmpty) {
          if (upParam.toLowerCase().endsWith('.onnx')) {
            final setOrtDir = dylib.lookupFunction<_OrtSetRuntimeDirNative,
                _OrtSetRuntimeDirDart>('lumina_ort_set_runtime_dir');
            final loadOrt = dylib.lookupFunction<_OrtLoadUpscalerNative,
                _OrtLoadUpscalerDart>('lumina_ort_load_upscaler');
            setOrtDir((cfg['ortDir'] as String).toNativeUtf8(allocator: arena));
            final rc = loadOrt(
              engine,
              upParam.toNativeUtf8(allocator: arena),
              cfg['nativeModelScale'] as int,
            );
            if (rc != 0) {
              throw StateError('加载 ONNX GPU 模型失败 ($rc): ${lastError().toDartString()}');
            }
          } else if (upBin != null && upBin.isNotEmpty) {
            final rc = loadUpscaler(
              engine,
              upParam.toNativeUtf8(allocator: arena),
              upBin.toNativeUtf8(allocator: arena),
              cfg['nativeModelScale'] as int,
            );
            if (rc != 0) {
              throw StateError('加载超分模型失败 ($rc): ${lastError().toDartString()}');
            }
          }
          usedUpscaler = true;
        }

        final rfParam = cfg['rifeParamPath'] as String?;
        final rfBin = cfg['rifeBinPath'] as String?;
        bool usedRife = false;
        if (rfParam != null && rfBin != null && rfParam.isNotEmpty && rfBin.isNotEmpty) {
          final rc = loadRife(
            engine,
            rfParam.toNativeUtf8(allocator: arena),
            rfBin.toNativeUtf8(allocator: arena),
            cfg['rifeUhdMode'] == true ? 1 : 0,
          );
          if (rc != 0) {
            throw StateError('加载 RIFE 模型失败 ($rc): ${lastError().toDartString()}');
          }
          if (dylib.providesSymbol('lumina_set_rife_ensemble')) {
            final setEns = dylib.lookupFunction<_SetRifeEnsembleNative,
                _SetRifeEnsembleDart>('lumina_set_rife_ensemble');
            setEns(engine, cfg['rifeEnsemble'] == true ? 1 : 0);
          }
          usedRife = true;
        }

        final jobPtr = arena<_LuminaLibavVideoJobStruct>();
        final resPtr = arena<_LuminaLibavVideoResultStruct>();
        final tuning = cfg['tuning'] as DetailTuning;
        jobPtr.ref
          ..srcPath = (cfg['absSrc'] as String).toNativeUtf8(allocator: arena)
          ..dstPath = (cfg['tmpOut'] as String).toNativeUtf8(allocator: arena)
          ..targetScale = targetScale
          ..srcFps = (cfg['srcFps'] as num).toDouble()
          ..targetFps = (cfg['targetOutputFps'] as num).toDouble()
          ..codecId = cfg['codecId'] as int
          ..crf = cfg['crf'] as int
          ..bitrateKbps = cfg['bitrateKbps'] as int
          ..colorMatrix = cfg['colorMatrix'] as int
          ..output10Bit = cfg['output10Bit'] == true ? 1 : 0
          ..compatibilityMode = cfg['compatibilityMode'] == true ? 1 : 0
          ..keepAudio = cfg['keepAudio'] == true ? 1 : 0
          ..preferHwDecode = cfg['preferHwDecode'] == true ? 1 : 0
          ..preferHwEncode = cfg['preferHwEncode'] == true ? 1 : 0
          ..useTemporalStab = cfg['temporalStabilize'] == true ? 1 : 0
          ..temporalStabStrength =
              (cfg['temporalStabilizeStrength'] as num).toDouble()
          ..dedupMode = cfg['dedupModeIndex'] as int
          ..sceneCutThreshold =
              (cfg['sceneChangeThreshold'] as num).toDouble()
          ..segmentStartSec = (cfg['segmentStartSec'] as num).toDouble()
          ..segmentFrameLimit = cfg['segmentFrameLimit'] as int;
        jobPtr.ref.postV2
          ..configure(tuning, video: true)
          ..denoiseStrength = (cfg['denoiseStrength'] as num).toDouble()
          ..sharpenStrength = (cfg['sharpenStrength'] as num).toDouble()
          ..deblockEnabled = cfg['deblockEnabled'] == true ? 1 : 0
          ..antiAliasEnabled = cfg['antiAliasEnabled'] == true ? 1 : 0
          ..demoireStrength = (cfg['demoireStrength'] as num).toDouble();

        final cancelPtr = ffi.Pointer<ffi.Int32>.fromAddress(cfg['cancelAddr'] as int);
        final progressCallable =
            ffi.NativeCallable<_LibavProgressCbNative>.isolateLocal(
          (double p, double fps, int srcFrames, int outFrames,
              ffi.Pointer<ffi.Void> _) {
            replyPort.send({
              'type': 'progress',
              'p': p,
              'fps': fps,
              'avgFps': fps,
              'srcFrames': srcFrames,
              'outFrames': outFrames,
            });
            return cancelPtr.value != 0 ? 1 : 0;
          },
          exceptionalReturn: 0,
        );
        try {
          final rc = processVideo(
            engine,
            jobPtr,
            cancelPtr,
            progressCallable.nativeFunction,
            ffi.nullptr,
            resPtr,
          );
          if (rc == -99 || cancelPtr.value != 0) {
            replyPort.send({'type': 'error', 'message': '任务已取消'});
            return;
          }
          if (rc != 0) {
            replyPort.send({
              'type': 'error',
              'message': '原生 libav 视频处理失败 ($rc): ${lastError().toDartString()}',
            });
            return;
          }

          String readC64(ffi.Array<ffi.Uint8> arr) {
            final b = <int>[];
            for (int i = 0; i < 64; i++) {
              final c = arr[i];
              if (c == 0) break;
              b.add(c);
            }
            return utf8.decode(b, allowMalformed: true);
          }

          final r = resPtr.ref;
          replyPort.send({
            'type': 'done',
            'srcFrames': r.srcFramesProcessed,
            'outFrames': r.outFramesWritten,
            'interpFrames': r.interpolatedFrames,
            'sceneCuts': r.sceneCutsDetected,
            'elapsedMs': r.elapsedMs,
            'usedUpscaler': usedUpscaler,
            'usedRife': usedRife,
            'usedDemoire': usedDemoire,
            'usedHwDecode': r.usedHwDecode,
            'usedHwEncode': r.usedHwEncode,
            'decoderName': readC64(r.decoderName),
            'encoderName': readC64(r.encoderName),
          });
        } finally {
          progressCallable.close();
        }
      });
    } finally {
      destroyEngine(engine);
    }
  } catch (e) {
    replyPort.send({'type': 'error', 'message': e.toString()});
  }
}

/// True CPU+GPU Heterogeneous 3-Stage Zero-Copy Ring-Buffer Video Pipeline:
/// - Stage A (OS CPU multi-threaded FFmpeg Decode): decodes directly into 3-slot C-heap `srcRing`
/// - Stage B (Dedicated Vulkan GPU Isolate): runs Pre-SR Demoiré + 1x Neural Demoiré +
///   ncnn Vulkan Upscaler + RIFE Optical Flow into 4-slot C-heap `encRing` (immediately releasing
///   `srcRing` slot before RIFE so CPU decodes next frame concurrently!)
/// - Stage C (Coordinator OpenMP CPU Post-Process + FFmpeg NVENC Hardware Encode):
///   runs 24-core OpenMP USM/Bilateral post-process and NVENC pipe streaming concurrently while
///   RTX 5060 computes subsequent frames!
Future<void> _videoStreamHeterogeneousEntry(Map<String, dynamic> cfg) async {
  final replyPort = cfg['replyPort'] as SendPort;
  final cancelRx = ReceivePort();
  replyPort.send(cancelRx.sendPort);

  final sw = Stopwatch()..start();
  bool cancelled = false;
  bool aborted = false;
  bool succeeded = false;
  final tmpOutPath = cfg['tmpOut'] as String;
  Object? pendingError;
  Map<String, dynamic>? pendingDonePayload;

  Process? decProc;
  Process? encProc;
  final feed = _PreScaleFeed(cfg);
  StreamSubscription<List<int>>? decSub;
  Isolate? gpuIsolate;
  SendPort? gpuCmdPort;

  final gpuMsgPort = ReceivePort();
  final gpuErrPort = ReceivePort();
  final gpuExitPort = ReceivePort();
  final gpuReadyCompleter = Completer<SendPort>();
  final gpuExitedCompleter = Completer<void>();
  final pipelineCompleter = Completer<Map<String, dynamic>>();
  // Prevent unhandled async zone errors if abortPipeline fires before awaiters attach
  unawaited(gpuReadyCompleter.future.then<void>((_) {}, onError: (_) {}));
  unawaited(pipelineCompleter.future.then<void>((_) {}, onError: (_) {}));

  final srcPtrs = <ffi.Pointer<ffi.Uint8>>[];
  final encPtrs = <ffi.Pointer<ffi.Uint8>>[];
  final nv12Ptrs = <ffi.Pointer<ffi.Uint8>>[];
  ffi.Pointer<ffi.Uint8> srcDemoireScratchPtr = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> postScratchPtr = ffi.nullptr;
  ffi.Pointer<_LuminaPostParamsStruct> coordPostPtr = ffi.nullptr;
  Future<void>? pendingWrite;
  Object? asyncWriteError;
  Timer? heartbeatTimer;

  void abortPipeline(Object error) {
    if (aborted) return;
    aborted = true;
    feed.stop();
    decProc?.kill(ProcessSignal.sigkill);
    encProc?.kill(ProcessSignal.sigkill);
    gpuCmdPort?.send({'type': 'cancel'});
    if (!gpuReadyCompleter.isCompleted) {
      gpuReadyCompleter.completeError(error);
    }
    if (!pipelineCompleter.isCompleted) {
      pipelineCompleter.completeError(error);
    }
  }

  cancelRx.listen((dynamic msg) {
    if (msg == 'cancel') {
      cancelled = true;
      abortPipeline(StateError('任务已取消'));
    }
  });

  try {
    final libPath = cfg['libPath'] as String;
    final absSrc = cfg['absSrc'] as String;
    final decW = cfg['decW'] as int;
    final decH = cfg['decH'] as int;
    final outW = cfg['outW'] as int;
    final outH = cfg['outH'] as int;
    final targetScale = cfg['targetScale'] as int;
    final timeline = cfg['timeline'] as OutputTimeline;
    final estFrames = cfg['estimatedSourceFrames'] as int;
    final decoderHwInitArgs = (cfg['decoderHwInitArgs'] as List).cast<String>();
    final decoderHwDecodeArgs =
        (cfg['decoderHwDecodeArgs'] as List?)?.cast<String>() ?? const <String>[];
    final decoderFilterGraph = cfg['decoderFilterGraph'] as String?;
    final decoderWorkingDir = cfg['decoderWorkingDir'] as String?;
    final encoderHwInitArgs =
        (cfg['encoderHwInitArgs'] as List?)?.cast<String>() ?? const <String>[];
    final encoderFilterGraph = cfg['encoderFilterGraph'] as String?;
    final encoderWorkingDir = cfg['encoderWorkingDir'] as String?;
    final stageDescription =
        (cfg['stageDescription'] as String?)?.trim() ?? '';
    final engineTag = (cfg['engineTag'] as String?)?.trim() ?? '';
    final codecArgs = (cfg['codecArgs'] as List).cast<String>();
    final keepAudio = cfg['keepAudio'] as bool;
    final denoiseStrength = cfg['denoiseStrength'] as double;
    final tuning = cfg['tuning'] as DetailTuning;
    final sharpenStrength = cfg['sharpenStrength'] as double;
    final deblockEnabled = cfg['deblockEnabled'] as bool;
    final antiAliasEnabled = cfg['antiAliasEnabled'] as bool;

    final fpsMeter = _RealtimeFpsMeter();
    double lastProgress = 0.01;
    int lastSrcFramesDone = 0;
    int effectiveTotalFrames = estFrames;
    String currentStage = '初始化 Vulkan 引擎与加载 AI 模型…';
    void emitTelemetry({
      required double p,
      required double instantFps,
      required double avgFps,
      required int srcFrames,
      required int outFrames,
      String? stage,
    }) {
      if (stage != null) currentStage = stage;
      lastProgress = p;
      lastSrcFramesDone = srcFrames;
      replyPort.send({
        'type': 'progress',
        'p': p,
        'fps': instantFps,
        'avgFps': avgFps,
        'stage': currentStage,
        'srcFrames': srcFrames,
        'totalFrames': effectiveTotalFrames,
        'outFrames': outFrames,
        'engineTag': engineTag,
      });
    }

    emitTelemetry(
      p: 0.01,
      instantFps: 0.0,
      avgFps: 0.0,
      srcFrames: 0,
      outFrames: 0,
      stage: '初始化 Vulkan 引擎与加载 AI 模型…',
    );

    final decFrameBytes = decW * decH * 3;
    final outFrameBytes = outW * outH * 3;
    final compatible = cfg['compatibilityMode'] as bool;
    final colorMatrix = (cfg['colorMatrix'] as int?) ?? 1;
    final req10Bit = cfg['output10Bit'] == true;
    final useNv12Pipe = !compatible && outW.isEven && outH.isEven;
    final use10BitPipe = useNv12Pipe && req10Bit;
    final yuvPixFmt = use10BitPipe ? 'p010le' : 'nv12';
    final pipeColorSpace = (cfg['outputColorSpace'] as String?) ??
        (colorMatrix == 2
            ? 'bt2020nc'
            : (colorMatrix == 1 ? 'bt709' : 'smpte170m'));
    final pipeColorPrimaries = cfg['outputColorPrimaries'] as String?;
    final pipeColorTransfer = cfg['outputColorTransfer'] as String?;
    final nv12FrameBytes = useNv12Pipe
        ? (use10BitPipe ? (outW * outH * 3) : ((outW * outH * 3) ~/ 2))
        : 0;
    const kSrcSlots = 4;
    final kEncSlots = timeline.interpolate ? 6 : 4;
    final coordDemoireStrength = cfg['demoireStrength'] as double? ?? 0.0;
    final hasCoordDemoire = coordDemoireStrength > 0.001;

    final hasPost = tuning.hasPost || denoiseStrength > 0.005 ||
        sharpenStrength > 0.005 ||
        deblockEnabled ||
        antiAliasEnabled;

    _DemoireFrameDart? coordDemoireFrame;
    Uint8List? srcDemoireScratchView;
    _PostprocessFrameDart? postprocessFrame;
    _PostprocessToYuvDart? postprocessToYuv;
    _PostprocessToNv12Dart? postprocessToNv12;
    Uint8List? postScratchView;
    _Rgb24ToYuvDart? rgb24ToYuv;
    _Rgb24ToNv12Dart? rgb24ToNv12;
    final nv12Views = <Uint8List>[];
    if (hasCoordDemoire || hasPost || useNv12Pipe) {
      final dylib = ffi.DynamicLibrary.open(libPath);
      if (hasCoordDemoire) {
        coordDemoireFrame =
            dylib.lookupFunction<_DemoireFrameNative, _DemoireFrameDart>(
          'lumina_demoire_frame',
        );
        srcDemoireScratchPtr = calloc<ffi.Uint8>(decFrameBytes);
        srcDemoireScratchView = srcDemoireScratchPtr.asTypedList(decFrameBytes);
      }
      if (hasPost) {
        postprocessFrame =
            dylib.lookupFunction<_PostprocessFrameNative, _PostprocessFrameDart>(
          'lumina_postprocess_frame_v2',
        );
        if (useNv12Pipe && dylib.providesSymbol('lumina_postprocess_to_yuv_v2')) {
          postprocessToYuv = dylib.lookupFunction<_PostprocessToYuvNative,
              _PostprocessToYuvDart>('lumina_postprocess_to_yuv_v2');
        } else if (useNv12Pipe &&
            !use10BitPipe &&
            dylib.providesSymbol('lumina_postprocess_to_nv12_v2')) {
          postprocessToNv12 = dylib.lookupFunction<_PostprocessToNv12Native,
              _PostprocessToNv12Dart>('lumina_postprocess_to_nv12_v2');
        }
        if (postprocessToYuv == null && postprocessToNv12 == null) {
          postScratchPtr = calloc<ffi.Uint8>(outFrameBytes);
          postScratchView = postScratchPtr.asTypedList(outFrameBytes);
        }
        coordPostPtr = calloc<_LuminaPostParamsStruct>();
        coordPostPtr.ref
          ..configure(tuning)
          ..denoiseStrength = denoiseStrength
          ..sharpenStrength = sharpenStrength
          ..deblockEnabled = deblockEnabled ? 1 : 0
          ..antiAliasEnabled = antiAliasEnabled ? 1 : 0
          ..demoireStrength = 0.0; // Pre-SR demoiré already ran before upscaling
      }
      if (useNv12Pipe) {
        if (dylib.providesSymbol('lumina_rgb24_to_yuv')) {
          rgb24ToYuv =
              dylib.lookupFunction<_Rgb24ToYuvNative, _Rgb24ToYuvDart>(
            'lumina_rgb24_to_yuv',
          );
        }
        rgb24ToNv12 =
            dylib.lookupFunction<_Rgb24ToNv12Native, _Rgb24ToNv12Dart>(
          'lumina_rgb24_to_nv12',
        );
        for (int i = 0; i < 2; i++) {
          final p = calloc<ffi.Uint8>(nv12FrameBytes);
          nv12Ptrs.add(p);
          nv12Views.add(p.asTypedList(nv12FrameBytes));
        }
      }
    }

    final srcViews = <Uint8List>[];
    for (int i = 0; i < kSrcSlots; i++) {
      final p = calloc<ffi.Uint8>(decFrameBytes);
      srcPtrs.add(p);
      srcViews.add(p.asTypedList(decFrameBytes));
    }
    final encViews = <Uint8List>[];
    for (int i = 0; i < kEncSlots; i++) {
      final p = calloc<ffi.Uint8>(outFrameBytes);
      encPtrs.add(p);
      encViews.add(p.asTypedList(outFrameBytes));
    }

    // Ring-buffer state machines
    final freeSrcSlots = Queue<int>.from(List<int>.generate(kSrcSlots, (i) => i));
    final rawChunks = Queue<Uint8List>();
    int rawChunkOffset = 0;
    int curSrcSlot = -1;
    int curFill = 0;
    int decFramesSent = 0;
    int trailingBytes = 0;
    bool decEof = false;
    bool eofSentToGpu = false;

    final readyEncSlots = Queue<Map<String, dynamic>>();
    bool encPumping = false;
    bool gpuDoneReceived = false;
    Map<String, dynamic>? gpuSummary;
    int outFramesWritten = 0;
    int nv12Ping = 0;

    Future<void> drainPendingPipeWrite() async {
      final w = pendingWrite;
      if (w == null) return;
      await w.timeout(
        _encodeTimeout,
        onTimeout: () => throw StateError('FFmpeg 编码写入超时（30s 无进展）'),
      );
      pendingWrite = null;
      if (asyncWriteError != null) {
        final err = asyncWriteError!;
        asyncWriteError = null;
        throw err;
      }
    }

    void drainRawChunks() {
      if (aborted || cancelled) return;
      while (rawChunks.isNotEmpty) {
        if (curSrcSlot == -1) {
          if (freeSrcSlots.isEmpty) {
            final sub = decSub;
            if (sub != null && !sub.isPaused) {
              sub.pause();
            }
            return;
          }
          curSrcSlot = freeSrcSlots.removeFirst();
          curFill = 0;
        }
        final head = rawChunks.first;
        final avail = head.length - rawChunkOffset;
        final need = decFrameBytes - curFill;
        final take = avail < need ? avail : need;
        srcViews[curSrcSlot].setRange(
          curFill,
          curFill + take,
          head,
          rawChunkOffset,
        );
        curFill += take;
        rawChunkOffset += take;
        if (rawChunkOffset >= head.length) {
          rawChunks.removeFirst();
          rawChunkOffset = 0;
        }
        if (curFill == decFrameBytes) {
          final filledSlot = curSrcSlot;
          curSrcSlot = -1;
          curFill = 0;
          // Offload CPU 24-core OpenMP pre-SR demoiré onto Coordinator thread so GPU
          // Isolate runs pure Vulkan inference concurrently with next-frame demoiré!
          if (hasCoordDemoire &&
              coordDemoireFrame != null &&
              srcDemoireScratchView != null) {
            final rc = coordDemoireFrame(
              srcPtrs[filledSlot],
              decW,
              decH,
              3,
              coordDemoireStrength,
              srcDemoireScratchPtr,
            );
            if (rc != 0) {
              abortPipeline(StateError('异构 CPU 预去摩尔纹失败 ($rc)'));
              return;
            }
            srcViews[filledSlot].setAll(0, srcDemoireScratchView);
          }
          decFramesSent++;
          gpuCmdPort?.send({'type': 'frame', 'slot': filledSlot});
        }
      }

      if (decEof && !eofSentToGpu && rawChunks.isEmpty) {
        trailingBytes = curFill;
        if (decFramesSent > 0) {
          effectiveTotalFrames = decFramesSent;
        }
        eofSentToGpu = true;
        gpuCmdPort?.send({'type': 'eof'});
      }
      final sub = decSub;
      if (!decEof &&
          rawChunks.isEmpty &&
          freeSrcSlots.isNotEmpty &&
          sub != null &&
          sub.isPaused) {
        sub.resume();
      }
    }

    Future<void> pumpEncodeQueue() async {
      if (encPumping) return;
      encPumping = true;
      try {
        while (readyEncSlots.isNotEmpty && !aborted && !cancelled) {
          final item = readyEncSlots.removeFirst();
          final slot = item['slot'] as int;
          final srcFramesDone = item['srcFrames'] as int;

          final enc = encProc!;
          if (useNv12Pipe &&
              hasPost &&
              (postprocessToYuv != null || postprocessToNv12 != null)) {
            // Fused single-submit Vulkan GPU postprocess + BT.601/709/2020 NV12/P010LE:
            // eliminates intermediate 4K host buffer & second PCIe round-trip!
            final ping = nv12Ping;
            final rc = postprocessToYuv != null
                ? postprocessToYuv(
                    encPtrs[slot],
                    outW,
                    outH,
                    coordPostPtr,
                    colorMatrix,
                    use10BitPipe ? 1 : 0,
                    nv12Ptrs[ping],
                  )
                : postprocessToNv12!(
                    encPtrs[slot],
                    outW,
                    outH,
                    coordPostPtr,
                    nv12Ptrs[ping],
                  );
            if (rc != 0) {
              throw StateError('Vulkan 后处理+YUV 融合失败 ($rc)');
            }
            gpuCmdPort?.send({'type': 'encFree', 'slot': slot});

            await drainPendingPipeWrite();
            if (aborted || cancelled) break;
            enc.stdin.add(nv12Views[ping]);
            pendingWrite = enc.stdin.flush().then<void>(
              (_) {},
              onError: (Object err) {
                asyncWriteError ??= err;
              },
            );
            nv12Ping = ping ^ 1;
            outFramesWritten++;
          } else {
            ffi.Pointer<ffi.Uint8> rgbPtr = encPtrs[slot];
            if (hasPost && postprocessFrame != null && postScratchView != null) {
              final rc = postprocessFrame(
                encPtrs[slot],
                outW,
                outH,
                3,
                coordPostPtr,
                postScratchPtr,
              );
              if (rc != 0) {
                throw StateError('异构 CPU 后处理失败 ($rc)');
              }
              rgbPtr = postScratchPtr;
            }

            if (useNv12Pipe && (rgb24ToYuv != null || rgb24ToNv12 != null)) {
              // Double-buffered NV12/P010LE pipe:
              // 1) Convert into the inactive ping-pong YUV buffer while previous write runs
              // 2) Immediately release `encRing[slot]` back to GPU Isolate BEFORE pipe wait!
              // 3) Drain previous write, submit current YUV buffer async, flip ping-pong!
              final ping = nv12Ping;
              final rc = rgb24ToYuv != null
                  ? rgb24ToYuv(
                      rgbPtr,
                      outW,
                      outH,
                      colorMatrix,
                      use10BitPipe ? 1 : 0,
                      nv12Ptrs[ping],
                    )
                  : rgb24ToNv12!(rgbPtr, outW, outH, nv12Ptrs[ping]);
              if (rc != 0) {
                throw StateError('RGB24->YUV 色彩转换失败 ($rc)');
              }
              gpuCmdPort?.send({'type': 'encFree', 'slot': slot});

              await drainPendingPipeWrite();
              if (aborted || cancelled) break;
              enc.stdin.add(nv12Views[ping]);
              pendingWrite = enc.stdin.flush().then<void>(
                (_) {},
                onError: (Object err) {
                  asyncWriteError ??= err;
                },
              );
              nv12Ping = ping ^ 1;
              outFramesWritten++;
            } else {
              final payloadToWrite =
                  hasPost && postScratchView != null ? postScratchView : encViews[slot];
              enc.stdin.add(payloadToWrite);
              final write = enc.stdin.flush();
              pendingWrite = write;
              await write.timeout(
                _encodeTimeout,
                onTimeout: () => throw StateError('FFmpeg 编码写入超时（30s 无进展）'),
              );
              pendingWrite = null;
              outFramesWritten++;
              gpuCmdPort?.send({'type': 'encFree', 'slot': slot});
            }
          }

          final fpsStats = fpsMeter.record(
            sw.elapsedMilliseconds,
            outFramesWritten,
          );
          if (srcFramesDone > effectiveTotalFrames) {
            effectiveTotalFrames = srcFramesDone;
          }
          final p = effectiveTotalFrames > 0
              ? (0.01 + 0.975 * (srcFramesDone / effectiveTotalFrames))
                  .clamp(0.01, 0.985)
              : (0.05 + 0.90 * (1.0 - 1.0 / (1.0 + srcFramesDone * 0.05)));
          emitTelemetry(
            p: p,
            instantFps: fpsStats.instantFps,
            avgFps: fpsStats.avgFps,
            srcFrames: srcFramesDone,
            outFrames: outFramesWritten,
            stage: stageDescription.isNotEmpty
                ? stageDescription
                : 'Vulkan GPU 推理与硬件编码',
          );
        }

        if (!aborted &&
            !cancelled &&
            gpuDoneReceived &&
            readyEncSlots.isEmpty &&
            !pipelineCompleter.isCompleted) {
          final s = fpsMeter.sampleAt(sw.elapsedMilliseconds);
          emitTelemetry(
            p: 0.988,
            instantFps: s.instantFps,
            avgFps: s.avgFps,
            srcFrames: lastSrcFramesDone,
            outFrames: outFramesWritten,
            stage: '冲刷 NVENC 编码缓冲与封装音视频流…',
          );
          await drainPendingPipeWrite();
          if (!aborted && !cancelled && !pipelineCompleter.isCompleted) {
            pipelineCompleter.complete(gpuSummary ?? const <String, dynamic>{});
          }
        }
      } catch (e) {
        abortPipeline(e);
      } finally {
        encPumping = false;
      }
    }

    gpuErrPort.listen((dynamic err) {
      abortPipeline(StateError('GPU 推理 Isolate 异常：$err'));
    });

    gpuExitPort.listen((_) {
      gpuExitPort.close();
      if (!gpuExitedCompleter.isCompleted) gpuExitedCompleter.complete();
      if (!gpuDoneReceived && !pipelineCompleter.isCompleted) {
        abortPipeline(StateError('GPU 推理 Isolate 意外退出'));
      }
    });

    gpuMsgPort.listen((dynamic msg) {
      if (msg is SendPort) {
        gpuCmdPort = msg;
        if (!gpuReadyCompleter.isCompleted) gpuReadyCompleter.complete(msg);
      } else if (msg is Map<String, dynamic>) {
        final type = msg['type'] as String?;
        if (type == 'srcFree') {
          final s = msg['slot'] as int;
          freeSrcSlots.addLast(s);
          drainRawChunks();
        } else if (type == 'outReady') {
          readyEncSlots.addLast(msg);
          unawaited(pumpEncodeQueue());
        } else if (type == 'gpuDone') {
          gpuDoneReceived = true;
          gpuSummary = msg;
          unawaited(pumpEncodeQueue());
        } else if (type == 'gpuError') {
          abortPipeline(
            StateError(msg['message'] as String? ?? 'GPU 视频管线推理失败'),
          );
        }
      }
    });

    gpuIsolate = await Isolate.spawn(
      _gpuVideoInferIsolateEntry,
      <String, dynamic>{
        'coordPort': gpuMsgPort.sendPort,
        'libPath': libPath,
        'srcAddrs': srcPtrs.map((p) => p.address).toList(),
        'encAddrs': encPtrs.map((p) => p.address).toList(),
        'decW': decW,
        'decH': decH,
        'outW': outW,
        'outH': outH,
        'targetScale': targetScale,
        'timeline': timeline,
        'gpuIndex': cfg['gpuIndex'],
        'tileSize': cfg['tileSize'],
        'upscaleParamPath': cfg['upscaleParamPath'],
        'upscaleBinPath': cfg['upscaleBinPath'],
        'nativeModelScale': cfg['nativeModelScale'],
        'demoireParamPath': cfg['demoireParamPath'],
        'demoireBinPath': cfg['demoireBinPath'],
        // Zero-weight CPU demoiré already ran on Coordinator thread concurrently with GPU!
        'tuning': tuning,
        'demoireStrength': 0.0,
        'rifeParamPath': cfg['rifeParamPath'],
        'rifeBinPath': cfg['rifeBinPath'],
        'rifeUhdMode': cfg['rifeUhdMode'],
        'rifeEnsemble': cfg['rifeEnsemble'] == true,
        'temporalStabilize': cfg['temporalStabilize'] == true,
        'temporalStabilizeStrength': cfg['temporalStabilizeStrength'] ?? 0.38,
        'dedupModeIndex': cfg['dedupModeIndex'],
        'sceneChangeThreshold': cfg['sceneChangeThreshold'],
      },
      onError: gpuErrPort.sendPort,
      onExit: gpuExitPort.sendPort,
      errorsAreFatal: true,
    );

    await gpuReadyCompleter.future;
    if (cancelled || aborted) throw StateError('任务已取消');

    emitTelemetry(
      p: 0.015,
      instantFps: 0.0,
      avgFps: 0.0,
      srcFrames: 0,
      outFrames: 0,
      stage: decoderHwDecodeArgs.isNotEmpty
          ? '启动 NVDEC 硬件解码与编码管线…'
          : '启动 FFmpeg 解码与硬件编码管线…',
    );

    final outFps = timeline.pipeRate.toString();
    final decInMatrix = colorMatrix == 2
        ? ':in_color_matrix=bt2020'
        : (colorMatrix == 1 ? ':in_color_matrix=bt709' : '');
    final decVf = decoderFilterGraph ?? 'scale=$decW:$decH:flags=lanczos$decInMatrix';
    final segFrameLimit = (cfg['segmentFrameLimit'] as num?)?.toInt();

    decProc = await Process.start(
      InstalledRuntime.ffmpeg,
      [
        '-v', 'error',
        '-nostdin',
        '-threads', '0',
        ...decoderHwInitArgs,
        if (!feed.enabled) ...decoderHwDecodeArgs,
        ...feed.inputArgs(absSrc),
        '-vf', decVf,
        if (!feed.enabled && segFrameLimit != null && segFrameLimit > 0)
          ...['-frames:v', '$segFrameLimit'],
        '-f', 'rawvideo',
        '-pix_fmt', 'rgb24',
        '-',
      ],
      workingDirectory: decoderWorkingDir,
    );
    final decErrBuf = StringBuffer();
    final decErrFuture = decProc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((c) {
      if (decErrBuf.length < 2048) decErrBuf.write(c);
    }).asFuture<void>();

    if (aborted || cancelled) throw StateError('任务已取消');
    encProc = await Process.start(
      InstalledRuntime.ffmpeg,
      [
        '-n',
        '-v', 'error',
        ...encoderHwInitArgs,
        '-f', 'rawvideo',
        '-pix_fmt', useNv12Pipe ? yuvPixFmt : 'rgb24',
        if (useNv12Pipe) ...['-color_range', 'tv', '-colorspace', pipeColorSpace],
        '-s', '${outW}x$outH',
        '-r', outFps,
        '-i', 'pipe:0',
        if (keepAudio) ...[
          if (feed.segmentStartSec != null && feed.segmentStartSec! > 0.0005)
            ...['-ss', feed.segmentStartSec!.toStringAsFixed(6)],
          '-i', absSrc,
          '-map', '0:v:0',
          '-map', '1:a?',
          if (segFrameLimit != null && segFrameLimit > 0) '-shortest',
        ],
        ...timeline.filters(encoderFilterGraph),
        if (useNv12Pipe && encoderFilterGraph == null)
          ...['-color_range', 'tv', '-colorspace', pipeColorSpace],
        ...videoOutputArgs(
          codecArgs,
          compatible: compatible,
          audio: keepAudio,
          transcodeAudio: cfg['transcodeAudio'] == true,
          tenBit: use10BitPipe,
          colorSpace: useNv12Pipe ? pipeColorSpace : null,
          colorPrimaries: useNv12Pipe ? pipeColorPrimaries : null,
          colorTransfer: useNv12Pipe ? pipeColorTransfer : null,
        ),
        tmpOutPath,
      ],
      workingDirectory: encoderWorkingDir,
    );
    unawaited(encProc.stdin.done.catchError((_) {}));
    final encErrBuf = StringBuffer();
    final encOutDrain = encProc.stdout.drain<void>();
    final encErrFuture = encProc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((c) {
      if (encErrBuf.length < 2048) encErrBuf.write(c);
    }).asFuture<void>();

    if (aborted || cancelled) throw StateError('任务已取消');
    feed.start(decProc);
    heartbeatTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (aborted || cancelled) return;
      final s = fpsMeter.sampleAt(sw.elapsedMilliseconds);
      emitTelemetry(
        p: lastProgress,
        instantFps: s.instantFps,
        avgFps: s.avgFps,
        srcFrames: lastSrcFramesDone,
        outFrames: outFramesWritten,
      );
    });
    decSub = decProc.stdout.listen(
      (List<int> chunk) {
        if (aborted || cancelled) return;
        rawChunks.addLast(
          chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
        );
        drainRawChunks();
      },
      onDone: () {
        decEof = true;
        drainRawChunks();
      },
      onError: (Object err) {
        abortPipeline(StateError('FFmpeg 解码流读取异常：$err'));
      },
      cancelOnError: true,
    );

    final summary = await pipelineCompleter.future;
    heartbeatTimer.cancel();
    if (cancelled || aborted) throw StateError('任务已取消');

    final finalStats = fpsMeter.sampleAt(sw.elapsedMilliseconds);
    emitTelemetry(
      p: 0.992,
      instantFps: finalStats.instantFps,
      avgFps: finalStats.avgFps,
      srcFrames: lastSrcFramesDone,
      outFrames: outFramesWritten,
      stage: '封装成品文件并写入索引…',
    );

    await feed.finish();
    final (decRc, encRc) = await _finishVideoProcesses(
      decProc, encProc, [decErrFuture, encOutDrain, encErrFuture],
    );
    await gpuExitedCompleter.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () {},
    );

    if (decRc != 0 || decFramesSent == 0 || trailingBytes != 0) {
      throw StateError(
        'FFmpeg 解码视频流异常或截断 (exit=$decRc, frames=$decFramesSent, tail=$trailingBytes B): $decErrBuf',
      );
    }
    if (encRc != 0) {
      throw StateError('FFmpeg 编码视频流失败 ($encRc): $encErrBuf');
    }
    final tmpFile = File(tmpOutPath);
    if (!await tmpFile.exists() || await tmpFile.length() == 0) {
      throw StateError('视频成品文件为空');
    }

    sw.stop();
    succeeded = true;
    pendingDonePayload = {
      'type': 'done',
      'srcFrames': (summary['srcFrames'] as num?)?.toInt() ?? decFramesSent,
      'outFrames': outFramesWritten,
      'interpFrames': (summary['interpFrames'] as num?)?.toInt() ?? 0,
      'sceneCuts': (summary['sceneCuts'] as num?)?.toInt() ?? 0,
      'elapsedMs': sw.elapsedMilliseconds,
      'usedUpscaler': summary['usedUpscaler'] as bool? ?? false,
      'usedRife': summary['usedRife'] as bool? ?? false,
      'usedDemoire': feed.enabled ||
          hasCoordDemoire ||
          (summary['usedDemoire'] as bool? ?? false),
      'usedHeterogeneous': true,
    };
  } catch (e) {
    pendingError = e;
  } finally {
    heartbeatTimer?.cancel();
    cancelRx.close();
    if (!succeeded) {
      aborted = true;
      gpuCmdPort?.send({'type': 'cancel'});
      feed.stop();
      await _abortVideoProcesses(decProc, encProc);
    }
    await feed.dispose();
    await decSub?.cancel().timeout(
      const Duration(milliseconds: 800), onTimeout: () {},
    ).catchError((_) {});

    // Ensure GPU Isolate has completely stopped before freeing shared C-heap buffers!
    if (gpuIsolate != null && !gpuExitedCompleter.isCompleted) {
      gpuCmdPort?.send({'type': 'cancel'});
      await gpuExitedCompleter.future.timeout(
        const Duration(milliseconds: 2000),
        onTimeout: () {
          gpuIsolate?.kill(priority: Isolate.immediate);
        },
      );
      if (!gpuExitedCompleter.isCompleted) {
        await gpuExitedCompleter.future.timeout(
          const Duration(milliseconds: 2000),
          onTimeout: () {},
        );
      }
    }
    gpuMsgPort.close();
    gpuErrPort.close();
    if (gpuIsolate == null) gpuExitPort.close();

    // Keep the exit listener alive even if both bounded waits expired.
    // A timed-out flush may still hold a native view in the encoder sink.
    Future<void> releaseWhenSafe() async {
      if (gpuIsolate != null && !gpuExitedCompleter.isCompleted) {
        await gpuExitedCompleter.future;
      }
      final write = pendingWrite;
      if (write != null) {
        try {
          final sink = encProc?.stdin;
          await Future.any<void>([
            write,
            if (sink != null) sink.done.then<void>((_) {}),
          ]);
        } catch (_) {
          // The pipe rejected the outstanding frame.
        }
      }
      for (final p in srcPtrs) {
        if (p != ffi.nullptr) calloc.free(p);
      }
      for (final p in encPtrs) {
        if (p != ffi.nullptr) calloc.free(p);
      }
      for (final p in nv12Ptrs) {
        if (p != ffi.nullptr) calloc.free(p);
      }
      if (srcDemoireScratchPtr != ffi.nullptr) {
        calloc.free(srcDemoireScratchPtr);
      }
      if (postScratchPtr != ffi.nullptr) calloc.free(postScratchPtr);
      if (coordPostPtr != ffi.nullptr) calloc.free(coordPostPtr);
    }

    unawaited(releaseWhenSafe());
  }

  // A delayed GPU exit must not block reporting the result.
  if (pendingDonePayload != null) {
    replyPort.send(pendingDonePayload);
  } else {
    replyPort.send({
      'type': 'error',
      'message': (pendingError ?? '流式视频处理失败').toString(),
    });
  }
}

/// Dedicated Vulkan GPU Inference Isolate (Pre-SR Demoiré + 1x Neural Demoiré +
/// ncnn Upscaler + RIFE Optical Flow) operating directly on Coordinator-owned ring slots.
Future<void> _gpuVideoInferIsolateEntry(Map<String, dynamic> cfg) async {
  final coordPort = cfg['coordPort'] as SendPort;
  final cmdRx = ReceivePort();

  ffi.Pointer<ffi.Void> engine = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> prevOutPtr = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> currOutPtr = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> prevGuidePtr = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> currGuidePtr = ffi.nullptr;
  ffi.Pointer<_LuminaPostParamsStruct> gpuPostPtr = ffi.nullptr;
  ffi.Pointer<_LuminaSceneMetricsStruct> sceneMetricsPtr = ffi.nullptr;
  ffi.Pointer<ffi.Float> batchTsPtr = ffi.nullptr;
  ffi.Pointer<ffi.Pointer<ffi.Uint8>> batchDstPtrs = ffi.nullptr;
  _DestroyEngineDart? destroyEngine;

  final doneCompleter = Completer<void>();
  bool cancelled = false;
  bool eofReceived = false;
  bool pumping = false;

  try {
    final libPath = cfg['libPath'] as String;
    final srcAddrs = (cfg['srcAddrs'] as List).cast<int>();
    final encAddrs = (cfg['encAddrs'] as List).cast<int>();
    final decW = cfg['decW'] as int;
    final decH = cfg['decH'] as int;
    final outW = cfg['outW'] as int;
    final outH = cfg['outH'] as int;
    final targetScale = cfg['targetScale'] as int;
    final timeline = cfg['timeline'] as OutputTimeline;
    final gpuIndex = cfg['gpuIndex'] as int;
    final tileSize = cfg['tileSize'] as int;
    final upscaleParamPath = cfg['upscaleParamPath'] as String?;
    final upscaleBinPath = cfg['upscaleBinPath'] as String?;
    final nativeModelScale = cfg['nativeModelScale'] as int;
    final demoireParamPath = cfg['demoireParamPath'] as String?;
    final demoireBinPath = cfg['demoireBinPath'] as String?;
    final demoireStrength = cfg['demoireStrength'] as double? ?? 0.0;
    final rifeParamPath = cfg['rifeParamPath'] as String?;
    final rifeBinPath = cfg['rifeBinPath'] as String?;
    final dedupModeIndex = cfg['dedupModeIndex'] as int;
    final sceneChangeThreshold = cfg['sceneChangeThreshold'] as double;

    final dylib = ffi.DynamicLibrary.open(libPath);
    final createEngine =
        dylib.lookupFunction<_CreateEngineNative, _CreateEngineDart>(
      'lumina_engine_create',
    );
    destroyEngine =
        dylib.lookupFunction<_DestroyEngineNative, _DestroyEngineDart>(
      'lumina_engine_destroy',
    );
    final loadUpscaler =
        dylib.lookupFunction<_LoadUpscalerNative, _LoadUpscalerDart>(
      'lumina_load_upscaler',
    );
    final loadDemoire =
        dylib.lookupFunction<_LoadDemoireNative, _LoadDemoireDart>(
      'lumina_load_demoire',
    );
    final upscaleFrame =
        dylib.lookupFunction<_UpscaleFrameNative, _UpscaleFrameDart>(
      'lumina_upscale_frame_v2',
    );
    final demoireFrame =
        dylib.lookupFunction<_DemoireFrameNative, _DemoireFrameDart>(
      'lumina_demoire_frame',
    );
    final loadRife = dylib.lookupFunction<_LoadRifeNative, _LoadRifeDart>(
      'lumina_load_rife',
    );
    final interpolatePairBatch = dylib.lookupFunction<
        _InterpolatePairBatchNative, _InterpolatePairBatchDart>(
      'lumina_interpolate_pair_batch',
    );
    final interpolatePairBatchGuided = dylib.lookupFunction<
        _InterpolatePairBatchGuidedNative, _InterpolatePairBatchGuidedDart>(
      'lumina_interpolate_pair_batch_guided',
    );
    final temporalStabilizeGuided =
        dylib.providesSymbol('lumina_temporal_stabilize_guided')
            ? dylib.lookupFunction<_TemporalStabilizeGuidedNative,
                _TemporalStabilizeGuidedDart>('lumina_temporal_stabilize_guided')
            : null;
    final analyzeSceneTransition =
        dylib.providesSymbol('lumina_analyze_scene_transition')
            ? dylib.lookupFunction<_AnalyzeSceneTransitionNative,
                _AnalyzeSceneTransitionDart>('lumina_analyze_scene_transition')
            : null;
    final lastError = dylib.lookupFunction<_LastErrorNative, _LastErrorDart>(
      'lumina_last_error',
    );

    engine = createEngine(gpuIndex, tileSize, 1);
    if (engine == ffi.nullptr) {
      throw StateError('无法初始化 Vulkan ncnn 异构推理上下文');
    }

    bool usedDemoireNet = false;
    if (demoireParamPath != null &&
        demoireBinPath != null &&
        demoireParamPath.isNotEmpty &&
        demoireBinPath.isNotEmpty) {
      final pPtr = demoireParamPath.toNativeUtf8();
      final bPtr = demoireBinPath.toNativeUtf8();
      try {
        final rc = loadDemoire(engine, pPtr, bPtr);
        if (rc != 0) {
          throw StateError('加载 1× 去摩尔纹模型失败 ($rc): ${lastError().toDartString()}');
        }
        usedDemoireNet = true;
      } finally {
        calloc.free(pPtr);
        calloc.free(bPtr);
      }
    }

    bool usedUpscaler = false;
    if (upscaleParamPath != null &&
        upscaleBinPath != null &&
        (targetScale > 1 || decW != outW || decH != outH)) {
      final pPtr = upscaleParamPath.toNativeUtf8();
      final bPtr = upscaleBinPath.toNativeUtf8();
      try {
        final rc = loadUpscaler(engine, pPtr, bPtr, nativeModelScale);
        if (rc != 0) {
          throw StateError('加载视频超分模型失败 ($rc): ${lastError().toDartString()}');
        }
        usedUpscaler = true;
      } finally {
        calloc.free(pPtr);
        calloc.free(bPtr);
      }
    }

    if (!usedUpscaler && (decW != outW || decH != outH)) {
      throw StateError('解码帧与后处理缓冲区尺寸不匹配');
    }
    final wantTemporalStab = cfg['temporalStabilize'] == true;
    final temporalStabStrength =
        (cfg['temporalStabilizeStrength'] as num?)?.toDouble() ?? 0.38;
    bool usedRife = false;
    if ((timeline.interpolate || wantTemporalStab) &&
        rifeParamPath != null &&
        rifeBinPath != null) {
      final pPtr = rifeParamPath.toNativeUtf8();
      final bPtr = rifeBinPath.toNativeUtf8();
      try {
        final cfgUhd = cfg['rifeUhdMode'] as bool?;
        final uhd = (cfgUhd ?? (outW >= 1920 || outH >= 1080)) ? 1 : 0;
        final rc = loadRife(engine, pPtr, bPtr, uhd);
        if (rc != 0) {
          throw StateError('加载 RIFE 光流模型失败 ($rc): ${lastError().toDartString()}');
        }
        if (dylib.providesSymbol('lumina_set_rife_ensemble')) {
          final setEns = dylib.lookupFunction<_SetRifeEnsembleNative,
              _SetRifeEnsembleDart>('lumina_set_rife_ensemble');
          setEns(engine, cfg['rifeEnsemble'] == true ? 1 : 0);
        }
        usedRife = true;
      } finally {
        calloc.free(pPtr);
        calloc.free(bPtr);
      }
    }

    final decFrameBytes = decW * decH * 3;
    final outFrameBytes = outW * outH * 3;
    final srcPtrs =
        srcAddrs.map((a) => ffi.Pointer<ffi.Uint8>.fromAddress(a)).toList();
    final srcViews = srcPtrs.map((p) => p.asTypedList(decFrameBytes)).toList();
    final encPtrs =
        encAddrs.map((a) => ffi.Pointer<ffi.Uint8>.fromAddress(a)).toList();
    final encViews = encPtrs.map((p) => p.asTypedList(outFrameBytes)).toList();

    prevOutPtr = calloc<ffi.Uint8>(outFrameBytes);
    currOutPtr = calloc<ffi.Uint8>(outFrameBytes);
    final useTemporalStab =
        wantTemporalStab && usedRife && temporalStabilizeGuided != null;
    final useGuidedFlow =
        usedUpscaler && usedRife && (decW != outW || decH != outH);
    final needGuideBufs = useGuidedFlow || useTemporalStab;
    Uint8List? prevGuideView;
    Uint8List? currGuideView;
    if (needGuideBufs) {
      prevGuidePtr = calloc<ffi.Uint8>(decFrameBytes);
      currGuidePtr = calloc<ffi.Uint8>(decFrameBytes);
      prevGuideView = prevGuidePtr.asTypedList(decFrameBytes);
      currGuideView = currGuidePtr.asTypedList(decFrameBytes);
    }
    batchTsPtr = calloc<ffi.Float>(4);
    batchDstPtrs = calloc<ffi.Pointer<ffi.Uint8>>(4);
    sceneMetricsPtr = calloc<_LuminaSceneMetricsStruct>();
    final prevView = prevOutPtr.asTypedList(outFrameBytes);
    final currView = currOutPtr.asTypedList(outFrameBytes);

    gpuPostPtr = calloc<_LuminaPostParamsStruct>();
    gpuPostPtr.ref
      ..configure((cfg['tuning'] as DetailTuning).base, video: true)
      ..denoiseStrength = 0.0
      ..sharpenStrength = 0.0
      ..deblockEnabled = 0
      ..antiAliasEnabled = 0
      ..demoireStrength = demoireStrength;

    final pendingSrcSlots = Queue<int>();
    final freeEncSlots =
        Queue<int>.from(List<int>.generate(encPtrs.length, (i) => i));
    final encWaiters = Queue<Completer<int>>();

    Future<int> acquireEncSlot() {
      if (cancelled) return Future<int>.error(StateError('任务已取消'));
      if (freeEncSlots.isNotEmpty) {
        return Future<int>.value(freeEncSlots.removeFirst());
      }
      final c = Completer<int>();
      encWaiters.addLast(c);
      return c.future;
    }

    final sceneCutL1 = (sceneChangeThreshold * 115.0).clamp(24.0, 72.0);
    ({bool isSceneCut, bool isStaticPair, bool isDuplicate}) evaluateTransition() {
      if (analyzeSceneTransition != null &&
          analyzeSceneTransition(
                prevOutPtr,
                currOutPtr,
                outW,
                outH,
                sceneChangeThreshold,
                sceneMetricsPtr,
              ) ==
              0) {
        final m = sceneMetricsPtr.ref;
        return (
          isSceneCut: m.isSceneCut != 0,
          isStaticPair: m.isStaticPair != 0,
          isDuplicate: m.isDuplicate != 0,
        );
      }
      final motion = _sampleFrameMotionStats(prevView, currView, outFrameBytes);
      final isCut = motion.meanL1 >= sceneCutL1;
      return (
        isSceneCut: isCut,
        isStaticPair: !isCut && motion.meanL1 < 0.75 && motion.maxLocalDelta < 8,
        isDuplicate: !isCut && motion.meanL1 < 2.0,
      );
    }

    final maxDupSpan = switch (dedupModeIndex) {
      1 => 3,
      2 => 2,
      3 => 3,
      _ => 0,
    };

    int srcFramesProcessed = 0;
    int interpolatedFrames = 0;
    int sceneCutsDetected = 0;
    bool hasPrev = false;
    int prevFrameId = 0;
    int nextFrameId = 1;
    int dupRun = 0;

    Future<void> emitCopy(Uint8List frameBytes) async {
      final slot = await acquireEncSlot();
      if (cancelled) throw StateError('任务已取消');
      encViews[slot].setAll(0, frameBytes);
      coordPort.send({
        'type': 'outReady',
        'slot': slot,
        'srcFrames': srcFramesProcessed,
      });
    }

    Future<void> pumpGpu() async {
      if (pumping) return;
      pumping = true;
      try {
        while (pendingSrcSlots.isNotEmpty && !cancelled) {
          final s = pendingSrcSlots.removeFirst();

          if (!timeline.interpolate && !useTemporalStab) {
            // Zero-copy direct GPU write into Coordinator's `encRing[outSlot]`!
            final outSlot = await acquireEncSlot();
            if (cancelled) throw StateError('任务已取消');
            if (usedUpscaler || usedDemoireNet) {
              final rc = upscaleFrame(
                engine,
                srcPtrs[s],
                decW,
                decH,
                3,
                targetScale,
                gpuPostPtr,
                encPtrs[outSlot],
                outW,
                outH,
              );
              if (rc != 0) {
                throw StateError(
                  '逐帧 Vulkan 超分失败 ($rc): ${lastError().toDartString()}',
                );
              }
            } else if (demoireStrength > 0.001) {
              final rc = demoireFrame(
                srcPtrs[s],
                outW,
                outH,
                3,
                demoireStrength,
                encPtrs[outSlot],
              );
              if (rc != 0) {
                throw StateError('视频帧去摩尔纹失败 ($rc)');
              }
            } else {
              encViews[outSlot].setAll(0, srcViews[s]);
            }
            coordPort.send({'type': 'srcFree', 'slot': s});
            srcFramesProcessed++;
            coordPort.send({
              'type': 'outReady',
              'slot': outSlot,
              'srcFrames': srcFramesProcessed,
            });
            continue;
          }

          if (usedUpscaler || usedDemoireNet) {
            final rc = upscaleFrame(
              engine,
              srcPtrs[s],
              decW,
              decH,
              3,
              targetScale,
              gpuPostPtr,
              currOutPtr,
              outW,
              outH,
            );
            if (rc != 0) {
              throw StateError(
                '逐帧 Vulkan 超分失败 ($rc): ${lastError().toDartString()}',
              );
            }
          } else if (demoireStrength > 0.001) {
            final rc = demoireFrame(
              srcPtrs[s],
              outW,
              outH,
              3,
              demoireStrength,
              currOutPtr,
            );
            if (rc != 0) {
              throw StateError('视频帧去摩尔纹失败 ($rc)');
            }
          } else {
            currView.setAll(0, srcViews[s]);
          }

          if (needGuideBufs && currGuideView != null) {
            currGuideView.setAll(0, srcViews[s]);
          }
          // Immediately hand `srcRing[s]` back to CPU Decoder BEFORE RIFE/Temporal runs!
          coordPort.send({'type': 'srcFree', 'slot': s});
          srcFramesProcessed++;

          if (!hasPrev) {
            prevView.setAll(0, currView);
            if (needGuideBufs && prevGuideView != null && currGuideView != null) {
              prevGuideView.setAll(0, currGuideView);
            }
            prevFrameId = nextFrameId++;
            hasPrev = true;
            await emitCopy(prevView);
          } else if (!timeline.interpolate) {
            // Pure upscaling with optical-flow Temporal SR Stabilization (no frame interpolation)
            final trans = evaluateTransition();
            final isSceneCut = trans.isSceneCut;
            if (isSceneCut) {
              sceneCutsDetected++;
            } else if (useTemporalStab && !trans.isStaticPair) {
              final rc = temporalStabilizeGuided(
                engine,
                prevGuidePtr,
                currGuidePtr,
                decW,
                decH,
                prevOutPtr,
                currOutPtr,
                outW,
                outH,
                3,
                temporalStabStrength,
                currOutPtr,
              );
              if (rc != 0) {
                throw StateError('光流时域稳像失败 ($rc): ${lastError().toDartString()}');
              }
            }
            await emitCopy(currView);
            prevView.setAll(0, currView);
            if (needGuideBufs && prevGuideView != null && currGuideView != null) {
              prevGuideView.setAll(0, currGuideView);
            }
            prevFrameId = nextFrameId++;
          } else {
            final trans = evaluateTransition();
            if (maxDupSpan > 0 && trans.isDuplicate && dupRun < maxDupSpan) {
              dupRun++;
            } else {
              final pair = timeline.advance(srcFramesProcessed - 1);
              final isSceneCut = trans.isSceneCut;
              final isStaticPair = trans.isStaticPair;
              if (isSceneCut) sceneCutsDetected++;

              if (useTemporalStab && !isSceneCut && !isStaticPair) {
                final stabRc = temporalStabilizeGuided(
                  engine,
                  prevGuidePtr,
                  currGuidePtr,
                  decW,
                  decH,
                  prevOutPtr,
                  currOutPtr,
                  outW,
                  outH,
                  3,
                  temporalStabStrength,
                  currOutPtr,
                );
                if (stabRc != 0) {
                  throw StateError('光流时域稳像失败 ($stabRc): ${lastError().toDartString()}');
                }
              }

              final currFrameId = nextFrameId++;
              if (isSceneCut || isStaticPair || !usedRife) {
                for (final t in pair.times) {
                  await emitCopy(
                    (isStaticPair || t < 0.5) ? prevView : currView,
                  );
                }
              } else {
                // Batch all timesteps (up to 4 at a time, < kEncSlots=6) in ONE native call
                // so frame0/frame1 are converted once and cached across adjacent source pairs!
                final maxBatch = (encPtrs.length - 2).clamp(1, 4);
                int step = 0;
                while (step < pair.times.length) {
                  final remaining = pair.times.length - step;
                  final batchCount =
                      remaining < maxBatch ? remaining : maxBatch;
                  final batchSlots = <int>[];
                  for (int k = 0; k < batchCount; k++) {
                    final outSlot = await acquireEncSlot();
                    if (cancelled) throw StateError('任务已取消');
                    batchSlots.add(outSlot);
                    batchTsPtr[k] = pair.times[step + k];
                    batchDstPtrs[k] = encPtrs[outSlot];
                  }
                  final rc = useGuidedFlow
                      ? interpolatePairBatchGuided(
                          engine,
                          prevGuidePtr,
                          currGuidePtr,
                          decW,
                          decH,
                          prevOutPtr,
                          currOutPtr,
                          prevFrameId,
                          currFrameId,
                          outW,
                          outH,
                          3,
                          batchTsPtr,
                          batchCount,
                          batchDstPtrs,
                        )
                      : interpolatePairBatch(
                          engine,
                          prevOutPtr,
                          currOutPtr,
                          prevFrameId,
                          currFrameId,
                          outW,
                          outH,
                          3,
                          batchTsPtr,
                          batchCount,
                          batchDstPtrs,
                        );
                  if (rc != 0) {
                    throw StateError(
                      'RIFE 光流批量插帧失败 ($rc): ${lastError().toDartString()}',
                    );
                  }
                  for (int k = 0; k < batchCount; k++) {
                    interpolatedFrames++;
                    coordPort.send({
                      'type': 'outReady',
                      'slot': batchSlots[k],
                      'srcFrames': srcFramesProcessed,
                    });
                  }
                  step += batchCount;
                }
              }
              if (pair.copyCurrent) await emitCopy(currView);
              prevView.setAll(0, currView);
              if (needGuideBufs &&
                  prevGuideView != null &&
                  currGuideView != null) {
                prevGuideView.setAll(0, currGuideView);
              }
              prevFrameId = currFrameId;
              dupRun = 0;
            }
          }
        }

        if (!cancelled && eofReceived && pendingSrcSlots.isEmpty) {
          if (timeline.interpolate && hasPrev) {
            final tailCopies = timeline.tailCopies(srcFramesProcessed);
            for (int k = 0; k < tailCopies; k++) {
              await emitCopy(prevView);
            }
          }
          coordPort.send({
            'type': 'gpuDone',
            'srcFrames': srcFramesProcessed,
            'interpFrames': interpolatedFrames,
            'sceneCuts': sceneCutsDetected,
            'usedUpscaler': usedUpscaler,
            'usedRife': usedRife,
            'usedDemoire': usedDemoireNet || demoireStrength > 0.001,
          });
          if (!doneCompleter.isCompleted) doneCompleter.complete();
        }
      } catch (e) {
        if (!cancelled) {
          coordPort.send({'type': 'gpuError', 'message': e.toString()});
        }
        if (!doneCompleter.isCompleted) doneCompleter.complete();
      } finally {
        pumping = false;
      }
    }

    cmdRx.listen((dynamic msg) {
      if (msg is! Map) return;
      final type = msg['type'] as String?;
      if (type == 'cancel') {
        cancelled = true;
        while (encWaiters.isNotEmpty) {
          final w = encWaiters.removeFirst();
          if (!w.isCompleted) w.completeError(StateError('任务已取消'));
        }
        if (!doneCompleter.isCompleted) doneCompleter.complete();
      } else if (type == 'frame') {
        pendingSrcSlots.addLast(msg['slot'] as int);
        unawaited(pumpGpu());
      } else if (type == 'encFree') {
        final slot = msg['slot'] as int;
        if (encWaiters.isNotEmpty) {
          final w = encWaiters.removeFirst();
          if (!w.isCompleted) w.complete(slot);
        } else {
          freeEncSlots.addLast(slot);
        }
      } else if (type == 'eof') {
        eofReceived = true;
        unawaited(pumpGpu());
      }
    });

    // Signal ready to Coordinator
    coordPort.send(cmdRx.sendPort);
    await doneCompleter.future;
  } catch (e) {
    coordPort.send({'type': 'gpuError', 'message': e.toString()});
  } finally {
    cmdRx.close();
    if (batchTsPtr != ffi.nullptr) calloc.free(batchTsPtr);
    if (batchDstPtrs != ffi.nullptr) calloc.free(batchDstPtrs);
    if (prevOutPtr != ffi.nullptr) calloc.free(prevOutPtr);
    if (currOutPtr != ffi.nullptr) calloc.free(currOutPtr);
    if (prevGuidePtr != ffi.nullptr) calloc.free(prevGuidePtr);
    if (currGuidePtr != ffi.nullptr) calloc.free(currGuidePtr);
    if (gpuPostPtr != ffi.nullptr) calloc.free(gpuPostPtr);
    if (sceneMetricsPtr != ffi.nullptr) calloc.free(sceneMetricsPtr);
    if (engine != ffi.nullptr && destroyEngine != null) {
      destroyEngine(engine);
    }
  }
}

Future<void> _videoStreamSerialEntry(Map<String, dynamic> cfg) async {
  final replyPort = cfg['replyPort'] as SendPort;
  final cancelRx = ReceivePort();
  replyPort.send(cancelRx.sendPort);

  bool cancelled = false;
  Process? decProc;
  Process? encProc;
  final feed = _PreScaleFeed(cfg);

  cancelRx.listen((dynamic msg) {
    if (msg == 'cancel') {
      cancelled = true;
      feed.stop();
      decProc?.kill(ProcessSignal.sigkill);
      encProc?.kill(ProcessSignal.sigkill);
    }
  });

  final sw = Stopwatch()..start();
  bool succeeded = false;
  final tmpOutPath = cfg['tmpOut'] as String;
  Object? pendingError;
  Map<String, dynamic>? pendingDonePayload;
  ffi.Pointer<ffi.Void> engine = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> srcPtr = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> prevOutPtr = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> currOutPtr = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> prevGuidePtr = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> currGuidePtr = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> interpPtr = ffi.nullptr;
  ffi.Pointer<ffi.Float> serialTsPtr = ffi.nullptr;
  ffi.Pointer<ffi.Pointer<ffi.Uint8>> serialDstPtrs = ffi.nullptr;
  ffi.Pointer<_LuminaPostParamsStruct> postPtr = ffi.nullptr;
  ffi.Pointer<_LuminaPostParamsStruct> prePtr = ffi.nullptr;
  ffi.Pointer<_LuminaSceneMetricsStruct> sceneMetricsPtr = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> postScratch = ffi.nullptr;
  ffi.Pointer<ffi.Uint8> serialNv12Ptr = ffi.nullptr;
  _DestroyEngineDart? destroyEngine;

  try {
    final libPath = cfg['libPath'] as String;
    final absSrc = cfg['absSrc'] as String;
    final decW = cfg['decW'] as int;
    final decH = cfg['decH'] as int;
    final outW = cfg['outW'] as int;
    final outH = cfg['outH'] as int;
    final targetScale = cfg['targetScale'] as int;
    final timeline = cfg['timeline'] as OutputTimeline;
    final estFrames = cfg['estimatedSourceFrames'] as int;
    final gpuIndex = cfg['gpuIndex'] as int;
    final tileSize = cfg['tileSize'] as int;
    final upscaleParamPath = cfg['upscaleParamPath'] as String?;
    final upscaleBinPath = cfg['upscaleBinPath'] as String?;
    final nativeModelScale = cfg['nativeModelScale'] as int;
    final demoireParamPath = cfg['demoireParamPath'] as String?;
    final demoireBinPath = cfg['demoireBinPath'] as String?;
    final demoireStrength = cfg['demoireStrength'] as double? ?? 0.0;
    final rifeParamPath = cfg['rifeParamPath'] as String?;
    final rifeBinPath = cfg['rifeBinPath'] as String?;
    final decoderHwInitArgs = (cfg['decoderHwInitArgs'] as List).cast<String>();
    final decoderHwDecodeArgs =
        (cfg['decoderHwDecodeArgs'] as List?)?.cast<String>() ?? const <String>[];
    final decoderFilterGraph = cfg['decoderFilterGraph'] as String?;
    final decoderWorkingDir = cfg['decoderWorkingDir'] as String?;
    final encoderHwInitArgs =
        (cfg['encoderHwInitArgs'] as List?)?.cast<String>() ?? const <String>[];
    final encoderFilterGraph = cfg['encoderFilterGraph'] as String?;
    final encoderWorkingDir = cfg['encoderWorkingDir'] as String?;
    final stageDescription =
        (cfg['stageDescription'] as String?)?.trim() ?? '';
    final engineTag = (cfg['engineTag'] as String?)?.trim() ?? '';
    final codecArgs = (cfg['codecArgs'] as List).cast<String>();
    final keepAudio = cfg['keepAudio'] as bool;
    final denoiseStrength = cfg['denoiseStrength'] as double;
    final tuning = cfg['tuning'] as DetailTuning;
    final sharpenStrength = cfg['sharpenStrength'] as double;
    final deblockEnabled = cfg['deblockEnabled'] as bool;
    final antiAliasEnabled = cfg['antiAliasEnabled'] as bool;
    final dedupModeIndex = cfg['dedupModeIndex'] as int;
    final sceneChangeThreshold = cfg['sceneChangeThreshold'] as double;
    final fpsMeter = _RealtimeFpsMeter();

    replyPort.send({
      'type': 'progress',
      'p': 0.01,
      'fps': 0.0,
      'avgFps': 0.0,
      'stage': '初始化 Vulkan 引擎与加载 AI 模型…',
      'srcFrames': 0,
      'totalFrames': estFrames,
      'outFrames': 0,
      'engineTag': engineTag,
    });

    final dylib = ffi.DynamicLibrary.open(libPath);
    final createEngine =
        dylib.lookupFunction<_CreateEngineNative, _CreateEngineDart>(
      'lumina_engine_create',
    );
    destroyEngine =
        dylib.lookupFunction<_DestroyEngineNative, _DestroyEngineDart>(
      'lumina_engine_destroy',
    );
    final loadUpscaler =
        dylib.lookupFunction<_LoadUpscalerNative, _LoadUpscalerDart>(
      'lumina_load_upscaler',
    );
    final loadDemoire =
        dylib.lookupFunction<_LoadDemoireNative, _LoadDemoireDart>(
      'lumina_load_demoire',
    );
    final upscaleFrame =
        dylib.lookupFunction<_UpscaleFrameNative, _UpscaleFrameDart>(
      'lumina_upscale_frame_v2',
    );
    final loadRife = dylib.lookupFunction<_LoadRifeNative, _LoadRifeDart>(
      'lumina_load_rife',
    );
    final interpolatePairBatch = dylib.lookupFunction<
        _InterpolatePairBatchNative, _InterpolatePairBatchDart>(
      'lumina_interpolate_pair_batch',
    );
    final interpolatePairBatchGuided = dylib.lookupFunction<
        _InterpolatePairBatchGuidedNative, _InterpolatePairBatchGuidedDart>(
      'lumina_interpolate_pair_batch_guided',
    );
    final demoireFrame =
        dylib.lookupFunction<_DemoireFrameNative, _DemoireFrameDart>(
      'lumina_demoire_frame',
    );
    final postprocessFrame =
        dylib.lookupFunction<_PostprocessFrameNative, _PostprocessFrameDart>(
      'lumina_postprocess_frame_v2',
    );
    final rgb24ToNv12 =
        dylib.lookupFunction<_Rgb24ToNv12Native, _Rgb24ToNv12Dart>(
      'lumina_rgb24_to_nv12',
    );
    final rgb24ToYuv = dylib.providesSymbol('lumina_rgb24_to_yuv')
        ? dylib.lookupFunction<_Rgb24ToYuvNative, _Rgb24ToYuvDart>(
            'lumina_rgb24_to_yuv',
          )
        : null;
    final postprocessToYuv =
        dylib.providesSymbol('lumina_postprocess_to_yuv_v2')
            ? dylib.lookupFunction<_PostprocessToYuvNative,
                _PostprocessToYuvDart>('lumina_postprocess_to_yuv_v2')
            : null;
    final postprocessToNv12 =
        dylib.providesSymbol('lumina_postprocess_to_nv12_v2')
            ? dylib.lookupFunction<_PostprocessToNv12Native,
                _PostprocessToNv12Dart>('lumina_postprocess_to_nv12_v2')
            : null;
    final temporalStabilizeGuided =
        dylib.providesSymbol('lumina_temporal_stabilize_guided')
            ? dylib.lookupFunction<_TemporalStabilizeGuidedNative,
                _TemporalStabilizeGuidedDart>('lumina_temporal_stabilize_guided')
            : null;
    final analyzeSceneTransition =
        dylib.providesSymbol('lumina_analyze_scene_transition')
            ? dylib.lookupFunction<_AnalyzeSceneTransitionNative,
                _AnalyzeSceneTransitionDart>('lumina_analyze_scene_transition')
            : null;
    final lastError = dylib.lookupFunction<_LastErrorNative, _LastErrorDart>(
      'lumina_last_error',
    );

    engine = createEngine(gpuIndex, tileSize, 1);
    if (engine == ffi.nullptr) {
      throw StateError('无法初始化 Vulkan ncnn 流式视频上下文');
    }

    bool usedDemoireNet = false;
    if (demoireParamPath != null &&
        demoireBinPath != null &&
        demoireParamPath.isNotEmpty &&
        demoireBinPath.isNotEmpty) {
      final pPtr = demoireParamPath.toNativeUtf8();
      final bPtr = demoireBinPath.toNativeUtf8();
      try {
        final rc = loadDemoire(engine, pPtr, bPtr);
        if (rc != 0) {
          throw StateError('加载 1× 去摩尔纹模型失败 ($rc): ${lastError().toDartString()}');
        }
        usedDemoireNet = true;
      } finally {
        calloc.free(pPtr);
        calloc.free(bPtr);
      }
    }

    bool usedUpscaler = false;
    if (upscaleParamPath != null &&
        upscaleBinPath != null &&
        (targetScale > 1 || decW != outW || decH != outH)) {
      final pPtr = upscaleParamPath.toNativeUtf8();
      final bPtr = upscaleBinPath.toNativeUtf8();
      try {
        final rc = loadUpscaler(engine, pPtr, bPtr, nativeModelScale);
        if (rc != 0) {
          throw StateError('加载视频超分模型失败 ($rc): ${lastError().toDartString()}');
        }
        usedUpscaler = true;
      } finally {
        calloc.free(pPtr);
        calloc.free(bPtr);
      }
    }

    if (!usedUpscaler && (decW != outW || decH != outH)) {
      throw StateError('解码帧与后处理缓冲区尺寸不匹配');
    }
    final wantTemporalStab = cfg['temporalStabilize'] == true;
    final temporalStabStrength =
        (cfg['temporalStabilizeStrength'] as num?)?.toDouble() ?? 0.38;
    bool usedRife = false;
    if ((timeline.interpolate || wantTemporalStab) &&
        rifeParamPath != null &&
        rifeBinPath != null) {
      final pPtr = rifeParamPath.toNativeUtf8();
      final bPtr = rifeBinPath.toNativeUtf8();
      try {
        final cfgUhd = cfg['rifeUhdMode'] as bool?;
        final uhd = (cfgUhd ?? (outW >= 1920 || outH >= 1080)) ? 1 : 0;
        final rc = loadRife(engine, pPtr, bPtr, uhd);
        if (rc != 0) {
          throw StateError('加载 RIFE 光流模型失败 ($rc): ${lastError().toDartString()}');
        }
        if (dylib.providesSymbol('lumina_set_rife_ensemble')) {
          final setEns = dylib.lookupFunction<_SetRifeEnsembleNative,
              _SetRifeEnsembleDart>('lumina_set_rife_ensemble');
          setEns(engine, cfg['rifeEnsemble'] == true ? 1 : 0);
        }
        usedRife = true;
      } finally {
        calloc.free(pPtr);
        calloc.free(bPtr);
      }
    }

    final decFrameBytes = decW * decH * 3;
    final outFrameBytes = outW * outH * 3;
    srcPtr = calloc<ffi.Uint8>(decFrameBytes);
    prevOutPtr = calloc<ffi.Uint8>(outFrameBytes);
    currOutPtr = calloc<ffi.Uint8>(outFrameBytes);
    final useTemporalStab =
        wantTemporalStab && usedRife && temporalStabilizeGuided != null;
    final useGuidedFlow =
        usedUpscaler && usedRife && (decW != outW || decH != outH);
    final needGuideBufs = useGuidedFlow || useTemporalStab;
    Uint8List? prevGuideView;
    Uint8List? currGuideView;
    if (needGuideBufs) {
      prevGuidePtr = calloc<ffi.Uint8>(decFrameBytes);
      currGuidePtr = calloc<ffi.Uint8>(decFrameBytes);
      prevGuideView = prevGuidePtr.asTypedList(decFrameBytes);
      currGuideView = currGuidePtr.asTypedList(decFrameBytes);
    }
    if (timeline.interpolate) {
      interpPtr = calloc<ffi.Uint8>(outFrameBytes);
      serialTsPtr = calloc<ffi.Float>(1);
      serialDstPtrs = calloc<ffi.Pointer<ffi.Uint8>>(1);
      serialDstPtrs[0] = interpPtr;
    }
    prePtr = calloc<_LuminaPostParamsStruct>();
    prePtr.ref.configure(tuning.base, video: true);
    prePtr.ref.demoireStrength = demoireStrength;
    sceneMetricsPtr = calloc<_LuminaSceneMetricsStruct>();
    postPtr = calloc<_LuminaPostParamsStruct>();
    postPtr.ref
      ..configure(tuning)
      ..denoiseStrength = denoiseStrength
      ..sharpenStrength = sharpenStrength
      ..deblockEnabled = deblockEnabled ? 1 : 0
      ..antiAliasEnabled = antiAliasEnabled ? 1 : 0
      ..demoireStrength = 0.0;

    final srcView = srcPtr.asTypedList(decFrameBytes);
    final prevView = prevOutPtr.asTypedList(outFrameBytes);
    final currView = currOutPtr.asTypedList(outFrameBytes);

    final colorMatrix = (cfg['colorMatrix'] as int?) ?? 1;
    final outFps = timeline.pipeRate.toString();
    final decInMatrix = colorMatrix == 2
        ? ':in_color_matrix=bt2020'
        : (colorMatrix == 1 ? ':in_color_matrix=bt709' : '');
    final decVf = decoderFilterGraph ?? 'scale=$decW:$decH:flags=lanczos$decInMatrix';
    final segFrameLimit = (cfg['segmentFrameLimit'] as num?)?.toInt();

    decProc = await Process.start(
      InstalledRuntime.ffmpeg,
      [
        '-v', 'error',
        '-nostdin',
        ...decoderHwInitArgs,
        if (!feed.enabled) ...decoderHwDecodeArgs,
        ...feed.inputArgs(absSrc),
        '-vf', decVf,
        if (!feed.enabled && segFrameLimit != null && segFrameLimit > 0)
          ...['-frames:v', '$segFrameLimit'],
        '-f', 'rawvideo',
        '-pix_fmt', 'rgb24',
        '-',
      ],
      workingDirectory: decoderWorkingDir,
    );
    final decErrBuf = StringBuffer();
    final decErrFuture = decProc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((c) {
      if (decErrBuf.length < 2048) decErrBuf.write(c);
    }).asFuture<void>();

    final compatible = cfg['compatibilityMode'] as bool;
    final req10Bit = cfg['output10Bit'] == true;
    final useNv12Pipe = !compatible && outW.isEven && outH.isEven;
    final use10BitPipe = useNv12Pipe && req10Bit;
    final yuvPixFmt = use10BitPipe ? 'p010le' : 'nv12';
    final pipeColorSpace = (cfg['outputColorSpace'] as String?) ??
        (colorMatrix == 2
            ? 'bt2020nc'
            : (colorMatrix == 1 ? 'bt709' : 'smpte170m'));
    final pipeColorPrimaries = cfg['outputColorPrimaries'] as String?;
    final pipeColorTransfer = cfg['outputColorTransfer'] as String?;
    final nv12FrameBytes = useNv12Pipe
        ? (use10BitPipe ? (outW * outH * 3) : ((outW * outH * 3) ~/ 2))
        : 0;
    if (useNv12Pipe) {
      serialNv12Ptr = calloc<ffi.Uint8>(nv12FrameBytes);
    }

    if (cancelled) throw StateError('任务已取消');
    encProc = await Process.start(
      InstalledRuntime.ffmpeg,
      [
        '-n',
        '-v', 'error',
        ...encoderHwInitArgs,
        '-f', 'rawvideo',
        '-pix_fmt', useNv12Pipe ? yuvPixFmt : 'rgb24',
        if (useNv12Pipe) ...['-color_range', 'tv', '-colorspace', pipeColorSpace],
        '-s', '${outW}x$outH',
        '-r', outFps,
        '-i', 'pipe:0',
        if (keepAudio) ...[
          if (feed.segmentStartSec != null && feed.segmentStartSec! > 0.0005)
            ...['-ss', feed.segmentStartSec!.toStringAsFixed(6)],
          '-i', absSrc,
          '-map', '0:v:0',
          '-map', '1:a?',
          if (segFrameLimit != null && segFrameLimit > 0) '-shortest',
        ],
        ...timeline.filters(encoderFilterGraph),
        if (useNv12Pipe && encoderFilterGraph == null)
          ...['-color_range', 'tv', '-colorspace', pipeColorSpace],
        ...videoOutputArgs(
          codecArgs,
          compatible: compatible,
          audio: keepAudio,
          transcodeAudio: cfg['transcodeAudio'] == true,
          tenBit: use10BitPipe,
          colorSpace: useNv12Pipe ? pipeColorSpace : null,
          colorPrimaries: useNv12Pipe ? pipeColorPrimaries : null,
          colorTransfer: useNv12Pipe ? pipeColorTransfer : null,
        ),
        tmpOutPath,
      ],
      workingDirectory: encoderWorkingDir,
    );
    unawaited(encProc.stdin.done.catchError((_) {}));
    final encErrBuf = StringBuffer();
    final encOutDrain = encProc.stdout.drain<void>();
    final encErrFuture = encProc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((c) {
      if (encErrBuf.length < 2048) encErrBuf.write(c);
    }).asFuture<void>();

    if (cancelled) throw StateError('任务已取消');
    feed.start(decProc);
    final hasPost = tuning.hasPost || denoiseStrength > 0.005 ||
        sharpenStrength > 0.005 ||
        deblockEnabled ||
        antiAliasEnabled;
    final sceneCutL1 = (sceneChangeThreshold * 115.0).clamp(24.0, 72.0);
    ({bool isSceneCut, bool isStaticPair, bool isDuplicate}) evaluateTransition() {
      if (analyzeSceneTransition != null &&
          analyzeSceneTransition(
                prevOutPtr,
                currOutPtr,
                outW,
                outH,
                sceneChangeThreshold,
                sceneMetricsPtr,
              ) ==
              0) {
        final m = sceneMetricsPtr.ref;
        return (
          isSceneCut: m.isSceneCut != 0,
          isStaticPair: m.isStaticPair != 0,
          isDuplicate: m.isDuplicate != 0,
        );
      }
      final motion = _sampleFrameMotionStats(prevView, currView, outFrameBytes);
      final isCut = motion.meanL1 >= sceneCutL1;
      return (
        isSceneCut: isCut,
        isStaticPair: !isCut && motion.meanL1 < 0.75 && motion.maxLocalDelta < 8,
        isDuplicate: !isCut && motion.meanL1 < 2.0,
      );
    }

    final maxDupSpan = switch (dedupModeIndex) {
      1 => 3, // smart
      2 => 2, // animeOnesTwos
      3 => 3, // animeThrees
      _ => 0,
    };

    int srcFramesProcessed = 0;
    int outFramesWritten = 0;
    int interpolatedFrames = 0;
    int sceneCutsDetected = 0;
    bool hasPrev = false;
    int prevFrameId = 0;
    int nextFrameId = 1;
    int dupRun = 0;

    // Pre-allocated zero-GC Uint8List slab buffer + reusable output transfer buffer
    // (eliminates 23.7 MiB/frame 4K RGB24 allocations on encoder stdin!)
    var slab = Uint8List(decFrameBytes * 2);
    int slabStart = 0;
    int slabEnd = 0;
    final encTransferBuf = Uint8List(useNv12Pipe ? nv12FrameBytes : outFrameBytes);

    if (hasPost && !(useNv12Pipe && (postprocessToYuv != null || (!use10BitPipe && postprocessToNv12 != null)))) {
      postScratch = calloc<ffi.Uint8>(outFrameBytes);
    }

    Future<void> writeOutFrame(ffi.Pointer<ffi.Uint8> frame) async {
      if (cancelled) {
        throw StateError('任务已取消');
      }
      if (hasPost &&
          useNv12Pipe &&
          (postprocessToYuv != null || (!use10BitPipe && postprocessToNv12 != null))) {
        final rc = postprocessToYuv != null
            ? postprocessToYuv(
                frame,
                outW,
                outH,
                postPtr,
                colorMatrix,
                use10BitPipe ? 1 : 0,
                serialNv12Ptr,
              )
            : postprocessToNv12!(frame, outW, outH, postPtr, serialNv12Ptr);
        if (rc != 0) {
          throw StateError('串行 Vulkan 后处理+YUV 失败 ($rc)');
        }
        encTransferBuf.setAll(0, serialNv12Ptr.asTypedList(nv12FrameBytes));
      } else {
        if (hasPost) {
          final rc = postprocessFrame(frame, outW, outH, 3, postPtr, postScratch);
          if (rc != 0) {
            throw StateError('串行 CPU 后处理失败 ($rc)');
          }
        }
        final encoded = hasPost ? postScratch : frame;
        if (useNv12Pipe) {
          final rc = rgb24ToYuv != null
              ? rgb24ToYuv(
                  encoded,
                  outW,
                  outH,
                  colorMatrix,
                  use10BitPipe ? 1 : 0,
                  serialNv12Ptr,
                )
              : rgb24ToNv12(encoded, outW, outH, serialNv12Ptr);
          if (rc != 0) {
            throw StateError('RGB24->YUV 色彩转换失败 ($rc)');
          }
          encTransferBuf.setAll(0, serialNv12Ptr.asTypedList(nv12FrameBytes));
        } else {
          encTransferBuf.setAll(0, encoded.asTypedList(outFrameBytes));
        }
      }
      encProc!.stdin.add(encTransferBuf);
      // Flush after handing off reusable transfer buffer so bytes are committed before next overwrite
      await encProc.stdin.flush().timeout(_encodeTimeout);
      outFramesWritten++;
    }

    Future<void> handleDecodedFrame(Uint8List frameRgb) async {
      if (cancelled) throw StateError('任务已取消');
      srcView.setAll(0, frameRgb);

      if (usedUpscaler || usedDemoireNet) {
        final rc = upscaleFrame(
          engine,
          srcPtr,
          decW,
          decH,
          3,
          targetScale,
          prePtr,
          currOutPtr,
          outW,
          outH,
        );
        if (rc != 0) {
          throw StateError('逐帧 Vulkan 超分失败 ($rc): ${lastError().toDartString()}');
        }
      } else if (demoireStrength > 0.001) {
        final rc = demoireFrame(
          srcPtr, outW, outH, 3, demoireStrength, currOutPtr,
        );
        if (rc != 0) {
          throw StateError('视频帧去摩尔纹失败 ($rc)');
        }
      } else {
        currView.setAll(0, srcView);
      }

      srcFramesProcessed++;

      if (!timeline.interpolate && !useTemporalStab) {
        await writeOutFrame(currOutPtr);
      } else if (!hasPrev) {
        prevView.setAll(0, currView);
        if (needGuideBufs && prevGuideView != null) {
          prevGuideView.setAll(0, srcView);
        }
        prevFrameId = nextFrameId++;
        hasPrev = true;
        await writeOutFrame(prevOutPtr);
      } else if (!timeline.interpolate) {
        if (needGuideBufs && currGuideView != null) {
          currGuideView.setAll(0, srcView);
        }
        final trans = evaluateTransition();
        final isSceneCut = trans.isSceneCut;
        if (isSceneCut) {
          sceneCutsDetected++;
        } else if (useTemporalStab && !trans.isStaticPair) {
          final stabRc = temporalStabilizeGuided(
            engine,
            prevGuidePtr,
            currGuidePtr,
            decW,
            decH,
            prevOutPtr,
            currOutPtr,
            outW,
            outH,
            3,
            temporalStabStrength,
            currOutPtr,
          );
          if (stabRc != 0) {
            throw StateError('光流时域稳像失败 ($stabRc): ${lastError().toDartString()}');
          }
        }
        await writeOutFrame(currOutPtr);
        prevView.setAll(0, currView);
        if (needGuideBufs && prevGuideView != null && currGuideView != null) {
          prevGuideView.setAll(0, currGuideView);
        }
        prevFrameId = nextFrameId++;
      } else {
        if (needGuideBufs && currGuideView != null) {
          currGuideView.setAll(0, srcView);
        }
        final trans = evaluateTransition();
        if (maxDupSpan > 0 && trans.isDuplicate && dupRun < maxDupSpan) {
          // Anime duplicate frame detected: defer interpolation until motion resumes
          dupRun++;
        } else {
          final pair = timeline.advance(srcFramesProcessed - 1);
          final isSceneCut = trans.isSceneCut;
          final isStaticPair = trans.isStaticPair;
          if (isSceneCut) sceneCutsDetected++;

          if (useTemporalStab && !isSceneCut && !isStaticPair) {
            final stabRc = temporalStabilizeGuided(
              engine,
              prevGuidePtr,
              currGuidePtr,
              decW,
              decH,
              prevOutPtr,
              currOutPtr,
              outW,
              outH,
              3,
              temporalStabStrength,
              currOutPtr,
            );
            if (stabRc != 0) {
              throw StateError('光流时域稳像失败 ($stabRc): ${lastError().toDartString()}');
            }
          }

          final currFrameId = nextFrameId++;
          for (final t in pair.times) {
            if (isSceneCut || isStaticPair || !usedRife) {
              await writeOutFrame(
                (isStaticPair || t < 0.5) ? prevOutPtr : currOutPtr,
              );
            } else {
              serialTsPtr[0] = t;
              final rc = useGuidedFlow
                  ? interpolatePairBatchGuided(
                      engine,
                      prevGuidePtr,
                      currGuidePtr,
                      decW,
                      decH,
                      prevOutPtr,
                      currOutPtr,
                      prevFrameId,
                      currFrameId,
                      outW,
                      outH,
                      3,
                      serialTsPtr,
                      1,
                      serialDstPtrs,
                    )
                  : interpolatePairBatch(
                      engine,
                      prevOutPtr,
                      currOutPtr,
                      prevFrameId,
                      currFrameId,
                      outW,
                      outH,
                      3,
                      serialTsPtr,
                      1,
                      serialDstPtrs,
                    );
              if (rc != 0) {
                throw StateError(
                  'RIFE 光流插帧失败 ($rc): ${lastError().toDartString()}',
                );
              }
              interpolatedFrames++;
              await writeOutFrame(interpPtr);
            }
          }
          if (pair.copyCurrent) await writeOutFrame(currOutPtr);
          prevView.setAll(0, currView);
          if (needGuideBufs &&
              prevGuideView != null &&
              currGuideView != null) {
            prevGuideView.setAll(0, currGuideView);
          }
          prevFrameId = currFrameId;
          dupRun = 0;
        }
      }

      // Report sliding-window FPS + stage/frame telemetry on every source frame!
      final fpsStats = fpsMeter.record(sw.elapsedMilliseconds, outFramesWritten);
      final p = estFrames > 0
          ? (0.01 + 0.975 * (srcFramesProcessed / estFrames)).clamp(0.01, 0.985)
          : (0.05 + 0.90 * (1.0 - 1.0 / (1.0 + srcFramesProcessed * 0.05)));
      replyPort.send({
        'type': 'progress',
        'p': p,
        'fps': fpsStats.instantFps,
        'avgFps': fpsStats.avgFps,
        'stage': stageDescription.isNotEmpty
            ? stageDescription
            : 'Vulkan GPU 推理与硬件编码',
        'srcFrames': srcFramesProcessed,
        'totalFrames': estFrames,
        'outFrames': outFramesWritten,
        'engineTag': engineTag,
      });
    }

    await for (final chunk in decProc.stdout) {
      if (cancelled) break;
      final chunkLen = chunk.length;
      if (slabEnd + chunkLen > slab.length) {
        final unread = slabEnd - slabStart;
        if (unread + chunkLen <= slab.length) {
          if (unread > 0) {
            slab.setRange(0, unread, slab, slabStart);
          }
          slabStart = 0;
          slabEnd = unread;
        } else {
          final nextCap = ((unread + chunkLen) * 2).clamp(decFrameBytes * 2, 1 << 30);
          final nextSlab = Uint8List(nextCap);
          if (unread > 0) {
            nextSlab.setRange(0, unread, slab, slabStart);
          }
          slab = nextSlab;
          slabStart = 0;
          slabEnd = unread;
        }
      }
      slab.setRange(slabEnd, slabEnd + chunkLen, chunk);
      slabEnd += chunkLen;

      while (slabEnd - slabStart >= decFrameBytes) {
        final frameView = Uint8List.sublistView(slab, slabStart, slabStart + decFrameBytes);
        slabStart += decFrameBytes;
        await handleDecodedFrame(frameView);
      }
      if (slabStart == slabEnd) {
        slabStart = 0;
        slabEnd = 0;
      }
    }

    // Flush trailing duplicate/final frames so output video matches source duration
    if (!cancelled && timeline.interpolate && hasPrev) {
      final tailCopies = timeline.tailCopies(srcFramesProcessed);
      for (int k = 0; k < tailCopies; k++) {
        await writeOutFrame(prevOutPtr);
      }
    }

    if (cancelled) {
      throw StateError('任务已取消');
    }

    await feed.finish();
    final (decRc, encRc) = await _finishVideoProcesses(
      decProc, encProc, [decErrFuture, encOutDrain, encErrFuture],
    );

    final trailingBytes = slabEnd - slabStart;
    if (decRc != 0 || srcFramesProcessed == 0 || trailingBytes != 0) {
      throw StateError(
        'FFmpeg 解码视频流异常或截断 (exit=$decRc, frames=$srcFramesProcessed, tail=$trailingBytes B): $decErrBuf',
      );
    }
    if (encRc != 0) {
      throw StateError('FFmpeg 编码视频流失败 ($encRc): $encErrBuf');
    }
    final tmpFile = File(tmpOutPath);
    if (!await tmpFile.exists() || await tmpFile.length() == 0) {
      throw StateError('视频成品文件为空');
    }

    sw.stop();
    succeeded = true;
    pendingDonePayload = {
      'type': 'done',
      'srcFrames': srcFramesProcessed,
      'outFrames': outFramesWritten,
      'interpFrames': interpolatedFrames,
      'sceneCuts': sceneCutsDetected,
      'elapsedMs': sw.elapsedMilliseconds,
      'usedUpscaler': usedUpscaler,
      'usedRife': usedRife,
      'usedDemoire': feed.enabled || usedDemoireNet || demoireStrength > 0.001,
      'usedHeterogeneous': false,
    };
  } catch (e) {
    pendingError = e;
  } finally {
    cancelRx.close();
    if (!succeeded) {
      feed.stop();
      await _abortVideoProcesses(decProc, encProc);
    }
    await feed.dispose();
    if (postScratch != ffi.nullptr) {
      calloc.free(postScratch);
    }
    if (serialNv12Ptr != ffi.nullptr) {
      calloc.free(serialNv12Ptr);
    }
    if (prePtr != ffi.nullptr) {
      calloc.free(prePtr);
    }
    if (srcPtr != ffi.nullptr) calloc.free(srcPtr);
    if (prevOutPtr != ffi.nullptr) calloc.free(prevOutPtr);
    if (currOutPtr != ffi.nullptr) calloc.free(currOutPtr);
    if (prevGuidePtr != ffi.nullptr) calloc.free(prevGuidePtr);
    if (currGuidePtr != ffi.nullptr) calloc.free(currGuidePtr);
    if (serialTsPtr != ffi.nullptr) calloc.free(serialTsPtr);
    if (serialDstPtrs != ffi.nullptr) calloc.free(serialDstPtrs);
    if (interpPtr != ffi.nullptr) calloc.free(interpPtr);
    if (postPtr != ffi.nullptr) calloc.free(postPtr);
    if (sceneMetricsPtr != ffi.nullptr) calloc.free(sceneMetricsPtr);
    if (engine != ffi.nullptr && destroyEngine != null) {
      destroyEngine(engine);
    }
  }

  if (pendingDonePayload != null) {
    replyPort.send(pendingDonePayload);
  } else {
    replyPort.send({
      'type': 'error',
      'message': (pendingError ?? '流式视频处理失败').toString(),
    });
  }
}

/// Persistent Warm Vulkan GPU Worker Session for CPU+GPU Heterogeneous Batch Images.
/// - Reuses a single loaded `LuminaEngine` across consecutive photos sharing the same
///   model/demoire config (eliminating ~1.2s/photo cold engine create & shader compile!).
/// - Enables true 3-stage overlap: CPU decode prefetch(N+1) || GPU infer(N) || CPU post+encode(N-1).
/// - Strictly destroys engine & awaits worker Isolate exit on [close].
class WarmImageGpuSession {
  WarmImageGpuSession._(
    this._libPath,
    this._isolate,
    this._cmdPort,
    this._msgPort,
    this._errPort,
    this._exitPort,
    this._exitedCompleter,
    this._pending,
    this._state,
  );

  final String _libPath;
  final Isolate _isolate;
  final SendPort _cmdPort;
  final ReceivePort _msgPort;
  final ReceivePort _errPort;
  final ReceivePort _exitPort;
  final Completer<void> _exitedCompleter;
  final Map<int, Completer<Uint8List>> _pending;
  final _WarmSessionState _state;
  int _nextId = 1;
  bool _closed = false;

  bool get isAlive => !_closed && !_state.dead;

  static Future<WarmImageGpuSession> start() async {
    final libPath = LuminaNcnnFfi.resolveNativeLibraryPath();
    if (libPath == null) {
      throw StateError('未找到本地 lumina_ncnn.dll 推理引擎');
    }
    LuminaNcnnFfi.ensureDefaultPipelineCacheDir();
    final msgPort = ReceivePort();
    final errPort = ReceivePort();
    final exitPort = ReceivePort();
    final ready = Completer<SendPort>();
    final exited = Completer<void>();
    final pending = <int, Completer<Uint8List>>{};
    final state = _WarmSessionState();

    void failAll(Object error) {
      state.dead = true;
      if (!ready.isCompleted) ready.completeError(error);
      for (final c in pending.values.toList()) {
        if (!c.isCompleted) c.completeError(error);
      }
      pending.clear();
    }

    msgPort.listen((dynamic msg) {
      if (msg is SendPort) {
        if (!ready.isCompleted) ready.complete(msg);
      } else if (msg is Map<String, dynamic>) {
        final type = msg['type'] as String?;
        if (type == 'engineAddr') {
          state.activeEngineAddr = (msg['addr'] as int?) ?? 0;
          return;
        }
        final id = msg['id'] as int?;
        final c = id != null ? pending.remove(id) : null;
        if (c == null || c.isCompleted) return;
        if (msg['ok'] == true) {
          final t = msg['data'] as TransferableTypedData;
          c.complete(t.materialize().asUint8List());
        } else {
          c.completeError(StateError(msg['error'] as String? ?? 'GPU 批处理推理失败'));
        }
      }
    });

    errPort.listen((dynamic err) {
      failAll(StateError('GPU 批处理常驻 Isolate 异常：$err'));
    });

    exitPort.listen((_) {
      if (!exited.isCompleted) exited.complete();
      failAll(StateError('GPU 批处理常驻 Isolate 已退出'));
    });

    Isolate? iso;
    try {
      iso = await Isolate.spawn(
        _warmImageGpuWorkerEntry,
        <String, dynamic>{'replyPort': msgPort.sendPort, 'libPath': libPath},
        onError: errPort.sendPort,
        onExit: exitPort.sendPort,
        errorsAreFatal: true,
      );
      final cmdPort = await ready.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          throw StateError('启动 GPU 常驻推理会话超时');
        },
      );
      return WarmImageGpuSession._(
        libPath,
        iso,
        cmdPort,
        msgPort,
        errPort,
        exitPort,
        exited,
        pending,
        state,
      );
    } catch (_) {
      iso?.kill(priority: Isolate.immediate);
      msgPort.close();
      errPort.close();
      exitPort.close();
      rethrow;
    }
  }

  /// Runs GPU inference on pre-decoded RGBA [rawSrc] reusing warm loaded models.
  /// CPU postprocess (sharpen/denoise/deblock/AA) is intentionally offloaded to the
  /// Coordinator async encode stage so GPU stays 100% focused on neural inference.
  Future<Uint8List> upscaleRgba({
    DetailTuning tuning = const DetailTuning(),
    required Uint8List rawSrc,
    required int srcWidth,
    required int srcHeight,
    required int targetScale,
    required String paramPath,
    required String binPath,
    required int nativeModelScale,
    required int gpuIndex,
    required int tileSize,
    double demoireStrength = 0.0,
    String? demoireParamPath,
    String? demoireBinPath,
    int ttaMode = 0,
    String? blendParamPath,
    String? blendBinPath,
    int blendNativeScale = 4,
    double blendAlpha = 0.0,
    FaceRestoreWeightPaths? faceWeights,
    double faceRestoreStrength = 0.72,
    double faceFidelityW = 0.60,
    bool faceTtaEnabled = false,
    double faceGrainMatch = 0.35,
    double oldPhotoScratchStrength = 0.0,
    double oldPhotoToneStrength = 0.0,
    Duration timeout = const Duration(minutes: 5),
  }) {
    if (!isAlive) {
      return Future<Uint8List>.error(StateError('GPU 常驻会话已终止，需要重建'));
    }
    final id = _nextId++;
    final completer = Completer<Uint8List>();
    _pending[id] = completer;
    _cmdPort.send(<String, dynamic>{
      'type': 'infer',
      'id': id,
      'data': TransferableTypedData.fromList([rawSrc]),
      'srcW': srcWidth,
      'srcH': srcHeight,
      'targetScale': targetScale,
      'paramPath': paramPath,
      'binPath': binPath,
      'nativeModelScale': nativeModelScale,
      'gpuIndex': gpuIndex,
      'tileSize': tileSize,
      'tuning': tuning,
      'demoireStrength': demoireStrength,
      'demoireParamPath': demoireParamPath ?? '',
      'demoireBinPath': demoireBinPath ?? '',
      'ttaMode': ttaMode,
      'blendParamPath': blendParamPath ?? '',
      'blendBinPath': blendBinPath ?? '',
      'blendNativeScale': blendNativeScale,
      'blendAlpha': blendAlpha,
      'faceDetParam': faceWeights?.detParam ?? '',
      'faceDetBin': faceWeights?.detBin ?? '',
      'faceEncParam': faceWeights?.encParam ?? '',
      'faceEncBin': faceWeights?.encBin ?? '',
      'faceGenParam': faceWeights?.genParam ?? '',
      'faceGenBin': faceWeights?.genBin ?? '',
      'faceRestoreStrength': faceRestoreStrength,
      'faceFidelityW': faceFidelityW,
      'faceTtaEnabled': faceTtaEnabled,
      'faceGrainMatch': faceGrainMatch,
      'oldPhotoScratchStrength': oldPhotoScratchStrength,
      'oldPhotoToneStrength': oldPhotoToneStrength,
    });
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        _state.dead = true;
        throw StateError('常驻 GPU 推理超时');
      },
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _state.dead = true;
    bool forceKilled = false;
    try {
      if (!_exitedCompleter.isCompleted) {
        _cmdPort.send(const {'type': 'close'});
        await _exitedCompleter.future.timeout(
          const Duration(seconds: 4),
          onTimeout: () {
            forceKilled = true;
            _isolate.kill(priority: Isolate.immediate);
          },
        );
        if (!_exitedCompleter.isCompleted) {
          await _exitedCompleter.future.timeout(
            const Duration(seconds: 2),
            onTimeout: () {},
          );
        }
      }
      // If Isolate was force-killed before its finally ran, reclaim leaked native engine safely
      // ONLY once _exitedCompleter confirms the worker thread has terminated!
      if (forceKilled &&
          _exitedCompleter.isCompleted &&
          _state.activeEngineAddr != 0) {
        final addr = _state.activeEngineAddr;
        _state.activeEngineAddr = 0;
        try {
          final dylib = ffi.DynamicLibrary.open(_libPath);
          final destroyEngine =
              dylib.lookupFunction<_DestroyEngineNative, _DestroyEngineDart>(
            'lumina_engine_destroy',
          );
          destroyEngine(ffi.Pointer<ffi.Void>.fromAddress(addr));
        } catch (_) {}
      }
    } finally {
      _msgPort.close();
      _errPort.close();
      _exitPort.close();
    }
  }
}

class _WarmSessionState {
  bool dead = false;
  int activeEngineAddr = 0;
}

Future<void> _warmImageGpuWorkerEntry(Map<String, dynamic> initCfg) async {
  final replyPort = initCfg['replyPort'] as SendPort;
  final libPath = initCfg['libPath'] as String;
  final cmdRx = ReceivePort();

  final dylib = ffi.DynamicLibrary.open(libPath);
  final createEngine =
      dylib.lookupFunction<_CreateEngineNative, _CreateEngineDart>(
    'lumina_engine_create',
  );
  final destroyEngine =
      dylib.lookupFunction<_DestroyEngineNative, _DestroyEngineDart>(
    'lumina_engine_destroy',
  );
  final loadUpscaler =
      dylib.lookupFunction<_LoadUpscalerNative, _LoadUpscalerDart>(
    'lumina_load_upscaler',
  );
  final loadUpscalerBlended =
      dylib.providesSymbol('lumina_load_upscaler_blended')
          ? dylib.lookupFunction<_LoadUpscalerBlendedNative,
              _LoadUpscalerBlendedDart>('lumina_load_upscaler_blended')
          : null;
  final setUpscalerTta = dylib.providesSymbol('lumina_set_upscaler_tta')
      ? dylib.lookupFunction<_SetUpscalerTtaNative, _SetUpscalerTtaDart>(
          'lumina_set_upscaler_tta',
        )
      : null;
  final loadFaceRestorer =
      dylib.providesSymbol('lumina_load_face_restorer')
          ? dylib.lookupFunction<_LoadFaceRestorerNative,
              _LoadFaceRestorerDart>('lumina_load_face_restorer')
          : null;
  final restoreFaces = dylib.providesSymbol('lumina_restore_faces')
      ? dylib.lookupFunction<_RestoreFacesNative, _RestoreFacesDart>(
          'lumina_restore_faces',
        )
      : null;
  final setFaceOptions =
      dylib.providesSymbol('lumina_set_face_restore_options')
          ? dylib.lookupFunction<_SetFaceRestoreOptionsNative,
              _SetFaceRestoreOptionsDart>('lumina_set_face_restore_options')
          : null;
  final restoreOldPhoto = dylib.providesSymbol('lumina_restore_old_photo')
      ? dylib.lookupFunction<_RestoreOldPhotoNative, _RestoreOldPhotoDart>(
          'lumina_restore_old_photo',
        )
      : null;
  final loadDemoire =
      dylib.lookupFunction<_LoadDemoireNative, _LoadDemoireDart>(
    'lumina_load_demoire',
  );
  final ortSetRuntimeDir = dylib.providesSymbol('lumina_ort_set_runtime_dir')
      ? dylib.lookupFunction<_OrtSetRuntimeDirNative, _OrtSetRuntimeDirDart>(
          'lumina_ort_set_runtime_dir',
        )
      : null;
  final ortLoadUpscaler = dylib.providesSymbol('lumina_ort_load_upscaler')
      ? dylib.lookupFunction<_OrtLoadUpscalerNative, _OrtLoadUpscalerDart>(
          'lumina_ort_load_upscaler',
        )
      : null;
  final ortUpscaleFrame = dylib.providesSymbol('lumina_ort_upscale_frame_v2')
      ? dylib.lookupFunction<_OrtUpscaleFrameNative, _OrtUpscaleFrameDart>(
          'lumina_ort_upscale_frame_v2',
        )
      : null;
  final warmOrtDir = LuminaNcnnFfi.resolveOrtRuntimeDir();
  final upscaleFrame =
      dylib.lookupFunction<_UpscaleFrameNative, _UpscaleFrameDart>(
    'lumina_upscale_frame_v2',
  );
  final lastError = dylib.lookupFunction<_LastErrorNative, _LastErrorDart>(
    'lumina_last_error',
  );

  ffi.Pointer<ffi.Void> engine = ffi.nullptr;
  int loadedGpu = -999;
  int loadedTile = -1;
  String loadedUpKey = '';
  String loadedDmKey = '';
  String loadedFaceKey = '';

  void resetEngine() {
    if (engine != ffi.nullptr) {
      destroyEngine(engine);
      engine = ffi.nullptr;
      replyPort.send(const {'type': 'engineAddr', 'addr': 0});
    }
    loadedGpu = -999;
    loadedTile = -1;
    loadedUpKey = '';
    loadedDmKey = '';
    loadedFaceKey = '';
  }

  replyPort.send(cmdRx.sendPort);

  try {
    await for (final dynamic raw in cmdRx) {
      if (raw is! Map<String, dynamic>) continue;
      final type = raw['type'] as String?;
      if (type == 'close') break;
      if (type != 'infer') continue;

      final id = raw['id'] as int;
      try {
        final srcBytes = (raw['data'] as TransferableTypedData)
            .materialize()
            .asUint8List();
        final srcW = raw['srcW'] as int;
        final srcH = raw['srcH'] as int;
        final targetScale = raw['targetScale'] as int;
        final paramPath = raw['paramPath'] as String;
        final binPath = raw['binPath'] as String;
        final nativeScale = raw['nativeModelScale'] as int;
        final gpuIndex = raw['gpuIndex'] as int;
        final tileSize = raw['tileSize'] as int;
        final demoireStrength = raw['demoireStrength'] as double;
        final dmParamPath = raw['demoireParamPath'] as String;
        final dmBinPath = raw['demoireBinPath'] as String;
        final ttaMode = (raw['ttaMode'] as int?) ?? 0;
        final blendParamPath = (raw['blendParamPath'] as String?) ?? '';
        final blendBinPath = (raw['blendBinPath'] as String?) ?? '';
        final blendNativeScale = (raw['blendNativeScale'] as int?) ?? 4;
        final blendAlpha = (raw['blendAlpha'] as double?) ?? 0.0;
        final faceDetParam = (raw['faceDetParam'] as String?) ?? '';
        final faceDetBin = (raw['faceDetBin'] as String?) ?? '';
        final faceEncParam = (raw['faceEncParam'] as String?) ?? '';
        final faceEncBin = (raw['faceEncBin'] as String?) ?? '';
        final faceGenParam = (raw['faceGenParam'] as String?) ?? '';
        final faceGenBin = (raw['faceGenBin'] as String?) ?? '';
        final faceStrength = (raw['faceRestoreStrength'] as double?) ?? 0.72;
        final faceFidelityW = (raw['faceFidelityW'] as double?) ?? 0.60;
        final faceTtaEnabled = (raw['faceTtaEnabled'] as bool?) ?? false;
        final faceGrainMatch = (raw['faceGrainMatch'] as double?) ?? 0.35;
        final oldPhotoScratchStrength =
            (raw['oldPhotoScratchStrength'] as double?) ?? 0.0;
        final oldPhotoToneStrength =
            (raw['oldPhotoToneStrength'] as double?) ?? 0.0;
        final useOldPhoto = (oldPhotoScratchStrength > 0.005 ||
                oldPhotoToneStrength > 0.005) &&
            restoreOldPhoto != null;
        final useFace = faceDetParam.isNotEmpty &&
            faceDetBin.isNotEmpty &&
            faceEncParam.isNotEmpty &&
            faceEncBin.isNotEmpty &&
            faceGenParam.isNotEmpty &&
            faceGenBin.isNotEmpty &&
            faceStrength > 0.005 &&
            loadFaceRestorer != null &&
            restoreFaces != null;
        final faceKey = useFace ? '$faceDetParam|$faceEncParam|$faceGenParam' : '';
        final useBlend = blendParamPath.isNotEmpty &&
            blendBinPath.isNotEmpty &&
            blendAlpha > 0.001 &&
            loadUpscalerBlended != null;

        if (srcW <= 0 ||
            srcH <= 0 ||
            srcW > 16384 ||
            srcH > 16384 ||
            targetScale < 1 ||
            targetScale > 4 ||
            nativeScale < 1 ||
            nativeScale > 4) {
          throw ArgumentError('输入尺寸或超分倍率超出安全边界');
        }
        final expectedSrcLen = srcW * srcH * 4;
        if (srcBytes.length != expectedSrcLen) {
          throw ArgumentError(
            '预解码 RGBA 字节数不匹配 (${srcBytes.length}/$expectedSrcLen)',
          );
        }
        final dstW = srcW * targetScale;
        final dstH = srcH * targetScale;
        final maxDstRgbaBytes =
            Platform.isAndroid ? 256 * 1024 * 1024 : 1024 * 1024 * 1024;
        if (dstW > 32768 || dstH > 32768 || dstW * dstH * 4 > maxDstRgbaBytes) {
          throw ArgumentError('目标超分分辨率或内存预算超出安全上限 (${dstW}x$dstH)');
        }
        final upKey = (targetScale > 1 && paramPath.isNotEmpty && binPath.isNotEmpty)
            ? (useBlend
                ? '$paramPath|$binPath|$nativeScale|$blendParamPath|$blendBinPath|$blendNativeScale|${(blendAlpha * 1000).round()}'
                : '$paramPath|$binPath|$nativeScale')
            : '';
        final dmKey = (dmParamPath.isNotEmpty && dmBinPath.isNotEmpty)
            ? '$dmParamPath|$dmBinPath'
            : '';

        // Rebuild engine only when GPU index, tile size, or unloaded model slot changes
        final needReset = engine == ffi.nullptr ||
            loadedGpu != gpuIndex ||
            loadedTile != tileSize ||
            (upKey.isEmpty && loadedUpKey.isNotEmpty) ||
            (dmKey.isEmpty && loadedDmKey.isNotEmpty);
        if (needReset) {
          resetEngine();
          engine = createEngine(gpuIndex, tileSize, 1);
          if (engine == ffi.nullptr) {
            throw StateError('无法初始化常驻 Vulkan 推理上下文');
          }
          replyPort.send({'type': 'engineAddr', 'addr': engine.address});
          loadedGpu = gpuIndex;
          loadedTile = tileSize;
        }

        if (dmKey.isNotEmpty && dmKey != loadedDmKey) {
          using<void>((Arena arena) {
            final rc = loadDemoire(
              engine,
              dmParamPath.toNativeUtf8(allocator: arena),
              dmBinPath.toNativeUtf8(allocator: arena),
            );
            if (rc != 0) {
              throw StateError('加载 1× 去摩尔纹模型失败 ($rc): ${lastError().toDartString()}');
            }
          });
          loadedDmKey = dmKey;
        }

        final isWarmOnnx =
            targetScale > 1 && paramPath.toLowerCase().endsWith('.onnx');
        if (upKey.isNotEmpty && upKey != loadedUpKey) {
          using<void>((Arena arena) {
            final int rc;
            if (isWarmOnnx) {
              if (ortLoadUpscaler == null || ortUpscaleFrame == null) {
                throw StateError('当前引擎未启用 ONNX Runtime 后端');
              }
              if (ortSetRuntimeDir != null) {
                ortSetRuntimeDir(warmOrtDir.toNativeUtf8(allocator: arena));
              }
              rc = ortLoadUpscaler(
                engine,
                paramPath.toNativeUtf8(allocator: arena),
                nativeScale,
              );
            } else {
              rc = useBlend
                  ? loadUpscalerBlended(
                      engine,
                      paramPath.toNativeUtf8(allocator: arena),
                      binPath.toNativeUtf8(allocator: arena),
                      nativeScale,
                      blendParamPath.toNativeUtf8(allocator: arena),
                      blendBinPath.toNativeUtf8(allocator: arena),
                      blendNativeScale,
                      blendAlpha,
                      ffi.nullptr,
                    )
                  : loadUpscaler(
                      engine,
                      paramPath.toNativeUtf8(allocator: arena),
                      binPath.toNativeUtf8(allocator: arena),
                      nativeScale,
                    );
            }
            if (rc != 0) {
              throw StateError(isWarmOnnx
                  ? '加载 ONNX GPU 模型失败 ($rc): ${lastError().toDartString()}'
                  : '加载 ncnn 模型失败 ($rc): ${lastError().toDartString()}');
            }
          });
          loadedUpKey = upKey;
        }
        if (setUpscalerTta != null) {
          setUpscalerTta(engine, ttaMode);
        }
        if (useFace && setFaceOptions != null) {
          setFaceOptions(
            engine,
            faceFidelityW,
            faceTtaEnabled ? 1 : 0,
            faceGrainMatch,
          );
        }
        if (useFace && faceKey != loadedFaceKey) {
          using<void>((Arena arena) {
            final rc = loadFaceRestorer(
              engine,
              faceDetParam.toNativeUtf8(allocator: arena),
              faceDetBin.toNativeUtf8(allocator: arena),
              faceEncParam.toNativeUtf8(allocator: arena),
              faceEncBin.toNativeUtf8(allocator: arena),
              faceGenParam.toNativeUtf8(allocator: arena),
              faceGenBin.toNativeUtf8(allocator: arena),
            );
            if (rc != 0) {
              throw StateError('加载人像修复模型失败 ($rc): ${lastError().toDartString()}');
            }
          });
          loadedFaceKey = faceKey;
        }

        final outTransfer = using<TransferableTypedData>((Arena arena) {
          final srcPtr = arena<ffi.Uint8>(srcBytes.length);
          final dstLen = dstW * dstH * 4;
          final dstPtr = arena<ffi.Uint8>(dstLen);
          final postPtr = arena<_LuminaPostParamsStruct>();
          srcPtr.asTypedList(srcBytes.length).setAll(0, srcBytes);
          if (useOldPhoto) {
            final opRc = restoreOldPhoto(
              srcPtr,
              srcW,
              srcH,
              4,
              oldPhotoScratchStrength,
              oldPhotoToneStrength,
              srcPtr,
              ffi.nullptr,
            );
            if (opRc != 0) {
              throw StateError('老照片预处理修复失败 ($opRc): ${lastError().toDartString()}');
            }
          }
          postPtr.ref
            ..configure((raw['tuning'] as DetailTuning).base)
            ..denoiseStrength = 0.0
            ..sharpenStrength = 0.0
            ..deblockEnabled = 0
            ..antiAliasEnabled = 0
            ..demoireStrength = demoireStrength;

          final rc = (isWarmOnnx && ortUpscaleFrame != null)
              ? ortUpscaleFrame(
                  engine,
                  srcPtr,
                  srcW,
                  srcH,
                  4,
                  targetScale,
                  postPtr,
                  dstPtr,
                  dstW,
                  dstH,
                )
              : upscaleFrame(
                  engine,
                  srcPtr,
                  srcW,
                  srcH,
                  4,
                  targetScale,
                  postPtr,
                  dstPtr,
                  dstW,
                  dstH,
                );
          if (rc != 0) {
            throw StateError(isWarmOnnx
                ? '常驻 ONNX GPU 超分推理失败 ($rc): ${lastError().toDartString()}'
                : '常驻 Vulkan 超分推理失败 ($rc): ${lastError().toDartString()}');
          }
          if (useFace) {
            final fRc = restoreFaces(
              engine,
              dstPtr,
              dstW,
              dstH,
              4,
              faceStrength,
              dstPtr,
              ffi.nullptr,
            );
            if (fRc != 0) {
              throw StateError('人像专项修复失败 ($fRc): ${lastError().toDartString()}');
            }
          }
          return TransferableTypedData.fromList([dstPtr.asTypedList(dstLen)]);
        });

        replyPort.send(<String, dynamic>{
          'id': id,
          'ok': true,
          'data': outTransfer,
        });
      } catch (e) {
        replyPort.send(<String, dynamic>{
          'id': id,
          'ok': false,
          'error': '$e',
        });
      }
    }
  } finally {
    resetEngine();
    cmdRx.close();
  }
}

void _ortAudioSepWorkerEntry(Map<String, dynamic> args) {
  final sendPort = args['sendPort'] as SendPort;
  final libPath = args['libPath'] as String;
  final rtDir = args['rtDir'] as String;
  final onnxModelPath = args['onnxModelPath'] as String;
  final inputPcmPath = args['inputPcmPath'] as String;
  final vocalsPcmPath = args['vocalsPcmPath'] as String;
  final instrumentalPcmPath = args['instrumentalPcmPath'] as String?;
  final nFft = args['nFft'] as int;
  final hopLength = args['hopLength'] as int;
  final dimF = args['dimF'] as int;
  final dimT = args['dimT'] as int;
  final compensate = (args['compensate'] as num).toDouble();
  final cancelAddr = args['cancelAddr'] as int;

  ffi.Pointer<ffi.Float> inPtr = ffi.nullptr;
  ffi.Pointer<ffi.Float> vocPtr = ffi.nullptr;
  ffi.Pointer<ffi.Float> instPtr = ffi.nullptr;
  ffi.NativeCallable<_OrtAudioProgressNative>? cb;

  try {
    final dylib = ffi.DynamicLibrary.open(libPath);
    if (!dylib.providesSymbol('lumina_ort_separate_vocals_f32')) {
      throw StateError('原生库不支持 lumina_ort_separate_vocals_f32');
    }
    if (dylib.providesSymbol('lumina_ort_set_runtime_dir')) {
      using<void>((Arena arena) {
        final setDir = dylib.lookupFunction<_OrtSetRuntimeDirNative,
            _OrtSetRuntimeDirDart>('lumina_ort_set_runtime_dir');
        setDir(rtDir.toNativeUtf8(allocator: arena));
      });
    }
    final separateFn = dylib.lookupFunction<_OrtSeparateVocalsNative,
        _OrtSeparateVocalsDart>('lumina_ort_separate_vocals_f32');
    final lastError = dylib.lookupFunction<_LastErrorNative, _LastErrorDart>(
      'lumina_last_error',
    );

    final rawBytes = File(inputPcmPath).readAsBytesSync();
    final numFloats = rawBytes.lengthInBytes ~/ 4;
    final numSamples = numFloats ~/ 2;
    if (numSamples <= 0) {
      throw StateError('输入音频为空，无法分离');
    }
    final floatCount = numSamples * 2;
    inPtr = calloc<ffi.Float>(floatCount);
    vocPtr = calloc<ffi.Float>(floatCount);
    if (instrumentalPcmPath != null && instrumentalPcmPath.isNotEmpty) {
      instPtr = calloc<ffi.Float>(floatCount);
    }

    inPtr
        .cast<ffi.Uint8>()
        .asTypedList(floatCount * 4)
        .setRange(0, floatCount * 4, rawBytes);

    final cancelPtr = ffi.Pointer<ffi.Int32>.fromAddress(cancelAddr);
    cb = ffi.NativeCallable<_OrtAudioProgressNative>.isolateLocal(
      (double p, ffi.Pointer<ffi.Void> _) {
        sendPort.send(<String, dynamic>{'type': 'progress', 'p': p});
        return cancelPtr.value != 0 ? 1 : 0;
      },
      exceptionalReturn: 0,
    );

    final rc = using<int>((Arena arena) {
      return separateFn(
        onnxModelPath.toNativeUtf8(allocator: arena),
        inPtr,
        numSamples,
        vocPtr,
        instPtr,
        nFft,
        hopLength,
        dimF,
        dimT,
        compensate,
        cancelPtr,
        cb!.nativeFunction,
        ffi.nullptr,
      );
    });

    if (rc == -99) {
      throw StateError('任务已取消');
    }
    if (rc != 0) {
      throw StateError('AI 人声分离失败 ($rc): ${lastError().toDartString()}');
    }

    File(vocalsPcmPath).writeAsBytesSync(
      vocPtr.cast<ffi.Uint8>().asTypedList(floatCount * 4),
      flush: true,
    );
    if (instPtr != ffi.nullptr && instrumentalPcmPath != null) {
      File(instrumentalPcmPath).writeAsBytesSync(
        instPtr.cast<ffi.Uint8>().asTypedList(floatCount * 4),
        flush: true,
      );
    }
    sendPort.send(<String, dynamic>{'type': 'done'});
  } catch (e) {
    sendPort.send(<String, dynamic>{'type': 'error', 'message': '$e'});
  } finally {
    cb?.close();
    if (inPtr != ffi.nullptr) calloc.free(inPtr);
    if (vocPtr != ffi.nullptr) calloc.free(vocPtr);
    if (instPtr != ffi.nullptr) calloc.free(instPtr);
  }
}
