import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:provider/provider.dart';
import 'package:path/path.dart' as p;
import 'package:flutter_avif/flutter_avif.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/heif_image_provider.dart';
import '../screens/app_clone_manager_screen.dart';
import '../../providers/media_provider.dart';
import '../../models/file_item_model.dart';
import '../../models/folder_tab_model.dart';
import '../../models/drag_payload.dart';
import '../../models/file_filter_type.dart';
import '../../models/network_connection_model.dart';
import '../../core/icon_fonts/broken_icons.dart';
import 'drag_drop_action_dialog.dart';
import 'cut_destination_sheet.dart';
import 'package:on_audio_query/on_audio_query.dart';
import '../../services/app_manager_service.dart';
import '../../services/pin_service.dart';
import '../../core/utils.dart';
import '../../services/remote/remote_error_localizer.dart';
import 'file_grid_item.dart';
import 'folder_grid_item.dart';
import 'drag_drop_handler.dart';
import 'archive_type_icon.dart';
import 'file_type_icon.dart';
import 'clipboard_menu_sheet.dart';
import 'clipboard_fab.dart';
import 'unknown_file_icon.dart';
import 'restricted_folder_banner.dart';
import 'file_operation_progress_dialog.dart';
import 'file_action_dialogs.dart';
import 'remote_cloud_badge.dart';
import 'install_status_badge.dart';
import 'create_archive_dialog.dart';
import 'batch_rename_dialog.dart';
import 'bulk_crypt_actions.dart';
import '../widgets/selection_action_bar.dart';
import '../../services/crypt/crypt.dart';
import '../screens/crypt_mount_edit_screen.dart';
import '../screens/vault_session_unlock_dialog.dart';
import '../../services/folder_share_service.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../../services/remote/remote_client.dart';
import '../../services/media_thumbnail_service.dart';
import '../../services/preferences_service.dart';
import '../../services/webdav_debug_log.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:path_provider/path_provider.dart';
import 'crypt_progress_dialog.dart';

class PaneBrowser extends StatefulWidget {
  final int tabIndex;

  /// The pane sequence number (0 = left, 1 = right) is only meaningful in dual-window multi-tab
  /// mode. It is used to notify the provider that the pane has gained focus when clicked.
  final int paneIndex;
  const PaneBrowser({super.key, required this.tabIndex, this.paneIndex = 0});

  @override
  State<PaneBrowser> createState() => _PaneBrowserState();
}

class _PaneBrowserState extends State<PaneBrowser> {
  final ScrollController _scrollController = ScrollController();
  // The floating border of this pane: points to the RenderBox of this PaneBrowser root node.
  // The dual windows each occupy half of the screen. Clamp it to ensure that the button cannot cross the center seam to enter the other window.
  final GlobalKey _clipboardBoundaryKey = GlobalKey();

  @override
  void initState() {
    super.initState();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _activatePane(FileManagerProvider provider) {
    if (provider.isSplitMultiTabActive) {
      // Dual windows and multiple tabs: Set the current pane as the focus pane and synchronize the tabs activated by the provider.
      if (provider.activePaneIndex != widget.paneIndex ||
          provider.activeTabIndex != widget.tabIndex) {
        provider.setActivePane(widget.paneIndex);
      }
      return;
    }
    if (provider.activeTabIndex != widget.tabIndex) {
      provider.setActiveTab(widget.tabIndex);
    }
  }

  String _clipboardLabel(FileManagerProvider provider, BuildContext context) {
    final prefix = provider.isCut
        ? L10n.of(context).ui_cut
        : L10n.of(context).ui_copy;
    if (provider.isRemoteClipboard) {
      final items = provider.remoteClipboardItems;
      if (items.isEmpty) return prefix;
      final name = p.basename(items.first.path);
      return items.length > 1
          ? '$prefix: $name +${items.length - 1}'
          : '$prefix: $name';
    }
    final paths = provider.clipboardPaths;
    if (paths.isEmpty) return prefix;
    final name = p.basename(paths.first);
    return paths.length > 1
        ? '$prefix: $name +${paths.length - 1}'
        : '$prefix: $name';
  }

  /// Open the Clipboard panel (dual window).
  ///
  /// The UI, button semantics (clear/paste/paste and clear) and item icons are all unified in
  /// [showClipboardMenuSheet], which is only responsible for handing over the "paste to the tab to
  /// which this pane belongs" to avoid the single-window and dual-window implementations from
  /// drifting again.
  void _showClipboardMenu(FileManagerProvider provider) {
    _activatePane(provider);
    showClipboardMenuSheet(
      context,
      provider: provider,
      onPaste: (taskIndex, {required bool clearAfterPaste}) =>
          provider.pasteClipboardTask(
            context,
            taskIndex: taskIndex,
            clearAfterPaste: clearAfterPaste,
            targetTabIndex: widget.tabIndex,
          ),
    );
  }

  void _openFolder(FileManagerProvider provider, String path) {
    _activatePane(provider);
    if (_scrollController.hasClients) {
      provider.saveScrollOffset(
        provider.tabs[widget.tabIndex].currentPath,
        _scrollController.offset,
      );
    }
    // LoadDirectoryForTab must be used, otherwise click on a non-active pane folder in dual windows
    // It will be loaded into the panel corresponding to the global activeTab, causing the paths/contents of the two panes to be confused.
    provider.loadDirectoryForTab(widget.tabIndex, path).then((_) {
      if (_scrollController.hasClients) {
        final savedOffset = provider.getSavedScrollOffset(path);
        _scrollController.jumpTo(savedOffset);
      }
    });
  }

  /// Desktop (Windows/Linux/macOS): Use the same mouse interaction as the resource manager.
  static final bool _isDesktop =
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  /// List item click behavior: Click = selected on desktop (double-click to open), keep clicking to
  /// open directly on mobile.
  void _handleItemTap(
    FileManagerProvider provider,
    bool isSelectionMode,
    String path,
    VoidCallback openAction,
  ) {
    // Forensic: Is the onTap of the list item really executed?
    // Aligned with "Click #N" of the global probe ⇒ "Gesture swallowed (callback did not run)" can be combined with
    // "The callback ran but the effect did not come out" was completely separated.
    WebdavDebugLog.logAlways('[tap] Browse item onTap execution');
    _activatePane(provider);
    if (isSelectionMode || _isDesktop) {
      provider.toggleSelection(path);
    } else {
      openAction();
    }
  }

  /// The **stable key** for the list item (by path + source).
  ///
  /// ## Why it is necessary (2026-11-28)
  ///
  /// When SliverList has no key, Flutter **presses the subscript** to match the sub-item: once the
  /// directory content changes (one notification from the provider is enough), the control on the
  /// same subscript is replaced with another file/folder. If the type is different, the Element is
  /// destroyed and rebuilt ⇒ **The flying gesture is disposed ⇒ onTap is never triggered** ⇒ The
  /// user sees "No response when clicking on the folder".
  ///
  /// After giving the key according to the path, the Element will follow "this entry", and the list
  /// refresh/sort/addition and deletion will no longer lose the flying gesture. The `isRemote`
  /// prefix is added to avoid key collision between the remote path and the local path.
  static String _browseItemKey(FileItemModel item) =>
      'browse:${item.isRemote ? 'r' : 'l'}:${item.path}';

  /// The desktop version adds "double-click to open + right-click context menu" to the entry.
  Widget _wrapDesktopMouse(
    BuildContext context,
    FileManagerProvider provider,
    FileItemModel item,
    Widget child,
  ) {
    if (!_isDesktop) return child;
    return GestureDetector(
      key: ValueKey<String>(_browseItemKey(item)),
      onDoubleTap: () {
        _activatePane(provider);
        if (item.isDirectory) {
          _openFolder(provider, item.path);
        } else {
          provider.openFile(context, item.path);
        }
      },
      onSecondaryTapUp: (details) {
        _showDesktopContextMenu(
          context,
          provider,
          details.globalPosition,
          item,
        );
      },
      child: child,
    );
  }

  /// Desktop right-click menu: Open/Copy/Cut/Rename/Delete/Paste/Select All/Refresh.
  Future<void> _showDesktopContextMenu(
    BuildContext context,
    FileManagerProvider provider,
    Offset position,
    FileItemModel? item,
  ) async {
    _activatePane(provider);
    final l10n = L10n.of(context);
    // Windows semantics: When right-clicking an unselected item, select it first (clearing other selections).
    if (item != null && !provider.selectedPaths.contains(item.path)) {
      provider.clearSelection();
      provider.toggleSelection(item.path);
    }
    final isMulti =
        item != null &&
        provider.selectedPaths.contains(item.path) &&
        provider.selectedPaths.length > 1;

    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        position & const Size(1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        if (item != null)
          PopupMenuItem(value: 'open', height: 40, child: Text(l10n.ui_open)),
        if (item != null)
          PopupMenuItem(value: 'copy', height: 40, child: Text(l10n.ui_copy)),
        if (item != null)
          PopupMenuItem(value: 'cut', height: 40, child: Text(l10n.ui_cut)),
        if (item != null)
          PopupMenuItem(
            value: 'rename',
            height: 40,
            child: Text(l10n.msgc8ce4b36),
          ),
        if (item != null)
          PopupMenuItem(
            value: 'delete',
            height: 40,
            child: Text(l10n.ui_delete),
          ),
        PopupMenuItem(value: 'paste', height: 40, child: Text(l10n.ui_paste)),
        PopupMenuItem(
          value: 'select_all',
          height: 40,
          child: Text(l10n.ui_select_all),
        ),
        PopupMenuItem(
          value: 'refresh',
          height: 40,
          child: Text(l10n.ui_refresh),
        ),
      ],
    );
    if (action == null || !context.mounted) return;
    switch (action) {
      case 'open':
        if (item == null) break;
        if (item.isDirectory) {
          _openFolder(provider, item.path);
        } else {
          provider.openFile(context, item.path);
        }
        break;
      case 'copy':
        if (item == null) break;
        if (isMulti) {
          provider.copySelected();
        } else {
          provider.copyFile(item.path);
        }
        break;
      case 'cut':
        if (item == null) break;
        if (isMulti) {
          provider.cutSelected();
        } else {
          await handleCutWithDestination(
            context,
            provider,
            paths: [item.path],
            defaultCut: () async => provider.cutFile(item.path),
          );
        }
        break;
      case 'rename':
        if (item != null) _handleAction(context, 'rename', item.path);
        break;
      case 'delete':
        if (item != null) _handleAction(context, 'delete', item.path);
        break;
      case 'paste':
        await provider.pasteFile(context);
        break;
      case 'select_all':
        provider.selectAll();
        break;
      case 'refresh':
        provider.refreshDirectoryView();
        break;
    }
  }

