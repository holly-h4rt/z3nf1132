import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Bridged by the "System File Selector" when launched by a third-party app with ACTION_GET_CONTENT
/// / ACTION_PICK.
///
/// Background: After Z3nF113 registers the GET_CONTENT entry, it will appear in the system chooser
/// as an optional source. At this time, the regular home page should not be displayed, but
/// Z3nF113's own file browser (`InternalFilePickerScreen`) should be opened directly to let the
/// user select files. After selecting, the results are returned to the calling party - this is much
/// easier to use than the "Z3nF113 Storage" list page rendered by DocumentsUI in the system
/// selector.
///
/// ⚠️ All methods can only be called after `runApp()` ** (internal await native channel).
class SystemFilePickerService {
  static const MethodChannel _channel = MethodChannel('com.n1g31.z3nf113/file_picker');

  /// Check whether this startup is in "System File Selector" mode.
  static Future<SystemFilePickerInfo> getInfo() async {
    try {
      final res = await _channel.invokeMethod<Map<dynamic, dynamic>>('getPickerInfo');
      if (res == null) return SystemFilePickerInfo.none;
      return SystemFilePickerInfo(
        isPicker: res['isPicker'] == true,
        allowMultiple: res['allowMultiple'] == true,
        mime: res['mime'] as String?,
      );
    } on PlatformException catch (e) {
      // The native side will also go here when the channel has not been registered (MissingPluginException is
      // Implementation class of PlatformException) will be processed as "normal startup".
      debugPrint('[file_picker] getPickerInfo failed: ${e.code}');
      return SystemFilePickerInfo.none;
    }
  }

  /// Register the callback of "native side actively pushes file selection request".
  ///
  /// Used for `onNewIntent`: MainActivity is singleTask and Z3nF113 is already running in the
  /// background. When the third party calls up the selected file again, onCreate will not be
  /// executed. At this time, the native side has no chance to answer Dart's query and can only
  /// actively push it. If you do not register, this "Z3nF113 is in the background" scenario will
  /// only bring the homepage to the foreground, and the file selection interface will not appear.
  static void setIntentHandler(void Function(SystemFilePickerInfo info) handler) {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'onPickerIntent') return;
      final args = call.arguments;
      if (args is! Map) return;
      handler(
        SystemFilePickerInfo(
          isPicker: args['isPicker'] == true,
          allowMultiple: args['allowMultiple'] == true,
          mime: args['mime'] as String?,
        ),
      );
    });
  }

  /// Return the selected file path to the caller and end this page (native side setResult +
  /// finish).
  static Future<bool> finishPick(List<String> paths) async {
    try {
      final ok = await _channel.invokeMethod<bool>('finishPick', {'paths': paths});
      return ok == true;
    } on PlatformException catch (e) {
      debugPrint('[file_picker] finishPick failed: ${e.code}');
      return false;
    }
  }

  /// The user cancels the selection (native side setResult(CANCELED) + finish).
  static Future<void> cancelPick() async {
    try {
      await _channel.invokeMethod<void>('cancelPick');
    } on PlatformException catch (e) {
      debugPrint('[file_picker] cancelPick failed: ${e.code}');
    }
  }
}

/// The "System File Selector" context started this time.
class SystemFilePickerInfo {
  /// Whether it is called by a third-party app for file selection.
  final bool isPicker;

  /// Whether the calling party allows the selection of multiple files
  /// (Intent.EXTRA_ALLOW_MULTIPLE).
  final bool allowMultiple;

  /// The MIME type required by the caller (may be `*/*` or null, indicating no restriction).
  final String? mime;

  const SystemFilePickerInfo({
    required this.isPicker,
    this.allowMultiple = false,
    this.mime,
  });

  /// Normal startup (not the selected file being called).
  static const SystemFilePickerInfo none = SystemFilePickerInfo(isPicker: false);
}
