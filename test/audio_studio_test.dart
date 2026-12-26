import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lumina_scale/core/services/audio_studio_service.dart';
import 'package:lumina_scale/core/theme/lumina_theme.dart';
import 'package:lumina_scale/features/workbench/workbench_page.dart';

/// Computes RMS level in dBFS for a WAV/audio file via lightweight FFmpeg s16le decode.
Future<double> _measureBandRmsDb(String path, {int? hpHz, int? lpHz}) async {
  final filters = <String>[
    if (hpHz != null) 'highpass=f=$hpHz:p=2',
    if (lpHz != null) 'lowpass=f=$lpHz:p=2',
  ];
  final proc = await Process.run(
    'ffmpeg',
    [
      '-v', 'error',
      '-i', path,
      '-vn',
      '-ac', '1',
      '-ar', '16000',
      if (filters.isNotEmpty) ...['-af', filters.join(',')],
      '-f', 's16le',
      '-',
    ],
    stdoutEncoding: null,
  );
  if (proc.exitCode != 0) throw StateError('rms probe failed: ${proc.stderr}');
  final bytes = proc.stdout as List<int>;
  final raw = Uint8List.fromList(bytes);
  final samples = Int16List.view(raw.buffer, raw.offsetInBytes, raw.length ~/ 2);
  double sumSq = 0.0;
  for (int i = 0; i < samples.length; i++) {
    final s = samples[i] / 32768.0;
    sumSq += s * s;
  }
  final rms = samples.isEmpty ? 1e-6 : math.sqrt(sumSq / samples.length);
  return 20.0 * math.log(math.max(rms, 1e-6)) / math.ln10;
}

