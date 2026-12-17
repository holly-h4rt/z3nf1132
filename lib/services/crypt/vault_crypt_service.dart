import 'dart:convert';
import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../archive_service.dart';
import '../backup_secrets_codec.dart';
import 'crypt.dart';

/// The user canceled the backup password entry (or the caller did not provide a password callback).
///
/// The import process has not cleared the sandbox when thrown, existing safes remain intact.
class BackupPassphraseCancelledException implements Exception {
  const BackupPassphraseCancelledException();
  @override
  String toString() => 'BackupPassphraseCancelledException: cancelled';
}

/// Vault Crypt Integration Service
///
/// The master password (+ salt) in "Encryption Settings" is uniformly used as the crypt key, and two modes are provided:
/// - **In-place encryption (in-place)**: The file remains in the original directory, and the file name changes to the encrypted format after encryption.
/// It is not displayed in the safe list and the 🔐 logo is displayed on the browsing page.
/// - **Sandbox Encryption (sandbox)**: Files are moved to the application private directory and displayed in the safe list.
///
/// ## **Completely unrelated** to the safe unlock code. The safe unlocking password/fingerprint is
/// only the access control for "entering the safe interface" and is independently managed by
/// [VaultService]; all encryption and decryption of this service must read the master password
/// ([kMasterPasswordKey] / [kMasterSaltKey]). Therefore, changing the access password is an
/// instantaneous operation and does not touch any encrypted files.
class VaultCryptService {
  static VaultCryptService? _instance;
  VaultCryptService._();

  /// Get singleton
  static VaultCryptService get instance {
    _instance ??= VaultCryptService._();
    return _instance!;
  }

  /// Sandbox encryption directory name
  static const String _sandboxDirName = 'vault_crypt';

  /// Default sandbox mount point name
  static const String sandboxMountName = 'Private Vault';

  /// The key configured in SharedPreferences related to the master password (written by the
  /// "Encryption Settings" page)
  static const String kMasterPasswordKey = 'crypt_last_password';
  static const String kMasterSaltKey = 'crypt_last_salt';
  static const String kFilenameEncodingKey = 'crypt_last_filename_encoding';
  static const String kEncryptedSuffixKey = 'crypt_last_encrypted_suffix';

