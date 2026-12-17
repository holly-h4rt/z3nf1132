import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../core/utils.dart';
import 'remote/remote_client.dart';

/// Service for generating media thumbnails from local file paths. Uses Android's
/// [MediaMetadataRetriever] via platform channel.
class MediaThumbnailService {
  static const _channel = MethodChannel('com.n1g31.z3nf113/root_shizuku');

  /// Generate a thumbnail from a video file path. Returns JPEG-encoded bytes, or null if generation
  /// failed.
  static Future<Uint8List?> generateVideoThumbnail(String filePath) async {
    try {
      final result = await _runBoundedNativeThumb(() => _channel.invokeMethod(
        'generateMediaThumbnail',
        {
          'filePath': filePath,
          'isVideo': true,
        },
      ));
      if (result is Uint8List) return result;
      if (result is List<int>) return Uint8List.fromList(result);
      return null;
    } catch (e) {
      return null;
    }
  }

  /// Generate a thumbnail from an audio file path (embedded artwork). Returns JPEG-encoded bytes,
  /// or null if no artwork found.
  static Future<Uint8List?> generateAudioThumbnail(String filePath) async {
    try {
      final result = await _runBoundedNativeThumb(() => _channel.invokeMethod(
        'generateMediaThumbnail',
        {
          'filePath': filePath,
          'isVideo': false,
        },
      ));
      if (result is Uint8List) return result;
      if (result is List<int>) return Uint8List.fromList(result);
      return null;
    } catch (e) {
      return null;
    }
  }

  /// **Concurrency limit** for native thumbnail decoding.
  ///
  /// The native side already has a fixed three threads (`MainActivity.thumbnailExecutor`), but if
  /// Dart initiates dozens of requests at once, each of them will occupy a pending callback of
  /// MethodChannel, and the Dart side will also queue dozens of Futures. This is common when
  /// scrolling through a large directory.
  ///
  /// It is placed in this category instead of [MediaProvider] because **all** paths for native
  /// decoding pass through here (category page video tiles, file list rollback, remote video
  /// thumbnails), and it is the least likely to be missed.
  static const int _kMaxNativeThumbConcurrency = 4;
  static int _nativeThumbRunning = 0;
  static final List<Completer<void>> _nativeThumbWaiters = <Completer<void>>[];

  /// Keep native thumbnail decoding concurrency within [_kMaxNativeThumbConcurrency].
  static Future<T> _runBoundedNativeThumb<T>(Future<T> Function() task) async {
    while (_nativeThumbRunning >= _kMaxNativeThumbConcurrency) {
      final c = Completer<void>();
      _nativeThumbWaiters.add(c);
      await c.future;
    }
    _nativeThumbRunning++;
    try {
      return await task();
    } finally {
      _nativeThumbRunning--;
      if (_nativeThumbWaiters.isNotEmpty) {
        _nativeThumbWaiters.removeAt(0).complete();
      }
    }
  }

  /// Generate a thumbnail from a media file path, auto-detecting type.
  static Future<Uint8List?> generateThumbnail(String filePath) async {
    // effectiveExtensionWithDot: ignore IM append suffix (`clip.mp4.1` → `.mp4`),
    // Otherwise, the video/audio sent from QQ will not be able to get thumbnails.
    final ext = FileUtils.effectiveExtensionWithDot(filePath);
    final videoExts = ['.mp4', '.mkv', '.avi', '.mov', '.wmv', '.flv', '.webm', '.m4v', '.3gp', '.ts', '.mpeg', '.mpg'];
    final audioExts = ['.mp3', '.aac', '.wav', '.flac', '.m4a', '.ogg', '.opus', '.wma', '.amr', '.aiff'];

    if (videoExts.contains(ext)) {
      return generateVideoThumbnail(filePath);
    } else if (audioExts.contains(ext)) {
      return generateAudioThumbnail(filePath);
    }
    return null;
  }

  // ---- Remote thumbnail queue (FIFO + small concurrency) + global bandwidth limit ----

