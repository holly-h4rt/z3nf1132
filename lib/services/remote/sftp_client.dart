import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../ssh_host_key_store.dart';
import 'remote_client.dart';
import 'socks5_socket.dart';

/// Bridge the SOCKS5 tunnel Socket to [SSHSocket] of dartssh2.
///
/// The three core members of [SSHSocket] (stream / sink / done) naturally exist on [Socket] of
/// dart:io (Socket implements Stream<Uint8List>, IOSink), and can be directly transmitted
/// transparently.
class _TunnelSSHSocket implements SSHSocket {
  final Socket _s;
  _TunnelSSHSocket(this._s);

  @override
  Stream<Uint8List> get stream => _s;

  @override
  StreamSink<List<int>> get sink => _s;

  @override
  Future<void> get done => _s.done;

  @override
  Future<void> close() => _s.close();

  @override
  void destroy() => _s.destroy();

  @override
  Future<void> flush() => _s.flush();
}

/// Native SSH/SFTP channel: implemented using Java JSch on Android (encryption and decryption are
/// accelerated by system hardware), breaking through the speed ceiling of dartssh2 pure Dart
/// encryption (see SshSftpService.kt for details).
const String _kSftpNativeChannel = 'com.n1g31.z3nf113/sftpNative';

class SftpRemoteClient extends RemoteClient {
  // The native layer downloadRange uses JSch’s get(src,dst,monitor,mode,offset) as the server
  // Offset random reading (SftpProgressMonitor stops when the amount is reached), and supports on-demand interval streaming.
  @override
  bool get supportsRangeRead => true;
  final String host;
  final int port;
  final String username;
  final String password;
  // SSH Key authentication related
  final String? sshKeyPath;
  final String? sshKeyPassword;
  final String authMethod; // 'password' or 'key'

  // Per-connection SOCKS5 proxy (access SFTP server in the virtual intranet).
  final String? proxyType;
  final String? proxyHost;
  final int? proxyPort;
  final String? proxyUsername;
  final String? proxyPassword;

  bool get _useProxy =>
      proxyType == 'socks5' &&
      proxyHost != null &&
      proxyHost!.isNotEmpty &&
      proxyPort != null &&
      proxyPort! > 0;

  SSHClient? _sshClient;
  SftpClient? _sftpClient;

  /// Native SSH/SFTP session id (valid only on Android and when connect is successful).
  String? _nativeSessionId;

  /// Whether to use the native channel (Android and connect successfully). Otherwise fall back to
  /// the dartssh2 implementation below.
  bool _useNative = false;

  /// The reason why the native channel is unavailable; null means the native (JSch, hardware
  /// accelerated) channel is in use.
  ///
  /// Diagnostic value: dartssh2 is pure Dart encryption and decryption, with a throughput ceiling
  /// of about 2MB/s; the native channel uses Android JCE/OpenSSL hardware acceleration. If the user
  /// reports that SFTP uploads only 2MB/s, first confirm whether this field is not null (that is,
  /// it has been rolled back). Common reasons: Algorithm negotiation fail (ssh-rsa is disabled on
  /// the server and the client library is too old), Auth fail, invalid privatekey.
  String? nativeFallbackReason;

  /// Only try native SSH on the Android platform; use dartssh2 on other platforms
  /// (desktop/Web/iOS).
  final bool _isAndroid = !kIsWeb && Platform.isAndroid;

  /// Asynchronous mutex lock (Future chain): Serialize all operations that rely on directory
  /// enumeration in a single dartssh2 session to avoid theoretical competition for concurrent
  /// listdir in the same SSH session (native channels are handled by the Java side and are not
  /// included in this list). In the same way as FTP, it can eliminate exceptions when manual
  /// refresh and background polling are concurrent.
  Future<void>? _serialQueue;

  Future<T> _serialize<T>(Future<T> Function() fn) {
    final completer = Completer<T>();
    final prev = _serialQueue ?? Future<void>.value();
    _serialQueue = prev.then((_) async {
      try {
        completer.complete(await fn());
      } catch (e) {
        completer.completeError(e);
      }
    }).catchError((_) {/* Swallow the exception of the previous task and continue to advance the queue */});
    return completer.future;
  }

  /// The number of SSH connections opened in parallel when downloading a single file. Note:
  /// Encryption and decryption of all connections under a single Dart isolate still share the same
  /// CPU core. The main benefits of multiple connections are in the "high RTT / cross-network"
  /// scenario (full bandwidth delay product, bypassing the server single connection speed limit);
  /// if the bottleneck in the same LAN is single-core pure Dart encryption, multiple isolates or
  /// native SSH are still needed to break through. It can be adjusted down/up according to the
  /// actual measurement of the real machine.
  static int parallelConnections = 4;

  /// Files below this size degenerate into single-connection sequential streams, avoiding the
  /// cost-effective handshake overhead of multiple open connections.
  static const int _minSizeForParallel = 8 * 1024 * 1024;

