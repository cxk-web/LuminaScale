/// Increment the output index, never a floating point timestamp. The first
/// source frame is written separately at PTS zero.
class OutputTimeline {
  OutputTimeline(this.source, this.target);

  final double source;
  final double target;
  int _next = 1;
  int _previous = 0;
  bool get interpolate => target > source + 0.25;
  double get pipeRate => interpolate ? target : source;

  /// Deferred duplicates extend the interval between the two motion anchors.
  ({List<double> times, bool copyCurrent}) advance(int current) {
    final times = <double>[];
    const epsilon = 1e-8;
    double position() => _next * source / target;
    while (position() < current - epsilon) {
      times.add((position() - _previous) / (current - _previous));
      _next++;
    }
    final copyCurrent = (position() - current).abs() <= epsilon;
    if (copyCurrent) _next++;
    _previous = current;
    return (times: times, copyCurrent: copyCurrent);
  }

  int tailCopies(int count) =>
      ((count * target / source).round() - _next).clamp(0, 1 << 52);

  List<String> filters(String? graph) {
    final chain = [
      if (graph != null && graph.isNotEmpty) graph,
      if (!interpolate && source != target) 'fps=$target',
    ];
    return chain.isEmpty ? [] : ['-vf', chain.join(',')];
  }
}

List<String> videoOutputArgs(
  List<String> codec, {
  required bool compatible,
  required bool audio,
  bool transcodeAudio = false,
  bool tenBit = false,
  String? colorSpace,
  String? colorPrimaries,
  String? colorTransfer,
  String? colorRange,
}) {
  final isHevcNvenc = codec.contains('hevc_nvenc');
  final isAv1Nvenc = codec.contains('av1_nvenc');
  final isNvenc10 = isHevcNvenc || isAv1Nvenc;
  final supports10Bit = !compatible &&
      (isNvenc10 || codec.contains('libx265') || codec.contains('libsvtav1'));
  final use10Bit = tenBit && supports10Bit;
  final cs = (colorSpace != null && colorSpace.isNotEmpty) ? colorSpace : null;
  final cp = (colorPrimaries != null && colorPrimaries.isNotEmpty)
      ? colorPrimaries
      : (cs == 'bt2020nc'
          ? 'bt2020'
          : (cs == 'bt709' ? 'bt709' : (cs == 'smpte170m' ? 'smpte170m' : null)));
  final trc = (colorTransfer != null && colorTransfer.isNotEmpty)
      ? colorTransfer
      : (cs == 'bt2020nc'
          ? 'bt2020-10'
          : (cs == 'bt709' ? 'bt709' : (cs == 'smpte170m' ? 'smpte170m' : null)));

  final isHevc = isHevcNvenc || codec.contains('libx265');
  final isAv1 = isAv1Nvenc || codec.contains('libsvtav1');
  String? vuiBsf;
  if (!compatible && cs != null && (isHevc || isAv1)) {
    final pCode = cp == 'bt2020' ? 9 : (cp == 'bt709' ? 1 : (cp == 'smpte170m' ? 6 : null));
    final tCode = switch (trc) {
      'smpte2084' => 16,
      'arib-std-b67' => 18,
      'bt2020-10' => 14,
      'bt709' => 1,
      'smpte170m' => 6,
      _ => null,
    };
    final mCode = cs == 'bt2020nc' ? 9 : (cs == 'bt709' ? 1 : (cs == 'smpte170m' ? 6 : null));
    if (pCode != null && tCode != null && mCode != null) {
      vuiBsf = isHevc
          ? 'hevc_metadata=colour_primaries=$pCode:transfer_characteristics=$tCode:matrix_coefficients=$mCode'
          : 'av1_metadata=color_primaries=$pCode:transfer_characteristics=$tCode:matrix_coefficients=$mCode';
    }
  }

  return [
    if (compatible &&
        !codec.contains('h264_nvenc') &&
        !codec.contains('libx264')) ...[
      '-c:v',
      'libx264',
    ] else
      ...codec,
    if (compatible) ...[
      '-profile:v',
      'high',
      '-level:v',
      '4.2',
      '-movflags',
      '+faststart',
      '-colorspace',
      'bt709',
      '-color_primaries',
      'bt709',
      '-color_trc',
      'bt709',
      '-pix_fmt',
      'yuv420p',
    ] else ...[
      if (use10Bit && isHevcNvenc) ...['-profile:v', 'main10'],
      '-pix_fmt',
      use10Bit ? (isNvenc10 ? 'p010le' : 'yuv420p10le') : 'yuv420p',
      if (cs != null) ...[
        '-color_range',
        colorRange ?? 'tv',
        '-colorspace',
        cs,
        if (cp != null) ...['-color_primaries', cp],
        if (trc != null) ...['-color_trc', trc],
      ],
      if (vuiBsf != null) ...['-bsf:v', vuiBsf],
    ],
    if (!audio)
      '-an'
    else if (compatible || transcodeAudio) ...[
      '-c:a',
      'aac',
      '-b:a',
      '192k',
    ] else ...[
      '-c:a',
      'copy',
    ],
  ];
}

List<String> losslessImageArgs(String ext) => switch (ext) {
  'bmp' => const ['-pix_fmt', 'bgr24'],
  'tiff' => const ['-pix_fmt', 'rgba', '-compression_algo', 'deflate'],
  _ => const [],
};
