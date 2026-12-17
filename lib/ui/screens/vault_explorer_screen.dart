import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:path/path.dart' as p;
import '../../core/icon_fonts/broken_icons.dart';
import '../../core/utils.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/vault_service.dart';
import 'package:path_provider/path_provider.dart';
import 'internal_file_picker_screen.dart';
import 'crypt_mount_edit_screen.dart';
import 'crypt_settings_screen.dart';
import 'vault_help_screen.dart';
import 'vault_session_unlock_dialog.dart';
import '../../services/crypt/crypt.dart';
import 'sandbox_crypt_browser_screen.dart';
import '../widgets/archive_type_icon.dart';
import '../widgets/progress_overlay.dart';
import '../widgets/remote_path_picker.dart';
import '../widgets/outlined_add_button.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../widgets/crypt_progress_dialog.dart';

class VaultExplorerScreen extends StatefulWidget {
  /// The unlocking password is no longer required as a parameter: the master password in
  /// "Encryption Settings" is always used for encryption and decryption. The unlocking password
  /// (access control) and the encryption key have been completely decoupled.
  const VaultExplorerScreen({super.key});

  @override
  State<VaultExplorerScreen> createState() => _VaultExplorerScreenState();
}

class _VaultExplorerScreenState extends State<VaultExplorerScreen> {
  List<VaultFileRecord> _records = [];
  List<VaultFileRecord> _filteredRecords = [];
  bool _isLoading = true;
  String _searchQuery = '';
  final TextEditingController _searchController = TextEditingController();

  // Expanded state of the folded area (backup and restore, collapsed by default)
  bool _backupExpanded = false;

  // New version of in-place encrypted file list (obtained by scanning the mount point)
  List<CryptFileEntry> _inPlaceFiles = [];
  bool _isLoadingInPlace = true;

  // A collection of in-place encryption paths "removed from the list" (only hidden, no disk files deleted; persistent filtering)
  final Set<String> _removedInPlace = {};

  // Remote encrypted file list (ciphertext in backend, client decryption enumeration, read-only)
  List<CryptFileEntry> _remoteCryptFiles = [];
  bool _isLoadingRemote = true;

  // Import list (persistence): unencrypted entries go into "Unencrypted Files", encrypted entries go into "In-Place Encrypted Files"
  List<VaultImportEntry> _importEntries = [];

  // Decrypted file name cache of encrypted import entries (key=physical path, value=decrypted name)
  Map<String, String> _importDecryptedNames = {};

  // Three-area expansion state (expanded by default to avoid entering the safe and not seeing the content)
  bool _inplaceExpanded = true;
  bool _remoteCryptExpanded = true;
  bool _sandboxExpanded = true;

  // Requirement 2: Multi-select status of two lists
  /// The physical path of the selected sandbox encryption entry (scrambledPath)
  final Set<String> _selectedSandbox = {};

  /// The physical path of the selected in-place encryption entry (_InPlaceItem.path)
  final Set<String> _selectedInPlace = {};

  /// Whether it is in multi-select mode (any selected item is deemed to have entered multi-select)
  bool get _selectionMode =>
      _selectedSandbox.isNotEmpty || _selectedInPlace.isNotEmpty;

  /// Total number selected
  int get _selectionCount => _selectedSandbox.length + _selectedInPlace.length;

  /// Long press to enter multiple selection and select the item
  void _enterSelection({String? sandboxPath, String? inplacePath}) {
    setState(() {
      if (sandboxPath != null) _selectedSandbox.add(sandboxPath);
      if (inplacePath != null) _selectedInPlace.add(inplacePath);
    });
  }

  void _toggleSandboxSelection(String path) {
    setState(() {
      if (!_selectedSandbox.remove(path)) _selectedSandbox.add(path);
    });
  }

  void _toggleInPlaceSelection(String path) {
    setState(() {
      if (!_selectedInPlace.remove(path)) _selectedInPlace.add(path);
    });
  }

  /// Exit multiple selection and clear selection
  void _exitSelection() {
    if (!_selectionMode) return;
    setState(() {
      _selectedSandbox.clear();
      _selectedInPlace.clear();
    });
  }

  /// Select all items in both lists
  void _selectAllVisible() {
    setState(() {
      for (final r in _filteredRecords) {
        _selectedSandbox.add(r.scrambledPath);
      }
      for (final it in _inplaceItems) {
        _selectedInPlace.add(it.path);
      }
    });
  }

  /// Import items detected as encrypted in the manifest
  List<VaultImportEntry> get _encryptedImports =>
      _importEntries.where((e) => e.encrypted).toList();

  /// Cached browse page provider reference.
  ///
  /// ⚠️ The `deactivate()` stage context has begun to fail. Directly `context.read` may throw an
  /// exception, but the outer layer of refresh logic has try/catch to cover up → the exception is
  /// swallowed silently → the browsing page does not refresh (the ciphertext name is still
  /// displayed). So grab a citation first in `didChangeDependencies`.
  FileManagerProvider? _fileManager;

  /// Whether the encrypted mount point version number of the browsing page provider has been
  /// subscribed (to avoid repeated subscription).
  bool _revisionAttached = false;

  /// Automatically rescan the in-place encryption list when the encrypted mount point of the
  /// browsing page changes (after encryption/decryption/pasting ciphertext).
  void _onCryptRevision() {
    if (mounted) _loadInPlaceEncryptedFiles();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final fm = context.read<FileManagerProvider>();
    _fileManager = fm;
    // Subscribe to the encrypted mount point version number once: After adding/decrypting or pasting ciphertext on the browsing page, the safe list is automatically refreshed.
    if (!_revisionAttached) {
      _revisionAttached = true;
      fm.cryptMountRevision.addListener(_onCryptRevision);
    }
  }

  @override
  void activate() {
    super.activate();
    // Return to the safe from the browsing page (after copying/moving the OpenList ciphertext) and rescan the in-place encryption list,
    // Let the newly copied ciphertext appear immediately in the "encrypted in place" area of the safe without restarting the application.
    _loadInPlaceEncryptedFiles();
    // Synchronous reloading of the import list: After the user decrypts/delete the original file on the browsing page, the old entries must disappear immediately.
    _loadImportEntries();
  }

  @override
  void initState() {
    super.initState();
    _loadVaultData();
    _loadInPlaceEncryptedFiles();
    _loadImportEntries();
    _searchController.addListener(_onSearchChanged);
  }

  @override
  void deactivate() {
    // Synchronously refresh the browsing page when leaving the safe: import/in-place encryption and decryption will change the file name on the disk.
    // The cached list of browsing pages will not be automatically reloaded, resulting in the ciphertext name still being displayed after exiting (the application needs to be restarted to update).
    _refreshBrowser();
    super.deactivate();
  }

  /// Refresh the browsing page (reload the encrypted mount point + reload the current directory)
  ///
  /// Use `showLoading: false` to avoid flashing full screen loading.
  Future<void> _refreshBrowser() async {
    try {
      final fm = _fileManager;
      if (fm == null) return;
      // Refresh the mount point + re-enumerate all open local tabs so that the browsing page can instantly display the decrypted files.
      // There is no need to restart the entire machine (previously, "the browsing page was still ciphertext after importing/encrypting and decrypting in place" because the mount point was only rebuilt during restart).
      await fm.refreshAllBrowserTabs();
    } catch (_) {}
  }

  /// Loads the import manifest and attempts to decrypt the encrypted entry's file name into its
  /// real name for display.
  ///
  /// ⚠️ **Remove expired entries** before loading: After the user decrypts the ciphertext on the
  /// browsing page (the file becomes plain text) or directly deletes the original file, the old
  /// records in the imported list will not be automatically invalidated, and the "Encrypted Files
  /// in Place" area will continue to display files that have actually been decrypted/do not exist
  /// (a problem reported by users).
  Future<void> _loadImportEntries() async {
    try {
      final mounts = await _loadMountsWithMasterPassword();
      final entries = await VaultImportStore.pruneStale(mounts);
      final decryptedNames = await _decryptImportNames(entries, mounts: mounts);
      if (!mounted) return;
      setState(() {
        _importEntries = entries;
        _importDecryptedNames = decryptedNames;
      });
    } catch (_) {}
  }

  /// Attempts to decrypt filenames on entries marked as encrypted in the import manifest.
  ///
  /// Priority is given to using the persistent mount point configuration that matches the path,
  /// otherwise it falls back to the master password/salt/encoding/suffix saved in "Encryption
  /// Settings". If it fails, the original encrypted name will be retained.
  ///
  /// [mounts] can be passed in by the caller to reuse the mounted mount point (its construction
  /// requires running scrypt, which is more expensive).
  Future<Map<String, String>> _decryptImportNames(
    List<VaultImportEntry> entries, {
    List<CryptMountPoint>? mounts,
  }) async {
    final result = <String, String>{};
    try {
      final resolvedMounts = mounts ?? await _loadMountsWithMasterPassword();
      final cryptCache = <RcloneCryptConfig, RcloneCrypt>{};

      for (final entry in entries.where((e) => e.encrypted)) {
        try {
          CryptMountPoint? matchedMount;
          for (final m in resolvedMounts) {
            if (m.containsPath(entry.path)) {
              matchedMount = m;
              break;
            }
          }
          // When there is no matching mount point, parse by path (binding takes priority, falling back to the default file)
          final config = matchedMount?.config ??
              await VaultCryptService.instance.getMasterConfig(path: entry.path);
          if (config == null) continue;

          final crypt = cryptCache.putIfAbsent(config, () => RcloneCrypt(config: config));
          final name = p.basename(entry.path);
          result[entry.path] = crypt.decryptFileName(name);
        } catch (_) {
          // Decryption failed: no caching, the original encrypted name will be displayed later.
        }
      }
    } catch (_) {}
    return result;
  }

  /// Mount the persisted encrypted mount point and fill in the empty password with the master
  /// password of "Encryption Settings".
  ///
  /// ⚠️ For persistent passwords that will not be lost to disk, the master password must be
  /// supplemented; never use safe **unlock password** - the access password and encryption key have
  /// been completely decoupled (changing the unlock password will not affect any encrypted files).
  Future<List<CryptMountPoint>> _loadMountsWithMasterPassword() async {
    final master = await VaultCryptService.instance.readMasterPassword();
    final mounts = await CryptMountService.loadMountPoints();
    if (master == null) return mounts;

    final result = <CryptMountPoint>[];
    for (final m in mounts) {
      if (m.config.password.isEmpty) {
        try {
          // Resolve by the mount point's own path: it may be bound to a non-default archive
          final cfg = await VaultCryptService.instance.getMasterConfig(
            path: m.physicalPath,
          );
          result.add(m.copyWith(password: cfg?.password ?? master));
          continue;
        } catch (e) {
          // Failure to rebuild a single mount point should not bring down the overall process. Keep the original configuration and continue.
          debugPrint('[vault] Mount point rebuild failed ${m.physicalPath}: $e');
        }
      }
      result.add(m);
    }
    return result;
  }

