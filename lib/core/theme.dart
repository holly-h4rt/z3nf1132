import 'package:flutter/material.dart';
import '../services/system_font_service.dart';

/// Apply the local font family (LexendDeca / Ndot57 / NType82, etc.) to the [base] text theme as a
/// whole.
///
/// Fonts are all from local assets declared by pubspec and do not rely on network downloads at
/// runtime.
TextTheme _localFontTextTheme(
  TextTheme base,
  String fontFamily, {
  List<String>? fontFamilyFallback,
}) {
  return base.copyWith(
    displayLarge: base.displayLarge?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    displayMedium: base.displayMedium?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    displaySmall: base.displaySmall?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    headlineLarge: base.headlineLarge?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    headlineMedium: base.headlineMedium?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    headlineSmall: base.headlineSmall?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    titleLarge: base.titleLarge?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    titleMedium: base.titleMedium?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    titleSmall: base.titleSmall?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    bodyLarge: base.bodyLarge?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    bodyMedium: base.bodyMedium?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    bodySmall: base.bodySmall?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    labelLarge: base.labelLarge?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    labelMedium: base.labelMedium?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
    labelSmall: base.labelSmall?.copyWith(fontFamily: fontFamily, fontFamilyFallback: fontFamilyFallback),
  );
}

class AppTheme {
  static const Color seedColor = Color(0xFF369FE7);
  
