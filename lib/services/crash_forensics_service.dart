import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

/// Crash forensics (Dart side), paired with native `CrashForensics.kt`.
///
/// ## background
/// When users reported that "the application crashes when opening it", the cloud computer environment does not have wireless adb, release packages and logcat.
/// The only scene that can be obtained is the exit record left by the system itself. Native side use
/// `ApplicationExitInfo` (API 30+) Place it on the market at the earliest opportunity of the next startup; this class is responsible for:
/// 1. After startup, export the natively written archive to a public directory that is easily accessible to the user;
/// 2. Also write down the uncaught errors in the **Dart layer** (native forensics can only see process-level death, not the
/// A more common scenario is "Dart throws an exception but the process is alive").
///
/// ## Why not reuse WebdavDebugLog `WebdavDebugLog.enabled` in the release package is `false`
/// (release specification), and crash forensics **must** work under the premise of zero user
/// operation - he cannot be required to turn on the switch first, nor can he be asked to install a
/// special diagnostic package. The positioning of the two is different: that one is "I want to see
/// a certain link", and this one is "automatically retaining a certificate if something goes
/// wrong".
///
/// ## Security Constraints (Important) Every entry in this class **never throws an exception**: If
/// forensics becomes a new source of crashes, it puts the cart before the horse.
class CrashForensicsService {
  CrashForensicsService._();

  static const MethodChannel _channel =
      MethodChannel('com.n1g31.z3nf113/crash_forensics');

  /// Public archive directory: the same as `webdav_debug.log`, users can take it out with any file
  /// manager.
  static const String publicDir = '/storage/emulated/0/Z3nF113/crash';

  /// Test injection points: Cover the public archive directory.
  ///
  /// [publicDir] is an Android-specific absolute path. If the unit test is run on the host
  /// (Windows/Linux), it will definitely not be written into it - it will silently take the "return
  /// to native" branch, which means that the disk download itself is not tested. After changing the
  /// directory to a temporary directory, you can verify that "the file and content pair are
  /// actually written, and the directory will be automatically created if it does not exist."
  @visibleForTesting
  static String? publicDirOverride;

  static String get _dir => publicDirOverride ?? publicDir;

  /// The maximum number of characters written to the stack in a single report (overlong stacks will
  /// cover up really useful headers).
  static const int _maxStackChars = 20000;

  /// The filename prefix reported by the Dart layer - the only one allowed to be pruned.
  static const String dartErrorPrefix = 'dart_error_';

  // ────────────────────────────────────────────────────────────────────
  // "Which version and model is this machine?"——The report header must be brought with you
  // ────────────────────────────────────────────────────────────────────

  /// Summary of "installation package fingerprint + model" cached after startup.
  ///
  /// **Why it is necessary**: `dart_error_*` originally only wrote "device/version see the same
  /// directory exit_*.txt", and it **does not contain the version number**. 2026-09-25 The actual
  /// test has the consequences - I have 13 reports in hand, but I can't tell whether they come from
  /// 3.0.0 or a self-built diagnostic package. I can only rely on the installation time in the same
  /// directory `exit_*` to infer.
  static String? _environmentLine;

  /// Write the "installation package fingerprint + model" summary (called by `main.dart` after
  /// `runApp()` **fetches it**).
  ///
  /// Deliberately **injected** by the caller instead of fetching it yourself in this class:
  /// fetching it requires `await` native channel and `device_info_plus`, and this class will be run
  /// directly on the host by unit test - once the player service
  /// (`MpvAudioOutputService.buildStamp()`) is `import` here, the unit test will be dragged into
  /// `media_kit`. It's cleanest to pass in a ready-made string.
  ///
  /// ⚠️ Never change it to "await in `recordError`": no new waits are allowed on the crash path. If
  /// you can't get it, keep `null`, and write the report truthfully `(Unknown)` - it's better to have
  /// missing fields than to be slow or delayed.
  static void setEnvironmentLine(String? line) {
    final v = line?.trim();
    _environmentLine = (v == null || v.isEmpty) ? null : v;
  }

  /// Environment line for report header (test injectable; priority higher than
  /// [setEnvironmentLine]).
  @visibleForTesting
  static String? environmentLineOverride;

  // ────────────────────────────────────────────────────────────────────
  // Noise Reduction Gate: Don’t max out the report list for the same mistake
  // ────────────────────────────────────────────────────────────────────

