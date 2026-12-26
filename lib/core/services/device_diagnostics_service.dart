import 'android_media_bridge.dart';
import 'installed_runtime.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'package:ffi/ffi.dart';
import '../ffi/lumina_ncnn_ffi.dart';
import '../models/media_models.dart';
import 'lumina_service.dart';

enum CheckSeverity { ready, warning, missing }

class EngineCheckLine {
  const EngineCheckLine({
    required this.label,
    required this.statusText,
    required this.severity,
    this.detail,
  });

  final String label;
  final String statusText;
  final CheckSeverity severity;
  final String? detail;
}

class FeatureCheckItem {
  const FeatureCheckItem({
    required this.name,
    required this.statusText,
    required this.severity,
    required this.detail,
  });

  final String name;
  final String statusText;
  final CheckSeverity severity;
  final String detail;
}

/// Comprehensive local hardware, accelerator, driver, and AI feature self-check report.
class DeviceDiagnosticsReport {
  const DeviceDiagnosticsReport({
    required this.checkedAt,
    required this.gpus,
    required this.recommendedGpu,
    required this.primaryGpuFallback,
    required this.vramTotalBytes,
    required this.vramFreeBytes,
    required this.vramSource,
    required this.ramTotalBytes,
    required this.ramFreeBytes,
    required this.cpuName,
    required this.cpuCores,
    required this.gpuDriverVersion,
    required this.ffmpegVersion,
    required this.ffprobeAvailable,
    required this.hardwareEncoders,
    required this.nativeNcnnLoaded,
    required this.modelsCacheDir,
    required this.engineLines,
    required this.features,
  });

  final DateTime checkedAt;
  final List<NativeGpuDetail> gpus;
  final NativeGpuDetail? recommendedGpu;
  final NativeGpuInfo primaryGpuFallback;
  final int vramTotalBytes;
  final int vramFreeBytes;
  final String vramSource;
  final int ramTotalBytes;
  final int ramFreeBytes;
  final String cpuName;
  final int cpuCores;
  final String gpuDriverVersion;
  final String ffmpegVersion;
  final bool ffprobeAvailable;
  final List<String> hardwareEncoders;
  final bool nativeNcnnLoaded;
  final String modelsCacheDir;
  final List<EngineCheckLine> engineLines;
  final List<FeatureCheckItem> features;

  int get readyFeatureCount =>
      features.where((f) => f.severity == CheckSeverity.ready).length;

  bool get hasMissingItems =>
      features.any((f) => f.severity == CheckSeverity.missing) ||
      engineLines.any((e) => e.severity == CheckSeverity.missing);

  String get gpuSummaryText {
    if (gpus.isNotEmpty) {
      return gpus.map((g) => 'GPU ${g.gpuIndex} · ${g.gpuName}').join(' / ');
    }
    return primaryGpuFallback.gpuName;
  }

  String get recommendedGpuText {
    if (recommendedGpu != null) {
      return 'GPU ${recommendedGpu!.gpuIndex} · ${recommendedGpu!.gpuName}';
    }
    if (primaryGpuFallback.vulkanAvailable) {
      return 'GPU ${primaryGpuFallback.gpuIndex} · ${primaryGpuFallback.gpuName}';
    }
    return 'CPU 回退模式 (${primaryGpuFallback.gpuName})';
  }

  String get vramSummaryText {
    if (vramTotalBytes <= 0) return '未知';
    final totalGb = (vramTotalBytes / (1024 * 1024 * 1024)).toStringAsFixed(1);
    if (vramFreeBytes > 0) {
      final freeGb = (vramFreeBytes / (1024 * 1024 * 1024)).toStringAsFixed(1);
      final src = vramSource.isNotEmpty ? ' ($vramSource)' : '';
      return '$totalGb GB / 可用 $freeGb GB$src';
    }
    final src = vramSource.isNotEmpty ? ' ($vramSource)' : '';
    return '$totalGb GB$src';
  }

  String get ramSummaryText {
    if (ramTotalBytes <= 0) return '未知';
    final totalGb = (ramTotalBytes / (1024 * 1024 * 1024)).toStringAsFixed(1);
    if (ramFreeBytes > 0) {
      final freeGb = (ramFreeBytes / (1024 * 1024 * 1024)).toStringAsFixed(1);
      return '$totalGb GB / 可用 $freeGb GB';
    }
    return '$totalGb GB';
  }

