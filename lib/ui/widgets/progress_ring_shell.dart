import 'package:flutter/material.dart';

/// Uniform double layer circular progress ring housing.
///
/// Copy/cut, compress/decompress, encrypt/decrypt, cloud backup synchronization, etc. **All**
/// progress dialogs reuse this component to ensure complete visual consistency: 300×300 round
/// bottom + outer ring (theme color 8px, overall progress) + inner ring (green 5px, current file
/// progress) + horizontal inner margin of the content area 34.
///
/// Each dialog only needs to organize the internal copy/button into [children] and pass it in.
/// There is no need to copy a circle code each.
///
/// - [overall] The overall progress of the outer circle (0.0 ~ 1.0).
/// - [inner] The current file progress of the inner circle (0.0 ~ 1.0); passing null does not render the inner circle.
/// - [indeterminate] displays "uncertain progress" in the outer circle; ignores [overall] when true.
/// - [animateOverall] Whether to perform 300ms easing on the outer ring (compression/decompression follows the original animation).
/// - [children] Internal content column (the outer Column is vertically centered, and the spacing is taken care of by itself).
class ProgressRingShell extends StatelessWidget {
  final double overall;
  final double? inner;
  final bool indeterminate;
  final bool animateOverall;
  final List<Widget> children;

  const ProgressRingShell({
    super.key,
    this.overall = 0.0,
    this.inner,
    this.indeterminate = false,
    this.animateOverall = false,
    required this.children,
  });

  /// Generates file counter text in the form "3/10"; returns null if no display is required.
  ///
  /// **All dialogs must use it to calculate the counter**, do not write `index.clamp(1, total)`
  /// separately: Dart's `num.clamp` **throws ArgumentError** when `lowerLimit > upperLimit`, and
  /// `total == 0` is normal (the progress message does not include the number of files, encryption
  /// and decryption only call back the current file bytes, and the first frame of the dialog has
  /// not yet obtained the data). Once the build throws an exception, Flutter will replace the
  /// entire dialog with `RenderErrorBox` - under release it is a light gray full screen of
  /// `0xF0C0C0C0`, and **no longer subscribes to any Notifier** ⇒ no ring can be seen, no button
  /// can be clicked, and it will not automatically close at the end of the operation. It behaves
  /// like "white transparent layer + stuck, can only restart the application".
  static String? counterLabel(int index, int total) =>
      total > 1 ? '${index.clamp(1, total)}/$total' : null;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final circleBgColor = isDark
        ? const Color(0xFF1E1E2E)
        : theme.colorScheme.surface;
    final innerGreen = isDark
        ? const Color(0xFF81C784)
        : const Color(0xFF43A047);
    // Defense against NaN / Infinity: `num.clamp` has no effect on NaN (the original value is returned), a NaN will make
    // The progress ring is silent and not drawn (only the background circle remains). This type of "progress bar disappears" troubleshooting is extremely costly.
    final safeOverall = overall.isFinite ? overall.clamp(0.0, 1.0) : 0.0;
    final safeInner = inner == null
        ? null
        : (inner!.isFinite ? inner!.clamp(0.0, 1.0) : 0.0);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 32),
      child: Container(
        width: 300,
        height: 300,
        decoration: BoxDecoration(
          color: circleBgColor,
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.4),
              blurRadius: 30,
              spreadRadius: 2,
              offset: const Offset(0, 12),
            ),
          ],
        ),
        child: Stack(
          fit: StackFit.expand,
          children: [
            // Circular progress bar (outer ring = overall progress: light bottom ring + theme color progress ring)
            // padding=strokeWidth/2 (4px): CircularProgressIndicator
            // The stroke uses the constraint circle as the path to expand half the line width on both sides. When 4px, the outer edge of the ring is just right.
            // Align to the edge of the circular background (no white edges, no overhang).
            Padding(
              padding: const EdgeInsets.all(4),
              child: CircularProgressIndicator(
                value: 1.0,
                strokeWidth: 8,
                backgroundColor: Colors.transparent,
                valueColor: AlwaysStoppedAnimation<Color>(
                  theme.colorScheme.primary.withValues(alpha: 0.08),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(4),
              child: indeterminate
                  ? CircularProgressIndicator(
                      strokeWidth: 8,
                      backgroundColor: Colors.transparent,
                      valueColor: AlwaysStoppedAnimation<Color>(
                        theme.colorScheme.primary,
                      ),
                      strokeCap: StrokeCap.round,
                    )
                  : (animateOverall
                        ? TweenAnimationBuilder<double>(
                            tween: Tween<double>(begin: 0, end: safeOverall),
                            duration: const Duration(milliseconds: 300),
                            curve: Curves.easeOut,
                            builder: (context, value, child) {
                              return CircularProgressIndicator(
                                value: value,
                                strokeWidth: 8,
                                backgroundColor: Colors.transparent,
                                valueColor: AlwaysStoppedAnimation<Color>(
                                  theme.colorScheme.primary,
                                ),
                                strokeCap: StrokeCap.round,
                              );
                            },
                          )
                        : CircularProgressIndicator(
                            value: safeOverall,
                            strokeWidth: 8,
                            backgroundColor: Colors.transparent,
                            valueColor: AlwaysStoppedAnimation<Color>(
                              theme.colorScheme.primary,
                            ),
                            strokeCap: StrokeCap.round,
                          )),
            ),

            // Circular progress bar (inner circle = current file progress, green color distinguishes the whole)
            if (safeInner != null) ...[
              Padding(
                padding: const EdgeInsets.all(12),
                child: CircularProgressIndicator(
                  value: 1.0,
                  strokeWidth: 5,
                  backgroundColor: Colors.transparent,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    innerGreen.withValues(alpha: 0.10),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(12),
                child: CircularProgressIndicator(
                  value: safeInner!,
                  strokeWidth: 5,
                  backgroundColor: Colors.transparent,
                  valueColor: AlwaysStoppedAnimation<Color>(innerGreen),
                  strokeCap: StrokeCap.round,
                ),
              ),
            ],

            // internal content area
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 34),
              child: DefaultTextStyle(
                style: const TextStyle(decoration: TextDecoration.none),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: children,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