  SftpRemoteClient({
    required this.host,
    required this.port,
    required this.username,
    required this.password,
    this.sshKeyPath,
    this.sshKeyPassword,
    this.authMethod = 'password',
    this.proxyType,
    this.proxyHost,
    this.proxyPort,
    this.proxyUsername,
    this.proxyPassword,
  });

  @override
  Future<void> connect() async {
    // Prioritize trying the native SSH channel (Android + hardware accelerated encryption and decryption, breaking the pure Dart rate limit).
    if (_isAndroid) {
      try {
        final nativeParams = <String, dynamic>{
          'host': host,
          'port': port,
          'username': username,
          'password': password,
          'authMethod': authMethod,
        };
        if (authMethod == 'key' && sshKeyPath != null) {
          nativeParams['sshKeyPath'] = sshKeyPath;
          nativeParams['sshKeyPassword'] = sshKeyPassword ?? '';
        }
        // Per-connection SOCKS5 proxy: native JSch will be set according to proxyHost/proxyPort
        // ProxySOCKS5 (see SshSftpService.kt). The dartssh2 fallback path also supports:
        // After the SOCKS5 tunnel is established, the bridge is SSHSocket (see _TunnelSSHSocket).
        if (_useProxy) {
          nativeParams['proxyHost'] = proxyHost;
          nativeParams['proxyPort'] = proxyPort;
          nativeParams['proxyUsername'] = proxyUsername ?? '';
          nativeParams['proxyPassword'] = proxyPassword ?? '';
        }
        _nativeSessionId = await const MethodChannel(_kSftpNativeChannel).invokeMethod<String>(
          'connect',
          nativeParams,
        );
        _useNative = _nativeSessionId != null && _nativeSessionId!.isNotEmpty;
        if (_useNative) {
          nativeFallbackReason = null;
          return;
        }
      } catch (e) {
        nativeFallbackReason = e.toString();
        // The fallback here will directly reduce the throughput to the pure Dart encryption limit of dartssh2 (approximately 2MB/s).
        // Therefore, searchable logs must be left: when users report that uploading is slow, check first to see if there is this line.
        debugPrint(
          'SFTP native connect failed ($host:$port, keyAuth=${authMethod == 'key'}), '
          'falling back to dartssh2 (pure-Dart crypto, ~2MB/s ceiling): $e',
        );
        _useNative = false;
      }
    }
    // ——The following is pure Dart dartssh2 implementation (fallback when non-Android platform/native is not available)——
    SSHSocket socket;
    try {
      if (_useProxy) {
        // SOCKS5 Tunnel: The exit host name is handed over to the proxy for resolution and adapted to the SSH server in the "Virtual Intranet".
        final tunnel = await Socks5Socket.connectViaSocks5(
          proxyHost: proxyHost!,
          proxyPort: proxyPort!,
          targetHost: host,
          targetPort: port,
          username: proxyUsername,
          password: proxyPassword,
          timeout: const Duration(seconds: 15),
        );
        socket = _TunnelSSHSocket(tunnel);
      } else {
        socket = await SSHSocket.connect(host, port, timeout: const Duration(seconds: 15));
      }
    } catch (e) {
      // Retry once if connection fails
      if (_useProxy) {
        final tunnel = await Socks5Socket.connectViaSocks5(
          proxyHost: proxyHost!,
          proxyPort: proxyPort!,
          targetHost: host,
          targetPort: port,
          username: proxyUsername,
          password: proxyPassword,
          timeout: const Duration(seconds: 15),
        );
        socket = _TunnelSSHSocket(tunnel);
      } else {
        socket = await SSHSocket.connect(host, port, timeout: const Duration(seconds: 15));
      }
    }

    final List<SSHIdentity> identities = [];

    if (authMethod == 'key' && sshKeyPath != null) {
      // Use SSH private key authentication
      final keyData = await File(sshKeyPath!).readAsString();
      try {
        // Parse the private key in PEM format (supports OpenSSH/RSA/ED25519 and other formats)
        final keyPairs = SSHKeyPair.fromPem(keyData, sshKeyPassword);
        identities.addAll(keyPairs);
      } catch (e) {
        throw Exception('Failed to parse SSH private key: $e');
      }
    }

    _sshClient = SSHClient(
      socket,
      username: username,
      identities: identities,
      onPasswordRequest: authMethod == 'key' ? null : () => password,
      // TOFU Host key verification: The first connection records the fingerprint and trusts it, and then rejects if it does not match.
      // Previously no callback was set here = automatically accepted any host key (MITM was wide open).
      onVerifyHostKey: (keyType, fingerprintBytes) => SshHostKeyStore.verifyTofu(
        host: host,
        port: port,
        keyType: keyType,
        fingerprint: utf8.decode(fingerprintBytes, allowMalformed: true),
      ),
    );
    _sftpClient = await _sshClient!.sftp();
  }

  @override
  Future<void> disconnect() async {
    if (_useNative && _nativeSessionId != null) {
      try {
        await const MethodChannel(_kSftpNativeChannel)
            .invokeMethod('disconnect', {'sessionId': _nativeSessionId});
      } catch (_) {}
      _nativeSessionId = null;
      _useNative = false;
      return;
    }
    _sshClient?.close();
    await _sshClient?.done;
    _sshClient = null;
    _sftpClient = null;
  }

