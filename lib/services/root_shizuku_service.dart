import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/file_item_model.dart';
import 'package:path/path.dart' as p;
import 'restricted_dir_parser.dart';
import 'webdav_debug_log.dart';

class RootShizukuStatus {
  final bool isRootAvailable;
  final bool isShizukuAvailable;
  final bool shizukuPermissionGranted;

  RootShizukuStatus({
    required this.isRootAvailable,
    required this.isShizukuAvailable,
    required this.shizukuPermissionGranted,
  });

  factory RootShizukuStatus.fromMap(Map<dynamic, dynamic> map) {
    return RootShizukuStatus(
      isRootAvailable: map['isRootAvailable'] == true,
      isShizukuAvailable: map['isShizukuAvailable'] == true,
      shizukuPermissionGranted: map['shizukuPermissionGranted'] == true,
    );
  }
}

class RootShizukuService {
  static const MethodChannel _channel = MethodChannel('com.n1g31.z3nf113/root_shizuku');

  static Future<RootShizukuStatus> checkStatus() async {
    if (!Platform.isAndroid) {
      return RootShizukuStatus(isRootAvailable: false, isShizukuAvailable: false, shizukuPermissionGranted: false);
    }
    try {
      final res = await _channel.invokeMethod('checkStatus');
      if (res is Map) {
        return RootShizukuStatus.fromMap(res);
      }
    } catch (_) {}
    return RootShizukuStatus(isRootAvailable: false, isShizukuAvailable: false, shizukuPermissionGranted: false);
  }

  static Future<Map<String, int>?> getStorageSpace({String? path}) async {
    if (!Platform.isAndroid) return null;
    try {
      final res = await _channel.invokeMethod('getStorageSpace', {'path': path});
      if (res is Map) {
        return {
          'totalBytes': res['totalBytes'] as int? ?? 0,
          'availableBytes': res['availableBytes'] as int? ?? 0,
          'usedBytes': res['usedBytes'] as int? ?? 0,
        };
      }
    } catch (_) {}
    return null;
  }

  static Future<bool> requestShizukuPermission() async {
    if (!Platform.isAndroid) return false;
    try {
      final res = await _channel.invokeMethod('requestShizukuPermission');
      return res == true;
    } catch (_) {
      return false;
    }
  }

  static String _normalize(String path) {
    String normalized = path.replaceAll(RegExp(r'/+'), '/');
    if (normalized.isEmpty) normalized = '/';
    if (normalized.startsWith('/sdcard')) {
      normalized = normalized.replaceFirst('/sdcard', '/storage/emulated/0');
    } else if (normalized.startsWith('/mnt/sdcard')) {
      normalized = normalized.replaceFirst('/mnt/sdcard', '/storage/emulated/0');
    }
    return normalized;
  }

  /// On Android 11+ (including vivo/OPPO and other customized ROM),
  /// `/storage/emulated/0/Android/{data,obb}` is mounted through FUSE. Even if Shizuku (shell user
  /// uid 2000) executes ls/glob through this path, it will be intercepted by the FUSE layer and
  /// return empty (shown as directly entering Android/data to display an empty directory or
  /// restricted prompt page, but favorites can be displayed normally when entering a deep sub-path
  /// and then returning to the upper layer - because FUSE only intercepts the list of /Android/data
  /// itself, not specific known sub-paths). ES filers and others bypass the FUSE restriction via
  /// the underlying ext4 path `/data/media/0/Android/{data,obb}`. Here, the actual primary volume
  /// path is obtained through StorageManager reflection API and mapped to the corresponding FUSE
  /// path to ensure that the command is executed on the correct path.
  static String _toFuseBypassPath(String path) => toFuseBypassPath(path);

  /// Convert the underlying path `/data/media/0/Android/...` output by stat `%n` back to the
  /// user-visible `/storage/emulated/0/Android/...` path to ensure that all subsequent operations
  /// (open/copy/delete, etc.) are based on the `/storage/emulated/0/` path, consistent with the
  /// ordinary (unrestricted) path system, and avoid path splitting.
  static String _fromFuseBypassPath(String path) => fromFuseBypassPath(path);

  /// The shell started by `su` under root, its PATH is not guaranteed to contain `/system/bin`
  /// (some ROM are only simplified PATH, or even empty), which will cause **non-built-in** commands
  /// such as `find`/`stat`/`rm`/`mv`/`du` to directly "not found" and return empty - in the past,
  /// "root mode was opened" Android/data Show Empty Directory" falls into this category **Silent
  /// Failure**: The command did not run successfully, the output is empty, and the interface only
  /// displays "empty". Here, the root command is uniformly pre-completed PATH, forming a double
  /// insurance with the existing absolute path writing method in the command. The Shizuku branch
  /// inherits the adbd environment (PATH normal) without any changes.
  static const String _rootPathPrefix =
      'export PATH=/system/bin:/system/xbin:/system/sbin:/sbin:/vendor/bin:\$PATH; ';

  /// Execute the shell command and return stdout.
  ///
  /// [fallbackSu] is only meaningful in root mode: when true, the native side will try multiple su
  /// call forms in sequence (`su -c` → `su -M -c` → `su 0 sh -c`) until one of them actually
  /// produces output. **Only enable commands such as "List Directory" whose "output is empty" and
  /// cannot distinguish between "Directory Vacuum" and "Path Unreachable"**; `rm`/`mv`/`mkdir` has
  /// no output when successful, and I ran su several times in vain after a meeting.
  static Future<String?> runCommand(
    String command, {
    required bool useRoot,
    bool fallbackSu = false,
  }) async {
    if (!Platform.isAndroid) return null;
    final effective = useRoot ? '$_rootPathPrefix$command' : command;
    try {
      final res = await _channel.invokeMethod('runCommand', {
        'command': effective,
        'useRoot': useRoot,
        'fallbackSu': fallbackSu,
      });
      final output = res?.toString() ?? '';
      debugPrint('[Z3nF113] runCommand (${useRoot ? "root" : "shizuku"}): "$effective" => "${output.substring(0, output.length.clamp(0, 200))}${output.length > 200 ? "..." : ""}"');
      return output;
    } catch (e) {
      debugPrint('[Z3nF113] runCommand exception: $e');
      _logDiag('runCommand failed useRoot=$useRoot fallbackSu=$fallbackSu cmd="$effective" err=$e');
      throw Exception('Execution failed: $e');
    }
  }

  /// Unified diagnostic log: debugPrint + drop to /storage/emulated/0/Z3nF113/webdav_debug.log.
  /// When troubleshooting read and write problems in restricted directories (Android/{data,obb}),
  /// set WebdavDebugLog.enabled to true, and you can use any file manager to remove the log;
  /// comment out the right value to restore silence.
  static void _logDiag(String msg) {
    debugPrint('[Z3nF113] $msg');
    WebdavDebugLog.log('[root_shizuku] $msg');
  }

  /// Universal executor for "write" operations (mkdir/touch/cp) in restricted directories.
  ///
  /// **Why can't you use one `| |` command to string two paths** (listFiles/du has stepped into
  /// similar pits): Some ROM shells fail to create on the FUSE path but return exit 0, `||`'s
  /// fallback branch is never triggered; and the stderr of the fail-first branch is swallowed by
  /// `2>/dev/null`, and the reason for the failure is invisible. This is one of the direct reasons
  /// for the past few rounds of "no response when clicking on new file/folder".
  ///
  /// Change to the Dart layer and try one by one and **use shell stat to review the real results
  /// each time**: ① FUSE Direct path `/storage/emulated/0/...` (MT/ES The feasible path of the
  /// manager Shizuku solution); ② Bottom layer `/data/media/0/...` (Xiaomi/Huawei, etc. ROM only
  /// allow this one). When all attempts fail to produce a target, an exception with stderr is
  /// thrown - **Never return silently**, otherwise the upper layer will misjudge success and the
  /// interface will not report an error but nothing will actually be created.
  static Future<void> _writeWithFallback(
    String fuseTarget,
    String rawTarget,
    bool useRoot,
    String Function(String target) cmdOf,
  ) async {
    String lastOutput = '';
    final candidates = <String>[fuseTarget, if (rawTarget != fuseTarget) rawTarget];
    for (final target in candidates) {
      final cmd = cmdOf(target);
      try {
        lastOutput = (await runCommand(cmd, useRoot: useRoot)) ?? '';
      } catch (e) {
        lastOutput = 'EXCEPTION: $e';
      }
      // The verification is always against fuseTarget (user visible path) - _exists has internal dual path stat.
      final verified = await _exists(fuseTarget, useRoot: useRoot);
      _logDiag(
        'write try ${target == fuseTarget ? "FUSE" : "RAW"} useRoot=$useRoot: '
        '"$cmd" verified=$verified out=${lastOutput.trim()}',
      );
      if (verified) return;
    }
    throw Exception('Write failed: $fuseTarget | ${lastOutput.trim()}');
  }