  static final CrashErrorThrottle _throttle = CrashErrorThrottle();

  /// For testing: clear the throttling status to avoid mutual inhibition between use cases.
  @visibleForTesting
  static void resetThrottle() => _throttle.reset();

  /// Error signature: `kind` + error text + stack previous [frames] frames.
  ///
  /// Including stack together in the signature is **necessary**: the same `kind` (e.g.
  /// `FlutterError`) may come from completely different bugs, and just looking at kind will
  /// mistakenly merge them into one. On the other hand, when the same bug is triggered repeatedly,
  /// the signature must be **word for word** identical** - the 12 copies of dispose-NPE of
  /// 2026-09-25 just meet the requirements (the error text and the top frame of the stack are the
  /// same every time), so they can be correctly merged into one.
  static String signatureOf(
    String kind,
    Object error,
    StackTrace? stack, {
    int frames = 6,
  }) {
    final buf = StringBuffer()
      ..write(kind)
      ..write('\u0000')
      ..write(_clip('$error', 300));
    if (stack != null) {
      final lines = '$stack'.split('\n');
      final n = lines.length < frames ? lines.length : frames;
      for (var i = 0; i < n; i++) {
        buf
          ..write('\u0000')
          ..write(_clip(lines[i].trim(), 160));
      }
    }
    return buf.toString();
  }

  static String _clip(String s, int max) =>
      s.length <= max ? s : s.substring(0, max);

  /// Called at startup: Let the native perform forensics and mirror the private archive to the
  /// public directory.
  ///
  /// [suppress] = **Do not fill in** report names (the caller uses [selectSuppressed] to calculate
  /// from "Delivered Ledger" and "Public Directory Status") - those are old reports that the user
  /// actively deleted. Passing empty set = old full copy behavior (security degradation when
  /// running for the first time and when the ledger is unavailable).
  ///
  /// ⚠️ **Must be called after `runApp()`** - internally `await` a native channel, and any wait
  /// before `runApp()` may slow down/hang the startup (lesson from 2026-09-23). Forensics is to
  /// serve the **next** crash, and the speed of this startup has nothing to do with it.
  ///
  /// Returning `null` means that the result cannot be obtained (the native channel is unavailable,
  /// etc.), and the caller should silently skip it.
  static Future<CrashForensicsResult?> checkPreviousExit({
    Iterable<String> suppress = const <String>[],
  }) async {
    try {
      final raw = await _channel.invokeMethod<String>(
        'exportToPublicDir',
        suppress.isEmpty ? null : suppress.toList(),
      );
      return CrashForensicsResult.parse(raw);
    } catch (_) {
      return null;
    }
  }

  // ────────────────────────────────────────────────────────────────────
  // "Do not add back reports deleted by users" - Delivery Ledger
  // ────────────────────────────────────────────────────────────────────

  /// List **all** `.txt` report names in the public archive directory (in ascending order).
  ///
  /// Division of labor with [listExitReports]: The one that serves "whether to prompt the user",
  /// only look at `exit_*` / `java_crash_*`; this method serves the "delivery ledger" and must
  /// cover **all** files that the native image will copy (including `dart_error_*` and
  /// `unsupported_sdk*.txt`), otherwise the ledger will be missed, and the missed entries will
  /// still be filled in after being deleted. Returns an empty list on failure.
  static List<String> listAllReports() {
    try {
      final dir = Directory(_dir);
      if (!dir.existsSync()) return const <String>[];
      return dir
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .where((n) => n.toLowerCase().endsWith('.txt'))
          .toList()
        ..sort();
    } catch (_) {
      return const <String>[];
    }
  }

  /// Figure out "don't catch" report names: those that have been delivered but are no longer in the
  /// public directory.
  ///
  /// The semantics are "deleted by the user": every time the native file is started, the missing
  /// files in the private archive will be added to the public directory. Therefore, after the user
  /// manually deletes the old report, it will be resurrected as it is, looking like "a bunch of
  /// crashes again" (2026-09-28 user actual test). Pure function, convenient for unit testing; the
  /// return value has been sorted, and the channel parameters are stable.
  static List<String> selectSuppressed(
    Iterable<String> delivered,
    Set<String> present,
  ) {
    return delivered.where((n) => !present.contains(n)).toList()..sort();
  }

