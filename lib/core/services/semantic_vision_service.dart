import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../ffi/lumina_ncnn_ffi.dart';

typedef _SemLoadNative =
    ffi.Int32 Function(ffi.Pointer<Utf8> paramPath, ffi.Pointer<Utf8> binPath);
typedef _SemLoadDart =
    int Function(ffi.Pointer<Utf8> paramPath, ffi.Pointer<Utf8> binPath);

typedef _SemEncodeNative =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Uint8> rgb256,
      ffi.Int32 width,
      ffi.Int32 height,
      ffi.Pointer<ffi.Float> outEmbedding,
      ffi.Int32 maxDim,
    );
typedef _SemEncodeDart =
    int Function(
      ffi.Pointer<ffi.Uint8> rgb256,
      int width,
      int height,
      ffi.Pointer<ffi.Float> outEmbedding,
      int maxDim,
    );

/// Zero-shot visual semantic prediction produced by MobileCLIP2-S0 inside `lumina_ncnn`.
class SemanticVisionResult {
  const SemanticVisionResult({
    required this.bestClass,
    required this.bestClassProb,
    required this.animeProb,
    required this.animeLogit,
    required this.classProbs,
    required this.maxPhotoSim,
    required this.maxAnimeSim,
    this.sampledFrames = 1,
    this.animeClasses = defaultAnimeClasses,
  });

  static const Set<String> defaultAnimeClasses = {
    'anime_cel',
    'anime_painterly',
    'anime_manga',
    'anime_ai_art',
    'anime_background',
  };

  final String bestClass;
  final double bestClassProb;
  final double animeProb;
  final double animeLogit;
  final Map<String, double> classProbs;
  final double maxPhotoSim;
  final double maxAnimeSim;
  final int sampledFrames;
  final Set<String> animeClasses;

  double probOf(String cls) => classProbs[cls] ?? 0.0;

  /// Summed probability across all non-manga anime classes (derived dynamically
  /// from the prompt bank's `anime_indices`).
  double get nonMangaAnimeProb {
    double sum = 0.0;
    for (final cls in animeClasses) {
      if (cls != 'anime_manga') {
        sum += classProbs[cls] ?? 0.0;
      }
    }
    return sum.clamp(0.0, 1.0);
  }

  /// Robust multi-point aggregation across multiple sampled video frames (e.g.
  /// 10%/30%/50%/70%/90%). Uses confidence-weighted class averaging and
  /// median-guarded domain margin consensus so a single opening title card,
  /// black fade, or anomalous bumper frame cannot skew the whole-video routing.
  static SemanticVisionResult? aggregate(List<SemanticVisionResult> results) {
    if (results.isEmpty) return null;
    if (results.length == 1) return results.first;

    final classWeights = <String, double>{};
    final unionAnimeClasses = <String>{};
    double totalWeight = 0.0;
    double weightedLogit = 0.0;
    double weightedRawDelta = 0.0;
    final logits = <double>[];
    final rawDeltas = <double>[];
    final photoSims = <double>[];
    final animeSims = <double>[];
    bool hasSimValues = false;

    for (final r in results) {
      unionAnimeClasses.addAll(r.animeClasses);
      final w = 0.4 + 0.6 * r.bestClassProb.clamp(0.0, 1.0);
      totalWeight += w;
      weightedLogit += w * r.animeLogit;
      logits.add(r.animeLogit);
      photoSims.add(r.maxPhotoSim);
      animeSims.add(r.maxAnimeSim);
      final hasSim = r.maxPhotoSim != 0.0 || r.maxAnimeSim != 0.0;
      if (hasSim) hasSimValues = true;
      final rawDelta = hasSim
          ? (r.maxAnimeSim - r.maxPhotoSim) * 100.0
          : r.animeLogit;
      rawDeltas.add(rawDelta);
      weightedRawDelta += w * rawDelta;
      r.classProbs.forEach((cls, prob) {
        classWeights[cls] = (classWeights[cls] ?? 0.0) + w * prob;
      });
    }

    final normalizedProbs = <String, double>{};
    double probSum = 0.0;
    classWeights.forEach((cls, val) {
      final p = totalWeight > 0 ? val / totalWeight : 0.0;
      normalizedProbs[cls] = p;
      probSum += p;
    });
    if (probSum > 1e-6) {
      normalizedProbs.updateAll((_, v) => v / probSum);
    }

    String bestClass = results.first.bestClass;
    double bestProb = -1.0;
    normalizedProbs.forEach((cls, p) {
      if (p > bestProb) {
        bestProb = p;
        bestClass = cls;
      }
    });

    double medianOf(List<double> values) {
      final sorted = List<double>.from(values)..sort();
      final mid = sorted.length ~/ 2;
      return sorted.length.isOdd
          ? sorted[mid]
          : 0.5 * (sorted[mid - 1] + sorted[mid]);
    }

    final meanLogit = totalWeight > 0 ? weightedLogit / totalWeight : 0.0;
    final robustLogit = (0.55 * medianOf(logits) + 0.45 * meanLogit)
        .clamp(-5.0, 5.0);
    final meanRawDelta = totalWeight > 0 ? weightedRawDelta / totalWeight : 0.0;
    final robustRawDelta = hasSimValues
        ? (0.55 * medianOf(rawDeltas) + 0.45 * meanRawDelta)
        : robustLogit;
    final animeProb = (1.0 / (1.0 + math.exp(-robustRawDelta.clamp(-20.0, 20.0))))
        .clamp(0.0, 1.0);

    return SemanticVisionResult(
      bestClass: bestClass,
      bestClassProb: bestProb.clamp(0.0, 1.0),
      animeProb: animeProb,
      animeLogit: robustLogit,
      classProbs: normalizedProbs,
      maxPhotoSim: medianOf(photoSims),
      maxAnimeSim: medianOf(animeSims),
      sampledFrames: results.length,
      animeClasses: unionAnimeClasses.isEmpty
          ? defaultAnimeClasses
          : Set<String>.unmodifiable(unionAnimeClasses),
    );
  }
}