  /// Access raw paths via standard Dart IO (bypassing the FUSE layer). Applicable to scenarios
  /// where ROM enables FUSE restrictions on `/storage/emulated/0/Android/data` but does not
  /// restrict `/data/media/0/Android/data` (such as some unreinforced ROM). If the original path is
  /// still blocked by FUSE or restricted by SELinux, null is returned.
  static Future<List<FileItemModel>?> listViaRawPath(String path,
      {bool showHiddenFiles = false}) async {
    if (!Platform.isAndroid) return null;
    final rawPath = _toFuseBypassPath(path);
    debugPrint('[Z3nF113] listViaRawPath: rawPath=$rawPath');
    try {
      final dir = Directory(rawPath);
      final exists = await dir.exists();
      debugPrint('[Z3nF113] listViaRawPath: exists=$exists');
      if (!exists) return null;
      final entities = await dir.list().toList();
      debugPrint('[Z3nF113] listViaRawPath: got ${entities.length} entities');
      final items = <FileItemModel>[];
      for (final entity in entities) {
        final name = p.basename(entity.path);
        if (!showHiddenFiles && name.startsWith('.') && name != '.' && name != '..') continue;
        final isDir = await FileSystemEntity.type(entity.path) == FileSystemEntityType.directory;
        final stat = await entity.stat();
        items.add(FileItemModel.fromCustom(
          path: _fromFuseBypassPath(entity.path),
          isDirectory: isDir,
          size: stat.size,
          modified: stat.modified,
        ));
      }
      return items;
    } catch (e) {
      debugPrint('[Z3nF113] listViaRawPath failed for $rawPath: $e');
      return null;
    }
  }

  /// The format string of stat on the shell side: type|number of bytes|modification time
  /// (seconds)|path.
  static const String _statFormat = '%F|%s|%Y|%n';

  static Future<List<FileItemModel>> listFiles(String path, {required bool useRoot, bool showHiddenFiles = false}) async {
    String normalizedPath = _normalize(path);

    final cleanPath = (normalizedPath == '/' || !normalizedPath.endsWith('/'))
        ? normalizedPath
        : normalizedPath.substring(0, normalizedPath.length - 1);

    // The root directory is represented by an "empty prefix" (in the old implementation, `for f in "$p"/*` was spelled out as `/*`).
    // ⚠️ The empty prefix is only meaningful in the candidate set of this function: when actually spelling the find/ls command,
    // _listViaShell → shellListDirArg is restored to `/`, otherwise the command will report an error with empty parameters.
    // Let the system root directory always be empty (the reason why root/Shizuku opened the "system root directory" blank after authorization in the past).
    final searchPrefix = cleanPath == '/' ? '' : cleanPath;
    // FUSE Bypass (see _toFuseBypassPath annotation). The ES file manager does the same thing:
    // Execute glob/stat with the underlying ext4 path for Android/data.
    final bypassPrefix = _toFuseBypassPath(searchPrefix);

    // Dual path attempt: Xiaomi/Huawei, etc. ROM’s FUSE layer intercepts shell access to /storage direct
    // Path, release the bottom layer /data/media/0; the SELinux customized by vivo and other ROM is exactly the opposite——
    // Block shell access to /data/media/0 and allow direct paths to FUSE. First the bottom layer and then FUSE,
    // Use any path that lists the content.
    //
    // ⚠️ Each path has its own try/catch: when a single path throws an exception, the entire column directory will no longer be interrupted.
    // Otherwise, the other path has no chance to be tried, and the caller can only get an empty result (this was the case in the past).
    final candidates = <String>[
      bypassPrefix,
      if (bypassPrefix != searchPrefix) searchPrefix,
    ];
    for (final dir in candidates) {
      try {
        final items = await _listViaShell(dir, useRoot: useRoot, showHiddenFiles: showHiddenFiles);
        if (items.isNotEmpty) return items;
      } catch (e) {
        debugPrint('[Z3nF113] listFiles path failed ($dir): $e');
        _logDiag('listFiles path failed dir=$dir useRoot=$useRoot: $e');
      }
    }
    return [];
  }

  /// Convert the parsed pure data items into FileItemModel.
  static List<FileItemModel> _toModels(List<RestrictedDirEntry> entries) => entries
      .map((e) => FileItemModel.fromCustom(
            path: e.path,
            isDirectory: e.isDirectory,
            size: e.size,
            modified: e.modified,
          ))
      .toList();

  /// Summary of output for diagnostic purposes (single line, limited length).
  static String _snippet(String text) {
    final t = text.trim().replaceAll('\n', ' \\n ');
    return t.length <= 160 ? t : '${t.substring(0, 160)}...';
  }

  /// Shell implementation for listing directories.
  ///
  /// **Shizuku branch maintains historical behavior unchanged** (adbd environment PATH is normal,
  /// find/stat is directly available; the user side has verified that the link is working normally
  /// and no changes are made).
  ///
  /// **Root branch changed to multi-strategy rollback**. root's `su -c` and Shizuku's `sh -c` environments
  /// Different (PATH, mount namespace, su syntax ROM are different for each manufacturer), any one is not satisfied, the old implementation
  /// All errors will be swallowed by `2>/dev/null` and **silently return empty** - the interface only displays "The directory is empty".
  /// It is neither possible to tell whether the permissions, path is unreachable, or the command is not found, nor can it self-heal. Now:
  /// ① Use the bare command name (PATH has been completed in [runCommand], which is better than hard-coding `/system/bin/find`
  /// Wider coverage: some find in ROM /system/xbin);
  /// ② `2>/dev/null` is no longer used, stderr is retrieved together, and the parser strictly filters non-data lines——
  /// The failure reason is entered into the diagnostic log and is no longer silent;
  /// ③ Open `fallbackSu` and let the native side try su in another mode;
  /// ④ Find `-exec +` does not work → `find | while read + stat` → `ls -la`, downgrade step by step.
  static Future<List<FileItemModel>> _listViaShell(String cmdPrefix, {required bool useRoot, required bool showHiddenFiles}) async {
    // ⚠️ The system root directory (`/`) is passed down in listFiles with the **empty prefix** (historical writing `for f in /*`
    // need it), but find/ls must get the real directory parameter starting with `/` (or non-empty)——
    // `find "" -maxdepth 1` / `ls -la ""` will report an error directly, causing the root directory to be always empty.
    // (See the note for restricted_dir_parser.shellListDirArg). Unified restoration here.
    final dir = shellListDirArg(cmdPrefix);

    if (!useRoot) {
      // ── Shizuku: Completely consistent with historical implementation, no changes ──
      final cmd = 'find "$dir" -maxdepth 1 -mindepth 1 '
          '-exec stat -L -c "$_statFormat" {} + 2>/dev/null';
      debugPrint('[Z3nF113] Shell command (shizuku): $cmd');
      final output = await runCommand(cmd, useRoot: false);
      debugPrint('[Z3nF113] listFiles: got ${output?.length ?? 0} chars, ${output?.split('\n').length ?? 0} lines');
      return _toModels(parseStatPipeLines(output ?? '', showHiddenFiles: showHiddenFiles));
    }

    // ── root: multiple strategies ──
    // Description: `-exec stat... {} +` Hands over the entire directory to the same stat process in batches (the number of processes varies from O(n)
    // down to single digits), is the first choice; `| while read` version has more forks and a loop shell, only in find
    // ROM does not support `-exec +`; `ls -la` is only used when find is completely unavailable.
    final strategies = <(String, String Function(String))>[
      (
        'find+stat',
        (dir) => 'find "$dir" -maxdepth 1 -mindepth 1 '
            '-exec stat -L -c "$_statFormat" {} + 2>&1',
      ),
      (
        'find-pipe-stat',
        (dir) => 'find "$dir" -maxdepth 1 -mindepth 1 2>&1 '
            '| while IFS= read -r f; do stat -L -c "$_statFormat" "\$f" 2>&1; done',
      ),
      (
        'ls-la',
        (dir) => 'ls -la "$dir" 2>&1',
      ),
    ];

    final notes = <String>[];
    for (final (name, build) in strategies) {
      final cmd = build(dir);
      try {
        final output = await runCommand(cmd, useRoot: true, fallbackSu: true);
        final text = output ?? '';
        final entries = name == 'ls-la'
            ? parseLsLongOutput(text, dir: dir, showHiddenFiles: showHiddenFiles)
            : parseStatPipeLines(text, showHiddenFiles: showHiddenFiles);
        if (entries.isNotEmpty) {
          debugPrint('[Z3nF113] listFiles(root) ok via $name: ${entries.length} items');
          if (name != 'find+stat') {
            _logDiag('listFiles(root) succeeds when downgrading to policy $name: dir=$dir, ${entries.length} items');
          }
          return _toModels(entries);
        }
        notes.add('$name=>${_snippet(text)}');
      } catch (e) {
        notes.add('$name=>EXCEPTION: $e');
      }
    }

    // None of the strategies got entries: record the raw output of each step in the diagnostic log (to avoid recurrence
    // "It's just empty, no reason can be found"). Only fires on restricted directories and if the result is empty.
    _logDiag('listFiles(root) All policies are empty: dir=$dir; ${notes.join(" || ")}');
    return [];
  }