  /// Resolve a crypt mount point for encryption and decryption for [path]:
  /// 1. Give priority to reusing the persisted "encrypted in place" mount point (including the password in its secure storage);
  /// 2. Otherwise, fall back to the master password/salt (crypt_last_password) configured in "Encryption Settings".
  /// and create a mount point with this credentials in the parent directory of [path] (persistence on demand,
  /// Except for the storage root directory - the root mount point must only exist in memory, see below);
  /// 3. If the user has not configured a master password in the encryption settings, return null (the caller should be directed to the encryption settings page).
  Future<CryptMountPoint?> _resolveCryptMountForPath(String path) async {
    final mounts = await _loadMountsWithMasterPassword();
    for (final m in mounts) {
      // Skip the sandbox mount point and the mount point at the "machine root directory" level: the latter containsPath hits the entire disk.
      // The entire storage will be treated as an encrypted directory (historical accident), and historical legacy configurations will not be used.
      if (m.isSandboxMode || CryptMountService.isStorageRootPath(m.physicalPath)) {
        continue;
      }
      if (m.containsPath(path)) return m;
    }
    // Parsed by path (binding first), the directory may use a non-default file
    final master = await VaultCryptService.instance.getMasterConfig(path: path);
    if (master == null) return null;
    final parentDir = p.dirname(path);
    final mount = CryptMountPoint(
      physicalPath: parentDir,
      config: master,
      name: p.basename(parentDir),
      isSandboxMode: false,
    );
    // The storage root directory is strictly prohibited from being persisted as a mount point (same as above); for this encryption and decryption, the returned temporary mount point can be used.
    // Subsequent browsing displays/opens are rebuilt by the file_manager_provider on-demand probe.
    if (!CryptMountService.isStorageRootPath(parentDir)) {
      await CryptMountService.addMountPoint(mount);
    }
    return mount;
  }

  /// Load the new version of in-place encrypted file/folder list
  Future<void> _loadInPlaceEncryptedFiles() async {
    setState(() => _isLoadingInPlace = true);
    try {
      // Load "removed from list" collections to ensure they remain hidden after rescanning
      final removed = await VaultImportStore.loadRemoved();
      _removedInPlace.clear();
      _removedInPlace.addAll(removed);

      final mounts = await _loadMountsWithMasterPassword();

      // Directory to be scanned (exactly the same as the browsing page detection source):
      // ① All persistent non-sandbox mount points;
      // ② The directory recorded in the "In-situ Encrypted Directory Registration Form" (including the storage root directory, allowing the creation of temporary mount points);
      // ③ Import the parent directory of the encrypted entries in the list;
      // ④ Main storage root directory (build a root mount point for each file, scan and merge).
      //
      // ②③④ are necessary: in-place encryption may occur in directories with "unpersistent mount points" (especially storage
      // root directory), or after the user copies the OpenList encrypted files to a directory - these ciphertexts are not persisted
      // The mount points can be relied upon. You can only scan them explicitly once here, otherwise they will not be visible in the safe list.
      final targets = <CryptMountPoint>[];
      final seen = <String>{};
      for (final m in mounts) {
        if (m.isSandboxMode) continue; // Only show in-place encryption
        if (seen.add(p.normalize(m.physicalPath))) targets.add(m);
      }

      // ② The known encrypted directory in the registration table (the user has indeed encrypted it there, including the storage root directory is allowed)
      try {
        final recorded = await CryptMountService.loadEncryptedDirs();
        for (final dir in recorded) {
          if (dir.isEmpty) continue;
          if (!await Directory(dir).exists()) continue;
          if (seen.contains(p.normalize(dir))) continue;
          final cfg = await VaultCryptService.instance.getMasterConfig(path: dir);
          if (cfg == null) continue;
          seen.add(p.normalize(dir));
          targets.add(CryptMountPoint(physicalPath: dir, config: cfg, name: p.basename(dir)));
        }
      } catch (e) {
        debugPrint('[vault] Failed to scan the registered encrypted directory: $e');
      }

      // ③ Import the parent directory of the encrypted entries in the list (OpenList ciphertext copied by the user from elsewhere)
      try {
        final imports = await VaultImportStore.load();
        for (final e in imports.where((x) => x.encrypted)) {
          final dir = p.dirname(e.path);
          if (dir.isEmpty) continue;
          if (!await Directory(dir).exists()) continue;
          if (seen.contains(p.normalize(dir))) continue;
          final cfg = await VaultCryptService.instance.getMasterConfig(path: dir);
          if (cfg == null) continue;
          seen.add(p.normalize(dir));
          targets.add(CryptMountPoint(physicalPath: dir, config: cfg, name: p.basename(dir)));
        }
      } catch (e) {
        debugPrint('[vault] Scanning to import encrypted directory failed: $e');
      }

      // ④ Main storage root directory: Create a root mount point for each file, scan and merge
      final primary = Directory('/storage/emulated/0').existsSync()
          ? '/storage/emulated/0'
          : (Directory('/sdcard').existsSync() ? '/sdcard' : null);
      if (primary != null && !seen.contains(p.normalize(primary))) {
        final profiles = await CryptProfileService.instance.loadProfiles();
        if (profiles.isEmpty) {
          final master = await VaultCryptService.instance.getMasterConfig();
          if (master != null) {
            seen.add(p.normalize(primary));
            targets.add(
              CryptMountPoint(
                physicalPath: primary,
                config: master,
                name: p.basename(primary),
              ),
            );
          }
        } else {
          for (final profile in profiles) {
            seen.add(p.normalize(primary));
            targets.add(
              CryptMountPoint(
                physicalPath: primary,
                config: profile.toConfig(),
                name: p.basename(primary),
              ),
            );
          }
        }
      }

      final List<CryptFileEntry> allFiles = [];
      for (final mount in targets) {
        try {
          final lister = CryptDirectoryLister(mount);
          final entries = await lister.listDirectory(
            mount.physicalPath,
            onlyEncrypted: true, // Only show real encrypted files/directories
          );
          allFiles.addAll(entries);
        } catch (e) {
          // A failed scan of a single directory should not drag down the entire page: log and carry on, never swallow it in silence.
          debugPrint('[vault] Scan for mount point ${mount.physicalPath} failed: $e');
        }
      }

      // ⑤ Associated remote encryption directory (ciphertext in backend, client decryption enumeration, read-only) → independent list
      List<CryptFileEntry> remoteEntries = [];
      try {
        remoteEntries = await context
            .read<FileManagerProvider>()
            .listAllRemoteCryptDirs(onlyEncrypted: true);
      } catch (e) {
        debugPrint('[vault] Scanning remote encrypted directory failed: $e');
      }

      if (mounted) {
        setState(() {
          _inPlaceFiles = allFiles;
          _remoteCryptFiles = remoteEntries;
          _isLoadingInPlace = false;
          _isLoadingRemote = false;
        });
      }
    } catch (e) {
      debugPrint('[vault] Failed to load in-place encrypted file: $e');
      if (mounted) {
        setState(() => _isLoadingInPlace = false);
      }
    }
  }

  /// "Associate remote encryption directory": Select the rclone crypt directory on the remote
  /// server and register it.
  ///
  /// Record the use of **current default encrypted file** (if any); when decrypting, retrieve the
  /// password according to the file id. The master password/profile needs to be configured
  /// (otherwise there is nowhere to get the key).
  Future<void> _linkRemoteCryptDir() async {
    final l10n = L10n.of(context);
    final master = await VaultCryptService.instance.getMasterConfig();
    if (master == null) {
      _showNeedPasswordDialog(l10n);
      return;
    }
    final picked = await showRemotePathPicker(context);
    if (picked == null || !picked.startsWith('remote://')) return;
    final rest = picked.substring('remote://'.length);
    final idx = rest.indexOf('|');
    if (idx < 0) return;
    final connId = rest.substring(0, idx);
    final serverPath = rest.substring(idx + 1);
    if (connId.isEmpty || serverPath.isEmpty) return;

    final active = await CryptProfileService.instance.activeProfile();
    await CryptMountService.addRemoteEncryptedDir(
      connId,
      serverPath,
      profileId: active?.id,
    );
    if (!mounted) return;
    await context.read<FileManagerProvider>().refreshCryptMountPoints();
    if (!mounted) return;
    await _loadInPlaceEncryptedFiles();
    if (mounted) _toast(l10n.vault_link_remote_crypt_success);
  }

