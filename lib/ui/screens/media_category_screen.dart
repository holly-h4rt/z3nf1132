import 'dart:async';
import 'dart:io';
import 'package:auto_size_text/auto_size_text.dart';
import 'package:path/path.dart' as path_helper;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:audio_service/audio_service.dart';
import '../../providers/media_provider.dart';
import '../../services/heif_image_provider.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/pin_service.dart';
import '../../services/remote/remote_client.dart';
import '../../services/preferences_service.dart';
import '../../services/category_sync_service.dart';
import '../../services/remote_guard_service.dart';
import '../../services/audio_background_handler.dart';
import '../../core/utils.dart';
import '../../core/navigator_key.dart';
import '../../services/app_manager_service.dart';
import '../../services/media_thumbnail_service.dart';
import '../../services/thumb_byte_cache.dart';
import '../../services/folder_share_service.dart';
import '../../models/media_type.dart';
import 'image_viewer_screen.dart';
import 'video_player/video_player_screen.dart';
import 'audio_player/audio_player_screen.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../widgets/action_bar_button.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../widgets/file_action_dialogs.dart';
import '../widgets/selection_action_bar.dart';
import '../widgets/batch_rename_dialog.dart';
import '../widgets/create_archive_dialog.dart';
import '../widgets/archive_type_icon.dart';
import '../widgets/file_type_icon.dart';
import '../widgets/install_status_badge.dart';
import '../widgets/remote_path_picker.dart';
import '../widgets/circular_progress_dialog.dart';
import 'internal_file_picker_screen.dart';
import 'media_category_settings_screen.dart';
import '../navigation/shell_navigator.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../widgets/progress_overlay.dart';
import '../widgets/progress_ring_shell.dart';
import '../../services/crypt/crypt_operations.dart';
import '../../services/crypt/vault_crypt_service.dart';
import '../widgets/bulk_crypt_actions.dart';
import '../screens/vault_session_unlock_dialog.dart';
import '../screens/crypt_mount_edit_screen.dart';
import '../widgets/crypt_progress_dialog.dart';

/// "View and Sort" menu action in the upper right corner of the media category page
enum _ViewMenuAction {
  sortNewest,
  sortOldest,
  sortDateWise,
  sortNewestGrouped,
  sortOldestGrouped,
  sortSizeLargest,
  sortSizeSmallest,
  viewList,
  viewGrid,
  togglePlayerController,
  toggleShowRemoteFiles,
}

/// Synchronize the menu action in the upper right corner of the category page with the "Backup"
/// menu action on the category page (only local → remote backup, no direction selection).
enum _SyncMenuAction { toggleAuto, backupNow }

/// Category page "Local/Remote" content filtering range
enum _ScopeFilter { local, remote }

class MediaCategoryScreen extends StatefulWidget {
  final MediaType mediaType;
  final AssetPathEntity? album;
  final Function(int)? onNavigateTab;

  /// Folder view drill-down: When non-null, only the media files in the parent directory are
  /// displayed (flat list).
  final String? folderPath;

  const MediaCategoryScreen({
    super.key,
    required this.mediaType,
    this.album,
    this.onNavigateTab,
    this.folderPath,
  });

  @override
  State<MediaCategoryScreen> createState() => _MediaCategoryScreenState();
}

class _MediaCategoryScreenState extends State<MediaCategoryScreen> {
  // Helper: check if artist string is effectively empty (null, empty, or "unknown" from plugin)
  static bool _isUnknownArtist(String? artist) =>
      FileUtils.isUnknownArtist(artist);

  /// Folder display name: The root directory displays "Internal Storage", and the other directory
  /// names are displayed.
  static String _folderDisplayName(String dir) {
    if (dir == '/storage/emulated/0') return 'Internal Storage';
    return path_helper.basename(dir);
  }

  /// Extracts the file path from a media entry (File or SongModel) for use with folder covers.
  static String? _sampleItemPath(dynamic item) {
    if (item is String) return item;
    if (item is FileSystemEntity) return item.path;
    if (item is SongModel) return item.data;
    return null;
  }

  Set<String> _selectedFilePaths = {};
  Set<String> _selectedAssetIds = {};

  bool get _isSelectionMode =>
      _selectedFilePaths.isNotEmpty || _selectedAssetIds.isNotEmpty;

  bool _showFoldersMode = false;
  List<AssetEntity> _albumAssets = [];
  bool _loadingAlbum = false;

  /// The collapsed months in the group view by month (the group header text is the key, and all are
  /// expanded by default)
  final Set<String> _collapsedMonthGroups = <String>{};

  // View mode of current category: true=grid view, false=list view
  late bool _isGridView;

  // Whether to display the "continue playing" audio/video controller (protect privacy)
  late bool _showResumeAudio;
  late bool _showResumeVideo;

  // Whether "automatic synchronization" is turned on for the current category (that is, three directional buttons are displayed in the synchronization menu)
  bool _autoSyncEnabled = false;

  // Whether to display remote files in the current category (if false, only display local files and hide the "local/remote" switch;
  // The "All Projects/Folders" view mode is not affected and will still display normally)
  late bool _showRemoteFiles;

  /// Prevent auto-sync from triggering repeatedly on every rebuild.
  bool _autoSyncTriggered = false;

  /// The current "local/remote" filter range. Display local content by default.
  _ScopeFilter _scopeFilter = _ScopeFilter.local;

  /// GlobalKey for the sync menu, used to keep the menu expanded after toggling the auto-sync
  /// switch.
  final GlobalKey<PopupMenuButtonState<_SyncMenuAction>> _syncMenuKey =
      GlobalKey<PopupMenuButtonState<_SyncMenuAction>>();

  /// Support adding custom remote directory categories → category tags.
  static const Map<MediaType, String> _categoryLabels = {
    MediaType.images: 'Images',
    MediaType.videos: 'Videos',
    MediaType.audios: 'Audio',
    MediaType.documents: 'Documents',
    MediaType.archives: 'Archives',
    MediaType.downloads: 'Download',
    MediaType.apks: 'APKs',
    MediaType.screenshots: 'Screenshots',
  };

  String get _categoryLabel => _categoryLabels[widget.mediaType]!;

  /// Whether this category supports remote synchronization (that is, supports adding custom remote
  /// directories).
  bool get _supportsRemoteSync => _categoryLabels.containsKey(widget.mediaType);

  /// Whether this category supports "all projects/folders" secondary switching (only
  /// pictures/videos/audio have folder view).
  bool get _supportsFolderView =>
      widget.mediaType == MediaType.images ||
      widget.mediaType == MediaType.videos ||
      widget.mediaType == MediaType.audios;

  /// Whether the cloud emblem should be displayed on this path (remote path, or local path synced
  /// to remote).
  bool _showCloudBadge(String path) =>
      path.startsWith('remote://') ||
      CategorySyncService.isSyncedLocalPath(path);

  /// Determine whether a media file belongs to the specified folder tile. Local files are matched
  /// exactly according to the parent directory; if the basename of the folder where the remote file
  /// (remote://) is located is consistent with the basename of the local folder tile, it will be
  /// regarded as the same logical folder (with the provider's folder merging, remote unique files
  /// will not be missed when drilling down).
  bool _belongsToFolder(String itemPath, String folderPath) {
    if (MediaProvider.parentOfPath(itemPath) == folderPath) return true;
    if (itemPath.startsWith('remote://')) {
      final itemFolderName = path_helper.basename(
        MediaProvider.parentOfPath(itemPath),
      );
      final folderName = path_helper.basename(folderPath);
      if (itemFolderName.isNotEmpty && itemFolderName == folderName)
        return true;
    }
    return false;
  }

  /// Move the items that have been pinned to the top of the list to the beginning of the list, and
  /// keep the rest in their original order. Consistent with the browsing page
  /// file_manager_provider's pinned behavior.
  List<T> _applyPinnedOrder<T>(List<T> source, String Function(T) pathOf) {
    if (source.isEmpty) return source;
    final pinned = <T>[];
    final rest = <T>[];
    for (final item in source) {
      if (PinService.isPinned(pathOf(item))) {
        pinned.add(item);
      } else {
        rest.add(item);
      }
    }
    if (pinned.isEmpty) return source;
    return <T>[...pinned, ...rest];
  }

  /// Filter the media list based on the current [_scopeFilter]. Forces only local files to be
  /// returned when [_showRemoteFiles] is off. The filter results are uniformly passed through
  /// [_applyPinnedOrder] to make the pinned items appear in front.
  List<T> _filterByScope<T>(List<T> source, String Function(T) pathOf) {
    final List<T> result;
    if (!_showRemoteFiles) {
      result = source
          .where((item) => !MediaProvider.isRemotePath(pathOf(item)))
          .toList();
    } else if (_scopeFilter == _ScopeFilter.remote) {
      result = source
          .where((item) => MediaProvider.isRemotePath(pathOf(item)))
          .toList();
    } else {
      result = source
          .where((item) => !MediaProvider.isRemotePath(pathOf(item)))
          .toList();
    }
    return _applyPinnedOrder(result, pathOf);
  }

  Future<void> _loadAutoSync() async {
    final enabled = await CategorySyncService.isAutoSyncEnabled(_categoryLabel);
    if (mounted) {
      setState(() {
        _autoSyncEnabled = enabled;
      });
    }
  }

  /// Automatically perform a local→remote backup when opening the category interface (no manual
  /// click required). If automatic backup is not enabled, the file number baseline will only be
  /// recorded when entering for the first time.
  Future<void> _maybeAutoSync() async {
    if (!mounted) return;
    final provider = Provider.of<MediaProvider>(context, listen: false);
    final customPaths = provider.customCategoryPaths[_categoryLabel] ?? [];
    final remotePaths = customPaths
        .where((p) => p.startsWith('remote://'))
        .toList();
    if (remotePaths.isEmpty) return;
    final pairs = await _buildSyncPairs(remotePaths);
    if (pairs.isEmpty) return;
    await _runBackup(pairs, auto: true);
  }

