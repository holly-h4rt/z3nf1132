import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

/// Persistence status related to the category page "Backup to Cloud":
/// 1. The "Auto Backup" switch for each category (controls the visibility of the Auto Backup switch in the backup menu).
/// 2. Synchronization record [CategorySyncRecord]: records the correspondence between each backed up local file and its remote copy,
/// Prune logic used for cloud emblem display and "automatically revoke cloud emblem after remote/local files are deleted".
/// Note: Only "local → remote" one-way backup is supported, and there is no direction selection.
class CategorySyncService {
  static const String _keyAutoSync = 'category_auto_sync_enabled';
  static const String _keyRecords = 'category_sync_records';

  static Map<String, bool> _autoSyncCache = {};
  static List<CategorySyncRecord> _recordsCache = [];
  static bool _loaded = false;

  /// Called when the application starts, preload cache (needs to await before runApp).
  static Future<void> init() async {
    if (_loaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final autoStr = prefs.getString(_keyAutoSync);
      if (autoStr != null) {
        try {
          final map = jsonDecode(autoStr) as Map<String, dynamic>;
          _autoSyncCache = map.map((k, v) => MapEntry(k, v is bool ? v : false));
        } catch (_) {
          _autoSyncCache = {};
        }
      }
      final recStr = prefs.getString(_keyRecords);
      if (recStr != null) {
        try {
          final list = jsonDecode(recStr) as List<dynamic>;
          _recordsCache = list
              .whereType<Map<String, dynamic>>()
              .map((m) => CategorySyncRecord.fromJson(m))
              .where((r) => r != null)
              .cast<CategorySyncRecord>()
              .toList();
        } catch (_) {
          _recordsCache = [];
        }
      }
    } catch (_) {
      // Ignore read exceptions, keep cache empty
    }
    _loaded = true;
  }

  /// Whether "automatic backup" is turned on for a certain category.
  static Future<bool> isAutoSyncEnabled(String label) async {
    await init();
    return _autoSyncCache[label] ?? false;
  }

  static Future<void> setAutoSyncEnabled(String label, bool enabled) async {
    await init();
    _autoSyncCache[label] = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_keyAutoSync, jsonEncode(_autoSyncCache));
    } catch (_) {}
  }

  /// Synchronous reading: Whether the local path has been synchronized (a cloud emblem will be
  /// displayed if there is a valid record). Need to be called after [init] (loaded when the
  /// application starts).
  static bool isSyncedLocalPath(String path) {
    for (final r in _recordsCache) {
      if (r.localPath == path) return true;
    }
    return false;
  }

  /// Synchronous reading: whether there are synchronized files in a certain directory (used to
  /// display the cloud emblem on the folder tile).
  static bool hasSyncedFileUnder(String dir) {
    if (dir.isEmpty) return false;
    final prefix = dir.endsWith('/') ? dir : '$dir/';
    for (final r in _recordsCache) {
      if (r.localPath == dir || r.localPath.startsWith(prefix)) return true;
    }
    return false;
  }

  /// Synchronous reading: Returns all current synchronization records (the provider prunes them
  /// accordingly during synchronization).
  static List<CategorySyncRecord> getAllRecords() {
    return List<CategorySyncRecord>.from(_recordsCache);
  }

  /// Global coverage saves records (provider is called after synchronization/pruning is completed).
  static Future<void> saveAllRecords(List<CategorySyncRecord> records) async {
    await init();
    _recordsCache = List<CategorySyncRecord>.from(records);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _keyRecords,
        jsonEncode(_recordsCache.map((r) => r.toJson()).toList()),
      );
    } catch (_) {}
  }
}

/// Single synchronization record: a mapping of a local file to its remote copy. [toRemote]=true
/// means "local → remote" is generated (local files display cloud emblem); [toRemote]=false means
/// "remote → local" is generated (files downloaded from remote to local display cloud emblem).
class CategorySyncRecord {
  final String category;
  final String localPath;
  /// Remote copy path, in the form `remote://{connectionId}|{serverPath}`.
  final String remotePath;
  final int size;
  final bool toRemote;

  CategorySyncRecord({
    required this.category,
    required this.localPath,
    required this.remotePath,
    required this.size,
    required this.toRemote,
  });

  Map<String, dynamic> toJson() => {
        'c': category,
        'l': localPath,
        'r': remotePath,
        's': size,
        't': toRemote ? 1 : 0,
      };

  static CategorySyncRecord? fromJson(Map<String, dynamic> m) {
    try {
      return CategorySyncRecord(
        category: m['c'] as String,
        localPath: m['l'] as String,
        remotePath: m['r'] as String,
        size: (m['s'] is int) ? m['s'] as int : 0,
        toRemote: (m['t'] as int? ?? 1) == 1,
      );
    } catch (_) {
      return null;
    }
  }
}
