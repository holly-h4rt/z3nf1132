import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import '../services/preferences_service.dart';
import '../services/build_trigger_counter.dart';
import '../services/slow_op.dart';
import '../services/recycle_bin_service.dart';
import '../services/startup_gate.dart';
import '../services/network_connections_service.dart';
import '../services/media_thumbnail_service.dart';
import '../models/custom_shortcut_model.dart';
import '../models/file_item_model.dart';
import '../core/category_keys.dart';
import '../core/utils.dart';
import '../services/remote/remote_client.dart';
import 'file_manager_provider.dart';

enum MediaSortOrder {
  newest,
  oldest,
  dateWise,
  newestGrouped,
  oldestGrouped,
  sizeLargest,
  sizeSmallest,
}

/// The application's own cache/temporary directory: these directories should be skipped during
/// local recursive scanning to avoid remote media Download cache, decrypted copies, installation
/// intermediate products, etc. are included again as user files (resulting in duplicate entries).
///
/// Note: **The directory cannot be blocked `/storage/emulated/0/Z3nF113`** - user data is under it:
/// APK backup `Z3nF113/Backups/Apps`, vault export `Z3nF113/Backups/safe`, Quick Transfer inbox
/// `Z3nF113/Receive`. Blocking the entire directory will make these user files (especially APKs)
/// permanently cannot be scanned (shown as "I can't see my backed-up APK in the APK category").
/// Only precise blocking is done here Actual cache/intermediate directories; hidden cache directory
/// (`.remote_cache`/`.crypt_tmp`/`.temp_*`) is excluded by the scanner's "skip hidden directories"
/// rule and does not need to be listed here.
const List<String> _kAppCacheExcludeDirs = [
  '/storage/emulated/0/Z3nF113/cache',
  '/storage/emulated/0/Z3nF113/RemoteDecrypted',
  '/storage/emulated/0/Z3nF113/apk_install',
  '/storage/emulated/0/Z3nF113/apk_extract',
  '/storage/emulated/0/Z3nF113/crash',
];

/// Determine whether the path falls in the application cache directory (shared by isolate and main
/// thread scanning).
bool _isUnderAppCacheDir(String path) {
  for (final d in _kAppCacheExcludeDirs) {
    if (path == d || path.startsWith('$d/')) return true;
  }
  return false;
}

/// Windows system directories: Media scanning will never enter. AppData A single directory can
/// contain hundreds of thousands of files, Windows/Program Files are system directories—— Without
/// pruning, the depth-3 full scan can stall for several minutes and the results will be noisy.
const Set<String> _kWindowsScanSkipDirs = {
  'AppData',
  'Application Data',
  'Windows',
  'Program Files',
  'Program Files (x86)',
  'ProgramData',
  r'$Recycle.Bin',
  'System Volume Information',
  'node_modules',
};

/// Whether it is the Windows system directories name that should be skipped (non-Windows platform
/// constant false). Directory pruning shared by isolate scans and recent file scans.
bool _isWindowsSystemDir(String name) {
  if (!Platform.isWindows) return false;
  return _kWindowsScanSkipDirs.contains(name);
}

/// Scan parameters passed to isolate (all fields can be cloned across isolate structures). Scan
/// root: path + maximum recursion depth. depth 0 = only scan the directory itself (do not enter
/// subdirectories); depth 4 = enter up to 4 levels of subdirectories. Used to change "full
/// recursion of the entire internal storage" to "fast scanning of hotspot directories with limited
/// depth", Reduce the loading of non-media categories (documents/archives/downloads/APKs) from tens
/// of seconds to milliseconds, Fundamentally eliminate "it takes a long time to display after
/// opening the application" and "scanning is often blocked when switching/background" Discarding
/// causes the problem of "sometimes not happening".
class _ScanRoot {
  final String path;
  final int maxDepth;
  const _ScanRoot(this.path, this.maxDepth);
}

/// Scan queue element: carries the current recursion depth and the cap of the root it belongs to.
/// If the cap is exceeded, it will no longer be added to the queue subdirectory.
class _ScanItem {
  final String path;
  final int depth;
  final int cap;
  const _ScanItem(this.path, this.depth, this.cap);
}

class _FSScanParams {
  final List<_ScanRoot> roots;
  final List<String> imageExtensions;
  final List<String> videoExtensions;
  final List<String> audioExtensions;
  final List<String> docExtensions;
  final List<String> archiveExtensions;
  final List<String> apkExtensions;
  final List<String> downloadDirs;

  /// When true, skips collecting of images/videos/screenshots/audio (these categories are indexed
  /// by the system level instead PhotoManager/on_audio_query provided), isolate only scans
  /// documents/archives/downloads/APKs. Avoid full recursive scanning of large storage devices
  /// causing I/O saturation and causing the whole machine to freeze (Feedback from Redmi K60Pro).
  final bool skipMediaCategories;

  //When / true, only APK (APK) is collected, and documents/archives/downloads are not collected.
  /// Used for _scanNonMediaInBackground to scan APK separately after MediaStore is successful.
  /// (MediaStore.Files does not index APK).
  final bool onlyApk;

  /// Directory cache: {dirPath: {'m': mtimeMillis, 'f': [file path], 'd': [subdirectory], 's':
  /// {category: bytes}}} Only used to use the known file list and subdirectories when enumeration
  /// fails (no longer skip enumeration with mtime, Avoid section ROM not updating directory mtime
  /// causing new files to never appear). Non-media category tree is smaller and will be
  /// re-enumerated on every scan to ensure integrity.
  final Map<String, Map<String, dynamic>> dirCache;

  /// "Noise filtering" switch for each category: read synchronously from the main thread preference
  /// (isolate cannot directly adjust the static getter), Control whether small files/0
  /// bytes/damaged files are discarded according to the _kMin* threshold in isolate. Default is
  /// fully open.
  final _MediaNoiseFilter noiseFilter;

  /// List of "blocked folders" for each category (corresponding to category setting page UI). key
  /// is the category name (picture/video/… audio/document/archive/download/APK/screenshot), value
  /// is an absolute directory path list.
  //Accordingly, the entire directory tree is pruned in /isolate: the blocked directory and its subdirectories are no longer enumerated.
  /// Implement "no longer scan/index any files in this folder after adding". isolate is a
  /// non-tunable static getter, Therefore, the main thread passes MediaProvider._excludedFolders
  /// transparently into the parameter.
  final Map<String, List<String>> excludedFolders;
  const _FSScanParams({
    required this.roots,
    required this.imageExtensions,
    required this.videoExtensions,
    required this.audioExtensions,
    required this.docExtensions,
    required this.archiveExtensions,
    required this.apkExtensions,
    required this.downloadDirs,
    this.skipMediaCategories = false,
    this.onlyApk = false,
    this.dirCache = const {},
    this.noiseFilter = const _MediaNoiseFilter(),
    this.excludedFolders = const <String, List<String>>{},
  });
}

//Scan results returned by /isolate (only path/Map data that can be passed across isolates).
class _FSScanResult {
  final List<String> images;
  final List<String> videos;
  final List<String> screenshots;
  final List<Map<String, dynamic>> audios;
  final List<String> documents;
  final List<String> archives;
  final List<String> downloads;
  final List<String> apks;
  // Paths grouped by parent directory (for use in the "Folder" view of the category page). Calculate it once in isolate,
  // Avoid the main thread from doing O(n) traversal grouping on hundreds of thousands of files.
  final Map<String, List<String>> imageFolders;
  final Map<String, List<String>> videoFolders;
  final Map<String, List<String>> audioFolders;
  // The total bytes of each category file (the key is consistent with the category name: pictures/videos/screenshots/audio/documents/archives/downloads/APKs).
  // The stat of each file is accumulated in the isolate, and the main thread directly accesses it to avoid synchronization of hundreds of thousands of files lengthSync blocking UI.
  final Map<String, int> categorySizes;
  // Updated directory cache (it will be used when the enumeration fails, and the enumeration will no longer be skipped with mtime).
  final Map<String, Map<String, dynamic>> dirCache;
  const _FSScanResult({
    this.images = const [],
    this.videos = const [],
    this.screenshots = const [],
    this.audios = const [],
    this.documents = const [],
    this.archives = const [],
    this.downloads = const [],
    this.apks = const [],
    this.imageFolders = const {},
    this.videoFolders = const {},
    this.audioFolders = const {},
    this.categorySizes = const {},
    this.dirCache = const {},
  });
}

/// Group the path list by parent directory in isolate (for category page folder view), pure string
/// operation.
Map<String, List<String>> _groupPathsByParentDir(List<String> paths) {
  final map = <String, List<String>>{};
  for (final p in paths) {
    final dir = p.replaceAll(RegExp(r'/+'), '/');
    final idx = dir.lastIndexOf('/');
    final parent = idx > 0 ? dir.substring(0, idx) : dir;
    (map[parent] ??= []).add(p);
  }
  return map;
}

String _normalizeMediaPathIsolate(String path) =>
    path.replaceAll(RegExp(r'/+'), '/');

/// Calculate the byte sum of a set of paths in isolate (for media classification size statistics,
/// The system index has no file size attribute, and stat is placed in the background to isolate to
/// avoid blocking UI).
@pragma('vm:entry-point')
int _sumFileSizesInIsolate(List<String> paths) {
  int total = 0;
  for (final path in paths) {
    try {
      total += File(path).lengthSync();
    } catch (_) {}
  }
  return total;
}

@pragma('vm:entry-point')
List<int> _sumFileSizeGroupsInIsolate(List<List<String>> groups) {
  return [for (final paths in groups) _sumFileSizesInIsolate(paths)];
}

@pragma('vm:entry-point')
List<int> _fileSizesInIsolate(List<String> paths) {
  final sizes = List<int>.filled(paths.length, 0);
  for (var i = 0; i < paths.length; i++) {
    try {
      sizes[i] = File(paths[i]).lengthSync();
    } catch (_) {}
  }
  return sizes;
}

@pragma('vm:entry-point')
List<int> _customFileSizesInIsolate(List<String> paths) {
  final sizes = List<int>.filled(paths.length, -1);
  for (var i = 0; i < paths.length; i++) {
    try {
      sizes[i] = File(paths[i]).lengthSync();
    } catch (_) {}
  }
  return sizes;
}

/// Non-media category (document/archive/download/APK) once stat judgment result:
/// - [gone]: The underlying file no longer exists (deleted by another application/computer, or removed elsewhere) → should be deleted.
/// - [empty]: The file** still exists but the number of bytes is 0** - typical "not downloaded/interrupted/emptied"
/// placeholder file", the system index still includes it, so it is displayed as 0 B in the list, click "Open location"
/// You can’t see files with content when you jump over them. If you delete them and refresh them, they will be brought back by the index/cache.
/// Only registered (filtered by category getter by user switch), **not treated as deleted**.
/// - [sizes]: The **real number of bytes** corresponding to the incoming paths one-to-one, -1 means that it cannot be read this time
/// (storage busy/no permission), the caller may not overwrite the index value accordingly. Used to correct "index report 0"
/// But the file actually has content" stale index to avoid accidentally filtering out normal files.
class _NonMediaPruneResult {
  final List<String> gone;
  final List<String> empty;
  final List<int> sizes;
  const _NonMediaPruneResult(this.gone, this.empty, [this.sizes = const []]);
}

/// Complete the "existence", "0 bytes" and "real number of bytes" determinations in one traversal
/// within the isolate. (main thread zero IO). Use `lengthSync()` instead of `existsSync()`: get it
/// in one call The number of bytes, throws an exception when the file is missing, and then falls
/// back to `existsSync` to distinguish between "does not exist" and "Path is temporarily
/// inaccessible (storage offloading/scope restriction)" - the latter is consistent with the old
/// implementation (death), Re-sweep the blacklist limit and refresh.
@pragma('vm:entry-point')
_NonMediaPruneResult _pruneNonMediaInIsolate(List<String> paths) {
  final gone = <String>[];
  final empty = <String>[];
  final sizes = List<int>.filled(paths.length, -1);
  for (var i = 0; i < paths.length; i++) {
    final p = paths[i];
    if (p.isEmpty) continue;
    try {
      final len = File(p).lengthSync();
      sizes[i] = len;
      if (len <= 0) empty.add(p);
    } catch (_) {
      try {
        if (!File(p).existsSync()) gone.add(p);
      } catch (_) {}
    }
  }
  return _NonMediaPruneResult(gone, empty, sizes);
}

/// Cropping judgment of audio entries (zero main thread in isolate IO): Returns "no longer exists"
/// and "no longer exists" at the same time "0 byte empty entry". Difference from
/// [_pruneNonMediaInIsolate]: Audio path of MediaStore In scope storage / When the storage is not
/// mounted, the entire subtree may not be statable. In this case, existsSync will always be
/// returned. false, the audio "still on the disk but the path is not directly accessible" will be
/// misjudged as dead (history "audio after a while" disappear” root cause). Therefore, the parent
/// directory is added as a cover: **It is only judged as if the parent directory itself is
/// accessible and the file is missing** has been deleted; it will be retained when the parent
/// directory cannot be accessed and will be filtered by MediaStore's own index.
///
/// 0 byte determination uses the actual number of bytes of `lengthSync()` instead of
/// `SongModel.size` - the latter is MediaStore is always 0 (`int get size => _info["_size"] ?? 0`)
/// when `_size` is not provided. Using it directly to filter will delete all the audio by mistake.
@pragma('vm:entry-point')
_NonMediaPruneResult _pruneAudiosInIsolate(List<String> paths) {
  final gone = <String>[];
  final empty = <String>[];
  for (final p in paths) {
    if (p.isEmpty) continue;
    try {
      if (File(p).lengthSync() <= 0) {
        empty.add(p);
      }
    } catch (_) {
      try {
        final parent = File(p).parent;
        if (parent.existsSync()) gone.add(p);
      } catch (_) {}
    }
  }
  return _NonMediaPruneResult(gone, empty);
}

/// Disk cache recovery result (decode + exists filtering completed in isolate, main isolate zero
/// IO).
class _RestoredCache {
  final List<String> documents;
  final List<String> archives;
  final List<String> downloads;
  final List<String> apks;
  final List<Map<String, dynamic>> recentFiles;
  final Map<String, int> categorySizes;
  final Map<String, int> mediaCounts;
  final Map<String, Map<String, dynamic>>? dirCache;

  /// The last actively refreshed persistent "index not included" supplementary media (shallow
  /// transmission, Value is List<dynamic>: path string / audio entry Map).
  final Map<String, dynamic>? supplementaryMedia;
  const _RestoredCache({
    this.documents = const [],
    this.archives = const [],
    this.downloads = const [],
    this.apks = const [],
    this.recentFiles = const [],
    this.categorySizes = const {},
    this.mediaCounts = const {},
    this.dirCache,
    this.supplementaryMedia,
  });
}

/// Restore disk cache in isolate: jsonDecode (Number MB JSON Main thread decoding can block for
/// several seconds) and file-by-file existsSync (tens of thousands of stat will flood the main
/// isolate event loop and cause the whole machine to freeze. One of the root causes of lag reported
/// by Redmi K60Pro) are all moved out of the main thread. Media categories
/// (pictures/videos/clips/audio) are no longer restored from cache - the system-level index itself
/// is millisecond-grade and authoritative.
@pragma('vm:entry-point')
_RestoredCache _restoreCacheInIsolate(String jsonStr) {
  try {
    final map = jsonDecode(jsonStr) as Map<String, dynamic>;
    // Directly trust the cache path without doing file-by-file existsSync: tens of thousands of stat is the second startup
    // The main reason for "Still waiting to enter the category". Deleted files must change the parent directory mtime,
    // Incremental scans triggered by entering categories will automatically discover and clear them (dirCache mechanism).
    List<String> filterExisting(String key) {
      return List<String>.from(map[key] ?? []);
    }

    final recent = <Map<String, dynamic>>[];
    for (final e in (map['recentFiles'] as List?) ?? []) {
      try {
        final entry = Map<String, dynamic>.from(e as Map);
        final path = entry['path'] as String?;
        if (path == null) continue;
        if (!File(path).existsSync()) continue;
        recent.add(entry);
      } catch (_) {}
    }

    final sizes = <String, int>{};
    (map['fsCategorySizes'] as Map?)?.forEach((k, v) {
      try {
        sizes['$k'] = (v as num).toInt();
      } catch (_) {}
    });
    final counts = <String, int>{};
    (map['mediaCounts'] as Map?)?.forEach((k, v) {
      try {
        counts['$k'] = (v as num).toInt();
      } catch (_) {}
    });
    // Directory incremental cache (direct transparent transmission, see _FSScanParams.dirCache for structure)
    Map<String, Map<String, dynamic>>? dirCache;
    final rawDc = map['dirCache'];
    if (rawDc is Map) {
      dirCache = {};
      rawDc.forEach((k, v) {
        if (v is Map) dirCache!['$k'] = Map<String, dynamic>.from(v);
      });
    }
    // The last actively refreshed supplementary media (shallow pass-through, item-by-item verification type when merging in the main thread)
    Map<String, dynamic>? supplementary;
    final rawSup = map['supplementaryMedia'];
    if (rawSup is Map) {
      supplementary = Map<String, dynamic>.from(rawSup);
    }

    return _RestoredCache(
      documents: filterExisting('documents'),
      archives: filterExisting('archives'),
      downloads: filterExisting('downloads'),
      apks: filterExisting('apks'),
      recentFiles: recent,
      categorySizes: sizes,
      mediaCounts: counts,
      dirCache: dirCache,
      supplementaryMedia: supplementary,
    );
  } catch (_) {
    return const _RestoredCache();
  }
}

/// Read and decode the audio index cache in a separate isolate: JSON for tens of thousands of songs
/// can reach dozens of MB, The main thread jsonDecode will instantly fill up the memory or even OOM
/// (large storage device crashes/stuck at startup), and large strings Transfers across isolates
/// also drag UI. Here, "read file + decoding" is moved out of the main thread as a whole, and the
/// main thread only gets Finally List, to avoid resource contention with background reloading of
/// video images. Return null if the file is missing/corrupted.
@pragma('vm:entry-point')
List<Map<dynamic, dynamic>>? _readAudioCacheIsolate(String path) {
  try {
    final f = File(path);
    if (!f.existsSync()) return null;
    final src = f.readAsStringSync();
    final decoded = jsonDecode(src);
    if (decoded is! List) return null;
    return decoded.cast<Map<dynamic, dynamic>>();
  } catch (_) {
    return null;
  }
}

/// Filter small noisy files by size during recursive scanning of category pages (change to full storage recursive scanning after removing the system-level index.
/// A large number of app icons, notification icons, .ts streaming media clips and other noise will be scanned):
/// - Pictures smaller than this value are considered icon/thumbnail noise and will not be classified into "Pictures".
const int _kMinImageBytes = 30 * 1024; // 30 KB
/// - Videos smaller than this value are regarded as small streaming media clips/advertising fragments (such as .ts fragments) and are not classified into the "Video" category.
const int _kMinVideoBytes = 1024 * 1024; // 1 MB
/// - Screenshots smaller than this value are considered notification/shortcut icon noise and are not included in the "Screenshot" category.
const int _kMinScreenshotBytes = 5 * 1024; // 5 KB
/// - Documents/Downloads: 0 bytes empty files are considered damaged/not downloaded and will not be classified.
const int _kMinDocBytes = 1;
const int _kMinDownloadBytes = 1;

/// - archive/APK: < 100B is regarded as a damaged/disguised non-archive and will not be classified.
/// 100KB is 1/100 of the common minimum available APK/archive, leaving enough buffer.
const int _kMinArchiveBytes = 100;
const int _kMinApkBytes = 100 * 1024;

/// Media category "Filter small files by size" switch (PreferencesService.getMediaNoiseFilter).
/// Default true; users can switch each category independently in "Customized Shortcut Page → Media
/// Category Filtering". When set to false, the corresponding category will no longer be filtered by
/// size and all original files will be retained (_kMin* will no longer take effect).
class _MediaNoiseFilter {
  final bool images;
  final bool videos;
  final bool screenshots;
  final bool documents;
  final bool archives;
  final bool downloads;
  final bool apks;
  const _MediaNoiseFilter({
    this.images = true,
    this.videos = true,
    this.screenshots = true,
    this.documents = true,
    this.archives = true,
    this.downloads = true,
    this.apks = true,
  });
}

/// Recursively traverse [params.roots] in a standalone isolate, collecting all categories by
/// extension in one go. Equivalent to 1.1.22 system-level indexing (MediaStore independent
/// process): scanning does not occupy UI the main thread at all. This function does not depend on
/// any class instance/closure, nor does it call the platform channel, and can be safely run in
/// isolate.
@pragma('vm:entry-point')
Future<_FSScanResult> _scanMediaFileSystemIsolate(_FSScanParams params) async {
  final images = <String>[];
  final videos = <String>[];
  final screenshots = <String>[];
  final audios = <Map<String, dynamic>>[];
  final documents = <String>[];
  final archives = <String>[];
  final downloads = <String>[];
  final apks = <String>[];
  final seenAudios = <String>{};
  final seenDownloads = <String>{};
  // Cross-root deduplication: The hot directory and the shallow root of the home directory will overlap and enumerate the same directory/file.
  // Use seenNonMedia to prevent duplicate paths in the document/archive/APK list.
  final seenNonMedia = <String>{};
  // Sum of bytes of each category: When statting each file in isolate, the main thread no longer lengthSync one by one.
  final sizes = <String, int>{};
  void addSize(String key, int v) {
    if (v > 0) sizes[key] = (sizes[key] ?? 0) + v;
  }

  final queue = <_ScanItem>[
    for (final r in params.roots) _ScanItem(r.path, 0, r.maxDepth),
  ];
  final queued = <String>{};
  final newDirCache = <String, Map<String, dynamic>>{};
  int scannedDirs = 0;
  debugPrint('[Z3nF113][isolate] scan roots=${params.roots}');

  // Shielded folders: Merge the shielded directories of each category into a collection and perform directory-level pruning——
  // The blocked directory and all its subdirectories skip enumeration as a whole, and truly "no longer scan" any files in the folder.
  final allExcluded = <String>{
    for (final list in params.excludedFolders.values) ...list,
  };
  bool _dirExcluded(String dir) {
    if (allExcluded.contains(dir)) return true;
    for (final excl in allExcluded) {
      if (p.isWithin(excl, dir)) return true;
    }
    return false;
  }

  while (queue.isNotEmpty) {
    final item = queue.removeAt(0);
    final current = item.path;
    final currentDepth = item.depth;
    final currentCap = item.cap;
    if (!queued.add(current)) continue;
    // Block folder: Skip the entire subtree and do not enumerate any files/subdirectories under it.
    if (_dirExcluded(current)) continue;
    final isDownloadDir = params.downloadDirs.contains(current);

    // Directory reachability detection has been removed: the original implementation did statSync (×3 retries) per directory just to store
    // The cache is still used when busy, but "skip enumeration based on mtime" has long been cancelled, statSync is a pure waste——
    // The synchronization stat of tens of thousands of directories on a large storage device will saturate the storage I/O, causing the entire machine to freeze (Redmi/Paper)
    // One of the main reasons for "stuck/stuttering when opening the app"). Now it is changed to direct list(), and the unreadable directory is changed from below
    // catch inherits the cache list and does not need to detect it in advance.
    final cached = params.dirCache[current];

    // Directory mtime-based "incremental skip enumeration" optimization has been removed: part of ROM(FUSE/sdcardfs/
    // MTP) Directory mtime will not be updated when files are added or deleted, causing the skipped directory to always use the old list.
    // New files never appear (the root cause of "incomplete loading"). Now it is changed to re-enumerate each directory every time
    // To ensure that new files are visible; the non-media category (document/archive/download/APK) directory tree is much smaller than
    // For the media directory, the cost of full enumeration is controllable, and the cache list will be used as a backup when the enumeration is abnormal.

    // ===== Full enumeration =====
    final dirFiles = <String>[];
    final dirSubs = <String>[];
    final dirSizes = <String, int>{};
    void dirAddSize(String key, int v) {
      if (v > 0) dirSizes[key] = (dirSizes[key] ?? 0) + v;
    }

    try {
      await for (final entity in Directory(current).list(recursive: false)) {
        if (entity is Directory) {
          final name = p.basename(entity.path);
          // Skip hidden directories, Android, Windows system directories, and this application cache directory
          // (Remote media/thumbnail caching to prevent cached images from being included repeatedly as user media).
          if (!name.startsWith('.') &&
              name != 'Android' &&
              !_isWindowsSystemDir(name) &&
              !_isUnderAppCacheDir(entity.path)) {
            dirSubs.add(entity.path);
            if (currentDepth + 1 <= currentCap &&
                !queued.contains(entity.path)) {
              queue.add(_ScanItem(entity.path, currentDepth + 1, currentCap));
            }
          }
        } else if (entity is File) {
          // Skip files in the cache directory of the app (remote download cache, thumbnails, etc.).
          if (_isUnderAppCacheDir(entity.path)) continue;
          dirFiles.add(entity.path);
          final lower = entity.path.toLowerCase();
          // effectiveExtensionWithDot: Ignore IM and append the suffix (`app.apk.1` → `.apk`),
          // Otherwise, the APK/document sent by QQ will be missed from the category.
          final ext = FileUtils.effectiveExtensionWithDot(lower);
          if (isDownloadDir && !seenDownloads.contains(entity.path)) {
            seenDownloads.add(entity.path);
            int dlSize = 0;
            try {
              dlSize = entity.lengthSync();
            } catch (_) {}
            // Download filtering: When the switch is turned on, skip 0-byte empty files (placeholders for unfinished/failed downloads).
            if (!params.noiseFilter.downloads || dlSize >= _kMinDownloadBytes) {
              downloads.add(entity.path);
              dirAddSize('Download', dlSize);
            }
          }
          if (params.onlyApk) {
            // Only APK (APKs) are collected, other non-media categories are not collected
            if (params.apkExtensions.contains(ext)) {
              int apkSize = 0;
              try {
                apkSize = entity.lengthSync();
              } catch (_) {}
              // APK filtering: Skip pseudo APK (corrupted/wrong downloads) < 100KB when the switch is on.
              if (params.noiseFilter.apks && apkSize < _kMinApkBytes) {
                // skip
              } else if (seenNonMedia.add(entity.path)) {
                apks.add(entity.path);
                dirAddSize('APKs', apkSize);
              }
            }
          } else if (params.skipMediaCategories) {
            // Media categories (pictures/videos/clips/audio) are provided by the system-level index and are skipped here.
            // Only the document/archive/APK branches below are processed.
            if (params.docExtensions.contains(ext)) {
              int docSize = 0;
              try {
                docSize = entity.lengthSync();
              } catch (_) {}
              // Document filtering: Skip 0-byte empty files (damaged/not fully downloaded) when the switch is on.
              if (params.noiseFilter.documents && docSize < _kMinDocBytes) {
                // skip
              } else if (seenNonMedia.add(entity.path)) {
                documents.add(entity.path);
                dirAddSize('Documents', docSize);
              }
            } else if (params.archiveExtensions.contains(ext)) {
              int archSize = 0;
              try {
                archSize = entity.lengthSync();
              } catch (_) {}
              // archive filtering: When the switch is turned on, damaged/disguised non-archives < 100B will be skipped.
              if (params.noiseFilter.archives && archSize < _kMinArchiveBytes) {
                // skip
              } else if (seenNonMedia.add(entity.path)) {
                archives.add(entity.path);
                dirAddSize('Archives', archSize);
              }
            }
          } else if (params.videoExtensions.contains(ext)) {
            // Filter out very small video fragments (such as .ts streaming media fragments) to avoid contaminating the "Video" category.
            // No filtering when switch is off (keeps original files, including short video/ad clips < 1MB).
            int size;
            try {
              size = entity.lengthSync();
            } catch (_) {
              size = 0;
            }
            if (params.noiseFilter.videos && size < _kMinVideoBytes) continue;
            videos.add(entity.path);
            dirAddSize('Videos', size);
          } else if (params.audioExtensions.contains(ext)) {
            final norm = _normalizeMediaPathIsolate(entity.path);
            if (!seenAudios.contains(norm)) {
              seenAudios.add(norm);
              int size = 0;
              try {
                size = (await entity.stat()).size;
              } catch (_) {}
              dirAddSize('Audio', size);
              final nameNoExt = p.basenameWithoutExtension(entity.path);
              audios.add({
                '_id': 800000 + seenAudios.length,
                '_data': entity.path,
                'title': nameNoExt,
                'artist': '',
                'album': '',
                'duration': 0,
                'size': size,
                'display_name': p.basename(entity.path),
                'display_name_wo_ext': nameNoExt,
                'is_music': true,
              });
            }
          } else if (params.imageExtensions.contains(ext)) {
            // Filter out very small pictures (such as app icons, notification icons, etc. noise) to avoid contaminating the "Pictures" category.
            // No filtering when switch is off (keeps original files, including small icons/screenshots < 30KB).
            int size;
            try {
              size = entity.lengthSync();
            } catch (_) {
              size = 0;
            }
            final isScreenshot =
                lower.contains('screenshot') || lower.contains('\u622a\u56fe');
            final minBytes = isScreenshot
                ? _kMinScreenshotBytes
                : _kMinImageBytes;
            final enableFilter = isScreenshot
                ? params.noiseFilter.screenshots
                : params.noiseFilter.images;
            if (enableFilter && size < minBytes) continue;
            if (isScreenshot) {
              screenshots.add(entity.path);
              dirAddSize('Screenshots', size);
            } else {
              images.add(entity.path);
              dirAddSize('Images', size);
            }
          } else if (params.docExtensions.contains(ext)) {
            int docSize = 0;
            try {
              docSize = entity.lengthSync();
            } catch (_) {}
            // Document filtering: Skip 0-byte empty files (damaged/not fully downloaded) when the switch is on.
            if (params.noiseFilter.documents && docSize < _kMinDocBytes) {
              // skip
            } else if (seenNonMedia.add(entity.path)) {
              documents.add(entity.path);
              dirAddSize('Documents', docSize);
            }
          } else if (params.archiveExtensions.contains(ext)) {
            int archSize = 0;
            try {
              archSize = entity.lengthSync();
            } catch (_) {}
            // archive filtering: When the switch is turned on, damaged/disguised non-archives < 100B will be skipped.
            if (params.noiseFilter.archives && archSize < _kMinArchiveBytes) {
              // skip
            } else if (seenNonMedia.add(entity.path)) {
              archives.add(entity.path);
              dirAddSize('Archives', archSize);
            }
          } else if (params.apkExtensions.contains(ext)) {
            int apkSize = 0;
            try {
              apkSize = entity.lengthSync();
            } catch (_) {}
            // APK filtering: Skip pseudo APK that is < 100KB when the switch is turned on.
            if (params.noiseFilter.apks && apkSize < _kMinApkBytes) {
              // skip
            } else if (seenNonMedia.add(entity.path)) {
              apks.add(entity.path);
              dirAddSize('APKs', apkSize);
            }
          }
        }
      }
    } catch (_) {
      // Enumeration exception (insufficient permissions/storage transient busy/symbolic link loop): Inherit the cache list and subdirectory,
      // Avoid "writing the directory file and the entire subtree as empty" causing the content to disappear/incomplete; at the same time, continue to traverse
      // The subdirectory in the cache ensures that the subtree will not be discarded as a whole in this scan.
      if (cached != null) {
        dirFiles.addAll(List<String>.from(cached['f'] ?? const []));
        for (final d in List<String>.from(cached['d'] ?? const [])) {
          if (currentDepth + 1 <= currentCap && !queued.contains(d)) {
            queue.add(_ScanItem(d, currentDepth + 1, currentCap));
          }
        }
      }
    }
    dirSizes.forEach(addSize);
    newDirCache[current] = {
      'm': DateTime.now().millisecondsSinceEpoch,
      'f': dirFiles,
      'd': dirSubs,
      's': dirSizes,
    };
    // I/O Concession: Pause for a few ms every time 32 directories are fully scanned, giving up storage bandwidth to the system and
    // Foreground rendering. Although the background isolate does not occupy CPU, the I/O bandwidth is shared by the entire machine.
    // Failure to give in will cause the whole device to freeze (one of the reasons why the Redmi K60Pro is still stuck).
    if (++scannedDirs % 32 == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 3));
    }
  }
  debugPrint(
    '[Z3nF113][isolate] scan done: scannedDirs=$scannedDirs '
    'docs=${documents.length} arch=${archives.length} dl=${downloads.length} '
    'apk=${apks.length}',
  );
  // Grouping by parent directory is completed in isolate, and the main thread directly assigns values ​​without doing O(n) traversal.
  final imageFolders = _groupPathsByParentDir(images);
  final videoFolders = _groupPathsByParentDir(videos);
  final audioFolders = _groupPathsByParentDir(
    audios
        .map((m) => (m['_data'] as String?) ?? '')
        .where((p) => p.isNotEmpty)
        .toList(),
  );
  return _FSScanResult(
    images: images,
    videos: videos,
    screenshots: screenshots,
    audios: audios,
    documents: documents,
    archives: archives,
    downloads: downloads,
    apks: apks,
    imageFolders: imageFolders,
    videoFolders: videoFolders,
    audioFolders: audioFolders,
    categorySizes: sizes,
    dirCache: newDirCache,
  );
}

