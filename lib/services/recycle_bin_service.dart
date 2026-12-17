import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;
import '../core/restricted_path_variant.dart';
import 'root_shizuku_service.dart';

class RecycleBinItem {
  final String id;
  final String originalPath;
  final String name;
  final DateTime deletedAt;
  final int size;
  final bool isDirectory;

  RecycleBinItem({
    required this.id,
    required this.originalPath,
    required this.name,
    required this.deletedAt,
    required this.size,
    required this.isDirectory,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'originalPath': originalPath,
        'name': name,
        'deletedAt': deletedAt.toIso8601String(),
        'size': size,
        'isDirectory': isDirectory,
      };

  factory RecycleBinItem.fromJson(Map<String, dynamic> json) => RecycleBinItem(
        id: json['id'],
        originalPath: json['originalPath'],
        name: json['name'],
        deletedAt: DateTime.parse(json['deletedAt']),
        size: json['size'] ?? 0,
        isDirectory: json['isDirectory'] ?? false,
      );
}

class RecycleBinService {
  static SharedPreferences? _prefs;
  static const String _keyRecycleBinItems = 'recycle_bin_items';
  static const String _keyEnableRecycleBin = 'enable_recycle_bin';
  static const String _keyRecycleBinAutoDeleteDays = 'recycle_bin_auto_delete_days';

  static const String trashDirectoryPath = '/storage/emulated/0/.nfile_trash';

  static List<RecycleBinItem> _trashItems = [];

  static Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    final list = _prefs?.getStringList(_keyRecycleBinItems) ?? [];
    // Put jsonDecode into isolate one by one: when there are many entries in the recycle bin (hundreds of long paths JSON),
    // Serial parsing on UI isolate will delay the interactive time after starting the first frame by a large amount——
    // issue #75 (main isolate CPU 5.8s within 10s of cold start → input 5s timeout ANR)
    // Start one of the path offload items.
    _trashItems = await compute(_parseTrashItemsIsolate, list);

    // Automatically trigger background cleanup of expired items on launch
    await autoCleanupExpired();
  }

  /// Isolate top-level entry: parse the recycle bin metadata JSON list.
  static List<RecycleBinItem> _parseTrashItemsIsolate(List<String> list) {
    return list
        .map(
          (itemStr) => RecycleBinItem.fromJson(
            jsonDecode(itemStr) as Map<String, dynamic>,
          ),
        )
        .toList();
  }

  static bool isEnabled() {
    return _prefs?.getBool(_keyEnableRecycleBin) ?? false;
  }

  static Future<void> setEnabled(bool enabled) async {
    await _prefs?.setBool(_keyEnableRecycleBin, enabled);
  }

  static int getAutoDeleteDays() {
    return _prefs?.getInt(_keyRecycleBinAutoDeleteDays) ?? 30; // default 30 days
  }

  static Future<void> setAutoDeleteDays(int days) async {
    await _prefs?.setInt(_keyRecycleBinAutoDeleteDays, days);
  }

  static List<RecycleBinItem> getTrashItems() {
    // Return sorted by deletion date descending (newest first)
    _trashItems.sort((a, b) => b.deletedAt.compareTo(a.deletedAt));
    return _trashItems;
  }

