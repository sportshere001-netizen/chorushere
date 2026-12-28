import 'package:flutter/foundation.dart';

enum LogLevel { info, warn, error }

class LogEntry {
  final DateTime timestamp;
  final LogLevel level;
  final String tag;
  final String message;

  LogEntry({
    required this.timestamp,
    required this.level,
    required this.tag,
    required this.message,
  });

  String get formatted {
    final h = timestamp.hour.toString().padLeft(2, '0');
    final m = timestamp.minute.toString().padLeft(2, '0');
    final s = timestamp.second.toString().padLeft(2, '0');
    final lvl = level.name.toUpperCase().padRight(5);
    return '[$h:$m:$s] [$lvl] [$tag] $message';
  }
}

class AppLogger {
  static const int _maxEntries = 300;
  static final List<LogEntry> _entries = [];
  static final ValueNotifier<int> version = ValueNotifier<int>(0);

  static List<LogEntry> get entries => List.unmodifiable(_entries);

  static void info(String tag, String message) => _add(LogLevel.info, tag, message);
  static void warn(String tag, String message) => _add(LogLevel.warn, tag, message);

  static void error(String tag, String message, [Object? err]) {
    final full = err == null ? message : '$message ($err)';
    _add(LogLevel.error, tag, full);
  }

  static void _add(LogLevel level, String tag, String message) {
    final entry = LogEntry(
      timestamp: DateTime.now(),
      level: level,
      tag: tag,
      message: message,
    );
    _entries.add(entry);
    if (_entries.length > _maxEntries) {
      _entries.removeAt(0);
    }
    if (kDebugMode) {
      debugPrint(entry.formatted);
    }
    version.value++;
  }

  static void clear() {
    _entries.clear();
    version.value++;
  }

  static String exportAll() => _entries.map((e) => e.formatted).join('\n');
}