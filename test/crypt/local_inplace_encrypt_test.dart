import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:z3nf113/services/crypt/crypt_config.dart';
import 'package:z3nf113/services/crypt/crypt_mount.dart';
import 'package:z3nf113/services/crypt/crypt_mount_service.dart';
import 'package:z3nf113/services/crypt/crypt_operations.dart';
import 'package:z3nf113/services/crypt/rclone_crypt.dart';
import 'package:z3nf113/services/crypt/vault_crypt_service.dart';

/// Return of **local** (not remote) in-place encrypted folders.
///
/// User feedback: "After decrypting an in-place encrypted folder and encrypting the folder again,
/// the folder will not be encrypted and the name will appear in clear text. However, the files in
/// the folder can be encrypted normally."
///
/// The root cause does not lie in the encryption and decryption itself, but in the fact that the
/// root of the mount point happens to fall on the target folder itself:
/// `VaultCryptService.encryptInPlace` builds the mount point on the parent directory of the
/// encrypted entry, so in the step of "previously encrypting a file/subfolder in this folder in
/// place", the mount point has been registered to the folder itself; when encrypting this folder
/// later, `CryptOperations.encryptDirectory` will hit the guard at the end - "the target directory"
/// == mount point physicalPath → skip renaming the directory" (the original intention of the guard
/// is to protect the mount point storing the root level: `containsPath` mismatch after the root is
/// renamed). So only the subkeys are encrypted and the directory name remains in plain text,
/// exactly the same as the user description.
///
/// The invariant nailed here: **As long as the parent directory is not the storage root, its name
/// must become ciphertext after in-place encryption of the folder** (no matter where the previous
/// mount point is), and the parent directory is still registered as an "encrypted in-place
/// directory" for temporary mounting by the browsing layer on demand.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root; // Acts as a "parent directory" (replacing /storage/emulated/0/...)

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      VaultCryptService.kMasterPasswordKey: 'master-pw',
      VaultCryptService.kMasterSaltKey: 'master-salt',
      VaultCryptService.kFilenameEncodingKey: 'base32',
      VaultCryptService.kEncryptedSuffixKey: '.bin',
    });
    FlutterSecureStorage.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('local_inplace_');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  /// Consistent with the configuration read out by `VaultCryptService._loadLegacyConfig()`, it is
  /// used to calculate the expected ciphertext name (EME is deterministic encryption).
  final crypt = RcloneCrypt(
    config: RcloneCryptConfig(
      password: 'master-pw',
      salt: 'master-salt',
      filenameEncryption: FilenameEncryption.standard,
      directoryNameEncryption: true,
      filenameEncoding: FilenameEncoding.base32,
      encryptedSuffix: '.bin',
    ),
  );

  Directory makeFolder(String name, {String? parent}) {
    final dir = Directory(p.join(parent ?? root.path, name))..createSync(recursive: true);
    return dir;
  }

  Future<List<String>> childNames(String dir) async =>
      (await Directory(dir).list().toList()).map((e) => p.basename(e.path)).toList();

  Future<bool> hasMountAt(String path) async {
    final mounts = await CryptMountService.loadMountPoints();
    return mounts.any(
      (m) => CryptMountService.normalizePosix(m.physicalPath) ==
          CryptMountService.normalizePosix(path),
    );
  }

  group('Encrypt the folder in place: the directory name must also be encrypted', () {
    test('Encrypt → Decrypt → Re-encrypt: The directory name must be replaced with ciphertext the second time', () async {
      final folder = makeFolder('Secret');
      await File(p.join(folder.path, 'a.txt')).writeAsBytes(List.filled(3000, 3));
      final svc = VaultCryptService.instance;

      // ① Encryption: directory name → ciphertext
      await svc.encryptInPlace(sourcePath: folder.path);
      final cipherName = crypt.encryptDirName('Secret');
      expect(await Directory(folder.path).exists(), isFalse,
          reason: 'There should no longer be clear text directory names on the disk after the first encryption');
      expect(await Directory(p.join(root.path, cipherName)).exists(), isTrue);

      // ② Decryption: Directory name restoration (the virtual/plaintext path is transmitted from the browsing layer)
      await svc.decryptInPlace(encryptedPath: folder.path);
      expect(await Directory(folder.path).exists(), isTrue,
          reason: 'After decryption the directory name should be restored to clear text');
      expect(await File(p.join(folder.path, 'a.txt')).exists(), isTrue);

      // ③ Re-encryption: **This will fail before** - the directory name remains in plain text, and only the subkeys are encrypted
      await svc.encryptInPlace(sourcePath: folder.path);
      expect(await Directory(folder.path).exists(), isFalse,
          reason: 'To encrypt in place again, the directory name must be replaced with ciphertext (bug reported by users)');
      expect(await Directory(p.join(root.path, cipherName)).exists(), isTrue);
      expect(await childNames(p.join(root.path, cipherName)), isNot(contains('a.txt')),
          reason: 'The subkey should also be a ciphertext name');
    });

    test('There are entries in the folder that have been encrypted in place (the mount point falls on the folder itself) → the folder must still be renamed to encrypt it',
        () async {
      final folder = makeFolder('Docs');
      final inner = File(p.join(folder.path, 'note.txt'));
      await inner.writeAsBytes(List.filled(2500, 5));

      // Trigger path: first encrypt the files in the ** folder →
      // encryptInPlace creates the mount point in its parent directory, which is the folder itself.
      await VaultCryptService.instance.encryptInPlace(sourcePath: inner.path);
      expect(await hasMountAt(folder.path), isTrue,
          reason: 'Preposition: The mount point does fall on the folder itself at this time (the triggering condition of the guard)');

      // Now encrypt the folder itself
      await VaultCryptService.instance.encryptInPlace(sourcePath: folder.path);

      expect(await Directory(folder.path).exists(), isFalse,
          reason: 'The root of the mount point must give way: directory names still need to be ciphertext');
      final cipherDir = Directory(p.join(root.path, crypt.encryptDirName('Docs')));
      expect(await cipherDir.exists(), isTrue);
      final names = await childNames(cipherDir.path);
      expect(names, isNot(contains('note.txt')));
      expect(CryptOperations.isCipherDirName(names.single,
          CryptMountPoint(physicalPath: root.path, config: crypt.config)),
          isTrue, reason: 'The subkey should also be a ciphertext name');
    });

    test('After the name is changed, the parent directory is still registered (the browsing layer is temporarily mounted accordingly, and the ciphertext name is not displayed)', () async {
      final folder = makeFolder('Vault2');
      await File(p.join(folder.path, 'x.txt')).writeAsBytes(List.filled(1200, 9));

      await VaultCryptService.instance.encryptInPlace(sourcePath: folder.path);

      final dirs = await CryptMountService.loadEncryptedDirs();
      expect(dirs.map(CryptMountService.normalizePosix), contains(
        CryptMountService.normalizePosix(root.path),
      ), reason: 'The parent directory registration table is the only basis for the ciphertext in the root directory/parent directory and must exist after the name is changed.');
    });

    test('Reuse when the parent directory already has a mount point (no repeated creation or accidental deletion)', () async {
      final parent = makeFolder('Shared');
      final folder = makeFolder('Sub', parent: parent.path);
      await File(p.join(folder.path, 'y.txt')).writeAsBytes(List.filled(1500, 4));

      // The parent directory has a mount point first (simulating that other things have been encrypted in the parent directory before)
      await CryptMountService.addMountPoint(
        CryptMountPoint(physicalPath: parent.path, config: crypt.config, name: 'Shared'),
      );

      await VaultCryptService.instance.encryptInPlace(sourcePath: folder.path);

      expect(await Directory(folder.path).exists(), isFalse,
          reason: 'The parent directory mount point has been overwritten → the directory name is changed to ciphertext normally');
      expect(await hasMountAt(parent.path), isTrue, reason: 'The parent directory mount point must be preserved');
    });

    test('Decrypted ordinary subdirectories in the target directory are not affected', () async {
      final folder = makeFolder('Mixed');
      final plainSub = makeFolder('plainSub', parent: folder.path);
      await File(p.join(plainSub.path, 'k.txt')).writeAsString('plain');
      await File(p.join(folder.path, 'z.txt')).writeAsBytes(List.filled(800, 1));

      await VaultCryptService.instance.encryptInPlace(sourcePath: folder.path);

      final cipherDir = Directory(p.join(root.path, crypt.encryptDirName('Mixed')));
      expect(await cipherDir.exists(), isTrue);
      final names = await childNames(cipherDir.path);
      // The subdirectory name should also be encrypted (rclone semantics: directory name without suffix, use encryptDirName)
      for (final n in names) {
        expect(n, isNot('plainSub'));
        expect(n, isNot('z.txt'));
      }
    });
  });
}
