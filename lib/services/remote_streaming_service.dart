import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import '../core/utils.dart';
import 'http_range_proxy_service.dart';
import 'remote/remote_client.dart';
import 'webdav_debug_log.dart';

/// Progressive streaming proxy for remote media files (FTP/SFTP/SMB).
///
/// Design:
/// * HTTP response headers are sent **immediately** via `response.flush()`
///   after being set. This is critical — Dart's HttpResponse buffers headers
///   until the first `add()` call, which causes media_kit to time out
///   waiting for the HTTP response when the download is slow to start.
/// * Data is pushed to the response as it arrives from the downloader.
/// * Download progress is tracked via periodic file-length polling (100ms).
///   The progress callback is also used as a wake-up signal to immediately
///   re-check file length, giving faster updates than the timer alone.
/// * For known file size: responds 206 + Content-Range + Content-Length.
///   media_kit can seek by issuing a new request with a different Range.
/// * For unknown file size: responds 200 + chunked, no seek support.
///
/// On-demand seek: when a Range request targets a position beyond the bytes already on disk, the
/// proxy uses a dedicated [seekClient] to fetch just that byte range from the server (random read).
/// The fetched bytes are merged into a per-session seek cache file (`.seekcache`) at the correct
/// offset, so the same (or overlapping) region is served from local disk on the next request
/// instead of being re-fetched from the remote server. This is what makes dragging the progress bar
/// smooth: without the cache, every 8 MB step of forward playback after a seek would trigger
/// another remote random read (and, for FTP, another full login handshake), which shows up as
/// stutter. [seekClient] is a separate connection from the background downloader so the two never
/// contend on the same (non-thread-safe) server session.
class _Mutex {
  Future<void>? _chain;

  Future<T> run<T>(Future<T> Function() fn) {
    final previous = _chain;
    final completer = Completer<T>();
    _chain = completer.future;
    Future<T> runIt() async {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {
          // Failure of the previous task does not affect subsequent tasks
        }
      }
      return await fn();
    }

    runIt().then(completer.complete).catchError(completer.completeError);
    return completer.future;
  }
}

/// Grab [start, start+length) to [outPath] and return the actual number of bytes written to disk.
///
/// Serialized by [session._seekLock] to prevent concurrent random reads on the same server session
/// from interfering with each other.
///
/// Note that there is no skip judgment of "covered by seek cache" here: background filling will
/// first register the entire target range, and then pull it block by block. If the old
/// `_seekCovers` judgment is used, the second block and subsequent blocks will be misjudged as
/// "cached" and returned directly, and the area will never be filled.
Future<int> _fetchRangeChunk(
  _StreamSession session,
  int start,
  int length,
  String outPath,
) async {
  final seekClient = session.seekClient;
  if (seekClient == null || length <= 0) return 0;
  if (start < 0) return 0;

  final sc = seekClient; // non-null binding, for use within closures
  await session._seekLock.run(() async {
    if (session._disposed) return;
    try {
      await sc.downloadRange(session.remotePath, outPath, start, length);
    } catch (e) {
      debugPrint('RemoteStreamingService: fill chunk fetch failed: $e');
    }
  });
  try {
    final f = File(outPath);
    return f.existsSync() ? f.lengthSync() : 0;
  } catch (_) {
    return 0;
  }
}

/// Wait for the file length of [path] to reach [minLen] (or timeout) and return the actual length.
///
/// Polling interval 30ms: This is one of the direct sources of "first byte delay". The shorter the
/// interval, the earlier the first byte is sent out.
Future<int> _waitForFileLength(String path, int minLen, Duration timeout) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    var n = 0;
    try {
      final f = File(path);
      n = f.existsSync() ? f.lengthSync() : 0;
    } catch (_) {}
    if (n >= minLen) return n;
    if (DateTime.now().isAfter(deadline)) return n;
    await Future.delayed(const Duration(milliseconds: 30));
  }
}

/// Ensure that the on-demand area starting from [start] is being filled in the background, and only
/// wait for the first small block to be placed, and return the number of bytes that have been
/// placed.
///
/// This is the core of "first byte returned within seconds". The old implementation waits for a
/// whole segment (up to 24MB) before setting and flushing the 206 response header after the remote
/// read is completed - for SFTP/SMB/FTP, it means that no bytes are received for several seconds
/// after dragging. When libmpv times out, it will determine that the seek has failed and the
/// progress bar will jump back to the origin. Now the first block (default 512KB) is immediately
/// responded to when it is placed on the disk, and the remaining bytes are continuously supplied by
/// _streamRange branch B according to the actual length of the disk tail-follow.
Future<int> _ensureRegionFilling(
  _StreamSession session,
  int start,
  int targetLen, {
  int headBytes = 512 * 1024,
  Duration timeout = const Duration(seconds: 4),
}) async {
  unawaited(session._startRegionFill(start, targetLen));
  final head = headBytes < targetLen ? headBytes : targetLen;
  return _waitForFileLength(session._seekRegionPath(start), head, timeout);
}

class RemoteStreamingService {
  static final instance = RemoteStreamingService._();
  RemoteStreamingService._();

  final Map<int, _StreamSession> _sessions = {};

  Future<String> startStreaming(
    RemoteClient client,
    String remotePath,
    String fileName, {
    int? fileSize,
    RemoteClient? seekClient,
  }) async {
    _cleanupStale();

    // [Prioritize on-demand Range reverse generation (session block cache)]
    // supportsRangeRead of FTP/SFTP/SMB takes HttpRangeProxyService:
    // · The player's open range is responded to as "long stream to end of file", the agent is in 2MB block order
    // Pulling (sequentially pulling blocks i.e. read ahead), session level LRU block cache (128MB) makes ffmpeg's KB level
    // Small step seek hits all local milliseconds - the old implementation truncates 4MB per request and does not cache, actual measurement
    // 259 FTP reconnections in 74 seconds, 9.9 times repeated transmission, manifested as "playing for a few seconds and stuck for a few seconds";
    // · Tail moov / drag the progress bar to pull the corresponding block on demand (sub-second level), non-faststart MP4
    // No need to wait for the entire file to download;
    // · The remote Bible reading session locks serially to avoid FTP concurrent reconnection and SFTP/SMB session thread safety issues.
    // WebDAV (rangeViaPassthrough) uses HTTP in the reverse generation to pass through the original and drop the disk.
    final rangeUrl = await HttpRangeProxyService.startIfSupported(
      client,
      remotePath,
      fileName: fileName,
      fileSize: fileSize,
    );
    if (rangeUrl != null) {
      // The reverse generation itself uses the client serial fetching block to read randomly, without the need for a second seek connection, and disconnecting it avoids leakage.
      if (seekClient != null) {
        try {
          await seekClient.disconnect();
        } catch (_) {}
      }
      return rangeUrl;
    }
    // The HttpRangeProxyService code is reserved for backup, and stopStreaming is still compatible with recycling its URL.

    // Duplicate Protection: If there is already an active session for the same file, reuse it instead of creating a new download
    // This avoids repeated downloads being initiated when the user re-clicks play
    for (final entry in _sessions.entries) {
      final session = entry.value;
      if (session.remotePath == remotePath && !session.disposed) {
        debugPrint('RemoteStreamingService: reusing existing session for $remotePath (port ${entry.key})');
        // The client/seekClient passed in this call will not be used and will be disconnected immediately to avoid leaking the connection.
        try {
          await client.disconnect();
        } catch (_) {}
        if (seekClient != null) {
          try {
            await seekClient.disconnect();
          } catch (_) {}
        }
        // Normalized extension: `movie.mp4.1` must also be given `.mp4`, otherwise the player will use the URL suffix
        // (or temporary file name) cannot recognize the type, and the symptom is "streaming cannot be started".
        final ext = FileUtils.effectiveExtensionWithDot(fileName);
        return 'http://127.0.0.1:${entry.key}/stream$ext';
      }
    }

    debugPrint('RemoteStreamingService: startStreaming remotePath=$remotePath fileName=$fileName knownSize=$fileSize');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    WebdavDebugLog.log(
        'Agent startup port=${server.port} remotePath=$remotePath fileName=$fileName knownSize=$fileSize');
    final session = _StreamSession(
      client: client,
      remotePath: remotePath,
      fileName: fileName,
      server: server,
      knownFileSize: fileSize,
      seekClient: seekClient,
    );
    _sessions[server.port] = session;

    session.startDownload();

    server.listen((request) => _handleRequest(session, request), onError: (e) {
      debugPrint('RemoteStreamingService: Server error: $e');
    });

    final ext = FileUtils.effectiveExtensionWithDot(fileName);
    return 'http://127.0.0.1:${server.port}/stream$ext';
  }

