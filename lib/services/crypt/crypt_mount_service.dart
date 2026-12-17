import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'crypt_config.dart';
import 'crypt_mount.dart';

/// Encrypted mount point persistence service
///
/// Responsible for saving and loading encrypted mount point configurations. Configurations (without
/// passwords) are saved in SharedPreferences, and passwords are saved separately in
/// FlutterSecureStorage (Android Keystore / iOS Keychain hardware-level encryption).
class CryptMountService {
  static const String _kMountPointsKey = 'crypt_mount_points';
  static const String _kPasswordPrefix = 'crypt_mount_password_';

  /// "Directories encrypted in place" registry (separate from the mount point).
  ///
  /// Why it is needed: The mount point cannot express the "storage root directory"
  /// (`/storage/emulated/0`) - `containsPath` will hit all paths on the disk. Therefore, after the
  /// root directory is excluded, the ciphertext in it loses its mount point support and can only
  /// rely on heuristic detection (which is both slow and may miss detection). The registration
  /// table records the directory that has been explicitly encrypted by the user, regardless of
  /// whether it is a legal mount point. Therefore, it can include the storage root directory, and
  /// the browsing layer can accurately build temporary mount points as needed.
  static const String _kEncryptedDirsKey = 'crypt_encrypted_dirs';

  /// "Associated Remote Encryption Directory" registry.
  ///
  /// Record the "rclone crypt directory on the backend" that the user has explicitly associated,
  /// which is used to display these remote ciphertexts (client-side decryption) in the "In-Place
  /// Encryption" area of the safe. ⚠️ Do not mix with [loadMountPoints]: the remote mount point
  /// does not have a physical disk path and cannot enter `crypt_mount_points` (otherwise it will be
  /// regarded as a local directory with the name `cryptremote://`).
  static const String _kRemoteEncryptedDirsKey = 'crypt_remote_encrypted_dirs';

  static const FlutterSecureStorage _secureStorage = FlutterSecureStorage();

  /// Mount all saved encrypted mount points
  ///
  /// ⚠️ Mount points at the "machine root directory" level will be automatically eliminated (see
  /// [isStorageRootPath]): They are historical misconfigurations (for example, the old version
  /// mistakenly wrote `/storage/emulated/0` as a mount point when performing in-place encryption).
  /// Once effective, the entire storage will be treated as an encrypted directory. Unified
  /// filtering on the read side protects all callers (browsing/decrypting/streaming services/safe
  /// list) at once.
  static Future<List<CryptMountPoint>> loadMountPoints() async {
    final prefs = await SharedPreferences.getInstance();
    final jsonStr = prefs.getString(_kMountPointsKey);
    if (jsonStr == null || jsonStr.isEmpty) return [];

    try {
      final List<dynamic> list = jsonDecode(jsonStr);
      final mounts = <CryptMountPoint>[];
      for (final item in list) {
        if (item is! Map<String, dynamic>) continue;
        final physicalPath = item['physicalPath'] as String?;
        if (physicalPath == null || physicalPath.isEmpty) continue;
        if (isStorageRootPath(physicalPath)) continue;

        // Read password from secure storage
        final password = await _secureStorage.read(
          key: '$_kPasswordPrefix${_pathHash(physicalPath)}',
        );

        final config = RcloneCryptConfig.fromJson(
          item['config'] as Map<String, dynamic>? ?? {},
          password ?? '',
        );

        // If the remote mount point is mixed into the historical/exception data, it will be ignored directly (the remote registration table should be responsible)
        if (item['remoteConnId'] != null) continue;

        mounts.add(CryptMountPoint(
          physicalPath: physicalPath,
          config: config,
          name: item['name'] as String?,
          isSandboxMode: item['isSandboxMode'] as bool? ?? false,
        ));
      }
      return mounts;
    } catch (_) {
      return [];
    }
  }

