import 'dart:io';
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:ftpconnect/ftpconnect.dart';
import 'package:path/path.dart' as p;
import 'remote_client.dart';
import 'socks5_socket.dart';

class FtpRemoteClient extends RemoteClient {
  // FTP's downloadRange uses the REST command to do server-side offset random reading and support on-demand interval streaming.
  @override
  bool get supportsRangeRead => true;
  final String host;
  final int port;
  final String username;
  final String password;

  // Per-connection SOCKS5 proxy (access FTP server in the virtual intranet).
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

  FTPConnect? _ftpConnect;
  Socket? _activeUploadControlSocket;
  Socket? _activeUploadDataSocket;
  // Separate control/data socket used for downloading (set by _downloadWithRawSocket),
  // Only by destroying it when canceling can the download in progress be immediately interrupted (otherwise the background will continue to read the socket until it is completed).
  Socket? _activeDownloadControlSocket;
  Socket? _activeDownloadDataSocket;

  /// Asynchronous mutex (Future chain): Serializes all operations that depend on the CWD state of a
  /// single connection (rename within [listDirectory] / [finalizeUpload]). FTP is a single
  /// connection protocol, CWD+LIST cannot be concurrent; concurrent LIST of the same `_ftpConnect`
  /// will cause CWD status confusion and application crash (Problem 3). This queue ensures that
  /// only one CWD related operation is executed at any time.
  Future<void>? _serialQueue;

  /// Whether there are operations being executed in the queue (used to avoid keep-alive detection
  /// and avoid idle queue jumping).
  bool _busy = false;

  /// Controls the time of the last **successful communication** on the connection.
  ///
  /// Purpose: Determine whether the connection may have been silently recycled by the
  /// server/intermediate device according to the idle timeout (TCP half-open). No error will be
  /// reported when writing commands on a half-open connection, but the response never arrives, and
  /// the client can only wait in vain for a command to time out - this is the root cause of "FTP
  /// Occasionally it takes more than ten seconds to enter the directory". This timestamp can be
  /// used to perform a 4s level NOOP detection before actually issuing the command, reducing the
  /// failure cost from 15s to 4s.
  DateTime _lastIoAt = DateTime.now();