  Future<void> stopStreaming(String url) async {
    // The URL may also be an on-demand Range of HttpRangeProxyService(WebDAV/OpenList 302
    // The session started by anti-generation) is handed over to it for recycling; any line that is not it will be skipped by itself.
    try {
      if (HttpRangeProxyService.instance.isOurs(url)) {
        await HttpRangeProxyService.instance.stop(url);
        return;
      }
    } catch (_) {}
    try {
      final uri = Uri.parse(url);
      final session = _sessions.remove(uri.port);
      if (session != null) await session.dispose();
    } catch (e) {
      debugPrint('RemoteStreamingService: stopStreaming error: $e');
    }
  }

  bool isStreamingUrl(String url) {
    try {
      final uri = Uri.parse(url);
      return uri.host == '127.0.0.1' && _sessions.containsKey(uri.port);
    } catch (_) {
      return false;
    }
  }

  void _cleanupStale() {
    final stalePorts = <int>[];
    _sessions.forEach((port, session) {
      if (session.isStale) stalePorts.add(port);
    });
    for (final port in stalePorts) {
      _sessions.remove(port)?.dispose();
    }
  }

  Future<void> _handleRequest(_StreamSession session, HttpRequest request) async {
    final response = request.response;
    try {
      final mimeType = lookupMimeType(session.fileName) ?? 'application/octet-stream';
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      debugPrint('RemoteStreamingService: request ${request.method} ${request.uri.path} range=$rangeHeader');
      WebdavDebugLog.log(
          'Agent received request ${request.method} ${request.uri.path} range=$rangeHeader');

      // Determine fileSize immediately, without waiting for getFileSize (can take 10-15s).
      // Prefer knownFileSize (from file list metadata), otherwise use -1 to go chunked 200.
      // This way the HTTP response header is sent immediately and media_kit will not time out waiting.
      int fileSize = session.knownFileSize ?? -1;
      // If knownFileSize is unknown, try to obtain it within 1s (do not block for too long)
      if (fileSize <= 0) {
        try {
          fileSize = await session.waitForSize().timeout(const Duration(seconds: 1));
          debugPrint('RemoteStreamingService: got fileSize=$fileSize within 1s');
        } catch (_) {
          fileSize = -1;
          debugPrint('RemoteStreamingService: fileSize not ready in 1s, using chunked 200');
        }
      } else {
        debugPrint('RemoteStreamingService: using knownFileSize=$fileSize');
      }

      if (fileSize > 0) {
        debugPrint('RemoteStreamingService: serving 206 (seekable) fileSize=$fileSize');
        WebdavDebugLog.log('Agent response 206 (can seek) fileSize=$fileSize');
        await _serveProgressive(session, response, fileSize, mimeType, rangeHeader);
      } else {
        debugPrint('RemoteStreamingService: serving chunked 200 (unknown size)');
        WebdavDebugLog.log('The proxy responded chunked 200 (unknown size, unseekable)');
        await _serveProgressiveUnknown(session, response, mimeType);
      }
    } catch (e) {
      debugPrint('RemoteStreamingService: request error: $e');
      WebdavDebugLog.log('Proxy request processing [Exception]: $e');
      try {
        response.statusCode = HttpStatus.internalServerError;
      } catch (_) {}
      try {
        await response.close();
      } catch (_) {}
    }
  }