  /// Whether at least one encrypted file (including legacy single master password) has been
  /// configured
  Future<bool> hasMasterPassword() async {
    final profiles = await CryptProfileService.instance.loadProfiles();
    if (profiles.isNotEmpty) return true;
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getString(kMasterPasswordKey) ?? '').isNotEmpty;
  }

  /// Read the master password of the current default file, and return null if it is not configured.
  Future<String?> readMasterPassword() async {
    final profile = await CryptProfileService.instance.activeProfile();
    if (profile != null && profile.password.isNotEmpty) {
      return profile.password;
    }
    final prefs = await SharedPreferences.getInstance();
    final password = prefs.getString(kMasterPasswordKey) ?? '';
    return password.isEmpty ? null : password;
  }

  /// Read the master password; throw [StateError] when not configured (the caller should guide the
  /// user to "Encryption Settings")
  ///
  /// [path] is used to obtain the password of the corresponding file according to "Path Binding"
  /// (different files/folders can use different keys).
  Future<String> requireMasterPassword({String? path}) async {
    final password = path == null
        ? await readMasterPassword()
        : (await CryptProfileService.instance.resolveFor(path))?.password;
    if (password == null || password.isEmpty) {
      throw StateError('master_password_not_set');
    }
    return password;
  }

  /// Test injection point: Cover the "Application Document Directory" so that sandbox regression
  /// testing does not have to rely on the path_provider platform channel (the same routine as
  /// `FileManagerProvider.cryptTempRootOverride`). Production code is always null.
  @visibleForTesting
  static String? sandboxDocsDirOverride;

  /// Get the sandbox encryption directory path
  Future<String> getSandboxDir() async {
    final docDir = sandboxDocsDirOverride != null
        ? Directory(sandboxDocsDirOverride!)
        : await getApplicationDocumentsDirectory();
    final sandboxDir = Directory(p.join(docDir.path, _sandboxDirName));
    if (!await sandboxDir.exists()) {
      await sandboxDir.create(recursive: true);
    }
    // Prevent media scanner indexing
    final nomedia = File(p.join(sandboxDir.path, '.nomedia'));
    if (!await nomedia.exists()) {
      await nomedia.create();
    }
    return sandboxDir.path;
  }

  /// Get the default sandbox crypt mount point configuration
  ///
  /// The file name encryption mode is fixed to standard, but the encoding and suffix follow the
  /// configuration saved by the user in "Encryption Settings" to ensure consistency with the
  /// in-place encryption/OpenList configuration.
  Future<RcloneCryptConfig> getSandboxConfig() async {
    // The sandbox maintains a "single configuration": only one key is hung in the entire sandbox directory, following the current default file.
    return requireMasterConfig();
  }

  /// Read the complete rclone crypt configuration saved by the user in "Encryption Settings".
  ///
  /// Prioritize reading from the **configuration archive** (multiple sets of keys); if there is no
  /// archive yet (the migration is not completed or the user has never saved it), fall back to the
  /// legacy SharedPreferences single set of credentials.
  ///
  /// [path] is used to get files by binding: `resolveFor` will first check the "Path → File"
  /// binding, use that one if it hits, and use the current default file if it doesn't hit - this
  /// way different folders in the same directory tree can use different keys, and the browsing
  /// layer does not need to try to solve each file one by one (scrypt is very expensive).
  ///
  /// Returning null indicates that the user has not configured any master password.
  Future<RcloneCryptConfig?> getMasterConfig({String? path}) async {
    final profile = path == null
        ? await CryptProfileService.instance.activeProfile()
        : await CryptProfileService.instance.resolveFor(path);
    if (profile != null && profile.password.isNotEmpty) {
      return profile.toConfig();
    }
    return _loadLegacyConfig();
  }

  /// legacy Single Set Credentials (SharedPreferences `crypt_last_*`) → Configure.
  ///
  /// It is only used when the configuration archive is empty to ensure that old version users will
  /// not suddenly be unable to open it when their migration fails.
  Future<RcloneCryptConfig?> _loadLegacyConfig() async {
    final prefs = await SharedPreferences.getInstance();
    final password = prefs.getString(kMasterPasswordKey) ?? '';
    if (password.isEmpty) return null;
    final saltStr = prefs.getString(kMasterSaltKey) ?? '';
    final encName = prefs.getString(kFilenameEncodingKey) ?? 'base32';
    final suffix = prefs.getString(kEncryptedSuffixKey) ?? '.bin';

    final filenameEncoding = FilenameEncoding.values.firstWhere(
      (e) => e.name == encName,
      orElse: () => FilenameEncoding.base32,
    );

    return RcloneCryptConfig(
      password: password,
      salt: saltStr.isEmpty ? null : saltStr,
      filenameEncryption: FilenameEncryption.standard,
      directoryNameEncryption: true,
      filenameEncoding: filenameEncoding,
      encryptedSuffix: suffix,
    );
  }

  /// Read the master password configuration; throw [StateError] when not configured.
  Future<RcloneCryptConfig> requireMasterConfig({String? path}) async {
    final config = await getMasterConfig(path: path);
    if (config == null) {
      throw StateError('master_password_not_set');
    }
    return config;
  }

  /// Get the sandbox crypt mount point
  Future<CryptMountPoint?> getSandboxMount() async {
    final mounts = await CryptMountService.loadMountPoints();
    final sandboxDir = await getSandboxDir();
    for (final mount in mounts) {
      if (mount.physicalPath == sandboxDir && mount.isSandboxMode) {
        return mount;
      }
    }
    return null;
  }

  /// Make sure the sandbox mount point exists (create it if not)
  ///
  /// ⚠️ When the existing mount point password is empty (the password is persisted and will not be
  /// written to disk), fill it with the current master password, otherwise subsequent decryption
  /// will inevitably fail.
  Future<CryptMountPoint> ensureSandboxMount() async {
    final password = await requireMasterPassword();

    final existing = await getSandboxMount();
    if (existing != null) {
      return existing.config.password.isEmpty
          ? existing.copyWith(password: password)
          : existing;
    }

    final sandboxDir = await getSandboxDir();
    final config = await getSandboxConfig();
    final mount = CryptMountPoint(
      physicalPath: sandboxDir,
      config: config,
      name: sandboxMountName,
      isSandboxMode: true,
    );
    await CryptMountService.addMountPoint(mount);
    return mount;
  }

  /// Detect if a file/directory is encrypted (within any crypt mount point)
  Future<bool> isEncrypted(String path) async {
    final mounts = await CryptMountService.loadMountPoints();
    for (final mount in mounts) {
      if (mount.containsPath(path)) {
        return true;
      }
    }
    return false;
  }

  /// Detect whether a file/directory is sandbox encrypted
  Future<bool> isSandboxEncrypted(String path) async {
    final sandboxDir = await getSandboxDir();
    final normalizedPath = path.replaceAll('\\', '/');
    final normalizedSandbox = sandboxDir.replaceAll('\\', '/');
    return normalizedPath.startsWith('$normalizedSandbox/') ||
        normalizedPath == normalizedSandbox;
  }

  /// Encrypt files/directories in place
  ///
  /// The file remains in the original directory, and the file name changes to the encrypted format
  /// after encryption. After encryption is completed, the corresponding crypt mount point will be
  /// automatically created (if it does not exist).
  Future<void> encryptInPlace({
    required String sourcePath,
    void Function(int processed, int total)? onProgress,
    void Function(int bytes, int total)? onFileProgress,
    bool skipEncrypted = false,
  }) async {
    // The key is taken from the configuration file of "Encryption Settings" (can be bound by path); if not configured, a StateError will be thrown
    // (UI guides to encryption settings). Pass sourcePath to give binding priority over the default file.
    final masterPassword = await requireMasterPassword(path: sourcePath);

    final sourceEntity = FileSystemEntity.typeSync(sourcePath);
    final isDir = sourceEntity == FileSystemEntityType.directory;
    final parentDir = p.dirname(sourcePath);

    // Make sure the parent directory has a corresponding crypt mount point
    final mounts = await CryptMountService.loadMountPoints();
    CryptMountPoint? parentMount;
    // ⚠️ The target entry ** itself is the root of a certain mount point **: it cannot be used for encryption at this time.
    //
    // Trigger condition (very common): `encryptInPlace` Create the mount point on the **parent directory** of the encrypted entry,
    // Therefore, in the step of "previously encrypting the files/subfolders in it", the mount point has been
    // Registered in the folder itself (for example, a file in the folder has been encrypted from the category page/recent files).
    //
    // If you directly use this mount point, `CryptOperations.encryptDirectory` will hit the guard at the end——
    // "Target directory == mount point physicalPath → skip renaming the directory" (the original intention of the guard is to protect the storage root
    // Level mount point: `containsPath` mismatch after the root is renamed) → only encrypt subkeys and keep the directory name in plain text.
    // This is exactly what users reported back: “If a folder encrypted in place is decrypted and encrypted again in place, the folder will not be
    // Encrypted, the name is displayed in plain text, but the files in the folder can be encrypted normally."
    //
    // It is **not** a "root that cannot be renamed" (the only mount points that really cannot be renamed are storage root directory level mount points):
    // Move the root up to the parent directory to continue covering the entire subtree, and the target directory will be renamed normally.
    CryptMountPoint? selfMount;
    for (final mount in mounts) {
      // ⚠️ The mount point at the "machine root directory" level must be skipped: it will be excluded from the browsing page and decryption layer.
      // If it is used during encryption, there will be a mismatch of "mount point A is used for encryption and B is used for browsing/decryption".
      // The performance is that after encryption, the browsing page still displays ciphertext, and the directory is blank after restarting.
      if (mount.isSandboxMode || _isStorageRootPath(mount.physicalPath)) continue;
      // The comparison method must be consistent with the guard in `encryptDirectory` (`p.equals`),
      // Otherwise, there will be a discrepancy between "this side thinks it is the parent directory mount point, but there it is judged to be the root."
      if (p.equals(mount.physicalPath, sourcePath)) {
        selfMount = mount;
        continue;
      }
      if (mount.containsPath(sourcePath)) {
        parentMount = mount;
        break;
      }
    }

    if (parentMount == null) {
      // Create a new in-place encryption mount point: reuse the encoding and suffix saved by the user in "Encryption Settings",
      // Guaranteed to be consistent with OpenList / rclone configuration.
      // Pass sourcePath to make "path binding" take effect first: which file has the user specified for this directory?
      // Which file will be used when encrypting (if not specified, it will fall back to the current default file).
      // When there is a mount point "rooted in the target entry itself", return to the configuration it records -
      // That is the key used to encrypt the contents of the directory in the first place and must remain the same.
      final config = selfMount != null
          ? (await getMasterConfig(path: sourcePath) ?? selfMount.config)
          : await requireMasterConfig(path: sourcePath);
      parentMount = CryptMountPoint(
        physicalPath: parentDir,
        config: config,
        name: p.basename(parentDir),
        isSandboxMode: false,
      );
      // ⚠️ It is strictly prohibited to persist the "storage root directory" as a mount point: its containsPath will hit the entire disk
      // path, the browsing layer then treats the entire storage as an encrypted directory (historical accident: all folders locked,
      // The content is blank after entering), so the browsing layer/decryption layer explicitly ignores the root mount point.
      // This kind of directory uses **temporary mount point**: this encryption uses it to complete encryption and decryption, and subsequent display and opening
      // The browsing layer will rebuild it on demand based on "whether there is indeed ciphertext in the directory" (see file_manager_provider
      // of _ephemeralMountForDir).
      if (!_isStorageRootPath(parentDir)) {
        await CryptMountService.addMountPoint(parentMount);
      }
    } else if (parentMount.config.password.isEmpty) {
      // The persisted mount point may not have a password due to loss of secure storage: fill in the master password** and write it back**,
      // Otherwise, it can be used this time, and decryption fails after restarting → An empty directory is obtained when browsing the page.
      parentMount = parentMount.copyWith(password: masterPassword);
      await CryptMountService.addMountPoint(parentMount);
    }

    // Perform encryption
    final ops = CryptOperations(parentMount);
    if (isDir) {
      await ops.encryptDirectory(
        sourcePath,
        onProgress: onProgress,
        onFileProgress: onFileProgress,
        skipEncrypted: skipEncrypted,
      );
    } else {
      await ops.encryptFile(sourcePath, onFileProgress: onFileProgress);
    }

    // ⚠️ Register "This directory has been encrypted in place" and **must include the storage root directory**.
    // The mount point cannot express the root directory (containsPath will hit the entire disk → the browsing layer will be excluded),
    // So the ciphertext in the root directory loses its support; and the browsing page gets the **virtual path**
    // (does not exist on the disk), even the trick of "reading file headers and comparing magic" cannot be solved——
    // The result is that the ciphertext name is displayed, the click is blank, and the audio, video and pictures cannot be opened.
    // The registry is decoupled from the mount point, and the root directory can be safely recorded for the browsing layer to mount accurately on demand.
    await CryptMountService.addEncryptedDir(parentDir);

    // The old mount point of "root == target entry" must be invalidated: the target directory has now been renamed to ciphertext, and that path is in
    // No longer exists on disk. Leaving it on will cause the browsing layer to regard this **ciphertext directory** as the mount point root.
    // (`containsPath` hits → the virtual path is equal to its own ciphertext name) → displays the ciphertext name and clicks into the blank.
    // Override responsibility has been taken over by the parent directory mount point + registry above.
    // (The exception has been thrown when the rename failed, and you can't get here - the mount point and disk status are always consistent.)
    if (selfMount != null && !p.equals(parentMount.physicalPath, sourcePath)) {
      await CryptMountService.removeMountPoint(selfMount.physicalPath);
      // Historical legacy: When the old version hits a guard here, it will register the directory as "name plain text + subkey cipher text"
      // container. Now that the directory name is ciphertext, this registration is no longer valid (so that it will not be misjudged as an encrypted directory.
      // But there is no need to stay for a long time).
      await CryptMountService.removeInPlaceContainerDir(sourcePath);
    }

    // Note "which file is used for this directory", and the browsing layer will obtain the correct key in O(1) based on this.
    // No need to try it out file by file (scrypt needs to be run once for each CryptMountPoint construct).
    final usedProfile = await CryptProfileService.instance.resolveFor(sourcePath);
    if (usedProfile != null) {
      await CryptProfileService.instance.bindPath(parentDir, usedProfile.id);
    }
  }

  /// Sandbox encrypted files/directories
  ///
  /// The files are moved to the vault folder of the app's private directory, encrypted and
  /// displayed in the vault list.
  Future<void> encryptToSandbox({
    required String sourcePath,
    void Function(int processed, int total)? onProgress,
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    final sandboxMount = await ensureSandboxMount();
    final sourceEntity = FileSystemEntity.typeSync(sourcePath);
    final isDir = sourceEntity == FileSystemEntityType.directory;

    // Duplicate name processing: EME Encryption is deterministic, and entries with the same name must be renamed in the plaintext layer first.
    // Otherwise, the existing entries with the same name in the sandbox will be silently overwritten (the old version uses random IDs, so there will be no conflicts).
    final baseName = await _uniquePlainName(sandboxMount, p.basename(sourcePath));
    final destPath = p.join(sandboxMount.physicalPath, baseName);

    final ops = CryptOperations(sandboxMount);
    late final String encryptedPath;

    if (isDir) {
      // Directory encryption: first copy to the sandbox directory and then encrypt it
      final tempDest = Directory(destPath);
      if (await tempDest.exists()) {
        await tempDest.delete(recursive: true);
      }
      await _copyDirectory(Directory(sourcePath), tempDest);
      await ops.encryptDirectory(destPath, onProgress: onProgress,
          onFileProgress: onFileProgress);
      // encryptDirectory will encrypt the directory name together and calculate the final ciphertext path
      encryptedPath = p.join(
        sandboxMount.physicalPath,
        sandboxMount.crypt.encryptDirName(baseName),
      );
      await Directory(sourcePath).delete(recursive: true);
    } else {
      // File encryption: first copy to the sandbox directory and then encrypt (encryptFile returns the encrypted final path)
      await File(sourcePath).copy(destPath);
      encryptedPath = await ops.encryptFile(destPath,
          onFileProgress: onFileProgress);
      final sourceFile = File(sourcePath);
      if (await sourceFile.exists()) {
        await sourceFile.delete();
      }
    }

    // Record the original path for "restoring to the original location" (the ciphertext name has nothing to do with the original path and cannot be reversed)
    await saveSandboxOrigin(
      encryptedPath: encryptedPath,
      originalPath: sourcePath,
    );
  }

  /// Whether it is a path at the "machine root directory" level.
  ///
  /// This type of path is a **misconfiguration** as a crypt mount point: `containsPath` will hit
  /// all paths on the entire disk and treat the entire storage as an encrypted directory. The
  /// browsing layer, decryption layer and encryption layer must all ignore it consistently,
  /// otherwise there will be a mismatch of "one mount point for encryption and another for
  /// browsing/decryption".
  static bool _isStorageRootPath(String path) =>
      CryptMountService.isStorageRootPath(path);

  /// Find the corresponding mount point (including sandbox mount point) by path. Is the path [path]
  /// located in the directory [dir] (POSIX semantics, does not depend on the running platform)
  static bool _dirContains(String dir, String path) {
    final d = CryptMountService.normalizePosix(dir);
    final t = CryptMountService.normalizePosix(path);
    if (t == d) return true;
    return t.startsWith(d.endsWith('/') ? d : '$d/');
  }

  Future<CryptMountPoint?> _findMountForPath(String path) async {
    final mounts = await CryptMountService.loadMountPoints();
    for (final m in mounts) {
      if (m.containsPath(path)) return m;
    }
    // The persistent mount point cannot express the storage root directory, but the "in-place encrypted directory registry" can.
    // Without this step, in-place encryption at the root directory level will fail even for decryption**
    // (Just throw "The corresponding encrypted mount point was not found").
    // ⚠️ The registration form is empty **cannot** return early: the registration form will be empty after clearing the application data.
    // And that is exactly the scene where the ciphertext detection package below will take over.
    final dirs = await CryptMountService.loadEncryptedDirs();
    RcloneCryptConfig? master;
    for (final d in dirs) {
      if (!_dirContains(d, path)) continue;
      // Derivation of key only after hit: CryptMountPoint constructor will run scrypt, don’t run in vain
      // Pass path to allow binding to take effect first (the directory may use a non-default file)
      master ??= await getMasterConfig(path: path);
      if (master == null) return null;
      return CryptMountPoint(
        physicalPath: d,
        config: master,
        name: p.basename(d),
      );
    }
    // The registration form is also not hit - typical scenario: **application data cleared**. Registration form exists
    // The SharedPreferences is subsequently cleared, but the ciphertext on the disk is still there; the user rebuilds the safe
    // (Same password + salt), the browsing page can be temporarily mounted normally by "there is indeed ciphertext in the directory"
    // Display/open, but the decryption layer throws "Corresponding encryption mount point not found" because the registration cannot be found.
    // Here, the ciphertext is detected upward along the parent directory (the same criteria as temporary mounting of the browsing layer
    // [CryptOperations.dirContainsCiphertext], scan up to the storage root):
    // A hit is regarded as a "directory that has been encrypted in place", and **automatically re-registers** into the registration form.
    // (The safe's "in-place encryption" list is restored), and a mount point is constructed accordingly to complete decryption.
    master ??= await getMasterConfig(path: path);
    if (master == null) return null;
    const storageRoot = '/storage/emulated/0';
    var dir = p.dirname(path);
    while (true) {
      final n = CryptMountService.normalizePosix(dir);
      final insideRoot = n == storageRoot || n.startsWith('$storageRoot/');
      if (!insideRoot) break;
      if (await CryptOperations.dirContainsCiphertext(dir, config: master)) {
        await CryptMountService.addEncryptedDir(dir);
        return CryptMountPoint(
          physicalPath: dir,
          config: master,
          name: p.basename(dir),
        );
      }
      final parent = p.dirname(dir);
      if (parent == dir) break;
      dir = parent;
    }
    return null;
  }

  /// Decrypt files/directories (decrypt files encrypted in place back to the original directory)
  Future<void> decryptInPlace({
    required String encryptedPath,
    void Function(int processed, int total)? onProgress,
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    var mount = await _findMountForPath(encryptedPath);
    if (mount == null) {
      throw Exception('Matching encrypted mount not found');
    }
    // The password for the persistent mount point is not written to the disk → Complete it with the master password, otherwise the decryption will fail.
    // Pass encryptedPath: The file may be bound to a non-default file, and the default file will not be decrypted.
    if (mount.config.password.isEmpty) {
      mount = mount.copyWith(
        password: await requireMasterPassword(path: encryptedPath),
      );
    }

    // What comes from the browsing page is the **virtual (decrypted) path**, which does not exist on the disk——
    // It must be restored to the real physical path first, otherwise FileSystemEntity.typeSync is judged as
    // notFound, subsequent processing by "File" will inevitably fail.
    if (FileSystemEntity.typeSync(encryptedPath) == FileSystemEntityType.notFound) {
      encryptedPath = await mount.resolvePhysicalPath(encryptedPath);
    }

    final entityType = FileSystemEntity.typeSync(encryptedPath);
    final isDir = entityType == FileSystemEntityType.directory;

    final ops = CryptOperations(mount);
    if (isDir) {
      await ops.decryptDirectory(encryptedPath, onProgress: onProgress,
          onFileProgress: onFileProgress);
    } else {
      await ops.decryptFile(encryptedPath, onFileProgress: onFileProgress);
    }

    // The directory has been restored to plain text: log out from the "In-Place Encrypted Directory Registration Form",
    // Otherwise the browsing layer will continue to process it as an encrypted directory (still showing ciphertext/empty directory after decryption).
    //
    // ⚠️ You must **confirm that there is no ciphertext** in the directory before logging out: when only one of the files is decrypted,
    // There may be other encrypted files in the same directory. If you log out hastily, the remaining files will return to their encrypted names.
    final parentDir = p.dirname(encryptedPath);
    final stillEncrypted = await CryptOperations.dirContainsCiphertext(
      parentDir,
      config: mount.config,
    );
    if (!stillEncrypted) {
      await CryptMountService.removeEncryptedDir(parentDir);
      // The registration of "mount point root container" is also invalid: the last ciphertext is gone, it is a plaintext directory
      await CryptMountService.removeInPlaceContainerDir(parentDir);
    }

    // After the entire directory is decrypted, it is also plain text: if it had been registered before (the encrypted file was directly released internally),
    // Log out as well, including all its subdirectory records.
    // (The "mount point root container" registration is deregistered by `CryptOperations.decryptDirectory` by itself,
    // I won’t repeat it here; the `parentDir` above deals with “the last ciphertext in the container is gone”)
    if (isDir) {
      try {
        final plainDir = p.join(
          p.dirname(encryptedPath),
          mount.crypt.decryptDirName(p.basename(encryptedPath)),
        );
        await CryptMountService.removeEncryptedDir(plainDir);
      } catch (_) {}
    }
  }

  /// Decrypt files/directories from the sandbox and return to original location
  Future<void> decryptFromSandbox({
    required String sandboxPath,
    required String originalPath,
    void Function(int processed, int total)? onProgress,
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    // ensureSandboxMount will be completed internally with the master password (the persistent mount point does not write the password to disk)
    final sandboxMount = await ensureSandboxMount();

    final entityType = FileSystemEntity.typeSync(sandboxPath);
    final isDir = entityType == FileSystemEntityType.directory;

    final ops = CryptOperations(sandboxMount);

    if (isDir) {
      // Directory decryption: decrypt first (decryptDirectory will decrypt the directory name and rename it)
      await ops.decryptDirectory(sandboxPath, onProgress: onProgress,
          onFileProgress: onFileProgress);
      // Calculate the actual path after decryption (the directory has been renamed, the original sandboxPath no longer exists)
      final decryptedDirPath = p.join(
        p.dirname(sandboxPath),
        sandboxMount.crypt.decryptDirName(p.basename(sandboxPath)),
      );
      final originalDir = Directory(originalPath);
      if (await originalDir.exists()) {
        await originalDir.delete(recursive: true);
      }
      await Directory(p.dirname(originalPath)).create(recursive: true);
      await _moveOrCopy(decryptedDirPath, originalPath, isDir: true);
    } else {
      // ⚠️ The old implementation relies on "traversing the sandbox directory to find the first non-.bin file" to locate the decryption result:
      // ① The judgment fails when the suffix is configurable (base64 / empty suffix);
      // ② As long as there are multiple files in the sandbox, the wrong file will be retrieved.
      // decryptFile directly returns the real path after decryption, use this instead.
      final decryptedPath = await ops.decryptFile(sandboxPath,
          onFileProgress: onFileProgress);
      final originalFile = File(originalPath);
      if (await originalFile.exists()) {
        await originalFile.delete();
      }
      await Directory(p.dirname(originalPath)).create(recursive: true);
      await _moveOrCopy(decryptedPath, originalPath, isDir: false);
    }

    // Restored, clear source records
    await removeSandboxOrigin(sandboxPath);
  }

  /// Moving files/directories across partitions (EXDEV) automatically degrades to copy + delete
  ///
  /// The sandbox is located in the application private directory (/data/data/...) and restored to
  /// external storage (/storage/emulated/0). It will almost certainly cross the file system.
  /// `rename` will throw an exception, so it must be downgraded.
  Future<void> _moveOrCopy(String from, String to, {required bool isDir}) async {
    try {
      if (isDir) {
        await Directory(from).rename(to);
      } else {
        await File(from).rename(to);
      }
      return;
    } catch (_) {
      // Cross-partition failure, degraded to copy + delete
    }
    if (isDir) {
      await _copyDirectory(Directory(from), Directory(to));
      await Directory(from).delete(recursive: true);
    } else {
      await File(from).copy(to);
      await File(from).delete();
    }
  }

  /// Get the list of encrypted files in the sandbox (decrypted file names)
  Future<List<CryptFileEntry>> listSandboxFiles() async {
    final sandboxMount = await ensureSandboxMount();
    final vfs = CryptVFS();
    vfs.mount(sandboxMount);
    final entries = await vfs.listDirectory(sandboxMount.physicalPath);
    return entries;
  }

  // ---------------------------------------------------------------------------
  // Sandbox raw path mapping
  //
  // Sandbox encryption will move the file out of its original location, and the ciphertext file name is the encryption result of EME (regardless of the original path).
  // Therefore, "restoring to the original position" must additionally record the source. The old version V2/V3 saves originalPath
  // In VaultFileRecord, the new version of crypt sandbox does not have disk placement records, so it is maintained by SharedPreferences.
  // "Encrypted physical path → original path" mapping.
  // ---------------------------------------------------------------------------

  /// SharedPreferences key: JSON mapping for sandboxed path → original path
  static const String _kSandboxOrigins = 'vault_sandbox_origins';

  Future<Map<String, String>> _readOriginMap() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_kSandboxOrigins);
    if (raw == null || raw.isEmpty) return <String, String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry('$k', '$v'));
      }
    } catch (_) {}
    return <String, String>{};
  }

  Future<void> _writeOriginMap(Map<String, String> map) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSandboxOrigins, jsonEncode(map));
  }

  /// Read all sandbox original path mappings (read once to avoid one-by-one IO when rendering the
  /// list)
  Future<Map<String, String>> getSandboxOrigins() => _readOriginMap();

  /// Query the original path of a single encrypted entry (returns null if no record exists)
  Future<String?> getSandboxOrigin(String encryptedPath) async {
    return (await _readOriginMap())[encryptedPath];
  }

  /// Record the original path of the sandbox entry
  Future<void> saveSandboxOrigin({
    required String encryptedPath,
    required String originalPath,
  }) async {
    final map = await _readOriginMap();
    map[encryptedPath] = originalPath;
    await _writeOriginMap(map);
  }

  /// Delete the original path record of the sandbox entry (called when the file is removed to avoid
  /// unlimited growth of the mapping)
  Future<void> removeSandboxOrigin(String encryptedPath) async {
    final map = await _readOriginMap();
    if (map.remove(encryptedPath) != null) {
      await _writeOriginMap(map);
    }
  }

  /// Batch merge sandbox original path mapping (used during backup and recovery)
  Future<void> saveSandboxOrigins(Map<String, String> origins) async {
    if (origins.isEmpty) return;
    final map = await _readOriginMap();
    map.addAll(origins);
    await _writeOriginMap(map);
  }

  // ---------------------------------------------------------------------------
  // Portable backup/restore
  //
  // Backup package format (zip):
  // sandbox/** → All ciphertexts under the sandbox vault_crypt/ (preserve the directory structure)
  // crypt_config.json → master password/salt/encoding/suffix + mount point list + source mapping
  //
  // ⚠️ Since the ciphertext is protected by the master password, the backup package must contain the master password to achieve "one-click restore after changing the device".
  // The export/import user interface must clearly prompt the user to keep the file safe.
  // ---------------------------------------------------------------------------

  /// Configuration file name in the backup package
  static const String _kBackupConfigName = 'crypt_config.json';

  /// Directory name prefix of the sandbox ciphertext in the backup package
  static const String _kBackupSandboxPrefix = 'sandbox/';

  /// Export portable backup to [destDir], returning the resulting zip path.
  ///
  /// The configuration block (master password, archive password, mount point, source mapping) is
  /// encrypted with [passphrase] and [BackupSecretsCodec] (scrypt + XSalsa20-Poly1305) before being
  /// written into the backup package. No credentials appear in the plain text in the package. The
  /// password is obtained from the user by the caller (UI).
  Future<String> exportBackup(
    String destDir, {
    required String passphrase,
  }) async {
    if (passphrase.isEmpty) {
      throw ArgumentError.value(passphrase, 'passphrase', 'must not be empty');
    }
    final outDir = Directory(destDir);
    if (!await outDir.exists()) {
      await outDir.create(recursive: true);
    }

    final archive = Archive();

    // 1) Sandbox ciphertext
    final sandboxDir = Directory(await getSandboxDir());
    if (await sandboxDir.exists()) {
      await for (final ent in sandboxDir.list(recursive: true)) {
        if (ent is! File) continue;
        if (p.basename(ent.path) == '.nomedia') continue;
        final rel = p.relative(ent.path, from: sandboxDir.path);
        final bytes = await ent.readAsBytes();
        archive.addFile(
          ArchiveFile('$_kBackupSandboxPrefix${rel.replaceAll(r'\', '/')}',
              bytes.length, bytes),
        );
      }
    }

    // 2) Configuration and source mapping
    final prefs = await SharedPreferences.getInstance();
    final mounts = await CryptMountService.loadMountPoints();
    final profiles = await CryptProfileService.instance.loadProfiles();
    final bindings = await CryptProfileService.instance.loadBindings();
    final config = <String, dynamic>{
      // v3: Added profiles (multiple sets of passwords + salting) and bindings (path → file)
      'version': 3,
      'profiles': profiles.map((e) => e.toJson()).toList(),
      'bindings': bindings,
      'password': prefs.getString(kMasterPasswordKey) ?? '',
      'salt': prefs.getString(kMasterSaltKey) ?? '',
      'filenameEncoding': prefs.getString(kFilenameEncodingKey) ?? 'base32',
      'encryptedSuffix': prefs.getString(kEncryptedSuffixKey) ?? '.bin',
      'mounts': mounts
          .where((m) => !m.isSandboxMode)
          .map((m) => <String, dynamic>{
                'physicalPath': m.physicalPath,
                'name': m.name,
                'salt': m.config.salt ?? '',
                'filenameEncoding': m.config.filenameEncoding.name,
                'encryptedSuffix': m.config.encryptedSuffix,
              })
          .toList(),
      // The key of source mapping is an absolute path, which will be invalid across devices → Save the path of the relative sandbox directory
      'origins': (await getSandboxOrigins()).map(
        (k, v) => MapEntry(
          p.relative(k, from: sandboxDir.path).replaceAll(r'\', '/'),
          v,
        ),
      ),
    };
    // There is a master password/file password in the configuration, which must be encrypted before it can be downloaded to disk; plain text JSON is not allowed in the backup package.
    final cfgBytes = utf8.encode(
      jsonEncode(await BackupSecretsCodec.encrypt(config, passphrase)),
    );
    archive.addFile(ArchiveFile(_kBackupConfigName, cfgBytes.length, cfgBytes));

    final ts = DateTime.now()
        .toIso8601String()
        .replaceAll(RegExp(r'[^0-9]'), '')
        .substring(0, 14);
    final zipBytes = ZipEncoder().encode(archive);
    if (zipBytes == null) {
      throw Exception('Failed to create backup package');
    }
    final outPath = p.join(destDir, 'z3nf113_vault_backup_$ts.zip');
    await File(outPath).writeAsBytes(zipBytes);
    return outPath;
  }

  /// Restore from portable backup. Returns the number of restored sandbox entries.
  ///
  /// The sandbox ciphertext is written back to `vault_crypt/` according to the backup content (the
  /// same name is based on the backup), and the master password/salt/encoding/suffix, in-place
  /// encryption mount point and source mapping are restored.
  ///
  /// [askPassphrase]: When the configuration block is in encrypted format (new backup), the service
  /// calls back the UI to get the password; Return null/empty string = user cancels ⇒ The entire
  /// recovery is invalid (neither the sandbox nor the configuration is changed); [wrongPassphrase]
  /// = The last password was wrong, and the UI should prompt to re-enter it. Password verification
  /// is completed before clearing the sandbox, and incorrect entry/cancellation will not destroy
  /// the existing safe. Backups of older clear-text configurations can still be imported.
  Future<int> importBackup(
    String zipPath, {
    Future<String?> Function(bool wrongPassphrase)? askPassphrase,
  }) async {
    final bytes = await File(zipPath).readAsBytes();
    final archive = ZipDecoder().decodeBytes(bytes);

    final sandboxDir = Directory(await getSandboxDir());

    // 1) First remove and decrypt the configuration block. Encrypted backups must pass password verification before modifications to the sandbox are allowed.
    Map<String, dynamic>? config;
    for (final f in archive) {
      if (!f.isFile || f.name != _kBackupConfigName) continue;
      Map<String, dynamic>? decoded;
      try {
        decoded = jsonDecode(utf8.decode(f.content as List<int>))
            as Map<String, dynamic>;
      } catch (_) {
        decoded = null;
      }
      if (decoded == null) break;
      if (decoded['scheme'] == BackupSecretsCodec.scheme) {
        if (askPassphrase == null) {
          throw const BackupPassphraseCancelledException();
        }
        var wrong = false;
        while (true) {
          final pass = await askPassphrase(wrong);
          if (pass == null || pass.isEmpty) {
            throw const BackupPassphraseCancelledException();
          }
          try {
            config = await BackupSecretsCodec.decrypt(decoded, pass);
            break;
          } on BackupPassphraseException {
            wrong = true;
          }
        }
      } else {
        // Legacy backup: configured as clear text JSON to maintain backward compatibility.
        config = decoded;
      }
      break;
    }

    // 2) Verify all sandbox entry names before moving the existing sandbox: `../`/absolute path in the malicious backup
    // The file cannot be written out of vault_crypt/ (Zip Slip), nor can the user's existing ciphertext be cleared first.
    // The error occurred during writing.
    for (final f in archive) {
      if (!f.isFile || !f.name.startsWith(_kBackupSandboxPrefix)) continue;
      final rel = f.name.substring(_kBackupSandboxPrefix.length);
      if (ArchiveService.safeExtractPath(sandboxDir.path, rel) == null) {
        throw ArchiveUnsafeEntryException(f.name);
      }
    }

    // Recovery semantics: Clear the current sandbox contents to avoid the remains of old ciphertext (possibly encrypted by another set of master passwords),
    // This results in entries in the list that can never be solved.
    if (await sandboxDir.exists()) {
      await for (final ent in sandboxDir.list()) {
        if (p.basename(ent.path) == '.nomedia') continue;
        try {
          await ent.delete(recursive: true);
        } catch (_) {}
      }
    }

    var imported = 0;
    for (final f in archive) {
      if (!f.isFile) continue;
      final name = f.name;
      if (name == _kBackupConfigName) continue;
      if (!name.startsWith(_kBackupSandboxPrefix)) continue;
      final rel = name.substring(_kBackupSandboxPrefix.length);
      final outPath = ArchiveService.safeExtractPath(sandboxDir.path, rel);
      if (outPath == null) {
        // The above pre-verification has been intercepted, and it is kept here to prevent logical rollback.
        throw ArchiveUnsafeEntryException(name);
      }
      final outFile = File(outPath);
      await outFile.parent.create(recursive: true);
      await outFile.writeAsBytes(f.content as List<int>);
      imported++;
    }

    if (config == null) return imported;

    // Recover master password/salt/encoding/suffix
    final password = config['password'] as String? ?? '';
    final prefs = await SharedPreferences.getInstance();
    if (password.isNotEmpty) {
      await prefs.setString(kMasterPasswordKey, password);
      await prefs.setString(kMasterSaltKey, config['salt'] as String? ?? '');
      await prefs.setString(
          kFilenameEncodingKey, config['filenameEncoding'] as String? ?? 'base32');
      await prefs.setString(
          kEncryptedSuffixKey, config['encryptedSuffix'] as String? ?? '.bin');
    }

    // ⚠️ The master password may have changed with the backup → Clear all old mount points and rebuild according to the backup
    // (The sandbox mount point is rebuilt on demand by ensureSandboxMount with the new master password)
    await CryptMountService.saveMountPoints(const []);

    // Restore configuration files and path bindings (v3 backup package).
    // The old backup package does not have the profiles field → keep the existing archive unchanged and only restore a single set of master passwords.
    final profileList = config['profiles'];
    if (profileList is List) {
      final restored = profileList
          .whereType<Map<String, dynamic>>()
          .map(CryptProfile.fromJson)
          .where((e) => e.id.isNotEmpty && e.password.isNotEmpty)
          .toList();
      if (restored.isNotEmpty) {
        await CryptProfileService.instance.saveProfiles(restored);
        final rawBindings = config['bindings'];
        if (rawBindings is Map) {
          await CryptProfileService.instance.saveBindings(
            rawBindings.map((k, v) => MapEntry('$k', '$v')),
          );
        } else {
          await CryptProfileService.instance.saveBindings(<String, String>{});
        }
      }
    }

    // Restoring an encrypted mount point in place
    final mountList = config['mounts'];
    if (mountList is List) {
      for (final item in mountList) {
        if (item is! Map) continue;
        final map = item.cast<String, dynamic>();
        final path = map['physicalPath'] as String? ?? '';
        if (path.isEmpty) continue;
        final encName = map['filenameEncoding'] as String? ?? 'base32';
        final salt = map['salt'] as String? ?? '';
        await CryptMountService.addMountPoint(
          CryptMountPoint(
            physicalPath: path,
            config: RcloneCryptConfig(
              password: password,
              salt: salt.isEmpty ? null : salt,
              filenameEncryption: FilenameEncryption.standard,
              directoryNameEncryption: true,
              filenameEncoding: FilenameEncoding.values.firstWhere(
                (e) => e.name == encName,
                orElse: () => FilenameEncoding.base32,
              ),
              encryptedSuffix: map['encryptedSuffix'] as String? ?? '.bin',
            ),
            name: map['name'] as String? ?? 'Encrypted folder',
            isSandboxMode: false,
          ),
        );
      }
    }

    // Restore source mapping (the backup is a relative path and is reorganized into an absolute path according to the local sandbox directory)
    final origins = config['origins'];
    if (origins is Map) {
      final relPairs = origins.map((k, v) => MapEntry('$k', '$v'));
      await saveSandboxOrigins(
        relPairs.map((k, v) => MapEntry(p.join(sandboxDir.path, k), v)),
      );
    }

    // ⚠️ The sandbox mount point must be rebuilt here: `saveMountPoints(const [])` above will
    // The two types of mount points, "Sandbox" and "In-Place Encryption", are cleared together (both are stored in the same table). cipher text though
    // `vault_crypt/` has been written back, but the safe list (`_loadCryptSandboxRecords` is only in
    // Entries will be enumerated only if there is a `isSandboxMode` mount point) and will be returned because the sandbox mount point cannot be found.
    // Empty list - the performance that the user sees is exactly "Prompt that the recovery is successful and the number is correct, but the sandbox list
    // Cannot see the recovered files" (the files are actually on the disk).
    // `ensureSandboxMount()` Go to `getSandboxConfig()` internally, and take the one just restored this time.
    // Master password/salt/encoding/suffix, so the reconstructed mount point will definitely be able to decrypt the ciphertext in the backup.
    if (await sandboxDir.exists()) {
      try {
        await ensureSandboxMount();
      } catch (e) {
        // The backup does not carry the master password (old package)/the user has not configured the master password: you can only keep it if you can’t unlock it.
        // "The list is empty", but the entire import cannot be judged as failed because of this (the file has been restored).
        debugPrint('[vault] Failed to rebuild sandbox mount point after recovery: $e');
      }
    }

    return imported;
  }

  // ---------------------------------------------------------------------------
  // Duplicate name processing in sandbox
  // ---------------------------------------------------------------------------

  /// Compute a non-conflicting **cleartext** target name for entries into the sandbox.
  ///
  /// ⚠️ EME File name encryption is deterministic (same as plain text + same password → same as
  /// cipher text). The cipher text name on the disk has nothing to do with the original path, so it
  /// cannot be judged by "whether the plain text path exists" (the cipher text name is stored in
  /// the sandbox). The set of **decryption names** occupied by the sandbox must be enumerated to
  /// remove duplicates, otherwise the import of files with the same name will be silently
  /// overwritten.
  Future<String> _uniquePlainName(
    CryptMountPoint mount,
    String baseName,
  ) async {
    Set<String> existing;
    try {
      final lister = CryptDirectoryLister(mount);
      final entries = await lister.listDirectory(mount.physicalPath);
      existing = entries.map((e) => e.name).toSet();
    } catch (_) {
      // When the enumeration fails, it degenerates into no judgment to avoid blocking the import.
      return baseName;
    }

    if (!existing.contains(baseName)) return baseName;

    final ext = p.extension(baseName);
    final stem = p.basenameWithoutExtension(baseName);
    var i = 2;
    while (true) {
      final candidate = ext.isEmpty ? '${stem}_$i' : '${stem}_$i$ext';
      if (!existing.contains(candidate)) return candidate;
      i++;
    }
  }

  /// Copy directory (recursively)
  Future<void> _copyDirectory(Directory source, Directory dest) async {
    if (!await dest.exists()) {
      await dest.create(recursive: true);
    }
    await for (final entity in source.list(recursive: false)) {
      if (entity is File) {
        final newPath = p.join(dest.path, p.basename(entity.path));
        await entity.copy(newPath);
      } else if (entity is Directory) {
        final newDir = Directory(p.join(dest.path, p.basename(entity.path)));
        await _copyDirectory(entity, newDir);
      }
    }
  }

  /// Temporarily decrypt the file to the system temporary directory and return the temporary file
  /// path
  ///
  /// Used to preview files in the safe, temporary files should be deleted after use.
  Future<File> decryptToTemp({
    required String encryptedPath,
  }) async {
    var mount = await _findMountForPath(encryptedPath);
    if (mount == null) {
      throw Exception('Matching encrypted mount not found');
    }
    // The password for the persistent mount point is not written to the disk → Complete it with the master password, otherwise the decryption will fail.
    // Pass encryptedPath: The file may be bound to a non-default file, and the default file will not be decrypted.
    if (mount.config.password.isEmpty) {
      mount = mount.copyWith(
        password: await requireMasterPassword(path: encryptedPath),
      );
    }

    // Decrypt to temporary directory
    final tempDir = await getTemporaryDirectory();
    final tempFilePath = p.join(tempDir.path, 'vault_temp_${DateTime.now().millisecondsSinceEpoch}_${p.basename(encryptedPath)}');

    final ops = CryptOperations(mount);
    // First copy the encrypted file to a temporary directory and then decrypt it in place
    final tempEncryptedPath = '$tempFilePath.enc';
    await File(encryptedPath).copy(tempEncryptedPath);

    // ⚠️ The old implementation relies on "the file name starts with tempFilePath" to find the decryption result, but tempFilePath is embedded in
    // **Cryptotext name**, after decryption, the file name has been restored to plain text. The prefix will never match, and the undecrypted file name will eventually be returned.
    // .enc file (preview must fail). decryptFile directly returns the real path after decryption, use this instead.
    final decryptedPath = await ops.decryptFile(tempEncryptedPath);
    return File(decryptedPath);
  }

}
