
import 'dart:async';
import 'dart:io';

import '../webdav_debug_log.dart';

class RemoteFileItem {
  final String name;
  final String path;
  final bool isDirectory;
  final int size;
  final DateTime modified;

  RemoteFileItem({
    required this.name,
    required this.path,
    required this.isDirectory,
    required this.size,
    required this.modified,
  });

  String get formattedSize {
    if (isDirectory) return '';
    if (size <= 0) return '0 B';
    const suffixes = ['B', 'KB', 'MB', 'GB', 'TB'];
    var i = 0;
    var doubleSize = size.toDouble();
    while (doubleSize >= 1024 && i < suffixes.length - 1) {
      doubleSize /= 1024;
      i++;
    }
    return '${doubleSize.toStringAsFixed(1)} ${suffixes[i]}';
  }
}

/// SMB Diagnostic results of shared enumeration (2026-11-04, issue #55).
///
/// Only SMB clients will fill it in; other protocols will always be null.
///
/// Background: `Windows` often rejects `NetShareEnum` for ordinary accounts, and when sharing
/// enumeration fails, the native layer "silently returns an empty list" - the user only sees an
/// empty folder, the interface does not report an error, and the feedback can only say "Connected
/// but no content". Here, the results/abnormalities/time consumption of each step of the
/// three-level downgrade are brought to the Dart layer for: ① placing the disk into the runtime
/// log; ② providing guidance on filling in the share name when the directory is empty; ③ uploading
/// with the feedback attachment.
class ShareEnumDiagnostics {
  const ShareEnumDiagnostics({
    required this.failed,
    required this.detail,
    required this.cachedCount,
  });

  /// The enumeration is completed but no share is obtained (the root directory must be empty).
  final bool failed;

  /// The process text of the three-level downgrade (host/user, results of each level, exceptions,
  /// time consumption, conclusion).
  final String detail;

  /// The number of shares in the current cache, -1 means that this session has not been enumerated
  /// yet.
  final int cachedCount;
}

abstract class RemoteClient {
  Future<void> connect();
  Future<void> disconnect();
  Future<List<RemoteFileItem>> listDirectory(String path, {bool forceRefresh = false});
  Future<void> createDirectory(String path);
  Future<void> createFile(String path);
  Future<void> delete(String path, bool isDir);
  Future<void> rename(String oldPath, String newPath);
  Future<void> downloadFile(String remotePath, String localPath, Function(double progress) onProgress);

  /// Download the specified byte range of the remote file to the local file, which is used to
  /// generate thumbnails and other scenarios that only require the file header. [startByte]
  /// Starting byte offset (inclusive), [length] Number of bytes to download. Download results are
  /// written to localPath (containing only bytes in the requested range).
  Future<void> downloadRange(String remotePath, String localPath, int startByte, int length);
  Future<void> uploadFile(String localPath, String remotePath, Function(double progress) onProgress);

  /// Returns a URL that can be used for streaming playback, or null if streaming is not supported.
  /// Currently only WebDAV supports this (returns HTTP URL with Basic Auth). Returns null when the
  /// file requires the local proxy (e.g. OpenList 302 redirect mode).
  Future<String?> getStreamUrl(String remotePath);

  /// Returns the file size in bytes, or -1 if unknown. Used by RemoteStreamingService for
  /// progressive streaming support.
  Future<int> getFileSize(String remotePath);

  // Cancellation Token: When set to true, an in-progress downloadFile/uploadFile should exit as soon as possible
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() {
    _cancelled = true;
  }
  void resetCancel() {
    _cancelled = false;
  }

  /// Finalization after uploading: Some servers (Feiniu NAS, openlist, etc.) write the data into a
  /// temporary file (such as `file-<number>`) during the transmission, and then rename it to the target
  /// file after the transmission is completed.
  ///
  /// Default implementation: List the directory, and actively rename if a complete temporary file
  /// exists and the target file does not exist. Subclasses can override to implement more precise
  /// detection logic (such as FTP for [FtpRemoteClient]).
  ///
  /// Return value: Whether the target file has been finalized (exists, no temporary files, and the
  /// size reaches the standard).
  Future<bool> finalizeUpload(String remoteDir, String targetName, int expectedSize) async {
    return true; // Default implementation: no detection is performed, and it is regarded as final
  }