  /// Serve with known file size: respond 206 immediately, stream bytes progressively from [start].
  /// Does NOT wait for the whole range — bytes are pushed as they arrive from the downloader.
  Future<void> _serveProgressive(
    _StreamSession session,
    HttpResponse response,
    int fileSize,
    String mimeType,
    String? rangeHeader,
  ) async {
    int start = 0;
    int end = fileSize - 1;

    if (rangeHeader != null) {
      final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
      if (m != null) {
        start = int.parse(m.group(1)!);
        if (m.group(2) != null && m.group(2)!.isNotEmpty) {
          end = int.parse(m.group(2)!);
        }
      }
    }

    // Note: reseed is no longer triggered here (background download jumps to playhead).
    // reseed will write data to the remote offset of partial, leaving sparse holes (all 0s) in the middle.
    // And _syncFileLength uses "file length" as the readable water level → empty the downloadedBytes
    // Instantly expanded → sequentially read _streamFrom reads all 0 bytes in the hole area and feeds it to libmpv
    // → Video freezes, crashes after exhausting audio buffer. All seek (moov metadata/drag) changed to
    // Provided by seekClient → seekCache on demand, partial maintains strict sequential continuity.

    if (start >= fileSize) {
      response.statusCode = 416;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$fileSize');
      await response.close();
      return;
    }

    final clampedEnd = end.clamp(0, fileSize - 1);

    // Locally available bytes (the portion of the background sequential download that has been downloaded to disk); equal to fileSize after the download is completed.
    final partialAvail = session.downloadedBytes;

    // Whether the session-level seek cache covers start (multi-segment area, see _StreamSession._seekRegions).
    final seekCoversStart = session._seekCovers(start);

    // Select data source (core fix: root cause of stuck after dragging)
    // ------------------------------------------------------------------
    // Old implementation: inCache branch still uses isPartial=true to read seekcache, resulting in
    // `_streamFrom` Use "background download progress downloadedBytes" to gate locally cached data.
    // Once the background download is stalled (or the drag position is ahead of the download head), the segment obviously already exists in the seekcache.
    // Data, the agent "starves" the output according to the stagnant downloadedBytes, which is expressed as
    // The cycle of "playing a few frames → caching → playing a few frames → caching", even if the network speed has stopped.
    // New logic:
    // 1) Background download has covered start → read partial (gated by downloadedBytes, progressive streaming)
    // 2) The background is not overwritten, but the seek cache is overwritten → read the seekcache, according to the file [real length]
    // Gated (do not follow background stalled download progress), no longer starved to death by background progress
    // 3) Neither is covered → Remote random reading on demand, merged into seekcache and then read locally
    int rangeStart;
    int rangeEnd;

    // Data source selection (fixing the stuck regression of "Sequential playback is also forced to use on-demand remote reading"):
    // · start falls within the range where the background sequential download has been placed (including the playhead) → read partial, following the background download
    // Advance. This is the smoothest main path, equivalent to "continuous streaming reading" of WebDAV direct connection: partial
    // It is the local read-ahead buffer. libmpv reads sequentially from the local growing partial, with zero remote round-trips and
    // Zero connection overhead. Background sequential download is the "read-ahead buffer", libmpv's large cache (demuxer-max-bytes
    // etc.) superimposes the local partial buffer, which can completely absorb the pulse jitter of the proxy feed stream.
    // · Drag to a location that has not yet been downloaded (start leads partialAvail) → done via independent seekClient
    // Real server-side offset random read (SFTP JSch get(offset)/FTP REST/SMB smbj skip all
    // Supported), the results are merged into the local.seekcache, and subsequent overlapping requests are read from the local to avoid repeated remote reads.
    // Only when start is ahead of the downloaded interval, on-demand remote reading will be performed; sequential playback/downloaded intervals will always follow
    // partial, eliminating the lag of initiating an on-demand crawl every 16MB and competing with background downloads for bandwidth.
    if (start <= partialAvail) {
      // Sequential playback/downloaded interval: read partial, follow the background download (the smoothest path)
      rangeStart = start;
      rangeEnd = clampedEnd;
    } else if (seekCoversStart) {
      // The background is not covered, but a certain seek cache is covered: read the real length from the corresponding cache file (the background progress is not gated)
      final region = session._regionFor(start)!;
      rangeStart = start;
      rangeEnd = clampedEnd < region.end - 1 ? clampedEnd : region.end - 1;
    } else {
      // Requires remote random reading on demand (drag to a location that has not been downloaded yet).
      //
      // Key changes (first byte returned in seconds): The old implementation awaits a whole segment (up to 24MB) for remote reading here
      // Once done, set and flush the 206 response header - for SFTP/SMB/FTP this means seconds after dragging
      // If no bytes are received, libmpv times out and determines that the seek has failed and the progress bar jumps back to the origin.
      // Now: The background fills the direct-write area file in blocks (playing while downloading). Here, we only wait for the first small block to be placed on the disk and respond.
      // First byte latency is reduced from "entire 24MB" to "first 2MB chunk".
      const seekFill = 24 * 1024 * 1024; // Background filling target: enough to cover subsequent continuous playback
      final fetchLen = (fileSize - start).clamp(1, seekFill);
      final avail = await _ensureRegionFilling(session, start, fetchLen);
      if (avail <= 0) {
        // The first chunk is not obtained: downgrade to read partial and wait for background download (do not exaggerate Content-Length)
        rangeStart = start;
        rangeEnd = clampedEnd;
      } else {
        rangeStart = start;
        // Only the bytes that have actually been placed are declared. Exaggerating Content-Length will cause the player to wait, or
        // Truncate the response in advance when there is insufficient data - the truncated response is exactly when libmpv determines that seek failed.
        // The direct reason why the progress bar jumps back to the origin.
        rangeEnd = clampedEnd < start + avail - 1 ? clampedEnd : start + avail - 1;
      }
    }

    final contentLength = rangeEnd - rangeStart + 1;

    response.statusCode = 206;
    response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $rangeStart-$rangeEnd/$fileSize');
    response.headers.set(HttpHeaders.contentLengthHeader, contentLength.toString());
    response.headers.set(HttpHeaders.contentTypeHeader, mimeType);
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');

    // CRITICAL: Flush headers immediately so media_kit receives the HTTP
    // response without waiting for download data to arrive. Without this,
    // Dart buffers the headers until the first response.add() call, which
    // may take a long time if the download is slow to start (e.g., FTP
    // negotiating data connection). media_kit would time out waiting.
    try {
      await response.flush();
    } catch (e) {
      debugPrint('RemoteStreamingService: flush headers failed: $e');
    }

    // Continuously serve the entire request range: bytes between "background sequential partial" and "on-demand seek cache"
    // Dynamically switch data sources. Completely eliminate the old logic "serve a period of time from the seek cache and then directly break, HTTP to connect
    // "The screen freezes after 1~2 seconds of playback, and the audio continues for more than ten seconds before crashing" caused by "early shutdown".
    await _streamRange(session, response, start, rangeEnd + 1, fileSize);
  }