  static Future<void> deleteItem(String path, {required bool useRoot}) async {
    final fuse = _normalize(path);
    final raw = _toFuseBypassPath(fuse);
    // FUSE Direct path first, underlying path fallback: other applications on the underlying ext4
    // The owner of the Android/{data,obb} file/directory is the corresponding app uid (0660/0771),
    // The shell (Shizuku uid 2000) has no permissions and can only operate through the FUSE direct subpath;
    // Both root paths are available.
    final cmd = raw != fuse
        ? 'rm -rf "$fuse" 2>/dev/null || rm -rf "$raw"'
        : 'rm -rf "$fuse"';
    await runCommand(cmd, useRoot: useRoot);
    // Result verification: the source should not exist after deletion. If silent failure occurs in scenes such as cut, it will result in
    // "Move becomes a copy" - the caller must be aware of the failure.
    if (await _exists(path, useRoot: useRoot)) {
      throw Exception('Delete failed (source still exists): $path');
    }
  }

  /// stat single path (restricted path uses the bottom layer to bypass + FUSE fallback). Return
  /// null if it does not exist. The copy/upload link is used to replace Dart IO's
  /// typeSync/lengthSync - Android 11+ FUSE layer makes the app process invisible to the
  /// Android/{data,obb} files of other applications and can only be accessed via the shell/root
  /// /data/media/0 underlying path. Double test the bottom path and FUSE direct path:
  /// Xiaomi/Huawei, etc. ROM bottom layer is allowed, FUSE blocks the shell; vivo, etc. ROM is just
  /// the opposite (blocks the bottom layer, and FUSE is allowed direct).
  static Future<FileItemModel?> statItem(String path, {required bool useRoot}) async {
    final fuse = _normalize(path);
    final raw = _toFuseBypassPath(fuse);
    final String cmd;
    if (raw != fuse) {
      cmd = 'stat -L -c "%F|%s|%Y|%n" "$raw" 2>/dev/null || stat -L -c "%F|%s|%Y|%n" "$fuse" 2>/dev/null || stat -c "%F|%s|%Y|%n" "$fuse" 2>/dev/null';
    } else {
      cmd = 'stat -L -c "%F|%s|%Y|%n" "$fuse" 2>/dev/null || stat -c "%F|%s|%Y|%n" "$fuse" 2>/dev/null';
    }
    final output = await runCommand(cmd, useRoot: useRoot);
    final line = output?.trim();
    if (line == null || line.isEmpty) return null;
    final parts = line.split('|');
    if (parts.length < 4) return null;
    final isDir = parts[0].toLowerCase().contains('directory');
    return FileItemModel.fromCustom(
      path: _fromFuseBypassPath(parts.sublist(3).join('|')),
      isDirectory: isDir,
      size: int.tryParse(parts[1]) ?? 0,
      modified: DateTime.fromMillisecondsSinceEpoch((int.tryParse(parts[2]) ?? 0) * 1000),
    );
  }

  static Future<void> renameItem(String oldPath, String newName, {required bool useRoot}) async {
    final fuseOld = _normalize(oldPath);
    final rawOld = _toFuseBypassPath(fuseOld);
    final fuseNew = _normalize(p.join(p.dirname(oldPath), newName));
    final rawNew = _toFuseBypassPath(fuseNew);

    // Rename with different case only (a.jpg → a.JPG): FUSE is not case sensitive, direct mv will be treated as
    // Renames with the same name are silently ignored (success is returned but the case of the directory entry remains unchanged), and the _exists check below is the same.
    // It is case-insensitive and cannot be found. Change to the two-step mv of "temporary name → target name" to force placement.
    final isCaseOnly = fuseNew != fuseOld &&
        fuseNew.toLowerCase() == fuseOld.toLowerCase();
    if (isCaseOnly) {
      final dir = p.dirname(fuseOld);
      final fuseTmp =
          p.join(dir, '.z3nf113_case_${DateTime.now().millisecondsSinceEpoch}.tmp');
      final rawTmp = _toFuseBypassPath(fuseTmp);
      // The first step: original → temporary (same FUSE priority, bottom layer fallback)
      if (rawOld != fuseOld || rawTmp != fuseTmp) {
        await runCommand('mv "$fuseOld" "$fuseTmp" 2>/dev/null || mv "$rawOld" "$rawTmp"', useRoot: useRoot);
      } else {
        await runCommand('mv "$fuseOld" "$fuseTmp"', useRoot: useRoot);
      }
      if (!await _exists(fuseTmp, useRoot: useRoot)) {
        throw Exception('Rename failed (step1): $oldPath');
      }
      // Step 2: Temporary → target; if failed, roll back to the original name, leaving no.tmp residue
      try {
        if (rawNew != fuseNew || rawTmp != fuseTmp) {
          await runCommand('mv "$fuseTmp" "$fuseNew" 2>/dev/null || mv "$rawTmp" "$rawNew"', useRoot: useRoot);
        } else {
          await runCommand('mv "$fuseTmp" "$fuseNew"', useRoot: useRoot);
        }
      } catch (e) {
        try {
          await runCommand('mv "$fuseTmp" "$fuseOld" 2>/dev/null || true', useRoot: useRoot);
        } catch (_) {}
        rethrow;
      }
      // Exact case verification: _exists is not case-sensitive, ls + grep -Fx must match the target name verbatim
      final lsOut = await runCommand(
            'ls -1 "$dir" | grep -Fx -- "$newName"',
            useRoot: useRoot,
          ) ??
          '';
      if (lsOut.trim() != newName) {
        throw Exception('Rename failed (case not applied): $oldPath -> $newName');
      }
      return;
    }

    // "FUSE direct path first, underlying path fallback" consistent with moveItem/deleteItem/copyItem
    // Double jump: the owner of the Android/{data,obb} file of other applications on the underlying /data/media/0 is the corresponding one
    // app uid, shell (Shizuku uid 2000) has no permission; FUSE direct path is writable by shell
    // (Other file managers can rename files in Android/data normally through the FUSE path).
    final String cmd;
    if (rawOld != fuseOld || rawNew != fuseNew) {
      cmd = 'mv "$fuseOld" "$fuseNew" 2>/dev/null || mv "$rawOld" "$rawNew"';
    } else {
      cmd = 'mv "$fuseOld" "$fuseNew"';
    }
    await runCommand(cmd, useRoot: useRoot);
    // Result verification: the new path should exist after renaming, otherwise it will be thrown (to avoid silent invalidation).
    if (!await _exists(fuseNew, useRoot: useRoot)) {
      throw Exception('Rename failed: $oldPath -> $newName');
    }
  }

