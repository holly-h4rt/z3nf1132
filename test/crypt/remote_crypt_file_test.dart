/// RemoteCryptFile unit test
///
/// Use "local encrypted file + fake RemoteClient (press Range to read the local file)" to simulate
/// the remote backend and verify the block mathematics decrypted by the client: file header
/// parsing, random reading across blocks, less than a whole block at the end, out-of-bounds
/// cropping, etc., consistent with the local [CryptFile] behavior.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/crypt/crypt.dart';
import 'package:z3nf113/services/remote/remote_client.dart';

/// Fake remote client: treats the specified local encrypted file as a "remote file" and only reads
/// it by Range.
class _FakeRemoteClient extends RemoteClient {
  final File file;
  _FakeRemoteClient(this.file);

  @override
  Future<void> connect() async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<int> getFileSize(String remotePath) async => file.lengthSync();

  @override
  Future<void> downloadRange(
    String remotePath,
    String localPath,
    int startByte,
    int length,
  ) async {
    final bytes = await file.readAsBytes();
    final end = (startByte + length > bytes.length)
        ? bytes.length
        : startByte + length;
    final safeStart = startByte.clamp(0, bytes.length);
    final slice = bytes.sublist(safeStart, end < safeStart ? safeStart : end);
    await File(localPath).writeAsBytes(slice, flush: true);
  }

  @override
  Future<List<RemoteFileItem>> listDirectory(String path,
          {bool forceRefresh = false}) async =>
      const [];

  @override
  Future<void> createDirectory(String path) async {}

  @override
  Future<void> createFile(String path) async {}

  @override
  Future<void> delete(String path, bool isDir) async {}

  @override
  Future<void> rename(String oldPath, String newPath) async {}

  @override
  Future<void> downloadFile(
    String remotePath,
    String localPath,
    Function(double) onProgress,
  ) async {}

  @override
  Future<void> uploadFile(
    String localPath,
    String remotePath,
    Function(double) onProgress,
  ) async {}

  @override
  Future<String?> getStreamUrl(String remotePath) async => null;
}

/// Encrypt the plaintext in rclone crypt format and write it to the file under [dir], and return
/// (file, ciphertext)
Future<(File, Uint8List)> _makeEncrypted(
  Directory dir,
  RcloneCrypt crypt,
  List<int> plain,
  String name,
) async {
  final encrypter = crypt.createEncrypter();
  final out = <int>[
    ...encrypter.process(plain),
    ...encrypter.finish(),
  ];
  final f = File('${dir.path}/$name');
  await f.writeAsBytes(out, flush: true);
  return (f, Uint8List.fromList(out));
}

void main() {
  late Directory tmp;
  final crypt = RcloneCrypt(
    config: const RcloneCryptConfig(password: 'test-password', salt: 'test-salt'),
  );

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('z3nf113_rc_test');
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('Decrypt and read small files (within a single block)', () async {
    final plain = List<int>.generate(1000, (i) => (i * 7 + 3) & 0xFF);
    final (file, _) = await _makeEncrypted(tmp, crypt, plain, 'small.bin');
    final rf = await RemoteCryptFile.open('/small.bin', crypt, _FakeRemoteClient(file));

    expect(rf.length, plain.length);
    expect(await rf.read(0), equals(plain));
    expect(await rf.read(100, 50), equals(plain.sublist(100, 150)));
  });

  test('Multi-block files: full read, random read across blocks, tail read', () async {
    // About 3 blocks (200000 > 2*65536), covering across blocks and less than the entire block at the end
    final plain = List<int>.generate(200000, (i) => (i * 37 + 11) & 0xFF);
    final (file, _) = await _makeEncrypted(tmp, crypt, plain, 'big.bin');
    final rf = await RemoteCryptFile.open('/big.bin', crypt, _FakeRemoteClient(file));

    expect(rf.length, plain.length);
    // Read in full
    expect(await rf.read(0), equals(plain));
    // Crossing block boundaries (before and after 65536)
    expect(await rf.read(65500, 200), equals(plain.sublist(65500, 65700)));
    // Read exactly from the beginning of a block to the end
    expect(await rf.read(131072), equals(plain.sublist(131072)));
    // Tail: Automatically crop beyond the end
    expect(await rf.read(199000, 5000), equals(plain.sublist(199000)));
  });

  test('Exactly 64KB (single block) out of bounds with offset', () async {
    final plain = List<int>.generate(64 * 1024, (i) => (i * 13 + 5) & 0xFF);
    final (file, _) = await _makeEncrypted(tmp, crypt, plain, 'block.bin');
    final rf = await RemoteCryptFile.open('/block.bin', crypt, _FakeRemoteClient(file));

    expect(rf.length, plain.length);
    expect(await rf.read(0), equals(plain));
    // offset == length → empty
    expect(await rf.read(plain.length), isEmpty);
    // offset > length → empty
    expect(await rf.read(plain.length + 10, 100), isEmpty);
  });
}
