import 'dart:io';
import 'dart:isolate';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:path/path.dart' as p;
import '../../core/icon_fonts/broken_icons.dart';
import '../../providers/file_manager_provider.dart';
import '../../providers/media_provider.dart';
import '../../models/file_item_model.dart';
import '../widgets/file_item.dart';
import '../widgets/folder_item.dart';
import '../widgets/file_action_dialogs.dart';
import '../widgets/selection_action_bar.dart';
import '../widgets/progress_overlay.dart';
import '../widgets/create_archive_dialog.dart';
import '../widgets/bulk_crypt_actions.dart';
import '../../services/crypt/vault_crypt_service.dart';
import '../screens/vault_session_unlock_dialog.dart';
import '../screens/crypt_mount_edit_screen.dart';
import '../../services/folder_share_service.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'app_clone_manager_screen.dart';
import '../widgets/crypt_progress_dialog.dart';

class AllRecentFilesScreen extends StatefulWidget {
  final Function(int)? onNavigateTab;
  const AllRecentFilesScreen({super.key, this.onNavigateTab});

  @override
  State<AllRecentFilesScreen> createState() => _AllRecentFilesScreenState();
}

class _AllRecentFilesScreenState extends State<AllRecentFilesScreen> {
  List<FileItemModel> _recentFiles = [];
  bool _isLoading = true;

  /// Is the full scan still being performed in the background isolate (the "Loading" tail is
  /// displayed at the bottom of the list).
  bool _backgroundScanning = false;
  Isolate? _scanIsolate;
  ReceivePort? _scanPort;

  /// Cached Provider reference (the value is assigned after the listener registration is
  /// successful).
  ///
  /// ⚠️`dispose()` must not go out of `context.read<...>()`: At this time, the Element has been
  /// defunct (`_widget == null`). If the provider cannot find the ancestor, it will evaluate
  /// `context.widget.runtimeType` and throw `ProviderNotFoundException`, and the evaluation itself
  /// will first explode into "Null check operator used on a null value" (provider 6.1.5
  /// `provider.dart:377`). This page originally used try/catch to swallow this exception, so no
  /// evidence collection report was left, but the logout behavior has actually never taken effect
  /// (listener leak).
  FileManagerProvider? _fileManagerProvider;

  bool get _isSelectionMode {
    try {
      return context.read<FileManagerProvider>().selectedPaths.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  Set<String> get _selectedPaths {
    try {
      return context.read<FileManagerProvider>().selectedPaths;
    } catch (_) {
      return {};
    }
  }

  @override
  void initState() {
    super.initState();
    // Clear possible remaining global selection status
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // dispose may be executed before this callback (return immediately after entering the page) → mounted must be determined first.
      // Otherwise, the listener will be registered on the destroyed State: the listener will be leaked and cannot be deregistered later.
      if (!mounted) return;
      try {
        final provider = context.read<FileManagerProvider>();
        _fileManagerProvider = provider;
        provider.clearSelection();
        // Monitor the selection status changes and refresh the list when the selection is cleared (the operation is completed)
        provider.addListener(_onProviderChanged);
      } catch (_) {}
    });
    _loadRecentFiles();
  }

  bool _wasSelectionMode = false;

  void _onProviderChanged() {
    if (!mounted) return;
    final provider = _fileManagerProvider;
    if (provider == null) return;
    final isSelection = provider.selectedPaths.isNotEmpty;
    // When exiting from selection mode (operation completes), refresh the recent files list
    if (_wasSelectionMode && !isSelection) {
      _loadRecentFiles();
    }
    _wasSelectionMode = isSelection;
  }

  @override
  void dispose() {
    // Unregister with cached reference (the context is invalid when dispose, context.read will throw NPE).
    // It is null when the registration is not successful, and removeListener will naturally skip it.
    _cancelBackgroundScan();
    _fileManagerProvider?.removeListener(_onProviderChanged);
    super.dispose();
  }

