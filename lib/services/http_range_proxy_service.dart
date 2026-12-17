import 'dart:async';
import 'dart:io';

import 'package:mime/mime.dart';

import 'remote/remote_client.dart';
import 'webdav_debug_log.dart';

/// Generic **On-demand Range** inverse service (remote file streaming).
///
/// ## Two data paths
///
/// 1. **HTTP Transparent transmission** (WebDAV / OpenList 302,
/// [RemoteClient.rangeViaPassthrough] == true): The Range header is sent to the remote end as is.
/// The 206 response and entity stream are returned as they are, dropped to disk, and range/reconnection is handled natively by libmpv.
/// 2. **Block cache reverse generation** (FTP / SFTP / SMB): maintain a fixed size per playback session
/// ([_blockSize]) block file cache (LRU [_maxBlocks]). player open
/// Range (`bytes=N-`) is responded as [long stream to the end of the file], and the agent supplies it block by block starting from N:
/// If the hit hits the cache, it will be written out immediately. If the hit fails, it will be pulled out through the session-level mutex serial `downloadRange`.
/// (FTP requires reconnection and login for each block, SFTP/SMB session is not thread-safe, so remote reading must be serial).
///
/// ## Why block caching is necessary (measurement log conclusion) libmpv/ffmpeg There are a large
/// number of KB-level small step seek when demultiplexing MP4 (the measured median step size is
/// only ~2.7KB, SMB even 52 bytes): the old implementation truncates each open request into a fixed
/// 4MB response, synchronizes the entire segment and does not cache, resulting in 259 times for 74
/// seconds of playback FTP Reconnection and offset only advance 104MB but transfer about 1GB (about
/// 9.9 times repeated data), which is manifested as "playing for a few seconds and stuck for a few
/// seconds". After block caching: ffmpeg continues to read sequentially on the long connection
/// (sequential pulling of blocks is pre-reading), and the target position is almost always within
/// the cache window during small-step seek reconnection → local millisecond response, zero remote
/// round-trip, and zero repeated transmission, aligning with the WebDAV direct connection
/// experience; tail moov and progress bar dragging pull the corresponding blocks on demand (about 1
/// block, sub-second level), maintaining 2-second broadcast start and real-time dragging.
///
/// The protocol that does not support random reading (`supportsRangeRead == false`) continues to
/// use RemoteStreamingService, and the two do not interfere with each other.
class HttpRangeProxyService {
  HttpRangeProxyService._();

  static final HttpRangeProxyService instance = HttpRangeProxyService._();

  /// Single block size. FTP Actual measured random read p50≈149ms in 4MB interval (including
  /// reconnection login), 2MB takes into account cache granularity and reconnection dilution
  /// (effective throughput ≈ 10MB/s+, far exceeding the video bit rate).
  static const int _blockSize = 2 * 1024 * 1024;

  /// Session block cache limit (number of blocks). 64 × 2MB = 128MB, covering the main working set
  /// of libmpv demuxer-max-bytes=300M to avoid the tail moov and the beginning kicking each other.
  static const int _maxBlocks = 64;

  final Map<int, _RangeSession> _sessions = {};

