import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

/// The **only implementation** of "clearing the Z3nF113 cache directory".
///
/// ## Why is this class necessary? This logic previously had two copies that were repeated line by
/// line** (the automatic cleaning timer of `main.dart`, the "Clear Cache" button of the settings
/// page), both of which read "Clear all content under `/storage/emulated/0/Z3nF113` except
/// `Backups`". This project has repeatedly failed in the problem of "one change ≠ all changes", and
/// this is the **only place where the user site will be deleted** - missing one change is
/// equivalent to losing diagnostic data.
///
/// ## The real accident on 2026-09-25 (the direct cause of the existence of this category)
/// The user reproduced the crash as expected, but:
/// * No reports can be seen in `Z3nF113/crash/`, and there are no reports in `webdav_debug.log`;
/// * Every time the application is started, it prompts "The last abnormal exit was detected, and the diagnostic report has been saved to Z3nF113/crash".
/// Even if there is no abnormality in this startup.
///
/// The root cause is the old implementation of this class: automatic cleaning (when interval > 0 **execute immediately every time**)
/// `Z3nF113/` The entire subtree except `Backups` is deleted - including `crash/` and `webdav_debug.log`.
/// then:
/// 1. The crash report (`exit_*.txt` in the private archive) will be exported into `crash/` → prompt at next startup;
/// 2. Automatic cleaning deleted `crash/` in the same session;
/// 3. The next time it is started, the same report** is exported as a new** → another prompt... **endless**.
/// And "reports only exist in private directories, and public directories are always empty" exactly explains what the user said "no logs are generated."
///
/// Therefore, the retention list is explicitly written down here, and **diagnostic data and user
/// data are not included in the cleaning scope**.
class CacheCleanService {
  CacheCleanService._();

  /// Z3nF113 root directory: the unified storage point for all cached/temporary data of the
  /// application.
  static const String basePath = '/storage/emulated/0/Z3nF113';

  /// Entries that match **direct children** of [basePath] by name are **never deleted** when
  /// cleaning.
  ///
  /// ⚠️ Please think twice before adding something here: for every item missing from the list, a
  /// "clear cache" operation will permanently delete it.
  static const Set<String> preservedNames = {
    'Backups', // User Backup: Settings / Apps / Vault Export
    'crash', // Crash forensics report - the only crash scene, you can never get it back if you delete it
    'Receive', // Files received by "Quick Transfer": user data, not cache
    'webdav_debug.log', // Diagnostic log without adb environment (may be writing)
  };

  /// The running directory that needs to be rebuilt after cleaning (if it is missing, the caller
  /// will get an exception).
  static const List<String> runtimeDirs = ['cache', '.remote_cache', '.nomedia'];

  /// Whether this entry must be retained.
  static bool shouldPreserve(String name) => preservedNames.contains(name);

  /// Asynchronous cleanup (executed in a separate isolate to avoid blocking the UI).
  ///
  /// [basePathOverride] is the **test injection point**: the real machine path must not exist on
  /// the host. Failure to inject means that the cleaning logic itself is not tested.
  static Future<int> wipe({String? basePathOverride}) {
    final path = basePathOverride ?? basePath;
    // Only capture a String (passable across isolates); do not capture Directory in a closure,
    // That would cause cleanup to fail silently due to inability to serialize (this has happened historically).
    return Isolate.run(() => wipeSync(path));
  }

  /// Sync Cleanup [base]: Delete all entries except [preservedNames] and rebuild [runtimeDirs].
  ///
  /// Returns the number of deleted entries. **No exceptions are thrown** - Cleanup failure should
  /// only be "not cleaned" and should not become a new crash source. If the directory does not
  /// exist, it returns 0 (not created).
  static int wipeSync(String base) {
    final baseDir = Directory(base);
    if (!baseDir.existsSync()) return 0;

    var deleted = 0;

    void wipeDirectory(Directory dir) {
      try {
        for (final entity in dir.listSync()) {
          // Only the **top** subkey sets are retained in the list; old files within the retained directories are still listed according to their respective
          // Life cycle management (such as crash/cutting by number of copies from the native side).
          if (dir.path == baseDir.path && shouldPreserve(p.basename(entity.path))) {
            continue;
          }
          if (entity is File) {
            try {
              entity.deleteSync();
              deleted++;
            } catch (_) {}
          } else if (entity is Directory) {
            wipeDirectory(entity);
            try {
              entity.deleteSync();
              deleted++;
            } catch (_) {}
          }
        }
      } catch (_) {}
    }

    wipeDirectory(baseDir);

    // After cleaning, rebuild the necessary running directory to avoid exceptions caused by missing directories on the caller.
    for (final sub in runtimeDirs) {
      try {
        Directory(p.join(base, sub)).createSync(recursive: true);
      } catch (_) {}
    }
    // Rebuild the.nomedia tag file to ensure that the remote thumbnail cache is still not indexed by the media library after cleaning.
    try {
      final marker = File(p.join(base, '.nomedia', '.nomedia'));
      if (!marker.existsSync()) marker.createSync();
    } catch (_) {}

    return deleted;
  }
}