  /// Terminate background full scan (called when re-entering/refreshing/leaving the page).
  void _cancelBackgroundScan() {
    _scanIsolate?.kill(priority: Isolate.immediate);
    _scanIsolate = null;
    _scanPort?.close();
    _scanPort = null;
    _backgroundScanning = false;
  }

  /// Progressive loading (Issue #83 User feedback: It takes several minutes to open "Recent Files"
  /// on Mi 9T, like it is stuck).
  ///
  /// * **Phase 1 (Quick Batch)**: Directly reuse the category list that has been scanned by MediaProvider
  /// (Download/Documents/Compressed Package/Installation Package/Audio), the screen will be displayed immediately after the stat is divided into blocks - the user will be immediately
  /// See the most relevant content “recently”;
  /// * **Second stage (full background)**: The complete scan is executed in an independent isolate, in batches
  /// The results are returned in a streaming manner, and the list is merged and refreshed after each batch arrives - the old implementation combines "full enumeration + full
  /// stat" are all run in the main isolate and await to the end at one time. The old device will have a blank screen for several minutes.
  Future<void> _loadRecentFiles() async {
    _cancelBackgroundScan();
    if (!mounted) return;
    setState(() => _isLoading = _recentFiles.isEmpty);

    // ——The first stage: rapid batching of classified lists——
    try {
      final quick = await _scanQuickBatch();
      if (mounted && quick.isNotEmpty) {
        setState(() {
          _recentFiles = quick;
          _isLoading = false;
          _backgroundScanning = true;
        });
      }
    } catch (_) {}

    if (!mounted) return;

    // ——The second stage: full scan (in isolate, streaming batch return)——
    await _startFullScanInBackground();
  }

  /// Phase 1: Build a quick batch from the MediaProvider classification list (files only, chunked
  /// stat).
  Future<List<FileItemModel>> _scanQuickBatch() async {
    final mediaProvider = context.read<MediaProvider>();
    final paths = <String>[];
    void addPath(String path) {
      if (path.isNotEmpty && !p.basename(path).startsWith('.')) {
        paths.add(path);
      }
    }

    for (final e in mediaProvider.downloads) {
      addPath(e.path);
    }
    for (final e in mediaProvider.documents) {
      addPath(e.path);
    }
    for (final e in mediaProvider.archives) {
      addPath(e.path);
    }
    for (final e in mediaProvider.apks) {
      addPath(e.path);
    }
    for (final song in mediaProvider.audios) {
      addPath(song.data);
    }

    final seen = <String>{};
    final unique = <String>[];
    for (final path in paths) {
      if (seen.add(path)) unique.add(path);
    }

    final items = <FileItemModel>[];
    const chunkSize = 64;
    for (var i = 0; i < unique.length; i += chunkSize) {
      final end = (i + chunkSize).clamp(0, unique.length);
      for (final path in unique.sublist(i, end)) {
        try {
          final f = File(path);
          final stat = await f.stat();
          items.add(FileItemModel(
            entity: f,
            name: p.basename(path),
            path: path,
            isDirectory: false,
            size: stat.size,
            modified: stat.modified,
          ));
        } catch (_) {}
      }
      // Blocking gives way to the event loop to prevent thousands of stat calls from starving the UI thread to death.
      await Future<void>.delayed(Duration.zero);
    }

    items.sort((a, b) => b.modified.compareTo(a.modified));
    return items;
  }

