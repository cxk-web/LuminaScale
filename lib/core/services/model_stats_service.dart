import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../ffi/lumina_ncnn_ffi.dart';
import '../models/media_models.dart';

/// Multi-dimensional capability profile & suitability metadata for each AI model.
class ModelCapabilityProfile {
  const ModelCapabilityProfile({
    required this.detailScore,
    required this.speedScore,
    required this.vramFriendlyScore,
    required this.suitabilityTags,
  });

  /// 0..100 texture/line sharpness & detail reconstruction capability
  final int detailScore;

  /// 0..100 inference throughput speed
  final int speedScore;

  /// 0..100 low-VRAM friendliness (higher = uses less VRAM)
  final int vramFriendlyScore;

  /// Short Chinese tags describing ideal use cases
  final List<String> suitabilityTags;

  int get overallScore =>
      ((detailScore * 0.45) + (speedScore * 0.30) + (vramFriendlyScore * 0.25))
          .round();
}

/// Persistent usage counter (`models_cache/model_usage_stats.json`) + structured
/// capability profiles for Model Hub histograms and telemetry.
class ModelStatsService {
  static Future<void> _ioQueue = Future<void>.value();
  static Map<String, int>? _memoryCache;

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

  static File _statsFile() {
    final dir = LuminaNcnnFfi.resolveModelsCacheDir();
    return File('$dir${Platform.pathSeparator}model_usage_stats.json');
  }

  static Future<Map<String, int>> loadUsageCounts() async {
    return _serialized(() async {
      if (_memoryCache != null) return Map<String, int>.from(_memoryCache!);
      final file = _statsFile();
      final bak = File('${file.path}.bak');
      Map<String, int>? parsed = await _tryParse(file);
      parsed ??= await _tryParse(bak);
      _memoryCache = parsed ?? <String, int>{};
      return Map<String, int>.from(_memoryCache!);
    });
  }

