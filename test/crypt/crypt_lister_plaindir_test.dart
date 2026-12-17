/// CryptDirectoryLister "plaintext subdirectory within the mount point" regression test
///
/// Historical bug: `listDirectory` directly uses `_mount.virtualToPhysical(virtualDirPath)` as the
/// physical directory to be enumerated. And `virtualToPhysical` will re-encrypt the virtual name,
/// so the "unencrypted normal subdirectory" in the mount point will calculate a path that does not
/// exist on the disk → throw `Directory not found`.
///
/// Consequences (visible to the user):
/// - The CryptVFS branch of `file_manager_provider.loadDirectory` catches the exception and
/// `currentFiles` Leave blank → Entering this directory will display **completely blank**, which is shown as
/// "After in-place encryption, the encrypted files/folders on the browsing page disappeared (more obvious after restarting)".
///
/// Repair: When the mapping result does not exist but the **original path exists**, it means that
/// the directory itself is a plain text directory, and the enumeration is directly based on the
/// plain text directory.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/services/crypt/crypt_config.dart';
import 'package:z3nf113/services/crypt/crypt_mount.dart';
import 'package:z3nf113/services/crypt/crypt_operations.dart';

void main() {
  late Directory mountRoot;

  setUp(() {
    mountRoot = Directory.systemTemp.createTempSync('z3nf113_lister_');
  });

  tearDown(() {
    if (mountRoot.existsSync()) {
      mountRoot.deleteSync(recursive: true);
    }
  });

  CryptMountPoint buildMount() => CryptMountPoint(
        physicalPath: mountRoot.path,
        config: const RcloneCryptConfig(password: 'test-pass'),
      );

  group('CryptDirectoryLister.listDirectory Clear text subdirectory', () {
    test('Plain text subdirectories within the mount point can be enumerated normally (Directory not found is thrown before repair)', () async {
      // An unencrypted ordinary subdirectory under the root of the mount point + an ordinary file
      final plainDir = Directory(p.join(mountRoot.path, 'plain dir'))..createSync();
      File(p.join(plainDir.path, 'a.txt')).writeAsStringSync('hello');

      final lister = CryptDirectoryLister(buildMount());

      // Before repair, FileSystemException('Directory not found') will be thrown here.
      final entries = await lister.listDirectory(plainDir.path);

      expect(entries, isNotEmpty, reason: 'Plain text directories should not become empty directories because their names cannot be mapped');
      expect(
        entries.map((e) => e.name),
        contains('a.txt'),
        reason: 'Files in plaintext directories must be enumerated',
      );
    });

    test('The mount point root itself can still be enumerated normally', () async {
      File(p.join(mountRoot.path, 'root.txt')).writeAsStringSync('hi');

      final entries = await CryptDirectoryLister(buildMount())
          .listDirectory(mountRoot.path);

      expect(entries.map((e) => e.name), contains('root.txt'));
    });

    test('When there is neither mapping nor original path, an exception is still thrown (the real error is not concealed)', () async {
      final lister = CryptDirectoryLister(buildMount());
      expect(
        () => lister.listDirectory(p.join(mountRoot.path, 'missing dir')),
        throwsA(isA<FileSystemException>()),
      );
    });
  });

  /// Historical bug: The criterion for `onlyEncrypted` was "decrypt did not throw an exception".
  ///
  /// When `directoryNameEncryption=false`, `RcloneCrypt.decryptDirName` is the **identity
  /// function** (returned as is, never thrown) ⇒ Any directory name is considered "decryption
  /// successful" ⇒ The safe "encrypted in place" list lists **all** ordinary folders under the
  /// storage root as encrypted entries. Symptoms visible to users: Change to "unencrypted directory
  /// name" → all folders in /storage/emulated/0 pop up in the list; change back to "encrypted
  /// directory name" → only the real one remains.
  ///
  /// Repair: Use the **round-trip verification** criterion of `isCipherDirName` /
  /// `isCipherFileName` instead. When the name mapping degenerates into identity, it will always be
  /// false.
  group('listDirectory(onlyEncrypted: true) Do not treat ordinary directories as ciphertext', () {
    CryptMountPoint mountWith({required bool dirNameEnc}) => CryptMountPoint(
          physicalPath: mountRoot.path,
          config: RcloneCryptConfig(
            password: 'test-pass',
            directoryNameEncryption: dirNameEnc,
          ),
        );

    test('directoryNameEncryption=false: Ordinary folders must not be listed (all will be listed before repair)',
        () async {
      Directory(p.join(mountRoot.path, 'Download')).createSync();
      Directory(p.join(mountRoot.path, 'Pictures')).createSync();
      Directory(p.join(mountRoot.path, 'DCIM')).createSync();

      final entries = await CryptDirectoryLister(
        mountWith(dirNameEnc: false),
      ).listDirectory(mountRoot.path, onlyEncrypted: true);

      expect(
        entries,
        isEmpty,
        reason: 'When the name mapping degenerates into identity, the name-level signal becomes invalid ⇒ Ordinary directories cannot be recognized as ciphertext',
      );
    });

    test('directoryNameEncryption=false: True ciphertext files are still listed as usual (file channels are not affected)',
        () async {
      final mount = mountWith(dirNameEnc: false);
      final cipherName = mount.crypt.encryptFileName('IMG_0001.jpg');
      File(p.join(mountRoot.path, cipherName))
          .writeAsStringSync('cipher-bytes');
      // Ordinary files in the same directory must be filtered out
      File(p.join(mountRoot.path, 'plain.txt')).writeAsStringSync('plain');
      File(p.join(mountRoot.path, 'Download')).writeAsStringSync('plain2');

      final entries = await CryptDirectoryLister(
        mount,
      ).listDirectory(mountRoot.path, onlyEncrypted: true);

      expect(
        entries.map((e) => e.name),
        ['IMG_0001.jpg'],
        reason: 'The encryption of file names has nothing to do with directoryNameEncryption and cannot be accidentally filtered.',
      );
    });

    test('directoryNameEncryption=true (default): Encrypted directories are still listed as usual', () async {
      final mount = buildMount();
      Directory(p.join(mountRoot.path, mount.crypt.encryptDirName('Camera')))
          .createSync();
      Directory(p.join(mountRoot.path, 'Download')).createSync();

      final entries = await CryptDirectoryLister(
        mount,
      ).listDirectory(mountRoot.path, onlyEncrypted: true);

      expect(
        entries.map((e) => e.name),
        ['Camera'],
        reason: 'Tightening the criteria cannot filter out the truly encrypted directories together.',
      );
    });
  });

  /// Conflict with the same name in plain text (reported by user on 2026-10-02):
  ///
  /// The camera cannot detect the ciphertext directory (the disk name is ciphertext) and will
  /// **rebuild the plaintext directory** with the same name to continue writing new photos. When
  /// browsing the parent directory, the ciphertext entry displays the decrypted name `Camera`, and
  /// the plaintext entry is also called `Camera`. The browsing paths of the two completely overlap;
  /// and the "plaintext already exists" of `resolvePhysicalPath` is short-circuited, causing any
  /// click to fall into the plaintext directory → the user sees "Every click is a new photo, and
  /// the encrypted content disappears."
  ///
  /// Fix: The enumeration layer marked `plainNameClash` for ciphertext entries whose decryption
  /// name has the same name as the plaintext entry in the same directory, and the browsing layer
  /// changed to use physicalPath to directly access the ciphertext entry.
  group('Plain name conflict flag (plainNameClash)', () {
    test('When a ciphertext directory coexists with a plaintext directory of the same name, the ciphertext entry is marked', () async {
      final mount = buildMount();
      Directory(p.join(mountRoot.path, mount.crypt.encryptDirName('Camera')))
          .createSync();
      // Clear text directory of the same name reconstructed by the camera
      Directory(p.join(mountRoot.path, 'Camera')).createSync();

      // The actual failure reporting scenario is parent directory browsing (without onlyEncrypted):
      // Plain text entries must be in the list to participate in conflict detection
      final entries =
          await CryptDirectoryLister(mount).listDirectory(mountRoot.path);

      final camera =
          entries.singleWhere((e) => e.isEncrypted && e.name == 'Camera');
      expect(camera.plainNameClash, isTrue,
          reason: 'The decrypted name has the same name as the plaintext entry ⇒ Must be marked so that the browsing layer can directly access the physical path');
      expect(camera.physicalPath,
          p.join(mountRoot.path, mount.crypt.encryptDirName('Camera')));
      // Clear text Camera entries themselves are not marked
      final plain =
          entries.singleWhere((e) => !e.isEncrypted && e.name == 'Camera');
      expect(plain.plainNameClash, isFalse);
    });

    test('When a ciphertext file coexists with a plaintext file of the same name, it will also be marked.', () async {
      final mount = buildMount();
      File(p.join(mountRoot.path, mount.crypt.encryptFileName('IMG_1.jpg')))
          .writeAsStringSync('cipher');
      File(p.join(mountRoot.path, 'IMG_1.jpg')).writeAsStringSync('plain');

      final entries =
          await CryptDirectoryLister(mount).listDirectory(mountRoot.path);

      final cipher = entries.firstWhere((e) => e.isEncrypted);
      expect(cipher.name, 'IMG_1.jpg');
      expect(cipher.plainNameClash, isTrue);
      // Clear text entries are not affected
      final plain = entries.firstWhere((e) => !e.isEncrypted);
      expect(plain.plainNameClash, isFalse);
    });

    test('When there is no conflict with the same name, the ciphertext entry is not marked (normal scenarios are not affected)', () async {
      final mount = buildMount();
      Directory(p.join(mountRoot.path, mount.crypt.encryptDirName('Camera')))
          .createSync();
      Directory(p.join(mountRoot.path, 'Download')).createSync();

      final entries =
          await CryptDirectoryLister(mount).listDirectory(mountRoot.path);

      final camera = entries.firstWhere((e) => e.isEncrypted);
      expect(camera.name, 'Camera');
      expect(camera.plainNameClash, isFalse);
    });
  });
}