  /// The second stage: the full scan is placed in an independent isolate and streamed back in
  /// batches.
  ///
  /// The path to be scanned (root directory first-level list) is calculated in the main isolate -
  /// one `list()` is very light; enumeration expansion, hidden filtering, and file-by-file stat are
  /// all executed in the isolate.
  Future<void> _startFullScanInBackground() async {
    final mediaProvider = context.read<MediaProvider>();

    // The file paths in each category list are also handed over to isolate for deduplication (consistent with the old implementation semantics).
    final extraPaths = <String>[
      ...mediaProvider.downloads.map((e) => e.path),
      ...mediaProvider.documents.map((e) => e.path),
      ...mediaProvider.archives.map((e) => e.path),
      ...mediaProvider.apks.map((e) => e.path),
      ...mediaProvider.audios.map((s) => s.data).where((d) => d.isNotEmpty),
    ];

    final pathsToScan = <String>[];
    try {
      final rootDir = Directory('/storage/emulated/0');
      if (await rootDir.exists()) {
        final rootEntities = await rootDir.list(recursive: false).toList();
        for (final entity in rootEntities) {
          if (entity is Directory) {
            final name = p.basename(entity.path);
            if (!name.startsWith('.') && name != 'Android') {
              pathsToScan.add(entity.path);
            }
          }
        }
        pathsToScan.addAll([
          '/storage/emulated/0/Android/media',
          '/storage/emulated/0/Download',
          '/storage/emulated/0/Documents',
        ]);
      }
    } catch (_) {}

    final port = ReceivePort();
    try {
      final isolate = await Isolate.spawn(_recentFullScanIsolateEntry, {
        'send': port.sendPort,
        'paths': pathsToScan,
        'extra': extraPaths,
      });
      _scanIsolate = isolate;
      _scanPort = port;
    } catch (_) {
      port.close();
      if (mounted) {
        setState(() => _backgroundScanning = false);
      }
      return;
    }

    await for (final msg in port) {
      if (!mounted) break;
      if (msg == null) {
        // Full scan completed
        setState(() => _backgroundScanning = false);
        break;
      }
      final batch = (msg as List).cast<FileItemModel>();
      final byPath = <String, FileItemModel>{
        for (final f in _recentFiles) f.path: f,
      };
      for (final f in batch) {
        byPath[f.path] = f;
      }
      final merged = byPath.values.toList()
        ..sort((a, b) => b.modified.compareTo(a.modified));
      setState(() {
        _recentFiles = merged;
        _isLoading = false;
      });
    }

    _scanPort?.close();
    _scanPort = null;
    _scanIsolate = null;
    // isolate turns off the "loading" tail when an exception occurs.
    if (mounted && _backgroundScanning) {
      setState(() => _backgroundScanning = false);
    }
  }

  void _toggleSelection(String path) {
    final provider = context.read<FileManagerProvider>();
    provider.toggleSelection(path);
    setState(() {});
  }

  void _selectAll() {
    final provider = context.read<FileManagerProvider>();
    for (final item in _recentFiles) {
      provider.toggleSelection(item.path);
    }
    setState(() {});
  }

  void _clearSelection() {
    final provider = context.read<FileManagerProvider>();
    provider.clearSelection();
    setState(() {});
  }