  /// Continuously serve the entire request range [rangeStart, endExclusive), dynamically switch
  /// data sources by byte position between "background sequential downloaded partial" and
  /// "on-demand random read seek cache", completely eliminating the old implementation "break
  /// directly after serving 16MB from the seek cache, HTTP connection is closed early" resulting in
  /// "the screen freezes after 1~2 seconds of playback, and the audio continues to crash for more
  /// than ten seconds".
  ///
  /// Design points:
  /// - The current position has been overwritten by the background partial → read from the partial and follow the background download progress
  /// (When it is not covered, it waits for the local disk to grow and does not disconnect in advance).
  /// - The current position has not been covered by partial → First confirm whether the seek cache is covered; if it is not covered, go through it as needed
  /// seekClient pulls the next segment and merges it into the seek cache, and then reads it from the seek cache.
  /// - When the pull fails (seekClient exception/returns 0 bytes), fall back and wait for background download advancement; after background advancement
  /// Naturally switch back to the partial branch, and the data flow will never be interrupted for no reason.
  Future<void> _streamRange(
    _StreamSession session,
    HttpResponse response,
    int rangeStart,
    int endExclusive,
    int fileSize,
  ) async {
    const chunkSize = 4 * 1024 * 1024; // 4MB read block
    int readOffset = rangeStart;
    RandomAccessFile? partialRaf;
    bool bootstrapped = false;
    try {
      while (readOffset < endExclusive) {
        if (session.disposed || session.downloadFailed) break;

        // Fix C (Problem 2): Use the disk’s actual bytes that have been written to the disk as the readable water level, rather than the possible expiration
        // session.downloadedBytes (100ms polling delay). Data can be read immediately as soon as it is written to disk, eliminating
        // "When the play head follows the download head, it periodically falls into the waiting branch due to gate expiration".
        int realLen = 0;
        try {
          final pf = File(session.partialPath);
          realLen = pf.existsSync() ? pf.lengthSync() : 0;
        } catch (_) {
          realLen = 0;
        }
        final downloaded = realLen > 0 ? realLen : session.downloadedBytes;
        final region = session._regionFor(readOffset);
        final seekCovers = region != null;

        // A) The background sequential download has covered the current position → read from partial and follow the background download advancement (main path)
        // Optimization: The inner loop reads multiple chunks continuously and flushes every 4MB in batches. The old implementation had
        // flush and return to the top of the outer loop to re-stat the file. Frequent flush and stat generate back pressure.
        // This results in a pulsed supply of data (the player is periodically hungry and stuck). Batch flush makes data smoother
        // Feed the player directly, matching the continuous streaming experience of WebDAV direct connection.
        if (readOffset < downloaded) {
          partialRaf ??= await File(session.partialPath).open(mode: FileMode.read);
          var raf = partialRaf; // Non-null local reference (??= promoted type), used by the inner loop
          int pendingFlush = 0;
          const flushEvery = 4 * 1024 * 1024; // Flush every 4MB accumulated
          while (readOffset < downloaded && readOffset < endExclusive) {
            final avail = downloaded.clamp(0, endExclusive);
            final toRead = (avail - readOffset).clamp(0, chunkSize).toInt();
            if (toRead <= 0) break;
            await raf.setPosition(readOffset);
            final data = await raf.read(toRead);
            if (data.isNotEmpty) {
              response.add(data);
              readOffset += data.length;
              pendingFlush += data.length;
              if (pendingFlush >= flushEvery) {
                await response.flush();
                pendingFlush = 0;
              }
              continue;
            }
            // Empty data is read but the gate control says there is data: the read handle may point to the downloaded client "delete and rebuild"
            // of old inodes (orphan files are always read empty). Close and reopen the handle pointing to the new file,
            // And use real delays to give way to the event loop to avoid rapid spins.
            if (pendingFlush > 0) {
              await response.flush();
              pendingFlush = 0;
            }
            try {
              await raf.close();
            } catch (_) {}
            partialRaf = null;
            await Future.delayed(const Duration(milliseconds: 50));
            break;
          }
          // flush remaining unflushed data
          if (pendingFlush > 0) {
            await response.flush();
          }
          continue;
        }

        // B) A certain seek cache covers the current position → reads from the corresponding cache file (drag buffer/initial boot buffer).
        // Multi-segment caching enables local data to be hit even after moving forward and back again, without repeated remote crawling.
        if (seekCovers) {
          // ① The zone file is an independent file [starting from region.start]: its 0th byte corresponds to absolute
          // Offset region.start, so the read position must be (readOffset - region.start).
          // Directly using the absolute offset will read empty data in the area file (far smaller than the offset), so that
          // The seek cache is useless - after dragging, it will inevitably penetrate to the lower branch and re-grab remotely.
          // ② The area may still be filled in the background, so the upper bound is taken as [the actual length of the disk] rather than the declared length;
          // When the data does not arrive, wait briefly and maintain continuous supply, instead of penetrating and causing interruption.
          final availEnd = session._regionAvailableEnd(region);
          final segEnd = availEnd < region.end ? availEnd : region.end;
          final capped = segEnd < endExclusive ? segEnd : endExclusive;
          final toRead = (capped - readOffset).clamp(0, chunkSize).toInt();
          if (toRead > 0) {
            final raf = await session._seekRafFor(region.path);
            await raf.setPosition(readOffset - region.start);
            final data = await raf.read(toRead);
            if (data.isNotEmpty) {
              response.add(data);
              await response.flush();
              readOffset += data.length;
              continue;
            }
          }
          // This paragraph has been read, but background filling is still in progress → Wait for the next batch to be placed and maintain continuous supply.
          // After the filling is completed (or fails), _regionFilling will remove the path, and it will naturally fall to the following branch.
          if (session._regionFilling[region.path] == true) {
            await Future.delayed(const Duration(milliseconds: 30));
            continue;
          }
          // This section of the cache has been read and is no longer filled → re-evaluate (switch back to partial or pull on demand again)
        }

        // C) The download is completed and the file is completely downloaded → the remaining parts are served directly in sequence without polling and waiting.
        // After v3, the data has always remained in partialPath (not renamed), and partial must be checked back.
        // Otherwise, only checking localPath will misjudge that there is no data and cut off the flow in advance.
        if (session.downloadComplete) {
          File finalFile = File(session.localPath);
          bool srcOk = false;
          try {
            srcOk = finalFile.existsSync() && finalFile.lengthSync() > readOffset;
          } catch (_) {}
          if (!srcOk) {
            finalFile = File(session.partialPath);
            try {
              srcOk = finalFile.existsSync() && finalFile.lengthSync() > readOffset;
            } catch (_) {}
          }
          if (srcOk) {
            try {
              await partialRaf?.close();
            } catch (_) {}
            partialRaf = null;
            final raf = await finalFile.open(mode: FileMode.read);
            try {
              await raf.setPosition(readOffset);
              while (readOffset < endExclusive) {
                final toRead = (endExclusive - readOffset).clamp(0, chunkSize).toInt();
                final data = await raf.read(toRead);
                if (data.isEmpty) break;
                response.add(data);
                await response.flush();
                readOffset += data.length;
              }
            } finally {
              await raf.close();
            }
            break;
          }
          break;
        }

        // D) True "random jump" leading download head (drag to a position that has not yet been downloaded) → pull through independent seekClient on demand
        final aheadBy = readOffset - downloaded;
        if (aheadBy > 1024 * 1024 && !seekCovers) {
          final fetchLen = (endExclusive - readOffset).clamp(1, 24 * 1024 * 1024).toInt();
          // Block filling in the background + only waits for the first block to be placed, no longer waiting for the entire 24MB. Old implementation blocks here
          // The entire grab is the direct cause of "getting stuck in the buffer after dragging/jumping back to the origin after dragging fails".
          final avail = await _ensureRegionFilling(session, readOffset, fetchLen);
          if (avail > 0) {
            // [Key Fix] Immediately return to the top of the loop after the first block is placed, and take branch B from the seek cache to the player
            // Provide data. The old implementation waits for partial (background sequential download) to advance to readOffset——
            // It takes several minutes to jump forward to a large file. After a 30s timeout, break closes the connection and the player fails to seek.
            // Jump back to original position. The region is now registered and continuously fed by the B branch tail-follow.
            continue;
          }
          // Failed to pull (0 bytes): Back off briefly to prevent spin, then try again or wait for the download to advance.
          await Future.delayed(const Duration(milliseconds: 200));
          if (readOffset < session.downloadedBytes) continue;
          final grew = await _waitForLocalGrowth(session, readOffset, File(session.partialPath));
          if (!grew) break;
          continue;
        }

        // E) Start the boot: When the partial is still empty, first use the independent seekClient to pull the previous section as the initial buffer.
        // This allows the player to get the data immediately and avoid waiting for the first chunk download to be completed before the screen appears (otherwise the game will be stuck at the start).
        // Note: **Just wait for the first block to be placed on the disk before starting the data supply**, and the remaining bytes will be filled in by the background + B branch
        // tail-follow continues the supply and no longer blocks until 16MB is reached (the old implementation is one of the main reasons for slow start-up).
        if (!bootstrapped && downloaded <= 0 && !seekCovers) {
          bootstrapped = true;
          final avail = await _ensureRegionFilling(session, readOffset, 16 * 1024 * 1024);
          if (avail > 0) {
            // The first block of boot data has been downloaded, and immediately continues on branch B to supply the player.
            continue;
          }
          if (readOffset < session.downloadedBytes) continue;
          final grew = await _waitForLocalGrowth(session, readOffset, File(session.partialPath));
          if (!grew) break;
          continue;
        }

        // F) Flatten the download header (readOffset == downloaded): Agent press
        // Playback needs to be pulled in real time instead of waiting for the entire file to be downloaded sequentially.
        // ① First give the background sequential download 60ms advancement opportunity: the sequential download speed under fast network/LAN is usually much faster than
        // Playback consumption can almost always be advanced immediately. At this time, branch A is used to read partial (zero additional overhead, and
        // Consistent with the old behavior), no unnecessary random read JNI round-trips are introduced.
        // ② If there are no new bytes in the disk partial within 60ms (slow remote/sequential download cannot keep up with playback consumption),
        // Immediately do real server-side offset random reading through independent seekClient, and pull the section "after the current playback position"
        // Directly supply the player instead of waiting - speed = native random read bandwidth (≈ link bandwidth), completely eliminated
        // The cycle of "buffer exhausted → lag → buffer → play a few frames". Sequential downloading still runs in the background for cover.
        await Future.delayed(const Duration(milliseconds: 60));
        int lenNow = 0;
        try {
          final partialFile = File(session.partialPath);
          lenNow = partialFile.existsSync() ? partialFile.lengthSync() : 0;
        } catch (_) {
          lenNow = 0;
        }
        if (lenNow > readOffset) {
          // The sequential download has been advanced, go back to the top of the loop and take branch A to read from partial
          session._syncFileLength();
          continue;
        }
        // There is no progress in the short term in sequential downloading → Actively read and supplement "data required for current playback" on demand.
        // Background block filling + just wait for the first block to be placed: the old implementation blocks a whole 24MB segment every time data is added, during
        // Not a single byte is sent to the player, which is the direct source of "cycle lag during playback".
        final fetchLen = (endExclusive - readOffset).clamp(1, 24 * 1024 * 1024).toInt();
        final avail = await _ensureRegionFilling(session, readOffset, fetchLen);
        if (avail > 0) {
          // Immediately continue to take the B branch to provide data to the player from seekcache (supply on demand)
          continue;
        }
        // On-demand pull also fails (extremely weak network): try again after a brief retreat, or degrade to wait for sequential download advancement.
        await Future.delayed(const Duration(milliseconds: 200));
        if (readOffset < session.downloadedBytes) continue;
        final grew = await _waitForLocalGrowth(session, readOffset, File(session.partialPath));
        if (!grew) break;
        continue;
      }
    } finally {
      try {
        await partialRaf?.close();
      } catch (_) {}
      try {
        await response.close();
      } catch (_) {}
    }
  }