  /// Last reconnection time. Used for reconnection cooling: when the server is really unreachable,
  /// avoid re-handshaking every time it is called (every 12s), but fail quickly (upstream
  /// finalizeUpload polls every 500ms).
  DateTime _lastReconnectAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Whether the current control connection has been judged to be invalid (must be reconnected
  /// before next use).
  bool _stale = false;

  /// Keep-alive timer: Periodic NOOP, actively maintains the control connection and will not be
  /// recycled.
  Timer? _keepAliveTimer;

  // ── Timing parameters ───────────────────────────────────────────────────────
  // are both static and writable, making it easier for native integration tests to inject very short values (see
  // test/remote/ftp_client_resilience_test.dart). Do not change the production environment.
  // Trigger chain: keepAliveInterval periodically sends NOOP to maintain the connection → set _stale if detection fails →
  // When the user operates _ensureHealthy(), reconnect immediately (instead of hitting commandTimeout and waiting in vain).

  /// The response wait for the general command (CWD/LIST/SIZE/DELE...) timed out. The upstream is
  /// fixed at 15s, and the waiting time will be amplified if the polling defect is used; 10s is
  /// enough for LAN/NAS.
  static Duration commandTimeout = Duration(seconds: 10);

  /// Timeout for connection liveness probes (NOOP) - probes are meant to "fail fast".
  static Duration probeTimeout = Duration(seconds: 4);

  /// It is worth probing once if it is idle for longer than this time (the keep-alive timer will
  /// almost never trigger when it is working normally).
  static Duration idleProbeAfter = Duration(seconds: 20);

  /// Keep-alive detection interval.
  static Duration keepAliveInterval = Duration(seconds: 20);

  /// Reconnect the cooling window.
  static Duration reconnectCooldown = Duration(seconds: 3);

  /// Create a new control connection: [timeout] is only used for TCP connections and command
  /// timeouts, and a shorter dedicated timeout for the data connection (PASV port).
  FTPConnect _buildConnection() {
    final conn = FTPConnect(
      host,
      port: port,
      user: username.isEmpty ? 'anonymous' : username,
      pass: password.isEmpty ? 'anonymous@' : password,
      timeout: commandTimeout.inSeconds,
      proxyType: proxyType,
      proxyHost: proxyHost,
      proxyPort: proxyPort,
      proxyUsername: proxyUsername,
      proxyPassword: proxyPassword,
    );
    conn.dataConnectTimeout = const Duration(seconds: 6);
    return conn;
  }

  /// Discard the current control connection: hard close (do not send QUIT to avoid another timeout
  /// on a dead connection) and mark it for reconnection.
  ///
  /// **Must be called within [_serialize]** - destroy will interrupt the command in progress. Do
  /// not reconnect here: the caller (such as upload completion) should return immediately, and
  /// reconnection is postponed until the next user triggers an operation that actually requires a
  /// connection (lazy reconnection) to avoid holding up the UI.
  void _dropConnection() {
    final conn = _ftpConnect;
    _ftpConnect = null;
    _stale = true;
    try {
      conn?.destroy();
    } catch (_) {}
  }

  /// Reestablish the control connection. **Must be called within [_serialize]. **
  ///
  /// Differences from the old implementation: ① Use [destroy] (send QUIT but not wait for a
  /// response) instead of `disconnect()` - a dead connection and wait for a QUIT response will
  /// result in a complete command timeout; ② There is a cooling window, and when the server is
  /// really unreachable, it fails quickly instead of every handshake; ③ Post null after failure to
  /// let the upper layer try again as needed.
  Future<void> _reconnectInner() async {
    final now = DateTime.now();
    if (now.difference(_lastReconnectAt) < reconnectCooldown) {
      throw Exception('FTP reconnect throttled (cooldown)');
    }
    _lastReconnectAt = now;

    try {
      _ftpConnect?.destroy();
    } catch (_) {}
    _ftpConnect = null;

    final conn = _buildConnection();
    _ftpConnect = conn;
    final ok = await conn.connect().timeout(const Duration(seconds: 12));
    if (!ok) {
      _dropConnection();
      throw Exception('FTP reconnection failed');
    }
    _stale = false;
    _lastIoAt = DateTime.now();
  }

  /// Make sure the control connection is available. **Must be called within [_serialize]. **
  ///
  /// Three situations: ① The connection is discarded/marked as invalid → reconnect immediately; ②
  /// There is no successful communication beyond [idleProbeAfter] (keep-alive may not be
  /// successful) → use [probeTimeout] to do a NOOP probe, and reconnect if failed; ③ In other
  /// cases, return directly with zero additional overhead.
  ///
  /// In this scenario where "the server quietly recycles idle connections", the worst-case scenario
  /// when entering the directory is to wait only 4s for detection timeout, instead of the old
  /// implementation of "15s command timeout + 15s QUIT waiting in vain + reconnection handshake" ≈
  /// 30s.
  Future<void> _ensureHealthy() async {
    if (_ftpConnect == null || _stale) {
      await _reconnectInner();
      return;
    }
    if (DateTime.now().difference(_lastIoAt) > idleProbeAfter) {
      try {
        await _ftpConnect!.sendCustomCommand('NOOP', responseTimeout: probeTimeout);
        _lastIoAt = DateTime.now();
      } catch (_) {
        _stale = true;
        await _reconnectInner();
      }
    }
  }

  /// Enable keep-alive: send one NOOP every [keepAliveInterval] when idle.
  ///
  /// Go through the [_serialize] queue, strictly serial with the user command (FTP request-response
  /// sequence cannot be interleaved, otherwise the response will be staggered to the next command).
  /// When the queue is busy, it is skipped directly - there is real traffic itself to keep alive.
  void _startKeepAlive() {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = Timer.periodic(keepAliveInterval, (_) {
      if (_busy) return;
      if (_ftpConnect == null || _stale) return;
      if (DateTime.now().difference(_lastIoAt) < idleProbeAfter) return;
      unawaited(_serialize(() async {
        // After joining the queue, it may have been refreshed by the previous task (indicating that the connection has just been used), and there is no need to detect it again.
        // Note: _busy cannot be checked here - _busy is always true during fn execution (determined by
        // _serialize setting), otherwise the keepalive will never be issued, and idle connections will still be recycled by the server.
        if (_ftpConnect == null || _stale) return;
        if (DateTime.now().difference(_lastIoAt) < idleProbeAfter) return;
        try {
          await _ftpConnect!.sendCustomCommand('NOOP', responseTimeout: probeTimeout);
          _lastIoAt = DateTime.now();
        } catch (_) {
          // Detection failure → only mark the failure, and reconnect to the next real operation (to avoid competing with user operations in the queue).
          _stale = true;
        }
      }));
    });
  }

  void _stopKeepAlive() {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
  }

  /// Health check: Run [_ensureHealthy] once in the [_serialize] queue.
  ///
  /// FTP is the only one among the four protocols that inherently has lazy reconnection
  /// ([_ensureHealthy] contains NOOP detection + immediate reconnection), so you only need to
  /// trigger it here: if it can pass, it is available, and if it cannot pass (the server is
  /// completely unreachable), it will report false.
  @override
  Future<bool> checkAlive() async {
    try {
      await _serialize<void>(() => _ensureHealthy());
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Put [fn] into the queue for serial execution and return the result. An exception from the
  /// previous task will not block queue advancement.
  ///
  /// Set [_busy] (keep-alive detection avoidance) during execution, and refresh [_lastIoAt]
  /// (connection health evidence) after success.
  Future<T> _serialize<T>(Future<T> Function() fn) {
    final completer = Completer<T>();
    final prev = _serialQueue ?? Future<void>.value();
    _serialQueue = prev.then((_) async {
      _busy = true;
      try {
        final result = await fn();
        _lastIoAt = DateTime.now();
        completer.complete(result);
      } catch (e) {
        completer.completeError(e);
      } finally {
        _busy = false;
      }
    }).catchError((_) {/* Swallow the exception of the previous task and continue to advance the queue */});
    return completer.future;
  }

  @override
  void cancel() {
    // The _cancelled flag of the base class must be set synchronously, otherwise isCancelled will always be false.
    // All isCancelled based cancellation checks (such as the if (isCancelled) break of the download loop)
    // All will fail.
    super.cancel();
    // Manual uploads use separate control/data sockets, which must be destroyed to immediately interrupt the transfer.
    try { _activeUploadControlSocket?.destroy(); } catch (_) {}
    try { _activeUploadDataSocket?.destroy(); } catch (_) {}
    // Downloads also use independent sockets: downloads in progress can be interrupted immediately after destruction.
    // Otherwise, the background will continue to read the data socket until the entire file transfer is completed.
    try { _activeDownloadControlSocket?.destroy(); } catch (_) {}
    try { _activeDownloadDataSocket?.destroy(); } catch (_) {}
    // Fix B (Issue 1): _ftpConnect?.disconnect() is no longer called. Browsing session _ftpConnect with
    // Decoupling of independent sockets used for transmission - download _downloadWithRawSocket (independent socket +
    // isCancelled check), the independent control/data socket is uploaded and _ftpConnect is finally rebuilt.
    // Disconnecting the browsing session does nothing to interrupt the transfer, but it will destroy the directory refresh after cancellation (in conjunction with Fix A to retain the old list,
    // But if _ftpConnect is disconnected, manual refresh will fail). Therefore only the active transport socket is destroyed on cancellation.
  }

  @override
  void resetCancel() {
    // FTP Need to reconnect after cancellation, resetCancel is called by the upper layer before transmission.
    // The base class flag must be reset here, otherwise isCancelled will always be true after a cancellation.
    // All subsequent transfers will be misjudged as canceled.
    super.resetCancel();
  }

  FtpRemoteClient({
    required this.host,
    required this.port,
    required this.username,
    required this.password,
    this.proxyType,
    this.proxyHost,
    this.proxyPort,
    this.proxyUsername,
    this.proxyPassword,
  });

  /// Control/data connection unified establishment entrance.
  ///
  /// When the SOCKS5 proxy is enabled, a transparent TCP channel is established through the proxy
  /// (the export host name is handed over to the proxy for resolution, adapting to the virtual
  /// intranet scenario where "the intranet host can only be resolved on the proxy side");
  /// otherwise, direct connection. Returns [Socket] (when proxying, it is the transparent
  /// transmission wrapper class of [Socks5Socket], and stream is a broadcast stream).
  Future<Socket> _connectViaProxy(String targetHost, int targetPort,
      {Duration timeout = const Duration(seconds: 15)}) async {
    if (_useProxy) {
      return Socks5Socket.connectViaSocks5(
        proxyHost: proxyHost!,
        proxyPort: proxyPort!,
        targetHost: targetHost,
        targetPort: targetPort,
        username: proxyUsername,
        password: proxyPassword,
        timeout: timeout,
      );
    }
    return Socket.connect(targetHost, targetPort, timeout: timeout);
  }

  @override
  Future<void> connect() async {
    _stopKeepAlive();
    // When reusing the same client and connecting repeatedly, the old connection must be hard closed (destroy does not send QUIT), otherwise it will leak.
    try {
      _ftpConnect?.destroy();
    } catch (_) {}
    _ftpConnect = null;
    _stale = false;

    // Queued connection establishment: guaranteed not to overlap with ongoing commands/keep-alive detections.
    await _serialize(() async {
      final conn = _buildConnection();
      _ftpConnect = conn;
      var success = await conn.connect();
      if (!success) {
        // Retry once before giving up
        try {
          conn.destroy();
        } catch (_) {}
        final retry = _buildConnection();
        _ftpConnect = retry;
        success = await retry.connect();
        if (!success) {
          _dropConnection();
          throw Exception('FTP connection failed: could not connect to $host:$port');
        }
      }
      _lastReconnectAt = DateTime.now();
      _lastIoAt = DateTime.now();
      _stale = false;
    }).timeout(const Duration(seconds: 30));

    _startKeepAlive();
  }

  @override
  Future<void> disconnect() async {
    _stopKeepAlive();
    final conn = _ftpConnect;
    _ftpConnect = null;
    _stale = false;
    // After the fork patch, disconnect() internally "sends QUIT but does not wait for a response", and returns immediately even if the connection is dead.
    // It will not waste a command timeout on a dead connection like upstream.
    try {
      await conn?.disconnect();
    } catch (_) {}
  }

  @override
  Future<List<RemoteFileItem>> listDirectory(String path, {bool forceRefresh = false}) async {
    // Serialization: FTP single connection, CWD+LIST cannot be concurrent (one of the root causes of crash in question 3).
    return _serialize(() => _listDirectoryInner(path, forceRefresh: forceRefresh));
  }

  /// The actual implementation of [listDirectory] (must be called within [_serialize], and locking
  /// is prohibited, otherwise finalizeUpload will deadlock when called with a lock).
  Future<List<RemoteFileItem>> _listDirectoryInner(String path, {bool forceRefresh = false}) async {
    // The connection may have been silently recycled by the server (idle timeout) or actively discarded by the upload end: first detect on demand/
    // Reconnect. The old implementation only does null checking here, so CWD on the dead connection has to wait for a command timeout in vain
    // (15s) before throwing an error, and then disconnect() before reconnecting waited in vain for 15s on QUIT - total
    // ≈30s is the direct reason why "occasionally I have to wait a long time to enter the directory".
    await _ensureHealthy();

    final targetPath = (path.isEmpty || path == '/') ? '/' : path;

    List<FTPEntry> allEntries;
    try {
      allEntries = await _listCurrentDirectory(targetPath);
    } catch (e) {
      // List failure (network jitter/server temporary lock directory/CWD drift): Retry after reconnecting.
      // Reconnecting will reset the session's current working directory to prevent residual CWD status from affecting subsequent navigation.
      _stale = true;
      await _reconnectInner();
      allEntries = await _listCurrentDirectory(targetPath);
    }

    final list = <RemoteFileItem>[];
    for (final entry in allEntries) {
      if (entry.name == '.' || entry.name == '..') continue;
      if (entry.type == FTPEntryType.unknown) continue;

      final fullPath = path == '/' ? '/${entry.name}' : '$path/${entry.name}';
      final isDir = entry.type == FTPEntryType.dir;

      list.add(RemoteFileItem(
        name: entry.name,
        path: fullPath,
        isDirectory: isDir,
        size: entry.size ?? 0,
        modified: entry.modifyTime ?? DateTime.now(),
      ));
    }
    return list;
  }

  /// Switch to [targetPath] and list the contents of the "current working directory".
  ///
  /// Critical fix: [FTPConnect.listDirectoryContent] for ftpconnect always lists FTP for sessions
  /// The current working directory (CWD) without any path parameters. If [changeDirectory] is not preceded by [changeDirectory] in the list, no matter
  /// No matter what path is passed in, CWD will be listed, resulting in:
  /// - After clicking on a subfolder, the list looks "unchanged" (actually the parent directory is still listed) → appears as "no response when clicked";
  /// - After other operations (upload/delete/rename) change CWD, the list will list the wrong directory → behave as
  /// "Enter directory is occasionally empty."
  /// Therefore, here we first CWD go to the target directory and then LIST.
  Future<List<FTPEntry>> _listCurrentDirectory(String targetPath) async {
    if (targetPath != '/') {
      final ok = await _ftpConnect!
          .changeDirectory(targetPath)
          .timeout(const Duration(seconds: 30));
      if (!ok) throw Exception('Cannot open directory: $targetPath');
    } else {
      // Root directory: try CWD/. After logging in to some servers, CWD is already in the root directory, even if CWD /
      // It will not be affected if the return fails. You can just list it according to the current working directory to ensure that the root directory is always available.
      try {
        await _ftpConnect!
            .changeDirectory('/')
            .timeout(const Duration(seconds: 30));
      } catch (_) {
        // Ignore, continue listing in the current working directory
      }
    }
    return await _ftpConnect!
        .listDirectoryContent()
        .timeout(const Duration(seconds: 30));
  }

  @override
  Future<void> createDirectory(String path) async {
    // Share the same control connection with listDirectory and must go to the same queue: CWD/MKD If with concurrent
    // CWD+LIST interleaving will lead to response misalignment and CWD drift, which will trigger "list failure → reconnection"
    // Long wait path (this path cost ≈30s each time in the old implementation).
    await _serialize(() => _createDirectoryInner(path));
  }

  Future<void> _createDirectoryInner(String path) async {
    await _ensureHealthy();
    final dirName = p.basename(path);
    final parentPath = p.dirname(path);

    if (parentPath.isNotEmpty && parentPath != '/') {
      await _ftpConnect!.changeDirectory(parentPath);
    }

    final ok = await _ftpConnect!.makeDirectory(dirName);
    if (!ok) throw Exception('Failed to create directory: $path');
  }

  @override
  Future<void> createFile(String path) async {
    await _serialize(() => _createFileInner(path));
  }

  Future<void> _createFileInner(String path) async {
    await _ensureHealthy();
    final fileName = p.basename(path);
    final parentPath = p.dirname(path);
    if (parentPath.isNotEmpty && parentPath != '/') {
      await _ftpConnect!.changeDirectory(parentPath);
    }
    // Create empty file by uploading zero bytes
    final tempFile = File('${Directory.systemTemp.path}/.empty_${DateTime.now().millisecondsSinceEpoch}');
    await tempFile.writeAsString('');
    try {
      await _ftpConnect!.uploadFile(
        tempFile,
        sRemoteName: fileName,
      );
    } finally {
      if (await tempFile.exists()) await tempFile.delete();
    }
  }

  @override
  Future<void> delete(String path, bool isDir) async {
    await _serialize(() => _deleteInner(path, isDir));
  }

  Future<void> _deleteInner(String path, bool isDir) async {
    await _ensureHealthy();
    // FTP Deletion of files occasionally fails due to network jitter or server lock. Add retry logic.
    const maxRetries = 3;
    Exception? lastError;
    for (int attempt = 0; attempt < maxRetries; attempt++) {
      try {
        if (isDir) {
          // Switch to the parent directory first, then delete the subdirectory
          final parentPath = p.dirname(path);
          final dirName = p.basename(path);
          if (parentPath.isNotEmpty && parentPath != '/') {
            await _ftpConnect!.changeDirectory(parentPath);
          } else {
            await _ftpConnect!.changeDirectory('/');
          }
          final ok = await _ftpConnect!
              .deleteDirectory(dirName)
              .timeout(const Duration(seconds: 30));
          if (!ok) throw Exception('Failed to delete directory: $path');
        } else {
          final fileName = p.basename(path);
          final parentPath = p.dirname(path);
          if (parentPath.isNotEmpty && parentPath != '/') {
            await _ftpConnect!.changeDirectory(parentPath);
          }
          final ok = await _ftpConnect!
              .deleteFile(fileName)
              .timeout(const Duration(seconds: 30));
          if (!ok) throw Exception('Failed to delete file: $path');
        }
        return; // Return directly if successful
      } on TimeoutException {
        lastError = Exception('FTP delete timed out');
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
            msg.contains('550')) {
          rethrow;
        }
        // Other errors (network jitter, server lock file, etc.) retry after delay
        if (attempt < maxRetries - 1) {
          await Future.delayed(Duration(milliseconds: 500 * (attempt + 1)));
        }
      }
    }
    // All retries fail, throwing the last error
    throw Exception('FTP delete failed after $maxRetries attempts: $lastError');
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    await _serialize(() => _renameInner(oldPath, newPath));
  }

  Future<void> _renameInner(String oldPath, String newPath) async {
    await _ensureHealthy();
    final ok = await _ftpConnect!.rename(oldPath, newPath);
    if (!ok) throw Exception('Failed to rename: $oldPath -> $newPath');
  }

  @override
  Future<void> downloadFile(
    String remotePath,
    String localPath,
    Function(double progress) onProgress,
  ) async {
    // Note: This does not require a browsing connection to exist. Main path [_downloadWithRawSocket] used
    // Separate control/data connections, independent of `_ftpConnect`; browsing connections will be inactive after upload completion
    // Discard (_stale), if an error is thrown directly here, the user will see "Cannot download/play just after uploading".
    // The only thing that really depends on `_ftpConnect` is the ftpconnect path below, check where it is placed.

    // Try raw socket download first — it writes data to disk with periodic
    // flushing, which is critical for the streaming proxy to read data
    // while the download is in progress. ftpconnect's downloadFile buffers
    // data in its IOSink and may not flush to disk until completion.
    try {
      await _downloadWithRawSocket(remotePath, localPath, onProgress);
      return;
    } catch (e) {
      // Exceptions caused by cancellation (isCancelled is true) will no longer fall back to non-cancellable
      // ftpconnect buffer path, otherwise it will "click cancel and the download will still be completed in the background."
      if (isCancelled) {
        try { File(localPath).deleteSync(); } catch (_) {}
        throw Exception('Cancelled');
      }
      debugPrint('FTP raw socket download failed, falling back to ftpconnect: $e');
    }

    // Fallback: use ftpconnect's downloadFile (buffers entire download in IOSink)
    // This path relies on the shared control connection (CWD), so the connection check is done here.
    if (_ftpConnect == null) throw Exception('FTP not connected');
    final fileName = p.basename(remotePath);
    final parentPath = p.dirname(remotePath);

    // Navigate to the parent directory of the file
    if (parentPath.isNotEmpty && parentPath != '/') {
      final ok = await _ftpConnect!.changeDirectory(parentPath);
      if (!ok) throw Exception('Cannot open directory: $parentPath');
    }

    final localFile = File(localPath);
    if (!localFile.parent.existsSync()) {
      localFile.parent.createSync(recursive: true);
    }

    onProgress(0.0);

    // Timeout proportional to file size: 5min base + 2s per MB
    int timeoutMinutes = 30;
    try {
      final size = await _ftpConnect!.sizeFile(fileName).timeout(const Duration(seconds: 10));
      if (size > 0) {
        timeoutMinutes = (size ~/ (1024 * 1024 * 50)).clamp(5, 120) + 5;
      }
    } catch (_) {}

    final ok = await _ftpConnect!
        .downloadFile(
          fileName,
          localFile,
          onProgress: (progressPercent, received, fileSize) {
            // The bottom path also responds to cancellation: ftpconnect will buffer the entire file to IOSink.
            // If it is not intercepted here, the cancellation will be invalid (the download will continue in the background until it is completed).
            if (isCancelled) {
              throw Exception('Cancelled');
            }
            onProgress((progressPercent / 100.0).clamp(0.0, 1.0));
          },
        )
        .timeout(Duration(minutes: timeoutMinutes));

    if (!ok) throw Exception('Download failed for: $remotePath');
    // After the download is completed, if it is in a canceled state (onProgress interception does not take effect), half of the file will be deleted and thrown.
    if (isCancelled) {
      try { localFile.deleteSync(); } catch (_) {}
      throw Exception('Cancelled');
    }
    onProgress(1.0);
  }

  @override
  Future<void> downloadRange(String remotePath, String localPath, int startByte, int length) async {
    // It also does not rely on the browsing connection: independent socket + REST offset reading, the browsing connection is in lazy reconnection
    // The media streaming/Range agent should still work normally when in standby state (_stale).
    // Reuse raw socket implementation, specify the starting offset through the FTP REST command, and limit the read length
    await _downloadWithRawSocket(
      remotePath,
      localPath,
      (_) {},
      startByte: startByte,
      maxLength: length,
    );
  }

  /// Raw socket FTP download with periodic disk flushing.
  ///
  /// Opens a SEPARATE control+data connection to the FTP server (independent from the ftpconnect
  /// session used for listing/uploading). This is needed because ftpconnect's
  /// [FTPConnect.downloadFile] buffers all data in an internal IOSink that only flushes when the
  /// download completes — making it impossible for the streaming proxy to read data mid-download.
  ///
  /// This implementation writes data in 32KB chunks, flushing to disk after each chunk and yielding
  /// the event loop, so the streaming proxy can read data as it arrives.
  Future<void> _downloadWithRawSocket(
    String remotePath,
    String localPath,
    Function(double progress) onProgress, {
    int startByte = 0,
    int? maxLength,
  }) async {
    Socket? controlSocket;
    Socket? dataSocket;
    IOSink? sink;
    StreamSubscription? controlSub;

    try {
      // Connect control connection
      controlSocket = await _connectViaProxy(host, port,
          timeout: const Duration(seconds: 15));
      _activeDownloadControlSocket = controlSocket;

      final buffer = <int>[];
      Completer<String>? responseCompleter;

      controlSub = controlSocket.listen(
        (data) {
          buffer.addAll(data);
          // Parse complete FTP response lines (terminated by \r\n)
          while (true) {
            final str = String.fromCharCodes(buffer);
            final crlfIndex = str.indexOf('\r\n');
            if (crlfIndex < 0) break;
            final line = str.substring(0, crlfIndex);
            buffer.removeRange(0, crlfIndex + 2);
            // Final line of a response: 3-digit code followed by space
            if (line.length >= 4 && line[3] == ' ') {
              final c = responseCompleter;
              responseCompleter = null;
              c?.complete(line);
              break;
            }
            // Multi-line response (code + '-') — keep reading
          }
        },
        onError: (e) {
          final c = responseCompleter;
          responseCompleter = null;
          c?.completeError(e);
        },
        onDone: () {
          final c = responseCompleter;
          responseCompleter = null;
          c?.completeError(Exception('Control connection closed'));
        },
      );

      Future<String> sendCommand(String cmd) {
        responseCompleter = Completer<String>();
        controlSocket!.write('$cmd\r\n');
        return responseCompleter!.future.timeout(const Duration(seconds: 15));
      }

      // Read welcome banner — server sends it immediately on connect.
      // Do not use sendCommand('') (an empty command will cause the server to return a 500 error, breaking the protocol sequence).
      // Waits for responseCompleter to be populated by the control connection's listen callback.
      responseCompleter = Completer<String>();
      try {
        await responseCompleter!.future.timeout(const Duration(seconds: 5));
      } catch (_) {}

      // Authenticate
      final user = username.isEmpty ? 'anonymous' : username;
      final pass = password.isEmpty ? 'anonymous@' : password;
      final userResp = await sendCommand('USER $user');
      if (userResp.startsWith('3')) {
        // 331 — password required
        await sendCommand('PASS $pass');
      }

      // Binary mode
      await sendCommand('TYPE I');

      // Try quick query SIZE (3 seconds timeout), if failed, use 0 (the progress is not updated but the data is downloaded immediately)
      int fileSize = 0;
      try {
        final sizeResp = await sendCommand('SIZE $remotePath')
            .timeout(const Duration(seconds: 3));
        // SIZE The response is of the form "213 1234567" (status code + space + number of bytes in the file).
        // The number after the status code must be taken, not the first number - otherwise the status code 213 will be
        // As the file size, the progress reaches 100% after downloading 213 bytes (the progress bar is instantly full).
        final match = RegExp(r'^\d{3}[ -](\d+)').firstMatch(sizeResp.trim());
        if (match != null) {
          fileSize = int.tryParse(match.group(1)!) ?? 0;
        } else {
          // Get the bottom of it: take the last purely numeric field
          final parts = sizeResp.trim().split(RegExp(r'\s+'));
          if (parts.length >= 2) fileSize = int.tryParse(parts.last) ?? 0;
        }
      } catch (_) {
        // SIZE Query timed out or failed - download continues, progress cannot be reported in bytes
      }

      // Enter passive mode
      final pasvResp = await sendCommand('PASV');
      final pasvPort = _parsePasvPort(pasvResp);

      // Connect data socket
      dataSocket = await _connectViaProxy(host, pasvPort,
          timeout: const Duration(seconds: 15));
      _activeDownloadDataSocket = dataSocket;

      // FTP REST Command: Specify download starting byte offset (for range download)
      if (startByte > 0) {
        await sendCommand('REST $startByte');
      }

      // Issue RETR — Send command and wait for 150/125 to respond
      // Don't use sendCommand('') (empty command hack breaks protocol sequence)
      controlSocket.write('RETR $remotePath\r\n');
      responseCompleter = Completer<String>();
      try {
        await responseCompleter!.future.timeout(const Duration(seconds: 10));
      } catch (_) {}

      // Prepare local file
      final file = File(localPath);
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      sink = file.openWrite();

      // Read data from data socket, write to file with periodic flushing.
      // The first block is flushed immediately (to allow the agent to see the data as soon as possible), and subsequent blocks are flushed every 1MB.
      // Key fix: Originally flushing every 64KB, "await sink.flush()" will get stuck under Gigabit network.
      // Read loop, shrink TCP receiving window, causing the server to be limited to 30-40MB/s; enlarge to 1MB and then read
      // The loop is almost uninterrupted, and FTP download can run to full bandwidth (same idea as uploading 512KB flush).
      // (Use 512KB flush for upload, which is full speed; download and write to disk are slightly slower, so use a larger 1MB interval.)
      int downloaded = 0;
      int sinceFlush = 0;
      bool isFirstChunk = true;
      const flushInterval = 1024 * 1024; // 1MB

      await for (final chunk in dataSocket) {
        if (isCancelled) break;
        if (maxLength != null && downloaded + chunk.length > maxLength) {
          // The upper limit of the request range is reached, and only the remaining required bytes are written.
          sink.add(chunk.sublist(0, maxLength - downloaded));
          downloaded = maxLength;
          break;
        }
        sink.add(chunk);
        downloaded += chunk.length;
        sinceFlush += chunk.length;
        if (fileSize > 0) {
          onProgress((downloaded / fileSize).clamp(0.0, 1.0));
        }
        if (isFirstChunk || sinceFlush >= flushInterval) {
          await sink.flush();
          sinceFlush = 0;
          isFirstChunk = false;
        }
        if (maxLength != null && downloaded >= maxLength) break;
      }

      if (isCancelled) {
        // Delete local unfinished half files when canceling to prevent users from seeing false successful files.
        try { file.deleteSync(); } catch (_) {}
        throw Exception('Cancelled');
      }

      await sink.flush();
      await sink.close();
      sink = null;

      await dataSocket.close();
      dataSocket = null;

      // Not waiting for the final 226 response: 150 responseCompleter is set to null when the response is complete,
      // 226 is discarded by the listen callback when it arrives. The wait here must wait for the 5s timeout - old implementation
      // Wait 5 seconds at the end of each download (including streaming proxy's on-demand seek downloadRange).
      // It takes 6-8 seconds for the player to get the data after dragging, and mpv seek times out and jumps back to the original position.
      // The data flow (dataSocket done) means that the transmission is completed, just QUIT; the server will then send
      // The 226/221 response is discarded harmlessly.

      // Quit
      controlSocket.write('QUIT\r\n');
      onProgress(1.0);
      } finally {
        await controlSub?.cancel();
        try { await sink?.close(); } catch (_) {}
        try { await dataSocket?.close(); } catch (_) {}
        try { await controlSocket?.close(); } catch (_) {}
        _activeDownloadControlSocket = null;
        _activeDownloadDataSocket = null;
      }
  }

  /// Parse the data port from a PASV response like: `227 Entering Passive Mode (192,168,1,1,4,1)`
  int _parsePasvPort(String response) {
    final match =
        RegExp(r'\((\d+),(\d+),(\d+),(\d+),(\d+),(\d+)\)').firstMatch(response);
    if (match == null) throw Exception('Invalid PASV response: $response');
    final p1 = int.parse(match.group(5)!);
    final p2 = int.parse(match.group(6)!);
    return p1 * 256 + p2;
  }

  @override
  Future<void> uploadFile(
    String localPath,
    String remotePath,
    Function(double progress) onProgress,
  ) async {
    // Upload uses independent control/data socket and does not rely on browsing connection `_ftpConnect`
    // (The uploadFile ending itself will actively discard it), so no connection check is done here.

    final localFile = File(localPath);
    if (!localFile.existsSync()) throw Exception('Local file not found: $localPath');

    final remoteFileName = p.basename(remotePath);
    final remoteDir = p.dirname(remotePath);

    Socket? controlSocket;
    Socket? dataSocket;
    StreamSubscription? controlSub;
    Completer<String>? responseCompleter;

    try {
      // Independently establish a control connection: use dataSocket.addStream for uploadFile of ftpconnect.
      // Unable to respond to cancellation and default ASCII transfer corrupts binary. Here STOR is implemented manually,
      // Read the local file in chunks and check isCancelled, and destroy the socket immediately when canceled.
      controlSocket = await _connectViaProxy(host, port,
          timeout: const Duration(seconds: 15));
      _activeUploadControlSocket = controlSocket;

      final buffer = <int>[];
      controlSub = controlSocket.listen(
        (data) {
          buffer.addAll(data);
          while (true) {
            final str = String.fromCharCodes(buffer);
            final crlfIndex = str.indexOf('\r\n');
            if (crlfIndex < 0) break;
            final line = str.substring(0, crlfIndex);
            buffer.removeRange(0, crlfIndex + 2);
            // Final line: 3-digit code followed by space
            if (line.length >= 4 && line[3] == ' ') {
              final c = responseCompleter;
              responseCompleter = null;
              c?.complete(line);
              break;
            }
            // Multi-line response (code + '-') — keep reading
          }
        },
        onError: (e) {
          final c = responseCompleter;
          responseCompleter = null;
          c?.completeError(e);
        },
        onDone: () {
          final c = responseCompleter;
          responseCompleter = null;
          c?.completeError(Exception('Control connection closed'));
        },
      );

      Future<String> sendCommand(String cmd) {
        responseCompleter = Completer<String>();
        controlSocket!.write('$cmd\r\n');
        return responseCompleter!.future.timeout(const Duration(seconds: 15));
      }

      // Read welcome banner
      responseCompleter = Completer<String>();
      try {
        await responseCompleter!.future.timeout(const Duration(seconds: 5));
      } catch (_) {}

      // Authenticate
      final user = username.isEmpty ? 'anonymous' : username;
      final pass = password.isEmpty ? 'anonymous@' : password;
      final userResp = await sendCommand('USER $user');
      if (userResp.startsWith('3')) {
        await sendCommand('PASS $pass');
      }

      // Binary mode — critical for video and other binary files
      await sendCommand('TYPE I');

      // Navigate to destination directory and create if needed
      if (remoteDir.isNotEmpty && remoteDir != '/') {
        try {
          await sendCommand('CWD $remoteDir');
        } catch (_) {
          await sendCommand('MKD $remoteDir');
          await sendCommand('CWD $remoteDir');
        }
      }

      // Passive mode
      final pasvResp = await sendCommand('PASV');
      final pasvPort = _parsePasvPort(pasvResp);

      // Connect data socket
      dataSocket = await _connectViaProxy(host, pasvPort,
          timeout: const Duration(seconds: 15));
      _activeUploadDataSocket = dataSocket;

      // Issue STOR — wait for 150/125 after sending command
      controlSocket.write('STOR $remoteFileName\r\n');
      responseCompleter = Completer<String>();
      try {
        await responseCompleter!.future.timeout(const Duration(seconds: 10));
      } catch (_) {}

      onProgress(0.0);

      final fileSize = localFile.lengthSync();
      int uploaded = 0;
      int sinceFlush = 0;

      // Use a 1MB readBuffer for reading via RandomAccessFile, instead of the 64KB default chunking of openRead().
      // Larger read blocks reduce the number of dataSocket.add() calls and the number of TCP packets, improving upload throughput.
      // The flush interval has also been increased from 512KB to 1MB, which is symmetrical with the download path, reducing flush blocking and interrupting the sending cycle.
      final raf = await localFile.open();
      const chunkSize = 1024 * 1024; // 1MB
      final readBuffer = Uint8List(chunkSize);
      try {
        while (true) {
          if (isCancelled) {
            try { dataSocket.destroy(); } catch (_) {}
            _activeUploadDataSocket = null;
            try { await _abortAndCleanupUpload(remoteDir, remoteFileName); } catch (_) {}
            throw Exception('Cancelled');
          }
          final n = await raf.readInto(readBuffer);
          if (n <= 0) break;
          // Only send the bytes actually read (the last chunk may be less than 1MB)
          final chunk = n < chunkSize ? Uint8List.sublistView(readBuffer, 0, n) : readBuffer;
          dataSocket.add(chunk);
          uploaded += n;
          sinceFlush += n;
          // Flush every 1MB to ensure data is actually sent from the Dart Socket buffer to the network.
          if (sinceFlush >= chunkSize) {
            await dataSocket.flush();
            sinceFlush = 0;
          }
          if (fileSize > 0) {
            onProgress((uploaded / fileSize).clamp(0.0, 0.95));
          }
        }
      } finally {
        await raf.close();
      }

      await dataSocket.flush();
      await dataSocket.close();
      dataSocket = null;
      _activeUploadDataSocket = null;

      // Cancellation may occur during the window period when the data has just been written and 226 has not yet been read; at this time, it is directly regarded as cancellation.
      // Avoid waiting for a 226 response from the server (up to 10s) causing the progress dialog to get stuck.
      if (isCancelled) {
        throw Exception('Cancelled');
      }

      // Read final 226 response
      responseCompleter = Completer<String>();
      try {
        await responseCompleter!.future.timeout(const Duration(seconds: 10));
      } catch (_) {}

      // Graceful quit
      try { controlSocket.write('QUIT\r\n'); } catch (_) {}

      // Note: Here **no longer** synchronizes waiting for server-side finalization (the previous _waitForUploadFinalized
      // It will block uploadFile from returning, causing the progress dialog to be stuck at 100% for a long time). Server side renamed
      // Waiting for the provider to poll loadDirectory asynchronously in the background is completed, and the UI can respond throughout the process.
      onProgress(1.0);
    } catch (e) {
      // cancel() will destroy the socket, and the upload in progress will throw an exception here; it should be regarded as canceled at this time
      if (isCancelled) throw Exception('Cancelled');
      rethrow;
    } finally {
      await controlSub?.cancel();
      try { dataSocket?.destroy(); } catch (_) {}
      try { controlSocket?.destroy(); } catch (_) {}
      _activeUploadDataSocket = null;
      _activeUploadControlSocket = null;

      // After the independent control/data connection used by the upload is disconnected, some FTP servers will reset or affect the main
      // listing session, causing subsequent listDirectory to hang on the old _ftpConnect.
      //
      // The old implementation is "disconnect + immediate reconnect": if you disconnect on a dead connection, you will lose a command in vain
      // Timeout, the user can only wait while clicking on the directory during the reconnection handshake. Now change to **take the queue and discard** the old connection and
      // Mark for reconnection - uploadFile returns immediately, reconnection is deferred until next browse/refresh (lazy, on-demand).
      unawaited(_serialize(() async {
        _dropConnection();
      }));
    }
  }

  /// Clean up the server-side residue when canceling the upload: delete half of the uploaded target
  /// file, and the file-<random number> temporary file generated by the server (such as Feiniu NAS)
  /// during STOR.
  ///
  /// The server may still be in an abnormal state interrupted by STOR at the moment of
  /// cancellation. The deletion of the reused main listing session ([_ftpConnect]) is easy to get
  /// stuck or fail. Therefore, a **new independent connection** is used to perform the deletion,
  /// and "list verification" is used to confirm that the residue is indeed cleared; there is a
  /// timeout protection throughout the process to avoid dragging [uploadFile] back and causing the
  /// progress dialog to get stuck. Cleanup failures will not be swallowed silently - logs will be
  /// recorded and retried up to 3 times to ensure that residual files (target + temporary) are
  /// deleted as much as possible.
  Future<void> _abortAndCleanupUpload(String remoteDir, String remoteFileName) async {
    const maxAttempts = 3;
    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      FTPConnect? cleanupConn;
      try {
        await (() async {
          cleanupConn = FTPConnect(
            host,
            port: port,
            user: username.isEmpty ? 'anonymous' : username,
            pass: password.isEmpty ? 'anonymous@' : password,
            timeout: 15,
            proxyType: proxyType,
            proxyHost: proxyHost,
            proxyPort: proxyPort,
            proxyUsername: proxyUsername,
            proxyPassword: proxyPassword,
          );
          final ok = await cleanupConn!.connect().timeout(const Duration(seconds: 15));
          if (!ok) throw Exception('cleanup connect failed');

          // Delete the target file (if the server has written half of the target file).
          try {
            if (remoteDir.isNotEmpty && remoteDir != '/') {
              await cleanupConn!.changeDirectory(remoteDir).timeout(const Duration(seconds: 15));
            } else {
              await cleanupConn!.changeDirectory('/').timeout(const Duration(seconds: 15));
            }
            await cleanupConn!.deleteFile(remoteFileName).timeout(const Duration(seconds: 15));
          } catch (e) {
            debugPrint('FTP cleanup delete target failed (may not exist): $e');
          }

          // Delete all file-<random> temporary files.
          try {
            final items = await _listWith(cleanupConn!, remoteDir);
            final cutoff = DateTime.now().subtract(const Duration(seconds: 300));
            for (final item in items) {
              if (item.isDirectory) continue;
              if (item.name == remoteFileName) continue;
              if (RegExp(r'^file-\d+(\.|$)').hasMatch(item.name) &&
                  item.modified.isAfter(cutoff)) {
                try {
                  await cleanupConn!.deleteFile(item.name).timeout(const Duration(seconds: 15));
                } catch (e) {
                  debugPrint('FTP cleanup delete temp failed: $e');
                }
              }
            }
          } catch (e) {
            debugPrint('FTP cleanup list temp failed: $e');
          }
        })().timeout(const Duration(seconds: 10));

        // Verification: List the directory and confirm that the target and temporary files have disappeared before the cleanup is considered successful.
        try {
          final remaining = await _listWith(cleanupConn!, remoteDir);
          final stillThere = remaining.any((it) =>
              !it.isDirectory &&
              (it.name == remoteFileName || RegExp(r'^file-\d+(\.|$)').hasMatch(it.name)));
          if (!stillThere) return; // Cleanup successful, no need to retry
        } catch (_) {}
      } catch (e) {
        debugPrint('FTP _abortAndCleanupUpload attempt $attempt failed: $e');
      } finally {
        try { await cleanupConn?.disconnect(); } catch (_) {}
      }
      await Future.delayed(const Duration(milliseconds: 500));
    }
  }

  /// Use the given [conn] (instead of [this._ftpConnect]) to list the [path] content to facilitate
  /// independent connection operations in scenarios such as cancellation cleanup and avoid reusing
  /// sessions that may be in an abnormal state.
  Future<List<RemoteFileItem>> _listWith(FTPConnect conn, String path) async {
    final targetPath = (path.isEmpty || path == '/') ? '/' : path;
    if (targetPath != '/') {
      final ok = await conn.changeDirectory(targetPath).timeout(const Duration(seconds: 30));
      if (!ok) throw Exception('Cannot open directory: $targetPath');
    } else {
      try {
        await conn.changeDirectory('/').timeout(const Duration(seconds: 30));
      } catch (_) {}
    }
    final entries = await conn.listDirectoryContent().timeout(const Duration(seconds: 30));
    final list = <RemoteFileItem>[];
    for (final entry in entries) {
      if (entry.name == '.' || entry.name == '..') continue;
      if (entry.type == FTPEntryType.unknown) continue;
      final fullPath = path == '/' ? '/${entry.name}' : '$path/${entry.name}';
      list.add(RemoteFileItem(
        name: entry.name,
        path: fullPath,
        isDirectory: entry.type == FTPEntryType.dir,
        size: entry.size ?? 0,
        modified: entry.modifyTime ?? DateTime.now(),
      ));
    }
    return list;
  }

  /// Finalization after uploading: Part FTP/NAS writes the real data to the file-<random> temporary
  /// file during STOR, and then closes the data connection before renaming it to the target file.
  ///
  /// **The only reliable criterion to determine whether "finalized" can be returned** is: the
  /// **target file exists** in the directory and **no file-<random> temporary files** remain, and
  /// the target size reaches the standard. As long as there are temporary files remaining, it is
  /// considered that the server is still finalizing (renaming), and returns false to wait for the
  /// next polling.
  ///
  /// **Important (data integrity)**: This method will actively rename the temporary file to the
  /// target file only when "the temporary file is complete and the target is missing"; **Never
  /// delete** the temporary file - the server is still flushing/renaming the memory data after the
  /// upload is completed. At this time, the temporary file seen by LIST may be "incomplete", and
  /// rash deletion will directly destroy the newly uploaded file (shown as "the directory is empty,
  /// and the file is still lost after refreshing/restarting").
  ///
  /// Return value: Whether the target file has been finalized (exists, no temporary files, and the
  /// size reaches the standard).
  Future<bool> finalizeUpload(String remoteDir, String targetName, int expectedSize) async {
    // ⚠️ Here **cannot** directly return false when `_ftpConnect == null`: the upload end will be actively discarded
    // Browse connection (_stale + null), if there is a short circuit here, polling after uploading will never get true.
    // The performance is "the progress bar disappears but the file does not appear for a long time." Enter the queue instead, by _ensureHealthy()
    // Continue after lazy reconnection.
    try {
      // Executed within [_serialize]: This method will LIST and changeDirectory in the rename branch,
      // Shares the same single connection with concurrent manual flush LIST and must be serialized to avoid CWD garbled (Issue 3).
      //
      // ⚠️ The outer timeout **must be greater than** the internal command timeout: the outer timeout will not cancel the internal command still in progress
      // FTP command, its response will be misaligned with the next command when it arrives later, upgrading "a slow response" to
      // "The entire connection is disordered + reconnection (old path ≈30s)". Only final insurance is done here (40s > CWD 10s +
      // LIST 10s worst combination).
      return await _serialize(() => _finalizeUploadInner(remoteDir, targetName, expectedSize))
          .timeout(const Duration(seconds: 40));
    } catch (e) {
      debugPrint('FTP finalizeUpload error: $e');
      return false;
    }
  }

  Future<bool> _finalizeUploadInner(String remoteDir, String targetName, int expectedSize) async {
    // Directly call _listDirectoryInner (within the lock) to avoid repeated locking deadlock through the public listDirectory.
    final items = await _listDirectoryInner(remoteDir, forceRefresh: true);
    RemoteFileItem? tempItem;
    RemoteFileItem? targetItem;
    for (final item in items) {
      if (item.isDirectory) continue;
      if (RegExp(r'^file-\d+(\.|$)').hasMatch(item.name)) {
        // Get the latest created temporary file (there may be historical temporary files left on the server)
        if (tempItem == null || item.modified.isAfter(tempItem.modified)) {
          tempItem = item;
        }
      } else if (item.name == targetName) {
        targetItem = item;
      }
    }

    // There are temporary files left: decide whether to actively finalize or continue to wait based on the integrity.
    if (tempItem != null) {
      // Temporary file is complete (required size or unknown expected size)
      if (expectedSize <= 0 || tempItem.size >= (expectedSize * 0.95).round()) {
        // The target file does not exist → Actively rename (Feiniu NAS coverage scenario: the server will not automatically rename)
        if (targetItem == null) {
          try {
            if (remoteDir.isNotEmpty && remoteDir != '/') {
              await _ftpConnect!
                  .changeDirectory(remoteDir)
                  .timeout(const Duration(seconds: 15));
            } else {
              await _ftpConnect!
                  .changeDirectory('/')
                  .timeout(const Duration(seconds: 15));
            }
            // Already within [_serialize] (finalizeUpload holds the lock), the internal implementation must be called,
            // Otherwise, it will lock itself twice and cause deadlock.
            await _renameInner(tempItem.name, targetName);
            return true;
          } catch (e) {
            debugPrint('FTP finalizeUpload rename failed: $e');
            return false;
          }
        }
        // The target file already exists → the server is processing it by itself (such as openlist streaming writing target
        // document). **Do not actively rename**: some servers (such as openlist local storage)
        // The rename may degenerate into "copy+delete", which for large files will result in re-uploading
        // Considerable amount of data copying. Just wait for the server to clean up the temporary files on its own.
        if (expectedSize > 0 && targetItem.size < (expectedSize * 0.95).round()) {
          return false; // The target file size does not meet the target, continue to wait.
        }
        return true; // The target file has reached the standard, and the temporary files are cleared by the server.
      }
      // The temporary file is incomplete → The server is still flushing the disk, waiting, and will never delete it.
      return false;
    }

    // There are no temporary files:
    if (targetItem == null) {
      // The target does not exist either → it has not been placed yet, continue to wait.
      return false;
    }
    // Target exists and no temporary files → Verify size (if expected size is known).
    if (expectedSize > 0 && targetItem.size < (expectedSize * 0.95).round()) {
      // Insufficient size: It may be an old file or incomplete upload, please continue waiting.
      return false;
    }
    return true;
  }

  /// List the directory contents (with reconnection protection) for reuse by finalizeUpload to
  /// avoid LIST getting stuck on abnormal sessions. Note: The caller must be in [_serialize] (such
  /// as finalizeUpload), or serialize by itself, so [_listDirectoryInner] is called directly here
  /// (no longer locked by the public listDirectory).
  Future<List<RemoteFileItem>> listDirectoryContentSafe(String targetPath) async {
    try {
      return await _listDirectoryInner(targetPath, forceRefresh: true);
    } catch (e) {
      // List failure: Reconnect once and try again (hardly close the old connection and no longer take the QUIT white waiting path).
      _stale = true;
      await _reconnectInner();
      return await _listDirectoryInner(targetPath, forceRefresh: true);
    }
  }

  @override
  Future<int> getFileSize(String remotePath) async {
    return _serialize(() => _getFileSizeInner(remotePath));
  }

  Future<int> _getFileSizeInner(String remotePath) async {
    // Queuing: CWD will interrupt concurrent list commands and trigger response misalignment.
    await _ensureHealthy();
    final fileName = p.basename(remotePath);
    final parentPath = p.dirname(remotePath);

    try {
      if (parentPath.isNotEmpty && parentPath != '/') {
        final ok = await _ftpConnect!.changeDirectory(parentPath)
            .timeout(const Duration(seconds: 15));
        if (!ok) return -1;
      } else {
        await _ftpConnect!.changeDirectory('/')
            .timeout(const Duration(seconds: 15));
      }
      final size = await _ftpConnect!.sizeFile(fileName).timeout(const Duration(seconds: 15));
      return size >= 0 ? size : -1;
    } catch (_) {
      return -1;
    }
  }

  @override
  Future<String?> getStreamUrl(String remotePath) async => null;
}
