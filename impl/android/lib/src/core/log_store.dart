import 'package:flutter/foundation.dart';

enum LogLevel { debug, info, warn, error }

class LogEntry {
  LogEntry(this.level, this.message) : time = DateTime.now();
  final LogLevel level;
  final String message;
  final DateTime time;

  String get displayTime {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
  }

  String get levelLabel => switch (level) {
        LogLevel.debug => '调试',
        LogLevel.info => '信息',
        LogLevel.warn => '警告',
        LogLevel.error => '错误',
      };
}

/// App 内「运行日志」页的唯一数据源。原生核心与 Dart 侧都写到这里。
class LogStore {
  LogStore._();
  static final LogStore instance = LogStore._();

  final ValueNotifier<List<LogEntry>> entries = ValueNotifier<List<LogEntry>>(const []);

  void add(LogLevel level, String message) {
    final next = List<LogEntry>.of(entries.value)..add(LogEntry(level, message));
    // 日志页不需要无限增长；保留最近 2000 行足够定位问题。
    if (next.length > 2000) next.removeRange(0, next.length - 2000);
    entries.value = List.unmodifiable(next);
  }

  void note(String message, {LogLevel level = LogLevel.info}) => add(level, message);

  void clear() => entries.value = const [];
}