  /// Query the true status of the session.
  ///
  /// For the native channel, please refer to `Session.isConnected()` of JSch (this library has been
  /// configured with ServerAlive detection, and will be automatically set to false after being cut
  /// off by the server/system); for the fallback path of dartssh2, please refer to `isClosed`.
  /// Don't just believe in the fact that "connect was successful" - the socket will be recycled
  /// after switching to the background.
  @override
  Future<bool> checkAlive() async {
    if (_useNative && _nativeSessionId != null) {
      try {
        final alive = await const MethodChannel(_kSftpNativeChannel)
            .invokeMethod<bool>('isAlive', {'sessionId': _nativeSessionId})
            .timeout(const Duration(seconds: 5));
        return alive == true;
      } catch (_) {
        return false;
      }
    }
    final client = _sshClient;
    if (client == null || _sftpClient == null) return false;
    return !client.isClosed;
  }

  @override
  Future<List<RemoteFileItem>> listDirectory(String path, {bool forceRefresh = false}) async {
    // Serialize dartssh2 single-session directory enumeration to avoid concurrent listdir contention.
    return _serialize(() => _listDirectoryInner(path, forceRefresh: forceRefresh));
  }

  Future<List<RemoteFileItem>> _listDirectoryInner(String path, {bool forceRefresh = false}) async {
    if (_useNative && _nativeSessionId != null) {
      return _nativeListDirectory(path, forceRefresh);
    }
    if (_sftpClient == null) throw Exception('SFTP not connected');

    var targetPath = path;
    if (targetPath.isEmpty) {
      targetPath = '/';
    }
    // Note: Use the absolute path '/' instead of '.' for the root path (home after login).
    // Feiniu NAS and other services hang all shared directories under the absolute root '/'; if listed as '.' (home directory)
    // Only some shares in home will be displayed, which is shown as "only some shared directories are displayed". Other similar clients
    // The column is '/', so you can see all shares. If '/' does not have permission, fall back to '.'.
    // (The listdir of dartssh2 has correctly handled paging, and it is not truncation caused by paging.)

    late final List<SftpName> items;
    try {
      items = await _sftpClient!.listdir(targetPath).timeout(const Duration(seconds: 30));
    } catch (e) {
      if (targetPath == '/') {
        try {
          items = await _sftpClient!.listdir('.').timeout(const Duration(seconds: 30));
        } catch (e2) {
          throw Exception('Failed to list directory: $e');
        }
      } else {
        throw Exception('Failed to list directory: $e');
      }
    }
    
    final list = <RemoteFileItem>[];
    // Collect items that need stat calls (mode is null)
    final needStat = <int, String>{};
    
    for (int i = 0; i < items.length; i++) {
      final item = items[i];
      if (item.filename == '.' || item.filename == '..') continue;

      final fullPath = (path == '/' || path.isEmpty)
          ? '/${item.filename}'
          : '${path.endsWith('/') ? path.substring(0, path.length - 1) : path}/${item.filename}';

      var isDir = item.attr.isDirectory;
      var size = item.attr.size ?? 0;

      // Detect symlinks via longname prefix 'l' (SFTP standard; robust across
      // dartssh2 versions). SFTP listdir returns lstat-like attrs for links,
      // so /sdcard shows as a small file. Use stat() to follow the link and
      // reveal the real target type/size.
      final mode = item.attr.mode;
      // Symlink detection: use longname first character 'l' (SFTP standard behavior, robust across dartssh2 versions).
      // Note: SftpFileMode does not define the & operator, and the 0o octal literal is not recognized in some Dart versions.
      // Therefore, it relies directly on longname rather than bitwise operations. listdir returns lstat style attributes, and soft links will not automatically follow.
      // Therefore, soft links such as /sdcard will be treated as small files - use stat() below to follow the link to analyze the actual target type and size.
      final bool isSymlink = item.longname.isNotEmpty && item.longname.startsWith('l');

      if (isSymlink) {
        try {
          final resolved = await _sftpClient!.stat(fullPath);
          isDir = resolved.isDirectory;
          size = resolved.size ?? size;
        } catch (_) {
          isDir = false;
        }
      } else if (mode == null && item.longname.isNotEmpty) {
        // No mode, but longname is available — fall back to its first char.
        isDir = item.longname.startsWith('d');
      } else if (mode == null && item.longname.isEmpty) {
        // No mode and no longname — mark for batch stat.
        final statPath = (targetPath == '.' || targetPath == '')
            ? item.filename
            : '$targetPath/${item.filename}';
        needStat[i] = statPath;
      }

      final modifyTimeSeconds = item.attr.modifyTime;
      final modifiedDate = modifyTimeSeconds != null
          ? DateTime.fromMillisecondsSinceEpoch(modifyTimeSeconds * 1000)
          : DateTime.now();

      list.add(RemoteFileItem(
        name: item.filename,
        path: fullPath,
        isDirectory: isDir,
        size: size,
        modified: modifiedDate,
      ));
    }
    
    // Batch stat calls for items with missing mode (parallel, capped at 8 concurrent)
    if (needStat.isNotEmpty) {
      // Build a name→index map for O(1) lookup when updating results
      final nameToIdx = <String, int>{};
      for (int i = 0; i < list.length; i++) {
        nameToIdx[list[i].name] = i;
      }

      final indices = needStat.keys.toList();
      const batchSize = 8;
      for (int i = 0; i < indices.length; i += batchSize) {
        final batchEnd = (i + batchSize < indices.length) ? i + batchSize : indices.length;
        final batchIndices = indices.sublist(i, batchEnd);

        final results = await Future.wait(
          batchIndices.map((idx) => _sftpClient!.stat(needStat[idx]!)
              .timeout(const Duration(seconds: 5))
              .catchError((_) => SftpFileAttrs())),
        );

        for (int j = 0; j < results.length; j++) {
          final itemIdx = batchIndices[j];
          final name = items[itemIdx].filename;
          final idx = nameToIdx[name];
          if (idx != null) {
            list[idx] = RemoteFileItem(
              name: list[idx].name,
              path: list[idx].path,
              isDirectory: results[j].isDirectory,
              size: list[idx].size,
              modified: list[idx].modified,
            );
          }
        }
      }
    }
    
    return list;
  }

