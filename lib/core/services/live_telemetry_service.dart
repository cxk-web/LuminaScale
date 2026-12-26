import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

/// Live real-time snapshot of CPU, GPU, temperature, VRAM, and RAM telemetry.
class HardwareTelemetrySample {
  const HardwareTelemetrySample({
    required this.cpuPercent,
    required this.ramUsedBytes,
    required this.ramTotalBytes,
    this.gpuPercent,
    this.gpuTempC,
    this.vramUsedBytes,
    this.vramTotalBytes,
  });

  final double cpuPercent;
  final int ramUsedBytes;
  final int ramTotalBytes;
  final double? gpuPercent;
  final int? gpuTempC;
  final int? vramUsedBytes;
  final int? vramTotalBytes;

  double get ramPercent =>
      ramTotalBytes > 0 ? (ramUsedBytes / ramTotalBytes * 100.0).clamp(0, 100) : 0;

  double get ramUsedGb => ramUsedBytes / (1024 * 1024 * 1024);
  double get ramTotalGb => ramTotalBytes / (1024 * 1024 * 1024);
  double get vramUsedGb =>
      vramUsedBytes != null ? vramUsedBytes! / (1024 * 1024 * 1024) : 0;
  double get vramTotalGb =>
      vramTotalBytes != null ? vramTotalBytes! / (1024 * 1024 * 1024) : 0;
}

final class _FileTime extends ffi.Struct {
  @ffi.Uint32()
  external int dwLowDateTime;

  @ffi.Uint32()
  external int dwHighDateTime;
}

final class _MemoryStatusEx extends ffi.Struct {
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

typedef _GetSystemTimesNative =
    ffi.Int32 Function(
      ffi.Pointer<_FileTime>,
      ffi.Pointer<_FileTime>,
      ffi.Pointer<_FileTime>,
    );
typedef _GetSystemTimesDart =
    int Function(
      ffi.Pointer<_FileTime>,
      ffi.Pointer<_FileTime>,
      ffi.Pointer<_FileTime>,
    );

typedef _GlobalMemExNative = ffi.Int32 Function(ffi.Pointer<_MemoryStatusEx>);
typedef _GlobalMemExDart = int Function(ffi.Pointer<_MemoryStatusEx>);

/// Lightweight periodic live hardware telemetry sampler (~0.02ms Win32 CPU/RAM +
/// non-blocking async nvidia-smi GPU%/temp/VRAM with adaptive active/idle cadence).
class LiveHardwareTelemetryController {
  LiveHardwareTelemetryController({
    this.onSample,
    this.interval = const Duration(seconds: 2),
    this.idleInterval = const Duration(seconds: 5),
    this.preferredGpuName,
  });

  final void Function(HardwareTelemetrySample sample)? onSample;
  final Duration interval;
  final Duration idleInterval;
  String? preferredGpuName;

  /// Reactive notifier for localized UI listeners (avoids root page rebuilds every tick).
  final ValueNotifier<HardwareTelemetrySample?> sampleNotifier =
      ValueNotifier<HardwareTelemetrySample?>(null);

  Timer? _timer;
  Process? _activeProc;
  bool _disposed = false;
  bool _sampling = false;
  bool _highFrequency = false;
  int? _prevIdle;
  int? _prevKernel;
  int? _prevUser;
  bool _nvidiaSmiMissing = false;

  _GetSystemTimesDart? _getSystemTimes;
  _GlobalMemExDart? _globalMemEx;

  Duration get _currentInterval => _highFrequency ? interval : idleInterval;

  /// Switches between active processing cadence (2s) and calm idle cadence (5s).
  void setHighFrequency(bool active) {
    if (_disposed || _highFrequency == active) return;
    _highFrequency = active;
    if (_timer != null) {
      _timer?.cancel();
      _timer = Timer.periodic(_currentInterval, (_) => _pollOnce());
      if (active) unawaited(_pollOnce());
    }
  }

  void start() {
    if (_disposed || _timer != null) return;
    _initWin32();
    // Seed initial CPU ticks immediately, then poll on adaptive interval
    _readWin32CpuPercent();
    _pollOnce();
    _timer = Timer.periodic(_currentInterval, (_) => _pollOnce());
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    _activeProc?.kill(ProcessSignal.sigkill);
    _activeProc = null;
    sampleNotifier.dispose();
  }

  /// Triggers an immediate off-cycle telemetry poll (e.g. right after releasing VRAM/RAM).
  void refreshNow() {
    if (_disposed) return;
    unawaited(_pollOnce());
  }

  void _initWin32() {
    if (!Platform.isWindows) return;
    try {
      final k32 = ffi.DynamicLibrary.open('kernel32.dll');
      _getSystemTimes = k32
          .lookupFunction<_GetSystemTimesNative, _GetSystemTimesDart>(
        'GetSystemTimes',
      );
      _globalMemEx = k32
          .lookupFunction<_GlobalMemExNative, _GlobalMemExDart>(
        'GlobalMemoryStatusEx',
      );
    } catch (_) {}
  }

  static int _ftToInt(_FileTime ft) =>
      ((ft.dwHighDateTime & 0xFFFFFFFF) << 32) | (ft.dwLowDateTime & 0xFFFFFFFF);

