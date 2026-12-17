/// The local encrypted file "open" link returns.
///
/// Corresponding to two user demands:
/// 1. Click on the **In-Place Encrypted** files (except audio, video/pictures) on the browsing page to be able to open normally——
/// Previously, apk and the like could not be opened: `openFile`'s APK installation / open the branch externally and directly use crypt
/// Use the **virtual plaintext path** given by the view (the ciphertext name on the disk, the path does not exist) to install;
/// 2. The temporarily decrypted plaintext copy must be **automatically cleaned** after the operation is completed (it cannot be deleted immediately -
/// The system installer/external application has not finished reading it; it cannot be kept - lying in the cache in plain text is equivalent to encrypting it in vain).
///
/// Implementation method: real temporary directory + real rclone crypt run `FileManagerProvider`,
/// only replace the "temporary directory root" and "cleanup delay" with the injection point.
///
/// Key invariants (don’t break this link when changing it):
/// * Encrypted files that are not audio/video/pictures must be converted into real files on the disk, and the file names must be
/// **Decrypted real name** (the extension determines whether the system/built-in viewer can recognize the type);
/// * Audio, video/pictures **must not** be implemented (they have dedicated streaming decryption links, but will be lost when converted into entities)
/// Ability to broadcast while solving);
/// * Temporary files that are logged out must **delay automatic cleaning**;
/// * The waiting period during landing must be **observable** (ordinary files must not trigger prompts; encrypted files must report progress;
/// Failure must be perceived by the caller, thus aborting the "hand over to the installer" step).
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:z3nf113/providers/file_manager_provider.dart';
import 'package:z3nf113/services/crypt/crypt.dart';
import 'package:z3nf113/services/preferences_service.dart';

