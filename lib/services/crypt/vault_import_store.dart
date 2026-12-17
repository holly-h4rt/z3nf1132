/// Safe "Import List" persistence + rclone/OpenList Encrypted file recognition
///
/// In the three areas at the bottom of the safe:
/// - "Unencrypted file" = import the entry of `encrypted == false` in the import list
/// - "Encrypted file in place" = encrypted entry scanned from the mount point ∪ entry `encrypted == true` in the import list
///
/// The import only registers the path and does not move/copy the original file; the user then
/// selects "In-Place Encryption" or "Sandbox Encryption" for the entry to actually process the
/// file.
library;

import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'crypt_config.dart';
import 'crypt_mount.dart';
import 'crypt_operations.dart';

/// Safe import entries
class VaultImportEntry {
  /// Original file/folder path
  final String path;

  /// Is it a folder
  final bool isDirectory;

  /// Whether to detect rclone/OpenList crypt encryption when importing
  final bool encrypted;

  /// File size (bytes, 0 for folders)
  final int size;

  /// Last modified time (millisecond timestamp)
  final int modifiedMs;

  VaultImportEntry({
    required this.path,
    required this.isDirectory,
    required this.encrypted,
    this.size = 0,
    int? modifiedMs,
  }) : modifiedMs = modifiedMs ?? 0;

  /// display name
  String get name => p.basename(path);

  /// last modified time
  DateTime get modified =>
      DateTime.fromMillisecondsSinceEpoch(modifiedMs == 0 ? DateTime.now().millisecondsSinceEpoch : modifiedMs);

  Map<String, dynamic> toJson() => {
        'path': path,
        'isDirectory': isDirectory,
        'encrypted': encrypted,
        'size': size,
        'modifiedMs': modifiedMs,
      };

  factory VaultImportEntry.fromJson(Map<String, dynamic> json) {
    return VaultImportEntry(
      path: json['path'] as String? ?? '',
      isDirectory: json['isDirectory'] as bool? ?? false,
      encrypted: json['encrypted'] as bool? ?? false,
      size: json['size'] as int? ?? 0,
      modifiedMs: json['modifiedMs'] as int? ?? 0,
    );
  }

  VaultImportEntry copyWith({
    String? path,
    bool? isDirectory,
    bool? encrypted,
    int? size,
    int? modifiedMs,
  }) {
    return VaultImportEntry(
      path: path ?? this.path,
      isDirectory: isDirectory ?? this.isDirectory,
      encrypted: encrypted ?? this.encrypted,
      size: size ?? this.size,
      modifiedMs: modifiedMs ?? this.modifiedMs,
    );
  }
}

/// Safe import list storage
class VaultImportStore {
  static const String _kKey = 'vault_import_entries';