  /// Remote images exceeding this size will not automatically download thumbnails (placement icons
  /// will be displayed in the list, and they will be fully downloaded only when preview is
  /// clicked). Avoid oversized original images (such as 10-30MB photos) from occupying the download
  /// queue, and drag all the thumbnails on the entire screen until they time out/stuck - this is
  /// the main cause of "thumbnails are opened but not displayed".
  static const int kRemoteThumbMaxBytes = 8 * 1024 * 1024; // 8MB

  /// Number of header detection bytes for remote video thumbnails.
  ///
  /// The faststart encoded MP4/MOV puts the moov metadata at the beginning of the file, and the
  /// first frame key frame is usually within the first few MB; previously, it was fixed to only
  /// take 2MB, resulting in videos with "moov slightly larger / first frame later" unable to get
  /// the first frame (user feedback: most remote videos do not display thumbnails). Increasing it
  /// to 8MB can cover most faststart videos, while still being much smaller than the entire file,
  /// and the bandwidth cost is controllable.
  static const int kVideoHeaderBytes = 8 * 1024 * 1024; // 8MB

  /// There is a maximum size limit for complete remote video downloads.
  ///
  /// When the first frame cannot be obtained at the head (non-faststart video with moov at the end
  /// of the file), only files that do not exceed this size will be retried for complete download;
  /// larger files will be discarded to avoid downloading the entire movie for one thumbnail and
  /// occupying the download queue and bandwidth for a long time.
  static const int kVideoFullDownloadMaxBytes = 300 * 1024 * 1024; // 300MB

  /// Remote thumbnail task queue (FIFO). Tasks are dequeued in the order they are added, but at
  /// most [_remoteMaxConcurrent] are executed at the same time (rather than strictly serial): small
  /// thumbnails will not be blocked by the previous large file; the total bandwidth is still
  /// limited by the global token bucket (approximately 5MB/s) and will not fill up the network.
  static final _remoteTaskQueue = <Future<void> Function()>[];
  static int _remoteActiveCount = 0;
  static const int _remoteMaxConcurrent = 3;

  /// Whether there is media playing. When true, the new remote thumbnail task is paused (and the
  /// full download of the video is skipped), and the bandwidth is given to the playback stream -
  /// "downloading thumbnails while playing" is one of the main causes of remote video lag. Use
  /// reference counting to avoid early reset when multiple players are superimposed.
  static bool _playbackActive = false;
  static int _playbackRefCount = 0;

  /// Called before playback starts: Pause the remote thumbnail queue and release bandwidth for the
  /// playback stream.
  static void beginPlayback() {
    _playbackRefCount++;
    _playbackActive = true;
  }

  /// Called after playback ends: Resumes the remote thumbnail queue when the reference count
  /// reaches zero.
  static void endPlayback() {
    if (_playbackRefCount > 0) _playbackRefCount--;
    if (_playbackRefCount == 0) {
      _playbackActive = false;
      _drainRemoteQueue();
    }
  }