  String toPlainTextReport() {
    final buf = StringBuffer()
      ..writeln('=== LuminaScale 本机设备自检报告 ===')
      ..writeln('检测时间: ${checkedAt.toLocal().toString().substring(0, 19)}')
      ..writeln('计算设备: $gpuSummaryText')
      ..writeln('推荐计算设备: $recommendedGpuText')
      ..writeln('显存: $vramSummaryText')
      ..writeln('系统内存: $ramSummaryText')
      ..writeln('处理器: $cpuName · $cpuCores 核')
      ..writeln('显卡驱动: $gpuDriverVersion')
      ..writeln('FFmpeg: $ffmpegVersion')
      ..writeln(
        '硬编器: ${hardwareEncoders.isEmpty ? '无 (CPU 软编)' : hardwareEncoders.join(', ')}',
      )
      ..writeln('');
    for (final line in engineLines) {
      buf.writeln('${line.label}: ${line.statusText}');
    }
    buf.writeln('\n功能自检:');
    for (final f in features) {
      buf.writeln('  · ${f.name}  ${f.statusText} (${f.detail})');
    }
    return buf.toString().trimRight();
  }
}

class DeviceDiagnosticsService {
  static Future<DeviceDiagnosticsReport> runSelfCheck({
    required LuminaEngineService engineService,
    List<ModelEntryView>? cachedModels,
  }) async {
    final results = await Future.wait<Object?>([
      LuminaNcnnFfi.probeGpu(),
      LuminaNcnnFfi.probeAllGpus(),
      _queryHostHardware(),
      cachedModels != null
          ? Future.value(cachedModels)
          : engineService.loadModelManifest(),
    ]);

    final primaryGpu = results[0] as NativeGpuInfo;
    final allGpus = results[1] as List<NativeGpuDetail>;
    final hostHw = results[2] as _HostHardwareSnapshot;
    final models = results[3] as List<ModelEntryView>;

    NativeGpuDetail? recommended;
    if (allGpus.isNotEmpty) {
      recommended = allGpus.where((g) => g.isRecommended).firstOrNull ??
          allGpus.first;
    }

    final preferredGpuName = recommended?.gpuName ?? primaryGpu.gpuName;
    final gpuNamesForProbe = allGpus.isNotEmpty
        ? allGpus.map((g) => g.gpuName).toList()
        : <String>[primaryGpu.gpuName];

    final stage2 = await Future.wait<Object?>([
      _queryNvidiaSmi(preferredGpuName: preferredGpuName),
      _queryFfmpegCapabilities(detectedGpuNames: gpuNamesForProbe),
    ]);
    final nvSmi = stage2[0] as _NvidiaSmiSnapshot?;
    final ffmpeg = stage2[1] as _FfmpegCapabilities;

    // VRAM: prefer live nvidia-smi (exact total + free), fallback to Vulkan heap size
    int vramTotal = 0;
    int vramFree = 0;
    String vramSource = '';
    if (nvSmi != null && nvSmi.totalBytes > 0) {
      vramTotal = nvSmi.totalBytes;
      vramFree = nvSmi.freeBytes;
      vramSource = 'nvidia-smi';
    } else if (recommended != null && recommended.vramBytes > 0) {
      vramTotal = recommended.vramBytes;
      vramSource = 'Vulkan Heap';
    } else if (primaryGpu.vramBytes > 0) {
      vramTotal = primaryGpu.vramBytes;
      vramSource = 'Vulkan';
    }

    // Driver version: prefer WMI/CIM Windows driver version (matches ALH Pro 32.0.16.xxxx),
    // append nvidia-smi release number if both exist.
    String driverText = hostHw.gpuDriverVersion;
    if (driverText.isEmpty && nvSmi != null && nvSmi.driverVersion.isNotEmpty) {
      driverText = 'NVIDIA ${nvSmi.driverVersion}';
    } else if (driverText.isNotEmpty &&
        nvSmi != null &&
        nvSmi.driverVersion.isNotEmpty) {
      driverText = '$driverText (NVIDIA ${nvSmi.driverVersion})';
    } else if (driverText.isEmpty) {
      driverText = Platform.isAndroid ? 'Android Vulkan Driver' : '未知';
    }

    final cacheDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final hasPhotoSr = models.any((m) => m.category == 'photo_sr' && m.isInstalled);
    final hasAnimeSr = _hasModelFiles(cacheDir, 'realesr-animevideov3') ||
        _hasModelFiles(cacheDir, 'realesrgan-x4plus-anime');
    final hasRife = _hasRifeWeights(cacheDir);
    final installedModelCount = models.where((m) => m.isInstalled).length;

    // Build engine summary lines
    final engineLines = <EngineCheckLine>[];

    final vulkanReady = primaryGpu.vulkanAvailable || allGpus.isNotEmpty;
    if (vulkanReady) {
      final caps = <String>[];
      if (recommended != null) {
        caps.add(recommended.vulkanApiLabel);
        if (recommended.supportFp16) caps.add('FP16');
        if (recommended.supportInt8) caps.add('INT8');
        if (recommended.supportCoopMatrix) caps.add('CoopMatrix');
        caps.add('推荐分块 ${recommended.recommendedTileSize}px');
      } else {
        caps.add('推荐分块 ${primaryGpu.recommendedTileSize}px');
      }
      engineLines.add(
        EngineCheckLine(
          label: 'Vulkan / ncnn 加速',
          statusText: '可用 (${caps.join(' · ')})',
          severity: CheckSeverity.ready,
        ),
      );
    } else {
      engineLines.add(
        EngineCheckLine(
          label: 'Vulkan / ncnn 加速',
          statusText: primaryGpu.nativeLibraryLoaded
              ? '未检测到 Vulkan GPU（已切换 CPU SIMD 回退）'
              : '未加载 lumina_ncnn 原生库',
          severity: primaryGpu.nativeLibraryLoaded
              ? CheckSeverity.warning
              : CheckSeverity.missing,
        ),
      );
    }

    if (ffmpeg.available) {
      final hwText = ffmpeg.hardwareEncoders.isNotEmpty
          ? '可用 · 硬编 ${ffmpeg.hardwareEncoders.join(' / ')}'
          : Platform.isAndroid
              ? '可用（Codec2 软编模式 · H.264 / HEVC）'
              : '可用（仅 CPU 软编，未检测到 NVENC / QSV / AMF）';
      final hwDetail = (Platform.isAndroid && ffmpeg.hardwareEncoders.isEmpty)
          ? '当前环境（如电脑模拟器）未暴露手机硬编器，已自动走系统软编；装到骁龙/天玑/麒麟等真机后将自动切换硬件加速编码。'
          : null;
      engineLines.add(
        EngineCheckLine(
          label: Platform.isAndroid
              ? '视频编解码引擎 (MediaCodec)'
              : '视频编解码引擎 (FFmpeg)',
          statusText: hwText,
          severity: ffmpeg.hardwareEncoders.isNotEmpty
              ? CheckSeverity.ready
              : CheckSeverity.warning,
          detail: hwDetail,
        ),
      );
    } else {
      engineLines.add(
        EngineCheckLine(
          label: Platform.isAndroid
              ? '视频编解码引擎 (MediaCodec)'
              : '视频编解码引擎 (FFmpeg)',
          statusText: Platform.isAndroid
              ? '未检测到可用的 Android H.264 / HEVC 编码器'
              : '缺失（系统 PATH 中未找到 ffmpeg / ffprobe）',
          severity: CheckSeverity.missing,
        ),
      );
    }

    if (hasPhotoSr && hasAnimeSr) {
      engineLines.add(
        EngineCheckLine(
          label: '超分模型权重 (models_cache)',
          statusText: '齐全（实拍 / 动漫共 $installedModelCount 组已就绪）',
          severity: CheckSeverity.ready,
        ),
      );
    } else if (hasPhotoSr || hasAnimeSr) {
      engineLines.add(
        EngineCheckLine(
          label: '超分模型权重 (models_cache)',
          statusText: '部分就绪（已装 $installedModelCount 组，可到模型中心补充）',
          severity: CheckSeverity.warning,
        ),
      );
    } else {
      engineLines.add(
        const EngineCheckLine(
          label: '超分模型权重 (models_cache)',
          statusText: '缺失（请先在模型中心下载至少 1 组权重）',
          severity: CheckSeverity.missing,
        ),
      );
    }

    engineLines.add(
      hasRife
          ? const EngineCheckLine(
              label: '光流补帧模型 (RIFE)',
              statusText: '已就绪（支持 x2 / x3 / x4 任意倍率）',
              severity: CheckSeverity.ready,
            )
          : const EngineCheckLine(
              label: '光流补帧模型 (RIFE)',
              statusText: '缺失（未安装 rife-v4.6/v4.26 flownet 权重，视频将回退 FFmpeg 插帧）',
              severity: CheckSeverity.missing,
            ),
    );

    // Feature readiness matrix (platform-accurate for Android vs Desktop)
    final features = Platform.isAndroid
        ? <FeatureCheckItem>[
            FeatureCheckItem(
              name: '图片超分（实拍 / 通用）',
              statusText: (primaryGpu.nativeLibraryLoaded && hasPhotoSr)
                  ? '可用'
                  : '待补充模型',
              severity: (primaryGpu.nativeLibraryLoaded && hasPhotoSr)
                  ? CheckSeverity.ready
                  : CheckSeverity.missing,
              detail: hasPhotoSr
                  ? 'Real-ESRGAN v3 / Upscayl Lite SPAN (${vulkanReady ? 'Vulkan GPU' : 'CPU'})'
                  : '请在「模型工坊」一键拉取实拍超分权重',
            ),
            FeatureCheckItem(
              name: '动漫超分（2× / 3× / 4× 原生）',
              statusText: (primaryGpu.nativeLibraryLoaded && hasAnimeSr)
                  ? '可用'
                  : '待补充模型',
              severity: (primaryGpu.nativeLibraryLoaded && hasAnimeSr)
                  ? CheckSeverity.ready
                  : CheckSeverity.missing,
              detail: hasAnimeSr
                  ? 'AnimeVideo v3 原生三档 + Real-CUGAN SE（离线就绪）'
                  : '请在「模型工坊」一键拉取动漫超分权重',
            ),
            FeatureCheckItem(
              name: '触控分屏前后对比',
              statusText: primaryGpu.nativeLibraryLoaded ? '可用' : '受限',
              severity: primaryGpu.nativeLibraryLoaded
                  ? CheckSeverity.ready
                  : CheckSeverity.warning,
              detail: '处理完成后一键左右滑动对比原图与 AI 增强细节',
            ),
            FeatureCheckItem(
              name: '视频超分与硬件加速编码',
              statusText: !ffmpeg.available
                  ? '不可用'
                  : (ffmpeg.hardwareEncoders.isNotEmpty ? '硬编就绪' : '软编可用'),
              severity: !ffmpeg.available
                  ? CheckSeverity.missing
                  : (ffmpeg.hardwareEncoders.isNotEmpty
                      ? CheckSeverity.ready
                      : CheckSeverity.warning),
              detail: ffmpeg.hardwareEncoders.isNotEmpty
                  ? 'MediaCodec 硬编就绪: ${ffmpeg.hardwareEncoders.take(3).join(' / ')}'
                  : '当前环境无硬编器（模拟器正常现象），已走 Android Codec2 软编；真机自动启用硬件编码',
            ),
            FeatureCheckItem(
              name: '视频 AI 光流补帧 (RIFE)',
              statusText: hasRife ? '可用' : '待补充模型',
              severity: hasRife ? CheckSeverity.ready : CheckSeverity.missing,
              detail: hasRife
                  ? 'RIFE ncnn Vulkan 2×/3×/4× 光流补帧 + 2D 转场保护已就绪'
                  : '请在「模型工坊」一键下载 RIFE 补帧权重',
            ),
            FeatureCheckItem(
              name: '批量队列与原生媒体探测',
              statusText: '可用',
              severity: CheckSeverity.ready,
              detail: 'MediaExtractor + ExifInterface + StatFs 全格式零 FFmpeg 探测',
            ),
            FeatureCheckItem(
              name: '多格式无损输出与扩展导入',
              statusText: '可用',
              severity: CheckSeverity.ready,
              detail: '支持 PNG / JPG / WebP / BMP / TIFF 与 MP4 / WebM / 3GP（H.264 / H.265 / AV1）',
            ),
            FeatureCheckItem(
              name: '离线内置模型与后台保活',
              statusText: installedModelCount >= 5 ? '可用' : '部分就绪',
              severity: installedModelCount >= 5
                  ? CheckSeverity.ready
                  : CheckSeverity.warning,
              detail: '内置 5 组离线权重开箱即用 · 支持 MediaProcessing 前台服务保活',
            ),
          ]
        : <FeatureCheckItem>[
            FeatureCheckItem(
              name: '图片超分（实拍 / 通用）',
              statusText: (primaryGpu.nativeLibraryLoaded && hasPhotoSr && ffmpeg.available)
                  ? '可用'
                  : '不可用',
              severity: (primaryGpu.nativeLibraryLoaded && hasPhotoSr && ffmpeg.available)
                  ? CheckSeverity.ready
                  : CheckSeverity.missing,
              detail: hasPhotoSr
                  ? 'Real-ESRGAN x4+ / AnimeVideo v3 (${vulkanReady ? 'Vulkan GPU' : 'CPU'})'
                  : '缺少超分模型权重',
            ),
            FeatureCheckItem(
              name: '动漫超分（x2 / x3 / x4 原生）',
              statusText: (primaryGpu.nativeLibraryLoaded && hasAnimeSr && ffmpeg.available)
                  ? '可用'
                  : '不可用',
              severity: (primaryGpu.nativeLibraryLoaded && hasAnimeSr && ffmpeg.available)
                  ? CheckSeverity.ready
                  : CheckSeverity.missing,
              detail: hasAnimeSr
                  ? 'AnimeVideo v3 原生三档 + Real-ESRGAN Anime'
                  : '缺少动漫模型权重',
            ),
            FeatureCheckItem(
              name: '实时 AI 分屏对比',
              statusText: (vulkanReady && (hasPhotoSr || hasAnimeSr) && ffmpeg.available)
                  ? '可用'
                  : (ffmpeg.available ? '降级可用' : '不可用'),
              severity: (vulkanReady && (hasPhotoSr || hasAnimeSr) && ffmpeg.available)
                  ? CheckSeverity.ready
                  : (ffmpeg.available ? CheckSeverity.warning : CheckSeverity.missing),
              detail: vulkanReady
                  ? '960px 智能视口采样 · 1~2s 出图'
                  : '无 Vulkan GPU，回退 CPU 预览',
            ),
            FeatureCheckItem(
              name: '视频超分与硬件加速编码',
              statusText: !ffmpeg.available
                  ? '不可用'
                  : (ffmpeg.hardwareEncoders.isNotEmpty ? '可用' : '软编可用'),
              severity: !ffmpeg.available
                  ? CheckSeverity.missing
                  : (ffmpeg.hardwareEncoders.isNotEmpty
                      ? CheckSeverity.ready
                      : CheckSeverity.warning),
              detail: ffmpeg.hardwareEncoders.isNotEmpty
                  ? '硬编就绪: ${ffmpeg.hardwareEncoders.take(3).join(' / ')}'
                  : '使用 libx265 / libx264 软编',
            ),
            FeatureCheckItem(
              name: '视频 AI 光流补帧 (RIFE)',
              statusText: hasRife ? '可用' : '待下载权重',
              severity: hasRife ? CheckSeverity.ready : CheckSeverity.missing,
              detail: hasRife
                  ? 'RIFE ncnn Vulkan 任意倍率光流补帧已就绪'
                  : 'models_cache 缺少 RIFE 权重（可一键补充）',
            ),
            FeatureCheckItem(
              name: '批量队列与精确规格探测',
              statusText: ffmpeg.ffprobeAvailable ? '可用' : '受限',
              severity: ffmpeg.ffprobeAvailable
                  ? CheckSeverity.ready
                  : CheckSeverity.warning,
              detail: ffmpeg.ffprobeAvailable
                  ? 'ffprobe 全格式精确探测 + 实时空间水位估算'
                  : '缺少 ffprobe，仅可基础探测',
            ),
            FeatureCheckItem(
              name: 'Anime4K v4 极速着色器 (336KB)',
              statusText: ffmpeg.libplaceboAvailable ? '可用' : '需 libplacebo',
              severity: ffmpeg.libplaceboAvailable
                  ? CheckSeverity.ready
                  : CheckSeverity.warning,
              detail: ffmpeg.libplaceboAvailable
                  ? '内置 MIT GLSL 着色器 + Vulkan libplacebo 实时就绪'
                  : '当前 FFmpeg 未编译 libplacebo 滤镜，自动回退 Lanczos',
            ),
            const FeatureCheckItem(
              name: '异空间流式管线与原生拖放',
              statusText: '可用',
              severity: CheckSeverity.ready,
              detail: '≤2 分钟零临时帧直通 + Win32 OLE 拖放文件夹',
            ),
          ];

    return DeviceDiagnosticsReport(
      checkedAt: DateTime.now(),
      gpus: allGpus,
      recommendedGpu: recommended,
      primaryGpuFallback: primaryGpu,
      vramTotalBytes: vramTotal,
      vramFreeBytes: vramFree,
      vramSource: vramSource,
      ramTotalBytes: hostHw.ramTotalBytes,
      ramFreeBytes: hostHw.ramFreeBytes,
      cpuName: hostHw.cpuName,
      cpuCores: hostHw.cpuCores,
      gpuDriverVersion: driverText,
      ffmpegVersion: ffmpeg.versionLabel,
      ffprobeAvailable: ffmpeg.ffprobeAvailable,
      hardwareEncoders: ffmpeg.hardwareEncoders,
      nativeNcnnLoaded: primaryGpu.nativeLibraryLoaded,
      modelsCacheDir: cacheDir,
      engineLines: engineLines,
      features: features,
    );
  }