  /// Save all encrypted mount points (overwrite)
  static Future<void> saveMountPoints(List<CryptMountPoint> mounts) async {
    final prefs = await SharedPreferences.getInstance();
    final list = <Map<String, dynamic>>[];

    for (final mount in mounts) {
      // The remote mount point does not have a local physical path and will never be written into the local mount point table (use an independent registration table)
      if (mount.isRemote) continue;
      // Save passwords to secure storage
      if (mount.config.password.isNotEmpty) {
        await _secureStorage.write(
          key: '$_kPasswordPrefix${_pathHash(mount.physicalPath)}',
          value: mount.config.password,
        );
      } else {
        await _secureStorage.delete(
          key: '$_kPasswordPrefix${_pathHash(mount.physicalPath)}',
        );
      }

      list.add({
        'physicalPath': mount.physicalPath,
        'name': mount.name,
        'isSandboxMode': mount.isSandboxMode,
        'config': mount.config.toJson(includePassword: false),
      });
    }

    await prefs.setString(_kMountPointsKey, jsonEncode(list));
  }

  /// Backup export: physical path → mount point password.
  ///
  /// It is only called by the global backup link; the return value must be encrypted by the backup
  /// password (BackupSecretsCodec) before it can be written to disk. The key uses the physical path
  /// in clear text (aligned with the mount point configuration in prefs). The entire backup file
  /// will be encrypted before being dropped, so that the path and password will not be leaked.
  static Future<Map<String, String>> exportPasswords() async {
    final mounts = await loadMountPoints();
    final out = <String, String>{};
    for (final m in mounts) {
      if (m.config.password.isNotEmpty) {
        out[m.physicalPath] = m.config.password;
      }
    }
    return out;
  }

  /// Backup and restore: Write the mount point password in the backup back to FlutterSecureStorage.
  ///
  /// [passwords] is {physical path: password} (decrypted mount_passwords section); when entering
  /// secure storage, press [_pathHash] hash. It must be called after the mount point configuration
  /// (prefs) is restored, otherwise the corresponding mount point does not exist and the password
  /// is just written in advance for use.
  static Future<void> restorePasswords(Map<String, dynamic> passwords) async {
    for (final entry in passwords.entries) {
      final password = entry.value;
      if (password is! String || password.isEmpty) continue;
      try {
        await _secureStorage.write(
          key: '$_kPasswordPrefix${_pathHash(entry.key)}',
          value: password,
        );
      } catch (_) {}
    }
  }

  /// Add an encrypted mount point
  static Future<void> addMountPoint(CryptMountPoint mount) async {
    final mounts = await loadMountPoints();
    // Remove the old configuration with the same path
    mounts.removeWhere((m) => m.physicalPath == mount.physicalPath);
    mounts.add(mount);
    await saveMountPoints(mounts);
  }

  /// Delete an encrypted mount point
  static Future<void> removeMountPoint(String physicalPath) async {
    final mounts = await loadMountPoints();
    mounts.removeWhere((m) => m.physicalPath == physicalPath);
    await saveMountPoints(mounts);
    // Also delete passwords from secure storage
    await _secureStorage.delete(
      key: '$_kPasswordPrefix${_pathHash(physicalPath)}',
    );
  }

  /// Check if the path is configured as an encrypted mount point
  static Future<bool> isMountPoint(String physicalPath) async {
    final mounts = await loadMountPoints();
    return mounts.any((m) => m.physicalPath == physicalPath);
  }

  /// Determine whether it is a path at the "machine root directory" level (`/storage/emulated/0`,
  /// `/sdcard`, `/`, etc.).
  ///
  /// This type of path **must** not be used as a crypt mount point: `CryptMountPoint.containsPath`
  /// will hit all paths on the entire disk, so the entire storage is treated as an encrypted
  /// directory (historical accident: all folders are locked and the content is blank after
  /// entering), and all file operations will go through the encryption and decryption branch.
  ///
  /// Therefore, the browsing layer, decryption layer, encryption layer, and safe page must use the
  /// same judgment: the root mount point will be ignored, and the "directory that does contain
  /// ciphertext" will be temporarily mounted on demand instead. (Previously, I wrote one copy for
  /// each place, and partially missed `/sdcard`, which led to the mismatch of "use one mount point
  /// for encryption and another for browsing/decryption" - unify it here to avoid another fork.)
  static bool isStorageRootPath(String path) {
    final n = normalizePosix(path);
    return n == '/storage/emulated/0' ||
        n == '/storage/emulated' ||
        n == '/storage' ||
        n == '/sdcard' ||
        n == '/';
  }

