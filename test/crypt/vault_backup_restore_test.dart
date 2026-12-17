import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:z3nf113/services/archive_service.dart';
import 'package:z3nf113/services/backup_secrets_codec.dart';
import 'package:z3nf113/services/crypt/crypt_mount.dart';
import 'package:z3nf113/services/crypt/crypt_mount_service.dart';
import 'package:z3nf113/services/crypt/crypt_operations.dart';
import 'package:z3nf113/services/crypt/vault_crypt_service.dart';

/// The return of the safe "Portable Backup → Restore".
///
/// Override user feedback: After the backup is successful, delete the files in the sandbox
/// encryption list, and then import and restore from the backup - it prompts "Restore Successful"
/// and the number of entries is correct, but **the restored files cannot be seen in the sandbox
/// encryption list**.
///
/// Root cause: `saveMountPoints(const [])` in [VaultCryptService.importBackup] (the semantic is
/// "the master password may have changed with the backup → all old mount points are invalid") will
/// clear the **sandbox mount point** and the in-place encrypted mount point** together** (both are
/// stored in the same table), and the sentence in its comment "the sandbox mount point is rebuilt
/// on demand by ensureSandboxMount" is actually **no one calls**: the safe list
/// `vault_explorer_screen._loadCryptSandboxRecords` is read directly
/// `CryptMountService.loadMountPoints()` Look for the `isSandboxMode` mount point. If you can't
/// find it, just `return const []`. The ciphertext has actually been written back to the disk, but
/// it cannot be listed in the list.
///
/// The **invariant** after recovery is nailed here (more stable than the assertion UI): the sandbox
/// mount point must exist in the mount point registration table, and the key it obtains can decrypt
/// the ciphertext in the backup (the decoded file name == the original file name).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const backupPass = 'backup-pass';

  late Directory tmp; // instead of getApplicationDocumentsDirectory()
  late String sandboxDir; // tmp/vault_crypt

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      VaultCryptService.kMasterPasswordKey: 'master-pw',
      VaultCryptService.kMasterSaltKey: 'master-salt',
    });
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('vault_backup_');
    VaultCryptService.sandboxDocsDirOverride = tmp.path;
    sandboxDir = await VaultCryptService.instance.getSandboxDir();
  });

  tearDown(() async {
    VaultCryptService.sandboxDocsDirOverride = null;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  /// How to read the simulated safe list: **Look directly at the registration form** without going
  /// through `ensureSandboxMount()`. (`listSandboxFiles()` will easily create the mount point and
  /// cover up this bug.)
  Future<CryptMountPoint?> sandboxMountFromRegistry() async {
    final mounts = await CryptMountService.loadMountPoints();
    for (final m in mounts) {
      if (m.isSandboxMode) return m;
    }
    return null;
  }

  Future<List<File>> sandboxCipherFiles() async {
    if (!await Directory(sandboxDir).exists()) return const <File>[];
    return Directory(sandboxDir)
        .listSync()
        .whereType<File>()
        .where((f) => p.basename(f.path) != '.nomedia')
        .toList();
  }

  test('Backup → Delete files → Restore: The sandbox mount point must be rebuilt, and the list can extract the restored files.', () async {
    // 1) Create a sandbox ciphertext (equivalent to the user "importing files to the safe")
    final src = File(p.join(tmp.path, 'secret.mp4'));
    await src.writeAsBytes(List.filled(4096, 7));
    await VaultCryptService.instance.encryptToSandbox(sourcePath: src.path);
    expect(await src.exists(), isFalse, reason: 'Sandbox encryption should remove the original file');

    final before = await sandboxCipherFiles();
    expect(before, hasLength(1), reason: 'There should be 1 ciphertext in the sandbox');
    expect(await sandboxMountFromRegistry(), isNotNull,
        reason: 'Preface: After encryption, there should be a sandbox mount point in the registration table');

    // 2) Export backup
    final zip = await VaultCryptService.instance.exportBackup(
      p.join(tmp.path, 'backup'),
      passphrase: backupPass,
    );
    expect(File(zip).existsSync(), isTrue, reason: 'The backup package should be downloaded to disk');

    // 3) The user deletes the files in the sandbox encryption list
    for (final f in before) {
      await f.delete();
    }
    expect(await sandboxCipherFiles(), isEmpty);

    // 4) Import and restore from backup
    final imported = await VaultCryptService.instance.importBackup(
      zip,
      askPassphrase: (_) async => backupPass,
    );
    expect(imported, 1, reason: 'Number of entries prompted to the user');
    expect(await sandboxCipherFiles(), hasLength(1),
        reason: 'The ciphertext should have been written back to the sandbox directory');

    // 5) Key invariant: The sandbox mount point must reappear in the registry.
    // Without it, the safe list `_loadCryptSandboxRecords` will directly return empty——
    // It is exactly what the user sees as "Prompt successful but no files in the list".
    final sandbox = await sandboxMountFromRegistry();
    expect(sandbox, isNotNull,
        reason: 'There is no sandbox mount point after recovery → the safe list must be empty');
    expect(sandbox!.physicalPath, sandboxDir);
    expect(sandbox.isSandboxMode, isTrue);
    expect(sandbox.config.password, isNotEmpty,
        reason: 'The mount point must bring the (newly restored) master password, otherwise the ciphertext in the backup cannot be decrypted.');

    // 6) The list can actually list the recovered files (equivalent to the _loadCryptSandboxRecords call)
    final entries =
        await CryptDirectoryLister(sandbox).listDirectory(sandbox.physicalPath);
    expect(entries.map((e) => e.name), contains('secret.mp4'),
        reason: 'After recovery, the original file name must be decrypted, not the ciphertext name/empty list');
  });

  test('Empty sandboxes can also be exported/imported without reporting errors or leaving bad states.', () async {
    final zip = await VaultCryptService.instance.exportBackup(
      p.join(tmp.path, 'backup'),
      passphrase: backupPass,
    );
    expect(
      await VaultCryptService.instance.importBackup(
        zip,
        askPassphrase: (_) async => backupPass,
      ),
      0,
    );
    expect(await sandboxCipherFiles(), isEmpty);
  });

  test('Malicious backup entries cannot be written out of the sandbox (Zip Slip)', () async {
    // Put a legal secret first and confirm that the rejected import does not empty the existing safe first.
    final src = File(p.join(tmp.path, 'keep.txt'));
    await src.writeAsString('keep');
    await VaultCryptService.instance.encryptToSandbox(sourcePath: src.path);
    expect(await sandboxCipherFiles(), hasLength(1));

    final evil = Archive()
      ..addFile(ArchiveFile('sandbox/../escaped.txt', 4, utf8.encode('evil')));
    final zipPath = p.join(tmp.path, 'evil.zip');
    await File(zipPath).writeAsBytes(ZipEncoder().encode(evil)!);

    await expectLater(
      VaultCryptService.instance.importBackup(zipPath),
      throwsA(isA<ArchiveUnsafeEntryException>()),
    );

    expect(File(p.join(tmp.path, 'escaped.txt')).existsSync(), isFalse,
        reason: '../ entries cannot be written outside the sandbox');
    expect(await sandboxCipherFiles(), hasLength(1),
        reason: 'Entry verification occurs before clearing the sandbox, and existing ciphertext must be retained');
  });

  test('After recovery, change the master password to the one in the backup (the new password is used to rebuild the mount point)', () async {
    // Use A password when backing up
    final src = File(p.join(tmp.path, 'a.txt'));
    await src.writeAsString('vault content');
    await VaultCryptService.instance.encryptToSandbox(sourcePath: src.path);
    final zip = await VaultCryptService.instance.exportBackup(
      p.join(tmp.path, 'backupA'),
      passphrase: backupPass,
    );

    // The user changed the current master password to B (simulating a machine change/misleading into the old backup after changing the password)
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(VaultCryptService.kMasterPasswordKey, 'other-pw');

    await VaultCryptService.instance.importBackup(
      zip,
      askPassphrase: (_) async => backupPass,
    );

    final sandbox = await sandboxMountFromRegistry();
    expect(sandbox, isNotNull);
    expect(sandbox!.config.password, 'master-pw',
        reason: 'The master password in the backup must be used to rebuild, otherwise the recovered ciphertext will never be decrypted.');
    final entries =
        await CryptDirectoryLister(sandbox).listDirectory(sandbox.physicalPath);
    expect(entries.map((e) => e.name), contains('a.txt'));
  });

  test('The exported configuration block is encrypted, and the plaintext master password/salt does not appear in the package.', () async {
    final zip = await VaultCryptService.instance.exportBackup(
      p.join(tmp.path, 'backup'),
      passphrase: backupPass,
    );
    final archive = ZipDecoder().decodeBytes(await File(zip).readAsBytes());
    final cfg = archive.firstWhere((f) => f.name == 'crypt_config.json');
    final raw = utf8.decode(cfg.content as List<int>);

    expect(raw, isNot(contains('master-pw')), reason: 'The master password cannot appear in plain text');
    expect(raw, isNot(contains('master-salt')), reason: 'No salt can appear in plain text');

    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    expect(decoded['scheme'], BackupSecretsCodec.scheme);
    final config = await BackupSecretsCodec.decrypt(decoded, backupPass);
    expect(config['password'], 'master-pw',
        reason: 'Using the backup password should be able to unlock the real master password');
  });

  test('Incorrect password will be retried; canceling the import does not change the existing sandbox', () async {
    final src = File(p.join(tmp.path, 'keep.txt'));
    await src.writeAsString('keep');
    await VaultCryptService.instance.encryptToSandbox(sourcePath: src.path);
    expect(await sandboxCipherFiles(), hasLength(1));

    final zip = await VaultCryptService.instance.exportBackup(
      p.join(tmp.path, 'backup'),
      passphrase: 'right-pass',
    );

    // Wrong input for the first time, correct input for the second time: it should succeed, and the second callback should have wrong=true.
    final asked = <bool>[];
    final imported = await VaultCryptService.instance.importBackup(
      zip,
      askPassphrase: (wrong) async {
        asked.add(wrong);
        return asked.length == 1 ? 'wrong-pass' : 'right-pass';
      },
    );
    expect(imported, 1);
    expect(asked, [false, true], reason: 'The second callback should mark the last password error');

    // User cancels password: throws an exception and does not clear the sandbox.
    final beforeCancel = await sandboxCipherFiles();
    await expectLater(
      VaultCryptService.instance.importBackup(
        zip,
        askPassphrase: (_) async => null,
      ),
      throwsA(isA<BackupPassphraseCancelledException>()),
    );
    expect(await sandboxCipherFiles(), hasLength(beforeCancel.length),
        reason: 'Canceling the password will not clear the existing sandbox');
  });
}
