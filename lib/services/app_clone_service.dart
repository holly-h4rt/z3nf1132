import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'apk_clone/apk_clone_engine.dart';

/// Clone failure type: The UI layer maps this to readable error text.
enum AppCloneError {
  /// Source APK failed to read or could not be parsed (corrupt file/not APK).
  readFailed,

  /// Failed to write to disk (disk full/no permissions, etc.).
  ioFailed,
}

/// Abnormal cloning operation: carry error code and original information uniformly.
class AppCloneException implements Exception {
  final AppCloneError code;
  final String raw;
  const AppCloneException(this.code, [this.raw = '']);

  @override
  String toString() => 'AppCloneException($code, $raw)';
}

/// Clone result: original package name + generated path list of cloned installation packages.
class AppCloneOutput {
  final String originalPackage;
  final List<String> paths;
  const AppCloneOutput({required this.originalPackage, required this.paths});
}

/// Single clone task (passed to the engine across isolates; fields are all transportable basic
/// types).
class _CloneTask {
  final Uint8List source;
  final String newPackage;
  final String originalPackage;
  const _CloneTask(this.source, this.newPackage, this.originalPackage);
}

/// Compute entry: The clone engine is a pure Dart implementation (no platform channel) and can be
/// safely run in background isolate.
Uint8List _cloneInIsolate(_CloneTask task) {
  return ApkCloneEngine.cloneToBytes(
    sourceApk: task.source,
    newPackage: task.newPackage,
    originalPackage: task.originalPackage,
  );
}

/// Application cloning service: Repackage a APK into a cloned installation package with a different
/// package name (changed package name + independent signature with built-in fixed key). The cloned
/// package and the original application can be co-existing and installed, and can be run in
/// multiple applications at the same time. No direct installation - generate a new APK and drop it
/// to [cloneDirPath], and the user can install it by himself.
///
/// Each cloned package: package name = original package name + `.zcloneN` (N starts from 1), output
/// file name `<original name>_zclone<N>.apk`, the same name is directly overwritten.
class AppCloneService {
  AppCloneService._();

  /// Clone the installation package output directory (the same directory as the backup APK, the
  /// backup function will not be affected).
  static const cloneDirPath = '/storage/emulated/0/Z3nF113/Backups/Apps';

  /// Clone product file name pattern (the management page filters the list according to this, and
  /// is distinguished from ordinary backup `<name>_v<version>.apk`).
  static const cloneFileNamePattern = r'_zclone\d+\.apk$';

  /// Clone [sourceApkPath] into [copies] installation packages with different package names.
  ///
  /// [displayName] is used to name the output file (the source file name is taken by default,
  /// without extension). [onProgress] Callback once every time a job is completed (done starts from
  /// 1).
  static Future<AppCloneOutput> cloneApk({
    required String sourceApkPath,
    required int copies,
    String? displayName,
    void Function(int done, int total)? onProgress,
  }) async {
    final source = File(sourceApkPath);
    final Uint8List bytes;
    try {
      bytes = await source.readAsBytes();
    } catch (_) {
      throw const AppCloneException(
        AppCloneError.readFailed,
        'cannot read source apk',
      );
    }
    final origPkg = ApkCloneEngine.parsePackageName(bytes);
    if (origPkg == null || origPkg.isEmpty) {
      throw const AppCloneException(
        AppCloneError.readFailed,
        'cannot parse package name',
      );
    }

    final dir = Directory(cloneDirPath);
    try {
      if (!dir.existsSync()) dir.createSync(recursive: true);
    } catch (e) {
      throw AppCloneException(AppCloneError.ioFailed, e.toString());
    }
    final baseName = (displayName ?? p.basenameWithoutExtension(sourceApkPath))
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');

    final outputs = <String>[];
    for (var i = 1; i <= copies; i++) {
      // Cloning is CPU intensive (AXML/ARSC rewrite + ZIP rearrangement + v2 signature), throwing background isolate.
      final cloned = await compute(
        _cloneInIsolate,
        _CloneTask(bytes, '$origPkg.zclone$i', origPkg),
      );
      final destPath = p.join(dir.path, '${baseName}_zclone$i.apk');
      try {
        await File(destPath).writeAsBytes(cloned, flush: true);
      } catch (e) {
        throw AppCloneException(AppCloneError.ioFailed, e.toString());
      }
      outputs.add(destPath);
      onProgress?.call(i, copies);
    }
    return AppCloneOutput(originalPackage: origPkg, paths: outputs);
  }

  /// Hit hardening/packing features: Cloning only rewrites the manifest + arsc, and cannot
  /// overwrite the hard-coded package name/provider authority in the protected code. After cloning,
  /// it can coexist and be installed, but it is likely to crash during runtime. Returns hit labels;
  /// an empty list means no reinforcement was recognized. If the read fails, an empty list is
  /// returned (no blocking).
  static Future<List<String>> detectHardening(String sourceApkPath) async {
    try {
      final bytes = await File(sourceApkPath).readAsBytes();
      return ApkCloneEngine.detectHardening(bytes);
    } catch (_) {
      return const [];
    }
  }

  /// List the generated clone installation packages (the file names match the clone product
  /// pattern), in descending order of modification time.
  static Future<List<File>> listCloneFiles() async {
    final dir = Directory(cloneDirPath);
    if (!dir.existsSync()) return const [];
    final re = RegExp(cloneFileNamePattern);
    final files = <File>[];
    await for (final e in dir.list()) {
      if (e is! File) continue;
      if (!re.hasMatch(p.basename(e.path))) continue;
      files.add(e);
    }
    files.sort((a, b) {
      try {
        return b.lastModifiedSync().compareTo(a.lastModifiedSync());
      } catch (_) {
        return b.path.compareTo(a.path);
      }
    });
    return files;
  }
}
