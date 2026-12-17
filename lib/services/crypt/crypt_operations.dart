/// Encrypted directory enumeration and in-place encryption and decryption operations
///
/// Provides file list enumeration of encrypted directories (automatic decryption of file names), as
/// well as in-place encryption and decryption operations of files/folders.
library;

import 'dart:io';
import 'package:path/path.dart' as p;
import '../../core/utils.dart';
import 'crypt_batch_runner.dart';
import 'crypt_stream_server.dart';
import 'crypt_mount.dart';
import 'crypt_mount_service.dart';
import 'crypt_tree_walker.dart';
import 'rclone_crypt.dart';

/// Encrypted file items (returned when enumerating directories)
class CryptFileEntry {
  /// Decrypted file name
  final String name;

  /// Decrypted full path (virtual path)
  final String virtualPath;

  /// Encrypted full path (physical path)
  final String physicalPath;

  /// Is it a directory?
  final bool isDirectory;

  /// Decrypted file size (valid only for files)
  final int size;

  /// last modified time
  final DateTime modified;

  /// Whether it is actually encrypted (the file name/directory name is decrypted successfully).
  /// When used to browse the page, only the truly encrypted entries will display the 🔐 badge, and
  /// the rest will be displayed normally.
  final bool isEncrypted;

  /// "Clear text name conflict": There is a plain text entry with the same decrypted name of this
  /// project in the same parent directory.
  ///
  /// Typical scenario: The camera cannot detect the ciphertext directory (the name is ciphertext),
  /// rebuild the plaintext directory with the same name and continue writing new photos → When
  /// browsing the parent directory, the virtual paths of the ciphertext entry (displaying the
  /// decrypted name) and the plaintext entry completely overlap, and the "plaintext already exists"
  /// short circuit of `resolvePhysicalPath` will cause both entries to open the plaintext directory
  /// → the user will see "Everything clicked is a new file, and the encrypted content disappears."
  /// The browsing layer should instead use [physicalPath] as the jump path for this entry.
  final bool plainNameClash;

  CryptFileEntry({
    required this.name,
    required this.virtualPath,
    required this.physicalPath,
    required this.isDirectory,
    this.size = 0,
    required this.modified,
    this.isEncrypted = false,
    this.plainNameClash = false,
  });

  /// File extension (decrypted)
  String get extension => p.extension(name);
}

/// A group of picture brothers in the encrypted directory: the address that can be directly
/// rendered + the display name (the two are of equal length and parallel).
class CryptImageSiblings {
  /// An address that can be given directly to the image viewer for rendering: the plain text is the
  /// local path, the encrypted entry is the streaming decryption URL.
  final List<String> paths;

  /// A display name equal to [paths] (the encrypted entry is the real file name after decryption).
  final List<String> names;

  const CryptImageSiblings(this.paths, this.names);
}

/// Collect pictures in the same directory as [current] for the picture viewer to slide left and
/// right to switch to the previous/next picture.
///
/// Encrypted items are ciphertext (or `cryptremote://` virtual paths) on the disk and cannot be
/// rendered by the viewer itself. They must be switched to streaming decryption URL first - when
/// the streaming server is not running, encrypted items cannot be rendered, and null is returned
/// directly to single display, and items that cannot be rendered are not added to the list (that
/// will cause a blank page to appear during the sliding process).
///
/// ⚠️ **Must be asynchronous**: The function must start with `await
/// CryptStreamServer.instance.ensureInitialized()`. The streaming decryption server is only started
/// at the end of the provider's `_ensureCryptMountsLoaded()`, while the safe (sandbox) and "remote
/// encryption" browsing page go through `CryptMountService` + `CryptDirectoryLister`, without
/// touching the provider's mount point cache ⇒ The server **has not started yet** when the user
/// clicks on the encrypted image for the first time. The old implementation of synchronous reading
/// `isRunning` gets false and returns null directly ⇒ The viewer only gets 1 picture ⇒ "In-place
/// encryption can slide left and right, but sandbox encryption cannot slide left and right"
/// (difference reported by user on 2026-10-19).
Future<CryptImageSiblings?> collectCryptImageSiblings(
  List<CryptFileEntry> entries,
  CryptFileEntry current, {
  /// The mount point to which the entry belongs (vault sandbox/encrypted in place directory).
  /// Register to the streaming server as soon as you get it: The sandbox directory may not have
  /// been covered by the provider's mount point cache. If you don't register, the streaming request
  /// will be 404 (the picture will be displayed as a circle/blank).
  CryptMountPoint? mount,
}) async {
  if (!FileUtils.isImage(current.name)) return null;
  try {
    await CryptStreamServer.instance.ensureInitialized();
    if (mount != null) {
      if (mount.isRemote) {
        CryptStreamServer.instance.registerRemoteMount(mount);
      } else {
        CryptStreamServer.instance.registerMount(mount);
      }
    }
  } catch (_) {}
  final streamReady = CryptStreamServer.instance.isRunning;
  final paths = <String>[];
  final names = <String>[];
  for (final e in entries) {
    if (e.isDirectory || !FileUtils.isImage(e.name)) continue;
    if (e.isEncrypted) {
      // Name decryption is successful ⇒ There must be ciphertext on the disk, and only streaming decryption can be used.
      if (!streamReady) return null;
      paths.add(CryptStreamServer.instance.getStreamUrl(e.virtualPath));
    } else if (e.virtualPath.startsWith('cryptremote://')) {
      // **Cleartext** entry in the remote encrypted directory: `cryptremote://` The virtual path can neither be rendered directly,
      // Also not suitable for stuffing streaming decryption links (that are not ciphertext). Skip to avoid blank pages.
      continue;
    } else if (await File(e.virtualPath).exists()) {
      // Plain text that actually exists on disk (plain unencrypted file) → render directly.
      paths.add(e.virtualPath);
    } else {
      // "The name is not solved" but there is no such plaintext path on the disk ⇒ In fact, it is ciphertext (in the sandbox
      // When the directory name is not encrypted, decryptFileName will degenerate into an identity function, and isEncrypted may be false).
      if (!streamReady) return null;
      paths.add(CryptStreamServer.instance.getStreamUrl(e.virtualPath));
    }
    names.add(e.name);
  }
  return paths.isEmpty ? null : CryptImageSiblings(paths, names);
}

/// Encrypted directory enumerator
class CryptDirectoryLister {
  final CryptMountPoint _mount;

  CryptDirectoryLister(this._mount);