  static Future<void> moveToTrash(String path, {bool useRoot = false}) async {
    // Ensure trash directory exists
    final trashDir = Directory(trashDirectoryPath);
    if (!trashDir.existsSync()) {
      trashDir.createSync(recursive: true);
    }

    final id = DateTime.now().millisecondsSinceEpoch.toString();
    final trashPath = p.join(trashDirectoryPath, id);

    // ⚠️ Restricted paths (Android/{data,obb} for other apps) **Never** use Dart IO probe types first:
    // The stat of the app process will be rejected by FUSE and throw `PathAccessException: Exists failed
    // (errno 13)`, the subsequent shell/variant bypass branch has no chance to execute at all - this is exactly
    // The direct reason for "Deletion will fail after entering Android/data" (real machine feedback).
    // Type determination is changed to go through the shell → zero-width variant channel; and no pre-check of "throw if not exists" is done.
    // (Restricted paths are inherently unreachable by stat, and failures are uniformly exposed by the movement results below).
    final isRestricted = _isRestrictedStoragePath(path);

    bool isDirectory = false;
    int size = 0;
    if (isRestricted) {
      isDirectory = await _restrictedIsDirectory(path, useRoot: useRoot);
      size = await _restrictedSize(path, useRoot: useRoot, isDirectory: isDirectory);
    } else {
      final fileExists = File(path).existsSync();
      final dirExists = Directory(path).existsSync();
      isDirectory = dirExists;
      if (!fileExists && !dirExists) {
        throw Exception("Source file/folder does not exist: $path");
      }
      // The volume is only used for recycle bin list display (recycle_bin_screen.dart:394/691).
      // ⚠️ The directory size **cannot** be traversed synchronously before moving: Telegram caches tens of thousands of small files at every turn.
      // Once dir.list(recursive:true) + every file lengthSync() will delete the entire action
      // Blocked (can take tens of seconds); and restricted directory (Android/data of other applications) Dart IO
      // The content cannot be read at all, and the traversal value is always 0. The directory will always be changed to be calculated in the background after the move is completed.
      if (!isDirectory) {
        try {
          size = File(path).lengthSync();
        } catch (_) {}
      }
    }

    // Move to trash using standard rename/move or Shizuku/root move-copy-delete
    if (isRestricted) {
      // ⚠️ Must be **move**, not copy + delete (the same as file_manager_provider.pasteFile
      // Consistent with the established conventions of 7650-7668): In the same file system, `mv` only changes metadata, and the same applies to 1.2GB
      // Millisecond level; while `cp -r` will actually read 1.2GB + write 1.2GB (≈2.4GB I/O ⇒ about 1 minute).
      // The old implementation uses copy + delete - this is the root cause of "it takes 1 minute to delete the Telegram folder".
      //
      // Channels are tried in sequence (covering various ROM / permission modes):
      // ① shell `mv` - when root/Shizuku is present, it has permissions on both the underlying path and the FUSE path;
      // ② Standard path rename(2) - FUSE of part ROM only blocks stat but allows rename.
      // The same volume is still a pure metadata operation (File.rename is also valid for directories, both are rename(2));
      // ③ Zero-width variant path rename - in "direct access without authorization" mode (without root/Shizuku),
      // The app process bypasses the path string matching of FUSE through the variant path;
      // ④ shell copy+delete → variant copy + variant delete (last level rollback).
      bool moved = false;
      try {
        await RootShizukuService.moveItem(path, trashPath, useRoot: useRoot);
        moved = true;
      } catch (e) {
        debugPrint('[RecycleBin] Restricted path moveItem failed, try standard rename: $e');
      }
      if (!moved) {
        try {
          await File(path).rename(trashPath);
          moved = true;
          debugPrint('[RecycleBin] Restricted path successfully moved to recycle bin via standard rename');
        } catch (e) {
          debugPrint('[RecycleBin] Restricted path standard rename failed, try variant rename: $e');
        }
      }
      if (!moved) {
        moved = await tryRenameViaRestrictedVariants(path, trashPath);
        if (moved) debugPrint('[RecycleBin] The restricted path was successfully moved to the recycle bin via variant rename.');
      }
      if (!moved) {
        try {
          await RootShizukuService.copyItem(path, trashPath, useRoot: useRoot);
          await RootShizukuService.deleteItem(path, useRoot: useRoot);
          moved = true;
        } catch (e) {
          debugPrint('[RecycleBin] Restricted path shell copy+delete failed, try variant copy: $e');
        }
      }
      if (!moved) {
        final copied = await tryCopyTreeViaRestrictedVariants(path, trashPath);
        if (copied) {
          if (await tryDeleteViaRestrictedVariants(path)) {
            moved = true;
          } else {
            // The copy has been placed but the source cannot be deleted: remove the copy to avoid "there is a copy in the recycle bin but the original location is still there"
            // Causing false deletions and doubling the space. Cannot remove or register the entry (prefer to report an error).
            await _removeTrashEntry(trashPath);
          }
        }
      }
      if (!moved) {
        throw Exception('Move to trash failed (restricted path): $path');
      }
    } else {
      try {
        if (isDirectory) {
          await Directory(path).rename(trashPath);
        } else {
          await File(path).rename(trashPath);
        }
      } catch (e) {
        // rename failed (across volumes EXDEV/permissions/path too long): try shell `mv` first (with root/Shizuku
        // The same volume is still a metadata operation), and finally the copy + delete that actually needs to move bytes is rolled back.
        bool moved = false;
        try {
          await RootShizukuService.moveItem(path, trashPath, useRoot: useRoot);
          moved = true;
        } catch (e2) {
          debugPrint('[RecycleBin] rename fails and moveItem also fails, fallback text+delete: $e2');
        }
        if (!moved) {
          if (isDirectory) {
            await _copyDirectory(path, trashPath);
            await Directory(path).delete(recursive: true);
          } else {
            await File(path).copy(trashPath);
            await File(path).delete();
          }
        }
      }
    }

    // Add metadata entry
    final newItem = RecycleBinItem(
      id: id,
      originalPath: path,
      name: p.basename(path),
      deletedAt: DateTime.now(),
      size: size,
      isDirectory: isDirectory,
    );
    _trashItems.add(newItem);
    await _saveToPrefs();

    // Directory volume background compensation: the target has been moved and deletion returns are no longer blocked (only affects the volume display in the recycle bin list).
    if (isDirectory) {
      unawaited(_backfillDirectorySize(newItem));
    }
  }