  static ThemeData getAppTheme({
    required bool light,
    bool pitchBlack = false,
    Color? seed,
    ColorScheme? customScheme,
    String fontFamily = 'system',
  }) {
    final rawColor = seed ?? seedColor;
    final brightness = light ? Brightness.light : Brightness.dark;

    ColorScheme colorScheme;
    if (customScheme != null) {
      colorScheme = customScheme.copyWith(brightness: brightness);
    } else {
      final baseScheme = ColorScheme.fromSeed(
        seedColor: rawColor,
        brightness: brightness,
        contrastLevel: 0.05,
        dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
      );
      colorScheme = baseScheme.copyWith(
        primary: rawColor,
      );
    }

    // AMOLED Pure black mode: Cover the surface series color as pure black/nearly pure black,
    // Make NavigationBar, Drawer, Surface and all other components using colorScheme.surface truly black.
    if (pitchBlack && !light) {
      colorScheme = colorScheme.copyWith(
        surface: Colors.black,
        surfaceContainerLowest: Colors.black,
        surfaceContainerLow: const Color(0xFF080808),
        surfaceContainer: const Color(0xFF101010),
        surfaceContainerHigh: const Color(0xFF1A1A1A),
        surfaceContainerHighest: const Color(0xFF242424),
      );
    }

    final effectivePrimary = colorScheme.primary;
    final mainColorMultiplier = pitchBlack ? 0.1 : 0.8;
    final pitchGrey = pitchBlack ? const Color.fromARGB(255, 14, 14, 14) : const Color.fromARGB(255, 35, 35, 35);
    final pitchBlackColor = pitchBlack ? const Color.fromARGB(255, 0, 0, 0) : null;

    int getColorAlpha(int a) => (a * mainColorMultiplier).round();
    Color getMainColorWithAlpha(int a) => effectivePrimary.withAlpha(getColorAlpha(a));

    final cardColor = Color.alphaBlend(
      getMainColorWithAlpha(35),
      light ? const Color.fromARGB(255, 255, 255, 255) : pitchGrey,
    );

    // Map font keys to actual font families/themes
    TextTheme? textTheme;
    String? effectiveFontFamily;
    final isSystemFont = fontFamily == 'system';
    // The fonts in the application generally do not have Chinese fonts; use the fixed factory CJK font for cover.
    // Avoid vivo this kind of ROM After replacing sans-serif with the theme font, the Chinese still follows the theme.
    final List<String>? appFontFallback = SystemFontService.isFallbackLoaded
        ? const [SystemFontService.fallbackFontFamily]
        : null;

    final baseTextTheme = ThemeData(brightness: brightness).textTheme;

    switch (fontFamily) {
      // Follow the system font: Point to the "system current font" registered with SystemFontService (including system theme font).
      // When it is not loaded successfully, effectiveFontFamily is null → use the system default font without crashing.
      case 'system':
        effectiveFontFamily = SystemFontService.isLoaded ? SystemFontService.fontFamily : null;
        textTheme = null;
        break;
      case 'nothing':
        effectiveFontFamily = 'NType82';
        textTheme = const TextTheme(
          displayLarge: TextStyle(fontFamily: 'Ndot57'),
          displayMedium: TextStyle(fontFamily: 'Ndot57'),
          displaySmall: TextStyle(fontFamily: 'Ndot57'),
          headlineLarge: TextStyle(fontFamily: 'Ndot57', fontWeight: FontWeight.bold),
          headlineMedium: TextStyle(fontFamily: 'Ndot57', fontWeight: FontWeight.bold),
          headlineSmall: TextStyle(fontFamily: 'Ndot57', fontWeight: FontWeight.bold),
          titleLarge: TextStyle(fontFamily: 'Ndot57', fontWeight: FontWeight.bold),
          titleMedium: TextStyle(fontFamily: 'Ndot57', fontWeight: FontWeight.bold),
          titleSmall: TextStyle(fontFamily: 'Ndot57', fontWeight: FontWeight.bold),
          bodyLarge: TextStyle(fontFamily: 'NType82'),
          bodyMedium: TextStyle(fontFamily: 'NType82'),
          bodySmall: TextStyle(fontFamily: 'NType82'),
          labelLarge: TextStyle(fontFamily: 'NType82', fontWeight: FontWeight.bold),
          labelMedium: TextStyle(fontFamily: 'NType82'),
          labelSmall: TextStyle(fontFamily: 'NType82'),
        ).apply(fontFamilyFallback: appFontFallback);
        break;
      case 'custom':
        effectiveFontFamily = 'CustomFont';
        textTheme = _localFontTextTheme(baseTextTheme, 'CustomFont', fontFamilyFallback: appFontFallback);
        break;
      case 'default':
      default:
        effectiveFontFamily = 'LexendDeca';
        textTheme = _localFontTextTheme(baseTextTheme, 'LexendDeca', fontFamilyFallback: appFontFallback);
        break;
    }

    return ThemeData(
      brightness: brightness,
      useMaterial3: true,
      colorScheme: colorScheme,
      fontFamily: effectiveFontFamily,
      textTheme: textTheme,
      // Do not add any fallback chain when following system fonts and maintain pure system font rendering;
      // The application fonts use the fixed factory CJK fallback to avoid system theme fonts.
      fontFamilyFallback: isSystemFont ? null : appFontFallback,
      scaffoldBackgroundColor: pitchBlackColor ?? (light ? lightPageBackground(colorScheme) : null),
      splashColor: Colors.transparent,
      highlightColor: light ? Colors.black.withAlpha(20) : Colors.white.withAlpha(pitchBlackColor == null ? 10 : 25),
      disabledColor: light ? const Color.fromARGB(200, 160, 160, 160) : const Color.fromARGB(200, 60, 60, 60),
      applyElevationOverlayColor: false,
      appBarTheme: AppBarTheme(
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        backgroundColor: pitchBlackColor ?? (light ? lightBarBackground(colorScheme) : null),
        actionsIconTheme: IconThemeData(
          color: light ? const Color.fromARGB(200, 40, 40, 40) : const Color.fromARGB(200, 233, 233, 233),
        ),
        iconTheme: IconThemeData(
          color: light ? const Color.fromARGB(200, 40, 40, 40) : const Color.fromARGB(200, 233, 233, 233),
        ),
        titleTextStyle: TextStyle(
          color: light ? Colors.black.withAlpha(160) : Colors.white.withAlpha(210),
          fontSize: 20,
          fontWeight: FontWeight.w600,
          fontFamily: effectiveFontFamily,
          fontFamilyFallback: isSystemFont ? null : appFontFallback,
        ),
      ),
      secondaryHeaderColor: light ? const Color.fromARGB(200, 240, 240, 240) : const Color.fromARGB(222, 10, 10, 10),
      iconTheme: IconThemeData(
        color: light ? const Color.fromARGB(200, 40, 40, 40) : const Color.fromARGB(200, 233, 233, 233),
      ),
      shadowColor: light ? const Color.fromARGB(180, 100, 100, 100) : const Color.fromARGB(222, 10, 10, 10),
      dividerTheme: const DividerThemeData(
        thickness: 4,
        indent: 0.0,
        endIndent: 0.0,
      ),
      cardColor: cardColor,
      cardTheme: CardThemeData(
        elevation: 12.0,
        color: Color.alphaBlend(
          getMainColorWithAlpha(45),
          light ? const Color.fromARGB(255, 255, 255, 255) : pitchGrey,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14.0 * 1.5),
        ),
      ),
      dialogTheme: DialogThemeData(
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24.0 * 1.5)),
        backgroundColor: light
            ? Color.alphaBlend(getMainColorWithAlpha(60), Colors.white)
            : Color.alphaBlend(getMainColorWithAlpha(20), pitchBlackColor ?? const Color.fromARGB(255, 12, 12, 12)),
      ),
      popupMenuTheme: PopupMenuThemeData(
        surfaceTintColor: Colors.transparent,
        elevation: 12.0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16.0 * 1.5),
        ),
        color: light ? Color.alphaBlend(cardColor.withAlpha(180), Colors.white) : Color.alphaBlend(cardColor.withAlpha(180), Colors.black),
      ),
    );
  }

  static ThemeData get lightTheme => getAppTheme(light: true);
  static ThemeData get darkTheme => getAppTheme(light: false);

  /// The "**field**" background color in light mode is shared by the top bar, the bottom 4-tab
  /// navigation, and the bottom operation bar of the browsing page.
  ///
  /// Theme color 12% mixed white. The method of making the commission public is to allow the glass
  /// layer (`liquid_glass_panel.dart`) to get the same color as the top bar bit by bit - the 4-tab
  /// used to be pure white, pure white stacked on top of pure white. It neither follows the theme
  /// color nor is brighter than the page. The levels of the three strips (top bar/page/bottom bar)
  /// are blurred.
  ///
  /// Only light mode makes sense; dark/AMOLED takes the `scaffoldBackgroundColor` branch.
  static Color lightBarBackground(ColorScheme scheme) =>
      Color.alphaBlend(scheme.primary.withAlpha(30), Colors.white);

  /// The background color of "**Page**" in light mode (scaffoldBackgroundColor): theme color 4%
  /// mixed with white.
  ///
  /// It must be one step lighter than [lightBarBackground]: the page is lighter and the columns are
  /// deeper, so that the navigation bar and top bar can "float" out of the page instead of blending
  /// into the page (user requirements: the category page/browse page should follow the theme color,
  /// but be lighter).
  static Color lightPageBackground(ColorScheme scheme) =>
      Color.alphaBlend(scheme.primary.withAlpha(10), Colors.white);

  /// Page-level Scaffold background color (including AMOLED pure black mode).
  ///
  /// **Do not press `brightness == dark` to return to pure black by yourself**: AMOLED is an
  /// independent switch (`FileManagerProvider.amoledMode` → `getAppTheme(pitchBlack:...)`).
  /// `scaffoldBackgroundColor` is pure black only when the switch is on; when it is off, the
  /// background of the dark theme is dark gray. In the past, it returned to pure black
  /// unconditionally, so the browsing page was darker than the category/transfer/settings page. The
  /// two layers of Scaffold revealed a circle of color difference across the seam of the bottom
  /// bar. The switch status has been written into the theme, and it is returned directly here - the
  /// inner and outer layers, and any page have the same source.
  static Color getAmoledScaffoldBackground(ThemeData theme) =>
      theme.scaffoldBackgroundColor;

  /// AMOLED Card/container background in pure black mode (micro-gradations on a pure black
  /// background).
  static Color getAmoledSurface(ThemeData theme) {
    if (theme.brightness == Brightness.dark) {
      return const Color(0xFF0A0A0A);
    }
    return theme.colorScheme.surface;
  }
}