  /// Whether the underlying connection is still available.
  ///
  /// Returns true by default: A stateless HTTP protocol such as WebDAV establishes a connection
  /// independently for each request and is "always available". Protocols with long sessions (SMB /
  /// SFTP / FTP) must override it to check the true status of the native session - after the
  /// application switches to the background, the socket will be recycled by the system and the
  /// server will be disconnected due to idleness. At this time, the "connected" mark saved on the
  /// Dart side is still true (false connection), and the user's next operation will inevitably
  /// fail.
  ///
  /// Agreement: This method must not throw an exception, and will return false if detection fails
  /// (the caller decides whether to rebuild).
  Future<bool> checkAlive() async => true;

  /// Whether to support **concurrent upload**: run multiple [uploadFile] on the same client
  /// instance at the same time.
  ///
  /// Stateless HTTP protocols such as WebDAV / OpenList request independent connection
  /// establishment each time and naturally support concurrency. When enabled, FileManagerProvider
  /// will change multiple file pasting to bounded concurrency (see [_uploadFilesConcurrently]),
  /// overlapping the waiting of "local → server → network disk", greatly reducing the total time
  /// spent on multiple files.
  ///
  /// Protocols with long sessions (SMB / SFTP / FTP) **must remain false**: interleaving multiple
  /// uploads on a single connection will disrupt each other's request/response, leading to file
  /// corruption or session confusion. Clients whose FileManagerProvider returns false will fall
  /// back to the original serial upload, and the behavior is exactly the same as the old version.
  bool get supportsConcurrentUpload => false;

  /// Diagnosis of the most recent **SMB shared enumeration**; null if it is not SMB, or this
  /// session has not entered the root directory.
  ///
  /// It is only for the UI to determine whether "there is really no sharing" or "enumeration was
  /// rejected by the server" when "the root directory is empty", and to drop the process text on
  /// the native side into the runtime log (issue #55).
  ShareEnumDiagnostics? get shareEnumDiagnostics => null;

  // ── On-demand range random reading (for HttpRangeProxyService streaming) ────────────────

  /// Whether to support random reading of "reading a specified length from any offset".
  ///
  /// When it is true, the streaming playback will go to `HttpRangeProxyService`: the player will
  /// take the range requested by the player (206 + Content-Range). When starting the broadcast, it
  /// only waits for the first segment to be buffered and drags the progress bar to respond
  /// immediately. There is no need to download the entire file first.
  ///
  /// When false, return to `RemoteStreamingService` (the entire file is sequentially downloaded
  /// to.partial and then streamed).
  ///
  /// Current status: WebDAV (HTTP Range), FTP (REST), SFTP (JSch server offset read), SMB (smbj
  /// skip, only update readOffset) are supported; SAF is not supported.
  bool get supportsRangeRead => false;

  /// Whether the Range reverse generation is **HTTP Transparent transmission as it is** (Range hair
  /// remote end, 206 entity stream is returned as it is, dropped to disk, without block cache).
  /// True only for WebDAV/OpenList such HTTP protocols; false for FTP/SFTP/SMB, provided by the
  /// session block cache of HttpRangeProxyService.
  bool get rangeViaPassthrough => false;

