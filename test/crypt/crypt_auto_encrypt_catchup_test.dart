/// The "automatic encryption of new files" service returns.
///
/// Pin two invariants:
/// 1. Catch-up encryption: plaintext files mixed into the container directory are encrypted in place
/// (Renamed to ciphertext name under standard configuration), the content can be decrypted back to its original state using the same mount;
/// 2. Existing ciphertext will never be re-encrypted (byte-level assertion).
/// It also covers the pure logic of file name filtering for real-time branches.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:z3nf113/services/crypt/crypt.dart';
import 'package:z3nf113/services/crypt/vault_crypt_service.dart';
import 'package:z3nf113/services/crypt_auto_encrypt_service.dart';

const _fakeJpegMagic = [0xFF, 0xD8, 0xFF, 0xE0];

List<int> _fakePhoto(int seed, int len) {
  final bytes = List<int>.of(_fakeJpegMagic);
  for (var i = 0; i < len; i++) {
    bytes.add((seed + i) & 0xFF);
  }
  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late Directory container;
  late CryptMountPoint mount;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('z3nf113_autoenc_test');
    // Container directory names avoid base32/base64 heuristic (non-16-byte multiples, including underscores)
    container = Directory('${tmp.path}/plain_camera');
    await container.create();

    mount = CryptMountPoint(
      physicalPath: tmp.path,
      config: const RcloneCryptConfig(
        password: 'test-password',
        salt: 'test-salt',
      ),
      name: 'plain_camera_parent',
      isSandboxMode: false,
    );

    // legacy master password + container registry (runCatchUp parses the configuration and directory from these two places)
    SharedPreferences.setMockInitialValues({
      VaultCryptService.kMasterPasswordKey: 'test-password',
      VaultCryptService.kMasterSaltKey: 'test-salt',
      VaultCryptService.kFilenameEncodingKey: 'base32',
      VaultCryptService.kEncryptedSuffixKey: '.bin',
      'crypt_inplace_container_dirs':
          jsonEncode([container.path.replaceAll('\\', '/')]),
    });
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('Back-up encryption: The plaintext files in the container are encrypted and the contents are consistent after being decrypted.', () async {
    final original = _fakePhoto(7, 5000);
    final plainFile = File('${container.path}/IMG_001.jpg');
    await plainFile.writeAsBytes(original, flush: true);

    await CryptAutoEncryptService.instance.runCatchUp();

    // The original plaintext path no longer exists (renamed to ciphertext name under standard configuration)
    expect(await plainFile.exists(), isFalse,
        reason: 'Plaintext files should be encrypted and renamed to ciphertext names');
    final entries = await container.list().toList();
    final files = entries.whereType<File>().toList();
    expect(files, isNotEmpty);
    for (final f in files) {
      expect(await CryptOperations.isEncryptedFile(f.path), isTrue,
          reason: '${f.path} should be ciphertext');
    }

    // Verify that the contents are consistent
    final ops = CryptOperations(mount);
    final decryptedPath = await ops.decryptFile(files.first.path);
    final decrypted = await File(decryptedPath).readAsBytes();
    expect(decrypted, original);
  });

  test('Existing ciphertext will not be re-encrypted (byte-level assertion)', () async {
    final ops = CryptOperations(mount);
    final original = _fakePhoto(11, 3000);
    final seedPlain = File('${container.path}/IMG_000.jpg');
    await seedPlain.writeAsBytes(original, flush: true);
    final encryptedPath = await ops.encryptFile(seedPlain.path);
    final encryptedBytes = await File(encryptedPath).readAsBytes();

    // Add a plain text photo to the analog camera
    final newPlain = File('${container.path}/IMG_002.jpg');
    await newPlain.writeAsBytes(_fakePhoto(23, 4000), flush: true);

    await CryptAutoEncryptService.instance.runCatchUp();

    expect(await File(encryptedPath).exists(), isTrue,
        reason: 'The existing ciphertext name remains unchanged');
    expect(await File(encryptedPath).readAsBytes(), encryptedBytes,
        reason: 'The byte level of the existing ciphertext remains unchanged (no secondary encryption is allowed)');
    expect(await newPlain.exists(), isFalse, reason: 'The new plaintext has been encrypted and renamed');
  });

  test('Unregistered/non-existing container directories do not throw exceptions (idempotent idling)', () async {
    SharedPreferences.setMockInitialValues({
      VaultCryptService.kMasterPasswordKey: 'test-password',
      VaultCryptService.kMasterSaltKey: 'test-salt',
      'crypt_inplace_container_dirs': jsonEncode(
          ['${tmp.path.replaceAll('\\', '/')}/not_exist_dir']),
    });
    await CryptAutoEncryptService.instance.runCatchUp();
  });

  group('Filename filtering (live branch)', () {
    test('Hidden files and temporary/intermediate files are skipped', () {
      expect(CryptAutoEncryptService.shouldConsiderForEncryption('IMG_1.jpg'),
          isTrue);
      expect(CryptAutoEncryptService.shouldConsiderForEncryption('.nomedia'),
          isFalse);
      expect(
          CryptAutoEncryptService.shouldConsiderForEncryption(
              'a.jpg.zencrypt_tmp'),
          isFalse);
      expect(CryptAutoEncryptService.shouldConsiderForEncryption('a.bin.zw'),
          isFalse);
      expect(CryptAutoEncryptService.shouldConsiderForEncryption('dl.part'),
          isFalse);
      expect(CryptAutoEncryptService.shouldConsiderForEncryption('dl.crdownload'),
          isFalse);
    });
  });

  group('Derivation of plaintext sibling directory with the same name (pending monitoring registration)', () {
    test('Directory name encryption configuration: ciphertext container → plaintext path with the same name', () {
      expect(
        CryptAutoEncryptService.shadowPlainDirFor(
            '/storage/emulated/0/DCIM/Cx8sNf2Qz', 'Camera'),
        '/storage/emulated/0/DCIM/Camera',
      );
    });

    test('The directory name is not encrypted (plain text name == container name) → null, no need to monitor the shadow directory', () {
      expect(
        CryptAutoEncryptService.shadowPlainDirFor(
            '/storage/emulated/0/DCIM/Camera', 'Camera'),
        isNull,
      );
    });

    test('plaintext name empty → null', () {
      expect(
        CryptAutoEncryptService.shadowPlainDirFor(
            '/storage/emulated/0/DCIM/Cx8sNf2Qz', ''),
        isNull,
      );
    });
  });
}