  /// Add the remote thumbnail task to the global FIFO queue and limit concurrent execution.
  ///
  /// [bytes]: The number of bytes expected to be downloaded by this task (used for bandwidth limit,
  /// approximately 5MB/s). When >0 is passed in, tokens will be obtained from the global bandwidth
  /// token bucket before the task starts. If there are insufficient tokens, it will wait, thereby
  /// turning "simultaneous downloading" into "small concurrency + global speed limiter".
  static Future<T> withRemoteThrottle<T>(
    Future<T> Function() task, {
    int bytes = 0,
  }) {
    final completer = Completer<T>();
    _remoteTaskQueue.add(() async {
      try {
        if (bytes > 0) await _acquireBandwidth(bytes);
        final result = await task();
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    _drainRemoteQueue();
    return completer.future;
  }

  static void _drainRemoteQueue() {
    while (!_playbackActive &&
        _remoteActiveCount < _remoteMaxConcurrent &&
        _remoteTaskQueue.isNotEmpty) {
      final next = _remoteTaskQueue.removeAt(0);
      _remoteActiveCount++;
      unawaited(() async {
        try {
          await next();
        } catch (_) {
          // The error has been forwarded to the caller through the completer. This is just to prevent worker interruption.
        }
        _remoteActiveCount--;
        _drainRemoteQueue();
      }());
    }
  }

  // ----Global bandwidth token bucket (approximately 5MB/s)----
  static const double _bandwidthBytesPerSec = 5 * 1024 * 1024; // 5MB/s
  static double _bandwidthTokens = 0;
  static DateTime _bandwidthLastRefill = DateTime.now();
  static const double _bandwidthMaxTokens = 5 * 1024 * 1024; // Bucket capacity = 1 second

  /// Get a bandwidth token of [bytes] bytes; the token is replenished at the 5MB/s rate, and if
  /// insufficient, wait.
  ///
  /// Note: The token bucket capacity ([_bandwidthMaxTokens]) is only 1 second (about 5MB), and a
  /// single request may far exceed this value (image limit 8MB, video header 8MB). The old
  /// implementation requires [bytes] tokens to be collected at one time, but the token bucket's cap
  /// of 5MB can never be collected, resulting in an infinite loop of >5MB thumbnail tasks,
  /// permanently occupying the concurrency slot, and dragging down the entire thumbnail queue (user
  /// feedback: incomplete photo thumbnails, and most videos without thumbnails). This is changed to
  /// "take in batches according to bucket capacity", tokens are taken as they are replenished, and
  /// the total rate is still constrained to 5MB/s.
  static Future<void> _acquireBandwidth(int bytes) async {
    double remaining = bytes.toDouble();
    while (remaining > 0) {
      final now = DateTime.now();
      final elapsedMs = now.difference(_bandwidthLastRefill).inMilliseconds;
      _bandwidthLastRefill = now;
      _bandwidthTokens = math.min(
        _bandwidthMaxTokens,
        _bandwidthTokens + elapsedMs / 1000 * _bandwidthBytesPerSec,
      );
      if (_bandwidthTokens <= 0) {
        await Future.delayed(const Duration(milliseconds: 100));
        continue;
      }
      final take = math.min(_bandwidthTokens, remaining);
      _bandwidthTokens -= take;
      remaining -= take;
    }
  }

  /// Remote thumbnail unified download entrance: FIFO Small concurrency + speed limit based on file
  /// size (approximately 5MB/s).
  ///
  /// When [useRange] is true, only the header [rangeBytes] is taken (only the file header is needed
  /// for video/audio thumbnails). If range fails, full download will fall back; when false,
  /// (picture) will be downloaded completely. The download process is subject to both the global
  /// queue (maximum 3 concurrency) and the bandwidth token bucket to avoid lags caused by
  /// simultaneous downloads of multiple files occupying the bandwidth during directory browsing.
  static Future<void> downloadThumbnailFile({
    required RemoteClient client,
    required String remotePath,
    required String localPath,
    required int fileSize,
    bool useRange = false,
    int rangeBytes = 2 * 1024 * 1024,
  }) async {
    await withRemoteThrottle(() async {
      if (useRange) {
        try {
          await client.downloadRange(remotePath, localPath, 0, rangeBytes);
        } catch (e) {
          // Some servers/clients do not support range downloads and will fall back to full downloads.
          debugPrint('downloadRange failed, fallback to complete download: $e');
          await client.downloadFile(remotePath, localPath, (_) {});
        }
      } else {
        await client.downloadFile(remotePath, localPath, (_) {});
      }
    }, bytes: useRange ? math.min(fileSize, rangeBytes) : fileSize);
  }

  /// Generate remote video thumbnails (unified entry for reuse of list/grid/compact views to avoid
  /// behavioral drift caused by maintaining logic in each of the three places).
  ///
  /// Strategy:
  /// 1. First download the file header [kVideoHeaderBytes] (about 8MB, covering the faststart video
  /// moov and first frame keyframe), use native MediaMetadataRetriever to extract the first frame;
  /// 2. The head cannot get the first frame (usually the non-faststart video with moov at the end of the file) and the file
  /// When it does not exceed [kVideoFullDownloadMaxBytes], the complete download will be retried;
  /// 3. The player is playing ([beginPlayback] has been called) or the complete download is abandoned when the file is too large.
  /// Avoid competing for bandwidth with playback streams, and avoid downloading an entire movie for a thumbnail.
  ///
  /// Returns JPEG thumbnail bytes; returns null on failure (fallback to placeholder icon by
  /// caller).
  static Future<Uint8List?> generateRemoteVideoThumbnail({
    required RemoteClient client,
    required String remotePath,
    required int fileSize,
    required String ext,
  }) async {
    final tempDir = await getTempDir();
    final headerPath = p.join(tempDir.path, uniqueTempName(ext));
    try {
      // Head detection (subject to global queue + bandwidth token bucket)
      await downloadThumbnailFile(
        client: client,
        remotePath: remotePath,
        localPath: headerPath,
        fileSize: fileSize,
        useRange: true,
        rangeBytes: kVideoHeaderBytes,
      );
      var bytes = await generateVideoThumbnail(headerPath);
      if (bytes != null && bytes.length > 20) {
        return bytes;
      }

      // The head cannot get the first frame: usually a non-faststart video with moov at the end.
      if (_playbackActive || fileSize > kVideoFullDownloadMaxBytes) {
        return null;
      }
      try {
        // Complete downloading (only subject to the concurrency limit; bandwidth is indirectly controlled by the caller through the queue).
        await withRemoteThrottle(() async {
          await client.downloadFile(remotePath, headerPath, (_) {});
        });
        bytes = await generateVideoThumbnail(headerPath);
        if (bytes != null && bytes.length > 20) {
          return bytes;
        }
      } catch (_) {}
      return null;
    } finally {
      try {
        final f = File(headerPath);
        if (f.existsSync()) await f.delete();
      } catch (_) {}
    }
  }

  /// Compress the downloaded remote image into a JPEG thumbnail with the longest side [maxDim] and
  /// write it to [thumbPath].
  ///
  /// Returns the thumbnail bytes (for direct display by the UI). Decoding failed
  /// (HEIC/damaged/oversized image) or the original image is reverted to the original image for
  /// direct storage after a period of time to ensure that the function is not degraded. Compared
  /// with "the original image is directly used as a thumbnail cache", the cache size can be reduced
  /// by 90%+, and reading and decoding are faster when opening the directory a second time.
  static Future<Uint8List> makeImageThumbBytes(
    String srcPath,
    String thumbPath, {
    int maxDim = 512,
  }) async {
    final srcFile = File(srcPath);
    try {
      final srcBytes = await srcFile.readAsBytes();
      // Very large original images (>30MB) are not decoded in memory, avoid OOM, and are cached directly as they are.
      if (srcBytes.length > 30 * 1024 * 1024) {
        await srcFile.copy(thumbPath);
        return srcBytes;
      }
      // Decoding/scaling/encoding are put into independent isolate: `image` package is a pure Dart implementation, one
      // 10~30MB JPEG decoding in the main isolate will freeze the UI for several seconds or even ANR.
      final outBytes = await Isolate.run(() => _encodeThumbnail(srcBytes, maxDim));
      if (outBytes != null) {
        await File(thumbPath).writeAsBytes(outBytes, flush: true);
        return outBytes;
      }
    } catch (e) {
      debugPrint('Image thumbnail decoding failed, falling back to original image direct storage: $e');
    }
    // Fallback: The original image is cached directly as a thumbnail
    await srcFile.copy(thumbPath);
    return await srcFile.readAsBytes();
  }

  /// Pure function: decode and scale the image (for isolate execution). If decoding fails, null is
  /// returned, and the caller will fall back to direct storage of the original image.
  static Uint8List? _encodeThumbnail(Uint8List srcBytes, int maxDim) {
    final decoded = img.decodeImage(srcBytes);
    if (decoded == null) return null;
    final resized = img.copyResize(decoded, width: maxDim);
    return Uint8List.fromList(img.encodeJpg(resized, quality: 85));
  }

  /// Remote thumbnail cache base directory. Files starting with `.nomedia` (and containing
  /// `.nomedia` tags) are double insurance against being indexed into cached remote thumbnails by
  /// MediaStore and other file managers.
  static const String _remoteThumbBasePath = '/storage/emulated/0/Z3nF113/.nomedia';

  /// Get the thumbnail cache directory.
  ///
  /// The directory has been moved to [_remoteThumbBasePath]/thumbnails/remote and a `.nomedia` tag
  /// file is written in the base directory to ensure that other applications will not scan or index
  /// these thumbnails.
  static Future<Directory> getThumbDir() async {
    try {
      final dir = Directory('$_remoteThumbBasePath/thumbnails/remote');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      _ensureNoMediaMarker();
      return dir;
    } catch (_) {
      final appDir = await getApplicationDocumentsDirectory();
      final base = p.join(appDir.path, 'Z3nF113', '.nomedia');
      final dir = Directory(p.join(base, 'thumbnails', 'remote'));
      if (!dir.existsSync()) dir.createSync(recursive: true);
      _ensureNoMediaMarker(base: base);
      return dir;
    }
  }

  /// Write the `.nomedia` tag file in the base directory (an empty file is sufficient).
  ///
  /// This is Android's official way of preventing MediaStore scanning: the directory where the
  /// marked file is located and all its subdirectories will not be indexed by the media library.
  /// Android will also skip directories starting with a dot (.), here `.nomedia` directory name +
  /// tag file for double insurance.
  static void _ensureNoMediaMarker({String? base}) {
    try {
      final marker = File(p.join(base ?? _remoteThumbBasePath, '.nomedia'));
      if (!marker.existsSync()) marker.createSync();
    } catch (_) {}
  }

  /// Get the temp download directory.
  static Future<Directory> getTempDir() async {
    try {
      final dir = Directory('/storage/emulated/0/Z3nF113/cache/temp');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      return dir;
    } catch (_) {
      final appDir = await getApplicationDocumentsDirectory();
      final dir = Directory(p.join(appDir.path, 'Z3nF113', 'cache', 'temp'));
      if (!dir.existsSync()) dir.createSync(recursive: true);
      return dir;
    }
  }

  /// Get the cache path for a remote file's thumbnail.
  static String getThumbPath(String remotePath, Directory thumbDir) {
    final thumbName = '${remotePath.replaceAll('/', '_').replaceAll('\\', '_')}_thumb.jpg';
    return p.join(thumbDir.path, thumbName);
  }

  /// Remote thumbnail disk cache file name (globally unique, no collision).
  ///
  /// Naming rules: `{connectionId_}{safePathKey}_{modified.millisecondsSinceEpoch}_{size}_thumb.jpg`
  /// - [connectionId]: Remote connection identifier. Even if the server path/modification time/size are exactly the same for different remote connections,
  /// It can also be distinguished by connection id to avoid "file string diagrams with the same name" (for example, two WebDAV servers have movie.mp4).
  /// Fallback to just the path prefix when [connectionId] is null or empty, maintaining backwards compatibility (old caches can still be hit).
  /// - path no longer does `/`→`_` flattening (`a/b.mp4` and `a_b.mp4` will map the same key and string the map),
  /// Use base64url encoding instead (bijection, no collision), truncate if it is too long and use hashCode to distinguish it.
  /// - [modified] + [size]: The content of the file with the same name has changed after being deleted and rebuilt. Rely on these two distinctions to avoid reusing old thumbnails.
  static String remoteThumbName(String? connectionId, String path, DateTime modified, int size) {
    final conn = (connectionId == null || connectionId.isEmpty) ? '' : '${connectionId}_';
    return '${conn}${_safePathKey(path)}_${modified.millisecondsSinceEpoch}_${size}_thumb.jpg';
  }

  /// Encode a remote path into a "safe and collision-free" filename fragment.
  static String _safePathKey(String path) {
    final encoded = base64Url.encode(utf8.encode(path));
    // Ultra-long path truncation (file name length limit), after truncation, use hashCode to distinguish the tail of possible collisions.
    if (encoded.length <= 80) return encoded;
    return '${encoded.substring(0, 80)}_${path.hashCode.toRadixString(36)}';
  }

  static int _tempSeq = 0;

  /// Generate a unique remote temporary file name (timestamp + global incrementing sequence
  /// number).
  ///
  /// Avoid concurrent thumbnail tasks from generating the same file name in the same millisecond
  /// and overwriting each other, resulting in string diagrams (the old implementation
  /// `remote_temp_${DateTime.now().millisecondsSinceEpoch}$ext` has the risk of collision under
  /// current-limited concurrency).
  static String uniqueTempName(String ext) {
    final seq = _tempSeq++;
    return 'remote_temp_${DateTime.now().millisecondsSinceEpoch}_$seq$ext';
  }
}
