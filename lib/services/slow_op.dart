import 'webdav_debug_log.dart';

/// Slow operation timing (for diagnosis, added on 2026-11-27).
///
/// ## Why is it needed?
///
/// The most critical line in the real machine log is: ``` [tap] dropped frame 1724ms (build 0ms, raster 6ms,
/// vsync waits for 1717ms,...) ``` `vsync waits for 1717ms` = After the vsync signal arrives, the UI thread
/// passes **1.7 seconds** before starting to build this frame; while the build time is only 0ms and
/// the raster time is only 6ms - indicating that these 1.7 seconds** are not included in Flutter at
/// all. In Build/Raster, the entire main thread is occupied by something else. During that time,
/// the Android main thread does not dispatch MotionEvent and does not process IME keys ⇒ **"Click
/// any button twice" "Click the keyboard twice"**.
///
/// Just looking at the frame log can only tell that "the main thread was blocked for 1.7 seconds",
/// and **can't tell which step it was blocked**. This tool sets a timer for each step on the
/// startup/restoration link. If the threshold is exceeded, a line is recorded. The next log can
/// directly name the culprit.
///
/// ## Constraints
///
/// * The threshold [threshold] is deliberately set low (200ms): steps below this value are not a problem.
/// * Drop to disk is synchronous IO, so **only writes when the threshold is exceeded**, with zero overhead on the normal path.
/// * Does not change any behavior, only measures (timing in `finally`, exceptions are still thrown).
class SlowOp {
  SlowOp._();

  /// It takes more than this time to be considered "slow".
  static const Duration threshold = Duration(milliseconds: 200);

  /// The minimum interval between similar slow operation logs to avoid screen refresh.
  ///
  /// ⚠️ **Frequency limiting** by operation name, instead of sharing a global timestamp: Slow steps
  /// on the startup link occur **continuously** (custom classification → recent files → disk...),
  /// global frequency limiting will swallow up the next few **all** - the real murderer was missed
  /// in the actual measurement.
  static const Duration reportInterval = Duration(seconds: 3);

  static final Map<String, DateTime> _lastReportAt = {};

  /// Measure an asynchronous operation; record a `[slow operation]` log when it exceeds [threshold].
  ///
  /// [name] Write only the business name (such as `resume refresh.load audio`) without any user data.
  static Future<T> run<T>(String name, Future<T> Function() body) async {
    final sw = Stopwatch()..start();
    try {
      return await body();
    } finally {
      sw.stop();
      // Note: `return;` cannot be used here to exit early - `return` in `finally`
      // will swallow the return value of `return await body()` above (it will also trigger
      // return_without_value warning). You can only use if nesting.
      if (sw.elapsed >= threshold) {
        final now = DateTime.now();
        final last = _lastReportAt[name];
        if (last == null || now.difference(last) >= reportInterval) {
          _lastReportAt[name] = now;
          WebdavDebugLog.logAlways('[Slow operation] $name ${sw.elapsedMilliseconds}ms');
        }
      }
    }
  }
}
