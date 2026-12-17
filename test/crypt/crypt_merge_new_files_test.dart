/// Regression test of "Encrypted new files" incremental merge (mergeNewFilesIntoEncryptedDir)
///
/// Scenario (user reported failure): In-place encryption `/DCIM/Camera` will replace the directory
/// name with a ciphertext name ⇒ The next time the camera takes a photo, this path no longer exists
/// ⇒ The system **creates a new plaintext directory with the same name** and continues writing ⇒
/// New photos will always be in plaintext. And "perform in-place encryption again" cannot be fixed:
/// EME is deterministic encryption ⇒ `encryptDirName('Camera')` constant ⇒ The target of rename is
/// the existing ciphertext directory, and `encryptDirectory` stage ④ does not have the same name
/// check ⇒ directly throws an exception.
///
/// Repair: `CryptOperations.mergeNewFilesIntoEncryptedDir` Only do "merge" - encrypt the entries in
/// the plaintext directory with the same name and move them into the ciphertext directory without
/// changing the directory name.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/services/crypt/crypt_config.dart';
import 'package:z3nf113/services/crypt/crypt_mount.dart';
import 'package:z3nf113/services/crypt/crypt_operations.dart';

void main() {
  late Directory root;
  late Directory cipherDir;
  late CryptMountPoint mount;

  setUp(() {
    root = Directory.systemTemp.createTempSync('z3nf113_merge_');
    // The mount point is established at the "parent directory of the encrypted entry" (consistent with VaultCryptService.encryptInPlace)
    mount = CryptMountPoint(
      physicalPath: root.path,
      config: const RcloneCryptConfig(password: 'test-pass'),
    );
    cipherDir =
        Directory(p.join(root.path, mount.crypt.encryptDirName('Camera')))
          ..createSync();
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  CryptOperations ops() => CryptOperations(mount);

  /// Put an "already ciphertext" file into the ciphertext directory (simulating existing content
  /// encrypted in place)
  Future<void> seedCipherFile(String plainName, String content) async {
    final src = File(p.join(root.path, 'seed_$plainName'))
      ..writeAsStringSync(content);
    await ops().encryptFileTo(
      src.path,
      p.join(cipherDir.path, mount.crypt.encryptFileName(plainName)),
    );
    src.deleteSync();
  }

  List<String> cipherEntries() =>
      cipherDir.listSync().map((e) => p.basename(e.path)).toList();

  group('mergeNewFilesIntoEncryptedDir', () {
    test('Merge new entries in the plaintext directory with the same name into the ciphertext directory, and clear out empty plaintext directories', () async {
      await seedCipherFile('old.jpg', 'old-content');

      final plainDir = Directory(p.join(root.path, 'Camera'))..createSync();
      File(p.join(plainDir.path, 'IMG_1.jpg')).writeAsStringSync('new-1');
      File(p.join(plainDir.path, 'IMG_2.jpg')).writeAsStringSync('new-2');

      final merged = await ops().mergeNewFilesIntoEncryptedDir(cipherDir.path);

      expect(merged, 2, reason: 'Both new files should be moved in');
      expect(
        Directory(p.join(root.path, 'Camera')).existsSync(),
        isFalse,
        reason: 'The plain text directory should be deleted after it is emptied, otherwise the user will see two Cameras',
      );
      expect(
        cipherEntries(),
        containsAll(<String>[
          mount.crypt.encryptFileName('old.jpg'),
          mount.crypt.encryptFileName('IMG_1.jpg'),
          mount.crypt.encryptFileName('IMG_2.jpg'),
        ]),
      );

      // End-to-end content: new files can be decoded back to the original text
      final decrypted = await ops().decryptFile(
        p.join(cipherDir.path, mount.crypt.encryptFileName('IMG_1.jpg')),
      );
      expect(File(decrypted).readAsStringSync(), 'new-1');

      // Existing ciphertext must not be re-encrypted (skipEncrypted in stage ① must be effective)
      final oldDecrypted = await ops().decryptFile(
        p.join(cipherDir.path, mount.crypt.encryptFileName('old.jpg')),
      );
      expect(File(oldDecrypted).readAsStringSync(), 'old-content');
    });

    test('For conflicts with the same name, add the _1 suffix to the plain text name, and keep both', () async {
      await seedCipherFile('IMG_1.jpg', 'old-1');

      final plainDir = Directory(p.join(root.path, 'Camera'))..createSync();
      File(p.join(plainDir.path, 'IMG_1.jpg')).writeAsStringSync('new-1');

      final merged = await ops().mergeNewFilesIntoEncryptedDir(cipherDir.path);

      expect(merged, 1);
      final names = cipherEntries();
      expect(names, contains(mount.crypt.encryptFileName('IMG_1.jpg')));
      expect(
        names,
        contains(mount.crypt.encryptFileName('IMG_1_1.jpg')),
        reason: 'Conflicts must be returned to the plaintext name with a suffix and then encrypted; directly changing the ciphertext name will make the decryption layer unrecognizable.',
      );

      final a = await ops().decryptFile(
        p.join(cipherDir.path, mount.crypt.encryptFileName('IMG_1.jpg')),
      );
      final b = await ops().decryptFile(
        p.join(cipherDir.path, mount.crypt.encryptFileName('IMG_1_1.jpg')),
      );
      expect(
        <String>[File(a).readAsStringSync(), File(b).readAsStringSync()],
        containsAll(<String>['old-1', 'new-1']),
      );
    });

    test('Plaintext files mixed into the ciphertext directory are encrypted in place (it also takes effect when there is no plaintext directory with the same name)', () async {
      File(p.join(cipherDir.path, 'loose.txt')).writeAsStringSync('loose');

      final merged = await ops().mergeNewFilesIntoEncryptedDir(cipherDir.path);

      expect(merged, 0, reason: 'There is no plaintext directory with the same name to merge');
      expect(File(p.join(cipherDir.path, 'loose.txt')).existsSync(), isFalse);
      final decrypted = await ops().decryptFile(
        p.join(cipherDir.path, mount.crypt.encryptFileName('loose.txt')),
      );
      expect(File(decrypted).readAsStringSync(), 'loose');
    });
  });
}
