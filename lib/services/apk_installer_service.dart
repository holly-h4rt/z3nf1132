
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:open_filex/open_filex.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../core/utils.dart';
import 'archive_service.dart';
import 'app_manager_service.dart';
import 'preferences_service.dart';
import 'root_shizuku_service.dart';
import 'virus_total_service.dart';

class ApkInstallerService {
  static const List<String> apkExtensions = ['.apk', '.xapk', '.apks', '.apkm', '.aab'];

  /// Whether it is a "directly installable" package.
  ///
  /// ⚠️ You must go to [FileUtils.effectiveExtensionWithDot]: IM (QQ/WeChat, etc.) will append the
  /// sequence number when encountering a file with the same name. `app.apk` will be converted into
  /// `app.apk.1`. At this time, `p.extension()` will give `.1` → it will be judged as "not APK",
  /// and then it will be used as a zip bundle to unzip and install. What the user will see is "No
  /// response after clicking the installation / Prompt that there is no package in the package"
  /// APK".
  static bool isApk(String path) =>
      apkExtensions.contains(FileUtils.effectiveExtensionWithDot(path));

  static Future<void> installApk(BuildContext context, String path) async {
    final ext = FileUtils.effectiveExtensionWithDot(path);
    final apiKey = VirusTotalService.getApiKey();
    final hasKey = apiKey != null && apiKey.isNotEmpty;
    // Scanning needs to meet the following requirements at the same time: Key configured + scanning switch turned on (turning off the switch does not clear the Key)
    final scanEnabled = PreferencesService.getVirusTotalScanEnabled();
    final shouldScan = hasKey && scanEnabled;

    if (ext == '.apk') {
      if (shouldScan) {
        await _scanThenInstallApk(context, path);
      } else {
        await _openInstaller(context, path);
      }
      return;
    }

    // Bundle:.xapk.apks.apkm.aab - scan the compressed package itself first, then decompress and install it
    if (shouldScan) {
      await _scanThenInstallApk(context, path);
    } else {
      await _installBundle(context, path);
    }
  }