  static Future<Map<String, int>?> _tryParse(File file) async {
    try {
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      final out = <String, int>{};
      for (final entry in decoded.entries) {
        final v = entry.value;
        if (v is num && v.toInt() > 0) {
          out[entry.key] = v.toInt();
        }
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  static Future<void> recordUsage(String modelId, {int delta = 1}) async {
    if (modelId.isEmpty || delta <= 0) return;
    await _serialized(() async {
      final file = _statsFile();
      await file.parent.create(recursive: true);
      _memoryCache ??= await _tryParse(file) ??
          await _tryParse(File('${file.path}.bak')) ??
          <String, int>{};
      _memoryCache![modelId] = (_memoryCache![modelId] ?? 0) + delta;

      final encoded = const JsonEncoder.withIndent('  ').convert(_memoryCache);
      final tmp = File('${file.path}.tmp');
      final bakTmp = File('${file.path}.bak.tmp');
      final bak = File('${file.path}.bak');
      // Write validated snapshot to .bak first (never copying a potentially corrupted main file),
      // then atomically update the primary file.
      await bakTmp.writeAsString(encoded, flush: true);
      if (await bak.exists()) await bak.delete();
      await bakTmp.rename(bak.path);

      await tmp.writeAsString(encoded, flush: true);
      if (await file.exists()) await file.delete();
      await tmp.rename(file.path);
    });
  }

  /// Returns structured capability scores (0..100) and suitability tags for every
  /// built-in and custom model so Model Hub can render rich comparison histograms.
  static ModelCapabilityProfile profileFor(ModelEntryView m) {
    final preset = _knownProfiles[m.id];
    if (preset != null) return preset;

    // Auto-derive profile for user-imported custom models from size & category
    final mb = m.sizeBytes / (1024 * 1024);
    final vramFriendly = mb <= 4
        ? 92
        : mb <= 12
            ? 78
            : mb <= 35
                ? 58
                : 45;
    final speed = mb <= 4
        ? 90
        : mb <= 12
            ? 74
            : mb <= 35
                ? 55
                : 42;
    final detail = (m.qualityStars * 18 + 6).clamp(55, 96);
    final tags = switch (m.category) {
      'anime_sr' => const ['自定义动漫', '线条插画'],
      'rife_interp' => const ['自定义补帧', '视频流畅'],
      'shader' => const ['自定义着色器', '极速直出'],
      'demoire' => const ['1×去摩尔纹', '丝袜织物预处理'],
      _ => const ['自定义实拍', '通用超分'],
    };
    return ModelCapabilityProfile(
      detailScore: detail,
      speedScore: speed,
      vramFriendlyScore: vramFriendly,
      suitabilityTags: tags,
    );
  }

  static const Map<String, ModelCapabilityProfile> _knownProfiles = {
    'anime4k-v4': ModelCapabilityProfile(
      detailScore: 76,
      speedScore: 100,
      vramFriendlyScore: 100,
      suitabilityTags: ['动漫视频极速', '零权重336KB', '轻薄本首选'],
    ),
    'ultrasharp-4x': ModelCapabilityProfile(
      detailScore: 98,
      speedScore: 52,
      vramFriendlyScore: 55,
      suitabilityTags: ['实拍锐度王者', '老照片/壁纸', '建筑纹理'],
    ),
    'remacri-4x': ModelCapabilityProfile(
      detailScore: 95,
      speedScore: 52,
      vramFriendlyScore: 55,
      suitabilityTags: ['写实人像皮肤', '自然质感', '防塑料锐化'],
    ),
    'high-fidelity-4x': ModelCapabilityProfile(
      detailScore: 94,
      speedScore: 52,
      vramFriendlyScore: 55,
      suitabilityTags: ['商业产品图', '文字海报', '高保真还原'],
    ),
    'realplksr-4x': ModelCapabilityProfile(
      detailScore: 96,
      speedScore: 84,
      vramFriendlyScore: 82,
      suitabilityTags: ['新一代PLKSR大核', '提速2~3倍', '自然通透质感'],
    ),
    'ultramix-balanced-4x': ModelCapabilityProfile(
      detailScore: 92,
      speedScore: 54,
      vramFriendlyScore: 56,
      suitabilityTags: ['实拍+CG通吃', '画面均衡', '低伪影'],
    ),
    'realesrgan-x4plus': ModelCapabilityProfile(
      detailScore: 91,
      speedScore: 54,
      vramFriendlyScore: 58,
      suitabilityTags: ['官方实拍基准', '人像风景', '稳健通用'],
    ),
    'upscayl-lite-4x': ModelCapabilityProfile(
      detailScore: 84,
      speedScore: 94,
      vramFriendlyScore: 95,
      suitabilityTags: ['速度优先首选', '2.3MB低显存', '批量高细节'],
    ),
    'realesr-general-wdn-v3': ModelCapabilityProfile(
      detailScore: 85,
      speedScore: 93,
      vramFriendlyScore: 94,
      suitabilityTags: ['老照片去噪', '压缩图修复', '低显存高速'],
    ),
    '4x-nmkd-siax': ModelCapabilityProfile(
      detailScore: 96,
      speedScore: 50,
      vramFriendlyScore: 54,
      suitabilityTags: ['高压缩修复', '网图去伪影', '精细重建'],
    ),
    '4x-nomos8k-sc': ModelCapabilityProfile(
      detailScore: 97,
      speedScore: 49,
      vramFriendlyScore: 52,
      suitabilityTags: ['8K摄影纹理', '毛发织物', '旗舰质感'],
    ),
    '4x-lsdir': ModelCapabilityProfile(
      detailScore: 94,
      speedScore: 51,
      vramFriendlyScore: 54,
      suitabilityTags: ['复杂自然场景', '树叶草木', '细节均衡'],
    ),
    'realesr-animevideov3': ModelCapabilityProfile(
      detailScore: 87,
      speedScore: 92,
      vramFriendlyScore: 92,
      suitabilityTags: ['番剧动漫视频', '原生x2/x3/x4', '极速低显存'],
    ),
    'realesrgan-x4plus-anime': ModelCapabilityProfile(
      detailScore: 93,
      speedScore: 76,
      vramFriendlyScore: 78,
      suitabilityTags: ['二次元插画', '精锐线条', '6B轻巧高质'],
    ),
    'digital-art-4x': ModelCapabilityProfile(
      detailScore: 97,
      speedScore: 52,
      vramFriendlyScore: 55,
      suitabilityTags: ['厚涂CG立绘', '游戏原画', '笔触保留'],
    ),
    'realcugan-se': ModelCapabilityProfile(
      detailScore: 89,
      speedScore: 86,
      vramFriendlyScore: 88,
      suitabilityTags: ['B站动漫线条', '原生三档', '防油画涂抹'],
    ),
    'realcugan-pro': ModelCapabilityProfile(
      detailScore: 95,
      speedScore: 80,
      vramFriendlyScore: 84,
      suitabilityTags: ['动漫原画旗舰', '细腻阴影', '降噪保锐'],
    ),
    'waifu2x-cunet': ModelCapabilityProfile(
      detailScore: 92,
      speedScore: 88,
      vramFriendlyScore: 92,
      suitabilityTags: ['黑白漫画线稿', '去网点去噪', '老番修复'],
    ),
    'rife-v4.26': ModelCapabilityProfile(
      detailScore: 99,
      speedScore: 80,
      vramFriendlyScore: 80,
      suitabilityTags: ['新一代光流旗舰', '大位移防鬼影', '支持Ensemble'],
    ),
    'rife-v4.25': ModelCapabilityProfile(
      detailScore: 98,
      speedScore: 82,
      vramFriendlyScore: 80,
      suitabilityTags: ['5级金字塔光流', '实拍动漫全能', '支持Ensemble'],
    ),
    'rife-v4.25-lite': ModelCapabilityProfile(
      detailScore: 93,
      speedScore: 90,
      vramFriendlyScore: 86,
      suitabilityTags: ['新一代极速补帧', '4K长视频', '低显存占用'],
    ),
    'rife-v4.6': ModelCapabilityProfile(
      detailScore: 96,
      speedScore: 84,
      vramFriendlyScore: 82,
      suitabilityTags: ['视频光流补帧', '2x/3x/4x丝滑', '切镜防鬼影'],
    ),
    'rife-v4': ModelCapabilityProfile(
      detailScore: 86,
      speedScore: 92,
      vramFriendlyScore: 88,
      suitabilityTags: ['轻量极速补帧', '短视频流畅', '低显存占用'],
    ),
    '1x-fatality-restore': ModelCapabilityProfile(
      detailScore: 93,
      speedScore: 60,
      vramFriendlyScore: 62,
      suitabilityTags: ['1×超分前清理', '丝袜/织物去噪', '直连即装'],
    ),
    'esdnet-uhdm-demoire': ModelCapabilityProfile(
      detailScore: 98,
      speedScore: 78,
      vramFriendlyScore: 76,
      suitabilityTags: ['ESDNet 4K去摩尔纹', '曲面丝袜网眼', '支持自导权重'],
    ),
  };
}
