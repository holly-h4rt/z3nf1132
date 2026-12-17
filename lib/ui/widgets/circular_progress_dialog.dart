import 'package:flutter/material.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'progress_overlay.dart';
import 'progress_ring_shell.dart';

/// Universal circular progress dialog box (double-layered ring, consistent with copy/cut,
/// compression/decompression, safe encryption and decryption).
///
/// Outer circle (theme color 8px, padding=4, aligned with the background circle) = overall
/// progress; inner circle (green 5px, padding=12) = current file progress.
///
/// [title] Top title (e.g. "Backup" "Copy").
/// [statusNotifier] Listen for status text changes (current file name/stage description).
/// [percentage] Static overall progress of 0~1; when null is passed and [progressNotifier] is not passed
/// Shows uncertainty rings (not percentages).
/// [progressNotifier] Dynamic overall + current file progress (overall 0~1, current file 0~1, can be null).
/// [counterText] File counter text (such as "3/10"); if empty, it will not be displayed.
/// [onCancel] Click "Cancel" callback; if empty, the cancel button will not be displayed.
/// [cancelLabel] Cancel button copy, the default is l10n.ui_cancel.
/// [onBackground] Click "Background" callback; if empty, the background button will not be displayed.
class CircularProgressDialog extends StatelessWidget {
  final String title;
  final ValueNotifier<String> statusNotifier;
  final double? percentage;
  final ValueNotifier<({double overall, double? inner})>? progressNotifier;
  final String? counterText;
  final VoidCallback? onCancel;
  final String? cancelLabel;
  final VoidCallback? onBackground;

  const CircularProgressDialog({
    super.key,
    required this.title,
    required this.statusNotifier,
    this.percentage,
    this.progressNotifier,
    this.counterText,
    this.onCancel,
    this.cancelLabel,
    this.onBackground,
  });

  static Future<void> show({
    required BuildContext context,
    required String title,
    required ValueNotifier<String> statusNotifier,
    double? percentage,
    ValueNotifier<({double overall, double? inner})>? progressNotifier,
    ValueNotifier<String>? counterNotifier,
    ProgressDialogHandle? handle,
    VoidCallback? onCancel,
    String? cancelLabel,
    VoidCallback? onBackground,
    bool barrierDismissible = false,
  }) {
    return showDialog<void>(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (dialogContext) {
        // Note down the dialog's own context: when the caller later uses `handle.close()` to close the dialog
        // It must fall to the (root) Navigator where the dialog is located, not the nested stack where the page is located -
        // Otherwise, pop will pop up the page and the dialog will remain in place, which will appear as "cancel/no response in the background,
        // You can only restart the application" (see ProgressDialogHandle of progress_overlay.dart for details).
        handle?.attach(dialogContext);
        final dialog = counterNotifier == null
            ? CircularProgressDialog(
                title: title,
                statusNotifier: statusNotifier,
                percentage: percentage,
                progressNotifier: progressNotifier,
                onCancel: onCancel,
                cancelLabel: cancelLabel,
                onBackground: onBackground,
              )
            : ValueListenableBuilder<String>(
                valueListenable: counterNotifier,
                builder: (_, counter, __) => CircularProgressDialog(
                  title: title,
                  statusNotifier: statusNotifier,
                  percentage: percentage,
                  progressNotifier: progressNotifier,
                  counterText: counter.isEmpty ? null : counter,
                  onCancel: onCancel,
                  cancelLabel: cancelLabel,
                  onBackground: onBackground,
                ),
              );
        return PopScope(canPop: false, child: dialog);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final innerGreen =
        isDark ? const Color(0xFF81C784) : const Color(0xFF43A047);

    return Center(
      // ⚠️ Must subscribe to progressNotifier at the same time: previously only statusNotifier was subscribed here, and
      // `progressNotifier?.value` is only "read once" and is not in the dependency tree ⇒ Once in the same file
      // The file name remains unchanged (ValueNotifier has the same value but does not notify), and the ring does not move during the entire file processing.
      // Only jump when switching to the next file - the symptom is "neither the inner circle nor the outer circle scrolls"
      // (Especially obvious when cloud backup is to a remote location).
      child: ListenableBuilder(
        listenable: progressNotifier == null
            ? statusNotifier
            : Listenable.merge([statusNotifier, progressNotifier!]),
        builder: (context, _) {
          final status = statusNotifier.value;
          final progress = progressNotifier?.value;
          final percent =
              (progress?.overall ?? percentage ?? 0).clamp(0.0, 1.0);
          final innerPercent = progress?.inner;
          final showPercent = percentage != null || progressNotifier != null;

          return ProgressRingShell(
            overall: percent,
            indeterminate: !showPercent,
            inner: progressNotifier != null ? (innerPercent ?? 0) : null,
            children: [
              // title
              Text(
                title,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: theme.colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 10),

              // Overall percentage (displayed when determining progress)
              if (showPercent)
                Text(
                  '${(percent * 100).round()}%',
                  style: TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    color: theme.colorScheme.primary,
                  ),
                ),
              if (showPercent) const SizedBox(height: 4),

              // File counter (such as "3/10")
              if (counterText != null)
                Text(
                  counterText!,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                  ),
                ),
              if (counterText != null) const SizedBox(height: 4),

              // Current file percentage (green, same color as inner circle)
              if (innerPercent != null)
                Text(
                  '${(innerPercent * 100).round()}%',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: innerGreen,
                  ),
                ),
              const SizedBox(height: 8),

              // status text (current filename/stage)
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 220),
                child: Text(
                  status.isEmpty
                      ? L10n.of(context).msg67bd9375
                      : status,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: theme.colorScheme.onSurface
                        .withValues(alpha: 0.6),
                  ),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
              ),
              const SizedBox(height: 12),

              // Action button: Cancel/Background
              if (onCancel != null || onBackground != null)
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (onCancel != null)
                      SizedBox(
                        width: 100,
                        height: 36,
                        child: OutlinedButton(
                          onPressed: onCancel,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: theme.colorScheme
                                .onSurface
                                .withValues(alpha: 0.6),
                            side: BorderSide(
                              color: theme.colorScheme.outline
                                  .withValues(alpha: 0.2),
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius:
                                  BorderRadius.circular(18),
                            ),
                            padding: EdgeInsets.zero,
                          ),
                          child: Text(
                            cancelLabel ??
                                L10n.of(context).ui_cancel,
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                      ),
                    if (onCancel != null && onBackground != null)
                      const SizedBox(width: 12),
                    if (onBackground != null)
                      SizedBox(
                        width: 100,
                        height: 36,
                        child: OutlinedButton(
                          onPressed: onBackground,
                          style: OutlinedButton.styleFrom(
                            foregroundColor:
                                theme.colorScheme.primary,
                            side: BorderSide(
                              color: theme.colorScheme.primary
                                  .withValues(alpha: 0.3),
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius:
                                  BorderRadius.circular(18),
                            ),
                            padding: EdgeInsets.zero,
                          ),
                          child: Text(
                            L10n.of(context).ui_background,
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                      ),
                  ],
                ),
            ],
          );
        },
      ),
    );
  }
}
