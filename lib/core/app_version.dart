import 'package:package_info_plus/package_info_plus.dart';

String? _cachedVersion;

/// Reads the version declared in pubspec.yaml for display throughout the UI.
///
/// Everything goes through here, to avoid hardcoding the version in the drawer / About page as before,
/// where a missed update during a release bump showed a stale version. Cached in-process; repeat calls skip the platform channel.
/// Returns an empty string on failure; callers handle the fallback themselves (do not fall back to a hardcoded old version).
Future<String> getAppVersion() async {
  final cached = _cachedVersion;
  if (cached != null) return cached;
  try {
    final info = await PackageInfo.fromPlatform();
    _cachedVersion = info.version;
    return info.version;
  } catch (_) {
    return '';
  }
}
