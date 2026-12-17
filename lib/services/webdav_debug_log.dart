import 'dart:async';
import 'dart:io';

/// WebDAV/Remote Streaming Diagnostic Log.
///
/// Directly append to `/storage/emulated/0/Z3nF113/webdav_debug.log`, used when USB / adb cannot be
/// used (such as cloud computer environment), you can use any file manager to remove the log.
///
/// Design constraints:
/// * The main process must not be affected by logging - all exceptions will be swallowed;
/// * The release package also outputs (does not depend on debugPrint/adb);
/// * Files exceeding [_maxBytes] will be automatically cleared and rewritten to avoid long-term growth and filling up the storage;
/// * Automatically desensitize `user:pass@` credentials in URL to prevent logs from revealing passwords.
class WebdavDebugLog {
  WebdavDebugLog._();

  /// Log file path (consistent with the App’s existing /storage/emulated/0/Z3nF113 directory).
  static const String filePath = '/storage/emulated/0/Z3nF113/webdav_debug.log';

  /// If it exceeds this size (2MB), it will be cleared and rewritten.
  static const int _maxBytes = 2 * 1024 * 1024;

  /// Master switch. After troubleshooting, you can set false before publishing (keep the code for
  /// next time troubleshooting).
  ///
  /// It was temporarily turned on while troubleshooting remote encryption (cryptremote) playback issues. The issue has been resolved and changed back to false.
  /// Reused as **general diagnostic log** from 2026-09-15: Android/{data,obb} restricted directory
  /// New/written failures (root_shizuku_service) will also be dropped to the disk through this, which is convenient in an environment without adb.
  /// Take out the shell command and stderr directly. After the troubleshooting is completed, be sure to change it back to false before releasing the version.
  /// 2026-09-15 Temporarily enabled during video black screen diagnosis: used to collect black screen player errors and
  /// Automatically roll back the judgment record; be sure to change it back to false after the black screen problem is located and resolved.
  /// 2026-09-16 Remote SMB/FTP/SFTP Playback lag three times fixed (sequential streaming→Range reverse generation block cache
  /// → 0 byte response repair) was enabled during the period. The user's actual measurement has been solved and is now changed back to false.
  /// 2026-09-23 **Re-open** during RootlessJamesDSP "incompatibility" troubleshooting: collection required
  /// "Actually effective mpv audio output (AO)" and other runtime evidence (see
  /// `MpvAudioOutputService`). ⚠️ **Must be changed back to false before release**.
  /// 2026-09-23 v2.1.6 release: changed back to false.
  /// 2026-09-27 "After both audio and video are played in the background, the video will crash and crash" again during the investigation**
  /// Turn on **: All 10 crash reports are `CRASH_NATIVE` and the system does not provide trace (no adb), so you can only rely on
  /// `Z3nF113AudioHandler` In the `[bg]` sequence of key actions of attach/retirement/detach,
  /// Determine which step was last executed before the crash. ⚠️ **Must be changed back to false before release**.
  /// 2026-09-28 v3.2.0 release: changed back to false.
  /// 🔴 **Blood lessons (be sure to read this before turning on this switch)**: This switch is not just about "Whether to write logs to the SD card",
  /// It **ever** also determines whether `MpvAudioOutputService`'s AO delayed readback diagnostics run
  /// (2026-09-28 decoupled to [aoDiagnostics]); the diagnostic path
  /// **Nude native `getProperty`**, and has a maximum **11 second window** of "8s bottom + 3s inner layer"; player
  /// Once destroyed during this period, it is use-after-free (`CRASH_NATIVE` and no stack, `try/catch` cannot be caught).
  /// ⇒ **(Before decoupling) every package released with it comes with a hanging window that "occasionally crashes during playback"**,
  /// And its presence is extremely low (it only leaves traces in webdav_debug.log of this file).
  /// ⇒ In any case: **Must return to false before publishing, and check with grep.
  /// Don't believe the text description in WORKLOG/memory that says "it should have been turned off". **
  /// ⚠️⚠️ **Temporarily set to true** from 2026-09-28: Video background playback "repeatedly crashes in and out of the play page"
  /// Forensic build. After fetching the log (`/storage/emulated/0/Z3nF113/webdav_debug.log` and
  /// `.prev` **taken together**)** must be changed back to false before re-release**, and grep to check——
  /// Don't believe the text description in WORKLOG/memory that says "it should have been turned off".
  /// 2026-09-28 Night: After the real machine retest `7204ac6` (takeover and decommissioning) **user confirmed that it no longer crashes** ⇒
  /// Evidence collection ended, **has been changed back to false**.
  ///
  /// **Decoupled** from AO diagnosis (see [aoDiagnostics]): Turning this switch on will no longer
  /// install the 11-second naked native hanging window, so the forensic package will no longer come
  /// with its own crash cause and will not lead forensics to wrong conclusions.
  ///
  /// The runtime is controlled and persisted by the "Settings → General → Diagnosis → Debug
  /// logging" switch; the initial value here is just the bottom line before the preference is read,
  /// and will be overwritten by the user's choice after startup.
  static bool enabled = false;

