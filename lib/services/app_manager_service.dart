import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';
import '../core/utils.dart';
import '../models/app_info_model.dart';

class AppManagerService {
  static const MethodChannel _channel = MethodChannel('com.n1g31.z3nf113/root_shizuku');

  static Future<List<AppInfoModel>> getInstalledApps({bool includeSystem = false}) async {
    try {
      final List<dynamic>? apps = await _channel.invokeMethod<List<dynamic>>(
        'getInstalledApps',
        {'includeSystem': includeSystem},
      );
      if (apps == null) return [];
      return apps.map((map) => AppInfoModel.fromMap(Map<dynamic, dynamic>.from(map))).toList();
    } catch (e) {
      return [];
    }
  }

  /// Package name → icon Future / Bytes. Must memoize by package name (fixed in 2026-12-03):
  /// FutureBuilder in the list item will re-call getAppIcon every time it is built, and the future
  /// instance keeps changing when scrolling quickly → FutureBuilder returns the snapshot to
  /// waiting, and even after getting the icon, it returns to the default folder icon; it does not
  /// recover until it stops scrolling. After reusing the same Future `oldWidget.future ==
  /// widget.future`, the snapshot remains unchanged and the native call is only issued once.
  static final Map<String, Future<Uint8List?>> _appIconFutures = {};
  static final Map<String, Uint8List?> _appIconBytes = {};

  /// Icons with the same package name require the entire process to reuse the same Future instance.
  static Future<Uint8List?> getAppIcon(String packageName) {
    return _appIconFutures.putIfAbsent(
      packageName,
      () => _fetchAppIcon(packageName),
    );
  }

  /// The completed icon bytes are used for FutureBuilder.initialData to be filled synchronously to
  /// avoid the first frame of the newly entered list item being blank (when the Future has been
  /// completed by other items, this item should not have another empty frame).
  static Uint8List? peekAppIcon(String packageName) =>
      _appIconBytes[packageName];

  static Future<Uint8List?> _fetchAppIcon(String packageName) async {
    try {
      final Uint8List? iconBytes = await _channel.invokeMethod<Uint8List>(
        'getAppIcon',
        {'packageName': packageName},
      );
      _appIconBytes[packageName] = iconBytes;
      return iconBytes;
    } catch (e) {
      _appIconBytes[packageName] = null;
      return null;
    }
  }

  static Future<Uint8List?> getApkIcon(String apkPath) async {
    try {
      final Uint8List? iconBytes = await _channel.invokeMethod<Uint8List>(
        'getApkIcon',
        {'apkPath': apkPath},
      );
      return iconBytes;
    } catch (e) {
      return null;
    }
  }

  static Future<bool> launchApp(String packageName) async {
    try {
      final bool? success = await _channel.invokeMethod<bool>(
        'launchApp',
        {'packageName': packageName},
      );
      return success ?? false;
    } catch (e) {
      return false;
    }
  }

  static Future<bool> openAppDetails(String packageName) async {
    try {
      final bool? success = await _channel.invokeMethod<bool>(
        'openAppDetails',
        {'packageName': packageName},
      );
      return success ?? false;
    } catch (e) {
      return false;
    }
  }

  static Future<bool> uninstallApp(String packageName) async {
    try {
      final bool? success = await _channel.invokeMethod<bool>(
        'uninstallApp',
        {'packageName': packageName},
      );
      return success ?? false;
    } catch (e) {
      return false;
    }
  }

  static Future<bool> checkUsageStatsPermission() async {
    try {
      final bool? success = await _channel.invokeMethod<bool>('checkUsageStatsPermission');
      return success ?? false;
    } catch (e) {
      return false;
    }
  }

  static Future<bool> requestUsageStatsPermission() async {
    try {
      final bool? success = await _channel.invokeMethod<bool>('requestUsageStatsPermission');
      return success ?? false;
    } catch (e) {
      return false;
    }
  }

