import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../core/theme.dart';

/// ── Liquid glass panel ──────────────────────────────────────────────────
///
/// The **only implementation** of the glass layer: the bottom bar (`liquid_bottom_bar.dart`) and
/// the browsing page operation bar (`directory_screen.dart` and `_buildBrowseActionBar`) both go
/// here.
///
/// The motivation for extracting it is very specific: these two columns are a whole that is **close
/// to each other up and down, with the same width on the left and right** on the browsing page. If
/// they each maintain a color matching, as long as there is one adjustment (such as using
/// `getAmoledSurface` for the operation bar and translucent glass for the bottom bar), a color
/// difference will be exposed at the seam, which looks like "a base plate + a capsule". After
/// sharing the same set of parameters, the background color, blur, stroke, and top highlight of the
/// two are naturally consistent.
///
/// The corresponding relationship with the upstream Kyant0/AndroidLiquidGlass: the translucent
/// bottom of the upstream `#FAFAFA@40%` / `#121212@40%` + 8dp blur + thin stroke, here is
/// approximated by Flutter's `ClipRRect + BackdropFilter + DecoratedBox`; the upstream lens
/// refraction and chromatic aberration depend on RuntimeShader, and Flutter has no equivalent
/// implementation and deliberately does not do it.
///
/// The background color of the light mode does not copy the pure white of the upstream: it uses
/// `AppTheme.lightBarBackground` instead (the theme color is 12% mixed white, which is the same as
/// the top bar bit by bit), and the page uses a lighter `AppTheme.lightPageBackground` (4%) - the
/// column is one level darker and the page is one level lighter. All three follow the theme color
/// but have clear layers. Dark mode maintains the black fog scheme and is **not affected**.

/// The background blur radius (dp) of the glass layer.
const double kLiquidGlassBlurSigma = 8;

/// Glass layer stroke width (logical pixels). 0.6 is about 2 physical pixels on a 3x screen,
/// lighter than 1.0.
const double kLiquidGlassBorderWidth = 0.6;

class LiquidGlassPanel extends StatelessWidget {
  const LiquidGlassPanel({
    super.key,
    required this.borderRadius,
    this.child,
    this.topBorderOpacity = 1,
    this.bottomBorderOpacity = 1,
    this.highlightOpacity = 1,
    this.blurSigma = kLiquidGlassBlurSigma,
    this.surfaceOpacity,
    this.blurEnabled = true,
  });

  /// Panel shape. Use capsule/upper circle for the bottom column, and "round only the upper corner"
  /// for the operation column.
  final BorderRadius borderRadius;

  /// Panel content. When omitted the panel itself fills the constraints given by the parent (used
  /// as a pure background layer).
  final Widget? child;

  /// Visibility of top/bottom stroke (0 = no draw).
  ///
  /// When two panels are spliced, the seam side must be closed: two adjacent 0.6px strokes will
  /// form a bright line of about 1.2px, which looks like a crack on the integrated bottom console.
  final double topBorderOpacity;
  final double bottomBorderOpacity;

  /// Visibility of the top micro-highlight (0 = don't draw). The splicing side should also be
  /// closed - the entire panel should only receive light once, and should not be illuminated again
  /// in the middle.
  ///
  /// **Only affects the brightness of the top 16% of the panel**: The brightness of the main panel
  /// is determined by the resident haze `_sheen` and has nothing to do with this parameter. This is
  /// a hard constraint - once the brightness of the subject changes with it, the splicing state
  /// (4-tab passes 0) will be darkened as a whole, which is one step different from other tab
  /// pages.
  final double highlightOpacity;

  final double blurSigma;

  /// The **effective opacity** of the glass base layer (issue #42: Allow user to adjust opacity /
  /// turn it off completely).
  ///
  /// `null` = Use the original formula of this component (dark `black@42%` / light
  /// `lightBarBackground@90%`), that is, maintain the existing look and feel without customization.
  /// When 1.0 is passed in, the panel becomes **purely solid**: [blurSigma] will be ignored at this
  /// time (blurring behind the opaque panel is invisible and pays the frame-by-frame recalculation
  /// cost of BackdropFilter - the bottom bar of the browsing page is pressed on the scrolling list.
  /// This cost is one of the sources of the lag in issue #42).
  final double? surfaceOpacity;

  /// Whether to allow background blur (issue #42 performance degradation switch).
  ///
  /// When the browsing page list is scrolling, the upstream will turn off this layer:
  /// BackdropFilter presses on the scrolling list to save and recalculate the background for its
  /// area frame by frame. On low-end machines/large directories, overlaying with rasterization of
  /// the list will drop frames. When turned off, the panel still retains the background
  /// color/stroke/highlight, but loses the glassy feeling of "revealing the blurred background",
  /// which is restored after the scrolling stops - consistent with the system-level "pause
  /// real-time blur when scrolling" approach.
  final bool blurEnabled;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;

    // Background color: If not customized, the original formula will be used; when customized, the original formula color will be recalculated according to the new opacity.
    // Ensure that the "hue/brightness level" remains unchanged, but becomes solid or transparent.
    final Color surfaceColor;
    if (surfaceOpacity == null) {
      surfaceColor = isDark
          ? Colors.black.withValues(alpha: 0.42)
          : AppTheme.lightBarBackground(scheme).withValues(alpha: 0.9);
    } else {
      final base = isDark ? Colors.black : AppTheme.lightBarBackground(scheme);
      surfaceColor = base.withValues(alpha: surfaceOpacity!.clamp(0.0, 1.0));
    }

