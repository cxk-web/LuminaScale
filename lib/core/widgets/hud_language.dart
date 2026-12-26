import 'package:material_ui/material_ui.dart';

import 'translations.dart';

class HudLanguage extends InheritedWidget {
  const HudLanguage({super.key, required this.english, required super.child});
  final bool english;
  @override
  bool updateShouldNotify(HudLanguage oldWidget) =>
      oldWidget.english != english;
}

extension HudText on BuildContext {
  bool get englishHud =>
      dependOnInheritedWidgetOfExactType<HudLanguage>()?.english ?? false;
  String ui(String source) => englishHud ? toEnglish(source) : source;
  String hud(String zh, String en) => englishHud ? en : zh;
}

class UiText extends StatelessWidget {
  const UiText(
    this.source, {
    super.key,
    this.style,
    this.maxLines,
    this.overflow,
    this.textAlign,
    this.softWrap,
  });
  final String source;
  final TextStyle? style;
  final int? maxLines;
  final TextOverflow? overflow;
  final TextAlign? textAlign;
  final bool? softWrap;

  @override
  Widget build(BuildContext context) => Text(
    context.ui(source),
    style: style,
    maxLines: maxLines,
    overflow: overflow,
    textAlign: textAlign,
    softWrap: softWrap,
  );
}

class UiTooltip extends StatelessWidget {
  const UiTooltip({
    super.key,
    required this.message,
    required this.child,
    this.waitDuration,
  });
  final String message;
  final Widget child;
  final Duration? waitDuration;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: context.ui(message),
    waitDuration: waitDuration,
    child: child,
  );
}