  /// Starts countergeneration against [remotePath], returning
  /// `http://127.0.0.1:<port>/stream<ext>`.
  Future<String> start(
    RemoteClient client,
    String remotePath, {
    String? fileName,
    int? fileSize,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final name = fileName ?? remotePath.split('/').where((s) => s.isNotEmpty).last;
    final ext = _ext(name);
    final dir = _ensureTempDir(server.port);
    _sessions[server.port] = _RangeSession(
      client: client,
      remotePath: remotePath,
      fileName: name,
      fileSize: fileSize,
      server: server,
      tempDir: dir,
    );
    server.listen(
      (request) => _handle(server.port, request),
      onError: (e) => WebdavDebugLog.log('Range proxy server error: $e'),
    );
    final url = 'http://127.0.0.1:${server.port}/stream$ext';
    WebdavDebugLog.log('Range agent startup url=$url remotePath=$remotePath'
        'fileName=$name fileSize=$fileSize client=${client.runtimeType} '
        'passthrough=${client.rangeViaPassthrough}');
    return url;
  }

  /// Start only when the client supports random reading; otherwise, return null and let the caller
  /// download the agent sequentially.
  static Future<String?> startIfSupported(
    RemoteClient client,
    String remotePath, {
    String? fileName,
    int? fileSize,
  }) async {
    if (!client.supportsRangeRead) return null;
    try {
      return await instance.start(
        client,
        remotePath,
        fileName: fileName,
        fileSize: fileSize,
      );
    } catch (e) {
      WebdavDebugLog.log('Range agent failed to start, fallback order download agent: $e');
      return null;
    }
  }

  bool isOurs(String url) {
    try {
      return _sessions.containsKey(Uri.parse(url).port);
    } catch (_) {
      return false;
    }
  }

  Future<void> stop(String url) async {
    try {
      final port = Uri.parse(url).port;
      final session = _sessions.remove(port);
      if (session == null) return;
      WebdavDebugLog.log('Range proxy stop url=$url');
      session.closing = true;
      // Wait for the ongoing request to return to avoid the player receiving a "Connection refused" false alarm.
      try {
        await session.drain().timeout(const Duration(seconds: 3));
      } catch (_) {}
      await session.server.close(force: true);
      session.clearTemp();
    } catch (_) {}
  }

  Future<void> _handle(int port, HttpRequest request) async {
    final response = request.response;
    final session = _sessions[port];
    if (session == null || session.closing) {
      response.statusCode = HttpStatus.serviceUnavailable;
      await response.close();
      return;
    }

    final range = request.headers.value(HttpHeaders.rangeHeader);
    WebdavDebugLog.log(
        'Range agent received ${request.method} ${request.uri.path} range=$range');
    final sw = Stopwatch()..start();
    session.active++;
    try {
      if (session.client.rangeViaPassthrough) {
        await _servePassthrough(session, request, range);
      } else {
        await _serveBlockCache(session, request, range, sw);
      }
    } catch (e) {
      WebdavDebugLog.log('Range agent [Exception] ${sw.elapsedMilliseconds}ms: $e');
      try {
        response.statusCode = HttpStatus.internalServerError;
        await response.close();
      } catch (_) {}
    } finally {
      session.active--;
      session.notifyIdle();
    }
  }

  /// Path 1: HTTP transparent transmission (WebDAV/OpenList).
  Future<void> _servePassthrough(
    _RangeSession session,
    HttpRequest request,
    String? range,
  ) async {
    final response = request.response;
    final sw = Stopwatch()..start();
    final upstream = await session.client.openRangeResponse(
      session.remotePath,
      range,
      tempDir: session.tempDir,
      fileSize: session.fileSize,
    );
    response.statusCode = upstream.statusCode;
    upstream.headers.forEach((name, value) {
      response.headers.set(name, value);
    });
    if (response.headers.value('content-type') == null) {
      response.headers
          .set('content-type', lookupMimeType(session.fileName) ?? 'application/octet-stream');
    }
    if (upstream.statusCode == HttpStatus.partialContent) {
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    }
    final status = upstream.statusCode;
    if (request.method == 'HEAD') {
      await upstream.stream.drain();
      await response.close();
    } else {
      await response.addStream(upstream.stream);
      await response.close();
    }
    WebdavDebugLog.log('Range proxy transparent transmission completed ${sw.elapsedMilliseconds}ms status=$status range=$range');
  }

  /// Path 2: Block cache inversion (FTP/SFTP/SMB).
  Future<void> _serveBlockCache(
    _RangeSession session,
    HttpRequest request,
    String? rangeHeader,
    Stopwatch sw,
  ) async {
    final response = request.response;
    final total = session.fileSize ?? -1;
    final wanted = _parseRange(rangeHeader, total);

    if (wanted == null) {
      response.statusCode = HttpStatus.badRequest;
      await response.close();
      return;
    }
    var start = wanted.start;
    // Suffix form bytes=-N: take the last N bytes
    if (wanted.suffixBytes != null && total > 0) {
      start = total - wanted.suffixBytes!;
      if (start < 0) start = 0;
    }
    if (total > 0 && start >= total) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
      await response.close();
      return;
    }

    // Client disconnected (ffmpeg closes old connection after seek) → set, supply loop exits as soon as possible,
    // No longer preempt remote read locks.
    var cancelled = false;
    final cancelCompleter = Completer<void>();
    void onCancel() {
      if (!cancelled) {
        cancelled = true;
        if (!cancelCompleter.isCompleted) cancelCompleter.complete();
      }
    }

    // Note: You cannot monitor request's onDone to determine disconnection - GET has no request body.
    // onDone will be triggered immediately when the request processing starts (it only represents the end of the body), which has caused
    // 0 byte response, the player directly fails to open. The client is disconnected midway and is sensed by two places:
    // 1) response.done completes with error (connection closed by peer);
    // 2) response.add/flush throws HttpException (supply loop catch and then exit).
    unawaited(response.done.then((_) {}, onError: (_) => onCancel()));

    // End point of response interval: fixed interval according to request; open and the total size is known → to the end of the file (long stream);
    // Total size unknown → Continuously supplied to remote EOF (chunked 200, not seekable).
    final int? last;
    if (wanted.end != null) {
      last = total > 0 ? wanted.end!.clamp(0, total - 1) : wanted.end;
    } else if (total > 0) {
      last = total - 1;
    } else {
      last = null;
    }

    response.headers
        .set('content-type', lookupMimeType(session.fileName) ?? 'application/octet-stream');
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (total > 0) {
      response.statusCode = HttpStatus.partialContent;
      response.headers
          .set(HttpHeaders.contentRangeHeader, 'bytes $start-$last/$total');
      response.headers
          .set(HttpHeaders.contentLengthHeader, '${last! - start + 1}');
    } else {
      response.statusCode = HttpStatus.ok;
    }
    if (request.method == 'HEAD') {
      // HEAD: Only returns the head, not the entity.
      await response.close();
      return;
    }
    try {
      await response.flush();
    } catch (_) {
      return;
    }

    var pos = start;
    var blocksHit = 0;
    var blocksFetched = 0;
    var bytesSent = 0;
    RandomAccessFile? raf;
    int? rafBlockStart;
    var pendingFlush = 0;

    Future<void> closeRaf() async {
      final r = raf;
      raf = null;
      rafBlockStart = null;
      if (r != null) {
        try {
          await r.close();
        } catch (_) {}
      }
    }

    try {
      while (!cancelled && !session.closing) {
        if (last != null && pos > last) break;

        final blockStart = (pos ~/ _blockSize) * _blockSize;
        final wasReady = session.isBlockReady(blockStart);
        await session.ensureBlock(
          blockStart,
          total,
          cancelled: () => cancelled || session.closing,
        );
        if (cancelled || session.closing) break;
        if (wasReady) {
          blocksHit++;
        } else {
          blocksFetched++;
        }

        final path = session.blockPath(blockStart);
        final f = File(path);
        if (!f.existsSync()) {
          // Block files are missing (evicted/cleaned): re-pulled in the next round
          continue;
        }
        final blockLen = f.lengthSync();
        if (blockLen <= 0) break;

        final inOffset = pos - blockStart;
        if (inOffset >= blockLen) {
          if (total <= 0) break; // Unknown size mode: block short i.e. EOF
          // When total>0, the block is shorter than expected, which is an exception and avoids an infinite loop.
          break;
        }
        var segEnd = blockStart + blockLen - 1;
        if (last != null && last < segEnd) segEnd = last;

        if (rafBlockStart != blockStart) {
          await closeRaf();
          raf = await f.open(mode: FileMode.read);
          rafBlockStart = blockStart;
        }
        final raf2 = raf!;
        var readPos = inOffset;
        while (readPos < blockLen && (last == null || blockStart + readPos <= last)) {
          if (cancelled || session.closing) break;
          var want = segEnd - (blockStart + readPos) + 1;
          if (want <= 0) break;
          if (want > 256 * 1024) want = 256 * 1024;
          await raf2.setPosition(readPos);
          final data = await raf2.read(want);
          if (data.isEmpty) break;
          response.add(data);
          readPos += data.length;
          pos += data.length;
          bytesSent += data.length;
          pendingFlush += data.length;
          // The first byte is flushed immediately; thereafter every 1MB is flushed to balance latency and system calls.
          if (bytesSent <= _blockSize || pendingFlush >= 1024 * 1024) {
            await response.flush();
            pendingFlush = 0;
          }
        }
        if (cancelled || session.closing) break;

        // Unknown size: the last block shorter than the entire block is EOF.
        if (total <= 0 && blockLen < _blockSize) break;
      }
    } catch (e) {
      WebdavDebugLog.log('Range block supply exception ${sw.elapsedMilliseconds}ms: $e');
    } finally {
      if (pendingFlush > 0) {
        try {
          await response.flush();
        } catch (_) {}
      }
      await closeRaf();
      try {
        await response.close();
      } catch (_) {}
    }
    WebdavDebugLog.log(
        'Range agent completed ${sw.elapsedMilliseconds}ms range=$rangeHeader'
        'Send=${(bytesSent / 1024 / 1024).toStringAsFixed(1)}MB'
        'Hit block=$blocksHit New pull block=$blocksFetched');
  }