  /// Verifies that at least one matching `<stem>.param` + `<stem>.bin` (>1KB) pair exists.
  static bool _hasPairedNcnnFiles(Directory dir) {
    final files = dir.listSync().whereType<File>().toList();
    final paramStems = <String>{};
    final binStems = <String>{};
    for (final f in files) {
      final name = f.path.split(Platform.pathSeparator).last;
      if (name.endsWith('.param') && f.lengthSync() > 16) {
        paramStems.add(name.substring(0, name.length - 6).toLowerCase());
      } else if (name.endsWith('.bin') && f.lengthSync() > 1024) {
        binStems.add(name.substring(0, name.length - 4).toLowerCase());
      }
    }
    return paramStems.intersection(binStems).isNotEmpty;
  }

  static bool _hasModelFiles(String cacheDir, String modelId) {
    final dir = Directory('$cacheDir${Platform.pathSeparator}$modelId');
    if (!dir.existsSync()) return false;
    return _hasPairedNcnnFiles(dir);
  }

  static bool _hasRifeWeights(String cacheDir) {
    final root = Directory(cacheDir);
    if (!root.existsSync()) return false;
    for (final entity in root.listSync()) {
      if (entity is Directory) {
        final name = entity.path.split(Platform.pathSeparator).last.toLowerCase();
        if (name.startsWith('rife') && _hasPairedNcnnFiles(entity)) {
          return true;
        }
      }
    }
    return false;
  }