  /// Load all imported entries
  static Future<List<VaultImportEntry>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final jsonStr = prefs.getString(_kKey);
    if (jsonStr == null || jsonStr.isEmpty) return [];
    try {
      final List<dynamic> list = jsonDecode(jsonStr);
      return list
          .whereType<Map<String, dynamic>>()
          .map(VaultImportEntry.fromJson)
          .where((e) => e.path.isNotEmpty)
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// overwrite save
  static Future<void> save(List<VaultImportEntry> entries) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kKey,
      jsonEncode(entries.map((e) => e.toJson()).toList()),
    );
  }

  /// Add/update entries (same path coverage)
  static Future<void> upsert(VaultImportEntry entry) async {
    final entries = await load();
    entries.removeWhere((e) => e.path == entry.path);
    entries.add(entry);
    await save(entries);
  }

  /// Remove entry
  static Future<void> remove(String path) async {
    final entries = await load();
    entries.removeWhere((e) => e.path == path);
    await save(entries);
  }

  /// The persistent key of the "Hidden" collection: The user clicked the "Remove" item in the
  /// "In-Place Encrypted Files" list of the safe. It only hides from the list, but does not delete
  /// the in-place encrypted file itself on the disk; the file will still be scanned by the mount
  /// point rescan, so it must be filtered with a persistent collection.
  static const String _kRemovedKey = 'vault_import_removed';

  /// Load a path collection that has been "removed from the in-place encryption list"
  static Future<Set<String>> loadRemoved() async {
    final prefs = await SharedPreferences.getInstance();
    final jsonStr = prefs.getString(_kRemovedKey);
    if (jsonStr == null || jsonStr.isEmpty) return {};
    try {
      final List<dynamic> list = jsonDecode(jsonStr);
      return list.whereType<String>().where((s) => s.isNotEmpty).toSet();
    } catch (_) {
      return {};
    }
  }

  /// Add the path to the "Removed from in-place encryption list" collection (only hide, do not
  /// delete files)
  static Future<void> markRemoved(String path) async {
    final prefs = await SharedPreferences.getInstance();
    final removed = await loadRemoved();
    removed.add(path);
    await prefs.setString(_kRemovedKey, jsonEncode(removed.toList()));
  }

  /// Read the first 8 bytes to determine whether it is rclone/OpenList crypt file header magic
  static Future<bool> _fileHasCryptMagic(String path) async {
    RandomAccessFile? raf;
    try {
      final file = File(path);
      if (!await file.exists()) return false;
      raf = await file.open(mode: FileMode.read);
      final head = await raf.read(fileMagicSize);
      if (head.length < fileMagicSize) return false;
      for (var i = 0; i < fileMagicSize; i++) {
        if (head[i] != fileHeaderMagicBytes[i]) return false;
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      await raf?.close();
    }
  }

  /// Detect whether a file/folder is rclone / OpenList crypt encrypted
  ///
  /// - File: Read the first 8 bytes of comparison magic `RCLONE\x00\x00`
  /// - Folder: unified go to [CryptOperations.isDirectoryStillEncrypted] (**directory entity itself
  /// Encryption or not**: The directory name is a ciphertext name; content determination will be returned only if the name is not encrypted).
  ///
  /// ⚠️ The old implementation of "any sub-file with magic in the directory is considered an
  /// encrypted directory" will misjudge an ordinary folder with a ciphertext file as "encrypted" →
  /// it will be silently skipped when the user selects it for in-place encryption in the safe
  /// (skipCount++, the folder is not encrypted at all), which is the same as the feedback of "the
  /// folder is not encrypted, but there is an encrypted file in the folder". The actual ciphertext
  /// files in the directory are skipped by `skipEncrypted` during encryption and will not be
  /// re-encrypted.
  static Future<bool> detectEncrypted(
    String path,
    List<CryptMountPoint> mounts,
  ) async {
    try {
      if (File(path).existsSync()) {
        return await _fileHasCryptMagic(path);
      }
      if (Directory(path).existsSync()) {
        for (final mount in mounts) {
          try {
            if (await CryptOperations.isDirectoryStillEncrypted(
              path,
              mount: mount,
            )) {
              return true;
            }
          } catch (_) {}
        }
      }
    } catch (_) {}
    return false;
  }

  /// [path] Whether the current ciphertext entity is still on disk.
  ///
  /// Used to eliminate "expired" import entries: After the user decrypts (the file becomes plain
  /// text) or deletes (the path disappears) on the browsing page, the old record in the import list
  /// must be invalidated, otherwise it will continue to appear in the "In-Place Encrypted Files"
  /// area of the safe, making it look like the ciphertext is still there.
  ///
  /// ⚠️ When the determination fails, or **cannot determine** (there is no available mount point),
  /// it will always return `true` (conservatively reserved): It is better to leave one more record
  /// than to delete the user's import list by mistake because of inaccurate determination.
  static Future<bool> stillEncrypted(
    String path,
    List<CryptMountPoint> mounts,
  ) async {
    try {
      final type = await FileSystemEntity.type(path);
      if (type == FileSystemEntityType.notFound) return false;
      // File: read RCLONE magic header, independent of key/archive, most reliable
      if (type == FileSystemEntityType.file) {
        return await _fileHasCryptMagic(path);
      }
      if (type != FileSystemEntityType.directory) return true;
      // No key available (no mount point/password not completed) → Unable to determine whether the directory has been decrypted → Reserved
      if (mounts.isEmpty ||
          mounts.every((m) => m.config.password.isEmpty)) {
        return true;
      }

      // Directory determination goes to [CryptOperations.isDirectoryStillEncrypted] in the same way as the browse page
      // The target determination of copy/cut shares the same implementation (to avoid bifurcating again after the two have evolved independently).
      for (final m in mounts) {
        try {
          if (await CryptOperations.isDirectoryStillEncrypted(path, mount: m)) {
            return true;
          }
        } catch (_) {}
      }
      return false;
    } catch (_) {
      return true;
    }
  }

  /// Clean up invalid import entries and persist them, returning the cleaned list.
  ///
  /// There are two situations of "invalidation": ① The path no longer exists on the disk (the user
  /// deleted the original file on the browsing page); ② The entry is marked as encrypted, but it is
  /// no longer ciphertext (the user decrypted it on the browsing page).
  ///
  /// ⚠️ When determining "deleted", you must first confirm that the **parent directory still
  /// exists**: otherwise, in early startup, SD card is not mounted, storage permissions are not yet
  /// ready, etc. "the entire storage is temporarily invisible" scenarios, all the user's imported
  /// records will be cleared as garbage.
  static Future<List<VaultImportEntry>> pruneStale(
    List<CryptMountPoint> mounts,
  ) async {
    final entries = await load();
    if (entries.isEmpty) return entries;
    final kept = <VaultImportEntry>[];
    var changed = false;
    for (final e in entries) {
      if (FileSystemEntity.typeSync(e.path) == FileSystemEntityType.notFound) {
        final parent = p.dirname(e.path);
        final parentAlive =
            parent.isNotEmpty && await Directory(parent).exists();
        if (parentAlive) {
          changed = true; // indeed deleted
          continue;
        }
        kept.add(e); // The entire storage is temporarily invisible → cannot be cleared accordingly
        continue;
      }
      if (e.encrypted && !await stillEncrypted(e.path, mounts)) {
        changed = true;
        continue;
      }
      kept.add(e);
    }
    if (changed) {
      try {
        await save(kept);
      } catch (_) {}
    }
    return kept;
  }
}