  /// Serve with unknown file size: chunked transfer, no seek.
  Future<void> _serveProgressiveUnknown(
    _StreamSession session,
    HttpResponse response,
    String mimeType,
  ) async {
    response.statusCode = HttpStatus.ok;
    response.headers.set(HttpHeaders.contentTypeHeader, mimeType);
    response.headers.set(HttpHeaders.acceptRangesHeader, 'none');
    response.headers.set(HttpHeaders.transferEncodingHeader, 'chunked');

    // CRITICAL: Flush headers immediately (see _serveProgressive for details)
    try {
      await response.flush();
    } catch (e) {
      debugPrint('RemoteStreamingService: flush headers (unknown) failed: $e');
    }

    await _streamFrom(session, response, session.partialPath, 0, -1, true);
  }

  /// Stream bytes [fileStart, endExclusive) from [filePath] to the response as they arrive. When
  /// [endExclusive] is -1, stream until download completes.
  ///
  /// [isPartial] indicates the source is the background-downloaded partial file (whose available
  /// length grows over time via [session.downloadedBytes]); when false, [filePath] is a complete
  /// on-demand seek temp file whose full length is available immediately.
  Future<void> _streamFrom(
    _StreamSession session,
    HttpResponse response,
    String filePath,
    int fileStart,
    int endExclusive,
    bool isPartial,
  ) async {
    const chunkSize = 256 * 1024; // 256KB read chunks
    final target = endExclusive < 0 ? 0x7FFFFFFFFFFFFFFF : endExclusive;

    // Wait for the source file to exist and have at least 1 byte.
    File readFile = File(filePath);
    bool fileReady = false;
    for (int i = 0; i < 300; i++) { // 300 * 200ms = 60s max
      if (session.disposed || session.downloadFailed) break;
      if (await readFile.exists()) {
        final len = readFile.lengthSync();
        if (len > 0) {
          fileReady = true;
          break;
        }
      }
      if (isPartial) {
        // Background download may have completed and renamed to final path
        final finalFile = File(session.localPath);
        if (await finalFile.exists() && finalFile.lengthSync() > 0) {
          readFile = finalFile;
          fileReady = true;
          break;
        }
      }
      await Future.delayed(const Duration(milliseconds: 200));
    }

    if (!fileReady) {
      if (session.downloadFailed) {
        debugPrint('RemoteStreamingService: download failed, cannot stream');
      } else {
        debugPrint('RemoteStreamingService: source file never appeared');
      }
      try {
        await response.close();
      } catch (_) {}
      return;
    }

    late RandomAccessFile raf;
    try {
      raf = await readFile.open(mode: FileMode.read);
      await raf.setPosition(fileStart);
    } catch (e) {
      debugPrint('RemoteStreamingService: failed to open source file: $e');
      try {
        await response.close();
      } catch (_) {}
      return;
    }

    int readOffset = fileStart;
    bool hasRetried = false;

    try {
      while (readOffset < target) {
        if (session.disposed || session.downloadFailed) break;

        // The number of bytes that can be read: partial is taken from the background download progress; seek cache file is taken from its actual length
        final downloaded = isPartial
            ? session.downloadedBytes
            : readFile.lengthSync();
        if (downloaded <= readOffset) {
          if (isPartial && session.downloadComplete) {
            if (readOffset == fileStart) {
              final finalFile = File(session.localPath);
              if (await finalFile.exists()) {
                try {
                  await raf.close();
                } catch (_) {}
                raf = await finalFile.open(mode: FileMode.read);
                await raf.setPosition(readOffset);
                final len = await finalFile.length();
                if (len > readOffset) {
                  continue;
                }
              }
            }
            break;
          }
          if (!isPartial) break; // Temporary seek file is complete, no more data
          // Sequential downloads have not yet covered this location: poll the local file length directly (instead of relying on progress signals),
          // Until there is new data or the download fails/completes. Relax the timeout (30s) to avoid instantaneous download jitters and cut off the stream——
          // The old implementation disconnected in just ~2.4s (idleCount>12) and any sudden download pauses would appear as
          // "Play a few frames → pause → play a few frames" lag. WebDAV direct server connection is handled natively by libmpv
          // Range is therefore fluent and the agent must be more tolerant of waiting for local disk bytes.
          final grew = await _waitForLocalGrowth(session, readOffset, readFile);
          if (!grew) break;
          continue;
        }

        final available = downloaded.clamp(0, target);
        final toRead = (available - readOffset).clamp(0, chunkSize).toInt();
        if (toRead <= 0) {
          if (isPartial && session.downloadComplete) break;
          if (!isPartial) break;
          continue;
        }

        try {
          await raf.setPosition(readOffset);
          final data = await raf.read(toRead);
          if (data.isEmpty) {
            if (isPartial && session.downloadComplete) break;
            if (!isPartial) break;
            await Future.delayed(const Duration(milliseconds: 10));
            continue;
          }
          response.add(data);
          await response.flush();
          readOffset += data.length;
          hasRetried = false;
        } catch (e) {
          debugPrint('RemoteStreamingService: read error at $readOffset: $e');
          if (hasRetried) break;
          hasRetried = true;
          if (!isPartial) break;
          try {
            await raf.close();
          } catch (_) {}
          File reopenFile = File(session.partialPath);
          if (!await reopenFile.exists()) {
            reopenFile = File(session.localPath);
          }
          if (await reopenFile.exists()) {
            raf = await reopenFile.open(mode: FileMode.read);
            await raf.setPosition(readOffset);
            continue;
          }
          break;
        }
      }
    } finally {
      try {
        await raf.close();
      } catch (_) {}
      try {
        await response.close();
      } catch (_) {}
    }
  }