  /// Disassociate a remote encrypted directory record (the root of the association to which the
  /// entry belongs)
  Future<void> _unlinkRemoteCrypt(String virtualPath) async {
    if (!virtualPath.startsWith('cryptremote://')) return;
    final rest = virtualPath.substring('cryptremote://'.length);
    final idx = rest.indexOf('|');
    if (idx < 0) return;
    final connId = rest.substring(0, idx);
    final serverPath = rest.substring(idx + 1);

    final records = await CryptMountService.loadRemoteEncryptedDirs();
    String? matchServer;
    for (final r in records) {
      if (r.connId == connId &&
          (serverPath == r.serverPath ||
              serverPath.startsWith('${r.serverPath}/'))) {
        matchServer = r.serverPath;
        break;
      }
    }
    if (matchServer == null) return;

    await CryptMountService.removeRemoteEncryptedDir(connId, matchServer);
    if (!mounted) return;
    await context.read<FileManagerProvider>().refreshCryptMountPoints();
    if (!mounted) return;
    await _loadInPlaceEncryptedFiles();
  }


  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
  }

  /// Backup password input dialog. Returns null = user canceled.
  ///
  /// The configuration block (including master password/file password) in the safe backup must be
  /// encrypted with a password before it can be written to the disk, so this is where you go when
  /// exporting and importing encrypted backups.
  Future<String?> _showBackupPassphraseDialog({
    required String title,
    required String hint,
    String? errorText,
    bool requireNonEmpty = false,
  }) async {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) {
        String? dialogError = errorText;
        return StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Text(title),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  hint,
                  style: TextStyle(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: controller,
                  obscureText: true,
                  autofocus: true,
                  onChanged: (_) {
                    if (dialogError != null) {
                      setDialogState(() => dialogError = null);
                    }
                  },
                  decoration: InputDecoration(
                    labelText: title,
                    errorText: dialogError,
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, null),
                child: Text(l10n.ui_cancel),
              ),
              FilledButton(
                onPressed: () {
                  final text = controller.text;
                  if (requireNonEmpty && text.trim().isEmpty) {
                    setDialogState(
                        () => dialogError = l10n.ui_backup_passphrase_empty);
                    return;
                  }
                  Navigator.pop(ctx, text);
                },
                child: Text(l10n.ui_confirm),
              ),
            ],
          ),
        );
      },
    );
    controller.dispose();
    return result;
  }

  Future<void> _exportBackup() async {
    final l10n = L10n.of(context);
    // Export to public directory /storage/emulated/0/Z3nF113/Backups/safe,
    // Avoid falling into the Android/data application private directory and causing unauthorized devices to be unable to be retrieved/imported.
    const preferred = '/storage/emulated/0/Z3nF113/Backups/safe';

    // 1) The export path is first prompted and the user confirms/cancels it.
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(l10n.vault_export_backup),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.vault_export_backup_confirm),
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceVariant.withValues(alpha: 0.4),
                borderRadius: BorderRadius.circular(12),
              ),
              child: SelectableText(
                preferred,
                style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.ui_cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.ui_confirm),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    // The backup configuration block contains the master password/archive password, which must be encrypted with the user password before it can be exported.
    final passphrase = await _showBackupPassphraseDialog(
      title: l10n.ui_backup_passphrase_title,
      hint: l10n.ui_backup_passphrase_hint,
      requireNonEmpty: true,
    );
    if (passphrase == null || passphrase.isEmpty) return;

    // 2) Execute export (with loading instructions).
    if (!mounted) return;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => ProgressOverlay(message: l10n.vault_exporting),
    );
    String? exportedPath;
    try {
      exportedPath = await VaultCryptService.instance
          .exportBackup(preferred, passphrase: passphrase);
    } catch (_) {
      // Bottom line: When the public directory is unwritable, it returns to the application's private external directory to ensure that the export function does not completely fail.
      try {
        final fallback = (await getExternalStorageDirectory())?.path ??
            (await getApplicationDocumentsDirectory()).path;
        exportedPath = await VaultCryptService.instance
            .exportBackup(fallback, passphrase: passphrase);
      } catch (e) {
        if (mounted) Navigator.pop(context);
        _toast(l10n.vault_export_failed);
        return;
      }
    }
    if (mounted) Navigator.pop(context);
    _toast('${l10n.vault_backup_exported}: $exportedPath');

    // 3) After the export is completed, ask whether to open the location of the file (locate and highlight it in the in-app file browser).
    final open = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(l10n.vault_backup_exported),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(
              exportedPath!,
              style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
            ),
            const SizedBox(height: 12),
            Text(l10n.vault_open_backup_location),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.ui_cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.ui_confirm),
          ),
        ],
      ),
    );
    if (open == true && mounted) {
      final fm = context.read<FileManagerProvider>();
      // Return to the home page and switch to the "Browse" page: first set navigateToBrowseTab, and then set the navigateToBrowseTab position from the home page
      // ValueListenableBuilder completes top-level Tab switching after popping back to the homepage; popUntil
      // Bounce all the way back to the homepage (turn off upper-level routing such as safe/toolbox), and finally locate and highlight the folder where the backup file is located.
      // It is consistent with the "display in location" and global search jump behavior of the image viewer, and solves the problem when entering from the drawer/category page
      // The problem of still staying on the category page or stuck on the toolbox page after bouncing back.
      fm.setNavigateToBrowseTab(true);
      Navigator.of(context).popUntil((route) => route.isFirst);
      await fm.showFileInLocation(exportedPath);
    }
  }

  Future<void> _importBackup() async {
    final l10n = L10n.of(context);
    // Prioritize locating to the default export backup directory, but allow the in-app browser to browse to other paths to select backup files.
    String startPath = '/storage/emulated/0/Z3nF113/Backups/safe';
    final safeDir = Directory(startPath);
    if (!await safeDir.exists()) {
      final backupsDir = Directory('/storage/emulated/0/Z3nF113/Backups');
      if (await backupsDir.exists()) {
        startPath = backupsDir.path;
      } else {
        // The default directory does not yet exist: try to create it for location; fail to fall back to the internal storage root.
        try {
          await safeDir.create(recursive: true);
        } catch (_) {
          startPath = '/storage/emulated/0';
        }
      }
    }
    final selected = await InternalFilePickerScreen.show(
      context,
      rootPath: '/storage/emulated/0',
      initialPath: startPath,
    );
    if (selected == null || selected.isEmpty) return;
    final path = selected.first;
    if (!path.toLowerCase().endsWith('.zip')) {
      _toast(l10n.vault_import_only_zip);
      return;
    }
    if (!mounted) return;

    // Importing will overwrite the current sandbox and encryption configuration with backup, please confirm first
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(l10n.vault_import_backup),
        content: Text(l10n.vault_import_backup_confirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.ui_cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.ui_confirm),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final fm = context.read<FileManagerProvider>();
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => ProgressOverlay(message: l10n.vault_importing_backup),
    );
    try {
      final imported = await VaultCryptService.instance.importBackup(
        path,
        askPassphrase: (wrong) => _showBackupPassphraseDialog(
          title: l10n.ui_restore_passphrase_title,
          hint: l10n.ui_restore_passphrase_hint,
          errorText: wrong ? l10n.ui_backup_passphrase_wrong : null,
        ),
      );
      // The master password and mount point have been updated with the backup → Refresh the list after rebuilding the mount point
      await fm.refreshCryptMountPoints();
      await _loadVaultData();
      await _loadInPlaceEncryptedFiles();
      if (mounted) Navigator.pop(context);
      _toast('${l10n.vault_backup_imported}: $imported');
    } on BackupPassphraseCancelledException {
      // User cancels password input: the import has not started, and the sandbox and configuration have not been changed.
      if (mounted) Navigator.pop(context);
      return;
    } catch (e) {
      if (mounted) Navigator.pop(context);
      _toast(l10n.vault_import_failed);
    }
  }

  @override
  void dispose() {
    _fileManager?.cryptMountRevision.removeListener(_onCryptRevision);
    _searchController.dispose();
    super.dispose();
  }

  /// Loading the safe list (sandbox encryption entries)
  ///
  /// The old V2/V3 self-developed format has been completely removed. Only the rclone crypt sandbox
  /// (`vault_crypt/` mount point) is scanned here. No more persistent record tables - the disk is
  /// the source of truth.
  Future<void> _loadVaultData() async {
    setState(() => _isLoading = true);
    try {
      final sandboxRecords = await _loadCryptSandboxRecords();
      if (mounted) {
        setState(() {
          _records = sandboxRecords;
          _filteredRecords = _searchQuery.isEmpty
              ? _records
              : _records
                  .where((r) => r.originalName.toLowerCase().contains(_searchQuery))
                  .toList();
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_load_error(e.toString()))),
        );
      }
    }
  }

  /// Scan the rclone crypt sandbox directory and adapt entries to [VaultFileRecord].
  Future<List<VaultFileRecord>> _loadCryptSandboxRecords() async {
    try {
      final mounts = await _loadMountsWithMasterPassword();
      CryptMountPoint? sandbox;
      for (final m in mounts) {
        if (m.isSandboxMode) {
          sandbox = m;
          break;
        }
      }
      if (sandbox == null) return const <VaultFileRecord>[];

      final lister = CryptDirectoryLister(sandbox);
      final entries = await lister.listDirectory(sandbox.physicalPath);
      // Read the source mapping once (the sandbox ciphertext name has nothing to do with the original path, and the recovery location depends entirely on it)
      final origins = await VaultCryptService.instance.getSandboxOrigins();

      final result = <VaultFileRecord>[];
      for (final e in entries) {
        result.add(
          VaultFileRecord(
            id: 'crypt:${e.physicalPath}',
            originalName: e.name,
            originalPath: origins[e.physicalPath] ?? e.virtualPath,
            scrambledPath: e.physicalPath,
            size: e.size,
            lockedAt: e.modified.toIso8601String(),
            isFolder: e.isDirectory,
          ),
        );
      }
      return result;
    } catch (e) {
      debugPrint('[vault] Failed to load crypt sandbox entry: $e');
      return const <VaultFileRecord>[];
    }
  }

  void _onSearchChanged() {
    setState(() {
      _searchQuery = _searchController.text.toLowerCase();
      if (_searchQuery.isEmpty) {
        _filteredRecords = _records;
      } else {
        _filteredRecords = _records
            .where((rec) => rec.originalName.toLowerCase().contains(_searchQuery))
            .toList();
      }
    });
  }

  /// Import files/folders: first let the user choose the encryption method, and then perform
  /// encryption
  ///
  /// - In-place encryption: Files in the folder that are "already rclone/OpenList encrypted" are automatically skipped (no repeated encryption).
  /// Only ordinary files are encrypted; they are left in their original location after encryption (the decrypted name is displayed immediately on the CryptVFS browsing page).
  /// - Sandbox encryption: Files are moved into the safe's private directory and encrypted, and are taken over by the "Sandbox Encrypted Files" area.
  Future<void> _importFiles({String? presetMethod}) async {
    final l10n = L10n.of(context);
    final fileManager = context.read<FileManagerProvider>();
    final rootPath =
        fileManager.rootPath.isNotEmpty ? fileManager.rootPath : '/storage/emulated/0';
    final selectedPaths =
        await InternalFilePickerScreen.show(context, rootPath: rootPath);
    if (selectedPaths == null || selectedPaths.isEmpty || !mounted) return;

    // Select encryption method: in-place encryption/sandbox encryption (presetMethod is preset by the "+" button in the area and skips the selection dialog)
    final method = presetMethod ?? await _showImportMethodDialog();
    if (method == null || !mounted) return;

    // Select encryption configuration: Not configured yet → Guide to "Encryption Settings" to create a new one, save and continue automatically;
    // Multiple copies have been configured → Pop-up window selection, the "Default Configuration" one is selected by default.
    final profile = await _promptSelectProfile(isSandbox: method == 'sandbox');
    if (profile == null || !mounted) return;

    // Only one key is hung in the entire sandbox: switching will affect all files in the sandbox, and a second confirmation is required to transfer the entire key.
    // The sandbox is bound to the selected configuration; in-place encryption is bound individually according to the path, without the need for secondary confirmation.
    if (method == 'sandbox') {
      final active = await CryptProfileService.instance.activeProfile();
      if (active?.id != profile.id) {
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(l10n.crypt_profile_sandbox_title),
            content: Text(l10n.crypt_profile_sandbox_message),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(l10n.ui_cancel),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(l10n.ui_confirm),
              ),
            ],
          ),
        );
        if (ok != true) return;
        // Switch sandbox key: set as default + bind sandbox directory + update sandbox mount point configuration,
        // Otherwise, new encryption will still use the old key of the old mount point.
        await CryptProfileService.instance.setActive(profile.id);
        final sandboxDir = await VaultCryptService.instance.getSandboxDir();
        await CryptProfileService.instance.bindPath(sandboxDir, profile.id);
        final existingSandbox =
            await VaultCryptService.instance.getSandboxMount();
        if (existingSandbox != null) {
          await CryptMountService.addMountPoint(
            existingSandbox.copyWith(config: profile.toConfig()),
          );
        }
      }
    }

    // Capture the navigator/tip before await to avoid using BuildContext across asynchronous
    final navigator = Navigator.of(context);
    final scaffoldMessenger = ScaffoldMessenger.of(context);
    final ctl = CryptProgressController();
    final isDark = Theme.of(context).brightness == Brightness.dark;

    navigator.push(
      PageRouteBuilder(
        opaque: false,
        barrierDismissible: false,
        pageBuilder: (_, _, _) => ValueListenableBuilder<CryptProgressData?>(
          valueListenable: ctl.notifier,
          builder: (_, v, _) => ColoredBox(
            color: isDark ? Colors.black54 : Colors.black26,
            child: Center(
              child: CryptProgressDialog(message: l10n.vault_importing, progress: v),
            ),
          ),
        ),
      ),
    );

    var encryptCount = 0; // Newly encrypted items
    var skipCount = 0; // Already encrypted, skipped item
    var failCount = 0;
    Object? lastError;
    try {
      // Failure to read the mount point should not block the import: it only affects the identification of "whether it is encrypted" and is downgraded to unencrypted.
      List<CryptMountPoint> mounts = const [];
      try {
        mounts = await _loadMountsWithMasterPassword();
      } catch (e) {
        debugPrint('[vault] Failed to load encrypted mount point, downgraded to unencrypted recognition: $e');
      }

      final importTotal = selectedPaths.length;
      for (var i = 0; i < importTotal; i++) {
        final path = selectedPaths[i];
        ctl.setOverall(i / importTotal);
        try {
          final isDir = Directory(path).existsSync();
          final isFile = !isDir && File(path).existsSync();
          if (!isDir && !isFile) {
            failCount++;
            debugPrint('[vault] Import path does not exist: $path');
            continue;
          }

          if (method == 'sandbox') {
            // Sandbox encryption: move into the safe private directory and encrypt it
            await VaultCryptService.instance.encryptToSandbox(
              sourcePath: path,
              onProgress: (done, cnt) =>
                  ctl.setOverall((i + done / cnt) / importTotal),
              onFileProgress: ctl.onFile,
            );
            await VaultImportStore.remove(path);
            encryptCount++;
            continue;
          }

          // In-place encryption: first bind the selected configuration to the parent directory, ensuring that this key is used for encryption and subsequent browsing/decryption.
          await CryptProfileService.instance.bindPath(p.dirname(path), profile.id);

          final encrypted = await VaultImportStore.detectEncrypted(path, mounts);
          if (encrypted) {
            // Already rclone/OpenList Encrypted: No repeated encryption, registered as an imported item
            // (Used for instant mounting of browsing pages + "In-place encrypted files" area display)
            final stat = isDir
                ? await Directory(path).stat()
                : await File(path).stat();
            await VaultImportStore.upsert(
              VaultImportEntry(
                path: path,
                isDirectory: isDir,
                encrypted: true,
                size: stat.size,
                modifiedMs: stat.modified.millisecondsSinceEpoch,
              ),
            );
            skipCount++;
            continue;
          }

          // Parse/create in-place encrypted mount point (including master password); if there is no master password, you will be guided to set it up.
          final mount = await _resolveCryptMountForPath(path);
          if (mount == null) {
            if (mounted) {
              navigator.pop();
              ctl.dispose();
              _showNeedPasswordDialog(l10n);
            }
            return;
          }

          final ops = CryptOperations(mount);
          String newPath;
          if (isDir) {
            // Skip existing encrypted files in the directory and only encrypt ordinary files
            await ops.encryptDirectory(
              path,
              skipEncrypted: true,
              onProgress: (done, cnt) =>
                  ctl.setOverall((i + done / cnt) / importTotal),
              onFileProgress: ctl.onFile,
            );
            final isMountRoot = p.equals(path, mount.physicalPath);
            newPath = isMountRoot
                ? path
                : p.join(
                    p.dirname(path),
                    mount.crypt.encryptDirName(p.basename(path)),
                  );
          } else {
            newPath = await ops.encryptFile(path,
                onFileProgress: ctl.onFile);
          }

          // Register as an encrypted import item (scan with the mount point to remove duplicates, making it easier to mount the browsing page instantly)
          final newStat = isDir
              ? await Directory(newPath).stat()
              : await File(newPath).stat();
          await VaultImportStore.upsert(
            VaultImportEntry(
              path: newPath,
              isDirectory: isDir,
              encrypted: true,
              size: newStat.size,
              modifiedMs: newStat.modified.millisecondsSinceEpoch,
            ),
          );
          encryptCount++;
        } catch (e) {
          // Failure of a single item does not affect the remaining items
          failCount++;
          lastError = e;
          debugPrint('[vault] Failed to import entry $path: $e');
        }
      }

      ctl.setOverall(1.0);
      await _loadImportEntries();
      await _loadInPlaceEncryptedFiles();
      await _loadVaultData();
      await _refreshBrowser();

      if (mounted) {
        navigator.pop(); // Close progress
        ctl.dispose();
        final msg = failCount > 0
            ? l10n.vault_import_partial('$encryptCount', '$skipCount', '$failCount')
            : l10n.vault_import_done('$encryptCount', '$skipCount');
        scaffoldMessenger.showSnackBar(SnackBar(content: Text(msg)));
      }
    } catch (e) {
      debugPrint('[vault] Import process exception: $e');
      if (mounted) {
        navigator.pop(); // Close progress
        ctl.dispose();
        scaffoldMessenger.showSnackBar(
          SnackBar(content: Text(l10n.vault_import_failed_detail('${lastError ?? e}'))),
        );
      }
    }
  }

  /// Encryption method selection pops up during import (in-place encryption/sandbox encryption)
  ///
  /// Return 'inplace' / 'sandbox' / null (cancelled by user)
  Future<String?> _showImportMethodDialog() async {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    return showModalBottomSheet<String>(
      context: context,
      backgroundColor: theme.colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                l10n.vault_select_encryption_method,
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 20),
              _buildEncryptionOptionCard(
                icon: Icons.lock_outline,
                color: Colors.teal,
                title: l10n.vault_inplace_encrypt,
                subtitle: l10n.vault_inplace_encrypt_desc,
                onTap: () => Navigator.pop(context, 'inplace'),
              ),
              const SizedBox(height: 12),
              _buildEncryptionOptionCard(
                icon: Icons.security,
                color: theme.colorScheme.primary,
                title: l10n.vault_sandbox_encrypt,
                subtitle: l10n.vault_sandbox_encrypt_desc,
                onTap: () => Navigator.pop(context, 'sandbox'),
              ),
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }

  /// Prompt to set the encryption password first
  void _showNeedPasswordDialog(L10n l10n) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.vault_need_set_password),
        content: Text(l10n.vault_need_set_password_desc),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.ui_cancel),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.push(context,
                  MaterialPageRoute(builder: (_) => const CryptMountEditScreen()));
            },
            child: Text(l10n.vault_go_set_password),
          ),
        ],
      ),
    );
  }

  /// The master password has been configured, but the password/salt does not match, causing
  /// decryption to fail → prompt "Incorrect password"
  void _showWrongPasswordDialog(L10n l10n) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.vault_incorrect_password),
        content: Text(l10n.vault_decrypt_password_mismatch),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.ui_cancel),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.push(context,
                  MaterialPageRoute(builder: (_) => const CryptMountEditScreen()));
            },
            child: Text(l10n.vault_go_set_password),
          ),
        ],
      ),
    );
  }

  /// Select an encrypted profile for the import process:
  /// - No password has been configured yet → Prompt and jump to "Encryption Settings" to create a new one, save and continue automatically (return to the newly created file);
  /// - Only one copy → Use directly (no dialogs required);
  /// - Multiple copies → Pop-up window selection, the "Default Configuration" copy is selected by default.
  /// Returns the profile finally selected by the user; returns null if the user cancels or there is still no final configuration.
  Future<CryptProfile?> _promptSelectProfile({bool isSandbox = false}) async {
    final l10n = L10n.of(context);
    if (!mounted) return null;

    var profiles = await CryptProfileService.instance.loadProfiles();
    if (!mounted) return null;

    // ① There is no configuration: guide to "Encryption Settings" to create a new one, save and continue automatically.
    if (profiles.isEmpty) {
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(l10n.vault_need_set_password),
          content: Text(l10n.vault_need_set_password_desc),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(l10n.ui_cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(l10n.vault_go_set_password),
            ),
          ],
        ),
      );
      if (go != true || !mounted) return null;
      // Jump to the new configuration page and read it again after returning (the configuration will be automatically selected after saving)
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const CryptMountEditScreen()),
      );
      if (!mounted) return null;
      profiles = await CryptProfileService.instance.loadProfiles();
      if (profiles.isEmpty) return null; // User is not saved and the import is abandoned.
    }

    // ② Only one serving: use directly
    if (profiles.length == 1) return profiles.first;

    // ③ Multiple copies: Pop-up window selection, "Default Configuration" is selected by default, and an "OK" button is provided to confirm the selection.
    // Fix: Although the default configuration was pre-selected, other configurations could only be "confirmed" by clicking on them. The default configuration could only be obtained by clicking the same one repeatedly.
    // Selected (unintuitive) or close the dialog (returning null causes the import to abort). Now change to confirm by clicking only highlight and "OK".
    // The default configuration can therefore be selected and imported normally.
    final active = await CryptProfileService.instance.activeProfile();
    final initialId = profiles
        .firstWhere((p) => p.id == active?.id, orElse: () => profiles.first)
        .id;
    String? selectedId = initialId;
    final picked = await showModalBottomSheet<CryptProfile>(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSt) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 6),
                child: Text(
                  l10n.crypt_profile_select_title,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
              ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: profiles.length,
                  itemBuilder: (context, index) {
                    final pr = profiles[index];
                    return RadioListTile<String>(
                      value: pr.id,
                      groupValue: selectedId,
                      title: Text(pr.name),
                      subtitle: Text(
                        '${pr.filenameEncoding.name}${pr.encryptedSuffix.isEmpty ? '' : ' · ${pr.encryptedSuffix}'}',
                        style: const TextStyle(fontSize: 12),
                      ),
                      onChanged: (v) => setSt(() => selectedId = v),
                    );
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => Navigator.pop(ctx, null),
                        child: Text(l10n.ui_cancel),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton(
                        onPressed: () {
                          final sel = profiles.firstWhere(
                            (p) => p.id == selectedId,
                            orElse: () => profiles.first,
                          );
                          Navigator.pop(ctx, sel);
                        },
                        child: Text(l10n.ui_confirm),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return picked;
  }

  /// Build encryption options card
  Widget _buildEncryptionOptionCard({
    required IconData icon,
    required Color color,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: color.withValues(alpha: 0.2)),
          ),
          child: Row(
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, color: color, size: 26),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurface.withValues(alpha: 0.6)),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, color: theme.colorScheme.onSurface.withValues(alpha: 0.4)),
            ],
          ),
        ),
      ),
    );
  }

  /// Calculate recovery target path for crypt sandbox entries
  ///
  /// The sandbox ciphertext name has nothing to do with the original path. "Restore to original
  /// location" relies on the source mapping of the [VaultCryptService] record; when there is no
  /// record (such as a file written by an old version), it is downgraded to the Download directory
  /// to avoid accidentally writing to the sandbox virtual path - this path only exists in the crypt
  /// view and does not exist on the disk.
  Future<String> _resolveCryptRestorePath(VaultFileRecord record) async {
    // Get context-related values before await to avoid using BuildContext across asynchronous
    final fm = context.read<FileManagerProvider>();
    final root = fm.rootPath.isNotEmpty ? fm.rootPath : '/storage/emulated/0';

    final known = await VaultCryptService.instance.getSandboxOrigin(record.scrambledPath);
    if (known != null && known.isNotEmpty) {
      final stillInSandbox = await VaultCryptService.instance.isSandboxEncrypted(known);
      if (!stillInSandbox) return known;
    }
    return p.join(root, 'Download', record.originalName);
  }

  Future<void> _unlockFile(VaultFileRecord record) async {
    // Requirement 5: Go through the safe session gate before decrypting (restoring to original position)
    if (!await requireVaultSessionUnlock(context)) return;
    final l10n = L10n.of(context);
    final ctl = CryptProgressController();
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => ValueListenableBuilder<CryptProgressData?>(
        valueListenable: ctl.notifier,
        builder: (_, v, __) =>
            CryptProgressDialog(message: l10n.vault_restoring, progress: v),
      ),
    );

    try {
      // Decrypt and move back to the original location (the old version V2/V3 has been removed, leaving only a path to the crypt sandbox)
      final originalPath = await _resolveCryptRestorePath(record);
      await VaultCryptService.instance.decryptFromSandbox(
        sandboxPath: record.scrambledPath,
        originalPath: originalPath,
        onProgress: ctl.onOverall,
        onFileProgress: ctl.onFile,
      );
      Navigator.pop(context); // Dismiss loader
      ctl.dispose();
      await _loadVaultData();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).msg_restored(record.originalName)),
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
        );
      }
    } catch (e) {
      Navigator.pop(context);
      ctl.dispose();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).msg_restore_failed(e.toString()))),
        );
      }
    }
  }

  Future<void> _deletePermanently(VaultFileRecord record) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(L10n.of(context).msg_permanent_delete),
        content: Text(L10n.of(context).msg_permanent_delete_content(record.originalName)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(L10n.of(context).ui_cancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              style: TextButton.styleFrom(foregroundColor: Colors.red),
              child: Text(L10n.of(context).msg96d2b75f),
            ),
        ],
      ),
    );

    if (confirm != true) return;

    try {
      // Delete the disk ciphertext entity + clean up the source records (there is no persistent record table, the disk is the source of truth)
      final file = File(record.scrambledPath);
      if (await file.exists()) {
        await file.delete();
      } else {
        final dir = Directory(record.scrambledPath);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }
      await VaultCryptService.instance.removeSandboxOrigin(record.scrambledPath);
      await _loadVaultData();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).msg_file_deleted)),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).msg_delete_failed(e.toString()))),
        );
      }
    }
  }

  /// Click on the sandbox encryption entry: the file is temporarily decrypted and opened, and the
  /// folder enters the decrypted browsing view.
  ///
  /// ⚠️ You must go to [FileManagerProvider.openFile] this **unified open link**, not on this page
  /// self `decryptToTemp` + `OpenFilex.open`. The old implementation has two flaws:
  /// ① The temporary file name directly uses the **ciphertext name** (the extension is lost after decryption) → MIME cannot be determined →
  /// Non-audio and video files cannot even be accessed by the built-in viewer and can only be thrown to the system;
  /// ② `OpenFilex.open` **Delete** the temporary files immediately after starting the external application → The system installer has not finished reading
  /// Start the installation → "Installation package parsing failed", that is, the apk in the sandbox cannot be installed.
  /// The unified link will be downloaded to disk according to the **decrypted real file name** (the extension is correct), and the apk will run through the built-in installer.
  /// Temporary files are automatically cleaned after the operation.
  Future<void> _previewFile(VaultFileRecord record) async {
    // Requirement 3/5: Pass through the safe session gate before temporary decryption and viewing
    // (If it is unlocked this time, verification is not required; if it is not unlocked/restarts, you need to verify the safe password first).
    if (!await requireVaultSessionUnlock(context)) return;
    if (!mounted) return;

    final mount = await _sandboxMount();
    if (mount == null) return;
    if (!mounted) return;

    // Virtual (plaintext) path: The conversion between the sandbox ciphertext name and the plaintext name is the responsibility of the mount point itself.
    // Provide a virtual path when handing over a unified link to avoid an extra directory scan.
    final virtualPath = p.join(mount.physicalPath, record.originalName);

    if (record.isFolder) {
      // Directory: Enter the decryption browsing view (decrypt column names layer by layer + drill down), no longer only prompt "Please use recovery"
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => SandboxCryptBrowserScreen(
            mount: mount,
            virtualPath: virtualPath,
            title: record.originalName,
          ),
        ),
      );
      return;
    }

    await context.read<FileManagerProvider>().openFile(context, virtualPath);
  }

  /// Get the sandbox (`isSandboxMode`) mount point, and the empty password has been filled in with
  /// the master password.
  Future<CryptMountPoint?> _sandboxMount() async {
    try {
      final mounts = await _loadMountsWithMasterPassword();
      for (final m in mounts) {
        if (m.isSandboxMode) return m;
      }
    } catch (e) {
      debugPrint('[vault] Failed to obtain sandbox mount point: $e');
    }
    return null;
  }

  void _showInfoDialog(VaultFileRecord record) {
    showDialog(
      context: context,
      builder: (context) {
        final theme = Theme.of(context);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Row(
            children: [
              const Icon(Broken.info_circle, color: Colors.blueAccent),
              const SizedBox(width: 8),
              Text(L10n.of(context).msg_security_details, style: const TextStyle(fontWeight: FontWeight.bold)),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildInfoTile(L10n.of(context).msg_original_name, record.originalName, theme),
                _buildInfoTile(L10n.of(context).msg_original_path, record.originalPath, theme),
                _buildInfoTile(L10n.of(context).msg_scrambled_path, record.scrambledPath, theme),
                _buildInfoTile(L10n.of(context).msg_size_label, FileUtils.formatBytes(record.size, 2), theme),
                _buildInfoTile(L10n.of(context).msg_locked_at, record.lockedAt, theme),
                _buildInfoTile(
                  L10n.of(context).msg_protection_mode,
                  L10n.of(context).msg_isolated_move,
                  theme,
                  valueColor: Colors.greenAccent,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(L10n.of(context).ui_close, style: const TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        );
      },
    );
  }

  Widget _buildInfoTile(String label, String value, ThemeData theme, {Color? valueColor}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label.toUpperCase(),
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.bold,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
              letterSpacing: 0.8,
            ),
          ),
          const SizedBox(height: 2),
          SelectableText(
            value,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: valueColor ?? theme.colorScheme.onSurface,
            ),
          ),
          const SizedBox(height: 4),
          Divider(color: theme.colorScheme.onSurface.withValues(alpha: 0.08)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Scaffold(
      // Requirement 2: An operation bar pops up at the bottom when multiple selections are made (decrypt/delete/select all/exit)
      bottomNavigationBar: _selectionMode ? _buildSelectionBar(theme, isDark) : null,
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: isDark
                ? [const Color(0xFF0B0F19), const Color(0xFF111827), const Color(0xFF030712)]
                : [theme.colorScheme.primaryContainer.withValues(alpha: 0.3), theme.colorScheme.surface, theme.colorScheme.surface],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
        ),
        child: SafeArea(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Column(
              children: [
              // Custom Header Bar
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Broken.arrow_left, size: 26),
                      onPressed: () => Navigator.pop(context),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      L10n.of(context).msgbb590f19,
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                        letterSpacing: 0.5,
                      ),
                    ),
                    const Spacer(),
                    // Upper right corner: Help entrance (original "activated" logo)
                    TextButton.icon(
                      onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => const VaultHelpScreen()),
                      ),
                      icon: Icon(
                        Broken.info_circle,
                        size: 18,
                        color: theme.colorScheme.onSurface.withValues(alpha: 0.75),
                      ),
                      label: Text(
                        L10n.of(context).vault_help,
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 13,
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.85),
                        ),
                      ),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        backgroundColor: theme.colorScheme.onSurface.withValues(alpha: 0.06),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              // Yellow uninstall warning (independent area, not the same card as security settings/backup recovery)
              _buildSecurityWarningBanner(theme, isDark),

              // Security Settings + Backup/Restore Collapse Group
              _buildSecuritySettings(theme, isDark),

              // Encryption settings entrance (in-place encryption management) - the style is consistent with the security settings button
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 6.0),
                child: Container(
                  margin: const EdgeInsets.fromLTRB(0, 2, 0, 2),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: theme.colorScheme.outline.withValues(alpha: 0.18),
                      width: 1,
                    ),
                    color: isDark ? Colors.white.withValues(alpha: 0.02) : Colors.black.withValues(alpha: 0.01),
                  ),
                  child: InkWell(
                    onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CryptSettingsScreen())),
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Flexible(
                            child: Text(
                              // Requirement 1: The button title displays "Configure Password" (the settings page AppBar is still "Encryption Settings")
                              L10n.of(context).vault_config_password,
                              textAlign: TextAlign.start,
                              style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 22,
                            color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

              // Search Box
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 10.0),
                child: TextField(
                  controller: _searchController,
                  decoration: InputDecoration(
                    hintText: L10n.of(context).ui_search_obfuscated,
                    prefixIcon: const Icon(Broken.search_normal),
                    suffixIcon: _searchController.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear_rounded),
                            onPressed: () {
                              _searchController.clear();
                              FocusScope.of(context).unfocus();
                            },
                          )
                        : null,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(16),
                      borderSide: BorderSide(color: theme.colorScheme.outline.withValues(alpha: 0.2)),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(16),
                      borderSide: BorderSide(color: theme.colorScheme.outline.withValues(alpha: 0.1)),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(16),
                      borderSide: BorderSide(color: theme.colorScheme.primary, width: 1.5),
                    ),
                    filled: true,
                    fillColor: isDark ? Colors.white.withValues(alpha: 0.02) : Colors.black.withValues(alpha: 0.01),
                    contentPadding: const EdgeInsets.symmetric(vertical: 0),
                  ),
                ),
              ),

              // Area 2: In-place encryption (mount point scanning + imported encrypted items)
              _buildCollapsibleSection(
                theme: theme,
                isDark: isDark,
                title: l10n.vault_inplace_encrypt,
                icon: Icons.lock_outline,
                color: Colors.teal,
                count: _inplaceItems.length,
                expanded: _inplaceExpanded,
                onToggle: () =>
                    setState(() => _inplaceExpanded = !_inplaceExpanded),
                body: _sectionBody(_isLoadingInPlace, _buildInPlaceFilesList(theme, isDark)),
                trailing: OutlinedAddButton(
                  tooltip: l10n.vault_import_files,
                  onPressed: () => _importFiles(presetMethod: 'inplace'),
                ),
              ),

              // Area 2.5: Remote encryption (ciphertext in backend, client decryption enumeration, read-only)
              _buildCollapsibleSection(
                theme: theme,
                isDark: isDark,
                title: l10n.vault_remote_encrypt,
                icon: Icons.cloud_outlined,
                color: Colors.blueAccent,
                count: _remoteCryptItems.length,
                expanded: _remoteCryptExpanded,
                onToggle: () =>
                    setState(() => _remoteCryptExpanded = !_remoteCryptExpanded),
                body: _sectionBody(_isLoadingRemote, _buildRemoteCryptFilesList(theme, isDark)),
                trailing: OutlinedAddButton(
                  tooltip: l10n.vault_link_remote_crypt,
                  onPressed: _linkRemoteCryptDir,
                ),
              ),

              // Area Three: Sandbox Encryption
              _buildCollapsibleSection(
                theme: theme,
                isDark: isDark,
                title: l10n.vault_sandbox_encrypt,
                icon: Icons.security,
                color: theme.colorScheme.primary,
                count: _filteredRecords.length,
                expanded: _sandboxExpanded,
                onToggle: () =>
                    setState(() => _sandboxExpanded = !_sandboxExpanded),
                body: _sectionBody(_isLoading, _buildFilesList(theme, isDark)),
                trailing: OutlinedAddButton(
                  tooltip: l10n.vault_import_files,
                  onPressed: () => _importFiles(presetMethod: 'sandbox'),
                ),
              ),

              const SizedBox(height: 24),
            ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSecuritySettings(ThemeData theme, bool isDark) {
    final l10n = L10n.of(context);
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Backup/Restore: Drop-down foldable title (centered display, shrink by default)
          _buildCollapsibleHeader(
            theme,
            title: l10n.vault_backup_restore,
            expanded: _backupExpanded,
            onTap: () => setState(() => _backupExpanded = !_backupExpanded),
          ),
          // Collapse content: Export backup/Import backup
          _buildCollapsibleBody(
            expanded: _backupExpanded,
            child: Column(
              children: [
                _buildSecurityNavTile(
                  theme,
                  icon: Broken.security_safe,
                  title: l10n.vault_export_backup,
                  subtitle: l10n.vault_export_backup_desc,
                  onTap: _exportBackup,
                ),
                _buildSecurityNavTile(
                  theme,
                  icon: Broken.import,
                  title: l10n.vault_import_backup,
                  subtitle: l10n.vault_import_backup_desc,
                  onTap: _importBackup,
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  /// Yellow uninstall warning: independent card area (no security settings/backup recovery card
  /// embedded), ⚠️ Pure display
  Widget _buildSecurityWarningBanner(ThemeData theme, bool isDark) {
    final l10n = L10n.of(context);
    const amber = Color(0xFFF5A623);
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: isDark ? amber.withValues(alpha: 0.16) : amber.withValues(alpha: 0.11),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: amber.withValues(alpha: 0.45), width: 1),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, color: amber, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              l10n.vault_uninstall_warning,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.4,
                fontWeight: FontWeight.w500,
                color: isDark ? const Color(0xFFFFD54F) : const Color(0xFF7A5B00),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Drop-down foldable title: left display + thin border + rotation arrow, click to
  /// expand/collapse.
  Widget _buildCollapsibleHeader(
    ThemeData theme, {
    required String title,
    required bool expanded,
    required VoidCallback onTap,
  }) {
    return Container(
      margin: const EdgeInsets.fromLTRB(0, 8, 0, 8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: theme.colorScheme.outline.withValues(alpha: 0.18),
          width: 1,
        ),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Text(
                  title,
                  textAlign: TextAlign.start,
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 6),
              AnimatedRotation(
                turns: expanded ? 0.5 : 0,
                duration: const Duration(milliseconds: 200),
                child: Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: 22,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                ),
              ),
          ],
        ),
      ),
      ),
    );
  }

  /// Folding area body: expand/collapse smooth animation
  Widget _buildCollapsibleBody({required bool expanded, required Widget child}) {
    return AnimatedCrossFade(
      firstChild: const SizedBox(width: double.infinity, height: 0),
      secondChild: child,
      crossFadeState: expanded ? CrossFadeState.showSecond : CrossFadeState.showFirst,
      duration: const Duration(milliseconds: 220),
      sizeCurve: Curves.easeInOut,
    );
  }

  Widget _buildSecurityNavTile(
    ThemeData theme, {
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return ListTile(
      leading: Icon(icon, size: 24, color: theme.colorScheme.primary),
      title: Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
      subtitle: Text(
        subtitle,
        style: TextStyle(fontSize: 12.5, color: theme.colorScheme.onSurface.withValues(alpha: 0.55)),
      ),
      trailing: Icon(
        Icons.chevron_right_rounded,
        color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
      ),
      onTap: onTap,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
    );
  }

  /// Collapsible area: title button + quantity subscript + expanded/collapsed text
  Widget _buildCollapsibleSection({
    required ThemeData theme,
    required bool isDark,
    required String title,
    required IconData icon,
    required Color color,
    required int count,
    required bool expanded,
    required VoidCallback onToggle,
    required Widget body,
    Widget? trailing,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 6.0),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: theme.colorScheme.outline.withValues(alpha: 0.18)),
          color: isDark ? Colors.white.withValues(alpha: 0.02) : Colors.black.withValues(alpha: 0.01),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: onToggle,
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                child: Row(
                  children: [
                    Icon(icon, size: 18, color: color),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: color.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '$count',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: color,
                        ),
                      ),
                    ),
                    if (trailing != null) ...[
                      const SizedBox(width: 4),
                      trailing,
                    ],
                    const SizedBox(width: 6),
                    Icon(
                      expanded ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                      size: 22,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                    ),
                  ],
                ),
              ),
            ),
            if (expanded) body,
          ],
        ),
      ),
    );
  }

  /// Area text: Display a small circle when loading, otherwise display a list
  Widget _sectionBody(bool loading, Widget child) {
    if (!loading) return child;
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: 20),
      child: Center(
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      ),
    );
  }

  /// Prompt when the area is empty
  Widget _buildEmptyHint(ThemeData theme, String text) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Center(
        child: Text(
          text,
          style: TextStyle(fontSize: 12.5, color: theme.colorScheme.onSurface.withValues(alpha: 0.45)),
        ),
      ),
    );
  }

  Widget _buildFilesList(ThemeData theme, bool isDark) {
    if (_filteredRecords.isEmpty) {
      return _buildEmptyHint(theme, L10n.of(context).vault_no_files);
    }
    return ListView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: _filteredRecords.length,
      padding: const EdgeInsets.only(bottom: 12, left: 12, right: 12),
      itemBuilder: (context, index) {
        final rec = _filteredRecords[index];
        final fileIcon = rec.isFolder
            ? FileUtils.getFolderIcon(context.watch<FileManagerProvider>().folderIconOption)
            : FileUtils.getIconForFile(rec.originalName);
        final fileColor = rec.isFolder
            ? theme.colorScheme.primary
            : FileUtils.getColorForFile(rec.originalName, context);

        final selected = _selectedSandbox.contains(rec.scrambledPath);
        return Container(
          margin: const EdgeInsets.symmetric(vertical: 5.0),
          decoration: BoxDecoration(
            color: selected
                ? theme.colorScheme.primary.withValues(alpha: 0.12)
                : (isDark ? Colors.white.withValues(alpha: 0.02) : Colors.black.withValues(alpha: 0.01)),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: selected
                  ? theme.colorScheme.primary.withValues(alpha: 0.6)
                  : theme.colorScheme.outline.withValues(alpha: 0.05),
              width: selected ? 1.6 : 1.2,
            ),
          ),
          child: ListTile(
            onTap: () => _selectionMode
                ? _toggleSandboxSelection(rec.scrambledPath)
                : _previewFile(rec),
            onLongPress: () => _enterSelection(sandboxPath: rec.scrambledPath),
            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            leading: _selectionMode
                ? SizedBox(
                    width: 48,
                    height: 48,
                    child: Center(
                      child: Icon(
                        selected
                            ? Icons.check_circle_rounded
                            : Icons.radio_button_unchecked_rounded,
                        color: selected
                            ? theme.colorScheme.primary
                            : theme.colorScheme.onSurface.withValues(alpha: 0.3),
                        size: 26,
                      ),
                    ),
                  )
                : Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: fileColor.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: !rec.isFolder && FileUtils.isArchive(rec.originalName)
                        ? ArchiveTypeIcon(label: FileUtils.getArchiveTypeLabel(rec.originalName), color: fileColor, iconScale: 24 / 28)
                        : Icon(
                            fileIcon,
                            color: fileColor,
                            size: 24,
                          ),
                  ),
            title: Text(
              rec.originalName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 14.5,
              ),
            ),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 4.0),
              child: Row(
                children: [
                  Text(
                    rec.isFolder ? L10n.of(context).msg1f4c1042 : FileUtils.formatBytes(rec.size, 1),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    width: 4,
                    height: 4,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.3),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(
                    Broken.lock,
                    size: 13,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    L10n.of(context).vault_badge_sandbox,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: theme.colorScheme.primary,
                    ),
                  ),
                ],
              ),
            ),
            trailing: PopupMenuButton<String>(
              icon: Icon(
                Icons.more_vert_rounded,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
              ),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              onSelected: (val) {
                if (val == 'unlock') {
                  _unlockFile(rec);
                } else if (val == 'info') {
                  _showInfoDialog(rec);
                } else if (val == 'config') {
                  _chooseProfileFor(rec.scrambledPath, isSandbox: true);
                } else if (val == 'delete') {
                  _deletePermanently(rec);
                }
              },
              itemBuilder: (context) => [
                PopupMenuItem(
                  value: 'unlock',
                  child: Row(
                    children: [
                      const Icon(Broken.unlock, size: 18),
                      const SizedBox(width: 10),
                      Text(L10n.of(context).ui_restore_unhide, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'config',
                  child: Row(
                    children: [
                      const Icon(Icons.key_outlined, size: 18),
                      const SizedBox(width: 10),
                      Text(L10n.of(context).crypt_profile_action_config, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                    ],
                  ),
                ),
                const PopupMenuDivider(),
                PopupMenuItem(
                  value: 'delete',
                  child: Row(
                    children: [
                      Icon(Broken.trash, size: 18, color: theme.colorScheme.error),
                      const SizedBox(width: 10),
                      Text(
                        L10n.of(context).msg96d2b75f,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: theme.colorScheme.error,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// In-place encryption area display items: Mount point scan items ∪ Imported encrypted items
  /// (deduplication based on physical path)
  List<_InPlaceItem> get _inplaceItems {
    final items = <_InPlaceItem>[];
    final seen = <String>{};
    for (final f in _inPlaceFiles) {
      if (_removedInPlace.contains(f.physicalPath)) continue;
      if (seen.add(f.physicalPath)) {
        items.add(_InPlaceItem(
          name: f.name,
          path: f.physicalPath,
          displayPath: f.virtualPath,
          isDirectory: f.isDirectory,
          size: f.size,
          modified: f.modified,
          isRemote: f.physicalPath.startsWith('cryptremote://'),
        ));
      }
    }
    for (final e in _encryptedImports) {
      if (_removedInPlace.contains(e.path)) continue;
      if (seen.add(e.path)) {
        items.add(_InPlaceItem(
          name: _importDecryptedNames[e.path] ?? e.name,
          path: e.path,
          displayPath: e.path,
          isDirectory: e.isDirectory,
          size: e.size,
          modified: e.modified,
          fromImport: true,
        ));
      }
    }
    return items;
  }

  /// Remote encryption zone display items (cryptremote:// entries, read-only)
  List<_InPlaceItem> get _remoteCryptItems {
    final items = <_InPlaceItem>[];
    final seen = <String>{};
    for (final f in _remoteCryptFiles) {
      if (seen.add(f.physicalPath)) {
        items.add(_InPlaceItem(
          name: f.name,
          path: f.physicalPath,
          displayPath: f.virtualPath,
          isDirectory: f.isDirectory,
          size: f.size,
          modified: f.modified,
          isRemote: true,
        ));
      }
    }
    return items;
  }

  /// Construct "encrypted files in place" area list (menu: Browse / Decrypt)
  Widget _buildInPlaceFilesList(ThemeData theme, bool isDark,
      {List<_InPlaceItem>? itemsOverride, bool allowSelection = true}) {
    final l10n = L10n.of(context);
    final items = itemsOverride ?? _inplaceItems;
    if (items.isEmpty) return _buildEmptyHint(theme, l10n.vault_no_files);
    return ListView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: items.length,
      padding: const EdgeInsets.only(bottom: 12, left: 12, right: 12),
      itemBuilder: (context, index) {
        final item = items[index];
        final fileIcon = item.isDirectory
            ? FileUtils.getFolderIcon(context.watch<FileManagerProvider>().folderIconOption)
            : FileUtils.getIconForFile(item.name);
        final fileColor = item.isDirectory
            ? Colors.teal
            : FileUtils.getColorForFile(item.name, context);

        final selected = _selectedInPlace.contains(item.path);
        return Container(
          margin: const EdgeInsets.symmetric(vertical: 5.0),
          decoration: BoxDecoration(
            color: selected
                ? Colors.teal.withValues(alpha: 0.16)
                : (isDark ? Colors.teal.withValues(alpha: 0.05) : Colors.teal.withValues(alpha: 0.03)),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: selected ? Colors.teal.withValues(alpha: 0.7) : Colors.teal.withValues(alpha: 0.2),
              width: selected ? 1.6 : 1.2,
            ),
          ),
          child: ListTile(
            onTap: () {
              if (allowSelection && _selectionMode) {
                _toggleInPlaceSelection(item.path);
              } else if (item.isRemote && !item.isDirectory) {
                // Remote encrypted files: streaming decryption playback/viewing
                context.read<FileManagerProvider>().openFile(context, item.path);
              } else {
                _browseTo(item.path, isDirectory: item.isDirectory);
              }
            },
            onLongPress: allowSelection ? () => _enterSelection(inplacePath: item.path) : null,
            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            leading: allowSelection && _selectionMode
                ? SizedBox(
                    width: 48,
                    height: 48,
                    child: Center(
                      child: Icon(
                        selected
                            ? Icons.check_circle_rounded
                            : Icons.radio_button_unchecked_rounded,
                        color: selected
                            ? Colors.teal
                            : theme.colorScheme.onSurface.withValues(alpha: 0.3),
                        size: 26,
                      ),
                    ),
                  )
                : Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: fileColor.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Icon(fileIcon, color: fileColor, size: 26),
                  ),
            title: Row(
              children: [
                Expanded(
                  child: Text(
                    item.name,
                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14.5),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: Colors.teal.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    l10n.vault_badge_inplace,
                    style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.teal),
                  ),
                ),
              ],
            ),
            subtitle: Text(
              item.isDirectory
                  ? '${l10n.vault_item_folder} · ${item.displayPath}'
                  : '${_formatSize(item.size)} · ${item.displayPath}',
              style: TextStyle(fontSize: 11.5, color: theme.colorScheme.onSurface.withValues(alpha: 0.5)),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: PopupMenuButton<String>(
              icon: Icon(Icons.more_vert, color: theme.colorScheme.onSurface.withValues(alpha: 0.5)),
              onSelected: (value) {
                if (value == 'browse') {
                  _browseTo(item.path, isDirectory: item.isDirectory);
                } else if (value == 'decrypt') {
                  _decryptPath(path: item.path, isDirectory: item.isDirectory);
                } else if (value == 'config') {
                  _chooseProfileFor(item.path);
                } else if (value == 'remove') {
                  _removeFromInPlaceList(item.path);
                } else if (value == 'unlink') {
                  _unlinkRemoteCrypt(item.path);
                } else if (value == 'encryptNew') {
                  _encryptNewFilesInPlace(item);
                }
              },
              itemBuilder: (context) {
                // Remote encryption entry: v1 read-only → "Browse" (directory)/"Disassociate" only
                if (item.isRemote) {
                  return [
                    if (item.isDirectory)
                      PopupMenuItem(
                        value: 'browse',
                        child: Row(
                          children: [
                            const Icon(Icons.folder_open, size: 18),
                            const SizedBox(width: 10),
                            Text(l10n.crypt_action_browse, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                          ],
                        ),
                      ),
                    PopupMenuItem(
                      value: 'unlink',
                      child: Row(
                        children: [
                          const Icon(Icons.link_off, size: 18),
                          const SizedBox(width: 10),
                          Text(l10n.vault_unlink_remote_crypt, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                        ],
                      ),
                    ),
                  ];
                }
                return [
                  PopupMenuItem(
                    value: 'browse',
                    child: Row(
                      children: [
                        const Icon(Icons.folder_open, size: 18),
                        const SizedBox(width: 10),
                        Text(l10n.crypt_action_browse, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'decrypt',
                    child: Row(
                      children: [
                        const Icon(Icons.lock_open, size: 18),
                        const SizedBox(width: 10),
                        Text(l10n.crypt_action_decrypt, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                      ],
                    ),
                  ),
                  // "Encrypted new files" is only meaningful for directories: after in-place encryption and name change, cameras/others
                  // The application will create a new plaintext directory with the same name to continue writing, and new entries need to be merged into this ciphertext directory.
                  if (item.isDirectory)
                    PopupMenuItem(
                      value: 'encryptNew',
                      child: Row(
                        children: [
                          const Icon(Icons.note_add_outlined, size: 18),
                          const SizedBox(width: 10),
                          Text(l10n.vault_encrypt_new_files, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                        ],
                      ),
                    ),
                  PopupMenuItem(
                    value: 'config',
                    child: Row(
                      children: [
                        const Icon(Icons.key_outlined, size: 18),
                        const SizedBox(width: 10),
                        Text(l10n.crypt_profile_action_config, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'remove',
                    child: Row(
                      children: [
                        const Icon(Icons.remove_circle_outline, size: 18),
                        const SizedBox(width: 10),
                        Text(l10n.vault_remove_from_list, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                      ],
                    ),
                  ),
                ];
              },
            ),
          ),
        );
      },
    );
  }

  /// Remote encrypted zone list (read-only: Browse/Stream/Disassociate). Reuse in-place encryption
  /// tiles.
  Widget _buildRemoteCryptFilesList(ThemeData theme, bool isDark) =>
      _buildInPlaceFilesList(theme, isDark,
          itemsOverride: _remoteCryptItems, allowSelection: false);

  /// Select the encryption profile that a path should use (bind and persist)
  ///
  /// The key cannot be deduced from the ciphertext, so "which password is used for this document"
  /// must be recorded explicitly. After binding, the file will be used for browsing page display,
  /// decryption, and opening; unbound paths will fall back to the current default file.
  Future<void> _chooseProfileFor(String path, {bool isSandbox = false}) async {
    final l10n = L10n.of(context);
    final profiles = await CryptProfileService.instance.loadProfiles();
    if (!mounted) return;
    if (profiles.isEmpty) {
      _toast(l10n.crypt_profile_empty);
      return;
    }

    final bindings = await CryptProfileService.instance.loadBindings();
    final currentId = CryptProfileService.matchBindingId(bindings, path);

    final picked = await showModalBottomSheet<CryptProfile>(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 6),
              child: Text(
                l10n.crypt_profile_select_title,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: profiles.length,
                itemBuilder: (context, index) {
                  final p = profiles[index];
                  return RadioListTile<String>(
                    value: p.id,
                    groupValue: currentId,
                    title: Text(p.name),
                    subtitle: Text(
                      '${p.filenameEncoding.name}${p.encryptedSuffix.isEmpty ? '' : ' · ${p.encryptedSuffix}'}',
                      style: const TextStyle(fontSize: 12),
                    ),
                    onChanged: (_) => Navigator.pop(ctx, p),
                  );
                },
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;

    // Only one key is hung in the entire sandbox: switching will affect all files in the sandbox and must be confirmed again.
    if (isSandbox) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(l10n.crypt_profile_sandbox_title),
          content: Text(l10n.crypt_profile_sandbox_message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(l10n.ui_cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(l10n.ui_confirm),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }

    await CryptProfileService.instance.bindPath(path, picked.id);
    await _loadInPlaceEncryptedFiles();
    await _loadVaultData();
    await _refreshBrowser();
    if (mounted) _toast(l10n.crypt_profile_bound_done);
  }

  /// Jump to the browsing page to view the specified file/folder
  ///
  /// It is consistent with the export backup "open file location": first set the jump, and then
  /// popUntil to return to the home page.
  void _browseTo(String path, {bool isDirectory = false}) {
    // Remote encryption item: Enter the main browsing page (completely consistent with the main browsing page capabilities: rename/delete/new/streaming/encryption/decryption)
    if (path.startsWith('cryptremote://')) {
      final target = isDirectory ? path : _remoteCryptParent(path);
      final provider = context.read<FileManagerProvider>();
      provider.setPendingBrowseNavigation(target, [path]);
      Navigator.of(context).popUntil((route) => route.isFirst);
      return;
    }
    final provider = context.read<FileManagerProvider>();
    final targetDir = Directory(path).existsSync() ? path : p.dirname(path);
    provider.setPendingBrowseNavigation(targetDir, [path]);
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  /// The parent directory of the remote encrypted virtual path (`cryptremote://conn|/a/b/c` →
  /// `cryptremote://conn|/a/b`)
  String _remoteCryptParent(String virtualPath) {
    final idx = virtualPath.indexOf('|');
    if (idx < 0) return virtualPath;
    final prefix = virtualPath.substring(0, idx + 1);
    final serverPath = virtualPath.substring(idx + 1);
    final parts = serverPath.split('/')..removeWhere((s) => s.isEmpty);
    if (parts.isEmpty) return virtualPath;
    parts.removeLast();
    return '$prefix/${parts.join('/')}';
  }

  /// Only hides this entry from the "Encrypted in place files" list, without deleting the encrypted
  /// in place files themselves on disk.
  ///
  /// Persist to the removed collection to prevent the ciphertext from appearing in the list again
  /// after the mount point is rescanned.
  Future<void> _removeFromInPlaceList(String path) async {
    if (!mounted) return;
    try {
      await VaultImportStore.markRemoved(path);
    } catch (e) {
      debugPrint('[vault] Tag removal failed: $e');
    }
    if (!mounted) return;
    final l10n = L10n.of(context);
    setState(() {
      _removedInPlace.add(path);
      _selectedInPlace.remove(path);
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(l10n.vault_removed_from_list), behavior: SnackBarBehavior.floating),
    );
  }

  /// Decrypt rclone/OpenList encrypted files/folders
  ///
  /// First try to use the master password and salt configured in "Encryption Settings"; if the
  /// decryption fails (the password/salt does not match), an input box will pop up allowing the
  /// user to refill the password and salt and try again.
  Future<void> _decryptPath({
    required String path,
    required bool isDirectory,
  }) async {
    // Requirement 5: Go through the safe session gate before decryption
    if (!await requireVaultSessionUnlock(context)) return;
    final l10n = L10n.of(context);
    final navigator = Navigator.of(context);
    final scaffoldMessenger = ScaffoldMessenger.of(context);

    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.vault_decrypt_confirm_title),
        content: Text(l10n.vault_decrypt_confirm_desc(p.basename(path))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l10n.ui_cancel)),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(l10n.vault_decrypt_action)),
        ],
      ),
    );
    if (confirm != true) return;

    final ctl = CryptProgressController();
    var loadingShown = false;
    void showLoading() {
      if (loadingShown) return;
      loadingShown = true;
      final isDark = Theme.of(context).brightness == Brightness.dark;
      navigator.push(
        PageRouteBuilder(
          opaque: false,
          barrierDismissible: false,
          pageBuilder: (_, _, _) => ValueListenableBuilder<CryptProgressData?>(
            valueListenable: ctl.notifier,
            builder: (_, v, _) => ColoredBox(
              color: isDark ? Colors.black54 : Colors.black26,
              child: Center(
                child: CryptProgressDialog(message: l10n.vault_decrypting, progress: v),
              ),
            ),
          ),
        ),
      );
    }

    void hideLoading() {
      if (!loadingShown) return;
      loadingShown = false;
      navigator.pop();
    }

    Object? firstError;
    try {
      showLoading();
      final mount = await _resolveCryptMountForPath(path);
      if (mount == null) {
        // The master password has not been configured in the encryption settings → Guide to the settings page without popping up the inline input box
        hideLoading();
        _showNeedPasswordDialog(l10n);
        return;
      }

      try {
        final ops = CryptOperations(mount);
        if (isDirectory) {
          await ops.decryptDirectory(
            path,
            onProgress: ctl.onOverall,
            onFileProgress: ctl.onFile,
          );
        } else {
          await ops.decryptFile(path, onFileProgress: ctl.onFile);
        }
        await _afterDecrypt(path);
        if (mounted) {
          hideLoading();
          scaffoldMessenger.showSnackBar(
            SnackBar(content: Text(l10n.vault_decrypt_success)),
          );
        }
        return;
      } catch (e) {
        firstError = e;
      }

      // The master password has been configured but the password/salt does not match → it prompts "wrong password" and is directed to the encryption settings for reconfiguration.
      hideLoading();
      _showWrongPasswordDialog(l10n);
    } catch (e) {
      if (mounted) {
        hideLoading();
        scaffoldMessenger.showSnackBar(
          SnackBar(content: Text(l10n.vault_decrypt_failed('${firstError ?? e}'))),
        );
      }
    } finally {
      ctl.dispose();
    }
  }

  /// "Encrypted new files": Merge new entries in the plaintext directory with the same name into
  /// this ciphertext directory.
  ///
  /// See the method document of `CryptOperations.mergeNewFilesIntoEncryptedDir` for the scenario:
  /// In-place encryption will replace the directory name with the ciphertext name ⇒ The
  /// camera/other applications cannot find the original path, **Create a new plaintext directory
  /// with the same name** and continue writing ⇒ The new file will always be plaintext; and
  /// "Execute in-place encryption again" will directly throw an exception because the target of
  /// rename (the existing ciphertext directory) does not have the same name check. Only "merge" is
  /// done here, and the directory name is not changed in one step.
  Future<void> _encryptNewFilesInPlace(_InPlaceItem item) async {
    // Encryption is a "protection direction" operation, but the safe session gate (the gate only guards plaintext exit).
    final l10n = L10n.of(context);
    final navigator = Navigator.of(context);
    final scaffoldMessenger = ScaffoldMessenger.of(context);

    final ctl = CryptProgressController();
    var loadingShown = false;
    void showLoading() {
      if (loadingShown) return;
      loadingShown = true;
      final isDark = Theme.of(context).brightness == Brightness.dark;
      navigator.push(
        PageRouteBuilder(
          opaque: false,
          barrierDismissible: false,
          pageBuilder: (_, _, _) => ValueListenableBuilder<CryptProgressData?>(
            valueListenable: ctl.notifier,
            builder: (_, v, _) => ColoredBox(
              color: isDark ? Colors.black54 : Colors.black26,
              child: Center(
                child: CryptProgressDialog(
                  message: l10n.vault_encrypting,
                  progress: v,
                ),
              ),
            ),
          ),
        ),
      );
    }

    void hideLoading() {
      if (!loadingShown) return;
      loadingShown = false;
      navigator.pop();
    }

    Object? firstError;
    try {
      showLoading();
      final mount = await _resolveCryptMountForPath(item.path);
      if (mount == null) {
        // Master password has not been configured in encryption settings → Directed to settings page
        hideLoading();
        _showNeedPasswordDialog(l10n);
        return;
      }

      try {
        final merged = await CryptOperations(mount).mergeNewFilesIntoEncryptedDir(
          item.path,
          onProgress: ctl.onOverall,
          onFileProgress: ctl.onFile,
        );
        await _loadInPlaceEncryptedFiles();
        if (mounted) {
          hideLoading();
          scaffoldMessenger.showSnackBar(
            SnackBar(
              content: Text(merged > 0
                  ? l10n.vault_encrypt_new_files_done
                  : l10n.vault_encrypt_new_files_none),
            ),
          );
        }
        return;
      } catch (e) {
        firstError = e;
      }

      // The mount point is parsed successfully but still fails → Most likely the password/salt does not match, boot to encryption settings
      hideLoading();
      _showWrongPasswordDialog(l10n);
    } catch (e) {
      if (mounted) {
        hideLoading();
        scaffoldMessenger.showSnackBar(
          SnackBar(
            content: Text(l10n.crypt_encrypt_failed('${firstError ?? e}')),
          ),
        );
      }
    } finally {
      ctl.dispose();
    }
  }
  /// After successful decryption: remove from the import list and refresh each area
  Future<void> _afterDecrypt(String path) async {
    await VaultImportStore.remove(path);
    await _loadImportEntries();
    await _loadInPlaceEncryptedFiles();
    // Synchronously refresh the browsing page: after decryption, the file name on the disk has been changed back to the normal file name.
    // The browsing page cache will still display the ciphertext name without reloading (the application needs to be restarted to update).
    await _refreshBrowser();
  }

  // ===================== Requirement 2: Multi-select operation =====================

  /// Multi-select operation bar at the bottom: Exit/Selected quantity/Select all/Decrypt/Delete
  Widget _buildSelectionBar(ThemeData theme, bool isDark) {
    final l10n = L10n.of(context);
    return Material(
      color: isDark ? const Color(0xFF111827) : theme.colorScheme.surface,
      elevation: 8,
      child: SafeArea(
        top: false,
        child: Container(
          height: 60,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.close_rounded),
                tooltip: l10n.ui_cancel,
                onPressed: _exitSelection,
              ),
              Expanded(
                child: Text(
                  l10n.prop_items_selected(_selectionCount),
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton(
                icon: const Icon(Icons.select_all_rounded),
                tooltip: l10n.ui_select_all,
                onPressed: _selectAllVisible,
              ),
              const SizedBox(width: 4),
              FilledButton.tonalIcon(
                onPressed: _decryptSelected,
                icon: const Icon(Icons.lock_open_rounded, size: 18),
                label: Text(l10n.vault_decrypt_action),
              ),
              const SizedBox(width: 6),
              FilledButton.icon(
                onPressed: _deleteSelected,
                style: FilledButton.styleFrom(
                  backgroundColor: theme.colorScheme.error,
                  foregroundColor: theme.colorScheme.onError,
                ),
                icon: const Icon(Broken.trash, size: 18),
                label: Text(l10n.ui_delete),
              ),
              const SizedBox(width: 6),
            ],
          ),
        ),
      ),
    );
  }

  /// Batch decryption: sandbox entries are restored to their original locations; in-place encrypted
  /// entries are decrypted in-place.
  Future<void> _decryptSelected() async {
    if (!await requireVaultSessionUnlock(context)) return;
    if (!mounted) return;
    final l10n = L10n.of(context);
    final sandboxRecs = _records
        .where((r) => _selectedSandbox.contains(r.scrambledPath))
        .toList();
    final inplaceItems =
        _inplaceItems.where((i) => _selectedInPlace.contains(i.path)).toList();
    final total = sandboxRecs.length + inplaceItems.length;
    if (total == 0) return;

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.vault_decrypt_action),
        content: Text(l10n.prop_items_selected(total)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.ui_cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.ui_confirm),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;

    final ctl = CryptProgressController();
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => ValueListenableBuilder<CryptProgressData?>(
        valueListenable: ctl.notifier,
        builder: (_, v, __) =>
            CryptProgressDialog(message: l10n.vault_decrypting, progress: v),
      ),
    );

    var fail = 0;
    for (var i = 0; i < sandboxRecs.length; i++) {
      final rec = sandboxRecs[i];
      ctl.setOverall(i / total);
      try {
        final originalPath = await _resolveCryptRestorePath(rec);
        await VaultCryptService.instance.decryptFromSandbox(
          sandboxPath: rec.scrambledPath,
          originalPath: originalPath,
          onProgress: (done, cnt) =>
              ctl.setOverall((i + done / cnt) / total),
          onFileProgress: ctl.onFile,
        );
      } catch (e) {
        debugPrint('[vault] Batch decryption (sandbox) failed ${rec.scrambledPath}: $e');
        fail++;
      }
    }
    for (var j = 0; j < inplaceItems.length; j++) {
      final item = inplaceItems[j];
      ctl.setOverall((sandboxRecs.length + j) / total);
      try {
        final mount = await _resolveCryptMountForPath(item.path);
        if (mount == null) {
          fail++;
          continue;
        }
        final ops = CryptOperations(mount);
        if (item.isDirectory) {
          await ops.decryptDirectory(
            item.path,
            onProgress: (done, cnt) => ctl.setOverall(
                (sandboxRecs.length + j + done / cnt) / total),
            onFileProgress: ctl.onFile,
          );
        } else {
          await ops.decryptFile(item.path, onFileProgress: ctl.onFile);
        }
        await VaultImportStore.remove(item.path);
      } catch (e) {
        debugPrint('[vault] Batch decryption (in-place) failed ${item.path}: $e');
        fail++;
      }
    }

    ctl.setOverall(1.0);
    if (mounted) Navigator.of(context).pop(); // Turn off progress overlay
    ctl.dispose();
    _exitSelection();
    await _loadVaultData();
    await _loadImportEntries();
    await _loadInPlaceEncryptedFiles();
    await _refreshBrowser();
    if (mounted) {
      _toast(fail == 0
          ? l10n.vault_decrypt_success
          : l10n.vault_decrypt_failed('$fail/$total'));
    }
  }

  /// Batch permanent deletion (sandbox ciphertext/encrypted entities in place)
  Future<void> _deleteSelected() async {
    if (!await requireVaultSessionUnlock(context)) return;
    if (!mounted) return;
    final l10n = L10n.of(context);
    final sandboxRecs = _records
        .where((r) => _selectedSandbox.contains(r.scrambledPath))
        .toList();
    final inplaceItems =
        _inplaceItems.where((i) => _selectedInPlace.contains(i.path)).toList();
    final total = sandboxRecs.length + inplaceItems.length;
    if (total == 0) return;

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.msg_permanent_delete),
        content: Text(l10n.ui_delete_items_confirm(total)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.ui_cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(ctx).colorScheme.error,
            ),
            child: Text(l10n.ui_delete),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;

    var fail = 0;
    for (final rec in sandboxRecs) {
      try {
        await _deleteSandboxRecord(rec);
      } catch (e) {
        debugPrint('[vault] Batch deletion (sandbox) failed ${rec.scrambledPath}: $e');
        fail++;
      }
    }
    for (final item in inplaceItems) {
      try {
        await _deleteInPlaceItem(item);
      } catch (e) {
        debugPrint('[vault] Batch deletion (in situ) failed ${item.path}: $e');
        fail++;
      }
    }

    _exitSelection();
    await _loadVaultData();
    await _loadImportEntries();
    await _loadInPlaceEncryptedFiles();
    await _refreshBrowser();
    if (mounted) {
      _toast(fail == 0
          ? l10n.msg_file_deleted
          : l10n.msg_delete_failed('$fail/$total'));
    }
  }

  /// Remove individual sandboxed ciphertext entities and clean source maps
  Future<void> _deleteSandboxRecord(VaultFileRecord record) async {
    final file = File(record.scrambledPath);
    if (await file.exists()) {
      await file.delete();
    } else {
      final dir = Directory(record.scrambledPath);
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    }
    await VaultCryptService.instance.removeSandboxOrigin(record.scrambledPath);
  }

  /// Remove individual in-place encryption entities and clean import inventory records
  Future<void> _deleteInPlaceItem(_InPlaceItem item) async {
    final type = FileSystemEntity.typeSync(item.path);
    if (type == FileSystemEntityType.directory) {
      await Directory(item.path).delete(recursive: true);
    } else if (type == FileSystemEntityType.file) {
      await File(item.path).delete();
    }
    await VaultImportStore.remove(item.path);
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}

/// Unified display items in the "Encrypted files in place" area
///
/// Used to merge two sources into the same list:
/// - Encrypted entries scanned from the mount point directory
/// - Entries identified as encrypted (rclone/OpenList) when imported by the user
class _InPlaceItem {
  /// display name
  final String name;

  /// Physical path (the path that actually exists on the disk, used for browsing/decryption)
  final String path;

  /// Subtitle display path (scanned items use the decrypted virtual path, imported items use the
  /// original path)
  final String displayPath;

  final bool isDirectory;
  final int size;
  final DateTime modified;

  /// Is it from an import manifest (not a mount point scan)
  final bool fromImport;

  /// Whether it is a **remote encryption** entry (path is in the form of `cryptremote://...`, v1 is
  /// read-only)
  final bool isRemote;

  _InPlaceItem({
    required this.name,
    required this.path,
    required this.displayPath,
    required this.isDirectory,
    this.size = 0,
    DateTime? modified,
    this.fromImport = false,
    this.isRemote = false,
  }) : modified = modified ?? DateTime.now();
}
