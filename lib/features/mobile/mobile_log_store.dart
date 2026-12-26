import 'package:flutter/foundation.dart';

class MobileLogEntry {
  const MobileLogEntry({
    required this.timestamp,
    required this.tag,
    required this.message,
    this.isError = false,
  });

  final DateTime timestamp;
  final String tag;
  final String message;
  final bool isError;

  String get timeLabel {
    final h = timestamp.hour.toString().padLeft(2, '0');
    final m = timestamp.minute.toString().padLeft(2, '0');
    final s = timestamp.second.toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  String toLine() => '[$timeLabel] [$tag] $message';
}

/// Lightweight in-memory run log store powering the mobile `运行日志` cards
/// and `查看/分享/导出日志` actions in Settings.
class MobileLogStore extends ChangeNotifier {
  static final MobileLogStore instance = MobileLogStore._();
  MobileLogStore._();

  final List<MobileLogEntry> _entries = <MobileLogEntry>[];

  List<MobileLogEntry> get entries => List.unmodifiable(_entries);

  List<MobileLogEntry> recentFor(String tag, {int maxCount = 3}) {
    final filtered = _entries.where((e) => e.tag == tag).toList();
    if (filtered.length <= maxCount) return filtered.reversed.toList();
    return filtered.sublist(filtered.length - maxCount).reversed.toList();
  }

  void add(String tag, String message, {bool isError = false}) {
    _entries.add(
      MobileLogEntry(
        timestamp: DateTime.now(),
        tag: tag,
        message: message,
        isError: isError,
      ),
    );
    if (_entries.length > 400) {
      _entries.removeRange(0, _entries.length - 400);
    }
    notifyListeners();
  }

  void clear() {
    _entries.clear();
    notifyListeners();
  }

  String exportPlainText() {
    if (_entries.isEmpty) return '暂无运行记录';
    return _entries.map((e) => e.toLine()).join('\n');
  }
}