void main() {
  test('AudioStudioService: GPU Kim_Vocal_2 AI separation, RNNoise denoise, audible Re-Mix, loudnorm SR guard & preview E2E', () async {
    final dir = await Directory.systemTemp.createTemp('lumina_audio_e2e_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final sep = Platform.pathSeparator;
    final srcVideo = '${dir.path}${sep}sample_music_video.mp4';

    // Generate 3s stereo video with strong 60Hz bass + 440Hz/1100Hz/2600Hz vibrato vocal harmonics + 50Hz hum
    final gen = await Process.run('ffmpeg', [
      '-y', '-v', 'error',
      '-f', 'lavfi', '-i', 'testsrc2=s=160x120:r=24:d=3.0',
      '-f', 'lavfi', '-i',
      'aevalsrc=0.28*sin(2*PI*60*t)+0.25*sin(2*PI*(320+15*sin(2*PI*5*t))*t)+0.18*sin(2*PI*960*t)+0.12*sin(2*PI*2400*t)'
      '|0.28*sin(2*PI*60*t)+0.25*sin(2*PI*(320+15*sin(2*PI*5*t))*t)+0.18*sin(2*PI*960*t)+0.12*sin(2*PI*2400*t):s=44100:d=3.0',
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
      '-c:a', 'aac', '-b:a', '192k',
      srcVideo,
    ]);
    expect(gen.exitCode, 0, reason: 'ffmpeg audio fixture failed: ${gen.stderr}');

    final service = AudioStudioService();
    final caps = await service.probeCapabilities();
    expect(caps.hasAiVocalSeparator, isTrue, reason: 'Kim_Vocal_2.onnx + ORT GPU should be available locally');
    expect(caps.hasRnnoise, isTrue, reason: 'RNNoise sh.rnnn should be available locally');

    // 1. Probe video directly -> detects video-stripped audio spec
    final spec = await service.probeAudioSource(srcVideo);
    expect(spec.isFromVideo, isTrue);
    expect(spec.codecName, 'aac');
    expect(spec.sampleRate, 44100);
    expect(spec.channels, 2);

    // 2. Waveform peaks extraction
    final peaks = await service.extractWaveformPeaks(srcVideo, barCount: 120);
    expect(peaks.length, 120);
    expect(peaks.every((v) => v >= 0.05 && v <= 1.0), isTrue);

    // 3. Lossless audio stripping from video (-vn -c:a copy)
    final stripRes = await service.processAudioTask(
      media: spec,
      settings: AudioStudioSettings(
        mode: AudioProcessingMode.extractOnly,
        outputFormat: AudioOutputFormat.copy,
        outputDir: dir.path,
      ),
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    expect(stripRes.usedStreamCopy, isTrue);
    expect(stripRes.outputPaths.first.endsWith('.m4a'), isTrue);
    final strippedProbe = await service.probeAudioSource(stripRes.outputPaths.first);
    expect(strippedProbe.codecName, 'aac');

    // 4. RNNoise neural denoise + 100Hz low-cut + gain-compensated clarity + EBU R128 + 48kHz SoXR + trim
    final enhRes = await service.processAudioTask(
      media: spec,
      settings: AudioStudioSettings(
        mode: AudioProcessingMode.enhance,
        denoiseLevel: AudioDenoiseLevel.medium,
        lowCutHz: 100,
        clarityBoost: 0.65,
        declickEnabled: true,
        deesserEnabled: true,
        loudnessNormEnabled: true,
        targetLufs: -14.0,
        upsample48k: true,
        trimStartFrac: 0.20,
        trimEndFrac: 0.70,
        outputFormat: AudioOutputFormat.flac,
        outputDir: dir.path,
      ),
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    expect(enhRes.usedRnnoise, isTrue);
    final enhProbe = await service.probeAudioSource(enhRes.outputPaths.first);
    expect(enhProbe.codecName, 'flac');
    expect(enhProbe.sampleRate, 48000);
    expect(enhProbe.durationSecs, closeTo(1.5, 0.25));
    // Verify low-cut genuinely attenuated 60Hz bass relative to source
    final origBass = await _measureBandRmsDb(srcVideo, lpHz: 90);
    final enhBass = await _measureBandRmsDb(enhRes.outputPaths.first, lpHz: 90);
    expect(origBass - enhBass, greaterThan(6.0));

    // 4b. Verify loudnorm WITHOUT upsample48k preserves 44100 Hz (does NOT balloon to 192 kHz!)
    final lnRes = await service.processAudioTask(
      media: spec,
      settings: AudioStudioSettings(
        mode: AudioProcessingMode.enhance,
        loudnessNormEnabled: true,
        targetLufs: -16.0,
        upsample48k: false,
        outputFormat: AudioOutputFormat.flac,
        outputDir: dir.path,
      ),
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    final lnProbe = await service.probeAudioSource(lnRes.outputPaths.first);
    expect(lnProbe.sampleRate, 44100);

    // 5. Real GPU AI dual-track split (Kim_Vocal_2.onnx) -> verify genuine >20 dB bass separation!
    final splitRes = await service.processAudioTask(
      media: spec,
      settings: AudioStudioSettings(
        mode: AudioProcessingMode.splitDualTrack,
        outputFormat: AudioOutputFormat.wav,
        outputDir: dir.path,
      ),
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    expect(splitRes.usedAiSeparator, isTrue);
    expect(splitRes.outputPaths.length, 2);
    final vocBass = await _measureBandRmsDb(splitRes.outputPaths[0], lpHz: 110);
    final instBass = await _measureBandRmsDb(splitRes.outputPaths[1], lpHz: 110);
    expect(instBass - vocBass, greaterThan(20.0));

    // 6. Independent Vocal / Accompaniment AI Re-Mix: verify contrasting gain settings produce real >10 dB shift!
    final remixVocUp = await service.processAudioTask(
      media: spec,
      settings: AudioStudioSettings(
        mode: AudioProcessingMode.remixTracks,
        vocalGainDb: 6.0,
        accompanimentGainDb: -18.0,
        outputFormat: AudioOutputFormat.wav,
        outputDir: dir.path,
      ),
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    final remixInstUp = await service.processAudioTask(
      media: spec,
      settings: AudioStudioSettings(
        mode: AudioProcessingMode.remixTracks,
        vocalGainDb: -18.0,
        accompanimentGainDb: 6.0,
        outputFormat: AudioOutputFormat.mp3,
        outputDir: dir.path,
      ),
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    expect(remixVocUp.usedAiSeparator, isTrue);
    expect(remixInstUp.usedAiSeparator, isTrue);
    final bassWhenInstMuted = await _measureBandRmsDb(remixVocUp.outputPaths.first, lpHz: 110);
    final bassWhenInstBoosted = await _measureBandRmsDb(remixInstUp.outputPaths.first, lpHz: 110);
    expect(bassWhenInstBoosted - bassWhenInstMuted, greaterThan(15.0));

    // 7. Fast 12s live audition preview rendering
    final previewPath = '${dir.path}${sep}audition_preview.wav';
    final prevRes = await service.renderAuditionPreview(
      media: spec,
      settings: AudioStudioSettings(
        mode: AudioProcessingMode.extractVocals,
        denoiseLevel: AudioDenoiseLevel.light,
        outputDir: dir.path,
      ),
      previewOutputPath: previewPath,
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    expect(prevRes.usedAiSeparator, isTrue);
    expect(await File(previewPath).length(), greaterThan(8192));

    // 8. Regression: Lossless strip ignores stale vocal filters & stays true stream-copy
    final pureStrip = await service.processAudioTask(
      media: spec,
      settings: AudioStudioSettings(
        mode: AudioProcessingMode.extractOnly,
        denoiseLevel: AudioDenoiseLevel.strong,
        lowCutHz: 120,
        clarityBoost: 1.0,
        outputFormat: AudioOutputFormat.copy,
        outputDir: dir.path,
      ),
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    expect(pureStrip.usedStreamCopy, isTrue);

    // 9. Regression: Instrumental stem NEVER gets shredded by RNNoise or 120Hz low-cut
    final instProtected = await service.processAudioTask(
      media: spec,
      settings: AudioStudioSettings(
        mode: AudioProcessingMode.removeVocals,
        denoiseLevel: AudioDenoiseLevel.strong,
        lowCutHz: 120,
        clarityBoost: 1.0,
        outputFormat: AudioOutputFormat.wav,
        outputDir: dir.path,
      ),
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    expect(instProtected.usedAiSeparator, isTrue);
    expect(instProtected.usedRnnoise, isFalse);
    final protectedInstBass = await _measureBandRmsDb(
      instProtected.outputPaths.first,
      lpHz: 110,
    );
    expect((protectedInstBass - instBass).abs(), lessThan(2.5));

    // 10. Regression: Enhance + Strong denoise stays pure speech denoise (NEVER hijacks into UVR vocal extraction!)
    final strongSpeechDenoise = await service.processAudioTask(
      media: spec,
      settings: AudioStudioSettings(
        mode: AudioProcessingMode.enhance,
        denoiseLevel: AudioDenoiseLevel.strong,
        lowCutHz: 100,
        clarityBoost: 0.8,
        outputFormat: AudioOutputFormat.wav,
        outputDir: dir.path,
      ),
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    expect(strongSpeechDenoise.usedAiSeparator, isFalse);
    expect(strongSpeechDenoise.usedRnnoise, isTrue);

    // 11. Regression: Re-Mix applies vocal filters ONLY to vocals, keeping accompaniment bass intact
    final remixCleanBass = await service.processAudioTask(
      media: spec,
      settings: AudioStudioSettings(
        mode: AudioProcessingMode.remixTracks,
        denoiseLevel: AudioDenoiseLevel.medium,
        lowCutHz: 120,
        clarityBoost: 0.7,
        vocalGainDb: 0.0,
        accompanimentGainDb: 0.0,
        outputFormat: AudioOutputFormat.wav,
        outputDir: dir.path,
      ),
      onProgress: (_, _) {},
      isCancelled: () => false,
    );
    expect(remixCleanBass.usedAiSeparator, isTrue);
    expect(remixCleanBass.usedRnnoise, isTrue);
    final remixBass = await _measureBandRmsDb(
      remixCleanBass.outputPaths.first,
      lpHz: 110,
    );
    expect((remixBass - origBass).abs(), lessThan(3.0));

    // ignore: avoid_print
    print(
      'AUDIO_STUDIO_AI_E2E: gpu=${caps.aiProviderName} rnnoise=${caps.hasRnnoise} '
      'lowcut_drop=${(origBass - enhBass).toStringAsFixed(1)}dB '
      'ai_bass_sep=${(instBass - vocBass).toStringAsFixed(1)}dB '
      'inst_protected_bass=${protectedInstBass.toStringAsFixed(1)}dB '
      'remix_clean_bass=${remixBass.toStringAsFixed(1)}dB '
      'remix_delta=${(bassWhenInstBoosted - bassWhenInstMuted).toStringAsFixed(1)}dB '
      'loudnorm_sr=${lnProbe.sampleRate}Hz',
    );
  });

  testWidgets('Workbench top-bar switches cleanly to standalone Audio Studio in ZH & EN', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: LuminaTheme.dark(),
        home: WorkbenchPage(
          isDarkMode: true,
          onToggleTheme: () {},
          enableLiveTelemetry: false,
          availableDiskBytes: 64 * 1024 * 1024 * 1024,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('音频工坊'), findsOneWidget);
    await tester.tap(find.text('音频工坊'));
    await tester.pump(const Duration(milliseconds: 150));

    expect(find.text('LuminaScale 音频工坊'), findsOneWidget);
    expect(find.text('无损剥离'), findsOneWidget);
    expect(find.text('分离双轨'), findsOneWidget);
    expect(find.text('人声/伴奏重混'), findsOneWidget);

    // Also verify English locale renders cleanly with zero overflow
    await tester.pumpWidget(
      MaterialApp(
        theme: LuminaTheme.dark(),
        home: WorkbenchPage(
          key: const ValueKey('audio_en'),
          isDarkMode: true,
          initialEnglish: true,
          onToggleTheme: () {},
          enableLiveTelemetry: false,
          availableDiskBytes: 64 * 1024 * 1024 * 1024,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Audio'), findsOneWidget);
    await tester.tap(find.text('Audio'));
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('LuminaScale Audio Studio'), findsOneWidget);
    expect(find.text('Strip / Extract'), findsOneWidget);
    expect(find.text('Split 2 Stems'), findsOneWidget);
  });
}
