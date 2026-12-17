/// Remote in-situ encryption/decryption + end-to-end return of "remote ciphertext is copied to
/// local and becomes plaintext".
///
/// Corresponding to three user demands:
/// 1. Copy/cut the remote encrypted file to the local → go through the safe gate first, and what is dropped is **plaintext** (no longer a ciphertext);
/// 2. "Encryption/Decryption" in the remote directory menu cannot report an error: Encryption = Download → Local Encryption → Postback Override;
/// Decryption = download and save locally → write back the plaintext to replace the original ciphertext on the server;
/// 3. The progress dialog of remote encryption and decryption is consistent with the local one (double-layered ring ⇒ real byte-level progress must be fed).
///
/// Implementation method: Use **real temporary directory** to pretend to be a remote backend
/// ([_FakeServerClient]), make `FileManagerProvider` really run (real mount point, real rclone
/// crypt, real file bytes), and only replace the "remote client" and "temporary directory root"
/// with injection points to avoid having to rely on real machines to reproduce.
///
/// Key invariants (don’t break this link when changing it):
/// * **Upload successfully first, then delete the original** - There will be no "neither side" empty window at any time;
/// * After in-place encryption, the parent directory must be registered as the "associated remote encryption directory", otherwise there will only be one string left on the server
/// base32 ciphertext name, it seems to the user that the file is corrupted;
/// * When there is no cipher text in the directory, you must unregister, otherwise the plain text added later in the same directory will be regarded as cipher text.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:z3nf113/models/network_connection_model.dart';
import 'package:z3nf113/providers/file_manager_provider.dart';
import 'package:z3nf113/services/crypt/crypt.dart';
import 'package:z3nf113/services/network_connections_service.dart';
import 'package:z3nf113/services/preferences_service.dart';
import 'package:z3nf113/services/remote/remote_client.dart';

/// A client impersonating a remote backend with a real temporary directory.
///
/// The server path (`/crypt/a.txt`) is directly mapped to `root/crypt/a.txt`, so all "whether the
/// bytes have really changed" in the encryption and decryption link can be directly asserted using
/// `File(...).readAsBytes()`. Directory deletion is deliberately made **non-recursive** (the real
/// FTP/SFTP's `delete(dir)` often only deletes empty directories), in order to verify that
/// `_deleteRemoteTree`'s bottom-up deletion really takes effect.
class _FakeServerClient extends RemoteClient {
  _FakeServerClient(this.root);

  final Directory root;
  final List<String> calls = [];

  String _local(String remote) {
    final segs = remote.split('/').where((s) => s.isNotEmpty);
    return p.joinAll([root.path, ...segs]);
  }

  String _remoteOf(String name, String parent) {
    final rel = p.relative(p.join(_local(parent), name), from: root.path);
    return '/${rel.replaceAll('\\', '/')}';
  }

  @override
  Future<void> connect() async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<List<RemoteFileItem>> listDirectory(
    String path, {
    bool forceRefresh = false,
  }) async {
    calls.add('list:$path');
    final dir = Directory(_local(path));
    if (!dir.existsSync()) return const [];
    final out = <RemoteFileItem>[];
    for (final e in dir.listSync()) {
      final name = p.basename(e.path);
      final st = e.statSync();
      out.add(RemoteFileItem(
        name: name,
        path: _remoteOf(name, path),
        isDirectory: e is Directory,
        size: e is Directory ? 0 : st.size,
        modified: st.modified,
      ));
    }
    return out;
  }

  @override
  Future<void> createDirectory(String path) async {
    Directory(_local(path)).createSync(recursive: true);
  }

  @override
  Future<void> createFile(String path) async {
    final f = File(_local(path));
    f.parent.createSync(recursive: true);
    f.createSync();
  }

  @override
  Future<void> delete(String path, bool isDir) async {
    calls.add('delete:$path');
    // Non-recursive: an error is thrown when the directory is not empty, forcing the caller to clear the sub-items first.
    if (isDir) {
      Directory(_local(path)).deleteSync();
    } else {
      File(_local(path)).deleteSync();
    }
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    final from = _local(oldPath);
    final to = _local(newPath);
    Directory(p.dirname(to)).createSync(recursive: true);
    if (Directory(from).existsSync()) {
      Directory(from).renameSync(to);
    } else {
      File(from).renameSync(to);
    }
  }

