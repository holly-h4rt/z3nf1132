import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/services/crypt/crypt_config.dart';
import 'package:z3nf113/services/crypt/crypt_mount.dart';
import 'package:z3nf113/services/crypt/crypt_operations.dart';

/// Return of the criterion "whether the directory is currently an encrypted directory entity"
/// (`CryptOperations.isDirectoryStillEncrypted` / `isCipherDirName`).
///
/// Covering two bugs reported by users:
/// 1. After the in-place encrypted folder is decrypted, other files copied/cut will still be encrypted;
/// 2. **The folder is not encrypted, but one file in the folder is encrypted** (only one of the files is encrypted in place,
/// Or copy an encrypted file from elsewhere), copy/cut other files into it, and other files will also be encrypted.
///
/// Convergent conclusion (the criterion can only look at "whether the directory name itself is a ciphertext name"):
/// - When encrypting the directory in place, the directory name will be replaced with the ciphertext name → the necessary and sufficient external characteristics of "the directory is encrypted";
/// - "There are ciphertext subkeys in the directory" is not evidence that the directory is encrypted (with sporadic ciphertext, mount point root container
/// will hit) → Early implementations judged based on this, which caused the pasting into ordinary folders to be silently encrypted;
/// - "Is it the root of the mount point" cannot be used either: the mount point is a container built on the **parent directory** of the encrypted entry.
void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('crypt_dir_enc_');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  RcloneCryptConfig cfg() => RcloneCryptConfig(
        password: 'master-pw',
        salt: 'master-salt',
        filenameEncryption: FilenameEncryption.standard,
        directoryNameEncryption: true,
        filenameEncoding: FilenameEncoding.base64,
        encryptedSuffix: '.bin',
      );

  CryptMountPoint mountFor(Directory dir, RcloneCryptConfig c) =>
      CryptMountPoint(physicalPath: dir.path, config: c, name: p.basename(dir.path));

  Future<bool> stillEncrypted(Directory dir, CryptMountPoint m) =>
      CryptOperations.isDirectoryStillEncrypted(dir.path, mount: m);

  group('isCipherDirName (ciphertext directory name determination)', () {
    test('Real ciphertext directory name → true; ordinary directory name → false', () {
      final c = cfg();
      final m = mountFor(root, c);

      final encName = m.crypt.encryptDirName('Secret');
      expect(encName, isNot('Secret'));
      expect(CryptOperations.isCipherDirName(encName, m), isTrue);
      expect(CryptOperations.isCipherDirName('Secret', m), isFalse);
      expect(CryptOperations.isCipherDirName('test', m), isFalse);
      expect(CryptOperations.isCipherDirName('DCIM', m), isFalse);
      expect(CryptOperations.isCipherDirName('My Folder', m), isFalse);
      expect(CryptOperations.isCipherDirName('aaaaaaaaaaaaaaaaaaaa', m), isFalse);
      expect(CryptOperations.isCipherDirName('', m), isFalse);
    });

    test('The directory name has a configuration suffix (written by an external tool) → still recognized', () {
      final c = cfg();
      final m = mountFor(root, c);
      final encName = '${m.crypt.encryptDirName('Secret')}.bin';

      expect(CryptOperations.isCipherDirName(encName, m), isTrue);
    });
  });

  group('isDirectoryStillEncrypted (whether the directory entity is encrypted)', () {
    test('There is only one encrypted file in the ordinary folder (the rest is plain text) → the directory is not encrypted', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final ops = CryptOperations(m);
      await File(p.join(root.path, 'plain.txt')).writeAsString('plain');
      final secret = File(p.join(root.path, 'secret.mp4'));
      await secret.writeAsBytes(List.filled(4096, 3));
      await ops.encryptFile(secret.path);

      expect(await stillEncrypted(root, m), isFalse,
          reason: 'The directory name is still in clear text → the directory itself is not encrypted, and newly pasted files should not be encrypted');
    });

    test('There is **only** one in-place encrypted file in the ordinary folder → the directory is still not encrypted (most likely to be misjudged)', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final ops = CryptOperations(m);
      final f = File(p.join(root.path, 'only.mp4'));
      await f.writeAsBytes(List.filled(4096, 7));

      await ops.encryptFile(f.path);

      expect((await root.list().toList()).length, 1);
      expect(
        await CryptOperations.isEncryptedFile((await root.list().toList()).single.path),
        isTrue,
        reason: 'Preface: There is indeed a ciphertext file lying in the directory',
      );
      expect(await stillEncrypted(root, m), isFalse,
          reason: '"There is cipher text in the directory" ≠ "The directory is encrypted" (return to the core of user feedback)');
    });

    test('After files encrypted in place are decrypted → the directory is not encrypted (user feedback 1)', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final ops = CryptOperations(m);
      final f = File(p.join(root.path, 'note.txt'));
      await f.writeAsBytes(List.filled(3000, 7));
      final enc = await ops.encryptFile(f.path);

      await ops.decryptFile(enc);

      expect(File(p.join(root.path, 'note.txt')).existsSync(), isTrue);
      expect(await stillEncrypted(root, m), isFalse,
          reason: 'Decrypted/unencrypted directories must not be judged as encrypted, otherwise newly copied files will be silently encrypted.');
    });

    test('Mount point root container (the in-place encrypted mount point is built in the parent directory of the encrypted entry) → does not count as encryption', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final ops = CryptOperations(m);
      final sub = Directory(p.join(root.path, 'Secret'))..createSync();
      await File(p.join(sub.path, 'inner.txt')).writeAsBytes(List.filled(3000, 5));

      // There is only one encrypted folder in the container root
      await ops.encryptDirectory(sub.path);
      expect((await root.list().toList()).length, 1);

      expect(await stillEncrypted(root, m), isFalse,
          reason: 'root is the container (the name remains unchanged). Pasting into root should not trigger encryption.');
    });

    test('resolvePhysicalPath is equal to the virtual path before and after encryption → the old criterion cannot distinguish between the two.', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final ops = CryptOperations(m);
      final f = File(p.join(root.path, 'a.bin'));
      await f.writeAsBytes(List.filled(3000, 3));
      final enc = await ops.encryptFile(f.path);

      // Encrypting: The virtual path exists on the disk (the directory name has not changed) → Step 1 returns directly to itself
      expect(await m.resolvePhysicalPath(root.path), root.path);

      await ops.decryptFile(enc);

      // After decryption: It is also itself → "Whether it is the root of the mount point / whether it is parsed back to itself" cannot be distinguished.
      expect(await m.resolvePhysicalPath(root.path), root.path);

      // The only thing that can distinguish the two is "whether the directory name itself is a ciphertext name."
      expect(await stillEncrypted(root, m), isFalse);
    });

    test('After the entire directory is encrypted (the directory name becomes ciphertext) → still encrypted', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final ops = CryptOperations(m);
      final sub = Directory(p.join(root.path, 'Secret'))..createSync();
      await File(p.join(sub.path, 'inner.txt')).writeAsBytes(List.filled(3000, 5));

      await ops.encryptDirectory(sub.path);

      final encDir = Directory((await root.list().toList()).single.path);
      expect(encDir.path, isNot(p.join(root.path, 'Secret')),
          reason: 'The entire directory encryption should also encrypt the directory name.');
      expect(await stillEncrypted(encDir, m), isTrue);
    });

    test('After the entire directory is encrypted, go to the ciphertext directory parsed from the "virtual path" → still encrypted', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final ops = CryptOperations(m);
      final sub = Directory(p.join(root.path, 'Secret'))..createSync();
      await File(p.join(sub.path, 'inner.txt')).writeAsBytes(List.filled(3000, 5));
      await ops.encryptDirectory(sub.path);

      // What you get on the browsing page is the virtual path (the real name on the disk is already the ciphertext name)
      final resolved = await m.resolvePhysicalPath(p.join(root.path, 'Secret'));
      expect(resolved, isNot(p.join(root.path, 'Secret')));
      expect(await stillEncrypted(Directory(resolved), m), isTrue,
          reason: 'Pasting new files into the encrypted folder should still continue to be encrypted');
    });

    test('After the entire directory is decrypted → no longer encrypted', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final ops = CryptOperations(m);
      final sub = Directory(p.join(root.path, 'Secret'))..createSync();
      await File(p.join(sub.path, 'inner.txt')).writeAsBytes(List.filled(3000, 5));
      await ops.encryptDirectory(sub.path);
      final encDir = Directory((await root.list().toList()).single.path);

      await ops.decryptDirectory(encDir.path);

      final plainDir = Directory(p.join(root.path, 'Secret'));
      expect(plainDir.existsSync(), isTrue);
      expect(await stillEncrypted(plainDir, m), isFalse);
    });

    test('Empty shell directory with ciphertext name (content has been cleared) → still considered encrypted', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final encName = m.crypt.encryptDirName('Secret');
      final shell = Directory(p.join(root.path, encName))..createSync();

      expect(encName, isNot('Secret'));
      expect(await stillEncrypted(shell, m), isTrue,
          reason: 'The directory name is still a ciphertext name → cannot be treated as a plaintext directory');
    });

    test('Normal directory with only plaintext files → no encryption', () async {
      final c = cfg();
      final m = mountFor(root, c);
      await File(p.join(root.path, 'readme.txt')).writeAsString('plain text');
      final sub = Directory(p.join(root.path, 'photos'))..createSync();
      await File(p.join(sub.path, 'a.jpg')).writeAsBytes(List.filled(64, 1));

      expect(await stillEncrypted(root, m), isFalse);
      expect(await stillEncrypted(sub, m), isFalse);
    });

    test('Empty directory → no encryption', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final empty = Directory(p.join(root.path, 'empty'))..createSync();

      expect(await stillEncrypted(empty, m), isFalse);
    });

    test('Directory does not exist → do not encrypt', () async {
      final c = cfg();
      final m = mountFor(root, c);

      expect(await stillEncrypted(Directory(p.join(root.path, 'nope')), m), isFalse);
    });

    test('Configuration of directory name not being encrypted (directoryNameEncryption=false) → return content determination', () async {
      // Under this configuration, the directory name on the disk is always plain text, and the name-level signal is invalid: you can only see whether there is cipher text in the directory.
      // Otherwise, users will get unencrypted plaintext files when pasting them into the real/encrypted directory.
      final c = RcloneCryptConfig(
        password: 'master-pw',
        salt: 'master-salt',
        filenameEncryption: FilenameEncryption.standard,
        directoryNameEncryption: false,
        filenameEncoding: FilenameEncoding.base64,
        encryptedSuffix: '.bin',
      );
      final m = mountFor(root, c);
      final ops = CryptOperations(m);

      final plainOnly = Directory(p.join(root.path, 'plainDir'))..createSync();
      await File(p.join(plainOnly.path, 'a.txt')).writeAsString('plain');
      expect(await stillEncrypted(plainOnly, m), isFalse, reason: 'No ciphertext → Unencrypted');

      final secret = File(p.join(root.path, 'only.mp4'));
      await secret.writeAsBytes(List.filled(4096, 7));
      await ops.encryptFile(secret.path);
      expect(await stillEncrypted(root, m), isTrue,
          reason: 'In a configuration where the name is not encrypted, it cannot be distinguished from the name and can only be treated conservatively as an encrypted directory.');
    });
  });
}