  /// Parse `bytes=start-end` / `bytes=start-` / `bytes=-suffix`.
  _RangeReq? _parseRange(String? header, int total) {
    if (header == null) return _RangeReq(0, null, null);
    final v = header.trim().toLowerCase();
    const prefix = 'bytes=';
    if (!v.startsWith(prefix)) return _RangeReq(0, null, null);
    final spec = v.substring(prefix.length).split(',').first.trim();
    final dash = spec.indexOf('-');
    if (dash < 0) return _RangeReq(0, null, null);
    final first = int.tryParse(spec.substring(0, dash).trim());
    final secondRaw = dash + 1 < spec.length ? spec.substring(dash + 1).trim() : '';
    final second = secondRaw.isEmpty ? null : int.tryParse(secondRaw);
    if (first == null) {
      if (second != null && second > 0) {
        return _RangeReq(0, null, second); // bytes=-N
      }
      return _RangeReq(0, null, null);
    }
    return _RangeReq(first, second, null);
  }

  String _ensureTempDir(int port) {
    final base = Directory('/storage/emulated/0/Z3nF113/cache/range');
    if (!base.existsSync()) base.createSync(recursive: true);
    // When the first session starts, clean up the old session directory and old format temporary files left behind by crash/forcible killing.
    // (Normal stop will delete its own directory).
    if (_sessions.isEmpty) {
      try {
        for (final e in base.listSync()) {
          if (e is Directory && e.path.contains('/s_')) {
            try {
              e.deleteSync(recursive: true);
            } catch (_) {}
          } else if (e is File) {
            final baseName = e.uri.pathSegments.last;
            // r_<ts>_<start>.bin left over from the old implementation (disk per request)
            if (baseName.startsWith('r_') && baseName.endsWith('.bin')) {
              try {
                e.deleteSync();
              } catch (_) {}
            }
          }
        }
      } catch (_) {}
    }
    final dir = Directory('${base.path}/s_$port');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir.path;
  }