  /// Poll the local partial file length until new data appears after [readOffset], or the download
  /// fails/completes/times out (30s). Return true if there is new data to read, false if the stream
  /// should end.
  ///
  /// Design: Directly read the local disk file length (instead of relying on the progress callback
  /// signal), giving the background sequential download a more tolerant waiting window. The old
  /// implementation disconnects the stream in only ~2.4s (idleCount>12), and any momentary pause in
  /// downloading will appear as "play a few frames → pause → play a few frames". WebDAV is handled
  /// natively by the libmpv direct server and is therefore smooth. The proxy must be equally
  /// tolerant in waiting for bytes to be written locally.
  Future<bool> _waitForLocalGrowth(
    _StreamSession session,
    int readOffset,
    File readFile,
  ) async {
    const timeout = Duration(seconds: 30);
    final sw = Stopwatch()..start();
    while (sw.elapsed < timeout) {
      if (session.disposed || session.downloadFailed) return false;
      // The download may be completed. Note that the data has always remained in partialPath after v3 (this service does not rename it).
      // The partial and final paths must be checked at the same time, otherwise it will be misjudged as "no data" and the stream will be cut off early.
      if (session.downloadComplete) {
        session._syncFileLength();
        try {
          final finalFile = File(session.localPath);
          if (finalFile.existsSync() && finalFile.lengthSync() > readOffset) {
            return true;
          }
          final partial = File(session.partialPath);
          if (partial.existsSync() && partial.lengthSync() > readOffset) {
            return true;
          }
        } catch (_) {}
        return false;
      }
      // Directly check the local disk: partial number of bytes written to the disk (more immediate than 100ms polling).
      // lengthSync will throw FileSystemException (SMB client for files that do not exist temporarily.
      // The reconstruction target file may be deleted during startup) and must be fault-tolerant, otherwise abnormal penetration and flow interruption will occur.
      int len = 0;
      try {
        len = readFile.existsSync() ? readFile.lengthSync() : 0;
      } catch (_) {}
      if (len > readOffset) {
        // ★ Crash root cause repair (ANR infinite loop)★
        // The old implementation is here [synchronously return true immediately]: the while loop of the outer _streamRange
        // "A branch gate value downloadedBytes expires → falls to F → this function is immediately true →
        // "Recycle" only generates [microtasks] throughout the process, without any real asynchronous waiting (timer/IO events).
        // The Dart event loop rule is "If the microtask queue is not empty, the event queue will never be processed", so
        // 100ms of _lengthPollTimer never gets executed → downloadedBytes never
        // Staying at the old value → the infinite loop never exits → the main isolate is drained by microtasks: the UI is completely broken
        // Freeze (the screen is stuck), the audio continues to be played for more than ten seconds by libmpv's native buffer, and then the system
        // ANR Kill the process (crash). Built-in playback and third-party players share this proxy, so they both crash.
        // Repair: ① Immediately refresh downloadedBytes with the real length of the disk (branch A can be advanced immediately);
        // ② Use a real timer (Duration.zero also uses Timer/event queue) to give up the event loop,
        // Completely eliminate micro-task monopoly.
        session._syncFileLength();
        await Future.delayed(Duration.zero);
        return true;
      }
      // Fix C (Issue 2): Use "progress signal" to replace pure polling - download each batch in the background
      // (_syncFileLength → _notifyProgress completes _progressSignal), this wait is immediately
      // Wake up without waiting for the next polling cycle, allowing the playhead to follow background downloads more closely, eliminating periodic starvation.
      final signal = session._progressSignal;
      final woke = await Future.any<bool>([
        Future.delayed(const Duration(milliseconds: 100), () => false),
        if (signal != null)
          signal.future.then((_) => true)
        else
          Future<bool>.value(false),
      ]);
      if (woke) {
        // Awakened by download progress, it immediately returns to the top of the loop to re-evaluate the true disk water level.
        continue;
      }
      // Otherwise, 100ms has been exhausted and the next round is entered (rechecking the disk length).
    }
    // There are still no new bytes locally within 30s (the download may have stopped but the status has not been updated) - end the stream conservatively to avoid
    // Hang the player in "caching" forever. The player will try again by sending Range requests as needed.
    return false;
  }
}

class _SeekRegion {
  final int start;
  final int end;
  final String path;
  _SeekRegion(this.start, this.end, this.path);
}

class _StreamSession {
  final RemoteClient client;
  final RemoteClient? seekClient;
  final String remotePath;
  final String fileName;
  final HttpServer server;
  final DateTime createdAt;
  final int? knownFileSize;

  String? _localPath;
  Future<void>? _downloadFuture;
  bool _disposed = false;
  Timer? _lengthPollTimer;
  final _seekLock = _Mutex();

  int _totalBytes = -1;
  bool _downloadComplete = false;
  bool _downloadFailed = false;
  final Completer<int> _sizeCompleter = Completer<int>();

  // Tracks how many bytes are actually readable from the partial file.
  // Updated by the file-length poller (100ms) AND by the progress callback
  // (which triggers an immediate file-length sync). Only counts bytes that
  // have been flushed to disk by the client's IOSink.
  int _downloadedBytes = 0;
  Completer<void>? _progressSignal;

  /// On-demand seek cache region file (each segment is independent, [start] is used as the unique
  /// identifier).
  String _seekRegionPath(int start) => '$localPath.seekcache.$start';

  /// Whether there is a seek cache segment covering [off].
  bool _seekCovers(int off) =>
      _seekRegions.any((r) => off >= r.start && off < r.end);

  /// Returns the seek cache segment covering [off] (the first segment in the list that hits).
  _SeekRegion? _regionFor(int off) {
    for (final r in _seekRegions) {
      if (off >= r.start && off < r.end) return r;
    }
    return null;
  }

  /// Record a newly captured on-demand area [start, start+cachedLen). The old segments completely
  /// contained by it are eliminated first, and then appended; when [_maxSeekRegions] is exceeded,
  /// the file with the oldest segment is deleted.
  void _recordSeekRegion(int start, int cachedLen) {
    if (cachedLen <= 0) return;
    final end = start + cachedLen;
    _seekRegions.removeWhere((r) => r.start >= start && r.end <= end);
    _seekRegions.add(_SeekRegion(start, end, _seekRegionPath(start)));
    while (_seekRegions.length > _maxSeekRegions) {
      final removed = _seekRegions.removeAt(0);
      try {
        File(removed.path).delete();
      } catch (_) {}
    }
  }

  /// Get (or cache) the read handle of a certain seek cache file.
  Future<RandomAccessFile> _seekRafFor(String path) async {
    var raf = _seekRafCache[path];
    if (raf == null) {
      raf = await File(path).open(mode: FileMode.read);
      _seekRafCache[path] = raf;
    }
    return raf;
  }

  // ── Background filling of on-demand areas (playing while downloading)───────────────────────────────────────
  //
  // Background: The old implementation awaits an entire segment (up to 24MB) of remote random reads before responding to any bytes.
  // Set the 206 response header and flush after completion. For SFTP/SMB/FTP, wait a few seconds after dragging
  // When the first byte is reached, libmpv times out and determines that the seek failed → the progress bar jumps back to the origin.
  //
  // New implementation: remote reading is placed in the background [blocked] filling, and the cache files in this area are directly written sequentially; request
  // The path only waits for the first small block to be placed on the disk and then immediately returns to 206 and starts counting. The remaining bytes are branched by _streamRange
  // B is continuously supplied according to the actual length of the disk tail-follow (same as partial in background sequential download).

  /// Single block size for background padding. The meaning of blocking: [_seekLock] will be
  /// released between each block, so that new random reads generated by dragging again can jump in
  /// the queue without being blocked by a long filling.
  static const int _fillChunkBytes = 2 * 1024 * 1024;

  /// The path of the area file being filled in the background to prevent the same area from being
  /// filled repeatedly concurrently (concurrent append writes bad files).
  final Map<String, bool> _regionFilling = {};

