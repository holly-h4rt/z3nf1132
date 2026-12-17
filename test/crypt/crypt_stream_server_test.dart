/// CryptStreamServer remote encryption (cryptremote) streaming decryption end-to-end test
///
/// Use "local encrypted file + fake RemoteClient (press Range to read the file)" to simulate the remote backend,
/// Really start CryptStreamServer concurrent HTTP request, verify:
/// * Streaming URL is in the form `http://127.0.0.1:PORT/decrypt.mp4?path=...` (non-cryptremote:// is returned as is);
/// * Complete GET can get the **decrypted** plaintext (the core link for remote encrypted playback/viewing pictures);
/// * Range request returns 206 and the range is correct (media player seek dependent);
/// * No crash/hang when mount point is not registered.
///
/// The problem of remote encrypted playback can almost only be reproduced on a real machine. This
/// test strings together the three sections of "server + block decryption + HTTP" on the local
/// machine to avoid the situation where "the modification can only be done by the user's real
/// machine test".
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/models/network_connection_model.dart';
import 'package:z3nf113/services/crypt/crypt.dart';
import 'package:z3nf113/services/crypt/crypt_mount.dart';
import 'package:z3nf113/services/crypt/crypt_stream_server.dart';
import 'package:z3nf113/services/remote/remote_client.dart';

/// Fake remote client: treats the specified local encrypted file as a "remote file" and only reads
/// it by Range.
class _FakeRemoteClient extends RemoteClient {
  final File file;
  final List<String> requested = [];

  /// When true, `getFileSize` returns -1 (simulating OpenList 302 mode/some WebDAV implementations
  /// cannot get the real size), forcing the implementation to resort to parent directory
  /// enumeration.
  final bool brokenFileSize;

  _FakeRemoteClient(this.file, {this.brokenFileSize = false});

  @override
  Future<void> connect() async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<int> getFileSize(String remotePath) async =>
      brokenFileSize ? -1 : file.lengthSync();