  /// Merged delivery ledger: **Old ledger ∪ Current status of public directory**, only the most
  /// recent [maxLedger] entries are retained.
  ///
  /// It is necessary to set an upper limit: the private archive is capped at 40 copies, but the
  /// ledger will be accumulated across versions and reinstallations. Without an upper limit, it
  /// will be a list of strings that will only get longer. Cropping discards the oldest file based
  /// on the timestamp in the file name; even if a certain name is clipped, the consequence is only
  /// that "the old report may be filled in again if it is deleted" and does not affect the new
  /// report.
  static List<String> mergeLedger(
    Iterable<String> delivered,
    Iterable<String> present, {
    int maxLedger = 200,
  }) {
    final set = <String>{...delivered, ...present};
    if (set.length <= maxLedger) return set.toList()..sort();
    final byStamp = set.toList()
      ..sort((a, b) => _stampOfName(a).compareTo(_stampOfName(b)));
    return byStamp.sublist(byStamp.length - maxLedger)..sort();
  }

  /// Overview of the archive directory (used for diagnostic logs). Returns `null` on failure.
  static Future<String?> describe() async {
    try {
      return await _channel.invokeMethod<String>('describe');
    } catch (_) {
      return null;
    }
  }

  // ────────────────────────────────────────────────────────────────────
  // Criteria for “whether to prompt the user”
  // ────────────────────────────────────────────────────────────────────

  /// The file name prefix of the **process abnormal exit** class report (generated by
  /// [CrashForensics.kt] on the native side).
  ///
  /// * `exit_*` - Crash in `ApplicationExitInfo` / ANR / Initialization failed;
  /// * `java_crash_*` - Java/Kotlin Uncaught exception.
  static const List<String> _exitReportPrefixes = ['exit_', 'java_crash_'];

  /// Whether the report belongs to the "abnormal exit" category.
  ///
  /// `dart_error_*` **Deliberately not counted**: Dart layer uncaught errors (Flutter framework
  /// errors, asynchronous exceptions in zones) usually do not kill the process at all, and treating
  /// it as "last abnormal exit" to prompt the user is a false positive - the user will think that
  /// they have really crashed. It will still be exported to `crash/` for troubleshooting, but no
  /// prompt will pop up.
  static bool isExitReportName(String name) =>
      _exitReportPrefixes.any(name.startsWith);

  /// List the file names (in ascending order) of **abnormal exit class** reports in the public
  /// archive directory. Returns an empty list on failure.
  ///
  /// Use a public directory instead of a native private archive: the prompt copy says "The report
  /// has been saved to Z3nF113/crash", so you must **really have this file** to prompt (when the
  /// export fails, you would rather not say it than give a false address).
  static List<String> listExitReports() {
    try {
      final dir = Directory(_dir);
      if (!dir.existsSync()) return const <String>[];
      final names = dir
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .where(isExitReportName)
          .toList()
        ..sort();
      return names;
    } catch (_) {
      return const <String>[];
    }
  }

  /// Select from [current] what is not in [notified] (pure function, easy for unit testing).
  ///
  /// The criterion is based on **file name** to remove duplicates: the file name contains the crash
  /// timestamp, and the same report always has the same name, so "the report was deleted and
  /// re-exported" will not be prompted twice.
  static List<String> selectUnnotified(
    List<String> current,
    List<String> notified,
  ) {
    if (current.isEmpty) return const <String>[];
    final seen = notified.toSet();
    return current.where((n) => !seen.contains(n)).toList();
  }

