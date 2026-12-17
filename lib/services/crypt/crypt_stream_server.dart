import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import '../../models/network_connection_model.dart';
import '../network_connections_service.dart';
import '../webdav_debug_log.dart';
import '../remote/remote_client.dart';
import 'crypt_config.dart';
import 'crypt_mount.dart';
import 'crypt_file.dart';
import 'remote_crypt_file.dart';

/// Encrypted File Streaming Decryption HTTP Server
///
/// Start the local HTTP server. When the player requests an encrypted file, the server will decrypt
/// and return the data in a streaming manner. It supports the HTTP Range request, enabling
/// decryption and playback without waiting for complete decryption.
class CryptStreamServer {
  static CryptStreamServer? _instance;
  HttpServer? _server;
  int? _port;
  final Map<String, CryptMountPoint> _mounts = {};
  /// Remote encrypted mount point (client decryption), key is virtual root
  /// `cryptremote://{connId}|{base}`
  final Map<String, CryptMountPoint> _remoteMounts = {};
  bool _isInitialized = false;

  CryptStreamServer._();

  /// Get singleton
  static CryptStreamServer get instance {
    _instance ??= CryptStreamServer._();
    return _instance!;
  }

  // ── Test injection point (null in production, follow the default implementation below)──────────────────────────
  //
  // The remote encrypted streaming link is highly dependent on the real machine (backend + network) and is difficult to verify in CI.
  // This allows unit testing to replace the two steps of "constructing RemoteClient by connection" and "checking connection by connId".
  // Thereby using a fake RemoteClient end-to-end authentication HTTP streaming decryption (see
  // test/crypt/crypt_stream_server_test.dart）。

  /// Construct remote clients according to the connection model. Default
  /// [NetworkConnectionsService.buildRemoteClient].
  static Future<RemoteClient> Function(NetworkConnectionModel conn)?
      remoteClientFactoryForTest;

  /// Find the connection model by connection id. The default is to traverse
  /// [NetworkConnectionsService.getConnections].
  static NetworkConnectionModel? Function(String connId)?
      connectionResolverForTest;

  /// Diagnostic logging: Write to both logcat and `Z3nF113/webdav_debug.log` on the device.
  ///
  /// Most remote encrypted playback problems can only be located by logs, and many environments
  /// (cloud computers) cannot use adb, so [WebdavDebugLog] is used here (release packages are also
  /// written to disk).
  static void _log(String msg) {
    debugPrint('[Z3nF113] $msg');
    WebdavDebugLog.log(msg);
  }

  /// Is the server started?
  bool get isRunning => _server != null;

  /// Get server port
  int? get port => _port;

  /// Initialize the server (if not started)
  ///
  /// Note: The judgment condition is "initialized **and** the port is really obtained". The old way
  /// of writing only looks at `_isInitialized`. Once `_startServer` fails to bind (port
  /// occupied/sandbox restriction), the flag has been set but `_port` is still null. Subsequent
  /// [getStreamUrl] will return `cryptremote://...` as it is. The player will fail silently when it
  /// gets a non-http address (open the player but does not generate any network requests), which
  /// behaves like "can enter the play page but no speed/no downloading".
  Future<void> ensureInitialized() async {
    if (_isInitialized && _server != null && _port != null) return;
    _isInitialized = true;
    await _startServer();
  }

  /// Start HTTP server
  Future<void> _startServer() async {
    try {
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _port = _server!.port;
      _log('Crypt stream server started on port $_port');
      _server!.listen(_handleRequest, onError: (e) {
        _log('Crypt stream server error: $e');
      });
      // Periodically recycle idle remote encrypted connections (>2 minutes unused) to avoid connection leaks.
      _idleTimer ??= Timer.periodic(const Duration(seconds: 60), (_) {
        final now = DateTime.now();
        final stale = <String>[];
        for (final e in _remoteConnCache.entries) {
          if (now.difference(e.value.lastUsed).inSeconds > 120) {
            stale.add(e.key);
          }
        }
        for (final k in stale) {
          _disposeRemoteClient(k);
        }
      });
    } catch (e) {
      _log('Failed to start crypt stream server: $e');
    }
  }