  // ── In-place encryption directory registration form ────────────────────────────────────────────

  /// Normalize paths according to the POSIX rules (backslash → forward slash, fold repeated
  /// slashes, remove trailing slash).
  ///
  /// ⚠️ Cannot use `p.normalize`: it follows the **running platform** (Windows outputs
  /// backslashes), which will make the deduplication/comparison of the registration form invalid in
  /// the desktop environment.
  static String normalizePosix(String path) {
    var n = path.replaceAll('\\', '/').replaceAll(RegExp(r'/+'), '/');
    while (n.length > 1 && n.endsWith('/')) {
      n = n.substring(0, n.length - 1);
    }
    return n;
  }

  /// Read all directories that have been encrypted in place
  static Future<List<String>> loadEncryptedDirs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonStr = prefs.getString(_kEncryptedDirsKey);
      if (jsonStr == null || jsonStr.isEmpty) return const [];
      final list = jsonDecode(jsonStr);
      if (list is! List) return const [];
      return list
          .whereType<String>()
          .map(normalizePosix)
          .where((e) => e.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// Register a directory that has been "encrypted in place" (including the storage root directory)
  static Future<void> addEncryptedDir(String dir) async {
    try {
      final normalized = normalizePosix(dir);
      if (normalized.isEmpty) return;
      final dirs = (await loadEncryptedDirs()).toList();
      if (dirs.contains(normalized)) return;
      dirs.add(normalized);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kEncryptedDirsKey, jsonEncode(dirs));
      // ⚠️ This table (parent directory registration) must also notify: Automatic encryption service listening table source B
      // Rely on it - the listening table will always be stale after encryption/decryption without notification (2026-10-03 log:
      // After decryption, the stale mapping is idle 13 times (Directory not found). The callback name is history
      // Naming, semantics = "In-place encryption related registration changes".
      try {
        await onInPlaceContainerDirsChanged?.call(dirs);
      } catch (_) {}
    } catch (_) {}
  }