  void _handleAction(BuildContext context, String action, String path) async {
    final provider = context.read<FileManagerProvider>();
    switch (action) {
      case 'show_in_location':
        provider.showFileInLocation(path);
        Navigator.pop(context);
        widget.onNavigateTab?.call(1);
        break;
      case 'open_with':
        provider.showOpenWithSheet(context, path);
        break;
      case 'share':
        await FolderShareService.sharePaths(context, [path]);
        break;
      case 'copy':
        provider.copyFile(path);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(L10n.of(context).msg4fb42e6e)));
        break;
      case 'cut':
        provider.cutFile(path);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(L10n.of(context).msge5212c58)));
        break;
      case 'archive':
        final res = await CreateArchiveDialog.show(
          context,
          initialName: p.basename(path),
          isMultiSelection: false,
        );
        if (res != null) {
          await provider.createArchive(
            archiveName: res.archiveName,
            format: res.format,
            compressionLevel: res.compressionLevel,
            password: res.password,
            splitSizeMB: res.splitSizeMB,
            deleteSource: res.deleteSource,
            separateArchives: res.separateArchives,
            targetPaths: [path],
            context: context,
          );
        }
        break;
      case 'extract':
        await provider.extractArchiveDirectly(context, path);
        break;
      case 'rename':
        final currentName = p.basename(path);
        final newName = await FileActionDialogs.showRenameDialog(
          context,
          currentName: currentName,
          title: L10n.of(context).msgc8ce4b36,
          hint: L10n.of(context).msgf139c5cf,
          actionText: L10n.of(context).msgc8ce4b36,
        );
        if (newName != null && newName.isNotEmpty) {
          try {
            await provider.renameFile(path, newName);
          } catch (e) {
            if (mounted) {
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text(L10n.of(context).e25(e))));
            }
            return;
          }
          _loadRecentFiles();
        }
        break;
      case 'delete':
        final (confirm, toTrash) = await FileActionDialogs.showDeleteConfirmDialog(
          context,
          content: L10n.of(context).msgee14ee27,
          items: FileActionDialogs.itemsFromPaths([path]),
        );
        if (confirm) {
          try {
            await provider.deleteFile(path, toTrash: toTrash);
          } catch (e) {
            if (mounted) {
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text(L10n.of(context).e17(e))));
            }
          }
        }
        break;
      case 'favorite':
        final name = p.basename(path);
        final isRemote = provider.currIsRemote;
        final connectionId = provider.activeTab.remoteConnection?.id;
        final isDir = isRemote ? true : Directory(path).existsSync();
        provider.addFavorite(
          path,
          name,
          isDir,
          isRemote: isRemote,
          connectionId: connectionId,
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(L10n.of(context).msg_favorited(name)),
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 2),
            ),
          );
        }
        break;
      case 'properties':
        if (context.mounted) {
          showDialog(
            context: context,
            builder: (ctx) => PropertiesModalDialog(
              selectedPaths: [path],
              provider: provider,
            ),
          );
        }
        break;
      case 'encrypt':
        await _handleEncrypt(context, path);
        break;
      case 'decrypt':
        await _handleDecrypt(context, path);
        break;
      case 'app_clone':
        // APK Long press the menu "Clone Application": change the package name and repackage to generate a clone installation package that can be coexisted and installed.
        if (context.mounted) {
          await AppCloneFlow.cloneApk(context, path);
        }
        break;
    }
  }

  Future<bool> _ensureMasterPassword(BuildContext context) async {
    if (await VaultCryptService.instance.hasMasterPassword()) return true;
    if (!context.mounted) return false;
    final l10n = L10n.of(context);
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.crypt_need_master_title),
        content: Text(l10n.crypt_need_master_body),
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
    if (go != true || !context.mounted) return false;
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const CryptMountEditScreen()),
    );
    return VaultCryptService.instance.hasMasterPassword();
  }

  Future<void> _handleEncrypt(BuildContext context, String path) async {
    // Encryption is a "protection direction" operation, but the safe session gate (the gate only guards plaintext exit).
    if (!await _ensureMasterPassword(context)) return;
    final mode = await BulkCryptActions.promptEncryptionMode(context);
    if (mode == null) return;
    final ctl = CryptProgressController();
    if (!context.mounted) return;
    // The dialog is pushed in the **root** Navigator, and the "recent page" runs in the nested Navigator (ShellNavigator)
    // ⇒ To close a dialog, you must use a handle to access the context of the dialog. Otherwise, the page will pop up and the dialog will remain on the screen.
    final dialogHandle = ProgressDialogHandle();
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        dialogHandle.attach(dialogContext);
        return ValueListenableBuilder<CryptProgressData?>(
          valueListenable: ctl.notifier,
          builder: (_, v, __) => CryptProgressDialog(
            message: L10n.of(context).vault_encrypting,
            progress: v,
          ),
        );
      },
    );
    try {
      if (mode == 'inplace') {
        await VaultCryptService.instance.encryptInPlace(
          sourcePath: path,
          onProgress: ctl.onOverall,
          onFileProgress: ctl.onFile,
        );
      } else {
        await VaultCryptService.instance.encryptToSandbox(
          sourcePath: path,
          onProgress: ctl.onOverall,
          onFileProgress: ctl.onFile,
        );
      }
      if (context.mounted) {
        dialogHandle.close();
        _loadRecentFiles();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_encrypt_done)),
        );
      }
    } catch (e) {
      if (context.mounted) {
        dialogHandle.close();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_encrypt_failed(e.toString()))),
        );
      }
    } finally {
      ctl.dispose();
    }
  }

  Future<void> _handleDecrypt(BuildContext context, String path) async {
    if (!await requireVaultSessionUnlock(context)) return;
    if (!await _ensureMasterPassword(context)) return;
    final ctl = CryptProgressController();
    if (!context.mounted) return;
    // The dialog is pushed in the **root** Navigator, and the "recent page" runs in the nested Navigator (ShellNavigator)
    // ⇒ To close a dialog, you must use a handle to access the context of the dialog. Otherwise, the page will pop up and the dialog will remain on the screen.
    final dialogHandle = ProgressDialogHandle();
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        dialogHandle.attach(dialogContext);
        return ValueListenableBuilder<CryptProgressData?>(
          valueListenable: ctl.notifier,
          builder: (_, v, __) => CryptProgressDialog(
            message: L10n.of(context).vault_decrypting,
            progress: v,
          ),
        );
      },
    );
    try {
      await VaultCryptService.instance.decryptInPlace(
        encryptedPath: path,
        onProgress: ctl.onOverall,
        onFileProgress: ctl.onFile,
      );
      if (context.mounted) {
        dialogHandle.close();
        _loadRecentFiles();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_decrypt_done)),
        );
      }
    } catch (e) {
      if (context.mounted) {
        dialogHandle.close();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_decrypt_failed(e.toString()))),
        );
      }
    } finally {
      ctl.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final provider = context.watch<FileManagerProvider>();

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppBar(
        leading: _isSelectionMode
            ? IconButton(
                icon: const Icon(Broken.close_square),
                onPressed: _clearSelection,
              )
            : IconButton(
                icon: const Icon(Broken.arrow_left),
                onPressed: () => Navigator.pop(context),
              ),
        title: Text(
          _isSelectionMode ? '' : L10n.of(context).msg54355dd8,
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.bold,
          ),
        ),
        actions: _isSelectionMode
            ? [
                IconButton(
                  icon: const Icon(Broken.tick_square),
                  tooltip: L10n.of(context).ui_select_all,
                  onPressed: _selectAll,
                ),
              ]
            : [
                IconButton(
                  icon: const Icon(Icons.refresh_rounded),
                  tooltip: L10n.of(context).ui_refresh,
                  onPressed: () {
                    setState(() => _isLoading = true);
                    _loadRecentFiles();
                  },
                ),
              ],
      ),
      bottomNavigationBar: _isSelectionMode
          ? SelectionActionBar(provider: provider)
          : null,
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _recentFiles.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32.0),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(24),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.primary.withAlpha(20),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Broken.document_filter,
                        size: 64,
                        color: theme.colorScheme.primary,
                      ),
                    ),
                    const SizedBox(height: 24),
                    Text(
                      L10n.of(context).msg47809e5d,
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      L10n.of(context).msg7a7e6c25,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: theme.colorScheme.onSurface.withAlpha(127),
                        fontSize: 15,
                      ),
                    ),
                  ],
                ),
              ),
            )
          : ListView.builder(
              physics: const BouncingScrollPhysics(),
              // Page in the shell: 4-tab after extendBody is suspended on the content, leaving blank at the bottom = total height of the bottom column.
              padding: EdgeInsets.only(
                top: 8,
                bottom: MediaQuery.paddingOf(context).bottom + 24,
              ),
              itemCount:
                  _recentFiles.length + (_backgroundScanning ? 1 : 0),
              itemBuilder: (context, index) {
                if (index >= _recentFiles.length) {
                  // Background full scan in progress: "Loading" little tail at the end of the list.
                  return const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Center(
                      child: SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  );
                }
                final item = _recentFiles[index];
                final isItemSelected = _selectedPaths.contains(item.path);

                if (item.isDirectory) {
                  return FolderItem(
                    folder: item,
                    isSelected: isItemSelected,
                    onTap: () {
                      if (_isSelectionMode) {
                        _toggleSelection(item.path);
                      } else {
                        provider.loadDirectory(item.path);
                      }
                    },
                    onLongPress: () {
                      _toggleSelection(item.path);
                    },
                    onAction: (action) =>
                        _handleAction(context, action, item.path),
                  );
                } else {
                  return FileItem(
                    file: item,
                    isSelected: isItemSelected,
                    showShowInLocationOption: true,
                    showOpenWithOption: true,
                    onTap: () {
                      if (_isSelectionMode) {
                        _toggleSelection(item.path);
                      } else {
                        provider.openFile(context, item.path);
                      }
                    },
                    onLongPress: () {
                      _toggleSelection(item.path);
                    },
                    onAction: (action) =>
                        _handleAction(context, action, item.path),
                  );
                }
              },
            ),
    );
  }
}

