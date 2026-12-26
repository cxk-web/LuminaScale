import 'package:material_ui/material_ui.dart';

import '../../core/services/smart_learning_service.dart';
import '../../core/services/video_chunk_resume_service.dart';
import '../../core/services/window_bridge.dart';
import '../../core/theme/lumina_theme.dart';
import 'workbench_shortcuts.dart';

const String kLuminaGitHubRepoUrl = 'https://github.com/cxk-web/LuminaScale';
const String kLuminaAppVersion = 'v1.0.0';

class SettingsDialog extends StatefulWidget {
  const SettingsDialog({
    super.key,
    required this.compact,
    required this.english,
    required this.onChanged,
    required this.adaptiveEngine,
    required this.onAdaptiveChanged,
    this.learningSummary,
    this.onResetLearning,
    this.resumeCacheSummary,
    this.loadResumeCache,
    this.onClearResumeCache,
  });
  final bool adaptiveEngine;
  final ValueChanged<bool> onAdaptiveChanged;
  final bool compact;
  final bool english;
  final void Function(bool compact, bool english) onChanged;
  final SmartLearningSummary? learningSummary;
  final Future<void> Function()? onResetLearning;
  final ResumeCacheSummary? resumeCacheSummary;
  final Future<ResumeCacheSummary> Function()? loadResumeCache;
  final Future<ResumeCacheSummary> Function()? onClearResumeCache;

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  late bool compact = widget.compact;
  late bool english = widget.english;
  late bool adaptive = widget.adaptiveEngine;
  late SmartLearningSummary? learning = widget.learningSummary;
  late ResumeCacheSummary? resumeCache = widget.resumeCacheSummary;
  int section = 0;

  @override
  void initState() {
    super.initState();
    if (resumeCache == null && widget.loadResumeCache != null) {
      widget.loadResumeCache!().then((summary) {
        if (mounted) setState(() => resumeCache = summary);
      }).catchError((_) {});
    }
  }
  String tr(String zh, String en) => english ? en : zh;