    // No longer blurry when scrolling (blurEnabled=false) or on a solid background (opacity ≈ 1):
    // The blur layer cannot see the content, it is just pure overhead.
    final effectiveBlur = (!blurEnabled ||
            (surfaceOpacity != null && surfaceOpacity! >= 0.999))
        ? 0.0
        : blurSigma;

    BorderSide side(double opacity) {
      if (opacity <= 0.001) return BorderSide.none;
      return BorderSide(
        color: scheme.onSurface.withValues(alpha: 0.08 * opacity),
        width: kLiquidGlassBorderWidth,
      );
    }

    // ⚠️ The background color and light must be divided into two DecoratedBoxes** and cannot be stuffed into the same BoxDecoration.
    //
    // According to `_getBackgroundPaint` of flutter/painting/box_decoration.dart (lines 407-422):
    // As long as `gradient!= null`, the paint will be assigned to the shader, and the shader will be replaced entirely
    // `paint.color` - If both color and gradient are given in the decoration, the background color will not be drawn at all.
    // Only gradient layers take effect. I have stepped on it here: The middle part of the light highlight gradient is white@0 ⇒ The entire panel is almost completely transparent.
    // 4-tab directly reveals the page color (the actual measured effective opacity is only 1.2%), which shows that "the bottom bar and the page are blended into one".
    //
    // ① Background layer: **Without gradient**, it only determines the color and stroke of the main body of the panel.
    // Don’t use pure white for light colors: follow the theme’s “column” background color – the same as the top column one by one
    // (AppTheme.lightBarBackground). Previously, white@58% was stacked on nearly white pages.
    // above, the result is a pure white: neither following the theme color nor brighter than the page, top bar / page /
    // The layers of the three straps on the bottom column are all glued together.
    // Dark maintains black fog (overlaid on a dark gray page to get a slightly darker glass).
    final surface = DecoratedBox(
      decoration: BoxDecoration(
        color: surfaceColor,
        borderRadius: borderRadius,
        border: Border(
          top: side(topBorderOpacity),
          bottom: side(bottomBorderOpacity),
          left: side(1),
          right: side(1),
        ),
      ),
      // ② Light-receiving layer: only gradient, superimposed on the background color. Mix the two ingredients separately——
      // · Mist sheen: **resident**, covers the entire panel, and determines "the main body of the panel is one notch brighter than the page";
      // · Top highlight glow: It only acts on the top 16% of the panel. It is purely light-sensitive and can be turned off in the splicing state.
      // Turning off the highlight only affects the top 16%, and the brightness of the main body is strictly the same (the two were combined into a full-height
      // Gradient, the whole seam is turned off, and the brightness of the main body is taken away. The 4-tab of the browsing page is darker than the page).
      //
      // The light mode haze is 0: the field itself is already the "theme color mixed white", which is lighter than the page (the same color system)
      // If you go one step darker, the layers have already emerged; if you add white again, it will only wash out the theme color and make it all white again.
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: borderRadius,
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: const [0, 0.16, 1],
            colors: [
              Colors.white.withValues(
                alpha: _sheen(isDark) + _glow(isDark) * highlightOpacity,
              ),
              Colors.white.withValues(alpha: _sheen(isDark)),
              Colors.white.withValues(alpha: _sheen(isDark)),
            ],
          ),
        ),
        child: child ?? const SizedBox.expand(),
      ),
    );

    // When the background is solid (opacity ≈ 1), the entire layer skips BackdropFilter, instead of passing sigma to 0:
    // BackdropFilter will save and recalculate the background layer for its area as long as it enters the tree. The bottom bar of the browsing page is pressed
    // This overhead is paid frame by frame when scrolling the list, but it is not visible at all (issue #42 lags)
    // one of the sources). Just omit the entire layer here.
    if (effectiveBlur <= 0) {
      return ClipRRect(borderRadius: borderRadius, child: surface);
    }
    // Blur can only work on your own back: cut the shape first and then BackdropFilter, otherwise there will be a burr outside the rounded corners.
    return ClipRRect(
      borderRadius: borderRadius,
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(
          sigmaX: effectiveBlur,
          sigmaY: effectiveBlur,
          tileMode: TileMode.mirror,
        ),
        child: surface,
      ),
    );
  }

  /// The resident haze of the panel body: the spliced state and the independent state must share
  /// the same value, otherwise the two panels (or two forms of the same panel) will have a full
  /// stop of color difference. For dark color, take 0.06: black@42%. Stack #101318 to get ≈#090B0E,
  /// and then stack 0.06 white to get ≈#181A1C - one level lighter than the page, which is exactly
  /// the look and feel of the "floating glass" on the category page. The light color is 0: the
  /// theme color mixed with white itself is a darker level, see the comment of color in [build].
  static double _sheen(bool isDark) => isDark ? 0.06 : 0.0;

  /// Top light intensity: only stacked in the top 16% of the panel, does not affect the brightness
  /// of the subject.
  static double _glow(bool isDark) => isDark ? 0.04 : 0.16;
}