  /// **Independent switch** for AO (audio output) delayed readback diagnostics, turned off by
  /// default.
  ///
  /// ## Why must it be separated from [enabled] (2026-09-28 Bloody Lessons)
  ///
  /// `MpvAudioOutputService.schedulePlaybackDiagnostics` will hang "8s bottom + inner layer 3s"
  /// delayed readback window of up to **11 seconds**, and run **naked native `getProperty`**; once
  /// the player is destroyed during this period, it is use-after-free (`CRASH_NATIVE`, the system
  /// does not give trace, `try/catch` cannot catch native segmentation fault). It turns out that
  /// the two share a `enabled` switch** ⇒ When opening the file log in order to catch crashes, this
  /// hanging window will also be installed ⇒ The diagnostic package comes with a crash cause of
  /// "accidental crash during playback". When collecting evidence, it is easy to draw the wrong
  /// conclusion that "the previous round of repairs was invalid". ⇒ Only enable [enabled] to catch
  /// crashes; set this switch to true only when checking AO (enable both to truly subscribe).
  static bool aoDiagnostics = false;

  /// Log lines to be written to disk (memory buffer).
  ///
  /// ## Why buffering is necessary instead of writing files directly (2026-11-28 critical fix)
  ///
  /// The old implementation is `file.writeAsStringSync(line, mode: FileMode.append, flush: true)` -
  /// **sync + flush**, written as `/storage/emulated/0/...`, on Android it is **FUSE** mounted
  /// (sdcardfs/fuse). A "write + fsync" of FUSE requires the user mode daemon. When the storage is
  /// busy (**and the storage is exactly busy: Z3nF113 is scanning the entire directory tree**), a
  /// single write can take hundreds of milliseconds or even seconds.
  ///
  /// And this synchronous writing occurs on **UI isolate** ⇒ Every time a line of log is recorded,
  /// the interface will be stuck**. The time point of the "main thread blocked for 1724ms" in the
  /// real machine log is exactly after the probe writes the line "probe starts v3" in the log - the
  /// probe creates the lag it wants to measure.
  ///
  /// Now change it to: writing logs only puts one line into the memory queue (nanosecond level),
  /// and the actual disk placement is completed by [flush] using the **fully asynchronous** file
  /// API (`await file.writeAsString`). Asynchronous writing is executed by the IO thread, and UI
  /// isolate just awaits ⇒ **No longer blocks the interface**, while retaining the persistence of
  /// `flush: true` (the crash scene is not lost).
  static final List<String> _pending = <String>[];

  /// Drop throttling timer: Save high-frequency logs in batches to avoid open/close once per line.
  static Timer? _flushTimer;

  /// Whether it is being written to disk (to prevent concurrent writing of the same file).
  static bool _flushing = false;

  /// Write a line of log (**asynchronous disk placement**, see the description of [_pending]).
  static void log(String msg) {
    if (!enabled) return;
    _write(msg);
  }
  /// Write a line of log that is not controlled by [enabled]. It is only used for "low frequency,
  /// must appear, user does not have adb" failure scene.
  ///
  /// ## Why is this hole needed (2026-11-04, issue #55)
  ///
  /// [enabled] is the release red line (default is false), but problems such as "SMB is connected
  /// but cannot see the sharing" can only occur at the moment of failure: users cannot keep full
  /// logs open for a bug for a long time. So here it is only open to **enumeration failure**
  /// `logAlways`: a machine will only write a short paragraph (including host/user name/status code
  /// at all levels) when entering the root directory and cannot enumerate the share. Normally, zero
  /// writing is used, and the password is not included. In conjunction with "feedback can be
  /// accompanied by runtime logs", users no longer need to ask "do they have logs" for such
  /// questions in the future?
  ///
  /// ⚠️ Before adding a new call point, please confirm: **Low frequency + must appear + does not
  /// contain sensitive strings**, all three are indispensable.
  static void logAlways(String msg) {
    _write(msg);
  }

  static void _write(String msg) {
    try {
      final ts = DateTime.now().toIso8601String();
      _pending.add('[$ts] $msg\n');
      _scheduleFlush();
    } catch (_) {
      // Logs must not affect the main process
    }
  }