  static Future<void> createFolder(String parentPath, String name, {required bool useRoot}) async {
    final fuseParent = _normalize(parentPath);
    final rawParent = _toFuseBypassPath(fuseParent);
    final fuseTarget = p.join(fuseParent, name);
    final rawTarget = p.join(rawParent, name);
    _logDiag('createFolder parent=$parentPath fuse=$fuseTarget raw=$rawTarget');

    if (isAndroidDataObbRoot(parentPath)) {
      throw Exception(
        'Creating items directly in the Android/data or Android/obb root is not allowed. Open a specific app folder and try again',
      );
    }

    // ⚠️ The old implementation only uses mkdir for the underlying /data/media/0 path - and other applications Android/{data,obb}
    // The owner is the corresponding app uid (0771), shell (uid 2000). The reality without write permission is exactly the opposite, and it will inevitably fail.
    // There is no result verification, and the symptom is "No response after clicking New". Changed to FUSE direct priority + bottom layer fallback + review.
    //
    // Sequence: shell first then SAF. The MT manager is also "shell (Shizuku) direct writing + stat review",
    // If successful, the user will be completely indifferent; SAF needs to be authorized one by one according to the package name directory, and it can be avoided by putting it in the bottom of the pocket.
    // Play the system selector every time you enter an application directory. _writeWithFallback used shell stat
    // Reviewing the results, false shell failures will be captured and fall to SAF. There is no such thing as "seemingly successful but actually not built".
    try {
      await _writeWithFallback(
        fuseTarget,
        rawTarget,
        useRoot,
        (target) => 'mkdir -p "$target" 2>&1',
      );
      return;
    } catch (e) {
      _logDiag('createFolder shell failed: $e');
    }
    // Both shell paths cannot be written: the pure Shizuku restricted directory falls back to SAF (the directory tree needs to be authorized).
    if (!useRoot && _isRestrictedAndroidPath(parentPath)) {
      final ok = await SafAndroidDataService.createFolderViaSaf(
        parentPath,
        name,
        isObb: _isObbSubPath(parentPath),
      );
      if (ok) {
        _logDiag('createFolder via SAF ok: $fuseTarget');
        return;
      }
      _logDiag('createFolder via SAF failed too: $fuseTarget');
    }
    throw Exception(
      'Failed to create folder: neither shell (FUSE/low-level) nor SAF is writable: $fuseTarget',
    );
  }

  static Future<void> createFile(String parentPath, String name, {required bool useRoot}) async {
    final fuseParent = _normalize(parentPath);
    final rawParent = _toFuseBypassPath(fuseParent);
    final fuseTarget = p.join(fuseParent, name);
    final rawTarget = p.join(rawParent, name);
    _logDiag('createFile parent=$parentPath fuse=$fuseTarget raw=$rawTarget');

    if (isAndroidDataObbRoot(parentPath)) {
      throw Exception(
        'Creating items directly in the Android/data or Android/obb root is not allowed. Open a specific app folder and try again',
      );
    }

    // Same as createFolder: shell(FUSE priority + bottom layer fallback + stat review) → SAF Don’t worry.
    try {
      await _writeWithFallback(
        fuseTarget,
        rawTarget,
        useRoot,
        (target) => 'mkdir -p "${p.dirname(target)}" 2>/dev/null; touch "$target" 2>&1',
      );
      return;
    } catch (e) {
      _logDiag('createFile shell failed: $e');
    }
    if (!useRoot && _isRestrictedAndroidPath(parentPath)) {
      final ok = await SafAndroidDataService.createFileViaSaf(
        parentPath,
        name,
        isObb: _isObbSubPath(parentPath),
      );
      if (ok) {
        _logDiag('createFile via SAF ok: $fuseTarget');
        return;
      }
      _logDiag('createFile via SAF failed too: $fuseTarget');
    }
    throw Exception(
      'Failed to create file: neither shell (FUSE/low-level) nor SAF is writable: $fuseTarget',
    );
  }

  /// Android/{data,obb} **root layer**. Android 11+ even SAF prohibits granting these two layers
  /// (can only grant permission to the specific package name directory within it), so any attempt
  /// to directly create/write in these two layers is doomed to fail. In the past, it would be
  /// silent and unresponsive, but now an error is explicitly thrown, and the UI prompts the user
  /// "Please enter the specific application directory before operating."
  static bool isAndroidDataObbRoot(String path) {
    final n = path.replaceAll(RegExp(r'/+'), '/').replaceAll(RegExp(r'/+$'), '');
    return n == '/storage/emulated/0/Android/data' ||
        n == '/storage/emulated/0/Android/obb';
  }

  /// Whether it is located under Android/obb (including the obb root itself, the old
  /// contains('/Android/obb/') judgment will miss the obb root directory, causing the obb root to
  /// misuse the SAF tree of data).
  static bool _isObbSubPath(String path) {
    final n = path.replaceAll(RegExp(r'/+'), '/');
    return n.contains('/Android/obb/') || n.endsWith('/Android/obb');
  }

  /// Whether it is a FUSE restricted area (Android/data, Android/obb files of other applications).
  /// Mirror file_manager_provider._isRestrictedAndroidPath: its own package name directory is
  /// readable and writable and is not listed here.
  static bool _isRestrictedAndroidPath(String path) {
    const prefix = '/storage/emulated/0/Android/';
    if (!path.startsWith(prefix)) return false;
    final sub = path.substring(prefix.length).replaceAll(RegExp(r'/+'), '');
    if (sub != 'data' && !sub.startsWith('data/') && sub != 'obb' && !sub.startsWith('obb/')) {
      return false;
    }
    // ⚠️ Must be consistent with applicationId (currently com.n1g31.z3nf113).
    return !sub.startsWith('data/com.n1g31.z3nf113') && !sub.startsWith('obb/com.n1g31.z3nf113');
  }

  /// Copy files/directories.
  ///
  /// **Pure Shizuku (no root) restricted source (Android/{data,obb} of other applications)**: The
  /// shell cannot physically read the file content - FUSE only opens metadata (cp writes 0 bytes
  /// and exit code 0), the underlying /data/media/0 owner 0660 (app uid) shell also has no read
  /// permission; and `stat` sources on some ROM will return null, causing the entire "size
  /// consistency check" to be skipped, leaving a 0-byte file silently. Therefore, in such
  /// scenarios, you can directly use SAF (ContentResolver) to read the real bytes, skipping the
  /// shell attempt that is doomed to fail; only when SAF is unavailable (unauthorized/exception),
  /// you can fall back to the shell for final assurance.
  ///
  /// **root / normal path**: Maintain the original "bottom/data/media/0 priority, FUSE direct
  /// fallback" double hop. After copying, verify that the target exists and the (file) size is
  /// consistent. If it is inconsistent, it will automatically retry. If it still fails, an
  /// exception will be thrown.
  static Future<void> copyItem(String srcPath, String destPath, {required bool useRoot}) async {
    final fuseSrc = _normalize(srcPath);
    final rawSrc = _toFuseBypassPath(fuseSrc);
    final fuseDest = _normalize(destPath);
    final rawDest = _toFuseBypassPath(fuseDest);
    final isObb = rawSrc.contains('/obb/');
    final restrictedShizuku = !useRoot && _isRestrictedAndroidPath(srcPath);

    // Pure Shizuku restricted source: the shell cannot read the content and directly SAF reads the real bytes.
    if (restrictedShizuku) {
      if (await SafAndroidDataService.copyFileViaSaf(srcPath, destPath, isObb: isObb)) return;
      // SAF fails (unauthorized/unsupported) and tries shell as a last resort (usually still 0 bytes or fails).
    }

    final String cmd;
    if (rawSrc != fuseSrc || rawDest != fuseDest) {
      // The bottom layer /data/media/0 takes priority (root / most ROM bottom layers can read the real content), FUSE goes straight to the bottom.
      cmd = 'cp -r "$rawSrc" "$rawDest" 2>/dev/null || cp -r "$fuseSrc" "$fuseDest"';
    } else {
      cmd = 'cp -r "$fuseSrc" "$fuseDest"';
    }
    await runCommand(cmd, useRoot: useRoot);
    if (!await _exists(destPath, useRoot: useRoot)) {
      // Shell fails completely: Pure Shizuku restricted scene reads real content and writes out via SAF (authorized directory tree).
      if (await SafAndroidDataService.copyFileViaSaf(srcPath, destPath, isObb: isObb)) return;
      throw Exception('Copy failed: $srcPath -> $destPath');
    }
    // Size consistency check (only files, directory metadata is meaningless)
    final srcStat = await statItem(srcPath, useRoot: useRoot);
    if (srcStat != null && !srcStat.isDirectory) {
      final destStat = await statItem(destPath, useRoot: useRoot);
      if (destStat == null || destStat.size != srcStat.size) {
        debugPrint('[Z3nF113] copyItem size mismatch $srcPath (${srcStat.size}) -> $destPath (${destStat?.size})');
        if (rawSrc != fuseSrc || rawDest != fuseDest) {
          // Delete the incomplete target and try again using the FUSE direct path (when the bottom layer is unreadable)
          await runCommand('rm -rf "$fuseDest" 2>/dev/null || rm -rf "$rawDest"', useRoot: useRoot);
          await runCommand('cp -r "$fuseSrc" "$fuseDest"', useRoot: useRoot);
          final retryStat = await statItem(destPath, useRoot: useRoot);
          if (retryStat != null && retryStat.size == srcStat.size) return;
        }
        // Neither shell path can read the content (pure Shizuku): read the real content and write it out via SAF.
        if (await SafAndroidDataService.copyFileViaSaf(srcPath, destPath, isObb: isObb)) return;
        throw Exception('Copy size mismatch: $srcPath -> $destPath');
      }
    }
  }