  @override
  Future<void> downloadRange(
    String remotePath,
    String localPath,
    int startByte,
    int length,
  ) async {
    requested.add(remotePath);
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
      {bool forceRefresh = false}) async {
    if (!brokenFileSize) return const [];
    final name = file.uri.pathSegments.last;
    return [
      RemoteFileItem(
        name: name,
        path: '$path/$name',
        isDirectory: false,
        size: file.lengthSync(),
        modified: DateTime.now(),
      ),
    ];
  }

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

void main() {
  late Directory tmp;
  final crypt = RcloneCrypt(
    config: const RcloneCryptConfig(password: 'test-password', salt: 'test-salt'),
  );
  const connId = 'conn-1';
  const basePath = '/crypt';

  final conn = NetworkConnectionModel(
    id: connId,
    name: 'fake',
    type: 'webdav',
    host: '127.0.0.1',
    port: 80,
    username: 'u',
    password: 'p',
  );

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('z3nf113_stream_test');
  });

  tearDown(() async {
    CryptStreamServer.remoteClientFactoryForTest = null;
    CryptStreamServer.connectionResolverForTest = null;
    try {
      await CryptStreamServer.instance.close();
    } catch (_) {}
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  /// Prepare a "remote encrypted file": plain text → encrypted and written locally → read by the
  /// [_FakeRemoteClient] agent. Returns the ciphertext file name (generated using the real file
  /// name encryption algorithm) and plaintext.
  Future<(String, List<int>)> _prepareRemoteFile(List<int> plain, String realName) async {
    final encrypter = crypt.createEncrypter();
    final out = <int>[...encrypter.process(plain), ...encrypter.finish()];
    final cipherName = crypt.encryptFileName(realName);
    final f = File('${tmp.path}/$cipherName');
    await f.writeAsBytes(out, flush: true);
    return (cipherName, plain);
  }

  Future<CryptMountPoint> _registerMount() async {
    final mount = CryptMountPoint.remote(
      connId: connId,
      basePath: basePath,
      config: crypt.config,
    );
    await CryptStreamServer.instance.ensureInitialized();
    CryptStreamServer.instance.registerRemoteMount(mount);
    return mount;
  }

  test('Streaming URL must be http with real extension', () async {
    final (cipherName, _) = await _prepareRemoteFile(
      List<int>.generate(1000, (i) => (i * 7 + 3) & 0xFF),
      'movie.mp4',
    );
    await _registerMount();

    final virtualPath = 'cryptremote://$connId|$basePath/$cipherName';
    final url = CryptStreamServer.instance.getStreamUrl(virtualPath);

    // Key regression point: When the port is not ready, cryptremote://... will be returned as is, and the player will get a non-http
    // The address will "silently fail" (you can enter the play page but have zero downloads).
    expect(url.startsWith('http://127.0.0.1'), isTrue, reason: 'Actual URL: $url');
    expect(url.contains('/decrypt.mp4'), isTrue, reason: 'Actual URL: $url');
    expect(url.contains('path='), isTrue);
  });

  test('Complete GET returns the decrypted plaintext', () async {
    final plain = List<int>.generate(200000, (i) => (i * 37 + 11) & 0xFF);
    final (cipherName, _) = await _prepareRemoteFile(plain, 'movie.mp4');
    final fakeClient = _FakeRemoteClient(File('${tmp.path}/$cipherName'));
    CryptStreamServer.remoteClientFactoryForTest = (c) async => fakeClient;
    CryptStreamServer.connectionResolverForTest = (id) => id == connId ? conn : null;
    await _registerMount();

    final virtualPath = 'cryptremote://$connId|$basePath/$cipherName';
    final url = CryptStreamServer.instance.getStreamUrl(virtualPath);

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close();
      expect(resp.statusCode, HttpStatus.ok);
      final body = await resp.fold<BytesBuilder>(
        BytesBuilder(),
        (b, chunk) => b..add(chunk),
      );
      final got = body.takeBytes();
      expect(got.length, plain.length);
      expect(got, equals(Uint8List.fromList(plain)));
      // The server does pull the data to the "remote" (the path is the full path of the backend ciphertext, not the virtual path)
      expect(fakeClient.requested, isNotEmpty);
      expect(fakeClient.requested.first, '$basePath/$cipherName');
    } finally {
      client.close();
    }
  });

  test('Return to parent directory enumeration when getFileSize returns -1 (OpenList actual test scenario)', () async {
    final plain = List<int>.generate(120000, (i) => (i * 17 + 5) & 0xFF);
    final (cipherName, _) = await _prepareRemoteFile(plain, 'photo.jpg');
    final fakeClient =
        _FakeRemoteClient(File('${tmp.path}/$cipherName'), brokenFileSize: true);
    CryptStreamServer.remoteClientFactoryForTest = (c) async => fakeClient;
    CryptStreamServer.connectionResolverForTest =
        (id) => id == connId ? conn : null;
    await _registerMount();

    final virtualPath = 'cryptremote://$connId|$basePath/$cipherName';
    final url = CryptStreamServer.instance.getStreamUrl(virtualPath);

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close();
      // When the cover fails, it will be 404 (the decryption size is counted as 0), which is what the user reported.
      // "Entered the viewer but the screen is black/the playback page has zero downloads."
      expect(resp.statusCode, HttpStatus.ok, reason: 'Decrypted size should come from parent directory enumeration');
      final body = await resp.fold<BytesBuilder>(
        BytesBuilder(),
        (b, chunk) => b..add(chunk),
      );
      expect(body.takeBytes(), equals(Uint8List.fromList(plain)));
    } finally {
      client.close();
    }
  });

  test('Range request returns 206 and the range is correct (player seek dependent)', () async {
    final plain = List<int>.generate(200000, (i) => (i * 37 + 11) & 0xFF);
    final (cipherName, _) = await _prepareRemoteFile(plain, 'movie.mp4');
    final fakeClient = _FakeRemoteClient(File('${tmp.path}/$cipherName'));
    CryptStreamServer.remoteClientFactoryForTest = (c) async => fakeClient;
    CryptStreamServer.connectionResolverForTest = (id) => id == connId ? conn : null;
    await _registerMount();

    final virtualPath = 'cryptremote://$connId|$basePath/$cipherName';
    final url = CryptStreamServer.instance.getStreamUrl(virtualPath);

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=65500-65699');
      final resp = await req.close();
      expect(resp.statusCode, HttpStatus.partialContent);
      expect(resp.headers.value(HttpHeaders.contentRangeHeader),
          'bytes 65500-65699/200000');
      final body = await resp.fold<BytesBuilder>(
        BytesBuilder(),
        (b, chunk) => b..add(chunk),
      );
      expect(body.takeBytes(), equals(Uint8List.fromList(plain.sublist(65500, 65700))));
    } finally {
      client.close();
    }
  });

  test('Range multiple times to reuse the same remote connection (without repeated connect)', () async {
    final plain = List<int>.generate(200000, (i) => (i * 37 + 11) & 0xFF);
    final (cipherName, _) = await _prepareRemoteFile(plain, 'movie.mp4');
    final fakeClient = _FakeRemoteClient(File('${tmp.path}/$cipherName'));
    var buildCount = 0;
    CryptStreamServer.remoteClientFactoryForTest = (c) async {
      buildCount++;
      return fakeClient;
    };
    CryptStreamServer.connectionResolverForTest = (id) => id == connId ? conn : null;
    await _registerMount();

    final virtualPath = 'cryptremote://$connId|$basePath/$cipherName';
    final url = CryptStreamServer.instance.getStreamUrl(virtualPath);

    final client = HttpClient();
    try {
      for (final r in ['bytes=0-99', 'bytes=100-199', 'bytes=200-299']) {
        final req = await client.getUrl(Uri.parse(url));
        req.headers.set(HttpHeaders.rangeHeader, r);
        final resp = await req.close();
        expect(resp.statusCode, HttpStatus.partialContent);
        await resp.drain<void>();
      }
    } finally {
      client.close();
    }
    // Rebuilding the connection for each Range will cause connection storm/server-side current limiting and must be reused.
    expect(buildCount, 1);
  });

  test('Return 404 instead of crashing when mount point is not registered', () async {
    final (cipherName, _) = await _prepareRemoteFile(
      List<int>.generate(1000, (i) => i & 0xFF),
      'movie.mp4',
    );
    await CryptStreamServer.instance.ensureInitialized();
    // Intentionally not registering the mount point

    final virtualPath = 'cryptremote://$connId|$basePath/$cipherName';
    final url = CryptStreamServer.instance.getStreamUrl(virtualPath);
    expect(url.startsWith('http://127.0.0.1'), isTrue);

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close();
      expect(resp.statusCode, HttpStatus.notFound);
      await resp.drain<void>();
    } finally {
      client.close();
    }
  });
}