  @override
  Future<void> createDirectory(String path) async {
    if (_useNative && _nativeSessionId != null) {
      await const MethodChannel(_kSftpNativeChannel)
          .invokeMethod('createDirectory', {'sessionId': _nativeSessionId, 'path': path});
      return;
    }
    if (_sftpClient == null) throw Exception('SFTP not connected');
    await _sftpClient!.mkdir(path);
  }

  @override
  Future<void> createFile(String path) async {
    if (_useNative && _nativeSessionId != null) {
      await const MethodChannel(_kSftpNativeChannel)
          .invokeMethod('createFile', {'sessionId': _nativeSessionId, 'path': path});
      return;
    }
    if (_sftpClient == null) throw Exception('SFTP not connected');
    final remoteFile = await _sftpClient!.open(
      path,
      mode: SftpFileOpenMode.create | SftpFileOpenMode.truncate | SftpFileOpenMode.write,
    );
    await remoteFile.write(Stream.fromIterable([])).done;
  }

  @override
  Future<void> delete(String path, bool isDir) async {
    if (_useNative && _nativeSessionId != null) {
      const maxRetries = 3;
      Exception? lastError;
      for (int attempt = 0; attempt < maxRetries; attempt++) {
        try {
          await const MethodChannel(_kSftpNativeChannel).invokeMethod('delete', {
            'sessionId': _nativeSessionId,
            'path': path,
            'isDir': isDir,
          });
          return;
        } on Exception catch (e) {
          final msg = e.toString().toLowerCase();
          if (msg.contains('no such file') ||
              msg.contains('not found') ||
              msg.contains('does not exist') ||
              msg.contains('ssh_fx_no_such_file')) {
            rethrow;
          }
          lastError = e;
          if (attempt < maxRetries - 1) {
            await Future.delayed(Duration(milliseconds: 500 * (attempt + 1)));
          }
        }
      }
      throw Exception('SFTP native delete failed after $maxRetries attempts: $lastError');
    }
    if (_sftpClient == null) throw Exception('SFTP not connected');
    // SFTP Deletion of files occasionally fails due to network jitter or server lock. Add retry logic.
    const maxRetries = 3;
    Exception? lastError;
    for (int attempt = 0; attempt < maxRetries; attempt++) {
      try {
        if (isDir) {
          await _sftpClient!
              .rmdir(path)
              .timeout(const Duration(seconds: 30));
        } else {
          await _sftpClient!
              .remove(path)
              .timeout(const Duration(seconds: 30));
        }
        return; // Return directly if successful
      } on TimeoutException {
        lastError = Exception('SFTP delete timed out');
        if (attempt < maxRetries - 1) {
          await Future.delayed(Duration(milliseconds: 500 * (attempt + 1)));
        }
      } on Exception catch (e) {
        lastError = e;
        // If it is a "file does not exist" error, it will be thrown directly without retrying.
        final msg = e.toString().toLowerCase();
        if (msg.contains('no such file') ||
            msg.contains('not found') ||
            msg.contains('does not exist') ||
            msg.contains('ssh_fx_no_such_file')) {
          rethrow;
        }
        // Other errors (network jitter, server lock file, etc.) retry after delay
        if (attempt < maxRetries - 1) {
          await Future.delayed(Duration(milliseconds: 500 * (attempt + 1)));
        }
      }
    }
    // All retries fail, throwing the last error
    throw Exception('SFTP delete failed after $maxRetries attempts: $lastError');
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    if (_useNative && _nativeSessionId != null) {
      await const MethodChannel(_kSftpNativeChannel).invokeMethod('rename', {
        'sessionId': _nativeSessionId,
        'oldPath': oldPath,
        'newPath': newPath,
      });
      return;
    }
    if (_sftpClient == null) throw Exception('SFTP not connected');
    await _sftpClient!.rename(oldPath, newPath);
  }

