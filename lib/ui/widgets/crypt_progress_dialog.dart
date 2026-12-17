import 'package:flutter/material.dart';
import 'progress_ring_shell.dart';

/// Vault encryption/decryption progress data: overall progress + current file byte progress + file
/// counter.
class CryptProgressData {
  /// Overall progress (0.0 ~ 1.0)
  final double overall;

  /// The current file has processed bytes (green progress ring in the inner circle)
  final int fileBytes;

  /// Total bytes of the current file; 0 means unknown/not started (the inner circle shows an empty
  /// ring)
  final int fileTotal;

  /// Which file is currently processed (1 base); 0 means unknown
  final int fileIndex;

  /// The total number of files involved in this operation; 0 means unknown
  final int fileCount;

  const CryptProgressData({
    required this.overall,
    this.fileBytes = 0,
    this.fileTotal = 0,
    this.fileIndex = 0,
    this.fileCount = 0,
  });
}

/// Encryption/decryption progress controller: Merge the two callbacks "file number granularity" and
/// "current file byte granularity" into the same ValueNotifier for consumption by the
/// double-layered ring dialog.
class CryptProgressController {
  final ValueNotifier<CryptProgressData?> notifier = ValueNotifier(null);

  double _overall = 0;
  int _fileBytes = 0;
  int _fileTotal = 0;
  int _fileIndex = 0;
  int _fileCount = 0;

  /// Whether there is an "explicit overall progress" source ([setOverall], i.e. custom conversion
  /// for batch multi-select). In the batch scenario, the caller converts "i-th file + its internal
  /// progress" into a global ratio, which has the highest priority and cannot be overwritten by the
  /// following bytes.
  bool _explicitOverall = false;

  /// Whether byte-level progress ([onFile]) has been received. The byte progress comes from
  /// `CryptBatchRunner.onBytes`, which is **the entire batch processed / the total bytes of the
  /// entire batch** (monotonically increasing), so it is a complete and continuous overall progress
  /// whether at the single file or directory level.
  bool _byteDriven = false;

  /// onProgress(processed, total) callback corresponding to the encrypted/decrypted directory (file
  /// number granularity)
  void onOverall(int processed, int total) {
    // File counter (when operating at the directory level, total is the total number of files)
    _fileIndex = processed;
    _fileCount = total;
    // The overall progress uses bytes first (continuous, precise); only when bytes cannot be obtained, the file number granularity will be returned.
    // (A few paths such as remote encryption only give the number of files).
    if (!_byteDriven && !_explicitOverall) {
      _overall = total > 0 ? processed / total : 0;
    }
    _push();
  }

  /// Directly set the overall progress (0.0 ~ 1.0) for custom conversion formulas in batch
  /// scenarios
  void setOverall(double value) {
    _explicitOverall = true;
    _overall = value.clamp(0.0, 1.0);
    _push();
  }

  /// Set the file counter (such as "3/10"). When performing batch multi-selection, the index is
  /// "the selected item".
  void setCounter(int index, int count) {
    _fileIndex = index;
    _fileCount = count;
    _push();
  }

  /// Current file byte callback corresponding to single file encryption/decryption
  void onFile(int bytes, int total) {
    _fileBytes = bytes;
    _fileTotal = total;
    // 🔴 Single file encryption/decryption **No** onProgress callback (`CryptOperations.encryptFile` /
    // `decryptFile` does not have this parameter at all) ⇒ The outer ring `_overall` is always 0 ⇒ It behaves as
    // "The outer ring does not roll, only the inner ring does." Here, byte progress is used to drive the overall progress:
    // - For a single file, the "overall progress" is equal to the progress of the file;
    // - onBytes at directory level is the full batch of bytes, which is also the correct overall progress.
    // Batch custom conversion ([setOverall]) takes priority and will no longer be overwritten by bytes once used.
    if (total > 0 && !_explicitOverall) {
      _byteDriven = true;
      _overall = (bytes / total).clamp(0.0, 1.0);
    }
    _push();
  }

  void _push() {
    notifier.value = CryptProgressData(
      overall: _overall.clamp(0.0, 1.0),
      fileBytes: _fileBytes,
      fileTotal: _fileTotal,
      fileIndex: _fileIndex,
      fileCount: _fileCount,
    );
  }

  void dispose() => notifier.dispose();
}

/// Safe encryption/decryption progress dialog: double-layered ring (consistent with copy/cut,
/// compression/decompression).
///
/// Outer circle (theme color 8px) = overall progress; inner circle (green 5px) = current file
/// progress.
class CryptProgressDialog extends StatelessWidget {
  final String message;
  final CryptProgressData? progress;

  const CryptProgressDialog({
    super.key,
    required this.message,
    this.progress,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final p = progress;
    final overall = (p?.overall ?? 0).clamp(0.0, 1.0);

    final fileBytesText = (p != null && p.fileTotal > 0)
        ? '${(p.fileBytes / p.fileTotal).clamp(0.0, 1.0) * 100}%'
        : '';

    // File counter (such as "3/10"): only displayed during multi-file operations.
    // ⚠️ Must go to [ProgressRingShell.counterLabel]: the first frame of the dialog is progress or null,
    // When a single file path only calls back onFile (not counting the number of files), fileCount is all 0, and clamping directly will throw
    // ArgumentError ⇒ The entire dialog turns into a light gray error block ("white transparent layer + no progress bar").
    final counterLabel = ProgressRingShell.counterLabel(
      p?.fileIndex ?? 0,
      p?.fileCount ?? 0,
    );

    return Center(
      child: ProgressRingShell(
        overall: overall,
        inner: (p != null && p.fileTotal > 0)
            ? (p.fileBytes / p.fileTotal).clamp(0.0, 1.0)
            : 0.0,
        children: [
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: theme.colorScheme.onSurface,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            '${(overall * 100).toStringAsFixed(0)}%',
            style: TextStyle(
              fontSize: 26,
              fontWeight: FontWeight.w800,
              color: theme.colorScheme.primary,
            ),
          ),
          if (counterLabel != null) ...[
            const SizedBox(height: 4),
            Text(
              counterLabel,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
              ),
            ),
          ],
          const SizedBox(height: 6),
          Text(
            fileBytesText,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: isDark
                  ? const Color(0xFF81C784)
                  : const Color(0xFF43A047),
            ),
          ),
        ],
      ),
    );
  }
}
