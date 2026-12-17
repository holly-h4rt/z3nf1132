import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:z3nf113/services/crypt/crypt_config.dart';
import 'package:z3nf113/services/crypt/crypt_mount.dart';
import 'package:z3nf113/services/crypt/crypt_operations.dart';
import 'package:z3nf113/services/crypt/vault_import_store.dart';

/// The invalidation cleanup of the safe "encryption in place" import list is back.
///
/// Overriding user feedback: After in-place encryption, if you **decrypt** or **delete the original
/// file** on the browsing page, those entries will still be displayed in the "In-place Encrypted
/// Files" area of the safe.
///
/// Root cause: The records in the import list (SharedPreferences) will not be invalidated as the
/// disk status changes. Fix: Run [VaultImportStore.pruneStale] before loading manifest.
void main() {
  late Directory root;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('vault_import_');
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

  Future<void> markEncrypted(String path, {required bool isDirectory}) async {
    await VaultImportStore.upsert(VaultImportEntry(
      path: path,
      isDirectory: isDirectory,
      encrypted: true,
    ));
    final loaded = await VaultImportStore.load();
    expect(loaded.map((e) => e.path), contains(path), reason: 'Prepend: entry should have been written');
  }

  Future<bool> stillInStore(String path) async {
    final loaded = await VaultImportStore.load();
    return loaded.any((e) => e.path == path);
  }

  test('File still ciphertext → Keep', () async {
    final c = cfg();
    final m = mountFor(root, c);
    final ops = CryptOperations(m);
    final src = File(p.join(root.path, 'a.mp4'));
    await src.writeAsBytes(List.filled(2048, 7));
    final enc = await ops.encryptFile(src.path);

    await markEncrypted(enc, isDirectory: false);

    final kept = await VaultImportStore.pruneStale([m]);
    expect(kept.map((e) => e.path), contains(enc));
    expect(await stillInStore(enc), isTrue);
  });

  test('The file is decrypted in place (the ciphertext path disappears) → Cleaned', () async {
    final c = cfg();
    final m = mountFor(root, c);
    final ops = CryptOperations(m);
    final src = File(p.join(root.path, 'b.mp4'));
    await src.writeAsBytes(List.filled(2048, 9));
    final enc = await ops.encryptFile(src.path);
    await markEncrypted(enc, isDirectory: false);

    // Simulate user decryption on browsing page
    await ops.decryptFile(enc);
    expect(File(enc).existsSync(), isFalse);
    expect(File(p.join(root.path, 'b.mp4')).existsSync(), isTrue);

    final kept = await VaultImportStore.pruneStale([m]);
    expect(kept, isEmpty);
    expect(await stillInStore(enc), isFalse);
  });

  test('The original file is deleted → Clean', () async {
    final c = cfg();
    final m = mountFor(root, c);
    final ops = CryptOperations(m);
    final src = File(p.join(root.path, 'c.mp4'));
    await src.writeAsBytes(List.filled(2048, 5));
    final enc = await ops.encryptFile(src.path);
    await markEncrypted(enc, isDirectory: false);

    // Simulate users to delete ciphertext on the browsing page
    await File(enc).delete();

    final kept = await VaultImportStore.pruneStale([m]);
    expect(kept, isEmpty);
    expect(await stillInStore(enc), isFalse);
  });

  test('Directory still ciphertext → reserved', () async {
    final c = cfg();
    final m = mountFor(root, c);
    final ops = CryptOperations(m);
    final sub = Directory(p.join(root.path, 'MyFolder'))..createSync();
    await File(p.join(sub.path, 'inner.txt')).writeAsBytes(List.filled(3000, 3));
    await ops.encryptDirectory(sub.path);
    expect(Directory(sub.path).existsSync(), isFalse, reason: 'The directory name should have been encrypted');

    final encDir = (await root.list().toList()).single.path;
    await markEncrypted(encDir, isDirectory: true);

    final kept = await VaultImportStore.pruneStale([m]);
    expect(kept.map((e) => e.path), contains(encDir));
  });

  test('Directory is decrypted as a whole → Cleaned', () async {
    final c = cfg();
    final m = mountFor(root, c);
    final ops = CryptOperations(m);
    final sub = Directory(p.join(root.path, 'Secret'))..createSync();
    await File(p.join(sub.path, 'inner.txt')).writeAsBytes(List.filled(3000, 3));
    await ops.encryptDirectory(sub.path);
    final encDir = (await root.list().toList()).single.path;
    await markEncrypted(encDir, isDirectory: true);

    // Simulate the user to decrypt the entire folder on the browsing page
    await ops.decryptDirectory(encDir);
    expect(Directory(p.join(root.path, 'Secret')).existsSync(), isTrue);

    final kept = await VaultImportStore.pruneStale([m]);
    expect(kept, isEmpty);
    expect(await stillInStore(encDir), isFalse);
  });

  test('The path exists but is no longer ciphertext (plaintext with the same name) → Clean', () async {
    final c = cfg();
    final m = mountFor(root, c);
    final plain = File(p.join(root.path, 'plain.txt'));
    await plain.writeAsString('just a plain text file, definitely not rclone');
    await markEncrypted(plain.path, isDirectory: false);

    final kept = await VaultImportStore.pruneStale([m]);
    expect(kept, isEmpty);
  });

  test('The entire storage is invisible (the parent directory does not exist) → reserved conservatively and never cleared by mistake', () async {
    final c = cfg();
    final m = mountFor(root, c);
    final gone = p.join(root.path, 'unmounted_dir', 'x.mp4');
    await markEncrypted(gone, isDirectory: false);

    final kept = await VaultImportStore.pruneStale([m]);
    expect(kept.map((e) => e.path), contains(gone));
    expect(await stillInStore(gone), isTrue);
  });

  test('Directory entries retained when no mount point is available (key cannot be obtained)', () async {
    final plainDir = Directory(p.join(root.path, 'SomeDir'))..createSync();
    await markEncrypted(plainDir.path, isDirectory: true);

    // There are no mount points → Unable to determine whether the directory has been decrypted → No cleanup allowed
    final kept = await VaultImportStore.pruneStale(const []);
    expect(kept.map((e) => e.path), contains(plainDir.path));

    // Mount points with incomplete passwords cannot be used for determination.
    final noPw = CryptMountPoint(
      physicalPath: root.path,
      config: const RcloneCryptConfig(password: ''),
      name: 'r',
    );
    final kept2 = await VaultImportStore.pruneStale([noPw]);
    expect(kept2.map((e) => e.path), contains(plainDir.path));
  });

  group('detectEncrypted ("encrypted" preflight when importing)', () {
    test('A normal folder with a ciphertext file → not counted as encrypted (must not silently skip user encryption requests)', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final ops = CryptOperations(m);
      final container = Directory(p.join(root.path, 'container'))..createSync();
      await File(p.join(container.path, 'plain.txt')).writeAsString('plain');
      final secret = File(p.join(container.path, 'one.mp4'));
      await secret.writeAsBytes(List.filled(4096, 3));
      await ops.encryptFile(secret.path);

      expect(await VaultImportStore.detectEncrypted(container.path, [m]), isFalse,
          reason: 'The directory name is plain text → The directory itself is not encrypted and cannot be skipped when the user selects it for encryption');
      // The ciphertext file in the container itself is still a ciphertext entity (skipped by skipEncrypted when encrypting the directory)
      final cipherPath = (await container.list().toList())
          .map((e) => e.path)
          .firstWhere((e) => !e.endsWith('plain.txt'));
      expect(await VaultImportStore.detectEncrypted(cipherPath, [m]), isTrue);
    });

    test('The directory name is the encrypted directory with the ciphertext name → it is considered encrypted', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final ops = CryptOperations(m);
      final sub = Directory(p.join(root.path, 'Secret'))..createSync();
      await File(p.join(sub.path, 'inner.txt')).writeAsBytes(List.filled(3000, 5));
      await ops.encryptDirectory(sub.path);
      final encDir = (await root.list().toList()).single.path;

      expect(await VaultImportStore.detectEncrypted(encDir, [m]), isTrue);
    });

    test('Encrypted text file / ordinary file → distinguished by magic header', () async {
      final c = cfg();
      final m = mountFor(root, c);
      final ops = CryptOperations(m);
      final f = File(p.join(root.path, 'a.mp4'));
      await f.writeAsBytes(List.filled(2048, 7));
      final enc = await ops.encryptFile(f.path);

      expect(await VaultImportStore.detectEncrypted(enc, [m]), isTrue);
      final plain = File(p.join(root.path, 'b.mp4'));
      await plain.writeAsBytes(List.filled(2048, 1));
      expect(await VaultImportStore.detectEncrypted(plain.path, [m]), isFalse);
    });
  });
}
