import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../core/services/smart_learning_service.dart';
import '../../core/services/video_chunk_resume_service.dart';
import '../../core/services/window_bridge.dart';
import '../../core/theme/lumina_theme.dart';
import 'workbench_shortcuts.dart';

const String kLuminaGitHubRepoUrl = 'https://github.com/cxk-web/LuminaScale';
const String kLuminaLicenseUrl =
    'https://github.com/cxk-web/LuminaScale/blob/main/LICENSE';
const String kLuminaThirdPartyLicensesUrl =
    'https://github.com/cxk-web/LuminaScale/blob/main/THIRD_PARTY_LICENSES.md';
const String kLuminaAppVersion = 'v1.2.0';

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
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        alignment: WrapAlignment.center,
                        children: [
                          OutlinedButton.icon(
                            key: const ValueKey('about-disclaimer-btn'),
                            onPressed: () => _showDisclaimerDialog(context),
                            icon: const Icon(
                              Icons.gavel_rounded,
                              size: 15,
                            ),
                            label: Text(
                              tr('免责声明与开源许可', 'Disclaimer & Licenses'),
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(99),
                              ),
                            ),
                          ),
                          if (Platform.isWindows)
                            OutlinedButton.icon(
                              key: const ValueKey('about-uninstall-btn'),
                              onPressed: () => _startSafeUninstallFlow(context),
                              icon: Icon(
                                Icons.delete_outline_rounded,
                                size: 15,
                                color: colors.error,
                              ),
                              label: Text(
                                tr('卸载软件', 'Uninstall'),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: colors.error,
                                ),
                              ),
                              style: OutlinedButton.styleFrom(
                                side: BorderSide(
                                  color: colors.error.withValues(alpha: 0.45),
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 8,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(99),
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        tr(
                          'MIT 开源协议 · 本地离线处理 · 按现状提供（AS IS）',
                          'MIT License · 100% Local Offline · Provided AS IS',
                        ),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.onSurfaceVariant.withValues(alpha: 0.8),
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

  Future<void> _showDisclaimerDialog(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget sectionBlock(String heading, String body) => Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            heading,
            style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          Text(
            body,
            style: TextStyle(
              fontSize: 12.2,
              height: 1.55,
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );

    return showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: SizedBox(
          width: 520,
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.gavel_rounded, color: colors.primary, size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        tr('免责声明与开源许可', 'Disclaimer & Open-Source Licenses'),
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.pop(ctx),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: colors.primary.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: colors.primary.withValues(alpha: 0.22),
                            ),
                          ),
                          child: Text(
                            tr(
                              '本地离线承诺：全部图像、视频与音频 AI 推理均在您的本机离线执行，除您主动拉取模型或打开外部链接外，不采集、不上传任何个人文件或隐私数据。',
                              'Local Offline Guarantee: All image, video, and audio AI inference runs locally on your machine. No media or personal data is collected or uploaded unless you explicitly download models or open external links.',
                            ),
                            style: const TextStyle(
                              fontSize: 12.3,
                              height: 1.55,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),
                        sectionBlock(
                          tr('1. MIT 开源协议与按现状提供（AS IS）', '1. MIT License & Provided "AS IS"'),
                          tr(
                            'LuminaScale 本体源码遵循 MIT License 开源免费提供，不附带任何明示或默示担保。开发者不对因使用、中断、系统兼容、硬件异常或操作不当引起的数据丢失、设备损耗或间接损害承担赔偿责任，处理重要原件前请务必自行备份。',
                            'LuminaScale source code is released under the MIT License without warranty of any kind, express or implied. The authors are not liable for data loss, hardware wear, or indirect damages. Always back up important originals before processing.',
                          ),
                        ),
                        sectionBlock(
                          tr('2. 第三方引擎与 AI 模型许可隔离', '2. Third-Party Runtimes & AI Model Weights'),
                          tr(
                            '内置或按需下载的第三方组件（ncnn、ONNX Runtime、FFmpeg、libmpv、RNNoise 等）与模型权重（Real-ESRGAN、Real-CUGAN、RIFE、CodeFormer、UVR、MobileCLIP2 等）版权归原作者所有，遵循各自原许可协议。部分模型（如 CodeFormer / S-Lab 1.0）限制非商业用途，用于商业场景前请自行核验上游许可并承担合规责任。',
                            'Bundled or downloaded third-party runtimes (ncnn, ONNX Runtime, FFmpeg, libmpv, RNNoise) and AI model weights (Real-ESRGAN, Real-CUGAN, RIFE, CodeFormer, UVR, MobileCLIP2, etc.) remain the property of their respective authors under their own licenses. Some models (e.g. CodeFormer / S-Lab 1.0) restrict commercial use; users are solely responsible for upstream license compliance.',
                          ),
                        ),
                        sectionBlock(
                          tr('3. AI 重建边界与合法素材授权', '3. AI Reconstruction Limits & Lawful Content'),
                          tr(
                            'AI 超分、人脸精修、光流补帧与人声分离均属于概率推测重建，不保证与原始物理事实完全一致，请勿用于司法取证、医疗诊断等严肃场景。请仅处理您拥有合法著作权、肖像权及使用授权的素材，严禁用于侵权或违法用途。',
                            'AI upscaling, face restoration, interpolation, and vocal separation synthesize plausible details and do not guarantee physical fidelity. Do not rely on outputs for forensic, legal, or medical evidence. Process only media you have lawful rights to use.',
                          ),
                        ),
                        sectionBlock(
                          tr('4. 高负载硬件提示', '4. Sustained Hardware Load'),
                          tr(
                            '长时间 GPU/Vulkan/DirectML 满载运算会显著提升功耗与温度，请确保设备散热与供电良好；如出现驱动重置或过热降频，请调低分块或切换均衡/保守性能模式。',
                            'Sustained GPU/Vulkan/DirectML workloads increase power draw and heat. Ensure adequate cooling and power delivery, and lower tile size or performance mode if throttling occurs.',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    TextButton.icon(
                      onPressed: () => WindowsWindowBridge.openExternalUrl(
                        kLuminaLicenseUrl,
                      ),
                      icon: const Icon(Icons.description_outlined, size: 15),
                      label: Text(tr('查看 MIT 协议', 'MIT License')),
                    ),
                    const SizedBox(width: 4),
                    TextButton.icon(
                      onPressed: () => WindowsWindowBridge.openExternalUrl(
                        kLuminaThirdPartyLicensesUrl,
                      ),
                      icon: const Icon(Icons.inventory_2_outlined, size: 15),
                      label: Text(tr('第三方许可清单', 'Third-Party List')),
                    ),
                    const Spacer(),
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(tr('我知道了', 'Close')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<String?> _queryInstalledMsiProductCode() async {
    if (!Platform.isWindows) return null;
    try {
      // 1. Fast path: explicit ProductCode written by LuminaScale v1.2.0+ installer
      final regRes = await Process.run('reg', [
        'query',
        r'HKCU\Software\LuminaScale\Installer',
        '/v',
        'ProductCode',
      ]);
      if (regRes.exitCode == 0) {
        final match = RegExp(r'\{[0-9A-Fa-f-]{36}\}')
            .firstMatch(regRes.stdout.toString());
        if (match != null) return match.group(0);
      }
      // 2. Fallback: scan standard Windows per-user Uninstall registry for LuminaScale
      final scanRes = await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        r"Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like 'LuminaScale*' } | Select-Object -ExpandProperty PSChildName -First 1",
      ]);
      if (scanRes.exitCode == 0) {
        final match = RegExp(r'\{[0-9A-Fa-f-]{36}\}')
            .firstMatch(scanRes.stdout.toString());
        if (match != null) return match.group(0);
      }
    } catch (_) {}
    return null;
  }

  Future<void> _startSafeUninstallFlow(BuildContext context) async {
    final colors = Theme.of(context).colorScheme;

    // Confirmation Step 1: Warn about uninstall scope & active jobs
    final step1 = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: colors.error, size: 22),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                tr('确认卸载 LuminaScale？', 'Uninstall LuminaScale?'),
                style: const TextStyle(
                  fontSize: 16.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        content: Text(
          tr(
            '卸载将移除安装目录中的主程序、运行库、内置模型与桌面/开始菜单快捷方式。\n\n请先确保已保存成品并停止正在处理的任务。确定要进入下一步卸载确认吗？',
            'Uninstalling will remove the application binaries, runtimes, bundled starter models, and shortcuts.\n\nMake sure no active jobs are running. Continue to final confirmation?',
          ),
          style: TextStyle(
            fontSize: 13,
            height: 1.55,
            color: colors.onSurfaceVariant,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr('取消', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: colors.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('继续卸载 (1/2)', 'Continue (1/2)')),
          ),
        ],
      ),
    );
    if (step1 != true || !context.mounted) return;

    // Confirmation Step 2: Explicit checkbox + red confirm button to prevent misclicks
    var acknowledged = false;
    final step2 = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setInner) => AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: colors.error.withValues(alpha: 0.45)),
          ),
          title: Row(
            children: [
              Icon(Icons.delete_forever_rounded, color: colors.error, size: 22),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  tr('最终确认卸载（防误触）', 'Final Uninstall Confirmation'),
                  style: TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w800,
                    color: colors.error,
                  ),
                ),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tr(
                  '点击下方确认后，LuminaScale 将立即关闭并启动 Windows 安装程序卸载向导。',
                  'After confirming below, LuminaScale will close immediately and launch the Windows uninstaller.',
                ),
                style: TextStyle(
                  fontSize: 13,
                  height: 1.55,
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => setInner(() => acknowledged = !acknowledged),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Checkbox(
                        value: acknowledged,
                        activeColor: colors.error,
                        onChanged: (v) =>
                            setInner(() => acknowledged = v ?? false),
                      ),
                      Expanded(
                        child: Text(
                          tr(
                            '我已确认要卸载 LuminaScale，且非误点',
                            'I confirm I want to uninstall LuminaScale',
                          ),
                          style: const TextStyle(
                            fontSize: 12.8,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('算了，保留软件', 'Keep App')),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: colors.error),
              onPressed: acknowledged ? () => Navigator.pop(ctx, true) : null,
              child: Text(tr('确认卸载并退出 (2/2)', 'Uninstall & Exit (2/2)')),
            ),
          ],
        ),
      ),
    );
    if (step2 != true || !context.mounted) return;

    final productCode = await _queryInstalledMsiProductCode();
    if (!context.mounted) return;
    if (productCode == null) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          title: Text(
            tr('当前为绿色便携版', 'Portable Edition Detected'),
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
          ),
          content: Text(
            tr(
              '未检测到 MSI 安装记录（您正在运行免安装便携版或开发版）。\n\n如需移除，直接关闭软件并删除程序所在文件夹即可，不会在系统留下任何注册表项。',
              'No MSI installation record was found (portable or dev build).\n\nSimply close the app and delete its folder to remove it cleanly.',
            ),
            style: TextStyle(
              fontSize: 13,
              height: 1.55,
              color: colors.onSurfaceVariant,
            ),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(tr('我知道了', 'OK')),
            ),
          ],
        ),
      );
      return;
    }

    await Process.start(
      'msiexec.exe',
      ['/x', productCode],
      mode: ProcessStartMode.detached,
    );
    exit(0);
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