  /// Manual "Backup Now": Perform a local→remote backup. Prompt user when remote path is not added.
  Future<void> _runSyncNow() async {
    final provider = Provider.of<MediaProvider>(context, listen: false);
    final customPaths = provider.customCategoryPaths[_categoryLabel] ?? [];
    final remotePaths = customPaths
        .where((p) => p.startsWith('remote://'))
        .toList();
    if (remotePaths.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).ui_no_remote_path)),
        );
      }
      return;
    }
    final pairs = await _buildSyncPairs(remotePaths);
    if (pairs.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).ui_no_remote_path)),
        );
      }
      return;
    }
    await _runBackup(pairs);
  }

  /// Add local scan paths to the current category.
  Future<void> _addLocalPath() async {
    final fileManager = Provider.of<FileManagerProvider>(
      context,
      listen: false,
    );
    final provider = Provider.of<MediaProvider>(context, listen: false);
    final pickedPaths = await InternalFilePickerScreen.show(
      context,
      rootPath: fileManager.rootPath,
      pickDirectory: true,
    );
    if (pickedPaths != null && pickedPaths.isNotEmpty) {
      for (final p in pickedPaths) {
        provider.addCustomCategoryPath(_categoryLabel, p);
      }
    }
  }

  /// Add remote scan paths to the current category.
  Future<void> _addRemotePath() async {
    final provider = Provider.of<MediaProvider>(context, listen: false);
    final remotePath = await showRemotePathPicker(context);
    if (remotePath != null) {
      provider.addCustomCategoryPath(_categoryLabel, remotePath);
    }
  }

  /// Unified synchronization menu items: fixed 24px icon slot + 12px spacing + text on the left,
  /// ensuring that "Sync Now" and the title of the direction/switch item are left aligned and no
  /// longer obtrusive.
  PopupMenuEntry<_SyncMenuAction> _syncMenuItem(
    _SyncMenuAction value,
    IconData? icon,
    String label,
  ) {
    final theme = Theme.of(context);
    return PopupMenuItem<_SyncMenuAction>(
      value: value,
      child: Row(
        children: [
          SizedBox(
            width: 24,
            child: icon == null
                ? const SizedBox.shrink()
                : Icon(
                    icon,
                    size: 18,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
          ),
          const SizedBox(width: 12),
          Text(label),
        ],
      ),
    );
  }

  /// After toggling the auto-sync switch/selecting an orientation, keep the menu expanded (to avoid
  /// hitting the sync button again).
  void _reopenSyncMenu() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncMenuKey.currentState?.showButtonMenu();
    });
  }

  /// Construct a "file-level" synchronization unit list based on the current category: only the
  /// actual category files are synchronized, not the entire folder. The local source never contains
  /// the remote:// path to prevent loops/duplications caused by synchronizing files in the custom
  /// remote scan path back to the remote again.
  Future<List<CategorySyncPair>> _buildSyncPairs(
    List<String> remotePaths,
  ) async {
    final provider = Provider.of<MediaProvider>(context, listen: false);
    // The local source only takes the actual category files and never contains remote://.
    List<String> localFiles;
    String localDir;
    if (widget.folderPath != null) {
      // Drill down to a folder and perform a backup: the folder must be a local path.
      if (widget.folderPath!.startsWith('remote://')) return [];
      localFiles = _collectCategoryFiles(widget.folderPath);
      // Use the main storage root as the mirror base and keep the drill-down folder name (such as DCIM) in the remote structure.
      localDir = _mirrorRoot(localFiles, fallback: widget.folderPath!);
    } else {
      final customPaths = provider.customCategoryPaths[_categoryLabel] ?? [];
      final localCustom = customPaths
          .where((p) => !p.startsWith('remote://') && p.isNotEmpty)
          .toList();
      if (localCustom.isNotEmpty) {
        // There are customized local scan paths: only the classified files under these paths are collected.
        localFiles = [];
        for (final dir in localCustom) {
          localFiles.addAll(_collectCategoryFiles(dir));
        }
        localDir = _mirrorRoot(localFiles, fallback: localCustom.first);
      } else {
        localFiles = _collectCategoryFiles();
        localDir = _mirrorRoot(localFiles, fallback: '/storage/emulated/0');
      }
    }
    // Only local→remote backup: If there are no local files, there is no backup.
    if (localFiles.isEmpty) return [];

    final pairs = <CategorySyncPair>[];
    for (final remotePath in remotePaths) {
      // The root view uses the remote base directly, and the mirror retains the local relative structure (top directories such as DCIM/Pictures).
      final remoteBase = (widget.folderPath != null)
          ? _appendSegment(remotePath, path_helper.basename(widget.folderPath!))
          : remotePath;
      pairs.add(
        CategorySyncPair(
          localDir: localDir,
          localFiles: localFiles,
          remoteTargetPath: remoteBase,
        ),
      );
    }
    return pairs;
  }

  /// Calculate the mirror base directory: give priority to the main storage root
  /// `/storage/emulated/0`, so that top-level directories such as DCIM/Pictures are retained in the
  /// remote structure; files that are not under the main storage fall back to the longest public
  /// directory.
  String _mirrorRoot(List<String> files, {required String fallback}) {
    if (files.isEmpty) return fallback;
    if (files.every(
      (f) => f.startsWith('/storage/emulated/0/') || f == '/storage/emulated/0',
    )) {
      return '/storage/emulated/0';
    }
    return FileManagerProvider.longestCommonDir(files);
  }

  /// Collect local file paths for the current category (excluding remote://). Can be limited to a
  /// certain folder [scopeDir].
  List<String> _collectCategoryFiles([String? scopeDir]) {
    final provider = Provider.of<MediaProvider>(context, listen: false);
    final List<String> paths = [];
    switch (widget.mediaType) {
      case MediaType.images:
        paths.addAll(provider.images.map((f) => f.path));
        break;
      case MediaType.videos:
        paths.addAll(provider.videos.map((f) => f.path));
        break;
      case MediaType.audios:
        paths.addAll(
          provider.audios
              .where((s) => !s.data.startsWith('remote://'))
              .map((s) => s.data),
        );
        break;
      case MediaType.screenshots:
        paths.addAll(provider.screenshots.map((f) => f.path));
        break;
      case MediaType.documents:
        paths.addAll(provider.documents.map((f) => f.path));
        break;
      case MediaType.archives:
        paths.addAll(provider.archives.map((f) => f.path));
        break;
      case MediaType.downloads:
        paths.addAll(provider.downloads.map((f) => f.path));
        break;
      case MediaType.apks:
        paths.addAll(provider.apks.map((f) => f.path));
        break;
    }
    var result = paths
        .where((p) => !p.startsWith('remote://') && p.isNotEmpty)
        .toList();
    if (scopeDir != null && scopeDir.isNotEmpty) {
      final prefix = scopeDir.endsWith('/') ? scopeDir : '$scopeDir/';
      result = result
          .where((p) => p == scopeDir || p.startsWith(prefix))
          .toList();
    }
    return result;
  }

  /// Append a directory name at the end of serverPath in remote://{connId}|{serverPath}.
  String _appendSegment(String remotePath, String name) {
    final sep = remotePath.indexOf('|');
    if (sep < 0) return remotePath;
    final prefix = remotePath.substring(0, sep + 1);
    final serverPath = remotePath.substring(sep + 1);
    final base = serverPath.endsWith('/') ? serverPath : '$serverPath/';
    return '$prefix$base$name';
  }

  /// Perform local→remote backup. When manually called, a progress dialog box is displayed; when
  /// [auto]=true, it is executed silently (used to turn on automatic backup of the interface).
  /// After completion, the backed up path is recorded to display the cloud emblem.
  Future<void> _runBackup(
    List<CategorySyncPair> pairs, {
    bool auto = false,
  }) async {
    final fm = Provider.of<FileManagerProvider>(context, listen: false);
    if (auto) {
      try {
        await fm.syncCategoryPairs(
          pairs: pairs,
          categoryLabel: _categoryLabel,
          onStatus: (_) {},
        );
        if (mounted) {
          setState(() {}); // Refresh the cloud emblem display (the record has been persisted by the provider)
          // Immediately trigger a media rescan to display local/remote newly added files immediately without waiting for background scanning.
          Provider.of<MediaProvider>(
            context,
            listen: false,
          ).loadMedia(forceRefresh: true);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).ui_sync_done)),
          );
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(L10n.of(context).ui_backup_failed(e.toString())),
            ),
          );
        }
      }
      return;
    }
    final statusNotifier = ValueNotifier<String>(L10n.of(context).ui_syncing);
    // Double-layered ring progress: outer ring = overall (number of processed files/total number of files), inner ring = current file upload progress.
    final progressNotifier = ValueNotifier<({double overall, double? inner})>((
      overall: 0,
      inner: null,
    ));
    var processed = 0;
    var currentName = '';
    final totalFiles = pairs.fold<int>(
      0,
      (sum, p) => sum + p.localFiles.length,
    );
    // File counter ("3/10"): only displayed when there are multiple files.
    final counterNotifier = ValueNotifier<String>('');
    // Progress dialog handle: The dialog is pushed to the **root** Navigator by showDialog, and the category page may be
    // The page in "Nested Navigator in Shell" (ShellNavigator.push) ⇒ You must use the handle to close the dialog.
    // Page context cannot be used (see ProgressDialogHandle of progress_overlay.dart for details).
    final dialogHandle = ProgressDialogHandle();
    void updateProgress(String name, double prog) {
      if (name != currentName) {
        currentName = name;
        processed++;
      }
      final overall = totalFiles > 0
          ? (processed - 1 + prog.clamp(0.0, 1.0)) / totalFiles
          : 0.0;
      progressNotifier.value = (
        overall: overall.clamp(0.0, 1.0),
        inner: prog.clamp(0.0, 1.0),
      );
      // Reuse a unified counter (return null ⇒ not displayed when total <= 1).
      counterNotifier.value =
          ProgressRingShell.counterLabel(processed, totalFiles) ?? '';
    }

    // Close the progress dialog (idempotent, can be called repeatedly; nothing will be done when the dialog is closed).
    void closeDialog() => dialogHandle.close();

    // cancel = true to interrupt synchronization (this flag is checked for each file loop of syncCategoryPairs),
    // Then close the dialog - if you just close the dialog, "Cancel" will look like nothing happened.
    void onCancel() {
      fm.cancelOperation();
      closeDialog();
    }

    // Minimization logic after clicking "Backstage": close the dialog and register the reopen callback,
    // Reopen by calling fm.resumeProgress() from the floating window button on the category page toolbar (to the left of the sort button).
    void onBg() {
      closeDialog();
      fm.minimizeProgress(() {
        CircularProgressDialog.show(
          context: context,
          title: L10n.of(context).ui_backup,
          statusNotifier: statusNotifier,
          progressNotifier: progressNotifier,
          counterNotifier: counterNotifier,
          handle: dialogHandle,
          onCancel: onCancel,
          onBackground: onBg,
        );
      });
    }

    if (mounted) {
      unawaited(
        CircularProgressDialog.show(
          context: context,
          title: L10n.of(context).ui_backup,
          statusNotifier: statusNotifier,
          progressNotifier: progressNotifier,
          counterNotifier: counterNotifier,
          handle: dialogHandle,
          onCancel: onCancel,
          onBackground: onBg,
        ),
      );
    }
    try {
      await fm.syncCategoryPairs(
        pairs: pairs,
        categoryLabel: _categoryLabel,
        onStatus: (s) => statusNotifier.value = s,
        onProgress: (name, size, prog) {
          statusNotifier.value = name;
          updateProgress(name, prog);
        },
      );
      if (mounted) {
        progressNotifier.value = (overall: 1.0, inner: null);
        fm.clearMinimizedProgress();
        closeDialog();
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(L10n.of(context).ui_sync_done)));
        setState(() {}); // Refresh the cloud emblem display (the record has been persisted by the provider)
        // Immediately trigger a media rescan to display local/remote newly added files immediately without waiting for background scanning.
        Provider.of<MediaProvider>(
          context,
          listen: false,
        ).loadMedia(forceRefresh: true);
      }
    } catch (e) {
      if (mounted) {
        fm.clearMinimizedProgress();
        closeDialog();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            // If the user clicks "Cancel", it will not be considered a failure and a neutral prompt will be given.
            content: Text(
              fm.isOperationCancelled
                  ? L10n.of(context).msga45bac47
                  : L10n.of(context).ui_backup_failed(e.toString()),
            ),
          ),
        );
      }
    }
  }

  @override
  void initState() {
    super.initState();
    // The ticker of the shimmer placeholder animation is now held by [_CategoryShimmerLoading] itself:
    // It is created when the placeholder appears and is destroyed when the placeholder disappears (data arrives). The original page level here
    // `..repeat()` is still idling after loading, and the category page is a resident tab on the first screen (IndexedStack
    // Keep-alive), which is equivalent to making frame scheduling never enter idle, consuming CPU and power in vain.

    if (widget.album == null &&
        widget.folderPath == null &&
        (widget.mediaType == MediaType.images ||
            widget.mediaType == MediaType.videos ||
            widget.mediaType == MediaType.audios)) {
      // Independent memory folder/all project viewing mode by category; video/audio default folder viewing, picture default all projects
      final defaultFolders =
          widget.mediaType == MediaType.videos ||
          widget.mediaType == MediaType.audios;
      _showFoldersMode = PreferencesService.getPreferFoldersInMedia(
        widget.mediaType.name,
        defaultValue: defaultFolders,
      );
    }

    // Initialize view mode by category: default grid for pictures/screenshots, default list for the rest
    final defaultGrid =
        widget.mediaType == MediaType.images ||
        widget.mediaType == MediaType.screenshots;
    _isGridView = PreferencesService.getMediaCategoryGridView(
      widget.mediaType.name,
      defaultValue: defaultGrid,
    );

    // Load player controller display status, displayed by default
    _showResumeAudio = PreferencesService.getShowResumeAudio();
    _showResumeVideo = PreferencesService.getShowResumeVideo();

    // Load the current category "Show remote files" switch, which is enabled by default (maintain the existing behavior)
    _showRemoteFiles = PreferencesService.getShowRemoteFilesInCategory(
      widget.mediaType.name,
    );

    // Preload classification synchronization cache (Yunhui judgment needs to be ready before the first frame)
    CategorySyncService.init();
    // If it is entered through the "Remote Folder" drill-down, it defaults to the remote scope, otherwise it defaults to the local scope.
    // Otherwise, the new page _scopeFilter will fall back to the default local and filter out the files in the remote folder according to the local scope → it will be blank after drilling down.
    if (widget.folderPath != null &&
        MediaProvider.isRemotePath(widget.folderPath!)) {
      // When remote protection is turned on and not unlocked: enter the remote range only after passing the verification PIN (then pop up the verification page after the first frame)
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        if (await RemoteGuardService.guard(context) && mounted) {
          setState(() => _scopeFilter = _ScopeFilter.remote);
        }
      });
    }
    // Load the "auto-sync" switch for this category
    _loadAutoSync();

    if (widget.album != null) {
      _loadAlbumAssets();
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        try {
          Permission.manageExternalStorage.isGranted.then((hasFullPermission) {
            if (hasFullPermission) {
              context.read<MediaProvider>().loadMedia();
            }
          });
        } catch (_) {}
      });
    }

    // The logic of "Entering a non-media category triggers a recursive scan of the default directory" has been removed: start pre-scan
    // (MediaStore index, millisecond level) has been covered, and entering categories no longer triggers full recursion.
  }

  Future<void> _loadAlbumAssets() async {
    setState(() => _loadingAlbum = true);
    try {
      final count = await widget.album!.assetCountAsync;
      final assets = await widget.album!.getAssetListPaged(
        page: 0,
        size: count,
      );
      if (mounted) {
        setState(() {
          _albumAssets = assets;
          _loadingAlbum = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loadingAlbum = false);
    }
  }

  String get _title {
    if (widget.album != null) {
      return widget.album!.name;
    }
    if (widget.folderPath != null) {
      return _folderDisplayName(widget.folderPath!);
    }
    switch (widget.mediaType) {
      case MediaType.images:
        return L10n.of(context).cat_images;
      case MediaType.videos:
        return L10n.of(context).cat_videos;
      case MediaType.audios:
        return L10n.of(context).cat_audios;
      case MediaType.documents:
        return L10n.of(context).cat_documents;
      case MediaType.archives:
        return L10n.of(context).msgc806d0fa;
      case MediaType.downloads:
        return L10n.of(context).cat_downloads;
      case MediaType.apks:
        return L10n.of(context).msg03070d08;
      case MediaType.screenshots:
        return L10n.of(context).cat_screenshots;
    }
  }

  /// Whether the current category belongs to the non-media category "No system index, full
  /// recursive scan required".
  bool get _isNonMediaScanType =>
      widget.mediaType == MediaType.documents ||
      widget.mediaType == MediaType.archives ||
      widget.mediaType == MediaType.downloads ||
      widget.mediaType == MediaType.apks;

  /// Provider list corresponding to non-media categories (used to determine whether it is empty
  /// during background scanning).
  List _nonMediaListFor(MediaProvider provider) {
    switch (widget.mediaType) {
      case MediaType.documents:
        return provider.documents;
      case MediaType.archives:
        return provider.archives;
      case MediaType.downloads:
        return provider.downloads;
      case MediaType.apks:
        return provider.apks;
      default:
        return const [];
    }
  }

  IconData get _emptyIcon {
    switch (widget.mediaType) {
      case MediaType.images:
        return Broken.image;
      case MediaType.videos:
        return Broken.video;
      case MediaType.audios:
        return Broken.music;
      case MediaType.documents:
        return Broken.document;
      case MediaType.archives:
        return Broken.box;
      case MediaType.downloads:
        return Broken.document_download;
      case MediaType.apks:
        return Icons.android_rounded;
      case MediaType.screenshots:
        return Broken.mobile;
    }
  }

  void _toggleSelection(String? filePath, String? assetId) {
    setState(() {
      if (filePath != null && filePath.isNotEmpty) {
        if (_selectedFilePaths.contains(filePath)) {
          _selectedFilePaths.remove(filePath);
        } else {
          _selectedFilePaths.add(filePath);
        }
      }
      if (assetId != null && assetId.isNotEmpty) {
        if (_selectedAssetIds.contains(assetId)) {
          _selectedAssetIds.remove(assetId);
        } else {
          _selectedAssetIds.add(assetId);
        }
      }
    });
    // The multi-select state of this page is the local state of the page (does not enter activeTab.selectedPaths), and is reported to the shell separately.
    // Let the outer 4-tab retract and the operation bar of this page be attached to the bottom.
    ShellNavigator.setChildSelectionMode(_isSelectionMode);
  }

  void _selectAll(MediaProvider provider) {
    final filePaths = <String>{};
    final assetIds = <String>{};
    // The modification time of the candidate entry (for use by "Select all and only select the current month" under grouping by month)
    final pathDates = <String, DateTime>{};
    final isLocal = _scopeFilter == _ScopeFilter.local;

    if (widget.mediaType == MediaType.images) {
      // When drilling down into a folder, screenshots are also included in the folder (consistent with the build display list), and screenshots need to be traversed at the same time.
      // And only the files in the current folder are selected (if folderPath is null for all projects, select all)
      final imageSources = widget.folderPath != null
          ? <dynamic>[...provider.images, ...provider.screenshots]
          : provider.images;
      for (final e in imageSources) {
        if (e is FileSystemEntity) {
          if (widget.folderPath != null &&
              !_belongsToFolder(e.path, widget.folderPath!))
            continue;
          final isRemote = e.path.startsWith('remote://');
          if (isLocal ? !isRemote : isRemote) {
            filePaths.add(e.path);
            pathDates[e.path] = _getItemDateTime(e);
          }
        }
      }
    } else if (widget.mediaType == MediaType.videos) {
      for (final e in provider.videos) {
        if (e is FileSystemEntity) {
          if (widget.folderPath != null &&
              !_belongsToFolder(e.path, widget.folderPath!))
            continue;
          final isRemote = e.path.startsWith('remote://');
          if (isLocal ? !isRemote : isRemote) {
            filePaths.add(e.path);
            pathDates[e.path] = _getItemDateTime(e);
          }
        }
      }
    } else if (widget.mediaType == MediaType.screenshots) {
      for (final e in provider.screenshots) {
        if (e is FileSystemEntity) {
          if (widget.folderPath != null &&
              !_belongsToFolder(e.path, widget.folderPath!))
            continue;
          final isRemote = e.path.startsWith('remote://');
          if (isLocal ? !isRemote : isRemote) {
            filePaths.add(e.path);
            pathDates[e.path] = _getItemDateTime(e);
          }
        }
      }
    } else if (widget.mediaType == MediaType.audios) {
      for (final e in provider.audios) {
        final p = e.data;
        if (p.isEmpty) continue;
        if (widget.folderPath != null &&
            !_belongsToFolder(p, widget.folderPath!))
          continue;
        filePaths.add(p);
        pathDates[p] = _getItemDateTime(e);
      }
    } else if (widget.mediaType == MediaType.archives) {
      for (final e in provider.archives) {
        if (widget.folderPath != null &&
            !_belongsToFolder(e.path, widget.folderPath!))
          continue;
        final isRemote = e.path.startsWith('remote://');
        if (isLocal ? !isRemote : isRemote) {
          filePaths.add(e.path);
          pathDates[e.path] = _getItemDateTime(e);
        }
      }
    } else if (widget.mediaType == MediaType.downloads) {
      for (final e in provider.downloads) {
        if (widget.folderPath != null &&
            !_belongsToFolder(e.path, widget.folderPath!))
          continue;
        final isRemote = e.path.startsWith('remote://');
        if (isLocal ? !isRemote : isRemote) {
          filePaths.add(e.path);
          pathDates[e.path] = _getItemDateTime(e);
        }
      }
    } else if (widget.mediaType == MediaType.apks) {
      for (final e in provider.apks) {
        if (widget.folderPath != null &&
            !_belongsToFolder(e.path, widget.folderPath!))
          continue;
        final isRemote = e.path.startsWith('remote://');
        if (isLocal ? !isRemote : isRemote) {
          filePaths.add(e.path);
          pathDates[e.path] = _getItemDateTime(e);
        }
      }
    } else if (widget.mediaType == MediaType.documents) {
      for (final e in provider.documents) {
        if (widget.folderPath != null &&
            !_belongsToFolder(e.path, widget.folderPath!))
          continue;
        final isRemote = e.path.startsWith('remote://');
        if (isLocal ? !isRemote : isRemote) {
          filePaths.add(e.path);
          pathDates[e.path] = _getItemDateTime(e);
        }
      }
    }

    // When activated by monthly grouping, "Select All" will only select files in the month to which the currently selected entry belongs;
    // Keep all selected when not currently selected, selected across months, or when the date is unknown.
    final sortOrder = provider.getSortOrderForCategory(_categoryLabel);
    final isGroupedSort =
        sortOrder == MediaSortOrder.newestGrouped ||
        sortOrder == MediaSortOrder.oldestGrouped;
    if (isGroupedSort && _selectedFilePaths.isNotEmpty) {
      String? targetMonth;
      var singleMonth = true;
      for (final p in _selectedFilePaths) {
        final d = pathDates[p];
        if (d == null || d.millisecondsSinceEpoch <= 0) {
          singleMonth = false;
          break;
        }
        final k = _monthKeyOf(d);
        if (targetMonth == null) {
          targetMonth = k;
        } else if (targetMonth != k) {
          singleMonth = false;
          break;
        }
      }
      if (singleMonth && targetMonth != null) {
        final m = targetMonth;
        filePaths.removeWhere(
          (p) => pathDates[p] == null || _monthKeyOf(pathDates[p]!) != m,
        );
      }
    }

    setState(() {
      _selectedFilePaths = filePaths;
      _selectedAssetIds = assetIds;
    });
    ShellNavigator.setChildSelectionMode(_isSelectionMode);
  }

  /// Month grouping key (used for "select all and only select the current month" grouped by month)
  String _monthKeyOf(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}';

  void _clearSelection() {
    setState(() {
      _selectedFilePaths.clear();
      _selectedAssetIds.clear();
    });
    ShellNavigator.setChildSelectionMode(_isSelectionMode);
  }

  @override
  void dispose() {
    // Reset the shell selection state when leaving this page to prevent the 4-tab from being hidden after returning to the home page.
    ShellNavigator.setChildSelectionMode(false);
    super.dispose();
  }

  Future<void> _handleCopyCut(bool isCut) async {
    final fm = context.read<FileManagerProvider>();
    // Distinguish between remote and local selections.
    final remoteSelected = _selectedFilePaths
        .where((p) => p.startsWith('remote://'))
        .toList();
    final localSelected = _selectedFilePaths
        .where((p) => !p.startsWith('remote://'))
        .toList();
    final paths = localSelected.toList();
    if (_selectedAssetIds.isNotEmpty) {
      final provider = context.read<MediaProvider>();
      final allAssets = [
        ...provider.images,
        ...provider.videos,
        ...provider.screenshots,
      ];
      for (final id in _selectedAssetIds) {
        final match = allAssets.where((a) => a.id == id).firstOrNull;
        if (match != null) {
          final f = await match.file;
          if (f != null) paths.add(f.path);
        }
      }
    }

    // Remote files are added to the remote clipboard (for remote browsing pages to paste).
    if (remoteSelected.isNotEmpty) {
      final byConn = <String, List<String>>{};
      for (final rp in remoteSelected) {
        final parts = FileManagerProvider.parseRemotePathParts(rp);
        if (parts == null) continue;
        (byConn[parts[0]] ??= []).add(rp);
      }
      if (byConn.length == 1) {
        final conn = FileManagerProvider.connectionForRemotePath(
          remoteSelected.first,
        );
        if (conn != null) {
          final items = remoteSelected.map((rp) {
            final parts = FileManagerProvider.parseRemotePathParts(rp)!;
            final serverName = parts[1].split('/').last;
            return RemoteFileItem(
              name: serverName,
              path: parts[1],
              isDirectory: false,
              size: 0,
              modified: DateTime.now(),
            );
          }).toList();
          fm.setRemoteClipboard(items, isCut: isCut, connection: conn);
        }
      }
    }

    if (paths.isNotEmpty) {
      fm.setClipboard(paths, isCut: isCut);
    }
    if ((paths.isNotEmpty || remoteSelected.isNotEmpty) && mounted) {
      final total = paths.length + remoteSelected.length;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            isCut
                ? L10n.of(context).ui_cut_count(total)
                : L10n.of(context).ui_copied_count(total),
          ),
        ),
      );
      _clearSelection();
    }
  }

  Future<void> _handleDelete() async {
    final count = _selectedFilePaths.length + _selectedAssetIds.length;
    if (count == 0) return;

    // Preview the entry before deleting: use basename directly for the file path; use AssetEntity.title for the album entry
    // (The title of PhotoManager is the file name, which can be obtained synchronously. There is no need to wait like after confirmation.
    // file disk). Use Map to build indexes to avoid square-level matching of "number of selections × total number of media libraries".
    final previewAssets = <String, AssetEntity>{};
    if (_selectedAssetIds.isNotEmpty) {
      final mp = context.read<MediaProvider>();
      for (final a in [...mp.images, ...mp.videos, ...mp.screenshots]) {
        previewAssets[a.id] = a;
      }
    }
    final previewItems = <DeleteConfirmItem>[
      ...FileActionDialogs.itemsFromPaths(_selectedFilePaths).items,
      for (final id in _selectedAssetIds)
        DeleteConfirmItem(
          name: previewAssets[id]?.title ?? id,
          isDirectory: false,
        ),
    ];

    final (confirm, toTrash) = await FileActionDialogs.showDeleteConfirmDialog(
      context,
      content: L10n.of(context).count1(count),
      // Mixed local + remote selection: When remote entries are included, the "Move to Recycle Bin" checkbox is grayed out and disabled.
      // (Remote deletion does not go through the recycle bin); the album AssetEntity is always local and does not affect the judgment.
      items: DeleteConfirmItems.from(
        previewItems,
        recycleBinSupported: FileActionDialogs.pathsSupportRecycleBin(
          _selectedFilePaths,
        ),
      ),
    );

    if (confirm == true && mounted) {
      final mediaProvider = context.read<MediaProvider>();
      final filePaths = _selectedFilePaths
          .where((p) => !p.startsWith('remote://'))
          .toList();
      final remotePaths = _selectedFilePaths
          .where((p) => p.startsWith('remote://'))
          .toList();
      final assetIds = _selectedAssetIds.toList();

      if (_selectedAssetIds.isNotEmpty) {
        final allAssets = [
          ...mediaProvider.images,
          ...mediaProvider.videos,
          ...mediaProvider.screenshots,
        ];
        for (final id in assetIds) {
          final match = allAssets.where((a) => a.id == id).firstOrNull;
          if (match != null) {
            final f = await match.file;
            if (f != null) filePaths.add(f.path);
          }
        }
      }

      // Remote files are deleted remotely.
      if (remotePaths.isNotEmpty) {
        await FileManagerProvider.deleteRemotePaths(remotePaths);
      }
      if (filePaths.isNotEmpty || assetIds.isNotEmpty) {
        await mediaProvider.deleteMediaItems(
          filePaths: filePaths,
          assetIds: assetIds,
          toTrash: toTrash,
        );
      }
      // Instantly trim the list after local deletion (no need to rescan the entire list), and force a rescan of the customized remote path after remote deletion
      if (filePaths.isNotEmpty) {
        mediaProvider.pruneDeletedMediaPaths(filePaths);
      }
      if (remotePaths.isNotEmpty) {
        await mediaProvider.loadMedia(forceRefresh: true);
      }
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(L10n.of(context).count2(count))));
        _clearSelection();
      }
    }
  }

  Future<void> _handlePaste() async {
    final fm = context.read<FileManagerProvider>();
    if (!fm.hasClipboard) return;

    String destDir = '/storage/emulated/0/Download';
    if (widget.mediaType == MediaType.documents)
      destDir = '/storage/emulated/0/Documents';
    if (widget.mediaType == MediaType.archives)
      destDir = '/storage/emulated/0/Download';
    if (widget.mediaType == MediaType.apks)
      destDir = '/storage/emulated/0/Download';

    final dir = Directory(destDir);
    if (!dir.existsSync()) dir.createSync(recursive: true);

    int pastedCount = 0;
    for (final src in fm.clipboardPaths) {
      try {
        final f = File(src);
        if (f.existsSync()) {
          final target = '${dir.path}/${src.split('/').last}';
          if (fm.isCut) {
            f.renameSync(target);
          } else {
            f.copySync(target);
          }
          pastedCount++;
        }
      } catch (_) {}
    }

    fm.clearClipboard();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          L10n.of(context).pastedcountdestdir(pastedCount, destDir),
        ),
      ),
    );
    await context.read<MediaProvider>().loadMedia(forceRefresh: true);
  }

  Future<void> _handleShare() async {
    final count = _selectedFilePaths.length + _selectedAssetIds.length;
    if (count == 0) return;

    final filePaths = _selectedFilePaths.toList();
    if (_selectedAssetIds.isNotEmpty) {
      final mediaProvider = context.read<MediaProvider>();
      final allAssets = [
        ...mediaProvider.images,
        ...mediaProvider.videos,
        ...mediaProvider.screenshots,
      ];
      for (final id in _selectedAssetIds) {
        final match = allAssets.where((a) => a.id == id).firstOrNull;
        if (match != null) {
          final f = await match.file;
          if (f != null) filePaths.add(f.path);
        }
      }
    }

    final exist = filePaths.where(FileSystemEntity.isFileSync).toList();
    if (exist.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(L10n.of(context).msgfadbb0bc)));
      }
      return;
    }

    // ⚠️ You must go to [FolderShareService] instead of directly connecting to `Share.shareXFiles`:
    // There is only one entrance for full library sharing, and JPEG/PNG will pop up the "normal sharing/safe sharing" option.
    // The previous two places on the category page (this method is directly connected to the "share" item of _showSingleItemOptions)
    // `Share.shareXFiles`, causing "Safe Sharing" to only appear in the image viewer/file manager.
    // There is no three-dot menu on the category page (multiple entries are inconsistent).
    await FolderShareService.sharePaths(context, exist);
  }

  Future<void> _handleBatchRename() async {
    final count = _selectedFilePaths.length + _selectedAssetIds.length;
    if (count == 0) return;

    final mediaProvider = context.read<MediaProvider>();
    final filePaths = _selectedFilePaths.toList();
    final assetIds = _selectedAssetIds.toList();

    if (assetIds.isNotEmpty) {
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => const Center(child: CircularProgressIndicator()),
      );

      try {
        final allAssets = [
          ...mediaProvider.images,
          ...mediaProvider.videos,
          ...mediaProvider.screenshots,
        ];
        for (final id in assetIds) {
          final match = allAssets.where((a) => a.id == id).firstOrNull;
          if (match != null) {
            final f = await match.file;
            if (f != null) filePaths.add(f.path);
          }
        }
      } catch (e) {
        debugPrint('Error resolving assets: $e');
      } finally {
        if (mounted) {
          Navigator.pop(context);
        }
      }
    }

    if (filePaths.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(L10n.of(context).msg3ad97542)));
      }
      return;
    }

    if (filePaths.length == 1) {
      if (mounted) {
        final filePath = filePaths.first;
        final currentName = path_helper.basename(filePath);
        final newName = await FileActionDialogs.showRenameDialog(
          context,
          currentName: currentName,
          title: L10n.of(context).msgc8ce4b36,
          hint: L10n.of(context).msgf139c5cf,
          actionText: L10n.of(context).msgc8ce4b36,
        );
        if (newName != null && newName.isNotEmpty && mounted) {
          if (filePath.startsWith('remote://')) {
            final ok = await FileManagerProvider.renameRemotePath(
              filePath,
              newName,
            );
            if (!ok && mounted) {
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text(L10n.of(context).rename_failed)));
              return;
            }
          } else {
            try {
              await context.read<FileManagerProvider>().renameFile(
                filePath,
                newName,
              );
            } catch (e) {
              if (mounted) {
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(SnackBar(content: Text(L10n.of(context).e25(e))));
              }
              return;
            }
          }
          _clearSelection();
          await context.read<MediaProvider>().loadMedia(forceRefresh: true);
        }
      }
      return;
    }

    if (!mounted) return;

    // Batch rename remote files (local still uses BatchRenameDialog).
    if (filePaths.every((p) => p.startsWith('remote://'))) {
      final baseName = await FileActionDialogs.showRenameDialog(
        context,
        currentName: path_helper.basename(filePaths.first),
        title: L10n.of(context).msgc8ce4b36,
        hint: L10n.of(context).msgf139c5cf,
        actionText: L10n.of(context).msgc8ce4b36,
      );
      if (baseName != null && baseName.isNotEmpty && mounted) {
        await FileManagerProvider.renameRemotePaths(filePaths, baseName);
        _clearSelection();
        await context.read<MediaProvider>().loadMedia(forceRefresh: true);
      }
      return;
    }

    await showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.55),
      builder: (ctx) => BatchRenameDialog(
        provider: context.read<FileManagerProvider>(),
        selectedPaths: filePaths,
      ),
    );

    if (mounted) {
      _clearSelection();
      await context.read<MediaProvider>().loadMedia(forceRefresh: true);
    }
  }

  Future<void> _showPropertiesDialog({
    String? singleFilePath,
    String? singleAssetId,
  }) async {
    final resolved = <String>[];
    if (singleFilePath != null) {
      resolved.add(singleFilePath);
    } else {
      resolved.addAll(_selectedFilePaths);
    }

    final assetIds = singleAssetId != null
        ? [singleAssetId]
        : _selectedAssetIds.toList();
    if (assetIds.isNotEmpty) {
      final mediaProvider = context.read<MediaProvider>();
      final allAssets = [
        ...mediaProvider.images,
        ...mediaProvider.videos,
        ...mediaProvider.screenshots,
      ];
      for (final id in assetIds) {
        final match = allAssets.where((a) => a.id == id).firstOrNull;
        if (match == null) continue;
        final f = await match.file;
        if (f != null) resolved.add(f.path);
      }
    }

    if (!mounted || resolved.isEmpty) return;
    final fileProvider = context.read<FileManagerProvider>();
    showDialog(
      context: context,
      builder: (ctx) => PropertiesModalDialog(
        selectedPaths: resolved,
        provider: fileProvider,
      ),
    );
  }

  Future<void> _showSingleItemOptions({
    required String name,
    String? filePath,
    String? assetId,
  }) async {
    final bool isEncrypted =
        filePath != null && await CryptOperations.isEncryptedFile(filePath);
    if (!mounted) return;
    return ActionGridSheet.show(
      context,
      items: <ActionItem>[
        if (filePath != null && FileUtils.isArchive(filePath))
          ActionItem(
            icon: Broken.archive,
            label: L10n.of(context).ui_extract,
            onTap: () {
              context.read<FileManagerProvider>().extractArchiveDirectly(
                context,
                filePath,
              );
            },
          ),
        ActionItem(
          icon: Broken.document_copy,
          label: L10n.of(context).ui_copy,
          onTap: () async {
            if (filePath != null && filePath.startsWith('remote://')) {
              context.read<FileManagerProvider>().copyRemotePathToClipboard(
                filePath,
                isCut: false,
              );
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Copied $name to clipboard')),
                );
              }
              return;
            }
            String? target = filePath;
            if (assetId != null) {
              final provider = context.read<MediaProvider>();
              final allAssets = [
                ...provider.images,
                ...provider.videos,
                ...provider.screenshots,
              ];
              final match = allAssets.where((a) => a.id == assetId).firstOrNull;
              if (match != null) {
                final f = await match.file;
                target = f?.path;
              }
            }
            if (target != null && mounted) {
              context.read<FileManagerProvider>().setClipboard([
                target,
              ], isCut: false);
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('Copied $name to clipboard')),
              );
            }
          },
        ),
        ActionItem(
          icon: Broken.scissor,
          label: L10n.of(context).ui_cut,
          onTap: () async {
            if (filePath != null && filePath.startsWith('remote://')) {
              context.read<FileManagerProvider>().copyRemotePathToClipboard(
                filePath,
                isCut: true,
              );
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Cut $name to clipboard')),
                );
              }
              return;
            }
            String? target = filePath;
            if (assetId != null) {
              final provider = context.read<MediaProvider>();
              final allAssets = [
                ...provider.images,
                ...provider.videos,
                ...provider.screenshots,
              ];
              final match = allAssets.where((a) => a.id == assetId).firstOrNull;
              if (match != null) {
                final f = await match.file;
                target = f?.path;
              }
            }
            if (target != null && mounted) {
              context.read<FileManagerProvider>().setClipboard([
                target,
              ], isCut: true);
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text('Cut $name to clipboard')));
            }
          },
        ),
        ActionItem(
          icon: Broken.trash,
          label: L10n.of(context).ui_delete,
          destructive: true,
          onTap: () async {
            if (filePath != null && filePath.startsWith('remote://')) {
              final ok = await FileManagerProvider.deleteRemotePath(filePath);
              if (ok && mounted) {
                await context.read<MediaProvider>().loadMedia(
                  forceRefresh: true,
                );
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(L10n.of(context).name(name))),
                );
              } else if (mounted) {
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(SnackBar(content: Text(L10n.of(context).delete_failed)));
              }
              return;
            }
            final (confirm, toTrash) = await FileActionDialogs.showDeleteConfirmDialog(
              context,
              content: L10n.of(context).msgee14ee27,
              items: DeleteConfirmItems.from([
                DeleteConfirmItem(name: name, isDirectory: false),
              ]),
            );
            if (confirm == true && mounted) {
              final mediaProvider = context.read<MediaProvider>();
              List<String> files = [];
              if (filePath != null) files.add(filePath);
              if (assetId != null) {
                final allAssets = [
                  ...mediaProvider.images,
                  ...mediaProvider.videos,
                  ...mediaProvider.screenshots,
                ];
                final match = allAssets
                    .where((a) => a.id == assetId)
                    .firstOrNull;
                if (match != null) {
                  final f = await match.file;
                  if (f != null) files.add(f.path);
                }
              }
              await mediaProvider.deleteMediaItems(
                filePaths: files,
                assetIds: assetId != null ? [assetId] : [],
                toTrash: toTrash,
              );
              if (files.isNotEmpty) {
                mediaProvider.pruneDeletedMediaPaths(files);
              }
              if (mounted) {
                setState(() {});
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(L10n.of(context).name(name))),
                );
              }
            }
          },
        ),
        if (filePath != null)
          ActionItem(
            icon: Broken.edit,
            label: L10n.of(context).msgc8ce4b36,
            onTap: () async {
              if (filePath!.startsWith('remote://')) {
                final currentName = path_helper.basename(filePath!);
                final newName = await FileActionDialogs.showRenameDialog(
                  context,
                  currentName: currentName,
                  title: L10n.of(context).msgc8ce4b36,
                  hint: L10n.of(context).msgf139c5cf,
                  actionText: L10n.of(context).msgc8ce4b36,
                );
                if (newName != null && newName.isNotEmpty && mounted) {
                  final ok = await FileManagerProvider.renameRemotePath(
                    filePath!,
                    newName,
                  );
                  if (ok && mounted) {
                    await context.read<MediaProvider>().loadMedia(
                      forceRefresh: true,
                    );
                  } else if (mounted) {
                    ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(SnackBar(content: Text(L10n.of(context).rename_failed)));
                  }
                }
                return;
              }
              final currentName = path_helper.basename(filePath!);
              final newName = await FileActionDialogs.showRenameDialog(
                context,
                currentName: currentName,
                title: L10n.of(context).msgc8ce4b36,
                hint: L10n.of(context).msgf139c5cf,
                actionText: L10n.of(context).msgc8ce4b36,
              );
              if (newName != null && newName.isNotEmpty && mounted) {
                try {
                  await context.read<FileManagerProvider>().renameFile(
                    filePath!,
                    newName,
                  );
                } catch (e) {
                  if (mounted) {
                    ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(SnackBar(content: Text(L10n.of(context).e25(e))));
                  }
                  return;
                }
                context.read<MediaProvider>().loadMedia(forceRefresh: true);
              }
            },
          ),
        if (filePath != null)
          ActionItem(
            icon: Broken.folder_open,
            label: L10n.of(context).msgcd8264f1,
            onTap: () {
              if (filePath!.startsWith('remote://')) {
                context.read<FileManagerProvider>().showRemoteFileInLocation(
                  filePath!,
                );
              } else {
                context.read<FileManagerProvider>().showFileInLocation(
                  filePath!,
                );
              }
              Navigator.popUntil(context, (route) => route.isFirst);
              widget.onNavigateTab?.call(1);
            },
          ),
        if (filePath != null)
          ActionItem(
            icon: Broken.eye,
            label: L10n.of(context).msg2a4cfb07,
            onTap: () {
              context.read<FileManagerProvider>().showOpenWithSheet(
                context,
                filePath!,
              );
            },
          ),
        if (filePath != null)
          ActionItem(
            icon: Broken.box_add,
            label: L10n.of(context).ui_compress,
            onTap: () async {
              final fm = context.read<FileManagerProvider>();
              final currentName = path_helper.basename(filePath!);
              final res = await CreateArchiveDialog.show(
                context,
                initialName: currentName,
                isMultiSelection: false,
              );
              if (res != null) {
                final rootContext = navigatorKey.currentContext ?? context;
                await fm.createArchive(
                  archiveName: res.archiveName,
                  format: res.format,
                  compressionLevel: res.compressionLevel,
                  password: res.password,
                  splitSizeMB: res.splitSizeMB,
                  deleteSource: res.deleteSource,
                  separateArchives: res.separateArchives,
                  targetPaths: [filePath!],
                  context: rootContext,
                );
              }
            },
          ),
        if (filePath != null)
          ActionItem(
            icon: isEncrypted ? Broken.unlock : Broken.lock,
            label: isEncrypted
                ? L10n.of(context).crypt_action_decrypt
                : L10n.of(context).vault_action_encrypt,
            onTap: () {
              if (isEncrypted) {
                _handleDecrypt(context, filePath!);
              } else {
                _handleEncrypt(context, filePath!);
              }
            },
          ),
        if (filePath != null)
          ActionItem(
            icon: Icons.push_pin,
            label: PinService.isPinned(filePath)
                ? L10n.of(context).ui_unpin
                : L10n.of(context).ui_pin_to_top,
            onTap: () {
              context.read<FileManagerProvider>().togglePinPath(filePath!);
            },
          ),
        if (filePath != null)
          ActionItem(
            icon: Broken.folder_favorite,
            label: L10n.of(context).ui_favorite,
            onTap: () {
              _addFavoriteSingle(
                filePath: filePath,
                assetId: assetId,
                name: name,
              );
            },
          ),
        ActionItem(
          icon: Broken.info_circle,
          label: L10n.of(context).ui_properties,
          onTap: () {
            _showPropertiesDialog(
              singleFilePath: filePath,
              singleAssetId: assetId,
            );
          },
        ),
        ActionItem(
          icon: Icons.share_outlined,
          label: L10n.of(context).ui_share,
          onTap: () async {
            String? target = filePath;
            if (assetId != null) {
              final provider = context.read<MediaProvider>();
              final allAssets = [
                ...provider.images,
                ...provider.videos,
                ...provider.screenshots,
              ];
              final match = allAssets.where((a) => a.id == assetId).firstOrNull;
              if (match != null) {
                final f = await match.file;
                target = f?.path;
              }
            }
            if (target != null && FileSystemEntity.isFileSync(target)) {
              // Share the same entry with multi-select sharing (_handleShare): JPEG/PNG will ask first
              // "Normal sharing / safe sharing", other formats are directly shared normally.
              await FolderShareService.sharePaths(context, [target]);
            } else {
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(L10n.of(context).msg8bf52387)),
                );
              }
            }
          },
        ),
      ],
    );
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
    // The dialog is pushed in the **root** Navigator, while the category page may run in a nested Navigator (ShellNavigator) within the shell.
    // ⇒ To close a dialog, you must use a handle to access the context of the dialog. Otherwise, the category page will pop up and the dialog will remain on the screen.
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
        context.read<MediaProvider>().loadMedia(forceRefresh: true);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_encrypt_done)),
        );
      }
    } catch (e) {
      if (context.mounted) {
        dialogHandle.close();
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

  Future<void> _handleDecrypt(BuildContext context, String path) async {
    if (!await requireVaultSessionUnlock(context)) return;
    if (!await _ensureMasterPassword(context)) return;
    final ctl = CryptProgressController();
    if (!context.mounted) return;
    // The dialog is pushed in the **root** Navigator, while the category page may run in a nested Navigator (ShellNavigator) within the shell.
    // ⇒ To close a dialog, you must use a handle to access the context of the dialog. Otherwise, the category page will pop up and the dialog will remain on the screen.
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
        context.read<MediaProvider>().loadMedia(forceRefresh: true);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_decrypt_done)),
        );
      }
    } catch (e) {
      if (context.mounted) {
        dialogHandle.close();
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

  Future<void> _addFavoriteSingle({
    String? filePath,
    String? assetId,
    required String name,
  }) async {
    final fm = context.read<FileManagerProvider>();
    String? target = filePath;
    bool isDir = false;
    if (target != null) {
      isDir = Directory(target).existsSync();
    } else if (assetId != null) {
      final provider = context.read<MediaProvider>();
      final allAssets = [
        ...provider.images,
        ...provider.videos,
        ...provider.screenshots,
      ];
      final match = allAssets.where((a) => a.id == assetId).firstOrNull;
      if (match != null) {
        final f = await match.file;
        target = f?.path;
      }
    }
    if (target != null && mounted) {
      fm.addFavorite(target, name, isDir);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(L10n.of(context).msg_favorited(name))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fm = context.watch<FileManagerProvider>();
    final canPaste =
        (widget.mediaType == MediaType.downloads ||
            widget.mediaType == MediaType.documents ||
            widget.mediaType == MediaType.archives ||
            widget.mediaType == MediaType.apks) &&
        fm.hasClipboard;

    // Pressing the return key in multi-select mode only clears the selection instead of exiting the category preview page
    return PopScope(
      canPop: !_isSelectionMode,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _isSelectionMode) {
          _clearSelection();
        }
      },
      child: Scaffold(
        backgroundColor: theme.scaffoldBackgroundColor,
        appBar: AppBar(
          title: Text(
            _isSelectionMode
                ? L10n.of(context).ui_selected_count(
                    _selectedFilePaths.length + _selectedAssetIds.length,
                  )
                : _title,
          ),
          leading: _isSelectionMode
              ? IconButton(
                  icon: const Icon(Broken.close_square),
                  onPressed: _clearSelection,
                )
              : null,
          actions: [
            if (_isSelectionMode)
              Consumer<MediaProvider>(
                builder: (context, provider, child) => IconButton(
                  icon: const Icon(Broken.task_square),
                  tooltip: L10n.of(context).ui_select_all,
                  onPressed: () => _selectAll(provider),
                ),
              )
            else ...[
              if (canPaste)
                IconButton(
                  icon: const Icon(Broken.clipboard),
                  tooltip: L10n.of(context).msg419be096,
                  onPressed: _handlePaste,
                ),
              // Backup progress minimized floating window button (located to the left of the sort button); click to reopen the progress page
              ValueListenableBuilder<bool>(
                valueListenable: fm.progressMinimized,
                builder: (ctx, minimized, _) {
                  if (!minimized) return const SizedBox.shrink();
                  return IconButton(
                    icon: Stack(
                      alignment: Alignment.center,
                      children: [
                        SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation<Color>(
                              theme.colorScheme.primary,
                            ),
                          ),
                        ),
                        Icon(
                          Icons.sync,
                          size: 12,
                          color: theme.colorScheme.primary,
                        ),
                      ],
                    ),
                    tooltip: L10n.of(context).ui_background,
                    onPressed: () => fm.resumeProgress(),
                  );
                },
              ),
              // Comprehensive viewing and sorting menu: sorting options + list/grid view + player controller visibility
              Consumer<MediaProvider>(
                builder: (context, provider, child) {
                  final showPlayerController =
                      widget.mediaType == MediaType.audios
                      ? _showResumeAudio
                      : widget.mediaType == MediaType.videos
                      ? _showResumeVideo
                      : null;

                  return PopupMenuButton<_ViewMenuAction>(
                    icon: const Icon(Icons.sort),
                    tooltip: L10n.of(context).ui_sort_options,
                    onSelected: (action) async {
                      switch (action) {
                        case _ViewMenuAction.sortNewest:
                          provider.setSortOrder(
                            MediaSortOrder.newest,
                            category: _categoryLabel,
                          );
                          break;
                        case _ViewMenuAction.sortOldest:
                          provider.setSortOrder(
                            MediaSortOrder.oldest,
                            category: _categoryLabel,
                          );
                          break;
                        case _ViewMenuAction.sortDateWise:
                          provider.setSortOrder(
                            MediaSortOrder.dateWise,
                            category: _categoryLabel,
                          );
                          break;
                        case _ViewMenuAction.sortNewestGrouped:
                          provider.setSortOrder(
                            MediaSortOrder.newestGrouped,
                            category: _categoryLabel,
                          );
                          break;
                        case _ViewMenuAction.sortOldestGrouped:
                          provider.setSortOrder(
                            MediaSortOrder.oldestGrouped,
                            category: _categoryLabel,
                          );
                          break;
                        case _ViewMenuAction.sortSizeLargest:
                          provider.setSortOrder(
                            MediaSortOrder.sizeLargest,
                            category: _categoryLabel,
                          );
                          break;
                        case _ViewMenuAction.sortSizeSmallest:
                          provider.setSortOrder(
                            MediaSortOrder.sizeSmallest,
                            category: _categoryLabel,
                          );
                          break;
                        case _ViewMenuAction.viewList:
                          setState(() => _isGridView = false);
                          await PreferencesService.saveMediaCategoryGridView(
                            widget.mediaType.name,
                            false,
                          );
                          break;
                        case _ViewMenuAction.viewGrid:
                          setState(() => _isGridView = true);
                          await PreferencesService.saveMediaCategoryGridView(
                            widget.mediaType.name,
                            true,
                          );
                          break;
                        case _ViewMenuAction.togglePlayerController:
                          if (widget.mediaType == MediaType.audios) {
                            final newValue = !_showResumeAudio;
                            await PreferencesService.saveShowResumeAudio(
                              newValue,
                            );
                            setState(() => _showResumeAudio = newValue);
                          } else if (widget.mediaType == MediaType.videos) {
                            final newValue = !_showResumeVideo;
                            await PreferencesService.saveShowResumeVideo(
                              newValue,
                            );
                            setState(() => _showResumeVideo = newValue);
                          }
                          break;
                        case _ViewMenuAction.toggleShowRemoteFiles:
                          final newValue = !_showRemoteFiles;
                          await PreferencesService.saveShowRemoteFilesInCategory(
                            widget.mediaType.name,
                            newValue,
                          );
                          setState(() {
                            _showRemoteFiles = newValue;
                            // Automatically switch back to the local scope when closing the remote display to prevent the list from being cleared by the remote filter
                            if (!newValue) _scopeFilter = _ScopeFilter.local;
                          });
                          break;
                      }
                    },
                    itemBuilder: (context) => [
                      CheckedPopupMenuItem(
                        value: _ViewMenuAction.sortNewest,
                        checked:
                            provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.newest,
                        child: Text(L10n.of(context).msg5093bc80),
                      ),
                      CheckedPopupMenuItem(
                        value: _ViewMenuAction.sortOldest,
                        checked:
                            provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.oldest,
                        child: Text(L10n.of(context).ui_oldest_first),
                      ),
                      CheckedPopupMenuItem(
                        value: _ViewMenuAction.sortDateWise,
                        checked:
                            provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.dateWise,
                        child: Text(L10n.of(context).msgbc74b5a8),
                      ),
                      CheckedPopupMenuItem(
                        value: _ViewMenuAction.sortNewestGrouped,
                        checked:
                            provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.newestGrouped,
                        child: Text(L10n.of(context).msgef7ae768),
                      ),
                      CheckedPopupMenuItem(
                        value: _ViewMenuAction.sortOldestGrouped,
                        checked:
                            provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.oldestGrouped,
                        child: Text(L10n.of(context).msgb8140039),
                      ),
                      CheckedPopupMenuItem(
                        value: _ViewMenuAction.sortSizeLargest,
                        checked:
                            provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.sizeLargest,
                        child: Text(L10n.of(context).msg2e2a26bb),
                      ),
                      CheckedPopupMenuItem(
                        value: _ViewMenuAction.sortSizeSmallest,
                        checked:
                            provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.sizeSmallest,
                        child: Text(L10n.of(context).ui_size_small),
                      ),
                      const PopupMenuDivider(),
                      CheckedPopupMenuItem(
                        value: _ViewMenuAction.viewList,
                        checked: !_isGridView,
                        child: Row(
                          children: [
                            const Icon(Broken.row_vertical, size: 18),
                            const SizedBox(width: 8),
                            Text(L10n.of(context).msg829cb1dd),
                          ],
                        ),
                      ),
                      CheckedPopupMenuItem(
                        value: _ViewMenuAction.viewGrid,
                        checked: _isGridView,
                        child: Row(
                          children: [
                            const Icon(Broken.element_3, size: 18),
                            const SizedBox(width: 8),
                            Text(L10n.of(context).ui_grid_view),
                          ],
                        ),
                      ),
                      if (showPlayerController != null) ...[
                        const PopupMenuDivider(),
                        // Repair: Consistent with the "Show Remote Files" menu item, remove the status flip in Row
                        // toggle_on/off Icon and Show/Hide flip header to use a single signal instead:
                        // Fixed title (show player controller) + checked ✓
                        // (✓ = Controller is currently showing). No more toggle icons and no more titles
                        // Flip to avoid semantic confusion between "state" and "next action".
                        // Audio/Video categories share this method, so both menus are repaired together.
                        CheckedPopupMenuItem(
                          value: _ViewMenuAction.togglePlayerController,
                          checked: showPlayerController,
                          child: Text(
                            L10n.of(context).ui_show_player_controller,
                          ),
                        ),
                      ],
                      if (_supportsRemoteSync) ...[
                        const PopupMenuDivider(),
                        // Repair: Originally, "Left ✓ (checked)" and "Row" were stacked at the same time.
                        // toggle_on/off icon" and "show/hide title that flips with status" three types
                        // The signals are fighting each other, and the user cannot tell whether to hide or show them when clicking on them.
                        // Changed to a single signal consistent with the sort/view menu items: fixed title +
                        // checked ✓ (✓ = remote file is currently being displayed). No more drawing toggle icons,
                        // The title is no longer flipped to avoid semantic confusion between "status" and "next action".
                        CheckedPopupMenuItem(
                          value: _ViewMenuAction.toggleShowRemoteFiles,
                          checked: _showRemoteFiles,
                          child: Text(L10n.of(context).ui_show_remote_files),
                        ),
                      ],
                    ],
                  );
                },
              ),
              Consumer<MediaProvider>(
                builder: (context, provider, child) {
                  final refreshing = provider.isLoading;
                  return IconButton(
                    icon: const Icon(Icons.refresh),
                    // Disable and gray out when refresh is in progress to avoid crashes caused by repeated full scans/concurrent rebuilds triggered by crazy refreshes
                    onPressed: refreshing
                        ? null
                        : () async {
                            await provider.loadMedia(forceRefresh: true);
                            if (mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    L10n.of(context).ui_refresh_done,
                                  ),
                                  duration: const Duration(seconds: 2),
                                ),
                              );
                            }
                          },
                    tooltip: L10n.of(context).ui_refresh,
                  );
                },
              ),
              if (_supportsRemoteSync) _buildBackupButton(theme),
              // Detect new files and trigger automatic backup (executed once after entering the category and media loading is completed)
              if (_autoSyncEnabled)
                Consumer<MediaProvider>(
                  builder: (context, provider, child) {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (!mounted) return;
                      // Guard: Prevent automatic backup from being triggered repeatedly with each rebuild
                      if (_autoSyncTriggered) return;
                      final currentCount = _collectCategoryFiles().length;
                      if (provider.isLoaded && currentCount > 0) {
                        _autoSyncTriggered = true;
                        _maybeAutoSync();
                      }
                    });
                    return const SizedBox.shrink();
                  },
                ),
              // Category setting button (last on the right): Enter the "Category Settings" page of the current category
              IconButton(
                icon: const Icon(Broken.setting_2),
                tooltip: L10n.of(context).ui_category_settings_title,
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => MediaCategorySettingsScreen(
                        mediaType: widget.mediaType,
                      ),
                    ),
                  );
                },
              ),
            ],
          ],
        ),
        body: Column(
          children: [
            // The "local/remote" switch is only meaningful when remote file display is allowed;
            // After hiding the remote file, the list is fixed to the local one, so there is no need to occupy another line.
            if (widget.album == null &&
                widget.folderPath == null &&
                _supportsRemoteSync &&
                _showRemoteFiles)
              _buildScopeToggle(theme),
            // "All Projects/Folders" is an independent viewing mode and has nothing to do with the remote display switch:
            // After hiding the remote file, it must still be retained, otherwise the user will not be able to switch back when stopped in the folder view.
            if (widget.album == null &&
                widget.folderPath == null &&
                _supportsFolderView)
              _buildFoldersToggle(theme),
            // "Resume Playing/Now Playing" Controller: Return to the top of the list (User Feedback 2026-11-15:
            // Placing it at the bottom will interfere with the sliding of the list; the floating and dragging solution is an alternative and is not enabled yet).
            if (widget.album == null &&
                widget.mediaType == MediaType.audios &&
                _showResumeAudio)
              _buildResumePlayerButton(theme),
            if (widget.album == null &&
                widget.mediaType == MediaType.videos &&
                _showResumeVideo)
              _buildResumeVideoButton(theme),
            Expanded(
              child: Consumer<MediaProvider>(
                builder: (context, provider, child) {
                  if (widget.album == null &&
                      _showFoldersMode &&
                      widget.folderPath == null) {
                    final folders = widget.mediaType == MediaType.images
                        ? provider.imageFolders
                        : widget.mediaType == MediaType.videos
                        ? provider.videoFolders
                        : provider.audioFolders;
                    if (folders.isEmpty) {
                      // System index is still being queried (cold start MediaStore slow) → show shimmer;
                      // You cannot switch the folder mode back to the file view while loading, otherwise after the data arrives
                      // Still stuck in the empty file list (one of the symptoms of "the audio does not work sometimes when you click it")
                      if (!provider.isLoaded) {
                        return _buildShimmerLoading();
                      }
                      // Loading is complete but there are no groupable folders → Automatically switch back to file view
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted && _showFoldersMode) {
                          setState(() => _showFoldersMode = false);
                        }
                      });
                    } else {
                      final entries = folders.entries
                          .where((e) => e.value.isNotEmpty)
                          .where((e) {
                            final isRemote = e.key.startsWith('remote://');
                            // When hiding remote files, only the local folder is retained unconditionally to avoid
                            // _scopeFilter still stops at remote causing a blank grid.
                            if (!_showRemoteFiles) return !isRemote;
                            return _scopeFilter == _ScopeFilter.remote
                                ? isRemote
                                : !isRemote;
                          })
                          .toList();
                      // After filtering, no folder is left (for example, all remote directories were originally):
                      // Displays an empty state instead of a blank grid, and the segmented bar can still be switched back to "All Projects".
                      if (entries.isEmpty) {
                        if (!provider.isLoaded) return _buildShimmerLoading();
                        return _buildEmptyState(theme);
                      }
                      entries.sort((a, b) {
                        final cmp = b.value.length.compareTo(a.value.length);
                        if (cmp != 0) return cmp;
                        return path_helper
                            .basename(a.key)
                            .compareTo(path_helper.basename(b.key));
                      });
                      return GridView.builder(
                        padding: EdgeInsets.fromLTRB(
                          12, 12, 12, 12 + MediaQuery.paddingOf(context).bottom,
                        ),
                        physics: const BouncingScrollPhysics(),
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                              crossAxisCount: 2,
                              crossAxisSpacing: 12,
                              mainAxisSpacing: 12,
                              childAspectRatio: 0.95,
                            ),
                        itemCount: entries.length,
                        itemBuilder: (context, index) {
                          final entry = entries[index];
                          final dir = entry.key;
                          final items = entry.value;
                          final samplePath = _sampleItemPath(items.first);
                          return _MediaFolderTile(
                            folderPath: dir,
                            count: items.length,
                            mediaType: widget.mediaType,
                            samplePath: samplePath,
                            onTap: () {
                              Navigator.push(
                                context,
                                _slideRoute(
                                  MediaCategoryScreen(
                                    mediaType: widget.mediaType,
                                    folderPath: dir,
                                    onNavigateTab: widget.onNavigateTab,
                                  ),
                                ),
                              );
                            },
                          );
                        },
                      );
                    }
                  }

                  if (widget.album != null) {
                    if (_loadingAlbum) {
                      return _buildShimmerLoading();
                    }
                    final displayAssets = List<AssetEntity>.from(_albumAssets);
                    if (provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.newest ||
                        provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.newestGrouped ||
                        provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.dateWise) {
                      displayAssets.sort(
                        (a, b) => b.createDateTime.compareTo(a.createDateTime),
                      );
                    } else if (provider.getSortOrderForCategory(
                              _categoryLabel,
                            ) ==
                            MediaSortOrder.oldest ||
                        provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.oldestGrouped) {
                      displayAssets.sort(
                        (a, b) => a.createDateTime.compareTo(b.createDateTime),
                      );
                    } else if (provider.sortOrder ==
                            MediaSortOrder.sizeLargest ||
                        provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.sizeSmallest) {
                      final isSmallest =
                          provider.getSortOrderForCategory(_categoryLabel) ==
                          MediaSortOrder.sizeSmallest;
                      displayAssets.sort((a, b) {
                        final aRes = a.width * a.height;
                        final bRes = b.width * b.height;
                        return isSmallest
                            ? aRes.compareTo(bRes)
                            : bRes.compareTo(aRes);
                      });
                    }

                    final isDateWise =
                        provider.getSortOrderForCategory(_categoryLabel) ==
                        MediaSortOrder.dateWise;
                    final isGrouped =
                        provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.newestGrouped ||
                        provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.oldestGrouped ||
                        provider.getSortOrderForCategory(_categoryLabel) ==
                            MediaSortOrder.dateWise;

                    if (widget.mediaType == MediaType.images) {
                      return _buildImageGrid(
                        displayAssets,
                        theme,
                        isDateWise,
                        isGrouped,
                        _isGridView,
                      );
                    } else {
                      return _buildVideoGrid(
                        displayAssets,
                        theme,
                        isDateWise,
                        isGrouped,
                        _isGridView,
                      );
                    }
                  }

                  final isDateWise =
                      provider.getSortOrderForCategory(_categoryLabel) ==
                      MediaSortOrder.dateWise;
                  final isGrouped =
                      provider.getSortOrderForCategory(_categoryLabel) ==
                          MediaSortOrder.newestGrouped ||
                      provider.getSortOrderForCategory(_categoryLabel) ==
                          MediaSortOrder.oldestGrouped ||
                      provider.getSortOrderForCategory(_categoryLabel) ==
                          MediaSortOrder.dateWise;

                  // Display loaded data (cached or real-time) first, shimmer will be displayed only when the data is empty and has not completed loading
                  Widget? content;
                  switch (widget.mediaType) {
                    case MediaType.images:
                      // When a folder is opened, the screenshots also belong to the folder (when scanning, the screenshots are merged into the picture folder group according to the parent directory.
                      // Therefore, the "Screenshots" folder can be seen in the folder list). But provider.images has excluded screenshots to provider.screenshots.
                      // If you only filter by provider.images here, the "Screenshots" folder will be empty when you click on it. Therefore, the screenshots of the same directory are included when drilling down.
                      final list = widget.folderPath != null
                          ? <dynamic>[
                              ...provider.images.where(
                                (f) => _belongsToFolder(
                                  f.path,
                                  widget.folderPath!,
                                ),
                              ),
                              ...provider.screenshots.where(
                                (f) => _belongsToFolder(
                                  f.path,
                                  widget.folderPath!,
                                ),
                              ),
                            ]
                          : provider.images;
                      final filtered = _filterByScope(
                        list,
                        (dynamic f) => (f as FileSystemEntity).path,
                      );
                      content = filtered.isNotEmpty
                          ? _buildImageGrid(
                              filtered,
                              theme,
                              isDateWise,
                              isGrouped,
                              _isGridView,
                            )
                          : null;
                      break;
                    case MediaType.videos:
                      final list = widget.folderPath != null
                          ? provider.videos
                                .where(
                                  (f) => _belongsToFolder(
                                    f.path,
                                    widget.folderPath!,
                                  ),
                                )
                                .toList()
                          : provider.videos;
                      final filtered = _filterByScope(
                        list,
                        (dynamic f) => (f as FileSystemEntity).path,
                      );
                      content = filtered.isNotEmpty
                          ? _buildVideoGrid(
                              filtered,
                              theme,
                              isDateWise,
                              isGrouped,
                              _isGridView,
                            )
                          : null;
                      break;
                    case MediaType.audios:
                      final list = widget.folderPath != null
                          ? provider.audios.where((s) {
                              if (s.data.isNotEmpty) {
                                return _belongsToFolder(
                                  s.data,
                                  widget.folderPath!,
                                );
                              }
                              // data is empty (a special case of on_audio_query for this device): classified into the "Uncategorized Audio" virtual folder
                              return widget.folderPath ==
                                  MediaProvider.unknownAudioFolder;
                            }).toList()
                          : provider.audios;
                      final filtered = _filterByScope(list, (s) => s.data);
                      content = filtered.isNotEmpty
                          ? _buildAudioList(
                              filtered,
                              theme,
                              isDateWise,
                              isGrouped,
                              _isGridView,
                            )
                          : null;
                      break;
                    case MediaType.screenshots:
                      final filtered = _filterByScope(
                        provider.screenshots,
                        (dynamic f) => (f as FileSystemEntity).path,
                      );
                      content = filtered.isNotEmpty
                          ? _buildImageGrid(
                              filtered,
                              theme,
                              isDateWise,
                              isGrouped,
                              _isGridView,
                            )
                          : null;
                      break;
                    case MediaType.archives:
                      final filtered = _filterByScope(
                        provider.archives,
                        (f) => f.path,
                      );
                      content = filtered.isNotEmpty
                          ? _buildGenericFileList(
                              filtered,
                              theme,
                              isDateWise,
                              isGrouped,
                              _isGridView,
                            )
                          : null;
                      break;
                    case MediaType.downloads:
                      final filtered = _filterByScope(
                        provider.downloads,
                        (f) => f.path,
                      );
                      content = filtered.isNotEmpty
                          ? _buildGenericFileList(
                              filtered,
                              theme,
                              isDateWise,
                              isGrouped,
                              _isGridView,
                            )
                          : null;
                      break;
                    case MediaType.apks:
                      final filtered = _filterByScope(
                        provider.apks,
                        (f) => f.path,
                      );
                      content = filtered.isNotEmpty
                          ? _buildGenericFileList(
                              filtered,
                              theme,
                              isDateWise,
                              isGrouped,
                              _isGridView,
                            )
                          : null;
                      break;
                    default:
                      final filtered = _filterByScope(
                        provider.documents,
                        (f) => f.path,
                      );
                      content = filtered.isNotEmpty
                          ? _buildDocumentList(
                              filtered,
                              theme,
                              isDateWise,
                              isGrouped,
                              _isGridView,
                            )
                          : null;
                  }

                  if (content != null) {
                    return content;
                  }

                  // When the data is empty, shimmer/loading failure/empty status will be displayed based on the loading status.
                  if (!provider.isLoaded) {
                    if (provider.isLoading) {
                      return _buildShimmerLoading();
                    }
                    // Scan failed or permissions are missing (previously infinite shimmer, manifested as
                    // Silent failure of "Category shows the number of caches but cannot be opened for browsing") → Display the failure reason and retry entry
                    return _buildLoadFailedState(theme);
                  }

                  // Full recursive scanning of non-media categories (documents/compressed packages/downloads/installation packages) has been backgrounded.
                  // Show shimmer instead of empty status when scan is not complete and list is empty (no disk cache available)
                  if (_isNonMediaScanType &&
                      !provider.nonMediaScanDone &&
                      _nonMediaListFor(provider).isEmpty) {
                    return _buildShimmerLoading();
                  }

                  // The data is empty and has been loaded → displays an empty status prompt (the original logic will go here)
                  return _buildEmptyState(theme);
                },
              ),
            ),
          ],
        ),
        bottomNavigationBar: _isSelectionMode
            ? _buildBottomActionBar(theme)
            : _buildScanBanner(theme),
      ),
    );
  }

  /// The bottom prompt bar during non-media category scanning: informs that the default directory
  /// is being scanned and the loaded content can operate normally. Non-modal design (does not block
  /// list interaction) and disappears automatically after scanning is completed.
  Widget? _buildScanBanner(ThemeData theme) {
    if (!_isNonMediaScanType) return null;
    return Consumer<MediaProvider>(
      builder: (context, provider, _) {
        // A prompt bar is displayed when the scan is in progress or has not yet been completed (including the cache recovery stage).
        if (provider.nonMediaScanDone && !provider.nonMediaScanning) {
          return const SizedBox.shrink();
        }
        return SafeArea(
          top: false,
          child: Material(
            color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation<Color>(
                        theme.colorScheme.primary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      L10n.of(context).ui_scanning_category,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// Multi-select bottom bar: shares the same [ActionBarButton] button component with the "Recent"
  /// page/browse page (the hidden text label logic is uniformly driven by
  /// [FileManagerProvider.hideActionText], and takes effect in real time when switching settings),
  /// only operates collections (copy/cut/rename/select all/delete + more) and reuses the selection
  /// status of this page (_selectedFilePaths / _selectedAssetIds) and each handler.
  Widget _buildBottomActionBar(ThemeData theme) {
    final l10n = L10n.of(context);
    final fm = context.watch<FileManagerProvider>();
    final selectedCount = _selectedFilePaths.length + _selectedAssetIds.length;

    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.08),
            blurRadius: 16,
            offset: const Offset(0, -4),
          ),
        ],
      ),
      child: SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Select the count bar
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 6),
              decoration: BoxDecoration(
                color: theme.colorScheme.primary.withValues(alpha: 0.06),
                border: Border(
                  bottom: BorderSide(
                    color: theme.colorScheme.primary.withValues(alpha: 0.1),
                  ),
                ),
              ),
              child: Center(
                child: Text(
                  l10n.selectedcount(selectedCount),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: theme.colorScheme.primary,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: ActionBarButton(
                    icon: Broken.document_copy,
                    label: l10n.ui_copy,
                    hideLabel: fm.hideActionText,
                    onTap: () => _handleCopyCut(false),
                  ),
                ),
                Expanded(
                  child: ActionBarButton(
                    icon: Broken.scissor,
                    label: l10n.ui_cut,
                    hideLabel: fm.hideActionText,
                    onTap: () => _handleCopyCut(true),
                  ),
                ),
                Expanded(
                  child: ActionBarButton(
                    icon: Broken.edit,
                    label: l10n.msgc8ce4b36,
                    hideLabel: fm.hideActionText,
                    onTap: _handleBatchRename,
                  ),
                ),
                Expanded(
                  child: ActionBarButton(
                    icon: Broken.tick_square,
                    label: l10n.ui_select_all,
                    hideLabel: fm.hideActionText,
                    onTap: () => _selectAll(context.read<MediaProvider>()),
                  ),
                ),
                Expanded(
                  child: ActionBarButton(
                    icon: Broken.trash,
                    label: l10n.ui_delete,
                    color: Colors.redAccent,
                    hideLabel: fm.hideActionText,
                    onTap: _handleDelete,
                  ),
                ),
                Expanded(
                  child: PopupMenuButton<String>(
                    icon: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Broken.more,
                          size: 24,
                          color: theme.colorScheme.primary,
                        ),
                        if (!fm.hideActionText) ...[
                          const SizedBox(height: 4),
                          AutoSizeText(
                            l10n.ui_more,
                            minFontSize: 8,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              color: theme.colorScheme.primary,
                            ),
                          ),
                        ],
                      ],
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                    position: PopupMenuPosition.under,
                    elevation: 8,
                    onSelected: (action) => _onSelectionActionSelected(action),
                    itemBuilder: (ctx) => _buildSelectionMoreItems(),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  /// Parse the currently selected media item into a list of real file paths (including parsing the
  /// media files corresponding to the assetId into local files) for use in operations that require
  /// file paths in the "More" dialog (compression/favorites/top/open methods).
  Future<List<String>> _resolveSelectedFilePaths() async {
    final result = <String>[..._selectedFilePaths];
    if (_selectedAssetIds.isNotEmpty) {
      final provider = context.read<MediaProvider>();
      final allAssets = [
        ...provider.images,
        ...provider.videos,
        ...provider.screenshots,
      ];
      for (final id in _selectedAssetIds) {
        final match = allAssets.where((a) => a.id == id).firstOrNull;
        if (match != null) {
          final f = await match.file;
          if (f != null) result.add(f.path);
        }
      }
    }
    return result;
  }

  List<PopupMenuEntry<String>> _buildSelectionMoreItems() {
    final l10n = L10n.of(context);
    final selected = <String>[..._selectedFilePaths];
    final hasArchive = selected.any((p) => FileUtils.isArchive(p));
    final allPinned =
        selected.isNotEmpty && selected.every((p) => PinService.isPinned(p));
    final hasClipboard = context.read<FileManagerProvider>().hasClipboard;

    return [
      if (hasArchive)
        PopupMenuItem(
          value: 'extract',
          child: Row(
            children: [
              const Icon(Broken.box, size: 20),
              const SizedBox(width: 12),
              Text(
                l10n.ui_extract,
                style: const TextStyle(fontWeight: FontWeight.w500),
              ),
            ],
          ),
        ),
      PopupMenuItem(
        value: 'archive',
        child: Row(
          children: [
            const Icon(Broken.box_add, size: 20),
            const SizedBox(width: 12),
            Text(
              l10n.ui_compress,
              style: const TextStyle(fontWeight: FontWeight.w500),
            ),
          ],
        ),
      ),
      if (hasClipboard)
        PopupMenuItem(
          value: 'paste',
          child: Row(
            children: [
              const Icon(Broken.clipboard, size: 20),
              const SizedBox(width: 12),
              Text(
                l10n.msg419be096,
                style: const TextStyle(fontWeight: FontWeight.w500),
              ),
            ],
          ),
        ),
      PopupMenuItem(
        value: 'share',
        child: Row(
          children: [
            const Icon(Icons.share_outlined, size: 20),
            const SizedBox(width: 12),
            Text(
              l10n.ui_share,
              style: const TextStyle(fontWeight: FontWeight.w500),
            ),
          ],
        ),
      ),
      PopupMenuItem(
        value: 'favorite',
        child: Row(
          children: [
            const Icon(Broken.folder_favorite, size: 20),
            const SizedBox(width: 12),
            Text(
              l10n.ui_favorite,
              style: const TextStyle(fontWeight: FontWeight.w500),
            ),
          ],
        ),
      ),
      PopupMenuItem(
        value: 'pin_to_top',
        child: Row(
          children: [
            Icon(
              allPinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
              size: 20,
              color: allPinned ? Colors.orange : null,
            ),
            const SizedBox(width: 12),
            Text(
              allPinned ? l10n.ui_unpin : l10n.ui_pin_to_top,
              style: const TextStyle(fontWeight: FontWeight.w500),
            ),
          ],
        ),
      ),
      PopupMenuItem(
        value: 'open_with',
        child: Row(
          children: [
            const Icon(Broken.export, size: 20),
            const SizedBox(width: 12),
            Text(
              l10n.msg2a4cfb07,
              style: const TextStyle(fontWeight: FontWeight.w500),
            ),
          ],
        ),
      ),
      PopupMenuItem(
        value: 'properties',
        child: Row(
          children: [
            const Icon(Broken.info_circle, size: 20),
            const SizedBox(width: 12),
            Text(
              l10n.ui_properties,
              style: const TextStyle(fontWeight: FontWeight.w500),
            ),
          ],
        ),
      ),
    ];
  }

  Future<void> _onSelectionActionSelected(String action) async {
    final l10n = L10n.of(context);
    final fm = context.read<FileManagerProvider>();

    if (action == 'extract') {
      final archivePath = _selectedFilePaths.firstWhere(
        (p) => FileUtils.isArchive(p),
        orElse: () => '',
      );
      if (archivePath.isNotEmpty) {
        await fm.extractArchiveDirectly(context, archivePath);
      }
    } else if (action == 'archive') {
      final paths = await _resolveSelectedFilePaths();
      if (paths.isEmpty) return;
      final initialName = paths.length == 1
          ? path_helper.basename(paths.first)
          : 'archive';
      final res = await CreateArchiveDialog.show(
        context,
        initialName: initialName,
        isMultiSelection: paths.length > 1,
      );
      if (res != null) {
        // Use the context of the root navigator to avoid exiting the selection mode in createArchive
        // The failure of this widget context causes the progress dialog to fail to mount.
        final rootContext = navigatorKey.currentContext ?? context;
        await fm.createArchive(
          archiveName: res.archiveName,
          format: res.format,
          compressionLevel: res.compressionLevel,
          password: res.password,
          splitSizeMB: res.splitSizeMB,
          deleteSource: res.deleteSource,
          separateArchives: res.separateArchives,
          targetPaths: paths,
          context: rootContext,
        );
      }
    } else if (action == 'paste') {
      await _handlePaste();
      _clearSelection();
    } else if (action == 'share') {
      await _handleShare();
    } else if (action == 'favorite') {
      final paths = await _resolveSelectedFilePaths();
      if (paths.isEmpty) return;
      final group = await FileActionDialogs.showFavoriteGroupPicker(
        context,
        existingGroups: fm.getFavoriteGroups(),
      );
      if (group == null) return;
      for (final p in paths) {
        final isRemote = p.startsWith('remote://');
        final connId = isRemote
            ? FileManagerProvider.connectionForRemotePath(p)?.id
            : null;
        final isDir = isRemote ? true : Directory(p).existsSync();
        fm.addFavorite(
          p,
          path_helper.basename(p),
          isDir,
          isRemote: isRemote,
          connectionId: connId,
          group: group.isEmpty ? null : group,
        );
      }
      _clearSelection();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              l10n.msg_favorited(path_helper.basename(paths.first)),
            ),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } else if (action == 'pin_to_top') {
      final paths = await _resolveSelectedFilePaths();
      if (paths.isEmpty) return;
      final allPinned = paths.every((p) => PinService.isPinned(p));
      for (final p in paths) {
        if (allPinned) {
          await PinService.unpin(p);
        } else {
          await PinService.pin(p);
        }
      }
      fm.refreshDirectoryView();
      // The category page list is calculated by the provider's media collection + local _filterByScope,
      // It will not be rearranged due to refresh of the browsing directory. Explicit reconstruction is required to move the top item to the front.
      if (mounted) setState(() {});
      _clearSelection();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              allPinned ? l10n.msga9b87614 : l10n.ui_pinned_selected,
            ),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } else if (action == 'open_with') {
      final paths = await _resolveSelectedFilePaths();
      if (paths.isEmpty) return;
      if (paths.length == 1) {
        await fm.showOpenWithSheet(context, paths.first);
      } else {
        for (final p in paths) {
          await fm.openWithSystemChooser(p);
        }
      }
      _clearSelection();
    } else if (action == 'properties') {
      await _showPropertiesDialog();
    }
  }

  /// Load placeholder (shimmer skeleton screen).
  ///
  /// Here, the placeholder is only constructed according to the current view mode; the animation
  /// controller is held by [_CategoryShimmerLoading] itself - the ticker only exists when the
  /// placeholder is on the tree, and is destroyed immediately after the data arrives and the
  /// placeholder is removed. The original page-level controller is `initState` and `..repeat()` and
  /// **never stops**. After the data is loaded, it still wakes up the rendering pipeline every
  /// frame (the category page is the home screen resident tab, and the IndexedStack is kept alive ⇒
  /// The entire machine frame scheduler cannot enter idle for a long time, which wastes CPU/power).
  Widget _buildShimmerLoading() =>
      _CategoryShimmerLoading(isGridView: _isGridView);

  DateTime _getItemDateTime(dynamic item) {
    if (item is AssetEntity) {
      return item.createDateTime;
    } else if (item is SongModel) {
      // Directly read the modification time (in seconds) of the MediaStore index to avoid reading the full amount of audio one by one
      // Synchronous statSync file system - grouped builds on large storage/multi-file devices will fill the main thread simultaneously
      // Causing ANR/crash (the root cause of "switching audio categories back and forth + frequent refreshes and crashes").
      final secs = item.dateModified ?? item.dateAdded ?? 0;
      return DateTime.fromMillisecondsSinceEpoch(secs * 1000);
    } else if (item is FileSystemEntity) {
      return _fileModifiedOf(item);
    }
    return DateTime.fromMillisecondsSinceEpoch(0);
  }

  /// Audio entry display modification time: MediaStore's dateModified first, followed by dateAdded,
  /// both are 0/null is returned when empty ("unknown" is displayed by the caller). Zero file
  /// system I/O.
  DateTime? _songModified(SongModel s) {
    final secs = s.dateModified ?? s.dateAdded ?? 0;
    if (secs <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(secs * 1000);
  }

  /// Get file/directory size: First use the number of bytes of the system MediaStore index cache
  /// (zero I/O), secondly the remote:// cache, and finally the local cache of asynchronous
  /// prefetching.
  ///
  /// The old implementation directly `entity.statSync()` when cache misses - each visible entry in
  /// the build phase may trigger fstatat once, and the rolling list on large storage/multi-file
  /// devices will continue to fill the main isolate and trigger Input dispatching timed out (the
  /// top of the stack in issue #91 is fstatat). Now there is zero synchronization in the build
  /// phase I/O: if there is a miss, 0 will be returned first, and at the same time, the background
  /// `stat()` will replenish the cache, and then refresh the local setState after completion.
  int _fileSizeOf(FileSystemEntity entity) {
    final p = entity.path;
    if (MediaProvider.isRemotePath(p)) {
      return MediaProvider.getCachedRemoteFileSize(p);
    }
    // Hit system index cache with 0-byte file → zero I/O.
    final cached = Provider.of<MediaProvider>(
      context,
      listen: false,
    ).nonMediaSizes[p];
    if (cached != null) return cached;
    final fallback = _fallbackSizes[p];
    if (fallback != null) return fallback;
    _scheduleFallbackStat(entity);
    return 0;
  }

  /// Get the file/directory modification time: the modification time (ms) of the system MediaStore
  /// index cache is used first, followed by the remote:// cache, and finally the local cache of
  /// asynchronous prefetching. No longer statSync in build.
  DateTime _fileModifiedOf(FileSystemEntity entity) {
    final p = entity.path;
    if (MediaProvider.isRemotePath(p)) {
      return MediaProvider.getCachedRemoteFileModified(p) ?? DateTime.now();
    }
    final cached = Provider.of<MediaProvider>(
      context,
      listen: false,
    ).nonMediaDates[p];
    if (cached != null && cached > 0) {
      return DateTime.fromMillisecondsSinceEpoch(cached);
    }
    final fallback = _fallbackDates[p];
    if (fallback != null) return fallback;
    _scheduleFallbackStat(entity);
    return DateTime.fromMillisecondsSinceEpoch(0);
  }

  // Category page local file metadata cache: only used when the MediaProvider index cache misses.
  // Filled by asynchronous stat(), the build phase only reads the Map, and does not do any file system I/O.
  final Map<String, int> _fallbackSizes = <String, int>{};
  final Map<String, DateTime> _fallbackDates = <String, DateTime>{};
  final Set<String> _fallbackStatPending = <String>{};
  bool _fallbackRefreshScheduled = false;

  /// When multiple asynchronous stat are completed at the same time, they are merged into one frame
  /// and refreshed to avoid new frame drops caused by setState one by one.
  void _scheduleFallbackRefresh() {
    if (_fallbackRefreshScheduled || !mounted) return;
    _fallbackRefreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _fallbackRefreshScheduled = false;
      if (mounted) setState(() {});
    });
  }

  void _scheduleFallbackStat(FileSystemEntity entity) {
    final p = entity.path;
    if (_fallbackStatPending.contains(p)) return;
    if (_fallbackSizes.containsKey(p) && _fallbackDates.containsKey(p)) return;
    _fallbackStatPending.add(p);
    () async {
      try {
        final stat = await entity.stat();
        if (!mounted) return;
        _fallbackSizes[p] = stat.size;
        _fallbackDates[p] = stat.modified;
      } catch (_) {
        // If it cannot be read, remember the 0 / epoch value to avoid repeated retries during scrolling to cause new I/O storms.
        if (!mounted) return;
        _fallbackSizes[p] = 0;
        _fallbackDates[p] = DateTime.fromMillisecondsSinceEpoch(0);
      } finally {
        _fallbackStatPending.remove(p);
      }
      // Simple upper limit to avoid unlimited Map growth when browsing massive files for a long time; clear old entries but keep current ones.
      if (_fallbackSizes.length > 2000) {
        final size = _fallbackSizes[p];
        final date = _fallbackDates[p];
        _fallbackSizes.clear();
        _fallbackDates.clear();
        if (size != null) _fallbackSizes[p] = size;
        if (date != null) _fallbackDates[p] = date;
      }
      _scheduleFallbackRefresh();
    }();
  }

  // _groupByMonth result caching: grouping is O(n) (with itemized date parsing),
  // This page has a large number of setStates, which will trigger build regrouping at any time. Referenced with "source list +
  // locale" is the invalid condition; the list is replaced by the provider as a whole, and in-place modification does not exist.
  Object? _groupCacheSource;
  String? _groupCacheLocale;
  Object? _groupCacheResult;

  Map<String, List<T>> _groupByMonth<T>(
    List<T> items,
    DateTime Function(T) getDate,
  ) {
    final locale = L10n.of(context).localeName;
    if (identical(_groupCacheSource, items) &&
        _groupCacheLocale == locale &&
        _groupCacheResult is Map<String, List<T>>) {
      return _groupCacheResult as Map<String, List<T>>;
    }
    final groups = <String, List<T>>{};
    for (final item in items) {
      final date = getDate(item);
      final monthKey = L10n.of(
        context,
      ).ui_month_group_header(date.year, date.month);
      groups.putIfAbsent(monthKey, () => []).add(item);
    }
    _groupCacheSource = items;
    _groupCacheLocale = locale;
    _groupCacheResult = groups;
    return groups;
  }

  Widget _buildGroupedView<T>({
    required List<T> items,
    required ThemeData theme,
    required bool isGrid,
    required bool isDateWise,
    required Widget Function(T item, bool isDateWise) itemTileBuilder,
  }) {
    if (items.isEmpty) return _buildEmptyState(theme);

    final grouped = _groupByMonth(items, _getItemDateTime);
    final entries = grouped.entries.toList();

    return CustomScrollView(
      physics: const BouncingScrollPhysics(),
      slivers: [
        for (final entry in entries) ...[
          // Month Header (click to collapse/expand the month)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(
                left: 16,
                right: 16,
                top: 16,
                bottom: 8,
              ),
              child: InkWell(
                onTap: () {
                  setState(() {
                    final k = entry.key;
                    if (_collapsedMonthGroups.contains(k)) {
                      _collapsedMonthGroups.remove(k);
                    } else {
                      _collapsedMonthGroups.add(k);
                    }
                  });
                },
                borderRadius: BorderRadius.circular(20),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.primaryContainer.withValues(alpha: 
                          0.35,
                        ),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: theme.colorScheme.primary.withValues(alpha: 0.15),
                        ),
                      ),
                      child: Text(
                        entry.key,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: theme.colorScheme.primary,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    AnimatedRotation(
                      turns: _collapsedMonthGroups.contains(entry.key)
                          ? -0.25
                          : 0,
                      duration: const Duration(milliseconds: 180),
                      child: Icon(
                        Broken.arrow_down_2,
                        size: 16,
                        color: theme.colorScheme.primary,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Divider(
                        color: theme.colorScheme.outlineVariant.withValues(alpha: 
                          0.3,
                        ),
                        thickness: 1,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          // Group Items (Grid or List) - not rendered when the month is collapsed
          if (!_collapsedMonthGroups.contains(entry.key) && isGrid)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              sliver: SliverGrid(
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3,
                  crossAxisSpacing: 6,
                  mainAxisSpacing: 6,
                ),
                delegate: SliverChildBuilderDelegate((context, index) {
                  final item = entry.value[index];
                  return itemTileBuilder(item, isDateWise);
                }, childCount: entry.value.length),
              ),
            )
          else if (!_collapsedMonthGroups.contains(entry.key))
            SliverList(
              delegate: SliverChildBuilderDelegate((context, index) {
                final item = entry.value[index];
                return itemTileBuilder(item, isDateWise);
              }, childCount: entry.value.length),
            ),
          // Spacing / line after month of files
          SliverToBoxAdapter(
            child: entry.key == entries.last.key
                ? SizedBox(height: 16 + MediaQuery.paddingOf(context).bottom)
                : Column(
                    children: [
                      const SizedBox(height: 12),
                      Divider(
                        color: theme.colorScheme.outlineVariant.withValues(alpha: 
                          0.15,
                        ),
                        thickness: 1.5,
                        indent: 16,
                        endIndent: 16,
                      ),
                      const SizedBox(height: 8),
                    ],
                  ),
          ),
        ],
      ],
    );
  }

  /// Image thumbnail component: The local path is displayed directly, and the remote path is
  /// downloaded to the cache on demand and displayed. Solve the problem of thumbnails not being
  /// displayed when using `Image.file(File(remote://...))` for remote images.
  Widget _RemoteAwareImageTile({
    required String path,
    required List<dynamic> images,
    required bool isSelectionMode,
    required VoidCallback onToggle,
  }) {
    if (!path.startsWith('remote://')) {
      // Local pictures: continue to use the original direct File reading
      return GestureDetector(
        onTap: () async {
          if (isSelectionMode) {
            onToggle();
          } else {
            // "Opening method" gate: If there is no default, the unified dialog will be displayed first (this application is checked by default)
            final proceed = await context
                .read<FileManagerProvider>()
                .ensureOpenWithChoice(context, path);
            if (!proceed || !mounted) return;
            Navigator.push(
              context,
              _slideRoute(
                ImageViewerScreen(imagePath: path, siblingItems: images),
              ),
            );
          }
        },
        onLongPress: onToggle,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: FileUtils.isSvg(path)
              ? SvgPicture.file(
                  File(path),
                  fit: BoxFit.cover,
                  width: double.infinity,
                  height: double.infinity,
                  placeholderBuilder: (context) => Container(
                    color: Colors.grey.withValues(alpha: 0.1),
                    child: const Center(
                      child: Icon(Broken.image, size: 24, color: Colors.grey),
                    ),
                  ),
                )
              : Image(
                  image: imageProviderForFile(File(path), cacheWidth: 300),
                  fit: BoxFit.cover,
                  width: double.infinity,
                  height: double.infinity,
                  errorBuilder: (context, error, stackTrace) => Container(
                    color: Colors.grey.withValues(alpha: 0.1),
                    child: const Center(
                      child: Icon(Broken.image, size: 24, color: Colors.grey),
                    ),
                  ),
                ),
        ),
      );
    }
    // Remote pictures: download to cache on demand and then display
    return _RemoteImageThumb(
      path: path,
      onTap: () {
        if (isSelectionMode) {
          onToggle();
        } else {
          Navigator.push(
            context,
            _slideRoute(
              ImageViewerScreen(imagePath: path, siblingItems: images),
            ),
          );
        }
      },
      onLongPress: onToggle,
    );
  }

  Widget _buildImageTile(
    dynamic item,
    ThemeData theme,
    bool isSelected,
    bool showDate,
    String dateStr,
    List<dynamic> images,
  ) {
    final isAsset = item is AssetEntity;
    final id = isAsset ? item.id : item.path;
    final path = isAsset ? '' : item.path;
    final title = isAsset
        ? (item.title ?? 'Image_$id')
        : path_helper.basename(path);
    // Local media thumbnail switch: Control local and remote thumbnail master switch
    final showMediaPreviews = context.select<FileManagerProvider, bool>(
      (p) => p.showMediaPreviews,
    );
    final showRemoteThumb = PreferencesService.getRemoteMediaThumbnailPreview();
    final isRemote = path.startsWith('remote://');
    final showThumb = showMediaPreviews && (!isRemote || showRemoteThumb);

    return Stack(
      key: ValueKey(id),
      fit: StackFit.expand,
      children: [
        if (isAsset && showThumb)
          _CachedImageTile(
            asset: item,
            onTap: () async {
              if (_isSelectionMode) {
                _toggleSelection(null, item.id);
              } else {
                final file = await item.file;
                if (file != null && mounted) {
                  // "Opening method" gate: If there is no default, the unified dialog will be displayed first (this application is checked by default)
                  final proceed = await context
                      .read<FileManagerProvider>()
                      .ensureOpenWithChoice(context, file.path);
                  if (!proceed || !mounted) return;
                  Navigator.push(
                    context,
                    _slideRoute(
                      ImageViewerScreen(
                        imagePath: file.path,
                        siblingItems: images,
                        initialAssetId: item.id,
                      ),
                    ),
                  );
                }
              }
            },
            onLongPress: () => _toggleSelection(null, item.id),
          )
        else if (!isAsset && showThumb)
          _RemoteAwareImageTile(
            path: path,
            images: images,
            isSelectionMode: _isSelectionMode,
            onToggle: () => _toggleSelection(path, null),
          )
        else
          GestureDetector(
            onTap: () async {
              if (_isSelectionMode) {
                if (isAsset) {
                  _toggleSelection(null, item.id);
                } else {
                  _toggleSelection(path, null);
                }
                return;
              }
              if (isAsset) {
                final f = await item.file;
                if (f != null && mounted) {
                  // "Opening method" gate: If there is no default, the unified dialog will be displayed first (this application is checked by default)
                  final proceed = await context
                      .read<FileManagerProvider>()
                      .ensureOpenWithChoice(context, f.path);
                  if (!proceed || !mounted) return;
                  Navigator.push(
                    context,
                    _slideRoute(
                      ImageViewerScreen(
                        imagePath: f.path,
                        siblingItems: images,
                        initialAssetId: item.id,
                      ),
                    ),
                  );
                }
              } else if (path.isNotEmpty) {
                // "Opening method" gate: If there is no default, the unified dialog will be displayed first (this application is checked by default)
                final proceed = await context
                    .read<FileManagerProvider>()
                    .ensureOpenWithChoice(context, path);
                if (!proceed || !mounted) return;
                Navigator.push(
                  context,
                  _slideRoute(
                    ImageViewerScreen(imagePath: path, siblingItems: images),
                  ),
                );
              }
            },
            onLongPress: () => isAsset
                ? _toggleSelection(null, item.id)
                : _toggleSelection(path, null),
            child: Container(
              color: theme.colorScheme.primaryContainer.withValues(alpha: 0.3),
              child: Center(
                child: FileTypeIcon(
                  icon: Broken.image,
                  label: _videoImageLabel(title, video: false),
                  color: theme.colorScheme.onPrimaryContainer,
                  iconScale: 32 / 28,
                ),
              ),
            ),
          ),
        if (showDate)
          Positioned(
            bottom: 4,
            left: 4,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                dateStr.split(',').first,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 9,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        if (_showCloudBadge(path))
          Positioned(
            top: 4,
            left: 4,
            child: Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.5),
                shape: BoxShape.circle,
              ),
              child: const Icon(Broken.cloud, color: Colors.white, size: 12),
            ),
          ),
        if (_isSelectionMode || isSelected)
          Positioned(
            top: 6,
            right: 6,
            child: Icon(
              isSelected ? Broken.tick_square : Icons.check_box_outline_blank,
              color: isSelected
                  ? theme.colorScheme.primary
                  : Colors.white.withValues(alpha: 0.8),
              size: 24,
            ),
          )
        else
          Positioned(
            top: 4,
            right: 4,
            child: InkWell(
              onTap: () async {
                if (isAsset) {
                  final f = await item.file;
                  if (f != null) {
                    _showSingleItemOptions(
                      name: title,
                      filePath: f.path,
                      assetId: item.id,
                    );
                  }
                } else {
                  _showSingleItemOptions(name: title, filePath: path);
                }
              },
              child: Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.5),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.more_vert,
                  color: Colors.white,
                  size: 18,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildImageGrid(
    List<dynamic> images,
    ThemeData theme,
    bool isDateWise,
    bool isGrouped,
    bool isGridView,
  ) {
    if (images.isEmpty) return _buildEmptyState(theme);
    if (isGrouped) {
      return _buildGroupedView<dynamic>(
        items: images,
        theme: theme,
        isGrid: isGridView,
        isDateWise: isDateWise,
        itemTileBuilder: (item, showDate) {
          final isSelected = item is AssetEntity
              ? _selectedAssetIds.contains(item.id)
              : _selectedFilePaths.contains(item.path);
          DateTime date = DateTime.fromMillisecondsSinceEpoch(0);
          if (item is AssetEntity) {
            date = item.createDateTime;
          } else if (item is FileSystemEntity) {
            date = _fileModifiedOf(item);
          }
          final dateStr = FileUtils.formatDate(date);
          return _SelectedFrame(
            selected: isSelected,
            isList: !isGridView,
            theme: theme,
            child: isGridView
                ? _buildImageTile(
                    item,
                    theme,
                    isSelected,
                    showDate,
                    dateStr,
                    images,
                  )
                : _buildImageListTile(
                    item,
                    theme,
                    isSelected,
                    showDate,
                    dateStr,
                    images,
                  ),
          );
        },
      );
    }
    if (isGridView) {
      return GridView.builder(
        padding: EdgeInsets.fromLTRB(
          6, 6, 6, 6 + MediaQuery.paddingOf(context).bottom,
        ),
        physics: const BouncingScrollPhysics(),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          crossAxisSpacing: 6,
          mainAxisSpacing: 6,
        ),
        itemCount: images.length,
        itemBuilder: (context, index) {
          final item = images[index];
          final isSelected = item is AssetEntity
              ? _selectedAssetIds.contains(item.id)
              : _selectedFilePaths.contains(item.path);
          DateTime date = DateTime.fromMillisecondsSinceEpoch(0);
          if (item is AssetEntity) {
            date = item.createDateTime;
          } else if (item is FileSystemEntity) {
            date = _fileModifiedOf(item);
          }
          final dateStr = FileUtils.formatDate(date);
          return _SelectedFrame(
            selected: isSelected,
            isList: false,
            theme: theme,
            child: _buildImageTile(
              item,
              theme,
              isSelected,
              isDateWise,
              dateStr,
              images,
            ),
          );
        },
      );
    }
    return ListView.builder(
      physics: const BouncingScrollPhysics(),
      itemCount: images.length,
      itemBuilder: (context, index) {
        final item = images[index];
        final isSelected = item is AssetEntity
            ? _selectedAssetIds.contains(item.id)
            : _selectedFilePaths.contains(item.path);
        DateTime date = DateTime.fromMillisecondsSinceEpoch(0);
        if (item is AssetEntity) {
          date = item.createDateTime;
        } else if (item is FileSystemEntity) {
          date = _fileModifiedOf(item);
        }
        final dateStr = FileUtils.formatDate(date);
        return _SelectedFrame(
          selected: isSelected,
          isList: true,
          theme: theme,
          child: _buildImageListTile(
            item,
            theme,
            isSelected,
            isDateWise,
            dateStr,
            images,
          ),
        );
      },
    );
  }

  /// List view tiles for images: thumbnail + title + date
  Widget _buildImageListTile(
    dynamic item,
    ThemeData theme,
    bool isSelected,
    bool showDate,
    String dateStr,
    List<dynamic> images,
  ) {
    final isAsset = item is AssetEntity;
    final id = isAsset ? item.id : item.path;
    final path = isAsset ? '' : item.path;
    final title = isAsset
        ? (item.title ?? 'Image_$id')
        : path_helper.basename(path);

    return ListTile(
      key: ValueKey(id),
      onTap: () async {
        if (_isSelectionMode) {
          _toggleSelection(isAsset ? null : path, isAsset ? id : null);
        } else {
          if (isAsset) {
            final file = await item.file;
            if (file != null && mounted) {
              // "Opening method" gate: If there is no default, the unified dialog will be displayed first (this application is checked by default)
              final proceed = await context
                  .read<FileManagerProvider>()
                  .ensureOpenWithChoice(context, file.path);
              if (!proceed || !mounted) return;
              Navigator.push(
                context,
                _slideRoute(
                  ImageViewerScreen(
                    imagePath: file.path,
                    siblingItems: images,
                    initialAssetId: item.id,
                  ),
                ),
              );
            }
          } else {
            // "Opening method" gate: If there is no default, the unified dialog will be displayed first (this application is checked by default)
            final proceed = await context
                .read<FileManagerProvider>()
                .ensureOpenWithChoice(context, path);
            if (!proceed || !mounted) return;
            Navigator.push(
              context,
              _slideRoute(
                ImageViewerScreen(imagePath: path, siblingItems: images),
              ),
            );
          }
        }
      },
      onLongPress: () =>
          _toggleSelection(isAsset ? null : path, isAsset ? id : null),
      leading: Stack(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: SizedBox(
              width: 40,
              height: 40,
              child: isAsset
                  ? _CachedImageTile(
                      asset: item,
                      onTap: () {},
                      onLongPress: () {},
                    )
                  : FileUtils.isSvg(path)
                  ? SvgPicture.file(
                      File(path),
                      fit: BoxFit.cover,
                      placeholderBuilder: (context) => Container(
                        color: Colors.grey.withValues(alpha: 0.1),
                        child: Center(
                          child: FileTypeIcon(
                            icon: Broken.image,
                            label: FileUtils.getImageTypeLabel(path),
                            color: Colors.grey,
                            iconScale: 20 / 28,
                          ),
                        ),
                      ),
                    )
                  : Image(
                      image: imageProviderForFile(File(path), cacheWidth: 120),
                      fit: BoxFit.cover,
                      errorBuilder: (context, error, stackTrace) => Container(
                        color: Colors.grey.withValues(alpha: 0.1),
                        child: Center(
                          child: FileTypeIcon(
                            icon: Broken.image,
                            label: FileUtils.getImageTypeLabel(path),
                            color: Colors.grey,
                            iconScale: 20 / 28,
                          ),
                        ),
                      ),
                    ),
            ),
          ),
          if (_showCloudBadge(path))
            Positioned(
              top: 0,
              left: 0,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.55),
                  borderRadius: const BorderRadius.only(
                    bottomRight: Radius.circular(6),
                    topLeft: Radius.circular(8),
                  ),
                ),
                child: const Icon(Broken.cloud, color: Colors.white, size: 10),
              ),
            ),
          if (_isSelectionMode || isSelected)
            Positioned(
              bottom: 0,
              right: 0,
              child: Icon(
                isSelected ? Broken.tick_square : Icons.check_box_outline_blank,
                color: isSelected
                    ? theme.colorScheme.primary
                    : Colors.white.withValues(alpha: 0.8),
                size: 20,
              ),
            ),
        ],
      ),
      title: Row(
        children: [
          Expanded(
            child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ],
      ),
      subtitle: showDate
          ? Text(
              dateStr,
              style: TextStyle(
                fontSize: 12,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
              ),
            )
          : null,
      trailing: _isSelectionMode
          ? null
          : IconButton(
              icon: const Icon(Icons.more_vert),
              onPressed: () async {
                if (isAsset) {
                  final f = await item.file;
                  if (f != null) {
                    _showSingleItemOptions(
                      name: title,
                      filePath: f.path,
                      assetId: item.id,
                    );
                  }
                } else {
                  _showSingleItemOptions(name: title, filePath: path);
                }
              },
            ),
    );
  }

  Widget _RemoteVideoTile({
    required String remotePath,
    required VoidCallback onTap,
    required VoidCallback onLongPress,
  }) {
    return _RemoteVideoTileWidget(
      remotePath: remotePath,
      onTap: onTap,
      onLongPress: onLongPress,
    );
  }

  Widget _buildVideoTile(
    dynamic item,
    ThemeData theme,
    bool isSelected,
    bool showDate,
    String dateStr,
    List<dynamic> videoList,
  ) {
    final isAsset = item is AssetEntity;
    final id = isAsset ? item.id : item.path;
    final path = isAsset ? '' : item.path;
    final title = isAsset
        ? (item.title ?? 'Video_$id')
        : path_helper.basename(path);
    // Local media thumbnail switch: Control local and remote thumbnail master switch
    final showMediaPreviews = context.select<FileManagerProvider, bool>(
      (p) => p.showMediaPreviews,
    );
    // Remote media thumbnail switch: only controls remote file thumbnails
    final showRemoteThumb = PreferencesService.getRemoteMediaThumbnailPreview();
    // Whether it is a remote file
    final isRemote = path.startsWith('remote://');
    // Thumbnails are displayed only when the thumbnail master switch is turned on and (local file or remote switch is turned on)
    final showThumb = showMediaPreviews && (!isRemote || showRemoteThumb);

    return Stack(
      key: ValueKey(id),
      fit: StackFit.expand,
      children: [
        if (isAsset && showThumb)
          _CachedVideoTile(
            asset: item,
            onTap: () async {
              if (_isSelectionMode) {
                _toggleSelection(null, item.id);
              } else {
                final file = await item.file;
                if (file != null && mounted) {
                  // "Opening method" gate: If there is no default, the unified dialog will be displayed first (this application is checked by default)
                  final proceed = await context
                      .read<FileManagerProvider>()
                      .ensureOpenWithChoice(context, file.path);
                  if (!proceed || !mounted) return;
                  Navigator.push(
                    context,
                    _slideRoute(
                      VideoPlayerScreen(
                        videoPath: file.path,
                        playlist: videoList,
                        initialIndex: videoList.indexOf(item),
                      ),
                    ),
                  ).then((_) {
                    if (mounted) setState(() {});
                  });
                }
              }
            },
            onLongPress: () => _toggleSelection(null, item.id),
          )
        else if (isRemote && showThumb)
          _RemoteVideoTile(
            remotePath: path,
            onTap: () {
              if (_isSelectionMode) {
                _toggleSelection(path, null);
              } else {
                Navigator.push(
                  context,
                  _slideRoute(
                    VideoPlayerScreen(
                      videoPath: path,
                      playlist: videoList,
                      initialIndex: videoList.indexOf(item),
                    ),
                  ),
                ).then((_) {
                  if (mounted) setState(() {});
                });
              }
            },
            onLongPress: () => _toggleSelection(path, null),
          )
        else
          GestureDetector(
            onTap: () async {
              if (_isSelectionMode) {
                _toggleSelection(path, null);
              } else {
                // "Opening method" gate: If there is no default, the unified dialog will be displayed first (this application is checked by default)
                final proceed = await context
                    .read<FileManagerProvider>()
                    .ensureOpenWithChoice(context, path);
                if (!proceed || !mounted) return;
                Navigator.push(
                  context,
                  _slideRoute(
                    VideoPlayerScreen(
                      videoPath: path,
                      playlist: videoList,
                      initialIndex: videoList.indexOf(item),
                    ),
                  ),
                ).then((_) {
                  if (mounted) setState(() {});
                });
              }
            },
            onLongPress: () => _toggleSelection(path, null),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: _LocalVideoTile(
                filePath: path,
                title: title,
                theme: theme,
              ),
            ),
          ),
        if (showDate)
          Positioned(
            bottom: 4,
            left: 4,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                dateStr.split(',').first,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 9,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        if (_showCloudBadge(path))
          Positioned(
            top: 4,
            left: 4,
            child: Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.5),
                shape: BoxShape.circle,
              ),
              child: const Icon(Broken.cloud, color: Colors.white, size: 12),
            ),
          ),
        if (_isSelectionMode || isSelected)
          Positioned(
            top: 6,
            right: 6,
            child: Icon(
              isSelected ? Broken.tick_square : Icons.check_box_outline_blank,
              color: isSelected
                  ? theme.colorScheme.primary
                  : Colors.white.withValues(alpha: 0.8),
              size: 24,
            ),
          )
        else
          Positioned(
            top: 4,
            right: 4,
            child: InkWell(
              onTap: () async {
                if (isAsset) {
                  final f = await item.file;
                  if (f != null) {
                    _showSingleItemOptions(
                      name: title,
                      filePath: f.path,
                      assetId: item.id,
                    );
                  }
                } else {
                  _showSingleItemOptions(name: title, filePath: path);
                }
              },
              child: Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.5),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.more_vert,
                  color: Colors.white,
                  size: 18,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildVideoGrid(
    List<dynamic> videos,
    ThemeData theme,
    bool isDateWise,
    bool isGrouped,
    bool isGridView,
  ) {
    if (videos.isEmpty) return _buildEmptyState(theme);
    if (isGrouped) {
      return _buildGroupedView<dynamic>(
        items: videos,
        theme: theme,
        isGrid: isGridView,
        isDateWise: isDateWise,
        itemTileBuilder: (item, showDate) {
          final isSelected = item is AssetEntity
              ? _selectedAssetIds.contains(item.id)
              : _selectedFilePaths.contains(item.path);
          DateTime date = DateTime.fromMillisecondsSinceEpoch(0);
          if (item is AssetEntity) {
            date = item.createDateTime;
          } else if (item is FileSystemEntity) {
            date = _fileModifiedOf(item);
          }
          final dateStr = FileUtils.formatDate(date);
          return _SelectedFrame(
            selected: isSelected,
            isList: !isGridView,
            theme: theme,
            child: isGridView
                ? _buildVideoTile(
                    item,
                    theme,
                    isSelected,
                    showDate,
                    dateStr,
                    videos,
                  )
                : _buildVideoListTile(
                    item,
                    theme,
                    isSelected,
                    showDate,
                    dateStr,
                    videos,
                  ),
          );
        },
      );
    }
    if (isGridView) {
      return GridView.builder(
        padding: EdgeInsets.fromLTRB(
          6, 6, 6, 6 + MediaQuery.paddingOf(context).bottom,
        ),
        physics: const BouncingScrollPhysics(),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          crossAxisSpacing: 6,
          mainAxisSpacing: 6,
        ),
        itemCount: videos.length,
        itemBuilder: (context, index) {
          final item = videos[index];
          final isSelected = item is AssetEntity
              ? _selectedAssetIds.contains(item.id)
              : _selectedFilePaths.contains(item.path);
          DateTime date = DateTime.fromMillisecondsSinceEpoch(0);
          if (item is AssetEntity) {
            date = item.createDateTime;
          } else if (item is FileSystemEntity) {
            date = _fileModifiedOf(item);
          }
          final dateStr = FileUtils.formatDate(date);
          return _SelectedFrame(
            selected: isSelected,
            isList: false,
            theme: theme,
            child: _buildVideoTile(
              item,
              theme,
              isSelected,
              isDateWise,
              dateStr,
              videos,
            ),
          );
        },
      );
    }
    return ListView.builder(
      physics: const BouncingScrollPhysics(),
      itemCount: videos.length,
      itemBuilder: (context, index) {
        final item = videos[index];
        final isSelected = item is AssetEntity
            ? _selectedAssetIds.contains(item.id)
            : _selectedFilePaths.contains(item.path);
        DateTime date = DateTime.fromMillisecondsSinceEpoch(0);
        if (item is AssetEntity) {
          date = item.createDateTime;
        } else if (item is FileSystemEntity) {
          date = _fileModifiedOf(item);
        }
        final dateStr = FileUtils.formatDate(date);
        return _SelectedFrame(
          selected: isSelected,
          isList: true,
          theme: theme,
          child: _buildVideoListTile(
            item,
            theme,
            isSelected,
            isDateWise,
            dateStr,
            videos,
          ),
        );
      },
    );
  }

  /// List view tiles for videos: thumbnail + title + date
  Widget _buildVideoListTile(
    dynamic item,
    ThemeData theme,
    bool isSelected,
    bool showDate,
    String dateStr,
    List<dynamic> videoList,
  ) {
    final isAsset = item is AssetEntity;
    final id = isAsset ? item.id : item.path;
    final path = isAsset ? '' : item.path;
    final title = isAsset
        ? (item.title ?? 'Video_$id')
        : path_helper.basename(path);
    // Local media thumbnail switch: Control local and remote thumbnail master switch
    final showMediaPreviews = context.select<FileManagerProvider, bool>(
      (p) => p.showMediaPreviews,
    );
    // Remote media thumbnail switch: only controls remote file thumbnails
    final showRemoteThumb = PreferencesService.getRemoteMediaThumbnailPreview();
    final isRemote = path.startsWith('remote://');
    final showThumb = showMediaPreviews && (!isRemote || showRemoteThumb);

    return ListTile(
      key: ValueKey(id),
      onTap: () async {
        if (_isSelectionMode) {
          _toggleSelection(isAsset ? null : path, isAsset ? id : null);
        } else {
          if (isAsset) {
            final file = await item.file;
            if (file != null && mounted) {
              // "Opening method" gate: If there is no default, the unified dialog will be displayed first (this application is checked by default)
              final proceed = await context
                  .read<FileManagerProvider>()
                  .ensureOpenWithChoice(context, file.path);
              if (!proceed || !mounted) return;
              Navigator.push(
                context,
                _slideRoute(
                  VideoPlayerScreen(
                    videoPath: file.path,
                    playlist: videoList,
                    initialIndex: videoList.indexOf(item),
                  ),
                ),
              ).then((_) {
                if (mounted) setState(() {});
              });
            }
          } else {
            // "Opening method" gate: If there is no default, the unified dialog will be displayed first (this application is checked by default)
            final proceed = await context
                .read<FileManagerProvider>()
                .ensureOpenWithChoice(context, path);
            if (!proceed || !mounted) return;
            Navigator.push(
              context,
              _slideRoute(
                VideoPlayerScreen(
                  videoPath: path,
                  playlist: videoList,
                  initialIndex: videoList.indexOf(item),
                ),
              ),
            ).then((_) {
              if (mounted) setState(() {});
            });
          }
        }
      },
      onLongPress: () =>
          _toggleSelection(isAsset ? null : path, isAsset ? id : null),
      leading: Stack(
        children: [
          // Thumbnails are controlled by switches: no thumbnails are displayed when the local switch is turned off;
          // When the local switch is turned on, the remote file also needs the remote switch to be turned on.
          if (isAsset && showThumb)
            _VideoListThumbnail(asset: item, size: 40)
          else if (isRemote && showThumb)
            _VideoListThumbnail(remotePath: path, size: 40)
          else if (!isRemote && showThumb)
            _VideoListThumbnail(filePath: path, size: 40)
          else
            FileTypeIcon(
              icon: Broken.video,
              label: _videoImageLabel(title, video: true),
              color: theme.colorScheme.primary,
              iconScale: 40 / 28,
            ),
          if (_showCloudBadge(path))
            Positioned(
              top: 0,
              left: 0,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.55),
                  borderRadius: const BorderRadius.only(
                    bottomRight: Radius.circular(6),
                    topLeft: Radius.circular(8),
                  ),
                ),
                child: const Icon(Broken.cloud, color: Colors.white, size: 10),
              ),
            ),
          if (_isSelectionMode || isSelected)
            Positioned(
              bottom: 0,
              right: 0,
              child: Icon(
                isSelected ? Broken.tick_square : Icons.check_box_outline_blank,
                color: isSelected
                    ? theme.colorScheme.primary
                    : Colors.white.withValues(alpha: 0.8),
                size: 20,
              ),
            ),
        ],
      ),
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: showDate
          ? Text(
              dateStr,
              style: TextStyle(
                fontSize: 12,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
              ),
            )
          : null,
      trailing: _isSelectionMode
          ? null
          : IconButton(
              icon: const Icon(Icons.more_vert),
              onPressed: () async {
                if (isAsset) {
                  final f = await item.file;
                  if (f != null) {
                    _showSingleItemOptions(
                      name: title,
                      filePath: f.path,
                      assetId: item.id,
                    );
                  }
                } else {
                  _showSingleItemOptions(name: title, filePath: path);
                }
              },
            ),
    );
  }

  Widget _buildAudioTile(
    SongModel audio,
    ThemeData theme,
    bool isSelected,
    bool showDate,
    String dateStr,
    int index,
    List<SongModel> audios,
  ) {
    final path = audio.data;
    // Local media thumbnail switch: Control local audio cover display
    final showMediaPreviews = context.select<FileManagerProvider, bool>(
      (p) => p.showMediaPreviews,
    );
    return ListTile(
      key: ValueKey(path),
      onTap: () async {
        if (_isSelectionMode) {
          _toggleSelection(path, null);
        } else {
          // "Opening method" gate: If there is no default, the unified dialog will be displayed first (this application is checked by default)
          final proceed = await context
              .read<FileManagerProvider>()
              .ensureOpenWithChoice(context, path);
          if (!proceed || !mounted) return;
          Navigator.push(
            context,
            PageRouteBuilder(
              pageBuilder: (context, animation, secondaryAnimation) =>
                  AudioPlayerScreen(
                    audioPath: path,
                    title: audio.title,
                    artist: _isUnknownArtist(audio.artist)
                        ? L10n.of(context).msg5e32276d
                        : audio.artist!,
                    allSongs: audios,
                    initialIndex: index,
                  ),
              transitionsBuilder:
                  (context, animation, secondaryAnimation, child) =>
                      SlideTransition(
                        position:
                            Tween<Offset>(
                              begin: const Offset(0, 1),
                              end: Offset.zero,
                            ).animate(
                              CurvedAnimation(
                                parent: animation,
                                curve: Curves.easeOutCubic,
                              ),
                            ),
                        child: child,
                      ),
              transitionDuration: const Duration(milliseconds: 400),
            ),
          ).then((_) {
            // Refresh the button state when returning to the category page to ensure the latest lastPlayed is displayed
            if (mounted) setState(() {});
          });
        }
      },
      onLongPress: () => _toggleSelection(path, null),
      leading: Stack(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              color: theme.colorScheme.primaryContainer,
            ),
            child: showMediaPreviews
                ? QueryArtworkWidget(
                    id: audio.id,
                    type: ArtworkType.AUDIO,
                    artworkBorder: BorderRadius.circular(10),
                    artworkFit: BoxFit.cover,
                    artworkWidth: 40,
                    artworkHeight: 40,
                    nullArtworkWidget: Icon(
                      Broken.music,
                      size: 22,
                      color: theme.colorScheme.onPrimaryContainer,
                    ),
                  )
                : Icon(
                    Broken.music,
                    size: 22,
                    color: theme.colorScheme.onPrimaryContainer,
                  ),
          ),
          Positioned(
            left: 2,
            right: 2,
            bottom: 0,
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 1),
              decoration: BoxDecoration(
                color: theme.colorScheme.primaryContainer.withValues(alpha: 0.9),
                borderRadius: const BorderRadius.only(
                  bottomLeft: Radius.circular(10),
                  bottomRight: Radius.circular(10),
                ),
              ),
              child: Text(
                FileUtils.getAudioTypeLabel(path),
                style: TextStyle(
                  fontSize: 7.5,
                  fontWeight: FontWeight.w800,
                  color: theme.colorScheme.onPrimaryContainer,
                  letterSpacing: 0.2,
                  height: 1.0,
                ),
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.clip,
              ),
            ),
          ),
          if (_showCloudBadge(path))
            Positioned(
              top: 0,
              left: 0,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.55),
                  borderRadius: const BorderRadius.only(
                    bottomRight: Radius.circular(6),
                    topLeft: Radius.circular(10),
                  ),
                ),
                child: const Icon(Broken.cloud, color: Colors.white, size: 10),
              ),
            ),
          if (_isSelectionMode || isSelected)
            Positioned(
              bottom: 0,
              right: 0,
              child: Container(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  isSelected
                      ? Broken.tick_square
                      : Icons.check_box_outline_blank,
                  color: isSelected ? theme.colorScheme.primary : Colors.grey,
                  size: 20,
                ),
              ),
            ),
          if (_showCloudBadge(path))
            Positioned(
              top: 0,
              left: 0,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.55),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Broken.cloud, color: Colors.white, size: 10),
              ),
            ),
        ],
      ),
      title: Text(
        audio.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
      ),
      subtitle: Text(
        showDate
            ? '${_isUnknownArtist(audio.artist) ? L10n.of(context).msg5e32276d : audio.artist!} \u2022 $dateStr'
            : _isUnknownArtist(audio.artist)
            ? L10n.of(context).msg5e32276d
            : audio.artist!,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
          fontSize: 11,
        ),
      ),
      trailing: _isSelectionMode
          ? null
          : IconButton(
              icon: const Icon(Icons.more_vert),
              onPressed: () =>
                  _showSingleItemOptions(name: audio.title, filePath: path),
            ),
    );
  }

  Widget _buildAudioList(
    List<SongModel> audios,
    ThemeData theme,
    bool isDateWise,
    bool isGrouped,
    bool isGridView,
  ) {
    if (audios.isEmpty) return _buildEmptyState(theme);
    if (isGrouped) {
      return _buildGroupedView<SongModel>(
        items: audios,
        theme: theme,
        isGrid: isGridView,
        isDateWise: isDateWise,
        itemTileBuilder: (audio, showDate) {
          final path = audio.data;
          final isSelected = _selectedFilePaths.contains(path);
          final modified = _songModified(audio);
          final dateStr = modified != null
              ? FileUtils.formatDate(modified)
              : L10n.of(context).msg424a0110;
          final index = audios.indexOf(audio);
          return _SelectedFrame(
            selected: isSelected,
            isList: !isGridView,
            theme: theme,
            child: isGridView
                ? _buildAudioGridTile(
                    audio,
                    theme,
                    isSelected,
                    showDate,
                    dateStr,
                    index,
                    audios,
                  )
                : _buildAudioTile(
                    audio,
                    theme,
                    isSelected,
                    showDate,
                    dateStr,
                    index,
                    audios,
                  ),
          );
        },
      );
    }
    if (isGridView) {
      return GridView.builder(
        padding: EdgeInsets.fromLTRB(
          6, 6, 6, 6 + MediaQuery.paddingOf(context).bottom,
        ),
        physics: const BouncingScrollPhysics(),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          crossAxisSpacing: 6,
          mainAxisSpacing: 6,
        ),
        itemCount: audios.length,
        itemBuilder: (context, index) {
          final audio = audios[index];
          final path = audio.data;
          final isSelected = _selectedFilePaths.contains(path);
          final modified = _songModified(audio);
          final dateStr = modified != null
              ? FileUtils.formatDate(modified)
              : L10n.of(context).msg424a0110;
          return _SelectedFrame(
            selected: isSelected,
            isList: false,
            theme: theme,
            child: _buildAudioGridTile(
              audio,
              theme,
              isSelected,
              isDateWise,
              dateStr,
              index,
              audios,
            ),
          );
        },
      );
    }
    return ListView.builder(
      physics: const BouncingScrollPhysics(),
      itemCount: audios.length,
      itemBuilder: (context, index) {
        final audio = audios[index];
        final path = audio.data;
        final isSelected = _selectedFilePaths.contains(path);
        final modified = _songModified(audio);
        final dateStr = modified != null
            ? FileUtils.formatDate(modified)
            : L10n.of(context).msg424a0110;
        return _SelectedFrame(
          selected: isSelected,
          isList: true,
          theme: theme,
          child: _buildAudioTile(
            audio,
            theme,
            isSelected,
            isDateWise,
            dateStr,
            index,
            audios,
          ),
        );
      },
    );
  }

  /// Grid view tiles for audio: icon + title + artist
  Widget _buildAudioGridTile(
    SongModel audio,
    ThemeData theme,
    bool isSelected,
    bool showDate,
    String dateStr,
    int index,
    List<SongModel> audios,
  ) {
    final path = audio.data;
    final title = audio.title;
    final artist = _isUnknownArtist(audio.artist)
        ? L10n.of(context).msg5e32276d
        : audio.artist!;

    return GestureDetector(
      key: ValueKey(path),
      onTap: () async {
        if (_isSelectionMode) {
          _toggleSelection(path, null);
        } else {
          // "Opening method" gate: If there is no default, the unified dialog will be displayed first (this application is checked by default)
          final proceed = await context
              .read<FileManagerProvider>()
              .ensureOpenWithChoice(context, path);
          if (!proceed || !mounted) return;
          Navigator.push(
            context,
            PageRouteBuilder(
              pageBuilder: (context, animation, secondaryAnimation) =>
                  AudioPlayerScreen(
                    audioPath: path,
                    title: title,
                    artist: _isUnknownArtist(audio.artist)
                        ? L10n.of(context).msg5e32276d
                        : audio.artist!,
                    allSongs: audios,
                    initialIndex: index,
                  ),
              transitionsBuilder:
                  (context, animation, secondaryAnimation, child) =>
                      SlideTransition(
                        position:
                            Tween<Offset>(
                              begin: const Offset(0, 1),
                              end: Offset.zero,
                            ).animate(
                              CurvedAnimation(
                                parent: animation,
                                curve: Curves.easeOutCubic,
                              ),
                            ),
                        child: child,
                      ),
              transitionDuration: const Duration(milliseconds: 400),
            ),
          ).then((_) {
            if (mounted) setState(() {});
          });
        }
      },
      onLongPress: () => _toggleSelection(path, null),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Container(
            decoration: BoxDecoration(
              color: theme.colorScheme.primaryContainer.withValues(alpha: 0.2),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Broken.music, size: 32, color: theme.colorScheme.primary),
                const SizedBox(height: 4),
                Text(
                  FileUtils.getAudioTypeLabel(path),
                  style: TextStyle(
                    fontSize: 9,
                    fontWeight: FontWeight.w800,
                    color: theme.colorScheme.primary,
                    letterSpacing: 0.3,
                    height: 1.0,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                ),
                const SizedBox(height: 4),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 10,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (showDate)
            Positioned(
              bottom: 4,
              left: 4,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  dateStr.split(',').first,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 9,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          if (_isSelectionMode || isSelected)
            Positioned(
              top: 6,
              right: 6,
              child: Icon(
                isSelected ? Broken.tick_square : Icons.check_box_outline_blank,
                color: isSelected
                    ? theme.colorScheme.primary
                    : Colors.white.withValues(alpha: 0.8),
                size: 24,
              ),
            )
          else
            Positioned(
              top: 4,
              right: 4,
              child: InkWell(
                onTap: () =>
                    _showSingleItemOptions(name: title, filePath: path),
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.5),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.more_vert,
                    color: Colors.white,
                    size: 18,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildDocumentTile(
    FileSystemEntity doc,
    ThemeData theme,
    bool isSelected,
    bool showDate,
    int size,
    DateTime modified,
  ) {
    final path = doc.path;
    final name = path.split('/').last;
    final ext = name.contains('.')
        ? name.substring(name.lastIndexOf('.')).toLowerCase()
        : '';
    final icon = _docIcon(ext);
    final color = _docColor(ext);

    return ListTile(
      key: ValueKey(path),
      onTap: () {
        if (_isSelectionMode) {
          _toggleSelection(path, null);
        } else {
          context.read<FileManagerProvider>().openFile(context, path);
        }
      },
      onLongPress: () => _toggleSelection(path, null),
      leading: Stack(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Center(
              child: FileTypeIcon(
                icon: icon,
                label: FileUtils.getDocumentTypeLabel(path),
                color: color,
                iconScale: 1.0,
              ),
            ),
          ),
          if (_isSelectionMode || isSelected)
            Positioned(
              bottom: 0,
              right: 0,
              child: Container(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  isSelected
                      ? Broken.tick_square
                      : Icons.check_box_outline_blank,
                  color: isSelected ? theme.colorScheme.primary : Colors.grey,
                  size: 20,
                ),
              ),
            ),
          if (_showCloudBadge(path))
            Positioned(
              top: 0,
              left: 0,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.55),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Broken.cloud, color: Colors.white, size: 10),
              ),
            ),
        ],
      ),
      title: Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w500),
      ),
      subtitle: Text(
        showDate
            ? '${FileUtils.formatBytes(size, 1)} • ${FileUtils.formatDate(modified)}'
            : FileUtils.formatBytes(size, 1),
        style: TextStyle(
          color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
          fontSize: 11,
        ),
      ),
      trailing: _isSelectionMode
          ? null
          : IconButton(
              icon: const Icon(Icons.more_vert),
              onPressed: () =>
                  _showSingleItemOptions(name: name, filePath: path),
            ),
    );
  }

  Widget _buildDocumentList(
    List<FileSystemEntity> documents,
    ThemeData theme,
    bool isDateWise,
    bool isGrouped,
    bool isGridView,
  ) {
    if (documents.isEmpty) return _buildEmptyState(theme);
    if (isGrouped) {
      return _buildGroupedView<FileSystemEntity>(
        items: documents,
        theme: theme,
        isGrid: isGridView,
        isDateWise: isDateWise,
        itemTileBuilder: (doc, showDate) {
          final isSelected = _selectedFilePaths.contains(doc.path);
          final size = _fileSizeOf(doc);
          final modified = _fileModifiedOf(doc);
          return _SelectedFrame(
            selected: isSelected,
            isList: !isGridView,
            theme: theme,
            child: isGridView
                ? _buildDocumentGridTile(
                    doc,
                    theme,
                    isSelected,
                    showDate,
                    size,
                    modified,
                  )
                : _buildDocumentTile(
                    doc,
                    theme,
                    isSelected,
                    showDate,
                    size,
                    modified,
                  ),
          );
        },
      );
    }
    if (isGridView) {
      return GridView.builder(
        padding: EdgeInsets.fromLTRB(
          6, 6, 6, 6 + MediaQuery.paddingOf(context).bottom,
        ),
        physics: const BouncingScrollPhysics(),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          crossAxisSpacing: 6,
          mainAxisSpacing: 6,
        ),
        itemCount: documents.length,
        itemBuilder: (context, index) {
          final doc = documents[index];
          final isSelected = _selectedFilePaths.contains(doc.path);
          final size = _fileSizeOf(doc);
          final modified = _fileModifiedOf(doc);
          return _SelectedFrame(
            selected: isSelected,
            isList: false,
            theme: theme,
            child: _buildDocumentGridTile(
              doc,
              theme,
              isSelected,
              isDateWise,
              size,
              modified,
            ),
          );
        },
      );
    }
    return ListView.builder(
      physics: const BouncingScrollPhysics(),
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: documents.length,
      itemBuilder: (context, index) {
        final doc = documents[index];
        final isSelected = _selectedFilePaths.contains(doc.path);
        final size = _fileSizeOf(doc);
        final modified = _fileModifiedOf(doc);
        return _SelectedFrame(
          selected: isSelected,
          isList: true,
          theme: theme,
          child: _buildDocumentTile(
            doc,
            theme,
            isSelected,
            isDateWise,
            size,
            modified,
          ),
        );
      },
    );
  }

  /// Grid view tiles for documents: icon + filename + size
  Widget _buildDocumentGridTile(
    FileSystemEntity doc,
    ThemeData theme,
    bool isSelected,
    bool showDate,
    int size,
    DateTime modified,
  ) {
    final path = doc.path;
    final name = path.split('/').last;
    final ext = name.contains('.')
        ? name.substring(name.lastIndexOf('.')).toLowerCase()
        : '';
    final icon = _docIcon(ext);
    final color = _docColor(ext);
    final dateStr = FileUtils.formatDate(modified);

    return GestureDetector(
      key: ValueKey(path),
      onTap: () {
        if (_isSelectionMode) {
          _toggleSelection(path, null);
        } else {
          context.read<FileManagerProvider>().openFile(context, path);
        }
      },
      onLongPress: () => _toggleSelection(path, null),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Container(
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: color.withValues(alpha: 0.15)),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Center(
                    child: FileTypeIcon(
                      icon: icon,
                      label: FileUtils.getDocumentTypeLabel(path),
                      color: color,
                      iconScale: 1.0,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  FileUtils.formatBytes(size, 2),
                  style: TextStyle(
                    fontSize: 10,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                  ),
                ),
                if (showDate)
                  Text(
                    dateStr.split(',').first,
                    style: TextStyle(
                      fontSize: 9,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                    ),
                  ),
              ],
            ),
          ),
          if (_isSelectionMode || isSelected)
            Positioned(
              top: 6,
              right: 6,
              child: Icon(
                isSelected ? Broken.tick_square : Icons.check_box_outline_blank,
                color: isSelected
                    ? theme.colorScheme.primary
                    : Colors.white.withValues(alpha: 0.8),
                size: 24,
              ),
            )
          else
            Positioned(
              top: 4,
              right: 4,
              child: InkWell(
                onTap: () => _showSingleItemOptions(name: name, filePath: path),
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.5),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.more_vert,
                    color: Colors.white,
                    size: 18,
                  ),
                ),
              ),
            ),
          if (_showCloudBadge(path))
            Positioned(
              top: 4,
              left: 4,
              child: Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.5),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Broken.cloud, color: Colors.white, size: 12),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildGenericFileTile(
    FileSystemEntity file,
    ThemeData theme,
    bool isSelected,
    bool showDate,
    int size,
    DateTime modified,
  ) {
    final path = file.path;
    final name = path.split('/').last;
    final iconColor = FileUtils.getColorForFile(name, context);
    final isApk = FileUtils.canExtractApkIcon(name);

    return ListTile(
      key: ValueKey(path),
      onTap: () {
        if (_isSelectionMode) {
          _toggleSelection(path, null);
        } else {
          context.read<FileManagerProvider>().openFile(context, path);
        }
      },
      onLongPress: () => _toggleSelection(path, null),
      leading: Stack(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: iconColor.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(10),
            ),
            child: isApk
                ? _ApkThumbnail(path: path, iconColor: iconColor)
                : FileUtils.isSvg(path)
                ? ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: SvgPicture.file(
                      File(path),
                      fit: BoxFit.cover,
                      placeholderBuilder: (context) => Icon(
                        FileUtils.getIconForFile(name),
                        color: iconColor,
                        size: 22,
                      ),
                    ),
                  )
                : FileUtils.isArchive(path)
                ? ArchiveTypeIcon(
                    label: FileUtils.getArchiveTypeLabel(path),
                    color: iconColor,
                    iconScale: 1.0,
                  )
                : FileUtils.isDocument(path)
                ? Center(
                    child: FileTypeIcon(
                      icon: FileUtils.getIconForFile(name),
                      label: FileUtils.getDocumentTypeLabel(path),
                      color: iconColor,
                      iconScale: 1.0,
                    ),
                  )
                : Icon(
                    FileUtils.getIconForFile(name),
                    color: iconColor,
                    size: 22,
                  ),
          ),
          if (_isSelectionMode || isSelected)
            Positioned(
              bottom: 0,
              right: 0,
              child: Container(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  isSelected
                      ? Broken.tick_square
                      : Icons.check_box_outline_blank,
                  color: isSelected ? theme.colorScheme.primary : Colors.grey,
                  size: 20,
                ),
              ),
            ),
          if (_showCloudBadge(path))
            Positioned(
              top: 0,
              left: 0,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.55),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Broken.cloud, color: Colors.white, size: 10),
              ),
            ),
        ],
      ),
      title: Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w500),
      ),
      subtitle: Row(
        children: [
          Flexible(
            child: Text(
              showDate
                  ? '${FileUtils.formatBytes(size, 1)} • ${FileUtils.formatDate(modified)}'
                  : FileUtils.formatBytes(size, 1),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                fontSize: 11,
              ),
            ),
          ),
          // Installation package: Append "Installed/Not Installed" logo (there is no space under the icon in the list row).
          if (!path.startsWith('remote://') &&
              !path.startsWith('cryptremote://') &&
              FileUtils.isInstallPackage(path)) ...[
            const SizedBox(width: 6),
            InstallStatusBadge(
              path: path,
              size: size,
              modifiedMs: modified.millisecondsSinceEpoch,
              compact: true,
            ),
          ],
        ],
      ),
      trailing: _isSelectionMode
          ? null
          : IconButton(
              icon: const Icon(Icons.more_vert),
              onPressed: () =>
                  _showSingleItemOptions(name: name, filePath: path),
            ),
    );
  }

  Widget _buildGenericFileList(
    List<FileSystemEntity> files,
    ThemeData theme,
    bool isDateWise,
    bool isGrouped,
    bool isGridView,
  ) {
    if (files.isEmpty) return _buildEmptyState(theme);
    if (isGrouped) {
      return _buildGroupedView<FileSystemEntity>(
        items: files,
        theme: theme,
        isGrid: isGridView,
        isDateWise: isDateWise,
        itemTileBuilder: (file, showDate) {
          final isSelected = _selectedFilePaths.contains(file.path);
          final size = _fileSizeOf(file);
          final modified = _fileModifiedOf(file);
          return _SelectedFrame(
            selected: isSelected,
            isList: !isGridView,
            theme: theme,
            child: isGridView
                ? _buildGenericFileGridTile(
                    file,
                    theme,
                    isSelected,
                    showDate,
                    size,
                    modified,
                  )
                : _buildGenericFileTile(
                    file,
                    theme,
                    isSelected,
                    showDate,
                    size,
                    modified,
                  ),
          );
        },
      );
    }
    if (isGridView) {
      return GridView.builder(
        padding: EdgeInsets.fromLTRB(
          6, 6, 6, 6 + MediaQuery.paddingOf(context).bottom,
        ),
        physics: const BouncingScrollPhysics(),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          crossAxisSpacing: 6,
          mainAxisSpacing: 6,
        ),
        itemCount: files.length,
        itemBuilder: (context, index) {
          final file = files[index];
          final isSelected = _selectedFilePaths.contains(file.path);
          final size = _fileSizeOf(file);
          final modified = _fileModifiedOf(file);
          return _SelectedFrame(
            selected: isSelected,
            isList: false,
            theme: theme,
            child: _buildGenericFileGridTile(
              file,
              theme,
              isSelected,
              isDateWise,
              size,
              modified,
            ),
          );
        },
      );
    }
    return ListView.builder(
      physics: const BouncingScrollPhysics(),
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: files.length,
      itemBuilder: (context, index) {
        final file = files[index];
        final isSelected = _selectedFilePaths.contains(file.path);
        final size = _fileSizeOf(file);
        final modified = _fileModifiedOf(file);
        return _SelectedFrame(
          selected: isSelected,
          isList: true,
          theme: theme,
          child: _buildGenericFileTile(
            file,
            theme,
            isSelected,
            isDateWise,
            size,
            modified,
          ),
        );
      },
    );
  }

  /// Grid view tiles for common files (zip/download/installation package): icon + file name + size
  Widget _buildGenericFileGridTile(
    FileSystemEntity file,
    ThemeData theme,
    bool isSelected,
    bool showDate,
    int size,
    DateTime modified,
  ) {
    final path = file.path;
    final name = path.split('/').last;
    final iconColor = FileUtils.getColorForFile(name, context);
    final isApk = FileUtils.canExtractApkIcon(name);
    final dateStr = FileUtils.formatDate(modified);

    return GestureDetector(
      key: ValueKey(path),
      onTap: () {
        if (_isSelectionMode) {
          _toggleSelection(path, null);
        } else {
          context.read<FileManagerProvider>().openFile(context, path);
        }
      },
      onLongPress: () => _toggleSelection(path, null),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Container(
            decoration: BoxDecoration(
              color: iconColor.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: iconColor.withValues(alpha: 0.15)),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: iconColor.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Center(
                    child: isApk
                        ? _ApkThumbnail(path: path, iconColor: iconColor)
                        : FileUtils.isArchive(path)
                        ? ArchiveTypeIcon(
                            label: FileUtils.getArchiveTypeLabel(path),
                            color: iconColor,
                            iconScale: 1.0,
                          )
                        : Icon(
                            FileUtils.getIconForFile(name),
                            color: iconColor,
                            size: 22,
                          ),
                  ),
                ),
                // Installation package: The "Installed/Not Installed" logo is displayed directly below the icon.
                if (!path.startsWith('remote://') &&
                    !path.startsWith('cryptremote://') &&
                    FileUtils.isInstallPackage(path)) ...[
                  const SizedBox(height: 3),
                  InstallStatusBadge(
                    path: path,
                    size: size,
                    modifiedMs: modified.millisecondsSinceEpoch,
                    maxWidth: 44,
                  ),
                ],
                const SizedBox(height: 6),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  FileUtils.formatBytes(size, 2),
                  style: TextStyle(
                    fontSize: 10,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                  ),
                ),
                if (showDate)
                  Text(
                    dateStr.split(',').first,
                    style: TextStyle(
                      fontSize: 9,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                    ),
                  ),
              ],
            ),
          ),
          if (_isSelectionMode || isSelected)
            Positioned(
              top: 6,
              right: 6,
              child: Icon(
                isSelected ? Broken.tick_square : Icons.check_box_outline_blank,
                color: isSelected
                    ? theme.colorScheme.primary
                    : Colors.white.withValues(alpha: 0.8),
                size: 24,
              ),
            )
          else
            Positioned(
              top: 4,
              right: 4,
              child: InkWell(
                onTap: () => _showSingleItemOptions(name: name, filePath: path),
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.5),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.more_vert,
                    color: Colors.white,
                    size: 18,
                  ),
                ),
              ),
            ),
          if (_showCloudBadge(path))
            Positioned(
              top: 4,
              left: 4,
              child: Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.5),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Broken.cloud, color: Colors.white, size: 12),
              ),
            ),
        ],
      ),
    );
  }

  IconData _docIcon(String ext) {
    switch (ext) {
      case '.pdf':
        return Broken.document;
      case '.doc':
      case '.docx':
      case '.xls':
      case '.xlsx':
        return Broken.document_text;
      case '.ppt':
      case '.pptx':
        return Broken.presention_chart;
      case '.txt':
        return Icons.description;
      default:
        return Broken.document;
    }
  }

  Color _docColor(String ext) {
    switch (ext) {
      case '.pdf':
        return Colors.redAccent;
      case '.doc':
      case '.docx':
        return Colors.blueAccent;
      case '.xls':
      case '.xlsx':
        return Colors.green;
      case '.ppt':
      case '.pptx':
        return Colors.orangeAccent;
      case '.txt':
        return Colors.blue.shade700;
      default:
        return Colors.teal;
    }
  }

  Widget _buildEmptyState(ThemeData theme) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            _emptyIcon,
            size: 72,
            color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
          ),
          const SizedBox(height: 16),
          Text(
            L10n.of(context).ui_not_found_title(_title.toLowerCase()),
            style: TextStyle(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
              fontSize: 16,
            ),
          ),
        ],
      ),
    );
  }

  /// Placeholder view when media scan failed/missing permissions: description + retry button.
  /// Replaces the previous silent failure performance of "not loaded → infinite shimmer".
  Widget _buildLoadFailedState(ThemeData theme) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            Broken.info_circle,
            size: 72,
            color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
          ),
          const SizedBox(height: 16),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Text(
              L10n.of(context).ui_media_load_failed,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                fontSize: 16,
              ),
            ),
          ),
          const SizedBox(height: 20),
          ElevatedButton.icon(
            onPressed: () async {
              // Confirm/re-grant "All File Access" permissions before retrying (some ROM will be silently recycled),
              // Then force a full rescan. Provider captures in advance to avoid using context after async gap.
              final mediaProvider = context.read<MediaProvider>();
              try {
                final granted =
                    await Permission.manageExternalStorage.isGranted;
                if (!granted) {
                  await Permission.manageExternalStorage.request();
                }
              } catch (_) {}
              await mediaProvider.loadMedia(forceRefresh: true);
            },
            icon: const Icon(Broken.refresh, size: 18),
            label: Text(L10n.of(context).ui_retry),
          ),
        ],
      ),
    );
  }

  PageRoute _slideRoute(Widget page) {
    return PageRouteBuilder(
      pageBuilder: (context, animation, secondaryAnimation) => page,
      transitionsBuilder: (context, animation, secondaryAnimation, child) =>
          FadeTransition(opacity: animation, child: child),
      transitionDuration: const Duration(milliseconds: 250),
    );
  }

  Widget _buildScopeToggle(ThemeData theme) {
    final isLocal = _scopeFilter == _ScopeFilter.local;
    final outlineColor = theme.colorScheme.outline.withValues(alpha: 0.5);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Row(
        children: [
          // Local button + add local path
          Flexible(
            flex: 1,
            child: Container(
              height: 40,
              decoration: BoxDecoration(
                color: isLocal
                    ? theme.colorScheme.primary
                    : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 
                        0.4,
                      ),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: isLocal ? theme.colorScheme.primary : outlineColor,
                  width: isLocal ? 1.5 : 1,
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: InkWell(
                      onTap: () =>
                          setState(() => _scopeFilter = _ScopeFilter.local),
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        alignment: Alignment.center,
                        decoration: const BoxDecoration(
                          borderRadius: BorderRadius.horizontal(
                            left: Radius.circular(12),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Broken.folder_open,
                              size: 16,
                              color: isLocal
                                  ? theme.colorScheme.onPrimary
                                  : theme.colorScheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              L10n.of(context).ui_local,
                              style: TextStyle(
                                color: isLocal
                                    ? theme.colorScheme.onPrimary
                                    : theme.colorScheme.onSurfaceVariant,
                                fontSize: 13,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  _buildAddButton(
                    icon: Broken.add_square,
                    color: isLocal
                        ? theme.colorScheme.onPrimary
                        : theme.colorScheme.onSurfaceVariant,
                    onTap: _addLocalPath,
                    tooltip: L10n.of(context).ui_add_custom_path,
                  ),
                ],
              ),
            ),
          ),
          // Remote button + add remote path
          Flexible(
            flex: 1,
            child: Container(
              height: 40,
              decoration: BoxDecoration(
                color: !isLocal
                    ? theme.colorScheme.primary
                    : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 
                        0.4,
                      ),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: !isLocal ? theme.colorScheme.primary : outlineColor,
                  width: !isLocal ? 1.5 : 1,
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: InkWell(
                      // When remote protection is turned on and not unlocked, first verify PIN before switching to the remote range
                      onTap: () async {
                        if (_scopeFilter == _ScopeFilter.remote) return;
                        if (!await RemoteGuardService.guard(context)) return;
                        if (mounted) {
                          setState(() => _scopeFilter = _ScopeFilter.remote);
                        }
                      },
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        alignment: Alignment.center,
                        decoration: const BoxDecoration(
                          borderRadius: BorderRadius.horizontal(
                            left: Radius.circular(12),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Broken.cloud,
                              size: 16,
                              color: !isLocal
                                  ? theme.colorScheme.onPrimary
                                  : theme.colorScheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              L10n.of(context).ui_remote,
                              style: TextStyle(
                                color: !isLocal
                                    ? theme.colorScheme.onPrimary
                                    : theme.colorScheme.onSurfaceVariant,
                                fontSize: 13,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  _buildAddButton(
                    icon: Broken.add_square,
                    color: !isLocal
                        ? theme.colorScheme.onPrimary
                        : theme.colorScheme.onSurfaceVariant,
                    onTap: _addRemotePath,
                    tooltip: L10n.of(context).ui_add_remote_path,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// The small "+" button on the right side of the scope switching bar is used to quickly add
  /// local/remote scan paths.
  Widget _buildAddButton({
    required IconData icon,
    required Color color,
    required VoidCallback onTap,
    required String tooltip,
  }) {
    return Tooltip(
      message: tooltip,
      child: SizedBox(
        width: 34,
        height: 40,
        child: Material(
          color: Colors.transparent,
          borderRadius: const BorderRadius.horizontal(
            right: Radius.circular(12),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            borderRadius: const BorderRadius.horizontal(
              right: Radius.circular(12),
            ),
            child: Center(child: Icon(icon, size: 16, color: color)),
          ),
        ),
      ),
    );
  }

  /// Backup Button (Local → Remote): Icon only, located in the upper right corner of the AppBar.
  /// The dialog menu is displayed in the upper right corner (offset is not offset, naturally
  /// right-aligned).
  Widget _buildBackupButton(ThemeData theme) {
    return PopupMenuButton<_SyncMenuAction>(
      key: _syncMenuKey,
      icon: const Icon(Icons.backup_outlined),
      tooltip: L10n.of(context).ui_backup,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      onSelected: (action) async {
        if (action == _SyncMenuAction.toggleAuto) {
          final newValue = !_autoSyncEnabled;
          await CategorySyncService.setAutoSyncEnabled(
            _categoryLabel,
            newValue,
          );
          if (mounted) setState(() => _autoSyncEnabled = newValue);
          _reopenSyncMenu();
          return;
        }
        if (action == _SyncMenuAction.backupNow) {
          await _runSyncNow();
        }
      },
      itemBuilder: (context) => [
        _syncMenuItem(
          _SyncMenuAction.toggleAuto,
          _autoSyncEnabled ? Icons.toggle_on : Icons.toggle_off,
          L10n.of(context).ui_auto_backup,
        ),
        const PopupMenuDivider(),
        _syncMenuItem(
          _SyncMenuAction.backupNow,
          Icons.backup_outlined,
          L10n.of(context).ui_backup_now,
        ),
      ],
    );
  }

  Widget _buildFoldersToggle(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Container(
        height: 30,
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.25),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Expanded(
              child: InkWell(
                onTap: () {
                  setState(() => _showFoldersMode = false);
                  PreferencesService.savePreferFoldersInMedia(
                    widget.mediaType.name,
                    false,
                  );
                },
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: !_showFoldersMode
                        ? theme.colorScheme.secondaryContainer
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    L10n.of(context).msgb19671d6,
                    style: TextStyle(
                      color: !_showFoldersMode
                          ? theme.colorScheme.onSecondaryContainer
                          : theme.colorScheme.onSurfaceVariant,
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            ),
            Expanded(
              child: InkWell(
                onTap: () {
                  setState(() => _showFoldersMode = true);
                  PreferencesService.savePreferFoldersInMedia(
                    widget.mediaType.name,
                    true,
                  );
                },
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: _showFoldersMode
                        ? theme.colorScheme.secondaryContainer
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    L10n.of(context).msg1f4c1042,
                    style: TextStyle(
                      color: _showFoldersMode
                          ? theme.colorScheme.onSecondaryContainer
                          : theme.colorScheme.onSurfaceVariant,
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // File existence cache of mini player "resume" button: position stream will be rebuilt every tick
  // Button, the old implementation synchronizes existsSync for every build (continues to do IO on the UI thread during playback).
  // The result is reused within 5 seconds TTL, and the button is hidden up to 5 seconds after the file is deleted.
  final Map<String, (bool, int)> _resumeExistsCache = {};
  bool _resumeFileExists(String path) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final hit = _resumeExistsCache[path];
    if (hit != null && now - hit.$2 < 5000) return hit.$1;
    final ok = File(path).existsSync();
    _resumeExistsCache[path] = (ok, now);
    return ok;
  }

  Widget _buildResumePlayerButton(ThemeData theme) {
    final handler = getAudioHandler();
    final lastPlayed = PreferencesService.getLastPlayedAudio();

    String formatDuration(Duration d) {
      final h = d.inHours;
      final m = d.inMinutes % 60;
      final s = d.inSeconds % 60;
      if (h > 0) {
        return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
      }
      return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: StreamBuilder<PlaybackState>(
        stream: handler.playbackState,
        builder: (context, playingSnapshot) {
          final isPlaying = playingSnapshot.data?.playing ?? false;
          return StreamBuilder<MediaItem?>(
            stream: handler.mediaItem,
            builder: (context, itemSnapshot) {
              // Prioritize the use of the current track in the background player to ensure that the buttons are synchronized immediately after switching songs.
              // ⚠️ But when **video** is played in the background (videoSession), the video is hung in the handler.
              // The audio card must ignore it and return to lastPlayedAudio - otherwise exit from the video playback page
              // Enter the audio category page, and the card will display the video playback record (user feedback 2026-09-27).
              final audioSessionActive =
                  handler.hasActivePlayer && !handler.videoSession;
              final activeItem = audioSessionActive
                  ? (itemSnapshot.data ?? handler.currentMediaItem)
                  : null;
              final Map<String, String>? info;
              if (activeItem != null) {
                info = {
                  'path': activeItem.id,
                  'title': activeItem.title,
                  'artist': activeItem.artist ?? '',
                };
              } else if (lastPlayed != null) {
                info = lastPlayed;
              } else {
                return const SizedBox.shrink();
              }

              // Check whether the file still exists (with TTL cache to avoid synchronizing IO every tick)
              if (!_resumeFileExists(info['path']!)) {
                return const SizedBox.shrink();
              }

              final path = info['path']!;
              final title = info['title']!;
              final artist = info['artist']!;
              final isCurrentTrack = handler.isPlayingPath(path);
              // Only use position/duration in the stream when the background player is active, otherwise use 0 to avoid leaving old values behind
              final position = audioSessionActive
                  ? (playingSnapshot.data?.updatePosition ?? Duration.zero)
                  : Duration.zero;
              final duration = audioSessionActive
                  ? (itemSnapshot.data?.duration ?? Duration.zero)
                  : Duration.zero;
              final savedMs = PreferencesService.getPlaybackPosition(path);
              final savedPosition = savedMs != null
                  ? Duration(milliseconds: savedMs)
                  : Duration.zero;

              String subtitle;
              if (isCurrentTrack && isPlaying && duration > Duration.zero) {
                subtitle =
                    '${formatDuration(position)} / ${formatDuration(duration)}';
              } else if (isCurrentTrack &&
                  !isPlaying &&
                  duration > Duration.zero) {
                subtitle =
                    '${formatDuration(position)} / ${formatDuration(duration)} · ${L10n.of(context).ui_resume_playback}';
              } else if (savedPosition.inSeconds > 0) {
                subtitle =
                    '${L10n.of(context).ui_resume_playback} · ${formatDuration(savedPosition)}';
              } else {
                subtitle = _isUnknownArtist(artist)
                    ? L10n.of(context).msg5e32276d
                    : artist;
              }

              final progress = duration.inMilliseconds > 0
                  ? (position.inMilliseconds / duration.inMilliseconds).clamp(
                      0.0,
                      1.0,
                    )
                  : 0.0;

              return Stack(
                children: [
                  Positioned.fill(
                    child: CustomPaint(
                      painter: _RoundedRectProgressPainter(
                        progress: progress,
                        strokeWidth: 3,
                        radius: 16,
                        color: theme.colorScheme.primary,
                        backgroundColor: theme.colorScheme.onSurface
                            .withValues(alpha: 0.1),
                      ),
                    ),
                  ),
                  Material(
                    color: theme.colorScheme.primaryContainer.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(13),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(13),
                      onTap: () => _openAudioPlayerFromResume(
                            path,
                            title,
                            artist,
                            startPaused: true,
                          ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 40,
                              height: 40,
                              child: Material(
                                color: theme.colorScheme.primary,
                                shape: const CircleBorder(),
                                child: InkWell(
                                  customBorder: const CircleBorder(),
                                  onTap: () => _toggleResumePlayback(
                                    path,
                                    title,
                                    artist,
                                  ),
                                  child: Icon(
                                    isCurrentTrack && isPlaying
                                        ? Icons.pause_rounded
                                        : Icons.play_arrow_rounded,
                                    color: theme.colorScheme.onPrimary,
                                    size: 24,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  // The small blue title at the top (Continue Playing/Now Playing) has been removed:
                                  // Repeats the third line of the subtitle "Continue playing·Duration",
                                  // And the card is pushed up (user feedback 2026-11-15).
                                  Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                      color: theme.colorScheme.onSurface,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: theme.colorScheme.onSurface
                                          .withValues(alpha: 0.6),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Icon(
                              Icons.chevron_right_rounded,
                              color: theme.colorScheme.onSurface.withValues(alpha: 
                                0.4,
                              ),
                              size: 24,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }

  Widget _buildResumeVideoButton(ThemeData theme) {
    final lastPlayed = PreferencesService.getLastPlayedVideo();
    if (lastPlayed == null) return const SizedBox.shrink();

    final path = lastPlayed['path']!;
    final title = lastPlayed['title'] ?? '';
    if (!_resumeFileExists(path)) return const SizedBox.shrink();

    final savedMs = PreferencesService.getVideoPlaybackPosition(path);
    final savedPosition = savedMs != null
        ? Duration(milliseconds: savedMs)
        : Duration.zero;

    String formatDuration(Duration d) {
      final h = d.inHours;
      final m = d.inMinutes % 60;
      final s = d.inSeconds % 60;
      if (h > 0) {
        return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
      }
      return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }

    // The subtitle line will not be displayed when there is no playback record (the original implementation fell back to title, which would cause the title to be displayed twice).
    final subtitle = savedPosition.inSeconds > 0
        ? '${L10n.of(context).ui_resume_playback} · ${formatDuration(savedPosition)}'
        : null;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Material(
        color: theme.colorScheme.primaryContainer.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(13),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(13),
          onTap: () => _openVideoPlayerFromResume(path, startPaused: true),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                SizedBox(
                  width: 40,
                  height: 40,
                  child: Material(
                    color: theme.colorScheme.primary,
                    shape: const CircleBorder(),
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: () => _openVideoPlayerFromResume(path, startPaused: false),
                      child: Icon(
                        Icons.play_arrow_rounded,
                        color: theme.colorScheme.onPrimary,
                        size: 24,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // The blue "Continue Playing" subtitle at the top has been removed: it duplicates the subtitle and pushes up the card
                      // (Same adjustment as the audio card, user feedback 2026-11-15).
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: theme.colorScheme.onSurface,
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                  size: 24,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _openVideoPlayerFromResume(String path, {bool startPaused = false}) {
    Navigator.push(
      context,
      PageRouteBuilder(
        pageBuilder: (context, animation, secondaryAnimation) =>
            VideoPlayerScreen(videoPath: path, startPaused: startPaused),
        transitionsBuilder: (context, animation, secondaryAnimation, child) =>
            SlideTransition(
              position:
                  Tween<Offset>(
                    begin: const Offset(0, 1),
                    end: Offset.zero,
                  ).animate(
                    CurvedAnimation(
                      parent: animation,
                      curve: Curves.easeOutCubic,
                    ),
                  ),
              child: child,
            ),
        transitionDuration: const Duration(milliseconds: 400),
      ),
    ).then((_) {
      if (mounted) setState(() {});
    });
  }

  void _openAudioPlayerFromResume(
    String path,
    String title,
    String artist, {
    bool startPaused = false,
  }) {
    final handler = getAudioHandler();
    final isSamePlaying =
        handler.isPlayingPath(path) && handler.hasActivePlayer;

    if (!isSamePlaying && handler.hasActivePlayer) {
      // Other songs are being played, please stop the background player first to avoid simultaneous sound with the new player.
      handler.stop();
    }

    final provider = context.read<MediaProvider>();
    // ⚠️ You cannot directly use the entire table `provider.audios` as a queue: it is a **full union** (local scan
    // Result + remote server files scanned out from the custom path). When using a local path to resume,
    // Remote audio will be mixed into the queue - user feedback "Local songs are played, but remote audio appears inexplicably in the play queue."
    // document". The remote item must be streamed before it can be played. If it is mixed in the local queue and clicked, it will "not respond/jump elsewhere".
    // Here, filter by "same side as current track": only local items will be retained for local tracks, and only remote items will be retained for remote tracks.
    final wantRemote = MediaProvider.isRemotePath(path);
    final audios = provider.audios
        .where((s) => MediaProvider.isRemotePath(s.data) == wantRemote)
        .toList();
    final index = audios.indexWhere((s) => s.data == path);

    Navigator.push(
      context,
      PageRouteBuilder(
        pageBuilder: (context, animation, secondaryAnimation) =>
            AudioPlayerScreen(
              audioPath: path,
              title: title,
              artist: artist,
              allSongs: index >= 0 ? audios : null,
              initialIndex: index >= 0 ? index : 0,
              existingPlayer: isSamePlaying ? handler.currentPlayer : null,
              startPaused: startPaused,
            ),
        transitionsBuilder: (context, animation, secondaryAnimation, child) =>
            SlideTransition(
              position:
                  Tween<Offset>(
                    begin: const Offset(0, 1),
                    end: Offset.zero,
                  ).animate(
                    CurvedAnimation(
                      parent: animation,
                      curve: Curves.easeOutCubic,
                    ),
                  ),
              child: child,
            ),
        transitionDuration: const Duration(milliseconds: 400),
      ),
    ).then((_) {
      // Refresh the button state when returning to the category page to ensure the latest lastPlayed is displayed
      if (mounted) setState(() {});
    });
  }

  Future<void> _toggleResumePlayback(
    String path,
    String title,
    String artist,
  ) async {
    final handler = getAudioHandler();
    final isCurrentTrack = handler.isPlayingPath(path);

    if (!handler.hasActivePlayer || !isCurrentTrack) {
      // There is no player or the current song is playing: Open the player and start playing
      _openAudioPlayerFromResume(
        path,
        title,
        artist,
        startPaused: false,
      );
      return;
    }

    if (handler.playbackState.value.playing) {
      await handler.pause();
    } else {
      await handler.play();
    }
  }
}

class _RoundedRectProgressPainter extends CustomPainter {
  final double progress;
  final double strokeWidth;
  final double radius;
  final Color color;
  final Color backgroundColor;

  _RoundedRectProgressPainter({
    required this.progress,
    required this.strokeWidth,
    required this.radius,
    required this.color,
    required this.backgroundColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromLTWH(
      strokeWidth / 2,
      strokeWidth / 2,
      size.width - strokeWidth,
      size.height - strokeWidth,
    );
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(radius));

    final bgPaint = Paint()
      ..color = backgroundColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    final fgPaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    final path = Path()..addRRect(rrect);

    // Draw background track
    canvas.drawPath(path, bgPaint);

    // Draw the foreground based on progress
    if (progress > 0) {
      final metrics = path.computeMetrics().first;
      final drawLength = metrics.length * progress;
      final extractedPath = metrics.extractPath(0, drawLength);
      canvas.drawPath(extractedPath, fgPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _RoundedRectProgressPainter oldDelegate) {
    return oldDelegate.progress != progress ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.radius != radius ||
        oldDelegate.color != color ||
        oldDelegate.backgroundColor != backgroundColor;
  }
}

/// The category page loads the animation host of the placeholder (skeleton screen).
///
/// **ticker life cycle == placeholder lifecycle**: AnimationController will be running only when
/// the placeholder is really hung on the widget tree; after the data arrives, the placeholder is
/// removed → `dispose()` → the ticker is released immediately, and no continuous animation remains
/// on the page. This is the radical solution to the hidden power consumption problem of "redrawing
/// every frame after loading is completed" (don't change it back to page-level controller +
/// resident repeat).
///
/// `SingleTickerProviderStateMixin` will also let the ticker follow `TickerMode`: automatically
/// muted when blocked by Offstage/non-current routing, no additional processing is required.
class _CategoryShimmerLoading extends StatefulWidget {
  /// Consistent with the current list/grid view mode to avoid instant visual jumps when loading is
  /// completed.
  final bool isGridView;

  const _CategoryShimmerLoading({required this.isGridView});

  @override
  State<_CategoryShimmerLoading> createState() =>
      _CategoryShimmerLoadingState();
}

class _CategoryShimmerLoadingState extends State<_CategoryShimmerLoading>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1500),
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final baseColor = isDark
        ? const Color(0xFF1E1E2E)
        : const Color(0xFFE0E0E0);
    final highlightColor = isDark
        ? const Color(0xFF2A2A3E)
        : const Color(0xFFF5F5F5);

    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        // List view: maintain a consistent visual placeholder with the actual list and avoid flickering grid background on startup
        if (!widget.isGridView) {
          return ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            itemCount: 18,
            itemBuilder: (context, index) {
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  children: [
                    // Thumbnail placeholder (fixed 40x40, consistent with the list icon)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: ShaderMask(
                        shaderCallback: (rect) => LinearGradient(
                          colors: [baseColor, highlightColor, baseColor],
                          stops: [0.0, _controller.value, 1.0],
                        ).createShader(rect),
                        child: const SizedBox(width: 40, height: 40),
                      ),
                    ),
                    const SizedBox(width: 12),
                    // Title + subtitle placeholder
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: ShaderMask(
                              shaderCallback: (rect) => LinearGradient(
                                colors: [baseColor, highlightColor, baseColor],
                                stops: [0.0, _controller.value, 1.0],
                              ).createShader(rect),
                              child: const SizedBox(
                                height: 12,
                                width: double.infinity,
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: ShaderMask(
                              shaderCallback: (rect) => LinearGradient(
                                colors: [baseColor, highlightColor, baseColor],
                                stops: [0.0, _controller.value, 1.0],
                              ).createShader(rect),
                              child: SizedBox(
                                height: 10,
                                width: MediaQuery.of(context).size.width * 0.4,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          );
        }
        // Grid view: 3 columns of square placeholders
        return GridView.builder(
          padding: const EdgeInsets.all(8),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 3,
            crossAxisSpacing: 6,
            mainAxisSpacing: 6,
          ),
          itemCount: 24,
          itemBuilder: (context, index) {
            return ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: ShaderMask(
                shaderCallback: (rect) => LinearGradient(
                  colors: [baseColor, highlightColor, baseColor],
                  stops: [0.0, _controller.value, 1.0],
                ).createShader(rect),
                child: Container(color: baseColor),
              ),
            );
          },
        );
      },
    );
  }
}

class _ThumbnailShimmerPlaceholder extends StatefulWidget {
  const _ThumbnailShimmerPlaceholder({super.key});

  @override
  State<_ThumbnailShimmerPlaceholder> createState() =>
      _ThumbnailShimmerPlaceholderState();
}

class _ThumbnailShimmerPlaceholderState
    extends State<_ThumbnailShimmerPlaceholder>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final baseColor = isDark
        ? const Color(0xFF1E1E2E)
        : const Color(0xFFE0E0E0);
    final highlightColor = isDark
        ? const Color(0xFF2A2A3E)
        : const Color(0xFFF5F5F5);

    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) => ShaderMask(
        shaderCallback: (rect) => LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [baseColor, highlightColor, baseColor],
          stops: [0.0, _controller.value, 1.0],
        ).createShader(rect),
        child: Container(color: baseColor),
      ),
    );
  }
}

/// Remote image thumbnails: download to local cache on demand and display to avoid
/// `Image.file(remote://...)` failure.
class _RemoteImageThumb extends StatefulWidget {
  final String path;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  const _RemoteImageThumb({
    required this.path,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  State<_RemoteImageThumb> createState() => _RemoteImageThumbState();
}

class _RemoteImageThumbState extends State<_RemoteImageThumb> {
  File? _cached;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final local = await FileManagerProvider.downloadRemoteFileToCache(
      widget.path,
    );
    // Existence is only confirmed asynchronously once when the download is completed; no longer existsSync every time in the build
    // (Rolling rebuild high frequency triggered synchronous IO). The cached files are subsequently cleared by the errorBuilder.
    final file = local == null ? null : File(local);
    final exists = file != null && await file.exists();
    if (mounted) {
      setState(() {
        _cached = exists ? file : null;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: _loading
            ? Container(
                color: Colors.grey.withValues(alpha: 0.1),
                child: const Center(
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.grey,
                    ),
                  ),
                ),
              )
            : (_cached != null
                  ? (FileUtils.isSvg(widget.path)
                        ? SvgPicture.file(
                            _cached!,
                            fit: BoxFit.cover,
                            width: double.infinity,
                            height: double.infinity,
                          )
                        : Image(
                            image: imageProviderForFile(_cached!, cacheWidth: 300),
                            fit: BoxFit.cover,
                            width: double.infinity,
                            height: double.infinity,
                            errorBuilder: (c, e, s) => Container(
                              color: Colors.grey.withValues(alpha: 0.1),
                              child: const Center(
                                child: Icon(
                                  Broken.image,
                                  size: 24,
                                  color: Colors.grey,
                                ),
                              ),
                            ),
                          ))
                  : Container(
                      color: Colors.grey.withValues(alpha: 0.1),
                      child: const Center(
                        child: Icon(Broken.image, size: 24, color: Colors.grey),
                      ),
                    )),
      ),
    );
  }
}

class _CachedImageTile extends StatefulWidget {
  final AssetEntity asset;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  const _CachedImageTile({
    required this.asset,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  State<_CachedImageTile> createState() => _CachedImageTileState();
}

class _CachedImageTileState extends State<_CachedImageTile> {
  Uint8List? _thumbnail;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _loadThumbnail();
  }

  Future<void> _loadThumbnail() async {
    if (ThumbnailCache.hasCached(widget.asset.id)) {
      if (mounted) {
        setState(() {
          _thumbnail = ThumbnailCache.getCached(widget.asset.id);
          _loaded = true;
        });
      }
      return;
    }
    final data = await ThumbnailCache.get(widget.asset);
    if (mounted) {
      setState(() {
        _thumbnail = data;
        _loaded = true;
      });
    }
  }

  @override
  void didUpdateWidget(covariant _CachedImageTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset.id != widget.asset.id) {
      _loaded = false;
      _thumbnail = null;
      _loadThumbnail();
    }
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.asset.title ?? '';
    final isSvg = FileUtils.isSvg(title);
    return GestureDetector(
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 300),
          child: isSvg
              ? FutureBuilder<File?>(
                  future: widget.asset.file,
                  builder: (context, snapshot) {
                    if (snapshot.hasData && snapshot.data != null) {
                      return SvgPicture.file(
                        snapshot.data!,
                        key: const ValueKey('svg'),
                        fit: BoxFit.cover,
                        width: double.infinity,
                        height: double.infinity,
                        placeholderBuilder: (context) =>
                            const _ThumbnailShimmerPlaceholder(
                              key: ValueKey('shimmer'),
                            ),
                      );
                    }
                    return const _ThumbnailShimmerPlaceholder(
                      key: ValueKey('shimmer'),
                    );
                  },
                )
              : _loaded && _thumbnail != null
              ? Image.memory(
                  _thumbnail!,
                  key: const ValueKey('img'),
                  fit: BoxFit.cover,
                  width: double.infinity,
                  height: double.infinity,
                  gaplessPlayback: true,
                  // The thumbnail bytes may fall back to the original image (MediaThumbnailService takes care of this),
                  // Limit decoding size to avoid full-size decoding causing Java Bitmap OOM (issue #54)
                  cacheWidth: 512,
                  cacheHeight: 512,
                  errorBuilder: (context, error, stackTrace) => Container(
                    color: Colors.grey.withValues(alpha: 0.1),
                    child: const Center(
                      child: Icon(Broken.image, size: 24, color: Colors.grey),
                    ),
                  ),
                )
              : const _ThumbnailShimmerPlaceholder(key: ValueKey('shimmer')),
        ),
      ),
    );
  }
}

/// Remote video thumbnail tiles, load remote video thumbnails through ThumbnailCache.
class _RemoteVideoTileWidget extends StatefulWidget {
  final String remotePath;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  const _RemoteVideoTileWidget({
    required this.remotePath,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  State<_RemoteVideoTileWidget> createState() => _RemoteVideoTileWidgetState();
}

class _RemoteVideoTileWidgetState extends State<_RemoteVideoTileWidget> {
  Uint8List? _thumbnail;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _loadThumbnail();
  }

  Future<void> _loadThumbnail() async {
    final data = await ThumbnailCache.getForRemoteVideo(widget.remotePath);
    if (mounted) {
      setState(() {
        _thumbnail = data;
        _loaded = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Stack(
          fit: StackFit.expand,
          children: [
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 300),
              child: _loaded && _thumbnail != null
                  ? Image.memory(
                      _thumbnail!,
                      key: const ValueKey('remote_vid'),
                      fit: BoxFit.cover,
                      width: double.infinity,
                      height: double.infinity,
                      gaplessPlayback: true,
                      cacheWidth: 512,
                      cacheHeight: 512,
                      errorBuilder: (context, error, stackTrace) => Container(
                        color: Colors.grey.withValues(alpha: 0.1),
                        child: const Center(
                          child: Icon(
                            Broken.video,
                            size: 24,
                            color: Colors.grey,
                          ),
                        ),
                      ),
                    )
                  : const _ThumbnailShimmerPlaceholder(
                      key: ValueKey('shimmer'),
                    ),
            ),
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Colors.black.withValues(alpha: 0.5)],
                  ),
                ),
              ),
            ),
            Center(
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.5),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.play_arrow,
                  color: Colors.white,
                  size: 22,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Video list view thumbnail component (supports local assets and remote videos) reuses the
/// thumbnail loading logic of the grid view in list mode and renders it in a small square size
class _VideoListThumbnail extends StatefulWidget {
  final AssetEntity? asset;
  final String? remotePath;
  final String? filePath;
  final double size;

  const _VideoListThumbnail({
    this.asset,
    this.remotePath,
    this.filePath,
    this.size = 40,
  });

  @override
  State<_VideoListThumbnail> createState() => _VideoListThumbnailState();
}

class _VideoListThumbnailState extends State<_VideoListThumbnail> {
  Uint8List? _thumbnail;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _loadThumbnail();
  }

  Future<void> _loadThumbnail() async {
    try {
      if (widget.asset != null) {
        if (ThumbnailCache.hasCached(widget.asset!.id)) {
          if (mounted) {
            setState(() {
              _thumbnail = ThumbnailCache.getCached(widget.asset!.id);
              _loaded = true;
            });
          }
          return;
        }
        final data = await ThumbnailCache.get(widget.asset!);
        if (mounted) {
          setState(() {
            _thumbnail = data;
            _loaded = true;
          });
        }
      } else if (widget.remotePath != null) {
        final data = await ThumbnailCache.getForRemoteVideo(widget.remotePath!);
        if (mounted) {
          setState(() {
            _thumbnail = data;
            _loaded = true;
          });
        }
      } else if (widget.filePath != null && widget.filePath!.isNotEmpty) {
        // Local video file: reuse native MediaMetadataRetriever to generate first frame thumbnail
        final data = await MediaThumbnailService.generateVideoThumbnail(
          widget.filePath!,
        );
        if (mounted) {
          setState(() {
            _thumbnail = data;
            _loaded = true;
          });
        }
      } else {
        if (mounted) setState(() => _loaded = true);
      }
    } catch (_) {
      if (mounted) setState(() => _loaded = true);
    }
  }

  @override
  void didUpdateWidget(covariant _VideoListThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    final newAssetId = widget.asset?.id;
    final oldAssetId = oldWidget.asset?.id;
    final newRemote = widget.remotePath;
    final oldRemote = oldWidget.remotePath;
    final newFile = widget.filePath;
    final oldFile = oldWidget.filePath;
    if (newAssetId != oldAssetId ||
        newRemote != oldRemote ||
        newFile != oldFile) {
      _loaded = false;
      _thumbnail = null;
      _loadThumbnail();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (_thumbnail != null)
              Image.memory(
                _thumbnail!,
                fit: BoxFit.cover,
                width: double.infinity,
                height: double.infinity,
                gaplessPlayback: true,
                cacheWidth: 512,
                cacheHeight: 512,
                errorBuilder: (context, error, stackTrace) => Container(
                  color: theme.colorScheme.primaryContainer.withValues(alpha: 0.3),
                  child: Center(
                    child: Icon(
                      Broken.video,
                      size: 20,
                      color: theme.colorScheme.onPrimaryContainer.withValues(alpha: 
                        0.6,
                      ),
                    ),
                  ),
                ),
              )
            else if (_loaded)
              Container(
                color: theme.colorScheme.primaryContainer.withValues(alpha: 0.3),
                child: Center(
                  child: Icon(
                    Broken.video,
                    size: 20,
                    color: theme.colorScheme.onPrimaryContainer.withValues(alpha: 
                      0.6,
                    ),
                  ),
                ),
              )
            else
              Container(
                color: theme.colorScheme.primaryContainer.withValues(alpha: 0.3),
                child: const Center(
                  child: SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 1.5),
                  ),
                ),
              ),
            // Play icon mask
            Center(
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.5),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.play_arrow,
                  color: Colors.white,
                  size: 12,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CachedVideoTile extends StatefulWidget {
  final AssetEntity asset;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  const _CachedVideoTile({
    required this.asset,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  State<_CachedVideoTile> createState() => _CachedVideoTileState();
}

class _CachedVideoTileState extends State<_CachedVideoTile> {
  Uint8List? _thumbnail;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _loadThumbnail();
  }

  Future<void> _loadThumbnail() async {
    if (ThumbnailCache.hasCached(widget.asset.id)) {
      if (mounted) {
        setState(() {
          _thumbnail = ThumbnailCache.getCached(widget.asset.id);
          _loaded = true;
        });
      }
      return;
    }
    final data = await ThumbnailCache.get(widget.asset);
    if (mounted) {
      setState(() {
        _thumbnail = data;
        _loaded = true;
      });
    }
  }

  String _formatDuration(int seconds) {
    final d = Duration(seconds: seconds);
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  @override
  void didUpdateWidget(covariant _CachedVideoTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset.id != widget.asset.id) {
      _loaded = false;
      _thumbnail = null;
      _loadThumbnail();
    }
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Stack(
          fit: StackFit.expand,
          children: [
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 300),
              child: _loaded && _thumbnail != null
                  ? Image.memory(
                      _thumbnail!,
                      key: const ValueKey('vid'),
                      fit: BoxFit.cover,
                      width: double.infinity,
                      height: double.infinity,
                      gaplessPlayback: true,
                      cacheWidth: 512,
                      cacheHeight: 512,
                      errorBuilder: (context, error, stackTrace) => Container(
                        color: Colors.grey.withValues(alpha: 0.1),
                        child: const Center(
                          child: Icon(
                            Broken.video,
                            size: 24,
                            color: Colors.grey,
                          ),
                        ),
                      ),
                    )
                  : const _ThumbnailShimmerPlaceholder(
                      key: ValueKey('shimmer'),
                    ),
            ),
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Colors.black.withValues(alpha: 0.5)],
                  ),
                ),
              ),
            ),
            Center(
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.5),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.play_arrow,
                  color: Colors.white,
                  size: 22,
                ),
              ),
            ),
            Positioned(
              bottom: 4,
              right: 6,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  _formatDuration(widget.asset.duration),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Local video file (FileSystemEntity) thumbnail: Generate the first frame through native
/// MediaMetadataRetriever, a video thumbnail scheme consistent with the Web share/file grid. With
/// memory cache and placeholder rollback.
class _LocalVideoTile extends StatefulWidget {
  final String filePath;
  final String title;
  final ThemeData theme;

  const _LocalVideoTile({
    required this.filePath,
    required this.title,
    required this.theme,
  });

  @override
  State<_LocalVideoTile> createState() => _LocalVideoTileState();
}

class _LocalVideoTileState extends State<_LocalVideoTile> {
  Uint8List? _thumb;

  // Memory caching to avoid repeated calls to native thumbnail generation during scrolling reuse/reconstruction.
  //
  // The old implementation is only in and out `static Map<String, Uint8List>`: a copy of each video slid over
  // Thumbnail bytes stay in memory forever, which is hundreds of MB for thousands of videos (from issue #52/#53/#58
  // 1.2 GB RAM HV). Now it is changed to LRU with an upper limit, and it will be cleared entirely when the memory is low.
  // (ThumbByteCache see services/thumb_byte_cache.dart)

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final cached = ThumbByteCache.get(widget.filePath);
    if (cached != null) {
      if (mounted)
        setState(() {
          _thumb = cached;
        });
      return;
    }
    try {
      final bytes = await MediaThumbnailService.generateVideoThumbnail(
        widget.filePath,
      );
      if (bytes != null && bytes.isNotEmpty) {
        ThumbByteCache.put(widget.filePath, bytes);
        if (mounted)
          setState(() {
            _thumb = bytes;
          });
        return;
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    if (_thumb != null) {
      return Stack(
        fit: StackFit.expand,
        children: [
          Image.memory(
            _thumb!,
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
            gaplessPlayback: true,
            cacheWidth: 512,
            cacheHeight: 512,
            errorBuilder: (context, error, stackTrace) => Container(
              color: Colors.grey.withValues(alpha: 0.1),
              child: const Center(
                child: Icon(Broken.video, size: 24, color: Colors.grey),
              ),
            ),
          ),
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Colors.black.withValues(alpha: 0.5)],
                ),
              ),
            ),
          ),
          Center(
            child: Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.5),
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.play_arrow,
                color: Colors.white,
                size: 22,
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              color: Colors.black.withValues(alpha: 0.55),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              child: Text(
                widget.title,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 10,
                  fontWeight: FontWeight.w500,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ],
      );
    }

    // Fallback: Display placeholder icon + file name when thumbnail is not generated (consistent with the old version).
    return Container(
      color: widget.theme.colorScheme.surfaceVariant,
      padding: const EdgeInsets.all(8),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          FileTypeIcon(
            icon: Broken.video,
            label: _videoImageLabel(widget.title, video: true),
            color: widget.theme.colorScheme.primary,
            iconScale: 1.0,
          ),
          const SizedBox(height: 6),
          Text(
            widget.title,
            style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w500),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }
}

/// Selected item highlighting: primary color border + light background color, applied to each
/// category grid/list tile to make the selected state more eye-catching.
class _SelectedFrame extends StatelessWidget {
  final bool selected;
  final bool isList;
  final ThemeData theme;
  final Widget child;

  const _SelectedFrame({
    required this.selected,
    required this.isList,
    required this.theme,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    if (!selected) return child;
    final primary = theme.colorScheme.primary;
    if (isList) {
      return Container(
        margin: const EdgeInsets.symmetric(vertical: 2, horizontal: 4),
        decoration: BoxDecoration(
          color: primary.withValues(alpha: 0.14),
          border: Border.all(color: primary, width: 2),
          borderRadius: BorderRadius.circular(10),
        ),
        child: child,
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        child,
        Positioned.fill(
          child: IgnorePointer(
            child: Container(
              decoration: BoxDecoration(
                border: Border.all(color: primary, width: 3),
                borderRadius: BorderRadius.circular(10),
                color: primary.withValues(alpha: 0.16),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class FolderGridItem extends StatefulWidget {
  final AssetPathEntity album;
  final VoidCallback onTap;

  const FolderGridItem({super.key, required this.album, required this.onTap});

  @override
  State<FolderGridItem> createState() => _FolderGridItemState();
}

class _FolderGridItemState extends State<FolderGridItem> {
  AssetEntity? _firstAsset;
  int _count = 0;

  @override
  void initState() {
    super.initState();
    _loadDetails();
  }

  Future<void> _loadDetails() async {
    try {
      final count = await widget.album.assetCountAsync;
      if (count > 0) {
        final assets = await widget.album.getAssetListPaged(page: 0, size: 1);
        if (assets.isNotEmpty && mounted) {
          setState(() {
            _firstAsset = assets.first;
            _count = count;
          });
          return;
        }
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return GestureDetector(
      onTap: widget.onTap,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: Container(
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.3),
            border: Border.all(
              color: theme.colorScheme.outlineVariant.withValues(alpha: 0.4),
            ),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_firstAsset != null)
                _CachedImageTile(
                  asset: _firstAsset!,
                  onTap: widget.onTap,
                  onLongPress: () {},
                )
              else
                Container(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        theme.colorScheme.surfaceContainerHighest,
                        theme.colorScheme.surface,
                      ],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                  ),
                  child: Icon(
                    Broken.folder_2,
                    color: theme.colorScheme.primary.withValues(alpha: 0.5),
                    size: 40,
                  ),
                ),
              // Gradient Overlay
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        Colors.transparent,
                        Colors.black.withValues(alpha: 0.85),
                      ],
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: const [0.4, 1.0],
                    ),
                  ),
                ),
              ),
              // Content
              Positioned(
                bottom: 12,
                left: 12,
                right: 12,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.album.name,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '$_count ${L10n.of(context).items}',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.75),
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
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
  }
}

/// Folder cover thumbnail in the "Folder" view of the category page (rendered by media type).
class _MediaFolderCover extends StatelessWidget {
  final MediaType mediaType;
  final String samplePath;

  const _MediaFolderCover({required this.mediaType, required this.samplePath});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (mediaType == MediaType.audios) {
      // Audio without cover, music icon displayed
      return Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [
              theme.colorScheme.surfaceContainerHighest,
              theme.colorScheme.surface,
            ],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
        ),
        child: Center(
          child: Icon(
            Broken.music,
            color: theme.colorScheme.primary.withValues(alpha: 0.5),
            size: 40,
          ),
        ),
      );
    }
    if (mediaType == MediaType.videos) {
      return FutureBuilder<Uint8List?>(
        future: MediaThumbnailService.generateVideoThumbnail(samplePath),
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.done &&
              snapshot.data != null) {
            return Image.memory(
              snapshot.data!,
              fit: BoxFit.cover,
              cacheWidth: 512,
              cacheHeight: 512,
            );
          }
          return Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  theme.colorScheme.surfaceContainerHighest,
                  theme.colorScheme.surface,
                ],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
            ),
            child: Center(
              child: Icon(
                Broken.video,
                color: theme.colorScheme.primary.withValues(alpha: 0.5),
                size: 40,
              ),
            ),
          );
        },
      );
    }
    // Image: Read local files directly
    if (FileUtils.isSvg(samplePath)) {
      return SvgPicture.file(
        File(samplePath),
        fit: BoxFit.cover,
        placeholderBuilder: (context) =>
            Container(color: Colors.grey.withValues(alpha: 0.1)),
      );
    }
    return Image(
      image: imageProviderForFile(File(samplePath), cacheWidth: 200),
      fit: BoxFit.cover,
      errorBuilder: (context, error, stackTrace) => Container(
        color: Colors.grey.withValues(alpha: 0.1),
        child: Center(
          child: Icon(
            Broken.image,
            color: theme.colorScheme.primary.withValues(alpha: 0.5),
            size: 40,
          ),
        ),
      ),
    );
  }
}

/// The folder card in the "Folder" view of the category page: cover + folder name + quantity.
class _MediaFolderTile extends StatelessWidget {
  final String folderPath;
  final int count;
  final MediaType mediaType;
  final String? samplePath;
  final VoidCallback onTap;

  const _MediaFolderTile({
    required this.folderPath,
    required this.count,
    required this.mediaType,
    this.samplePath,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final name = _MediaCategoryScreenState._folderDisplayName(folderPath);
    return GestureDetector(
      onTap: onTap,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: Container(
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.3),
            border: Border.all(
              color: theme.colorScheme.outlineVariant.withValues(alpha: 0.4),
            ),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (samplePath != null)
                _MediaFolderCover(mediaType: mediaType, samplePath: samplePath!)
              else
                Container(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        theme.colorScheme.surfaceContainerHighest,
                        theme.colorScheme.surface,
                      ],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                  ),
                  child: Icon(
                    Broken.folder_2,
                    color: theme.colorScheme.primary.withValues(alpha: 0.5),
                    size: 40,
                  ),
                ),
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        Colors.transparent,
                        Colors.black.withValues(alpha: 0.85),
                      ],
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: const [0.4, 1.0],
                    ),
                  ),
                ),
              ),
              if (folderPath.startsWith('remote://') ||
                  CategorySyncService.hasSyncedFileUnder(folderPath))
                Positioned(
                  top: 8,
                  right: 8,
                  child: Container(
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.45),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Broken.cloud,
                      color: Colors.white,
                      size: 14,
                    ),
                  ),
                ),
              Positioned(
                bottom: 12,
                left: 12,
                right: 12,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Text(
                            name,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                              fontWeight: FontWeight.bold,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '$count ${L10n.of(context).items}',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.75),
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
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
  }
}

class _ApkThumbnail extends StatefulWidget {
  final String path;
  final Color iconColor;

  const _ApkThumbnail({required this.path, required this.iconColor});

  @override
  State<_ApkThumbnail> createState() => _ApkThumbnailState();
}

class _ApkThumbnailState extends State<_ApkThumbnail> {
  static final Map<String, Uint8List?> _apkIconCache = {};
  Uint8List? _apkIcon;

  @override
  void initState() {
    super.initState();
    _loadApkIcon();
  }

  Future<void> _loadApkIcon() async {
    final path = widget.path;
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
      _apkIconCache[path] = iconBytes;
      if (mounted && iconBytes != null) {
        setState(() {
          _apkIcon = iconBytes;
        });
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    if (_apkIcon != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Image.memory(
          _apkIcon!,
          fit: BoxFit.cover,
          width: 44,
          height: 44,
          cacheWidth: 132,
          cacheHeight: 132,
          errorBuilder: (context, error, stackTrace) => FileTypeIcon(
            icon: Icons.android_rounded,
            label: FileUtils.getInstallPackageTypeLabel(widget.path),
            color: widget.iconColor,
            iconScale: 22 / 28,
          ),
        ),
      );
    }
    return FileTypeIcon(
      icon: Icons.android_rounded,
      label: FileUtils.getInstallPackageTypeLabel(widget.path),
      color: widget.iconColor,
      iconScale: 22 / 28,
    );
  }
}

/// Derive the format tag of an image or video from the filename/title (fallback to IMG/VID without
/// extension).
String _videoImageLabel(String src, {required bool video}) {
  // effectiveExtension: Ignore the sequence-number suffix appended by IM, `clip.mp4.1` → `mp4` (the label will not be pushed to 1/VID).
  final ext = FileUtils.effectiveExtension(src);
  if (ext.isEmpty) return video ? 'VID' : 'IMG';
  return video
      ? FileUtils.getVideoTypeLabel('x.$ext')
      : FileUtils.getImageTypeLabel('x.$ext');
}