void main() {
  late Directory root;
  late Directory docsDir;
  late FileManagerProvider provider;

  final cfg = RcloneCryptConfig(
    password: 'test-pw',
    salt: 'test-salt',
    filenameEncryption: FilenameEncryption.standard,
    directoryNameEncryption: true,
    filenameEncoding: FilenameEncoding.base32,
    encryptedSuffix: '.bin',
  );
  final crypt = RcloneCrypt(config: cfg);

  List<int> payload(int size) =>
      List<int>.generate(size, (i) => (i * 31 + 7) & 0xff);

  /// Encrypt the plaintext and write it into a ciphertext file on disk (simulating "this file has
  /// been encrypted in place").
  Future<void> putCipher(String plainName, List<int> plain) async {
    final f = File(p.join(docsDir.path, crypt.encryptFileName(plainName)));
    final cf = await CryptFile.open(f.path, crypt, mode: CryptFileMode.write);
    await cf.write(0, plain);
    await cf.close();
  }

  setUp(() async {
    // Safe master password: use legacy single set of credentials (getMasterConfig will fall back to it when the archive is empty)
    SharedPreferences.setMockInitialValues({
      VaultCryptService.kMasterPasswordKey: 'test-pw',
      VaultCryptService.kMasterSaltKey: 'test-salt',
      VaultCryptService.kFilenameEncodingKey: 'base32',
      VaultCryptService.kEncryptedSuffixKey: '.bin',
    });
    FlutterSecureStorage.setMockInitialValues({});
    await PreferencesService.init();

    root = await Directory.systemTemp.createTemp('z3nf113_localcrypt_');
    docsDir = Directory(p.join(root.path, 'Docs'))..createSync(recursive: true);

    FileManagerProvider.cryptTempRootOverride = p.join(root.path, 'crypt_tmp');
    FileManagerProvider.cryptTempCleanupDelayOverride = null;

    // Persist a mount point that overrides Docs. The password is deliberately left blank - the online persistence mount point is
    // If the password is not written to the disk, it will be completed by the master password. By the way, this completion link is also suppressed here.
    await CryptMountService.saveMountPoints([
      CryptMountPoint(
        physicalPath: docsDir.path,
        config: RcloneCryptConfig(
          password: '',
          salt: 'test-salt',
          filenameEncryption: FilenameEncryption.standard,
          directoryNameEncryption: true,
          filenameEncoding: FilenameEncoding.base32,
          encryptedSuffix: '.bin',
        ),
        name: 'Docs',
      ),
    ]);

    provider = FileManagerProvider();
  });

  tearDown(() async {
    FileManagerProvider.cryptTempRootOverride = null;
    FileManagerProvider.cryptTempCleanupDelayOverride = null;
    VaultCryptService.sandboxDocsDirOverride = null;
    try {
      await CryptStreamServer.instance.close();
    } catch (_) {}
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {}
  });

  group('Implementing local encrypted files (a necessary step before handing openFile to the system installer/external application)', () {
    test('In-place encrypted apk: implemented as a real file, with the file name having the correct extension and the content in clear text', () async {
      final plain = payload(4096);
      await putCipher('app.apk', plain);

      final virtualPath = p.join(docsDir.path, 'app.apk');
      expect(File(virtualPath).existsSync(), isFalse,
          reason: 'The crypt view gives a virtual plaintext path, which does not exist on the disk - this is the starting point of the bug');

      final landed =
          await provider.materializeLocalCryptFileForTest(virtualPath);

      expect(landed, isNot(virtualPath),
          reason: 'It must be replaced with a real landing path on the disk, otherwise the installer/external application cannot read it.');
      expect(p.basename(landed).endsWith('app.apk'), isTrue,
          reason: 'The name of the landing file must retain the decrypted extension, otherwise the type cannot be determined (the apk cannot be installed)');
      expect(File(landed).existsSync(), isTrue);
      expect(await File(landed).readAsBytes(), plain);
    });

    test('In-situ encrypted audio and video/pictures: do not land, return to the streaming decryption link as they are', () async {
      await putCipher('movie.mp4', payload(2048));
      await putCipher('song.mp3', payload(1024));
      await putCipher('photo.jpg', payload(512));

      for (final name in ['movie.mp4', 'song.mp3', 'photo.jpg']) {
        final virtualPath = p.join(docsDir.path, name);
        final landed =
            await provider.materializeLocalCryptFileForTest(virtualPath);
        expect(landed, virtualPath,
            reason: '$name The original path should be kept for streaming decryption. If converted to an entity, the ability to decrypt and broadcast simultaneously will be lost.');
      }
    });

    test('Unencrypted ordinary files: returned as they are without any redundant processing', () async {
      final f = File(p.join(docsDir.path, 'plain.txt'))
        ..writeAsStringSync('hello');
      expect(
        await provider.materializeLocalCryptFileForTest(f.path),
        f.path,
      );
    });

    test('Temporary clear text copy after landing: automatic cleaning at the point', () async {
      FileManagerProvider.cryptTempCleanupDelayOverride =
          const Duration(milliseconds: 30);
      await putCipher('data.zip', payload(2048));

      final landed = await provider.materializeLocalCryptFileForTest(
        p.join(docsDir.path, 'data.zip'),
      );
      expect(File(landed).existsSync(), isTrue,
          reason: 'Must still be there when first landed (external application/viewer is about to read it)');

      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(File(landed).existsSync(), isFalse,
          reason: 'The plaintext copy must be automatically deleted when it expires, and the plaintext cannot be left in the cache for a long time.');
    });
  });

  group('Sandbox encryption (safe box) entries also follow this landing link', () {
    test('Sandbox encrypted files: implemented into real files (prerequisite for safe click preview)', () async {
      VaultCryptService.sandboxDocsDirOverride = root.path;
      final sandbox = await VaultCryptService.instance.ensureSandboxMount();

      // Write a ciphertext entry using your own crypt on the sandbox mount point
      final encName = sandbox.crypt.encryptFileName('report.pdf');
      final f = File(p.join(sandbox.physicalPath, encName));
      final cf = await CryptFile.open(f.path, sandbox.crypt,
          mode: CryptFileMode.write);
      await cf.write(0, payload(3000));
      await cf.close();

      // What the safe list gives to the unified link is "sandbox root + decrypted plain text name"
      final virtualPath = p.join(sandbox.physicalPath, 'report.pdf');
      final landed =
          await provider.materializeLocalCryptFileForTest(virtualPath);

      expect(landed, isNot(virtualPath));
      expect(p.basename(landed).endsWith('report.pdf'), isTrue,
          reason: 'If the temporary file name follows the ciphertext name, the extension will be lost → MIME cannot be determined → Failed to open');
      expect(File(landed).existsSync(), isTrue);
      expect(await File(landed).readAsBytes(), payload(3000));
    });
  });

  /// The silent decryption period between "click → pop up the installer" is the source of the
  /// user's mistaken belief that "no click" occurred. This group nails the three contracts of
  /// "waiting must be observable".
  group('The wait before opening must be observable (progress callback)', () {
    test('Ordinary document: neither notifying "may have to wait" nor reporting progress', () async {
      final f = File(p.join(docsDir.path, 'plain.txt'))
        ..writeAsStringSync('hello');

      var slow = 0;
      var ticks = 0;
      final landed = await provider.materializeLocalCryptFileForTest(
        f.path,
        onSlowPath: () => slow++,
        onProgress: (_, _) => ticks++,
      );

      expect(landed, f.path);
      expect(slow, 0,
          reason: 'Ordinary files already on the disk will be returned instantly, and any prompt will be disturbing (it will also flash a bit)');
      expect(ticks, 0);
    });

    test('Encrypted files: Notify once "may have to wait", the progress increases monotonically and ends at 100%', () async {
      final plain = payload(700 * 1024); // > 2 256KB chunks, multiple callbacks visible
      await putCipher('big.apk', plain);

      var slow = 0;
      final ticks = <double>[];
      final landed = await provider.materializeLocalCryptFileForTest(
        p.join(docsDir.path, 'big.apk'),
        onSlowPath: () => slow++,
        onProgress: (bytes, total) {
          expect(total, plain.length);
          ticks.add(total > 0 ? bytes / total : 0.0);
        },
      );

      expect(slow, 1, reason: 'It must be notified only once, and the caller will issue a "delayed appearance" prompt accordingly.');
      expect(ticks.length, greaterThan(1),
          reason: 'Large files must be able to report intermediate progress, otherwise the user will only see a motionless circle.');
      for (var i = 1; i < ticks.length; i++) {
        expect(ticks[i], greaterThanOrEqualTo(ticks[i - 1]),
            reason: 'Progress cannot be rolled back');
      }
      expect(ticks.last, 1.0,
          reason: 'It must be completed to 100%, otherwise the progress bar stops halfway, which is more disturbing than not showing at all.');
      expect(await File(landed).readAsBytes(), plain);
    });

    test('Decryption failed: callback onDecryptFailed, the caller aborts "hand over to the installer" accordingly', () async {
      await putCipher('broken.apk', payload(2048));

      // Point the root of the temporary directory to a **file**: creating the directory will inevitably fail → simulated decryption and disk writing failure
      final blocked = File(p.join(root.path, 'blocked'))
        ..writeAsStringSync('x');
      FileManagerProvider.cryptTempRootOverride = blocked.path;

      Object? failure;
      final virtualPath = p.join(docsDir.path, 'broken.apk');
      final landed = await provider.materializeLocalCryptFileForTest(
        virtualPath,
        onDecryptFailed: (e) => failure = e,
      );

      expect(failure, isNotNull,
          reason: 'Decryption failure must be perceived by the caller, otherwise the user will see "no response after clicking" or'
              '"Failed to parse the installation package" - both will be misjudged as other reasons');
      expect(landed, virtualPath,
          reason: 'Returns the original virtual path on failure; the caller MUST abort accordingly and cannot throw it to the installer');
    });
  });
}
