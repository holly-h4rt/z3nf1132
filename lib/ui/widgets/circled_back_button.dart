import 'package:flutter/material.dart';

import '../../core/icon_fonts/broken_icons.dart';

/// Unified back button with a circular background.
///
/// Design origin: the `leading` of settings sub-page AppBars (a Broken.arrow_left icon button),
/// wrapped in a circular background — modeled on the circular back button in the image viewer's top bar. Used for:
///  · the full-screen header of the connect / settings home (home_screen `_buildFullScreenHeader`);
///  · the leading of AppBars on settings / connect sub-pages (replacing a bare IconButton).
///
/// The circle uses 6% onSurface: very light gray in light mode, very light white in dark mode, adapting to the theme
/// and independent of surfaceTint (renders correctly even with a transparent AppBar background).
class CircledBackButton extends StatelessWidget {
  final VoidCallback? onPressed;

  /// Icon size (default 20, matching the usual Broken.arrow_left usage).
  final double iconSize;

  const CircledBackButton({super.key, this.onPressed, this.iconSize = 20});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.all(8),
      child: Container(
        decoration: BoxDecoration(
          color: theme.colorScheme.onSurface.withValues(alpha: 0.06),
          shape: BoxShape.circle,
        ),
        child: IconButton(
          icon: Icon(Broken.arrow_left, size: iconSize),
          onPressed: onPressed,
        ),
      ),
    );
  }
}