  void _goBack(FileManagerProvider provider) async {
    _activatePane(provider);
    if (_scrollController.hasClients) {
      provider.saveScrollOffset(
        provider.tabs[widget.tabIndex].currentPath,
        _scrollController.offset,
      );
    }
    final prevPath = p.posix.dirname(
      provider.tabs[widget.tabIndex].currentPath,
    );
    final handled = await provider.goBack();
    if (handled && _scrollController.hasClients) {
      final savedOffset = provider.getSavedScrollOffset(prevPath);
      _scrollController.jumpTo(savedOffset);
    }
  }

  /// Whether the tab of the current pane can be moved upward (used to display the `...` parent
  /// directory item).
  bool _canGoUp(FileManagerProvider provider, FolderTab tab) {
    if (tab.isRemote) return true;
    return tab.currentPath.isNotEmpty && tab.currentPath != provider.rootPath;
  }

  /// Constructs a virtual folder entry for "return to parent directory".
  FileItemModel _parentDirectoryItem(
    FileManagerProvider provider,
    FolderTab tab,
  ) {
    // The zip:// (browsing within the compressed package) path cannot be directly p.dirname - the virtual path will be cut off.
    // (Lost the internal directory after `|` / destroys the trailing slash), you must follow the provider's zip-aware parent path.
    final parentPath = provider.navigationParentPath(tab.currentPath);
    return FileItemModel(
      entity: Directory(parentPath),
      name: '...',
      path: parentPath,
      isDirectory: true,
      size: 0,
      modified: DateTime.now(),
    );
  }

  void _goUp(FileManagerProvider provider, FolderTab tab) {
    _activatePane(provider);
    // zip:// Perceived parent path: Level by level in zip, the upper level of the compressed package root = the real directory where zip is located.
    final parentPath = provider.navigationParentPath(tab.currentPath);
    if (parentPath == tab.currentPath) return;
    if (_scrollController.hasClients) {
      provider.saveScrollOffset(tab.currentPath, _scrollController.offset);
    }
    provider.loadDirectoryForTab(widget.tabIndex, parentPath).then((_) {
      if (_scrollController.hasClients) {
        final savedOffset = provider.getSavedScrollOffset(parentPath);
        _scrollController.jumpTo(savedOffset);
      }
    });
  }

  Widget _buildParentDirectoryItem(
    BuildContext context,
    FileManagerProvider provider,
    FolderTab tab, {
    required bool isGrid,
  }) {
    final folder = _parentDirectoryItem(provider, tab);
    // Click the parent directory item in the multi-select mode = exit the multi-select first, and then return to the previous level.
    void onTap() {
      if (tab.selectedPaths.isNotEmpty) provider.clearSelection();
      _goUp(provider, tab);
    }

    if (isGrid) {
      return FolderGridItem(
        folder: folder,
        isSelected: false,
        iconScale: provider.iconScale,
        itemPaddingMultiplier: provider.itemPaddingMultiplier,
        onTap: onTap,
        onLongPress: null,
        onIconTap: null,
        onAction: (_) {},
      );
    }
    return _buildCompactFolderItem(
      context,
      provider,
      folder,
      false,
      false,
      tab.remoteConnection,
      isParentItem: true,
      onTapOverride: onTap,
    );
  }