  /// Get the stream according to the original Range header given by the player.
  ///
  /// The default implementation is [downloadRange] (which is written to a temporary file and then
  /// returned in the form of a stream). The HTTP protocol (WebDAV) will be overwritten with
  /// transparent transmission as it is to avoid redundant local disk placement.
  ///
  /// [maxChunk] The maximum number of bytes that can be fetched at a time: The player often sends
  /// an open Range (`bytes=0-`). If you accept all the files according to the order, it is
  /// equivalent to downloading the entire file - here it is truncated into a block. After reading,
  /// the player will naturally initiate a request for the next segment, thereby realizing
  /// progressive streaming playback.
  Future<RemoteRangeResponse> openRangeResponse(
    String remotePath,
    String? rangeHeader, {
    required String tempDir,
    int maxChunk = 4 * 1024 * 1024,
    int? fileSize,
  }) async {
    final wanted = _parseRangeHeader(rangeHeader);
    final start = wanted.start;
    var total = fileSize ?? -1;
    if (total <= 0) {
      try {
        total = await getFileSize(remotePath).timeout(const Duration(seconds: 8));
      } catch (_) {
        total = -1;
      }
    }

    if (total > 0 && start >= total) {
      return RemoteRangeResponse(
        statusCode: HttpStatus.requestedRangeNotSatisfiable,
        headers: {'content-range': 'bytes */$total'},
        stream: const Stream.empty(),
      );
    }

    int length;
    if (total > 0) {
      final remaining = total - start;
      length = wanted.end != null
          ? (wanted.end! - start + 1).clamp(0, remaining)
          : remaining;
    } else {
      length = wanted.end != null ? (wanted.end! - start + 1) : maxChunk;
    }
    if (length <= 0) length = maxChunk;
    if (length > maxChunk) length = maxChunk;

    final tmp = '$tempDir/r_${DateTime.now().microsecondsSinceEpoch}_$start.bin';
    // 2026-09-16 Diagnostic enhancement: Quantify the time taken to read each Range interval (including FTP to rebuild the connection /
    // SFTP open+read / SMB skip), cooperate with the Range agent to complete the time-consuming determination of which layer the bottleneck is.
    final sw = Stopwatch()..start();
    await downloadRange(remotePath, tmp, start, length);
    sw.stop();
    WebdavDebugLog.log('Range read ${sw.elapsedMilliseconds}ms start=$start len=$length total=$total');

    // When total>0, return 206 + Content-Range (true streaming, seekable);
    // When total<=0 (getFileSize fails), it does not lie and becomes 206. Instead, it returns 200 without adding
    // Content-Length - dart:io will perform block encoding, and the player will naturally initiate the next step after reading this paragraph.
    // A Range request to play progressively (although seek is not possible, at least the entire file will not be downloaded).
    final headers = <String, String>{};
    int statusCode;
    if (total > 0) {
      headers['content-length'] = '$length';
      headers['content-range'] = 'bytes $start-${start + length - 1}/$total';
      headers['accept-ranges'] = 'bytes';
      statusCode = HttpStatus.partialContent;
    } else {
      statusCode = HttpStatus.ok;
    }
    return RemoteRangeResponse(
      statusCode: statusCode,
      headers: headers,
      stream: File(tmp).openRead(),
      tempFilePath: tmp,
    );
  }
}

/// The parsed Range request.
class _ParsedRange {
  final int start;
  final int? end; // null = open (to end of file)
  _ParsedRange(this.start, this.end);
}

/// Parse `bytes=start-end` / `bytes=start-` / `bytes=-suffixLength`.
_ParsedRange _parseRangeHeader(String? header) {
  if (header == null) return _ParsedRange(0, null);
  final v = header.trim().toLowerCase();
  const prefix = 'bytes=';
  if (!v.startsWith(prefix)) return _ParsedRange(0, null);
  final spec = v.substring(prefix.length).split(',').first.trim();
  final dash = spec.indexOf('-');
  if (dash < 0) return _ParsedRange(0, null);
  final first = int.tryParse(spec.substring(0, dash).trim());
  final second =
      dash + 1 < spec.length ? int.tryParse(spec.substring(dash + 1).trim()) : null;
  if (first == null) {
    // Suffix form bytes=-N: only take the last N bytes
    if (second != null) return _ParsedRange(0, second - 1);
    return _ParsedRange(0, null);
  }
  return _ParsedRange(first, second);
}

/// `RemoteClient.openRangeResponse` returns: the result of fetching the stream on demand.
class RemoteRangeResponse {
  final int statusCode;
  final Map<String, String> headers;

  /// Response body byte stream. HTTP is a protocol that directly transparently transmits the remote
  /// response stream, and the rest is local temporary file stream.
  final Stream<List<int>> stream;

  /// Path to a temporary file that needs to be deleted after use (only exists for non-HTTP
  /// protocols).
  final String? tempFilePath;

  RemoteRangeResponse({
    required this.statusCode,
    required this.headers,
    required this.stream,
    this.tempFilePath,
  });
}