  static Future<void> restoreItem(RecycleBinItem item, {bool useRoot = false}) async {
    final trashPath = p.join(trashDirectoryPath, item.id);
    final destPath = item.originalPath;

    final isRestricted = _isRestrictedStoragePath(destPath);

    // Ensure parent directory exists
    // ⚠️ The parent directory of the restricted path is also not statable (the app process stat is rejected by FUSE →
    // PathAccessException), you must skip the existence check of Dart IO and hand it directly to the following
    // shell/variant channel; the parent directory is already there (from where the entry was originally moved).
    if (!isRestricted) {
      final parentDir = Directory(p.dirname(destPath));
      if (!parentDir.existsSync()) {
        parentDir.createSync(recursive: true);
      }
    }

    if (isRestricted) {
      // The same as moveToTrash: give priority to the atom `mv` (only metadata is changed in the same volume), and fall back to copy + delete only if it fails.
      bool moved = false;
      try {
        await RootShizukuService.moveItem(trashPath, destPath, useRoot: useRoot);
        moved = true;
      } catch (e) {
        debugPrint('[RecycleBin] Restricted path recovery moveItem failed, try standard rename: $e');
      }
      if (!moved) {
        // Part ROM only blocks stat and allows rename(2): the standard path can be renamed directly and returned to its original location.
        try {
          await File(trashPath).rename(destPath);
          moved = true;
          debugPrint('[RecycleBin] Restricted path recovery via standard rename successful');
        } catch (e) {
          debugPrint('[RecycleBin] Restricted path recovery standard rename failed, try variant: $e');
        }
      }
      if (!moved) {
        // Direct access mode (none root/Shizuku): The variant is applied on the target side (source is the normal path to the recycle bin).
        moved = await tryRenameToRestrictedVariant(trashPath, destPath);
        if (moved) debugPrint('[RecycleBin] Restricted path recovery via variant rename successful');
      }
      if (!moved) {
        try {
          await RootShizukuService.copyItem(trashPath, destPath, useRoot: useRoot);
          await RootShizukuService.deleteItem(trashPath, useRoot: useRoot);
          moved = true;
        } catch (e) {
          debugPrint('[RecycleBin] Restricted path recovery shell copy+delete failed: $e');
        }
      }
      if (!moved) {
        throw Exception('Restore failed (restricted path): $destPath');
      }
    } else {
      try {
        if (item.isDirectory) {
          await Directory(trashPath).rename(destPath);
        } else {
          await File(trashPath).rename(destPath);
        }
      } catch (e) {
        // rename failed (across volumes EXDEV / permissions): try shell `mv` first, then fallback to copy + delete.
        bool moved = false;
        try {
          await RootShizukuService.moveItem(trashPath, destPath, useRoot: useRoot);
          moved = true;
        } catch (e2) {
          debugPrint('[RecycleBin] Recovery rename fails and moveItem also fails, fallback text+delete: $e2');
        }
        if (!moved) {
          if (item.isDirectory) {
            await _copyDirectory(trashPath, destPath);
            await Directory(trashPath).delete(recursive: true);
          } else {
            await File(trashPath).copy(destPath);
            await File(trashPath).delete();
          }
        }
      }
    }

    _trashItems.removeWhere((x) => x.id == item.id);
    await _saveToPrefs();
  }

