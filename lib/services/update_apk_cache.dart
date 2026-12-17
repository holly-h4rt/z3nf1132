import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'webdav_debug_log.dart';

/// The installation package automatically downloaded by "Version Update" is the only manager in the
/// **app private cache directory**.
///
/// ## Why is this class needed? The "Version Update" page download APK uses [getTemporaryDirectory]
/// (`/data/user/0/<pkg>/cache` on Android), and the file name is `Z3nF113_update_<version>.apk`. After
/// downloading and handing it over to the system installer (`ACTION_VIEW` + FileProvider), the
/// application **cannot get a response of "has the installation been completed?" - so no one
/// deleted it. As a result, an installation package of more than ten MB is left in the private
/// cache every time it is updated. After several updates, the "application cache" becomes larger
/// and larger (this is what users reported).
///
/// Half-finished products are even worse: when the download fails/is canceled midway, the
/// half-written file is also not cleaned.
///
/// ## Cleaning time (three places, none of them depend on the installation results)
/// 1. **At startup**: [sweep] Clear historical packages exceeding [retention] (hang before new version detection,
/// Idempotent, silent on failure);
/// 2. **Before each download**: [sweep] again and protect this target file - the user clicks "Download and Install"
/// This means that the previous round has ended and the history package is useless;
/// 3. **Download failed**: [discard] Immediately delete the half-written file.
///
/// ⚠️ Deliberately **not doing** "Delete as soon as the installation returns": When using the
/// system installer, the application cannot know whether the user is "completed the installation"
/// or "still confirming". Deleting it immediately will make the installer unable to read the file
/// and the installation will fail (the temporary copy in `ApkInstallerService` is delayed for 24
/// hours for the same reason). The real bottom line is **the next startup**: when the new version
/// has been installed, the old installation package must be used up.
class UpdateApkCache {
  UpdateApkCache._();

  /// File name prefix. ⚠️ It is **completely consistent** with the historical version, so that the
  /// old packages that have accumulated on the user's machine can also be cleaned up at one start
  /// (changing the name is equivalent to letting go of the existing garbage).
  static const String prefix = 'Z3nF113_update_';

  static const String _suffix = '.apk';

  /// Expiration window: Update packages that remain in the cache beyond this time will be deemed to
  /// have completed the installation process.
  ///
  /// The retention period (24h) of the `ApkInstallerService` temporary file is the same as that of
  /// the temporary file - it is better to keep it for one more day than to take the risk of
  /// "deleting the file being read by the system installer".
  static const Duration retention = Duration(hours: 24);

  /// The target file for this download (the file name rule is only defined here once).
  ///
  /// [dirPathOverride] is the **test injection point**: the real machine cache path must not exist
  /// on the host. Failure to inject means that the cleanup logic itself has not been tested.
  static Future<File> targetFile(
    String version, {
    String? dirPathOverride,
  }) async {
    final dir = dirPathOverride ?? (await getTemporaryDirectory()).path;
    return File(p.join(dir, '$prefix$version$_suffix'));
  }

  /// Delete the **expired** update installation packages in the private cache and return the number
  /// of deleted ones.
  ///
  /// * [keepPath]: The files to be used this time will not be deleted no matter how old they are (to avoid being cleared by yourself right after downloading);
  /// * [dirPathOverride]: Test injection point (see [targetFile]);
  /// * **No exceptions are thrown** - Cleanup failure should only be "not cleaned" and should not become a new crash source
  /// (Same convention as `CacheCleanService`).
  static Future<int> sweep({
    String? keepPath,
    String? dirPathOverride,
  }) async {
    try {
      final base = dirPathOverride ?? (await getTemporaryDirectory()).path;
      final dir = Directory(base);
      if (!await dir.exists()) return 0;

      final cutoff = DateTime.now().subtract(retention);
      var deleted = 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        if (!isUpdateApk(entity.path)) continue;
        if (keepPath != null && p.equals(entity.path, keepPath)) continue;
        try {
          if ((await entity.stat()).modified.isAfter(cutoff)) continue;
          await entity.delete();
          deleted++;
        } catch (_) {}
      }
      if (deleted > 0) {
        WebdavDebugLog.log('[update] swept $deleted cached apk(s)');
      }
      return deleted;
    } catch (_) {
      return 0;
    }
  }

  /// Immediately delete an update installation package (the semi-finished product left by a failed
  /// download).
  ///
  /// Only files named [prefix] / [suffix] are recognized - if other paths are passed in (for
  /// example, the user's own files when the update page is downgraded to "browser download"), they
  /// will never be deleted without permission.
  static Future<void> discard(String path) async {
    if (!isUpdateApk(path)) return;
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// Whether managed by this class (`Z3nF113_update_*.apk`).
  static bool isUpdateApk(String path) {
    final name = p.basename(path);
    return name.startsWith(prefix) && name.endsWith(_suffix);
  }
}