  /// Shell stat checks whether the path exists (restricted path bottom layer/FUSE double test, used
  /// for copying and other result verification).
  static Future<bool> _exists(String path, {required bool useRoot}) async {
    final fuse = _normalize(path);
    final raw = _toFuseBypassPath(fuse);
    final cmd = raw != fuse
        ? 'stat -c "%n" "$raw" 2>/dev/null || stat -c "%n" "$fuse" 2>/dev/null'
        : 'stat -c "%n" "$fuse" 2>/dev/null';
    try {
      final out = await runCommand(cmd, useRoot: useRoot);
      return out != null && out.trim().isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  static Future<void> moveItem(String srcPath, String destPath, {required bool useRoot}) async {
    final fuseSrc = _normalize(srcPath);
    final rawSrc = _toFuseBypassPath(fuseSrc);
    final fuseDest = _normalize(destPath);
    final rawDest = _toFuseBypassPath(fuseDest);
    // Double-hop strategy consistent with copyItem (see its comments).
    final String cmd;
    if (rawSrc != fuseSrc || rawDest != fuseDest) {
      cmd = 'mv "$fuseSrc" "$fuseDest" 2>/dev/null || mv "$rawSrc" "$rawDest"';
    } else {
      cmd = 'mv "$fuseSrc" "$fuseDest"';
    }
    await runCommand(cmd, useRoot: useRoot);
    // Result verification: when the mv atom succeeds, the source disappears and the target exists; cross-file system (EXDEV) or
    // The source still exists when permission fails → throws an exception, and the caller decides to fall back to copy+delete.
    final srcGone = !await _exists(srcPath, useRoot: useRoot);
    final destExists = await _exists(destPath, useRoot: useRoot);
    if (!srcGone || !destExists) {
      throw Exception('Move failed: $srcPath -> $destPath');
    }
  }

  /// Obtain storage volume information through reflective access to StorageManager internal API (ES
  /// file manager solution). Returns a list of volumes, each containing fields such as path and
  /// isEmulated. Used to detect the actual mount point of the primary storage volume to bypass some
  /// of the FUSE limitations of ROM.
  static Future<List<Map<String, dynamic>>> getStorageVolumes() async {
    if (!Platform.isAndroid) return [];
    try {
      final res = await _channel.invokeMethod<List<dynamic>>('getStorageVolumes');
      if (res == null) return [];
      return res.map((m) => Map<String, dynamic>.from(m as Map)).toList();
    } catch (_) {
      return [];
    }
  }

  /// Get the underlying path of the main storage volume (emulated). If the reflection call is
  /// successful, its path will be returned; otherwise, null will be returned, and the caller will
  /// fall back to /storage/emulated/0.
  static Future<String?> getPrimaryStoragePath() async {
    final volumes = await getStorageVolumes();
    for (final vol in volumes) {
      if (vol['isEmulated'] == true || vol['isEmulated'] == true) {
        final path = vol['path'] as String?;
        if (path != null && path.isNotEmpty) return path;
      }
    }
    // Fallback: Try to get the first volume with path from the volume list
    for (final vol in volumes) {
      final path = vol['path'] as String?;
      if (path != null && path.isNotEmpty) return path;
    }
    return null;
  }

  /// Directly use Java File API to access the original path within the app process (bypassing the
  /// shell process). Suitable for scenarios where the shell process is restricted by SELinux but
  /// the app process can access it.
  static Future<List<FileItemModel>?> listRawPath(String path,
      {bool showHiddenFiles = false}) async {
    if (!Platform.isAndroid) return null;
    final rawPath = _toFuseBypassPath(path);
    debugPrint('[Z3nF113] listRawPath (Kotlin): rawPath=$rawPath');
    try {
      final res = await _channel.invokeMethod<List<dynamic>>('listRawPath', {'path': rawPath});
      if (res == null) return null;
      final items = <FileItemModel>[];
      for (final entry in res) {
        final map = Map<String, dynamic>.from(entry as Map);
        final name = map['name'] as String;
        if (!showHiddenFiles && name.startsWith('.') && name != '.' && name != '..') continue;
        items.add(FileItemModel.fromCustom(
          path: _fromFuseBypassPath(p.join(rawPath, name)),
          isDirectory: map['isDirectory'] as bool? ?? false,
          size: (map['length'] as num?)?.toInt() ?? 0,
          modified: DateTime.fromMillisecondsSinceEpoch((map['lastModified'] as num?)?.toInt() ?? 0),
        ));
      }
      debugPrint('[Z3nF113] listRawPath (Kotlin): got ${items.length} items');
      return items;
    } catch (e) {
      debugPrint('[Z3nF113] listRawPath (Kotlin) failed: $e');
      return null;
    }
  }

  /// Count the total number of bytes of all files in a directory (recursively). Dart IO under
  /// restricted paths (Android/data, Android/obb, etc.) will be intercepted by the FUSE layer and
  /// return 0. Statistics must be made on the underlying /data/media/0 path (or FUSE direct path)
  /// through shell du, which is consistent with the access method of listFiles. Returning null
  /// indicates that the computation failed (fallback to Dart IO by the caller).
  ///
  /// Note: You cannot use `||` in the shell command to do dual-path rollback - awk/cut pipes always
  /// exit 0. On vivo and other ROM, when the underlying path is intercepted by SELinux and returns
  /// "false 0" (exit 0), the rollback will be swallowed, causing the FUSE direct path to never be
  /// executed (shown as the folder size is always 0 B). Therefore, it is changed to Dart layer dual
  /// path: try FUSE direct path again when the bottom result is invalid (0/failed).
  static Future<int?> getFolderSizeShell(String path, {required bool useRoot}) async {
    final fuse = _normalize(path);
    final raw = _toFuseBypassPath(fuse);

    Future<int?> runDu(String p) async {
      // du -sb: Recursively count the number of bytes, output "<bytes>\t<path>", cut -f1 takes the byte column.
      final cmd = 'du -sb "$p" 2>/dev/null | cut -f1';
      try {
        final output = await runCommand(cmd, useRoot: useRoot);
        final trimmed = output?.trim();
        if (trimmed == null || trimmed.isEmpty) return null;
        // Take the last non-blank line (to avoid path/environmental noise interference)
        for (final line in trimmed.split('\n').reversed) {
          if (line.trim().isEmpty) continue;
          return int.tryParse(line.trim());
        }
        return null;
      } catch (_) {
        return null;
      }
    }

    // Bottom layer /data/media/0 takes precedence; if the result is 0/failed and there is a direct path to FUSE, fallback
    // FUSE path (Xiaomi/Huawei blocks FUSE and puts it on the bottom layer, vivo does the opposite, you need to try it twice).
    final rawSize = await runDu(raw);
    if (rawSize != null && rawSize > 0) return rawSize;
    if (raw != fuse) {
      final fuseSize = await runDu(fuse);
      if (fuseSize != null && fuseSize > 0) return fuseSize;
      // Both layers are 0/failed: return the bottom result (an empty directory is 0, and the permission is set to 0 and it cannot be broken through)
      return rawSize;
    }
    return rawSize;
  }

  /// Silently install a single APK (run pm install as root or shizuku). Returns true if the
  /// installation is successful, false if it fails.
  static Future<bool> installApkSilently(String path, {required bool useRoot}) async {
    if (!Platform.isAndroid) return false;
    try {
      // Prefer pm install -r (without the -d downgrade flag). -d requires INSTALL_ALLOW_DOWNGRADE
      // Permissions, some ROM shells do not have it, and will directly report "insufficient permissions", causing the silent installation to fail.
      // Only when it is clear that the installation is a downgrade (the error message includes downgrade), add -d and try again.
      var output = await runCommand('pm install -r "$path" 2>&1', useRoot: useRoot);
      if (output != null && output.toLowerCase().contains('success')) return true;
      if (output != null && output.toLowerCase().contains('downgrade')) {
        output = await runCommand('pm install -r -d "$path" 2>&1', useRoot: useRoot);
        return output != null && output.toLowerCase().contains('success');
      }
      return false;
    } catch (e) {
      debugPrint('[Z3nF113] installApkSilently failed: $e');
      return false;
    }
  }

  /// Silently install multiple APK splits (root or shizuku). Use pm install-create / install-write
  /// / install-commit session mechanism.
  static Future<bool> installSplitApksSilently(List<String> paths, {required bool useRoot}) async {
    if (!Platform.isAndroid || paths.isEmpty) return false;
    if (paths.length == 1) {
      return installApkSilently(paths.first, useRoot: useRoot);
    }
    try {
      // 1. Create an installation session
      final createOut = await runCommand('pm install-create -r 2>&1', useRoot: useRoot);
      if (createOut == null || !createOut.contains('[')) return false;
      final match = RegExp(r'\[(\d+)\]').firstMatch(createOut);
      if (match == null) return false;
      final sessionId = match.group(1)!;

      // 2. Write APK one by one
      // Syntax: pm install-write [-S BYTES] SESSION_ID SPLIT_NAME PATH
      // SPLIT_NAME uses the real file name (such as base.apk / config.arm64_v8a.apk),
      // -S passes the actual byte size of the file (optional, but passing it in explicitly is more reliable).
      for (final apkPath in paths) {
        int sizeBytes = 0;
        try {
          final f = await File(apkPath).length();
          sizeBytes = f;
        } catch (_) {}
        final splitName = p.basename(apkPath);
        final writeOut = await runCommand(
          'pm install-write -S $sizeBytes $sessionId "$splitName" "$apkPath" 2>&1',
          useRoot: useRoot,
        );
        if (writeOut == null || !writeOut.toLowerCase().contains('success')) {
          await runCommand('pm install-abandon $sessionId 2>&1', useRoot: useRoot);
          return false;
        }
      }

      // 3. Submit installation
      final commitOut = await runCommand('pm install-commit $sessionId 2>&1', useRoot: useRoot);
      return commitOut != null && commitOut.toLowerCase().contains('success');
    } catch (e) {
      debugPrint('[Z3nF113] installSplitApksSilently failed: $e');
      return false;
    }
  }
}

/// SAF (Storage Access Framework) Service: Used to authorize access to restricted directories such
/// as Android/data through the system file selector when Shizuku/root is unavailable. This is the
/// officially recommended access method for Android 11+ and does not require Shizuku or root.
class SafAndroidDataService {
  static const MethodChannel _channel = MethodChannel('com.n1g31.z3nf113/saf');

  /// Authorized Android/data SAF tree URI (persistent storage key)
  static const String _prefKeyAndroidDataUri = 'saf_android_data_tree_uri';
  static const String _prefKeyAndroidObbUri = 'saf_android_obb_tree_uri';

  /// Request SAF to grant access to Android/data (the system file selector navigates directly to
  /// this directory). Returns the authorized tree URI string, and returns null if the user cancels.
  static Future<String?> requestAndroidDataAccess() async {
    if (!Platform.isAndroid) return null;
    try {
      final result = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'requestSafWithInitialUri',
        {'initialDocId': 'primary:Android/data'},
      );
      if (result == null) return null;
      final uri = result['uri'] as String?;
      if (uri != null) {
        await _saveTreeUri(_prefKeyAndroidDataUri, uri);
        // At the same time, it is archived according to the "tree root actually selected by the user" to the storage based on the package name granularity.
        // A tree only covers its own package name directory and must be archived one by one. Subsequent _treeUriForRel
        // Only in this way can we hit it accurately; otherwise, the selector will be played repeatedly every time we enter a new package name directory.
        final actual = _treeRootDocId(uri);
        if (actual != null) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString('$_prefTreePrefix$actual', uri);
        }
        debugPrint('[Z3nF113] SAF Android/data authorized: $uri');
      }
      return uri;
    } catch (e) {
      debugPrint('[Z3nF113] SAF request failed: $e');
      return null;
    }
  }

