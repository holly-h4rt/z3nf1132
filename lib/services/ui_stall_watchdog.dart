import 'dart:async';

import 'webdav_debug_log.dart';

/// UI isolate lag watchdog: **Only does evidence collection and self-healing, not any
/// interception**.
///
/// ## Why is it necessary (issue #52 / #53 / #58) These three reports are all in the same form:
/// `ANR... Input dispatching timed out... Waited 5001ms for FocusEvent(hasFocus=false)`, the main
/// thread `state=R`, and the stack is all in `libapp.so` (Dart compiled product), `RssHwmKb ≈ 1.2
/// GB`. Because the release package does not come with the `--split-debug-info` symbol table,
/// `libapp.so` only has `.dynsym`, and **cannot be symbolized**, the three times it can only give
/// speculations such as "memory high pressure + main isolate busy", and the specific page cannot be
/// located.
///
/// This watchdog fills in the missing dimension: **how long it was stuck and what state it was in
/// at that time**. It runs in the UI isolate itself, so once the UI isolate is occupied for a long
/// time, the timer will not trigger on time; the interval measured when the next trigger is the
/// lower bound of the jam duration.
///
/// ## Why use a 1 second timer instead of something else?
/// * `SchedulerBinding.addTimingsCallback` is only called back when **out of frame**, and is determined when the interface is still.
/// Can't understand the difference between "stuck" and "idle";
/// * Heartbeat is the only way to tell if an isolate is alive without any frames.
/// Only one monotonic clock reading and comparison is performed per tick, and the overhead is negligible.
///
/// ## Monotonic clock + life cycle (2026-11-09 Corrected forensic false alarm) The old
/// implementation uses `DateTime.now()` to calculate the interval, and it is a **wall clock**: the
/// user changes the system time, NTP adjusts the time, the device goes to deep sleep, and the
/// application exits the background and is frozen by the system, which will cause the difference to
/// skyrocket. In the actual measurement log, there have been "stutters" of `15938050ms` (≈4.4
/// hours) and `life=detached/paused` - that is not because the UI is stuck, but because the Timer
/// is frozen along with the process, and the entire background time is included in the recovery.
///
/// Now:
/// * The timing is changed to [Stopwatch] (`CLOCK_MONOTONIC`), which only increases but does not go back, and is not affected by the table change;
/// * [setForeground] is driven by `didChangeAppLifecycleState`, non-foreground **directly stops the heartbeat**,
/// Return to the foreground to reset the baseline, and the background time will not be counted at all;
/// * The interval exceeding [maxPlausibleStall] is regarded as process suspension/deep sleep (the UI is really stuck for so long and has been ANR
/// Killed), only reset the baseline and do not report it to avoid contaminating the log.
///
/// ## Constraints
/// * Report backdoor [WebdavDebugLog.logAlways] (not controlled by diagnostic switch)——
/// Ordinary users should turn off the diagnostic log when publishing, otherwise this clue will never be obtained;
/// * **Low Frequency**: A maximum of one record of similar lags will be recorded every [reportInterval] to avoid writing yourself as a new lag source;
/// * Does not contain any sensitive strings (only duration, life cycle, cache occupation).
class UiStallWatchdog {
  UiStallWatchdog._();

  /// Heartbeat interval.
  static const Duration period = Duration(seconds: 1);

  /// Only when this interval is exceeded is it considered "stuck" (anything below it is ordinary
  /// scheduling jitter, not worth remembering).
  static const Duration threshold = Duration(milliseconds: 2500);

  /// The minimum reporting interval for similar lags.
  static const Duration reportInterval = Duration(seconds: 30);

  /// Intervals exceeding this length of time cannot be caused by real UI freezes and will be
  /// discarded as "Process Suspended".
  static const Duration maxPlausibleStall = Duration(seconds: 30);

  /// Monotonic clock, the process starts running as soon as it starts.
  static final Stopwatch _clock = Stopwatch()..start();
  static int _nowUs() => _clock.elapsedMicroseconds;

  static Timer? _timer;
  static bool _started = false;
  static bool _foreground = true;
  static int _lastTickUs = 0;
  static int _lastReportUs = -1;

  /// Additional on-site information (current page, life cycle, cache occupation is determined by
  /// the caller).
  static String Function()? _contextBuilder;

  /// Stuttering self-healing callback (release memory cache, etc.).
  static void Function(Duration stall)? _onStall;

  static bool get isRunning => _timer != null;

  /// Start the watchdog and call it repeatedly without side effects.
  ///
  /// [context] is called only when **stuttering occurs (it cannot be adjusted in advance, otherwise
  /// it will measure its own overhead). [onStall] The duration of the lag is received, used to
  /// release the cache to save itself. [foreground] transmits the actual life cycle at startup;
  /// subsequent changes are synchronized by [setForeground].
  static void start({
    String Function()? context,
    void Function(Duration stall)? onStall,
    bool foreground = true,
  }) {
    if (_started) return;
    _started = true;
    _foreground = foreground;
    _contextBuilder = context;
    _onStall = onStall;
    _lastReportUs = -1;
    _armTimer();
  }

  /// Driven by `WidgetsBindingObserver.didChangeAppLifecycleState`.
  ///
  /// Cancel the heartbeat when you retreat to the background (which saves power by the way);
  /// restart the heartbeat when you return to the foreground and **reset the baseline**, so that
  /// the entire period of background freeze/deep sleep will not be counted as a "UI freeze".
  static void setForeground(bool foreground) {
    if (_foreground == foreground) return;
    _foreground = foreground;
    if (!foreground) {
      _timer?.cancel();
      _timer = null;
    } else {
      _armTimer();
    }
  }

  static void _armTimer() {
    if (!_started || !_foreground) return;
    // Each time (re)mounting, the reference is set to "this moment" to avoid bringing in the gap before stopping the watch.
    _lastTickUs = _nowUs();
    _timer ??= Timer.periodic(period, (_) => _tick());
  }

  static void stop() {
    _started = false;
    _timer?.cancel();
    _timer = null;
    _contextBuilder = null;
    _onStall = null;
  }

  static void _tick() {
    final now = _nowUs();
    final gapUs = now - _lastTickUs;
    _lastTickUs = now;
    if (!_started || !_foreground) return;
    if (gapUs < threshold.inMicroseconds) return;
    // The process is frozen/the first heartbeat when the system resumes after deep sleep is not a UI freeze.
    if (gapUs > maxPlausibleStall.inMicroseconds) return;
    if (_lastReportUs >= 0 &&
        now - _lastReportUs < reportInterval.inMicroseconds) {
      return;
    }
    _lastReportUs = now;

    final gap = Duration(microseconds: gapUs);
    var extra = '';
    try {
      extra = _contextBuilder?.call() ?? '';
    } catch (_) {
      // Unavailability of on-site information will not affect the main process
    }
    WebdavDebugLog.logAlways('[stall] UI thread stuck ${gap.inMilliseconds}ms$extra');
    try {
      _onStall?.call(gap);
    } catch (_) {}
  }
}