  /// Enumerate files and subdirectories in an encrypted directory
  ///
  /// [virtualDirPath] Decrypted directory path (virtual path)
  /// [showHidden] Whether to display hidden files
  /// When [onlyEncrypted] is true, only entries whose file names/directory names can be successfully decrypted are returned.
  /// Used in the "Vault-In-Place Encryption" list to avoid showing unencrypted ordinary files in the mount point as encrypted.
  Future<List<CryptFileEntry>> listDirectory(
    String virtualDirPath, {
    bool showHidden = false,
    bool onlyEncrypted = false,
  }) async {
    // Convert virtual paths to physical paths.
    //
    // ⚠️ Must use resolvePhysicalPath, cannot use virtualToPhysical directly:
    // The latter uses encryptFileName for the **last paragraph** (an encryption suffix will be appended), and the directory name is in
    // There is no suffix in rclone - so it is calculated when "click on the encrypted folder to enter"
    // `<ciphertext directory name>.bin` does not exist on disk → throw Directory not found →
    // The entire directory on the browsing page is blank (the user sees "The folder disappears/cannot be opened").
    // resolvePhysicalPath contains two levels of "retry with suffix removal + directory scanning and reverse checking".
    var physicalDirPath = await _mount.resolvePhysicalPath(virtualDirPath);
    if (!await Directory(physicalDirPath).exists()) {
      if (await Directory(virtualDirPath).exists()) {
        // "Unencrypted ordinary subdirectory" in the mount point: it is plain text, and can be enumerated directly as plain text
        physicalDirPath = virtualDirPath;
      } else {
        throw FileSystemException('Directory not found', physicalDirPath);
      }
    }

    final dir = Directory(physicalDirPath);
    if (!await dir.exists()) {
      throw FileSystemException('Directory not found', physicalDirPath);
    }

    final entries = <CryptFileEntry>[];
    final entities = await dir.list().toList();

    for (final entity in entities) {
      final physicalName = p.basename(entity.path);

      // Skip the rclone crypt configuration file
      if (physicalName == 'rclone.conf' || physicalName == '.rclone.conf') {
        continue;
      }

      // Skip temporary files in the middle of encryption/decryption (failure residues should not be displayed to the user)
      if (physicalName.endsWith(CryptOperations._tmpSuffix)) {
        continue;
      }

      // Try to decrypt filename
      String virtualName;
      var decryptionSucceeded = false;
      try {
        if (entity is Directory) {
          virtualName = _mount.crypt.decryptDirName(physicalName);
        } else {
          virtualName = _mount.crypt.decryptFileName(physicalName);
        }
        decryptionSucceeded = true;
      } catch (_) {
        // Decryption failed. It may not be an encrypted file. Keep the original name.
        virtualName = physicalName;
      }

      // The Vault "Encrypted in Place" list should only show actual encrypted files/directories.
      //
      // ⚠️ The criterion **cannot** be used when "no exception was thrown above": `directoryNameEncryption=false`
      // `decryptDirName` degenerates into an identity function (returns as is, never throws), so **any** directory name
      // It is considered "decryption successful" ⇒ The safe list treats all ordinary folders in the mount point as encrypted entries
      // List it out (user feedback: After changing the configuration to "Unencrypted directory name", the list appears for all files under the storage root.
      // folder; change it back to the "encrypted directory name" and only the real one remains - because the only difference between it and the previous one is this criterion).
      // The same applies to the file name side (the name does not participate in encryption when `filenameEncryption=off` is used).
      // Use [CryptOperations.isCipherDirName] / [isCipherFileName] instead
      // **Round trip verification** Criterion: Once the name mapping degenerates into identity, it must return false (i.e.
      // "Name-level signal invalid ⇒ Disrecognized"), which has the same source as the encryption judgment of the browsing layer, to avoid "the list contains,
      // It is not actually encrypted."
      if (onlyEncrypted) {
        final reallyCipher = entity is Directory
            ? CryptOperations.isCipherDirName(physicalName, _mount)
            : CryptOperations.isCipherFileName(physicalName, _mount);
        if (!reallyCipher) {
          continue;
        }
      }

      // Hidden file filtering
      if (!showHidden && virtualName.startsWith('.')) {
        continue;
      }

      // Calculate file size (decrypted size)
      var size = 0;
      if (entity is File) {
        try {
          final stat = await entity.stat();
          size = calculateDecryptedSize(stat.size);
        } catch (_) {
          size = 0;
        }
      }

      final stat = await entity.stat();

      entries.add(CryptFileEntry(
        name: virtualName,
        virtualPath: p.join(virtualDirPath, virtualName),
        physicalPath: entity.path,
        isDirectory: entity is Directory,
        size: size,
        modified: stat.modified,
        isEncrypted: decryptionSucceeded,
      ));
    }

    // Plaintext same-name conflict flag: When the decrypted name is the same as the disk name of a **plaintext entry** in the same directory,
    // The virtual path of the ciphertext entry will coincide with the real path of the plaintext entry (the two entries in the browsing layer point to
    // The same path, and the "clear text already exists" short circuit of resolvePhysicalPath will make them all
    // falls on the plaintext directory). After marking, the browsing layer uses physicalPath directly to the ciphertext entry.
    final plainNames = entries
        .where((e) => !e.isEncrypted)
        .map((e) => e.name)
        .toSet();
    if (plainNames.isNotEmpty) {
      for (var i = 0; i < entries.length; i++) {
        final e = entries[i];
        if (e.isEncrypted && plainNames.contains(e.name)) {
          entries[i] = CryptFileEntry(
            name: e.name,
            virtualPath: e.virtualPath,
            physicalPath: e.physicalPath,
            isDirectory: e.isDirectory,
            size: e.size,
            modified: e.modified,
            isEncrypted: e.isEncrypted,
            plainNameClash: true,
          );
        }
      }
    }

    entries.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

    return entries;
  }
}

/// In-place encryption/decryption operations
class CryptOperations {
  final CryptMountPoint _mount;

  CryptOperations(this._mount);

  /// Whether the name is **possibly** an rclone crypt ciphertext (plain string test: zero I/O, zero
  /// key derivation).
  ///
  /// According to strict alignment [FilenameCipher]: ciphertext body = PKCS7 padded to EME
  /// ciphertext in multiples of 16 bytes, and then base32/base64 encoded. Therefore, "it can be
  /// decoded by the corresponding encoding after removing the configuration suffix, and the number
  /// of bytes is a multiple of 16" (except for base32768, see the comments in the implementation).
  /// This step can filter out most common names (DCIM / Download / Android / IMG_20260101.jpg...),
  /// and is used for low-cost pre-screening of "should this directory be treated as an encrypted
  /// directory?"
  ///
  /// ⚠️ Just a **necessary but not sufficient** condition: after hitting, you still need to press
  /// the RCLONE magic in the file header to confirm again.
  static bool mayBeCipherName(String name, RcloneCryptConfig config) {
    final stems = <String>[name];
    final suffix = config.encryptedSuffix;
    // File name decryption will strip off the configuration suffix first; directory name decryption will not strip off the suffix - try both forms.
    // (By the way, it is compatible with "suffix configuration and encryption are inconsistent", such as OpenList empty suffix + local.bin)
    if (suffix.isNotEmpty && name.endsWith(suffix)) {
      stems.add(name.substring(0, name.length - suffix.length));
    }
    for (final stem in stems) {
      if (stem.isEmpty) continue;
      try {
        final raw = decodeFilename(stem, config.filenameEncoding);
        if (raw.isEmpty) continue;
        if (config.filenameEncoding == FilenameEncoding.base32768) {
          // base32768 carries 15 bits per character, and 15*number of characters is not a multiple of 8,
          // The number of bytes obtained by decoding is not necessarily a multiple of 16, and only the lower limit of the length can be determined.
          if (raw.length >= nameCipherBlockSize) return true;
        } else if (raw.length % nameCipherBlockSize == 0) {
          return true;
        }
      } catch (_) {}
    }
    return false;
  }

