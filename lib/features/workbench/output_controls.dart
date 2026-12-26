import '../../core/widgets/hud_language.dart';

import 'package:flutter/services.dart';

import 'scale_selector.dart';

import 'package:material_ui/material_ui.dart';

import '../../core/models/media_models.dart';

class StudioPill extends StatelessWidget {
  const StudioPill(
    this.text,
    this.selected,
    this.onTap, {
    super.key,
    this.tip,
    this.locked = false,
  });
  final String text;
  final bool selected;
  final VoidCallback? onTap;
  final String? tip;
  final bool locked;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final ink = selected ? colors.onPrimaryContainer : colors.onSurface;
    final pill = Semantics(
      selected: selected,
      button: true,
      child: Opacity(
        opacity: onTap == null && !selected ? .54 : 1,
        child: Material(
          color: selected
              ? colors.primaryContainer
              : colors.onSurface.withValues(alpha: .075),
          shape: StadiumBorder(
            side: selected
                ? BorderSide(color: colors.primary)
                : BorderSide.none,
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (locked) ...[
                    Icon(Icons.lock_outline, size: 13, color: ink),
                    const SizedBox(width: 4),
                  ],
                  UiText(
                    text,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: ink,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return tip == null ? pill : UiTooltip(message: tip!, child: pill);
  }
}

class FpsControls extends StatefulWidget {
  const FpsControls(this.settings, this.source, this.onChanged, {super.key});
  final EnhancementSettings settings;
  final double? source;
  final ValueChanged<EnhancementSettings> onChanged;

  @override
  State<FpsControls> createState() => _FpsControlsState();
}

class _FpsControlsState extends State<FpsControls> {
  late final _controller = TextEditingController(
    text: widget.settings.targetFps?.toString() ?? '',
  );

  @override
  void didUpdateWidget(FpsControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    final text = widget.settings.targetFps?.toString() ?? '';
    if (_controller.text != text) _controller.text = text;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.settings;
    final fps = widget.source;
    final custom = settings.targetFps != null;
    String rate(double v) =>
        v.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        MagneticScaleSelector<ScaleFactor>(
          title: context.hud('视频插帧倍率', 'Interpolation'),
          subtitle: fps == null
              ? context.hud('RIFE 光流插帧', 'RIFE optical flow')
              : '${rate(fps)} → ${rate(settings.outputFps(fps))} fps',
          options: ScaleFactor.values,
          label: (factor) => factor == ScaleFactor.x1
              ? context.hud('关闭', 'Off')
              : factor.label,
          value: custom ? null : settings.interpFactor,
          onChanged: (factor) {
            FocusScope.of(context).unfocus();
            widget.onChanged(
              settings.copyWith(interpFactor: factor, clearTargetFps: true),
            );
          },
        ),
        const SizedBox(height: 9),
        Row(
          children: [
            Expanded(
              child: Text(
                context.hud('自定义目标帧率', 'Target rate'),
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
            ),
            SizedBox(
              width: 126,
              child: TextField(
                key: const ValueKey('target-fps'),
                controller: _controller,
                keyboardType: TextInputType.number,
                textInputAction: TextInputAction.done,
                inputFormatters: [
                  TextInputFormatter.withFunction(
                    (old, next) =>
                        RegExp(r'^(?:[1-9]\d{0,2})?$').hasMatch(next.text)
                        ? next
                        : old,
                  ),
                ],
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: context.hud('输入 fps', 'Enter fps'),
                  suffixText: custom ? 'fps' : null,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 9,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                  suffixIconConstraints: const BoxConstraints.tightFor(
                    width: 32,
                    height: 32,
                  ),
                  suffixIcon: custom
                      ? IconButton(
                          tooltip: context.hud('恢复倍率模式', 'Use multiplier'),
                          padding: EdgeInsets.zero,
                          icon: const Icon(Icons.close_rounded, size: 16),
                          onPressed: () => widget.onChanged(
                            settings.copyWith(clearTargetFps: true),
                          ),
                        )
                      : null,
                ),
                onChanged: (text) => widget.onChanged(
                  settings.copyWith(
                    targetFps: int.tryParse(text),
                    onlyRaiseFps: true,
                    clearTargetFps: text.isEmpty,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        UiText(
          custom && fps != null && settings.targetFps! <= fps
              ? context.hud('源帧率已达标，保留原帧率', 'Keeping original rate')
              : custom && fps != null && fps > 0
              ? context.hud(
                  '自动补至 ${settings.targetFps} fps · 约 ${rate(settings.outputFps(fps) / fps)}×',
                  'Target ${settings.targetFps} fps · ~${rate(settings.outputFps(fps) / fps)}×',
                )
              : context.hud(
                  '输入目标后自动补帧，留空按倍率处理',
                  'Leave blank to use the multiplier',
                ),
          style: TextStyle(
            fontSize: 11,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class FormatControls extends StatelessWidget {
  const FormatControls(this.settings, this.video, this.onChanged, {super.key});
  final EnhancementSettings settings;
  final bool video;
  final ValueChanged<EnhancementSettings> onChanged;
  static const notes = {
    VideoCodec.h264: '画质稳定，文件适中。多数设备可硬解，适合微信分享和剪辑。',
    VideoCodec.h265: '同等画质下比 H.264 更小，适合 4K 收藏。旧电脑可能需要 HEVC 解码器。',
    VideoCodec.av1: '低码率下保留较多细节，适合压缩归档。较新显卡才支持硬解，旧设备播放较吃力。',
    ImageFormatOut.png: '无损保留线条和细节，文件较大。通用看图软件可直接打开，适合插画与后期。',
    ImageFormatOut.jpg: '有损压缩，照片体积小，几乎所有设备都能打开。适合分享，不支持透明背景。',
    ImageFormatOut.tiff:'无损 TIFF，保留透明通道，适合继续编辑。输出为 8 位。',
    ImageFormatOut.bmp:'未压缩 BMP，适合旧版看图软件。文件较大，不保留透明度。',
    ImageFormatOut.webp: '相近画质下通常比 JPG 更小，适合网页。现代浏览器支持，部分老软件无法读取。',
  };
  @override
  Widget build(BuildContext context) {
    final active = video
        ? settings.effectiveVideoCodec
        : settings.effectiveImageFormat;
    final mode = settings.compatibilityMode;
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        UiText(
          video
              ? context.hud('视频编码', 'Video codec')
              : context.hud('图片输出格式', 'Image format'),
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            if (video)
              for (final c in VideoCodec.values)
                StudioPill(
                  c.label,
                  active == c,
                  mode || (settings.videoExtension == 'mov' && c == VideoCodec.av1)
                      ? null
                      : () => onChanged(settings.copyWith(videoCodec: c)),
                  locked: mode && active == c,
                  tip: settings.videoExtension == 'mov' && c == VideoCodec.av1
                      ? context.hud('AV1 请使用 MP4 或 MKV。','Choose MP4 or MKV for AV1.')
                      : '${mode ? "兼容模式已锁定 H.264。 "  : ""}${notes[c]}',
                )
            else
              for (final f in ImageFormatOut.values)
                StudioPill(
                  f.label,
                  active == f,
                  mode && !f.compatible
                      ? null
                      : () => onChanged(settings.copyWith(imageFormat: f)),
                  tip:
                      '${mode && !f.compatible ? "兼容模式下将保存为 PNG。 " : ""}${notes[f]}',
                ),
          ],
        ),
        const SizedBox(height: 8),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: colors.primary.withValues(alpha: .07),
            borderRadius: BorderRadius.circular(10),
          ),
          child: UiText(
            notes[active]!,
            style: TextStyle(
              color: colors.onSurface,
              fontSize: 12,
              height: 1.5,
            ),
          ),
        ),
      ],
    );
  }
}

class DedupControls extends StatelessWidget {
  const DedupControls(this.mode, this.onChanged, {super.key});
  final DedupMode mode;
  final ValueChanged<DedupMode> onChanged;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const SizedBox(height: 12),
      Text(
        context.hud('动漫去重', 'Anime deduplication'),
        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
      ),
      const SizedBox(height: 7),
      Wrap(
        spacing: 5,
        runSpacing: 6,
        children: [
          for (final d in DedupMode.values)
            StudioPill(
              context.englishHud
                  ? ['Off', 'Auto', 'Twos', 'Threes'][d.index]
                  : d.label.replaceFirst('动漫', ''),
              mode == d,
              () => onChanged(d),
            ),
        ],
      ),
      const SizedBox(height: 6),
      UiText(switch (mode) {
        DedupMode.off => context.hud('逐帧处理，保留原片的停顿。', 'Preserve every frame.'),
        DedupMode.smart => context.hud(
          '检测相似帧，跨过重复画面插帧。',
          'Interpolate across duplicate frames.',
        ),
        DedupMode.animeOnesTwos => context.hud(
          '适合每两帧换一次画面的动画。',
          'For animation drawn on twos.',
        ),
        DedupMode.animeThrees => context.hud(
          '适合每三帧换一次画面的动画。',
          'For animation drawn on threes.',
        ),
      }, style: const TextStyle(fontSize: 12)),
    ],
  );
}

class VideoRateControls extends StatelessWidget {
  const VideoRateControls(this.settings, this.onChanged, {super.key});
  final EnhancementSettings settings;
  final ValueChanged<EnhancementSettings> onChanged;

  Future<void> _edit(BuildContext context) async {
    int? rate = settings.videoKbps == 0 ? null : settings.videoKbps;
    final kbps = await showDialog<int>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, update) {
          final valid = rate != null && rate! >= 100 && rate! <= 500000;
          return AlertDialog(
            title: Text(context.hud('自定义视频码率', 'Target video bitrate')),
            content: TextFormField(
              autofocus: true,
              initialValue: settings.videoKbps == 0
                  ? ''
                  : settings.videoKbps.toString(),
              keyboardType: TextInputType.number,
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(6),
              ],
              decoration: InputDecoration(
                suffixText: 'kbps',
                hintText: '12000',
                helperText: context.hud(
                  '100–500000 · 目标平均码率',
                  '100–500000 · Average target',
                ),
              ),
              onChanged: (v) => update(() => rate = int.tryParse(v)),
              onFieldSubmitted: (_) {
                if (valid) Navigator.pop(context, rate);
              },
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, 0),
                child: Text(context.hud('自动', 'Auto')),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(context.hud('取消', 'Cancel')),
              ),
              FilledButton(
                onPressed: valid ? () => Navigator.pop(context, rate) : null,
                child: Text(context.hud('确定', 'Apply')),
              ),
            ],
          );
        },
      ),
    );
    if (kbps != null && context.mounted) {
      onChanged(settings.copyWith(videoKbps: kbps));
    }
  }

  @override
  Widget build(BuildContext context) {
    final kbps = settings.videoKbps;
    final mkv = settings.videoExtension == 'mkv';
    final mov = settings.videoExtension == 'mov';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        Row(
          children: [
            Text(
              context.hud('视频码率', 'Video bitrate'),
              style: const TextStyle(fontSize: 12),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton(
                onPressed: () => _edit(context),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    kbps == 0 ? context.hud('自动（推荐）', 'Auto') : '$kbps kbps',
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: context.hud('重置码率', 'Reset bitrate'),
              onPressed: kbps == 0
                  ? null
                  : () => onChanged(settings.copyWith(videoKbps: 0)),
              icon: const Icon(Icons.restart_alt_rounded, size: 17),
            ),
          ],
        ),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            StudioPill(
              'MP4',
              !mkv && !mov,
              () => onChanged(settings.copyWith(useMkv: false, useMov:false)),
            ),
            StudioPill(
              'MKV',
              mkv,
              settings.compatibilityMode
                  ? null
                  : () => onChanged(settings.copyWith(useMkv: true)),
              tip: settings.compatibilityMode
                  ? context.hud('兼容模式使用 MP4', 'Compatibility mode requires MP4')
                  : null,
            ),
            StudioPill(
              'MOV',
              mov,
              settings.compatibilityMode || settings.videoCodec == VideoCodec.av1
                  ? null
                  : () => onChanged(settings.copyWith(useMov:true)),
              tip: context.hud('MOV 支持 H.264 和 HEVC，兼容模式仅支持 MP4。','MOV supports H.264 and HEVC. Compatibility mode uses MP4.'),
            ),
            FilterChip(
              label: Text(
                context.hud('静音', 'Mute'),
                style: const TextStyle(fontSize: 12),
              ),
              selected: !settings.keepAudio,
              onSelected: (v) => onChanged(settings.copyWith(keepAudio: !v)),
            ),
          ],
        ),
      ],
    );
  }
}