  static Future<void> deletePermanently(
    RecycleBinItem item, {
    bool useRoot = false,
    bool savePrefs = true,
  }) async {
    final trashPath = p.join(trashDirectoryPath, item.id);

    try {
      final type = FileSystemEntity.typeSync(trashPath);
      if (type == FileSystemEntityType.directory) {
        await Directory(trashPath).delete(recursive: true);
      } else if (type == FileSystemEntityType.file) {
        await File(trashPath).delete();
      }
    } catch (_) {
      // Just in case, try root/Shizuku delete
      try {
        await RootShizukuService.deleteItem(trashPath, useRoot: useRoot);
      } catch (_) {}
    }

    _trashItems.removeWhere((x) => x.id == item.id);
    // Batch cleaning (autoCleanupExpired) is saved once by the caller to avoid deleting an item every time.
    // Serialize the entire list JSON and write it to disk once.
    if (savePrefs) await _saveToPrefs();
  }

  static Future<void> emptyBin({bool useRoot = false}) async {
    final trashDir = Directory(trashDirectoryPath);
    if (trashDir.existsSync()) {
      try {
        await trashDir.delete(recursive: true);
      } catch (_) {}
    }
    _trashItems.clear();
    await _saveToPrefs();
  }

  static Future<void> autoCleanupExpired({bool useRoot = false}) async {
    final days = getAutoDeleteDays();
    if (days <= 0) return; // 0 or negative means Never auto-delete

    final now = DateTime.now();
    final expiredItems = _trashItems.where((item) {
      final diff = now.difference(item.deletedAt).inDays;
      return diff >= days;
    }).toList();

    for (final item in expiredItems) {
      await deletePermanently(item, useRoot: useRoot, savePrefs: false);
    }
    // When there is actual cleanup, the disk will be written once (prefs will be written once for each item and will be serialized in the startup window.
    // Do N full JSON serialization + disk writes).
    if (expiredItems.isNotEmpty) await _saveToPrefs();
  }

  // --- Internals & Helpers ---

  /// Whether it is located in the "Android/{data,obb} of other applications" FUSE restricted area.
  ///
  /// Strip the zero-width characters / `/./` variant mark before judgment: the variant path is not
  /// visible on the interface (zero-width characters are not rendered), direct substring matching
  /// will miss the judgment (`/Android/data` is disconnected), and then hand over the restricted
  /// path to Dart IO - the stat of the app process is rejected by FUSE, and `Exists failed` must be
  /// thrown. The app itself can read and write its own package name directory and is not
  /// restricted.
  static bool _isRestrictedStoragePath(String path) {
    final normalized =
        stripRestrictedVariantMarkers(path).replaceAll(RegExp(r'/+'), '/');
    const marker = '/storage/emulated/0/Android/';
    if (!normalized.startsWith(marker)) return false;
    final sub =
        normalized.substring(marker.length).replaceAll(RegExp(r'/+$'), '');
    if (sub != 'data' &&
        !sub.startsWith('data/') &&
        sub != 'obb' &&
        !sub.startsWith('obb/')) {
      return false;
    }
    return !sub.startsWith('data/com.n1g31.z3nf113') &&
        !sub.startsWith('obb/com.n1g31.z3nf113');
  }

