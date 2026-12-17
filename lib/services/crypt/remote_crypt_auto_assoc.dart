import 'package:path/path.dart' as p;

import '../remote/remote_client.dart';
import 'crypt_config.dart';
import 'crypt_mount.dart';
import 'crypt_operations.dart';

/// A candidate encryption configuration + its source identifier.
///
/// [profileId] is null to mean from the default archive/legacy (identical [_cryptConfigKey] is
/// treated as the same credential). The hit candidate will be registered into the "Associated
/// Remote Encryption Directory" together with the profileId, so that the same configuration can be
/// retrieved by ID when constructing a mount point later.
class CryptCandidate {
  final String? profileId;
  final RcloneCryptConfig config;

  const CryptCandidate(this.profileId, this.config);

  /// Credential deduplication key: If the password/salt/file name encryption parameters are exactly
  /// the same, only one judgment will be run.
  String get configKey =>
      '${config.password}|${config.salt ?? ''}|${config.filenameEncryption.name}'
      '|${config.filenameEncoding.name}|${config.encryptedSuffix}'
      '|${config.directoryNameEncryption}';
}

/// In-place determination of "automatic association of remote encrypted files" (**Pure logic, zero
/// IO**).
///
/// Relationship with the provider: The provider is only responsible for preparing candidate
/// configurations (default files/all files) and registering side effects. The judgment itself is
/// all here - so a complete unit test can be carried out. During real machine troubleshooting, you
/// can also directly know "which configuration is hit" by returning the subscript.
///
/// ## Why multiple configuration candidates must be supported. Encrypted upload
/// (`FileManagerProvider.encryptUploadToRemoteDir`) allows specifying `profileId`. It is entirely
/// possible that the user device is "encrypted with B file, and the current default is A file".
/// Only using the default configuration for round-trip verification will cause an overall mismatch,
/// which is manifested as "the switch is turned on but nothing happens" (2026-10-24 user reported
/// failure).
class RemoteCryptAutoAssoc {
  const RemoteCryptAutoAssoc._();

  /// The maximum number of scanned items for directory content criteria (the ciphertext round-trip
  /// verification is pure CPU, 200 items are enough for judgment, and can reduce the single time
  /// consumption of a 10,000-level directory to the millisecond level).
  static const int maxScan = 200;

  /// The lower limit of the number of hits for directory content criteria.
  ///
  /// ⚠️ **No upper limit for proportion** (reported by user on 2026-10-24): There are often
  /// ordinary files in the encrypted directory at the same time (the user only encrypted a part of
  /// them). The old implementation requires "ciphertext ratio ≥60%", the mixed directory must
  /// delete all ordinary files before it can be associated. Name-level round-trip verification
  /// (decryption → re-encryption → byte-by-byte comparison) The probability of a coincidental hit
  /// on a single plaintext name is about 1e-5 (base32 alphabet + 16-byte block length + PKCS7 +
  /// UTF-8 quadruple constraints), so **2 hits are enough for conviction**, regardless of the
  /// proportion.
  static const int minMatched = 2;

  /// Use [configs] to try to determine [items] as a ciphertext list one by one, and return the
  /// **hit configuration subscript**; if all misses, return `null`.
  ///
  /// Criterion 1 (directory content): ≥[minMatched] hits, **do not look at the proportion** - mixed directory
  /// (Secret text + normal files coexist) are also related; only the cipher text items enjoy the decrypted view, and the normal items are displayed as they are
  /// (See [RemoteCryptDirectoryLister] for entry-by-entry round-trip verification).
  /// Criterion 2 (directory name itself): The directory name itself is the ciphertext name, and there is ≥1 hit in the directory.
  /// Override "The user sees this secret folder in the parent directory, and when he clicks in it, there are only one or two files in it."
  /// (Not enough to meet the threshold of criterion 1). The directory name does not have suffix interference, and the round-trip verification is stronger than the file name.
  ///
  /// [serverDir] is only used for the second criterion to obtain the directory name; the judgment
  /// does not depend on whether it exists.
  static int? matchConfigIndex(
    List<RemoteFileItem> items, {
    required String serverDir,
    required List<RcloneCryptConfig> configs,
  }) {
    if (items.isEmpty || configs.isEmpty) return null;
    final ownName = p.posix.basename(serverDir);
    for (var i = 0; i < configs.length; i++) {
      final config = configs[i];
      if (config.password.isEmpty) continue;
      // The file name is not encrypted (only the content is encrypted) ⇒ The namespace is plain text and cannot be determined.
      if (config.filenameEncryption == FilenameEncryption.off) continue;
      // Only config/crypt is used for determination, and physicalPath is not involved (ciphertext name verification has nothing to do with the path).
      final mount = CryptMountPoint(
        physicalPath: serverDir,
        config: config,
        name: ownName,
      );
      var scanned = 0;
      var matched = 0;
      for (final it in items) {
        final name = it.name;
        if (name.isEmpty || name == '.' || name == '..') continue;
        if (++scanned > maxScan) break;
        final ok = it.isDirectory
            ? CryptOperations.isCipherDirName(name, mount)
            : CryptOperations.isCipherFileName(name, mount);
        if (ok) matched++;
      }
      if (scanned == 0) continue;
      if (matched >= minMatched) {
        return i;
      }
      if (matched >= 1 &&
          ownName.isNotEmpty &&
          ownName != '/' &&
          CryptOperations.isCipherDirName(ownName, mount)) {
        return i;
      }
    }
    return null;
  }
}