class StudioSliderRow extends StatelessWidget {
  const StudioSliderRow({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.onChangeEnd,
    this.labelWidth = 92,
    this.leadingIndent = 0,
    this.subdued = false,
    this.hint,
    this.onActiveHintChanged,
  });

  final String label;
  final double value;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;
  final double labelWidth;
  final double leadingIndent;
  final bool subdued;
  final String? hint;
  final ValueChanged<String?>? onActiveHintChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = onChanged != null;
    final active = value > 0.005;
    final effectiveLabelWidth = (labelWidth - leadingIndent).clamp(32.0, 160.0);
    final labelColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.36)
        : subdued
        ? scheme.onSurfaceVariant
        : scheme.onSurface.withValues(alpha: 0.88);
    final valueColor = !enabled
        ? scheme.onSurface.withValues(alpha: 0.36)
        : active
        ? scheme.onSurface
        : scheme.onSurfaceVariant.withValues(alpha: 0.82);

    final labelWidget = SizedBox(
      width: effectiveLabelWidth,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w500,
            color: labelColor,
          ),
        ),
      ),
    );

    final rowContent = SizedBox(
      height: 30,
      child: Row(
        children: [
          if (leadingIndent > 0) SizedBox(width: leadingIndent),
          if (hint != null && hint!.isNotEmpty)
            Tooltip(message: hint!, waitDuration: const Duration(milliseconds: 350), child: labelWidget)
          else
            labelWidget,
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 2.5,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5.5),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 11),
              ),
              child: Slider(
                value: value.clamp(0.0, 1.0),
                onChanged: onChanged == null
                    ? null
                    : (v) {
                        if (hint != null) onActiveHintChanged?.call(hint);
                        onChanged!(v);
                      },
                onChangeEnd: onChangeEnd == null
                    ? null
                    : (v) {
                        onChangeEnd!(v);
                      },
              ),
            ),
          ),
          SizedBox(
            width: 36,
            child: Text(
              '${(100 * value).round()}%',
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: valueColor,
              ),
            ),
          ),
        ],
      ),
    );

    if (hint == null || hint!.isEmpty || onActiveHintChanged == null) {
      return rowContent;
    }
    return MouseRegion(
      onEnter: (_) => onActiveHintChanged!(hint),
      onExit: (_) => onActiveHintChanged!(null),
      child: rowContent,
    );
  }
}

