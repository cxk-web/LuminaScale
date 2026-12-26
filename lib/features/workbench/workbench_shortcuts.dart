import 'package:material_ui/material_ui.dart';

import '../../core/theme/lumina_theme.dart';

/// Returns true when the user is currently typing inside an editable text field,
/// so single-key shortcuts (`Space`, `Delete`, `0`, `1`, arrows) do not hijack text input.
bool isEditableFocusActive() {
  final focus = FocusManager.instance.primaryFocus;
  final ctx = focus?.context;
  if (ctx == null) return false;
  if (ctx.widget is EditableText) return true;
  return ctx.findAncestorWidgetOfExactType<EditableText>() != null;
}

class ShortcutLegendItem {
  const ShortcutLegendItem({
    required this.keys,
    required this.zhLabel,
    required this.enLabel,
  });

  final String keys;
  final String zhLabel;
  final String enLabel;
}

const List<ShortcutLegendItem> kLuminaDesktopShortcuts = [
  ShortcutLegendItem(
    keys: 'Ctrl + 1 / 2',
    zhLabel: '切换「画质超分」与「音频工坊」',
    enLabel: 'Switch Upscaler / Audio Studio',
  ),
  ShortcutLegendItem(
    keys: 'Ctrl + O',
    zhLabel: '导入当前工作区素材',
    enLabel: 'Import media into active workspace',
  ),
  ShortcutLegendItem(
    keys: 'Ctrl + V',
    zhLabel: '粘贴剪贴板截图 / 图片或文件直接加入队列',
    enLabel: 'Paste clipboard image or files directly into queue',
  ),
  ShortcutLegendItem(
    keys: 'Ctrl + Enter',
    zhLabel: '开始 / 停止当前批量任务',
    enLabel: 'Start / Stop batch processing',
  ),
  ShortcutLegendItem(
    keys: 'Ctrl + P',
    zhLabel: '触发 / 取消实时 AI 对比或 15s 音频试听',
    enLabel: 'Run / Cancel live AI preview or 15s audio audition',
  ),
  ShortcutLegendItem(
    keys: 'Space',
    zhLabel: '音频播放/暂停 · 图片对比按住/切换看原图',
    enLabel: 'Audio play/pause · Toggle original image peek',
  ),
  ShortcutLegendItem(
    keys: '↑ / ↓',
    zhLabel: '切换上一项 / 下一项队列任务',
    enLabel: 'Select previous / next queue item',
  ),
  ShortcutLegendItem(
    keys: '← / → (Shift)',
    zhLabel: '音频工坊微调播放指针 ±1s（按住 Shift 精调 ±0.1s）',
    enLabel: 'Audio Studio scrub ±1s (hold Shift for ±0.1s)',
  ),
  ShortcutLegendItem(
    keys: 'Delete',
    zhLabel: '移除当前选中任务（非运行中）',
    enLabel: 'Remove selected idle task',
  ),
  ShortcutLegendItem(
    keys: '0 / 1',
    zhLabel: '对比视口适配窗口 / 1:1 原比例缩放',
    enLabel: 'Compare viewport Fit / 1:1 zoom',
  ),
];

/// Clean keycap legend rendered inside SettingsDialog.
class LuminaShortcutsLegend extends StatelessWidget {
  const LuminaShortcutsLegend({super.key, required this.english});

  final bool english;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final item in kLuminaDesktopShortcuts)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Container(
                  constraints: const BoxConstraints(minWidth: 96),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.06)
                        : Colors.black.withValues(alpha: 0.05),
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(
                      color: isDark
                          ? Colors.white.withValues(alpha: 0.14)
                          : Colors.black.withValues(alpha: 0.12),
                    ),
                  ),
                  child: Text(
                    item.keys,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontFamily: 'Consolas',
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: LuminaColors.accentCyan,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    english ? item.enLabel : item.zhLabel,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.onSurface.withValues(alpha: 0.85),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
