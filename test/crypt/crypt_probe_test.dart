/// Detection logistic regression test of "whether the directory should be treated as an encrypted
/// directory"
///
/// Historical bug (visible to users): When in-place encryption occurs under the storage root
/// directory (`/storage/emulated/0`), `encryptInPlace` / `_resolveCryptMountForPath` will persist
/// the root directory into a crypt mount point. The `containsPath` of the root mount point will hit
/// all paths on the entire disk → the entire storage is treated as an encrypted directory (all
/// folders on the browsing page are locked, and the content is blank after entering), so the
/// browsing layer/decryption layer explicitly ignores it. But after ignoring it, the ciphertext in
/// the root directory can only be displayed as the ciphertext name (user feedback: "After importing
/// in-place encryption, what you see on the browsing page is still the encrypted file").
///
/// Repair idea: The root mount point continues to be disabled and changed to **on-demand detection** ——
/// The directory is only temporarily mounted if the rclone crypt ciphertext does exist in the directory.
/// This document covers the key points of this detection logic:
/// 1. `mayBeCipherName`: Name-level pre-screening of zero I/O, which must ignore ciphertext names and filter out common names;
/// 2. `isEncryptedFile`: File header RCLONE magic second confirmation;
/// 3. `dirContainsCiphertext`: Directory-level detection (including the counterexample of "normal directories must return false");
/// 4. `CryptMountService.isStorageRootPath`: Root path determination must cover aliases such as /sdcard.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/services/crypt/crypt_config.dart';
import 'package:z3nf113/services/crypt/crypt_mount.dart';
import 'package:z3nf113/services/crypt/crypt_mount_service.dart';
import 'package:z3nf113/services/crypt/crypt_operations.dart';
import 'package:z3nf113/services/crypt/rclone_crypt.dart';

/// Construct a mount point pointing to [dir] (memory only, not disk) for use by CryptOperations.
CryptMountPoint mountFor(String dir, RcloneCryptConfig config) =>
    CryptMountPoint(physicalPath: dir, config: config);

const _probeConfig = RcloneCryptConfig(
  password: 'test-password',
  salt: 'test-salt',
  filenameEncoding: FilenameEncoding.base64,
  encryptedSuffix: '.bin',
);

