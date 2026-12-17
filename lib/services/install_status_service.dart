import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Query the "Installed/Not Installed" status of the installation package.
///
/// For the native side implementation, see `InstallStatusResolver.kt` (`MainActivity.kt` and `getInstallStatus`
/// Only forward one line). The judgment caliber is **strict**: **package name + version number + architecture** all three are consistent at the same time
/// It’s considered “installed”——
/// - `.apk`: `getPackageArchiveInfo` Get package name / versionName / versionCode,
/// And get ABI from the `lib/<abi>/` directory name in the zip;
/// - `.xapk/.apks/.apkm/.aab`: Scan the small metadata entries in the container to see if the installed package name appears.
/// ABI The clue is taken from the split file name in the container (the version number of `.apks/.apkm` cannot be obtained, which is a known limitation).
///
/// The reason for "version + architecture": `--split-per-abi` will produce multiple APK with the
/// same package name and the same versionName, with only ABI being different. Only the package name
/// will make them all display "Installed".
class InstallStatusService {
  static const MethodChannel _channel = MethodChannel(
    'com.n1g31.z3nf113/apk_editor',
  );

  /// Batch query. Returns `path -> status`; `1` = installed, `0` = not installed, `-1` = undetermined.
  /// If it fails, an empty table is returned (the caller is treated as "unable to determine" and
  /// the identifier is not displayed).
  static Future<Map<String, int>> getStatuses(List<String> paths) async {
    if (paths.isEmpty) return const {};
    try {
      final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'getInstallStatus',
        {'paths': paths},
      );
      if (res == null) return const {};
      final out = <String, int>{};
      res.forEach((key, value) {
        final v = value is int ? value : (value as num?)?.toInt() ?? -1;
        out[key.toString()] = v;
      });
      return out;
    } catch (_) {
      return const {};
    }
  }
}

class _Entry {
  final int status;
  final String fingerprint;
  const _Entry(this.status, this.fingerprint);
}

/// Installation status cache (single case): cache results according to "path + file fingerprint",
/// batch debounce query, and automatically increment [revision] after the results are ready to
/// refresh the interface.
///
/// The reason for caching: the directory list/grid will be rebuilt repeatedly with scrolling. If a
/// native call is issued for each build, scrolling will be slowed down. Here, each entry is only
/// registered once when it is "first seen" or "the file changes", and the registrations within 40ms
/// are combined into one native batch call.
class InstallStatusCache {
  InstallStatusCache._();

  static final InstallStatusCache instance = InstallStatusCache._();

  /// It is incremented when the query results are updated for ValueListenableBuilder to refresh.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  final Map<String, _Entry> _entries = {};
  final Map<String, String> _pending = {};
  Timer? _timer;
  bool _flushing = false;

  static String _fp(int size, int modifiedMs) => '$size@$modifiedMs';

  /// Synchronization value: `true` installed / `false` not installed / `null` unknown (no
  /// identification is displayed).
  bool? statusOf(String path, int size, int modifiedMs) {
    final entry = _entries[path];
    if (entry == null || entry.fingerprint != _fp(size, modifiedMs)) return null;
    if (entry.status < 0) return null;
    return entry.status == 1;
  }

  /// Register a path to be queried (executed in batches after debounce).
  void request(String path, int size, int modifiedMs) {
    final fp = _fp(size, modifiedMs);
    final entry = _entries[path];
    if (entry != null && entry.fingerprint == fp) return;
    if (_pending[path] == fp) return;
    _pending[path] = fp;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 40), _flush);
  }

  Future<void> _flush() async {
    if (_flushing) return;
    _flushing = true;
    try {
      final batch = Map<String, String>.from(_pending);
      _pending.clear();
      if (batch.isEmpty) return;
      final res = await InstallStatusService.getStatuses(batch.keys.toList());
      for (final item in batch.entries) {
        _entries[item.key] = _Entry(res[item.key] ?? -1, item.value);
      }
      revision.value++;
    } finally {
      _flushing = false;
      if (_pending.isNotEmpty) {
        _timer?.cancel();
        _timer = Timer(const Duration(milliseconds: 40), _flush);
      }
    }
  }

  /// Installation/uninstallation may change the status of any installation package. Clear the cache
  /// and check again when returning to the foreground.
  void invalidateAll() {
    _timer?.cancel();
    _timer = null;
    if (_entries.isEmpty && _pending.isEmpty) return;
    _entries.clear();
    _pending.clear();
    revision.value++;
  }
}