  @override
  Future<void> downloadFile(
    String remotePath,
    String localPath,
    Function(double) onProgress,
  ) async {
    calls.add('download:$remotePath');
    final bytes = await File(_local(remotePath)).readAsBytes();
    final dst = File(localPath);
    await dst.parent.create(recursive: true);
    await dst.writeAsBytes(bytes, flush: true);
    onProgress(0.5);
    onProgress(1.0);
  }

  @override
  Future<void> downloadRange(
    String remotePath,
    String localPath,
    int startByte,
    int length,
  ) async {
    final bytes = await File(_local(remotePath)).readAsBytes();
    final start = startByte.clamp(0, bytes.length);
    final end = (start + length).clamp(start, bytes.length);
    await File(localPath).writeAsBytes(bytes.sublist(start, end), flush: true);
  }

  @override
  Future<void> uploadFile(
    String localPath,
    String remotePath,
    Function(double) onProgress,
  ) async {
    calls.add('upload:$remotePath');
    final bytes = await File(localPath).readAsBytes();
    final dst = File(_local(remotePath));
    await dst.parent.create(recursive: true);
    await dst.writeAsBytes(bytes, flush: true);
    onProgress(0.5);
    onProgress(1.0);
  }

  @override
  Future<String?> getStreamUrl(String remotePath) async => null;

  @override
  Future<int> getFileSize(String remotePath) async {
    final f = File(_local(remotePath));
    return f.existsSync() ? f.lengthSync() : -1;
  }
}