  /// Determine if an entry is a directory on a restricted path: shell stat → zero-width variant
  /// detection (neither pass touches clean path Dart IO). If all are unavailable, press
  /// "Non-Directory" to return, and the actual results of subsequent mobile channels will be used
  /// to report errors.
  static Future<bool> _restrictedIsDirectory(String path,
      {required bool useRoot}) async {
    try {
      final st = await RootShizukuService.statItem(path, useRoot: useRoot);
      if (st != null) return st.isDirectory;
    } catch (_) {}
    return (await typeViaRestrictedVariants(path)) ==
        FileSystemEntityType.directory;
  }

  /// Get the file size on the restricted path (only used for recycle bin list display; press 0 if
  /// it cannot be obtained. The directory is not pre-traversed and will be compensated by
  /// _backfillDirectorySize in the background after the move is completed).
  static Future<int> _restrictedSize(String path,
      {required bool useRoot, required bool isDirectory}) async {
    if (isDirectory) return 0;
    try {
      final st = await RootShizukuService.statItem(path, useRoot: useRoot);
      if (st != null) return st.size;
    } catch (_) {}
    return 0;
  }

  /// Remove the recycle bin entries (cleaning when the copy is successful but the source cannot be
  /// deleted to avoid false deletions and doubling of space).
  static Future<void> _removeTrashEntry(String trashPath) async {
    try {
      if (FileSystemEntity.typeSync(trashPath) == FileSystemEntityType.directory) {
        await Directory(trashPath).delete(recursive: true);
      } else {
        await File(trashPath).delete();
      }
    } catch (_) {}
  }

  static Future<void> _saveToPrefs() async {
    final list = _trashItems.map((item) => jsonEncode(item.toJson())).toList();
    await _prefs?.setStringList(_keyRecycleBinItems, list);
  }

  static Future<int> _getFolderSize(String path) async {
    int totalSize = 0;
    try {
      final dir = Directory(path);
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          totalSize += entity.lengthSync();
        }
      }
    } catch (_) {}
    return totalSize;
  }

  /// After moving**, the directory size is calculated in the background and written back (only used
  /// for recycle bin list display). Entries may have been restored/permanently deleted during the
  /// recalculation period ⇒ If the results are not found, discard the results to avoid duplicate
  /// entries.
  static Future<void> _backfillDirectorySize(RecycleBinItem item) async {
    int size = 0;
    try {
      size = await _getFolderSize(p.join(trashDirectoryPath, item.id));
    } catch (_) {}
    final index = _trashItems.indexWhere((x) => x.id == item.id);
    if (index == -1) return;
    _trashItems[index] = RecycleBinItem(
      id: item.id,
      originalPath: item.originalPath,
      name: item.name,
      deletedAt: item.deletedAt,
      size: size,
      isDirectory: item.isDirectory,
    );
    await _saveToPrefs();
  }

  static Future<void> _copyDirectory(String source, String destination) async {
    final sourceDir = Directory(source);
    final destinationDir = Directory(destination);
    if (!destinationDir.existsSync()) {
      destinationDir.createSync(recursive: true);
    }
    await for (final entity in sourceDir.list(recursive: false)) {
      final name = p.basename(entity.path);
      final newPath = p.join(destination, name);
      if (entity is Directory) {
        await _copyDirectory(entity.path, newPath);
      } else if (entity is File) {
        await entity.copy(newPath);
      }
    }
  }
}