class _PromptBank {
  const _PromptBank({
    required this.dim,
    required this.classes,
    required this.photoIndices,
    required this.animeIndices,
    required this.vectors,
  });

  final int dim;
  final List<String> classes;
  final List<int> photoIndices;
  final List<int> animeIndices;
  final List<Float32List> vectors;
}

/// Process-wide zero-shot semantic vision classifier backed by native C++ `ncnn`
/// (`MobileCLIP2-S0` FP16 on CPU SIMD — zero GPU VRAM, ~32ms/image, 0.99999 ONNX parity).
///
/// Runs cleanly inside worker Isolates as well as the main isolate; gracefully
/// returns `null` when the model or native library is absent so physical-only
/// fallback remains 100% functional.
class SemanticVisionService {
  static bool enabled = true;
  static const int _embeddingDim = 512;
  static const double _logitScale = 100.0;

  static bool _initAttempted = false;
  static bool _available = false;
  static _SemEncodeDart? _encodeFn;
  static _PromptBank? _bank;

  /// Explicitly resolves the `semantic-mobileclip2-s0` model directory if installed.
  static Directory? resolveModelDir() {
    final cacheDir = LuminaNcnnFfi.resolveModelsCacheDir();
    final candidates = <String>[
      '$cacheDir${Platform.pathSeparator}semantic-mobileclip2-s0',
      '${Directory.current.path}${Platform.pathSeparator}models_cache${Platform.pathSeparator}semantic-mobileclip2-s0',
    ];
    for (final c in candidates) {
      final dir = Directory(c);
      if (File('${dir.path}${Platform.pathSeparator}vision.param').existsSync() &&
          File('${dir.path}${Platform.pathSeparator}vision.bin').existsSync() &&
          File('${dir.path}${Platform.pathSeparator}prompts.json').existsSync()) {
        return dir;
      }
    }
    return null;
  }

  static bool _ensureReady() {
    if (!enabled) return false;
    if (_initAttempted) return _available;
    _initAttempted = true;
    try {
      final libPath = LuminaNcnnFfi.resolveNativeLibraryPath();
      final modelDir = resolveModelDir();
      if (libPath == null || modelDir == null) {
        _available = false;
        return false;
      }

      // Load precomputed multi-prompt 512D anchor matrix (~55 KB JSON)
      final promptFile = File(
        '${modelDir.path}${Platform.pathSeparator}prompts.json',
      );
      final raw =
          jsonDecode(promptFile.readAsStringSync()) as Map<String, dynamic>;
      final dim = (raw['dim'] as num?)?.toInt() ?? _embeddingDim;
      final classes = (raw['classes'] as List).map((e) => e.toString()).toList();
      final photoIndices = (raw['photo_indices'] as List)
          .map((e) => (e as num).toInt())
          .toList();
      final animeIndices = (raw['anime_indices'] as List)
          .map((e) => (e as num).toInt())
          .toList();
      final embMap = (raw['embeddings'] as Map).cast<String, dynamic>();
      final vectors = <Float32List>[];
      for (final c in classes) {
        final list = (embMap[c] as List).map((e) => (e as num).toDouble()).toList();
        if (list.length != dim) {
          _available = false;
          return false;
        }
        vectors.add(Float32List.fromList(list));
      }

      final dylib = ffi.DynamicLibrary.open(libPath);
      final loadFn = dylib.lookupFunction<_SemLoadNative, _SemLoadDart>(
        'lumina_semantic_load',
      );
      final encodeFn = dylib.lookupFunction<_SemEncodeNative, _SemEncodeDart>(
        'lumina_semantic_encode_rgb256',
      );

      final paramStr =
          '${modelDir.path}${Platform.pathSeparator}vision.param';
      final binStr = '${modelDir.path}${Platform.pathSeparator}vision.bin';
      final paramPtr = paramStr.toNativeUtf8();
      final binPtr = binStr.toNativeUtf8();
      try {
        final rc = loadFn(paramPtr, binPtr);
        if (rc != 0) {
          _available = false;
          return false;
        }
      } finally {
        calloc.free(paramPtr);
        calloc.free(binPtr);
      }

      _bank = _PromptBank(
        dim: dim,
        classes: classes,
        photoIndices: photoIndices,
        animeIndices: animeIndices,
        vectors: vectors,
      );
      _encodeFn = encodeFn;
      _available = true;
      return true;
    } catch (_) {
      _available = false;
      return false;
    }
  }