  /// Area [r] is the absolute end offset (exclusive) of the current [actual placement]. Zone files
  /// are written sequentially starting from [r.start], so "number of bytes written to disk = file
  /// length".
  int _regionAvailableEnd(_SeekRegion r) {
    try {
      final f = File(r.path);
      return r.start + (f.existsSync() ? f.lengthSync() : 0);
    } catch (_) {
      return r.start;
    }
  }

  /// Make sure there is a zone declaration covering [start, start+targetLen). If the same starting
  /// point area already exists but the declaration is too short, it will be extended in place -
  /// **Never delete the file**, and the bytes that have been written to disk will be retained.
  void _ensureRegionDeclared(int start, int targetLen) {
    final end = start + targetLen;
    final existing = _regionFor(start);
    if (existing != null && existing.start == start) {
      if (existing.end >= end) return;
      _seekRegions.remove(existing);
      _seekRegions.add(_SeekRegion(start, end, existing.path));
      return;
    }
    _recordSeekRegion(start, targetLen);
  }

  /// Starts (or reuses) background chunked padding starting from [start] and length [targetLen].
  /// Idempotent.
  Future<void> _startRegionFill(int start, int targetLen) async {
    final path = _seekRegionPath(start);
    if (_regionFilling[path] == true) return;

    final existing = _regionFor(start);
    if (existing != null && _regionAvailableEnd(existing) >= start + targetLen) {
      return; // filled
    }

    _regionFilling[path] = true;
    // Register the entire target section immediately. Note that the "declared length" will be greater than the "placed length", which is safe:
    // Branch B is always gated according to the real length of the disk (_regionAvailableEnd). If it cannot be read, it will wait for filling and advancement.
    _ensureRegionDeclared(start, targetLen);

    final tmp = '$path.filltmp';
    try {
      var off = start;
      final end = start + targetLen;
      while (off < end) {
        if (_disposed || _downloadFailed) break;
        // Area is eliminated (topped by updated drag) → stops filling to avoid writing to deleted files
        if (_regionFor(start)?.path != path) break;
        // Background sequential download has tied here → partial is a better data source, no need to continue filling
        if (off < downloadedBytes) break;
        final want = _fillChunkBytes < (end - off) ? _fillChunkBytes : (end - off);
        final got = await _fetchRangeChunk(this, off, want, tmp);
        if (got <= 0) break;
        final appended = await _appendFileToFile(tmp, path);
        if (appended <= 0) break;
        off += appended;
      }
    } catch (e) {
      debugPrint('RemoteStreamingService: region fill error: $e');
    } finally {
      try {
        final f = File(tmp);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
      _regionFilling.remove(path);
    }
  }

  /// Append the contents of [srcPath] to the end of [dstPath] in 256KB chunks and return the number
  /// of appended bytes. ReadAsBytes in chunks instead of all at once to avoid large chunks of data
  /// entering memory at once and blocking the event loop.
  Future<int> _appendFileToFile(String srcPath, String dstPath) async {
    try {
      final src = File(srcPath);
      if (!await src.exists()) return 0;
      final total = await src.length();
      if (total <= 0) return 0;
      final out = await File(dstPath).open(mode: FileMode.append);
      final input = await src.open(mode: FileMode.read);
      var written = 0;
      try {
        const block = 256 * 1024;
        while (written < total) {
          final toRead = (total - written) < block ? (total - written) : block;
          final data = await input.read(toRead);
          if (data.isEmpty) break;
          await out.writeFrom(data);
          written += data.length;
        }
      } finally {
        await input.close();
        await out.flush();
        await out.close();
      }
      return written;
    } catch (e) {
      debugPrint('RemoteStreamingService: append fill chunk failed: $e');
      return 0;
    }
  }

  _StreamSession({
    required this.client,
    required this.remotePath,
    required this.fileName,
    required this.server,
    this.knownFileSize,
    this.seekClient,
  }) : createdAt = DateTime.now();

  String get localPath {
    _localPath ??= _getLocalTempPath();
    return _localPath!;
  }

  String get partialPath => '$localPath.partial';

  /// Per-session seek cache file. On-demand random reads (from dragging the progress bar) are
  /// written here at their real byte offset, so subsequent requests for the same/overlapping region
  /// are served from local disk instead of triggering another remote read. Kept separate from the
  /// background `.partial` file to avoid sparse-file gaps and writer races.
  String get seekCachePath => '$localPath.seekcache';

  /// Multi-segment on-demand seek cache region (MRU, up to [_maxSeekRegions] segments). Each time
  /// you drag, grab a segment of remote bytes and store them in a separate file
  /// ([seekCachePath].[start]), so that you can hit local data even if you move forward and back
  /// again, and no longer need to repeat remote grabs. Each segment is a complete independent file,
  /// completely avoiding the sparse holes that may occur when writing a single file at any offset
  /// (the root cause of v2 O_APPEND misalignment regression).
  final List<_SeekRegion> _seekRegions = [];
  static const int _maxSeekRegions = 4;
  /// The seek cached by path caches the read handle to avoid re-opening each segment for each read.
  final Map<String, RandomAccessFile> _seekRafCache = {};

  // The reseed mechanism has been removed: background downloads strictly write partials in order from 0, and never write offsets out of order.
  // Prevent sparse holes in partial from causing _streamFrom to read all 0 bytes and feed them to the player to crash.
  // All seeks (moov/drag) are provided by on-demand seekClient → seekCache.

  bool get downloadComplete => _downloadComplete;
  bool get downloadFailed => _downloadFailed;
  bool get disposed => _disposed;
  int get downloadedBytes => _downloadedBytes;

  bool get isStale => DateTime.now().difference(createdAt) > const Duration(hours: 2);

  void startDownload() {
    if (_downloadFuture != null) return;

    // Poll the actual file length on disk every 100ms. This is the source
    // of truth for _downloadedBytes — it only counts bytes that have been
    // flushed to the OS by the client's IOSink, so the streaming reader
    // never tries to read bytes that aren't yet on disk.
    // Fix C (Problem 2): Polling interval 100ms→50ms, reducing water level sensing delay at minimal cost.
    _lengthPollTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      _syncFileLength();
    });