  /// Register an encrypted mount point
  void registerMount(CryptMountPoint mount) {
    _mounts[mount.physicalPath] = mount;
  }

  /// Register multiple encrypted mount points
  void registerMounts(List<CryptMountPoint> mounts) {
    for (final mount in mounts) {
      registerMount(mount);
    }
  }

  /// Register remote encryption mount point (client side decryption)
  void registerRemoteMount(CryptMountPoint mount) {
    _remoteMounts[mount.remoteVirtualRoot] = mount;
  }

  /// Register multiple remote encrypted mount points
  void registerRemoteMounts(List<CryptMountPoint> mounts) {
    for (final mount in mounts) {
      registerRemoteMount(mount);
    }
  }

  /// Find the **remote** mount point containing the specified path (for the provider to determine
  /// whether it has been registered)
  CryptMountPoint? findRemoteMount(String path) {
    CryptMountPoint? best;
    for (final mount in _remoteMounts.values) {
      if (mount.containsPath(path)) {
        if (best == null || mount.physicalPath.length > best.physicalPath.length) {
          best = mount;
        }
      }
    }
    return best;
  }

  /// Find among saved connections by connection id (default implementation, test can replace it
  /// entirely).
  NetworkConnectionModel? _lookupConnection(String connId) {
    try {
      for (final c in NetworkConnectionsService.getConnections()) {
        if (c.id == connId) return c;
      }
    } catch (e) {
      _log('Failed to find remote connection: $e');
    }
    return null;
  }

  /// Remote encrypted connection caching: Cache connected [RemoteClient] by connection id.
  ///
  /// Key fix: Media players (media_kit, etc.) will initiate **dozens** of Range requests for a
  /// file. The old implementation buildRemoteClient→connect→disconnect for each request, resulting
  /// in connection storms, server-side current limiting/timeouts, and playback freezes. Now it is
  /// changed to multiplexing long connections: the client of the same connection only connects once
  /// and is disconnected when idle timeout.
  final Map<String, _CachedRemoteClient> _remoteConnCache = {};
  Timer? _idleTimer;

  /// Get (or reuse) the connected remote client.
  Future<RemoteClient> _acquireRemoteClient(NetworkConnectionModel conn) async {
    final cached = _remoteConnCache[conn.id];
    if (cached != null) {
      cached.lastUsed = DateTime.now();
      return cached.client;
    }
    final client = remoteClientFactoryForTest != null
        ? await remoteClientFactoryForTest!(conn)
        : NetworkConnectionsService.buildRemoteClient(conn);
    await client.connect();
    _remoteConnCache[conn.id] = _CachedRemoteClient(client);
    return client;
  }

  /// Discard the cached client of a connection (forcing reconnection next time, used for retry
  /// after connection failure).
  void _disposeRemoteClient(String connId) {
    final cached = _remoteConnCache.remove(connId);
    if (cached != null) {
      try {
        cached.client.disconnect();
      } catch (_) {}
    }
  }

  /// Find the mount point containing the specified path
  CryptMountPoint? _findMount(String path) {
    CryptMountPoint? best;
    for (final mount in _mounts.values) {
      if (mount.containsPath(path)) {
        if (best == null || mount.physicalPath.length > best.physicalPath.length) {
          best = mount;
        }
      }
    }
    return best;
  }