  /// Synchronous zero-shot classification on an already-decoded RGB24 frame
  /// (intended to run inside `SmartRecommenderService`'s worker `Isolate.run`).
  static SemanticVisionResult? classifyRgbSync(
    Uint8List rgbBytes,
    int width,
    int height,
  ) {
    if (!_ensureReady()) return null;
    final encodeFn = _encodeFn;
    final bank = _bank;
    if (encodeFn == null || bank == null) return null;
    final expectedBytes = width * height * 3;
    if (rgbBytes.length < expectedBytes) return null;

    final inPtr = calloc<ffi.Uint8>(expectedBytes);
    final outPtr = calloc<ffi.Float>(bank.dim);
    try {
      inPtr.asTypedList(expectedBytes).setRange(0, expectedBytes, rgbBytes);
      final dim = encodeFn(inPtr, width, height, outPtr, bank.dim);
      if (dim != bank.dim) return null;

      final emb = outPtr.asTypedList(dim);
      final n = bank.classes.length;
      final sims = List<double>.filled(n, 0.0);
      double maxSim = -1e9;
      double maxPhoto = -1e9;
      double maxAnime = -1e9;
      int bestIdx = 0;

      for (int c = 0; c < n; c++) {
        final w = bank.vectors[c];
        double dot = 0.0;
        for (int i = 0; i < dim; i++) {
          dot += w[i] * emb[i];
        }
        sims[c] = dot;
        if (dot > maxSim) {
          maxSim = dot;
          bestIdx = c;
        }
      }
      for (final i in bank.photoIndices) {
        if (sims[i] > maxPhoto) maxPhoto = sims[i];
      }
      for (final i in bank.animeIndices) {
        if (sims[i] > maxAnime) maxAnime = sims[i];
      }

      // Standard CLIP temperature softmax (T = 100) for per-class probabilities
      final exps = List<double>.filled(n, 0.0);
      double expSum = 0.0;
      for (int c = 0; c < n; c++) {
        final e = math.exp((sims[c] - maxSim) * _logitScale);
        exps[c] = e;
        expSum += e;
      }
      final probs = <String, double>{};
      for (int c = 0; c < n; c++) {
        final p = expSum > 0 ? exps[c] / expSum : 0.0;
        probs[bank.classes[c]] = p;
      }
      // Domain-balanced binary score via max-similarity margin (invariant to
      // asymmetric photo vs anime class counts and immune to overlapping-class gang-up).
      final simDelta = (maxAnime - maxPhoto) * _logitScale;
      final animeLogit = simDelta.clamp(-5.0, 5.0);
      final animeProb = (1.0 / (1.0 + math.exp(-simDelta.clamp(-20.0, 20.0))))
          .clamp(0.0, 1.0);
      final animeClassSet = Set<String>.unmodifiable({
        for (final i in bank.animeIndices) bank.classes[i],
      });

      return SemanticVisionResult(
        bestClass: bank.classes[bestIdx],
        bestClassProb: expSum > 0 ? exps[bestIdx] / expSum : 0.0,
        animeProb: animeProb,
        animeLogit: animeLogit,
        classProbs: probs,
        maxPhotoSim: maxPhoto,
        maxAnimeSim: maxAnime,
        animeClasses: animeClassSet,
      );
    } catch (_) {
      return null;
    } finally {
      calloc.free(inPtr);
      calloc.free(outPtr);
    }
  }
}
