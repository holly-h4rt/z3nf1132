import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// One captured log line.
@immutable
class DebugLogLine {
  const DebugLogLine(this.time, this.text);

  final DateTime time;
  final String text;

  String get formatted {
    String two(int value) => value.toString().padLeft(2, '0');
    String three(int value) => value.toString().padLeft(3, '0');
    return '${two(time.hour)}:${two(time.minute)}:${two(time.second)}.'
        '${three(time.millisecond)}  $text';
  }
}

/// Result of one logcat read.
@immutable
class LogcatSnapshot {
  const LogcatSnapshot({
    required this.ok,
    required this.lines,
    required this.error,
    this.pid,
  });

  final bool ok;
  final List<String> lines;
  final String error;
  final int? pid;
}

/// In-memory capture of the app's own log output plus a bridge to Android
/// logcat.
///
/// The app has historically written diagnostics to files because users could
/// not reach logcat without adb. This service makes the same information
/// visible inside the app: `print`/`debugPrint` calls are captured by the
/// zone in `main.dart`, and the native logcat bridge returns this process's
/// logcat lines.
class DebugLogService {
  DebugLogService._();

  static final DebugLogService instance = DebugLogService._();

  static const MethodChannel _channel = MethodChannel(
    'com.n1g31.z3nf113/debug_logcat',
  );

  static const int maxAppLines = 3000;
  static const int _maxLineChars = 8000;

  final ListQueue<DebugLogLine> _appLines = ListQueue<DebugLogLine>();
  int _dropped = 0;

  List<DebugLogLine> get appLines => List<DebugLogLine>.unmodifiable(_appLines);

  int get droppedAppLines => _dropped;

  /// Captures one line of Dart output. Multi-line strings are split so the
  /// viewer can render them as separate rows.
  void addAppLine(String message) {
    final raw = message.trimRight();
    if (raw.isEmpty) return;
    final now = DateTime.now();
    for (final line in raw.split('\n')) {
      if (line.isEmpty) continue;
      final text = redact(
        line.length > _maxLineChars
            ? '${line.substring(0, _maxLineChars)}…'
            : line,
      );
      if (_appLines.length >= maxAppLines) {
        _appLines.removeFirst();
        _dropped++;
      }
      _appLines.add(DebugLogLine(now, text));
    }
  }

  void clearAppLines() {
    _appLines.clear();
    _dropped = 0;
  }

  /// Reads this process's logcat. Never throws: callers always get a
  /// snapshot with either lines or an error message.
  Future<LogcatSnapshot> readLogcat({int maxLines = 800}) async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      return const LogcatSnapshot(
        ok: false,
        lines: <String>[],
        error: 'Android logcat is only available on Android.',
      );
    }
    try {
      final result = await _channel.invokeMapMethod<String, Object?>(
        'read',
        <String, Object?>{'maxLines': maxLines},
      );
      if (result == null) {
        return const LogcatSnapshot(
          ok: false,
          lines: <String>[],
          error: 'Empty logcat response.',
        );
      }
      final lines =
          (result['lines'] as List<Object?>?)
              ?.map((Object? line) => redact(line.toString()))
              .toList(growable: false) ??
          const <String>[];
      return LogcatSnapshot(
        ok: result['ok'] == true,
        lines: lines,
        error: (result['error'] as String?) ?? '',
        pid: result['pid'] as int?,
      );
    } on MissingPluginException {
      return const LogcatSnapshot(
        ok: false,
        lines: <String>[],
        error: 'The Android logcat bridge is not available.',
      );
    } on PlatformException catch (error) {
      return LogcatSnapshot(
        ok: false,
        lines: const <String>[],
        error: error.message ?? error.code,
      );
    } catch (error) {
      return LogcatSnapshot(
        ok: false,
        lines: const <String>[],
        error: error.toString(),
      );
    }
  }

  static final RegExp _urlCredentials = RegExp(
    r'([a-z][a-z0-9+.-]*://[^:/\s]+:)[^@/\s]+@',
    caseSensitive: false,
  );
  static final RegExp _secretValue = RegExp(
    r'(password|passwd|pwd|token|secret)(\s*[=:]\s*)[^\s,;]+',
    caseSensitive: false,
  );
  static final RegExp _bearer = RegExp(
    r'(authorization\s*:\s*bearer\s+)\S+',
    caseSensitive: false,
  );

  /// Masks the most common credential shapes before a line is displayed or
  /// shared. Paths and other diagnostics stay readable.
  static String redact(String line) {
    return line
        .replaceAllMapped(_urlCredentials, (m) => '${m.group(1)}***@')
        .replaceAllMapped(_secretValue, (m) => '${m.group(1)}${m.group(2)}***')
        .replaceAllMapped(_bearer, (m) => '${m.group(1)}***');
  }

  @visibleForTesting
  void resetForTest() {
    _appLines.clear();
    _dropped = 0;
  }
}
