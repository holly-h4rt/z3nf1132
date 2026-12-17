import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Read and register the "current system font" (including the font selected by the user in the
/// system settings/theme) as the Flutter font family.
///
/// Flutter uses Skia/Impeller for rendering and does not use Android's Typeface system, so the
/// system theme font is invalid for Flutter by default, and only the factory default font is used.
/// This service obtains the system font file path through the native channel, registers it as
/// [fontFamily] with FontLoader, and the theme points to it to truly follow the system font.
///
/// In addition, a **fixed factory CJK font** [fallbackFontFamily] is provided: in-app fonts
/// (LexendDeca, etc.) generally do not contain Chinese glyphs, and will fall back to the system
/// sans-serif by default; on ROM such as vivo, which replaces the system sans-serif with the theme
/// font, the Chinese will still change with the theme after selecting the application font. After
/// using it as an explicit fallback, Chinese uses the fixed factory font and is no longer polluted
/// by the system theme font.
///
/// Any failure (channel unavailable/path does not exist/loading exception) will fall back silently,
/// [isLoaded] / [isFallbackLoaded] will remain false, and the caller will fall back to the original
/// behavior without affecting startup.
class SystemFontService {
  SystemFontService._();

  static const MethodChannel _channel = MethodChannel('com.n1g31.z3nf113/system_font');

  /// The registered font family name, which the theme uses to point to the system theme font.
  static const String fontFamily = 'SystemThemeFont';

  /// Fixed factory CJK fallback family name after registration.
  static const String fallbackFontFamily = 'AppCjkFallback';

  static bool _loaded = false;
  static bool get isLoaded => _loaded;

  static bool _fallbackLoaded = false;
  static bool get isFallbackLoaded => _fallbackLoaded;

  static Future<Map<String, dynamic>?> _fontPaths() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>('getFontPaths');
      return result;
    } catch (e) {
      debugPrint('[SystemFont] getFontPaths failed: $e');
      return null;
    }
  }

  static Future<bool> _register(String family, Object? path) async {
    if (path is! String || path.isEmpty) return false;
    try {
      final file = File(path);
      if (!await file.exists()) return false;
      final Uint8List bytes = await file.readAsBytes();
      final loader = FontLoader(family);
      loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
      return true;
    } catch (e) {
      debugPrint('[SystemFont] load $family failed: $e');
      return false;
    }
  }

  /// Also loads system theme fonts and fixed factory CJK fallback. Repeated call safety: If both
  /// items are loaded, return to the current state directly. Returns whether the system theme font
  /// is successfully registered (if failed, the caller will fall back to the system default font).
  static Future<bool> ensureLoaded() async {
    final paths = await _fontPaths();
    final systemPath = paths?['system'];
    final fallbackPath = paths?['cjkFallback'];

    if (!_fallbackLoaded && fallbackPath != null) {
      _fallbackLoaded = await _register(fallbackFontFamily, fallbackPath);
      if (_fallbackLoaded) debugPrint('[SystemFont] cjk fallback loaded: $fallbackPath');
    } else if (_fallbackLoaded) {
      debugPrint('[SystemFont] cjk fallback already loaded');
    }

    if (_loaded) return true;
    if (systemPath == null) return false;
    _loaded = await _register(fontFamily, systemPath);
    if (_loaded) debugPrint('[SystemFont] loaded: $systemPath');
    return _loaded;
  }

  /// Separately make sure the CJK fallback is loaded (non-system font option used).
  static Future<bool> ensureFallbackLoaded() async {
    if (_fallbackLoaded) return true;
    final paths = await _fontPaths();
    final fallbackPath = paths?['cjkFallback'];
    if (fallbackPath == null) return false;
    _fallbackLoaded = await _register(fallbackFontFamily, fallbackPath);
    if (_fallbackLoaded) debugPrint('[SystemFont] cjk fallback loaded: $fallbackPath');
    return _fallbackLoaded;
  }
}
