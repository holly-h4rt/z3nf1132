import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../core/navigator_key.dart';
import '../l10n/generated/app_localizations.dart';

/// Desktop lyrics floating window service (Flutter side encapsulation)
///
/// Communicates with native [DesktopLyricService.kt] via MethodChannel, providing:
/// - Permission check/request (SYSTEM_ALERT_WINDOW)
/// - Show/hide floating window
/// - Real-time update of single line lyrics text
/// - Monitor the click event of the floating window (used to switch play/pause)
///
/// The playback control panel of the notification bar is provided independently by
/// [Z3nF113AudioHandler] (audio_service) and is not within the scope of this service.
class DesktopLyricService {
  DesktopLyricService._();

  static const MethodChannel _channel =
      MethodChannel('com.n1g31.z3nf113/desktop_lyric');

  /// Singleton instance
  static final DesktopLyricService instance = DesktopLyricService._();

  /// Click callback listener (click from native floating window)
  final StreamController<void> _onLyricClickController =
      StreamController<void>.broadcast();

  /// Click event stream exposed to the upper layer
  Stream<void> get onLyricClick => _onLyricClickController.stream;

  bool _initialized = false;

  /// Initialize MethodCallHandler (initialized only once)
  void ensureInitialized() {
    if (_initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'onLyricClick':
          _onLyricClickController.add(null);
          break;
        default:
          break;
      }
    });
  }

  /// Check whether floating window permission has been granted
  Future<bool> checkPermission() async {
    try {
      final result = await _channel.invokeMethod<bool>('checkPermission');
      return result ?? false;
    } catch (e) {
      debugPrint('[DesktopLyric] checkPermission failed: $e');
      return false;
    }
  }

  /// Jump to system settings to request floating window permissions
  Future<bool> requestPermission() async {
    try {
      final result = await _channel.invokeMethod<bool>('requestPermission');
      return result ?? false;
    } catch (e) {
      debugPrint('[DesktopLyric] requestPermission failed: $e');
      return false;
    }
  }

  /// Show floating window (only update text if already displayed)
  ///
  /// [text] Initial lyrics text; [x]/[y] Initial position (upper left is the origin).
  /// [highlightColor] Part of the color has been sung (ARGB int, such as 0xFFFF8800); [normalColor]
  /// Part of the color has not been sung.
  Future<bool> show(String text, {int x = 0, int y = 200, int? highlightColor, int? normalColor}) async {
    try {
      // When the native `addView` fails, it will use Toast to prompt "Failed to display the floating window:..." - the native has no locale
      // Variant resources, so pass the template (`%s` placeholder) according to the in-app language, otherwise the prompt will always be Chinese.
      final ctx = navigatorKey.currentContext;
      final result = await _channel.invokeMethod<bool>('show', {
        'text': text,
        'x': x,
        'y': y,
        if (highlightColor != null) 'highlightColor': highlightColor,
        if (normalColor != null) 'normalColor': normalColor,
        if (ctx != null) 'errorTemplate': L10n.of(ctx).desktop_lyric_overlay_failed('%s'),
      });
      return result ?? false;
    } catch (e) {
      debugPrint('[DesktopLyric] show failed: $e');
      return false;
    }
  }

  /// Hide floating window
  Future<bool> hide() async {
    try {
      final result = await _channel.invokeMethod<bool>('hide');
      return result ?? false;
    } catch (e) {
      debugPrint('[DesktopLyric] hide failed: $e');
      return false;
    }
  }

  /// Updated lyric text and word-by-word highlight positions
  ///
  /// [text] The full text of the current lyric line; [highlightLen] The number of sung characters
  /// (counted from the beginning of the line). The native end will use [ForegroundColorSpan] to
  /// render the first [highlightLen] characters as highlighted colors, and the rest as normal
  /// colors to achieve a word-by-word karaoke effect. [highlightColor] / [normalColor]: Color
  /// update (ARGB int), if null is passed, the last value will be used.
  Future<bool> updateLyric(String text, {int highlightLen = 0, int? highlightColor, int? normalColor}) async {
    try {
      final result = await _channel.invokeMethod<bool>('updateLyric', {
        'text': text,
        'highlightLen': highlightLen,
        if (highlightColor != null) 'highlightColor': highlightColor,
        if (normalColor != null) 'normalColor': normalColor,
      });
      return result ?? false;
    } catch (e) {
      // Occasional errors during high-frequency calls do not disturb users.
      return false;
    }
  }

  /// Whether the floating window is currently being displayed
  Future<bool> isShowing() async {
    try {
      final result = await _channel.invokeMethod<bool>('isShowing');
      return result ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Set the initial position of the floating window (only takes effect the next time you show)
  Future<bool> setPosition(int x, int y) async {
    try {
      final result = await _channel.invokeMethod<bool>('setPosition', {
        'x': x,
        'y': y,
      });
      return result ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Release resources (generally called when the app exits)
  void dispose() {
    _onLyricClickController.close();
  }
}
