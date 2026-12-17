import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;

/// File hash result (hexadecimal strings).
class FileHashResult {
  final String md5;
  final String sha1;
  final String sha256;

  const FileHashResult(this.md5, this.sha1, this.sha256);
}

/// Progress callback: bytes processed and total file size.
typedef HashProgressCallback = void Function(int processed, int total);

/// MD5 / SHA-1 / SHA-256 file hash service.
///
/// Streams the file in chunks so large files are not loaded into memory, reads
/// the disk once, and feeds each chunk to all three digest pipelines.
class FileHashService {
  FileHashService._();

  /// Compute MD5, SHA-1, and SHA-256 for the local file at [filePath].
  /// Throws [FileSystemException] if the file does not exist.
  ///
  /// [onProgress] is throttled to one callback per 1% change so large files do
  /// not flood the UI.
  static Future<FileHashResult> compute(
    String filePath, {
    HashProgressCallback? onProgress,
  }) async {
    final file = File(filePath);
    if (!file.existsSync()) {
      throw FileSystemException('File not found', filePath);
    }
    final total = file.lengthSync();

    late crypto.Digest md5Digest;
    late crypto.Digest sha1Digest;
    late crypto.Digest sha256Digest;

    final md5Sink = crypto.md5.startChunkedConversion(
      ChunkedConversionSink<crypto.Digest>.withCallback(
        (digests) => md5Digest = digests.single,
      ),
    );
    final sha1Sink = crypto.sha1.startChunkedConversion(
      ChunkedConversionSink<crypto.Digest>.withCallback(
        (digests) => sha1Digest = digests.single,
      ),
    );
    final sha256Sink = crypto.sha256.startChunkedConversion(
      ChunkedConversionSink<crypto.Digest>.withCallback(
        (digests) => sha256Digest = digests.single,
      ),
    );

    var processed = 0;
    var lastPercent = -1;
    await for (final chunk in file.openRead()) {
      md5Sink.add(chunk);
      sha1Sink.add(chunk);
      sha256Sink.add(chunk);
      processed += chunk.length;
      if (onProgress != null && total > 0) {
        final percent = (processed * 100 / total).floor();
        if (percent != lastPercent) {
          lastPercent = percent;
          onProgress(processed, total);
        }
      }
    }
    md5Sink.close();
    sha1Sink.close();
    sha256Sink.close();

    return FileHashResult(
      md5Digest.toString(),
      sha1Digest.toString(),
      sha256Digest.toString(),
    );
  }
}