  @override
  Future<void> downloadFile(String remotePath, String localPath, Function(double progress) onProgress) async {
    if (_useNative && _nativeSessionId != null) {
      return _nativeDownloadFile(remotePath, localPath, onProgress);
    }
    if (_sftpClient == null) throw Exception('SFTP not connected');

    // stat gets the file size, which is used to divide parallel intervals and progress reports (5s timeout)
    int totalSize = 0;
    try {
      final stat = await _sftpClient!.stat(remotePath).timeout(const Duration(seconds: 5));
      totalSize = stat.size ?? 0;
    } catch (_) {}

    // The size cannot be known, the file is empty, or the file is too small to merit multiple connection handshakes → degrades to a single connection sequence flow.
    // The streaming proxy target (.partial) must be placed in strict order: parallel segmented downloads will be
    // truncate(totalSize) presets the entire file size, and the agent uses "file length" as the downloaded
    // Water level → Instantly misjudged that everything is ready → Read all 0 bytes that have not been written and feed them to the player → freeze.
    final isStreamingTarget = localPath.endsWith('.partial');
    if (totalSize <= 0 || totalSize < _minSizeForParallel || isStreamingTarget) {
      await _downloadSingleStream(remotePath, localPath, onProgress, totalSize);
      return;
    }

    final localFile = File(localPath);
    final raf = await localFile.open(mode: FileMode.write);
    try {
      // The file size is preset so that each parallel connection can be directly loaded according to the "absolute offset" without any rearrangement buffering.
      // There will also be no holes (the streaming proxy will not read 0 bytes).
      await raf.truncate(totalSize);

      // The intervals are evenly divided according to the number of connections, and each segment is aligned to the 64KB boundary (to avoid single large read triggers such as Feiniu NAS EOF).
      const align = 64 * 1024;
      final rawChunk = (totalSize / parallelConnections).ceil();
      final step = (rawChunk / align).ceil() * align;
      final ranges = <(int, int)>[];
      for (int i = 0; i < parallelConnections; i++) {
        final start = i * step;
        if (start >= totalSize) break;
        final len = (start + step <= totalSize) ? step : (totalSize - start);
        ranges.add((start, len));
      }

      // RandomAccessFile's setPosition + writeFrom is non-concurrency safe and serialized with a mutex lock
      // Local writes; network reads are truly concurrent over N connections - this is where the parallelism gains (high RTT /
      // The server-side single-connection speed limit scenario is significantly faster; if the bottleneck of the same LAN is single-core pure Dart encryption, it is still limited to a single core).
      final writeMutex = _SimpleMutex();
      int totalDownloaded = 0;
      Future<void> writeAt(int offset, Uint8List data) => writeMutex.run(() async {
            await raf.setPosition(offset);
            await raf.writeFrom(data);
          });

      Future<void> readRange(int start, int len) async {
        final conn = await _openAuxConnection();
        try {
          final file = await conn.sftp.open(remotePath);
          try {
            int consumed = 0;
            int offset = start;
            int emptyStreak = 0;
            // Read in a loop until the range is completely filled: some servers will "short read" the READ in the large range
            // (ends early after returning fewer bytes than requested), the old implementation did not check consumed==len,
            // As a result, the file is preset in size but leaves all 0 holes in the middle → APK and other large files "parsing error".
            // Here, we continue to read from the new offset, and only when the data cannot be read multiple times in a row, it is judged to be a true truncation and an error is thrown.
            while (consumed < len) {
              final remaining = len - consumed;
              bool gotAny = false;
              await for (final chunk in file.read(
                offset: offset,
                length: remaining,
                chunkSize: 64 * 1024,
                maxPendingRequests: 128,
              )) {
                if (isCancelled) break;
                if (chunk.isEmpty) continue;
                gotAny = true;
                // Each block has an absolute offset, so it doesn't matter if it arrives out of order - it is written directly to the correct location.
                await writeAt(offset, chunk);
                consumed += chunk.length;
                offset += chunk.length;
                totalDownloaded += chunk.length;
                if (totalSize > 0) onProgress((totalDownloaded / totalSize).clamp(0.0, 1.0));
              }
              if (isCancelled) break;
              if (!gotAny) {
                emptyStreak++;
                if (emptyStreak > 10) {
                  throw Exception('SFTP download range ended early: read $consumed/$len bytes');
                }
                await Future<void>.delayed(const Duration(milliseconds: 30));
              } else {
                emptyStreak = 0;
              }
            }
            if (isCancelled) throw Exception('Cancelled');
            if (consumed != len) {
              throw Exception('SFTP download range incomplete: read $consumed/$len bytes');
            }
          } finally {
            await file.close();
          }
        } finally {
          await conn.close();
        }
      }

      await Future.wait(ranges.map((r) => readRange(r.$1, r.$2)));
    } finally {
      await raf.flush();
      await raf.close();
    }
    if (isCancelled) {
      // Cancel download: Delete local unfinished half files to avoid leaving false files.
      try { await File(localPath).delete(); } catch (_) {}
      throw Exception('Cancelled');
    }
    if (totalSize > 0) onProgress(1.0);
  }