/// Simple LRU cache (LinkedHashMap iteration order = insertion order, hit is moved to the end).
///
/// ThumbnailCache Originally static with only ingress and egress Map: Thousands of media ×
/// 100~300KB Thumbnails can be resident up to hundreds MB. The oldest entries are now eliminated
/// based on the double upper limit of "number of entries + total bytes".
class _LruBytesCache {
  final int maxEntries = 400;
  final int maxBytes = 64 * 1024 * 1024;

  final LinkedHashMap<String, Uint8List?> _map = LinkedHashMap();
  int _bytes = 0;

  int get byteSize => _bytes;

  Uint8List? operator [](String key) {
    if (!_map.containsKey(key)) return null;
    // Hit and move to end (recently used)
    final value = _map.remove(key);
    _map[key] = value;
    return value;
  }

  bool containsKey(String key) => _map.containsKey(key);

  void operator []=(String key, Uint8List? value) {
    if (_map.containsKey(key)) {
      final old = _map.remove(key);
      _bytes -= old?.length ?? 0;
    }
    _map[key] = value;
    _bytes += value?.length ?? 0;
    _evict();
  }

  void clear() {
    _map.clear();
    _bytes = 0;
  }

  void _evict() {
    while (_map.length > maxEntries || _bytes > maxBytes) {
      if (_map.isEmpty) break;
      final oldestKey = _map.keys.first;
      final oldest = _map.remove(oldestKey);
      _bytes -= oldest?.length ?? 0;
    }
  }
}

class ThumbnailCache {
  static final _LruBytesCache _cache = _LruBytesCache();
  static final Map<String, Future<Uint8List?>> _pending = {};
  static String? _cacheDir;

  /// Frees the thumbnail bytes in memory (**does not move `.thumb` files on disk**).
  ///
  /// For system low memory (`didHaveMemoryPressure`) and UI stuck self-healing call: after the
  /// memory is cleared Reused entries will be re-fetched from the disk/native side at a cost of
  /// only one read and no data will be lost.
  static void clearMemory() => _cache.clear();

  /// Total number of thumbnail bytes currently in memory (for diagnostic purposes).
  static int get memoryBytes => _cache.byteSize;

  static Future<void> init() async {
    if (_cacheDir != null) return;
    try {
      final dir = await getTemporaryDirectory();
      final folder = Directory('${dir.path}/nfile_thumbnails');
      if (!await folder.exists()) {
        await folder.create(recursive: true);
      }
      _cacheDir = folder.path;
      // Asynchronously traverse the cache directory to avoid listSync/readAsBytesSync blocking the main thread.
      // When there are a large number of cached files (hundreds of thumbnails), synchronous reading will be significantly delayed.
      //
      // ⚠️ Preloads **must have a hard cap** (issue #58): This was originally only subject to a LRU budget of 57 MB
      // The constraint is equivalent to "when the thumbnail is used for the first time, read up to 57 MB images on the disk into the memory at one time."
      // That timing happens to be the first time the category page is scrolled after startup, which is the same as "more than 20 seconds after startup" in the three ANR reports.
      // The memory rushes to 1.2 GB, and the main thread is stuck at Dart code, which is consistent. Now the preload is only done** very small
      // A batch of heatmaps**, and the remaining entries go through [_get] on-demand readback - one less boot period IO storm and memory spike.
      var preloaded = 0;
      try {
        await for (final f in folder.list()) {
          if (preloaded >= _kPreloadMaxEntries) break;
          if (_cache.byteSize >= _kPreloadMaxBytes) break;
          if (f is File && f.path.endsWith('.thumb')) {
            final key = f.path
                .split('/')
                .last
                .split('\\')
                .last
                .replaceAll('.thumb', '');
            if (!_cache.containsKey(key)) {
              _cache[key] = await f.readAsBytes();
              preloaded++;
            }
          }
        }
      } catch (_) {}
    } catch (_) {}
  }

  /// Preload upper limit: number of entries (enough to fill the first screen + one screen scroll).
  static const int _kPreloadMaxEntries = 60;

  /// Preload cap: number of bytes (~6MB, well above it for partial on-demand readback).
  static const int _kPreloadMaxBytes = 6 * 1024 * 1024;

  static Future<Uint8List?> get(AssetEntity asset) async {
    final key = asset.id;
    if (_cache.containsKey(key) && _cache[key] != null) return _cache[key];
    if (_pending.containsKey(key)) return _pending[key];

    final completer = Completer<Uint8List?>();
    _pending[key] = completer.future;

    try {
      await init();
      if (_cacheDir != null) {
        final sanitizedKey = key.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');
        final file = File('$_cacheDir/$sanitizedKey.thumb');
        if (await file.exists()) {
          final bytes = await file.readAsBytes();
          if (bytes.isNotEmpty) {
            _cache[key] = bytes;
            _pending.remove(key);
            completer.complete(bytes);
            return bytes;
          }
        }
      }

      final data = await asset.thumbnailDataWithSize(
        const ThumbnailSize.square(300),
      );
      if (data != null && data.isNotEmpty) {
        _cache[key] = data;
        if (_cacheDir != null) {
          final sanitizedKey = key.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');
          final file = File('$_cacheDir/$sanitizedKey.thumb');
          await file.writeAsBytes(data, flush: true);
        }
      }
      _pending.remove(key);
      completer.complete(data);
      return data;
    } catch (e) {
      _pending.remove(key);
      completer.complete(null);
      return null;
    }
  }

  static Uint8List? getCached(String id) => _cache[id];
  static bool hasCached(String id) =>
      _cache.containsKey(id) && _cache[id] != null;

  /// Generate thumbnails for remote videos (extract frames after downloading video to temporary
  /// file) [modified] and [size] are used to distinguish different versions of files with the same
  /// name after they have been deleted and rebuilt. Prevent old thumbnails from being mistakenly
  /// reused; if the caller has no metadata, it can pass null.
  static Future<Uint8List?> getForRemoteVideo(
    String remotePathStr, {
    DateTime? modified,
    int? size,
  }) async {
    final metaTag = (modified != null && size != null)
        ? '_${modified.millisecondsSinceEpoch}_$size'
        : '';
    final key = 'remote_vid_${remotePathStr.hashCode}$metaTag';
    if (_cache.containsKey(key) && _cache[key] != null) return _cache[key];
    if (_pending.containsKey(key)) return _pending[key];

    final completer = Completer<Uint8List?>();
    _pending[key] = completer.future;

    try {
      await init();
      // Check disk cache
      if (_cacheDir != null) {
        final sanitizedKey = key.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');
        final cacheFile = File('$_cacheDir/$sanitizedKey.thumb');
        if (await cacheFile.exists()) {
          final bytes = await cacheFile.readAsBytes();
          if (bytes.isNotEmpty) {
            _cache[key] = bytes;
            _pending.remove(key);
            completer.complete(bytes);
            return bytes;
          }
        }
      }

      final uriPart = remotePathStr.substring('remote://'.length);
      final separatorIndex = uriPart.indexOf('|');
      if (separatorIndex < 0) {
        _pending.remove(key);
        completer.complete(null);
        return null;
      }
      final connectionId = uriPart.substring(0, separatorIndex);
      final remoteFilePath = uriPart.substring(separatorIndex + 1);

      final connections = NetworkConnectionsService.getConnections();
      final conn = connections.where((c) => c.id == connectionId).firstOrNull;
      if (conn == null) {
        _pending.remove(key);
        completer.complete(null);
        return null;
      }

      final remoteClient = FileManagerProvider.createRemoteClient(conn);
      await remoteClient.connect();

      // Download video file header 2MB to temporary file (enough to extract MediaMetadataRetriever frames)
      // Avoid downloading complete large files that consume data and memory
      final tempDir = await getTemporaryDirectory();
      final tempFile = File(p.join(tempDir.path, 'z3nf113_thumb_$key'));
      try {
        await remoteClient.downloadRange(
          remoteFilePath,
          tempFile.path,
          0,
          2 * 1024 * 1024,
        );
      } catch (e) {
        // Some servers or clients may not support range downloads and will fall back to full downloads.
        debugPrint('[ThumbnailCache] downloadRange failed; falling back to full download: $e');
        await remoteClient.downloadFile(remoteFilePath, tempFile.path, (_) {});
      }
      await remoteClient.disconnect();

      // Generate remote video thumbnails through native MediaMetadataRetriever
      Uint8List? thumbnailBytes;
      try {
        thumbnailBytes = await MediaThumbnailService.generateVideoThumbnail(
          tempFile.path,
        );
      } catch (e) {
        debugPrint('[ThumbnailCache] Failed to generate remote video thumbnail: $e');
      }

      // Clean temporary files
      try {
        await tempFile.delete();
      } catch (_) {}

      if (thumbnailBytes != null && thumbnailBytes.isNotEmpty) {
        _cache[key] = thumbnailBytes;
        // Save to disk cache
        if (_cacheDir != null) {
          final sanitizedKey = key.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');
          final cacheFile = File('$_cacheDir/$sanitizedKey.thumb');
          await cacheFile.writeAsBytes(thumbnailBytes, flush: true);
        }
      }
      _pending.remove(key);
      completer.complete(thumbnailBytes);
      return thumbnailBytes;
    } catch (e) {
      debugPrint('[ThumbnailCache] Remote video thumbnail failed: $e');
      _pending.remove(key);
      completer.complete(null);
      return null;
    }
  }

  static void clear() {
    _cache.clear();
    _pending.clear();
    if (_cacheDir != null) {
      try {
        Directory(_cacheDir!).deleteSync(recursive: true);
      } catch (_) {}
    }
  }
}

class MediaProvider extends ChangeNotifier {
  /// Singleton reference: for file_manager_provider and other places without context after the file
  /// is deleted Instant notification of media list cropping (avoiding blank icons remaining on
  /// category pages).
  static MediaProvider? instance;

  MediaProvider() {
    instance = this;
    final migratedVersion = PreferencesService.getCategoriesMigratedVersion();
    final savedOrder = PreferencesService.getCategoryOrder();
    if (savedOrder != null && savedOrder.isNotEmpty) {
      _categoryOrder = savedOrder;
      bool orderUpdated = false;
      // Migrate legacy category names to the English identifiers used by this build.
      for (int i = 0; i < _categoryOrder.length; i++) {
        final oldLabel = _categoryOrder[i];
        final migrated = migrateCategoryName(oldLabel);
        if (migrated != oldLabel) {
          _categoryOrder[i] = migrated;
          orderUpdated = true;
        }
      }
      if (!_categoryOrder.contains('Apps')) {
        _categoryOrder.add('Apps');
        orderUpdated = true;
      }
      // Remove obsolete "Settings" entries from persisted category order.
      if (_categoryOrder.contains('Settings')) {
        _categoryOrder.remove('Settings');
        orderUpdated = true;
      }
      // Remove categories that moved to the transfer page.
      if (_categoryOrder.contains('Network')) {
        _categoryOrder.remove('Network');
        orderUpdated = true;
      }
      if (_categoryOrder.contains('FTP Share')) {
        _categoryOrder.remove('FTP Share');
        orderUpdated = true;
      }
      if (_categoryOrder.contains('Web Share')) {
        _categoryOrder.remove('Web Share');
        orderUpdated = true;
      }
      if (!_categoryOrder.contains('Recent')) {
        _categoryOrder.add('Recent');
        orderUpdated = true;
      }
      if (!_categoryOrder.contains('Toolbox')) {
        _categoryOrder.add('Toolbox');
        orderUpdated = true;
      }
      if (_categoryOrder.contains('Quick Transfer')) {
        _categoryOrder.remove('Quick Transfer');
        orderUpdated = true;
      }
      if (_categoryOrder.contains('Vault')) {
        _categoryOrder.remove('Vault');
        orderUpdated = true;
      }
      // Make sure "Download" follows "Space" in the same order as the default for screenshots.
      final spaceIndex = _categoryOrder.indexOf('Space');
      if (spaceIndex >= 0) {
        final downloadIndex = _categoryOrder.indexOf('Download');
        if (downloadIndex < 0) {
          _categoryOrder.insert(spaceIndex + 1, 'Download');
          orderUpdated = true;
        } else if (downloadIndex != spaceIndex + 1) {
          _categoryOrder.removeAt(downloadIndex);
          _categoryOrder.insert(spaceIndex + 1, 'Download');
          orderUpdated = true;
        }
      }
      if (!_categoryOrder.contains('Recycle Bin')) {
        _categoryOrder.add('Recycle Bin');
        orderUpdated = true;
      }
      if (!_categoryOrder.contains('System')) {
        _categoryOrder.insert(0, 'System');
        orderUpdated = true;
      }
      if (!_categoryOrder.contains('Storage')) {
        // Make sure 'Storage' comes after 'System' and before 'Space'
        final systemIndex = _categoryOrder.indexOf('System');
        final insertIndex = systemIndex >= 0 ? systemIndex + 1 : 0;
        _categoryOrder.insert(insertIndex, 'Storage');
        orderUpdated = true;
      }
      if (!_categoryOrder.contains('Backup/Restore')) {
        final anchorIndex = _categoryOrder.indexOf('Apps');
        final insertIndex = anchorIndex >= 0
            ? anchorIndex + 1
            : _categoryOrder.length;
        _categoryOrder.insert(insertIndex, 'Backup/Restore');
        orderUpdated = true;
      }
      if (orderUpdated) {
        PreferencesService.saveCategoryOrder(_categoryOrder);
      }
    }
    final savedActive = PreferencesService.getActiveCategories();
    if (savedActive != null && savedActive.isNotEmpty) {
      _activeCategories = savedActive;
      // Migrate legacy category names to the English identifiers used by this build.
      bool activeUpdated = false;
      for (int i = 0; i < _activeCategories.length; i++) {
        final oldLabel = _activeCategories[i];
        final migrated = migrateCategoryName(oldLabel);
        if (migrated != oldLabel) {
          _activeCategories[i] = migrated;
          activeUpdated = true;
        }
      }
      // Only when the migrated version is lower than the current version, the new category will be added to the active list.
      // Migrated users no longer interfere with their active status to prevent categories that users actively closed from being re-enabled after restart.
      // Network/FTP share/Web share has been moved to the transfer page: active. All residues will be cleared (unconditionally)
      if (_activeCategories.contains('Network')) {
        _activeCategories.remove('Network');
        activeUpdated = true;
      }
      if (_activeCategories.contains('FTP Share')) {
        _activeCategories.remove('FTP Share');
        activeUpdated = true;
      }
      if (_activeCategories.contains('Web Share')) {
        _activeCategories.remove('Web Share');
        activeUpdated = true;
      }
      if (migratedVersion <
          PreferencesService.kCurrentCategoriesMigratedVersion) {
        if (!_activeCategories.contains('Recent')) {
          _activeCategories.add('Recent');
          activeUpdated = true;
        }
        if (!_activeCategories.contains('Toolbox')) {
          _activeCategories.add('Toolbox');
          activeUpdated = true;
        }
        if (_activeCategories.contains('Quick Transfer')) {
          _activeCategories.remove('Quick Transfer');
          activeUpdated = true;
        }
        if (_activeCategories.contains('Vault')) {
          _activeCategories.remove('Vault');
          activeUpdated = true;
        }
        if (!_activeCategories.contains('Recycle Bin')) {
          _activeCategories.add('Recycle Bin');
          activeUpdated = true;
        }
        if (!_activeCategories.contains('System')) {
          _activeCategories.insert(0, 'System');
          activeUpdated = true;
        }
        if (!_activeCategories.contains('Storage')) {
          final systemIndex = _activeCategories.indexOf('System');
          final insertIndex = systemIndex >= 0 ? systemIndex + 1 : 0;
          _activeCategories.insert(insertIndex, 'Storage');
          activeUpdated = true;
        }
        if (!_activeCategories.contains('Backup/Restore')) {
          final anchorIndex = _activeCategories.indexOf('Apps');
          final insertIndex = anchorIndex >= 0
              ? anchorIndex + 1
              : _activeCategories.length;
          _activeCategories.insert(insertIndex, 'Backup/Restore');
          activeUpdated = true;
        }
      }
      // In extreme cases (the user only left the "Settings" item before), the list will be cleared and a set of core categories will be dropped.
      // Avoid category pages becoming blank pages.
      if (_activeCategories.contains('Settings')) {
        _activeCategories.remove('Settings');
        if (_activeCategories.isEmpty) {
          _activeCategories.addAll(['System', 'Storage', 'Space', 'Download']);
        }
        activeUpdated = true;
      }
      if (_activeCategories.contains('Quick Transfer')) {
        _activeCategories.remove('Quick Transfer');
        activeUpdated = true;
      }
      if (_activeCategories.contains('Vault')) {
        _activeCategories.remove('Vault');
        activeUpdated = true;
      }
      if (activeUpdated) {
        PreferencesService.saveActiveCategories(_activeCategories);
      }
      // Mark migration completed (even if it is not completed this time, update the version number to skip future forced completion)
      if (migratedVersion <
          PreferencesService.kCurrentCategoriesMigratedVersion) {
        PreferencesService.saveCategoriesMigratedVersion(
          PreferencesService.kCurrentCategoriesMigratedVersion,
        );
      }
    }
    final savedCustom = PreferencesService.getCustomShortcuts();
    if (savedCustom != null) {
      _customShortcuts = savedCustom;
    }
    _customCategoryPaths = migrateCategoryKeyedMap(
      PreferencesService.getCustomCategoryPaths(),
    );
    _excludedDefaultPaths = migrateCategoryKeyedMap(
      PreferencesService.getExcludedDefaultPaths(),
    );
    _excludedFolders = migrateCategoryKeyedMap(
      PreferencesService.getExcludedFolders(),
    );
    _excludeDotPrefixedFiles = PreferencesService.getExcludeDotPrefixedFiles();
    _customCategoryLabels = migrateCategoryKeyedMap(
      PreferencesService.getCustomCategoryLabels(),
    );
    _instance = this;
  }

  List<FileSystemEntity> _images = [];
  List<FileSystemEntity> _videos = [];
  List<SongModel> _audios = [];
  List<FileSystemEntity> _documents = [];
  List<FileSystemEntity> _archives = [];
  List<FileSystemEntity> _downloads = [];
  List<FileSystemEntity> _apks = [];
  List<FileSystemEntity> _screenshots = [];

  /// Blacklist (normalized path) of media paths "deleted" for this session.
  ///
  /// MediaStore / System index often lags after files are deleted: `loadMedia(forceRefresh:)`,
  /// Pull-down refresh or background onResume When refreshing, `querySongs` / File system scan may
  /// still delete **Deleted** 's entry is brought back (user feedback: after deleting the audio on
  /// the browsing page, the file is always displayed on the category page "Audio". Manual refresh
  /// does not disappear - because the refresh instead pulls it back from the lagging index). The
  /// deletion path is recorded here and filtered uniformly at all audio merge/restore points until
  /// the library is restarted and rebuilt.
  final Set<String> _deletedMediaPaths = <String>{};

  /// The upper limit of the blacklist to avoid unlimited growth for a long time (Set maintain
  /// insertion order, discard the oldest after exceeding).
  static const int _kDeletedMediaPathsCap = 4096;

  /// This session's "0-byte empty audio" path collection (normalized path).
  ///
  /// Unlike the delete blacklist above: these files **do exist**, they just have 0 bytes -
  /// typically An empty file that has not been downloaded/interrupted/cleared, but MediaStore is
  /// still included as an audio file, so the category page There are 0 B entries in "Audio". When
  /// you click "Open Location", you cannot see the content. If you delete it and refresh it, it
  /// will appear again. **Replace** this collection as a whole by `pruneDeletedMedia` after stat
  /// the actual number of bytes in isolate (non-accumulative, ensures that the file will be
  /// displayed immediately after it is completed), and the getter will filter accordingly.
  final Set<String> _emptyAudioPaths = <String>{};

  bool _isDeletedMediaPath(String path) {
    if (_deletedMediaPaths.isEmpty || path.isEmpty) return false;
    return _deletedMediaPaths.contains(_normalizeMediaPath(path));
  }

  /// Filter out the deleted audio of this session (match according to the normalized path), and
  /// print the filter number for easy troubleshooting.
  List<SongModel> _stripDeletedAudios(List<SongModel> input) {
    if (_deletedMediaPaths.isEmpty || input.isEmpty) return input;
    final kept = input.where((s) => !_isDeletedMediaPath(s.data)).toList();
    if (kept.length != input.length) {
      debugPrint(
        '[Z3nF113] Filtered ${input.length - kept.length} audio entries deleted in this session (MediaStore lag)',
      );
    }
    return kept;
  }

  /// The total size of each category file is cached (bytes), and is calculated uniformly after the
  /// scan is completed to avoid repeated stat during UI build.
  final Map<String, int> _categorySizeCache = {};

  /// Remote file metadata cache: remote:// path cannot be stat'd locally and will be used when
  /// scanning the remote server. The size/modified returned by the server is temporarily stored
  /// here for the category page UI to display the real size and date. key =
  /// remote://{connectionId}|{remotePath}
  final Map<String, int> _remoteFileSizes = {};
  final Map<String, DateTime> _remoteFileModified = {};

  /// isolate The original value of the number of bytes of each category accumulated during the
  /// scanning phase (the key is consistent with the category name). Main thread
  /// [_recalcCategorySizes] Supplementally rebuild the cache from this value + custom path to avoid
  /// Hundreds of thousands of files synchronized lengthSync blocked UI (one of the root causes of
  /// Android 15/16 keyboard/input lag).
  // ⚠️ Must be variable: disk cache recovery (addAll) and MediaStore/isolate scan will write keys in place.
  // Using const {} will throw "Cannot modify unmodifiable map" when loading for the first time, changing the classification size
  // Statistics are silently interrupted (all write paths before the isolate scan is completed are invalid).
  Map<String, int> _fsCategorySizes = <String, int>{};
  List<FileSystemEntity> _customImages = [];
  List<FileSystemEntity> _customVideos = [];
  List<FileSystemEntity> _customScreenshots = [];
  Map<String, List<String>> _customCategoryPaths = {};
  Map<String, List<String>> get customCategoryPaths => _customCategoryPaths;
  Map<String, List<String>> _excludedDefaultPaths = {};
  Map<String, List<String>> get excludedDefaultPaths => _excludedDefaultPaths;
  Map<String, List<String>> _excludedFolders = {};
  Map<String, List<String>> get excludedFolders => _excludedFolders;
  /// Dot filter switch independent of "Show hidden files" (enabled by default). only affects the
  /// category page list/folder view; the browsing page is controlled by the FileManagerProvider
  /// switch with the same name.
  bool _excludeDotPrefixedFiles = true;
  bool get excludeDotPrefixedFiles => _excludeDotPrefixedFiles;
  Map<String, String> _customCategoryLabels = {};
  Map<String, String> get customCategoryLabels => _customCategoryLabels;
  List<FileItemModel> _recentFiles = [];
  List<CustomShortcutModel> _customShortcuts = [];
  List<AssetPathEntity> _imageAlbums = [];
  List<AssetPathEntity> _videoAlbums = [];

  /// After the category page is uniformly scanned by the file system, it no longer relies on the
  /// album list of PhotoManager. Keep the list empty for compatibility with old calls, the
  /// interface will hide the folder mode entry.
  List<AssetPathEntity> get imageAlbums => _imageAlbums;
  List<AssetPathEntity> get videoAlbums => _videoAlbums;

  // ===== Group by parent directory (for the "Folder" view on the category page) =====
  // The key is the absolute path of the parent directory, and the value is the path of the media file in the directory. Only path exists (does not hold File/SongModel
  // Object), the grouping is calculated once in the scan isolate, and the main thread directly assigns the value, no more O(n) traversal is performed.
  Map<String, List<String>> _imageFolders = {};
  Map<String, List<String>> _videoFolders = {};
  Map<String, List<String>> _audioFolders = {};

  Map<String, List<String>> get imageFolders => _imageFolders;
  Map<String, List<String>> get videoFolders => _videoFolders;
  Map<String, List<String>> get audioFolders => _audioFolders;

  // ===== Non-media category index metadata cache (category page zero I/O for reading) =====
  // The "modification time (milliseconds)" and "number of bytes" obtained through the system MediaStore.Files index query are cached according to the complete path.
  // The "by date" grouping and list tiles on the category page no longer list the massive entries of documents/archives/downloads/APKs one by one.
  // Completely eliminate the main thread O(n) synchronization I/O freezes originating from audio crashes (large storage/multi-file devices must crash).
  // It will only be filled when MediaStore hits the main path; if it falls back to recursive scanning (rarely triggered), it will not be filled → the original statSync will be used.
  Map<String, int> _nonMediaDates = {};
  Map<String, int> _nonMediaSizes = {};

  /// During the recursive scanning of the default path last actively refreshed by the user
  /// (loadMedia(forceRefresh:true)), Supplementary media for "not included in the system index"
  /// (image/video/truncation path + audio synthesis entry map). Persist to meta cache (_saveCache),
  /// next startup/return to the foreground after the system index is loaded Merge back to list by
  /// _mergeSupplementaryMedia - fix the "default" that appears after refreshing path file
  /// disappears after restarting": These files are not in PhotoManager/on_audio_query In the index,
  /// it will be discarded when the index queries the replacement list after restarting. Only save
  /// the difference set with missing indexes, The cache size is much smaller than the full path.
  /// Ghost entries are replaced by active refresh semantics with pruneDeletedMedia Existential
  /// clipping clear.
  Map<String, dynamic>? _supplementaryMedia;

  Map<String, int> get nonMediaDates => _nonMediaDates;
  Map<String, int> get nonMediaSizes => _nonMediaSizes;

  /// Recalculate the grouping by parent directory (only the path remains) based on the current flat
  /// list for use by the category page folder view. Merged local scan results
  /// (_images/_videos/_audios) and custom scan paths
  /// (_customImages/_customVideos/_customScreenshots), Ensure that media files in remote custom
  /// paths (remote://{connId}|{path}) can also be displayed in the "Folder" view grouped by parent
  /// directories. The local and remote folders maintain separate keys here (use the real path for
  /// the local and remote://... for the remote), Category pages and then press [_ScopeFilter]
  /// (remote:// prefix) to display them separately to avoid mutual absorption and the disappearance
  /// of remote folders/files.
  void _rebuildFolderGroups() {
    // ⚠️ Group from the filtered category getters so excluded folders stay hidden here.
    _imageFolders = _mergeFolderMaps([
      _groupByParentDir(images.cast<FileSystemEntity>()),
    ]);
    _videoFolders = _mergeFolderMaps([
      _groupByParentDir(videos.cast<FileSystemEntity>()),
    ]);
    _audioFolders = _groupAudiosByParentDir(audios);
    // Screenshots do not have independent folder tabs and are merged into the picture folder; the getter is also used to apply blocking rules.
    final screenshotsFolders = _mergeFolderMaps([
      _groupByParentDir(screenshots.cast<FileSystemEntity>()),
    ]);
    _imageFolders = _mergeFolderMaps([_imageFolders, screenshotsFolders]);
  }

  /// Merge multiple groups Map (file path lists in the same parent directory are spliced ​​and
  /// deduplicated).
  static Map<String, List<String>> _mergeFolderMaps(
    List<Map<String, List<String>>> maps,
  ) {
    final result = <String, List<String>>{};
    // Use Set to remove duplicates to avoid containing hundreds of thousands of paths one by one, causing O(n²) main thread time consumption.
    final seen = <String, Set<String>>{};
    for (final map in maps) {
      map.forEach((dir, paths) {
        if (paths.isEmpty) return;
        final list = result.putIfAbsent(dir, () => <String>[]);
        final s = seen.putIfAbsent(dir, () => <String>{});
        for (final p in paths) {
          if (s.add(p)) list.add(p);
        }
      });
    }
    return result;
  }

  /// Determines whether the path comes from remote (remote:// in the custom scan path).
  static bool isRemotePath(String path) => path.startsWith('remote://');

  /// Get the cached size (bytes) of the remote file during scanning, and return 0 if not cached.
  static int getCachedRemoteFileSize(String path) {
    final provider = _instance;
    if (provider == null) return 0;
    return provider._remoteFileSizes[path] ?? 0;
  }

  /// Memory usage overview of media index (for diagnostic purposes, added on 2026-11-27).
  ///
  /// ## Why is it needed?
  ///
  /// The real machine log shows that this machine will call back `system-low-memory` when
  /// **RSS=258MB**, And the three Dart caches we typed "before releasing" are always 0**
  /// （`img=0.0MB thumb=0.0MB tile=0.0MB`）—— In other words, when the system shouts that memory is
  /// tight, the application actually releases nothing**.
  ///
  /// Who ate that 258MB? Can't answer before then because:
  /// * `layerCache` / `pictureCache` The actual measurement is basically 0 ⇒ not GPU side resource cache;
  /// * Media index (mtime/size cache, video asset index, media list of each category) **There are many items but no visualization**,
  /// Each one is a Dart object (String path + Map/List slot), tens of thousands to hundreds of thousands can eat dozens of MB.
  ///
  /// Here print out the **number** of each index (number of items × fixed overhead of each item ≈
  /// occupation), The next log can directly determine whether "the media index is the main source
  /// of the 258MB".
  ///
  /// Read-only, no side effects, also retained in the official version (only called when memory is
  /// low/stuck).
  static String memoryFootprint() {
    final provider = _instance;
    if (provider == null) return 'Media index: no instance';
    final mediaEntries =
        provider._images.length +
        provider._videos.length +
        provider._audios.length +
        provider._documents.length +
        provider._archives.length +
        provider._downloads.length +
        provider._apks.length +
        provider._screenshots.length;
    return 'Media index: entries=$mediaEntries '
        'mtime=${provider._mtimeCache.length} '
        'size=${provider._sizeCache.length} '
        'dir=${provider._dirCache.length} '
        'video assets=${_videoAssetByPathCache?.length ?? 0}';
  }