  static Future<bool> changeAppIcon(String aliasName) async {
    try {
      final bool? success = await _channel.invokeMethod<bool>(
        'changeAppIcon',
        {'alias': aliasName},
      );
      return success ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Pin the imported image to the desktop as a desktop shortcut icon.
  ///
  /// Returns the **real** result reported natively (the old implementation returns true regardless of success or failure):
  /// - `added`: User confirmation, added successfully
  /// - `cancelled`: User cancels, or the launcher does not respond for a long time (timeout)
  /// - `unsupported`: The system/launcher does not support automatic addition (users need to be guided to add manually)
  /// - `error`: The image does not exist, decoding failed or native exception
  static Future<String> addHomeScreenShortcut({String? path}) async {
    try {
      final String? status = await _channel.invokeMethod<String>(
        'addHomeScreenShortcut',
        {'path': path},
      );
      return status ?? 'error';
    } catch (e) {
      return 'error';
    }
  }

  /// Pin the imported image to the desktop as a 1×1 launch widget.
  ///
  /// The widget is drawn by the launcher, can host runtime images, and is available on all
  /// launchers. It is used to cover up the scenario where "some ROM has disabled shortcut pinning".
  /// The return value has the same meaning as [addHomeScreenShortcut].
  static Future<String> requestPinIconWidget() async {
    try {
      final String? status =
          await _channel.invokeMethod<String>('requestPinIconWidget');
      return status ?? 'error';
    } catch (e) {
      return 'error';
    }
  }

  // --- New APK Backup, Share, Restore, and Batch Features ---

  /// Backup APK, returns the backup file path (success) or null (failure). Use Android native
  /// methods to execute on background threads to avoid blocking the UI thread and memory problems.
  static Future<String?> backupApp(AppInfoModel app) async {
    try {
      final backupDir = Directory('/storage/emulated/0/Z3nF113/Backups/Apps');
      if (!backupDir.existsSync()) {
        backupDir.createSync(recursive: true);
      }

      final cleanName = app.name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      final version = app.version.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');

      if (app.splitSourceDirs.isEmpty) {
        // Single APK: Copy files using native methods (10 minute timeout)
        final destPath = p.join(backupDir.path, '${cleanName}_v$version.apk');
        try {
          final result = await _channel
              .invokeMethod<bool>('copyFile', {
                'source': app.sourceDir,
                'dest': destPath,
              })
              .timeout(const Duration(minutes: 10));
          if (result == true && await File(destPath).exists()) {
            return destPath;
          }
        } catch (e) {
          debugPrint('Native copyFile failed: $e');
          // Downgrade to Dart streaming replication
          try {
            final source = File(app.sourceDir);
            final dest = File(destPath);
            await source.openRead().pipe(dest.openWrite());
            if (await dest.exists()) {
              return destPath;
            }
          } catch (e2) {
            debugPrint('Dart fallback copy failed: $e2');
          }
        }
        return null;
      } else {
        // Split APK: Create ZIP using native methods (10 minute timeout)
        final destPath = p.join(backupDir.path, '${cleanName}_v$version.apks');
        try {
          final result = await _channel
              .invokeMethod<bool>('createZip', {
                'basePath': app.sourceDir,
                'splitPaths': app.splitSourceDirs,
                'destPath': destPath,
              })
              .timeout(const Duration(minutes: 10));
          if (result == true && await File(destPath).exists()) {
            return destPath;
          }
        } catch (e) {
          debugPrint('Native createZip failed: $e');
          // Downgrade to Dart Create ZIP
          try {
            final encoder = ZipFileEncoder();
            encoder.create(destPath);
            final baseFile = File(app.sourceDir);
            if (baseFile.existsSync()) {
              encoder.addFile(baseFile, 'base.apk');
            }
            for (final splitPath in app.splitSourceDirs) {
              final splitFile = File(splitPath);
              if (splitFile.existsSync()) {
                encoder.addFile(splitFile, p.basename(splitPath));
              }
            }
            encoder.close();
            if (await File(destPath).exists()) {
              return destPath;
            }
          } catch (e2) {
            debugPrint('Dart fallback zip failed: $e2');
          }
        }
        return null;
      }
    } catch (e) {
      debugPrint('Error backing up app: $e');
      return null;
    }
  }

  /// Open the specified directory through the system file manager
  static Future<bool> openDirectory(String path) async {
    try {
      await _channel.invokeMethod('openDirectory', {'path': path});
      return true;
    } catch (e) {
      debugPrint('Error opening directory: $e');
      return false;
    }
  }

  static Future<void> batchBackupApps(
    List<AppInfoModel> apps,
    void Function(int current, int total) onProgress,
  ) async {
    int current = 0;
    final total = apps.length;
    for (final app in apps) {
      await backupApp(app);
      current++;
      onProgress(current, total);
    }
  }

  static Future<void> shareAppApk(AppInfoModel app) async {
    try {
      final List<XFile> filesToShare = [];

      final baseFile = File(app.sourceDir);
      if (baseFile.existsSync()) {
        filesToShare.add(XFile(baseFile.path, name: '${app.name}.apk'));
      }

      for (final splitPath in app.splitSourceDirs) {
        final splitFile = File(splitPath);
        if (splitFile.existsSync()) {
          filesToShare.add(XFile(splitFile.path, name: p.basename(splitPath)));
        }
      }

      if (filesToShare.isNotEmpty) {
        await SharePlus.instance.share(ShareParams(files: filesToShare, text: 'Sharing APK for ${app.name}'));
      }
    } catch (e) {
      debugPrint('Error sharing app: $e');
    }
  }

  static Future<void> batchShareAppApks(List<AppInfoModel> apps) async {
    try {
      final List<XFile> filesToShare = [];
      for (final app in apps) {
        final baseFile = File(app.sourceDir);
        if (baseFile.existsSync()) {
          filesToShare.add(XFile(baseFile.path, name: '${app.name}.apk'));
        }

        for (final splitPath in app.splitSourceDirs) {
          final splitFile = File(splitPath);
          if (splitFile.existsSync()) {
            filesToShare.add(XFile(splitFile.path, name: '${app.name}_${p.basename(splitPath)}'));
          }
        }
      }

      if (filesToShare.isNotEmpty) {
        await SharePlus.instance.share(ShareParams(files: filesToShare, text: 'Sharing APKs of selected apps'));
      }
    } catch (e) {
      debugPrint('Error batch sharing apps: $e');
    }
  }

  static Future<List<Map<String, dynamic>>> listBackups() async {
    final List<Map<String, dynamic>> backups = [];
    try {
      final backupDir = Directory('/storage/emulated/0/Z3nF113/Backups/Apps');
      if (!backupDir.existsSync()) return [];

      final List<FileSystemEntity> entities = backupDir.listSync();
      for (final entity in entities) {
        if (entity is File) {
          final name = p.basename(entity.path);
          // effectiveExtensionWithDot: Ignore the sequence-number suffix appended by IM (QQ/WeChat)
          // (`app.apk.1` → `.apk`), otherwise the backup package transmitted by QQ will not appear in the list.
          final ext = FileUtils.effectiveExtensionWithDot(entity.path);
          if (ext == '.apk' || ext == '.apks') {
            final stat = entity.statSync();

            // Try to parse app name and version from filename (e.g. WhatsApp_v2.23.apk)
            String appName = p.basenameWithoutExtension(
              FileUtils.stripImAppendedSuffix(entity.path),
            );
            String version = 'unknown';

            final vIndex = appName.lastIndexOf('_v');
            if (vIndex != -1) {
              version = appName.substring(vIndex + 2);
              appName = appName.substring(0, vIndex);
            }

            backups.add({
              'name': appName.replaceAll('_', ' '),
              'packageName': name, // Store original filename as unique package identifier
              'version': version,
              'apkSize': stat.size,
              'installTime': stat.modified,
              'path': entity.path,
              'isApks': ext == '.apks',
            });
          }
        }
      }
    } catch (e) {
      debugPrint('Error listing backups: $e');
    }
    // Sort by modification date (newest first)
    backups.sort((a, b) => (b['installTime'] as DateTime).compareTo(a['installTime'] as DateTime));
    return backups;
  }

  static Future<bool> deleteBackup(String path) async {
    try {
      final file = File(path);
      if (file.existsSync()) {
        file.deleteSync();
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('Error deleting backup: $e');
      return false;
    }
  }

  static Future<bool> installSplitApks(List<String> apkPaths) async {
    try {
      final bool? success = await _channel.invokeMethod<bool>(
        'installSplitApks',
        {'apkPaths': apkPaths},
      );
      return success ?? false;
    } catch (e) {
      debugPrint('Error installing split APKs: $e');
      return false;
    }
  }

  /// Single APK installation: Use ACTION_VIEW + FileProvider to specify the system package
  /// installer first to avoid the "Opening method" selector popping up on multiple installer
  /// devices.
  static Future<bool> installApk(String apkPath) async {
    try {
      final bool? success = await _channel.invokeMethod<bool>(
        'installApk',
        {'apkPath': apkPath},
      );
      return success ?? false;
    } catch (e) {
      debugPrint('Error installing APK: $e');
      return false;
    }
  }
}