  /// Log out the directory and all its subdirectories (called after decryption and restoration to
  /// avoid subsequent processing as an encrypted directory)
  static Future<void> removeEncryptedDir(String dir) async {
    try {
      final normalized = normalizePosix(dir);
      if (normalized.isEmpty) return;
      final dirs = await loadEncryptedDirs();
      final kept = dirs.where((d) {
        if (d == normalized) return false;
        // Subdirectory: `$normalized/...`
        if (d.startsWith('$normalized/')) return false;
        // Reverse: Does not move when the parent directory is registered and a deeper directory is to be deleted.
        return true;
      }).toList();
      if (kept.length == dirs.length) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kEncryptedDirsKey, jsonEncode(kept));
      // Same as addEncryptedDir: Logout must also be notified (the listening table must be re-parsed immediately after decryption,
      // Otherwise the stale shadow map continues to idle on the deleted container)
      try {
        await onInPlaceContainerDirsChanged?.call(kept);
      } catch (_) {}
    } catch (_) {}
  }

  // ──Directory registered by "Automatic Association" (can be recycled when the switch is turned off)──────────────────────────
  //
  // When the "Automatically associate local encrypted files" switch is turned on, the browsing layer recognizes that "there is indeed ciphertext in the directory" every time.
  // directory, it will be written into [_kEncryptedDirsKey] (in-place encrypted directory registration table)** and** here
  // Make a note. When the switch is turned off, only the directory noted here is recycled - the directory registered for the encryption operation itself
  // (The user has indeed encrypted it there) is not affected and is still treated as an encrypted directory.
  //
  // Why does it need to be recorded separately: The registration form itself only has a path and no source. It is impossible to distinguish between "automatic recognition" and
  // "User encryption". If they are not recycled when the switch is turned off, the browsing page will continue to display these directories as encrypted directories.
  // Plain text——It’s exactly what users reported that “it still automatically associates even if the switch is turned off.”
  static const String _kAutoAssocLocalDirsKey = 'crypt_auto_assoc_local_dirs';

  /// Read all local directories registered by "auto-association" (normalized by POSIX)
  static Future<List<String>> loadAutoAssocLocalDirs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonStr = prefs.getString(_kAutoAssocLocalDirsKey);
      if (jsonStr == null || jsonStr.isEmpty) return const [];
      final list = jsonDecode(jsonStr);
      if (list is! List) return const [];
      return list
          .whereType<String>()
          .map(normalizePosix)
          .where((e) => e.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// Make a note of "This directory is automatically associated."
  static Future<void> addAutoAssocLocalDir(String dir) async {
    try {
      final normalized = normalizePosix(dir);
      if (normalized.isEmpty) return;
      final dirs = (await loadAutoAssocLocalDirs()).toList();
      if (dirs.contains(normalized)) return;
      dirs.add(normalized);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kAutoAssocLocalDirsKey, jsonEncode(dirs));
    } catch (_) {}
  }

  /// Recycle all "auto-associate" registered local directories: remove them from the local
  /// encrypted registration list and clear the accounting.
  ///
  /// Returns the number of directories actually removed (for the caller to determine whether the
  /// mount point needs to be refreshed).
  static Future<int> purgeAutoAssocLocalDirs() async {
    try {
      final auto = await loadAutoAssocLocalDirs();
      if (auto.isEmpty) return 0;
      final registered = await loadEncryptedDirs();
      final kept = registered.where((d) => !auto.contains(d)).toList();
      var removed = registered.length - kept.length;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kEncryptedDirsKey, jsonEncode(kept));
      await prefs.remove(_kAutoAssocLocalDirsKey);
      if (removed > 0) {
        try {
          await onInPlaceContainerDirsChanged?.call(kept);
        } catch (_) {}
      }
      // There may be old entries in the accounting that are no longer in the registration form, so clear them out together.
      removed = auto.length;
      return removed;
    } catch (_) {
      return 0;
    }
  }

  /// Recycle all "automatic association" registered remote encryption directories (records of
  /// manual association are retained).
  ///
  /// Returns the actual number of records removed.
  static Future<int> purgeAutoRemoteEncryptedDirs() async {
    try {
      final records = await loadRemoteEncryptedDirs();
      final auto = records.where((r) => r.isAuto).toList();
      if (auto.isEmpty) return 0;
      final kept = records.where((r) => !r.isAuto).toList();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _kRemoteEncryptedDirsKey,
        jsonEncode(kept.map((r) => r.toJson()).toList()),
      );
      return auto.length;
    } catch (_) {
      return 0;
    }
  }

  /// Container directory registration form that is "entirely encrypted in place, but the
  /// **directory name remains in clear text**".
  ///
  /// Why is it recorded separately: There is a guard at the end of
  /// `CryptOperations.encryptDirectory` - when the target directory happens to be the mount point
  /// `physicalPath`, **skip renaming the directory** (otherwise, after the mount point root is
  /// renamed, `containsPath` will mismatch → the decryption layer cannot find the mount point after
  /// restarting → the directory will display the ciphertext name or even be blank, historical
  /// accident). The mount point is built on the **parent directory** of the encrypted entry, so the
  /// step of "first encrypting a file/subfolder in the folder" will register the mount point on the
  /// folder itself - and then when encrypting **this folder** in place, hit the guard and only
  /// encrypt the subkeys.
  ///
  /// Therefore, this type of folder appears on the disk as "**name plain text + subkey
  /// ciphertext**", which is exactly the same as "an ordinary folder with sporadic ciphertext"
  /// **disk characteristics**, and cannot be distinguished by just looking at the disk (the latter
  /// is judged to be an encrypted directory and will silently encrypt files newly pasted by the
  /// user, which is a bug reported by users). This registration form is the only basis for
  /// distinction - the writing timing is only the "whole directory in-place encryption" itself,
  /// which is credible.
  ///
  /// ⚠️ When using it, the criterion must ** also require that there is indeed ciphertext in the
  /// directory ** (`dirContainsCiphertext`): The remaining registrations after the user
  /// decrypts/clears the plaintext directory must not be re-judged as an encrypted directory.
  static const String _kInPlaceContainerDirsKey = 'crypt_inplace_container_dirs';

  /// Callback when the "In-Place Encryption Container Directory Registration Table" changes (for
  /// the automatic encryption service to refresh the listening table).
  ///
  /// Use callbacks instead of imports for reverse dependencies: the registration table is the
  /// underlying storage, and the automatic encryption service is on top of it; the service assigns
  /// values during init, and registration will work as usual when no values are assigned.
  static Future<void> Function(List<String> dirs)? onInPlaceContainerDirsChanged;

  /// Read all container directories that are "entirely encrypted in place but directory names
  /// remain in clear text" (normalized by POSIX)
  static Future<List<String>> loadInPlaceContainerDirs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonStr = prefs.getString(_kInPlaceContainerDirsKey);
      if (jsonStr == null || jsonStr.isEmpty) return const [];
      final list = jsonDecode(jsonStr);
      if (list is! List) return const [];
      return list
          .whereType<String>()
          .map(normalizePosix)
          .where((e) => e.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// Register a container directory that is "entirely encrypted in place but the directory name
  /// remains clear text"
  static Future<void> addInPlaceContainerDir(String dir) async {
    try {
      final normalized = normalizePosix(dir);
      if (normalized.isEmpty) return;
      final dirs = (await loadInPlaceContainerDirs()).toList();
      if (dirs.contains(normalized)) return;
      dirs.add(normalized);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kInPlaceContainerDirsKey, jsonEncode(dirs));
      try {
        await onInPlaceContainerDirsChanged?.call(dirs);
      } catch (_) {}
    } catch (_) {}
  }

  /// Log out of the container directory (called after decryption and restoration, along with all
  /// its subdirectory records)
  static Future<void> removeInPlaceContainerDir(String dir) async {
    try {
      final normalized = normalizePosix(dir);
      if (normalized.isEmpty) return;
      final dirs = await loadInPlaceContainerDirs();
      final kept = dirs
          .where((d) => d != normalized && !d.startsWith('$normalized/'))
          .toList();
      if (kept.length == dirs.length) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kInPlaceContainerDirsKey, jsonEncode(kept));
      try {
        await onInPlaceContainerDirsChanged?.call(kept);
      } catch (_) {}
    } catch (_) {}
  }

  /// Whether the directory is registered as the above container directory (**only compares
  /// itself**, excluding subdirectories)
  ///
  /// Subdirectories do not participate: the name of the real encrypted subdirectory in the
  /// container is already a ciphertext name on the disk, and `resolvePhysicalPath` is parsed into
  /// another branch without a virtual path. There is no need to go into detail here; and the
  /// **decrypted** subdirectories in the container must continue to be processed as plain text
  /// (user rule: once decrypted, it will no longer be encrypted).
  static Future<bool> isInPlaceContainerDir(String dir) async {
    final normalized = normalizePosix(dir);
    if (normalized.isEmpty) return false;
    final dirs = await loadInPlaceContainerDirs();
    return dirs.contains(normalized);
  }

  // ── Associated remote encryption directory registration table ───────────────────────────────────────

  /// Read all "associated remote encryption directory" records
  static Future<List<RemoteCryptDirRecord>> loadRemoteEncryptedDirs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonStr = prefs.getString(_kRemoteEncryptedDirsKey);
      if (jsonStr == null || jsonStr.isEmpty) return const [];
      final list = jsonDecode(jsonStr);
      if (list is! List) return const [];
      final out = <RemoteCryptDirRecord>[];
      for (final item in list) {
        if (item is! Map) continue;
        final map = Map<String, dynamic>.from(item);
        final connId = map['connId'] as String?;
        final serverPath = map['serverPath'] as String?;
        if (connId == null || connId.isEmpty) continue;
        if (serverPath == null || serverPath.isEmpty) continue;
        out.add(RemoteCryptDirRecord(
          connId: connId,
          serverPath: normalizePosix(serverPath),
          profileId: map['profileId'] as String?,
          name: map['name'] as String?,
          source: (map['source'] as String?) ?? 'manual',
        ));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// Associate a remote encrypted directory (same as connId+serverPath to remove duplicates)
  ///
  /// [source] See [RemoteCryptDirRecord.source]: The records of `auto` will be recycled when the
  /// "Automatically associate with remote encrypted files" switch is turned off, and `manual` will
  /// be retained permanently.
  static Future<void> addRemoteEncryptedDir(
    String connId,
    String serverPath, {
    String? profileId,
    String? name,
    String source = 'manual',
  }) async {
    try {
      if (connId.isEmpty || serverPath.isEmpty) return;
      final normalized = normalizePosix(serverPath);
      final list = (await loadRemoteEncryptedDirs()).toList();
      list.removeWhere((r) => r.connId == connId && r.serverPath == normalized);
      list.add(RemoteCryptDirRecord(
        connId: connId,
        serverPath: normalized,
        profileId: profileId,
        name: name,
        source: source,
      ));
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _kRemoteEncryptedDirsKey,
        jsonEncode(list.map((r) => r.toJson()).toList()),
      );
    } catch (_) {}
  }

  /// Disassociate a remote encrypted directory
  static Future<void> removeRemoteEncryptedDir(
    String connId,
    String serverPath,
  ) async {
    try {
      final normalized = normalizePosix(serverPath);
      final list = await loadRemoteEncryptedDirs();
      final kept = list
          .where((r) => !(r.connId == connId && r.serverPath == normalized))
          .toList();
      if (kept.length == list.length) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _kRemoteEncryptedDirsKey,
        jsonEncode(kept.map((r) => r.toJson()).toList()),
      );
    } catch (_) {}
  }

  /// Path hash (key used for secure storage)
  static String _pathHash(String path) {
    // Simple string hashing to avoid the key being illegal due to special characters contained in the path
    var hash = 0;
    for (var i = 0; i < path.length; i++) {
      hash = (hash * 31 + path.codeUnitAt(i)) & 0x7fffffff;
    }
    return hash.toString();
  }
}