  /// Get the modification time of the remote file cached during scanning. If not cached, return
  /// null.
  static DateTime? getCachedRemoteFileModified(String path) {
    final provider = _instance;
    return provider?._remoteFileModified[path];
  }

  static MediaProvider? _instance;

  /// Unified "parent directory" extraction helper. Guaranteed: group generation (_groupByParentDir
  /// / _groupAudiosByParentDir), folderPath Drill-down filtering (press folderPath in
  /// media_category_screen to filter), and remote:// prefixed non-local paths will get consistent
  /// keys on any platform. Rule: Take the part before the last '/' (including the path prefix), the
  /// result is consistent with POSIX, does not rely on the Dart and VM platform delimiters to avoid
  /// misjudgment of the remote:// string under Windows.
  static String parentOfPath(String filePath) {
    if (filePath.isEmpty) return filePath;
    final normalized = filePath.replaceAll('\\', '/');
    final lastSlash = normalized.lastIndexOf('/');
    if (lastSlash <= 0) {
      // Root level (remote://connId|/ or /) returns itself (compatible with root identification)
      return normalized;
    }
    return normalized.substring(0, lastSlash);
  }

  static Map<String, List<String>> _groupByParentDir(
    List<FileSystemEntity> files,
  ) {
    final map = <String, List<String>>{};
    for (final f in files) {
      final dir = parentOfPath(f.path);
      (map[dir] ??= []).add(f.path);
    }
    return map;
  }

  /// This device on_audio_query occasionally returns songs. When data is empty, it cannot be
  /// grouped by real directories. Unify them into this virtual folder and ensure that the "Folder"
  /// view of the category page is not blank.
  static const String unknownAudioFolder = 'Uncategorized Audio';

  static Map<String, List<String>> _groupAudiosByParentDir(
    List<SongModel> songs,
  ) {
    final map = <String, List<String>>{};
    for (final s in songs) {
      final data = s.data;
      if (data.isNotEmpty) {
        final dir = parentOfPath(data);
        (map[dir] ??= []).add(data);
      } else {
        // data is empty: classified into the "Uncategorized Audio" virtual folder (see [unknownAudioFolder]).
        (map[unknownAudioFolder] ??= []).add(unknownAudioFolder);
      }
    }
    return map;
  }

  List<String> _categoryOrder = [
    'System',
    'Storage',
    'Space',
    'Download',
    'Images',
    'Videos',
    'Audio',
    'Documents',
    'Screenshots',
    'Toolbox',
    'Archives',
    'Backup/Restore',
    'Apps',
    'APKs',
    'Recent',
    'Recycle Bin',
  ];

  List<String> _activeCategories = [
    'System',
    'Storage',
    'Space',
    'Download',
    'Images',
    'Videos',
    'Audio',
    'Documents',
    'Screenshots',
    'Toolbox',
    'Archives',
    'Backup/Restore',
    'Apps',
    'APKs',
    'Recent',
    'Recycle Bin',
  ];

  bool _isLoading = false;
  bool _isLoaded = false;
  // Whether the latest media scan failed (isolate scan was abnormal and the main thread rollback scan was not executed successfully,
  // or lack of storage permissions). When it fails, the category browsing page displays "Loading failed + try again" instead of infinite shimmer.
  // Avoid the silent failure of "the category shows the number of caches but cannot be opened for browsing" (Feedback from Redmi K60Pro).
  bool _loadFailed = false;
  // System audio library query (MediaStore Audio table)
  final OnAudioQuery _audioQuery = OnAudioQuery();
  // The number of media last persisted (images/videos/screenshots). When the quantity does not change, the classification size will be used directly.
  // Persistent values ​​avoid performing full stat on tens of thousands of files at each startup (I/O saturation causing the entire machine to freeze).
  Map<String, int>? _lastMediaCounts;
  // The isolate recursive scan for non-media categories (documents/archives/downloads/APKs) has been backgrounded:
  // During _nonMediaScanDone=false, the category page displays shimmer instead of empty status for empty lists.
  bool _nonMediaScanDone = false;
  bool _nonMediaScanRunning = false;
  Future<void>? _customCategoryRefreshFuture;
  // Can dart:io actually access the main storage (MANAGE_EXTERNAL_STORAGE actually takes effect).
  // isGranted of permission_handler on part ROM (MIUI/HyperOS) will be falsely reported (when true
  // In fact, dart:io still cannot be read, and when it is false, all authorizations have actually been granted), so it is used once in loadMedia
  // Real directory enumeration for secondary confirmation. When false, the non-media recursive scan must be empty, and you need to go to MediaStore.
  bool _storageAccessible = true;
  // Directory incremental cache (for isolate scanning to skip directories whose mtime has not changed, see _FSScanParams.dirCache)
  Map<String, Map<String, dynamic>> _dirCache = {};
  // file mtime/size cache: seeded from AssetEntity on system index load (zero stat),
  // The remaining paths are first checked once for stat and then cached. For the sorting comparator to read, to prevent the main thread from repeatedly synchronizing stat.
  final Map<String, DateTime> _mtimeCache = {};
  final Map<String, int> _sizeCache = {};
  // Getter memoization: image/video/screenshot getter filtering + deduplication + sorting result caching,
  // The source list identity/sorting method/exclusion path will be recalculated only when the source list identity/sorting method/exclusion path changes (previously every build was re-arranged by O(N logN)).
  List<dynamic>? _imagesOut;
  int _imagesStamp = 0;
  List<dynamic>? _videosOut;
  int _videosStamp = 0;
  List<dynamic>? _shotsOut;
  int _shotsStamp = 0;
  // Background refresh anti-shake: avoid home_screen triggering a full scan every time onResume.
  // Multiple scans running concurrently on the main thread will overwhelm UI (shown as "the app freezes after opening it for a few seconds").
  DateTime? _lastBackgroundRefresh;
  MediaSortOrder _sortOrder = MediaSortOrder.newest;

  /// Independent sorting settings by category: key=category name
  /// (picture/video/audio/document/archive/download/APK/screenshot), value=sorting method. Takes
  /// precedence over global _sortOrder; unset categories fall back to global sorting.
  final Map<String, MediaSortOrder> _categorySortOrders = {};

  String? _getItemPath(dynamic item) {
    if (item is FileSystemEntity) return item.path;
    if (item is SongModel) return item.data;
    return null;
  }

  bool _isPathExcluded(String itemPath, List<String> excludedPaths) {
    for (final excl in excludedPaths) {
      if (itemPath == excl || p.isWithin(excl, itemPath)) {
        return true;
      }
    }
    return false;
  }

  //Judgment of files/directories starting with / point: Any section of the path starting with . is considered a hidden item (a common form in the recycle bin).
  static bool isDotPrefixedPath(String path) {
    final normalized = path.replaceAll('\\', '/');
    return normalized.split('/').any((segment) => segment.startsWith('.'));
  }

  bool _passesDotFilter(String path) =>
      !_excludeDotPrefixedFiles || !isDotPrefixedPath(path);

  /// Called by the unified switch of FileManagerProvider: only refresh the category page itself,
  /// and do not write preferences repeatedly.
  void applyDotFilterPreference(bool value) {
    if (_excludeDotPrefixedFiles == value) return;
    _excludeDotPrefixedFiles = value;
    _rebuildFolderGroups();
    notifyListeners();
  }

  /// Media deduplication: Deduplication by path to avoid duplication of custom directories and file
  /// system full scan results.
  List<dynamic> _dedupeMediaByPath(List<dynamic> raw) {
    final seen = <String>{};
    final list = <dynamic>[];
    for (final item in raw) {
      final pth = _normalizeMediaPath(_getItemPath(item) ?? '');
      if (pth.isEmpty || seen.contains(pth)) continue;
      seen.add(pth);
      list.add(item);
    }
    return list;
  }

  /// After the local file is synchronized to the remote, the image file with the same name will
  /// appear in the remote custom path, which is the same as the local scan result. Now local/remote
  /// are displayed strictly separately through [_ScopeFilter] (remote:// prefix) on the top
  /// category page, There is no need to do cross-domain deduplication in the provider (that will
  /// absorb the entire file/folder of the remote page). File-level deduplication is guaranteed by
  /// [_dedupeMediaByPath] by full path, local and remote are independent.

  List<dynamic> get images {
    final excluded = <String>[
      ...(_excludedDefaultPaths['Images'] ?? const <String>[]),
      ...(_excludedFolders['Images'] ?? const <String>[]),
    ];
    final sortOrder = getSortOrderForCategory('Images');
    final stamp = _stampFor(_images, _customImages, excluded, sortOrder);
    if (_imagesOut != null && _imagesStamp == stamp) return _imagesOut!;
    final raw = [..._images, ..._customImages].where((item) {
      final path = _getItemPath(item);
      if (path != null && _isPathExcluded(path, excluded)) {
        return false;
      }
      if (path != null && !_passesDotFilter(path)) return false;
      return true;
    }).toList();
    // Fix: The previous return value of _dedupeMediaByPath was discarded, and the same path file
    // (System index + custom category dual inclusion) will be displayed repeatedly in the list
    final list = _dedupeMediaByPath(raw);
    _sortDynamicList(list, sortOrder);
    _imagesOut = list;
    _imagesStamp = stamp;
    return list;
  }

  List<dynamic> get videos {
    final excluded = <String>[
      ...(_excludedDefaultPaths['Videos'] ?? const <String>[]),
      ...(_excludedFolders['Videos'] ?? const <String>[]),
    ];
    final sortOrder = getSortOrderForCategory('Videos');
    final stamp = _stampFor(_videos, _customVideos, excluded, sortOrder);
    if (_videosOut != null && _videosStamp == stamp) return _videosOut!;
    final raw = [..._videos, ..._customVideos].where((item) {
      final path = _getItemPath(item);
      if (path != null && _isPathExcluded(path, excluded)) {
        return false;
      }
      if (path != null && !_passesDotFilter(path)) return false;
      return true;
    }).toList();
    final list = _dedupeMediaByPath(raw);
    _sortDynamicList(list, sortOrder);
    _videosOut = list;
    _videosStamp = stamp;
    return list;
  }

  List<SongModel> get audios {
    final excluded = <String>[
      ...(_excludedDefaultPaths['Audio'] ?? const <String>[]),
      ...(_excludedFolders['Audio'] ?? const <String>[]),
    ];
    // Double insurance: when the blacklist is not empty, the deleted paths of this session are first filtered out (each merging point of _audios has already been filtered,
    // This is a safety net to prevent new merge paths from being filtered out in the future, resulting in "deleted and reappeared").
    final list = _stripDeletedAudios(_audios).where((song) {
      final path = song.data;
      if (_isPathExcluded(path, excluded)) return false;
      if (!_passesDotFilter(path)) return false;
      // 0 bytes empty audio bottom (background stat determination, see _emptyAudioPaths and
      // _pruneAudiosInIsolate): Not used SongModel.size——MediaStore Not provided
      // When `_size`, it is always 0, and filtering based on this will delete all audio by mistake.
      if (_emptyAudioPaths.isNotEmpty &&
          _emptyAudioPaths.contains(_normalizeMediaPath(path))) {
        return false;
      }
      return true;
    }).toList();
    return list;
  }

  List<SongModel>? _audioIndexSource;
  Map<String, SongModel>? _audioIndex;

  /// O(1) Find audio entries by path (for thumbnail widget to query item by item).
  ///
  /// Previously `audios.where((s) => s.data == path).firstOrNull` was used in UI, Each audio item
  /// is scanned in the entire table, and the entire list page is O(n²); the larger the list, the
  /// more stuck the scrolling becomes. Index by [_audios] The list reference is lazily rebuilt (the
  /// list is always replaced as a whole, no in-place modification).
  SongModel? audioByPath(String path) {
    if (!identical(_audioIndexSource, _audios)) {
      _audioIndex = {for (final s in _audios) s.data: s};
      _audioIndexSource = _audios;
    }
    return _audioIndex![path];
  }

  /// Non-media category "0-byte placeholder file" filtering (common to
  /// documents/archives/downloads/APKs).
  ///
  /// Why do we need a getter? The 0-byte entry has multiple entries to bypass size filtering——
  /// MediaStore Index query, disk cache recovery (`_restoreCacheInIsolate` Directly trust the old
  /// path), Customize path scanning, and the merge at startup will keep the old entries in the
  /// cache intact. Only if you apply medicine to each entrance, it will not leak; unified
  /// interception on the getter (the only data exit of the category page) is the most stable.
  ///
  /// Determine zero cost: read-only index size cache `_nonMediaSizes`(MediaStore query write true
  /// Number of bytes, background stat is cut to no record source supplementary registration 0),
  /// **does not synchronize stat**, Will not cause IO lag to list scrolling/grouping. When the user
  /// turns off this type of "noise filtering" switch, no filtering is performed (the original file
  /// is retained, consistent with the scanning layer).
  bool _isNonMediaEmptyFiltered(String path, String category, int minBytes) {
    if (!PreferencesService.getMediaNoiseFilter(category)) return false;
    final size = _nonMediaSizes[path];
    // size < 0 is a placeholder for "unknown/unreadable" (does not participate in the determination), and only filters known and too small entries.
    return size != null && size >= 0 && size < minBytes;
  }

  List<FileSystemEntity> get documents {
    final excluded = <String>[
      ...(_excludedDefaultPaths['Documents'] ?? const <String>[]),
      ...(_excludedFolders['Documents'] ?? const <String>[]),
    ];
    final excludeAllScanned = excluded.contains('\u5185\u90e8\u5b58\u50a8\uff08\u626b\u63cf\u6240\u6709\u6587\u4ef6\u5939\uff09');
    final list = _documents.where((file) {
      final docPaths = _customCategoryPaths['Documents'] ?? [];
      final isCustom = docPaths.any((dir) => p.isWithin(dir, file.path));
      if (excludeAllScanned && !isCustom) return false;
      if (_isPathExcluded(file.path, excluded)) return false;
      if (!_passesDotFilter(file.path)) return false;
      if (_isNonMediaEmptyFiltered(file.path, 'Documents', _kMinDocBytes))
        return false;
      return true;
    }).toList();
    return list;
  }

  List<FileSystemEntity> get archives {
    final excluded = <String>[
      ...(_excludedDefaultPaths['Archives'] ?? const <String>[]),
      ...(_excludedFolders['Archives'] ?? const <String>[]),
    ];
    final excludeAllScanned = excluded.contains('\u5185\u90e8\u5b58\u50a8\uff08\u626b\u63cf\u6240\u6709\u6587\u4ef6\u5939\uff09');
    final list = _archives.where((file) {
      final archPaths = _customCategoryPaths['Archives'] ?? [];
      final isCustom = archPaths.any((dir) => p.isWithin(dir, file.path));
      if (excludeAllScanned && !isCustom) return false;
      if (_isPathExcluded(file.path, excluded)) return false;
      if (!_passesDotFilter(file.path)) return false;
      if (_isNonMediaEmptyFiltered(file.path, 'Archives', _kMinArchiveBytes))
        return false;
      return true;
    }).toList();
    return list;
  }

  List<FileSystemEntity> get downloads {
    final excluded = <String>[
      ...(_excludedDefaultPaths['Download'] ?? const <String>[]),
      ...(_excludedFolders['Download'] ?? const <String>[]),
    ];
    final list = _downloads.where((file) {
      if (_isPathExcluded(file.path, excluded)) return false;
      if (!_passesDotFilter(file.path)) return false;
      if (_isNonMediaEmptyFiltered(file.path, 'Download', _kMinDownloadBytes))
        return false;
      return true;
    }).toList();
    return list;
  }

  List<FileSystemEntity> get apks {
    final excluded = <String>[
      ...(_excludedDefaultPaths['APKs'] ?? const <String>[]),
      ...(_excludedFolders['APKs'] ?? const <String>[]),
    ];
    final excludeAllScanned = excluded.contains('\u5185\u90e8\u5b58\u50a8\uff08\u626b\u63cf\u6240\u6709\u6587\u4ef6\u5939\uff09');
    final list = _apks.where((file) {
      final apkPaths = _customCategoryPaths['APKs'] ?? [];
      final isCustom = apkPaths.any((dir) => p.isWithin(dir, file.path));
      if (excludeAllScanned && !isCustom) return false;
      if (_isPathExcluded(file.path, excluded)) return false;
      if (!_passesDotFilter(file.path)) return false;
      if (_isNonMediaEmptyFiltered(file.path, 'APKs', _kMinApkBytes))
        return false;
      return true;
    }).toList();
    return list;
  }

  List<dynamic> get screenshots {
    final excluded = <String>[
      ...(_excludedDefaultPaths['Screenshots'] ?? const <String>[]),
      ...(_excludedFolders['Screenshots'] ?? const <String>[]),
    ];
    final sortOrder = getSortOrderForCategory('Screenshots');
    final stamp = _stampFor(
      _screenshots,
      _customScreenshots,
      excluded,
      sortOrder,
    );
    if (_shotsOut != null && _shotsStamp == stamp) return _shotsOut!;
    final raw = [..._screenshots, ..._customScreenshots].where((item) {
      final path = _getItemPath(item);
      if (path != null && _isPathExcluded(path, excluded)) {
        return false;
      }
      if (path != null && !_passesDotFilter(path)) return false;
      return true;
    }).toList();
    // Fix: Screenshot "Actually 1 picture shows 2 pictures with the same path" - System index screenshot album and
    // When "All Media" cycles dual collection/custom category dual collection, the deduplication results were previously discarded.
    final list = _dedupeMediaByPath(raw);
    _sortDynamicList(list, sortOrder);
    _shotsOut = list;
    _shotsStamp = stamp;
    return list;
  }

  List<FileItemModel> get recentFiles => _recentFiles;

  void _sortDynamicList(List<dynamic> list, [MediaSortOrder? sortOrder]) {
    final effectiveOrder = sortOrder ?? _sortOrder;
    int Function(dynamic, dynamic) compare;
    if (effectiveOrder == MediaSortOrder.newest ||
        effectiveOrder == MediaSortOrder.newestGrouped ||
        effectiveOrder == MediaSortOrder.dateWise) {
      compare = (a, b) {
        final aTime = _getDateTime(a);
        final bTime = _getDateTime(b);
        return bTime.compareTo(aTime);
      };
    } else if (effectiveOrder == MediaSortOrder.oldest ||
        effectiveOrder == MediaSortOrder.oldestGrouped) {
      compare = (a, b) {
        final aTime = _getDateTime(a);
        final bTime = _getDateTime(b);
        return aTime.compareTo(bTime);
      };
    } else if (effectiveOrder == MediaSortOrder.sizeLargest ||
        effectiveOrder == MediaSortOrder.sizeSmallest) {
      final isSmallest = effectiveOrder == MediaSortOrder.sizeSmallest;
      compare = (a, b) {
        final aSize = _getSize(a);
        final bSize = _getSize(b);
        return isSmallest ? aSize.compareTo(bSize) : bSize.compareTo(aSize);
      };
    } else {
      return;
    }
    list.sort(compare);
  }

  DateTime _getDateTime(dynamic item) {
    String? path;
    if (item is SongModel) {
      path = item.data;
    } else if (item is FileSystemEntity) {
      path = item.path;
    }
    if (path == null) return DateTime.fromMillisecondsSinceEpoch(0);
    // Cache priority: The system index is seeded when it is loaded, and the miss is only statted once and cached.
    // Each previous sorting comparison has been lastModifiedSync, O(N logN) and the main thread synchronized stat
    // This is the direct cause of "the image gets stuck after loading part of the image" on large storage devices.
    final cached = _mtimeCache[path];
    if (cached != null) return cached;
    try {
      final m = File(path).lastModifiedSync();
      _mtimeCache[path] = m;
      return m;
    } catch (_) {
      return DateTime.fromMillisecondsSinceEpoch(0);
    }
  }

  int _getSize(dynamic item) {
    if (item is SongModel) {
      try {
        return item.size;
      } catch (_) {}
      return 0;
    }
    if (item is AssetEntity) {
      // AssetEntity.size is the image size (Size) rather than the file size.
      // The cache + stat logic of File is transferred first and then FileSystemEntity.
      final f = _assetToFile(item);
      if (f != null) {
        final cached = _sizeCache[f.path];
        if (cached != null) return cached;
        try {
          final s = f.lengthSync();
          _sizeCache[f.path] = s;
          return s;
        } catch (_) {}
      }
      return 0;
    }
    if (item is FileSystemEntity) {
      final cached = _sizeCache[item.path];
      if (cached != null) return cached;
      try {
        final s = File(item.path).lengthSync();
        _sizeCache[item.path] = s;
        return s;
      } catch (_) {}
    }
    return 0;
  }

  /// getter cache stamp: source list identity + sort by + exclude path content. The list is
  /// reassigned (loaded/removed/refreshed) or sorted/excluded changes → poke changes → recalculate.
  /// Contains list length: in place removeWhere The object reference remains unchanged when the
  /// list is modified. But the length will change → Force the getter to recalculate, covering the
  /// remaining scenes after deletion.
  int _stampFor(List a, List b, List excluded, [MediaSortOrder? sortOrder]) =>
      Object.hash(
        identityHashCode(a),
        identityHashCode(b),
        Object.hashAll(excluded),
        _excludeDotPrefixedFiles,
        (sortOrder ?? _sortOrder).index,
        a.length,
        b.length,
      );
  List<CustomShortcutModel> get customShortcuts => _customShortcuts;
  List<String> get categoryOrder => _categoryOrder;
  List<String> get activeCategories => _activeCategories;
  bool get isLoading => _isLoading;
  bool get isLoaded => _isLoaded;
  bool get loadFailed => _loadFailed;

  /// Whether background recursive scanning of non-media categories
  /// (documents/archives/downloads/APKs) has been completed. The unfinished period category page
  /// displays shimmer instead of empty status for the empty lists of these categories.
  bool get nonMediaScanDone => _nonMediaScanDone;
  bool get nonMediaScanning => _nonMediaScanRunning;
  MediaSortOrder get sortOrder => _sortOrder;

  /// Get the sorting method of the specified category: priority is given to using category
  /// independent settings, and falling back to global sorting if not set.
  MediaSortOrder getSortOrderForCategory(String category) {
    return _categorySortOrders[category] ?? _sortOrder;
  }

  /// Load independent sorting settings for all categories from persistent storage (called on init).
  Future<void> loadCategorySortOrders() async {
    const categories = ['Images', 'Videos', 'Audio', 'Documents', 'Archives', 'Download', 'APKs', 'Screenshots'];
    for (final cat in categories) {
      final saved = PreferencesService.getCategorySortOrder(cat);
      if (saved != null) {
        final idx = MediaSortOrder.values.indexWhere((e) => e.name == saved);
        if (idx >= 0) {
          _categorySortOrders[cat] = MediaSortOrder.values[idx];
        }
      }
    }
  }

  void toggleCategory(String label) {
    if (_activeCategories.contains(label)) {
      if (_activeCategories.length > 1) {
        _activeCategories.remove(label);
      }
    } else {
      _activeCategories.add(label);
    }
    PreferencesService.saveActiveCategories(_activeCategories);
    _saveCache();
    notifyListeners();
  }

  void reorderCategory(int oldIndex, int newIndex) {
    if (newIndex > oldIndex) {
      newIndex -= 1;
    }
    final item = _categoryOrder.removeAt(oldIndex);
    _categoryOrder.insert(newIndex, item);
    PreferencesService.saveCategoryOrder(_categoryOrder);
    _saveCache();
    notifyListeners();
  }

  /// Directly replace the complete classification order (unified order full_grid_order written back
  /// synchronously after dragging).
  void setCategoryOrder(List<String> order) {
    _categoryOrder
      ..clear()
      ..addAll(order);
    PreferencesService.saveCategoryOrder(_categoryOrder);
    _saveCache();
    notifyListeners();
  }

  /// Rename category display label oldLabel: The currently displayed label (may be the original
  /// label or a customized label) newLabel: New display label
  void renameCategory(String oldLabel, String newLabel) {
    // Find the original key: If oldLabel is a customized tag value, find the corresponding original key
    String? originalKey = oldLabel;
    bool foundAsValue = false;
    for (final entry in _customCategoryLabels.entries) {
      if (entry.value == oldLabel) {
        originalKey = entry.key;
        foundAsValue = true;
        break;
      }
    }

    // If the new label is the same as the original key (i.e. changed back to the default name), delete the custom label entry
    // When displayed in this way, it will fall back to the l10n default translation.
    if (newLabel == originalKey) {
      if (_customCategoryLabels.containsKey(originalKey)) {
        _customCategoryLabels.remove(originalKey);
        PreferencesService.saveCustomCategoryLabels(_customCategoryLabels);
        notifyListeners();
      }
      return;
    }

    // The old and new labels are the same and are not changed back to the default name. No action is required.
    if (oldLabel == newLabel && !foundAsValue) return;

    if (foundAsValue) {
      // oldLabel is a customized tag value, update the value of the corresponding original key
      _customCategoryLabels[originalKey!] = newLabel;
    } else if (_customCategoryLabels.containsKey(oldLabel)) {
      // oldLabel is the original key and has a custom label, update the value
      _customCategoryLabels[oldLabel] = newLabel;
    } else {
      // oldLabel is the original key and has no custom label, create a new entry
      _customCategoryLabels[oldLabel] = newLabel;
    }

    PreferencesService.saveCustomCategoryLabels(_customCategoryLabels);
    notifyListeners();
  }

  void addCustomShortcut(String path) {
    final label = p.basename(path);
    final id = 'custom_$path';
    if (_categoryOrder.contains(id)) return;

    final isDir = FileSystemEntity.isDirectorySync(path);
    final cs = CustomShortcutModel(
      id: id,
      label: label,
      path: path,
      isDirectory: isDir,
    );
    _customShortcuts.add(cs);
    _categoryOrder.add(id);
    _activeCategories.add(id);

    PreferencesService.saveCustomShortcuts(_customShortcuts);
    PreferencesService.saveCategoryOrder(_categoryOrder);
    PreferencesService.saveActiveCategories(_activeCategories);
    _saveCache();
    notifyListeners();
  }

  void removeCustomShortcut(String id) {
    _customShortcuts.removeWhere((cs) => cs.id == id);
    _categoryOrder.remove(id);
    _activeCategories.remove(id);

    PreferencesService.saveCustomShortcuts(_customShortcuts);
    PreferencesService.saveCategoryOrder(_categoryOrder);
    PreferencesService.saveActiveCategories(_activeCategories);
    _saveCache();
    notifyListeners();
  }

  /// Filtered item number cache (number display of category cards/quick grids).
  ///
  /// The number of cards must be consistent with the number of items actually displayed in the
  /// category page list, otherwise "Card Display 12. Click to enter only 8" visual problem - the
  /// 0-byte placeholder file and the deleted entries of this session are no longer Listing and
  /// counting should not include them. But `audios/documents/archives/downloads/apks` Each time
  /// these getters are called, they must traverse the list and determine whether to exclude paths
  /// and 0 bytes one by one. If in the card
  //Calling it frame by frame on the hot path of /build will cause frame drops (this project is sensitive to Android 15/16 lag).
  /// Therefore: all data changes through [notifyListeners] will be dirty, and UI will be lazily
  /// recalculated once when read for the first time. The remaining reads degenerate into O(1) map
  /// queries.
  final Map<String, int> _filteredCategoryCounts = <String, int>{};
  bool _filteredCountsDirty = true;

  @override
  void notifyListeners() {
    // Diagnostic Count (2026-11-27): See class annotation for services/build_trigger_counter.dart.
    // It only adds an integer to increment and does not change the behavior; the probe uses it to determine "who triggered the reconstruction of this frame."
    BuildTriggerCounter.mediaNotifications++;
    // The only convergence point for data changes: only dirty (O(1)), and recalculation is deferred until it is actually read.
    _filteredCountsDirty = true;
    super.notifyListeners();
  }

  /// Lazy recalculation of the "number of filtered items" (only executed once when it is read and
  /// dirty).
  void _refreshFilteredCountsIfDirty() {
    if (!_filteredCountsDirty) return;
    _filteredCountsDirty = false;
    _filteredCategoryCounts['Audio'] = audios.length;
    _filteredCategoryCounts['Documents'] = documents.length;
    _filteredCategoryCounts['Archives'] = archives.length;
    _filteredCategoryCounts['Download'] = downloads.length;
    _filteredCategoryCounts['APKs'] = apks.length;
  }

  /// Non-media four categories + "number of filtered items" of audio (for category card display).
  /// Pictures/videos/screenshots do not need to go through here: its getter has its own result
  /// cache (`_stampFor`), The cost of direct calls is already very low.
  int _displayCount(String category) {
    _refreshFilteredCountsIfDirty();
    return _filteredCategoryCounts[category] ?? 0;
  }

  /// Write the **persistence** count of the four non-media categories (for readback when
  /// `_isLoaded` is not ready yet). The number of filtered items is also used to avoid
  /// inconsistency between the number of cards and the list at the moment of cold start.
  void _saveNonMediaCategoryCounts() {
    PreferencesService.saveCategoryCount('Documents', documents.length);
    PreferencesService.saveCategoryCount('Archives', archives.length);
    PreferencesService.saveCategoryCount('Download', downloads.length);
    PreferencesService.saveCategoryCount('APKs', apks.length);
  }

  int getCategoryItemCount(String category) {
    // The network connection is in independent storage (NetworkConnectionsService) and does not participate in media scanning.
    // Its number has nothing to do with _isLoaded, and the real number of saved connections must always be returned.
    // Otherwise, the cat_count_network preference will fall back to the never-written cat_count_network preference (always 0) before the scan is completed.
    if (category == 'Network') {
      return NetworkConnectionsService.getConnections().length;
    }
    if (_isLoaded) {
      switch (category) {
        case 'Images':
          return images.length;
        case 'Videos':
          return videos.length;
        // The four categories of audio and non-media are changed to "number of items after filtering": consistent with the actual display of the list on the category page
        // (0 bytes, entries deleted in this session are not counted).
        case 'Audio':
          return _displayCount('Audio');
        case 'Documents':
          return _displayCount('Documents');
        case 'Archives':
          return _displayCount('Archives');
        case 'Download':
          return _displayCount('Download');
        case 'APKs':
          return _displayCount('APKs');
        case 'Screenshots':
          return screenshots.length;
        case 'Apps':
          return 0;
        case 'Settings':
          return 0;
        case 'Network':
          return NetworkConnectionsService.getConnections().length;
        case 'Recent':
          return _recentFiles.length;
        case 'Vault':
          return 0;
      }
    }
    // Bottom line: _isLoaded has not been set to true (the system index is still being refreshed in the background) but the memory list has been restored from the cache.
    // Directly return the actual list length to prevent the category page from displaying stale persistence counts (always 0 for audio and thousands for images).
    switch (category) {
      case 'Images':
        return _images.length;
      case 'Videos':
        return _videos.length;
      case 'Audio':
        return _displayCount('Audio');
      case 'Documents':
        return _displayCount('Documents');
      case 'Archives':
        return _displayCount('Archives');
      case 'Download':
        return _displayCount('Download');
      case 'APKs':
        return _displayCount('APKs');
      case 'Screenshots':
        return _screenshots.length;
      case 'Recent':
        return _recentFiles.length;
    }
    return PreferencesService.getCategoryCount(category);
  }