  /// Handle HTTP request
  Future<void> _handleRequest(HttpRequest request) async {
    try {
      if (request.method != 'GET') {
        request.response.statusCode = HttpStatus.methodNotAllowed;
        await request.response.close();
        return;
      }

      final uri = request.uri;
      // Compatible with paths with extensions (such as /decrypt.mp4), allowing the player to recognize the format through URL
      if (!uri.path.startsWith('/decrypt')) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      final virtualPath = uri.queryParameters['path'];
      if (virtualPath == null || virtualPath.isEmpty) {
        request.response.statusCode = HttpStatus.badRequest;
        await request.response.close();
        return;
      }

      _log('Streaming request arrives: ${uri.path} path=$virtualPath');

      // Remote encrypted files (client-side decryption): The ciphertext is in the backend. You need to establish a remote connection first and then pull and decrypt it by block.
      if (virtualPath.startsWith('cryptremote://')) {
        await _handleRemoteRequest(request, virtualPath);
        return;
      }

      final mount = _findMount(virtualPath);
      if (mount == null) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      // Parse the real physical path (including directory scanning, compatible with inconsistent file name encoding/encryption suffix configuration).
      final physicalPath = await mount.resolvePhysicalPath(virtualPath);
      final physicalFile = File(physicalPath);
      if (!await physicalFile.exists()) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      // ⚠️ Files located in the encrypted mount point directory but without RCLONE magic in the file header are **decrypted plaintext**.
      // If you still use CryptFile to decrypt, it is equivalent to decrypting the plaintext again → the data will be confused → the player will not be able to play it.
      final isEncrypted = await _fileHasCryptMagic(physicalPath);

      CryptFile? cryptFile;
      final int decryptedSize;
      if (isEncrypted) {
        cryptFile = await CryptFile.open(physicalPath, mount.crypt, mode: CryptFileMode.read);
        decryptedSize = cryptFile.length;
      } else {
        decryptedSize = await physicalFile.length();
      }

      // ⚠️ The virtual file name may not have an extension (such as OpenList encrypted with base64 + empty suffix),
      // At this time, the extension alone will return octet-stream, which the player cannot recognize and cannot play.
      List<int> header = const <int>[];
      if (decryptedSize > 0) {
        try {
          final headerLen = decryptedSize < 16 ? decryptedSize : 16;
          header = isEncrypted
              ? await cryptFile!.read(0, headerLen)
              : await _readPlainBytes(physicalPath, 0, headerLen);
        } catch (_) {}
      }

      // Parse Range requests
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      int start = 0;
      int end = decryptedSize - 1;
      bool isRangeRequest = false;

      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        final range = rangeHeader.substring(6);
        final parts = range.split('-');
        if (parts.length == 2) {
          isRangeRequest = true;
          if (parts[0].isNotEmpty) {
            start = int.tryParse(parts[0]) ?? 0;
          }
          if (parts[1].isNotEmpty) {
            end = int.tryParse(parts[1]) ?? (decryptedSize - 1);
          }
          if (start >= decryptedSize) {
            request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$decryptedSize');
            await request.response.close();
            await cryptFile?.close();
            return;
          }
          if (end >= decryptedSize) {
            end = decryptedSize - 1;
          }
        }
      }

      final contentLength = end - start + 1;

      // Set response headers
      // When the format cannot be recognized by the extension (no extension), the file header magic number recognition is used instead.
      var mimeType = _guessMimeType(virtualPath);
      if (mimeType == 'application/octet-stream') {
        mimeType = _detectMimeFromHeader(header) ?? mimeType;
      }
      request.response.headers.contentType = ContentType.parse(mimeType);
      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      request.response.headers.set('Content-Length', contentLength.toString());

      if (isRangeRequest) {
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$decryptedSize');
      } else {
        request.response.statusCode = HttpStatus.ok;
      }

      // Streaming decryption and writing response
      const chunkSize = 64 * 1024; // 64KB blocks
      var position = start;
      while (position <= end) {
        final readSize = position + chunkSize > end + 1 ? end - position + 1 : chunkSize;
        final data = isEncrypted
            ? await cryptFile!.read(position, readSize)
            : await _readPlainBytes(physicalPath, position, readSize);
        request.response.add(data);
        await request.response.flush();
        position += readSize;
      }

      await cryptFile?.close();
      await request.response.close();
    } catch (e) {
      _log('Crypt stream request error: $e');
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      } catch (_) {}
    }
  }

  /// Handle streaming decryption requests for **remotely encrypted files** (client-side
  /// decryption).
  ///
  /// Process: parse the virtual path → find the remote mount point → use the connection id to
  /// create [RemoteClient] and connect → [RemoteCryptFile] pull the ciphertext in blocks and
  /// decrypt it locally → press Range to stream the response. The only difference from the local
  /// branch is the "ciphertext source": local reading `File`, remote reading [RemoteClient].
  Future<void> _handleRemoteRequest(HttpRequest request, String virtualPath) async {
    RemoteClient? client;
    RemoteCryptFile? cryptFile;
    try {
      _log('Remote encrypted stream request: $virtualPath (${_remoteMounts.length} registered mount points)');
      final mount = findRemoteMount(virtualPath);
      final connId = mount?.remoteConnId;
      if (mount == null || connId == null) {
        _log('Remote encrypted stream failed: mount point $virtualPath not found'
            '(${_remoteMounts.length} registered: ${_remoteMounts.keys.join(', ')})');
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      final serverPath = mount.virtualToRemoteServerPath(virtualPath);
      NetworkConnectionModel? conn = connectionResolverForTest?.call(connId);
      conn ??= _lookupConnection(connId);
      if (conn == null) {
        _log('Remote encrypted stream failed: Connection $connId is not in the list of saved connections');
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      // Reuse long connections (to avoid media playback timeout caused by reestablishing the connection with each Range request).
      client = await _acquireRemoteClient(conn);
      // After a failed opening, force a reconnection and try again, covering situations such as "the connection was recycled by the server".
      try {
        cryptFile = await RemoteCryptFile.open(serverPath, mount.crypt, client);
      } catch (e) {
        _log('Remote encryption failed to open, try to reconnect: $e');
        _disposeRemoteClient(connId);
        client = await _acquireRemoteClient(conn);
        cryptFile = await RemoteCryptFile.open(serverPath, mount.crypt, client);
      }
      final decryptedSize = cryptFile.length;
      _log('Remote encrypted stream: serverPath=$serverPath decryption size=$decryptedSize');
      if (decryptedSize <= 0) {
        _log('Remote encrypted stream failed: decrypt size is 0 (connection/password/path match?)');
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        await cryptFile.close();
        return;
      }

      // Read the file header for magic number recognition format (the ciphertext name may not have an extension).
      // ⚠️ Only read when the format cannot be recognized by the extension: URL with real extension (such as /decrypt.mp4)
      // No need for another long distance round trip.
      var mimeType = _guessMimeType(virtualPath);
      List<int> header = const <int>[];
      if (mimeType == 'application/octet-stream') {
        try {
          final headerLen = decryptedSize < 16 ? decryptedSize : 16;
          header = await cryptFile.read(0, headerLen);
        } catch (_) {}
        mimeType = _detectMimeFromHeader(header) ?? mimeType;
      }
      // Parse Range requests
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      int start = 0;
      int end = decryptedSize - 1;
      var isRangeRequest = false;
      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        final range = rangeHeader.substring(6);
        final parts = range.split('-');
        if (parts.length == 2) {
          isRangeRequest = true;
          if (parts[0].isNotEmpty) {
            start = int.tryParse(parts[0]) ?? 0;
          }
          if (parts[1].isNotEmpty) {
            end = int.tryParse(parts[1]) ?? (decryptedSize - 1);
          }
          if (start >= decryptedSize) {
            request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            request.response.headers
                .set(HttpHeaders.contentRangeHeader, 'bytes */$decryptedSize');
            await request.response.close();
            await cryptFile.close();
            // ⚠️ This **cannot** `client.disconnect()`: client is shared in [_remoteConnCache]
            // For long connections, a disconnected instance will remain in the cache after disconnection, and all subsequent Range requests will fail.
            // Reused connections are uniformly recycled according to idle time by _idleTimer.
            return;
          }
          if (end >= decryptedSize) end = decryptedSize - 1;
        }
      }
      final contentLength = end - start + 1;

      request.response.headers.contentType = ContentType.parse(mimeType);
      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      request.response.headers.set('Content-Length', contentLength.toString());
      if (isRangeRequest) {
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.set(
            HttpHeaders.contentRangeHeader, 'bytes $start-$end/$decryptedSize');
      } else {
        request.response.statusCode = HttpStatus.ok;
      }

      // Each remote block requires a network round trip. If the block is too small, all the bandwidth will be consumed in the round trip delay:
      // When playing a large file at 64KB/time, the actual measurement "entered the playback page but the speed barely moved" and enlarged it to 1MB.
      const chunkSize = 1024 * 1024;
      var position = start;
      while (position <= end) {
        final readSize =
            position + chunkSize > end + 1 ? end - position + 1 : chunkSize;
        final data = await cryptFile.read(position, readSize);
        if (data.isEmpty) break;
        request.response.add(data);
        await request.response.flush();
        position += data.length;
      }

      await cryptFile.close();
      await request.response.close();
    } catch (e, st) {
      _log('Remote crypt stream error: $e\n$st');
      // Remote pull exceptions are mostly caused by connection failure, discarding the cache client, and re-establishing the next request.
      try {
        final m = findRemoteMount(virtualPath);
        if (m?.remoteConnId != null) _disposeRemoteClient(m!.remoteConnId!);
      } catch (_) {}
      try {
        await cryptFile?.close();
      } catch (_) {}
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      } catch (_) {}
    }
  }

  /// Determine whether the file header contains rclone crypt magic (`RCLONE\x00\x00`)
  Future<bool> _fileHasCryptMagic(String path) async {
    RandomAccessFile? raf;
    try {
      final file = File(path);
      if (!await file.exists()) return false;
      final length = await file.length();
      if (length < fileMagicSize) return false;
      raf = await file.open(mode: FileMode.read);
      final head = await raf.read(fileMagicSize);
      if (head.length < fileMagicSize) return false;
      for (var i = 0; i < fileMagicSize; i++) {
        if (head[i] != fileHeaderMagicBytes[i]) return false;
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }

  /// Read the specified section of the plaintext file (for files that have been decrypted and do
  /// not need to be decrypted anymore)
  Future<List<int>> _readPlainBytes(String path, int start, int length) async {
    final raf = await File(path).open(mode: FileMode.read);
    try {
      await raf.setPosition(start);
      return await raf.read(length);
    } finally {
      await raf.close();
    }
  }

  /// Guess the MIME type based on the file path
  String _guessMimeType(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.mp4')) return 'video/mp4';
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.avi')) return 'video/x-msvideo';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.flv')) return 'video/x-flv';
    if (lower.endsWith('.wmv')) return 'video/x-ms-wmv';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.m4v')) return 'video/x-m4v';
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.aac')) return 'audio/aac';
    if (lower.endsWith('.wav')) return 'audio/wav';
    if (lower.endsWith('.flac')) return 'audio/flac';
    if (lower.endsWith('.ogg')) return 'audio/ogg';
    if (lower.endsWith('.m4a')) return 'audio/mp4';
    if (lower.endsWith('.wma')) return 'audio/x-ms-wma';
    if (lower.endsWith('.opus')) return 'audio/opus';
    return 'application/octet-stream';
  }

  /// Identify audio and video formats based on the magic number of the file header (for encrypted
  /// files without extension)
  ///
  /// Support: MP4/MOV/M4A, Matroska(WebM/MKV), AVI, WAV, MP3, FLAC, Ogg/Opus, AAC(ADTS). If it is
  /// not recognized, null will be returned and the caller will fall back.
  String? _detectMimeFromHeader(List<int> b) {
    if (b.length < 4) return null;

    // Matroska/WebM (EBML header)
    if (b[0] == 0x1A && b[1] == 0x45 && b[2] == 0xDF && b[3] == 0xA3) {
      return 'video/x-matroska';
    }

    // MP4 / MOV / M4A: offset 4 is 'ftyp'
    if (b.length >= 12 &&
        b[4] == 0x66 &&
        b[5] == 0x74 &&
        b[6] == 0x79 &&
        b[7] == 0x70) {
      final brand = String.fromCharCodes(b.sublist(8, 12)).toLowerCase();
      // M4A Brand is an audio-only container
      if (brand.startsWith('m4a') || brand.startsWith('mp4a')) return 'audio/mp4';
      return 'video/mp4';
    }

    // RIFF Container: AVI / WAVE
    if (b.length >= 12 &&
        b[0] == 0x52 &&
        b[1] == 0x49 &&
        b[2] == 0x46 &&
        b[3] == 0x46) {
      final fmt = String.fromCharCodes(b.sublist(8, 12)).toUpperCase();
      if (fmt.startsWith('AVI')) return 'video/x-msvideo';
      if (fmt.startsWith('WAVE')) return 'audio/wav';
    }

    // MP3: ID3 tag or frame sync
    if (b[0] == 0x49 && b[1] == 0x44 && b[2] == 0x33) return 'audio/mpeg';
    if (b[0] == 0xFF && (b[1] & 0xE0) == 0xE0) return 'audio/mpeg';

    // FLAC
    if (b[0] == 0x66 && b[1] == 0x4C && b[2] == 0x61 && b[3] == 0x43) {
      return 'audio/flac';
    }
    // Ogg / Opus
    if (b[0] == 0x4F && b[1] == 0x67 && b[2] == 0x67 && b[3] == 0x53) {
      return 'audio/ogg';
    }
    // AAC（ADTS）
    if (b[0] == 0xFF && (b[1] & 0xF6) == 0xF0) return 'audio/aac';

    return null;
  }

  /// Get streaming of encrypted files URL
  String getStreamUrl(String virtualPath) {
    if (_port == null) return virtualPath;
    final encodedPath = Uri.encodeQueryComponent(virtualPath);
    // Append the real extension to the path to help players/image viewers identify the format
    final ext = _extForPath(virtualPath);
    return 'http://127.0.0.1:$_port/decrypt$ext?path=$encodedPath';
  }

  /// Extract path extension (dot included) for streaming URL masquerading
  String _extForPath(String path) {
    // Remote encryption path: The ciphertext name is base32 without suffix. You must use the password to decipher the real file name and then take the extension.
    // Otherwise the player/viewer cannot get the format (octet-stream) and cannot play it.
    if (path.startsWith('cryptremote://')) {
      final mount = findRemoteMount(path);
      if (mount != null) {
        try {
          final serverPath = mount.virtualToRemoteServerPath(path);
          final cipherName = p.basename(serverPath);
          final realName = mount.crypt.decryptFileName(cipherName);
          final dot = realName.lastIndexOf('.');
          if (dot > 0) return realName.substring(dot);
        } catch (_) {}
      }
      return '';
    }
    final dotIndex = path.lastIndexOf('.');
    if (dotIndex < 0 || dotIndex == path.length - 1) return '';
    return path.substring(dotIndex);
  }

  /// Shut down the server
  Future<void> close() async {
    _idleTimer?.cancel();
    _idleTimer = null;
    for (final cached in _remoteConnCache.values) {
      try {
        cached.client.disconnect();
      } catch (_) {}
    }
    _remoteConnCache.clear();
    await _server?.close();
    _server = null;
    _port = null;
    _isInitialized = false;
    _mounts.clear();
    _remoteMounts.clear();
  }
}

/// Remote encrypted connection cache entry: records the client and last usage time for idle
/// recycling.
class _CachedRemoteClient {
  final RemoteClient client;
  DateTime lastUsed;
  _CachedRemoteClient(this.client) : lastUsed = DateTime.now();
}