  /// Requesting SAF to grant access to Android/obb.
  static Future<String?> requestAndroidObbAccess() async {
    if (!Platform.isAndroid) return null;
    try {
      final result = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'requestSafWithInitialUri',
        {'initialDocId': 'primary:Android/obb'},
      );
      if (result == null) return null;
      final uri = result['uri'] as String?;
      if (uri != null) {
        await _saveTreeUri(_prefKeyAndroidObbUri, uri);
        // Same as [requestAndroidDataAccess]: archive according to the actual tree root to avoid repeated authorization.
        final actual = _treeRootDocId(uri);
        if (actual != null) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString('$_prefTreePrefix$actual', uri);
        }
      }
      return uri;
    } catch (e) {
      debugPrint('[Z3nF113] SAF obb request failed: $e');
      return null;
    }
  }

  /// Get the stored Android/data SAF tree URI.
  ///
  /// ⚠️ Compatibility semantics: Historically, what was read and written here was the tree URI of
  /// "the entire Android/data root", but Android 11+'s ACTION_OPEN_DOCUMENT_TREE **is prohibited
  /// from granting the Android/data root directory**, and can only be granted to the "specific
  /// package name directory" layer - so there is no tree that can cover all package names. Now it
  /// is changed to return URI of the first data tree in the authorized set, which is only used to
  /// judge "whether it has been authorized"; the real read/write operation must go through
  /// [_treeUriForRel] to accurately fetch the tree according to the target package name.
  static Future<String?> getAndroidDataTreeUri() async {
    for (final e in (await _loadTreeMap()).entries) {
      if (e.key.startsWith('Android/data/')) return e.value;
    }
    return null;
  }

  /// Get the stored Android/obb SAF tree URI (semantics are the same as [getAndroidDataTreeUri]).
  static Future<String?> getAndroidObbTreeUri() async {
    for (final e in (await _loadTreeMap()).entries) {
      if (e.key.startsWith('Android/obb/')) return e.value;
    }
    return null;
  }

  /// Check if there is already SAF authorization for Android/data.
  static Future<bool> hasAndroidDataAccess() async {
    final uri = await getAndroidDataTreeUri();
    return uri != null && uri.isNotEmpty;
  }

  // ────────────────────────── SAF Tree management by package name granularity ─────────────────────────

  /// Authorized tree archive: key=tree root relative path (such as `Android/data/com.tencent.mm`),
  /// value=treeUri.
  static const String _prefTreePrefix = 'saf_tree_';

  static Future<Map<String, String>> _loadTreeMap() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final map = <String, String>{};
      for (final key in prefs.getKeys()) {
        if (!key.startsWith(_prefTreePrefix)) continue;
        final uri = prefs.getString(key);
        if (uri != null && uri.isNotEmpty) {
          map[key.substring(_prefTreePrefix.length)] = uri;
        }
      }
      return map;
    } catch (_) {
      return {};
    }
  }

  /// local absolute path → path relative to `/storage/emulated/0`. If it is not the prefix, it will
  /// be returned unchanged.
  static String _relFromLocal(String localPath) {
    const root = '/storage/emulated/0/';
    final n = localPath.replaceAll(RegExp(r'/+'), '/');
    return n.startsWith(root) ? n.substring(root.length) : n;
  }

  /// Reverse the tree root relative path it actually represents from treeUri (remove the `primary:`
  /// prefix). Used to identify "which directory the user actually selected" - EXTRA_INITIAL_URI is
  /// just the starting point of navigation, and the user may choose another directory.
  static String? _treeRootDocId(String treeUri) {
    try {
      final segs = Uri.parse(treeUri).pathSegments;
      if (segs.length >= 2 && segs[0] == 'tree') {
        final docId = segs[1];
        return docId.startsWith('primary:')
            ? docId.substring('primary:'.length)
            : docId;
      }
    } catch (_) {}
    return null;
  }

  /// Resolve the "authorizable tree root" to which a relative path belongs.
  /// `Android/data/com.tencent.mm/files/x` → tree root `Android/data/com.tencent.mm`. Returning
  /// null indicates that the level cannot be authorized by SAF (Android/data root, Android/obb
  /// root, or non-Android zone path) - such paths can only be written by the root/shizuku shell.
  static String? _treeRootForRel(String rel) {
    final segs = rel.split('/').where((s) => s.isNotEmpty).toList();
    if (segs.length < 3) return null;
    if (segs[0] != 'Android') return null;
    if (segs[1] != 'data' && segs[1] != 'obb') return null;
    return '${segs[0]}/${segs[1]}/${segs[2]}';
  }

  /// Public entrance: Make sure that the SAF tree to which [localPath] belongs is authorized (if
  /// not authorized, pop the selector once as needed). Returns whether it is available. Used for
  /// unified pre-authorization before batch operations (copying/compressing) to avoid repeated
  /// dialogs when doing file-by-file operations.
  static Future<bool> ensureTreeForPath(String localPath) async {
    final rel = _relFromLocal(localPath);
    if (!rel.startsWith('Android/')) return false;
    final uri = await _treeUriForRel(rel);
    return uri != null && uri.isNotEmpty;
  }

  /// Obtain (or bootstrap user authorization if necessary) the SAF tree URI covering [rel]; returns
  /// null if not available.
  ///
  /// The authorization granularity is fixed at the **package name directory level** (such as
  /// `Android/data/com.tencent.mm`): this is the only level allowed by Android 11+, and it is also
  /// the solution adopted by the MT manager. The system will EXTRA_INITIAL_URI locate the selector
  /// directly to the package name directory, and the user only needs to click "Use this folder".
  static Future<String?> _treeUriForRel(String rel) async {
    final wanted = _treeRootForRel(rel);
    if (wanted == null) {
      debugPrint('[Z3nF113] SAF: rel "$rel" has no authorizable tree root (root-level not grantable)');
      return null;
    }
    final prefs = await SharedPreferences.getInstance();
    final cached = prefs.getString('$_prefTreePrefix$wanted');
    if (cached != null && cached.isNotEmpty) return cached;

    final res = await _channel.invokeMethod<Map<dynamic, dynamic>>(
      'requestSafWithInitialUri',
      {'initialDocId': 'primary:$wanted'},
    );
    final uri = res?['uri'] as String?;
    if (uri == null || uri.isEmpty) return null;
    await prefs.setString('$_prefTreePrefix$wanted', uri);

    // The user may not have selected as suggested (selected another package name directory): archive another copy based on the actual tree root.
    // And check whether the target is within the coverage of the tree. If not, it will fail explicitly instead of calling it daringly.
    final actual = _treeRootDocId(uri);
    if (actual != null && actual != wanted) {
      await prefs.setString('$_prefTreePrefix$actual', uri);
      final covered = rel == actual || rel.startsWith('$actual/');
      debugPrint('[Z3nF113] SAF: granted tree=$actual, need=$wanted, covered=$covered');
      if (!covered) return null;
    }
    return uri;
  }

  /// Use SAF to list the contents of the Android/data directory. Returns a FileItemModel list, or
  /// null on failure.
  static Future<List<FileItemModel>?> listAndroidDataViaSAF({
    bool showHiddenFiles = false,
  }) async {
    final treeUri = await getAndroidDataTreeUri();
    if (treeUri == null) return null;
    return _listViaSAF(treeUri, '', showHiddenFiles: showHiddenFiles);
  }

  /// Use SAF to list the contents of a specified subpath. [subPath] A subpath relative to
  /// Android/data (or obb), such as "com.tencent.mm" or "". When [isObb] is true, build the
  /// document ID based on the Android/obb tree.
  static Future<List<FileItemModel>?> listAndroidDataSubDirViaSAF(
    String subPath, {
    bool showHiddenFiles = false,
    bool isObb = false,
  }) async {
    final treeUri = isObb ? await getAndroidObbTreeUri() : await getAndroidDataTreeUri();
    if (treeUri == null) return null;

    // Document URI that builds subpaths
    String pathUri = '';
    if (subPath.isNotEmpty) {
      // Convert subpath to SAF document ID format
      final base = isObb ? 'Android/obb' : 'Android/data';
      final docId = 'primary:$base/$subPath';
      pathUri = 'content://com.android.externalstorage.documents/document/${Uri.encodeComponent(docId)}';
    }

    return _listViaSAF(treeUri, pathUri, showHiddenFiles: showHiddenFiles);
  }

  /// Use SAF to list directory contents.
  static Future<List<FileItemModel>?> _listViaSAF(
    String treeUri,
    String pathUri, {
    bool showHiddenFiles = false,
  }) async {
    try {
      final List<dynamic> result = await _channel.invokeMethod('listDirectory', {
        'rootUri': treeUri,
        'pathUri': pathUri,
      });

      final items = <FileItemModel>[];
      for (final entry in result) {
        final map = Map<String, dynamic>.from(entry as Map);
        final name = map['name'] as String;
        if (!showHiddenFiles && name.startsWith('.') && name != '.' && name != '..') continue;

        // SAF URI Convert path to local path format
        final safPath = map['path'] as String;
        final localPath = _safUriToLocalPath(safPath);

        items.add(FileItemModel.fromCustom(
          path: localPath,
          isDirectory: map['isDirectory'] as bool? ?? false,
          size: (map['size'] as num?)?.toInt() ?? 0,
          modified: DateTime.fromMillisecondsSinceEpoch((map['modified'] as num?)?.toInt() ?? 0),
        ));
      }
      debugPrint('[Z3nF113] SAF listDirectory: got ${items.length} items');
      return items;
    } catch (e) {
      debugPrint('[Z3nF113] SAF listDirectory failed: $e');
      return null;
    }
  }

  /// Convert SAF document URI to a local file path. For example:
  /// content://com.android.externalstorage.documents/tree/primary%3AAndroid%2Fdata/document/primary%3AAndroid%2Fdata%2Fcom.tencent.mm
  /// → /storage/emulated/0/Android/data/com.tencent.mm
  static String _safUriToLocalPath(String safUri) {
    try {
      final uri = Uri.parse(safUri);
      final docId = uri.pathSegments.last;
      final decoded = Uri.decodeComponent(docId);
      // decoded format: "primary:Android/data/com.tencent.mm"
      if (decoded.startsWith('primary:')) {
        final relPath = decoded.substring('primary:'.length);
        return '/storage/emulated/0/$relPath';
      }
    } catch (_) {}
    return safUri;
  }

  /// Read and write the true contents of the restricted source file [srcLocalPath] to
  /// [destLocalPath] via SAF (the authorized directory tree). This is the only path that can read
  /// the contents of Android/{data,obb} files of other applications in a pure Shizuku (no root)
  /// scenario (shell only gets metadata in FUSE, and the underlying 0660 has no permissions). Reuse
  /// native `downloadFile`: map the local path to SAF document URI and then read it by
  /// ContentResolver. When unauthorized, the system selector will automatically pop up to request
  /// authorization; if rejected or failed, false will be returned, and the caller will decide
  /// whether to throw an exception.
  static Future<bool> copyFileViaSaf(String srcLocalPath, String destLocalPath, {bool isObb = false}) async {
    final rel = _relFromLocal(srcLocalPath);
    if (!rel.startsWith('Android/')) return false;
    final treeUri = await _treeUriForRel(rel);
    if (treeUri == null || treeUri.isEmpty) return false;
    try {
      final docId = 'primary:$rel';
      final docUri = _buildSafDocUri(treeUri, docId);
      final out = await _channel.invokeMethod('downloadFile', {
        'rootUri': treeUri,
        'uri': docUri,
        'localPath': destLocalPath,
      });
      return out == true;
    } catch (e) {
      debugPrint('[Z3nF113] SAF copyFileViaSaf failed: $e');
      return false;
    }
  }

  /// Maps the local path to the document URI of the SAF parent directory (based on the authorized
  /// Android/data or obb tree). [parentLocalPath] looks like
  /// /storage/emulated/0/Android/data/com.tencent.mm/Telegram Images. Returns {'treeUri':...,
  /// 'parentUri':...}; returns null if not authorized (and the user refuses authorization). [isObb]
  /// Deprecated: The tree is automatically determined according to the target path (the old
  /// contains('/Android/obb/') will misjudge the obb root as data). The parameters are retained
  /// only for compatibility with existing call points and will no longer participate in tree
  /// fetching.
  static Future<Map<String, String>?> _resolveSafParent(String parentLocalPath, {bool isObb = false}) async {
    final rel = _relFromLocal(parentLocalPath);
    if (!rel.startsWith('Android/')) return null;
    // Exactly fetch/request the tree according to the target package name: no longer rely on "a global Android/data authorization",
    // The latter is not available at all on Android 11+ (root level authorization is prohibited by the system).
    final treeUri = await _treeUriForRel(rel);
    if (treeUri == null || treeUri.isEmpty) return null;
    final parentUri = _buildSafDocUri(treeUri, 'primary:$rel');
    return {'treeUri': treeUri, 'parentUri': parentUri};
  }

  /// Download and write the real content of the restricted source [srcLocalPath] (file or
  /// directory, automatic recursion) to [destLocalPath] via SAF (authorized tree). Used to compress
  /// source files located in other applications Android/{data,obb} under pure Shizuku - dart:io
  /// cannot read the content (shell only gets metadata in FUSE, and the bottom layer 0660 has no
  /// permissions), so ContentResolver must be used to read the real bytes. Unauthorized automatic
  /// request; returns false on failure.
  static Future<bool> downloadPathViaSaf(String srcLocalPath, String destLocalPath, {bool isObb = false}) async {
    final rel = _relFromLocal(srcLocalPath);
    if (!rel.startsWith('Android/')) return false;
    final treeUri = await _treeUriForRel(rel);
    if (treeUri == null || treeUri.isEmpty) return false;
    final docId = 'primary:$rel';
    final docUri = _buildSafDocUri(treeUri, docId);
    try {
      final out = await _channel.invokeMethod('downloadSaf', {
        'rootUri': treeUri,
        'uri': docUri,
        'localPath': destLocalPath,
      });
      return out == true;
    } catch (e) {
      debugPrint('[Z3nF113] SAF downloadPathViaSaf failed: $e');
      return false;
    }
  }

  /// Delete the entry at restricted path [localPath] via SAF (authorized tree)
  /// (DocumentsContract.deleteDocument, reusing the native existing `delete` processor). Overwrite
  /// semantics for "copy/cut into restricted directories" - DocumentsContract.createDocument will
  /// automatically rename "name (1)" if it encounters the same name, and old entries must be
  /// cleared before writing. If it is not authorized or fails, it returns false (the caller can
  /// tell the truth on demand) and does not throw an exception.
  static Future<bool> deleteViaSaf(String localPath, {bool isObb = false}) async {
    final rel = _relFromLocal(localPath);
    if (!rel.startsWith('Android/')) return false;
    final treeUri = await _treeUriForRel(rel);
    if (treeUri == null || treeUri.isEmpty) return false;
    try {
      final docUri = _buildSafDocUri(treeUri, 'primary:$rel');
      final out = await _channel.invokeMethod('delete', {
        'rootUri': treeUri,
        'uri': docUri,
      });
      return out == true;
    } catch (e) {
      debugPrint('[Z3nF113] SAF deleteViaSaf failed: $e');
      return false;
    }
  }

  /// Create a new folder in the restricted directory via SAF (authorized tree). The shell (uid
  /// 2000) under pure Shizuku (without root) is FUSE and there is no Android/{data,obb} write
  /// permission for other applications, so use DocumentsContract.createDocument (the same solution
  /// as the MT manager). Unauthorized automatic request. Return whether successful.
  static Future<bool> createFolderViaSaf(String parentLocalPath, String name, {bool isObb = false}) async {
    final resolved = await _resolveSafParent(parentLocalPath, isObb: isObb);
    if (resolved == null) return false;
    try {
      final result = await _channel.invokeMethod('createDirectory', {
        'rootUri': resolved['treeUri'],
        'parentUri': resolved['parentUri'],
        'name': name,
      });
      return result != null && result.toString().isNotEmpty;
    } catch (e) {
      debugPrint('[Z3nF113] SAF createFolderViaSaf failed: $e');
      return false;
    }
  }

  /// Create a new empty file in a restricted directory via SAF (equivalent to touch). The rest is
  /// the same as [createFolderViaSaf].
  static Future<bool> createFileViaSaf(String parentLocalPath, String name, {bool isObb = false}) async {
    final resolved = await _resolveSafParent(parentLocalPath, isObb: isObb);
    if (resolved == null) return false;
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    final mime = _safMimeForExt(ext);
    try {
      final result = await _channel.invokeMethod('createDocumentFile', {
        'rootUri': resolved['treeUri'],
        'parentUri': resolved['parentUri'],
        'name': name,
        'mimeType': mime,
      });
      return result != null && result.toString().isNotEmpty;
    } catch (e) {
      debugPrint('[Z3nF113] SAF createFileViaSaf failed: $e');
      return false;
    }
  }

  /// Upload (create and write content) a local file via SAF to the restricted parent directory with
  /// the file name [fileName]. Used for compressed packages and other scenarios where content needs
  /// to be written (pure Shizuku does not have shell write permission).
  static Future<bool> uploadFileViaSaf(String localPath, String parentLocalPath, String fileName, {bool isObb = false}) async {
    final resolved = await _resolveSafParent(parentLocalPath, isObb: isObb);
    if (resolved == null) return false;
    try {
      final result = await _channel.invokeMethod('uploadFile', {
        'rootUri': resolved['treeUri'],
        'parentUri': resolved['parentUri'],
        'localPath': localPath,
        'fileName': fileName,
      });
      return result == true;
    } catch (e) {
      debugPrint('[Z3nF113] SAF uploadFileViaSaf failed: $e');
      return false;
    }
  }

  /// Commonly used MIME inference for new files in restricted directories (there is no universal
  /// MimeTypeMap on the Dart side, common mappings are inlined).
  static String _safMimeForExt(String ext) {
    const map = {
      'txt': 'text/plain',
      'log': 'text/plain',
      'csv': 'text/csv',
      'json': 'application/json',
      'xml': 'application/xml',
      'html': 'text/html',
      'htm': 'text/html',
      'css': 'text/css',
      'js': 'application/javascript',
      'md': 'text/markdown',
      'pdf': 'application/pdf',
      'png': 'image/png',
      'jpg': 'image/jpeg',
      'jpeg': 'image/jpeg',
      'gif': 'image/gif',
      'webp': 'image/webp',
      'mp3': 'audio/mpeg',
      'wav': 'audio/x-wav',
      'mp4': 'video/mp4',
      'zip': 'application/zip',
      'apk': 'application/vnd.android.package-archive',
    };
    return map[ext] ?? 'application/octet-stream';
  }

  /// Construct content:// document URI from document ID that can be parsed by native
  /// `downloadFile`. Reuse the exact same paradigm as this library `listAndroidDataSubDirViaSAF`:
  /// `content://com.android.externalstorage.documents/document/<encodeComponent(docId)>`. The
  /// native side `getDocumentId(Uri.parse(uri))` will decode the docId and then reconstruct it
  /// through `buildDocumentUriUsingTree(rootUri, docId)`, which is consistent with the behavior of
  /// listDirectory.
  static String _buildSafDocUri(String treeUri, String docId) {
    // Only take the authority of treeUri (downloadFile only uses the rootUri parameter, and the docId is reversely parsed by uri).
    final uri = Uri.parse(treeUri);
    final authority = uri.authority.isNotEmpty ? uri.authority : 'com.android.externalstorage.documents';
    final encDoc = Uri.encodeComponent(docId);
    return 'content://$authority/document/$encDoc';
  }

  static Future<void> _saveTreeUri(String key, String uri) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, uri);
    } catch (_) {}
  }
}
