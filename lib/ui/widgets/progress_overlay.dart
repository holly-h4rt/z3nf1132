import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// Universal "Processing" mask
///
/// Used to replace the previous naked writing method of `Center(child:
/// CircularProgressIndicator())`: When that writing method is used with `showDialog` /
/// `MaterialPageRoute`, the mask itself has no background content. What the user sees is "the whole
/// screen is black + a circle in the middle", which results in a very poor experience (especially
/// obvious during in-place encryption and decryption).
///
/// usage:
/// - As the builder of `showDialog` (the dialog box has its own barrier, use [scrim] = false);
/// - Or use [pushProgressRoute] to push transparent routing (use [scrim] = true to bring its own semi-transparent mask).
class ProgressOverlay extends StatelessWidget {
  /// Prompt copy
  final String message;

  /// Progress (0.0 ~ 1.0); when null, a circle with uncertain progress is displayed.
  final double? value;

  /// Whether it comes with a semi-transparent mask (for non-dialog transparent routing scenarios)
  final bool scrim;

  const ProgressOverlay({
    super.key,
    required this.message,
    this.value,
    this.scrim = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final v = value;

    final card = Card(
      elevation: 8,
      margin: const EdgeInsets.symmetric(horizontal: 48),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 46,
              height: 46,
              child: v == null
                  ? const CircularProgressIndicator()
                  : CircularProgressIndicator(value: v.clamp(0.0, 1.0)),
            ),
            if (v != null) ...[
              const SizedBox(height: 10),
              Text(
                '${(v.clamp(0.0, 1.0) * 100).toStringAsFixed(0)}%',
                style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w700),
              ),
            ],
            const SizedBox(height: 14),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    );

    final content = Center(child: card);
    if (!scrim) return content;

    return ColoredBox(
      // Semi-transparent mask: Keep the underlying page visible, just darken it, no longer a pure black screen
      color: isDark ? Colors.black54 : Colors.black26,
      child: content,
    );
  }
}

/// Progress dialog handle: Cache the dialog's own context to safely close it (idempotent).
///
/// Why can’t we pop directly from the context of the page:
/// - `showDialog` Default `useRootNavigator: true` ⇒ The dialog is hung in the **root** Navigator;
/// - Pages such as "category page/recent page" are `ShellNavigator.push` and enter **HomeScreen body
/// For the nested Navigator** in the page context, what is parsed out is the **nested stack**.
/// At this time `Navigator.of(context).pop()` will pop up the **page itself** and the dialog will stay in place;
/// In subsequent callbacks, the context has expired (`Navigator.canPop` will throw an exception and be called back by the gesture.
/// Swallowed silently) ⇒ The performance is "Click Cancel/no response in the background, and the return key is blocked by PopScope.
/// You can only restart the application."
///
/// usage:
/// ```dart
/// final handle = ProgressDialogHandle();
/// showDialog(
///   context: context,
///   builder: (dialogContext) {
///     handle.attach(dialogContext);
///     return MyProgressDialog(...);
///   },
/// );
/// ...
/// handle.close(); // Success / Failure / Cancel can be adjusted; it is a no-op when the dialog has been closed by the return key
/// ```
class ProgressDialogHandle {
  BuildContext? _ctx;

  /// Call it in the builder of `showDialog`, and note the context of the dialog itself (it can be
  /// overwritten by calling it again when the dialog is re-populated, and the handle can be
  /// reused).
  void attach(BuildContext dialogContext) => _ctx = dialogContext;

  /// Whether the dialog is still on the screen.
  bool get isOpen {
    final ctx = _ctx;
    return ctx != null && ctx.mounted;
  }

  /// Close the popup (idempotent). Do nothing if the dialog is no longer there, and the page will
  /// never pop out by mistake.
  void close() {
    final ctx = _ctx;
    _ctx = null;
    if (ctx == null || !ctx.mounted) return;
    final navigator = Navigator.of(ctx);
    if (navigator.canPop()) navigator.pop();
  }
}

/// Push a "processing" mask route that does not block the underlying page (replacing the all-black
/// full-screen route)
///
/// Pass in [progress] to display the percentage progress on the card (with the onProgress callback
/// of encryption and decryption). Just turn off `navigator.pop()` as usual.
void pushProgressRoute(
  NavigatorState navigator, {
  required String message,
  ValueListenable<double?>? progress,
}) {
  navigator.push(
    PageRouteBuilder(
      opaque: false,
      barrierDismissible: false,
      pageBuilder: (_, _, _) => progress == null
          ? ProgressOverlay(message: message, scrim: true)
          : ValueListenableBuilder<double?>(
              valueListenable: progress,
              builder: (_, v, _) => ProgressOverlay(message: message, value: v, scrim: true),
            ),
    ),
  );
}