  void _handleAction(BuildContext context, String action, String path) async {
    final provider = context.read<FileManagerProvider>();
    _activatePane(provider);
    // zip:// (browse within compressed package) v2: allow write operations (copy/cut/delete/rename/extract),
    // Handled by the provider layer's zip rewrite link; remaining actions (archive/encrypt/...) are still intercepted.
    if (path.startsWith('zip://') &&
        !const [
          'extract',
          'copy',
          'cut',
          'delete',
          'rename',
        ].contains(action)) {
      return;
    }
    switch (action) {
      case 'archive':
        final res = await CreateArchiveDialog.show(
          context,
          initialName: p.posix.basename(path),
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
        // zip:// entry (browsing within the compressed package): extract to the real parent directory where zip is located and refresh;
        // Ordinary compressed files still use the original direct decompression dialog box.
        if (path.startsWith('zip://')) {
          await provider.extractZipEntriesToParent([path]);
          break;
        }
        await provider.extractArchiveDirectly(context, path);
        break;
      case 'encrypt':
        // Remote entries: Encrypt in place (download → encrypt file name and content → write back → delete original plain text).
        // The old implementation always falls to the local encrypted link, and the remote path will inevitably throw "corresponding encrypted mount point not found".
        if (provider.activeTab.isRemote ||
            path.startsWith('remote://') ||
            path.startsWith('cryptremote://')) {
          await BulkCryptActions.encryptRemoteInPlace(context, provider, [
            path,
          ]);
        } else {
          await _handleEncrypt(context, provider, path);
        }
        break;
      case 'decrypt':
        // Remote ciphertext: decrypt to local + plaintext writeback to replace remote original ciphertext
        if (provider.activeTab.isCryptRemote ||
            provider.activeTab.isRemote ||
            path.startsWith('cryptremote://')) {
          await BulkCryptActions.decryptRemoteInPlace(context, provider, [
            path,
          ]);
        } else {
          await _handleDecrypt(context, provider, path);
        }
        break;
      case 'open_with':
        // Consistent with _handleAction of single-window directory_screen
        await provider.showOpenWithSheet(context, path);
        break;
      case 'copy':
        provider.copyFile(path);
        break;
      case 'cut':
        await handleCutWithDestination(
          context,
          provider,
          paths: [path],
          defaultCut: () async => provider.cutFile(path),
        );
        break;
      case 'rename':
        final isMulti =
            provider.selectedPaths.isNotEmpty &&
            provider.selectedPaths.contains(path);
        if (isMulti && provider.selectedPaths.length > 1) {
          await BatchRenameDialog.show(context, provider);
        } else {
          // zip:// entries (directories with trailing slashes) use virtual path-aware display names, p.basename will get the empty string
          final currentName =
              FileUtils.zipEntryDisplayName(path) ?? p.posix.basename(path);
          final newName = await FileActionDialogs.showRenameDialog(
            context,
            currentName: currentName,
            title: L10n.of(context).msgc8ce4b36,
            hint: L10n.of(context).msgf139c5cf,
            actionText: L10n.of(context).msgc8ce4b36,
          );
          if (newName != null && newName.isNotEmpty) {
            await provider.renameFile(path, newName, context);
            if (isMulti) {
              provider.clearSelection();
            }
          }
        }
        break;
      case 'delete':
        final isMulti =
            provider.selectedPaths.isNotEmpty &&
            provider.selectedPaths.contains(path);
        final (
          confirm,
          toTrash,
        ) = await FileActionDialogs.showDeleteConfirmDialog(
          context,
          content: isMulti
              ? L10n.of(context).count1(provider.selectedPaths.length)
              : L10n.of(context).msgee14ee27,
          items: FileActionDialogs.itemsFromPaths(
            isMulti ? provider.selectedPaths : [path],
          ),
          // Entries in the Remote/Encrypted Remote tab are plain server paths (without the remote:// prefix,
          // The path cannot be determined automatically), and it is explicitly passed in according to the tab status of the pane:
          // These deletions do not go through the recycle bin, and the check box in the dialog is gray and disabled.
          recycleBinSupported:
              !(provider.tabs[widget.tabIndex].isRemote ||
                  provider.tabs[widget.tabIndex].isCryptRemote),
        );
        if (confirm) {
          try {
            if (isMulti) {
              await provider.deleteSelected(toTrash: toTrash);
            } else {
              await provider.deleteFile(path, toTrash: toTrash);
            }
          } catch (e) {
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    // For remote links, give priority to connection-type copy that users can understand (such as "The connection to the server has been completed").
                    // Disconnected, trying to reconnect. "); keep the original failure prompt locally.
                    provider.currIsRemote
                        ? localizeRemoteError(e, L10n.of(context))
                        : L10n.of(context).msg_delete_failed(e),
                  ),
                  behavior: SnackBarBehavior.floating,
                ),
              );
            }
          }
        }
        break;
      case 'set_as_home':
        await provider.setAsHomeDirectory(path);
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(L10n.of(context).ui_set_as_home),
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 2),
            ),
          );
        }
        break;
      case 'clear_home':
        await provider.clearHomeDirectory();
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(L10n.of(context).ui_cancel_set_as_home),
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
      case 'app_clone':
        // APK Long press the menu "Clone Application": change the package name and repackage to generate a clone installation package that can be coexisted and installed.
        if (context.mounted) {
          await AppCloneFlow.cloneApk(context, path);
        }
        break;
      case 'share':
        await FolderShareService.sharePaths(context, [path]);
        break;
      case 'pin_to_top':
      case 'unpin':
        await provider.togglePinPath(path);
        break;
      case 'favorite':
        final name = p.posix.basename(path);
        final isRemote = provider.currIsRemote;
        final connectionId = provider.activeTab.remoteConnection?.id;
        final isDir = isRemote ? true : await Directory(path).exists();
        final groupResult = await FileActionDialogs.showFavoriteGroupPicker(
          context,
          existingGroups: provider.getFavoriteGroups(),
        );
        if (!context.mounted) return;
        if (groupResult == null) break; // User cancels
        final group = groupResult.isEmpty ? null : groupResult;
        provider.addFavorite(
          path,
          name,
          isDir,
          isRemote: isRemote,
          connectionId: connectionId,
          group: group,
        );
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(L10n.of(context).msg_favorited(name)),
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 2),
            ),
          );
        }
        break;
    }
  }

  /// Confirm that the master password is configured in "Encryption Settings".
  ///
  /// Encryption and decryption always use the master password of the encryption setting, which has
  /// nothing to do with the safe unlock password. Therefore, the user is no longer required to
  /// enter any password here: if it is configured, it will be released directly; if it is not
  /// configured, it will be directed to the setting. Returning false indicates that it is not
  /// configured and the user has not completed setup, and the caller should abort the operation.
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

  /// Handle encryption operations
  Future<void> _handleEncrypt(
    BuildContext context,
    FileManagerProvider provider,
    String path,
  ) async {
    // Encryption is a "protection direction" operation, but the safe session gate (the gate only guards plaintext exports: decryption/preview/export).
    if (!await _ensureMasterPassword(context)) return;

    // Select encryption mode
    final mode = await BulkCryptActions.promptEncryptionMode(context);
    if (mode == null) return;

    // Display a progress dialog box (double-layered ring: overall progress in the outer ring + current file progress in the inner ring)
    final ctl = CryptProgressController();
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => ValueListenableBuilder<CryptProgressData?>(
        valueListenable: ctl.notifier,
        builder: (_, v, __) => CryptProgressDialog(
          message: L10n.of(context).vault_encrypting,
          progress: v,
        ),
      ),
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
        Navigator.pop(context); // Close progress dialog
        // You must wait until the mount point is refreshed before reloading the directory, otherwise the browsing page will still enumerate according to the old mount point → display the ciphertext name
        await provider.refreshCryptMountPoints();
        await provider.loadDirectory(provider.activeTab.currentPath);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_encrypt_done)),
        );
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.pop(context); // Close progress dialog
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).vault_encrypt_failed(e.toString())),
          ),
        );
      }
    } finally {
      ctl.dispose();
    }
  }

  /// Handle decryption operations
  Future<void> _handleDecrypt(
    BuildContext context,
    FileManagerProvider provider,
    String path,
  ) async {
    // Requirement 5: Decryption also passes through the safe session gate first.
    if (!await requireVaultSessionUnlock(context)) return;
    if (!await _ensureMasterPassword(context)) return;

    // Display a progress dialog box (double-layered ring: overall progress in the outer ring + current file progress in the inner ring)
    final ctl = CryptProgressController();
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => ValueListenableBuilder<CryptProgressData?>(
        valueListenable: ctl.notifier,
        builder: (_, v, __) => CryptProgressDialog(
          message: L10n.of(context).vault_decrypting,
          progress: v,
        ),
      ),
    );

    try {
      await VaultCryptService.instance.decryptInPlace(
        encryptedPath: path,
        onProgress: ctl.onOverall,
        onFileProgress: ctl.onFile,
      );
      if (context.mounted) {
        Navigator.pop(context); // Close progress dialog
        // You must wait until the mount point is refreshed before reloading the directory, otherwise the browsing page will still enumerate according to the old mount point → display the ciphertext name
        await provider.refreshCryptMountPoints();
        await provider.loadDirectory(provider.activeTab.currentPath);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_decrypt_done)),
        );
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.pop(context); // Close progress dialog
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).vault_decrypt_failed(e.toString())),
          ),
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

    // In dual-window mode, if tabIndex is out of range, activeTab is displayed
    final FolderTab tab = widget.tabIndex < provider.tabs.length
        ? provider.tabs[widget.tabIndex]
        : provider.activeTab;
    final isActive = widget.tabIndex < provider.tabs.length
        ? provider.activeTabIndex == widget.tabIndex
        : true;
    final isSelectionMode = tab.selectedPaths.isNotEmpty;
    // The parent directory item is also retained in the multi-select state to avoid misaligned jumps in the dual-window list.
    final showParentDirectory = _canGoUp(provider, tab);
    // Display list after applying global "filter by category" (unified for single/dual windows), folders are always retained
    final displayFiles = provider.getDisplayFilesForTab(tab);

    // Scroll to highlighted file location (consistent with directory_screen behavior):
    // Under dual windows, scrolling occurs only when highlight hits the tab of this pane to avoid misalignment of another window.
    if (provider.shouldScrollToHighlight &&
        isActive &&
        _scrollController.hasClients) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_scrollController.hasClients) return;
        final idx = displayFiles.indexWhere(
          (f) => provider.highlightedPaths.contains(f.path),
        );
        if (idx == -1) return;
        // Calculate the position of the target file center in the content coordinate system
        double itemCenter;
        if (provider.isGridView) {
          final w = _scrollController.position.viewportDimension;
          // The actual width of pane = the width of CustomScrollView in the outer Expanded;
          // When using a single window, w is the screen width, and when using dual windows, it is about half the screen width. This is what gridDelegate uses.
          final crossAxisCount = (w / (110 * provider.iconScale)).floor().clamp(
            2,
            10,
          );
          final row = idx ~/ crossAxisCount;
          final itemHeight =
              (150 * provider.iconScale * provider.itemPaddingMultiplier).clamp(
                100.0,
                300.0,
              );
          itemCenter = row * itemHeight + itemHeight / 2;
        } else {
          final itemHeight = (72 * provider.itemPaddingMultiplier).clamp(
            40.0,
            150.0,
          );
          itemCenter = idx * itemHeight + itemHeight / 2;
        }
        final viewport = _scrollController.position.viewportDimension;
        final maxScroll = _scrollController.position.maxScrollExtent;
        final centerOffset = (itemCenter - viewport / 2).clamp(0.0, maxScroll);
        _scrollController.jumpTo(centerOffset);
        provider.resetScrollToHighlight();
      });
    }

    return GestureDetector(
      key: _clipboardBoundaryKey,
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => _activatePane(provider),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeInOut,
        margin: const EdgeInsets.symmetric(horizontal: 0, vertical: 2),
        decoration: BoxDecoration(
          color: theme.colorScheme.surface.withValues(
            alpha: isActive ? 1.0 : 0.85,
          ),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: isActive
                ? theme.colorScheme.primary.withValues(alpha: 0.3)
                : theme.colorScheme.outline.withValues(alpha: 0.08),
            width: isActive ? 1.0 : 0.5,
          ),
          boxShadow: isActive
              ? [
                  BoxShadow(
                    color: theme.colorScheme.primary.withValues(alpha: 0.03),
                    blurRadius: 2,
                    spreadRadius: 0,
                  ),
                ]
              : null,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: Stack(
            children: [
              Column(
                children: [
                  if (tab.isLoading)
                    LinearProgressIndicator(
                      minHeight: 2.0,
                      backgroundColor: theme.colorScheme.primary.withValues(
                        alpha: 0.1,
                      ),
                      valueColor: AlwaysStoppedAnimation<Color>(
                        theme.colorScheme.primary,
                      ),
                    ),

                  // Dual window top status bar: activation indicator + clipboard content (collapse/expand)
                  if (provider.enableSplitScreen)
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      curve: Curves.easeInOut,
                      height:
                          (provider.hasClipboard ||
                              provider.progressMinimized.value ||
                              (provider.showFolderFileCount &&
                                  !isSelectionMode))
                          ? 28.0
                          : 16.0,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      decoration: BoxDecoration(
                        color: isActive
                            ? theme.colorScheme.primary.withValues(alpha: 0.28)
                            : theme.colorScheme.surfaceVariant.withValues(
                                alpha: 0.25,
                              ),
                        border: Border(
                          top: isActive
                              ? BorderSide(
                                  color: theme.colorScheme.primary,
                                  width: 3.5,
                                )
                              : BorderSide.none,
                        ),
                      ),
                      child: Stack(
                        children: [
                          // Bottom layer: progress dialog button + file/folder count (left-aligned to fill the entire row)
                          Positioned.fill(
                            child: Row(
                              children: [
                                // Left side: Copy/cut progress minimized floating window button (appears after clicking in the background, you can reopen the progress page)
                                ValueListenableBuilder<bool>(
                                  valueListenable: provider.progressMinimized,
                                  builder: (ctx, minimized, _) {
                                    if (!minimized)
                                      return const SizedBox.shrink();
                                    return GestureDetector(
                                      onTap: () {
                                        // Reopen the copy/cut progress dialog
                                        provider
                                                .progressNotifier
                                                .backgroundMode =
                                            false;
                                        provider.progressMinimized.value =
                                            false;
                                        FileOperationProgressDialog.show(
                                          ctx,
                                          provider,
                                        );
                                      },
                                      child: Container(
                                        width: 22,
                                        height: 22,
                                        margin: const EdgeInsets.only(right: 6),
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: theme.colorScheme.primary
                                              .withValues(alpha: 0.12),
                                          border: Border.all(
                                            color: theme.colorScheme.primary
                                                .withValues(alpha: 0.45),
                                            width: 0.5,
                                          ),
                                        ),
                                        child: Stack(
                                          alignment: Alignment.center,
                                          children: [
                                            SizedBox(
                                              width: 14,
                                              height: 14,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                valueColor:
                                                    AlwaysStoppedAnimation<
                                                      Color
                                                    >(
                                                      theme.colorScheme.primary,
                                                    ),
                                              ),
                                            ),
                                            Icon(
                                              Icons.sync,
                                              size: 9,
                                              color: theme.colorScheme.primary,
                                            ),
                                          ],
                                        ),
                                      ),
                                    );
                                  },
                                ),
                                // Middle: File/folder count (displayed when "Show file name and file count title" is turned on and not multi-selected)
                                if (provider.showFolderFileCount &&
                                    !isSelectionMode) ...[
                                  const SizedBox(width: 10),
                                  Icon(
                                    Broken.folder,
                                    size: 12,
                                    color: theme.colorScheme.onSurface
                                        .withValues(alpha: 0.65),
                                  ),
                                  const SizedBox(width: 4),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 80,
                                    ),
                                    child: Text(
                                      L10n.of(context).ui_folders_count(
                                        tab.currentFiles
                                            .where((e) => e.isDirectory)
                                            .length,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w600,
                                        color: theme.colorScheme.onSurface
                                            .withValues(alpha: 0.75),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Icon(
                                    Broken.document,
                                    size: 12,
                                    color: theme.colorScheme.onSurface
                                        .withValues(alpha: 0.65),
                                  ),
                                  const SizedBox(width: 4),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 80,
                                    ),
                                    child: Text(
                                      L10n.of(context).ui_files_count(
                                        tab.currentFiles
                                            .where((e) => !e.isDirectory)
                                            .length,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w600,
                                        color: theme.colorScheme.onSurface
                                            .withValues(alpha: 0.75),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          // Top level: Clipboard summary (right aligned, temporary display, overwriteable count, not squeezed)
                          // Long press can be dragged and suspended, but it is strictly clamped within this pane area.
                          // Will not cross the center seam into another window (scope is isolated by paneIndex).
                          if (provider.hasClipboard)
                            FloatingClipboardChip(
                              scope: widget.paneIndex == 0 ? 'pane0' : 'pane1',
                              boundaryKey: _clipboardBoundaryKey,
                              label: _clipboardLabel(provider, context),
                              isCut: provider.isCut,
                              maxLabelWidth: 80,
                              margin: const EdgeInsets.only(left: 8),
                              onTap: () => _showClipboardMenu(provider),
                            ),
                        ],
                      ),
                    ),
                  if (provider.filterType != FileFilterType.all)
                    _buildActiveFilterBanner(context, provider),

                  // --- Pane Body ---
                  Expanded(
                    child: DragTarget<DragPayload>(
                      onWillAccept: (data) {
                        if (data == null || data.paths.isEmpty) return false;
                        final sourceParent = p.posix.dirname(data.paths.first);
                        if (sourceParent == tab.currentPath) return false;
                        if (data.paths.any(
                          (x) =>
                              tab.currentPath == x ||
                              tab.currentPath.startsWith(x + p.posix.separator),
                        ))
                          return false;
                        return true;
                      },
                      onAccept: (data) async {
                        _activatePane(provider);
                        final targetTabIndex = widget.tabIndex;
                        final targetPath = tab.currentPath;
                        if (provider.showDragDropDialog) {
                          DragDropActionDialog.show(
                            context: context,
                            sourcePaths: data.paths,
                            initialTargetPath: targetPath,
                          );
                        } else if (data.isRemote &&
                            data.remoteItems != null &&
                            data.connection != null) {
                          // Drag and drop remote files into local target pane
                          provider.setRemoteClipboard(
                            data.remoteItems!,
                            isCut: true,
                            connection: data.connection!,
                          );
                          await provider.pasteFileToTab(
                            context,
                            targetTabIndex,
                            clearAfterPaste: true,
                          );
                        } else if (tab.isRemote && tab.remoteClient != null) {
                          // Drag and drop local files into remote target pane
                          provider.setClipboard(data.paths, isCut: true);
                          await provider.pasteFileToTab(
                            context,
                            targetTabIndex,
                            clearAfterPaste: true,
                          );
                        } else {
                          // Local drag-and-drop movement of files — get byte-level progress via clipboard+paste path
                          provider.setClipboard(data.paths, isCut: true);
                          await provider.pasteFileToTab(
                            context,
                            targetTabIndex,
                            clearAfterPaste: true,
                          );
                        }
                      },
                      builder: (context, candidateData, rejectedData) {
                        return (tab.isLoading && tab.currentFiles.isEmpty)
                            ? const Center(child: CircularProgressIndicator())
                            : tab.needsPermission
                            ? RestrictedFolderBanner(
                                onEnableRoot: () {
                                  _activatePane(provider);
                                  provider.enableRootMode();
                                },
                                onEnableShizuku: () {
                                  _activatePane(provider);
                                  provider.enableShizukuMode();
                                },
                                onGoBack: () => _goBack(provider),
                                isRootAvailable: tab.isRootAvailable,
                              )
                            : CustomScrollView(
                                controller: _scrollController,
                                physics: const BouncingScrollPhysics(
                                  parent: AlwaysScrollableScrollPhysics(),
                                ),
                                slivers: [
                                  CupertinoSliverRefreshControl(
                                    onRefresh: () =>
                                        provider.loadDirectoryForTab(
                                          widget.tabIndex,
                                          tab.currentPath,
                                          showLoading: false,
                                          clearCache: true,
                                          forceRefresh: true,
                                        ),
                                  ),
                                  if (displayFiles.isEmpty &&
                                      !showParentDirectory)
                                    SliverFillRemaining(
                                      hasScrollBody: false,
                                      child: Center(
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 16,
                                            vertical: 24,
                                          ),
                                          child: Column(
                                            mainAxisAlignment:
                                                MainAxisAlignment.center,
                                            children: [
                                              Container(
                                                padding: const EdgeInsets.all(
                                                  16,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: theme
                                                      .colorScheme
                                                      .primary
                                                      .withValues(alpha: 0.08),
                                                  shape: BoxShape.circle,
                                                ),
                                                child: Icon(
                                                  Broken.folder_open,
                                                  size: 48,
                                                  color: theme
                                                      .colorScheme
                                                      .primary
                                                      .withValues(alpha: 0.6),
                                                ),
                                              ),
                                              const SizedBox(height: 16),
                                              Text(
                                                L10n.of(context).msge9691076,
                                                style: theme
                                                    .textTheme
                                                    .titleMedium
                                                    ?.copyWith(
                                                      fontWeight:
                                                          FontWeight.bold,
                                                      color: theme
                                                          .colorScheme
                                                          .onSurface,
                                                    ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    )
                                  else
                                    SliverPadding(
                                      padding: EdgeInsets.only(
                                        bottom: 80,
                                        left: provider.isGridView ? 8 : 0,
                                        right: provider.isGridView ? 8 : 0,
                                        top: 0,
                                      ),
                                      sliver: provider.isGridView
                                          ? SliverLayoutBuilder(
                                              builder: (context, constraints) {
                                                final paneWidth =
                                                    constraints.crossAxisExtent;
                                                return SliverGrid(
                                                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                                                    crossAxisCount:
                                                        (paneWidth /
                                                                (110 *
                                                                    provider
                                                                        .iconScale))
                                                            .floor()
                                                            .clamp(2, 10),
                                                    mainAxisSpacing:
                                                        (12 *
                                                                provider
                                                                    .itemPaddingMultiplier)
                                                            .clamp(4.0, 24.0),
                                                    crossAxisSpacing:
                                                        (12 *
                                                                provider
                                                                    .itemPaddingMultiplier)
                                                            .clamp(4.0, 24.0),
                                                    childAspectRatio:
                                                        0.75 /
                                                        provider.iconScale
                                                            .clamp(0.7, 1.5),
                                                  ),
                                                  delegate: SliverChildBuilderDelegate(
                                                    (context, index) {
                                                      if (showParentDirectory &&
                                                          index == 0) {
                                                        return _buildParentDirectoryItem(
                                                          context,
                                                          provider,
                                                          tab,
                                                          isGrid: true,
                                                        );
                                                      }
                                                      final item =
                                                          displayFiles[index -
                                                              (showParentDirectory
                                                                  ? 1
                                                                  : 0)];
                                                      final isSelected = tab
                                                          .selectedPaths
                                                          .contains(item.path);
                                                      if (item.isDirectory) {
                                                        final itemLongPress = () {
                                                          // Evidence collection: Is the long press action of the browse item actually executed?
                                                          // Users reported that "all buttons that support long presses are unresponsive".
                                                          // The browse item is one of the must-check items.
                                                          WebdavDebugLog.logAlways(
                                                            '[tap] Long press on the browse item to execute grid-item'
                                                            'dragDrop=${provider.enableDragDrop}',
                                                          );
                                                          _activatePane(
                                                            provider,
                                                          );
                                                          provider
                                                              .toggleSelection(
                                                                item.path,
                                                              );
                                                        };
                                                        return _wrapDesktopMouse(
                                                          context,
                                                          provider,
                                                          item,
                                                          DragDropHandler(
                                                            // ⚠️ **Stable key: press the path instead of pressing the subscript** (Fixed on 2026-11-28)
                                                            //
                                                            // When SliverList has no key, Flutter **presses the subscript** to match the sub-item:
                                                            // Once the directory content changes (one notification from the provider is enough),
                                                            // Controls with the same subscript are **replaced with another file/folder**——
                                                            // If the type is different, the Element will be destroyed and rebuilt.
                                                            // **The flying gesture is then disposed ⇒ onTap is never triggered**
                                                            // ⇒ The user sees "No response when clicking on the folder".
                                                            //
                                                            // After giving the key according to the path, Element follows "this entry".
                                                            // List refreshing/sorting/addition and deletion will no longer lose the flying gesture.
                                                            key:
                                                                ValueKey<
                                                                  String
                                                                >(
                                                                  _browseItemKey(
                                                                    item,
                                                                  ),
                                                                ),
                                                            path: item.path,
                                                            isDirectory: true,
                                                            onLongPress:
                                                                itemLongPress,
                                                            isRemote:
                                                                item.isRemote,
                                                            remoteItems:
                                                                item.remoteSource !=
                                                                    null
                                                                ? [
                                                                    item.remoteSource!,
                                                                  ]
                                                                : null,
                                                            connection:
                                                                item.isRemote
                                                                ? tab.remoteConnection
                                                                : null,
                                                            child: FolderGridItem(
                                                              key:
                                                                  ValueKey<
                                                                    String
                                                                  >(
                                                                    _browseItemKey(
                                                                      item,
                                                                    ),
                                                                  ),
                                                              folder: item,
                                                              isSelected:
                                                                  isSelected,
                                                              iconScale: provider
                                                                  .iconScale,
                                                              itemPaddingMultiplier:
                                                                  provider
                                                                      .itemPaddingMultiplier,
                                                              onTap: () => _handleItemTap(
                                                                provider,
                                                                isSelectionMode,
                                                                item.path,
                                                                () =>
                                                                    _openFolder(
                                                                      provider,
                                                                      item.path,
                                                                    ),
                                                              ),
                                                              onLongPress:
                                                                  provider
                                                                      .enableDragDrop
                                                                  ? null
                                                                  : itemLongPress,
                                                              onIconTap:
                                                                  itemLongPress,
                                                              onAction: (action) =>
                                                                  _handleAction(
                                                                    context,
                                                                    action,
                                                                    item.path,
                                                                  ),
                                                            ),
                                                          ),
                                                        );
                                                      } else {
                                                        final itemLongPress = () {
                                                          // Evidence collection: Is the long press action of the browse item actually executed?
                                                          // Users reported that "all buttons that support long presses are unresponsive".
                                                          // The browse item is one of the must-check items.
                                                          WebdavDebugLog.logAlways(
                                                            '[tap] Long press on the browse item to execute grid-item'
                                                            'dragDrop=${provider.enableDragDrop}',
                                                          );
                                                          _activatePane(
                                                            provider,
                                                          );
                                                          provider
                                                              .toggleSelection(
                                                                item.path,
                                                              );
                                                        };
                                                        return _wrapDesktopMouse(
                                                          context,
                                                          provider,
                                                          item,
                                                          DragDropHandler(
                                                            key:
                                                                ValueKey<
                                                                  String
                                                                >(
                                                                  _browseItemKey(
                                                                    item,
                                                                  ),
                                                                ),
                                                            path: item.path,
                                                            isDirectory: false,
                                                            onLongPress:
                                                                itemLongPress,
                                                            isRemote:
                                                                item.isRemote,
                                                            remoteItems:
                                                                item.remoteSource !=
                                                                    null
                                                                ? [
                                                                    item.remoteSource!,
                                                                  ]
                                                                : null,
                                                            connection:
                                                                item.isRemote
                                                                ? tab.remoteConnection
                                                                : null,
                                                            child: FileGridItem(
                                                              key:
                                                                  ValueKey<
                                                                    String
                                                                  >(
                                                                    _browseItemKey(
                                                                      item,
                                                                    ),
                                                                  ),
                                                              file: item,
                                                              isSelected:
                                                                  isSelected,
                                                              iconScale: provider
                                                                  .iconScale,
                                                              itemPaddingMultiplier:
                                                                  provider
                                                                      .itemPaddingMultiplier,
                                                              onTap: () => _handleItemTap(
                                                                provider,
                                                                isSelectionMode,
                                                                item.path,
                                                                () => provider
                                                                    .openFile(
                                                                      context,
                                                                      item.path,
                                                                    ),
                                                              ),
                                                              onLongPress:
                                                                  provider
                                                                      .enableDragDrop
                                                                  ? null
                                                                  : itemLongPress,
                                                              onIconTap:
                                                                  itemLongPress,
                                                              onAction: (action) =>
                                                                  _handleAction(
                                                                    context,
                                                                    action,
                                                                    item.path,
                                                                  ),
                                                            ),
                                                          ),
                                                        );
                                                      }
                                                    },
                                                    childCount:
                                                        displayFiles.length +
                                                        (showParentDirectory
                                                            ? 1
                                                            : 0),
                                                  ),
                                                );
                                              },
                                            )
                                          : SliverList(
                                              delegate: SliverChildBuilderDelegate(
                                                (context, index) {
                                                  if (showParentDirectory &&
                                                      index == 0) {
                                                    return _buildParentDirectoryItem(
                                                      context,
                                                      provider,
                                                      tab,
                                                      isGrid: false,
                                                    );
                                                  }
                                                  final item =
                                                      displayFiles[index -
                                                          (showParentDirectory
                                                              ? 1
                                                              : 0)];
                                                  final isSelected = tab
                                                      .selectedPaths
                                                      .contains(item.path);
                                                  if (item.isDirectory) {
                                                    return _buildCompactFolderItem(
                                                      context,
                                                      provider,
                                                      item,
                                                      isSelected,
                                                      isSelectionMode,
                                                      tab.remoteConnection,
                                                    );
                                                  } else {
                                                    return _buildCompactFileItem(
                                                      context,
                                                      provider,
                                                      item,
                                                      isSelected,
                                                      isSelectionMode,
                                                      tab.remoteConnection,
                                                      tab.remoteClient,
                                                    );
                                                  }
                                                },
                                                childCount:
                                                    displayFiles.length +
                                                    (showParentDirectory
                                                        ? 1
                                                        : 0),
                                              ),
                                            ),
                                    ),
                                ],
                              );
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCompactFolderItem(
    BuildContext context,
    FileManagerProvider provider,
    FileItemModel folder,
    bool isSelected,
    bool isSelectionMode,
    NetworkConnectionModel? remoteConnection, {
    bool isParentItem = false,
    VoidCallback? onTapOverride,
  }) {
    final theme = Theme.of(context);
    final isHighlighted =
        !isParentItem &&
        (provider.forceHighlightedPaths.contains(folder.path) ||
            (provider.enableFolderHighlight &&
                provider.highlightedPaths.contains(folder.path)));

    final itemLongPress = isParentItem
        ? null
        : () {
            WebdavDebugLog.logAlways(
              '[tap] Long press on the browse item to execute compact-folder'
              'dragDrop=${provider.enableDragDrop}',
            );
            _activatePane(provider);
            provider.toggleSelection(folder.path);
          };

    return _wrapDesktopMouse(
      context,
      provider,
      folder,
      DragDropHandler(
        key: ValueKey<String>(_browseItemKey(folder)),
        path: folder.path,
        isDirectory: true,
        onLongPress: itemLongPress,
        isRemote: folder.isRemote,
        remoteItems: folder.remoteSource != null
            ? [folder.remoteSource!]
            : null,
        connection: folder.isRemote ? remoteConnection : null,
        child: InkWell(
          onTap:
              onTapOverride ??
              () => _handleItemTap(
                provider,
                isSelectionMode,
                folder.path,
                () => _openFolder(provider, folder.path),
              ),
          onLongPress: provider.enableDragDrop ? null : itemLongPress,
          child: Stack(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
                decoration: BoxDecoration(
                  color: isSelected
                      ? theme.colorScheme.primaryContainer.withValues(
                          alpha: 0.4,
                        )
                      : isHighlighted
                      ? theme.colorScheme.primary.withValues(alpha: 0.05)
                      : Colors.transparent,
                  border: isHighlighted
                      ? Border(
                          left: BorderSide(
                            color: theme.colorScheme.primary,
                            width: 3,
                          ),
                        )
                      : null,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    GestureDetector(
                      onTap: itemLongPress,
                      child: Stack(
                        children: [
                          Container(
                            width: 24,
                            height: 24,
                            decoration: BoxDecoration(
                              color: isSelected
                                  ? theme.colorScheme.primary
                                  : theme.colorScheme.primary.withValues(
                                      alpha: 0.1,
                                    ),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Icon(
                              isSelected
                                  ? Broken.tick_circle
                                  : FileUtils.getFolderIcon(
                                      provider.folderIconOption,
                                    ),
                              color: isSelected
                                  ? theme.colorScheme.onPrimary
                                  : theme.colorScheme.primary,
                              size: 16,
                            ),
                          ),
                          if (folder.isRemote &&
                              provider.effectiveShowRemoteCloudBadge)
                            RemoteCloudBadge(size: 9),
                        ],
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Padding(
                        // Reserve 20px on the right side for the three-dot button to avoid overlapping the text and the button
                        padding: const EdgeInsets.only(right: 20),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              folder.name,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                                fontSize: 12,
                              ),
                              maxLines: provider.adaptiveMultiLineNames ? 3 : 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 1),
                            // issue #83: Only select the 5 display settings this information row depends on
                            // (record equality comparison), no longer the whole provider Consumer,
                            // Not related notifyListeners do not rebuild all visible items on scroll.
                            Builder(
                              builder: (context) {
                                final settings = context.select(
                                  (FileManagerProvider p) => (
                                    filter: p.filterType,
                                    hideDate: p.hideTimeAndDate,
                                    count: p.showFolderContentsCount,
                                    size: p.showFolderSizes,
                                    use24: p.use24HourFormat,
                                  ),
                                );
                                final provider = context
                                    .read<FileManagerProvider>();
                                final activeFilter = settings.filter;
                                if (activeFilter != FileFilterType.all) {
                                  return FutureBuilder<int>(
                                    future: provider.getMatchingFileCount(
                                      folder.path,
                                      activeFilter,
                                    ),
                                    builder: (context, snapshot) {
                                      final count = snapshot.data ?? 0;
                                      final name = provider.getFilterTypeName(
                                        activeFilter,
                                        count,
                                      );
                                      return Text(
                                        '$count $name',
                                        style: theme.textTheme.bodySmall
                                            ?.copyWith(
                                              color: theme.colorScheme.primary,
                                              fontWeight: FontWeight.bold,
                                              fontSize: 10.5,
                                            ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      );
                                    },
                                  );
                                } else {
                                  final showCount =
                                      provider.showFolderContentsCount;
                                  final showSize = provider.showFolderSizes;
                                  final showDate = !provider.hideTimeAndDate;

                                  if (!showCount && !showSize && !showDate) {
                                    return const SizedBox.shrink();
                                  }

                                  return FutureBuilder<List<int>>(
                                    future: Future.wait([
                                      showCount
                                          ? provider.getFolderItemCount(
                                              folder.path,
                                              isRemote: folder.isRemote,
                                            )
                                          : Future.value(-1),
                                      showSize
                                          ? provider.getFolderSize(
                                              folder.path,
                                              isRemote: folder.isRemote,
                                            )
                                          : Future.value(-1),
                                    ]),
                                    builder: (context, snapshot) {
                                      final data = snapshot.data;
                                      final count =
                                          (data != null && data[0] != -1)
                                          ? data[0]
                                          : null;
                                      final size =
                                          (data != null && data[1] != -1)
                                          ? data[1]
                                          : null;

                                      final parts = <String>[];
                                      if (count != null) {
                                        parts.add(
                                          count == 1
                                              ? L10n.of(context).msg32a1bd25
                                              : L10n.of(context).count4(count),
                                        );
                                      }
                                      if (size != null) {
                                        parts.add(
                                          FileUtils.formatBytes(size, 1),
                                        );
                                      }
                                      if (showDate) {
                                        parts.add(
                                          FileUtils.formatDateCompact(
                                            folder.modified,
                                            use24Hour: provider.use24HourFormat,
                                          ),
                                        );
                                      }

                                      if (parts.isEmpty) {
                                        return const SizedBox.shrink();
                                      }

                                      return Text(
                                        parts.join(' • '),
                                        style: theme.textTheme.bodySmall
                                            ?.copyWith(
                                              color: theme
                                                  .textTheme
                                                  .bodySmall
                                                  ?.color
                                                  ?.withValues(alpha: 0.55),
                                              fontSize: 10.5,
                                            ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      );
                                    },
                                  );
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // NOTE: This is inside the item builder of SliverChildBuilderDelegate,
              // context is the context of SliverList itself, provider is prohibited from calling here
              // context.select (will trigger SliverWithKeepAliveWidget assertion red screen).
              // The top-level build has used context.watch for overall monitoring, and any changes to the provider will
              // Rebuild the entire list, so just read the current value directly here.
              if (!context.read<FileManagerProvider>().hideActionMenuButtons)
                Positioned(
                  top: 0,
                  right: 0,
                  child: IconButton(
                    icon: const Icon(Icons.more_vert, size: 13),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 18,
                      minHeight: 18,
                    ),
                    onPressed: () {
                      _activatePane(provider);
                      FileActionSheet.show(
                        context,
                        (action) => _handleAction(context, action, folder.path),
                        isArchive: false,
                        showSetAsHome: true,
                        // Folders also provide "open method" (open the directory with a third-party application)
                        openWith: true,
                        isCurrentHome: provider.homeDirectory == folder.path,
                        showShare: !folder.isRemote,
                        // FilePath is required to display the encryption/decryption item; the remote encryption directory displays "Decryption Download" accordingly.
                        filePath: folder.path,
                        isEncrypted: folder.isEncrypted,
                        isPinned: PinService.isPinned(folder.path),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCompactFileItem(
    BuildContext context,
    FileManagerProvider provider,
    FileItemModel file,
    bool isSelected,
    bool isSelectionMode,
    NetworkConnectionModel? remoteConnection,
    RemoteClient? remoteClient,
  ) {
    final theme = Theme.of(context);
    final isHighlighted =
        provider.forceHighlightedPaths.contains(file.path) ||
        (provider.enableFolderHighlight &&
            provider.highlightedPaths.contains(file.path));
    final displayPath = file.displayPath;
    final iconColor = FileUtils.getColorForFile(displayPath, context);

    final itemLongPress = () {
      WebdavDebugLog.logAlways(
        '[tap] Long press on the browse item to execute compact-file'
        'dragDrop=${provider.enableDragDrop}',
      );
      _activatePane(provider);
      provider.toggleSelection(file.path);
    };

    return _wrapDesktopMouse(
      context,
      provider,
      file,
      DragDropHandler(
        key: ValueKey<String>(_browseItemKey(file)),
        path: file.path,
        isDirectory: false,
        onLongPress: itemLongPress,
        isRemote: file.isRemote,
        remoteItems: file.remoteSource != null ? [file.remoteSource!] : null,
        connection: file.isRemote ? remoteConnection : null,
        child: InkWell(
          onTap: () => _handleItemTap(
            provider,
            isSelectionMode,
            file.path,
            () => provider.openFile(context, file.path),
          ),
          onLongPress: provider.enableDragDrop ? null : itemLongPress,
          child: Stack(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
                decoration: BoxDecoration(
                  color: isSelected
                      ? theme.colorScheme.primaryContainer.withValues(
                          alpha: 0.4,
                        )
                      : isHighlighted
                      ? theme.colorScheme.primary.withValues(alpha: 0.05)
                      : Colors.transparent,
                  border: isHighlighted
                      ? Border(
                          left: BorderSide(
                            color: theme.colorScheme.primary,
                            width: 3,
                          ),
                        )
                      : null,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    GestureDetector(
                      onTap: itemLongPress,
                      child: Container(
                        width: 24,
                        height: 24,
                        decoration: BoxDecoration(
                          color: isSelected
                              ? theme.colorScheme.primary
                              : iconColor.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: _CompactMediaThumbnail(
                            file: file,
                            isSelected: isSelected,
                            iconColor: iconColor,
                            remoteClient: remoteClient,
                            connection: file.isRemote ? remoteConnection : null,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Padding(
                        // Reserve 20px on the right side for the three-dot button to avoid overlapping the text and the button
                        padding: const EdgeInsets.only(right: 20),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              file.name,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                                fontSize: 12,
                              ),
                              maxLines: provider.adaptiveMultiLineNames ? 3 : 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 1),
                            Row(
                              children: [
                                if (!provider.hideTimeAndDate) ...[
                                  Expanded(
                                    child: Text(
                                      FileUtils.formatDateCompact(
                                        file.modified,
                                        use24Hour: provider.use24HourFormat,
                                      ),
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: theme
                                                .textTheme
                                                .bodySmall
                                                ?.color
                                                ?.withValues(alpha: 0.55),
                                            fontSize: 9,
                                            letterSpacing: -0.2,
                                          ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  const SizedBox(width: 3),
                                ],
                                // Under the dual-window narrow panel, "Date + File Size" will be pushed to the upper right corner
                                // Three-dot menu: add elastic shrink and ellipses to the size to avoid text
                                // The 20px reserved for overflow overlaps the button.
                                Flexible(
                                  fit: FlexFit.loose,
                                  child: Text(
                                    FileUtils.formatBytesCompact(file.size, 1),
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: theme.textTheme.bodySmall?.color
                                          ?.withValues(alpha: 0.55),
                                      fontSize: 9,
                                      letterSpacing: -0.2,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                // Installation package: Append the "Installed/Not Installed" mark after the size
                                // (The double-column icon is only 24px and cannot fit the logo below the icon).
                                if (!file.isEncrypted &&
                                    !file.isRemote &&
                                    FileUtils.isInstallPackage(
                                      displayPath,
                                    )) ...[
                                  const SizedBox(width: 4),
                                  Flexible(
                                    child: InstallStatusBadge(
                                      path: file.path,
                                      size: file.size,
                                      modifiedMs:
                                          file.modified.millisecondsSinceEpoch,
                                      compact: true,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // NOTE: This is inside the item builder of SliverChildBuilderDelegate,
              // context is the context of SliverList itself, provider is prohibited from calling here
              // context.select (will trigger SliverWithKeepAliveWidget assertion red screen).
              // The top-level build has used context.watch for overall monitoring, and any changes to the provider will
              // Rebuild the entire list, so just read the current value directly here.
              if (!context.read<FileManagerProvider>().hideActionMenuButtons)
                Positioned(
                  top: 0,
                  right: 0,
                  child: IconButton(
                    icon: const Icon(Icons.more_vert, size: 13),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 18,
                      minHeight: 18,
                    ),
                    onPressed: () {
                      _activatePane(provider);
                      FileActionSheet.show(
                        context,
                        (action) => _handleAction(context, action, file.path),
                        isArchive: FileUtils.isArchive(displayPath),
                        openWith: !file.isDirectory,
                        showShare: !file.isRemote,
                        // Encryption/decryption items will be displayed only when filePath is passed; remote encrypted files will display "Decryption Download" accordingly.
                        filePath: file.path,
                        isEncrypted: file.isEncrypted,
                        isPinned: PinService.isPinned(file.path),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildActiveFilterBanner(
    BuildContext context,
    FileManagerProvider provider,
  ) {
    final theme = Theme.of(context);
    final filter = provider.filterType;
    String label = '';
    IconData icon = Broken.category;
    Color color = theme.colorScheme.primary;

    switch (filter) {
      case FileFilterType.all:
        break;
      case FileFilterType.documents:
        label = L10n.of(context).msg0c36f64f;
        icon = Broken.document;
        color = Colors.blueAccent;
        break;
      case FileFilterType.images:
        label = 'Images only';
        icon = Broken.image;
        color = Colors.purpleAccent;
        break;
      case FileFilterType.audio:
        label = L10n.of(context).msg26b041dd;
        icon = Broken.music;
        color = Colors.greenAccent;
        break;
      case FileFilterType.videos:
        label = 'Videos only';
        icon = Broken.video;
        color = Colors.redAccent;
        break;
      case FileFilterType.archives:
        label = L10n.of(context).msge632ba85;
        icon = Broken.archive;
        color = Colors.brown;
        break;
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 6.0),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: color.withValues(alpha: 0.25), width: 1.2),
        ),
        child: Row(
          children: [
            Icon(icon, color: color, size: 16),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '$label Active',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.9),
                ),
              ),
            ),
            InkWell(
              onTap: () => provider.toggleHideFoldersInFilter(),
              borderRadius: BorderRadius.circular(10),
              child: Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.15),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  provider.hideFoldersInFilter
                      ? Broken.folder
                      : Broken.folder_connection,
                  color: color,
                  size: 13,
                ),
              ),
            ),
            const SizedBox(width: 8),
            InkWell(
              onTap: () => provider.setFilterType(FileFilterType.all),
              borderRadius: BorderRadius.circular(10),
              child: Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.2),
                  shape: BoxShape.circle,
                ),
                child: Icon(Broken.close_square, color: color, size: 13),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CompactMediaThumbnail extends StatefulWidget {
  final FileItemModel file;
  final bool isSelected;
  final Color iconColor;
  final RemoteClient? remoteClient;
  final NetworkConnectionModel? connection;

  const _CompactMediaThumbnail({
    required this.file,
    required this.isSelected,
    required this.iconColor,
    this.remoteClient,
    this.connection,
  });

  @override
  State<_CompactMediaThumbnail> createState() => _CompactMediaThumbnailState();
}

class _CompactMediaThumbnailState extends State<_CompactMediaThumbnail> {
  static final Map<String, Uint8List?> _apkIconCache = {};

  // Icon cache upper limit: APK Each icon can range from several KB to dozens of KB. The number of entries is capped to prevent extreme scenarios.
  // (Tens of thousands of APK directories) The memory grows infinitely; when the limit is exceeded, the oldest written entry is discarded.
  static void _apkIconCachePut(String path, Uint8List? bytes) {
    if (!_apkIconCache.containsKey(path) && _apkIconCache.length >= 500) {
      _apkIconCache.remove(_apkIconCache.keys.first);
    }
    _apkIconCache[path] = bytes;
  }

  Uint8List? _videoThumb;
  Uint8List? _audioThumb;
  Uint8List? _apkIcon;
  Uint8List? _remoteThumb;

  String get _displayPath => widget.file.displayPath;

  @override
  void initState() {
    super.initState();
    // Delay execution until after the first frame to avoid synchronous IO in thumbnail loading from blocking the build phase.
    // Consistent with the pattern of file_grid_item.dart / file_item.dart.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // Remote files give priority to remote thumbnail loading logic (controlled by the "Remote Media Thumbnail" switch)
      if (widget.file.isRemote &&
          widget.remoteClient != null &&
          PreferencesService.getRemoteMediaThumbnailPreview()) {
        _loadRemoteThumb();
      } else if (!widget.file.isRemote && FileUtils.isVideo(_displayPath)) {
        _loadVideoThumb();
      } else if (!widget.file.isRemote && FileUtils.isAudio(_displayPath)) {
        _loadAudioThumb();
      } else if (FileUtils.canExtractApkIcon(_displayPath)) {
        _loadApkIcon();
      }
    });
  }

  @override
  void didUpdateWidget(covariant _CompactMediaThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Any change in path, modification time or size indicates that the file content has been changed and the old thumbnails must be cleared and regenerated.
    // Just judging the path is not enough: after the file with the same name is deleted and rebuilt, the path remains unchanged but the content has changed, and the old thumbnail will be reused incorrectly.
    final fileChanged =
        widget.file.path != oldWidget.file.path ||
        widget.file.modified != oldWidget.file.modified ||
        widget.file.size != oldWidget.file.size;
    if (fileChanged) {
      setState(() {
        _videoThumb = null;
        _audioThumb = null;
        _apkIcon = null;
        _remoteThumb = null;
      });
      if (widget.file.isRemote &&
          widget.remoteClient != null &&
          PreferencesService.getRemoteMediaThumbnailPreview()) {
        _loadRemoteThumb();
      } else if (!widget.file.isRemote && FileUtils.isVideo(_displayPath)) {
        _loadVideoThumb();
      } else if (!widget.file.isRemote && FileUtils.isAudio(_displayPath)) {
        _loadAudioThumb();
      } else if (FileUtils.canExtractApkIcon(_displayPath)) {
        _loadApkIcon();
      }
    }
  }

  Future<void> _loadRemoteThumb() async {
    if (!mounted) return;
    final client = widget.remoteClient;
    if (client == null) return;
    // The remote encryption entry [path] is the ciphertext virtual path (cryptremote://...). The remote client only recognizes the full path of the backend ciphertext.
    // Therefore, downloading must use [remoteSource.path] (consistent with the unified writing method of download/copy in provider).
    final dlPath = widget.file.remoteSource?.path ?? widget.file.path;
    try {
      // Thumbnail cache directory (moved to.nomedia to avoid being indexed by the media library)
      final thumbDir = await MediaThumbnailService.getThumbDir();
      // Add the connection identifier + modified + size to the cache file name:
      // ① The connection identifier distinguishes different remote connections (the same path/modification time/size will also cause cross-connection);
      // ② modified/size Delete and rebuild files with the same name.
      final thumbName = MediaThumbnailService.remoteThumbName(
        widget.connection?.id,
        widget.file.path,
        widget.file.modified,
        widget.file.size,
      );
      final thumbPath = p.join(thumbDir.path, thumbName);
      final thumbFile = File(thumbPath);

      // Check cache
      if (await thumbFile.exists()) {
        final bytes = await thumbFile.readAsBytes();
        if (mounted && bytes.isNotEmpty) {
          if (FileUtils.isVideo(_displayPath)) {
            setState(() => _videoThumb = bytes);
          } else if (FileUtils.isAudio(_displayPath)) {
            setState(() => _audioThumb = bytes);
          } else {
            setState(() => _remoteThumb = bytes);
          }
        }
        return;
      }

      // Download to temporary directory (created asynchronously)
      Directory tempDir;
      try {
        tempDir = Directory('/storage/emulated/0/Z3nF113/cache/temp');
        if (!await tempDir.exists()) await tempDir.create(recursive: true);
      } catch (_) {
        final appDir = await getApplicationDocumentsDirectory();
        tempDir = Directory(p.join(appDir.path, 'Z3nF113', 'cache', 'temp'));
        if (!await tempDir.exists()) await tempDir.create(recursive: true);
      }

      final ext = FileUtils.effectiveExtensionWithDot(widget.file.name);
      final tempPath = p.join(
        tempDir.path,
        MediaThumbnailService.uniqueTempName(ext),
      );

      // Remote connection established
      final isVideo = FileUtils.isVideo(_displayPath);
      final isAudio = FileUtils.isAudio(_displayPath);

      // Video thumbnail: Take the unified entrance (head detection + optional full download), list / grid /
      // The three compact views share the same set of logic to avoid behavior drift.
      if (isVideo) {
        final vBytes = await MediaThumbnailService.generateRemoteVideoThumbnail(
          client: client,
          remotePath: dlPath,
          fileSize: widget.file.size,
          ext: ext,
        );
        if (vBytes != null && vBytes.length > 20) {
          await thumbFile.writeAsBytes(vBytes);
          if (mounted) setState(() => _videoThumb = vBytes);
        }
        return;
      }

      // Only the audio header is taken; the picture is downloaded in its entirety (all subject to serial queue and bandwidth limit constraints).
      await MediaThumbnailService.downloadThumbnailFile(
        client: client,
        remotePath: dlPath,
        localPath: tempPath,
        fileSize: widget.file.size,
        useRange: isAudio,
      );

      // Generate thumbnails
      Uint8List? thumbBytes;
      if (isAudio) {
        thumbBytes = await MediaThumbnailService.generateAudioThumbnail(
          tempPath,
        );
        if (thumbBytes != null && thumbBytes.length > 20) {
          await thumbFile.writeAsBytes(thumbBytes);
          if (mounted) setState(() => _audioThumb = thumbBytes);
        }
      } else {
        // Image: Compressed to a thumbnail cache with the longest side of 512px (automatic fallback to original image direct storage if decoding fails)
        final tempFile = File(tempPath);
        if (tempFile.existsSync()) {
          thumbBytes = await MediaThumbnailService.makeImageThumbBytes(
            tempPath,
            thumbPath,
          );
        }
      }

      // Clean temporary files
      try {
        final tempFile = File(tempPath);
        if (tempFile.existsSync()) await tempFile.delete();
      } catch (_) {}

      if (mounted && thumbBytes != null && thumbBytes.isNotEmpty) {
        if (isVideo) {
          setState(() => _videoThumb = thumbBytes);
        } else if (isAudio) {
          setState(() => _audioThumb = thumbBytes);
        } else {
          setState(() => _remoteThumb = thumbBytes);
        }
      }
    } catch (_) {}
  }

  Future<void> _loadApkIcon() async {
    final path = widget.file.path;
    if (_apkIconCache.containsKey(path)) {
      final cachedIcon = _apkIconCache[path];
      if (mounted && cachedIcon != null) {
        setState(() {
          _apkIcon = cachedIcon;
        });
      }
      return;
    }
    try {
      final iconBytes = await AppManagerService.getApkIcon(path);
      _apkIconCachePut(path, iconBytes);
      if (mounted && iconBytes != null) {
        setState(() {
          _apkIcon = iconBytes;
        });
      }
    } catch (_) {}
  }

  Future<void> _loadAudioThumb() async {
    if (!mounted) return;
    try {
      final mediaProvider = context.read<MediaProvider>();
      final match = mediaProvider.audios
          .where((s) => s.data == widget.file.path)
          .firstOrNull;
      if (match != null) {
        final artwork = await OnAudioQuery().queryArtwork(
          match.id,
          ArtworkType.AUDIO,
          size: 150,
          quality: 50,
        );
        if (mounted && artwork != null && artwork.isNotEmpty) {
          setState(() {
            _audioThumb = artwork;
          });
        }
      }
    } catch (_) {}
  }

  Future<void> _loadVideoThumb() async {
    if (!mounted) return;
    try {
      // mediaProvider.videos returns File (file system scan), not AssetEntity.
      // Unable to use ThumbnailCache.get(asset). Directly use PhotoManager path matching + native generation.
      final assetEntities = await PhotoManager.getAssetListRange(
        start: 0,
        end: 1000,
        type: RequestType.video,
      );
      for (final asset in assetEntities) {
        try {
          final assetPath = await asset.originFile.then((f) => f?.path);
          if (assetPath != null &&
              assetPath.toLowerCase() == widget.file.path.toLowerCase()) {
            final thumbData = await asset.thumbnailDataWithSize(
              const ThumbnailSize.square(300),
              quality: 80,
            );
            if (mounted && thumbData != null && thumbData.isNotEmpty) {
              setState(() {
                _videoThumb = thumbData;
              });
              return;
            }
            break;
          }
        } catch (_) {}
      }

      // Fallback: The file is not in the system album (download directory, NAS mounting directory, etc.),
      // Generate the first frame thumbnail directly from the file path through the native MediaMetadataRetriever.
      final thumbBytes = await MediaThumbnailService.generateVideoThumbnail(
        widget.file.path,
      );
      if (mounted && thumbBytes != null && thumbBytes.isNotEmpty) {
        setState(() {
          _videoThumb = thumbBytes;
        });
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final showMediaPreviews = context.select<FileManagerProvider, bool>(
      (p) => p.showMediaPreviews,
    );
    final isImg = FileUtils.isImage(_displayPath);
    final isVid = FileUtils.isVideo(_displayPath);
    final isAud = FileUtils.isAudio(_displayPath);
    final isApk = FileUtils.canExtractApkIcon(_displayPath);

    if (widget.isSelected) {
      return Icon(
        Broken.tick_circle,
        color: Theme.of(context).colorScheme.onPrimary,
        size: 18,
      );
    }

    // Compressed package: display custom icons with format tags
    if (FileUtils.isArchive(_displayPath)) {
      return ArchiveTypeIcon(
        label: FileUtils.getArchiveTypeLabel(_displayPath),
        color: widget.iconColor,
        iconScale: 18 / 28,
      );
    }

    // Documentation: Show custom icons with formatting tags
    if (FileUtils.isDocument(_displayPath)) {
      return FileTypeIcon(
        icon: FileUtils.getIconForFile(_displayPath),
        label: FileUtils.getDocumentTypeLabel(_displayPath),
        color: widget.iconColor,
        iconScale: 18 / 28,
      );
    }

    if (!showMediaPreviews) {
      // Consistent with single-window _noThumbIcon: installation packages/videos/audio all have type icons to avoid common formats such as remote being displayed as unknown
      if (FileUtils.isInstallPackage(_displayPath)) {
        return FileTypeIcon(
          icon: Icons.android_rounded,
          label: FileUtils.getInstallPackageTypeLabel(_displayPath),
          color: widget.iconColor,
          iconScale: 18 / 28,
        );
      }
      if (isVid) {
        return FileTypeIcon(
          icon: Broken.video,
          label: FileUtils.getVideoTypeLabel(_displayPath),
          color: widget.iconColor,
          iconScale: 18 / 28,
        );
      }
      if (isAud) {
        return FileTypeIcon(
          icon: Broken.music,
          label: FileUtils.getAudioTypeLabel(_displayPath),
          color: widget.iconColor,
          iconScale: 18 / 28,
        );
      }
      if (isImg) {
        return FileTypeIcon(
          icon: Broken.image,
          label: FileUtils.getImageTypeLabel(_displayPath),
          color: widget.iconColor,
          iconScale: 18 / 28,
        );
      }
      return UnknownFileIcon(size: 18);
    }

    // Remote file thumbnails are additionally controlled by the "Remote Media Thumbnails" switch
    final showRemoteThumb =
        !widget.file.isRemote ||
        PreferencesService.getRemoteMediaThumbnailPreview();
    if (!showRemoteThumb) {
      if (FileUtils.isInstallPackage(_displayPath)) {
        return FileTypeIcon(
          icon: Icons.android_rounded,
          label: FileUtils.getInstallPackageTypeLabel(_displayPath),
          color: widget.iconColor,
          iconScale: 18 / 28,
        );
      }
      if (isVid) {
        return FileTypeIcon(
          icon: Broken.video,
          label: FileUtils.getVideoTypeLabel(_displayPath),
          color: widget.iconColor,
          iconScale: 18 / 28,
        );
      }
      if (isAud) {
        return FileTypeIcon(
          icon: Broken.music,
          label: FileUtils.getAudioTypeLabel(_displayPath),
          color: widget.iconColor,
          iconScale: 18 / 28,
        );
      }
      if (isImg) {
        return FileTypeIcon(
          icon: Broken.image,
          label: FileUtils.getImageTypeLabel(_displayPath),
          color: widget.iconColor,
          iconScale: 18 / 28,
        );
      }
      return UnknownFileIcon(size: 18);
    }

    if (isApk && _apkIcon != null) {
      return Image.memory(
        _apkIcon!,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        cacheWidth: 80,
        cacheHeight: 80,
        errorBuilder: (context, error, stackTrace) =>
            Icon(Broken.mobile, color: widget.iconColor, size: 18),
      );
    }

    // Remote file thumbnail (picture/video/audio)
    if (widget.file.isRemote && _remoteThumb != null) {
      return Stack(
        fit: StackFit.expand,
        children: [
          Image.memory(
            _remoteThumb!,
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
            cacheWidth: 80,
            cacheHeight: 80,
            errorBuilder: (context, error, stackTrace) =>
                UnknownFileIcon(size: 18),
          ),
        ],
      );
    }

    if (isImg && widget.file.size > 16) {
      if (_displayPath.toLowerCase().endsWith('.avif')) {
        return AvifImage.file(
          File(widget.file.path),
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          errorBuilder: (context, error, stackTrace) => FileTypeIcon(
            icon: Broken.image,
            label: FileUtils.getImageTypeLabel(_displayPath),
            color: widget.iconColor,
            iconScale: 18 / 28,
          ),
        );
      }
      return Image(
        image: imageProviderForFile(File(widget.file.path), cacheWidth: 80),
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (context, error, stackTrace) => FileTypeIcon(
          icon: Broken.image,
          label: FileUtils.getImageTypeLabel(_displayPath),
          color: widget.iconColor,
          iconScale: 18 / 28,
        ),
      );
    }

    if (isVid && _videoThumb != null) {
      return Stack(
        fit: StackFit.expand,
        children: [
          Image.memory(
            _videoThumb!,
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
            cacheWidth: 80,
            cacheHeight: 80,
            errorBuilder: (context, error, stackTrace) =>
                Icon(Broken.video, color: widget.iconColor, size: 18),
          ),
        ],
      );
    }

    if (isAud && _audioThumb != null) {
      return Stack(
        fit: StackFit.expand,
        children: [
          Image.memory(
            _audioThumb!,
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
            cacheWidth: 80,
            cacheHeight: 80,
            errorBuilder: (context, error, stackTrace) =>
                Icon(Broken.music, color: widget.iconColor, size: 18),
          ),
          Center(
            child: Container(
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.6),
                shape: BoxShape.circle,
              ),
              child: Icon(Broken.music, color: Colors.white, size: 10),
            ),
          ),
        ],
      );
    }

    return Icon(
      FileUtils.getIconForFile(_displayPath),
      color: widget.iconColor,
      size: 18,
    );
  }
}