  /// Arrange a disk drop (combined writes within 300ms).
  ///
  /// Use `Timer` instead of `scheduleMicrotask`: The microtask queue will be delayed indefinitely
  /// by other microtasks (directory traversal, etc.) on the UI isolate, but the log will not be
  /// written to disk.
  static void _scheduleFlush() {
    _flushTimer ??= Timer(const Duration(milliseconds: 300), () {
      _flushTimer = null;
      // ignore: unawaited_futures
      flush();
    });
  }

  /// Write the buffer's log **asynchronously** to the file.
  ///
  /// The asynchronous file API (`await`) is used throughout the process, IO is completed in the IO
  /// thread, and UI isolate does not block. The caller does not need to await (it has built-in
  /// concurrency protection).
  static Future<void> flush() async {
    if (_flushing) return;
    if (_pending.isEmpty) return;
    _flushing = true;
    final lines = _pending.join();
    _pending.clear();
    try {
      final file = File(filePath);
      final parent = file.parent;
      if (!await parent.exists()) {
        await parent.create(recursive: true);
      }
      // If the upper limit is exceeded, it will be cleared and rewritten (asynchronous length(), no synchronous stat will be performed).
      final len = await file.length();
      if (len > _maxBytes) {
        await file.writeAsString('', mode: FileMode.write, flush: true);
      }
      await file.writeAsString(lines, mode: FileMode.append, flush: true);
    } catch (_) {
      // Logs must not affect the main process
    } finally {
      _flushing = false;
      // During the placement period, new rows were saved → queue again.
      if (_pending.isNotEmpty) _scheduleFlush();
    }
  }

  /// **Synchronized** disk placement (only used in key scenes where "files must be loaded
  /// immediately", such as before a crash).
  ///
  /// Most logs can be run through [flush]; this method is only used when the process is about to be
  /// killed by the system and there is no time to wait for the 300ms throttling window (for
  /// example, actively dropping the disk when switching to the background).
  static void flushSync() {
    try {
      _flushTimer?.cancel();
      _flushTimer = null;
      if (_pending.isEmpty) return;
      final file = File(filePath);
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      if (file.existsSync() && file.lengthSync() > _maxBytes) {
        file.writeAsStringSync('', mode: FileMode.write, flush: true);
      }
      final text = _pending.join();
      _pending.clear();
      file.writeAsStringSync(text, mode: FileMode.append, flush: true);
    } catch (_) {
      // Logs must not affect the main process
    }
  }

  /// When starting, save the log of the last run as `webdav_debug.log.prev`.
  ///
  /// ## Why the scene must be secured
  ///
  /// The crash to be located in this project is a **native segmentation fault** (`CRASH_NATIVE`).
  /// The process dies on the spot, and the system does not provide a trace. At this time, the last
  /// line of the log is the last statement executed before the crash. It is the only basis for
  /// answering "which step did the crash occur in an adb-free environment?"
  ///
  /// But after the crash, the user will definitely **re-open the application** to see the results, and the `[boot]` sequence will immediately go to the same
  /// Files continue to be appended, burying the real scene deeper and deeper (2026-09-27 There was an incident in the real machine that "only the remaining files in the log are
  /// Once boot, `[bg]` does not have a single line, resulting in this round of positioning only relying on inference).
  /// So each time you start, copy the existing content to `.prev`:
  /// * `.log` remains continuous (without losing history or making the main log invisible to the file manager);
  /// * `.prev` is always "**the period** before this startup", which is the crash scene.
  ///
  /// Only one generation is retained (covered every time). When taking out the log, please take
  /// `webdav_debug.log` and `webdav_debug.log.prev` together.
  static void snapshotPrevious() {
    if (!enabled) return;
    try {
      // First, write the buffer to disk, ensuring that.prev contains the last few lines "before this startup".
      flushSync();
      final file = File(filePath);
      if (!file.existsSync() || file.lengthSync() == 0) return;
      final prev = File('$filePath.prev');
      if (prev.existsSync()) {
        prev.deleteSync();
      }
      file.copySync(prev.path);
    } catch (_) {
      // Logs must not affect the main process
    }
  }

  /// Clear the log (can be called every time you start a new troubleshooting).
  static void clear() {
    try {
      _flushTimer?.cancel();
      _flushTimer = null;
      _pending.clear();
      final file = File(filePath);
      if (file.parent.existsSync()) {
        file.writeAsStringSync('', mode: FileMode.write, flush: true);
      }
    } catch (_) {}
  }

  /// Desensitization: Replace the credentials in `scheme://user:pass@host` with `***:***`.
  static String mask(String text) {
    try {
      return text.replaceAllMapped(
        RegExp(r'(https?://)([^/@\s]+):([^/@\s]+)@'),
        (m) => '${m.group(1)}***:***@',
      );
    } catch (_) {
      return text;
    }
  }
}