  void update({bool? simple, bool? en}) {
    setState(() {
      compact = simple ?? compact;
      english = en ?? english;
    });
    widget.onChanged(compact, english);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final tabs = [
      tr('常规', 'General'),
      tr('快捷键', 'Shortcuts'),
      tr('语言', 'Language'),
      tr('关于', 'About'),
    ];
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 20),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      child: SizedBox(
        width: 492,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(Icons.settings_outlined, color: colors.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      tr('设置', 'Settings'),
                      style: const TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    tooltip: tr('关闭设置', 'Close settings'),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.onSurface.withValues(alpha: .055),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Row(
                    children: [
                      for (var i = 0; i < tabs.length; i++)
                        Expanded(
                          child: Semantics(
                            button: true,
                            selected: section == i,
                            child: InkWell(
                              onTap: () => setState(() => section = i),
                              borderRadius: BorderRadius.circular(9),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 160),
                                alignment: Alignment.center,
                                height: 36,
                                decoration: BoxDecoration(
                                  color: i == section
                                      ? colors.surface
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(9),
                                ),
                                child: Text(
                                  tabs[i],
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: i == section
                                        ? colors.primary
                                        : colors.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 22),
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 206),
                child: switch (section) {
                  0 => Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('HUD 完整性', 'HUD layout'),
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(child: layoutChoice(true)),
                          const SizedBox(width: 12),
                          Expanded(child: layoutChoice(false)),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(
                        compact
                            ? tr(
                                '扩大预览区，只显示常用控制。高级参数仍然生效。',
                                'More preview space. Advanced settings stay active.',
                              )
                            : tr(
                                '显示批量队列、媒体规格、硬件监控与全部调节项。',
                                'Show the queue, media details, telemetry and advanced controls.',
                              ),
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.5,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      const Divider(height: 26),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              tr('自适应引擎', 'Adaptive engine'),
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          LuminaStudioSwitch(
                            value: adaptive,
                            onChanged: (v) {
                              setState(() => adaptive = v);
                              widget.onAdaptiveChanged(v);
                            },
                          ),
                        ],
                      ),
                      Text(
                        tr(
                          '按素材、性能挡位和超分倍率推荐模型与纹理参数。智能识别模式下自动应用，手动设置优先。',
                          'Match each file to your performance mode and scale. Auto mode applies the recommendation. Manual adjustments take priority.',
                        ),
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.5,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      if (adaptive && learning != null) ...[
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: colors.onSurface.withValues(alpha: .045),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: colors.outline.withValues(alpha: .22),
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.psychology_alt_rounded,
                                size: 16,
                                color: colors.primary,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  learning!.totalFeedback > 0
                                      ? tr(
                                          '本地强化学习：已积累 ${learning!.totalFeedback} 次反馈 · ${learning!.learnedScenes} 类场景 · ${learning!.classifierUpdates} 次边界校准',
                                          'Local RL memory: ${learning!.totalFeedback} feedback events · ${learning!.learnedScenes} scenes · ${learning!.classifierUpdates} boundary updates',
                                        )
                                      : tr(
                                          '本地强化学习已就绪：会根据你的选择、反馈与实机耗时自动越用越准',
                                          'Local RL ready: adapts automatically from your choices, feedback and GPU timings',
                                        ),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                              ),
                              if (learning!.totalFeedback > 0 &&
                                  widget.onResetLearning != null)
                                TextButton(
                                  onPressed: () async {
                                    await widget.onResetLearning!();
                                    if (!mounted) return;
                                    setState(() {
                                      learning = const SmartLearningSummary(
                                        totalFeedback: 0,
                                        learnedScenes: 0,
                                        classifierUpdates: 0,
                                        modelEntries: 0,
                                      );
                                    });
                                  },
                                  child: Text(tr('重置记忆', 'Reset')),
                                ),
                            ],
                          ),
                        ),
                      ],
                      if (resumeCache != null && widget.onClearResumeCache != null) ...[
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: colors.onSurface.withValues(alpha: .045),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: colors.outline.withValues(alpha: .22),
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.cleaning_services_rounded,
                                size: 16,
                                color: resumeCache!.isEmpty
                                    ? LuminaColors.safeGreen
                                    : LuminaColors.warnAmber,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  resumeCache!.isEmpty
                                      ? tr(
                                          '断点分片缓存（.lumina_resume）：当前无残留临时分片',
                                          'Video resume cache (.lumina_resume): clean',
                                        )
                                      : tr(
                                          '断点分片缓存：${resumeCache!.jobCount} 组残留分片 · ${formatBytes(resumeCache!.totalBytes)}',
                                          'Resume cache: ${resumeCache!.jobCount} orphaned job(s) · ${formatBytes(resumeCache!.totalBytes)}',
                                        ),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                              ),
                              if (!resumeCache!.isEmpty)
                                TextButton(
                                  onPressed: () async {
                                    await widget.onClearResumeCache!();
                                    if (!mounted) return;
                                    setState(() {
                                      resumeCache = const ResumeCacheSummary(
                                        jobCount: 0,
                                        totalBytes: 0,
                                        jobPaths: <String>[],
                                      );
                                    });
                                  },
                                  child: Text(tr('立即清理', 'Purge')),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                  1 => Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('全局桌面快捷键', 'Global Desktop Shortcuts'),
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 10),
                      LuminaShortcutsLegend(english: english),
                    ],
                  ),
                  2 => Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('工作台语言', 'Workbench language'),
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 10),
                      for (final en in [false, true])
                        ListTile(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                          title: Text(
                            en ? 'English' : tr('简体中文', 'Simplified Chinese'),
                          ),
                          selected: english == en,
                          selectedTileColor: colors.primary.withValues(
                            alpha: .09,
                          ),
                          trailing: english == en
                              ? Icon(
                                  Icons.check_circle_rounded,
                                  color: colors.primary,
                                )
                              : null,
                          onTap: () => update(en: en),
                        ),
                      const SizedBox(height: 10),
                      Text(
                        tr(
                          '语言设置立即生效，重新打开应用后仍会保留。',
                          'Changes apply immediately and are saved for next time.',
                        ),
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  _ => Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 56,
                        height: 56,
                        decoration: BoxDecoration(
                          gradient: LuminaColors.primaryGradient,
                          borderRadius: BorderRadius.circular(17),
                        ),
                        child: const Icon(
                          Icons.camera_rounded,
                          size: 30,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'LuminaScale',
                        style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 2.5,
                        ),
                        decoration: BoxDecoration(
                          color: colors.primary.withValues(alpha: .12),
                          borderRadius: BorderRadius.circular(99),
                          border: Border.all(
                            color: colors.primary.withValues(alpha: .35),
                          ),
                        ),
                        child: Text(
                          tr(
                            '$kLuminaAppVersion · Windows PC 版',
                            '$kLuminaAppVersion · Windows PC',
                          ),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: colors.primary,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        tr(
                          '本地 AI 图像超分、视频补帧与离线音频工坊',
                          'Local AI upscaling, frame interpolation & offline Audio Studio',
                        ),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            tr('作者', 'Author'),
                            style: TextStyle(color: colors.onSurfaceVariant),
                          ),
                          const SizedBox(width: 10),
                          const SelectableText(
                            'cxk-web',
                            style: TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Tooltip(
                        message: kLuminaGitHubRepoUrl,
                        child: InkWell(
                          key: const ValueKey('about-github-link'),
                          onTap: () => WindowsWindowBridge.openExternalUrl(
                            kLuminaGitHubRepoUrl,
                          ),
                          borderRadius: BorderRadius.circular(99),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: colors.onSurface.withValues(alpha: .06),
                              borderRadius: BorderRadius.circular(99),
                              border: Border.all(
                                color: colors.outline.withValues(alpha: .28),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _GitHubMarkIcon(
                                  size: 18,
                                  color: colors.onSurface,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  'GitHub · cxk-web/LuminaScale',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w700,
                                    color: colors.onSurface,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Icon(
                                  Icons.open_in_new_rounded,
                                  size: 14,
                                  color: colors.onSurfaceVariant,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget layoutChoice(bool simple) {
    final selected = compact == simple;
    final colors = Theme.of(context).colorScheme;
    final accent = selected ? colors.primary : colors.outline;
    Widget bar(double height) => Container(
      height: height,
      decoration: BoxDecoration(
        color: accent.withValues(alpha: .27),
        borderRadius: BorderRadius.circular(3),
      ),
    );
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        borderRadius: BorderRadius.circular(13),
        onTap: () => update(simple: simple),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(13),
            border: Border.all(
              color: selected ? accent : colors.outline.withValues(alpha: .26),
            ),
            color: accent.withValues(alpha: selected ? 0.08 : 0.025),
          ),
          child: Column(
            children: [
              bar(6),
              const SizedBox(height: 5),
              SizedBox(
                height: 58,
                child: Row(
                  children: [
                    if (!simple) ...[
                      Expanded(flex: 2, child: bar(58)),
                      const SizedBox(width: 4),
                    ],
                    Expanded(
                      flex: simple ? 7 : 4,
                      child: Column(
                        children: [
                          Expanded(
                            child: Container(
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: accent.withValues(alpha: .16),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Icon(
                                Icons.landscape_outlined,
                                size: 22,
                                color: accent,
                              ),
                            ),
                          ),
                          if (!simple) ...[const SizedBox(height: 4), bar(10)],
                        ],
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      flex: 2,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          bar(9),
                          bar(9),
                          if (!simple) bar(9),
                          bar(12),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      simple ? tr('精简', 'Compact') : tr('完整', 'Full'),
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Icon(
                    selected
                        ? Icons.check_circle_rounded
                        : Icons.circle_outlined,
                    size: 17,
                    color: accent,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Crisp vector GitHub Invertocat mark drawn natively via CustomPainter (zero external asset deps).
class _GitHubMarkIcon extends StatelessWidget {
  const _GitHubMarkIcon({this.size = 18, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _GitHubMarkPainter(color),
    );
  }
}

class _GitHubMarkPainter extends CustomPainter {
  const _GitHubMarkPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    // Standard 24x24 GitHub Octocat mark path scaled cleanly to `size`
    final s = size.width / 24.0;
    canvas.save();
    canvas.scale(s, s);
    final path = Path()
      ..moveTo(12.0, 1.5)
      ..cubicTo(6.14, 1.5, 1.4, 6.24, 1.4, 12.1)
      ..cubicTo(1.4, 16.79, 4.44, 20.76, 8.65, 22.17)
      ..cubicTo(9.18, 22.27, 9.38, 21.94, 9.38, 21.66)
      ..cubicTo(9.38, 21.41, 9.37, 20.57, 9.37, 19.68)
      ..cubicTo(6.71, 20.17, 6.02, 19.03, 5.81, 18.43)
      ..cubicTo(5.69, 18.12, 5.18, 17.18, 4.73, 16.93)
      ..cubicTo(4.36, 16.73, 3.83, 16.24, 4.72, 16.23)
      ..cubicTo(5.55, 16.22, 6.15, 16.99, 6.35, 17.31)
      ..cubicTo(7.30, 18.91, 8.82, 18.46, 9.43, 18.18)
      ..cubicTo(9.52, 17.49, 9.80, 17.02, 10.10, 16.75)
      ..cubicTo(7.74, 16.48, 5.27, 15.57, 5.27, 11.51)
      ..cubicTo(5.27, 10.35, 5.68, 9.40, 6.36, 8.66)
      ..cubicTo(6.25, 8.39, 5.88, 7.30, 6.47, 5.83)
      ..cubicTo(6.47, 5.83, 7.36, 5.55, 9.39, 6.92)
      ..cubicTo(10.24, 6.68, 11.14, 6.56, 12.04, 6.56)
      ..cubicTo(12.94, 6.56, 13.84, 6.68, 14.69, 6.92)
      ..cubicTo(16.72, 5.54, 17.61, 5.83, 17.61, 5.83)
      ..cubicTo(18.20, 7.30, 17.83, 8.39, 17.72, 8.66)
      ..cubicTo(18.40, 9.40, 18.81, 10.34, 18.81, 11.51)
      ..cubicTo(18.81, 15.58, 16.33, 16.48, 13.96, 16.75)
      ..cubicTo(14.34, 17.08, 14.68, 17.72, 14.68, 18.71)
      ..cubicTo(14.68, 20.13, 14.67, 21.27, 14.67, 21.66)
      ..cubicTo(14.67, 21.94, 14.87, 22.28, 15.40, 22.17)
      ..cubicTo(19.60, 20.76, 22.64, 16.78, 22.64, 12.10)
      ..cubicTo(22.64, 6.24, 17.88, 1.5, 12.0, 1.5)
      ..close();
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.fill
        ..isAntiAlias = true,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _GitHubMarkPainter oldDelegate) =>
      oldDelegate.color != color;
}