  /// Single-connection sequential stream download (degenerate path): used for files that cannot be
  /// stat-sized, empty, or too small.
  Future<void> _downloadSingleStream(
    String remotePath,
    String localPath,
    Function(double progress) onProgress,
    int totalSize,
  ) async {
    final localFile = File(localPath);
    final sink = localFile.openWrite();
    int downloaded = 0;
    int sinceFlush = 0;
    bool isFirstChunk = true;
    const flushInterval = 64 * 1024;

    try {
      final file = await _sftpClient!.open(remotePath);
      try {
        final stream = file.read(
          chunkSize: 64 * 1024,
          maxPendingRequests: 128,
        ).timeout(
          const Duration(seconds: 120),
          onTimeout: (eventSink) {
            eventSink.addError(Exception('SFTP read timed out: no data for 120s'));
            eventSink.close();
          },
        );
        await for (final chunk in stream) {
          if (isCancelled) break;
          sink.add(chunk);
          downloaded += chunk.length;
          sinceFlush += chunk.length;
          if (totalSize > 0) onProgress((downloaded / totalSize).clamp(0.0, 1.0));
          if (isFirstChunk || sinceFlush >= flushInterval) {
            await sink.flush();
            sinceFlush = 0;
            isFirstChunk = false;
          }
        }
      } finally {
        await file.close();
      }
    } finally {
      await sink.flush();
      await sink.close();
    }
    if (isCancelled) {
      // Cancel download: Delete local unfinished half files to avoid leaving false files.
      try { await File(localPath).delete(); } catch (_) {}
      throw Exception('Cancelled');
    }
    if (totalSize > 0) onProgress(1.0);
  }

  /// Open a separate SSH connection for single-segment parallel reading (independent session =
  /// independent encryption and decryption stream).
  Future<_AuxSsh> _openAuxConnection() async {
    SSHSocket socket;
    try {
      socket = await SSHSocket.connect(host, port, timeout: const Duration(seconds: 15));
    } catch (_) {
      // Consistent with the main connection: retry once on failure and tolerate transient handshake jitter.
      socket = await SSHSocket.connect(host, port, timeout: const Duration(seconds: 15));
    }

    final List<SSHIdentity> identities = [];

    if (authMethod == 'key' && sshKeyPath != null) {
      final keyData = await File(sshKeyPath!).readAsString();
      try {
        final keyPairs = SSHKeyPair.fromPem(keyData, sshKeyPassword);
        identities.addAll(keyPairs);
      } catch (e) {
        throw Exception('Failed to parse SSH private key: $e');
      }
    }

    final ssh = SSHClient(
      socket,
      username: username,
      identities: identities,
      onPasswordRequest: authMethod == 'key' ? null : () => password,
    );
    final sftp = await ssh.sftp();
    return _AuxSsh(ssh, sftp);
  }

  @override
  Future<void> downloadRange(String remotePath, String localPath, int startByte, int length) async {
    if (_useNative && _nativeSessionId != null) {
      return _nativeDownloadRange(remotePath, localPath, startByte, length);
    }
    if (_sftpClient == null) throw Exception('SFTP not connected');

    final file = await _sftpClient!.open(remotePath);
    final localFile = File(localPath);
    final sink = localFile.openWrite();

    try {
      // Dartssh2's read() natively supports offset + length, and the bottom layer initiates a SSH_FXP_READ request.
      // Use default parameters to avoid large chunks triggering exceptions EOF on some servers (same pit as downloadFile).
      final stream = file.read(
        offset: startByte,
        length: length,
      ).timeout(
        const Duration(seconds: 60),
        onTimeout: (eventSink) {
          eventSink.addError(Exception('SFTP readRange timed out: no data for 60s'));
          eventSink.close();
        },
      );
      int downloaded = 0;
      await for (final chunk in stream) {
        if (downloaded + chunk.length > length) {
          // Prevent exceeding request scope
          sink.add(chunk.sublist(0, length - downloaded));
          break;
        }
        sink.add(chunk);
        downloaded += chunk.length;
      }
    } finally {
      await sink.flush();
      await sink.close();
      await file.close();
    }
  }