void main() {
  group('CryptOperations.mayBeCipherName (name-level pre-screening)', () {
    const base64Cfg = RcloneCryptConfig(
      password: 'pw',
      filenameEncoding: FilenameEncoding.base64,
      encryptedSuffix: '.bin',
    );
    const base32Cfg = RcloneCryptConfig(
      password: 'pw',
      filenameEncoding: FilenameEncoding.base32,
      encryptedSuffix: '.bin',
    );

    test('The real ciphertext name (base64 +.bin) should be recognized', () {
      // The real file name in the user's measured screenshot: 22 characters = 16 bytes plain text (PKCS7 padded)
      // base64 (no padding) length. Longer names are covered by the "Real Encryptor Round Trip" use case below.
      for (final name in const [
        '2RtBBUF27I3AgLFkQvhQHg.bin',
        'AGOXYI_qStS2qsRKEEBDXQ.bin',
      ]) {
        expect(
          CryptOperations.mayBeCipherName(name, base64Cfg),
          isTrue,
          reason: '$name should be recognized as the ciphertext name',
        );
      }
    });

    test('Ordinary file names/directory names must be filtered out (otherwise the entire directory will be misjudged as an encrypted directory)', () {
      // These are common entries that actually exist in the storage root directory - once misjudged,
      // The entire storage will be rolled into encrypted view (historical accident: all folders are locked and blank after entry).
      for (final name in const [
        'DCIM',
        'Download',
        'Android',
        'Pictures',
        'Music',
        'Documents',
        'Z3nF113',
        'IMG_20260101.jpg',
        'video.mp4',
        'com.tencent.mm',
        'rclone.conf',
      ]) {
        expect(
          CryptOperations.mayBeCipherName(name, base64Cfg),
          isFalse,
          reason: 'Ordinary names $name should not be treated as ciphertext (base64)',
        );
        expect(
          CryptOperations.mayBeCipherName(name, base32Cfg),
          isFalse,
          reason: 'Ordinary names $name should not be treated as ciphertext (base32)',
        );
      }
    });

    test('Temporary residual files during encryption and decryption should not be regarded as ciphertext', () {
      expect(
        CryptOperations.mayBeCipherName(
          '2RtBBUF27I3AgLFkQvhQHg.bin.zencrypt_tmp',
          base64Cfg,
        ),
        isFalse,
      );
    });

    test('Round trip through real cipher: ciphertext name hit, plaintext name miss', () {
      for (final enc in FilenameEncoding.values) {
        final config = RcloneCryptConfig(
          password: 'test-password',
          salt: 'test-salt',
          filenameEncoding: enc,
          encryptedSuffix: '.bin',
        );
        final crypt = RcloneCrypt(config: config);
        const plain = 'my photo.jpg';
        final encrypted = crypt.encryptFileName(plain);

        expect(
          CryptOperations.mayBeCipherName(encrypted, config),
          isTrue,
          reason: '$enc: The real ciphertext name should be recognized ($encrypted)',
        );
        expect(
          CryptOperations.mayBeCipherName(plain, config),
          isFalse,
          reason: '$enc: The clear text name should not be recognized',
        );
      }
    });
  });

  group('CryptOperations.isEncryptedFile (magic second confirmation)', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('z3nf113_probe_'));
    tearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('Real encrypted files should be identified', () async {
      final src = File(p.join(tmp.path, 'plain.txt'));
      await src.writeAsString('hello z3nf113');
      final encryptedPath =
          await CryptOperations(mountFor(tmp.path, _probeConfig))
              .encryptFile(src.path);

      expect(await CryptOperations.isEncryptedFile(encryptedPath), isTrue);
    });

    test('Normal files, short files, and non-existent files should not be recognized', () async {
      final plain = File(p.join(tmp.path, 'plain.txt'));
      await plain.writeAsString('hello z3nf113');
      expect(await CryptOperations.isEncryptedFile(plain.path), isFalse);

      final tiny = File(p.join(tmp.path, 'tiny.bin'));
      await tiny.writeAsBytes(const [1, 2, 3]);
      expect(await CryptOperations.isEncryptedFile(tiny.path), isFalse);

      expect(
        await CryptOperations.isEncryptedFile(p.join(tmp.path, 'nope.bin')),
        isFalse,
      );
    });
  });

  group('CryptOperations.dirContainsCiphertext (directory level detection)', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('z3nf113_dirprobe_'));
    tearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    test('Returns true for directories containing ciphertext (simulating "encryption in place in the storage root directory")', () async {
      final src = File(p.join(dir.path, 'photo.jpg'));
      await src.writeAsString('fake-image-bytes');
      await CryptOperations(mountFor(dir.path, _probeConfig))
          .encryptFile(src.path);

      expect(
        await CryptOperations.dirContainsCiphertext(
          dir.path,
          config: _probeConfig,
        ),
        isTrue,
      );
    });

    test('Directories containing only normal content must return false (key counterexample)', () async {
      await File(p.join(dir.path, 'photo.jpg')).writeAsString('x');
      await File(p.join(dir.path, 'video.mp4')).writeAsString('x');
      await Directory(p.join(dir.path, 'DCIM')).create();
      await Directory(p.join(dir.path, 'Download')).create();
      // The name is "like" ciphertext (the length is an exact multiple of 16) but the content does not have the RCLONE magic:
      // It must be blocked by magic secondary confirmation, otherwise the entire directory will be misjudged as an encrypted directory.
      await File(p.join(dir.path, 'AGOXYI_qStS2qsRKEEBDXQ.bin'))
          .writeAsString('not-encrypted-at-all');

      expect(
        await CryptOperations.dirContainsCiphertext(
          dir.path,
          config: _probeConfig,
        ),
        isFalse,
      );
    });

    test('Returns false for non-existing directories', () async {
      expect(
        await CryptOperations.dirContainsCiphertext(
          p.join(dir.path, 'nope'),
          config: _probeConfig,
        ),
        isFalse,
      );
    });
  });

  group('CryptMountService.isStorageRootPath (root path determination)', () {
    test('All root-level paths are hit (including aliases such as /sdcard)', () {
      for (final path in const [
        '/storage/emulated/0',
        '/storage/emulated',
        '/storage',
        '/sdcard',
        '/',
        '/storage/emulated/0/', // The trailing slash should be normalized by normalize
      ]) {
        expect(
          CryptMountService.isStorageRootPath(path),
          isTrue,
          reason: '$path should be determined as the root path',
        );
      }
    });

    test('Ordinary directories should not be mistaken for root paths', () {
      for (final path in const [
        '/storage/emulated/0/DCIM',
        '/storage/emulated/0/Download',
        '/storage/emulated/0/Z3nF113',
        '/storage/1234-5678/photos',
      ]) {
        expect(
          CryptMountService.isStorageRootPath(path),
          isFalse,
          reason: '$path should not be determined as the root path',
        );
      }
    });
  });
}