    // Catch errors to prevent unhandled async exceptions from crashing the
    // app. Errors are already handled in _doDownload (sets _downloadFailed,
    // logs message, deletes partial file).
    _downloadFuture = _doDownload().catchError((e) {
      debugPrint('RemoteStreamingService: download async error: $e');
    });
  }

  void _syncFileLength() {
    try {
      final f = File(partialPath);
      if (f.existsSync()) {
        final actualLen = f.lengthSync();
        if (actualLen != _downloadedBytes) {
          _downloadedBytes = actualLen;
          _notifyProgress();
        }
      }
      // Also check the final path (in case download completed and renamed)
      final finalFile = File(localPath);
      if (finalFile.existsSync()) {
        final actualLen = finalFile.lengthSync();
        if (actualLen > _downloadedBytes) {
          _downloadedBytes = actualLen;
          _notifyProgress();
        }
      }
    } catch (_) {}
  }

  Future<int> waitForSize() => _sizeCompleter.future;

  /// Wait until at least [byteOffset] bytes have been flushed to disk.
  Future<void> waitForByte(int byteOffset) async {
    if (_downloadedBytes >= byteOffset) return;
    while (!_downloadComplete && !_downloadFailed && !_disposed) {
      if (_downloadedBytes >= byteOffset) return;
      await _waitForSignal();
    }
    if (_downloadFailed) throw Exception('Download failed');
  }

  /// Wait until more bytes beyond [currentOffset] are available on disk.
  Future<void> waitForMoreBytes(int currentOffset) async {
    if (_downloadedBytes > currentOffset) return;
    if (_downloadComplete || _downloadFailed || _disposed) return;
    await _waitForSignal();
  }

  Future<void> _waitForSignal() async {
    final signal = _progressSignal ??= Completer<void>();
    await signal.future.timeout(const Duration(seconds: 5), onTimeout: () {});
  }

  void _notifyProgress() {
    final s = _progressSignal;
    if (s != null && !s.isCompleted) {
      s.complete();
    }
    _progressSignal = Completer<void>();
  }

  Future<void> _doDownload() async {
    // Skip large file stat: use knownFileSize directly (from file list metadata) or -1.
    // It does not block when the size is unknown. Instead, it detects EOF through "actual return amount < request amount" when downloading block by block.
    if (knownFileSize != null && knownFileSize! > 0) {
      _totalBytes = knownFileSize!;
      debugPrint('RemoteStreamingService: using knownFileSize=$_totalBytes');
    } else {
      _totalBytes = -1;
      debugPrint('RemoteStreamingService: unknown size, will detect EOF per chunk');
    }
    if (!_sizeCompleter.isCompleted) {
      _sizeCompleter.complete(_totalBytes);
    }

    // Prepare.partial file
    final partial = File(partialPath);
    if (!await partial.parent.exists()) {
      await partial.parent.create(recursive: true);
    }
    if (await partial.exists()) {
      await partial.delete();
    }

    // Pre-create empty.partial files: avoid opening _streamRange for reading before downloadFile is placed.
    // When handling the file, an exception is thrown because the file does not exist (then the HTTP response is closed prematurely → stuck).
    try {
      await partial.create();
    } catch (_) {}

    // Critical fix (v3): Use client.downloadFile() instead to sequentially download the entire remote file to
    // partialPath, which is then served by the proxy from the "growing partial file" to the player.
    //
    // Why not use the old chunked downloadRange loop:
    // The old implementation called client.downloadRange(remotePath, temp, pos, length) block by block, whereas
    // downloadRange on three clients [the second block (pos>0) must fail]——
    // · Native SFTP (JSch): downloadRange uses ch.get(remotePath) to read from the file header +
    // InputStream.skip(startByte) jumps offset, but JSch's SFTP input stream skips
    // Unreliable (often one jump is insufficient or 0 is returned), the error/0 byte is obtained in the pos>0 interval;
    // · smbj/FTP Concurrent range read exception on shared session.
    // So the second block actual<=0 → retry 3 times → downloadFailed=true → _streamRange
    // Streaming → The screen freezes after playing for a few seconds, and the audio buffer is exhausted and crashes. WebDAV direct connection works fine without going through a proxy.
    //
    // downloadFile() is a reliable channel shared by "save remote files" in the App: SFTP natively uses JSch
    // get uses sequential stream writing, FTP uses raw socket 32KB block flushing, SMB uses native sequential writing, both
    // "Download while downloading" - the length of the partial file is the actual downloaded bytes, and the agent will only read and increase from now on.
    // partial, completely bypassing the vulnerability of downloadRange(pos>0).
    try {
      // Progress callback streaming: existsSync+lengthSync is [synchronous IO], while FTP downloads every 64KB
      // The chunk is called back once (20MB/s ≈ 320 times/s), and the stat will block the main isolate synchronously.
      // Hundreds of ms/s, downloading/streaming/UI are competing with each other in the same event loop → player data supply
      // Pulse lag (WebDAV direct connection does not have this layer, so the bandwidth is smooth). ≥100ms post-throttling synchronization overhead
      // Reduced to 10 times/s, the event loop delay is eliminated; _notifyProgress is still sent every time.
      var lastStat = DateTime.fromMillisecondsSinceEpoch(0);
      await client.downloadFile(
        remotePath,
        partialPath,
        (progress) {
          final now = DateTime.now();
          if (now.difference(lastStat).inMilliseconds >= 100) {
            lastStat = now;
            _syncFileLength();
          }
          _notifyProgress();
        },
      );
      if (_disposed) return;
      _downloadComplete = true;
      _syncFileLength();
      _notifyProgress();
      debugPrint('RemoteStreamingService: download complete, totalBytes=$_totalBytes downloaded=$_downloadedBytes');
      WebdavDebugLog.log('Agent download completed downloaded=$_downloadedBytes total=$_totalBytes');
    } catch (e) {
      if (_disposed) return;
      debugPrint('RemoteStreamingService: downloadFile failed: $e');
      WebdavDebugLog.log('Agent download [failed]: $e');
      _downloadFailed = true;
      _syncFileLength();
      _notifyProgress();
    }
  }

  String _getLocalTempPath() {
    try {
      final dir = Directory('/storage/emulated/0/Z3nF113/cache/streaming');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final ext = FileUtils.effectiveExtensionWithDot(fileName);
      final safeName = fileName.replaceAll(RegExp(r'[^\w.\-]'), '_');
      return p.join(dir.path, '${DateTime.now().millisecondsSinceEpoch}_$safeName$ext');
    } catch (_) {
      final ext = FileUtils.effectiveExtensionWithDot(fileName);
      return p.join(Directory.systemTemp.path, 'z3nf113_stream_${DateTime.now().millisecondsSinceEpoch}$ext');
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _lengthPollTimer?.cancel();
    _lengthPollTimer = null;
    _notifyProgress();
    // Shut down the HTTP server and stop pushing data to media_kit
    try {
      await server.close(force: true);
    } catch (_) {}
    // Try to cancel the download: first cancel() sets the cancellation flag (the native channel ends the transmission early accordingly),
    // Then disconnect() interrupts the underlying connection. This is the key fix: before dispose didn't cancel the download,
    // As a result, SFTP/FTP/SMB downloads continue to run in the background after exiting the player, occupying network bandwidth and CPU.
    try {
      client.cancel();
    } catch (e) {
      debugPrint('RemoteStreamingService: dispose cancel error: $e');
    }
    try {
      await client.disconnect();
    } catch (e) {
      debugPrint('RemoteStreamingService: dispose disconnect error: $e');
    }
    // Disconnect independent seek connections (for on-demand random reads). Note: What is disconnected here is the streaming proxy
    // The independent connection held by itself will not affect the session of the remote browser page (explorer) itself.
    final sc = seekClient;
    if (sc != null) {
      try {
        await sc.disconnect();
      } catch (e) {
        debugPrint('RemoteStreamingService: dispose seekClient disconnect error: $e');
      }
    }
    // Wait for the download Future to end (disconnect will interrupt network reading and cause it to fail quickly)
    if (_downloadFuture != null) {
      try {
        await _downloadFuture!.timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    // Delete local cache files
    try {
      if (_localPath != null) {
        final f = File(_localPath!);
        if (await f.exists()) await f.delete();
        final p = File('$_localPath.partial');
        if (await p.exists()) await p.delete();
        // Delete all on-demand seek cache segment files (each segment is independent)
        for (final r in _seekRegions) {
          try {
            await File(r.path).delete();
          } catch (_) {}
          // Temporary chunked file populated in the background. Normally cleaned up by finally filling itself,
          // When the session is destroyed, do a thorough review here to avoid residue.
          try {
            final t = File('${r.path}.filltmp');
            if (await t.exists()) await t.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
    // Close the read handle of the seek cache segment to avoid file descriptor leaks
    for (final raf in _seekRafCache.values) {
      try {
        await raf.close();
      } catch (_) {}
    }
  }
}