  int _cachedEntitySize(FileSystemEntity entity) {
    if (entity is! File) return 0;
    if (entity.path.startsWith('remote://')) {
      return _remoteFileSizes[entity.path] ?? 0;
    }
    final size = _sizeCache[entity.path] ?? _nonMediaSizes[entity.path];
    return size != null && size >= 0 ? size : 0;
  }

  Future<void> _cacheCustomEntitySizes(List<FileSystemEntity> entities) async {
    final paths = <String>{};
    for (final entity in entities) {
      if (entity is File && !entity.path.startsWith('remote://')) {
        paths.add(entity.path);
      }
    }
    if (paths.isEmpty) return;
    final pathList = paths.toList();
    final sizes = await compute(_customFileSizesInIsolate, pathList);
    for (var i = 0; i < pathList.length; i++) {
      if (sizes[i] >= 0) _sizeCache[pathList[i]] = sizes[i];
    }
  }

  int _sumCachedEntitySize(List<FileSystemEntity> entities) {
    var total = 0;
    for (final entity in entities) {
      total += _cachedEntitySize(entity);
    }
    return total;
  }

  /// Recalculate the total size of each media category and write it to the cache. Only called when
  /// the scan is completed (saveCategoryCount batch writing point) to avoid double calculation.
  /// Category sizes have been accumulated during the isolate scan phase (_fsCategorySizes), The
  /// main thread only replenishes custom paths (usually a small amount) and no longer blocks
  /// hundreds of thousands of files lengthSync blocking UI.
  void _recalcCategorySizes() {
    // Initialized from isolate scan results (number of bytes accumulated in the file, no synchronized stat on the main thread).
    _categorySizeCache['Images'] =
        (_fsCategorySizes['Images'] ?? 0) + _sumCachedEntitySize(_customImages);
    _categorySizeCache['Videos'] =
        (_fsCategorySizes['Videos'] ?? 0) + _sumCachedEntitySize(_customVideos);
    _categorySizeCache['Screenshots'] =
        (_fsCategorySizes['Screenshots'] ?? 0) +
        _sumCachedEntitySize(_customScreenshots);

    // Audio: isolate base audio, custom audio uses SongModel.size (filled in from file.stat() by _scanCustomCategories, no lengthSync required).
    int audioSize = _fsCategorySizes['Audio'] ?? 0;
    for (final s in _audios) {
      if (s.id >= 900000) {
        try {
          audioSize += s.size;
        } catch (_) {}
      }
    }
    _categorySizeCache['Audio'] = audioSize;

    // Non-media size only reads MediaStore/isolate the number of cached bytes, the main thread is no longer synchronized stat
    // The entire merged list. The missing size cache will be filled in at the end of the custom path scan.
    _categorySizeCache['Documents'] = _sumCachedEntitySize(_documents);
    _categorySizeCache['Archives'] = _sumCachedEntitySize(_archives);
    _categorySizeCache['APKs'] = _sumCachedEntitySize(_apks);
    _categorySizeCache['Download'] = _sumCachedEntitySize(_downloads);
    // FileItemModel of the "Recent" category has its own size field (bytes).
    int recentSize = 0;
    for (final r in _recentFiles) {
      try {
        recentSize += r.size;
      } catch (_) {}
    }
    _categorySizeCache['Recent'] = recentSize;
    _categorySizeCache['Apps'] = 0;
    _categorySizeCache['Settings'] = 0;
    _categorySizeCache['Network'] = 0;
    _categorySizeCache['Vault'] = 0;
    // Cache to preferences and display back when scan is not completed.
    // Anti-writeback 0: When the media category list is not empty but is calculated as 0 this time (statistics are not ready/cache is damaged),
    // Use the actual size of the last persistence to avoid "disappearing after displaying" and polluting 0 to the persistence layer.
    final sizesToSave = <String, String>{};
    _categorySizeCache.forEach((k, v) {
      int value = v;
      if (value == 0 && _mediaListLen(k) > 0) {
        final prev = PreferencesService.getCategorySize(k);
        if (prev != null && prev > 0) value = prev;
      }
      sizesToSave[k] = value.toString();
    });
    PreferencesService.saveCategorySizes(sizesToSave);
  }

  /// Returns the current list length of the specified media category (used to determine whether
  /// "the list is not empty but has a size of 0" is an exception). Expand coverage of non-media
  /// categories (Documents/archives/APKs/Downloads), making _recalcCategorySizes prevent 0
  /// writeback also takes effect for these categories to avoid briefly displaying 0 at startup.
  int _mediaListLen(String category) {
    switch (category) {
      case 'Images':
        return images.length;
      case 'Videos':
        return videos.length;
      case 'Screenshots':
        return screenshots.length;
      // Same source as classified cards: when the number of items after filtering is 0 (for example, there are only 0-byte placeholder files left in the list),
      // You should take the "Keep the last size" branch instead of misjudging "the list is not empty but the size is 0" based on the original number.
      case 'Audio':
        return _displayCount('Audio');
      case 'Documents':
        return _displayCount('Documents');
      case 'Archives':
        return _displayCount('Archives');
      case 'APKs':
        return _displayCount('APKs');
      case 'Download':
        return _displayCount('Download');
      default:
        return 0;
    }
  }

  /// Get the total file size (bytes) of the specified category. Prioritize the use of scanned
  /// cache, Fall back to preferences when not ready, return 0 if there is no data.
  int getCategoryTotalSize(String category) {
    final live = _categorySizeCache[category];
    if (_isLoaded && live != null && live > 0) {
      return live;
    }
    // Fallback: When the cache is 0 (corrupted or statistics are not yet ready), the real size of the last persistence will be used first.
    // Eliminate the flickering of "start display size → return to zero after about 1 second → wait for reloading before restoring".
    final pref = PreferencesService.getCategorySize(category);
    if (pref != null && pref > 0) return pref;
    if (live != null) return live;
    return 0;
  }