  String _ext(String name) {
    final dot = name.lastIndexOf('.');
    if (dot <= 0 || dot == name.length - 1) return '';
    return name.substring(dot);
  }
}

/// Simple serial mutex (remote read sessions are not thread-safe and FTP need to avoid concurrent
/// connections).
class _Mutex {
  Future<void>? _chain;

  Future<T> run<T>(Future<T> Function() fn) {
    final previous = _chain;
    final completer = Completer<T>();
    _chain = completer.future.then((_) {});
    () async {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {}
      }
      try {
        completer.complete(await fn());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    }();
    return completer.future;
  }
}

class _RangeReq {
  final int start;
  final int? end; // null = open (to end of file)
  final int? suffixBytes; // bytes=-N
  _RangeReq(this.start, this.end, this.suffixBytes);
}

class _RangeSession {
  final RemoteClient client;
  final String remotePath;
  final String fileName;
  final int? fileSize;
  final HttpServer server;
  final String tempDir;

  bool closing = false;
  int active = 0;
  Completer<void>? _idleWaiter;

  _RangeSession({
    required this.client,
    required this.remotePath,
    required this.fileName,
    required this.fileSize,
    required this.server,
    required this.tempDir,
  });

  // ── Block cache ─────────────────────────────────────────────────────────
  final _Mutex _fetchLock = _Mutex();
  final Set<int> _blockReady = <int>{};
  final Map<int, Completer<void>> _blockFetching = {};
  final List<int> _blockLru = [];