  @override
  Future<void> uploadFile(
    String localPath,
    String remotePath,
    Function(double progress) onProgress,
  ) async {
    if (_useNative && _nativeSessionId != null) {
      return _nativeUploadFile(localPath, remotePath, onProgress);
    }
    if (_sftpClient == null) throw Exception('SFTP not connected');

    final localFile = File(localPath);
    if (!localFile.existsSync()) throw Exception('Local file not found: $localPath');

    final totalSize = await localFile.length();

    final remoteFile = await _sftpClient!.open(
      remotePath,
      mode: SftpFileOpenMode.create | SftpFileOpenMode.truncate | SftpFileOpenMode.write,
    );

    onProgress(0.0);

    try {
      // The SftpFileWriter of dartssh2 splits the stream into 16KB chunks and then calls writeBytes sequentially.
      // As a result, the in-transit window is hard-coded to 1MB (chunkSize * 64), making it impossible to run the full high-speed link.
      // Here we change to manual sequential writing: each time we read in a 4MB block, we call writeBytes, which will internally
      // This 4MB is divided into 256 16KB packets and sent concurrently, and the overall in-transit window is expanded to 4MB; at the same time
      // The offset is strictly incremented to avoid out-of-order writing caused by the previous "multiple concurrent writeBytes with explicit offset".
      // This will no longer trigger Feiniu NAS and other servers to generate file-<random> temporary files.
      const blockSize = 4 * 1024 * 1024; // 4MB
      int offset = 0;
      int uploaded = 0;

      await for (final chunk in localFile.openRead(blockSize)) {
        if (isCancelled) throw Exception('Cancelled');
        final data = Uint8List.fromList(chunk);
        await remoteFile.writeBytes(data, offset: offset);
        offset += data.length;
        uploaded += data.length;
        if (totalSize > 0) onProgress((uploaded / totalSize).clamp(0.0, 1.0));
      }
    } finally {
      await remoteFile.close();
    }

    if (isCancelled) {
      // Cancel upload: Delete half of the target file that has not been completed on the server to avoid leaving incomplete files.
      // Dartssh2 sequential writing (offset increment) will not generate file-<random> temporary files, and the target is the residual point.
      try { await delete(remotePath, false); } catch (_) {}
      throw Exception('Cancelled');
    }
    onProgress(1.0);
  }

  @override
  Future<int> getFileSize(String remotePath) async {
    if (_useNative && _nativeSessionId != null) {
      final size = await const MethodChannel(_kSftpNativeChannel)
          .invokeMethod<int>('getFileSize', {'sessionId': _nativeSessionId, 'remotePath': remotePath});
      return size ?? -1;
    }
    if (_sftpClient == null) throw Exception('SFTP not connected');
    try {
      final stat = await _sftpClient!.stat(remotePath).timeout(const Duration(seconds: 10));
      return stat.size ?? -1;
    } catch (_) {
      return -1;
    }
  }

  /// Finalization after uploading: When openlist mounts local storage, SFTP the server generates
  /// `file-<number>` temporary files after uploading, and gradually copies the data to the target file
  /// in the background.
  ///
  /// **Important**: Temporary files cannot be actively renamed! Openlist's SFTP server has its own
  /// internal state machine to manage the life cycle of temporary files → target files. Active
  /// rename by the client will destroy this state machine, causing both temporary files and target
  /// files to be deleted and data to be lost.
  ///
  /// Strategy: Only detect, do not actively rename. Wait for openlist to finalize itself:
  /// - The temporary file exists → the server is still processing, return false and continue waiting.
  /// - The temporary file disappears and the target file size reaches the standard → return true
  @override
  Future<bool> finalizeUpload(String remoteDir, String targetName, int expectedSize) async {
    try {
      final items = await listDirectory(remoteDir, forceRefresh: true)
          .timeout(const Duration(seconds: 15));
      RemoteFileItem? tempItem;
      RemoteFileItem? targetItem;
      for (final item in items) {
        if (item.isDirectory) continue;
        if (RegExp(r'^file-\d+(\.|$)').hasMatch(item.name)) {
          if (tempItem == null || item.modified.isAfter(tempItem.modified)) {
            tempItem = item;
          }
        } else if (item.name == targetName) {
          targetItem = item;
        }
      }

      // There are temporary files → openlist is still processing, waiting
      if (tempItem != null) {
        return false;
      }

      // no temporary files
      if (targetItem == null) return false; // The target does not exist either, wait
      if (expectedSize > 0 && targetItem.size < (expectedSize * 0.95).round()) {
        return false; // The target size is not reached, waiting.
      }
      return true; // Goal achieved
    } catch (_) {
      return false;
    }
  }

  @override
  Future<String?> getStreamUrl(String remotePath) async => null;

  // ── Native SSH/SFTP (Android, JSch) implementation ─────────────────────────────────────

  Future<List<RemoteFileItem>> _nativeListDirectory(String path, bool forceRefresh) async {
    final raw = await const MethodChannel(_kSftpNativeChannel).invokeMethod<List<dynamic>>(
      'listDirectory',
      {'sessionId': _nativeSessionId, 'path': path, 'forceRefresh': forceRefresh},
    );
    final list = <RemoteFileItem>[];
    for (final item in raw ?? <dynamic>[]) {
      final m = item as Map<dynamic, dynamic>;
      final modified = (m['modified'] as num?)?.toInt() ?? 0;
      list.add(RemoteFileItem(
        name: m['name'] as String? ?? '',
        path: m['path'] as String? ?? '',
        isDirectory: m['isDirectory'] as bool? ?? false,
        size: (m['size'] as num?)?.toInt() ?? 0,
        modified: modified > 0 ? DateTime.fromMillisecondsSinceEpoch(modified) : DateTime.now(),
      ));
    }
    return list;
  }