  /// Log a Dart uncaught error.
  ///
  /// Strategy: **Write the public directory synchronously first** (Dart layer errors are mostly not
  /// fatal, but synchronous writing can ensure that the disk has been written at the moment of
  /// "imminent crash"). When the public directory is not writable (for example, the storage
  /// permission is not granted), **fall back to the native** write private directory (no
  /// permissions are required, it must be writable).
  ///
  /// ## Noise reduction (2026-09-25 added) It turns out that this is unconditional synchronous disk
  /// writing: a real `dispose()` NPE flushed 12 reports in 4 minutes; if an error is thrown in
  /// `build()` / animation / scrolling, dozens of reports can be written per second - **Synchronous
  /// IO**, the cost of holding down the UI thread is greater than the error itself. Now go through
  /// [CrashErrorThrottle.admit]: the same error repeated within the window is only counted but not
  /// written to the disk**. When the disk is written after the window, the number of suppressions
  /// is written into the report (**noise reduction but no information loss**).
  static void recordError(String kind, Object error, StackTrace? stack) {
    // Anticipated noise filtering (2026-11-01): Dart first channel query may be earlier than
    // The native handler is registered and throws MissingPluginException (this itself is a race condition, the caller has already
    // Added retry policy). Before collecting evidence, release and discard according to **narrow matching** (abnormal type + specific channel name).
    // Prevent it from escaping to runZonedGuarded and writing a report every time it is cold booted - the real machine has been flashed 20 times in a row.
    // Only match these two channels and never swallow other MissingPluginException (that may be a real problem).
    if (error is MissingPluginException) {
      final msg = '${error.message}';
      if (msg.contains('com.n1g31.z3nf113/share_intent') ||
          msg.contains('com.n1g31.z3nf113/audio_session')) {
        return;
      }
    }

    final now = DateTime.now();

    final suppressed = _throttle.admit(signatureOf(kind, error, stack), now);
    if (suppressed == null) return; // Repeat within window: only counting, not writing to disk

    final body = buildDartErrorReport(
      kind: kind,
      error: error,
      stack: stack,
      now: now,
      maxStackChars: _maxStackChars,
      suppressedCount: suppressed,
    );

    var written = false;
    try {
      final dir = Directory(_dir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      File(p.join(_dir, '$dartErrorPrefix${now.millisecondsSinceEpoch}.txt'))
          .writeAsStringSync(body, flush: true);
      written = true;
      // Cutting should be done "after you have successfully written it": if you haven't written it in, there will be nothing to cut.
      _throttle.trim(_dir);
    } catch (_) {
      written = false;
    }

    if (!written) {
      // No await: Synchronous wait should not be introduced on the crash path.
      unawaited(() async {
        try {
          await _channel.invokeMethod<String>('recordDartError', {
            'kind': kind,
            'message': '$error',
            'stack': truncate(stack?.toString(), _maxStackChars),
          });
        } catch (_) {
          // Just forget it if you can't remember it. Never throw it away because of this.
        }
      }());
    }
  }

  /// Assemble Dart error report text (pure function, convenient for unit testing).
  ///
  /// [environmentLine] defaults to [_environmentLine] cached during startup; [suppressedCount] is
  /// "the number of times the same error has been suppressed in this session". When it is 0, this
  /// line is not written.
  static String buildDartErrorReport({
    required String kind,
    required Object error,
    required StackTrace? stack,
    required DateTime now,
    int maxStackChars = _maxStackChars,
    String? environmentLine,
    int suppressedCount = 0,
  }) {
    final env = environmentLine ??
        environmentLineOverride ??
        _environmentLine ??
        '(Unknown - the startup period has not been obtained yet; you can refer to the exit_*.txt file in the same directory)';

    final buf = StringBuffer()
      ..writeln('==================== Z3nF113 Crash Forensics ====================')
      ..writeln('Type: Dart Uncaught Error ($kind)')
      ..writeln('Generation time: ${now.toIso8601String()}')
      ..writeln('Device/Version: $env')
      ..writeln('Note: Dart layer errors usually do not kill the process, so they may not appear in the system')
      ..writeln('"Abnormal exit" record; but it is "abnormal performance seen by the user"')
      ..writeln('Common root causes, and timestamps can be corroborated with native reports in the same directory.');
    if (suppressedCount > 0) {
      buf.writeln(
          'Repeat: The same error has been suppressed $suppressedCount times in this session (only the first copy is retained to avoid maxing out the directory)');
    }
    buf
      ..writeln('==========================================================')
      ..writeln('Error: $error')
      ..writeln('')
      ..writeln('--- stack ---')
      ..writeln(truncate(stack?.toString(), maxStackChars) ?? '(no stack)');
    return buf.toString();
  }

  /// Truncate overly long text and mark "Truncated" at the end (the content will not be lost
  /// silently).
  static String? truncate(String? text, int maxChars) {
    if (text == null) return null;
    if (text.length <= maxChars) return text;
    return '${text.substring(0, maxChars)}\n... (truncated, original length ${text.length} characters)';
  }
}

/// The result of a native export action.
///
/// What is natively returned is a row of compact strings (`MethodChannel` is only convenient for
/// passing basic types), and this class is responsible for parsing it into structured results - the
/// parsing logic is made into a pure factory [parse], and unit tests can directly cover various
/// return values.
class CrashForensicsResult {
  const CrashForensicsResult({
    required this.newReports,
    required this.skipped,
    this.suppressed = 0,
    this.dir,
    this.raw,
    this.error,
  });