  /// Metadata cache file location. Use ApplicationSupport (persistent directory) instead: The
  /// temporary directory will be cleared by the system when storage is tight. Once the cache is
  /// lost, it must be cleared every time it is started. Re-scan the entire disk - "It still takes
  /// some time to display some categories after opening the app"
  //One of the root causes of /. Fallback to old temporary directory location when reading to be compatible with upgrading users.
  Future<File> _metaCacheFile() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/media_meta_cache.json');
  }

  // ===================== Audio index disk cache (to prevent permanent disappearance) =====================
  // The system audio goes MediaStore (on_audio_query), and there is no disk cache. When provider due to
  // Memory pressure is rebuilt, or cold start MediaStore Transient busy causes querySongs When an empty list is returned occasionally,
  // _audios in the memory will be cleared and refreshing cannot save it (large storage users have reproduced the problem: after all categories are loaded
  // The audio count is reset to zero and refresh is invalid). Therefore, the successfully loaded audio serialization is placed on disk as "recheck failure/reconstruction"
  // Time-out recovery source - as long as it has been successfully loaded once, it will no longer disappear permanently.
  int _lastSavedAudioCount = -1;

  Future<File> _audioCacheFile() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/audio_index_cache.json');
  }

  /// Calculate the total number of bytes of the audio list (including audio restored from the
  /// cache), which is used to display the total size of the category page. Independent of the
  /// _loadAudios internal code, it facilitates multi-path reuse such as cache recovery and partial
  /// result retention.
  int _calcAudioSize(List<SongModel> songs) {
    int size = 0;
    for (final s in songs) {
      try {
        size += s.size;
      } catch (_) {}
    }
    return size;
  }

  Future<void> _saveAudioCache(List<SongModel> songs) async {
    if (songs.isEmpty || songs.length == _lastSavedAudioCount) return;
    // Sudden loss protection: When the current quantity is much smaller than the last successfully saved quantity (less than half), it is very likely that it is a partial
    // Result (fallback recursive scan directory is incomplete, or MediaStore transient busy returns only a few rows),
    // Skip the disk drop to prevent the intact large cache from being overwritten into a incomplete cache with "only the recorder left" - once the cache is
    // is contaminated, the cold start will restore partial results and superposition querySongs. When empty, the music will be cleared and
    // Refreshing cannot save it (recurrence on large storage and multi-file devices). In the scenario of real song deletion, only the cache is slightly outdated, and the cost is much smaller.
    // to pollution.
    if (_lastSavedAudioCount > 0 && songs.length * 2 < _lastSavedAudioCount) {
      debugPrint(
        '[Z3nF113] audio cache save skipped: ${songs.length} << '
        '$_lastSavedAudioCount (partial result suspected; preserving intact cache)',
      );
      return;
    }
    try {
      final file = await _audioCacheFile();
      final list = <Map<dynamic, dynamic>>[];
      for (final s in songs) {
        try {
          list.add(s.getMap);
        } catch (_) {}
      }
      if (list.isEmpty) return;
      // Atomic writing: first write the temporary file and then rename the replacement to avoid the large JSON of tens of thousands of songs during writing.
      // Truncated/damaged by a process killed by the system (background reloading of large storage devices takes a long time and is more likely to be killed)——
      // The damaged cache will cause jsonDecode errors to be thrown on the next startup, audio restoration will fail, and the superimposed media library will compete.
      // When querySongs also returns null, the final audio is cleared (recurring only for large storage multi-file devices).
      final tmp = File('${file.parent.path}/.audio_index_cache.tmp');
      await tmp.writeAsString(jsonEncode(list));
      await tmp.rename(file.path);
      _lastSavedAudioCount = songs.length;
      debugPrint('[Z3nF113] audio index cache saved: ${list.length}');
    } catch (e) {
      debugPrint('[Z3nF113] _saveAudioCache error: $e');
    }
  }

  /// Restore audio from disk cache (only called when _audios is empty in memory). Returns whether
  /// the recovery is successful. Decoding is completed in the isolated thread
  /// (_readAudioCacheIsolate) to avoid large JSON of tens of thousands of songs in the main thread
  /// OOM/stuck; returns false when the file is missing or damaged, leaving it to querySongs of
  /// subsequent _loadAudios to take care of it.
  Future<bool> _restoreAudioFromCache() async {
    if (_audios.isNotEmpty) return false;
    try {
      final file = await _audioCacheFile();
      if (!await file.exists()) return false;
      final decoded = await compute(_readAudioCacheIsolate, file.path);
      if (decoded == null) return false;
      final songs = <SongModel>[];
      for (final m in decoded) {
        try {
          songs.add(SongModel(Map<dynamic, dynamic>.from(m)));
        } catch (_) {}
      }
      if (songs.isNotEmpty) {
        // Cache recovery also needs to filter the deleted paths of this session, otherwise the newly deleted audio will be "resurrected" from the cache.
        _audios = _stripDeletedAudios(songs);
        _audioFolders = _groupAudiosByParentDir(audios);
        _fsCategorySizes['Audio'] = _calcAudioSize(_audios);
        // Aligned memory count: The "last saved number" of this session is the number of disk caches, so
        // _saveAudioCache's sudden drop protection takes effect across processes - after restoring the full volume, if a certain save
        // Attempts to write partial results that are much smaller than this will be intercepted without polluting the cache.
        _lastSavedAudioCount = songs.length;
        debugPrint(
          '[Z3nF113] audio index cache restored: ${songs.length}, '
          'size=${_fsCategorySizes['Audio']}',
        );
        return true;
      }
    } catch (e) {
      debugPrint('[Z3nF113] _restoreAudioFromCache error: $e');
    }
    return false;
  }

  // ===================== Pictures/Videos/Screenshots Disk Cache =====================
  // Pictures/videos were re-paged to pull the system media library from PhotoManager every time they were started, large storage
  // It takes ~1 minute to be ready for multi-file devices (tens of thousands of media). The list will be empty and the category count will be empty before loading is complete.
  // Displays the stale persistent value (audio is always 0, graphics is always thousands). Here are the successfully loaded pictures/videos/screenshots
  // The path (including mtime) is downloaded to the disk and restored from the cache upon startup - millisecond level rendering, accurate counting, and consistent with the audio
  // Cache decoupling: background refresh of videos and pictures no longer blocks/clears audio.
  Future<File> _mediaVisualCacheFile() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/media_visual_cache.json');
  }

  /// Save the latest picture/video/screenshot path (including mtime) to disk as the
  /// millisecond-level recovery source for the next startup. Skip writing when the third table is
  /// empty to avoid overwriting the last intact data with an empty cache.
  Future<void> _saveVisualCache(
    List<FileSystemEntity> imgs,
    List<FileSystemEntity> vids,
    List<FileSystemEntity> shots,
  ) async {
    if (imgs.isEmpty && vids.isEmpty && shots.isEmpty) return;
    try {
      final file = await _mediaVisualCacheFile();
      final toEntry = (FileSystemEntity e) => <String, dynamic>{
        'p': e.path,
        'm': _mtimeCache[e.path]?.millisecondsSinceEpoch ?? 0,
      };
      final map = <String, dynamic>{
        'images': imgs.map(toEntry).toList(),
        'videos': vids.map(toEntry).toList(),
        'screenshots': shots.map(toEntry).toList(),
      };
      // jsonEncode can reach MB under massive media (hundreds of thousands of paths), and is moved to independent isolate encoding.
      // The main thread only does file writing (IO asynchronous) to avoid blocking keyboard/input (consistent with _saveCache).
      final json = await compute(jsonEncode, map);
      await file.writeAsString(json, flush: true);
      debugPrint(
        '[Z3nF113] visual media cache saved: '
        'img=${imgs.length} vid=${vids.length} shot=${shots.length}',
      );
    } catch (e) {
      debugPrint('[Z3nF113] _saveVisualCache error: $e');
    }
  }

  /// Read and parse the visual cache file in a separate isolate, returning a **compact** structure.
  ///
  /// ## Why isolation is necessary
  ///
  /// Visual Cache `media_visual_cache.json` Up to tens MB on large storage (one per piece of media
  /// object). The old implementation was on **main isolate** `jsonDecode(await
  /// file.readAsString())` —— Pure CPU parses dozens of MB’s JSON and will freeze UI isolate **for
  /// 1~3 seconds** (The real machine log has been measured once `[stall] UI thread stall 2588ms`).
  ///
  /// UI Once the isolate is frozen, the pointer events are queued in the queue. ⇒ What the user
  /// sees is "No response when clicking the button. Click again to take effect"; **Soft keyboard is
  /// even worse** - it is an independent process and has been used with InputConnection Application
  /// communication, when the main thread is occupied, even the key press will be delayed until the
  /// second time to take effect.
  ///
  /// ## Why only send **path** to isolate?
  ///
  /// If JSON text is passed to `compute`, the large string will be **deeply copied into two
  /// copies** (sender + receiver), Peak memory is higher. So let isolate **read the file** by
  /// itself, and only take one path string across boundaries.
  ///
  /// ## Why is the return value "parallel array"?
  ///
  /// returns `{key: [List<String> paths, List<int> mtimes]}` instead of the original hundreds of
  /// thousands A deep copy of Map - Map is the bulk of the cross-isolate transfer, and the two
  /// compact arrays are much smaller.
  static Map<String, List<Object>> _readVisualCacheInIsolate(String path) {
    final out = <String, List<Object>>{};
    try {
      final raw = File(path).readAsStringSync();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return out;
      for (final key in const ['images', 'videos', 'screenshots']) {
        final list = decoded[key];
        if (list is! List) continue;
        final paths = <String>[];
        final mtimes = <int>[];
        for (final m in list) {
          try {
            final map = m as Map;
            final p = map['p'] as String?;
            if (p == null || p.isEmpty) continue;
            paths.add(p);
            mtimes.add((map['m'] as int?) ?? 0);
          } catch (_) {}
        }
        if (paths.isNotEmpty) out[key] = <Object>[paths, mtimes];
      }
    } catch (_) {
      // The cache is damaged/the file does not exist: treat it as if there is no cache, and let the upper layer perform a full scan.
    }
    return out;
  }

  /// Restore images/videos/screenshots from disk cache (only if the corresponding memory list is
  /// empty) and seed the mtime cache for sorting zero stat. Returns whether any list has been
  /// restored.
  Future<bool> _restoreVisualCache() async {
    bool restored = false;
    try {
      final file = await _mediaVisualCacheFile();
      if (!await file.exists()) return false;
      // ⚠️ The main isolate does not touch this section JSON (see the comments of [_readVisualCacheInIsolate]):
      // Here only the path is sent to the isolate, and the parsing and disk reading are completed in the background.
      final cachePath = file.path;
      final data = await compute(_readVisualCacheInIsolate, cachePath);

      void restore(String key, void Function(List<FileSystemEntity>) assign) {
        final entry = data[key];
        if (entry == null || entry.length < 2) return;
        final paths = entry[0];
        final mtimes = entry[1];
        if (paths is! List || mtimes is! List) return;
        final list = <FileSystemEntity>[];
        for (var i = 0; i < paths.length; i++) {
          final path = paths[i];
          if (path is! String || path.isEmpty) continue;
          list.add(File(path));
          final ms = (i < mtimes.length ? mtimes[i] : 0);
          if (ms is int && ms > 0) {
            _mtimeCache[path] = DateTime.fromMillisecondsSinceEpoch(ms);
          }
        }
        if (list.isNotEmpty) {
          assign(list);
          restored = true;
        }
      }

      if (_images.isEmpty) {
        restore('images', (l) => _images = l);
      }
      if (_videos.isEmpty) {
        restore('videos', (l) => _videos = l);
      }
      if (_screenshots.isEmpty) {
        restore('screenshots', (l) => _screenshots = l);
      }
      if (restored) {
        debugPrint(
          '[Z3nF113] visual media cache restored: '
          'img=${_images.length} vid=${_videos.length} shot=${_screenshots.length}',
        );
      }
    } catch (e) {
      debugPrint('[Z3nF113] _restoreVisualCache error: $e');
    }
    return restored;
  }

  // ===================== Video thumbnail sharing query + concurrency limit =====================
  // Each video tile is originally PhotoManager.getAssetListRange(0,1000) and then matched asset by asset.
  // With large storage (tens of thousands of videos), tens of thousands of concurrent native media queries fill up the device thread, resulting in input events.
  // Being discarded, the playback startup is stuck, and the entire screen is stuck (user feedback "You must wait until the thumbnail is loaded before opening/playing the video").
  // Change to: Video AssetEntity is fetched globally only once (pagination covers all, including videos over 1000) and shared.
  // The tiles are directly hit according to the path; the native thumbnail is decoded and then limited by the concurrent semaphore to avoid storms.
  static Map<String, AssetEntity>? _videoAssetByPathCache;
  static bool _videoAssetCacheLoading = false;

  /// Globally fetch video AssetEntity only once and create a shared index based on "File system
  /// path (lowercase)". If the match is successful, the corresponding value AssetEntity (used for
  /// thumbnails) will be returned. If the match is not successful, null will be returned (using
  /// native generation).
  static Future<AssetEntity?> getVideoAssetByPath(String path) async {
    final lower = path.toLowerCase();
    if (_videoAssetByPathCache != null) return _videoAssetByPathCache![lower];
    if (_videoAssetCacheLoading) {
      // During the first cache build, wait for it to be ready before hitting (avoiding repeated pulling tens of thousands of times)
      for (var i = 0; i < 60; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (_videoAssetByPathCache != null)
          return _videoAssetByPathCache![lower];
      }
      return _videoAssetByPathCache?[lower];
    }
    _videoAssetCacheLoading = true;
    try {
      final map = <String, AssetEntity>{};
      for (var start = 0; ; start += 500) {
        final batch = await PhotoManager.getAssetListRange(
          start: start,
          end: start + 500,
          type: RequestType.video,
        );
        for (final a in batch) {
          // Constructed with the same path as the media list (relativePath + DISPLAY_NAME),
          // Avoid adjusting the native overhead of originFile on an asset-by-asset basis, and accurately match the tile path.
          final f = _assetToFile(a);
          if (f != null) map[f.path.toLowerCase()] = a;
        }
        if (batch.length < 500) break;
      }
      _videoAssetByPathCache = map;
      debugPrint('[Z3nF113] video asset map built: ${map.length}');
      return map[lower];
    } catch (e) {
      debugPrint('[Z3nF113] getVideoAssetByPath error: $e');
      return null;
    } finally {
      _videoAssetCacheLoading = false;
    }
  }

  /// Thumbnail native decoding concurrency upper limit: to prevent tens of thousands of videos from
  /// initiating native decoding at the same time and filling up the device thread. Discards input
  /// events and stalls playback startup.
  static const int _kMaxThumbConcurrency = 6;
  static int _thumbRunning = 0;
  static final List<Completer<void>> _thumbWaiters = [];

  static Future<T> runBoundedThumb<T>(Future<T> Function() task) async {
    while (_thumbRunning >= _kMaxThumbConcurrency) {
      final c = Completer<void>();
      _thumbWaiters.add(c);
      await c.future;
    }
    _thumbRunning++;
    try {
      return await task();
    } finally {
      _thumbRunning--;
      if (_thumbWaiters.isNotEmpty) {
        _thumbWaiters.removeAt(0).complete();
      }
    }
  }

  Future<void> _loadFromDiskCache() async {
    try {
      var cacheFile = await _metaCacheFile();
      if (!await cacheFile.exists()) {
        // Compatible with older versions: the pre-migration cache is located in the temporary directory
        final legacy = File(
          '${(await getTemporaryDirectory()).path}/media_meta_cache.json',
        );
        if (await legacy.exists()) cacheFile = legacy;
      }
      if (await cacheFile.exists()) {
        final jsonStr = await cacheFile.readAsString();
        // decode + file-by-file exists all done in isolate: large storage device cache entries are reachable
        // Tens of thousands, the main isolate awaits exists() one by one, which will flood the event loop with IO callbacks.
        // It manifests as continuous lag after startup (keyboard/swipe frame drop) - one of the root causes of lag reported by Redmi K60Pro.
        // Media (pictures/videos/clips/audio) is no longer restored from cache: system-level indexing is millisecond and authoritative.
        final r = await compute(_restoreCacheInIsolate, jsonStr);

        if (_documents.isEmpty && r.documents.isNotEmpty) {
          _documents = r.documents.map((e) => File(e)).toList();
        }
        if (_archives.isEmpty && r.archives.isNotEmpty) {
          _archives = r.archives.map((e) => File(e)).toList();
        }
        if (_downloads.isEmpty && r.downloads.isNotEmpty) {
          _downloads = r.downloads.map((e) => File(e)).toList();
        }
        if (_apks.isEmpty && r.apks.isNotEmpty) {
          _apks = r.apks.map((e) => File(e)).toList();
        }
        if (_recentFiles.isEmpty && r.recentFiles.isNotEmpty) {
          _recentFiles = r.recentFiles.map((entry) {
            final path = entry['path'] as String;
            return FileItemModel(
              entity: File(path),
              name: p.basename(path),
              path: path,
              isDirectory: false,
              size: (entry['size'] as num?)?.toInt() ?? 0,
              modified: DateTime.fromMillisecondsSinceEpoch(
                (entry['modified'] as num?)?.toInt() ?? 0,
              ),
            );
          }).toList();
        }
        // Restore category size and media quantity records (for _computeMediaCategorySizes to determine
        // If the quantity remains unchanged, it will be used directly to avoid starting the full stat every time)
        _fsCategorySizes.addAll(r.categorySizes);
        _lastMediaCounts = Map<String, int>.from(r.mediaCounts);
        // Recovery directory delta cache (non-media scans skip mtime unchanged directories)
        final dc = r.dirCache;
        if (dc != null) {
          _dirCache = Map<String, Map<String, dynamic>>.from(dc);
        }
        // Restore the last actively refreshed supplementary media (to be merged after the system index is loaded, see loadMedia)
        if (r.supplementaryMedia != null) {
          _supplementaryMedia = r.supplementaryMedia;
        }
        _rebuildFolderGroups();
      }
    } catch (_) {}
  }

  /// Non-media classification "main path": direct query system MediaStore.Files (full file index
  /// table) Fills Documents/Archives/APKs/Downloads instead of starting a recursive scan.
  ///
  /// Refer to mainstream file managers: its classification is by ProtocolTypeMediaStore protocol
  /// Query via MediaStore.Files and press media_type, so there will be no lag on devices with large
  /// storage and multiple files. Classification is always complete. Z3nF113 Previously used dart:io
  /// full recursion (_runFileSystemScanInIsolate), With hundreds of thousands of files, it will
  /// cause I/O saturation, machine lag, and incomplete category loading.
  ///
  /// Implementation: native MethodChannel `com.n1g31.z3nf113/media_store` tuned ContentResolver
  /// Query the external volume Files table, retrieve by extension (document/archive/APK) and path
  /// keyword (download) path/size/modified, the system has pre-built index → ​​instantaneous,
  /// exhaustive and complete.
  ///
  /// Return true to indicate successful data retrieval; return false (channel unavailable/no
  /// data/exception) to the caller Should fall back to recursive scanning
  /// (_runFileSystemScanInIsolate).
  ///
  /// [unionWithExisting]: Non-mandatory (startup/lazy loading) scene and memory existing list (disk
  /// cache restored old entries) union by path - the default path file discovered by the user's
  /// last active refresh (MediaStore not included) will not be lost after restarting; actively
  /// refresh and pass false to maintain replacement semantics. Clear ghost entries of deleted files
  /// by full recursive scan.
  Future<bool> _loadNonMediaViaMediaStore({
    bool unionWithExisting = false,
  }) async {
    try {
      const channel = MethodChannel('com.n1g31.z3nf113/media_store');
      // Clear the last (or before refresh) index metadata cache to avoid misreading caused by stale path residues.
      // Union mode retains old cache copies: old entries retained by the union (disk cache recovery, non-current
      // The size/date of the query coverage) is backfilled from, and the total size of the category is also taken into account.
      final oldDates = unionWithExisting
          ? Map<String, int>.from(_nonMediaDates)
          : null;
      final oldSizes = unionWithExisting
          ? Map<String, int>.from(_nonMediaSizes)
          : null;
      _nonMediaDates.clear();
      _nonMediaSizes.clear();

      // 1) Document/archive: One-time query by extension (take the union to avoid multiple round trips).
      // Note: APK does not pass the query of MediaStore (the system does not index APK), and APK is scanned by onlyApk.
      final unionExts = <String>{
        ..._docExtensions,
        ..._archiveExtensions,
      }.toList();
      final files = await channel.invokeListMethod<Map<dynamic, dynamic>>(
        'queryFiles',
        <String, dynamic>{'extensions': unionExts, 'pathContains': null},
      );
      if (files == null) return false;

      final docs = <FileSystemEntity>[];
      final arch = <FileSystemEntity>[];
      var docSize = 0;
      var archSize = 0;
      for (final m in files) {
        final path = m["path"] as String?;
        if (path == null) continue;
        final size = (m["size"] as int? ?? 0);
        final modified = (m["modified"] as int? ?? 0);
        final ext = FileUtils.effectiveExtensionWithDot(path);
        final f = File(path);
        _nonMediaDates[path] = modified;
        _nonMediaSizes[path] = size;
        if (_docExtensions.contains(ext)) {
          docs.add(f);
          docSize += size;
        } else if (_archiveExtensions.contains(ext)) {
          arch.add(f);
          archSize += size;
        }
      }
      if (docs.isEmpty && arch.isEmpty) return false;

      // The union of non-mandatory scenarios and the existing list in memory by path: retains what the user discovered during the last active refresh
      // The default path file (MediaStore is not included) will not be lost after restarting; it will be directly replaced by active refresh.
      // Clear ghost entries of deleted files by a full recursive scan.
      List<FileSystemEntity> mergeWithExisting(
        List<FileSystemEntity> existing,
        List<FileSystemEntity> queried,
        int queriedSize,
        String sizeKey,
      ) {
        if (!unionWithExisting) {
          _fsCategorySizes[sizeKey] = queriedSize;
          return queried;
        }
        final seen = {for (final f in queried) f.path};
        var size = queriedSize;
        final kept = <FileSystemEntity>[];
        for (final f in existing) {
          if (seen.contains(f.path)) continue;
          kept.add(f);
          final s = oldSizes?[f.path];
          if (s != null) {
            _nonMediaSizes[f.path] = s;
            size += s;
          }
          final d = oldDates?[f.path];
          if (d != null) _nonMediaDates[f.path] = d;
        }
        _fsCategorySizes[sizeKey] = size;
        return [...queried, ...kept];
      }

      _documents = mergeWithExisting(_documents, docs, docSize, "Documents");
      _archives = mergeWithExisting(_archives, arch, archSize, "Archives");

      // 2) Download: The path contains /download/ (covering Download/Downloads and OEM variants).
      final dl = await channel.invokeListMethod<Map<dynamic, dynamic>>(
        'queryFiles',
        <String, dynamic>{
          'extensions': <String>[],
          'pathContains': '/download/',
        },
      );
      final downloads = <FileSystemEntity>[];
      var dlSize = 0;
      for (final m in (dl ?? const <Map<dynamic, dynamic>>[])) {
        final path = m['path'] as String?;
        if (path == null) continue;
        final size = (m['size'] as int? ?? 0);
        final modified = (m['modified'] as int? ?? 0);
        downloads.add(File(path));
        _nonMediaDates[path] = modified;
        _nonMediaSizes[path] = size;
        dlSize += size;
      }
      _downloads = mergeWithExisting(_downloads, downloads, dlSize, 'Download');

      debugPrint(
        '[Z3nF113] MediaStore non-media query done: '
        'docs=${_documents.length} arch=${_archives.length} dl=${_downloads.length} apk=${_apks.length} '
        'dateCache=${_nonMediaDates.length} sizeCache=${_nonMediaSizes.length}',
      );
      return true;
    } on PlatformException catch (e) {
      debugPrint(
        '[Z3nF113] MediaStore non-media query PlatformException, fallback: $e',
      );
      return false;
    } catch (e) {
      debugPrint('[Z3nF113] MediaStore non-media query failed, fallback: $e');
      return false;
    }
  }

  /// Execute isolate recursive scanning of non-media categories (documents/archives/downloads/APKs)
  /// in the background. Non-blocking loadMedia Fast path (media has been provided by the system
  /// index, _isLoaded has been set to true); After completion, merge the custom categories, sort
  /// and update the list and home page count twice notifyListeners. [force]: Forced rescan (upper
  /// right corner refresh/dashboard pull-down refresh), use this scan directly Result replaces the
  /// old list (bypassing the union trap and clearing out ghost entries for deleted files).
  Future<void> _scanNonMediaInBackground({
    bool force = false,
    bool includeMedia = false,
  }) async {
    if (_nonMediaScanRunning) return;
    if (_nonMediaScanDone && !force) return;
    _nonMediaScanRunning = true;
    if (force) _nonMediaScanDone = false;
    // Unconditional notification: the prompt bar at the bottom of the category page appears reliably (whether triggered by lazy loading or forced refresh)
    notifyListeners();
    try {
      // Main path: direct query system MediaStore.Files index populate non-media classification (based on its
      // ProtocolTypeMediaStore Agreement). The system has pre-built index → ​​instantaneous, exhaustive and complete,
      // Completely eliminate the I/O saturation and incomplete category loading of dart:io’s full recursion under hundreds of thousands of files.
      // Only fall back to recursive scanning when MediaStore is unavailable/no data (equivalent to a safe bet in a non-stuck scenario).
      final viaMediaStore = await _loadNonMediaViaMediaStore(
        unionWithExisting: !force,
      );
      if (force) {
        // User active refresh (refresh button in the upper right corner/dashboard drop-down): do a full scan of the default path
        // Recursive scan (media + non-media), merge with MediaStore/system index results according to path -
        // Default path files that are not included or incompletely included in the system index can also be refreshed (previously the refresh only relied on
        // Index, when the index is abnormal, there is only the root cause of the custom path file); the custom path is subsequently
        // _scanCustomCategories unified merge.
        await _runFileSystemScanInIsolate(
          force: force,
          includeMedia: true,
          unionNonMedia: viaMediaStore,
        ).catchError((Object e) {
          debugPrint(
            '[Z3nF113] force full recursive scan failed, fallback: $e',
          );
          return _loadMediaFromFileSystem();
        });
        // Refresh discovered media into visual/audio index cache: millisecond recovery on next boot
        // The window directly displays the complete list (including default path files not included in the system index).
        await _saveVisualCache(_images, _videos, _screenshots);
        await _saveAudioCache(_audios);
      } else if (!viaMediaStore) {
        await _runFileSystemScanInIsolate(
          force: force,
          includeMedia: includeMedia,
        ).catchError((Object e) {
          debugPrint(
            '[Z3nF113] background non-media scan failed, fallback: $e',
          );
          return _loadMediaFromFileSystem();
        });
      } else {
        // MediaStore Not indexed APK, APK Walk alone onlyApk Re-sweep; includeMedia
        // Merge merges the audio/images discovered by the file system (music not included in the system index under the default path).
        await _runFileSystemScanInIsolate(
          force: force,
          onlyApk: true,
          includeMedia: includeMedia,
        ).catchError((Object e) {
          debugPrint('[Z3nF113] onlyApk supplementary scan failed: $e');
        });
      }
      await _refreshCustomCategoriesAndDerived();

      _saveNonMediaCategoryCounts();

      _nonMediaScanDone = true;
      notifyListeners();
      // Wait for the first load to be completed before placing the order: when entering the category page very quickly, the scan may precede loadMedia
      // After the cache recovery is completed, the !_isLoaded guard of _saveCache will block the scan results.
      // and dirCache are lost (you will have to rescan the entire data next time you start it).
      for (var i = 0; i < 100 && !_isLoaded; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      await _saveCache();
      // After starting a (non-forced) scan and merging the audio/images discovered by the file system, the complete results
      // Drop to disk: The next startup will restore the complete list of "system index + file system supplement" from the cache.
      // Completely eliminate "After a while, only the recorder will be left, and refreshing will not save it." _saveVisualCache with videos/pictures
      // Consistent; audio was previously only available when querySongs was fully available, and some devices querySongs were incomplete for a long time.
      // The cache was always just a recorder - now it's filled in and persisted by reliable file system enumeration.
      if (includeMedia) {
        await _saveVisualCache(_images, _videos, _screenshots);
        await _saveAudioCache(_audios);
      }
    } catch (e) {
      debugPrint('[Z3nF113] _scanNonMediaInBackground error: $e');
      _nonMediaScanDone = true; // Even if it fails, it will be set to completion to avoid forever shimmering the category page.
      notifyListeners();
    } finally {
      _nonMediaScanRunning = false;
    }
  }

  Future<void> _saveCache() async {
    // Disposal is prohibited before the first load is completed: the list may still be empty/half-restored at this time.
    // Saving will overwrite the last complete persistent cache to empty (immediate changes triggered by various user operations)
    // Save is also protected by this).
    if (!_isLoaded) return;
    // "Non-empty→Empty" protection: Non-media scanning has been completed, but the four categories of document/archive/download/APK
    // When all are empty, it means that this scan is likely to encounter a transient storage abnormality (rather than actual deletion by the user).
    // At this time, it is prohibited to overwrite the intact cache on disk with an empty list to avoid "non-media category after restart".
    // All disappear inexplicably, and I have to wait for a rescan every time.”
    if (_nonMediaScanDone &&
        _documents.isEmpty &&
        _archives.isEmpty &&
        _downloads.isEmpty &&
        _apks.isEmpty) {
      return;
    }
    try {
      final cacheFile = await _metaCacheFile();
      final map = {
        'categoryOrder': _categoryOrder,
        'activeCategories': _activeCategories,
        'documents': _documents.map((e) => e.path).toList(),
        'archives': _archives.map((e) => e.path).toList(),
        'downloads': _downloads.map((e) => e.path).toList(),
        'apks': _apks.map((e) => e.path).toList(),
        'recentFiles': _recentFiles
            .take(30)
            .map(
              (e) => {
                'path': e.path,
                'size': e.size,
                'modified': e.modified.millisecondsSinceEpoch,
              },
            )
            .toList(),
        // Category size and media quantity: Direct recovery will be performed at next startup. Full stat will not be performed if the media quantity remains unchanged.
        'fsCategorySizes': _fsCategorySizes,
        'mediaCounts': {
          'Images': _images.length,
          'Videos': _videos.length,
          'Screenshots': _screenshots.length,
        },
        // Directory incremental caching: non-media scanning skips mtime unchanged directories (second startup completes in milliseconds)
        'dirCache': _dirCache,
        // The "not included in the index" supplementary media discovered during the last active refresh (only the difference set, see field notes):
        // The system index does not include these default path files and will be restored after restarting to prevent the loss of refresh results.
        if (_supplementaryMedia != null)
          'supplementaryMedia': _supplementaryMedia,
        // Note: Media (pictures/videos/intersections/audio) paths are no longer cached - system-level indexing is provided at the millisecond level.
        // And the serialization/restoration of tens of thousands of paths itself is the source of startup lag.
      };
      // Move CPU dense jsonEncode to independent isolate: Serialization of massive media (hundreds of thousands of files)
      // The number can be reached MB. If the main thread directly encodes, it will be blocked for several seconds and cause keyboard/input lag. compute returns
      // After the string, only file writing is done (IO asynchronous, not occupying the main thread).
      final json = await compute(jsonEncode, map);
      await cacheFile.writeAsString(json, flush: true);
      // Clean old temporary directory cache (replaced by ApplicationSupport)
      try {
        final legacy = File(
          '${(await getTemporaryDirectory()).path}/media_meta_cache.json',
        );
        if (await legacy.exists()) await legacy.delete();
      } catch (_) {}
    } catch (_) {}
  }

  /// Non-media category lazy loading entrance: when entering the corresponding category page
  /// (Document/archive/Download/APK) Called by UI. Start/onResume no longer automatically scans the
  /// default directory to avoid full background traversal Occupies system resources (competing with
  /// system media scanning I/O causing the entire machine to freeze). No operation when scanned or
  /// scanning; content loaded during scanning can operate normally.
  void ensureNonMediaScanned() {
    if (_nonMediaScanDone || _nonMediaScanRunning) return;
    unawaited(_scanNonMediaInBackground());
  }

  /// Forced rescan of non-media categories (called for refresh entry to clear ghost entries).
  void forceRefreshNonMedia() {
    if (_nonMediaScanRunning) return;
    unawaited(_scanNonMediaInBackground(force: true));
  }

  Future<void> refreshMediaBackground() async {
    try {
      bool rawManageGranted = false;
      try {
        rawManageGranted = await Permission.manageExternalStorage.isGranted;
      } catch (_) {}
      // Media (pictures/videos/audio) go to PhotoManager independent permissions, refresh does not depend on dart:io accessibility;
      // The _storageAccessible flag is only updated here for non-media scanning reference, and is not returned as a whole.
      _storageAccessible = await SlowOp.run('refresh.storageProbe', _verifyStorageAccess);
      debugPrint(
        '[Z3nF113] refreshMediaBackground storageAccessible=$_storageAccessible '
        '(manageExternalStorage.isGranted=$rawManageGranted)',
      );

      // Anti-concurrency: If there is already a scan running, skip it directly to avoid stacking multiple full scans and overwhelming the main thread.
      if (_isLoading) return;
      // Key guard: prohibit background refresh before the first load (including disk cache recovery) is completed——
      // The cold start resumed event will arrive before the cache recovery of loadMedia. At this time, the refresh will
      // Empty list + empty dirCache is written to the persistent cache, overwriting the last complete cache.
      // The performance is "after restarting the application, categories such as documents/archives/APKs disappear inexplicably, and I have to wait for a rescan every time."
      if (!_isLoaded) return;
      // Throttle: Skip when the interval between the last refresh is less than 30s to avoid frequent triggering of onResume
      // Repeated full scans cause UI to freeze (one of the root causes of "the app freezes after opening it for a few seconds").
      final now = DateTime.now();
      if (_lastBackgroundRefresh != null &&
          now.difference(_lastBackgroundRefresh!) <
              const Duration(seconds: 30)) {
        return;
      }
      _lastBackgroundRefresh = now;

      // Consistent with loadMedia: load the audio exclusively first (querySongs gets the full amount to avoid conflicts with PhotoManager
      // fetchAll Concurrent grab MediaStore causes querySongs to return empty, and the audio is cleared when the overlay cache is missing),
      // Then load the video image. Windows None on the desktop. MediaStore, skip (data source is file system scan).
      //
      // ⚠️ Follow every step [SlowOp]: This step chain is the number one suspect of "stuck when returning to the front desk".
      // The frame log can only show that "the main thread was blocked for 1.7 seconds" and cannot tell which step it is.
      // The slow step will print `[slow operation] resume refresh.xxx NNNms`, and the next log will be named directly.
      if (!Platform.isWindows) {
        await SlowOp.run('refresh.loadAudio', () => _loadAudios(deferRetries: true));
        await SlowOp.run('refresh.loadImagesAndVideos', _loadImagesAndVideos);
        // After returning to the foreground index and replacing the entire table, merge the supplementary media that was last actively refreshed for persistence.
        // (Subsequently pruneDeletedMedia cropped by existence, incidentally clearing out the deleted ghosts in the supplement).
        await SlowOp.run('refresh.mergeSupplementaryMedia', _mergeSupplementaryMedia);
      }
      await SlowOp.run('refresh.computeCategorySizes', _computeMediaCategorySizes);
      // When returning to the foreground, clean up the blank icon entries remaining after deleting his application/browsing page (based on existence cropping).
      await SlowOp.run('refresh.pruneGhostEntries', pruneDeletedMedia);
      await SlowOp.run('refresh.scanCustomCategories', _refreshCustomCategoriesAndDerived);
      // ⚠️⚠️ **There was originally a "full traverse" here** (removed on 2026-11-27) ⚠️⚠️
      //
      // Original implementation: `await _scanRecentFiles();`
      // It will traverse **every first-level subdirectory** of `/storage/emulated/0` and expand one level further down.
      // Then do a stat for each file. Real machine log actual measurement (Huawei Enjoy e20):
      //   `[tap] dropped frame 1724ms (build 0ms, raster 6ms, vsync wait 1717ms, ...)`
      // That is, after returning to the front desk, the UI thread is occupied for a full 1.7 seconds** - during this time, the Android main thread
      // Do not dispatch MotionEvent, do not process IME button ⇒ The user clicks any button/input box twice.
      //
      // Why it's not needed here:
      // * `_recentFiles` **only consumed by yourself** in provider (category page subscript count +
      //   Category size + 30 listings); the real "recent" page
      //   (`all_recent_files_screen.dart`) **has its own independent set of scanning implementation**,
      //   Scan it by yourself when opening it, without relying on the provider.
      // * The purpose of returning to the front desk is to "retrieve the files that were changed in the background".
      //   And this is exactly what the system index (MediaStore) is responsible for, already provided by the above
      //   `_loadImagesAndVideos` / `_loadAudios` Complete.
      // ⇒ Full disk traversal is removed from the recovery path: the index count inherits the value in the disk cache
      //   (Consistent with the behavior between refreshes), the "Recent" page will still scan by itself when it is opened.
      await SlowOp.run('refresh.saveCache', _saveCache);
      // Non-media categories are no longer automatically scanned with onResume (lazy loading: triggered only when entering the category page)

      PreferencesService.saveCategoryCount('Images', images.length);
      PreferencesService.saveCategoryCount('Videos', videos.length);
      PreferencesService.saveCategoryCount('Audio', audios.length);
      _saveNonMediaCategoryCounts();
      PreferencesService.saveCategoryCount('Screenshots', screenshots.length);

      notifyListeners();
    } catch (e) {
      debugPrint('refreshMediaBackground error: $e');
    }
  }

  /// Complete the main storage recursive scan in an independent isolate to avoid the main thread
  /// being occupied by millions of file enumerations. Pictures/Videos/Screenshots/Audio has been
  /// changed back to the system-level index (PhotoManager/on_audio_query, Consistent with NFile
  /// 1.1.22 - Recursive scanning of media can cause I/O saturation, Competing for storage with
  /// system media scanning causes the whole device to freeze, feedback from Redmi K60Pro), isolate
  /// only scans categories that are not indexed by the system:
  /// Documentation/Archives/Downloads/APKs. [includeMedia]: Collect media categories
  /// (pictures/videos/intersections/audio) at the same time for users to actively refresh Full
  /// recursive scan is used - the scan results are merged with the system index/existing list
  /// according to the path, Default path files that are not included or incompletely included in
  /// the system index can also be flushed out. [unionNonMedia]: Non-media results and existing list
  /// (MediaStore New results just populated) Takes a union instead of a replacement, keeping only
  /// the deep files visible beyond the recursion depth.
  Future<void> _runFileSystemScanInIsolate({
    bool force = false,
    bool onlyApk = false,
    bool includeMedia = false,
    bool unionNonMedia = false,
  }) async {
    final searchDirs = await _getUserSearchDirs();
    debugPrint(
      '[Z3nF113] non-media scan start: rootDirs=$searchDirs '
      'storageAccessible=$_storageAccessible',
    );
    if (searchDirs.isEmpty) return;
    // dart:io storage access detection failed (MIUI/Pengpai false positive manageExternalStorage, or storage transient
    // When the first column times out due to busyness), the entire scan will no longer be skipped directly - otherwise it will appear as "the category cannot be loaded completely".
    // /blank". Still try to scan recursively: if the directory is really unreadable, list() in isolate will throw an exception and be handled by catch
    // Following the cache, mergeGuarded will retain the old list, and empty results will not clear the displayed content. Available later
    // MediaStore Cover up to completely eliminate dart:io inaccessible scenarios.
    if (!_storageAccessible) {
      debugPrint(
        '[Z3nF113] Note: dart:io storage access probe failed; still attempting recursive scan'
        ' (unreadable directories will use the cache; empty results keep the previous list)',
      );
    }
    // Put the "Media Category Noise Filter" switch prefetch into the isolate parameter (isolate static method is not available
    // Adjust PreferencesService), the main thread reads it once and then transparently transmits it. Press the switch in isolate to decide whether
    // Trigger _kMin* threshold. After the user closes a category, the category is no longer filtered by size and all original
    // File - Same semantics as the switch in "Custom Shortcut Page".
    final noiseFilter = _MediaNoiseFilter(
      images: PreferencesService.getMediaNoiseFilter('Images'),
      videos: PreferencesService.getMediaNoiseFilter('Videos'),
      screenshots: PreferencesService.getMediaNoiseFilter('Screenshots'),
      documents: PreferencesService.getMediaNoiseFilter('Documents'),
      archives: PreferencesService.getMediaNoiseFilter('Archives'),
      downloads: PreferencesService.getMediaNoiseFilter('Download'),
      apks: PreferencesService.getMediaNoiseFilter('APKs'),
    );
    final params = _FSScanParams(
      roots: searchDirs,
      imageExtensions: _imageExtensions,
      videoExtensions: _videoExtensions,
      audioExtensions: _audioExtensions,
      docExtensions: _docExtensions,
      archiveExtensions: _archiveExtensions,
      apkExtensions: _apkExtensions,
      downloadDirs: Platform.isWindows
          ? <String>[
              if (Platform.environment['USERPROFILE'] case final home?
                  when home.isNotEmpty)
                '$home\\Downloads',
            ]
          : ['/storage/emulated/0/Download', '/storage/emulated/0/Downloads'],
      skipMediaCategories: !onlyApk && !includeMedia,
      onlyApk: onlyApk,
      dirCache: _dirCache,
      noiseFilter: noiseFilter,
      excludedFolders: _excludedFolders,
    );
    final result = await compute(_scanMediaFileSystemIsolate, params);
    // Preserve media sizes before whole map replacement (indexed by system path _computeMediaCategorySizes/_loadAudios
    // Maintenance, covering the entire list is more complete; when includeMedia, although isolate also contains media keys, it only counts statistics
    // Recursively scan the subset covered and filtered by noise).
    final newSizes = Map<String, int>.from(result.categorySizes);
    for (final k in const ['Images', 'Videos', 'Screenshots', 'Audio']) {
      final v = _fsCategorySizes[k];
      if (v != null) newSizes[k] = v;
    }
    _fsCategorySizes = newSizes;
    // Update directory cache (used as a fallback when enumeration fails, no longer skip enumeration with mtime)
    _dirCache = result.dirCache;
    // Merge protection: isolate scan may return few/empty results due to temporary storage exception, direct overwriting will
    // Make the displayed entries "all disappear inexplicably".
    // - The new result is empty: it is most likely a transient abnormality in storage, and the old list is retained (never cleared by an empty scan);
    //   At the same time, the non-empty protection of _saveCache will intercept empty results from being written to the disk to prevent the disk cache from being overwritten empty.
    // - union mode (MediaStore has just been filled with new results): instead of taking the union (removing duplicates by path),
    //   Only index visible deep files beyond the recursion depth.
    // - The new results are less than half of the old list and there is no forced refresh: merge the results, keep the old entries, and correct them in the next scan.
    // - Force refresh and scan health: direct replacement, clear ghost entries of deleted files.
    List<FileSystemEntity> mergeGuarded(
      List<FileSystemEntity> oldFiles,
      List<String> newPaths, {
      bool union = false,
    }) {
      final newFiles = newPaths.map((e) => File(e)).toList();
      if (newFiles.isEmpty) {
        // Empty results: Keep the old list to prevent content from disappearing due to instantaneous empty scanning.
        return oldFiles;
      }
      if (union) {
        final seen = newPaths.toSet();
        return [...newFiles, ...oldFiles.where((f) => !seen.contains(f.path))];
      }
      if (!force &&
          oldFiles.isNotEmpty &&
          newFiles.length < oldFiles.length / 2) {
        final seen = newPaths.toSet();
        return [...newFiles, ...oldFiles.where((f) => !seen.contains(f.path))];
      }
      return newFiles;
    }

    // Document/Zip package/Download: unionNonMedia is combined with the new result just filled in MediaStore;
    // APK (MediaStore not indexed, old list is stale cache) Keep replacement semantics to clear ghost entries.
    _documents = mergeGuarded(
      _documents,
      result.documents,
      union: unionNonMedia,
    );
    _archives = mergeGuarded(_archives, result.archives, union: unionNonMedia);
    _downloads = mergeGuarded(
      _downloads,
      result.downloads,
      union: unionNonMedia,
    );
    _apks = mergeGuarded(_apks, result.apks);
    if (includeMedia) {
      // Media merge and merge: recursive scan results are merged into the system index/existing list (deduplication according to the normalized path),
      // Media files under the default path that are not included in the system index are supplemented here (the user actively refreshes the scene).
      // added Collect new paths (difference sets) that "do not exist in the index/existing list" for persistence.
      // Supplementary media (_supplementaryMedia), merged back into the list next time it starts.
      List<FileSystemEntity> unionMedia(
        List<FileSystemEntity> oldFiles,
        List<String> newPaths,
        List<String>? added,
      ) {
        final seen = <String>{
          for (final f in oldFiles) _normalizeMediaPath(f.path),
        };
        final out = List<FileSystemEntity>.from(oldFiles);
        for (final np in newPaths) {
          if (seen.add(_normalizeMediaPath(np))) {
            out.add(File(np));
            added?.add(np);
          }
        }
        return out;
      }

      final supImages = <String>[];
      final supVideos = <String>[];
      final supScreenshots = <String>[];
      _images = unionMedia(_images, result.images, supImages);
      _videos = unionMedia(_videos, result.videos, supVideos);
      _screenshots = unionMedia(
        _screenshots,
        result.screenshots,
        supScreenshots,
      );
      // Audio: No longer stripping 800000+ composition entries in its entirety (same as _mergeSupplementaryMedia:
      // The list may be the entire table of synthetic entries from cache recovery, querySongs is the only data source on failure,
      // Cleared when peeled off). Deduplicate and merge into this result according to the _data path; the new entry number is changed from the existing 800000+
      // Increment after the maximum number to avoid _id collision.
      final audioSeen = <String>{
        for (final s in _audios) _normalizeMediaPath(s.data),
      };
      var synthId = 800000;
      for (final s in _audios) {
        if (s.id >= synthId && s.id < 900000) synthId = s.id + 1;
      }
      final supAudios = <Map<String, dynamic>>[];
      for (final m in result.audios) {
        final data = (m['_data'] as String?) ?? '';
        if (data.isEmpty) continue;
        if (!_isDeletedMediaPath(data) &&
            audioSeen.add(_normalizeMediaPath(data))) {
          final map = Map<String, dynamic>.from(m);
          map['_id'] = synthId++;
          _audios.add(SongModel(map));
          supAudios.add(m);
        }
      }
      // Persist the "not included in the index" supplementary media discovered during this refresh.
      // Key fix: The old logic uses "difference set replacement + clear if all empty". Once the system subsequently indexes these
      // file (or MediaStore instant ready), the entire supplementary set is cleared if the difference set is empty - this is exactly
      // The root cause of "the picture appears after refreshing, restarts/disappears after a while, and only the system index remains".
      // Changed to union accumulation: the old supplementary set is retained (cleaning up ghost paths that have been deleted/moved) and merged into this one
      // Newly discovered difference set. Even if the system indexes it this time, the old supplementary set will still be retained as a backup and will not be lost.
      // Keep old supplement sets when scan yields no media (most likely storage inaccessible/scan not performed)
      // Do not move to avoid emptying by mistake.
      final scanProduced =
          result.images.isNotEmpty ||
          result.videos.isNotEmpty ||
          result.screenshots.isNotEmpty ||
          result.audios.isNotEmpty;
      if (scanProduced) {
        List<String> renewSup(List<dynamic>? old, List<String> added) {
          final set = <String>{};
          if (old != null) {
            for (final p in old) {
              if (p is! String) continue;
              // Ghost Cleanup: Based on the actual existence of the disk, rather than "whether it was scanned in this scan."
              // Scan the root only home directory (depth 1) + hotspot directory (depth 4), and will skip Android/,
              // Hidden directories; any scan transients/root scope changes will cause all files still on disk to be
              // The supplementary path was misjudged as a ghost and permanently cleared (and dropped with _saveCache)——
              // One of the root causes of "the file appears after refreshing and disappears after a while after restarting".
              // The supplementary paths are all from isolate recursive scan (dart:io list output),
              // existsSync Judgment of existence semantics is correct and reliable.
              try {
                if (File(p).existsSync()) {
                  set.add(_normalizeMediaPath(p));
                }
              } catch (_) {}
            }
          }
          for (final p in added) {
            set.add(_normalizeMediaPath(p));
          }
          return set.toList();
        }

        List<Map<String, dynamic>> renewSupAudios(
          List<dynamic>? old,
          List<Map<String, dynamic>> added,
        ) {
          final out = <Map<String, dynamic>>[];
          if (old != null) {
            for (final m in old) {
              if (m is! Map) continue;
              final data = m['_data'] as String?;
              if (data == null || data.isEmpty) continue;
              // Same as renewSup: existence judgment, does not rely on scan coverage.
              // Supplementary audio path from isolate scan (accessible by dart:io),
              // existsSync Reliable; MediaStore The scope storage path does not enter the supplementary set.
              try {
                if (File(data).existsSync()) {
                  out.add(Map<String, dynamic>.from(m));
                }
              } catch (_) {}
            }
          }
          out.addAll(added);
          return out;
        }

        final oldSup = _supplementaryMedia;
        _supplementaryMedia = {
          'images': renewSup(oldSup?['images'] as List?, supImages),
          'videos': renewSup(oldSup?['videos'] as List?, supVideos),
          'screenshots': renewSup(
            oldSup?['screenshots'] as List?,
            supScreenshots,
          ),
          'audios': renewSupAudios(oldSup?['audios'] as List?, supAudios),
        };
      }
      debugPrint(
        '[Z3nF113] isolate scan media merged: '
        'images=${_images.length} videos=${_videos.length} '
        'shots=${_screenshots.length} audios=${_audios.length} '
        'supplementary(img=${supImages.length} vid=${supVideos.length} '
        'shot=${supScreenshots.length} audio=${supAudios.length})',
      );
    }
    // The grouping has been calculated in the isolate and assigned directly. The main thread no longer does O(n) traversal of the grouping.
    // The media grouping is then reconstructed from the system index list by _rebuildFolderGroups() (loadMedia tail uniform call).
    // Category sizes have been combined above (isolate non-media values ​​+ retained media values).
    debugPrint(
      '[Z3nF113] isolate scan (non-media only) done: docs=${_documents.length} arch=${_archives.length} dl=${_downloads.length} apk=${_apks.length}',
    );
  }

  /// True storage access detection consistent with main.dart: permission_handler in MIUI/The Paper
  /// et al. ROM may falsely report the authorization status of manageExternalStorage (when true,
  /// dart:io still cannot read, false is actually fully authorized), so use a real directory
  /// enumeration to confirm whether dart:io can really access main storage. When false is returned,
  /// the non-media recursive scan must be empty, and you need to go to MediaStore.
  ///
  /// ## Why add cache (2026-11-28)
  ///
  /// This is a **real directory enumeration**: `Directory('/storage/emulated/0').list()` in Android
  /// Go up FUSE. When the storage is busy, a single enumeration can take 1~3 seconds. This method
  /// is **Start** ([loadMedia]) and **Return to the front desk each time**
  /// ([refreshMediaBackground]) are each Called once - it means that every time you return to the
  /// front desk, you first wait for the directory enumeration, and all subsequent refresh actions
  /// are is delayed, and the user's keystrokes appear to be "unresponsive" during this time.
  ///
  /// The storage permission rarely changes during the running period (it will only change when
  /// uninstalling App / changing the card), so it takes 2 minutes TTL to cache, During the period,
  /// the results are directly reused; the cache is only written after the **detection is
  /// successful**, and will not be cached if it fails (avoiding a single Occasional FUSE timeout
  /// solidifies into the wrong conclusion of "storage inaccessible").
  DateTime? _storageProbeAt;
  bool? _storageProbeResult;

  static const Duration _storageProbeTtl = Duration(minutes: 2);

  Future<bool> _verifyStorageAccess() async {
    final cachedAt = _storageProbeAt;
    final cached = _storageProbeResult;
    if (cached != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < _storageProbeTtl) {
      return cached;
    }
    var accessible = false;
    try {
      // Windows There is no storage permission layer on the desktop: just use the user’s home directory to do a real enumeration detection
      // (The semantics are consistent with the /storage/emulated/0 detection of Android - confirms that dart:io is available).
      final dir = Directory(
        Platform.isWindows
            ? (Platform.environment['USERPROFILE'] ?? r'C:\Users')
            : '/storage/emulated/0',
      );
      await dir
          .list(followLinks: false, recursive: false)
          .first
          .timeout(const Duration(milliseconds: 1500));
      accessible = true;
    } on TimeoutException {
      // ⚠️ **Timeout ≠ Inaccessible** (Corrected on 2026-11-28).
      //
      // "dart:io cannot read main storage" appears as **immediately** throwing on Android
      // FileSystemException (scoped storage interception) instead of hanging slowly.
      // The enumeration timeout indicates "slow storage" (FUSE daemon is busy), which just means it can access it.
      //
      // The old implementation also judged the timeout as false ⇒ An occasional FUSE will be set as slow
      // `_storageAccessible` Mark as false ⇒ Four categories: document/archive/download/APK
      // It’s all empty (it can’t be filled even if you go to MediaStore), and what the user sees is “all the files in the category are gone”.
      // ⇒ Timeout is handled as **Accessible**.
      accessible = true;
    } catch (_) {
      accessible = false;
    }
    // Only the conclusion "accessible" is cached: FUSE False caused by occasional timeouts cannot be solidified.
    if (accessible) {
      _storageProbeAt = DateTime.now();
      _storageProbeResult = true;
    } else {
      _storageProbeAt = null;
      _storageProbeResult = null;
    }
    return accessible;
  }

  /// When starting/returning to the foreground, merge the last actively refreshed persistent
  /// supplementary media (system index under the default path Uncollected files, see
  /// _supplementaryMedia): System index loading will replace the entire table
  /// _images/_videos/_screenshots/_audios, from which supplementary media is merged back into the
  /// list, Fix "File appears after refreshing and disappears after restarting". Deduplication
  /// according to the normalization path; Audio synthesis entries reuse the _id 800000+ number
  /// segment (remove first to prevent number collision).
  Future<void> _mergeSupplementaryMedia() async {
    final sup = _supplementaryMedia;
    if (sup == null) {
      debugPrint('[Z3nF113] supplementary media merge skipped: no cache');
      return;
    }
    try {
      List<String> pathsOf(String key) {
        final raw = sup[key];
        if (raw is! List) return const [];
        return [
          for (final e in raw)
            if (e is String && e.isNotEmpty) e,
        ];
      }

      var merged = 0;
      List<FileSystemEntity> unionPaths(
        List<FileSystemEntity> current,
        List<String> newPaths,
      ) {
        final seen = <String>{
          for (final f in current) _normalizeMediaPath(f.path),
        };
        final out = List<FileSystemEntity>.from(current);
        for (final np in newPaths) {
          if (seen.add(_normalizeMediaPath(np))) {
            out.add(File(np));
            merged++;
          }
        }
        return out;
      }

      final imgBefore = _images.length;
      final vidBefore = _videos.length;
      final shotBefore = _screenshots.length;
      _images = unionPaths(_images, pathsOf('images'));
      final imgAdded = _images.length - imgBefore;
      _videos = unionPaths(_videos, pathsOf('videos'));
      final vidAdded = _videos.length - vidBefore;
      _screenshots = unionPaths(_screenshots, pathsOf('screenshots'));
      final shotAdded = _screenshots.length - shotBefore;

      // Audio: No longer stripping 800000+ composition entries overall. The list may be the entire table restored from the disk cache.
      // Synthetic entries (caused by disk contamination after historical version fallback scanning and overall replacement), at this moment querySongs
      // They are the only source of data in the event of a transient failure - strip them first and clear them to zero ("Start first shows 700+
      // and then all disappeared"). Changed to deduplication and merging according to normalized path; new synthesis entry number changed from
      // The existing maximum number will be incremented after 800000+ to avoid _id number collision. Ghost entry pending querySongs
      // Natural cleanup when the entire table is successfully replaced or explicitly deleted by the user.
      final audioSeen = <String>{
        for (final s in _audios) _normalizeMediaPath(s.data),
      };
      var synthId = 800000;
      for (final s in _audios) {
        if (s.id >= synthId && s.id < 900000) synthId = s.id + 1;
      }
      final rawAudios = sup['audios'];
      var audioAdded = 0;
      if (rawAudios is List) {
        for (final m in rawAudios) {
          if (m is! Map) continue;
          final data = m['_data'] as String?;
          if (data == null || data.isEmpty) continue;
          if (!_isDeletedMediaPath(data) &&
              audioSeen.add(_normalizeMediaPath(data))) {
            final map = Map<String, dynamic>.from(m);
            map['_id'] = synthId++;
            _audios.add(SongModel(map));
            audioAdded++;
          }
        }
      }
      debugPrint(
        '[Z3nF113] supplementary media merged: '
        'added(img=$imgAdded vid=$vidAdded shot=$shotAdded '
        'audio=$audioAdded mergedTotal=$merged) → '
        'images=${_images.length} videos=${_videos.length} '
        'shots=${_screenshots.length} audios=${_audios.length}',
      );
    } catch (e) {
      debugPrint('[Z3nF113] _mergeSupplementaryMedia error: $e');
    }
  }

  Future<void> loadMedia({bool forceRefresh = false}) async {
    try {
      // Anti-concurrency: Existing scans are returned directly when running to avoid the main thread being stuck due to repeated full scans and superposition.
      if (_isLoading) return;

      // In the cold start "unlock moment", let the input method finish collecting before scanning (see [StartupGate]).
      // All indexes (MediaStore pull + cache deserialization + sorting) fall on the main isolate,
      // The result of folding animation and grabbing frames with IME is "the keyboard slowly retracts".
      // Check again after passing the gate. _isLoading: During the waiting period, there may be other calls that start scanning first.
      await StartupGate.instance.waitIfSettling();
      if (!forceRefresh) {
        await StartupGate.instance.waitForColdStartIdle();
      }
      if (_isLoading) return;

      if (_isLoaded && !forceRefresh) {
        await _refreshCustomCategoriesAndDerived();
        notifyListeners();
        return;
      }

      _isLoading = true;
      notifyListeners();

      // Load persistent settings sorted independently by category (only loaded for the first time, updated immediately with subsequent settings)
      if (_categorySortOrders.isEmpty) {
        await loadCategorySortOrders();
      }

      // Fast initial load from disk cache
      await SlowOp.run('startup.diskCache', _loadFromDiskCache);
      // Audio cold start: The disk cache itself does not restore audio. If the memory is empty, try to retrieve it from the audio index first.
      // Cache recovery to ensure that "audio that has been successfully loaded" will not be rebuilt or MediaStore due to provider reconstruction
      // Instantly busy and disappearing permanently (large storage users have reproduced the problem: after loading is completed, the audio count returns to zero and refresh is invalid).
      if (_audios.isEmpty) {
        await SlowOp.run('startup.audioCache', _restoreAudioFromCache);
      }
      // Pictures/videos/screenshots are also restored from the disk cache (previously, every startup was re-paged to pull PhotoManager,
      // The large storage device takes ~1 minute to be ready, and the list is empty and the category count shows stale persistence values before loading is complete).
      if (_images.isEmpty || _videos.isEmpty || _screenshots.isEmpty) {
        await SlowOp.run('startup.visualCache', _restoreVisualCache);
      }
      // Notify immediately after the cache is loaded, allowing the interface to display the cached data and avoid waiting in an empty state
      notifyListeners();
      // Key: Set _isLoaded to true immediately after the cache is restored, so that the category count/list immediately reflects the true
      // (cached) data no longer displays stale persistence counts (audio is always 0, graphics are always thousands), and the "need to wait" is also eliminated.
      // There will be a ~1 minute window for the video and picture to be displayed only after the background reload is completed. The system index refresh below is still executing in the background.
      // After completion, just refresh notifyListeners. It is set in advance only during non-forced refresh, and the original behavior is maintained during forced refresh.
      if (!forceRefresh) {
        _isLoaded = true;
      }

      // Storage accessibility judgment: isGranted of permission_handler will be false positive on some ROM,
      // Therefore, real directory enumeration is used to confirm whether dart:io can actually access the main storage. Media (pictures/video/audio)
      // Go PhotoManager Independent permissions, do not rely on this judgment; this flag only determines non-media dart:io
      // Whether recursive scanning is available. No longer misjudgment of the overall return due to permissions, preventing the media from failing to load.
      bool rawManageGranted = false;
      try {
        rawManageGranted = await Permission.manageExternalStorage.isGranted;
      } catch (_) {}
      _storageAccessible = await SlowOp.run('startup.storageProbe', _verifyStorageAccess);
      debugPrint(
        '[Z3nF113] loadMedia storageAccessible=$_storageAccessible '
        '(manageExternalStorage.isGranted=$rawManageGranted)',
      );

      // ===== Fast path (millisecond level): media uses system-level index (MediaStore), consistent with NFile =====
      // The entire recursive traversal of non-media (documents/archives/downloads/APKs) is executed in the background.
      // No longer blocking _isLoaded - 256GB device directory tree traversal can take up to 30s+, during which I/O is saturated
      // This is the main reason why "the startup is still stuck after changing back to the system index" (Feedback from Redmi K60Pro).
      // Serial instead of parallel: PhotoManager of fetchAll (paged yank tens of thousands) on large storage multi-file device
      // Media) and querySongs of on_audio_query concurrently grab MediaStore, which will make querySongs in
      // Empty/partial results are returned when the media library is busy, and if the audio cache happens to be missing or damaged at this time (see
      // _saveAudioCache atomic write instructions), _audios has no reliable source and is cleared - manifested as "video
      // The audio is cleared after the image is loaded" (recurring only on large storage devices). Load audio exclusively first instead
      // (querySongs Get the full amount), and then load the video and pictures to completely eliminate the scramble.
      if (Platform.isWindows) {
        // Windows There is no MediaStore / photo_manager / on_audio_query on the desktop:
        // The full volume of images/views/cuts/audio is from below _scanNonMediaInBackground(includeMedia: true)
        // The dart:io recursive scan is provided (isolate internal synthesis SongModel, see audio merging).
        debugPrint('[Z3nF113] loadMedia: skipping system media index on Windows');
      } else {
        await SlowOp.run('startup.audioIndex', () => _loadAudios(deferRetries: true));
        // ⚠️ The image index **no longer blocks the startup path** (2026-11-28 Round 11).
        //
        // Real machine test (Huawei Enjoy e20): `startup load.image/video index 3672ms`——
        // PhotoManager Pulling all media in pages takes 3.6 seconds on this machine, and this 3.6 seconds
        // **Occupy UI isolate** (paging await + item by item `_assetToFile` +
        // `_mtimeCache` All writes are in the main isolate). During this period, any button clicked by the user will be queued.
        // ⇒ Just happened to encounter "The click fell on the busy window ⇒ It seems to be unresponsive".
        //
        // At this moment, the **disk cache has been restored** (the `startup load.visual cache` above),
        // There is already data in the list, and the system index is just a "refresh" ⇒ It can be moved to the background.
        //
        // After moving: the starting path is completed immediately ⇒ App and can be interacted with immediately;
        // After the background pull is completed, assign the value and notifyListeners, and the category page/homepage count will be automatically refreshed.
        if (forceRefresh) {
          await SlowOp.run('startup.imageVideoIndex', _loadImagesAndVideos);
        } else {
          unawaited(_loadImagesAndVideosInBackground());
        }
      }
      // Non-forced (startup) loading: After the system index replaces the entire table with the list, the last active refresh persistence is merged.
      // Supplementary media (default path files not included in the index), fix "File appears after refresh, restart
      // Then he disappeared.” Forced refresh uses full recursive scan + replacement semantics (clearing ghost entries),
      // Old supplementary sets are not merged (_supplementaryMedia is rebuilt from the difference set after the scan is complete).
      if (!forceRefresh) {
        await SlowOp.run('startup.mergeSupplementaryMedia', _mergeSupplementaryMedia);
      }
      // After the index/supplementary merge is completed, prune according to existence (stat in isolate): clear it after deleting it
      // MediaStore The old audio entries still returned (the reason why the category page "empty audio" was deleted, refreshed and resurrected),
      // At the same time, the pictures/videos/non-media residues are covered. Place it before size statistics to prevent ghost entries from being included in the classification volume.
      await SlowOp.run('startup.pruneDeletedEntries', pruneDeletedMedia);
      await SlowOp.run('startup.categorySizes', _computeMediaCategorySizes);

      // The user actively refreshes (refresh button in the upper right corner/dashboard pull-down refresh): After the media system index is ready,
      // Then do a full recursive scan of the default path (media + non-media, see _scanNonMediaInBackground
      // force branch), the results are merged with the index/custom path by path. Load in index
      // Then start it serially to avoid the loss of results caused by the interleaving of media merging and index list assignment for recursive scanning;
      // Temporarily store Future to wait for the tail, ensuring that _isLoading is always true during the entire refresh period——
      // The refresh button accordingly remains disabled/grayed to prevent crazy refreshes from triggering full scans repeatedly.
      Future<void>? pendingForceScan;
      if (forceRefresh) {
        pendingForceScan = _scanNonMediaInBackground(force: true);
      }

      // Quickly scan non-media categories in the background upon startup (hot directories with limited depth, completed in milliseconds),
      // Let the homepage category count and document/archive/download/APK categories be ready before the user enters.
      // Eliminate the feeling of "having to wait a long time to enter the category every time". _scanNonMediaInBackground internal
      // It comes with concurrency/duplication guards and will not overlap with lazy loading or forced refresh.
      // Forced refresh has been covered by pendingForceScan above, where it is only started on initial (non-forced) load to avoid repeated scanning.
      if (!forceRefresh) {
        // Upon startup, the background merge is performed to merge the audio/images discovered by the file system (including the standard music directory).
        // Reliable dart:io enumeration on_audio_query querySongs on some devices
        // Issue with incomplete returns (recorder only) - consistent with indexing + supplementary merging of videos/images.
        unawaited(_scanNonMediaInBackground(includeMedia: true));
      }

      await SlowOp.run('startup.customCategories', _refreshCustomCategoriesAndDerived);
      // ⚠️ This step is **full traversal** (see the description of the same name in `refreshMediaBackground`):
      // Traverse each first-level subdirectory of `/storage/emulated/0` and expand it one level further, and perform stat file by file.
      // When starting, it occurs after the first frame, and the user can already operate it at this time ⇒ It will also cause "no response when clicking".
      // Traversal, stat, assembly and sorting are all done in isolate, and only the time taken is recorded here.
      await SlowOp.run('startup.scanRecentFiles', _scanRecentFiles);

      // Forced refresh: wait for the non-media rescan to be completed before turning _isLoading=false (refresh button can be clicked).
      if (pendingForceScan != null) {
        await pendingForceScan;
      }

      PreferencesService.saveCategoryCount('Images', images.length);
      PreferencesService.saveCategoryCount('Videos', videos.length);
      PreferencesService.saveCategoryCount('Audio', audios.length);
      PreferencesService.saveCategoryCount('Screenshots', screenshots.length);
      _recalcCategorySizes();

      _isLoading = false;
      _isLoaded = true;
      _loadFailed = false;
      notifyListeners();

      // Forced refresh (refresh button/pull down to refresh) placement: loadMedia(forceRefresh) path
      // _isLoaded is not set to true until here, and _scanNonMediaInBackground(force) internally
      // The _saveCache was intercepted by the !_isLoaded guard (see line 2174), resulting in this refresh
      // Supplementary media (pictures/videos/screenshots/audio) and non-media categories discovered as “not indexed by the system”
      // (Documentation/Archives/Downloads/APKs) Changes are never written to the disk cache - only the system remains after reboot
      // The indexed content reproduces "the file appears after refreshing and disappears after restarting". Here _isLoaded
      // If it is already true, you can place the order explicitly without destroying the "no placement before loading for the first time" protection.
      if (forceRefresh) {
        await _saveCache();
      }
    } catch (e) {
      debugPrint('loadMedia error: $e');
      _isLoading = false;
      // Exception during scanning: Marking failed, the browsing page displays "Loading failed + retry" instead of infinite shimmer
      _loadFailed = true;
      notifyListeners();
    }
  }

  static const List<String> _imageExtensions = [
    '.jpg',
    '.jpeg',
    '.png',
    '.gif',
    '.webp',
    '.bmp',
    '.svg',
    '.ico',
    '.tiff',
    '.tif',
    '.heic',
    '.heif',
    '.avif',
    '.raw',
  ];
  static const List<String> _videoExtensions = [
    '.mp4',
    '.mkv',
    '.avi',
    '.mov',
    '.wmv',
    '.flv',
    '.webm',
    '.3gp',
    '.ts',
    '.m4v',
    '.rmvb',
    '.rm',
    '.asf',
    '.f4v',
  ];
  static const List<String> _audioExtensions = [
    '.mp3',
    '.wav',
    '.flac',
    '.m4a',
    '.ogg',
    '.wma',
    '.aac',
    '.opus',
    '.amr',
    '.mid',
    '.midi',
  ];

  /// Scan images, videos, audios, screenshots from the file system (same scanning method as Web
  /// shared page). Completely no longer relies on the system media library index of PhotoManager /
  /// on_audio_query.
  Future<void> _loadMediaFromFileSystem() async {
    try {
      final images = <FileSystemEntity>[];
      final videos = <FileSystemEntity>[];
      final audios = <SongModel>[];
      final screenshots = <FileSystemEntity>[];
      final seenAudios = <String>{};

      final searchDirs = await _getUserSearchDirs();
      for (final root in searchDirs) {
        await _scanDirectoryRecursively(root.path, (_) => true, (file) async {
          final lower = file.path.toLowerCase();
          final ext = FileUtils.effectiveExtensionWithDot(lower);
          if (_videoExtensions.contains(ext)) {
            // Filter out very small video clips (consistent with isolate scanning)
            int fileSize = 0;
            try {
              fileSize = (await file.stat()).size;
            } catch (_) {}
            if (fileSize < _kMinVideoBytes) return;
            videos.add(file);
          } else if (_audioExtensions.contains(ext)) {
            final norm = _normalizeMediaPath(file.path);
            if (seenAudios.contains(norm)) return;
            seenAudios.add(norm);
            int fileSize = 0;
            // Use asynchronous stat() instead of synchronous statSync() to avoid blocking the main thread file by file
            try {
              fileSize = (await file.stat()).size;
            } catch (_) {}
            final fileName = p.basename(file.path);
            final nameNoExt = p.basenameWithoutExtension(file.path);
            audios.add(
              SongModel({
                '_id': 800000 + seenAudios.length,
                '_data': file.path,
                'title': nameNoExt,
                'artist': '',
                'album': '',
                'duration': 0,
                'size': fileSize,
                'display_name': fileName,
                'display_name_wo_ext': nameNoExt,
                'is_music': true,
              }),
            );
          } else if (_imageExtensions.contains(ext)) {
            // Filter out extremely small images (consistent with isolate scanning)
            int fileSize = 0;
            try {
              fileSize = (await file.stat()).size;
            } catch (_) {}
            if (fileSize < _kMinImageBytes) return;
            if (lower.contains('screenshot') || lower.contains('\u622a\u56fe')) {
              screenshots.add(file);
            } else {
              images.add(file);
            }
          }
        });
      }

      _images = images;
      _videos = videos;
      // Audio change merging: The scan directory range of this fallback is limited (hot directories do not include Music, etc.,
      // The main directory is only depth 1). When the isolate scan of a large storage device fails and this path is used, the overall replacement will
      // The full amount of music loaded into the system index (querySongs) was reduced to "only the audio from the recorder". and
      // The includeMedia success path semantics of _runFileSystemScanInIsolate are consistent: remove the last one first
      // Recursively scan the synthesized 800000+ entries, and then merge them according to the normalization path, never due to partial results
      // Reduce the existing list; empty results are also not cleared (displayed audio is retained).
      if (audios.isNotEmpty) {
        final audioSeen = <String>{
          for (final s in _audios) _normalizeMediaPath(s.data),
        };
        var synthId = 800000;
        for (final s in _audios) {
          if (s.id >= synthId && s.id < 900000) synthId = s.id + 1;
        }
        for (final s in audios) {
          if (!_isDeletedMediaPath(s.data) &&
              audioSeen.add(_normalizeMediaPath(s.data))) {
            final map = Map<String, dynamic>.from(s.getMap);
            map['_id'] = synthId++;
            _audios.add(SongModel(map));
          }
        }
        _fsCategorySizes['Audio'] = _calcAudioSize(_audios);
      }
      _screenshots = screenshots;
      // fallback The entire table replacement will also clear the supplementary media (the last active refresh of persistence
      // Files not included in the index), merged back immediately after replacement (idempotent, deduplication by path).
      await _mergeSupplementaryMedia();
      _rebuildFolderGroups();
      debugPrint(
        '[Z3nF113] _loadMediaFromFileSystem: images=${images.length}, videos=${videos.length}, audios=${audios.length}, screenshots=${screenshots.length}',
      );
    } catch (e) {
      debugPrint('[Z3nF113] _loadMediaFromFileSystem error: $e');
    }
  }

  /// Resolve system index AssetEntity to local File (pure memory splicing, no file IO). Android’s
  /// relativePath is shaped like `DCIM/Camera/` (with trailing slash), title is DISPLAY_NAME
  /// (including extension, see photo_manager entity.dart documentation).
  static File? _assetToFile(AssetEntity a) {
    final rel = a.relativePath;
    final title = a.title;
    if (title == null || title.isEmpty) return null;
    final cleanRel = (rel ?? '').endsWith('/')
        ? (rel!.length > 1 ? rel.substring(0, rel.length - 1) : '')
        : (rel ?? '');
    String dir;
    if (cleanRel.startsWith('/storage/')) {
      dir = cleanRel;
    } else if (cleanRel.startsWith('storage/')) {
      dir = '/$cleanRel';
    } else if (cleanRel.isEmpty) {
      dir = '/storage/emulated/0';
    } else {
      dir = '/storage/emulated/0/$cleanRel';
    }
    return File('$dir/$title');
  }

  /// Pictures/Videos/Screenshots: Change back to system-level index (MediaStore, queried by
  /// PhotoManager, Consistent with the original implementation of NFile). The list element is still
  /// File (the path comes from the index of relativePath + DISPLAY_NAME splicing), zero changes to
  /// downstream (category page/thumbnail/folder grouping). Note: photo_manager 3.9.0’s AssetEntity
  /// has no file byte size attribute (size is the width and height dimensions), Class size is done
  /// by [_computeMediaCategorySizes] stat inside isolate. The system media index is loading (to
  /// avoid starting background loading and user manual refresh to concurrently pull repeatedly).
  bool _visualIndexLoading = false;

  /// Pull system media index in the background (**Startup path only**).
  ///
  /// ## Why is this method necessary (2026-11-28 Round 11)
  ///
  /// `startup load.image/video index` It takes **3672ms** on Huawei Enjoy e20, and this 3.6 seconds
  /// takes up the entire process UI isolate (PhotoManager paging + item by item `_assetToFile` +
  /// `_mtimeCache` write are in the main isolate) ⇒ During this period, every click of the user is
  /// queued ⇒ It is "the click falls in the busy window ⇒ "It looks like there is no response" is a
  /// high-incidence period.
  ///
  /// At this moment, the **disk cache has been restored** (run `startup load.visual cache` first in
  /// the startup sequence), There is already data in the list, and the system index is just a
  /// "refresh" ⇒ It can be moved to the background.
  ///
  /// ## ⚠️ Why you must do it yourself notifyListeners
  ///
  /// After backgrounding, the outer layer `loadMedia` has finished running and there will no longer
  /// be a unified notification opportunity. ⇒ If there is no notification here, the newly pulled
  /// data will not be displayed until the "next refresh".
  Future<void> _loadImagesAndVideosInBackground() async {
    if (_visualIndexLoading) return;
    _visualIndexLoading = true;
    try {
      await SlowOp.run('background.imageVideoIndex', _loadImagesAndVideos);
    } finally {
      _visualIndexLoading = false;
    }
    notifyListeners();
  }

  Future<void> _loadImagesAndVideos() async {
    try {
      // NFile Permission policy: The main process has been ensured MANAGE_EXTERNAL_STORAGE;
      // Android 13+ None READ_MEDIA_* Skip photo_manager when running permissions
      // Built-in permission check directly reads MediaStore (legal usage of file manager).
      try {
        if (await Permission.manageExternalStorage.isGranted) {
          await PhotoManager.setIgnorePermissionCheck(true);
        }
      } catch (_) {}

      final albums = await PhotoManager.getAssetPathList(onlyAll: false);
      if (albums.isEmpty) return;

      // Screenshot: System album whose name contains screenshot (Xiaomi/ThePaper OS is DCIM/Screenshots)
      // Loop paging to extract the entire page: the upper limit of a single page will truncate the excess photo album ("the screenshot is not fully displayed")
      final screenshotFiles = <File>{};
      for (final album in albums) {
        if (album.name.toLowerCase().contains('screenshot')) {
          try {
            for (var page = 0; ; page++) {
              final assets = await album.getAssetListPaged(
                page: page,
                size: 2000,
              );
              for (var i = 0; i < assets.length; i++) {
                final f = _assetToFile(assets[i]);
                if (f != null) screenshotFiles.add(f);
                if ((i + 1) % 250 == 0) {
                  await Future<void>.delayed(Duration.zero);
                }
              }
              if (assets.length < 2000) break;
              await Future<void>.delayed(Duration.zero);
            }
          } catch (_) {}
        }
      }

      final allAlbum = albums.firstWhere(
        (a) => a.isAll,
        orElse: () => albums.first,
      );
      // Set Collection (keep insertion order): Defense against duplication of paging boundaries / part ROM "All" album
      // Returning the same asset as the screenshot album results in duplicate inclusion of the same path.
      final imgs = <File>{};
      final vids = <File>{};
      final shots = <File>{};
      Future<void> collectBatch(List<AssetEntity> assets) async {
        for (var i = 0; i < assets.length; i++) {
          final a = assets[i];
          final f = _assetToFile(a);
          if (f != null) {
            // Seeding mtime cache: MediaStore Index comes with modification time, sorted by zero stat
            try {
              _mtimeCache[f.path] = a.modifiedDateTime;
            } catch (_) {}
            if (a.type == AssetType.image) {
              final isShot =
                  screenshotFiles.contains(f) ||
                  (a.relativePath ?? '').toLowerCase().contains('screenshot') ||
                  (a.title ?? '').toLowerCase().contains('screenshot');
              if (isShot) {
                shots.add(f);
              } else {
                imgs.add(f);
              }
            } else if (a.type == AssetType.video) {
              vids.add(f);
            }
          }
          if ((i + 1) % 250 == 0) {
            await Future<void>.delayed(Duration.zero);
          }
        }
      }

      var scannedAssets = 0;
      for (var page = 0; ; page++) {
        final batch = await allAlbum.getAssetListPaged(page: page, size: 2000);
        await collectBatch(batch);
        scannedAssets += batch.length;
        if (batch.length < 2000) break;
        await Future<void>.delayed(Duration.zero);
      }
      if (scannedAssets == 0) {
        // Cold start MediaStore Momentary not ready: retry after delay (consistent with audio)
        await Future<void>.delayed(const Duration(milliseconds: 600));
        for (var page = 0; ; page++) {
          final batch = await allAlbum.getAssetListPaged(
            page: page,
            size: 2000,
          );
          await collectBatch(batch);
          if (batch.length < 2000) break;
          await Future<void>.delayed(Duration.zero);
        }
      }
      // The system screenshot album is given priority; supplement the screenshots identified by path/file name in "All Media"
      for (final f in screenshotFiles) {
        if (!shots.contains(f)) shots.add(f);
      }
      // Blocked folders: The system media index cannot be excluded by directory, so they are excluded by respective categories at the result level.
      // Files in blocked directories. Directory-level pruning together with file system scanning ensures "no more indexing".
      final imgExcl = _excludedFolders['Images'] ?? const <String>[];
      final vidExcl = _excludedFolders['Videos'] ?? const <String>[];
      final shotExcl = _excludedFolders['Screenshots'] ?? const <String>[];
      if (imgExcl.isNotEmpty)
        imgs.removeWhere((f) => _isPathExcluded(f.path, imgExcl));
      if (vidExcl.isNotEmpty)
        vids.removeWhere((f) => _isPathExcluded(f.path, vidExcl));
      if (shotExcl.isNotEmpty)
        shots.removeWhere((f) => _isPathExcluded(f.path, shotExcl));
      // Empty results do not overwrite old data (consistent with audio): the last list is retained in case of transient exceptions in the system library
      if (imgs.isNotEmpty || _images.isEmpty) _images = imgs.toList();
      if (vids.isNotEmpty || _videos.isEmpty) _videos = vids.toList();
      if (shots.isNotEmpty || _screenshots.isEmpty)
        _screenshots = shots.toList();
      debugPrint(
        '[Z3nF113] system index: images=${imgs.length} videos=${vids.length} screenshots=${shots.length}',
      );
      // Key line of defense: Immediately merge the supplementary media after replacing the entire system index table (idempotent, deduplicate by path).
      // Previously, merging was only done by the outer caller (loadMedia/refreshMediaBackground), and it was done later than
      // Below _saveVisualCache - the visual cache is placed into a "pure index" list (excluding supplementary media),
      // After restarting, what is restored by _restoreVisualCache will be lost; if any link in the outer merge link fails
      // (Exception swallowed/fallback path is not merged), the supplementary media is completely lost at the moment of replacement - exactly
      // The root cause of "all the files disappear after a while after restarting (when the cold start index pull is completed)".
      // After moving here, all call points (start/onResume/refresh) are replaced and restored, and the visual cache
      // Constant inclusion of supplementary media.
      await _mergeSupplementaryMedia();
      // Drop to disk: Used as a millisecond-level recovery source for the next startup to avoid "re-paging and pulling every time you start"
      // PhotoManager, Large storage device waits for ~1 minute before displaying the view. Empty results are not covered
      // (The above guard has been guarded by "Assign value only if it is not empty or originally empty". When the system library encounters a transient exception, _images, etc. will retain the old values).
      await _saveVisualCache(_images, _videos, _screenshots);
    } catch (e) {
      debugPrint('[Z3nF113] _loadImagesAndVideos (system index) error: $e');
    }
  }

  /// In isolate, stat the media path returned by the system index and output the total byte count
  /// of each category. When the number of media is consistent with the last persistence value, the
  /// persistence size (zero IO) will be used directly - Full stat for tens of thousands of files
  /// will cause I/O saturation and compete with system media scanning for storage. is one of the
  /// root causes of "Still stuck after changing back to system index" (Feedback from Redmi K60Pro).
  Future<void> _computeMediaCategorySizes() async {
    try {
      final cur = <String, int>{
        'Images': _images.length,
        'Videos': _videos.length,
        'Screenshots': _screenshots.length,
      };
      final last = _lastMediaCounts;
      if (last != null &&
          last['Images'] == cur['Images'] &&
          last['Videos'] == cur['Videos'] &&
          last['Screenshots'] == cur['Screenshots'] &&
          (_fsCategorySizes['Images'] ?? 0) > 0 &&
          (_fsCategorySizes['Videos'] ?? 0) > 0 &&
          (_fsCategorySizes['Screenshots'] ?? 0) > 0) {
        return; // The quantity has not changed and the effective size has been cached, so it will be used (to avoid repeating the full stat)
      }
      final imgPaths = _images.map((e) => e.path).toList();
      final vidPaths = _videos.map((e) => e.path).toList();
      final shotPaths = _screenshots.map((e) => e.path).toList();
      final results = await compute(_sumFileSizeGroupsInIsolate, [
        imgPaths,
        vidPaths,
        shotPaths,
      ]);
      _fsCategorySizes['Images'] = results[0];
      _fsCategorySizes['Videos'] = results[1];
      _fsCategorySizes['Screenshots'] = results[2];
      _lastMediaCounts = cur;
    } catch (e) {
      debugPrint('[Z3nF113] _computeMediaCategorySizes error: $e');
    }
  }

  /// Audio duration threshold (user's original words "Filter audio within 60 seconds"). Only takes
  /// effect on the real duration returned by the system MediaStore index (on_audio_query); The
  /// synthesized audio supplemented by the file system (duration=0) is not filtered by this filter
  /// to avoid putting "unknown duration" Audio is filtered as a sound effect. Controlled by user
  /// preference: the entire section of filtering is short-circuited after being turned off, and all
  /// is restored.
  static const int _kMinAudioDurationMs = 60 * 1000; // 60 seconds

  /// Retry audio indexing in the background (**not blocking** the critical path to
  /// starting/returning to the foreground).
  ///
  /// ## Why it is necessary (2026-11-28)
  ///
  /// Real machine log (Huawei Enjoy e20): ``` [Slow operation] Start loading.Audio index 5846ms
  /// [Slow operation] Resume refresh.Load audio 2553ms ``` The audio meter of this machine
  /// MediaStore is **not ready during cold start**, `querySongs` returns **empty** for the first
  /// few times. (no exception is thrown), so the retry logic is triggered: 4 attempts + middle
  /// 400+800+1200 = **2.4 seconds of pure sleep**, all on the path of **return to the front
  /// desk**—— Returning to the front desk is the window where users are most likely to hit "switch
  /// back and click the button immediately".
  ///
  /// Now the critical path is only searched once; if it cannot be found, the entire retry chain is
  /// moved here. After getting the result, merge it into [_audios] according to the existing "merge
  /// (never reduce)" semantics. ⇒ Starting/returning to the foreground is no longer stuck for 2.4
  /// seconds, and the audio list will still be completed later.
  Future<void> _loadAudiosRetryInBackground() async {
    try {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await _loadAudios();
    } catch (e) {
      debugPrint('[Z3nF113] _loadAudios background retry failed: $e');
    }
  }

  /// Audio: Change back to system-level index (MediaStore Audio tables, queried via
  /// on_audio_query). SongModel._data is the complete path, and the folder grouping/player/cache
  /// logic has zero changes. When the user preference "Audio Noise Filtering" is turned on, the
  /// system index audio with duration < 60s (sound effects/notifications/ recordings) will be
  /// filtered; keep all if user preference is turned off.
  ///
  /// ## [deferRetries] Meaning (2026-11-28)
  ///
  /// `true` = **Critical path mode** (start/return to the front desk): only do **one** query, If it
  /// cannot be obtained, move the entire retry chain to the background (see
  /// [_loadAudiosRetryInBackground]), Never let 2.4 seconds of backoff sleep + 3 MediaStore queries
  /// be pressed on this path. `false` = Complete retry chain (this is the call that was made in the
  /// background).
  Future<void> _loadAudios({bool deferRetries = false}) async {
    try {
      bool isStorageGranted = false;
      try {
        isStorageGranted =
            await Permission.storage.isGranted ||
            await Permission.manageExternalStorage.isGranted;
      } catch (_) {}

      if (!isStorageGranted) {
        final hasPerm = await _audioQuery.permissionsStatus();
        if (!hasPerm) {
          // Do not blindly clear: if the audio has been loaded, keep it to avoid onResume/refresh and rescan.
          // Clearing the displayed audio results in "inexplicably disappearing after loading". Audio goes MediaStore,
          // Occasional false positives in permission judgment should not clear existing results.
          debugPrint('[Z3nF113] _loadAudios has no audio read permission; keeping existing ${_audios.length} entries');
          return;
        }
      }

      // User preference: whether to filter audio by duration (on by default). Keep system index returns after shutdown
      // Full audio (including < 60s of sound effects/notifications/recordings). Filesystem-supplemented synthetic audio does not apply this filtering.
      final audioFilterEnabled = PreferencesService.getMediaNoiseFilter('Audio');

      /// Duration filtering helper: Filter the real audio entries returned by the system index by
      /// the duration threshold. Filesystem-supplemented composition entries (duration == 0 or
      /// null) are allowed and are not treated as "short notes".
      List<SongModel> applyDurationFilter(List<SongModel> input) {
        if (!audioFilterEnabled) return input;
        return input.where((s) {
          try {
            final d = s.duration;
            // duration is null or 0, which means unknown (mostly added from the file system), reserved.
            if (d == null || d <= 0) return true;
            return d >= _kMinAudioDurationMs;
          } catch (_) {
            return true;
          }
        }).toList();
      }

      // On large storage/multi-file devices, the cold-started MediaStore audio table may not be ready momentarily.
      // querySongs Occasionally returns an empty list (no exception is thrown). Do multiple retries here (exponential backoff),
      // Use it if you get a non-empty result; if it is still empty after retrying: If there is data before, keep the old data.
      // Avoid "the audio page sometimes doesn't work, and sometimes it's blank when you click it." Video/Picture Walk PhotoManager
      // It is not affected, so only audio needs this cover.
      List<SongModel>? songs;
      const maxAttempts = 4;
      // Try several times to retain the "maximum" set: large storage device MediaStore is not ready momentarily querySongs
      // It is possible to return partial results (even an empty set) first. If partial results are obtained, break will remove the displayed audio.
      // Flush → "The audio quantity decreases/disappears". Therefore, the cumulative non-empty results and the one with the most retention will not be exited early.
      List<SongModel>? best;
      for (int attempt = 0; attempt < maxAttempts; attempt++) {
        if (attempt > 0) {
          if (deferRetries) {
            // ⚠️ **Critical path no longer sleeps/retries**: The entire retry chain is moved to the background.
            // Real machine log (Huawei Enjoy e20): `startup load.audio index 5846ms`,
            // `resume refresh.load audio 2553ms` —— The audio meter of this machine MediaStore is not ready for cold start.
            // querySongs Returned **empty** the first few times, so the old logic ran for 4 attempts.
            // Middle 400+800+1200 = **2.4 seconds of pure sleep** all on the path to startup/return to the foreground.
            unawaited(_loadAudiosRetryInBackground());
            break;
          }
          await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
        }
        try {
          final raw = await _audioQuery.querySongs(
            sortType: null,
            orderType: OrderType.ASC_OR_SMALLER,
            uriType: UriType.EXTERNAL,
            ignoreCase: true,
          );
          // Duration filtering is applied to the results of each attempt, with "best candidates retaining a larger set"
          // Cooperation: filter first and then compare the sizes to avoid accidentally eliminating candidates that are "small after filtering but actually very large".
          final result = applyDurationFilter(raw);
          if (result.isNotEmpty) {
            if (best == null || result.length > best.length) best = result;
            // ⚠️⚠️ **Stop retrying when you get a non-empty result** (Corrected on 2026-11-28) ⚠️⚠️
            //
            // The original implementation ran for 4 attempts unconditionally, with back-off sleep in the middle.
            // 400 + 800 + 1200 = **2.4 seconds** is pure waiting, superimposed 4 times MediaStore
            // Query. Real machine log actual measurement (Huawei Enjoy e20):
            //   `[slow operation] startup load.audio index 5645ms`
            //   `[slow operation] resume refresh.load audio 2553ms`
            // ⇒ **Every time you start and return to the front desk, you have to wait 2.4 seconds + make 3 more queries**,
            // Returning to the front desk is the window where users are most likely to hit the "switch back and click the button immediately".
            //
            // Why it's safe to quit early now:
            // The assignment below (`songs.length < _audios.length` branch) has been used
            // "Merge and combine to remove duplicates by path" handles "Part of the result is obtained this time"——
            // That is, "shown reservations, newly discovered additions", **never reduce the existing list**.
            // ⇒ Exiting early will save you a few items this time, and the rest will be made up the next time you refresh/return to the front desk.
            //    The cost is much less than waiting in vain for 2.4 seconds each time.
            //
            // The **real** purpose of "multiple retries" (see note above) is only true if the **result is NULL**
            // ——MediaStore If not ready immediately, an empty list will be returned. In that case, retries will still continue.
            break;
          }
        } catch (e) {
          debugPrint(
            '[Z3nF113] _loadAudios querySongs attempt $attempt failed: $e',
          );
        }
      }
      songs = best;

      // Blocked folders: The system audio index cannot be excluded by directory. Audio in blocked directories is excluded by path.
      final audioExcl = _excludedFolders['Audio'] ?? const <String>[];
      if (songs != null && audioExcl.isNotEmpty) {
        songs = songs
            .where((s) => !_isPathExcluded(s.data, audioExcl))
            .toList();
      }

      // Filter deleted paths for this session: MediaStore Deleted audio will still be returned when lagging querySongs
      // If you don't filter it, "Delete Audio on Browse Page" will be resurrected repeatedly on the category page, and it can't be removed even if you refresh it manually.
      if (songs != null) songs = _stripDeletedAudios(songs);

      if (songs != null && songs.isNotEmpty) {
        // Only overwrite if the results are no less than the existing ones: background refresh (onResume) if partial results are obtained
        // (MediaStore Re-indexing), the displayed audio must not be flushed out with fewer results to cause it to "disappear".
        if (_audios.isEmpty || songs.length >= _audios.length) {
          _audios = songs;
          int audioSize = 0;
          for (final s in songs) {
            try {
              audioSize += s.size;
            } catch (_) {}
          }
          _fsCategorySizes['Audio'] = audioSize;
          // Follow up with _audios to rebuild the audio folder grouping and ensure that the "Folder" view of the category page and all items are
          // Always originate (avoids blank folder view if _audios is ready but _audioFolders is still empty).
          _audioFolders = _groupAudiosByParentDir(audios);
          final emptyData = songs.where((s) => s.data.isEmpty).length;
          debugPrint(
            '[Z3nF113] system index: audios=${songs.length}, '
            'audioFolders=${_audioFolders.length}, emptyData=$emptyData',
          );
          // Drop: used as a recovery source when "recheck failure/provider reconstruction" occurs to prevent the audio from disappearing permanently.
          await _saveAudioCache(_audios);
        } else {
          // querySongs Return partial results (less than existing): remove duplicates and merge, never reduce the existing list.
          // Part ROM/Large storage device MediaStore The audio table is not ready momentarily or only returns a subset for a long time.
          // (such as only the recorder), the whole list replacement will flush the displayed complete music into "only the recorder".
          // And once the in-memory list is lost, a refresh cannot restore it. Use merge semantics instead:
          // keep what is already shown, append newly discovered tracks from querySongs (deduplicated by path),
          // consistent with the append/merge semantics of the video and image indexes.
          final seen = <String>{
            for (final s in _audios) _normalizeMediaPath(s.data),
          };
          var added = 0;
          for (final s in songs) {
            final d = s.data;
            if (d.isEmpty) continue;
            if (seen.add(_normalizeMediaPath(d))) {
              _audios.add(s);
              added++;
            }
          }
          if (added > 0) {
            _fsCategorySizes['Audio'] = _calcAudioSize(_audios);
            _audioFolders = _groupAudiosByParentDir(audios);
            await _saveAudioCache(_audios);
          }
          debugPrint(
            '[Z3nF113] _loadAudios querySongs partial result (${songs.length})'
            ' fewer than existing (${_audios.length}); merged $added unique entries and kept the complete list',
          );
        }
      } else if (_audios.isEmpty) {
        // Still empty after multiple retries: try to restore from the disk cache (it will not disappear if it was successfully loaded).
        final restored = await _restoreAudioFromCache();
        if (!restored) {
          debugPrint('[Z3nF113] system index: audios still empty after multiple retries and no cache');
        }
      }
      // Bottom line: Whether the audio comes from querySongs or cache recovery, it is guaranteed as long as _audios is not empty
      // _fsCategorySizes['audio'] calculated. Large storage device querySongs may return empty/partial results,
      // The cache recovery branch only fills in the unfilled size of _audios - which will lead to "a quantity but no size" of audio on the category page.
      if (_audios.isNotEmpty && (_fsCategorySizes['Audio'] ?? 0) == 0) {
        _fsCategorySizes['Audio'] = _calcAudioSize(_audios);
        debugPrint(
          '[Z3nF113] _loadAudios fallback audio size calculation: '
          'count=${_audios.length}, size=${_fsCategorySizes['Audio']}',
        );
      }
      // If songs is empty but _audios already has data, the old data will be retained (not overwritten)
    } catch (e) {
      // Query fails and old data is retained: the system media library is temporarily busy (onResume common during background refresh)
      // Clearing it directly will result in "the audio disappears inexplicably after loading"
      debugPrint('[Z3nF113] _loadAudios (system index) error: $e');
    }
  }

  static const List<String> _docExtensions = [
    '.pdf',
    '.doc',
    '.docx',
    '.xls',
    '.xlsx',
    '.ppt',
    '.pptx',
    '.txt',
    '.csv',
    '.odt',
    '.ods',
    '.odp',
    '.rtf',
    '.epub',
  ];

  /// Returns "hotspot roots + maximum depth per root" for non-media scans. No longer do full
  /// recursion without depth limit on the entire tree /storage/emulated/0 (that is "after opening
  /// the application has to wait a long time to display", and scanning is often discarded when
  /// switching/background, resulting in "sometimes"). Changed to: Scan 3 layers of the main
  /// directory (to avoid the common situation of scattered files and "putting them in secondary
  /// subdirectories"), The rest of the standard/common directories are scanned in 4-layer depth.
  /// Covers most of the real documents/archives/APKs/downloads Location (including
  /// Z3nF113/Backups/Apps, tencent/MicroMsg/Download, etc.), scan volume from The whole tree is
  /// reduced to a minimum, and it is always a limited depth scan and does not perform unbounded
  /// recursion.
  Future<List<_ScanRoot>> _getUserSearchDirs() async {
    final roots = <_ScanRoot>[];
    // ===== Windows Desktop =====
    // User home directory as main root (depth 3) + standard user directory hotspot (depth 4) +
    // Non-system fixed drive letter root (depth 3). The root directory of the system disk is not scanned directly——Windows/Program
    // System directories such as Files/AppData are pruned by isolate's _isWindowsSystemDir.
    // The user data of the system disk is concentrated in the home directory, skipping the root scan can save a lot of invalid enumeration.
    if (Platform.isWindows) {
      final home = Platform.environment['USERPROFILE'] ?? '';
      if (home.isNotEmpty && Directory(home).existsSync()) {
        roots.add(_ScanRoot(home, 3));
        for (final name in const [
          'Desktop',
          'Documents',
          'Downloads',
          'Pictures',
          'Music',
          'Videos',
        ]) {
          final d = Directory('$home\\$name');
          if (d.existsSync()) roots.add(_ScanRoot(d.path, 4));
        }
      }
      final homeDrive = home.isEmpty ? '' : home.substring(0, 1).toUpperCase();
      for (var i = 0; i < 26; i++) {
        final letter = String.fromCharCode(65 + i);
        if (letter == homeDrive) continue; // The system disk has been overwritten by the main root
        try {
          final root = Directory('$letter:\\');
          if (root.existsSync()) roots.add(_ScanRoot(root.path, 3));
        } catch (_) {}
      }
      return roots;
    }
    try {
      final rootDir = Directory('/storage/emulated/0');
      if (await rootDir.exists()) {
        // Main directory depth 3: first-level, second-level subdirectories and the third-level subdirectories below them. both cover
        // The scenario where "the music file is not in a standard directory such as /Music, but the user accidentally threw it in an application directory",
        // It also covers the common situation of "files placed in secondary subdirectories" - such as APKs backed up by users.
        // `/storage/emulated/0/Z3nF113/Backups/Apps`、Receive files via WeChat
        // `/storage/emulated/0/tencent/MicroMsg/Download` etc; at depth 2 these are
        // Missing scanning (shown as "only the outermost scattered apk can be seen in the APK category"). Still depth-limited scan,
        // Without unbounded recursion, and with the 4-layer hotspot directory below, the amount of scanning is still controllable under large storage (incremental
        // It only adds one more level of list to the main directory, IO mainly comes from the hot directory).
        roots.add(const _ScanRoot('/storage/emulated/0', 3));
        // Hotspot deep scan (depth 4): Documents/archives/APKs/downloads are mostly located in these standard directories.
        const hotspots = [
          '/storage/emulated/0/Download',
          '/storage/emulated/0/Downloads',
          '/storage/emulated/0/Documents',
          '/storage/emulated/0/DCIM',
          '/storage/emulated/0/Pictures',
          '/storage/emulated/0/Movies',
          '/storage/emulated/0/Telegram',
          '/storage/emulated/0/WhatsApp',
          '/storage/emulated/0/MIUI',
          '/storage/emulated/0/cloud',
          '/storage/emulated/0/BaiduNetdisk',
          '/storage/emulated/0/QuarkDownloads',
          '/storage/emulated/0/apk',
          '/storage/emulated/0/APK',
          // The application's own backup/receiving directory (depth 4): APK backup
          // Z3nF113/Backups/Apps, vault export Z3nF113/Backups/safe, Quick Transfer inbox
          // Z3nF113/Receive are all under it, and users would expect these files to appear in the corresponding categories.
          // The cache/intermediate directory has been pruned by _kAppCacheExcludeDirs and the hidden directory is automatically skipped.
          // Therefore, this subtree is actually very small, and the cost of deep scanning is negligible.
          '/storage/emulated/0/Z3nF113',
          // Standard music/recording catalog (depth 4): on_audio_query of querySongs in section
          // ROM/On large storage devices, only the MediaStore audio table subset is returned (for example, only the recorder is left),
          // The user's music library is not indexed, resulting in "the audio disappears inexplicably after loading and cannot be restored by refreshing." file system
          // Enumeration (dart:io) is 100% reliable, and these standard directories are added to make audio and video collections scannable.
          // User music - consistent with video/picture "system index + file system supplementary merge".
          '/storage/emulated/0/Music',
          '/storage/emulated/0/Recording',
          '/storage/emulated/0/Sounds',
          '/storage/emulated/0/Ringtones',
          // Universal recording directory name (shared by multiple OEM), covering recordings/music/podcasts not included in the /Music series.
          '/storage/emulated/0/Voice Recorder',
          '/storage/emulated/0/VoiceRecorder',
          '/storage/emulated/0/Recordings',
          '/storage/emulated/0/Podcasts',
          '/storage/emulated/0/Audiobooks',
          '/storage/emulated/0/Audio',
          '/storage/emulated/0/Alarm',
          '/storage/emulated/0/Notifications',
          // Common OEM recording/music exclusive directories: The Paper OS (Xiaomi), ColorOS (OPPO),
          // MagicOS(Honor), EMUI/HarmonyOS(Huawei), etc. When the path does not exist, isolate
          // list() If an exception is thrown, it will be caught by catch, and the scanning cost is almost 0; when it exists, the recording/music will be caught directly.
          '/storage/emulated/0/MIUI/sound_recorder',
          '/storage/emulated/0/MIUI/Recorder',
          '/storage/emulated/0/MIUI/Music',
          '/storage/emulated/0/MIUI/ringtone',
          '/storage/emulated/0/ColorOS/Recorder',
          '/storage/emulated/0/ColorOS/Music',
          '/storage/emulated/0/HarmonyOS/Recorder',
          '/storage/emulated/0/Huawei/Music',
          '/storage/emulated/0/Honor/Recorder',
        ];
        for (final h in hotspots) {
          roots.add(_ScanRoot(h, 4));
        }
        return roots;
      }
    } catch (_) {}

    // Fallback: When the home directory is unavailable, only common media/document directories are scanned.
    return const [
      _ScanRoot('/storage/emulated/0/Download', 4),
      _ScanRoot('/storage/emulated/0/Downloads', 4),
      _ScanRoot('/storage/emulated/0/Documents', 4),
      _ScanRoot('/storage/emulated/0/Telegram', 4),
      _ScanRoot('/storage/emulated/0/WhatsApp', 4),
    ];
  }

  Future<void> _scanDirectoryRecursively(
    String startPath,
    bool Function(String ext) shouldInclude,
    FutureOr<void> Function(File file) onFound,
  ) async {
    final queue = <String>[startPath];
    var queueIndex = 0;
    // Periodically give up the main thread: recursive enumeration will occur under large storage devices (such as ThePaper OS mobile phone 256G+)
    // There are hundreds of thousands of entities. If the event loop is not given up in the loop, the main isolate will be full for a long time.
    // The performance is "The app freezes after opening it for a few seconds / ANR".
    var processed = 0;
    while (queueIndex < queue.length) {
      final currentPath = queue[queueIndex++];
      final dir = Directory(currentPath);
      try {
        await for (final entity in dir.list(recursive: false)) {
          if (++processed % 256 == 0) {
            await Future.delayed(Duration.zero);
          }
          try {
            if (entity is Directory) {
              final name = p.basename(entity.path);
              // Skip hidden directories, Android, and this application cache directory (to avoid remote media/thumbnail caches from being included repeatedly).
              if (!name.startsWith('.') &&
                  name != 'Android' &&
                  !_isUnderAppCacheDir(entity.path)) {
                queue.add(entity.path);
              }
            } else if (entity is File) {
              if (_isUnderAppCacheDir(entity.path)) continue;
              // Pass "valid extension (including dot, lowercase)" to filter, and ignore IM Append suffix
              // (`app.apk.1` → `.apk`), otherwise the custom path scan will miss the files sent by QQ.
              final ext = FileUtils.effectiveExtensionWithDot(entity.path);
              if (shouldInclude(ext)) {
                await onFound(entity);
              }
            }
          } catch (_) {}
        }
      } catch (_) {}
    }
  }

  static const List<String> _archiveExtensions = [
    '.zip',
    '.tar',
    '.gz',
    '.bz2',
    '.rar',
    '.7z',
  ];

  /// Shares the same list with [FileUtils.installPackageExtensions]: APK classification, icon
  /// extraction, The three places of installation and distribution must be consistent (originally,
  /// `.apkm` was missing here, resulting in `.apkm` being able to be installed but not appearing in
  /// the category).
  static const List<String> _apkExtensions = FileUtils.installPackageExtensions;

  Future<void> _refreshCustomCategoriesAndDerived() {
    final pending = _customCategoryRefreshFuture;
    if (pending != null) return pending;
    final future = _runCustomCategoryRefresh();
    _customCategoryRefreshFuture = future;
    return future.whenComplete(() {
      if (identical(_customCategoryRefreshFuture, future)) {
        _customCategoryRefreshFuture = null;
      }
    });
  }

  Future<void> _runCustomCategoryRefresh() async {
    await _scanCustomCategories();
    await _applySort();
    _rebuildFolderGroups();
    _recalcCategorySizes();
  }

  Future<void> _scanCustomCategories() async {
    // ⚠️ kind is used by the isolate version (closures cannot be passed across isolates):
    // 0=Picture (SVG+Picture) / 1=Video / 2=Audio. The semantics are exactly the same as filter below.
    final imagePaths = _customCategoryPaths['Images'] ?? [];
    _customImages = await _scanCustomPaths(
      imagePaths,
      (p) => FileUtils.isSvg(p) || FileUtils.isImage(p),
      kind: 0,
    );

    final videoPaths = _customCategoryPaths['Videos'] ?? [];
    _customVideos = await _scanCustomPaths(
      videoPaths,
      FileUtils.isVideo,
      kind: 1,
    );

    final screenshotPaths = _customCategoryPaths['Screenshots'] ?? [];
    _customScreenshots = await _scanCustomPaths(
      screenshotPaths,
      (p) => FileUtils.isSvg(p) || FileUtils.isImage(p),
      kind: 0,
    );

    final audioPaths = _customCategoryPaths['Audio'] ?? [];
    final customAudFiles = await _scanCustomPaths(
      audioPaths,
      FileUtils.isAudio,
      kind: 2,
    );
    // Only when this custom path scan does produce output (or there is no custom path configuration), press
    // Difference set strips old composition entries (900000+, clearing out the ghost of deleted files). The remote server is not
    // When the connection/local path is temporarily unreadable, _scanCustomPaths returns empty, the old logic is "strip first and then scan"
    // It will clear all the custom audios restored from the disk cache - "700+ will be displayed first at startup and then all
    // One of the root causes of disappearance. Keep the old entries when the scan is empty and wait until the next scan is successful before clearing the ghost.
    final customAudioPathSet = customAudFiles.map((f) => f.path).toSet();
    if (audioPaths.isEmpty || customAudFiles.isNotEmpty) {
      _audios.removeWhere(
        (song) => song.id >= 900000 && !customAudioPathSet.contains(song.data),
      );
    }
    final existingAudioPaths = _audios.map((s) => s.data).toSet();
    final localAudioPaths = customAudFiles
        .where(
          (f) =>
              !f.path.startsWith('remote://') &&
              !existingAudioPaths.contains(f.path),
        )
        .map((f) => f.path)
        .toList();
    final localAudioSizes = localAudioPaths.isEmpty
        ? const <int>[]
        : await compute(_fileSizesInIsolate, localAudioPaths);
    final audioSizes = <String, int>{
      for (var i = 0; i < localAudioPaths.length; i++)
        localAudioPaths[i]: localAudioSizes[i],
    };
    // The number of the new entry is incremented from the existing maximum number of 900000+ to avoid collision with the retained old entries.
    var customAudioId = 900000;
    for (final s in _audios) {
      if (s.id >= customAudioId) customAudioId = s.id + 1;
    }
    for (final file in customAudFiles) {
      if (!existingAudioPaths.contains(file.path)) {
        try {
          final fileSize = audioSizes[file.path] ?? 0;
          final fileName = file.path.startsWith('remote://')
              ? file.path.split('|').last.split('/').last
              : p.basename(file.path);
          final songMap = {
            '_id': customAudioId++,
            '_data': file.path,
            'title': fileName.contains('.')
                ? fileName.substring(0, fileName.lastIndexOf('.'))
                : fileName,
            'artist': '',
            'album': '',
            'duration': 0,
            'size': fileSize,
            'display_name': fileName,
            'display_name_wo_ext': fileName.contains('.')
                ? fileName.substring(0, fileName.lastIndexOf('.'))
                : fileName,
            'is_music': true,
          };
          _audios.add(SongModel(songMap));
        } catch (_) {}
      }
    }

    // Documents custom path scan and merge
    final docPaths = _customCategoryPaths['Documents'] ?? [];
    final customDocs = await _scanCustomPaths(
      docPaths,
      (ext) => _docExtensions.contains(ext),
      kind: 3,
    );
    final customDocPaths = customDocs.map((f) => f.path).toSet();
    _documents.removeWhere((entity) {
      final isInCustomPath = docPaths.any(
        (dir) => _isPathWithin(dir, entity.path),
      );
      return isInCustomPath && !customDocPaths.contains(entity.path);
    });
    final docPathsSeen = _documents.map((d) => d.path).toSet();
    for (final doc in customDocs) {
      if (docPathsSeen.add(doc.path)) {
        _documents.add(doc);
      }
    }

    // Archives custom path scan and merge
    final archPaths = _customCategoryPaths['Archives'] ?? [];
    final customArch = await _scanCustomPaths(
      archPaths,
      (ext) => _archiveExtensions.contains(ext),
      kind: 4,
    );
    final customArchPaths = customArch.map((f) => f.path).toSet();
    _archives.removeWhere((entity) {
      final isInCustomPath = archPaths.any(
        (dir) => _isPathWithin(dir, entity.path),
      );
      return isInCustomPath && !customArchPaths.contains(entity.path);
    });
    final archPathsSeen = _archives.map((a) => a.path).toSet();
    for (final arc in customArch) {
      if (archPathsSeen.add(arc.path)) {
        _archives.add(arc);
      }
    }

    // APKs custom path scan and merge
    final apkPaths = _customCategoryPaths['APKs'] ?? [];
    final customApks = await _scanCustomPaths(
      apkPaths,
      (ext) => _apkExtensions.contains(ext),
      kind: 5,
    );
    final customApkPaths = customApks.map((f) => f.path).toSet();
    _apks.removeWhere((entity) {
      final isInCustomPath = apkPaths.any(
        (dir) => _isPathWithin(dir, entity.path),
      );
      return isInCustomPath && !customApkPaths.contains(entity.path);
    });
    final apkPathsSeen = _apks.map((a) => a.path).toSet();
    for (final apk in customApks) {
      if (apkPathsSeen.add(apk.path)) {
        _apks.add(apk);
      }
    }

    // Downloads custom path scan and merge
    final customDlPaths = _customCategoryPaths['Download'] ?? [];
    final customDls = <File>[];
    for (final dirPath in customDlPaths) {
      if (dirPath.startsWith('remote://')) {
        // Recursive scanning of remote download paths (consistent with pictures/documents, etc., supports subdirectories).
        try {
          final remoteFiles = await _scanRemotePath(dirPath, (_) => true);
          customDls.addAll(remoteFiles);
        } catch (e) {
          debugPrint('[Z3nF113] Remote downloads scan error: $e');
        }
      } else {
        final dir = Directory(dirPath);
        if (await dir.exists()) {
          try {
            await for (final entity in dir.list(recursive: false)) {
              if (entity is File) {
                customDls.add(entity);
              }
            }
          } catch (_) {}
        }
      }
    }
    final customDlPathSet = customDls.map((f) => f.path).toSet();
    _downloads.removeWhere((entity) {
      final isInCustomPath = customDlPaths.any(
        (dir) => _isPathWithin(dir, entity.path),
      );
      return isInCustomPath && !customDlPathSet.contains(entity.path);
    });
    final dlPathsSeen = _downloads.map((d) => d.path).toSet();
    for (final dl in customDls) {
      if (dlPathsSeen.add(dl.path)) {
        _downloads.add(dl);
      }
    }

    await _cacheCustomEntitySizes([
      ..._customImages,
      ..._customVideos,
      ..._customScreenshots,
      ...customDocs,
      ...customArch,
      ...customApks,
      ...customDls,
    ]);
  }

  /// Checks whether the file path is within the given custom path range, supports local paths and
  /// `remote://` remote paths.
  static bool _isPathWithin(String customPath, String filePath) {
    if (customPath.startsWith('remote://')) {
      // Remote path prefix matching
      return filePath.startsWith('$customPath/') || filePath == customPath;
    }
    return p.isWithin(customPath, filePath);
  }

  /// Normalized paths are used for deduplication comparisons (merging consecutive slashes).
  String _normalizeMediaPath(String path) =>
      path.replaceAll(RegExp(r'/+'), '/');

  /// Custom classification path scanning.
  ///
  /// ## The meaning of [kind] (the isolate version uses integers instead of closures, and closures cannot be passed across isolates)
  /// * 0 = picture(SVG + picture)
  /// *1 = video
  /// *2 = audio
  /// *3 = document
  /// *4 = archive
  /// *5 = APK
  /// * -1 = Unknown (at this time, **do not use the isolate** and return to the old path of the main isolate)
  ///
  /// ## Why should the local path be moved to isolate (2026-11-28) Real machine test (Huawei Enjoy
  /// e20): This recursive traversal takes **1020ms** to run on the main isolate. (`[slow operation]
  /// startup load.custom categories 1020ms`), and it uses `await for` Traverse the directory stream
  /// - **Each file is a microtask, thousands of microtasks will Event loop starves**, input events
  /// are queued ⇒ behaves like "click any button twice". After moving into the isolate, the main
  /// isolate only receives results, and the traversal no longer occupies the event loop.
  ///
  /// Remote path (`remote://`)** remains in the main isolate**: it is going to the network client,
  /// And network clients cannot pass across isolates.
  Future<List<File>> _scanCustomPaths(
    List<String> paths,
    bool Function(String path) filter, {
    int kind = -1,
  }) async {
    final files = <File>[];
    final localPaths = <String>[];
    final remotePaths = <String>[];
    for (final path in paths) {
      if (path.startsWith('remote://')) {
        remotePaths.add(path);
      } else {
        localPaths.add(path);
      }
    }
    if (localPaths.isNotEmpty && kind >= 0) {
      try {
        final found = await compute(_scanCustomLocalPathsInIsolate, (
          paths: localPaths,
          kind: kind,
        ));
        files.addAll(found.map(File.new));
      } catch (_) {
        // When the isolate fails, fall back to the main isolate scan to ensure that the function is not degraded.
        for (final path in localPaths) {
          if (await Directory(path).exists()) {
            await _scanDirectoryRecursively(
              path,
              filter,
              (file) => files.add(file),
            );
          }
        }
      }
    } else {
      for (final path in localPaths) {
        if (await Directory(path).exists()) {
          await _scanDirectoryRecursively(
            path,
            filter,
            (file) => files.add(file),
          );
        }
      }
    }
    for (final path in remotePaths) {
      files.addAll(await _scanRemotePath(path, filter));
    }
    return files;
  }

  /// Scans the remote server path and returns a list of File objects with
  /// `remote://{connectionId}|{remotePath}` as the path.
  Future<List<File>> _scanRemotePath(
    String remotePathStr,
    bool Function(String path) filter,
  ) async {
    final files = <File>[];
    try {
      final uriPart = remotePathStr.substring('remote://'.length);
      final separatorIndex = uriPart.indexOf('|');
      if (separatorIndex < 0) return files;
      final connectionId = uriPart.substring(0, separatorIndex);
      final remoteBasePath = uriPart.substring(separatorIndex + 1);

      final connections = NetworkConnectionsService.getConnections();
      final conn = connections.where((c) => c.id == connectionId).firstOrNull;
      if (conn == null) return files;

      final client = FileManagerProvider.createRemoteClient(conn);
      await client.connect();

      try {
        var effectivePath = remoteBasePath;
        // For SMB keep "/" to scan all shared directories.

        await _scanRemoteDirectoryRecursively(
          client,
          effectivePath,
          filter,
          connectionId,
          (remoteFilePath, size, modified) {
            final encodedPath = 'remote://$connectionId|$remoteFilePath';
            files.add(File(encodedPath));
            _remoteFileSizes[encodedPath] = size;
            _remoteFileModified[encodedPath] = modified;
          },
        );
      } finally {
        await client.disconnect();
      }
    } catch (e) {
      debugPrint('[Z3nF113] Remote scan error: $e');
    }
    return files;
  }

  /// Recursively scan the remote directory to collect files matching the filter conditions.
  Future<void> _scanRemoteDirectoryRecursively(
    RemoteClient client,
    String path,
    bool Function(String path) filter,
    String connectionId,
    void Function(String remoteFilePath, int size, DateTime modified)
    onFileFound, {
    int depth = 0,
  }) async {
    if (depth > 5) return; // Limit recursion depth to prevent over-deep scanning
    try {
      final items = await client.listDirectory(path);
      for (final item in items) {
        if (item.isDirectory) {
          await _scanRemoteDirectoryRecursively(
            client,
            item.path,
            filter,
            connectionId,
            onFileFound,
            depth: depth + 1,
          );
        } else {
          // Consistent with local _scanDirectoryRecursively: pass "extension name (including dots, lowercase)" to filter,
          // In this way, the `(ext) => _xxExtensions.contains(ext)` of the document/archive/APK can be matched correctly.
          // (Previously, the complete file name was misrepresented, resulting in remote documents and so on never being scanned).
          // effectiveExtensionWithDot Ignored IM Append suffix (`app.apk.1` → `.apk`).
          final ext = FileUtils.effectiveExtensionWithDot(item.name);
          if (filter(ext)) {
            onFileFound(item.path, item.size, item.modified);
          }
        }
      }
    } catch (e) {
      debugPrint('[Z3nF113] Remote dir scan error at $path: $e');
    }
  }

  void addCustomCategoryPath(String category, String path) {
    if (!_customCategoryPaths.containsKey(category)) {
      _customCategoryPaths[category] = [];
    }
    if (!_customCategoryPaths[category]!.contains(path)) {
      _customCategoryPaths[category]!.add(path);
      PreferencesService.saveCustomCategoryPaths(_customCategoryPaths);
      notifyListeners();
      loadMedia(forceRefresh: true);
    }
  }

  void removeCustomCategoryPath(String category, String path) {
    if (_customCategoryPaths.containsKey(category)) {
      _customCategoryPaths[category]!.remove(path);
      PreferencesService.saveCustomCategoryPaths(_customCategoryPaths);
      notifyListeners();
      loadMedia(forceRefresh: true);
    }
  }

  void excludeDefaultCategoryPath(String category, String path) {
    if (!_excludedDefaultPaths.containsKey(category)) {
      _excludedDefaultPaths[category] = [];
    }
    if (!_excludedDefaultPaths[category]!.contains(path)) {
      _excludedDefaultPaths[category]!.add(path);
      PreferencesService.saveExcludedDefaultPaths(_excludedDefaultPaths);
      notifyListeners();
      loadMedia(forceRefresh: true);
    }
  }

  void includeDefaultCategoryPath(String category, String path) {
    if (_excludedDefaultPaths.containsKey(category)) {
      if (_excludedDefaultPaths[category]!.remove(path)) {
        PreferencesService.saveExcludedDefaultPaths(_excludedDefaultPaths);
        notifyListeners();
        loadMedia(forceRefresh: true);
      }
    }
  }

  // ---Category shielding folder: After adding, this category will no longer scan/index files in this folder ---
  void addExcludedFolder(String category, String path) {
    if (!_excludedFolders.containsKey(category)) {
      _excludedFolders[category] = [];
    }
    if (!_excludedFolders[category]!.contains(path)) {
      _excludedFolders[category]!.add(path);
      PreferencesService.saveExcludedFolders(_excludedFolders);
      notifyListeners();
      loadMedia(forceRefresh: true);
    }
  }

  void removeExcludedFolder(String category, String path) {
    if (_excludedFolders.containsKey(category)) {
      if (_excludedFolders[category]!.remove(path)) {
        PreferencesService.saveExcludedFolders(_excludedFolders);
        notifyListeners();
        loadMedia(forceRefresh: true);
      }
    }
  }

  /// Full scan of the "recent" list (**Traversal + stat are all done in isolate**).
  ///
  /// ## Why must we move into isolate (2026-11-28)
  ///
  /// Real machine test (Huawei Enjoy e20, 2026-11-28):
  /// ```
  /// [Slow operation] Start loading. Custom classification 1020ms
  /// [tap] Main thread blocked 1724ms / 2981ms
  /// [tap] Click callback 411ms late
  /// [tap] Click does not take effect: there is still no onTap callback 800ms after pressing
  /// ```
  /// The old implementation puts "traverse the entire storage + file-by-file stat" on the **main isolate**:
  /// * Traversal uses `await for` to traverse the directory stream - **Each file is a microtask**,
  /// Thousands of microtasks will starve the **event loop**, input events are queued, etc.;
  /// * stat is asynchronous IO hundreds of times, and the continuation is all run on the main isolate.
  /// ⇒ The result is that "the main thread is occupied for 1~3 seconds", during which any button must be clicked twice.
  ///
  /// Now: the main isolate is only responsible for ① listing the root directory (once `list()`,
  /// very light) and ② receiving the results; Traversal, stat, model assembly and sorting are all
  /// handed over to independent isolates.
  ///
  /// ## Semantics remain unchanged
  /// * Traversal depth, hidden directory/hidden file filtering, directory deduplication rules, file-by-file stat ——
  /// All copies of the old implementation (see [_scanRecentFilesInIsolate]).
  Future<void> _scanRecentFiles() async {
    // "Show hidden files" master switch: When turned off (default), the recent list will neither scan hidden directories nor include them.
    // Hidden files are consistent with the visibility of the browsing page; only the files starting with the dot (hidden by the system) are turned on.
    // Directories/files are included together. Previously, the hidden directory was unconditionally skipped, but the beginning of the point was unconditionally discarded.
    // files, resulting in some system hidden entries still being obtained from other sources (Downloads/Documents/Archives/Audio List)
    // Missed into "recently".
    final showHidden = PreferencesService.getShowHiddenFiles();

    // ① The first-level subdirectory of the root directory (excluding hidden directories / Android / Windows system directories /
    //    This application cache directory) - once `list()`, very light, stay in the main isolate.
    final pathsToScan = <String>[];
    final rootDir = Directory(
      Platform.isWindows
          ? (Platform.environment['USERPROFILE'] ?? '')
          : '/storage/emulated/0',
    );
    if (rootDir.path.isNotEmpty && await rootDir.exists()) {
      try {
        final rootEntities = await rootDir.list(recursive: false).toList();
        for (final entity in rootEntities) {
          if (entity is Directory) {
            final name = p.basename(entity.path);
            final hiddenDir = name.startsWith('.');
            if ((!hiddenDir || showHidden) &&
                name != 'Android' &&
                !_isWindowsSystemDir(name) &&
                !_isUnderAppCacheDir(entity.path)) {
              pathsToScan.add(entity.path);
            }
          }
        }
        pathsToScan.addAll([
          '/storage/emulated/0/Android/media',
          '/storage/emulated/0/Download',
          '/storage/emulated/0/Documents',
        ]);
      } catch (_) {}
    }

    // ② The file paths in each category list: also handed over to isolate to remove duplicates + stat,
    //    Prevent the main isolate from running another round of stat.
    final extraPaths = <String>[
      ..._downloads.map((e) => e.path),
      ..._documents.map((e) => e.path),
      ..._archives.map((e) => e.path),
      ..._apks.map((e) => e.path),
      ..._audios.map((s) => s.data).where((p) => p.isNotEmpty),
    ];

    final items = await compute(_scanRecentFilesInIsolate, (
      pathsToScan: pathsToScan,
      extraPaths: extraPaths,
      showHidden: showHidden,
    ));
    _recentFiles = items;
  }

  /// "Recent" list traversal + file-by-file stat (**executed in isolate**).
  ///
  /// Semantics are aligned line by line with the old main isolate implementation:
  /// * Traverse the **direct sub-items** of each directory to be scanned, and expand another layer** to the ** sub-directories;
  /// * `expandedDirs` (a directory with expanded subkeys) itself does not appear as an entry;
  /// * When "Show Hidden Files" is turned off, files beginning with the click and entries containing hidden segments in the path will be removed;
  /// * Get size/modified file-by-file stat.
  @pragma('vm:entry-point')
  static Future<List<FileItemModel>> _scanRecentFilesInIsolate(
    ({List<String> pathsToScan, List<String> extraPaths, bool showHidden}) req,
  ) async {
    final seen = <String>{};
    final files = <String>[];

    for (final path in req.pathsToScan) {
      try {
        final dir = Directory(path);
        if (!await dir.exists()) continue;
        final entities = await dir.list(recursive: false).toList();
        for (final entity in entities) {
          if (!seen.add(entity.path)) continue;
          if (entity is Directory) {
            if (req.showHidden || !p.basename(entity.path).startsWith('.')) {
              try {
                final sub = await entity.list(recursive: false).toList();
                for (final s in sub) {
                  if (seen.add(s.path)) files.add(s.path);
                }
              } catch (_) {}
            }
          } else {
            files.add(entity.path);
          }
        }
      } catch (_) {}
    }

    // Files in each category list (download/document/archive/APK/audio) are also included and deduplicated.
    for (final p in req.extraPaths) {
      if (p.isEmpty) continue;
      if (seen.add(p)) files.add(p);
    }

    // Hidden file filtering: starting with a dot, or any section of the path starting with a dot (system hidden directory).
    final visible = <String>[];
    for (final f in files) {
      if (!req.showHidden) {
        final name = p.basename(f);
        if (name.startsWith('.') || _hasHiddenSegment(f)) continue;
      }
      visible.add(f);
    }

    // File-by-file stat: batch + inter-batch event loop (also within isolate, I/O is smoother and
    // Peak memory is lower).
    final items = <FileItemModel>[];
    const batchSize = 200;
    for (var start = 0; start < visible.length; start += batchSize) {
      final end = start + batchSize < visible.length
          ? start + batchSize
          : visible.length;
      final chunk = visible.sublist(start, end);
      final stats = await Future.wait(
        chunk.map((f) async {
          try {
            final st = await File(f).stat();
            return (size: st.size, ms: st.modified.millisecondsSinceEpoch);
          } catch (_) {
            return (size: -1, ms: 0);
          }
        }),
      );
      for (var i = 0; i < chunk.length; i++) {
        if (stats[i].size < 0) continue; // File disappeared/inaccessible
        final path = chunk[i];
        items.add(
          FileItemModel(
            entity: File(path),
            name: p.basename(path),
            path: path,
            isDirectory: false,
            size: stats[i].size,
            modified: DateTime.fromMillisecondsSinceEpoch(stats[i].ms),
          ),
        );
      }
      await Future<void>.delayed(Duration.zero);
    }
    items.sort((a, b) => b.modified.compareTo(a.modified));
    return items;
  }

  /// Recursive scanning of custom classification paths (**executed within isolate**).
  ///
  /// ## Why must we move into isolate (2026-11-28) Real machine test (Huawei Enjoy e20): This
  /// recursive traversal takes **1020ms** on the main isolate (`[slow operation] startup
  /// load.custom categories 1020ms`). It uses `await for` traversal Directory stream - **Each file
  /// is a microtask**, thousands of microtasks will starve the **event loop**, Input events are
  /// queued in the queue ⇒ Appears as "click any button twice".
  ///
  /// ## [kind]
  /// * 0 = picture(SVG + picture)
  /// *1 = video
  /// *2 = audio
  /// *3 = document
  /// *4 = archive
  /// *5 = APK
  ///
  /// Closures cannot be passed across isolates, so integer types are used instead of filter
  /// closures here; The judgment still uses the same set of [FileUtils] functions and the same set
  /// of extension calibers (`effectiveExtensionWithDot`, exactly the same as the old
  /// implementation).
  @pragma('vm:entry-point')
  static Future<List<String>> _scanCustomLocalPathsInIsolate(
    ({List<String> paths, int kind}) req,
  ) async {
    final out = <String>[];
    for (final start in req.paths) {
      final queue = <String>[start];
      var queueIndex = 0;
      while (queueIndex < queue.length) {
        final current = queue[queueIndex++];
        try {
          await for (final entity in Directory(
            current,
          ).list(recursive: false)) {
            try {
              if (entity is Directory) {
                final name = p.basename(entity.path);
                // Skip hidden directories, Android, and this application cache directory (to avoid remote media/thumbnail caches from being included repeatedly).
                if (!name.startsWith('.') &&
                    name != 'Android' &&
                    !_isUnderAppCacheDir(entity.path)) {
                  queue.add(entity.path);
                }
              } else if (entity is File) {
                if (_isUnderAppCacheDir(entity.path)) continue;
                // Pass "valid extension (including dot, lowercase)" and ignore IM append suffix
                // (`app.apk.1` → `.apk`), otherwise the custom path scan will miss the files sent by QQ.
                final ext = FileUtils.effectiveExtensionWithDot(entity.path);
                if (_matchesCustomKind(req.kind, ext)) out.add(entity.path);
              }
            } catch (_) {}
          }
        } catch (_) {}
      }
    }
    return out;
  }

  /// Extension determination for custom categories (**completely consistent with the old
  /// implementation semantics of the main isolate**).
  //See [_scanCustomLocalPathsInIsolate] for /kind semantics.
  /// 3/4/5 uses the three **static** extension lists in this class - static constants can be used
  /// directly in When reading in isolate, there is no need to pass closures across boundaries.
  static bool _matchesCustomKind(int kind, String ext) {
    switch (kind) {
      case 0:
        return FileUtils.isSvg(ext) || FileUtils.isImage(ext);
      case 1:
        return FileUtils.isVideo(ext);
      case 2:
        return FileUtils.isAudio(ext);
      case 3:
        return _docExtensions.contains(ext);
      case 4:
        return _archiveExtensions.contains(ext);
      case 5:
        return _apkExtensions.contains(ext);
      default:
        return true;
    }
  }

  /// Any section in the path starting with a dot (system hidden directory) is considered a hidden
  /// path. Only used for "recent" list filtering, skipping partition roots (`/`, `C:\`, empty
  /// segments).
  static bool _hasHiddenSegment(String path) {
    for (final seg in p.split(path)) {
      if (seg == '/' || seg == '\\' || seg.isEmpty) continue;
      if (seg.length > 1 && seg.endsWith(':')) continue;
      if (seg.startsWith('.')) return true;
    }
    return false;
  }

  /// Rebuild the "Recent" list after the "Show Hidden Files" switch is changed (no need to rescan
  /// the entire database).
  Future<void> refreshRecentFilesForHiddenSetting() async {
    try {
      await _scanRecentFiles();
      notifyListeners();
    } catch (_) {}
  }

  Future<void> setSortOrder(MediaSortOrder order, {String? category}) async {
    if (category != null) {
      _categorySortOrders[category] = order;
      await PreferencesService.saveCategorySortOrder(category, order.name);
      // Clear the getter cache for this category, forcing a reordering
      _clearCategoryCache(category);
    } else {
      _sortOrder = order;
      await _applySort();
    }
    notifyListeners();
  }

  /// Clear the getter cache for the specified category (called when sorting/exclude changes).
  void _clearCategoryCache(String category) {
    switch (category) {
      case 'Images':
        _imagesOut = null;
        _imagesStamp = 0;
        break;
      case 'Videos':
        _videosOut = null;
        _videosStamp = 0;
        break;
      case 'Screenshots':
        _shotsOut = null;
        _shotsStamp = 0;
        break;
    }
  }

  /// Batch preload the file metadata really needed for sorting to avoid comparator synchronization
  /// stat. Execute in batches and only read missing fields: sorting by date no longer traverses all
  /// files to get size.
  Future<Map<String, ({int size, DateTime modified})>> _preloadStats(
    List<FileSystemEntity> entities, {
    required bool needDate,
    required bool needSize,
  }) async {
    final map = <String, ({int size, DateTime modified})>{};
    if (!needDate && !needSize) return map;
    final pending = <FileSystemEntity>[];
    for (final e in entities) {
      if (e.path.startsWith('remote://')) {
        final modified = _remoteFileModified[e.path];
        final size = _remoteFileSizes[e.path];
        if (modified != null) _mtimeCache[e.path] = modified;
        if (size != null) _sizeCache[e.path] = size;
        map[e.path] = (
          size: size ?? 0,
          modified: modified ?? DateTime.fromMillisecondsSinceEpoch(0),
        );
        continue;
      }
      final indexedDate = _nonMediaDates[e.path];
      final modified =
          _mtimeCache[e.path] ??
          (indexedDate == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(indexedDate));
      final indexedSize = _sizeCache[e.path] ?? _nonMediaSizes[e.path];
      final size = indexedSize != null && indexedSize >= 0 ? indexedSize : null;
      if ((!needDate || modified != null) && (!needSize || size != null)) {
        if (modified != null) _mtimeCache[e.path] = modified;
        if (size != null) _sizeCache[e.path] = size;
        map[e.path] = (
          size: size ?? 0,
          modified: modified ?? DateTime.fromMillisecondsSinceEpoch(0),
        );
      } else {
        pending.add(e);
      }
    }
    const batch = 200;
    for (var i = 0; i < pending.length; i += batch) {
      final end = i + batch < pending.length ? i + batch : pending.length;
      final chunk = pending.sublist(i, end);
      await Future.wait(
        chunk.map((e) async {
          try {
            final stat = await File(e.path).stat();
            _mtimeCache[e.path] = stat.modified;
            _sizeCache[e.path] = stat.size;
            map[e.path] = (size: stat.size, modified: stat.modified);
          } catch (_) {}
        }),
      );
      await Future<void>.delayed(Duration.zero);
    }
    return map;
  }

  Future<void> _applySort() async {
    final stats = <String, ({int size, DateTime modified})>{};
    bool needsDate(MediaSortOrder order) =>
        order == MediaSortOrder.newest ||
        order == MediaSortOrder.newestGrouped ||
        order == MediaSortOrder.dateWise ||
        order == MediaSortOrder.oldest ||
        order == MediaSortOrder.oldestGrouped;
    bool needsSize(MediaSortOrder order) =>
        order == MediaSortOrder.sizeLargest ||
        order == MediaSortOrder.sizeSmallest;

    Future<void> preloadCategory(
      String category,
      List<FileSystemEntity> list,
    ) async {
      final order = getSortOrderForCategory(category);
      stats.addAll(
        await _preloadStats(
          list,
          needDate: needsDate(order) || needsDate(_sortOrder),
          needSize: needsSize(order) || needsSize(_sortOrder),
        ),
      );
    }

    await preloadCategory('Images', _images);
    await preloadCategory('Images', _customImages);
    await preloadCategory('Videos', _videos);
    await preloadCategory('Videos', _customVideos);
    await preloadCategory('Screenshots', _screenshots);
    await preloadCategory('Screenshots', _customScreenshots);
    await preloadCategory('Documents', _documents);
    await preloadCategory('Archives', _archives);
    await preloadCategory('Download', _downloads);
    await preloadCategory('APKs', _apks);

    final audioOrder = getSortOrderForCategory('Audio');
    if (needsDate(audioOrder) || needsDate(_sortOrder)) {
      final audioPaths = _audios
          .map((a) => a.data)
          .where((p) => p.isNotEmpty)
          .map(File.new)
          .toList();
      stats.addAll(
        await _preloadStats(audioPaths, needDate: true, needSize: false),
      );
    }

    // Decoration sorting: The sort key (int) is only taken once for each item, and the comparator degenerates to int.compareTo.
    // The old comparator does two string hash map searches for + DateTime.compareTo for each comparison,
    // Tens of thousands of items × 8 lists are all in the main isolate, which is a hotspot for loading/sorting of category pages.
    // stat missing entry keys take 0 (sorted by smallest/oldest participation; old implementation returned 0 for equality,
    // The location is equally undefined, only rare entries where stat fails are affected).
    void sortByKey<T>(List<T> list, int Function(T) keyOf, bool ascending) {
      if (list.length < 2) return;
      final keyed = list.map((e) => (e: e, key: keyOf(e))).toList();
      keyed.sort(
        (a, b) => ascending ? a.key.compareTo(b.key) : b.key.compareTo(a.key),
      );
      for (var i = 0; i < list.length; i++) {
        list[i] = keyed[i].e;
      }
    }

    final isOldest =
        _sortOrder == MediaSortOrder.oldest ||
        _sortOrder == MediaSortOrder.oldestGrouped;
    final isSmallest = _sortOrder == MediaSortOrder.sizeSmallest;
    final isSizeSort = isSmallest || _sortOrder == MediaSortOrder.sizeLargest;

    int dateKeyOf(String path) =>
        stats[path]?.modified.millisecondsSinceEpoch ?? 0;
    int sizeKeyOf(String path) => stats[path]?.size ?? 0;

    if (_sortOrder == MediaSortOrder.newest ||
        _sortOrder == MediaSortOrder.newestGrouped ||
        _sortOrder == MediaSortOrder.dateWise ||
        _sortOrder == MediaSortOrder.oldest ||
        _sortOrder == MediaSortOrder.oldestGrouped) {
      sortByKey(_images, (e) => dateKeyOf(e.path), isOldest);
      sortByKey(_videos, (e) => dateKeyOf(e.path), isOldest);
      sortByKey(_screenshots, (e) => dateKeyOf(e.path), isOldest);
      sortByKey(_audios, (a) => dateKeyOf(a.data), isOldest);
    } else if (isSizeSort) {
      sortByKey(_images, (e) => sizeKeyOf(e.path), isSmallest);
      sortByKey(_videos, (e) => sizeKeyOf(e.path), isSmallest);
      sortByKey(_screenshots, (e) => sizeKeyOf(e.path), isSmallest);
      sortByKey(_audios, (a) => a.size, isSmallest);
    }

    int fileKey(FileSystemEntity e) =>
        isSizeSort ? sizeKeyOf(e.path) : dateKeyOf(e.path);
    final fileAscending = isSizeSort ? isSmallest : isOldest;

    sortByKey(_documents, fileKey, fileAscending);
    sortByKey(_archives, fileKey, fileAscending);
    sortByKey(_downloads, fileKey, fileAscending);
    sortByKey(_apks, fileKey, fileAscending);
  }

  Future<void> deleteMediaItems({
    required List<String> filePaths,
    List<String>? assetIds,
    bool? toTrash,
  }) async {
    // Register this session to delete the blacklist: MediaStore/The system index is lagging, refreshing (querySongs) will
    // The audio that was just deleted was brought back again, resulting in "deleted and reappeared". Same origin as pruneDeletedMediaPaths
    // Double insurance - if the caller misses prune, it will not be resurrected.
    for (final p in filePaths) {
      if (p.isNotEmpty) _deletedMediaPaths.add(_normalizeMediaPath(p));
    }
    while (_deletedMediaPaths.length > _kDeletedMediaPathsCap) {
      _deletedMediaPaths.remove(_deletedMediaPaths.first);
    }
    for (final path in filePaths) {
      try {
        if (toTrash == true) {
          // In the deletion confirmation pop-up window, check "Move to Recycle Bin": Move to the application recycle bin directory and register the index
          // (Ordinary media files are in public storage, no root escalation is required).
          await RecycleBinService.moveToTrash(path);
        } else {
          final f = File(path);
          if (await f.exists()) {
            await f.delete();
          }
        }
      } catch (_) {}
    }

    // Local List Optimization - instant updates without full-disk scans
    if (filePaths.isNotEmpty) {
      _images.removeWhere((item) => filePaths.contains(item.path));
      _videos.removeWhere((item) => filePaths.contains(item.path));
      _screenshots.removeWhere((item) => filePaths.contains(item.path));

      _customImages.removeWhere((item) => filePaths.contains(item.path));
      _customVideos.removeWhere((item) => filePaths.contains(item.path));
      _customScreenshots.removeWhere((item) => filePaths.contains(item.path));

      _audios.removeWhere((item) => filePaths.contains(item.data));
      _documents.removeWhere((item) => filePaths.contains(item.path));
      _archives.removeWhere((item) => filePaths.contains(item.path));
      _downloads.removeWhere((item) => filePaths.contains(item.path));
      _apks.removeWhere((item) => filePaths.contains(item.path));
    }

    // Update Counts and Cache
    PreferencesService.saveCategoryCount('Images', images.length);
    PreferencesService.saveCategoryCount('Videos', videos.length);
    PreferencesService.saveCategoryCount('Audio', audios.length);
    _saveNonMediaCategoryCounts();
    PreferencesService.saveCategoryCount('Screenshots', screenshots.length);
    _recalcCategorySizes();

    await _saveCache();
    notifyListeners();
  }

  // ===================== Residue cleaning after deletion =====================
  // After deleting files from other applications or browsing pages, the media list (_images/_videos/_screenshots/_audios)
  // The deleted path is still held, and the category page displays a "blank icon". The following two methods cover respectively:
  //  - pruneDeletedMediaPaths: Immediate removal of known deleted paths (deletion on the browsing page/in this application).
  //  - pruneDeletedMedia: Full cropping based on existence (other applications are deleted, MediaStore is not updated immediately).

  /// Instant removal from media list by known removal path (no existence check required). [paths]
  /// is the file system path of the deleted file; audio is matched by SongModel.data. Process four
  /// non-media categories (documents/archives/downloads/APKs) at the same time to prevent blank
  /// icons from remaining on the category page after the browsing page is deleted.
  void pruneDeletedMediaPaths(List<String> paths) {
    if (paths.isEmpty) return;
    final set = paths.where((p) => p.isNotEmpty).toSet();
    if (set.isEmpty) return;
    // Record deletion path: MediaStore / When the system index lags behind, subsequent refreshes will bring back the deleted entries.
    // (The audio is especially obvious - querySongs will briefly return deleted files), so register the blacklist here,
    // All subsequent audio merge/restore points filter it to ensure that "deleted means deleted."
    for (final pth in set) {
      _deletedMediaPaths.add(_normalizeMediaPath(pth));
    }
    while (_deletedMediaPaths.length > _kDeletedMediaPathsCap) {
      _deletedMediaPaths.remove(_deletedMediaPaths.first);
    }
    final before =
        _images.length +
        _videos.length +
        _screenshots.length +
        _audios.length +
        _documents.length +
        _archives.length +
        _downloads.length +
        _apks.length;
    _images.removeWhere((e) => set.contains(e.path));
    _videos.removeWhere((e) => set.contains(e.path));
    _screenshots.removeWhere((e) => set.contains(e.path));
    _customImages.removeWhere((e) => set.contains(e.path));
    _customVideos.removeWhere((e) => set.contains(e.path));
    _customScreenshots.removeWhere((e) => set.contains(e.path));
    _audios.removeWhere((e) => set.contains(e.data));
    _audioFolders = _groupAudiosByParentDir(audios);
    _documents.removeWhere((e) => set.contains(e.path));
    _archives.removeWhere((e) => set.contains(e.path));
    _downloads.removeWhere((e) => set.contains(e.path));
    _apks.removeWhere((e) => set.contains(e.path));
    final after =
        _images.length +
        _videos.length +
        _screenshots.length +
        _audios.length +
        _documents.length +
        _archives.length +
        _downloads.length +
        _apks.length;
    if (before != after) {
      _recalcCategorySizes();
      PreferencesService.saveCategoryCount('Images', images.length);
      PreferencesService.saveCategoryCount('Videos', videos.length);
      PreferencesService.saveCategoryCount('Audio', audios.length);
      PreferencesService.saveCategoryCount('Screenshots', screenshots.length);
      _saveNonMediaCategoryCounts();
      notifyListeners();
    }
  }

  /// Removes media entries whose underlying file no longer exists (the blank icon that remains
  /// after he applies the deletion). The existence check is completed in isolate to prevent the
  /// main thread from blocking massive media one by one existsSync UI. Covers four categories of
  /// non-media at the same time (document/archive/download/APK).
  Future<void> pruneDeletedMedia() async {
    try {
      // Four categories: pictures/videos/screenshots/non-media: the paths are all from the file system enumeration visible to the app.
      // existsSync If it is not reachable, it will be deleted and cropped directly.
      final all = <String>{
        ..._images.map((e) => e.path),
        ..._videos.map((e) => e.path),
        ..._screenshots.map((e) => e.path),
        ..._documents.map((e) => e.path),
        ..._archives.map((e) => e.path),
        ..._downloads.map((e) => e.path),
        ..._apks.map((e) => e.path),
      };
      if (all.isNotEmpty) {
        // A stat simultaneously determines "no longer exists", "0 bytes occupied" and "real number of bytes"
        // (See _pruneNonMediaInIsolate) to avoid multiple rounds of isolate traversal on the same batch of paths.
        final paths = all.toList();
        final res = await compute(_pruneNonMediaInIsolate, paths);
        if (res.gone.isNotEmpty) pruneDeletedMediaPaths(res.gone);
        // Write back the index size cache with the actual number of bytes: This allows the category getter to filter out unseen data by 0 bytes
        // After downloading the placeholder file, the stale index of "index report 0 but the file actually has content" is also corrected.
        // (Otherwise, normal files will be filtered by mistake). -1 (cannot be read this time) does not write back and retains the original value of the index.
        if (res.sizes.length == paths.length) {
          for (var i = 0; i < paths.length; i++) {
            final len = res.sizes[i];
            if (len >= 0) _nonMediaSizes[paths[i]] = len;
          }
        }
        if (res.empty.isNotEmpty) {
          debugPrint(
            '[Z3nF113] pruneDeletedMedia: marked 0-byte placeholder files '
            '${res.empty.length} entries (removed ${res.gone.length} missing entries)',
          );
        }
      }
      // Audio: MediaStore/querySongs On some devices, deleted files (mostly deleted by other applications/computers,
      // (The media library has not been rescanned) old entries are always brought back, appearing as "empty audio" on the category page - open the directory where it is located
      // There is no file, it is refreshed and resurrected after being deleted from the list. Previously, I was worried about misjudgment of existsSync under scope storage.
      // The entire category is skipped; it is changed to the "parent directory cover-up" strategy (the parent directory is accessible but the file is missing).
      // See _pruneAudiosInIsolate), the risk of misjudgment is consistent with other classifications.
      final audioPaths = <String>{
        for (final s in _audios)
          if (s.data.isNotEmpty) s.data,
      };
      if (audioPaths.isNotEmpty) {
        final audioRes = await compute(
          _pruneAudiosInIsolate,
          audioPaths.toList(),
        );
        if (audioRes.gone.isNotEmpty) {
          debugPrint(
            '[Z3nF113] pruneDeletedMedia: pruned missing audio '
            '${audioRes.gone.length} entries (stale MediaStore entries)',
          );
          pruneDeletedMediaPaths(audioRes.gone);
        }
        // 0-byte empty audio (the list shows 0 B, no content when clicked, deleted and refreshed and reappeared): This judgment
        // Result **Overall replacement** (not accumulation) - the file is automatically restored to display after it is completed/replaced with valid audio,
        // It will not be permanently filtered because of a misjudgment.
        _emptyAudioPaths
          ..clear()
          ..addAll(audioRes.empty);
        if (audioRes.empty.isNotEmpty) {
          debugPrint(
            '[Z3nF113] pruneDeletedMedia: marked 0-byte empty audio '
            '${audioRes.empty.length} entries',
          );
        }
      }
    } catch (e) {
      debugPrint('[Z3nF113] pruneDeletedMedia error: $e');
    }
  }
}