  /// Native whole file download: The transmission is directly placed on the disk on the native
  /// side, and the Dart side only polls the progress every 200ms and forwards it to onProgress
  /// (also used to drive the file length detection of RemoteStreamingService). Abort the native
  /// transfer via cancelTransfer when the sentinel is cancelled.
  Future<void> _nativeDownloadFile(String remotePath, String localPath, Function(double) onProgress) async {
    final id = _nativeSessionId!;
    final timer = Timer.periodic(const Duration(milliseconds: 200), (_) async {
      try {
        if (isCancelled) {
          await const MethodChannel(_kSftpNativeChannel).invokeMethod('cancelTransfer', {'sessionId': id});
          return;
        }
        final p = await const MethodChannel(_kSftpNativeChannel)
            .invokeMethod<Map<dynamic, dynamic>>('getProgress', {'sessionId': id});
        final downloaded = (p?['downloaded'] as num?)?.toDouble() ?? 0;
        final total = (p?['total'] as num?)?.toDouble() ?? 0;
        if (total > 0) onProgress((downloaded / total).clamp(0.0, 1.0));
      } catch (_) {}
    });
    try {
      final ok = await const MethodChannel(_kSftpNativeChannel).invokeMethod<bool>('downloadFile', {
        'sessionId': id,
        'remotePath': remotePath,
        'localPath': localPath,
      });
      if (ok == true) onProgress(1.0);
      // When canceled, the native may return false or throw an exception, and handle it uniformly as cancelled.
      if (ok != true && !isCancelled) throw Exception('SFTP native download failed');
    } on PlatformException {
      if (!isCancelled) rethrow;
    } finally {
      timer.cancel();
    }
    if (isCancelled) {
      // Cancel download: Delete the local unfinished half file (native transmission has stopped) to avoid leaving false files.
      try { await File(localPath).delete(); } catch (_) {}
      throw Exception('Cancelled');
    }
  }

  /// Native interval download (thumbnail header/streaming media on-demand seek): read exactly
  /// [startByte, +length).
  Future<void> _nativeDownloadRange(String remotePath, String localPath, int startByte, int length) async {
    final ok = await const MethodChannel(_kSftpNativeChannel).invokeMethod<bool>('downloadRange', {
      'sessionId': _nativeSessionId,
      'remotePath': remotePath,
      'localPath': localPath,
      'startByte': startByte,
      'length': length,
    });
    if (ok != true) throw Exception('SFTP native downloadRange failed');
  }

  Future<void> _nativeUploadFile(String localPath, String remotePath, Function(double) onProgress) async {
    final id = _nativeSessionId!;
    final timer = Timer.periodic(const Duration(milliseconds: 200), (_) async {
      try {
        if (isCancelled) {
          await const MethodChannel(_kSftpNativeChannel).invokeMethod('cancelTransfer', {'sessionId': id});
          return;
        }
        final p = await const MethodChannel(_kSftpNativeChannel)
            .invokeMethod<Map<dynamic, dynamic>>('getProgress', {'sessionId': id});
        final uploaded = (p?['downloaded'] as num?)?.toDouble() ?? 0;
        final total = (p?['total'] as num?)?.toDouble() ?? 0;
        if (total > 0) onProgress((uploaded / total).clamp(0.0, 1.0));
      } catch (_) {}
    });
    try {
      final ok = await const MethodChannel(_kSftpNativeChannel).invokeMethod<bool>('uploadFile', {
        'sessionId': id,
        'localPath': localPath,
        'remotePath': remotePath,
      });
      if (ok == true) onProgress(1.0);
      if (ok != true && !isCancelled) throw Exception('SFTP native upload failed');
    } on PlatformException {
      if (!isCancelled) rethrow;
    } finally {
      timer.cancel();
    }
    if (isCancelled) throw Exception('Cancelled');
  }
}

/// A handle to an independent SSH connection (SSHClient + its Sftp subsystem), which facilitates
/// parallel downloading and closes each connection when it is used up.
class _AuxSsh {
  final SSHClient ssh;
  final SftpClient sftp;
  _AuxSsh(this.ssh, this.sftp);

  Future<void> close() async {
    ssh.close();
    await ssh.done;
  }
}

/// Minimalist asynchronous mutex lock: string incoming tasks into a chain for sequential execution,
/// ensuring that only one task is running at the same time (setPosition + writeFrom for
/// serialization of RandomAccessFile).
class _SimpleMutex {
  Future<void> _chain = Future.value();

  Future<T> run<T>(Future<T> Function() task) {
    final completer = Completer<T>();
    _chain = _chain.then((_) => task()).then((value) {
      if (!completer.isCompleted) completer.complete(value);
    }).catchError((Object error, StackTrace stackTrace) {
      if (!completer.isCompleted) completer.completeError(error, stackTrace);
    });
    return completer.future;
  }
}