  /// The number of reports that are actually added to the public directory this time (those that
  /// already exist will not be counted).
  ///
  /// ⚠️ It is not the criterion of "whether to prompt the user or not" (that is determined by
  /// [CrashForensicsService.listExitReports] and the persistent "prompted" set, see
  /// `main.dart::_maybeNotifyCrashReports`) - once the report is deleted, the same crash will be
  /// re-copied and "added" here again. This field is only used to enable diagnostic logging.
  final int newReports;

  /// The number of copies that already exist in the public directory and are skipped this time.
  final int skipped;

  /// The number of copies (old reports that the user has deleted) that were **deliberately not
  /// copied** because they were on the "Do Not Replace" list.
  ///
  /// It is not an abnormal signal, but positive evidence that "what the user deleted has not been
  /// revived"; when there is a problem, this sentence can directly explain "why my old report has
  /// not come back."
  final int suppressed;

  /// Public archive directory (not empty on success).
  final String? dir;

  /// The original string returned by the native method is convenient for log troubleshooting.
  final String? raw;

  /// Reason for failure (null on success).
  final String? error;

  /// Whether new crash reports are detected.
  bool get hasNewReport => newReports > 0;

  /// Parse the native return value. **Any unrecognized input is degenerated into "no report"
  /// instead of throwing an exception. **
  ///
  /// Native may return:
  /// * `ok:<new>:<skip>:<suppress>:<directory>`
  /// * `no-reports` (Private directories have not been reported yet, the most common - never crashed)
  /// * `mkdir-failed:<directory>` (The public directory cannot be created, usually because the storage permission is not granted)
  /// * `error:<Exception name>:<Message>`
  /// * `null` (channel not available)
  static CrashForensicsResult parse(String? raw) {
    if (raw == null || raw.isEmpty) {
      return const CrashForensicsResult(newReports: 0, skipped: 0);
    }
    if (raw == 'no-reports') {
      return const CrashForensicsResult(newReports: 0, skipped: 0, raw: 'no-reports');
    }
    if (raw.startsWith('ok:')) {
      final parts = raw.split(':');
      // ok:<new>:<skip>:<suppress>:<directory>; the directory itself may contain ':' (Windows style path),
      // Therefore, it is only divided according to the first 4 delimiters, and the rest are put back into the directory as they are.
      if (parts.length >= 5) {
        final added = int.tryParse(parts[1]) ?? 0;
        final skipped = int.tryParse(parts[2]) ?? 0;
        final suppressed = int.tryParse(parts[3]) ?? 0;
        final dir = parts.sublist(4).join(':');
        return CrashForensicsResult(
          newReports: added,
          skipped: skipped,
          suppressed: suppressed,
          dir: dir.isEmpty ? null : dir,
          raw: raw,
        );
      }
      // Unrecognized ok form: Treat as "no new addition", but keep raw for troubleshooting.
      return CrashForensicsResult(newReports: 0, skipped: 0, raw: raw);
    }
    return CrashForensicsResult(newReports: 0, skipped: 0, raw: raw, error: raw);
  }
}

/// "Don't overload the report directory for the same error".
///
/// ## Why is it needed (2026-09-25 actual test)
/// [CrashForensicsService.recordError] went `writeAsStringSync(flush: true)`
/// —— **Synchronous IO**, but it turns out that it is executed unconditionally, so:
/// * One time `dispose()`'s NPE spawned **12** reports within 4 minutes;
/// * If an error is thrown in `build()` / animation / scroll callback, dozens of copies can be written per second, and the UI thread is synchronized
/// The writing disk is stuck - that hurts the user experience more than the error itself.
///
/// ## Two gates
/// 1. **Same signature throttling**: There is only one copy of the same signature in [sameSignatureWindow], and the number of repetitions during this period
/// Add them up and write them into the report text when the market is actually placed after the window (**noise reduction, but no information lost**);
/// 2. **Total cropping**: When `dart_error_*` in the directory exceeds [maxReports], press the
/// The oldest timestamp is deleted and only the latest [keepReports] is retained.
/// ⚠️ **Only recognizes `dart_error_` prefix** —— `exit_*` / `java_crash_*` and the user’s own prefix
/// Any files that come in are not moved (native reports are the authoritative evidence, Dart reports are the reproducible noise).
///
/// Deliberately **not doing cross-process persistence**: preferences should not be read again on
/// the crash path (may be slow, may fail). The price is "the first copy will be re-released every
/// cold start", which is covered by the total amount of pruning - the directory is at best
/// [keepReports] copies, which is enough for subsequent troubleshooting.
@visibleForTesting
class CrashErrorThrottle {
  CrashErrorThrottle({
    this.sameSignatureWindow = const Duration(minutes: 5),
    this.maxReports = 40,
    this.keepReports = 20,
  });