  String blockPath(int blockStart) => '$tempDir/b_$blockStart.bin';

  bool isBlockReady(int blockStart) => _blockReady.contains(blockStart);

  /// Ensure that the block is available: return immediately if hit; wait for the same Completer in
  /// transit; otherwise, hold the lock and pull.
  Future<void> ensureBlock(
    int blockStart,
    int total, {
    required bool Function() cancelled,
  }) async {
    if (_blockReady.contains(blockStart)) {
      _touch(blockStart);
      return;
    }
    final existing = _blockFetching[blockStart];
    if (existing != null) {
      await existing.future;
      if (_blockReady.contains(blockStart)) _touch(blockStart);
      return;
    }
    final completer = Completer<void>();
    _blockFetching[blockStart] = completer;
    try {
      await _fetchLock.run(() async {
        // Double check: It may have been pulled by other requests while waiting for the lock.
        if (_blockReady.contains(blockStart)) return;
        if (closing || cancelled()) return;

        var len = HttpRangeProxyService._blockSize;
        if (total > 0) {
          final remain = total - blockStart;
          if (remain <= 0) {
            _blockReady.add(blockStart);
            return;
          }
          if (remain < len) len = remain;
        }
        final tmp = '${blockPath(blockStart)}.tmp';
        final sw = Stopwatch()..start();
        await client.downloadRange(remotePath, tmp, blockStart, len);
        sw.stop();
        final f = File(tmp);
        if (!f.existsSync()) {
          throw Exception('block fetch produced no file @$blockStart');
        }
        final dst = blockPath(blockStart);
        try {
          File(dst).deleteSync();
        } catch (_) {}
        f.renameSync(dst);
        _blockReady.add(blockStart);
        _touch(blockStart);
        WebdavDebugLog.log(
            'Range block pull ${sw.elapsedMilliseconds}ms start=$blockStart len=$len'
            'Actual=${File(dst).lengthSync()}');
      });
      if (!completer.isCompleted) completer.complete();
    } catch (e, st) {
      if (!completer.isCompleted) completer.completeError(e, st);
      rethrow;
    } finally {
      _blockFetching.remove(blockStart);
    }
  }

  /// LRU Reach and eliminate (the leader of the team is the oldest).
  void _touch(int blockStart) {
    _blockLru.remove(blockStart);
    _blockLru.add(blockStart);
    while (_blockLru.length > HttpRangeProxyService._maxBlocks) {
      final old = _blockLru.removeAt(0);
      _blockReady.remove(old);
      // The files that are being pulled will not be deleted (in extreme cases, they will be eliminated after being initiated)
      if (_blockFetching.containsKey(old)) continue;
      try {
        File(blockPath(old)).deleteSync();
      } catch (_) {}
    }
  }

  Future<void> drain() {
    if (active <= 0) return Future.value();
    _idleWaiter ??= Completer<void>();
    return _idleWaiter!.future;
  }

  void notifyIdle() {
    if (active <= 0 && _idleWaiter != null && !_idleWaiter!.isCompleted) {
      _idleWaiter!.complete();
    }
  }

  void clearTemp() {
    try {
      final dir = Directory(tempDir);
      if (dir.existsSync()) {
        dir.deleteSync(recursive: true);
      }
    } catch (_) {}
  }
}
