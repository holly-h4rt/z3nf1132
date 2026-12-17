import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'cache_clean_service.dart';
import 'update_apk_cache.dart';

/// Implementation of scanning and cleaning of **Junk Cleanup** on the "Space" page.
///
/// ## Scope (three places, all caches that are "deleted without affecting user data")
/// 1. Z3nF113 public cache directory (`/storage/emulated/0/Z3nF113`) - **Delete range and
/// `CacheCleanService.wipe` Strict consensus**: all reserved items are passed
/// `CacheCleanService.shouldPreserve` Judgment, this category** will never maintain a second reservation list**
/// (This project has failed many times with "One change ≠ Change completed"; once the retention list is out of sync, user data will be lost).
/// `Backups` / `crash` / `Receive` / `webdav_debug.log` are neither considered garbage nor will they ever be deleted.
/// 2. The remaining remote cache directory of the old version (the same list cleared by "Clear Remote Cache" on the settings page).
/// 3. app private cache ([getTemporaryDirectory]): various temporary files. Among them ** have not expired
/// Version update installation package** (within [UpdateApkCache.retention] 24h window) may be the system installer
/// Scanning and cleaning of files being read are skipped (see the class annotation of [UpdateApkCache] for details).
///
/// ## Convention (same as `CacheCleanService`) **No exceptions will be thrown** - Cleanup failure
/// should only be "not cleaned" and should not become a new crash source. Scanning/statistics are
/// always executed in a separate isolate to avoid large cache directories blocking the UI.
class JunkCleanService {
  JunkCleanService._();

  /// The remaining cache locations of the old version (the same list as the settings page
  /// `_clearRemoteCache`, do not maintain it separately).
  static const List<String> _legacyCacheDirs = [
    '/storage/emulated/0/Android/data/com.n1g31.z3nf113/cache/remote_cache',
    '/storage/emulated/0/Android/data/com.n1g31.z3nf113/cache/remote_thumbnails',
  ];

  /// [scan] The meaning of the returned subscript.
  static const int idxZ3nf113Cache = 0;
  static const int idxLegacyCache = 1;
  static const int idxAppTemp = 2;

  /// Scan the trash volume that can be cleaned.
  ///
  /// Returns the number of bytes in a triplet (see [idxZ3nf113Cache] etc.): `[Z3nF113 public cache, legacy residual cache,
  /// app private temporary file]`.
  static Future<List<int>> scan() async {
    try {
      final tempDir = await getTemporaryDirectory();
      return await Isolate.run(() => _scanSync([
            CacheCleanService.basePath,
            ..._legacyCacheDirs,
            tempDir.path,
          ]));
    } catch (_) {
      return const [0, 0, 0];
    }
  }

  /// Execute cleaning and return the actual number of bytes released (the difference between the
  /// scans before and after cleaning, which will not be falsely reported when individual files are
  /// occupied and cannot be deleted).
  static Future<int> clean() async {
    var freed = 0;
    try {
      final before = await scan();

      // ① Z3nF113 public cache directory: CacheCleanService is the **only** cleaning entry
      // (Keep the manifest/run directory rebuild/.nomedia tags all over there).
      await CacheCleanService.wipe();

      // ② The cache directory remaining from the old version: delete the entire directory (consistent with the settings page).
      for (final dir in _legacyCacheDirs) {
        try {
          final d = Directory(dir);
          if (d.existsSync()) await d.delete(recursive: true);
        } catch (_) {}
      }

      // ③ app private cache: skip unexpired update installation packages and delete all others.
      try {
        final tempDir = await getTemporaryDirectory();
        await Isolate.run(() => _cleanTempSync(tempDir.path));
      } catch (_) {}

      final after = await scan();
      for (var i = 0; i < before.length && i < after.length; i++) {
        final d = before[i] - after[i];
        if (d > 0) freed += d;
      }
    } catch (_) {
      // If the cleanup fails, it will not be thrown: just return the counted release amount.
    }
    return freed;
  }

  // ---------------- The following are all executed synchronously in isolate ----------------

  static List<int> _scanSync(List<String> paths) {
    final z3nf113 = _dirSize(paths[0], preserveTopLevel: true);
    var legacy = 0;
    for (var i = 1; i < paths.length - 1; i++) {
      legacy += _dirSize(paths[i]);
    }
    final temp = paths.length > 1 ? _tempJunkSize(paths.last) : 0;
    return [z3nf113, legacy, temp];
  }

  /// Count the total volume of [path]. [preserveTopLevel] = true skips `CacheCleanService` to keep
  /// the top-level entries in the list (strictly aligned with the delete range).
  static int _dirSize(String path, {bool preserveTopLevel = false}) {
    try {
      final base = Directory(path);
      if (!base.existsSync()) return 0;
      var total = 0;

      void walk(Directory dir, {required bool isTop}) {
        try {
          for (final entity in dir.listSync(followLinks: false)) {
            if (isTop &&
                preserveTopLevel &&
                CacheCleanService.shouldPreserve(p.basename(entity.path))) {
              continue;
            }
            try {
              if (entity is File) {
                total += entity.lengthSync();
              } else if (entity is Directory) {
                walk(entity, isTop: false);
              }
            } catch (_) {}
          }
        } catch (_) {}
      }

      walk(base, isTop: true);
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// The volume of garbage in the app's private cache: Unexpired update installation packages are
  /// not considered garbage.
  static int _tempJunkSize(String path) {
    try {
      final base = Directory(path);
      if (!base.existsSync()) return 0;
      final cutoff = DateTime.now().subtract(UpdateApkCache.retention);
      var total = 0;

      void walk(Directory dir) {
        try {
          for (final entity in dir.listSync(followLinks: false)) {
            try {
              if (entity is File) {
                if (UpdateApkCache.isUpdateApk(entity.path) &&
                    entity.lastModifiedSync().isAfter(cutoff)) {
                  continue;
                }
                total += entity.lengthSync();
              } else if (entity is Directory) {
                walk(entity);
              }
            } catch (_) {}
          }
        } catch (_) {}
      }

      walk(base);
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// Delete app private cache contents (skip unexpired update installation packages). If the file
  /// being occupied cannot be deleted, it will be silently skipped - consistent with the "not
  /// cleared" agreement.
  static void _cleanTempSync(String path) {
    try {
      final base = Directory(path);
      if (!base.existsSync()) return;
      final cutoff = DateTime.now().subtract(UpdateApkCache.retention);

      void walk(Directory dir) {
        try {
          for (final entity in dir.listSync(followLinks: false)) {
            try {
              if (entity is File) {
                if (UpdateApkCache.isUpdateApk(entity.path) &&
                    entity.lastModifiedSync().isAfter(cutoff)) {
                  continue;
                }
                entity.deleteSync();
              } else if (entity is Directory) {
                walk(entity);
                try {
                  entity.deleteSync(); // Only empty directories can be deleted
                } catch (_) {}
              }
            } catch (_) {}
          }
        } catch (_) {}
      }

      walk(base);
    } catch (_) {}
  }
}