  /// The same signature can only be reported once within this period of time.
  final Duration sameSignatureWindow;

  /// If `dart_error_*` in the directory exceeds this number, cropping will be triggered.
  final int maxReports;

  /// The latest number of copies to keep after cropping.
  final int keepReports;

  final Map<String, _SignatureState> _states = <String, _SignatureState>{};

  /// Determine whether a mistake should be placed.
  ///
  /// * Return `null` ⇒ **Suppress** (repeat within the window, only count, the caller does not write to the disk);
  /// * Return to `int` ⇒ **should be placed**, the value is "the number of times it has been suppressed before" (the first time is 0).
  int? admit(String signature, DateTime now) {
    final st = _states[signature];
    if (st == null) {
      _states[signature] = _SignatureState(firstAt: now);
      return 0;
    }
    if (now.difference(st.firstAt) < sameSignatureWindow) {
      st.suppressed++;
      return null;
    }
    final suppressed = st.suppressed;
    st
      ..firstAt = now
      ..suppressed = 0;
    return suppressed;
  }

  /// Crop the oldest `dart_error_*` in [dir] and return the number of deleted copies. **Any failure
  /// is swallowed. **
  int trim(String dir) {
    try {
      final d = Directory(dir);
      if (!d.existsSync()) return 0;
      final files = <File>[];
      for (final e in d.listSync()) {
        if (e is! File) continue;
        if (!p.basename(e.path).startsWith(CrashForensicsService.dartErrorPrefix)) {
          continue;
        }
        files.add(e);
      }
      if (files.length <= maxReports) return 0;
      final dropCount = files.length - keepReports;
      if (dropCount <= 0) return 0;
      files.sort((a, b) => stampOf(a.path).compareTo(stampOf(b.path)));
      var removed = 0;
      for (final f in files.take(dropCount)) {
        try {
          f.deleteSync();
          removed++;
        } catch (_) {
          // If you cannot delete a single one, it will not affect the others.
        }
      }
      return removed;
    } catch (_) {
      return 0;
    }
  }

  /// Get the millisecond timestamp (`dart_error_<ms>.txt`) from the file name; if it cannot be
  /// obtained, it degrades to mtime.
  @visibleForTesting
  static int stampOf(String path) {
    final byName = _stampOfName(path);
    if (byName != 0) return byName;
    try {
      return File(path).lastModifiedSync().millisecondsSinceEpoch;
    } catch (_) {
      return 0;
    }
  }

  /// Clear the throttling status (for testing).
  @visibleForTesting
  void reset() {
    _states.clear();
  }
}

/// The throttling status of a single signature.
class _SignatureState {
  _SignatureState({required this.firstAt});

  /// The time when it is released for the first time in this window.
  DateTime firstAt;

  /// The number of times it has been suppressed in this window.
  int suppressed = 0;
}

/// Get the millisecond timestamp from the report file name, if not, return 0 (**not** fallback
/// mtime - the caller decides individually).
///
/// The report name is in the form `exit_<milliseconds>_<reason>.txt` / `java_crash_<milliseconds>.txt` /
/// `dart_error_<milliseconds>.txt`. **Only take the first paragraph of numbers**: If the following reason
/// code is also spelled in, `exit_<13digit>_10` will become a 15-digit number, which will be ranked
/// after 14-digit numbers such as `exit_<13digit>_5` - so the "older report" will be judged as "newer"
/// instead, and the sorting will be wrong (revised on 2026-09-28).
int _stampOfName(String path) {
  final m = RegExp(r'\d+').firstMatch(p.basename(path));
  if (m == null) return 0;
  return int.tryParse(m.group(0)!) ?? 0;
}