class TextureControls extends StatelessWidget {
  const TextureControls(
    this.tuning,
    this.onChanged,
    this.onEnd,
    this.onReset, {
    super.key,
    required this.enabled,
    this.onActiveHintChanged,
  });
  final DetailTuning tuning;
  final ValueChanged<DetailTuning> onChanged;
  final ValueChanged<bool> onEnd;
  final VoidCallback onReset;
  final bool enabled;
  final ValueChanged<String?>? onActiveHintChanged;

  @override
  Widget build(BuildContext context) {
    Widget row(
      String label,
      String hint,
      double value,
      DetailTuning Function(double) change, {
      bool base = false,
    }) => StudioSliderRow(
      label: label,
      hint: hint,
      onActiveHintChanged: onActiveHintChanged,
      value: value,
      onChanged: base && !enabled ? null : (v) => onChanged(change(v)),
      onChangeEnd: (_) => onEnd(base),
    );
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                context.hud('纹理保真与后处理', 'Texture & filters'),
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            TextButton(
              onPressed: onReset,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              ),
              child: Text(
                context.hud('重置调整', 'Reset'),
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        row(
          context.hud('AI 重建强度', 'AI strength'),
          context.hud(
            'AI 重建强度：调高增强清晰度与模糊修复，过高可能显轻微涂抹感；调低更贴近原图（推荐 60–80%）',
            'AI strength: higher rebuilds more detail from blur; lower stays closer to the original (60–80% recommended).',
          ),
          tuning.ai,
          (v) => tuning.copyWith(ai: v),
          base: true,
        ),
        row(
          context.hud('原始纹理保留', 'Source texture'),
          context.hud(
            '原始纹理保留：将原图真实颗粒与皮肤质感混回结果；高清实拍宜高（65–85%），老照片/高噪图宜低（30–40%）防噪点回灌',
            'Source texture: blends natural source grain back; high (65–85%) for clean photos, low (30–40%) for noisy/old photos.',
          ),
          tuning.texture,
          (v) => tuning.copyWith(texture: v),
          base: true,
        ),
        row(
          context.hud('清晰度', 'Clarity'),
          context.hud(
            '清晰度：提升中频局部反差，让画面更通透立体；拉太高会加重暗部硬边（推荐 10–35%）',
            'Clarity: boosts mid-tone local contrast for punch and depth; too high hardens shadows (10–35% recommended).',
          ),
          tuning.clarity,
          (v) => tuning.copyWith(clarity: v),
        ),
        row(
          context.hud('钝化蒙版', 'Unsharp mask'),
          context.hud(
            '钝化蒙版：暗房经典局部对比锐化，强化轮廓层次与质感；过高易在边缘出现白边光晕（推荐 10–30%）',
            'Unsharp mask: classic local-contrast sharpening for crisp edges; too high causes edge halos (10–30% recommended).',
          ),
          tuning.unsharp,
          (v) => tuning.copyWith(unsharp: v),
        ),
        row(
          context.hud('保留细节', 'Fine detail'),
          context.hud(
            '保留细节：定向放大高频微纹理（发丝、织物纤维、砖石毛孔）；过高会同步放大背景颗粒噪点',
            'Fine detail: amplifies micro-textures (hair, fabric, foliage); too high can emphasize sensor grain.',
          ),
          tuning.detail,
          (v) => tuning.copyWith(detail: v),
        ),
        row(
          context.hud('边缘增强', 'Edge boost'),
          context.hud(
            '边缘增强：强化线条与物体边界锐利度，适合动漫线稿、文字与建筑；人像建议保持低值或 0%',
            'Edge boost: strengthens lineart and contours for anime, text, and architecture; keep low for portraits.',
          ),
          tuning.edge,
          (v) => tuning.copyWith(edge: v),
        ),
      ],
    );
  }
}
