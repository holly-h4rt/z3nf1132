import 'package:flutter/material.dart';
import '../../providers/file_manager_provider.dart';
import '../../core/utils.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'progress_ring_shell.dart';

class FileOperationProgressDialog extends StatelessWidget {
  final FileManagerProvider provider;

  const FileOperationProgressDialog({
    super.key,
    required this.provider,
  });

  static Future<void> show(BuildContext context, FileManagerProvider provider) {
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.black54,
      builder: (context) => PopScope(
        canPop: false,
        child: FileOperationProgressDialog(provider: provider),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Center(
      child: ValueListenableBuilder<FileOperationProgress?>(
        valueListenable: provider.progressNotifier,
        builder: (context, progress, child) {
          if (progress == null) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (Navigator.canPop(context)) {
                Navigator.pop(context);
              }
            });
            return const SizedBox.shrink();
          }

          // File counter (such as "3/10"): only displayed during multi-file operations, single file is meaningless.
          // Place it between "total file size" and "remaining time".
          // ⚠️ Must go to [ProgressRingShell.counterLabel]: return null when total is 0;
          // Directly writing `clamp(1, total)` will throw an ArgumentError and turn the entire dialog into light gray.
          // Error block ("white transparent layer, no progress bar" and no longer automatically closes).
          final counterLabel = ProgressRingShell.counterLabel(
            progress.currentFileIndex,
            progress.totalFiles,
          );

          // The inner circle is only rendered when "independent information can be provided": when the current file occupies ≥80% of the entire batch of bytes
          // (Including single file operations), "current file progress" and "overall progress" must be mathematically almost the same
          // Coincidence (single file = identity; a large band hour difference < several degrees of ring angle, inseparable to the naked eye),
          // At this time, drawing two identical rings will only be regarded as a bug - the inner ring is hidden directly, and the outer ring is the only one
          // Real indicators. When the volumes of multiple files are balanced, the inner circle is displayed as usual and is obviously different from the outer circle.
          final bool innerRedundant = progress.currentFileTotal > 0 &&
              progress.totalBytes > 0 &&
              progress.currentFileTotal * 5 >= progress.totalBytes * 4;

          return ProgressRingShell(
            overall: progress.percentage,
            // Inner circle = current file byte progress; an empty ring is displayed when total is 0 (non-byte operation).
            inner: progress.currentFileTotal > 0 && !innerRedundant
                ? (progress.currentFileBytes / progress.currentFileTotal)
                    .clamp(0.0, 1.0)
                : null,
            children: [
              // Top background button (text)
              SizedBox(
                height: 32,
                child: OutlinedButton(
                  onPressed: () {
                    provider.runInBackground();
                    if (Navigator.canPop(context)) Navigator.pop(context);
                    // Minimize to the dual-window status bar and keep the reopening entrance
                    provider.minimizeProgress();
                  },
                  style: OutlinedButton.styleFrom(
                    foregroundColor: theme.colorScheme.primary,
                    side: BorderSide(
                      color: theme.colorScheme.primary.withValues(alpha: 0.3),
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                  ),
                  child: Text(
                    L10n.of(context).ui_background,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
              ),
              const SizedBox(height: 8),

              // Divider: The width fits the inner edge of the inner progress ring (both ends are 20px away from the round edge, and the inner edge of the inner ring
              // 17px), visually fitting but not overlapping the progress ring.
              SizedBox(
                width: 260,
                child: Container(
                  height: 1,
                  color: theme.colorScheme.outline.withValues(alpha: 0.15),
                ),
              ),
              const SizedBox(height: 14),

              // title
              Text(
                provider.isCut ? L10n.of(context).msg9d69d7a0 : L10n.of(context).msg108feeed,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: theme.colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 4),

              // subtitle
              Text(
                progress.speedMBs > 0
                    ? '${FileUtils.formatBytes((progress.speedMBs * 1024 * 1024).round(), 1)}/s'
                    : '—',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                ),
              ),
              const SizedBox(height: 8),

              // Current file information
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 200),
                child: Text(
                  progress.currentFileName,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
              ),
              const SizedBox(height: 10),

              // Statistics
              Column(
                children: [
                  Text(
                    '${FileUtils.formatBytes(progress.bytesProcessed, 1)} / ${FileUtils.formatBytes(progress.totalBytes, 1)}',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                  if (counterLabel != null) ...[
                    const SizedBox(height: 3),
                    Text(
                      counterLabel,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        // Unified with other progress dialogs: the counter uses regular text color and no theme color highlighting
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.7,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 3),
                  Text(
                    progress.eta.inSeconds > 0
                        ? '${L10n.of(context).ui_time_remaining} ${_formatDuration(progress.eta)}'
                        : '',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),

              // Divider: The width fits the inner edge of the inner progress ring (both ends are 20px away from the round edge, and the inner edge of the inner ring
              // 17px), visually fitting but not overlapping the progress ring.
              SizedBox(
                width: 260,
                child: Container(
                  height: 1,
                  color: theme.colorScheme.outline.withValues(alpha: 0.15),
                ),
              ),
              const SizedBox(height: 12),

              // stop button
              SizedBox(
                width: 100,
                height: 36,
                child: OutlinedButton(
                  onPressed: () {
                    provider.cancelOperation();
                    Navigator.of(context).pop();
                  },
                  style: OutlinedButton.styleFrom(
                    foregroundColor: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                    side: BorderSide(
                      color: theme.colorScheme.outline.withValues(alpha: 0.2),
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(18),
                    ),
                    padding: EdgeInsets.zero,
                  ),
                  child: Text(
                    L10n.of(context).ui_cancel,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  String _formatDuration(Duration duration) {
    if (duration.inHours > 0) {
      return '${duration.inHours}:${(duration.inMinutes % 60).toString().padLeft(2, '0')}:${(duration.inSeconds % 60).toString().padLeft(2, '0')}';
    }
    return '${duration.inMinutes}:${(duration.inSeconds % 60).toString().padLeft(2, '0')}';
  }
}