  /// Open the installer. Single APK supports silent installation (root/shizuku), and the bundle is
  /// automatically decompressed and installed.
  ///
  /// Returning true means that the installation has been completed through silent installation
  /// **confirmation** (the caller can safely clean up temporary files that are no longer
  /// referenced, such as the bundle decompression directory); returning false means using the
  /// system installer (it only means that the installation interface has been started, the user may
  /// not have confirmed it, and temporary files must not be cleaned accordingly).
  static Future<bool> _openInstaller(BuildContext context, String path) async {
    final ext = FileUtils.effectiveExtensionWithDot(path);
    if (ext != '.apk') {
      await _installBundle(context, path);
      return false;
    }

    // When "Keep installation package" is turned on, copy it to a temporary directory before installing it to prevent the system installer from deleting the source files.
    final installPath = await _prepareInstallPath(path);

    if (PreferencesService.getSilentInstall()) {
      final status = await RootShizukuService.checkStatus();
      bool ok = false;
      var tried = false;
      if (status.isRootAvailable) {
        ok = await RootShizukuService.installApkSilently(installPath, useRoot: true);
        tried = true;
      } else if (status.isShizukuAvailable && status.shizukuPermissionGranted) {
        ok = await RootShizukuService.installApkSilently(installPath, useRoot: false);
        tried = true;
      }
      if (ok) {
        // The silent installation is confirmed to be complete (pm install returns success) and the temporary copy is no longer needed.
        // Delete it immediately to prevent the apk_install directory from accumulating and occupying storage space.
        await _deleteTempCopy(installPath);
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).vt_install_success)),
          );
        }
        return true;
      }
      // Silent installation failed → Fallback to the system installer. If you already have root/shizuku permissions, it still fails.
      // (Mostly the shell has no installation permissions/restricted ROM), give the user a clear prompt to avoid misunderstanding that it is a silent success.
      if (tried && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vt_silent_fallback)),
        );
      }
    }

    // Use native installApk (ACTION_VIEW + FileProvider + specify the system package installer first),
    // It does not pop up the "Open with" selector, and is more versatile and reliable than PackageInstaller API.
    final success = await AppManagerService.installApk(installPath);
    if (!success && context.mounted) {
      // The final tip: OpenFilex
      await OpenFilex.open(installPath);
    }
    return false;
  }

  /// When "Keep installation package after installation" is turned on, copy APK to the shared
  /// directory before installing to prevent the system installer from deleting the source files.
  ///
  /// The target directory must be readable by three types of installers:
  /// - System installer/PackageInstaller(FileProvider): app private cache or shared directory can be used;
  /// - Shizuku (shell pm install outside root): shell(uid 2000) **cannot read** app private
  /// cache(/data/user/0/...), can only read the /storage/emulated/0 shared directory.
  /// Therefore, copy them to the shared directory `/storage/emulated/0/Z3nF113/apk_install/`.
  /// root / shizuku shell / system installer / app itself are all readable.
  /// Add a timestamp suffix to the file name to prevent multiple splits with the same name from overwriting each other.
  static Future<String> _prepareInstallPath(String path) async {
    if (!PreferencesService.getKeepApkAfterInstall()) return path;
    // Clean up the historical residue before copying a new copy to avoid long-term accumulation of apk_install / apk_extract.
    await _cleanupStaleTempFiles();
    try {
      final baseDir = Directory('/storage/emulated/0/Z3nF113/apk_install');
      if (!await baseDir.exists()) await baseDir.create(recursive: true);
      final stamp = DateTime.now().millisecondsSinceEpoch;
      // When copying, remove the sequence-number suffix added by IM (`app.apk.1` → `app.apk`): System Installer /
      // OpenFilex sniffs by extension MIME, and names with `.1` will cause the sniffing path to fail.
      final dest = p.join(
        baseDir.path,
        '${stamp}_${FileUtils.stripImAppendedSuffix(p.basename(path))}',
      );
      await File(path).copy(dest);
      return dest;
    } catch (_) {
      return path;
    }
  }

  /// Clean up expired residual files in the installation temporary directory.
  ///
  /// Under the system installer (ACTION_VIEW) path, the application cannot know when the user completes/cancels the installation. Immediate deletion of the temporary copy will cause the file to disappear while the system installer is reading, and the installation will fail. Therefore, a
  /// "delayed backup" is used for such paths: before each copy of a new copy, the old copies/old
  /// decompression directories exceeding [_tempRetention] are cleared together.
  ///
  /// Cover two directories:
  /// - `apk_install/`: Temporary APK copy copied when "Keep installation package after installation" is turned on;
  /// - `apk_extract/`: The split APK / OBB directory extracted from the bundle.
  static const Duration _tempRetention = Duration(hours: 24);

  static Future<void> _cleanupStaleTempFiles() async {
    for (final dirName in ['apk_install', 'apk_extract']) {
      try {
        final dir = Directory('/storage/emulated/0/Z3nF113/$dirName');
        if (!await dir.exists()) continue;
        final cutoff = DateTime.now().subtract(_tempRetention);
        await for (final entity in dir.list()) {
          try {
            final stat = await entity.stat();
            if (stat.modified.isBefore(cutoff)) {
              await entity.delete(recursive: true);
            }
          } catch (_) {}
        }
      } catch (_) {}
    }
  }

  /// After the silent installation is successful, delete the temporary copy copied this time.
  ///
  /// Only the temporary files copied by [_prepareInstallPath] in the `apk_install/` directory will
  /// be deleted; if the user's original file path is passed in ("Keep installation package" is not
  /// turned on), it will not be deleted accidentally.
  static Future<void> _deleteTempCopy(String installPath) async {
    const base = '/storage/emulated/0/Z3nF113/apk_install/';
    if (!installPath.startsWith(base)) return;
    try {
      final f = File(installPath);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// Unzip and install bundle (.xapk/.apks/.apkm/.aab).
  static Future<void> _installBundle(BuildContext context, String path) async {
    final l10n = L10n.of(context);
    // Decompression progress dialog box: use mounted guard + single exit close to avoid leakage/double pop when the page exits.
    var dialogOpen = true;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 20),
            Expanded(child: Text(l10n.vt_extracting)),
          ],
        ),
      ),
    );

    Future<void> closeDialog() async {
      if (!dialogOpen) return;
      dialogOpen = false;
      if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
    }

    // The decompression directory is declared outside try: the catch branch also needs to reference it for residual cleanup.
    // The target is placed in the shared directory (not app private cache): split APK in the bundle needs to be passed
    // Shizuku shell pm install reads, shell(uid 2000) cannot read /data/user/0/...
    final baseDir = Directory('/storage/emulated/0/Z3nF113/apk_extract');
    final bundleDirName = p.basenameWithoutExtension(path).replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');
    final extractDir = Directory(p.join(baseDir.path, '${DateTime.now().millisecondsSinceEpoch}_$bundleDirName'));

    try {
      if (!await baseDir.exists()) await baseDir.create(recursive: true);
      await extractDir.create(recursive: true);

      await ArchiveService.extractArchive(
        archivePath: path,
        destinationDir: extractDir.path,
      );

      if (!context.mounted) {
        // Clear decompression residues to prevent accumulation of shared directories
        try {
          await extractDir.delete(recursive: true);
        } catch (_) {}
        return;
      }

      final allApks = <File>[];
      await for (final entity in extractDir.list(recursive: true)) {
        if (entity is! File) continue;
        final ext = p.extension(entity.path).toLowerCase();
        if (ext == '.apk') {
          allApks.add(entity);
        } else if (ext == '.obb') {
          await _tryInstallObb(entity);
        }
      }

      if (allApks.isEmpty) {
        // Decompression is successful but there is no APK in the package: clear the decompression residue to avoid accumulation of apk_extract.
        try {
          if (await extractDir.exists()) await extractDir.delete(recursive: true);
        } catch (_) {}
        await closeDialog();
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(l10n.vt_no_apk_in_bundle)),
          );
        }
        return;
      }

      await closeDialog();
      if (!context.mounted) return;

      if (allApks.length == 1) {
        final installed = await _openInstaller(context, allApks.first.path);
        // Clear the decompression directory only when the silent installation confirmation is complete: at this time the original files in extractDir
        // Either it has been copied (retention is turned on) or it has been read (retention is not turned on), and it is safe to delete;
        // The user may still be confirming when rolling back the system installer, and extractDir is left to expire in 24h.
        if (installed) {
          try {
            if (await extractDir.exists()) await extractDir.delete(recursive: true);
          } catch (_) {}
        }
      } else {
        // When "Keep installation package" is turned on, each internal APK is first copied to the shared directory
        final apkPaths = <String>[];
        for (final f in allApks) {
          apkPaths.add(await _prepareInstallPath(f.path));
        }
        // Prioritize silent subpackage installation
        if (PreferencesService.getSilentInstall()) {
          final status = await RootShizukuService.checkStatus();
          bool ok = false;
          var tried = false;
          if (status.isRootAvailable) {
            ok = await RootShizukuService.installSplitApksSilently(apkPaths, useRoot: true);
            tried = true;
          } else if (status.isShizukuAvailable && status.shizukuPermissionGranted) {
            // shizuku: Same as above, use PackageInstaller session installation to avoid insufficient permissions of shell pm install
            ok = await AppManagerService.installSplitApks(apkPaths);
            tried = true;
          }
          if (ok) {
            // Silent subpackage installation successful: delete the temporary split copy copied to apk_install,
            // And clear the extraction directory apk_extract (split is already installed, the source files are no longer needed).
            for (final apkPath in apkPaths) {
              await _deleteTempCopy(apkPath);
            }
            try {
              if (await extractDir.exists()) await extractDir.delete(recursive: true);
            } catch (_) {}
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(l10n.vt_install_success)),
              );
            }
            return;
          }
          if (tried && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(l10n.vt_silent_fallback)),
            );
          }
        }
        // Fallback system package installer (PackageInstaller API)
        final success = await AppManagerService.installSplitApks(apkPaths);
        if (!success && context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(l10n.vt_split_installer_launch_failed)),
          );
        }
      }
    } catch (e) {
      // Abnormalities in the decompression/installation process: Clean up the decompression residue that has been generated to prevent the accumulation of shared directories.
      try {
        if (await extractDir.exists()) await extractDir.delete(recursive: true);
      } catch (_) {}
      await closeDialog();
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${l10n.vt_extract_failed}$e')),
        );
      }
    }
  }

  /// Try your best to copy the OBB in the bundle to the corresponding package name directory of Android/obb. Directory name heuristic: give priority to the package name in the OBB file prefix (such as `main.<ver>.<pkg>.obb`),
  /// If it cannot be retrieved, retrieve the upper-level directory name. Failure is silently skipped (not fatal).
  static Future<void> _tryInstallObb(File obbFile) async {
    try {
      final obbName = p.basenameWithoutExtension(obbFile.path); // main.123.com.example.game
      var pkgName = '';
      // main.<ver>.<pkg>.obb / patch.<ver>.<pkg>.obb
      final seg = obbName.split('.');
      if (seg.length >= 3) pkgName = seg.sublist(2).join('.');
      if (pkgName.isEmpty) pkgName = p.basename(p.dirname(obbFile.path));
      if (pkgName.isEmpty) return;
      final targetDir = Directory('/storage/emulated/0/Android/obb/$pkgName');
      if (!await targetDir.exists()) await targetDir.create(recursive: true);
      final dest = p.join(targetDir.path, p.basename(obbFile.path));
      if (!await File(dest).exists()) {
        await obbFile.copy(dest);
      }
    } catch (_) {}
  }

  // ------------------------------------------------------------
  // VirusTotal pre-installation scan
  // ------------------------------------------------------------

  /// Scan APK and then decide whether to continue the installation based on the results.
  static Future<void> _scanThenInstallApk(BuildContext context, String path) async {
    if (!context.mounted) return;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 20),
            Expanded(child: Text(L10n.of(context).vt_scan_before_install)),
          ],
        ),
      ),
    );

    final result = await VirusTotalService.scanFile(path);
    if (!context.mounted) return;
    Navigator.pop(context); // Close scanning prompt

    if (result.error != null && !result.found) {
      await _showScanErrorDialog(context, path, result.error!);
      return;
    }
    if (!result.found) {
      await _showUnknownDialog(context, path, result);
      return;
    }
    if (result.isSafe) {
      await _showSafeDialog(context, path, result);
    } else {
      await _showRiskDialog(context, path, result);
    }
  }

  /// The result dialog box pops up: Green Safe.
  static Future<void> _showSafeDialog(
    BuildContext context,
    String path,
    VirusTotalResult result,
  ) async {
    if (!context.mounted) return;
    final l10n = L10n.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.verified_user_rounded, color: Color(0xFF52C41A), size: 44),
        title: Text(l10n.vt_safe_title),
        content: _buildStatsColumn(ctx, result, l10n),
        actionsAlignment: MainAxisAlignment.spaceEvenly,
        actionsPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.vt_cancel),
          ),
          TextButton(
            onPressed: () => _openReport(ctx, result),
            child: Text(l10n.vt_open_report),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.vt_install),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted) {
      await _openInstaller(context, path);
    }
  }

  /// Result dialog box pops up: red/orange risk warning, installation blocked by default.
  static Future<void> _showRiskDialog(
    BuildContext context,
    String path,
    VirusTotalResult result,
  ) async {
    if (!context.mounted) return;
    final l10n = L10n.of(context);
    final hasMalicious = result.malicious > 0;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(
          Icons.gpp_bad_rounded,
          color: hasMalicious ? const Color(0xFFEA6668) : const Color(0xFFFAAD14),
          size: 44,
        ),
        title: Text(l10n.vt_risk_title),
        content: _buildStatsColumn(ctx, result, l10n),
        actionsAlignment: MainAxisAlignment.spaceEvenly,
        actionsPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.vt_cancel),
          ),
          TextButton(
            onPressed: () => _openReport(ctx, result),
            child: Text(l10n.vt_open_report),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: hasMalicious ? const Color(0xFFEA6668) : const Color(0xFFFAAD14),
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.vt_continue_install),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted) {
      await _openInstaller(context, path);
    }
  }

  /// A result dialog box pops up: The file is not included, and a complete scan can be uploaded.
  static Future<void> _showUnknownDialog(
    BuildContext context,
    String path,
    VirusTotalResult result,
  ) async {
    if (!context.mounted) return;
    final l10n = L10n.of(context);
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.help_outline_rounded, color: Color(0xFF8BC8EA), size: 44),
        title: Text(l10n.vt_unknown_title),
        content: Text(l10n.vt_not_found_msg),
        actionsAlignment: MainAxisAlignment.spaceEvenly,
        actionsPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: Text(l10n.vt_cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'upload'),
            child: Text(l10n.vt_upload_scan),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'install'),
            child: Text(l10n.vt_direct_install),
          ),
        ],
      ),
    );
    if (!context.mounted) return;
    if (choice == 'upload') {
      await _uploadScanFlow(context, path);
    } else if (choice == 'install') {
      await _openInstaller(context, path);
    }
  }

  /// A result dialog box pops up: Scan failed (Network/API error), installation is not blocked.
  static Future<void> _showScanErrorDialog(
    BuildContext context,
    String path,
    String error,
  ) async {
    if (!context.mounted) return;
    final l10n = L10n.of(context);
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.error_outline_rounded, color: Color(0xFFFAAD14), size: 44),
        title: Text(l10n.vt_scan_failed('')),
        content: Text(error, style: const TextStyle(fontSize: 13)),
        actionsAlignment: MainAxisAlignment.spaceEvenly,
        actionsPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: Text(l10n.vt_cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'retry'),
            child: Text(l10n.vt_retry),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'skip'),
            child: Text(l10n.vt_direct_install),
          ),
        ],
      ),
    );
    if (!context.mounted) return;
    if (choice == 'retry') {
      await _scanThenInstallApk(context, path);
    } else if (choice == 'skip') {
      await _openInstaller(context, path);
    }
  }

  /// Upload the complete scan process: display a progress dialog and poll for results.
  static Future<void> _uploadScanFlow(BuildContext context, String path) async {
    if (!context.mounted) return;
    final l10n = L10n.of(context);
    String statusText = l10n.vt_uploading;
    final status = ValueNotifier<String>(statusText);

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        content: ValueListenableBuilder<String>(
          valueListenable: status,
          builder: (_, text, _) => Row(
            children: [
              const CircularProgressIndicator(),
              const SizedBox(width: 20),
              Expanded(child: Text(text)),
            ],
          ),
        ),
      ),
    );

    final result = await VirusTotalService.uploadAndScan(
      path,
      onStatus: (s) => status.value = s == 'uploading' ? l10n.vt_uploading : l10n.vt_analyzing,
    );

    if (!context.mounted) return;
    Navigator.pop(context); // Close upload progress

    if (result.error != null && !result.found) {
      await _showScanErrorDialog(context, path, result.error!);
      return;
    }
    if (!result.found) {
      await _showUnknownDialog(context, path, result);
      return;
    }
    if (result.isSafe) {
      await _showSafeDialog(context, path, result);
    } else {
      await _showRiskDialog(context, path, result);
    }
  }

  /// List of engine statistics.
  static Widget _buildStatsColumn(
    BuildContext context,
    VirusTotalResult result,
    L10n l10n,
  ) {
    Widget row(String label, int count, Color color) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label, style: const TextStyle(fontSize: 14)),
            Text(
              '$count',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: color),
            ),
          ],
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        row(l10n.vt_malicious_count(result.malicious), result.malicious, const Color(0xFFEA6668)),
        row(l10n.vt_suspicious_count(result.suspicious), result.suspicious, const Color(0xFFFAAD14)),
        row(l10n.vt_harmless_count(result.harmless), result.harmless, const Color(0xFF52C41A)),
        row(l10n.vt_undetected_count(result.undetected), result.undetected, const Color(0xFF6B7280)),
        const SizedBox(height: 4),
        Text(
          'SHA-256: ${result.sha256.length > 20 ? '${result.sha256.substring(0, 20)}…' : result.sha256}',
          style: TextStyle(fontSize: 11, color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.5)),
        ),
      ],
    );
  }

  /// Open the VirusTotal detailed report in your browser.
  static Future<void> _openReport(BuildContext context, VirusTotalResult result) async {
    final permalink = result.permalink;
    if (permalink == null) return;
    void notifyFailed() {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vt_open_report_failed)),
        );
      }
    }

    try {
      final ok = await launchUrl(Uri.parse(permalink), mode: LaunchMode.externalApplication);
      if (!ok) notifyFailed();
    } catch (_) {
      notifyFailed();
    }
  }
}