  double _readWin32CpuPercent() {
    final fn = _getSystemTimes;
    if (fn == null) return 0;
    return using<double>((Arena arena) {
      final idlePtr = arena<_FileTime>();
      final kernelPtr = arena<_FileTime>();
      final userPtr = arena<_FileTime>();
      if (fn(idlePtr, kernelPtr, userPtr) == 0) return 0;

      final idle = _ftToInt(idlePtr.ref);
      final kernel = _ftToInt(kernelPtr.ref);
      final user = _ftToInt(userPtr.ref);

      final pIdle = _prevIdle;
      final pKernel = _prevKernel;
      final pUser = _prevUser;
      _prevIdle = idle;
      _prevKernel = kernel;
      _prevUser = user;

      if (pIdle == null || pKernel == null || pUser == null) return 0;
      final dIdle = idle - pIdle;
      final dTotal = (kernel - pKernel) + (user - pUser);
      if (dTotal <= 0) return 0;
      return ((dTotal - dIdle) / dTotal * 100.0).clamp(0.0, 100.0);
    });
  }

  (int used, int total) _readWin32Ram() {
    final fn = _globalMemEx;
    if (fn == null) return (0, 0);
    return using<(int, int)>((Arena arena) {
      final ptr = arena<_MemoryStatusEx>();
      ptr.ref.dwLength = ffi.sizeOf<_MemoryStatusEx>();
      if (fn(ptr) == 0) return (0, 0);
      final total = ptr.ref.ullTotalPhys;
      final avail = ptr.ref.ullAvailPhys;
      final used = total > avail ? total - avail : 0;
      return (used, total);
    });
  }

  Future<(double? gpuPct, int? tempC, int? vramUsed, int? vramTotal)>
      _queryGpuTelemetry() async {
    if (_nvidiaSmiMissing || (!Platform.isWindows && !Platform.isLinux)) {
      return (null, null, null, null);
    }
    Process? proc;
    try {
      proc = await Process.start('nvidia-smi', const [
        '--query-gpu=name,utilization.gpu,temperature.gpu,memory.used,memory.total',
        '--format=csv,noheader,nounits',
      ]);
      _activeProc = proc;
      if (_disposed) {
        proc.kill(ProcessSignal.sigkill);
        return (null, null, null, null);
      }
      await proc.stdin.close().catchError((_) {});
      final outFuture = proc.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .join();
      final errFuture = proc.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .join();
      final rc = await proc.exitCode.timeout(const Duration(milliseconds: 1500));
      final out = await outFuture;
      await errFuture;
      if (rc != 0) return (null, null, null, null);
      final lines = out
          .split(RegExp(r'\r?\n'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      if (lines.isEmpty) return (null, null, null, null);
      final pref = (preferredGpuName ?? '').trim().toLowerCase();
      String chosen = pref.isEmpty ? lines.first : '';
      if (pref.isNotEmpty) {
        for (final l in lines) {
          final name = l.split(',').first.trim().toLowerCase();
          if (name == pref) {
            chosen = l;
            break;
          }
        }
      }
      final parts = chosen.split(',').map((e) => e.trim()).toList();
      if (parts.length < 5) return (null, null, null, null);
      final util = double.tryParse(parts[1]);
      final temp = double.tryParse(parts[2])?.round();
      final usedMb = double.tryParse(parts[3]);
      final totalMb = double.tryParse(parts[4]);
      return (
        util,
        temp,
        usedMb != null ? (usedMb * 1024 * 1024).round() : null,
        totalMb != null ? (totalMb * 1024 * 1024).round() : null,
      );
    } on TimeoutException {
      proc?.kill(ProcessSignal.sigkill);
      if (proc != null) {
        await proc.exitCode
            .timeout(const Duration(milliseconds: 300), onTimeout: () => -1);
      }
      return (null, null, null, null);
    } on ProcessException {
      _nvidiaSmiMissing = true;
      return (null, null, null, null);
    } catch (_) {
      return (null, null, null, null);
    } finally {
      if (_activeProc == proc) _activeProc = null;
    }
  }

  Future<void> _pollOnce() async {
    if (_disposed || _sampling) return;
    _sampling = true;
    try {
      double cpu = 0;
      int ramUsed = 0;
      int ramTotal = 0;

      if (Platform.isWindows) {
        cpu = _readWin32CpuPercent();
        final ram = _readWin32Ram();
        ramUsed = ram.$1;
        ramTotal = ram.$2;
      } else if (Platform.isAndroid || Platform.isLinux) {
        try {
          final lines = await File('/proc/meminfo').readAsLines();
          int avail = 0;
          for (final l in lines) {
            if (l.startsWith('MemTotal:')) {
              ramTotal =
                  (int.tryParse(l.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0) *
                      1024;
            } else if (l.startsWith('MemAvailable:')) {
              avail =
                  (int.tryParse(l.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0) *
                      1024;
            }
          }
          ramUsed = ramTotal > avail ? ramTotal - avail : 0;
        } catch (_) {}
      }

      final gpu = await _queryGpuTelemetry();
      if (_disposed) return;

      final sample = HardwareTelemetrySample(
        cpuPercent: cpu,
        ramUsedBytes: ramUsed,
        ramTotalBytes: ramTotal,
        gpuPercent: gpu.$1,
        gpuTempC: gpu.$2,
        vramUsedBytes: gpu.$3,
        vramTotalBytes: gpu.$4,
      );
      sampleNotifier.value = sample;
      onSample?.call(sample);
    } finally {
      _sampling = false;
    }
  }
}