  /// Read the file header to determine whether it is the real rclone crypt ciphertext (compare
  /// RCLONE magic).
  static Future<bool> isEncryptedFile(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return false;
      final raf = await file.open(mode: FileMode.read);
      try {
        final head = await raf.read(fileMagicSize);
        if (head.length < fileMagicSize) return false;
        for (var i = 0; i < fileMagicSize; i++) {
          if (head[i] != fileHeaderMagicBytes[i]) return false;
        }
        return true;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  /// Whether there is indeed rclone crypt ciphertext in the directory.
  ///
  /// Used to determine whether "directories not covered by any persistent mount point" (typically:
  /// storage root directory - the root mount point will hit all paths on the entire disk, so it is
  /// prohibited) should be treated as an encrypted directory. Returns true only if there is indeed
  /// ciphertext in the directory, and false for ordinary directories to avoid rolling the entire
  /// storage into encrypted view.
  ///
  /// [maxEntries] Limit the number of scanned entries to prevent extra overhead caused by very
  /// large directories.
  static Future<bool> dirContainsCiphertext(
    String dirPath, {
    required RcloneCryptConfig config,
    int maxEntries = 2000,
  }) async {
    try {
      final dir = Directory(dirPath);
      if (!await dir.exists()) return false;
      var scanned = 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (++scanned > maxEntries) break;
        final name = p.basename(entity.path);
        // Skip the rclone configuration file and the temporary residue in the middle of encryption and decryption
        if (name == 'rclone.conf' || name == '.rclone.conf') continue;
        if (name.endsWith(tmpSuffix)) continue;
        if (!mayBeCipherName(name, config)) continue;
        if (entity is File) {
          if (await isEncryptedFile(entity.path)) return true;
        } else {
          // The magic header cannot be read from the directory: it is determined through name-level screening (the ciphertext length must be a multiple of 16)
          return true;
        }
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Whether the directory name [name] is indeed a ciphertext directory name (can be decrypted back
  /// to another name by the key of [mount]).
  ///
  /// This is the only reliable signal of "whether the directory entity itself is encrypted": when
  /// encrypting the directory in place [encryptDirectory] will replace the **directory name with
  /// the ciphertext name** (rclone semantics), so the name of the ciphertext directory on the disk
  /// must be decrypted back to the original name; ordinary directory names are impossible.
  ///
  /// ⚠️ The only exception: when the target directory** itself is the encrypted mount point root**,
  /// [encryptDirectory] will skip the name change - the directory name is plain text but the
  /// subkeys are cipher text. This method cannot determine it (for details, see the "Mount Point
  /// Root Container" branch of [isDirectoryStillEncrypted]: it is revealed by the registration
  /// table).
  ///
  /// [RcloneCrypt.decryptDirName] may "decode successfully" a random plaintext name and obtain a
  /// junk name (the length is just the same as PKCS7 padding), so a **round-trip check** is added:
  /// the ciphertext name must satisfy `encryptDirName(decryptDirName(name)) == name` (EME is
  /// deterministic encryption), and the plaintext name is almost impossible to satisfy.
  ///
  /// By the way, it is compatible with the form of "the directory name also has an encryption
  /// suffix" (directory name written by external tools/other encodings).
  static bool isCipherDirName(String name, CryptMountPoint mount) {
    if (name.isEmpty || name == '.' || name == '..') return false;
    final stems = <String>[name];
    final suffix = mount.config.encryptedSuffix;
    if (suffix.isNotEmpty &&
        name.length > suffix.length &&
        name.endsWith(suffix)) {
      stems.add(name.substring(0, name.length - suffix.length));
    }
    for (final stem in stems) {
      try {
        final plain = mount.crypt.decryptDirName(stem);
        if (plain.isEmpty || plain == stem) continue;
        if (plain.contains('/') || plain.contains('\u0000')) continue;
        final reEncrypted = mount.crypt.encryptDirName(plain);
        if (reEncrypted == stem || reEncrypted == name) return true;
      } catch (_) {}
    }
    return false;
  }

  /// Whether the file name [name] is the ciphertext name under the [mount] configuration (the same
  /// set of round-trip verification as [isCipherDirName], but using the **file name** channel: the
  /// file name contains `encryptedSuffix`, and the directory name does not contain it).
  ///
  /// Purpose: When writing a local file into a remote encrypted directory, it is used to determine
  /// whether "this thing is already ciphertext" - the name can be round-tripped to indicate that it
  /// is encrypted with the key of the current mount point, so the content can be directly
  /// transmitted according to the original bytes without secondary encryption (otherwise the server
  /// will save the "ciphertext of the ciphertext", and the client will still get the ciphertext
  /// after decryption, and the user will see a garbled file).
  ///
  /// `filenameEncryption = off` When the name does not participate in encryption, the name-level
  /// signal is completely invalid → returns false, and the caller returns to "re-encryption by
  /// content" (lossless for any byte stream).
  static bool isCipherFileName(String name, CryptMountPoint mount) {
    if (name.isEmpty || name == '.' || name == '..') return false;
    if (mount.config.filenameEncryption == FilenameEncryption.off) return false;
    final stems = <String>[name];
    final suffix = mount.config.encryptedSuffix;
    if (suffix.isNotEmpty &&
        name.length > suffix.length &&
        name.endsWith(suffix)) {
      stems.add(name.substring(0, name.length - suffix.length));
    }
    for (final stem in stems) {
      try {
        final plain = mount.crypt.decryptFileName(stem);
        if (plain.isEmpty || plain == stem) continue;
        if (plain.contains('/') || plain.contains('\u0000')) continue;
        final reEncrypted = mount.crypt.encryptFileName(plain);
        if (reEncrypted == stem || reEncrypted == name) return true;
      } catch (_) {}
    }
    return false;
  }

  /// Whether the configuration of [mount] is **it is impossible to determine whether the directory
  /// is encrypted** from the name.
  ///
  /// - `directoryNameEncryption = false` (directory name not encrypted): encrypted directory on disk
  /// Also called plain name → Name-level signaling is completely ineffective;
  /// - `filenameEncryption = off`: Even the file name is not encrypted, and all the names on the disk are in plain text → also invalid.
  ///
  /// Under these two configurations, only the content determination of "there is indeed ciphertext
  /// in the directory" can be returned. The price is that "ordinary directories with ciphertext"
  /// will also be counted as encrypted directories (the configuration itself determines the
  /// difference), but it is better to encrypt more than to leak: conversely, the user will get
  /// unencrypted plaintext files when pasting into the **real encrypted directory**.
  static bool _nameSignalUnavailable(CryptMountPoint mount) =>
      !mount.config.directoryNameEncryption ||
      mount.config.filenameEncryption == FilenameEncryption.off;

  /// Directory [dirPath] Whether it is necessary to perform encryption and decryption according to
  /// "encrypted content" (**source directory** determination).
  ///
  /// The semantics are different from [isDirectoryStillEncrypted] (should the target directory be
  /// automatically encrypted): there is no risk of "silently encrypting new files" in the source
  /// direction, and the decryption transmission itself is processed piece by piece (plaintext
  /// entries are copied as they are, see `_decryptDirCryptToPlain`), so as long as the directory
  /// name is a ciphertext name or there is ciphertext in the directory, crypt transmission should
  /// be used - otherwise the user will transfer the ciphertext file from the "normal" one with the
  /// ciphertext file. The ciphertext files copied from the "directory" will be dropped into the
  /// plaintext target as they are; when copied to the encrypted directory, the existing ciphertext
  /// will be encrypted twice due to the "whole directory encryption" branch.
  static Future<bool> dirNeedsCryptTransfer(
    String dirPath, {
    required CryptMountPoint mount,
  }) async {
    try {
      if (!await Directory(dirPath).exists()) return false;
    } catch (_) {
      return false;
    }
    if (isCipherDirName(p.basename(dirPath), mount)) return true;
    try {
      return await dirContainsCiphertext(dirPath, config: mount.config);
    } catch (_) {
      return true;
    }
  }

  /// Whether the directory [dirPath] is itself an encrypted directory entity (the criterion only
  /// takes the disk fact).
  ///
  /// It has nothing to do with "whether the directory is overwritten by an encrypted mount point":
  /// the mount point will remain for a long time due to historical registration
  /// (`CryptMountService`'s mount point table / in-situ encrypted directory registration table /
  /// import list), covering all the way to the **decrypted** plaintext directory. Based on this
  /// judgment, the plaintext directory will be regarded as the encryption target, and the files
  /// newly copied in by the user will be silently encrypted.
  ///
  /// ⚠️ Similarly, "there are ciphertext subkeys in the directory" cannot be used as encryption evidence (an early implementation error):
  /// - The user only encrypts a certain file in the directory in place (the rest is still plain text) → the directory is not encrypted;
  /// - The user copies an encrypted file from OpenList/elsewhere and puts it into a normal folder → the directory is not encrypted;
  /// - "Mount point root" is a **container**: `encryptInPlace` Create the mount point at the encrypted entry
  /// On the parent directory, the name of the container itself is always clear text.
  ///
  /// The old criteria in the above three cases all return true → when the user copies/cuts the
  /// file, it is **silently encrypted** (user feedback: "The folder is not encrypted, but there is
  /// a file in the folder that is encrypted. When other files are copied/cut into it, other files
  /// are also encrypted").
  ///
  /// Now only one signal is recognized: **The directory name itself is the ciphertext name** ([isCipherDirName]).
  /// - The name of the directory encrypted in place (except the mount point root) must be ciphertext → true;
  /// - After decrypting the entire directory, the name will be restored to plain text, ordinary directory, and ordinary directory with scattered ciphertext → false.
  /// - Exception: Configurations where the name is not encrypted (see [_nameSignalUnavailable]) return content determination.
  ///
  /// Note: "New files continue to be encrypted" in the encrypted directory **does not rely on this
  /// determination**. The virtual path of the ciphertext directory will be parsed to the ciphertext
  /// path on the disk (≠ virtual path) through [CryptMountPoint.resolvePhysicalPath], and the
  /// caller will take the "→ Encrypted Directory" branch accordingly.
  ///
  /// ⚠️ **"Mount Point Root Container" Branch** (2026-09-19 Solution B): Folders that are "entirely
  /// encrypted in place, but the directory name remains in plain text" will be registered by
  /// `CryptMountService.addInPlaceContainerDir` - This judgment returns true for **registered
  /// directories with ciphertext in the directory**, allowing it to continue to automatically
  /// encrypt newly pasted files.
  ///
  /// - The registration table is the only reliable basis for differentiation: the disk characteristics of this directory (name plain text + subkey cipher text) and
  /// "Ordinary folders containing sporadic ciphertext" are **exactly the same**, and only looking at the disk will inevitably have ambiguous meanings;
  /// - Must **also** require that there is indeed ciphertext in the directory: the remaining registrations after the user decrypts/empties the container must not be left in plaintext
  /// The directory is reclassified as an encrypted directory (consistent with the rule of "it will no longer be automatically encrypted after decryption");
  /// - Subdirectories do not participate in this branch (`CryptMountService.isInPlaceContainerDir` only compares itself):
  /// The name of the real encrypted subdirectory in the container on the disk is already the ciphertext name, represented by `resolvePhysicalPath`
  /// Another branch that resolves "≠ virtual path" is responsible; the **decrypted** subdirectory in the container must continue to be pressed
  /// Clear text processing.
  ///
  /// Cause: The guard at the end of `CryptOperations.encryptDirectory` - Skip renaming the
  /// directory when the target directory == mount point `physicalPath` (otherwise, `containsPath`
  /// will mismatch after the mount point root is renamed → the decryption layer cannot find the
  /// mount point after restarting → the directory will display a ciphertext name or even blank,
  /// historical accident). And `VaultCryptService.encryptInPlace` builds the mount point on the
  /// **parent directory** of the encrypted entry, so the step of "first encrypting a file/subfolder
  /// in the folder" has already registered the mount point on the folder itself, and then
  /// encrypting **this folder** will hit the guard. (Registration and writing are in the `else`
  /// branch where [encryptDirectory] hits the guard. For deregistration, see the end of
  /// [decryptDirectory] - the encryption/decryption process is the only source of truth and does
  /// not need to be judged repeatedly by each caller.)
  ///
  /// Return guardrail: `test/crypt/crypt_inplace_roundtrip_test.dart`'s "In-Place Encrypted Folder:
  /// Directory Name and Container Registration" use case group.
  ///
  /// If this method is shared between two places, be sure to maintain a unique implementation and do not make copies of each:
  /// - Whether the copied/cut target directory should continue to be encrypted (`FileManagerProvider._analyzeCryptDestDir`);
  /// - Whether the safe import list entry has expired (`VaultImportStore.stillEncrypted`).
  /// (The **source** directory goes to [dirNeedsCryptTransfer], the semantics are different, don’t mix them.)
  static Future<bool> isDirectoryStillEncrypted(
    String dirPath, {
    required CryptMountPoint mount,
  }) async {
    try {
      if (!await Directory(dirPath).exists()) return false;
    } catch (_) {
      return false;
    }
    if (isCipherDirName(p.basename(dirPath), mount)) return true;
    // Mount point root container "Encrypted entirely in place, but directory names remain in clear text" (Option B):
    // The registration form is the only reliable basis for distinction, and one must take a second look to see if there is indeed cipher text in the directory -
    // The remaining registrations after decryption/clearing by the user shall not allow the plaintext directory to be reconfirmed as an encrypted directory.
    if (await CryptMountService.isInPlaceContainerDir(dirPath)) {
      try {
        return await dirContainsCiphertext(dirPath, config: mount.config);
      } catch (_) {
        return true;
      }
    }
    // Configuration for name-level signal failure: only content can be viewed (conservative)
    if (!_nameSignalUnavailable(mount)) return false;
    try {
      return await dirContainsCiphertext(dirPath, config: mount.config);
    } catch (_) {
      return true;
    }
  }

  /// Encrypt individual files (encrypt in place)
  ///
  /// Encrypt ordinary files into crypt format. After encryption, the original files are replaced
  /// with encrypted files.
  ///
  /// Implementation points (fixing "encryption gets stuck halfway"):
  /// - **Streaming**: read in 64KiB chunks → encrypt → write, constant memory usage,
  /// No longer reading the entire file `readAsBytes()` into memory (large files will OOM).
  /// - **Atomic Write**: Write `*.zencrypt_tmp` first, then delete the original file and rename it after success.
  /// In the event of failure/cancellation, the original file will remain intact and no data will be lost.
  /// - Retain original file modification time.
  Future<String> encryptFile(String sourcePath,
      {void Function(int bytes, int total)? onFileProgress}) async {
    final sourceFile = File(sourcePath);
    if (!await sourceFile.exists()) {
      throw FileSystemException('File not found', sourcePath);
    }

    // Get the timestamp in advance (cannot be read after deletion)
    final sourceStat = await sourceFile.stat();

    final dir = p.dirname(sourcePath);
    final fileName = p.basename(sourcePath);
    final encryptedFileName = _mount.crypt.encryptFileName(fileName);
    final encryptedPath = p.join(dir, encryptedFileName);

    final tmpPath = '$encryptedPath$_tmpSuffix';
    final tmpFile = File(tmpPath);

    final int totalBytes = await sourceFile.length();
    var written = 0;

    RandomAccessFile? raf;
    try {
      raf = await tmpFile.open(mode: FileMode.write);
      final encrypter = _mount.crypt.createEncrypter();

      // Streaming: Read in chunks → Encrypt → Write to disk
      await for (final chunk in sourceFile.openRead()) {
        final out = encrypter.process(chunk);
        if (out.isNotEmpty) {
          await raf.writeFrom(out);
        }
        written += chunk.length;
        onFileProgress?.call(written, totalBytes);
      }
      final tail = encrypter.finish();
      if (tail.isNotEmpty) {
        await raf.writeFrom(tail);
      }
      await raf.close();
      raf = null;

      await tmpFile.setLastModified(sourceStat.modified);

      // Atomic replacement: delete the original file first, then rename the temporary file to its final name
      await sourceFile.delete();
      await tmpFile.rename(encryptedPath);

      return encryptedPath;
    } catch (e) {
      // On any failure, the temporary files are cleaned up and the original files remain unchanged.
      if (raf != null) {
        try {
          await raf.close();
        } catch (_) {}
      }
      if (await tmpFile.exists()) {
        try {
          await tmpFile.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// Decrypt a single file (decrypt in place)
  ///
  /// Streaming processing + atomic writing are also used to avoid data loss in large files OOM and
  /// interruptions.
  Future<String> decryptFile(String encryptedPath,
      {void Function(int bytes, int total)? onFileProgress}) async {
    final encryptedFile = File(encryptedPath);
    if (!await encryptedFile.exists()) {
      throw FileSystemException('Encrypted file not found', encryptedPath);
    }

    final sourceStat = await encryptedFile.stat();

    final dir = p.dirname(encryptedPath);
    final encryptedFileName = p.basename(encryptedPath);
    final decryptedFileName = _mount.crypt.decryptFileName(encryptedFileName);
    final decryptedPath = p.join(dir, decryptedFileName);

    final tmpPath = '$decryptedPath$_tmpSuffix';
    final tmpFile = File(tmpPath);

    final int totalBytes = await encryptedFile.length();
    var written = 0;

    RandomAccessFile? raf;
    try {
      raf = await tmpFile.open(mode: FileMode.write);
      final decrypter = _mount.crypt.createDecrypter();

      await for (final chunk in encryptedFile.openRead()) {
        final out = decrypter.process(chunk);
        if (out.isNotEmpty) {
          await raf.writeFrom(out);
        }
        written += chunk.length;
        onFileProgress?.call(written, totalBytes);
      }
      final tail = decrypter.finish();
      if (tail.isNotEmpty) {
        await raf.writeFrom(tail);
      }
      await raf.close();
      raf = null;

      await tmpFile.setLastModified(sourceStat.modified);

      await encryptedFile.delete();
      await tmpFile.rename(decryptedPath);

      return decryptedPath;
    } catch (e) {
      if (raf != null) {
        try {
          await raf.close();
        } catch (_) {}
      }
      if (await tmpFile.exists()) {
        try {
          await tmpFile.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// Encrypt a single file to a specified destination path (non-destructive, preserve source file).
  ///
  /// Different from [encryptFile] (replacing in place and deleting the source): this method
  /// encrypts [sourcePath] and writes it to [destEncryptedPath] without leaving the source file
  /// intact. Used for requirements such as "copying plaintext files to an encrypted directory" and
  /// "decrypting encrypted files to another plaintext directory (copy scenario, source ciphertext
  /// retained)".
  ///
  /// Following the streaming + atomic write (write `*.zencrypt_tmp` first, then change the name
  /// after success) mechanism, only the temporary file will be cleaned up if it fails midway, and
  /// [sourcePath] will not be destroyed. [onFileProgress] is a **byte-level** progress callback
  /// (read bytes, total bytes of the source file), for real-time refresh of the progress dialog
  /// during copy/move; the denominator is the size of the source file (the ciphertext is slightly
  /// larger than the plaintext, the difference is only a few dozen bytes of headers, which does not
  /// affect the look and feel).
  Future<String> encryptFileTo(
    String sourcePath,
    String destEncryptedPath, {
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    final sourceFile = File(sourcePath);
    if (!await sourceFile.exists()) {
      throw FileSystemException('File not found', sourcePath);
    }
    final sourceStat = await sourceFile.stat();

    // Make sure the target parent directory exists (for example, drop the encrypted file into a directory that did not exist before)
    final destParent = Directory(p.dirname(destEncryptedPath));
    if (!await destParent.exists()) {
      await destParent.create(recursive: true);
    }

    final int totalBytes = await sourceFile.length();
    var written = 0;

    final tmpPath = '$destEncryptedPath$_tmpSuffix';
    final tmpFile = File(tmpPath);
    RandomAccessFile? raf;
    try {
      raf = await tmpFile.open(mode: FileMode.write);
      final encrypter = _mount.crypt.createEncrypter();
      await for (final chunk in sourceFile.openRead()) {
        final out = encrypter.process(chunk);
        if (out.isNotEmpty) await raf.writeFrom(out);
        written += chunk.length;
        onFileProgress?.call(written, totalBytes);
      }
      final tail = encrypter.finish();
      if (tail.isNotEmpty) await raf.writeFrom(tail);
      await raf.close();
      raf = null;

      await tmpFile.setLastModified(sourceStat.modified);

      // If the target already exists, delete it first and then replace it (overwriting)
      if (await File(destEncryptedPath).exists()) {
        await File(destEncryptedPath).delete();
      }
      await tmpFile.rename(destEncryptedPath);
      return destEncryptedPath;
    } catch (e) {
      if (raf != null) {
        try {
          await raf.close();
        } catch (_) {}
      }
      if (await tmpFile.exists()) {
        try {
          await tmpFile.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// Decrypt a single encrypted file to a specified plaintext destination path (non-destructive,
  /// retaining source ciphertext).
  ///
  /// Different from [decryptFile] (replacing and deleting the ciphertext in place): this method
  /// decrypts [encryptedPath] and writes it into [destPlainPath] without leaving the original
  /// ciphertext**. Used for non-destructive scenarios such as "copying ciphertext files to
  /// plaintext directories". Also uses streaming + atomic writing. [onFileProgress] is a byte-level
  /// progress callback (read bytes, total bytes of source ciphertext), symmetrical with
  /// [encryptFileTo], used for real-time progress display during copy/move.
  Future<String> decryptFileTo(
    String encryptedPath,
    String destPlainPath, {
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    final encryptedFile = File(encryptedPath);
    if (!await encryptedFile.exists()) {
      throw FileSystemException('Encrypted file not found', encryptedPath);
    }
    final sourceStat = await encryptedFile.stat();

    final destParent = Directory(p.dirname(destPlainPath));
    if (!await destParent.exists()) {
      await destParent.create(recursive: true);
    }

    final int totalBytes = await encryptedFile.length();
    var written = 0;

    final tmpPath = '$destPlainPath$_tmpSuffix';
    final tmpFile = File(tmpPath);
    RandomAccessFile? raf;
    try {
      raf = await tmpFile.open(mode: FileMode.write);
      final decrypter = _mount.crypt.createDecrypter();
      await for (final chunk in encryptedFile.openRead()) {
        final out = decrypter.process(chunk);
        if (out.isNotEmpty) await raf.writeFrom(out);
        written += chunk.length;
        onFileProgress?.call(written, totalBytes);
      }
      final tail = decrypter.finish();
      if (tail.isNotEmpty) await raf.writeFrom(tail);
      await raf.close();
      raf = null;

      await tmpFile.setLastModified(sourceStat.modified);

      if (await File(destPlainPath).exists()) {
        await File(destPlainPath).delete();
      }
      await tmpFile.rename(destPlainPath);
      return destPlainPath;
    } catch (e) {
      if (raf != null) {
        try {
          await raf.close();
        } catch (_) {}
      }
      if (await tmpFile.exists()) {
        try {
          await tmpFile.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// Temporary file suffix used when writing atomically.
  ///
  /// Public constants: The browsing layer must also skip these residual temporary files when
  /// detecting "whether the directory contains ciphertext", otherwise the failed residuals will be
  /// misjudged as ciphertext entries.
  static const String tmpSuffix = '.zencrypt_tmp';

  /// Compatible with old references (internal use)
  static const String _tmpSuffix = tmpSuffix;

  /// Encrypt folders (recursively encrypt all files and subfolders)
  ///
  /// [sourceDirPath] Source folder path
  /// [onProgress] Progress callback (number of files processed, total number of files)
  /// When [skipEncrypted] is true, skip files that are "already rclone/OpenList encrypted"
  /// (file header with RCLONE magic) and encrypted directory name to avoid importing folders
  /// Mixed encrypted files are re-encrypted (secondary encryption will destroy the files). For safe "Import and
  /// "In-place encryption" a folder containing a mixture of encrypted + normal files.
  Future<void> encryptDirectory(
    String sourceDirPath, {
    void Function(int processed, int total)? onProgress,
    void Function(int bytes, int total)? onFileProgress,
    bool skipEncrypted = false,
    bool renameTopDir = true,
  }) async {
    // Count the total number of files first
    final allFiles = await _listAllFiles(sourceDirPath);
    final total = allFiles.length;
    var processed = 0;
    void bump() {
      processed++;
      onProgress?.call(processed, total);
    }

    // ── Stage ①: Calculate all encryption operations (**retain original directory path**)──
    //
    // Encrypting a file will only change its own name and will not change any other paths, so "first encrypt the entire tree
    // "It is safe if all the files are encrypted; directory renaming is postponed to stage ③, and the sequence is equivalent to the original
    // Depth-first postorder (see [_collectSubDirsPostOrder]).
    final jobs = <CryptBatchJob>[];
    for (final file in allFiles) {
      if (skipEncrypted && await _isEncryptedFile(file)) {
        // Encrypted files: skipped, but still counted towards progress, to avoid getting stuck midway
        bump();
        continue;
      }
      final stat = await File(file).stat();
      final encryptedPath = p.join(
        p.dirname(file),
        _mount.crypt.encryptFileName(p.basename(file)),
      );
      jobs.add(
        CryptBatchJob(
          srcPath: file,
          targetPath: encryptedPath,
          tmpPath: '$encryptedPath$tmpSuffix',
          readBytes: stat.size,
          modifiedMs: stat.modified.millisecondsSinceEpoch,
        ),
      );
    }

    // ── Stage ②: Parallel encryption files (multiple isolates; see the file header of CryptBatchRunner)──
    //
    // The data surface is pure Dart's XSalsa20-Poly1305 (measured 8.6 MiB/s), single thread is the hard ceiling,
    // The only effective method is multi-core parallelism.
    await CryptBatchRunner.run(
      dataKey: _mount.crypt.derivedKeys.dataKey,
      jobs: jobs,
      encrypting: true,
      onBytes: onFileProgress,
      onJobDone: bump,
    );

    // ── Stage ③: Directory rename, **deepest first** (last order)──
    final subDirs = <Directory>[];
    await _collectSubDirsPostOrder(Directory(sourceDirPath), subDirs);
    for (final dir in subDirs) {
      final parentDir = p.dirname(dir.path);
      final dirName = p.basename(dir.path);
      var alreadyEncryptedDir = false;
      if (skipEncrypted) {
        try {
          _mount.crypt.decryptDirName(dirName);
          alreadyEncryptedDir = true;
        } catch (_) {}
      }
      if (alreadyEncryptedDir) continue;
      final encryptedDirPath = p.join(
        parentDir,
        _mount.crypt.encryptDirName(dirName),
      );
      await dir.rename(encryptedDirPath);
    }

    // [renameTopDir] == false: The caller only uses this method to perform "file/subdirectory in-place encryption".
    // The top-level directory name must be retained as it is - renaming the ciphertext directory will conflict with the name of the existing ciphertext directory and cause the mount point to be compromised.
    // `containsPath` mismatch; renaming the plaintext directory will cause subsequent moves to lose the source path.
    // See [mergeNewFilesIntoEncryptedDir].
    if (!renameTopDir) return;

    // Finally encrypt the folder name itself (if not the mount point root)
    if (!p.equals(sourceDirPath, _mount.physicalPath)) {
      final dir = p.dirname(sourceDirPath);
      final dirName = p.basename(sourceDirPath);
      // Encrypted directory names are no longer encrypted again
      var alreadyEncryptedDir = false;
      if (skipEncrypted) {
        try {
          _mount.crypt.decryptDirName(dirName);
          alreadyEncryptedDir = true;
        } catch (_) {}
      }
      if (!alreadyEncryptedDir) {
        final encryptedDirName = _mount.crypt.encryptDirName(dirName);
        final encryptedDirPath = p.join(dir, encryptedDirName);
        await Directory(sourceDirPath).rename(encryptedDirPath);
      }
    } else {
      // The target directory ** happens to be the mount point root **: the directory name is not encrypted (renaming will cause the mount point to
      // `containsPath` Mismatch → After restarting, the decryption layer cannot find the mount point) → Only the
      // "Name plain text + subkey cipher text". This form is similar to "a normal folder with sporadic cipher text contained in it"
      // **The disk characteristics are exactly the same** and can only be distinguished by the registration table; if not registered, go to this later
      // New files copied/cut in the folder will not be automatically encrypted
      // (See the "Mount Point Root Container" branch of [isDirectoryStillEncrypted]).
      // Logged out by [decryptDirectory] when decrypting.
      await CryptMountService.addInPlaceContainerDir(sourceDirPath);
    }
  }

  /// Incremental encryption: Merge new entries in the "plaintext directory with the same name" into
  /// the existing ciphertext directory (without changing the directory name).
  ///
  /// Scenario (user reported failure): In-place encryption `/DCIM/Camera` will replace the
  /// directory name with a ciphertext name ⇒ The next time the camera takes a picture,
  /// `/DCIM/Camera` no longer exists ⇒ The system **creates a new plaintext directory with the same
  /// name** and continues writing ⇒ New photos will always be plaintext. And "perform in-place
  /// encryption again" cannot be fixed: EME is deterministic encryption ⇒
  /// `encryptDirName('Camera')` constant ⇒ The target of rename is the existing ciphertext
  /// directory, and [encryptDirectory] stage ④** does not have the same name check** ⇒ directly
  /// throws an exception.
  ///
  /// So here we only do "merge" without changing the directory name at all:
  /// ① Plaintext files mixed into the ciphertext directory** (copying/tool writing bypasses automatic encryption) → in-place encryption;
  /// ② **Clear text directory with the same name** under the parent directory (name = `decryptDirName(ciphertext directory name)`) → the entire tree
  /// In-place encryption ([encryptDirectory] passes `renameTopDir: false`) → top-level sub-items are moved in one by one
  /// Ciphertext directory (rename within the same file system, almost zero cost);
  /// ③ Delete the plaintext directory only if it is indeed empty (non-empty = failed or occupied, keep on-site inspection).
  ///
  /// For conflicts with the same name, add `_1/_2...` suffix to the plaintext name and re-encrypt
  /// it (see [_uniqueCipherNameFor]) - directly adding a suffix to the ciphertext name will make
  /// the decryption layer unable to recognize the entry.
  ///
  /// Returns the number of top-level entries moved in (0 = nothing new). It is the caller's
  /// responsibility to resolve the mount point with the correct key (see
  /// `vault_explorer_screen._resolveCryptMountForPath`).
  Future<int> mergeNewFilesIntoEncryptedDir(
    String cipherDirPath, {
    void Function(int processed, int total)? onProgress,
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    final cipherDir = Directory(cipherDirPath);
    if (!await cipherDir.exists()) {
      throw FileSystemException('Directory not found', cipherDirPath);
    }

    // ① Inside the ciphertext directory: Encrypt the missing plaintext files in place (encrypted ones are skipped by skipEncrypted)
    await encryptDirectory(
      cipherDirPath,
      skipEncrypted: true,
      renameTopDir: false, // The ciphertext directory name must not be changed
      onProgress: onProgress,
      onFileProgress: onFileProgress,
    );

    // ② Plain text directory with the same name. First use "round trip verification" to confirm that the directory name is indeed the ciphertext name——
    // `decryptDirName` Random plaintext names may also be decoded to produce garbage. You cannot just look at whether it is thrown or not.
    final cipherName = p.basename(cipherDirPath);
    if (!isCipherDirName(cipherName, _mount)) return 0;
    final String plainName;
    try {
      plainName = _mount.crypt.decryptDirName(cipherName);
    } catch (_) {
      return 0;
    }
    if (plainName.isEmpty || plainName == cipherName) return 0;
    final plainDirPath = p.join(p.dirname(cipherDirPath), plainName);
    if (p.equals(plainDirPath, cipherDirPath)) return 0;
    final plainDir = Directory(plainDirPath);
    if (!await plainDir.exists()) return 0;

    // ②a The entire tree of the plaintext directory is encrypted in place, but the top-level directory name remains unchanged.
    await encryptDirectory(
      plainDirPath,
      skipEncrypted: true,
      renameTopDir: false,
      onProgress: onProgress,
      onFileProgress: onFileProgress,
    );

    // ②b Top-level sub-items are moved into the ciphertext directory one by one
    var merged = 0;
    final children = <String>[];
    await for (final entity in plainDir.list()) {
      children.add(p.basename(entity.path));
    }
    for (final childName in children) {
      final srcPath = p.join(plainDirPath, childName);
      final isDir =
          FileSystemEntity.typeSync(srcPath) == FileSystemEntityType.directory;
      final destName = await _uniqueCipherNameFor(
        targetDir: cipherDirPath,
        cipherChildName: childName,
        isDirectory: isDir,
      );
      final destPath = p.join(cipherDirPath, destName);
      if (isDir) {
        await Directory(srcPath).rename(destPath);
      } else {
        await File(srcPath).rename(destPath);
      }
      merged++;
    }

    // ③ Only delete when it is really empty: if it is not empty, it means there is a failure or it is occupied. The site is reserved for troubleshooting.
    try {
      if (await plainDir.list().isEmpty) {
        await plainDir.delete();
      }
    } catch (_) {
      // Failure to delete is not considered a failure: the remaining empty directory is not a ciphertext entry and will not be listed by the decryption layer.
    }
    return merged;
  }

  /// Find a non-conflicting name for the ciphertext subkey to be moved into [targetDir].
  ///
  /// ⚠️ In case of conflict, you must return to the **plaintext name** and add a suffix before
  /// re-encrypting: the ciphertext name is stored on the disk. Adding `_1` directly to the
  /// ciphertext name will make `decryptFileName` unable to recognize the entry - the ciphertext
  /// name must satisfy `encrypt(decrypt(name)) == name`. The extension is left at the end
  /// (`IMG_0001.jpg` → `IMG_0001_1.jpg`).
  Future<String> _uniqueCipherNameFor({
    required String targetDir,
    required String cipherChildName,
    required bool isDirectory,
  }) async {
    if (FileSystemEntity.typeSync(p.join(targetDir, cipherChildName)) ==
        FileSystemEntityType.notFound) {
      return cipherChildName;
    }
    final crypt = _mount.crypt;
    String plain;
    try {
      plain = isDirectory
          ? crypt.decryptDirName(cipherChildName)
          : crypt.decryptFileName(cipherChildName);
    } catch (_) {
      plain = cipherChildName; // The name is undecipherable (the configuration does not encrypt the name) → use the original name and add a suffix
    }
    final ext = p.extension(plain);
    final stem =
        ext.isEmpty ? plain : plain.substring(0, plain.length - ext.length);
    for (var i = 1; i < 1000; i++) {
      final candidate = '${stem}_$i$ext';
      final cipherCandidate = isDirectory
          ? crypt.encryptDirName(candidate)
          : crypt.encryptFileName(candidate);
      if (FileSystemEntity.typeSync(p.join(targetDir, cipherCandidate)) ==
          FileSystemEntityType.notFound) {
        return cipherCandidate;
      }
    }
    throw FileSystemException('Could not find an available name for the new entry', cipherChildName);
  }
  /// Collect **all subdirectories** under [dir] and sort them in "last order" = deepest first.
  ///
  /// Encryption/decryption must **change the deep directory name first, and then change the shallow
  /// directory**: renaming a subdirectory will not affect the path of its parent directory, which
  /// in turn will invalidate all collected deep paths. The recursive implementation before the
  /// transformation naturally satisfies this point. After changing to "two-stage parallelism +
  /// centralized name change", the same order must be explicitly guaranteed. See
  /// [CryptTreeWalker.listSubDirsDeepestFirst] for implementation.
  ///
  /// Note that ** does not include ** [dir] itself - the top-level directory name is processed
  /// separately by the caller (the root directory of the mount point has special semantics and
  /// cannot be renamed).
  Future<void> _collectSubDirsPostOrder(
    Directory dir,
    List<Directory> out,
  ) async {
    final paths = await CryptTreeWalker.listSubDirsDeepestFirst(dir.path);
    for (final path in paths) {
      out.add(Directory(path));
    }
  }

  /// Determine whether the physical file has been rclone/OpenList encrypted (file header with
  /// RCLONE magic)
  Future<bool> _isEncryptedFile(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return false;
      final raf = await file.open(mode: FileMode.read);
      try {
        final head = await raf.read(fileMagicSize);
        if (head.length < fileMagicSize) return false;
        for (var i = 0; i < fileMagicSize; i++) {
          if (head[i] != fileHeaderMagicBytes[i]) return false;
        }
        return true;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  /// Decrypt folders (recursively decrypt all files and subfolders)
  Future<void> decryptDirectory(
    String encryptedDirPath, {
    void Function(int processed, int total)? onProgress,
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    // Count the total number of files first
    final allFiles = await _listAllFiles(encryptedDirPath);
    final total = allFiles.length;
    var processed = 0;
    void bump() {
      processed++;
      onProgress?.call(processed, total);
    }

    // ── Stage ①: Calculate all decryption operations ──
    //
    // The job uses the **current (still ciphertext name) directory path**; stage ② will not change any directory names.
    // So these paths are always valid during parallel decryption. Directory renaming is postponed to stage ③.
    //
    // ⚠️ Plain text files must be skipped: CryptBatchRunner fails the whole batch semantics for a single job.
    // As long as there is one plaintext file in the mixed directory (partially decrypted/orphan rebuilt), the entire batch will fail.
    // The directory rename in stage ③ will never reach ⇒ and the conflict will never converge (actual test on 2026-10-03).
    final jobs = <CryptBatchJob>[];
    for (final file in allFiles) {
      if (!await isEncryptedFile(file)) continue;
      final stat = await File(file).stat();
      final decryptedPath = p.join(
        p.dirname(file),
        _mount.crypt.decryptFileName(p.basename(file)),
      );
      jobs.add(
        CryptBatchJob(
          srcPath: file,
          targetPath: decryptedPath,
          tmpPath: '$decryptedPath$tmpSuffix',
          readBytes: stat.size,
          modifiedMs: stat.modified.millisecondsSinceEpoch,
        ),
      );
    }

    // ── Stage ②: Parallel decryption of files ──
    await CryptBatchRunner.run(
      dataKey: _mount.crypt.derivedKeys.dataKey,
      jobs: jobs,
      encrypting: false,
      onBytes: onFileProgress,
      onJobDone: bump,
    );

    // ── Stage ③: Directory rename, **deepest first** (last order)──
    final subDirs = <Directory>[];
    await _collectSubDirsPostOrder(Directory(encryptedDirPath), subDirs);
    for (final dir in subDirs) {
      final parentDir = p.dirname(dir.path);
      final encryptedDirName = p.basename(dir.path);
      try {
        final decryptedDirName = _mount.crypt.decryptDirName(encryptedDirName);
        await dir.rename(p.join(parentDir, decryptedDirName));
      } catch (_) {
        // Decryption failed, original name retained
      }
    }

    // Finally decrypt the folder name itself
    if (!p.equals(encryptedDirPath, _mount.physicalPath)) {
      final dir = p.dirname(encryptedDirPath);
      final encryptedDirName = p.basename(encryptedDirPath);
      final decryptedDirName = _mount.crypt.decryptDirName(encryptedDirName);
      final decryptedDirPath = p.join(dir, decryptedDirName);
      final target = Directory(decryptedDirPath);
      if (await target.exists()) {
        // plainNameClash (tested by user on 2026-10-03): The plaintext directory with the same name already exists and is not empty
        // ⇒ rename reports errno 39 ⇒ Semi-completed state (the file has been decrypted and the directory name has not been restored),
        // Subsequent deregistration generates "orphans without registered ciphertext name" ⇒ Automatically encrypt/decrypt/monitor all
        // Blind, retry decryption forever errno 39. ⇒ When the target already exists, it is changed to "Contents are merged item by item.
        // + Delete empty shell", which is equivalent to completing directory name decryption and conflict convergence.
        await _mergeDecryptedDirInto(Directory(encryptedDirPath), target);
      } else {
        await Directory(encryptedDirPath).rename(decryptedDirPath);
      }
    }

    // The directory has been decrypted as a whole: unregister the "mount point root container" (together with its subdirectory records),
    // Otherwise, pasting into this decrypted folder will still be automatically encrypted.
    // ⚠️ Put here (instead of each caller) to make the encryption/decryption process the single source of truth:
    // The safe page, pane, media page, and VFS will all call this method, and the judgment will be leaked to the caller.
    await CryptMountService.removeInPlaceContainerDir(encryptedDirPath);
  }

  /// Merge all the contents of [src] (the content has been decrypted into plain text) into [dst]
  /// item by item, and finally delete the empty [src]. Only used in plainNameClash scenarios where
  /// the target plaintext directory already exists when decrypting the directory name. Zero copy of
  /// rename in the same partition; the dst file with the same name is retained, and the src side
  /// generates a unique name (does not overwrite the user's existing files); it is thrown when the
  /// src deletion fails (there are unconverged residues), an error is reported by the upper layer,
  /// and decryption is retried next time to continue using this method to converge.
  Future<void> _mergeDecryptedDirInto(Directory src, Directory dst) async {
    await for (final e in src.list(followLinks: false)) {
      final name = p.basename(e.path);
      var target = p.join(dst.path, name);
      if (e is Directory) {
        final t = Directory(target);
        if (await t.exists()) {
          // Subdirectories with the same name: recursive merging (no need for ciphertext with the same name - this method processes plaintext content)
          await _mergeDecryptedDirInto(e, t);
          continue;
        }
        await e.rename(target);
      } else if (e is File) {
        if (await File(target).exists()) {
          final ext = p.extension(name);
          final base = p.basenameWithoutExtension(name);
          var i = 1;
          do {
            target = p.join(dst.path, '$base ($i)$ext');
            i++;
          } while (await File(target).exists());
        }
        await e.rename(target);
      } else {
        // Unconventional entries such as symlinks: left in src, exposed by failed delete at the end
        continue;
      }
    }
    // Non-recursive: It will only succeed if src is empty - any residue indicates that it has not been merged cleanly and must be thrown.
    await src.delete();
  }

  /// List all files in a directory (recursively). Implemented in [CryptTreeWalker] in pure Dart.
  Future<List<String>> _listAllFiles(String dirPath) =>
      CryptTreeWalker.listFilesRecursive(dirPath);
}
