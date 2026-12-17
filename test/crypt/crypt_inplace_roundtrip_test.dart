import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:z3nf113/services/crypt/crypt_operations.dart';
import 'package:z3nf113/services/crypt/crypt_mount.dart';
import 'package:z3nf113/services/crypt/crypt_mount_service.dart';
import 'package:z3nf113/services/crypt/crypt_config.dart';

/// In-place encryption "Encryption → Browse display → Enter subdirectory → Open" full link return.
///
/// Covering historical defects: In-place encryption in the root directory displays the ciphertext
/// name on the browsing page, the folder is blank when you click on it, and audio/video/pictures
/// cannot be opened. The root cause is that the name of the encrypted directory on the disk is
/// ciphertext, but the browsing page obtains the virtual (decrypted) path. If the mount point
/// cannot be obtained, the real path cannot be restored.
///
/// It also covers the container directory that is "encrypted entirely in place, but the directory
/// name remains in clear text" (the target directory happens to be the root of the mount point) and
/// its registration table: This type of directory has the same disk characteristics as "ordinary
/// folders with sporadic ciphertext" and can only be distinguished by the container registration of
/// `CryptMountService` (Option B).
void main() {
  late Directory root;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('inplace_');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  RcloneCryptConfig cfg({
    String suffix = '.bin',
    FilenameEncoding enc = FilenameEncoding.base64,
  }) =>
      RcloneCryptConfig(
        password: 'master-pw',
        salt: 'master-salt',
        filenameEncryption: FilenameEncryption.standard,
        directoryNameEncryption: true,
        filenameEncoding: enc,
        encryptedSuffix: suffix,
      );

  CryptMountPoint mountFor(String dir, RcloneCryptConfig c) =>
      CryptMountPoint(physicalPath: dir, config: c, name: p.basename(dir));

  group('Encryption → Enumeration (show original file name)', () {
    test('single file', () async {
      final c = cfg();
      final m = mountFor(root.path, c);
      final ops = CryptOperations(m);

      final src = File(p.join(root.path, 'hello.mp4'));
      await src.writeAsBytes(List.filled(5000, 7));
      final encName = p.basename(await ops.encryptFile(src.path));

      expect(CryptOperations.mayBeCipherName(encName, c), isTrue);
      expect(await CryptOperations.dirContainsCiphertext(root.path, config: c), isTrue);

      final entries = await CryptDirectoryLister(m).listDirectory(root.path);
      expect(entries.map((e) => e.name), contains('hello.mp4'));
      expect(entries.single.isEncrypted, isTrue);
    });

    test('entire directory', () async {
      final c = cfg();
      final m = mountFor(root.path, c);
      final ops = CryptOperations(m);

      final sub = Directory(p.join(root.path, 'MyFolder'))..createSync();
      await File(p.join(sub.path, 'a.txt')).writeAsBytes(List.filled(3000, 3));
      await ops.encryptDirectory(sub.path);

      expect(await CryptOperations.dirContainsCiphertext(root.path, config: c), isTrue);
      final entries = await CryptDirectoryLister(m).listDirectory(root.path);
      expect(entries.map((e) => e.name), contains('MyFolder'));
    });

    test('base32 encoding', () async {
      final c = cfg(enc: FilenameEncoding.base32);
      final m = mountFor(root.path, c);
      final ops = CryptOperations(m);
      final src = File(p.join(root.path, 'song.mp3'));
      await src.writeAsBytes(List.filled(6000, 5));
      final encName = p.basename(await ops.encryptFile(src.path));
      expect(CryptOperations.mayBeCipherName(encName, c), isTrue);
      final entries = await CryptDirectoryLister(m).listDirectory(root.path);
      expect(entries.map((e) => e.name), contains('song.mp3'));
    });

    test('Empty suffix (OpenList style)', () async {
      final c = cfg(suffix: '');
      final m = mountFor(root.path, c);
      final ops = CryptOperations(m);
      final src = File(p.join(root.path, 'clip.mov'));
      await src.writeAsBytes(List.filled(4000, 2));
      await ops.encryptFile(src.path);
      final entries = await CryptDirectoryLister(m).listDirectory(root.path);
      expect(entries.map((e) => e.name), contains('clip.mov'));
    });

    test('Mixed content: only decrypt the ciphertext and keep the plaintext as it is.', () async {
      final c = cfg();
      final m = mountFor(root.path, c);
      final ops = CryptOperations(m);

      await Directory(p.join(root.path, 'DCIM')).create();

      final src = File(p.join(root.path, 'secret.png'));
      await src.writeAsBytes(List.filled(4000, 9));
      await ops.encryptFile(src.path);

      final entries = await CryptDirectoryLister(m).listDirectory(root.path);
      final byName = {for (final e in entries) e.name: e};
      expect(byName.containsKey('secret.png'), isTrue);
      expect(byName.containsKey('DCIM'), isTrue);
      // Clear text directories should not be marked as encrypted
      expect(byName['DCIM']!.isEncrypted, isFalse);
      expect(byName['secret.png']!.isEncrypted, isTrue);
    });
  });

  group('Enter the encrypted subdirectory (virtual path → real path)', () {
    test('When the mount point is in the parent directory, the encrypted subdirectory contents can be enumerated.', () async {
      final c = cfg();
      final m = mountFor(root.path, c);
      final ops = CryptOperations(m);

      final sub = Directory(p.join(root.path, 'Vault'))..createSync();
      await File(p.join(sub.path, 'movie.mp4')).writeAsBytes(List.filled(9000, 1));
      await File(p.join(sub.path, 'note.txt')).writeAsBytes(List.filled(900, 2));
      await ops.encryptDirectory(sub.path);

      // The clear text directory name no longer exists on the disk
      expect(Directory(p.join(root.path, 'Vault')).existsSync(), isFalse);

      // Use virtual path enumeration - this is the input parameter when clicking on the folder on the browser page
      final inner = await CryptDirectoryLister(m)
          .listDirectory(p.join(root.path, 'Vault'));
      final names = inner.map((e) => e.name).toList()..sort();
      expect(names, ['movie.mp4', 'note.txt']);
      // physicalPath must point to a real ciphertext file on the disk
      for (final e in inner) {
        expect(File(e.physicalPath).existsSync(), isTrue);
      }
    });

    test('resolvePhysicalPath can restore virtual files to ciphertext files on disk', () async {
      final c = cfg();
      final m = mountFor(root.path, c);
      final ops = CryptOperations(m);

      final sub = Directory(p.join(root.path, 'Vault'))..createSync();
      final f = File(p.join(sub.path, 'track.flac'));
      await f.writeAsBytes(List.filled(7000, 4));
      await ops.encryptDirectory(sub.path);

      final virtual = p.join(root.path, 'Vault', 'track.flac');
      final physical = await m.resolvePhysicalPath(virtual);
      expect(File(physical).existsSync(), isTrue);
      expect(await CryptOperations.isEncryptedFile(physical), isTrue);
      expect(m.crypt.decryptFileName(p.basename(physical)), 'track.flac');
    });

    test('Three levels of nested directories', () async {
      final c = cfg();
      final m = mountFor(root.path, c);
      final ops = CryptOperations(m);

      final deep = Directory(p.join(root.path, 'A', 'B', 'C'))..createSync(recursive: true);
      await File(p.join(deep.path, 'deep.bin')).writeAsBytes(List.filled(2000, 6));
      await ops.encryptDirectory(p.join(root.path, 'A'));

      final level1 = await CryptDirectoryLister(m)
          .listDirectory(p.join(root.path, 'A'));
      expect(level1.map((e) => e.name), contains('B'));

      final level2 = await CryptDirectoryLister(m)
          .listDirectory(p.join(root.path, 'A', 'B'));
      expect(level2.map((e) => e.name), contains('C'));

      final level3 = await CryptDirectoryLister(m)
          .listDirectory(p.join(root.path, 'A', 'B', 'C'));
      expect(level3.map((e) => e.name), contains('deep.bin'));
    });
  });

  group('Encrypting folders in place: directory names and container registration', () {
    test('The root of the mount point is the parent directory (ordinary path) → the folder name is also changed to ciphertext, and the container registration is not written.', () async {
      final c = cfg();
      final m = mountFor(root.path, c);

      final sub = Directory(p.join(root.path, 'Secret'))..createSync();
      await File(p.join(sub.path, 'a.txt')).writeAsBytes(List.filled(3000, 3));

      await CryptOperations(m).encryptDirectory(sub.path);

      expect(Directory(p.join(root.path, 'Secret')).existsSync(), isFalse,
          reason: 'At the end of encryptDirectory, the directory name will be replaced with the ciphertext name.');
      final left = await root.list().toList();
      expect(left.length, 1);
      expect(
        CryptOperations.isCipherDirName(p.basename(left.single.path), m),
        isTrue,
      );
      expect(await CryptMountService.isInPlaceContainerDir(sub.path), isFalse,
          reason: 'Directory name is encrypted → name-level criteria are sufficient and container registration is not required');
    });

    test('The root of the mount point is the folder itself (the files in it are encrypted first) → name in plain text + write to container registration', () async {
      final c = cfg();
      final folder = Directory(p.join(root.path, 'Secret'))..createSync();
      await File(p.join(folder.path, 'a.txt')).writeAsBytes(List.filled(3000, 3));

      // Trigger path: encryptInPlace establishes the mount point on the **parent directory** of the encrypted entry,
      // Therefore, after in-place encryption is performed on "Secret/a.txt", the mount point is registered in Secret itself.
      final m = CryptMountPoint(
        physicalPath: folder.path,
        config: c,
        name: 'Secret',
      );

      await CryptOperations(m).encryptDirectory(folder.path);

      expect(Directory(folder.path).existsSync(), isTrue,
          reason: 'Target directory == mount point root → skip renaming (renaming will cause the mount point’s containsPath to mismatch)');
      final children = await folder.list().toList();
      expect(children.length, 1);
      expect(p.basename(children.single.path), isNot('a.txt'),
          reason: 'Internal files will still be encrypted and renamed');
      expect(await CryptOperations.isEncryptedFile(children.single.path), isTrue);

      // Plan B: Write the container registration during encryption → the criterion continues to treat it as an encrypted directory,
      // New files copied/cut to this folder will still be automatically encrypted.
      expect(await CryptMountService.isInPlaceContainerDir(folder.path), isTrue,
          reason: 'encryptDirectory should be automatically registered when it hits the mount point root guard.');
      expect(
        await CryptOperations.isDirectoryStillEncrypted(folder.path, mount: m),
        isTrue,
      );
      expect(await m.resolvePhysicalPath(folder.path), folder.path,
          reason: '"Whether to parse back to itself" cannot distinguish this form from a normal directory → can only rely on the registration form');
    });

    test('After the container directory is decrypted as a whole → register and log out, the criterion returns to non-encrypted', () async {
      final c = cfg();
      final folder = Directory(p.join(root.path, 'Secret'))..createSync();
      await File(p.join(folder.path, 'a.txt')).writeAsBytes(List.filled(3000, 3));
      final m = CryptMountPoint(
        physicalPath: folder.path,
        config: c,
        name: 'Secret',
      );
      final ops = CryptOperations(m);
      await ops.encryptDirectory(folder.path);
      expect(await CryptMountService.isInPlaceContainerDir(folder.path), isTrue,
          reason: 'Prefix: registered');

      await ops.decryptDirectory(folder.path);

      expect(File(p.join(folder.path, 'a.txt')).existsSync(), isTrue,
          reason: 'Prefix: the content has been decrypted back to the plaintext name');
      expect(await CryptMountService.isInPlaceContainerDir(folder.path), isFalse,
          reason: 'decryptDirectory should be unregistered at the end');
      expect(
        await CryptOperations.isDirectoryStillEncrypted(folder.path, mount: m),
        isFalse,
        reason: 'Automatic encryption of new files must not continue after decryption',
      );
    });

    test('Registration remains but there is no ciphertext in the directory → still not encrypted', () async {
      final c = cfg();
      final m = mountFor(root.path, c);
      final plain = Directory(p.join(root.path, 'Plain'))..createSync();
      await File(p.join(plain.path, 'a.txt')).writeAsString('plain');
      await CryptMountService.addInPlaceContainerDir(plain.path);

      expect(
        await CryptOperations.isDirectoryStillEncrypted(plain.path, mount: m),
        isFalse,
        reason: 'Registration must be established at the same time as "there is indeed cipher text in the directory", otherwise it will be misjudged after decryption/clearing',
      );
    });

    test('A ciphertext file (unregistered) is included in the ordinary folder → judged to be non-encrypted (return to silent encryption reported by users)', () async {
      final c = cfg();
      final m = mountFor(root.path, c);
      final ops = CryptOperations(m);
      await File(p.join(root.path, 'plain.txt')).writeAsString('plain');
      final secret = File(p.join(root.path, 'secret.mp4'));
      await secret.writeAsBytes(List.filled(4096, 3));
      await ops.encryptFile(secret.path);

      expect(await CryptMountService.isInPlaceContainerDir(root.path), isFalse);
      expect(
        await CryptOperations.isDirectoryStillEncrypted(root.path, mount: m),
        isFalse,
        reason: '"There is cipher text in the directory" ≠ "The directory is encrypted", you cannot rely on anything other than the registration form to get the truth',
      );
    });

    test('Subdirectories within the container are not encrypted because the parent directory is registered.', () async {
      final c = cfg();
      final m = mountFor(root.path, c);
      final parent = Directory(p.join(root.path, 'Container'))..createSync();
      await CryptMountService.addInPlaceContainerDir(parent.path);
      final child = Directory(p.join(parent.path, 'sub'))..createSync();
      await File(p.join(child.path, 'x.txt')).writeAsString('plain');

      expect(
        await CryptOperations.isDirectoryStillEncrypted(child.path, mount: m),
        isFalse,
        reason: 'Registration only takes effect for itself: decrypted subdirectories within the container must continue to be processed as clear text',
      );
    });

    test('New files pasted in the container root: press encryptFileName to download, and the browsing layer can parse it back', () async {
      final c = cfg();
      final folder = Directory(p.join(root.path, 'Secret'))..createSync();
      await File(p.join(folder.path, 'a.txt')).writeAsBytes(List.filled(3000, 3));
      final m = CryptMountPoint(
        physicalPath: folder.path,
        config: c,
        name: 'Secret',
      );
      final ops = CryptOperations(m);
      await ops.encryptDirectory(folder.path);

      // Simulate pasting: plain text file → container root, disk name = encryptFileName(...)
      // (Same as the "plaintext → ciphertext" branch of `FileManagerProvider._cryptAwareTransferFile`)
      final src = File(p.join(root.path, 'incoming.txt'));
      await src.writeAsBytes(List.filled(1500, 9));
      final encName = m.crypt.encryptFileName('incoming.txt');
      await ops.encryptFileTo(src.path, p.join(folder.path, encName));

      expect(File(p.join(folder.path, 'incoming.txt')).existsSync(), isFalse,
          reason: 'Do not leave clear text files in encrypted containers');
      final onDisk = File(p.join(folder.path, encName));
      expect(onDisk.existsSync(), isTrue);
      expect(await CryptOperations.isEncryptedFile(onDisk.path), isTrue);

      // What the browsing layer gets is the virtual path → it must hit the newly dropped ciphertext file and be able to enumerate the decryption name
      expect(
        await m.resolvePhysicalPath(p.join(folder.path, 'incoming.txt')),
        onDisk.path,
      );
      final entries = await CryptDirectoryLister(m).listDirectory(folder.path);
      expect(entries.map((e) => e.name), contains('incoming.txt'));
    });
  });

  group('Encrypted directory registration form (CryptMountService)', () {
    test('normalizePosix collapses slashes and removes trailing slashes', () {
      expect(CryptMountService.normalizePosix('/storage/emulated/0/'),
          '/storage/emulated/0');
      expect(CryptMountService.normalizePosix('//storage//emulated//0'),
          '/storage/emulated/0');
      expect(CryptMountService.normalizePosix('D:\\\\a\\\\b'), 'D:/a/b');
    });

    test('isStorageRootPath identifies root aliases and ignores ordinary directories', () {
      for (final r in const [
        '/storage/emulated/0',
        '/storage/emulated/0/',
        '/storage/emulated',
        '/storage',
        '/sdcard',
        '/',
      ]) {
        expect(CryptMountService.isStorageRootPath(r), isTrue, reason: r);
      }
      for (final d in const [
        '/storage/emulated/0/DCIM',
        '/storage/emulated/0/Download',
        '/storage/emulated/10',
        '',
      ]) {
        expect(CryptMountService.isStorageRootPath(d), isFalse, reason: d);
      }
    });
  });
}
