import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Share target bridge: Receive files shared by third-party apps to Z3nF113 **Original URI**.
///
/// Replace the receive_sharing_intent plug-in (this plug-in copies content:// into the application
/// cache at the native layer and then returns the cache path, causing files in ordinary directories
/// to be copied unnecessarily, and "open location" can only be located in the cache directory).
/// This service only transparently transmits the original URI. Whether to copy or not is decided by
/// the IntentHandlerService on demand after the user selects "Open/Open Location".
///
/// ⚠️ The native side is a process-level singleton (ShareIntentBridge.kt): MainActivity uses a
/// cache engine, Activity may be destroyed and rebuilt while Dart isolate survives - all methods
/// check/clear the same static state. The Dart side needs to check [getPendingUris] once each at
/// "permission ready" and "resumed" (the latter is triggered by the resumed processing of
/// main.dart).
class ShareIntentService {
  static const MethodChannel _channel = MethodChannel(
    'com.n1g31.z3nf113/share_intent',
  );

  /// Query the currently pending share URI; if not, return null (idempotent, no consumption).
  ///
  /// ⚠️ Cache engine startup race condition (2026-11-01 evidence collection dart_error_* 20 hits):
  /// The app uses the audio_service cache engine. When resuming from the notification bar/recent
  /// tasks, Dart's first query may be earlier than the native handler registration - the first
  /// [MissingPluginException] is a timing problem rather than a true loss. Delayed retry can hit
  /// the target (native registration is completed synchronously in Activity onCreate). Silently
  /// downgrade and return null only after exhaustion of retries and still failure (same semantics
  /// as none and will never affect startup).
  static Future<ShareIntentInfo?> getPendingUris() async {
    for (var attempt = 0; ; attempt++) {
      try {
        final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
          'getShareIntent',
        );
        if (res == null) return null;
        final uris = (res['uris'] as List?)?.cast<String>() ?? const <String>[];
        if (uris.isEmpty) return null;
        return ShareIntentInfo(uris: uris, mime: res['mime'] as String?);
      } on MissingPluginException {
        // After retrying, the upper limit is still missing (true and not registered) before giving up; if it fails in the middle, wait for a beat and try again.
        if (attempt >= 3) return null;
        await Future<void>.delayed(const Duration(milliseconds: 500));
      } on PlatformException catch (e) {
        debugPrint('[share_intent] getPendingUris failed: ${e.code}');
        return null;
      }
    }
  }

  /// Register the callback of "native-side active push sharing request" (onNewIntent scenario).
  static void setIntentHandler(void Function(ShareIntentInfo info) handler) {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'onShareIntent') return;
      final args = call.arguments;
      if (args is! Map) return;
      final uris = (args['uris'] as List?)?.cast<String>() ?? const <String>[];
      if (uris.isEmpty) return;
      handler(ShareIntentInfo(uris: uris, mime: args['mime'] as String?));
    });
  }

  /// Consume the current pending status (called when Dart starts processing to prevent resumed from
  /// checking repeated dialogs).
  static Future<void> consume() async {
    try {
      await _channel.invokeMethod<void>('consume');
    } on PlatformException catch (e) {
      debugPrint('[share_intent] consume failed: ${e.code}');
    } on MissingPluginException {
      // Same as getPendingUris: start the race state, consumption failure may only cause the next supplementary check to be repeated once.
      // It's not worth writing a forensic log.
    }
  }
}

/// Pending share URI gate (the only handover point between native pending → Flutter).
///
/// ⚠️ Why do you have to go through the gate instead of main.dart to get the context of navigatorKey and process it directly:
/// · [navigatorKey].currentContext is **Navigator's own** context,
/// `Navigator.of(it)` (non-root) cannot get NavigatorState under release → return
/// null → `popUntil` Null pointer exception, the processing chain is interrupted on the spot;
/// · If the home page is changed to a loading page during processing, HomeScreen will be uninstalled - it holds the "cut tab /
/// The "Location Directory" channel disappeared. Although the compressed package was loaded into the browsing page, the interface still stopped at the category page.
///
/// Therefore, **HomeScreen uses its own context** to consume the value here after mounting it: the
/// value will remain hanging during cold start (permission gate/application lock) until the home
/// page actually appears.
class ShareIntentGate {
  /// The original URI currently pending; null = None.
  static final ValueNotifier<String?> pending = ValueNotifier<String?>(null);

  /// Publish a pending URI (override: subsequent shares will be subject to the latest one).
  static void publish(String uri) {
    if (uri.isEmpty) return;
    pending.value = uri;
  }

  /// Remove and empty (consume). Otherwise, null is returned.
  static String? take() {
    final value = pending.value;
    pending.value = null;
    return value;
  }
}

/// Share the context of the request once.
class ShareIntentInfo {
  /// List of shared files URI (original content://, not copied). Currently only the first one is
  /// processed.
  final List<String> uris;

  /// The MIME type declared by the sharing party (may be null).
  final String? mime;

  const ShareIntentInfo({required this.uris, this.mime});
}