/// Isolate entry for scanning all "recent files" (the second stage of progressive loading).
///
/// Enumeration semantics are aligned piece by piece with the old main isolate implementation:
/// * Traverse the **direct sub-items** of each directory to be scanned, and expand another layer** for the **non-hidden sub-directories;
/// * The directory itself does not enter the results (the old implementation ended up only retaining file entries);
/// * File names starting with a dot (hidden files) are always removed.
///
/// Results are streamed back in batches (every 200) via [SendPort], and finally `null` is sent to
/// indicate completion.
@pragma('vm:entry-point')
void _recentFullScanIsolateEntry(Map<String, Object?> msg) async {
  final sendPort = msg['send'] as SendPort;
  final pathsToScan = (msg['paths'] as List).cast<String>();
  final extraPaths = (msg['extra'] as List).cast<String>();

  try {
    final seen = <String>{};
    final files = <String>[];

    for (final path in pathsToScan) {
      try {
        final dir = Directory(path);
        if (!await dir.exists()) continue;
        final entities = await dir.list(recursive: false).toList();
        for (final entity in entities) {
          if (!seen.add(entity.path)) continue;
          if (entity is Directory) {
            if (p.basename(entity.path).startsWith('.')) continue;
            try {
              final sub = await entity.list(recursive: false).toList();
              for (final s in sub) {
                if (seen.add(s.path) && s is File) files.add(s.path);
              }
            } catch (_) {}
          } else if (entity is File) {
            files.add(entity.path);
          }
        }
      } catch (_) {}
    }

    for (final path in extraPaths) {
      if (path.isEmpty) continue;
      if (seen.add(path)) files.add(path);
    }

    var batch = <FileItemModel>[];
    for (final path in files) {
      final name = p.basename(path);
      if (name.startsWith('.')) continue;
      try {
        final f = File(path);
        final stat = await f.stat();
        if (stat.type == FileSystemEntityType.notFound) continue;
        batch.add(FileItemModel(
          entity: f,
          name: name,
          path: path,
          isDirectory: false,
          size: stat.size,
          modified: stat.modified,
        ));
      } catch (_) {}
      if (batch.length >= 200) {
        sendPort.send(batch);
        batch = <FileItemModel>[];
        await Future<void>.delayed(Duration.zero);
      }
    }
    if (batch.isNotEmpty) sendPort.send(batch);
  } catch (_) {}
  sendPort.send(null);
}