void main() {
  // `FileManagerProvider._gateContext` Know how to read everything `navigatorKey.currentContext`
  // (i.e. `WidgetsBinding.instance`), the test binding must be initialized first, otherwise
  // The entire link will be interrupted with "Binding has not yet been initialized".
  TestWidgetsFlutterBinding.ensureInitialized();

  const connId = 'conn-inplace';
  const serverBase = '/crypt';

  late Directory serverRoot;
  late Directory localRoot;
  late _FakeServerClient client;
  late FileManagerProvider provider;
  late NetworkConnectionModel conn;

  /// It is exactly the same as `VaultCryptService._loadLegacyConfig()` read from mock
  /// SharedPreferences (see the key value in setUp) - it is used to calculate the expected
  /// ciphertext name in the test.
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
      List<int>.generate(size, (i) => (i * 37 + 11) & 0xff);

  File serverFile(String name, [String dir = serverBase]) => File(p.joinAll([
        serverRoot.path,
        ...dir.split('/').where((s) => s.isNotEmpty),
        name,
      ]));

  /// Encrypt the plaintext and write it into a server-side ciphertext file (simulating "this
  /// directory is originally an encrypted directory").
  Future<String> putCipher(String plainName, List<int> plain) async {
    final encName = crypt.encryptFileName(plainName);
    final f = serverFile(encName);
    final cf = await CryptFile.open(f.path, crypt, mode: CryptFileMode.write);
    await cf.write(0, plain);
    await cf.close();
    return encName;
  }

  /// Unlock a local file according to the master password and return plain text.
  Future<List<int>> readPlain(String path) async {
    final cf = await CryptFile.open(path, crypt);
    final out = <int>[];
    var pos = 0;
    while (pos < cf.length) {
      final chunk = await cf.read(pos, cf.length - pos);
      if (chunk.isEmpty) break;
      out.addAll(chunk);
      pos += chunk.length;
    }
    await cf.close();
    return out;
  }

  setUp(() async {
    // Safe Master Password: Use legacy single set of credentials (getMasterConfig will fall back to it when the archive is empty).
    SharedPreferences.setMockInitialValues({
      VaultCryptService.kMasterPasswordKey: 'test-pw',
      VaultCryptService.kMasterSaltKey: 'test-salt',
      VaultCryptService.kFilenameEncodingKey: 'base32',
      VaultCryptService.kEncryptedSuffixKey: '.bin',
    });
    await PreferencesService.init();

    serverRoot = await Directory.systemTemp.createTemp('z3nf113_srv_');
    localRoot = await Directory.systemTemp.createTemp('z3nf113_loc_');
    await Directory(p.join(serverRoot.path, 'crypt')).create(recursive: true);

    client = _FakeServerClient(serverRoot);
    conn = NetworkConnectionModel(
      id: connId,
      name: 'fake-remote',
      type: 'WebDav',
      host: '127.0.0.1',
      port: 80,
      username: 'u',
      password: 'p',
    );
    NetworkConnectionsService.builderForTest = (_) => client;
    await NetworkConnectionsService.saveConnection(conn);

    FileManagerProvider.cryptTempRootOverride =
        p.join(localRoot.path, 'crypt_tmp');

    provider = FileManagerProvider();
    // Directly set the current tab page to "Connected, browsing /crypt remote tab",
    // Eliminate the initialization of a complete set of remote column directories in openRemoteTab.
    final tab = provider.activeTab;
    tab.isRemote = true;
    tab.remoteClient = client;
    tab.remoteConnection = conn;
    tab.currentPath = serverBase;
  });

  tearDown(() async {
    NetworkConnectionsService.builderForTest = null;
    FileManagerProvider.cryptTempRootOverride = null;
    try {
      await CryptStreamServer.instance.close();
    } catch (_) {}
    try {
      if (await serverRoot.exists()) await serverRoot.delete(recursive: true);
    } catch (_) {}
    try {
      if (await localRoot.exists()) await localRoot.delete(recursive: true);
    } catch (_) {}
  });

  group('Remote in-place encryption ("Encryption" in the menu no longer reports an error)', () {
    test('Single file: The server changes to the ciphertext name + the real ciphertext content, and the original plaintext is deleted.', () async {
      final plain = payload(5000);
      final src = serverFile('note.txt');
      await src.writeAsBytes(plain, flush: true);

      await provider.encryptRemoteInPlace(['$serverBase/note.txt']);

      expect(src.existsSync(), isFalse, reason: 'After successful upload, the original plain text must be deleted.');
      final encName = crypt.encryptFileName('note.txt');
      final cipher = serverFile(encName);
      expect(cipher.existsSync(), isTrue, reason: 'A ciphertext file should appear on the server.');
      expect(await CryptOperations.isEncryptedFile(cipher.path), isTrue);
      // The content must be able to be retrieved according to the original password - this is hard evidence that "encryption did not damage the file".
      expect(await readPlain(cipher.path), plain);
    });

    test('After encryption, the parent directory is registered as the "associated remote encryption directory"', () async {
      await serverFile('a.txt').writeAsBytes(payload(128), flush: true);

      await provider.encryptRemoteInPlace(['$serverBase/a.txt']);

      final records = await CryptMountService.loadRemoteEncryptedDirs();
      expect(
        records.where((r) => r.connId == connId && r.serverPath == serverBase),
        isNotEmpty,
        reason: 'If you do not register, the user will only see a string of base32 garbled names when returning to the directory.',
      );
    });

    test('Directory is recursively encrypted and the original directory is deleted (non-recursive delete needs to be performed from bottom to top)', () async {
      final dir = Directory(p.join(serverRoot.path, 'crypt', 'Docs'))
        ..createSync(recursive: true);
      await File(p.join(dir.path, 'a.txt')).writeAsBytes(payload(300), flush: true);
      await File(p.join(dir.path, 'b.txt')).writeAsBytes(payload(700), flush: true);

      await provider.encryptRemoteInPlace(['$serverBase/Docs']);

      expect(dir.existsSync(), isFalse, reason: 'The original plaintext directory must be deleted');
      final encDir = Directory(
        p.join(serverRoot.path, 'crypt', crypt.encryptDirName('Docs')),
      );
      expect(encDir.existsSync(), isTrue);
      final names = encDir.listSync().map((e) => p.basename(e.path)).toSet();
      expect(names, {
        crypt.encryptFileName('a.txt'),
        crypt.encryptFileName('b.txt'),
      });
      expect(
        await readPlain(p.join(encDir.path, crypt.encryptFileName('a.txt'))),
        payload(300),
      );
    });

    test('Directory "Encrypt → Decrypt → Re-encrypt": The directory name must still be replaced with ciphertext for the second encryption.', () async {
      // User feedback: In-place encryption → Decryption → When encrypting in-place again, the directory name is still in plain text
      // (The files in the directory are encrypted). Replicate the entire round trip link with real bytes.
      final dir = Directory(p.join(serverRoot.path, 'crypt', 'Docs'))
        ..createSync(recursive: true);
      await File(p.join(dir.path, 'a.txt')).writeAsBytes(payload(300), flush: true);

      // ① First in-place encryption
      await provider.encryptRemoteInPlace(['$serverBase/Docs']);
      final encDirName = crypt.encryptDirName('Docs');
      final encDir = Directory(p.join(serverRoot.path, 'crypt', encDirName));
      expect(encDir.existsSync(), isTrue, reason: '① The first encryption should generate a ciphertext directory');

      // ② In-place decryption (plaintext write-back replacement)
      await provider.decryptRemoteInPlace(
        ['cryptremote://$connId|$serverBase/$encDirName'],
      );
      expect(dir.existsSync(), isTrue, reason: '② After decryption, you should return to the plain text directory');

      // ③ Encrypt in place again
      await provider.encryptRemoteInPlace(['$serverBase/Docs']);

      expect(dir.existsSync(), isFalse,
          reason: '③ After re-encryption, the plaintext directory must disappear (the directory name should be replaced with ciphertext)');
      expect(encDir.existsSync(), isTrue,
          reason: '③ After encrypting again, the ciphertext directory should reappear.');
      final names = encDir.listSync().map((e) => p.basename(e.path)).toSet();
      expect(names, {crypt.encryptFileName('a.txt')});
    });

    test('Plaintext entries in encrypted directories can be encrypted in-place using the cryptremote virtual path (no longer silently skipped)', () async {
      // Replicate user operation: The directory has been registered as an "associated encryption directory" (crypt view), and there is a
      // Clear text entry that is **not yet encrypted**. The user clicks "Encrypt" on it in the crypt view - the old logic will
      // The "Encryption" entry is hidden/the table is looked up according to the plain text name and then silently continues, showing "no response".
      await CryptMountService.addRemoteEncryptedDir(connId, serverBase);
      final dir = Directory(p.join(serverRoot.path, 'crypt', 'Docs'))
        ..createSync(recursive: true);
      await File(p.join(dir.path, 'a.txt')).writeAsBytes(payload(256), flush: true);

      await provider.encryptRemoteInPlace(
        ['cryptremote://$connId|$serverBase/Docs'],
      );

      expect(dir.existsSync(), isFalse, reason: 'Plain text directories must be replaced with cipher text names');
      final encDir =
          Directory(p.join(serverRoot.path, 'crypt', crypt.encryptDirName('Docs')));
      expect(encDir.existsSync(), isTrue, reason: 'The cryptremote virtual path must also be able to hit and encrypt');
      expect(
        encDir.listSync().map((e) => p.basename(e.path)).toSet(),
        {crypt.encryptFileName('a.txt')},
      );
    });

    test('A visible error is given when the server cannot find an entry (no more "nothing happens")', () async {
      // None exists → an error must be thrown (the UI will prompt a failure message) instead of returning silently.
      await expectLater(
        provider.encryptRemoteInPlace(
          ['cryptremote://$connId|$serverBase/NoSuchDir'],
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('Progress: The entry progress is monotonous and ends at 1.0, and the byte progress ends at 2×plaintext size', () async {
      await serverFile('big.bin').writeAsBytes(payload(4096), flush: true);

      final overall = <double>[];
      final bytes = <(int, int)>[];
      await provider.encryptRemoteInPlace(
        ['$serverBase/big.bin'],
        onProgress: (_, prog) => overall.add(prog),
        onFileProgress: (b, t) => bytes.add((b, t)),
      );

      expect(overall, isNotEmpty);
      expect(overall.first, 0.0);
      expect(overall.last, closeTo(1.0, 1e-9));
      for (var i = 1; i < overall.length; i++) {
        expect(overall[i], greaterThanOrEqualTo(overall[i - 1]),
            reason: 'Rewinding progress will cause the inner ring to turn upside down');
      }
      // Denominator = plaintext size × 2 (download one section + upload one section), and the end must be full.
      expect(bytes.last, (8192, 8192));
      for (var i = 1; i < bytes.length; i++) {
        expect(bytes[i].$1, greaterThanOrEqualTo(bytes[i - 1].$1));
        expect(bytes[i].$2, bytes[i - 1].$2, reason: 'The denominator must be constant for the same file');
      }
    });
  });

  group('Remote in-place decryption (by default, plaintext is written back to replace server-side ciphertext)', () {
    test('Keep a copy of the plain text locally + change it to plain text on the server + delete the original cipher text + register and log out', () async {
      final plain = payload(6000);
      final encName = await putCipher('photo.jpg', plain);
      await CryptMountService.addRemoteEncryptedDir(connId, serverBase);

      final dest = p.join(localRoot.path, 'RemoteDecrypted');
      await provider.decryptRemoteInPlace(
        ['cryptremote://$connId|$serverBase/$encName'],
        destDir: dest,
      );

      // ① Local plain text copy
      final local = File(p.join(dest, 'photo.jpg'));
      expect(local.existsSync(), isTrue);
      expect(await local.readAsBytes(), plain);

      // ② Change the original directory on the server to plain text with the same name.
      final remotePlain = serverFile('photo.jpg');
      expect(remotePlain.existsSync(), isTrue, reason: 'The clear text should be written back to the remote original directory');
      expect(await remotePlain.readAsBytes(), plain);

      // ③ Delete the original ciphertext
      expect(serverFile(encName).existsSync(), isFalse);

      // ④ There is no ciphertext in the directory → Unregister, otherwise the plaintext put in later will be regarded as ciphertext
      final records = await CryptMountService.loadRemoteEncryptedDirs();
      expect(
        records.where((r) => r.connId == connId && r.serverPath == serverBase),
        isEmpty,
      );
    });

    test('replaceRemote=false: only take the local copy, the server ciphertext remains unchanged', () async {
      final plain = payload(2048);
      final encName = await putCipher('keep.txt', plain);
      await CryptMountService.addRemoteEncryptedDir(connId, serverBase);

      final dest = p.join(localRoot.path, 'OnlyLocal');
      await provider.decryptRemoteInPlace(
        ['cryptremote://$connId|$serverBase/$encName'],
        destDir: dest,
        replaceRemote: false,
      );

      expect(await File(p.join(dest, 'keep.txt')).readAsBytes(), plain);
      expect(serverFile(encName).existsSync(), isTrue, reason: 'The server must not be modified');
      expect(serverFile('keep.txt').existsSync(), isFalse);
      expect(client.calls.any((c) => c.startsWith('upload:')), isFalse);
      // The cipher text still remains → Register and retain
      final records = await CryptMountService.loadRemoteEncryptedDirs();
      expect(
        records.where((r) => r.connId == connId && r.serverPath == serverBase),
        isNotEmpty,
      );
    });

    test('decryptDownloadFromRemoteCrypt is equivalent to replaceRemote=false', () async {
      final plain = payload(1024);
      final encName = await putCipher('dl.bin', plain);
      await CryptMountService.addRemoteEncryptedDir(connId, serverBase);

      final dest = p.join(localRoot.path, 'Downloaded');
      await provider.decryptDownloadFromRemoteCrypt(
        ['cryptremote://$connId|$serverBase/$encName'],
        destDir: dest,
      );

      expect(await File(p.join(dest, 'dl.bin')).readAsBytes(), plain);
      expect(serverFile(encName).existsSync(), isTrue);
    });

    test('The default download directory (RemoteDecrypted) is automatically cleaned after decrypt+replace is completed.', () async {
      final plain = payload(1500);
      final encName = await putCipher('clip.mp4', plain);
      await CryptMountService.addRemoteEncryptedDir(connId, serverBase);

      // Do not pass destDir → go to default RemoteDecrypted (subject to cryptTempRootOverride redirect to
      // localRoot/crypt_tmp/RemoteDecrypted/<opId>), it should be cleaned up overall after completion.
      await provider.decryptRemoteInPlace(
        ['cryptremote://$connId|$serverBase/$encName'],
      );

      // The remote side has been replaced by clear text (cleaning does not affect the "writeback" behavior)
      expect(serverFile('clip.mp4').existsSync(), isTrue,
          reason: 'The behavior of decryption + writeback cannot be invalidated by cleaning');
      // The default transfer directory must be cleared as a whole, otherwise RemoteDecrypted will accumulate.
      final stagingRoot = p.join(localRoot.path, 'crypt_tmp', 'RemoteDecrypted');
      expect(Directory(stagingRoot).existsSync(), isFalse,
          reason: 'The local plaintext of decrypt+replace is just a transfer and must be automatically cleaned up.');
    });
  });

  group('cryptremote browsing view: entry encryption status is determined based on actual conditions', () {
    test('Plain text entries in the directory are no longer marked as encrypted (otherwise you can only click "Decrypt" and it will inevitably fail)', () async {
      await putCipher('secret.jpg', payload(512));
      await serverFile('plain.txt').writeAsString('just a plain file');
      await CryptMountService.addRemoteEncryptedDir(connId, serverBase);

      final virtual = 'cryptremote://$connId|$serverBase';
      await provider.loadDirectory(virtual, showLoading: false);

      final byName = {
        for (final f in provider.currentFiles.where((f) => !f.isDirectory))
          f.name: f,
      };
      expect(byName.keys, containsAll(['secret.jpg', 'plain.txt']));
      expect(byName['secret.jpg']!.isEncrypted, isTrue);
      expect(
        byName['plain.txt']!.isEncrypted,
        isFalse,
        reason: 'Constant encryption of plain text entries will leave only "Decryption" in the menu, which will inevitably fail.',
      );
    });

    test('After encrypting in place, re-enter the directory according to the real path → automatically switch to the decryption view (plain text name + 🔒)', () async {
      await serverFile('movie.mp4').writeAsBytes(payload(900), flush: true);

      await provider.encryptRemoteInPlace(['$serverBase/movie.mp4']);
      // The action of "returning to the directory" in real interaction is loadDirectory(serverPath)
      await provider.loadDirectory(serverBase, showLoading: false);

      expect(provider.activeTab.isCryptRemote, isTrue,
          reason: 'After hitting the registration table, it must be rewritten to cryptremote:// view');
      final names = provider.currentFiles.map((f) => f.name).toList();
      expect(names, contains('movie.mp4'));
      expect(names.any((n) => n.contains('.bin')), isFalse,
          reason: 'The ciphertext name cannot be directly exposed to the user');
    });
  });

  group('Local: Copy/cut encrypted files to a normal directory → keep ciphertext (no automatic decryption)', () {
    late Directory plainDir;
    late Directory secretDir;
    late CryptMountPoint secretMount;
    late List<int> plainBytes;
    late String cipherName;

    setUp(() async {
      // This group of operations are all performed on the local tab page (the remote tab in setUp is switched back to the local tab first).
      final tab = provider.activeTab;
      tab.isRemote = false;
      tab.remoteClient = null;
      tab.isCryptRemote = false;

      plainDir =
          await Directory(p.join(localRoot.path, 'plain')).create(recursive: true);
      tab.currentPath = plainDir.path;

      secretDir =
          await Directory(p.join(localRoot.path, 'Secret')).create(recursive: true);
      plainBytes = payload(2048);
      await File(p.join(secretDir.path, 'note.txt'))
          .writeAsBytes(plainBytes, flush: true);
      // Mount point root == the directory itself → the directory name remains in plain text and is determined to be an encrypted directory by "container registration".
      // This is exactly what the user sees on the browsing page: the folder name is normal, and the files inside are ciphertext on the disk.
      secretMount = CryptMountPoint(
        physicalPath: secretDir.path,
        config: cfg,
        name: 'Secret',
      );
      await CryptOperations(secretMount).encryptDirectory(secretDir.path);
      cipherName = crypt.encryptFileName('note.txt');

      // Prefix: Only ciphertext remains on the disk, and the directory is correctly registered as an encrypted directory.
      expect(File(p.join(secretDir.path, cipherName)).existsSync(), isTrue);
      expect(File(p.join(secretDir.path, 'note.txt')).existsSync(), isFalse);
      expect(await CryptMountService.isInPlaceContainerDir(secretDir.path), isTrue);
    });

    test('Copy to a normal directory: the target is the ciphertext with the same name, and the plaintext name will never appear', () async {
      await provider.debugCryptTransfer(
        source: p.join(secretDir.path, 'note.txt'), // Virtual (decrypted name) path in the browse page
        destFolder: plainDir.path,
        isCut: false,
      );

      expect(File(p.join(plainDir.path, 'note.txt')).existsSync(), isFalse,
          reason: 'Copying may not automatically decrypt ciphertext into plaintext');
      final copied = File(p.join(plainDir.path, cipherName));
      expect(copied.existsSync(), isTrue, reason: 'The ciphertext should be transported as is and the disk ciphertext name should be retained.');
      expect(await CryptOperations.isEncryptedFile(copied.path), isTrue);
      expect(
        await copied.readAsBytes(),
        await File(p.join(secretDir.path, cipherName)).readAsBytes(),
        reason: 'Bytes must be consistent byte by byte',
      );
      // It is a **legitimate ciphertext** (the original text can be decrypted using the master password), not a bad document with "plaintext name + ciphertext content"
      expect(await readPlain(copied.path), plainBytes);
      // Copy retention source
      expect(File(p.join(secretDir.path, cipherName)).existsSync(), isTrue);
    });

    test('Cut to a normal directory: the target is also ciphertext, and the source is removed', () async {
      await provider.debugCryptTransfer(
        source: p.join(secretDir.path, 'note.txt'),
        destFolder: plainDir.path,
        isCut: true,
      );

      expect(File(p.join(plainDir.path, 'note.txt')).existsSync(), isFalse);
      final moved = File(p.join(plainDir.path, cipherName));
      expect(moved.existsSync(), isTrue);
      expect(await readPlain(moved.path), plainBytes);
      expect(File(p.join(secretDir.path, cipherName)).existsSync(), isFalse,
          reason: 'Cutting must delete the source ciphertext');
    });

    test('Copy the entire encrypted directory to a normal directory: the entire tree is still ciphertext', () async {
      final sub = Directory(p.join(secretDir.path, 'Docs'))..createSync();
      await File(p.join(sub.path, 'a.txt')).writeAsBytes(payload(300), flush: true);
      await CryptOperations(secretMount).encryptDirectory(sub.path);
      final encDirName = crypt.encryptDirName('Docs');

      await provider.debugCryptTransfer(
        source: p.join(secretDir.path, 'Docs'),
        destFolder: plainDir.path,
        isCut: false,
      );

      expect(Directory(p.join(plainDir.path, 'Docs')).existsSync(), isFalse,
          reason: 'Do not decrypt the entire encrypted directory');
      final copiedDir = Directory(p.join(plainDir.path, encDirName));
      expect(copiedDir.existsSync(), isTrue);
      expect(
        await readPlain(p.join(copiedDir.path, crypt.encryptFileName('a.txt'))),
        payload(300),
      );
    });

    test('Copy the plain text into the encrypted directory → it will still be encrypted (the other direction is not accidentally damaged)', () async {
      final incoming = File(p.join(plainDir.path, 'incoming.txt'));
      await incoming.writeAsBytes(payload(1500), flush: true);

      await provider.debugCryptTransfer(
        source: incoming.path,
        destFolder: secretDir.path,
        isCut: false,
      );

      expect(File(p.join(secretDir.path, 'incoming.txt')).existsSync(), isFalse,
          reason: 'Do not leave plain text files/plain text names in the encrypted directory');
      final enc = File(p.join(secretDir.path, crypt.encryptFileName('incoming.txt')));
      expect(enc.existsSync(), isTrue);
      expect(await readPlain(enc.path), payload(1500));
    });
  });

  group('Remote encrypted directory → local: the disk is still ciphertext', () {
    test('What is put into the clipboard in the browsing layer is "backend ciphertext name + ciphertext full path" → download and drop the ciphertext', () async {
      final cipherName = await putCipher('note.txt', payload(1024));
      await CryptMountService.addRemoteEncryptedDir(connId, serverBase);

      await provider.loadDirectory(
        'cryptremote://$connId|$serverBase',
        showLoading: false,
      );

      // Replicate the "Copy" action of the browser page: `setRemoteClipboard([item.remoteSource!])`.
      final items = provider.currentFiles.where((f) => !f.isDirectory).toList();
      expect(items, hasLength(1));
      final item = items.single;
      // The display name is the decrypted name (user-friendly), but the remoteSource must carry the backend's ciphertext facts.
      expect(item.name, 'note.txt');
      expect(item.remoteSource, isNotNull);
      provider.setRemoteClipboard(
        [item.remoteSource!],
        isCut: false,
        connection: conn,
      );

      final copied = provider.remoteClipboardItems.single;
      expect(
        copied.name,
        cipherName,
        reason: 'The clipboard must contain **ciphertext name**: the remote→local download link uses remoteItem.name,'
            'if this is a plaintext name, the file on disk will become a bad file with "plaintext name + ciphertext content"',
      );
      expect(copied.path, '$serverBase/$cipherName', reason: 'Must be the full path of the backend ciphertext');
      // ⚠️ Drop link (`_pasteFileToTab` → `_pasteFromRemoteToLocal`) only
      // `client.downloadFile(item.path, join(target, item.name))`, without any decryption branch;
      // The "Decrypt while downloading" section was added and rejected by users, and has been completely deleted.
    });
  });

  group('Navigation does not freeze after remote encryption and decryption (breadcrumbs / return)', () {
    test('Navigate upwards on the remote path to the legal remote:// path and never produce an empty server path.', () {
      // From the cryptremote:// subdirectory upward: must fall back to the normal remote:// view (cannot leave the server empty
      // cryptremote:// of the path, otherwise the mount point resolution fails/the WebDAV column directory hangs).
      expect(
        FileManagerProvider.remoteParentPathForTest(
          'cryptremote://$connId|$serverBase/sub/deep'),
        'remote://$connId|$serverBase/sub',
      );
      // cryptremote root (registration directory itself) up → normal remote root
      expect(
        FileManagerProvider.remoteParentPathForTest('cryptremote://$connId|$serverBase'),
        'remote://$connId|/',
      );
      // Ordinary remote subdirectory upwards
      expect(
        FileManagerProvider.remoteParentPathForTest('remote://$connId|/a/b/c'),
        'remote://$connId|/a/b',
      );
      // Ordinary remote root up → still root (not out of bounds)
      expect(
        FileManagerProvider.remoteParentPathForTest('remote://$connId|/'),
        'remote://$connId|/',
      );
      // Local paths are not affected (no '|')
      expect(
        FileManagerProvider.remoteParentPathForTest('/storage/emulated/0/DCIM'),
        isNull,
      );
    });

    test('Malformed breadcrumb paths are not misrouted into the cryptremote branch (otherwise WebDAV hangs and freezes)', () async {
      // Reproduction bug: After encryption and decryption register the parent directory, currentPath becomes cryptremote://..., at this time
      // The breadcrumbs are split by '/' to reconstruct malformed paths such as '/cryptremote:'. The old implementation will hit
      // The branch "Automatically identify remote encryption directories" was forced to be rerouted into the cryptremote view and used a garbage server.
      // Path column directory - WebDAV keeps hanging without timeout. After repair the path should fall to the normal remote branch (not frozen).
      await CryptMountService.addRemoteEncryptedDir(connId, serverBase);
      final tab = provider.activeTab;
      tab.isRemote = true;
      tab.remoteClient = client;
      tab.remoteConnection = conn;
      tab.isCryptRemote = false;
      tab.currentPath = 'cryptremote://$connId$serverBase';

      // Malformed path (corresponding to '/cryptremote:' generated by the old breadcrumb logic)
      await provider.loadDirectory('/cryptremote:', showLoading: false);

      // Key invariant: Not being forced into the cryptremote view (indicating that the hanging rerouting was not triggered).
      expect(tab.isCryptRemote, isFalse,
          reason: 'If a malformed path is misrouted into the cryptremote branch, the directory will be listed as a garbage path and the directory will hang.');
      // And the call can return normally without throwing an exception (page recovery response).
      expect(tab.isLoading, isFalse);
    });
  });
}