/// "Associated remote encryption directory" record
///
/// Only location information + file id is stored, **no password** is saved (the password is always
/// retrieved from the encrypted file/secure storage).
class RemoteCryptDirRecord {
  /// remote connection id
  final String connId;

  /// Server-side ciphertext root directory (POSIX normalized)
  final String serverPath;

  /// Encrypted profile id to use (nullable = use current default profile/master password)
  final String? profileId;

  /// Display name (optional)
  final String? name;

  /// Source: `manual` = The user explicitly registered the "Associate remote encrypted directory"
  /// in the safe; `auto` = Automatically recognized by the "Automatically associate remote
  /// encrypted files" switch when browsing the remote directory.
  ///
  /// Why it is necessary to distinguish: automatic association is **switch driven** - these
  /// registrations must be cleared when the switch is turned off (otherwise, the browsing page will
  /// still treat it as an encrypted directory, and what the user sees is "the switch is still
  /// decrypted and displayed"); while manual association is an explicit action of the user, has
  /// nothing to do with the switch, and must be retained. Old data does not have this field and
  /// will be processed as `manual` (the existing behavior remains unchanged).
  final String source;

  const RemoteCryptDirRecord({
    required this.connId,
    required this.serverPath,
    this.profileId,
    this.name,
    this.source = 'manual',
  });

  /// Whether generated by "automatic association" (can be recycled when the switch is turned off)
  bool get isAuto => source == 'auto';

  Map<String, dynamic> toJson() => {
    'connId': connId,
    'serverPath': serverPath,
    if (profileId != null) 'profileId': profileId,
    if (name != null) 'name': name,
    'source': source,
  };
}