  /// Runs a subprocess with a hard kill timeout so diagnostic probes never leave orphan processes.
  static Future<_SafeProcResult?> _runWithHardTimeout(
    String executable,
    List<String> args,
    Duration timeout,
  ) async {
    Process? proc;
    try {
      proc = await Process.start(executable, args);
      await proc.stdin.close().catchError((_) {});
      final stdoutFuture = proc.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .join();
      final stderrFuture = proc.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .join();
      final exitCode = await proc.exitCode.timeout(timeout);
      final out = await stdoutFuture;
      final err = await stderrFuture;
      return _SafeProcResult(exitCode: exitCode, stdout: out, stderr: err);
    } on TimeoutException {
      proc?.kill(ProcessSignal.sigkill);
      if (proc != null) {
        await proc.exitCode
            .timeout(const Duration(milliseconds: 300), onTimeout: () => -1);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static Future<_NvidiaSmiSnapshot?> _queryNvidiaSmi({
    required String preferredGpuName,
  }) async {
    if (!Platform.isWindows && !Platform.isLinux) return null;
    final res = await _runWithHardTimeout(
      'nvidia-smi',
      const [
        '--query-gpu=name,memory.total,memory.free,driver_version',
        '--format=csv,noheader,nounits',
      ],
      const Duration(seconds: 3),
    );
    if (res == null || res.exitCode != 0) return null;
    final lines = res.stdout
        .split(RegExp(r'\r?\n'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (lines.isEmpty) return null;

    final normalizedPref = preferredGpuName.toLowerCase();
    String chosenLine = lines.first;
    for (final line in lines) {
      final gpuLabel = line.split(',').first.trim().toLowerCase();
      if (gpuLabel.isNotEmpty &&
          (normalizedPref.contains(gpuLabel) ||
              gpuLabel.contains(normalizedPref))) {
        chosenLine = line;
        break;
      }
    }

    final parts = chosenLine.split(',').map((e) => e.trim()).toList();
    if (parts.length < 4) return null;
    final totalMb = double.tryParse(parts[1]) ?? 0;
    final freeMb = double.tryParse(parts[2]) ?? 0;
    return _NvidiaSmiSnapshot(
      gpuName: parts[0],
      totalBytes: (totalMb * 1024 * 1024).round(),
      freeBytes: (freeMb * 1024 * 1024).round(),
      driverVersion: parts[3],
    );
  }

  static Future<_HostHardwareSnapshot> _queryHostHardware() async {
    final fallbackCores = Platform.numberOfProcessors;
    if (Platform.isWindows) {
      final ffiSnap = _queryWindowsHardwareViaWin32(fallbackCores);
      if (ffiSnap != null) return ffiSnap;
    } else if (Platform.isAndroid || Platform.isLinux) {
      int totalBytes = 0;
      int freeBytes = 0;
      try {
        final memLines = await File('/proc/meminfo').readAsLines();
        for (final line in memLines) {
          if (line.startsWith('MemTotal:')) {
            final kb =
                int.tryParse(line.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
            totalBytes = kb * 1024;
          } else if (line.startsWith('MemAvailable:')) {
            final kb =
                int.tryParse(line.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
            freeBytes = kb * 1024;
          }
        }
      } catch (_) {}
      return _HostHardwareSnapshot(
        cpuName: Platform.isAndroid ? 'Android ARM64 SoC' : 'Linux Processor',
        cpuCores: fallbackCores,
        ramTotalBytes: totalBytes,
        ramFreeBytes: freeBytes,
        gpuDriverVersion: '',
      );
    }

    return _HostHardwareSnapshot(
      cpuName: Platform.operatingSystem,
      cpuCores: fallbackCores,
      ramTotalBytes: 0,
      ramFreeBytes: 0,
      gpuDriverVersion: '',
    );
  }

  static Future<_FfmpegCapabilities> _queryFfmpegCapabilities({
    required List<String> detectedGpuNames,
  }) async {
    if (Platform.isAndroid) {
      final caps = await AndroidMediaBridge.queryCodecCapabilities();
      final encoders = (caps?['hardwareEncoders'] as List?)
              ?.map((e) => e.toString())
              .where((e) => e.isNotEmpty)
              .toList() ??
          const <String>[];
      final avail = caps?['available'] == true;
      final sdkInt = (caps?['sdkInt'] as num?)?.toInt();
      return _FfmpegCapabilities(
        available: avail,
        ffprobeAvailable: true,
        libplaceboAvailable: false,
        versionLabel: sdkInt != null
            ? 'Android MediaCodec API $sdkInt'
            : 'Android MediaCodec',
        hardwareEncoders: encoders,
      );
    }

    String versionLabel = '未检测到 FFmpeg';
    bool available = false;
    bool ffprobeOk = false;
    bool libplaceboOk = false;
    final verifiedHwEncoders = <String>[];

    final vRes = await _runWithHardTimeout(
      InstalledRuntime.ffmpeg,
      const ['-version'],
      const Duration(seconds: 3),
    );
    if (vRes != null && vRes.exitCode == 0) {
      available = true;
      final firstLine = vRes.stdout.split(RegExp(r'\r?\n')).first.trim();
      final match = RegExp(r'ffmpeg version (\S+)').firstMatch(firstLine);
      versionLabel = match != null ? 'FFmpeg ${match.group(1)}' : firstLine;
    }

    if (available) {
      final filterRes = await _runWithHardTimeout(
        InstalledRuntime.ffmpeg,
        const ['-hide_banner', '-filters'],
        const Duration(seconds: 3),
      );
      if (filterRes != null && filterRes.exitCode == 0) {
        libplaceboOk = filterRes.stdout.contains('libplacebo');
      }

      final encRes = await _runWithHardTimeout(
        InstalledRuntime.ffmpeg,
        const ['-hide_banner', '-encoders'],
        const Duration(seconds: 3),
      );
      if (encRes != null && encRes.exitCode == 0) {
        final out = encRes.stdout;
        final gpuJoined = detectedGpuNames.join(' ').toLowerCase();
        final hasNvidia = gpuJoined.contains('nvidia');
        final hasIntel = gpuJoined.contains('intel');
        final hasAmd =
            gpuJoined.contains('amd') || gpuJoined.contains('radeon');

        final candidates = <String>[
          if (hasNvidia) ...['hevc_nvenc', 'h264_nvenc', 'av1_nvenc'],
          if (hasIntel) 'hevc_qsv',
          if (hasAmd) 'hevc_amf',
        ].where(out.contains).toList();

        // Run a real 1-frame 128x128 null smoke test per vendor candidate so old drivers
        // (e.g. NVENC API mismatch) never report false-positive hardware encoding.
        final probeResults = await Future.wait(
          candidates.map((enc) async {
            final smoke = await _runWithHardTimeout(
              InstalledRuntime.ffmpeg,
              [
                '-hide_banner',
                '-v', 'error',
                '-f', 'lavfi',
                '-i', 'color=c=black:s=256x256:r=30:d=0.05',
                '-frames:v', '1',
                '-pix_fmt', 'yuv420p',
                '-c:v', enc,
                '-f', 'null',
                '-',
              ],
              const Duration(seconds: 4),
            );
            return (enc, smoke != null && smoke.exitCode == 0);
          }),
        );
        for (final (enc, ok) in probeResults) {
          if (ok) verifiedHwEncoders.add(enc);
        }
      }
    }

    final pRes = await _runWithHardTimeout(
      InstalledRuntime.ffprobe,
      const ['-version'],
      const Duration(seconds: 3),
    );
    ffprobeOk = pRes != null && pRes.exitCode == 0;

    return _FfmpegCapabilities(
      available: available,
      ffprobeAvailable: ffprobeOk,
      libplaceboAvailable: libplaceboOk,
      versionLabel: versionLabel,
      hardwareEncoders: verifiedHwEncoders,
    );
  }
}

class _SafeProcResult {
  const _SafeProcResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
}

final class _WinMemoryStatusEx extends ffi.Struct {
  @ffi.Uint32()
  external int dwLength;

  @ffi.Uint32()
  external int dwMemoryLoad;

  @ffi.Uint64()
  external int ullTotalPhys;

  @ffi.Uint64()
  external int ullAvailPhys;

  @ffi.Uint64()
  external int ullTotalPageFile;

  @ffi.Uint64()
  external int ullAvailPageFile;

  @ffi.Uint64()
  external int ullTotalVirtual;

  @ffi.Uint64()
  external int ullAvailVirtual;

  @ffi.Uint64()
  external int ullAvailExtendedVirtual;
}

typedef _GlobalMemoryStatusExNative =
    ffi.Int32 Function(ffi.Pointer<_WinMemoryStatusEx>);
typedef _GlobalMemoryStatusExDart =
    int Function(ffi.Pointer<_WinMemoryStatusEx>);

typedef _RegGetValueWNative =
    ffi.Int32 Function(
      ffi.IntPtr,
      ffi.Pointer<Utf16>,
      ffi.Pointer<Utf16>,
      ffi.Uint32,
      ffi.Pointer<ffi.Uint32>,
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint32>,
    );
typedef _RegGetValueWDart =
    int Function(
      int,
      ffi.Pointer<Utf16>,
      ffi.Pointer<Utf16>,
      int,
      ffi.Pointer<ffi.Uint32>,
      ffi.Pointer<ffi.Void>,
      ffi.Pointer<ffi.Uint32>,
    );

/// Sub-millisecond native Win32 hardware probe (`kernel32.dll` + `advapi32.dll`),
/// replacing slow 10–25s PowerShell WMI/CIM queries with zero subprocesses.
_HostHardwareSnapshot? _queryWindowsHardwareViaWin32(int fallbackCores) {
  try {
    int ramTotal = 0;
    int ramFree = 0;
    String cpuName = '';
    String driverVersion = '';

    final kernel32 = ffi.DynamicLibrary.open('kernel32.dll');
    final globalMemFn = kernel32
        .lookupFunction<_GlobalMemoryStatusExNative, _GlobalMemoryStatusExDart>(
          'GlobalMemoryStatusEx',
        );

    final advapi32 = ffi.DynamicLibrary.open('advapi32.dll');
    final regGetValueFn = advapi32
        .lookupFunction<_RegGetValueWNative, _RegGetValueWDart>('RegGetValueW');

    String? readRegString(String subKey, String valueName) {
      return using<String?>((Arena arena) {
        const hkeyLocalMachine = 0x80000002;
        const rrfRtRegSz = 0x00000002;
        final subPtr = subKey.toNativeUtf16(allocator: arena);
        final valPtr = valueName.toNativeUtf16(allocator: arena);
        final bufBytes = 512;
        final dataPtr = arena<ffi.Uint8>(bufBytes);
        final sizePtr = arena<ffi.Uint32>()..value = bufBytes;

        final rc = regGetValueFn(
          hkeyLocalMachine,
          subPtr,
          valPtr,
          rrfRtRegSz,
          ffi.nullptr,
          dataPtr.cast<ffi.Void>(),
          sizePtr,
        );
        if (rc != 0) return null;
        return dataPtr.cast<Utf16>().toDartString().trim();
      });
    }

    using<void>((Arena arena) {
      final memPtr = arena<_WinMemoryStatusEx>();
      memPtr.ref.dwLength = ffi.sizeOf<_WinMemoryStatusEx>();
      if (globalMemFn(memPtr) != 0) {
        ramTotal = memPtr.ref.ullTotalPhys;
        ramFree = memPtr.ref.ullAvailPhys;
      }
    });

    cpuName = readRegString(
          r'HARDWARE\DESCRIPTION\System\CentralProcessor\0',
          'ProcessorNameString',
        ) ??
        'Windows x64 Processor';

    // Prefer discrete NVIDIA/AMD display adapter driver version from Display class registry
    const displayClassRoot =
        r'SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}';
    String fallbackDriver = '';
    for (int i = 0; i < 8; i++) {
      final sub = '$displayClassRoot\\${i.toString().padLeft(4, '0')}';
      final desc = readRegString(sub, 'DriverDesc');
      final ver = readRegString(sub, 'DriverVersion');
      if (ver == null || ver.isEmpty) continue;
      if (fallbackDriver.isEmpty) fallbackDriver = ver;
      final lower = (desc ?? '').toLowerCase();
      if (lower.contains('nvidia') ||
          lower.contains('amd') ||
          lower.contains('radeon')) {
        driverVersion = ver;
        break;
      }
    }
    if (driverVersion.isEmpty) driverVersion = fallbackDriver;

    return _HostHardwareSnapshot(
      cpuName: cpuName,
      cpuCores: fallbackCores,
      ramTotalBytes: ramTotal,
      ramFreeBytes: ramFree,
      gpuDriverVersion: driverVersion,
    );
  } catch (_) {
    return null;
  }
}

class _NvidiaSmiSnapshot {
  const _NvidiaSmiSnapshot({
    required this.gpuName,
    required this.totalBytes,
    required this.freeBytes,
    required this.driverVersion,
  });

  final String gpuName;
  final int totalBytes;
  final int freeBytes;
  final String driverVersion;
}

class _HostHardwareSnapshot {
  const _HostHardwareSnapshot({
    required this.cpuName,
    required this.cpuCores,
    required this.ramTotalBytes,
    required this.ramFreeBytes,
    required this.gpuDriverVersion,
  });

  final String cpuName;
  final int cpuCores;
  final int ramTotalBytes;
  final int ramFreeBytes;
  final String gpuDriverVersion;
}

class _FfmpegCapabilities {
  const _FfmpegCapabilities({
    required this.available,
    required this.ffprobeAvailable,
    required this.libplaceboAvailable,
    required this.versionLabel,
    required this.hardwareEncoders,
  });

  final bool available;
  final bool ffprobeAvailable;
  final bool libplaceboAvailable;
  final String versionLabel;
  final List<String> hardwareEncoders;
}
